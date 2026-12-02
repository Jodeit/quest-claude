import ARKit
import AVKit
import CoreImage
import RoomPlan
import SwiftUI
import UIKit

/// Apple's RoomCaptureView (the live scanning UI, coaching and the processed 3D result), with
/// hooks out: every interim model RoomPlan builds while scanning, the final processed room, and the
/// hardware shutter (Camera Control or a volume button). While scanning it also keeps keyframes:
/// still, sharp-ish frames from new viewpoints, for wall elevations.
final class RoomCaptureController: UIViewController, RoomCaptureViewDelegate, RoomCaptureSessionDelegate {
    var onLiveUpdate: ((CapturedRoom) -> Void)?
    var onFinished: ((Result<CapturedRoom, Error>) -> Void)?
    var onShutter: (() -> Void)?
    var onCoverage: ((CoverageSnapshot) -> Void)?
    var onHint: ((String?) -> Void)?
    /// The photo-real pass's stop of the moment (nil when not at one), for the ring.
    var onStop: ((StopProgress?) -> Void)?
    private var hints = CaptureHints()
    private var look: CaptureHints.Look?
    private var lookTime = Date.distantPast
    private var lookBusy = false
    private var blurrySkipTimes: [Date] = []

    /// The frames kept so far: what's described, and the JPEG.
    private(set) var keyframes: [(Keyframe, Data)] = [] {
        didSet { frameInfo = keyframes.map { $0.0 } }
    }
    /// Just the descriptions, kept up as frames come and go: the hint and coverage ticks read them
    /// several times a second, and frames change far less often.
    private var frameInfo: [Keyframe] = []
    private static let maxKeyframes = 150
    private static let keyframeWidth: CGFloat = 960
    /// The photo-real pass keeps bigger frames: they paint the mesh, close up.
    private static let meshFrameWidth: CGFloat = 1920
    /// Most photo-real frames kept in the end (the sharpest per stop and 15-degree heading).
    private static let meshFrameBudget = 120
    /// Standing-spot detection and spin guidance for the photo-real pass.
    private var stops = StopTracker()
    private var lastPollTime: TimeInterval = 0
    /// Recent frames' sharpness, to judge a new one against.
    private var recentSharpness: [Float] = []
    private(set) var blurryFramesSkipped = 0
    private var pollTask: Task<Void, Never>?
    private var lastPoll: simd_float4x4?
    private var lastKey: simd_float4x4?
    private var encoding = false
    private var latestRoom: CapturedRoom?
    private var lastCoverage = Date.distantPast
    private var computingCoverage = false
    /// The wall the coverage hint is about, kept until it turns green (Coverage.target).
    private var coverageTarget: UUID?
    /// The hint's wall, its best coverage so far and since when (noteTargetProgress).
    private var targetProgress: (key: UUID, best: Float, since: Date)?
    /// Walls the hint stopped sending the person to (no better for 20 s).
    private var gaveUpOn = Set<UUID>()
    private var lastTriangleCount: TimeInterval = 0

    private var captureView: RoomCaptureView!
    private var overlay: CoverageOverlay!

    /// The gray wash over walls not covered yet is off everywhere: the quick pass has RoomPlan's own white
    /// wall outlines (all it needs, the owner found), and the detail and detailed 3D passes have the
    /// mesh's blue polygons, which show what's been captured already as they build. The map and the
    /// hints still say where coverage is thin.
    private func updateGray() {
        overlay?.isHidden = true
    }
    private var running = false
    private let ciContext = CIContext()

    /// Most LiDAR mesh triangles seen in the session during the RoomPlan scan (does RoomPlan
    /// reconstruct a mesh we can use? this answers it), and the mesh taken as the scan ended.
    private(set) var meshTrianglesSeen = 0
    private(set) var roomMesh: LiDARMesh?
    /// ARKit's world map as the room's scan ended (archived), with the transform from its coordinates to
    /// the room's: what a later visit or a follow-up after the app was closed relocalizes against, so
    /// whatever it captures lands in its place on this room's plan. Nil until ARKit hands it over.
    private(set) var worldMap: (data: Data, toRoom: simd_float4x4)?
    /// Detailing one unit, in the photo-real pass's camera (it gives the LiDAR mesh that confirms
    /// shelves, and keeps frames in the room's coordinates): the unit, and how far through it.
    var detailTarget: DetailTarget? {
        didSet {
            guard detailTarget != oldValue else { return }
            detailGuide = detailTarget.map { DetailGuide(target: $0, holding: detailHolding) }
            detailHolding = false
            updateGray()
            detailOverlay.target = detailTarget
            if detailTarget == nil { detailOverlay.stop() } else { detailOverlay.start() }
        }
    }
    /// The target outlined in the camera view, or an arrow toward it.
    private let detailOverlay = DetailOverlay()
    /// Walls' and units' sizes over the camera, when the person turns Sizes on.
    private let sizesOverlay = SizesOverlay()
    var showSizes = false {
        didSet {
            detailOverlay.showSizes = showSizes
            syncSizes()
        }
    }
    /// The spots added by hand, sized with the rest in the photo-real pass.
    var sizeSpots: [AddedSpot] = [] { didSet { sized = nil; syncSizes() } }
    /// RoomPlan's updates so far, and what the overlay's items were made from.
    private var roomUpdates = 0
    private var sized: (updates: Int, meshPass: Bool)?

    /// Four times a second while the camera's live: what the sizes overlay shows, and where.
    private func syncSizes() {
        let live = running || meshPass
        sizesOverlay.running = showSizes && live
        guard showSizes, live else { return }
        sizesOverlay.roomToSession = meshPass ? meshJump?.inverse : sessionToRoom.inverse
        if sized?.updates != roomUpdates || sized?.meshPass != meshPass {
            sized = (roomUpdates, meshPass)
            sizesOverlay.items = SizesOverlay.items(room: latestRoom, added: meshPass ? sizeSpots : [])
        }
    }
    /// Adding a spot RoomPlan missed, by tracing it: the person runs the crosshair along its front edge
    /// and taps Add point at one end, at each corner and at the other end. Where the LiDAR's raycast meets
    /// the edge gives the points, in room coordinates; each straight run becomes a spot (a closet shelf
    /// wrapping three walls is three). RoomPlan has no way to add or trace an object, so this is ARKit's.
    /// (Two end marks only fitted a straight shelf: "needs to be more dynamic than just an end to end".)
    var placingSpot = false {
        didSet {
            trace = []
            aim = nil
            tracing = false
            updateGray()
            if placingSpot { detailOverlay.start() } else if detailTarget == nil { detailOverlay.stop() }
            syncTrace()
        }
    }
    /// What the shelf finder needs of the room: its walls' directions, floor and ceiling heights.
    var wallAxes: [SIMD3<Float>] = []
    var floorY: Float = 0
    var ceilingY: Float?
    /// The points traced so far (room coordinates), with where the camera stood for each (its front faces there).
    private var trace: [(p: SIMD3<Float>, cam: SIMD3<Float>)] = []
    /// Where the crosshair meets a surface now: the line from the last point runs to it.
    private var aim: SIMD3<Float>?
    private var lastAimTime: TimeInterval = 0
    /// Finishing: the mesh being read for the segments' depths.
    private var tracing = false
    /// The trace's points, its length in metres: for the buttons and the card.
    var onTrace: ((_ points: Int, _ length: Float) -> Void)?

    struct PlacedSpot {
        var front: SIMD3<Float>, normal: SIMD3<Float>, width: Float, height: Float, depth: Float
        var boards: [Float]?  // the shelf boards the LiDAR mesh confirmed (nil: only traced, its depth a guess)
    }
    var onSpotsPlaced: (([PlacedSpot]) -> Void)?
    /// The next detail target starts at its tilt (set just before a spot added here becomes the target).
    var detailHolding = false
    private var lastLook = SIMD2<Float>(0, -1)

    private func syncTrace() {
        detailOverlay.trace = trace.map(\.p)
        detailOverlay.aim = placingSpot && !tracing ? aim : nil
        var length: Float = 0
        for i in trace.indices.dropFirst() { length += simd_distance(trace[i - 1].p, trace[i].p) }
        onTrace?(trace.count, length)
    }

    private func placeStep(_ frame: ARFrame, jump: simd_float4x4) {
        let pose = jump * frame.camera.transform
        let look = -simd_make_float3(pose.columns.2)
        let flat = SIMD2(look.x, look.z)
        if simd_length(flat) > 1e-4 { lastLook = simd_normalize(flat) }
        if frame.timestamp - lastAimTime > 0.1 {  // the rubber band to the crosshair, ten times a second
            lastAimTime = frame.timestamp
            aim = hit(frame).map { simd_make_float3(jump * SIMD4($0, 1)) }
            syncTrace()
        }
        // A failed point's reason stays up a few seconds (it was replaced at once, so nothing said why).
        if let p = markProblem, frame.timestamp < p.until {
            onDetail?(.hold, p.text)
            return
        }
        if tracing {
            onDetail?(.hold, "Reading the shelf's depth from the 3D scan…")
        } else if trace.isEmpty {
            onDetail?(.hold, Self.firstMarkText)
        } else if trace.count == 1 {
            onDetail?(.hold, "Follow its front edge: tap Add point at each corner and at the far end.")
        } else {
            onDetail?(.hold, "Tap Add point at the next corner, or Finish if that's the end.")
        }
    }
    static let firstMarkText = "Aim the crosshair at one end of the shelf's front edge and tap Add point (for a cupboard: its top corner)."
    private var markProblem: (text: String, until: TimeInterval)?
    /// Why the last point wasn't taken, and how the last hit was found ("raycast" or "depth"): logged.
    private(set) var traceProblem: String?
    private(set) var lastHitBy: String?
    private func problem(_ text: String, _ frame: ARFrame) -> Bool {
        markProblem = (text, frame.timestamp + 3)
        traceProblem = text
        return false
    }

    /// Where the crosshair meets a surface, in the session's coordinates: ARKit's raycast, else the LiDAR's
    /// depth at the middle of the frame. Kneeling close to a low shelf, the raycast found nothing five
    /// times in a row (it wants a plane it can estimate; the box fronts there were too close and small).
    private func hit(_ frame: ARFrame) -> SIMD3<Float>? {
        let query = frame.raycastQuery(from: CGPoint(x: 0.5, y: 0.5), allowing: .estimatedPlane, alignment: .any)
        if let r = arSession.raycast(query).first {
            lastHitBy = "raycast"
            return simd_make_float3(r.worldTransform.columns.3)
        }
        guard let d = Self.centreDepth(frame) else { lastHitBy = nil; return nil }
        lastHitBy = "depth"
        // The depth is along the camera's axis; the screen's middle is the image's (the view crops it evenly).
        return simd_make_float3(frame.camera.transform * SIMD4(0, 0, -d, 1))
    }

    /// The LiDAR's depth at the frame's middle: the median of a 5 × 5 patch, where its confidence is good.
    private static func centreDepth(_ frame: ARFrame) -> Float? {
        guard let scene = frame.smoothedSceneDepth ?? frame.sceneDepth else { return nil }
        let map = scene.depthMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)
        var conf: (UnsafeMutableRawPointer, Int)?
        if let c = scene.confidenceMap {
            CVPixelBufferLockBaseAddress(c, .readOnly)
            if let b = CVPixelBufferGetBaseAddress(c) { conf = (b, CVPixelBufferGetBytesPerRow(c)) }
        }
        defer { if let c = scene.confidenceMap { CVPixelBufferUnlockBaseAddress(c, .readOnly) } }
        var values: [Float] = []
        for y in (h / 2 - 2)...(h / 2 + 2) {
            for x in (w / 2 - 2)...(w / 2 + 2) {
                if let (cb, crow) = conf, cb.load(fromByteOffset: y * crow + x, as: UInt8.self) < 1 { continue }
                let v = base.load(fromByteOffset: y * row + x * 4, as: Float32.self)
                if v.isFinite, v > 0.1, v < 5 { values.append(v) }
            }
        }
        guard values.count >= 5 else { return nil }
        return values.sorted()[values.count / 2]
    }

    /// The crosshair's point now, added to the trace. False, with the reason shown, if it didn't take.
    @discardableResult
    func addTracePoint() -> Bool {
        guard placingSpot, !tracing, let frame = arSession.currentFrame, let jump = meshJump else { return false }
        guard let h = hit(frame) else {
            return problem("Couldn't find a surface there. Hold the phone 30 cm or more from it, aim right at the edge "
                           + "and tap Add point again. If boxes hide the edge, trace along their fronts instead.", frame)
        }
        let p = simd_make_float3(jump * SIMD4(h, 1))
        let cam = simd_make_float3((jump * frame.camera.transform).columns.3)
        // Close up is fine (kneeling at a low shelf behind boxes): the LiDAR reads from about 15 cm.
        guard simd_distance(p, cam) > 0.12, simd_distance(p, cam) < 4 else {
            return problem("That's too close or too far: hold the phone 30 cm to 2 m from it and tap Add point again.", frame)
        }
        if let last = trace.last, simd_distance(SIMD2(p.x, p.z), SIMD2(last.p.x, last.p.z)) < 0.12,
           abs(p.y - last.p.y) < 0.25 {
            return problem("That's where the last point is: move along the edge first.", frame)
        }
        markProblem = nil
        traceProblem = nil
        trace.append((p, cam))
        syncTrace()
        return true
    }

    func undoTracePoint() {
        guard placingSpot, !tracing, !trace.isEmpty else { return }
        trace.removeLast()
        markProblem = nil
        syncTrace()
    }

    /// The trace as spots: two points far apart in height are a cupboard's opposite corners; otherwise each
    /// straight run of the edge is a shelf, the space 35 cm above it, as deep as the mesh shows it.
    func finishTrace() {
        guard placingSpot, !tracing, trace.count >= 2, let jump = meshJump else { return }
        let pts = trace
        if pts.count == 2, abs(pts[0].p.y - pts[1].p.y) >= 0.25 {
            guard let s = Self.segment(pts[0], pts[1], height: abs(pts[0].p.y - pts[1].p.y), shelf: false) else { return }
            placingSpot = false
            onSpotsPlaced?([s])
            return
        }
        // Corners: where the edge turns more than 25 degrees; points along a straight run just steady it.
        var runs: [[(p: SIMD3<Float>, cam: SIMD3<Float>)]] = [[pts[0]]]
        for i in 1..<pts.count {
            runs[runs.count - 1].append(pts[i])
            guard i + 1 < pts.count else { break }
            let a = pts[i].p - pts[i - 1].p, b = pts[i + 1].p - pts[i].p
            let fa = simd_normalize(SIMD2(a.x, a.z) + 1e-6), fb = simd_normalize(SIMD2(b.x, b.z) + 1e-6)
            if simd_dot(fa, fb) < cos(25 * Float.pi / 180) { runs.append([pts[i]]) }
        }
        let segments = runs.compactMap { r in Self.segment(r.first!, r.last!, height: 0.35, shelf: true, along: r.map(\.p)) }
        guard !segments.isEmpty else {
            markProblem = ("Those points are too close together: trace at least 15 cm of edge.", (arSession.currentFrame?.timestamp ?? 0) + 3)
            return
        }
        tracing = true
        syncTrace()
        let anchors = LiDARMesh.meshAnchors(arSession)
        let axes = wallAxes, floor = floorY, ceiling = ceilingY
        Task { @MainActor [weak self] in
            let placed = await Task.detached(priority: .userInitiated) { () -> [PlacedSpot] in
                guard var mesh = LiDARMesh.harvest(anchors: anchors) else { return segments }
                mesh.apply(jump)
                return segments.map { Self.confirm($0, mesh: mesh, axes: axes, floorY: floor, ceilingY: ceiling) }
            }.value
            guard let self, self.placingSpot, self.tracing else { return }
            self.placingSpot = false
            self.onSpotsPlaced?(placed)
        }
    }

    /// One straight run of the edge, from its two ends: its front faces where the camera stood.
    nonisolated private static func segment(_ a: (p: SIMD3<Float>, cam: SIMD3<Float>), _ b: (p: SIMD3<Float>, cam: SIMD3<Float>),
                                            height: Float, shelf: Bool, along points: [SIMD3<Float>] = []) -> PlacedSpot? {
        var span = SIMD3<Float>(b.p.x - a.p.x, 0, b.p.z - a.p.z)
        let width = simd_length(span)
        guard width > 0.15 else { return nil }
        span /= width
        var normal = SIMD3<Float>(-span.z, 0, span.x)
        let mid = (a.p + b.p) / 2
        if simd_dot(normal, (a.cam + b.cam) / 2 - mid) < 0 { normal = -normal }
        var front = mid
        // The edge's height: the points' (a shelf's edge, give or take); its front, the nearest point's plane.
        let all = points.isEmpty ? [a.p, b.p] : points
        if shelf { front.y = all.map(\.y).reduce(0, +) / Float(all.count) + height / 2 }
        front += normal * ((all.map { simd_dot($0, normal) }.max() ?? simd_dot(mid, normal)) - simd_dot(front, normal))
        return PlacedSpot(front: front, normal: normal, width: width, height: height, depth: 0.4, boards: nil)
    }

    /// Depth, boards and the board's exact height from the LiDAR mesh, where the shelf finder agrees with the
    /// traced run (same facing, its front within 15 cm).
    nonisolated private static func confirm(_ s: PlacedSpot, mesh: LiDARMesh, axes: [SIMD3<Float>], floorY: Float,
                                            ceilingY: Float?) -> PlacedSpot {
        let edge = s.front - SIMD3(0, s.height / 2, 0)
        guard let u = ShelfFinder.find(positions: mesh.positions, faces: mesh.faces, point: edge + SIMD3(0, 0.05, 0),
                                       look: -s.normal, wallAxes: axes, floorY: floorY, ceilingY: ceilingY),
              simd_dot(u.normal, s.normal) > 0.9, abs(simd_dot(u.front - s.front, s.normal)) < 0.15 else { return s }
        var out = s
        out.depth = u.depth
        out.front += s.normal * simd_dot(u.front - s.front, s.normal)
        if let board = u.boards.min(by: { abs($0 - edge.y) < abs($1 - edge.y) }), abs(board - edge.y) < 0.15 {
            out.front.y = board + s.height / 2
        }
        let bottom = out.front.y - s.height / 2
        out.boards = u.boards.filter { $0 > bottom - 0.05 && $0 < bottom + s.height + 0.05 }
        return out
    }
    private var detailGuide: DetailGuide?
    /// The unit being detailed has its front captured (it's at the tilt step, or done).
    var detailHeld: Bool { detailGuide?.isHeld ?? false }
    var onDetail: ((DetailGuide.Step, String) -> Void)?
    /// The photo-real pass: ARKit's own mesh reconstruction after RoomPlan, in the same session.
    private(set) var meshPass = false
    private var meshView: MeshPassView?
    /// Starting ARKit's mesh mode moves the world origin (on a real scan, 3.5 m sideways). The
    /// phone's pose just before and just after gives the move back to RoomPlan's coordinates.
    private var preSwitchPose: simd_float4x4?
    private var switchTime: TimeInterval = 0
    private var meshJump: simd_float4x4?
    /// From the AR session's current world to the room's (RoomPlan's) coordinates: identity until a
    /// photo-real pass has moved the origin, then that pass's jump. A second pass measures its own
    /// jump from a pose already in room coordinates, so its frames land in the room too.
    private var sessionToRoom = matrix_identity_float4x4
    private var arSession: ARSession { captureView.captureSession.arSession }

    override func viewDidLoad() {
        super.viewDidLoad()
        // RoomPlan on a session of our own (iOS 17; its bugs with one were fixed in iOS 18), so the LiDAR
        // mesh can build during the room's scan, in the room's coordinates (see meshDuringScan).
        captureView = RoomCaptureView(frame: view.bounds, arSession: ARSession())
        captureView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        captureView.delegate = self
        captureView.captureSession.delegate = self
        view.addSubview(captureView)
        overlay = CoverageOverlay(frame: view.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.session = captureView.captureSession.arSession
        overlay.isHidden = true  // see updateGray
        view.addSubview(overlay)
        detailOverlay.frame = view.bounds
        detailOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        detailOverlay.session = captureView.captureSession.arSession
        view.addSubview(detailOverlay)
        sizesOverlay.frame = view.bounds
        sizesOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        sizesOverlay.session = captureView.captureSession.arSession
        view.insertSubview(sizesOverlay, belowSubview: detailOverlay)
        // Camera Control and the volume buttons as a shutter. iOS may only send these to apps that
        // run their own camera session; RoomPlan runs it for us, so this is best effort.
        if #available(iOS 17.2, *) {
            let shutter = AVCaptureEventInteraction { [weak self] event in
                if event.phase == .ended { self?.onShutter?() }
            }
            view.addInteraction(shutter)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        start()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if running {
            captureView.captureSession.stop()
            running = false
        }
        captureView.captureSession.arSession.pause()  // it's kept running between rooms
        stopKeyframes()
    }

    func start() {
        guard !running else { return }
        meshPaused = false  // RoomPlan runs its own configuration
        sharedMesh = false
        sharedTried = false
        sharedSince = ProcessInfo.processInfo.systemUptime
        captureView.captureSession.run(configuration: RoomCaptureSession.Configuration())
        running = true
        overlay.start()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.meshDuringScan()
                self?.pollKeyframe()
                self?.updateCoverage()
                self?.updateHint()
                if let self, ProcessInfo.processInfo.systemUptime - self.lastTriangleCount > 1 {
                    // Once a second is plenty for a high-water mark.
                    self.lastTriangleCount = ProcessInfo.processInfo.systemUptime
                    self.meshTrianglesSeen = Swift.max(self.meshTrianglesSeen, LiDARMesh.triangles(in: self.arSession))
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// Stop scanning; RoomPlan then processes the room and calls captureView(didPresent:error:).
    /// The camera session keeps running, so a next room continues in the same coordinates.
    func finish() {
        guard running else { return }
        roomMesh = LiDARMesh.harvest(arSession)
        worldMap = nil
        let toRoom = sessionToRoom
        arSession.getCurrentWorldMap { [weak self] map, _ in
            guard let map, let data = try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true) else { return }
            Task { @MainActor in self?.worldMap = (data, toRoom) }
        }
        captureView.captureSession.stop(pauseARSession: false)
        running = false
        stopKeyframes()
        syncSizes()
    }

    /// Scan another room in the same camera session: the rooms come out in one coordinate system,
    /// so they can be drawn together.
    func startNextRoom() {
        guard !running else { return }
        keyframes = []
        roomMesh = nil
        meshTrianglesSeen = 0
        latestRoom = nil
        lastKey = nil
        lastPoll = nil
        coverageTarget = nil
        targetProgress = nil
        gaveUpOn = []
        stops.reset()
        sessionToRoom = matrix_identity_float4x4  // the next room is in whatever coordinates RoomPlan gives it
        start()
    }

    /// After a room is saved: run ARKit's mesh reconstruction in the same session (so the mesh lines
    /// up with the room) and show it building over the camera, keeping frames as before. False if
    /// the device can't reconstruct a mesh.
    func startMeshPass() -> Bool {
        guard !running, !meshPass, ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) else { return false }
        if !meshPaused, sharedMesh, (arSession.configuration as? ARWorldTrackingConfiguration)?.sceneReconstruction == .mesh {
            // The room's scan was meshing all along, on this session, in the room's coordinates: nothing to
            // switch, and the mesh so far is there already. A fit of the mesh to the walls checks it.
            meshJump = sessionToRoom
            fitsLeft = 0
            fitChecked = false
            exactAlignment = true
            freshRound = false
            onAligned?("shared", 0, 0)
        } else if meshPaused, worldMap == nil, let config = arSession.configuration {
            // The last round's session, paused: the same configuration again keeps its origin and the
            // mesh built so far (turning meshing off between rounds threw the mesh away, so each round
            // started bare: "didn't seem to show the mesh", and every switch re-measured the room's place).
            meshPaused = false
            freshRound = false
            meshJump = sessionToRoom
            arSession.run(config)
        } else if let saved = worldMap,
                  let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: saved.data) {
            // The switch relocalized against the room's own world map (saved when the room was done): ARKit
            // then puts the session back in the map's coordinates, which the room's are a known jump from.
            // Measuring the switch instead (the phone's pose, a marker) was off by up to 27 degrees.
            // Also a later round after a pause: resuming the paused session put its rounds up to 1.4 m and
            // 50 cm off (a shelf traced on the right wall came out outside the room: "kind of a mess again
            // with the added shelf on the right"); ARKit didn't find its place again, it just carried on.
            let config = ARWorldTrackingConfiguration()
            config.sceneReconstruction = .mesh
            for depth in [ARConfiguration.FrameSemantics.sceneDepth, .smoothedSceneDepth]
            where ARWorldTrackingConfiguration.supportsFrameSemantics(depth) { config.frameSemantics.insert(depth) }
            config.initialWorldMap = map
            relocalizeTo = saved.toRoom
            freshRound = true
            meshPaused = false
            exactAlignment = true
            switchTime = ProcessInfo.processInfo.systemUptime
            switchMarker = nil
            preSwitchPose = nil
            meshJump = nil
            fitsLeft = 0
            fitChecked = false
            arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
        } else {
            let config = ARWorldTrackingConfiguration()
            config.sceneReconstruction = .mesh
            relocalizeTo = nil
            exactAlignment = false
            freshRound = false
            preSwitchPose = arSession.currentFrame.map { sessionToRoom * $0.camera.transform }
            // A marker left where the phone is: ARKit keeps anchors where they are in the room, so where it
            // has the marker after the switch gives the switch's move exactly. (From the phone's pose either
            // side of the switch it was off by up to 8 degrees, and fitting the mesh to the walls as it
            // built to make up for it jumped about in a cluttered closet: "all kinds of alignment issues".)
            switchMarker = arSession.currentFrame.map { frame in
                let a = ARAnchor(name: "roomscan.switch", transform: frame.camera.transform)
                arSession.add(anchor: a)
                return (a.identifier, sessionToRoom * a.transform)
            }
            switchTime = ProcessInfo.processInfo.systemUptime
            meshJump = nil
            fitsLeft = 0
            fitChecked = false
            arSession.run(config)
        }
        let v = MeshPassView(session: arSession)
        v.frame = view.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(v, belowSubview: overlay)
        meshView = v
        meshPass = true
        updateGray()
        lastKey = nil
        lastPoll = nil
        coverageTarget = nil  // the mesh's weak walls aren't the photos' weak walls
        stops.endStop()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.pollKeyframe()
                self?.updateHint()
                self?.updateCoverage()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        overlay.start()  // gray where the 3D scan hasn't reached yet
        return true
    }

    /// Ends the photo-real pass: the mesh, joined in world coordinates.
    func finishMeshPass() -> LiDARMesh? {
        guard meshPass else { return nil }
        detailTarget = nil
        placingSpot = false
        var mesh = LiDARMesh.harvest(arSession)
        if let jump = meshJump {
            mesh?.apply(jump)
            sessionToRoom = jump
        }
        meshPass = false
        updateGray()
        pollTask?.cancel()
        pollTask = nil
        overlay.stop()
        meshView?.removeFromSuperview()
        meshView = nil
        stops.endStop()
        onStop?(nil)
        pruneMeshFrames()
        // Paused, not left meshing: running, it kept the GPU busy behind the saved screen and the 3D view
        // ("the 3d view is still super choppy"). The next round relocalizes on the world map taken here
        // (all this round has seen, in the room's coordinates through the jump), so the pause can't move
        // it; a next room's scan starts RoomPlan on the session, which picks up from the same place.
        meshPaused = true
        if let jump = meshJump {
            arSession.getCurrentWorldMap { [weak self] map, _ in
                let data = map.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
                Task { @MainActor in
                    guard let self else { return }
                    if let data { self.worldMap = (data, jump) }
                    if self.meshPaused { self.arSession.pause() }
                }
            }
        } else {
            arSession.pause()
        }
        syncSizes()
        return mesh
    }

    /// The photo-real pass's session is paused between rounds (see finishMeshPass).
    private var meshPaused = false
    /// This round relocalized afresh on the world map: its mesh is only what it saw, to lay over the saved one.
    private(set) var freshRound = false
    private var switchMarker: (id: UUID, room: simd_float4x4)?
    /// After a switch onto the room's world map: the jump to take once ARKit has relocalized.
    private var relocalizeTo: simd_float4x4?
    /// How the switch was measured ("marker" or "pose"), and how far the two measures were apart.
    var onAligned: ((_ method: String, _ apart: Float, _ turned: Float) -> Void)?
    /// Fits of the mesh to RoomPlan's walls still to take into the alignment (one, after a switch measured
    /// from the pose), and whether the fit has been logged as a check of a marker's alignment.
    private var fitsLeft = 0
    private var fitChecked = false

    nonisolated static func difference(_ a: simd_float4x4, _ b: simd_float4x4) -> (moved: Float, turned: Float) {
        let d = a.inverse * b
        return (simd_length(simd_make_float3(d.columns.3)), abs(atan2(d.columns.2.x, d.columns.0.x)))
    }

    /// The camera off while the full-screen 3D view is up (it competed with it for the phone), and
    /// back on, with the same settings, when it closes.
    func pauseCamera() {
        guard !running, !meshPass, !meshPaused else { return }
        arSession.pause()
    }

    func resumeCamera() {
        guard !running, !meshPass, !meshPaused, let config = arSession.configuration else { return }
        arSession.run(config)
    }

    /// Over budget: keep the sharpest frame per stop and 15-degree heading (frames taken while
    /// walking are grouped by half-metre cell instead), then drop the blurriest until it fits.
    private func pruneMeshFrames() {
        let budget = Self.meshFrameBudget
        let mesh = keyframes.filter { $0.0.file.hasPrefix("M") }
        guard mesh.count > budget else { return }
        var best: [String: Int] = [:]  // group -> index into `mesh`
        for (i, item) in mesh.enumerated() {
            let k = item.0
            let p = k.pose
            let yaw = StopTracker.yawPitch(p).yaw
            let bucket = Int(floor((yaw + Float.pi) / (Float.pi / 12)))
            var group = "s\(k.stop ?? -1)h\(bucket)"
            if k.stop == nil {
                group += "x\(Int(floor(p.columns.3.x * 2)))z\(Int(floor(p.columns.3.z * 2)))"
            }
            if let j = best[group], (mesh[j].0.sharpness ?? 0) >= (k.sharpness ?? 0) { continue }
            best[group] = i
        }
        var kept = best.values.sorted()
        if kept.count > budget {
            kept.sort { (mesh[$0].0.sharpness ?? 0) > (mesh[$1].0.sharpness ?? 0) }
            kept = Array(kept.prefix(budget)).sorted()
        }
        let keepFiles = Set(kept.map { mesh[$0].0.file })
        keyframes = keyframes.filter { !$0.0.file.hasPrefix("M") || keepFiles.contains($0.0.file) }
    }

    /// The next free file name for a frame, so names stay unique after the photo-real pass drops some.
    private func nextFrameFile(prefix: String) -> String {
        var top = 0
        for item in keyframes where item.0.file.hasPrefix(prefix) {
            let digits = item.0.file.dropFirst(prefix.count).prefix(while: { $0.isNumber })
            top = Swift.max(top, Int(digits) ?? 0)
        }
        return prefix + String(format: "%03d.jpg", top + 1)
    }

    private func stopKeyframes() {
        pollTask?.cancel()
        pollTask = nil
        overlay?.stop()
    }

    // MARK: keyframes

    /// Four times a second: keep this frame if the phone isn't swinging fast (less blur) and it's a
    /// new view: moved 20 cm or turned 10 degrees since the last frame kept. (The first real scan
    /// kept only 21 frames with stricter limits, leaving gaps on the walls.)
    private func pollKeyframe() {
        guard running || meshPass, let frame = captureView.captureSession.arSession.currentFrame,
              case .normal = frame.camera.trackingState else { return }
        if meshPass, meshJump == nil, let toRoom = relocalizeTo {
            // Tracking is normal only once ARKit has found its place in the world map.
            meshJump = toRoom
            relocalizeTo = nil
            onAligned?("world map", Float(ProcessInfo.processInfo.systemUptime - switchTime), 0)
        }
        if meshPass, meshJump == nil {
            guard frame.timestamp > switchTime + 0.05, let pre = preSwitchPose else { return }
            let byPose = LiDARMesh.yawTranslation(pre * frame.camera.transform.inverse)
            var method = "pose"
            if let m = switchMarker, let a = frame.anchors.first(where: { $0.identifier == m.id }) {
                let byMarker = LiDARMesh.yawTranslation(m.room * a.transform.inverse)
                let (moved, turned) = Self.difference(byMarker, byPose)
                // Far from the pose's estimate, the marker didn't stay put (ARKit started its map afresh).
                if moved < 0.5, turned < 0.26 {
                    meshJump = byMarker
                    method = "marker"
                }
                onAligned?(method, moved, turned)
            } else if frame.timestamp < switchTime + 1 {
                return  // the marker may come with a later frame
            } else {
                onAligned?(method, 0, 0)
            }
            if method == "pose" {
                meshJump = byPose
                fitsLeft = 1  // the mesh fitted to the walls once, when there's enough of it, makes up for it
            }
            if let m = switchMarker, let a = frame.anchors.first(where: { $0.identifier == m.id }) { arSession.remove(anchor: a) }
            switchMarker = nil
        }
        // Measured above whatever the frame count: with frames full, the alignment was never set.
        guard !encoding, keyframes.count < Self.maxKeyframes + (meshPass ? 150 : 0) else { return }
        let pose = meshPass ? (meshJump ?? matrix_identity_float4x4) * frame.camera.transform : frame.camera.transform
        let previous = lastPoll
        let previousTime = lastPollTime
        lastPoll = pose
        lastPollTime = frame.timestamp
        if meshPass {
            // Photo-real pass: a slow spin on the spot is wanted, so judge the turn as a rate
            // (skip above 0.9 rad/s), not as a fixed step between polls.
            let dt = Float(frame.timestamp - previousTime)
            guard let previous, dt > 0.05, Self.turn(previous, pose) / dt < 0.9,
                  simd_distance(previous.columns.3, pose.columns.3) < 0.06 else { return }
        } else {
            guard let previous, Self.turn(previous, pose) < 0.07,
                  simd_distance(previous.columns.3, pose.columns.3) < 0.06 else { return }
        }
        if let k = lastKey, simd_distance(k.columns.3, pose.columns.3) < 0.2, Self.turn(k, pose) < 0.17 { return }
        lastKey = pose

        let buffer = frame.capturedImage
        let fullW = CGFloat(CVPixelBufferGetWidth(buffer)), fullH = CGFloat(CVPixelBufferGetHeight(buffer))
        let scale = (meshPass ? Self.meshFrameWidth : Self.keyframeWidth) / fullW
        let k = frame.camera.intrinsics
        var key = Keyframe(file: nextFrameFile(prefix: meshPass ? "M" : "F"), transform: pose.packed,
                           fx: k.columns.0.x * Float(scale), fy: k.columns.1.y * Float(scale),
                           cx: k.columns.2.x * Float(scale), cy: k.columns.2.y * Float(scale),
                           width: Int((fullW * scale).rounded()), height: Int((fullH * scale).rounded()))
        if meshPass, stops.inStop { key.stop = stops.stopId }
        let frameKey = key
        let context = ciContext
        encoding = true
        let previousKey = lastKey
        Task {
            let result: (Data?, Float) = await Task.detached(priority: .utility) {
                let source = CIImage(cvPixelBuffer: buffer)
                let sharp = Self.sharpness(source, context: context)
                let image = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
                return (context.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                   options: [quality: 0.8]), sharp)
            }.value
            // Skip a frame much blurrier than the ones just before it (motion blur, focus hunting);
            // the next steady moment from about here gets another chance.
            let sorted = recentSharpness.sorted()
            let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            recentSharpness.append(result.1)
            if recentSharpness.count > 30 { recentSharpness.removeFirst() }
            if sorted.count >= 5, result.1 < 0.45 * median {
                blurryFramesSkipped += 1
                blurrySkipTimes.append(Date())
                lastKey = previousKey
            } else if let jpeg = result.0 {
                var k = frameKey
                k.sharpness = result.1
                keyframes.append((k, jpeg))
            }
            encoding = false
        }
    }

    /// Four times a second: the most useful thing to tell the person scanning (see CaptureHints).
    private func updateHint() {
        syncSizes()
        guard running || meshPass, let frame = arSession.currentFrame else { return }
        if !lookBusy, Date().timeIntervalSince(lookTime) > 1 {
            lookBusy = true
            lookTime = Date()
            let buffer = frame.capturedImage, context = ciContext
            Task {
                let l = await Task.detached(priority: .utility) { CaptureHints.look(buffer, context: context) }.value
                look = l
                lookBusy = false
            }
        }
        blurrySkipTimes.removeAll { Date().timeIntervalSince($0) > 4 }
        var stopHint: String? = nil
        let detailing = meshPass && (detailGuide != nil || placingSpot)
        if meshPass {
            // In room coordinates, so a spot revisited in a later pass keeps its stop id.
            if detailing { detailOverlay.roomToSession = meshJump?.inverse }
            if case .normal = frame.camera.trackingState, let jump = meshJump {
                let pose = jump * frame.camera.transform
                stops.update(pose: pose, time: frame.timestamp)
                if placingSpot { placeStep(frame, jump: jump) }
                if var guide = detailGuide {
                    let step = guide.update(pose: pose, time: frame.timestamp)
                    detailGuide = guide
                    onDetail?(step, guide.text(step))
                }
            }
            // Detailing a unit has its own steps; the spots and their ring belong to the whole-room pass.
            if !detailing { stopHint = stops.message(time: frame.timestamp) }
        }
        onStop?(meshPass && !detailing ? stops.progress : nil)
        let text = hints.hint(frame: frame, look: look, blurrySkipsRecently: blurrySkipTimes.count,
                              // No storage close-up nudges in the quick pass: units are detailed after it.
                              room: nil, keyframes: frameInfo, meshPass: meshPass,
                              inStop: meshPass && stops.inStop && !detailing, stopHint: stopHint)
        onHint?(text)
    }

    /// About once a second: how well the kept frames cover each wall RoomPlan has found so far.
    private func updateCoverage() {
        if meshPass { updateMeshCoverage(); return }
        guard running, !computingCoverage, Date().timeIntervalSince(lastCoverage) > 1,
              let room = latestRoom, let pose = lastPoll else { return }
        computingCoverage = true
        lastCoverage = Date()
        let frames = frameInfo
        let target = coverageTarget
        let skip = gaveUpOn
        Task {
            let snapshot = await Task.detached(priority: .utility) {
                Coverage.compute(room: room, frames: frames, camera: pose, target: target, skip: skip)
            }.value
            computingCoverage = false
            if running {
                coverageTarget = snapshot.target
                noteTargetProgress(snapshot)
                overlay.snapshot = snapshot
                onCoverage?(snapshot)
            }
        }
    }

    /// Gives up on the hint's wall when it hasn't gained 3 points in 20 s: a feedback session had the
    /// hint send the person to one wall for 45 s while it crept from 73% to 77% (the rest of it hidden
    /// from anywhere they could stand). Done still counts it as weak.
    private func noteTargetProgress(_ snapshot: CoverageSnapshot) {
        guard let key = snapshot.target, let wall = snapshot.walls.first(where: { $0.key == key }) else {
            targetProgress = nil
            return
        }
        guard let p = targetProgress, p.key == key, wall.fraction < p.best + 0.03 else {
            targetProgress = (key, wall.fraction, Date())
            return
        }
        if Date().timeIntervalSince(p.since) > 20 {
            gaveUpOn.insert(key)
            coverageTarget = nil
            targetProgress = nil
        }
    }

    /// Every two seconds in the photo-real pass: how much of each wall the LiDAR mesh has reached, for the
    /// map, the gray overlay and the hint.
    private func updateMeshCoverage() {
        guard !computingCoverage, Date().timeIntervalSince(lastCoverage) > 2,
              let room = latestRoom, let pose = lastPoll, let jump = meshJump else { return }
        // Only the anchors are taken here; copying the mesh out of them (hundreds of thousands of
        // vertices) happens off the main thread, which also draws the camera.
        let anchors = LiDARMesh.meshAnchors(arSession)
        guard !anchors.isEmpty else { return }
        computingCoverage = true
        lastCoverage = Date()
        let frames = frameInfo
        let target = coverageTarget
        Task {
            let wantFit = fitsLeft > 0 || !fitChecked
            let minPoints = fitsLeft > 0 ? 3000 : 20000  // a check wants a good part of the room
            let result = await Task.detached(priority: .utility) { () -> (CoverageSnapshot, simd_float4x4?)? in
                // Undo the switch's jump, then fit the mesh onto RoomPlan's walls and floor, as the save
                // does: the jump, measured from the phone's pose either side of the switch, left a real
                // session's outlines and shelf finds 15-20 cm high and turned ("alignment for detailing
                // was off"). The fit goes back into the jump, so the outlines, marks and frames use it.
                guard var m = LiDARMesh.harvest(anchors: anchors) else { return nil }
                m.apply(jump)
                var fix: simd_float4x4? = nil
                if wantFit, m.positions.count > minPoints {
                    var copy = m
                    fix = copy.fit(to: room)
                }
                let floorY = room.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0
                let ceilingY = room.walls.map { $0.transform.columns.3.y + $0.dimensions.y / 2 }.max() ?? floorY + 2.4
                m.apply(LiDARMesh.rotationY(0, translation: SIMD3(0, m.levelOffset(floorY: floorY, ceilingY: ceilingY), 0)))
                // Every vertex and triangle: thinning the vertices to 120k (as this did) thinned them
                // more the bigger the mesh grew, so coverage fell as the person scanned more.
                let snapshot = Coverage.fromMesh(room: room, points: m.positions, faces: m.faces, frames: frames, camera: pose,
                                                 target: target)
                return (snapshot, fix)
            }.value
            computingCoverage = false
            if meshPass, let fix = result?.1, meshJump == jump { realign(fix) }  // once, or only logged
            if meshPass, let snapshot = result?.0 {
                coverageTarget = snapshot.target
                overlay.snapshot = snapshot
                onCoverage?(snapshot)
            }
        }
    }

    /// The live fit's correction, taken into the session-to-room jump when it's believable (a sparse or
    /// one-wall mesh can't pin the room down: past 10 degrees or 60 cm it's more likely a wrong match).
    var onRealign: ((_ moved: Float, _ turned: Float, _ applied: Bool) -> Void)?
    /// Taken only once after a switch measured from the pose: fitted every 2 s it kept moving the room by
    /// 10-35 cm and up to 8 degrees, back and forth (shelves and boxes by the walls pull the fit about).
    /// After a marker's switch it's only logged, as a check on the marker.
    private func realign(_ fix: simd_float4x4) {
        guard let jump = meshJump else { return }
        let moved = simd_length(simd_make_float3(fix.columns.3)), turned = abs(atan2(fix.columns.2.x, fix.columns.0.x))
        if fitsLeft > 0 {
            guard moved < 0.6, turned < 0.17 else { return }
            fitsLeft -= 1
            fitChecked = true
            meshJump = fix * jump
            onRealign?(moved, turned, true)
        } else if !fitChecked {
            fitChecked = true
            // Only logged. Taken once when 31 cm out, it moved a shared session's room off its shelves: the
            // outlines sat right on the high shelf before it and well above everything after (a closet's
            // shelves and boxes pull the fit about). The shared session and the world map are exact.
            onRealign?(moved, turned, false)
        }
    }

    /// Variance of the Laplacian on a 160-pixel-wide grayscale copy: a cheap measure of how much fine
    /// detail survived (the same measure roomscan uses to prefer sharp frames).
    nonisolated private static func sharpness(_ image: CIImage, context: CIContext) -> Float {
        let s = 160 / image.extent.width
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let w = Int(small.extent.width), h = Int(small.extent.height)
        guard w > 4, h > 4 else { return 0 }
        var gray = [UInt8](repeating: 0, count: w * h)
        context.render(small, toBitmap: &gray, rowBytes: w, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .L8, colorSpace: nil)
        var sum: Float = 0, sumSq: Float = 0, n: Float = 0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let c = Float(gray[y * w + x]) * 4
                let lap = c - Float(gray[y * w + x - 1]) - Float(gray[y * w + x + 1]) - Float(gray[(y - 1) * w + x])
                    - Float(gray[(y + 1) * w + x])
                sum += lap; sumSq += lap * lap; n += 1
            }
        }
        let mean = sum / n
        return sumSq / n - mean * mean
    }

    /// The angle between where two poses look, in radians.
    private static func turn(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let fa = -simd_make_float3(a.columns.2), fb = -simd_make_float3(b.columns.2)
        return acos(Swift.min(1, Swift.max(-1, simd_dot(simd_normalize(fa), simd_normalize(fb)))))
    }

    /// The camera's current frame as a JPEG, upright for how the phone is held, with the camera's
    /// pose in the scan's world frame. Nil when not scanning or before the first frame.
    func capturePhoto() async -> (jpeg: Data, pose: simd_float4x4)? {
        guard running, let frame = captureView.captureSession.arSession.currentFrame else { return nil }
        let pose = frame.camera.transform
        let buffer = frame.capturedImage
        let orientation = Self.imageOrientation(view.window?.windowScene?.interfaceOrientation ?? .portrait)
        let context = ciContext
        let jpeg: Data? = await Task.detached(priority: .userInitiated) {
            let image = CIImage(cvPixelBuffer: buffer).oriented(orientation)
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            return context.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              options: [quality: 0.8])
        }.value
        guard let jpeg else { return nil }
        return (jpeg, pose)
    }

    /// The camera sensor is landscape (home side right); turn its frames to match the screen.
    private static func imageOrientation(_ o: UIInterfaceOrientation) -> CGImagePropertyOrientation {
        switch o {
        case .landscapeRight: return .up
        case .landscapeLeft: return .down
        case .portraitUpsideDown: return .left
        default: return .right
        }
    }

    // MARK: RoomCaptureSessionDelegate

    /// The room's scan is meshing too (RoomPlan's configuration, with ARKit's mesh reconstruction added).
    private(set) var sharedMesh = false
    /// The room's scan meshed in its own coordinates: its mesh needs no fit (see ScanLibrary.addMesh).
    var sharedMeshUsed: Bool { sharedMesh }
    /// This round's mesh is in the room's coordinates exactly (shared session, or relocalized on the world
    /// map), so it isn't fitted to the walls when saved.
    private(set) var exactAlignment = false
    private var sharedTried = false
    private var sharedSince: TimeInterval = 0
    /// What RoomPlan ran on the session, and whether meshing was added: logged to see it work.
    var onSharedSession: (([String: Any]) -> Void)?

    func captureSession(_ session: RoomCaptureSession, didStartWith configuration: RoomCaptureSession.Configuration) {
        DispatchQueue.main.async { self.meshDuringScan() }
    }

    /// Adds mesh reconstruction to the configuration RoomPlan runs, keeping the rest as it set it: the mesh
    /// then builds while the room is scanned, so the detail pass needs no switch of configuration (each
    /// switch moved ARKit's origin, which the alignment then had to measure).
    private func meshDuringScan() {
        guard running, !sharedTried else { return }
        let config = arSession.configuration
        // RoomPlan hadn't run its configuration yet when it said it had started (a session logged "none"
        // at 1.2 s): tried four times a second, for up to 8 s.
        let waited = ProcessInfo.processInfo.systemUptime - sharedSince
        if config == nil, waited < 8 { return }
        sharedTried = true
        var info: [String: Any] = ["config": config.map { String(describing: type(of: $0)) } ?? "none",
                                   "waited": (waited * 10).rounded() / 10]
        if let world = config as? ARWorldTrackingConfiguration, ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh),
           let copy = world.copy() as? ARWorldTrackingConfiguration {
            info["meshing"] = world.sceneReconstruction == .mesh ? "already" : "added"
            info["depth"] = world.frameSemantics.contains(.sceneDepth)
            if world.sceneReconstruction != .mesh {
                copy.sceneReconstruction = .mesh
                arSession.run(copy)
            }
            sharedMesh = true
        } else {
            info["meshing"] = "unavailable"
        }
        onSharedSession?(info)
    }

    func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
        DispatchQueue.main.async {
            self.latestRoom = room
            self.roomUpdates += 1
            self.onLiveUpdate?(room)
        }
    }

    // MARK: RoomCaptureViewDelegate

    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool {
        true
    }

    func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
        DispatchQueue.main.async {
            if let error {
                self.onFinished?(.failure(error))
            } else {
                self.onFinished?(.success(processedResult))
            }
        }
    }
}

struct RoomCaptureRepresentable: UIViewControllerRepresentable {
    let controller: RoomCaptureController

    func makeUIViewController(context: Context) -> RoomCaptureController { controller }
    func updateUIViewController(_ controller: RoomCaptureController, context: Context) {}
}
