import Foundation
import RoomPlan
import UIKit
import simd

/// One scan from start to saved: streams interim rooms to the server while scanning (at most one
/// every couple of seconds, always the newest), then saves and sends the processed room.
@MainActor
final class ScanSession: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case scanning
        case processing
        case done(SavedScan)
        case failed(String)
        case cancelled

        var isDone: Bool {
            if case .done = self { return true }
            return false
        }

        /// For the feedback timeline.
        var name: String {
            switch self {
            case .scanning: return "scanning"
            case .processing: return "processing"
            case .done: return "done"
            case let .failed(m): return "failed: \(m)"
            case .cancelled: return "cancelled"
            }
        }
    }

    struct Counts: Equatable {
        var walls = 0, doors = 0, windows = 0, objects = 0
        var total: Int { walls + doors + windows + objects }

        init() {}
        init(_ room: CapturedRoom) {
            walls = room.walls.count
            doors = room.doors.count
            windows = room.windows.count
            objects = room.objects.count
        }
    }

    /// One storage unit in the "Before you leave" checklist.
    struct UnitCheck: Identifiable, Equatable {
        var id: Int { object }
        var object: Int          // index into the room's objects
        var label: String
        var hasPhoto: Bool       // a pinned photo was taken close to its front, facing it
        var unconfirmedShelves: Int  // shelf edges the LiDAR mesh did not confirm (all of them without a mesh)
        var key = ""             // the plan's key for it ("2 Storage"), as measurements are filed under
        var front = SIMD3<Float>(0, 0, 0)   // its front face's middle, room coordinates
        var normal = SIMD3<Float>(0, 0, 1)  // out of its front, level
        var along = SIMD3<Float>(1, 0, 0)   // across its front, level
        var width: Float = 0, height: Float = 0
        /// How the hints say it: "the tall shelving on the left wall", or the name it was given.
        var spoken = ""
        /// Its footprint, top view (x, z), for the little map beside the list.
        var footprint: [SIMD2<Float>] = []

        var target: DetailTarget {
            DetailTarget(object: object, label: spoken.isEmpty ? label : spoken, front: front, normal: normal,
                         along: along, width: width, height: height)
        }
    }

    nonisolated let id = UUID()
    @Published private(set) var name: String
    /// When this room's scan started, for the clock on the scan screen.
    @Published private(set) var startedAt = Date()
    /// Every room scanned in this session belongs to one home.
    let homeID = UUID().uuidString
    @Published private(set) var roomsSaved = 0
    @Published private(set) var meshPassRunning = false
    /// Ten seconds into a room with no wall found yet: time for our own first-step tip (before that,
    /// RoomPlan's coaching is on screen and says it).
    @Published private(set) var slowStart = false
    /// While the saved room's wall elevations are being drawn, what to say about it.
    @Published private(set) var elevationNote: String?
    let controller = RoomCaptureController()

    @Published private(set) var phase: Phase = .scanning {
        didSet { if phase != oldValue { recorder?.event("phase", ["phase": phase.name]) } }
    }
    /// The feedback session being recorded with this scan, when Settings has it on.
    let recorder: FeedbackRecorder?
    @Published private(set) var counts = Counts()
    @Published private(set) var serverStatus: String
    @Published private(set) var photoCount = 0
    @Published private(set) var coverage: CoverageSnapshot?
    /// Whether the walls found so far close round the room (nil before any room update).
    @Published private(set) var outline: Outline.Check?
    /// The capture hint of the moment (CaptureHints), before the coverage one.
    @Published private(set) var hint: String?
    /// The photo-real pass's stop of the moment, for the ring (nil when not at one).
    @Published private(set) var stop: StopProgress?
    /// After the photo-real pass: a 360 preview per stop, gray where nothing was photographed.
    @Published private(set) var previews: [SpotPreview] = []
    /// Storage units of the room just saved, with what still needs a close-up or a tape.
    @Published private(set) var checklist: [UnitCheck] = []

    /// Photos taken during this scan, kept in memory until the scan is saved with them.
    private var photos: [(ScanPhoto, Data)] = []

    private let client: ServerClient?
    private let live: Bool
    private let library: ScanLibrary
    private var serverScanID: String?
    private var latest: CapturedRoom?
    private var sending = false
    private var lastSent = Date.distantPast
    /// The name changed since the server copy was made: the next send carries it.
    private var renamed = false
    private static let liveInterval: TimeInterval = 2

    init(name: String, settings: ServerSettings, library: ScanLibrary) {
        self.name = name
        self.library = library
        recorder = settings.recordFeedback ? FeedbackRecorder(room: name, client: settings.client) : nil
        client = settings.client
        live = settings.liveUpdates && client != nil
        serverStatus = client == nil ? "No server set: the scan stays on this phone."
            : live ? "Live: waiting for the first walls…" : "Will send to the server when done."
        controller.onLiveUpdate = { [weak self] room in
            Task { @MainActor in self?.liveUpdate(room) }
        }
        controller.onFinished = { [weak self] result in
            Task { @MainActor in self?.finished(result) }
        }
        controller.onHint = { [weak self] text in
            Task { @MainActor in if self?.hint != text { self?.hint = text } }
        }
        controller.onStop = { [weak self] progress in
            Task { @MainActor in
                if self?.stop != progress { self?.stop = progress }
                self?.recorder?.stop(progress)
            }
        }
        controller.onCoverage = { [weak self] snapshot in
            Task { @MainActor in
                self?.coverage = snapshot
                self?.recorder?.coverage(snapshot)
            }
        }
        controller.onDetail = { [weak self] step, text in
            Task { @MainActor in self?.detailStep(step, text) }
        }
        controller.onSpotsPlaced = { [weak self] spots in
            Task { @MainActor in self?.spotsPlaced(spots) }
        }
        controller.onTrace = { [weak self] points, length in
            Task { @MainActor in
                guard let self else { return }
                if self.tracePoints != points { self.tracePoints = points }
                self.traceLength = length
            }
        }
        controller.onRealign = { [weak self] moved, turned, applied in
            Task { @MainActor in
                self?.recorder?.event(applied ? "realigned" : "fit check", ["moved": (moved * 100).rounded() / 100,
                                                                             "degrees": (turned * 180 / .pi * 10).rounded() / 10])
            }
        }
        controller.onSharedSession = { [weak self] info in
            Task { @MainActor in self?.recorder?.event("shared session", info) }
        }
        controller.onAligned = { [weak self] method, apart, turned in
            Task { @MainActor in
                self?.recorder?.event("aligned", ["method": method, "apart": (apart * 100).rounded() / 100,
                                                  "degrees": (turned * 180 / .pi * 10).rounded() / 10])
            }
        }
        controller.onShutter = { [weak self] in
            Task { @MainActor in _ = await self?.takePhoto() }
        }
        armSlowStart()
    }

    private func armSlowStart() {
        slowStart = false
        let started = startedAt
        Task { [weak self] in
            // 15 s: at 10 the tip showed 0.6 s before RoomPlan found its first walls, a flicker.
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, self.startedAt == started, self.phase == .scanning, self.counts.walls == 0 else { return }
            self.slowStart = true
        }
    }

    /// Scans start with a made-up name, one tap from the home screen; this names the room while
    /// scanning (the saved scan and the server copy both take it).
    func rename(to new: String) {
        let n = new.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != name else { return }
        recorder?.event("rename", ["from": name, "to": n])
        switch phase {
        case .scanning, .processing:
            name = n
            renamed = true
        case let .done(saved):
            // After the save too ("being able to easily rename a room"): the library copy takes it.
            name = n
            if let renamedScan = library.rename(saved, to: n) { phase = .done(renamedScan) }
        default: return
        }
    }

    func finish() {
        guard phase == .scanning else { return }
        closedAtDone = outline?.closed ?? false
        phase = .processing
        controller.finish()
    }

    func cancel() {
        phase = .cancelled
        controller.finish()
    }

    /// After a room is saved: scan the next one without stopping the camera, so it lands in the
    /// same coordinates and the home can be drawn as a whole.
    func nextRoom(named next: String) {
        guard case .done = phase else { return }
        name = next
        renamed = false
        startedAt = Date()
        photos = []
        photoCount = 0
        checklist = []
        previews = []
        coverage = nil
        outline = nil
        detailed = []
        addOnly = false
        counts = Counts()
        serverScanID = nil
        latest = nil
        lastSent = .distantPast
        serverStatus = client == nil ? "No server set: the scan stays on this phone."
            : live ? "Live: waiting for the first walls…" : "Will send to the server when done."
        phase = .scanning
        armSlowStart()
        controller.startNextRoom()
    }

    /// After a room is saved: sweep it again while ARKit builds its LiDAR mesh, for the photo-real model.
    func startMeshPass() {
        guard case let .done(saved) = phase, !meshPassRunning else { return }
        controller.sizeSpots = library.addedSpots(for: saved)
        if controller.startMeshPass() {
            recorder?.event("phase", ["phase": "photo-real pass"])
            meshPassRunning = true
            previews = []
            coverage = nil  // the pass reports its own, from the mesh
            // No instructions here: the hint card gives them (spot by spot), and this line saying
            // "sweep the room" under a card saying "turn on the spot" read as two different jobs.
            serverStatus = ""
        } else {
            serverStatus = "This device can't build a LiDAR mesh."
        }
    }

    func finishMeshPass(spotPreviews: Bool = true) {
        guard meshPassRunning, case let .done(saved) = phase else { return }
        let harvested = controller.finishMeshPass()
        meshPassRunning = false
        recorder?.event("phase", ["phase": "photo-real pass finished"])
        guard let roundMesh = harvested else {
            serverStatus = "No mesh came through; the room is saved as it was."
            return
        }
        var mesh = roundMesh
        if controller.freshRound, let before = library.mesh(for: saved) { mesh = before.merged(with: roundMesh) }
        let known = Set(library.keyframes(for: saved).map { $0.0.file })
        let frames = controller.keyframes.filter { $0.0.file.hasPrefix("M") && !known.contains($0.0.file) }
        library.addMesh(mesh, frames: frames, fit: !controller.exactAlignment, to: saved)
        serverStatus = "Detailed 3D saved: \(mesh.triangleCount) triangles, \(frames.count) more frames."
        let current = library.scans.first { $0.id == saved.id } ?? saved
        checklist = buildChecklist(current)  // the mesh may have confirmed more shelf edges
        // The 360 views of the spots stood at: the whole-room pass's. After detailing units they only
        // crowded the saved screen (the unit list squeezed to "Tall shelvin…").
        guard spotPreviews else { return }
        let all = controller.keyframes
        Task {
            let made = await Task.detached(priority: .userInitiated) { SpotPreview.make(frames: all) }.value
            if !meshPassRunning { previews = made }
        }
    }

    // MARK: detailing units after the quick pass

    /// Walking from unit to unit after the quick pass, each one's front and shelves captured in the
    /// room's coordinates (the photo-real pass's camera, with a guide per unit instead of spots).
    @Published private(set) var detailing = false
    @Published private(set) var detailText: String?
    /// The unit being detailed and its place in the round ("2 of 3").
    @Published private(set) var detailCurrent: UnitCheck?
    @Published private(set) var detailPosition = (index: 0, count: 0)
    /// Units detailed in this session (object indices).
    @Published private(set) var detailed = Set<Int>()
    private var detailQueue: [UnitCheck] = []
    /// Units skipped this round: passed over, not come back to (Skip went round the same three units
    /// until the person gave up and tapped Done).
    private var skipped = Set<Int>()

    /// Starts the round at `unit` (or the first not yet detailed) and goes on through the rest.
    func startDetailing(from unit: UnitCheck? = nil) {
        guard case .done = phase, !meshPassRunning, !checklist.isEmpty else { return }
        detailQueue = checklist
        skipped = []
        if let saved = savedScan { controller.sizeSpots = library.addedSpots(for: saved) }
        guard controller.startMeshPass() else {
            serverStatus = "This device can't build a LiDAR mesh."
            return
        }
        meshPassRunning = true
        detailing = true
        previews = []
        coverage = nil
        serverStatus = ""
        recorder?.event("phase", ["phase": "detailing"])
        let first = unit.flatMap { u in detailQueue.firstIndex { $0.object == u.object } }
            ?? detailQueue.firstIndex { !detailed.contains($0.object) } ?? 0
        detail(at: first)
    }

    private func detail(at i: Int) {
        let unit = detailQueue[i]
        detailCurrent = unit
        detailPosition = (i + 1, detailQueue.count)
        detailText = nil
        controller.detailTarget = unit.target
        recorder?.event("detail", ["unit": unit.target.label])
    }

    private func detailStep(_ step: DetailGuide.Step, _ text: String) {
        guard detailing else { return }
        if addingSpot {  // placing a spot: its own instructions until it's placed
            if text != detailText { detailText = text }
            return
        }
        guard let unit = detailCurrent else { return }
        if text != detailText { detailText = text }
        guard step == .done, !detailed.contains(unit.object) else { return }
        detailed.insert(unit.object)
        recorder?.event("detail done", ["unit": unit.target.label])
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)  // let "done" show a moment
            guard detailing, detailCurrent?.object == unit.object else { return }
            // Came here only to add a spot: done once it is; otherwise on round the units.
            // (A trace's other spots first.)
            if addOnly {
                if let i = detailQueue.firstIndex(where: { justAdded.contains($0.object) && !detailed.contains($0.object) }) {
                    detail(at: i)
                } else {
                    finishDetailing()
                }
            } else {
                nextDetail()
            }
        }
    }

    // MARK: adding spots RoomPlan missed

    /// Placing a spot: the camera is up, waiting for the person to hold still in front of it.
    @Published private(set) var addingSpot = false
    /// An added spot being renamed (from the 3D preview's unit menu).
    @Published var nameSpot: AddedSpot?
    private var addOnly = false
    /// The spots the last trace added, each detailed in turn.
    private var justAdded = Set<Int>()

    /// The added spot behind a unit in the list, if it is one.
    func addedSpot(for unit: UnitCheck) -> AddedSpot? {
        guard unit.object >= AddedSpot.objectBase, let saved = savedScan else { return nil }
        return library.addedSpots(for: saved).first { $0.object == unit.object }
    }

    /// From the saved screen (the camera comes up just for this) or during a round of detailing.
    func startAddingSpot() {
        if !detailing {
            guard case .done = phase, !meshPassRunning else { return }
            detailQueue = checklist
            skipped = []
            if let saved = savedScan { controller.sizeSpots = library.addedSpots(for: saved) }
            guard controller.startMeshPass() else {
                serverStatus = "This device can't build a LiDAR mesh."
                return
            }
            meshPassRunning = true
            detailing = true
            addOnly = true
            previews = []
            coverage = nil
            serverStatus = ""
            recorder?.event("phase", ["phase": "detailing"])
        }
        addingSpot = true
        detailCurrent = nil
        controller.detailTarget = nil
        controller.wallAxes = planWalls.compactMap { w in
            let d = w.1 - w.0
            return simd_length(d) > 0.1 ? simd_normalize(SIMD3(d.x, 0, d.y)) : nil
        }
        controller.floorY = planFloorY
        controller.placingSpot = true
        detailText = RoomCaptureController.firstMarkText
        recorder?.event("add spot", [:])
    }

    /// Add spot's trace so far: points tapped, and how long it runs (metres).
    @Published private(set) var tracePoints = 0
    @Published private(set) var traceLength: Float = 0

    func addTracePoint() {
        guard addingSpot else { return }
        let ok = controller.addTracePoint()
        var info: [String: Any] = ["ok": ok]
        if !ok, let why = controller.traceProblem { info["why"] = why }
        if let how = controller.lastHitBy { info["by"] = how }
        recorder?.event("trace point", info)
    }

    func undoTracePoint() {
        recorder?.event("tap", ["button": "Undo point"])
        controller.undoTracePoint()
    }

    func finishTrace() {
        recorder?.event("tap", ["button": "Finish trace", "points": tracePoints])
        controller.finishTrace()
    }

    /// The traced spots saved (one per straight run of the edge), then on to the last one's tilt: the
    /// person is in front of it, holding still. The others wait in the round.
    private func spotsPlaced(_ placed: [RoomCaptureController.PlacedSpot]) {
        guard addingSpot, case let .done(saved) = phase, !placed.isEmpty else { return }
        var spots = library.addedSpots(for: saved)
        var taken = Set(checklist.map(\.label))
        var added: [AddedSpot] = []
        for s in placed {
            let id = (spots.map(\.id).max() ?? 0) + 1
            // Named like the units RoomPlan found ("High shelf, far wall"), from its size and place: asking
            // each time ("What is it?") had all three spots of a session renamed by hand to "Shelf".
            let kind = UnitNames.kind(width: s.width, height: s.height, bottom: s.front.y - s.height / 2 - planFloorY)
            let place = UnitNames.place(of: s.front, facing: s.normal, entry: planEntry)
            var name = kind + (place.map { ", \($0)" } ?? "")
            // Two of one name ("High shelf, left wall" four times) can't be told apart in the list.
            if taken.contains(name) { name += " \((2...).first { !taken.contains("\(name) \($0)") }!)" }
            taken.insert(name)
            let spot = AddedSpot(id: id, name: name, front: [s.front.x, s.front.y, s.front.z],
                                 normal: [s.normal.x, s.normal.y, s.normal.z], width: s.width, height: s.height,
                                 depth: s.depth, boards: s.boards)
            spots.append(spot)
            added.append(spot)
            recorder?.event("spot added", ["id": id, "name": spot.name, "width": (s.width * 100).rounded() / 100,
                                           "depth": (s.depth * 100).rounded() / 100, "confirmed": spot.confirmed,
                                           "height": (s.height * 100).rounded() / 100,
                                           "front": [s.front.x, s.front.y, s.front.z].map { ($0 * 100).rounded() / 100 }])
        }
        library.saveAddedSpots(spots, for: saved)
        controller.sizeSpots = spots
        addingSpot = false
        checklist = buildChecklist(library.scans.first { $0.id == saved.id } ?? saved)
        let units = added.compactMap { a in checklist.first { $0.object == a.object } }
        guard let last = units.last else { return }
        detailQueue.append(contentsOf: units)
        justAdded = Set(units.map(\.object))
        controller.detailHolding = true
        detail(at: detailQueue.lastIndex { $0.object == last.object } ?? detailQueue.count - 1)
    }

    func renameAddedSpot(_ id: Int, to name: String) {
        guard case let .done(saved) = phase else { return }
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        var spots = library.addedSpots(for: saved)
        guard let i = spots.firstIndex(where: { $0.id == id }) else { return }
        spots[i].name = n
        library.saveAddedSpots(spots, for: saved)
        // The report is redrawn with the new name when it's next opened.
        try? FileManager.default.removeItem(at: library.planURL(saved))
        recorder?.event("rename", ["from": "Added \(id)", "to": n])
        checklist = buildChecklist(library.scans.first { $0.id == saved.id } ?? saved)
    }

    /// Takes out a spot added by hand (one traced in the wrong place), with its front and shelves.
    func removeAddedSpot(_ id: Int) {
        guard case let .done(saved) = phase else { return }
        var spots = library.addedSpots(for: saved)
        guard let i = spots.firstIndex(where: { $0.id == id }) else { return }
        let object = spots[i].object
        spots.remove(at: i)
        library.saveAddedSpots(spots, for: saved)
        let dir = library.elevationsFolder(saved)
        let fronts = WallElevations.loadStorageFronts(from: dir)
        if fronts.contains(where: { $0.0.object == object }),
           let data = try? JSONEncoder().encode(fronts.map { $0.0 }.filter { $0.object != object }) {
            try? data.write(to: dir.appendingPathComponent("storage.json"))
        }
        detailed.remove(object)
        try? FileManager.default.removeItem(at: library.planURL(saved))
        recorder?.event("remove spot", ["id": id])
        controller.sizeSpots = spots
        checklist = buildChecklist(library.scans.first { $0.id == saved.id } ?? saved)
    }

    /// On to the next unit not detailed yet, or the end of the round.
    func nextDetail() {
        guard detailing, let current = detailCurrent,
              let i = detailQueue.firstIndex(where: { $0.object == current.object }) else { return }
        let rest = detailQueue.indices.filter {
            $0 != i && !detailed.contains(detailQueue[$0].object) && !skipped.contains(detailQueue[$0].object)
        }
        if let next = rest.first(where: { $0 > i }) ?? rest.first {
            detail(at: next)
        } else {
            finishDetailing()
        }
    }

    func skipDetail() {
        if addingSpot {
            // Not adding one after all: back to the round, or out if this was all it was for.
            addingSpot = false
            controller.placingSpot = false
            recorder?.event("add spot cancelled", [:])
            if addOnly { finishDetailing(); return }
            if let i = detailQueue.firstIndex(where: { !detailed.contains($0.object) }) { detail(at: i) } else { finishDetailing() }
            return
        }
        if let u = detailCurrent {
            skipped.insert(u.object)
            recorder?.event("detail skipped", ["unit": u.target.label])
        }
        nextDetail()
    }

    /// Ends the round: the mesh and the new frames are saved with the room, then its fronts and shelves
    /// are drawn again from them (in the background, as after the quick pass).
    func finishDetailing() {
        guard detailing, case let .done(saved) = phase else { return }
        // Done during a unit's tilt: its front is already captured, so it counts (a session tapped Done
        // there and the unit stayed orange in the list).
        if let u = detailCurrent, controller.detailHeld, !detailed.contains(u.object) {
            detailed.insert(u.object)
            recorder?.event("detail done", ["unit": u.target.label, "during": "tilt"])
        }
        detailing = false
        detailCurrent = nil
        detailText = nil
        addingSpot = false
        addOnly = false
        controller.placingSpot = false
        finishMeshPass(spotPreviews: false)
        let n = detailed.count
        serverStatus = n == 0 ? "" : "Detailed \(n) spot\(n == 1 ? "" : "s"). Tape anything that needs exact sizes."
        guard let data = try? library.json(for: saved), let room = try? JSONDecoder().decode(CapturedRoom.self, from: data)
        else { return }
        Task { await makeElevations(library.scans.first { $0.id == saved.id } ?? saved, room: room) }
    }

    /// One-tap start for a unit's missing close-up: brings the camera back up (the photo-real pass is the
    /// existing way to have it live after a save) and says which unit to go to.
    func startCloseUp(of unit: UnitCheck) {
        if !meshPassRunning { startMeshPass() }
        if meshPassRunning {
            serverStatus = "Go to \(unit.label), stand about a metre from its front and keep it in view."
        }
    }

    /// Storage units of a saved room: which have a pinned photo close to their front, and how many of
    /// their shelf edges the LiDAR mesh did not confirm.
    private func buildChecklist(_ saved: SavedScan) -> [UnitCheck] {
        guard let data = try? library.json(for: saved),
              let room = try? JSONDecoder().decode(CapturedRoom.self, from: data) else { return [] }
        let fronts = library.storageFronts(for: saved).map { $0.0 }
        let poses = library.photos(for: saved).map { $0.0.pose }
        let names: [String: String] = library.names(for: saved)
        // Where the scan started (the first frame kept), the floor's height: for naming units by place.
        let entry = library.keyframes(for: saved).first?.0.pose
        let floorY = room.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0
        // The room's middle, from its walls: a unit with no scanned front is taken to face it.
        var centre = SIMD3<Float>(0, 0, 0)
        if !room.walls.isEmpty {
            for w in room.walls { centre += simd_make_float3(w.transform.columns.3) }
            centre /= Float(room.walls.count)
        }
        var out: [UnitCheck] = []
        for (index, o) in room.objects.enumerated() where o.category == .storage {
            let front = fronts.first { $0.object == index }
            let t = o.transform
            let center = simd_make_float3(t.columns.3)
            var zAxis = simd_make_float3(t.columns.2)
            zAxis.y = 0
            zAxis = simd_length(zAxis) > 1e-6 ? simd_normalize(zAxis) : SIMD3<Float>(0, 0, 1)
            var normal: SIMD3<Float> = zAxis
            if let front {
                if front.flipped { normal = -zAxis }
            } else {
                var toRoom = centre - center
                toRoom.y = 0
                if simd_dot(toRoom, zAxis) < 0 { normal = -zAxis }
            }
            let target = center + normal * (o.dimensions.z / 2)
            var covered = false
            for pose in poses {
                let cam = simd_make_float3(pose.columns.3)
                let forward = -simd_normalize(simd_make_float3(pose.columns.2))
                let toUnit = target - cam
                let dist = simd_length(toUnit)
                guard dist > 0.01, dist < 2.0 else { continue }
                if simd_dot(toUnit / dist, forward) > 0.7 && simd_dot(-toUnit / dist, normal) > 0.3 {
                    covered = true
                    break
                }
            }
            var unsure = 0
            if let front {
                if let sure = front.confirmed {
                    unsure = sure.filter { !$0 }.count
                } else {
                    unsure = front.shelves.count
                }
            }
            // The plan's key for it ("3 Storage"); on screen it's named by what and where it is, unless
            // the person named it ("3 Coffee station").
            let key = "\(index + 1) \(FloorPlanPDF.objectLabel(o.category))"
            let along = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), normal))
            let w = o.dimensions.x, h = o.dimensions.y
            let kind = UnitNames.kind(width: w, height: h, bottom: center.y - h / 2 - floorY)
            let place = UnitNames.place(of: center, facing: normal, entry: entry)
            let named = names[key].map { !$0.isEmpty } ?? false
            let label = named ? FloorPlanPDF.shown(key, names) : kind + (place.map { ", \($0)" } ?? "")
            let spoken = named ? FloorPlanPDF.shown(key, names)
                : "the \(kind.lowercased())" + (place.map { $0.hasSuffix("wall") ? " on the \($0)" : " \($0)" } ?? "")
            let ax = simd_make_float3(t.columns.0) * (w / 2), az = simd_make_float3(t.columns.2) * (o.dimensions.z / 2)
            let footprint = [center - ax - az, center + ax - az, center + ax + az, center - ax + az].map { SIMD2($0.x, $0.z) }
            out.append(UnitCheck(object: index, label: label, hasPhoto: covered,
                                 unconfirmedShelves: unsure, key: key, front: target, normal: normal,
                                 along: along, width: w, height: h, spoken: spoken, footprint: footprint))
        }
        // Spots added by hand, after the ones RoomPlan found.
        for a in library.addedSpots(for: saved) {
            let f = fronts.first { $0.object == a.object }
            let unsure = f.map { $0.confirmed.map { sure in sure.filter { !$0 }.count } ?? $0.shelves.count } ?? 0
            let c = a.center, ax = a.along * (a.width / 2), az = a.normalVector * (a.depth / 2)
            let spoken = a.name.lowercased().hasPrefix("the ") ? a.name : "the " + a.name.prefix(1).lowercased() + a.name.dropFirst()
            out.append(UnitCheck(object: a.object, label: a.name, hasPhoto: false, unconfirmedShelves: unsure, key: a.key,
                                 front: a.frontPoint, normal: a.normalVector, along: a.along, width: a.width,
                                 height: a.height, spoken: spoken,
                                 footprint: [c - ax - az, c + ax - az, c + ax + az, c - ax + az].map { SIMD2($0.x, $0.z) }))
        }
        // Two the same ("Tall shelving, left wall" twice): told apart by width.
        let counts = Dictionary(grouping: out.indices, by: { out[$0].label })
        for (_, same) in counts where same.count > 1 {
            for i in same { out[i].label += " (\(FloorPlanPDF.fine(out[i].width)) wide)" }
        }
        planWalls = room.walls.map { w in
            let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0) * (w.dimensions.x / 2)
            return (SIMD2(c.x - x.x, c.z - x.z), SIMD2(c.x + x.x, c.z + x.z))
        }
        planEntry = entry
        planFloorY = floorY
        return out
    }

    /// The saved room's floor height, for naming spots added by hand.
    private(set) var planFloorY: Float = 0

    /// The saved room's walls (top view) and where the scan started, for the map beside the spots list.
    @Published private(set) var planWalls: [(SIMD2<Float>, SIMD2<Float>)] = []
    @Published private(set) var planEntry: simd_float4x4?

    /// Take a photo from the scanning camera; it's pinned on the plan where it was taken.
    func takePhoto() async -> Bool {
        guard phase == .scanning, let shot = await controller.capturePhoto() else { return false }
        let photo = ScanPhoto(file: String(format: "P%02d.jpg", photos.count + 1), date: Date(), pose: shot.pose)
        photos.append((photo, shot.jpeg))
        photoCount = photos.count
        recorder?.event("photo", ["count": photos.count])
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        return true
    }

    // MARK: live

    private func liveUpdate(_ room: CapturedRoom) {
        guard phase == .scanning else { return }
        counts = Counts(room)
        setOutline(room)
        guard live else { return }
        latest = room
        pump()
    }

    private func setOutline(_ room: CapturedRoom) {
        let new = Outline.check(room)
        guard new != outline else { return }
        outline = new
        recorder?.event("outline", ["walls": new.walls, "openEnds": new.openEnds, "closed": new.closed])
    }

    /// The room just saved, as the library has it now (with its detailed 3D once that pass is done).
    var savedScan: SavedScan? {
        guard case let .done(saved) = phase else { return nil }
        return library.scans.first { $0.id == saved.id } ?? saved
    }

    /// The saved room's walls don't close round it: a corner, or a room with a side still missing.
    var savedLooksIncomplete: Bool {
        guard phase.isDone, let outline else { return false }
        // RoomPlan's processed room can differ from the live one (a session went from 6 walls, closed,
        // to 9 with two loose ends at a closet), and the warning then pushed "Scan again" at a room
        // that was fine. Closed when Done was tapped counts.
        return !outline.closed && !closedAtDone
    }
    private var closedAtDone = false

    private func pump() {
        guard !sending, phase == .scanning, let room = latest else { return }
        let wait = Self.liveInterval - Date().timeIntervalSince(lastSent)
        if wait > 0 {
            sending = true
            Task {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                sending = false
                pump()
            }
            return
        }
        latest = nil
        sending = true
        lastSent = Date()
        Task {
            do {
                // A room's JSON runs to hundreds of kilobytes: encode it away from the main thread,
                // which is drawing the camera.
                let body = try await Task.detached(priority: .utility) { try JSONEncoder().encode(room) }.value
                try await send(body, live: true)
                serverStatus = "Live: sending as you scan"  // no clock: it changed every couple of seconds
            } catch {
                serverStatus = "Live update failed: \(error.localizedDescription)"
            }
            sending = false
            pump()
        }
    }

    private func send(_ body: Data, live: Bool) async throws {
        guard let client else { return }
        if let id = serverScanID {
            let rename = renamed ? name : nil
            try await client.update(id, body, live: live, name: rename)
            if let rename, rename == name { renamed = false }  // unless renamed again meanwhile
        } else {
            renamed = false
            serverScanID = try await client.create(body, name: name, live: live)
        }
    }

    // MARK: final

    private func finished(_ result: Result<CapturedRoom, Error>) {
        guard phase != .cancelled else { return }
        switch result {
        case let .failure(error):
            recorder?.event("error", ["where": "RoomPlan", "message": error.localizedDescription])
            phase = .failed(error.localizedDescription)
        case let .success(room):
            recorder?.event("processed", [:])  // RoomPlan's part of "Processing" ends here
            counts = Counts(room)
            setOutline(room)
            Task { await saveAndSend(room) }
        }
    }

    private func saveAndSend(_ scanned: CapturedRoom) async {
        var room = scanned
        let body: Data
        var saved: SavedScan
        do {
            var data = try await Task.detached(priority: .userInitiated) { try JSONEncoder().encode(scanned) }.value
            // Units RoomPlan left floating that the mesh shows standing on the floor are taken down to it,
            // before anything reads the room (the same tall shelving came out floating in one scan and not
            // the next). Only with the mesh in the room's own coordinates.
            if controller.sharedMeshUsed, let mesh = controller.roomMesh {
                let (grounded, changed) = await Task.detached(priority: .userInitiated) { UnitsFromMesh.ground(data, mesh: mesh) }.value
                if !changed.isEmpty, let r = try? JSONDecoder().decode(CapturedRoom.self, from: grounded) {
                    data = grounded
                    room = r
                    recorder?.event("grounded", ["units": changed.map { $0 + 1 }])
                }
            }
            body = data
            saved = try library.save(room: room, json: body, name: name, homeID: homeID, photos: photos,
                                     frames: controller.keyframes)
        } catch {
            phase = .failed("Couldn't save the scan: \(error.localizedDescription)")
            return
        }
        recorder?.event("saved", [:])
        // ARKit's world map, for placing follow-ups in this room later (it usually arrives within a
        // second of Done, well before RoomPlan has finished processing; wait briefly if not).
        for _ in 0..<20 where controller.worldMap == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        if let map = controller.worldMap {
            library.saveWorldMap(map.data, toRoom: map.toRoom, for: saved)
            recorder?.event("world map", ["bytes": map.data.count])
        }
        // The LiDAR mesh, if RoomPlan's session had one (and how much it saw either way).
        saved.roomPlanMeshTriangles = controller.meshTrianglesSeen
        saved.feedbackSession = recorder?.sessionID  // shown with the scan in the library
        library.update(saved)
        if let mesh = controller.roomMesh { library.addMesh(mesh, fit: !controller.sharedMeshUsed, to: saved) }
        saved = library.scans.first { $0.id == saved.id } ?? saved
        checklist = buildChecklist(saved)
        roomsSaved += 1
        phase = .done(saved)
        // The upload goes on behind the saved room: a session sat 47 s on "Sending…" before it timed out,
        // with the room saved on the phone all along. Detailing and the next room don't need it.
        if client != nil {
            let id = saved.id
            Task {
                while sending { try? await Task.sleep(nanoseconds: 100_000_000) }  // let a live send land first
                sending = true  // a next room's live sends wait for this one
                serverStatus = "Sending to the server…"
                let began = Date()
                var error: String?
                do { try await send(body, live: false) } catch let e { error = e.localizedDescription }
                let sentAs = serverScanID
                sending = false
                // Moved on to a next room meanwhile: it gets its own id on the server, not this room's.
                if !phase.isDone { serverScanID = nil; pump() }
                recorder?.event(error == nil ? "sent" : "send failed",
                                ["seconds": (Date().timeIntervalSince(began) * 10).rounded() / 10, "bytes": body.count]
                                    .merging(error.map { ["error": $0] } ?? [:]) { a, _ in a })
                if var s = library.scans.first(where: { $0.id == id }) {
                    s.serverScanID = error == nil ? sentAs : s.serverScanID
                    s.uploadError = error
                    library.update(s)
                }
                // Only while it's still about this room (the next one has its own status).
                if case let .done(now) = phase, now.id == id, !meshPassRunning {
                    serverStatus = error.map { "Saved here; sending failed: \($0)" } ?? "Sent to the server."
                }
            }
        }
        // The wall elevations come after the room shows as saved: a feedback session spent 28 s on
        // "Processing" for them, with the caption blaming RoomPlan. The upload doesn't need them.
        if !controller.keyframes.isEmpty { await makeElevations(saved, room: room) }
    }

    private func makeElevations(_ saved: SavedScan, room: CapturedRoom) async {
        elevationNote = "Drawing the walls from your photos…"
        await library.addElevations(saved, room: room) { done, total in
            Task { @MainActor [weak self] in
                self?.elevationNote = "Drawing the walls from your photos: \(done) of \(total)…"
            }
        }
        elevationNote = nil
        // Storage fronts come with the elevations: the checklist knows more now, if it's still this room's.
        guard case let .done(now) = phase, now.id == saved.id, !meshPassRunning else { return }
        checklist = buildChecklist(library.scans.first { $0.id == saved.id } ?? saved)
    }
}
