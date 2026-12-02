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
    /// Adding a spot RoomPlan missed, by two corners: the person aims the crosshair at its top-left corner
    /// and taps Mark, then its bottom-right. Where the LiDAR's raycast meets them gives its front's size
    /// and place in room coordinates. (Marking its middle alone left its size a guess, and its shelves
    /// were read from the wrong patch: "the divides were off".)
    var placingSpot = false { didSet { corners = []; clearProposal(); updateGray() } }
    /// What the shelf finder needs of the room: its walls' directions, floor and ceiling heights.
    var wallAxes: [SIMD3<Float>] = []
    var floorY: Float = 0
    var ceilingY: Float?
    /// The shelving the LiDAR mesh shows at the first mark, offered to the person (nil: none found).
    var onSpotProposal: ((ShelfFinder.Unit?) -> Void)?
    private(set) var proposal: ShelfFinder.Unit?

    /// After the first mark: the mesh asked what's there (off the main thread: a few hundred thousand
    /// triangles), and what it finds outlined in the camera view.
    private func proposeShelf(at p: SIMD3<Float>, jump: simd_float4x4) {
        let anchors = LiDARMesh.meshAnchors(arSession)
        let look = SIMD3<Float>(lastLook.x, 0, lastLook.y), axes = wallAxes, floor = floorY, ceiling = ceilingY
        Task { @MainActor [weak self] in
            let unit = await Task.detached(priority: .userInitiated) { () -> ShelfFinder.Unit? in
                guard var mesh = LiDARMesh.harvest(anchors: anchors) else { return nil }
                mesh.apply(jump)
                return ShelfFinder.find(positions: mesh.positions, faces: mesh.faces, point: p, look: look,
                                        wallAxes: axes, floorY: floor, ceilingY: ceiling)
            }.value
            guard let self, self.placingSpot, self.corners == [p] else { return }
            self.proposal = unit
            if let unit, self.detailTarget == nil {
                self.detailOverlay.target = DetailTarget(object: -1, label: "", front: unit.front, normal: unit.normal,
                                                         along: unit.along, width: unit.width, height: unit.height)
                self.detailOverlay.start()
            }
            self.onSpotProposal?(unit)
        }
    }

    private func clearProposal() {
        guard proposal != nil else { return }
        proposal = nil
        if detailTarget == nil { detailOverlay.stop() }
        onSpotProposal?(nil)
    }

    /// The person took what the mesh showed.
    func acceptProposal() {
        guard placingSpot, let u = proposal else { return }
        placingSpot = false
        onSpotPlaced?(u.front, u.normal, u.width, u.height, u.depth, u.boards)
    }
    /// The next detail target starts at its tilt (set just before a spot added here becomes the target).
    var detailHolding = false
    /// boards: the shelf boards' heights the LiDAR mesh confirmed (nil: only marked, its depth a guess).
    var onSpotPlaced: ((_ front: SIMD3<Float>, _ normal: SIMD3<Float>, _ width: Float, _ height: Float, _ depth: Float,
                        _ boards: [Float]?) -> Void)?
    private var corners: [SIMD3<Float>] = []
    private var lastLook = SIMD2<Float>(0, -1)

    private func placeStep(_ frame: ARFrame, jump: simd_float4x4) {
        let pose = jump * frame.camera.transform
        let look = -simd_make_float3(pose.columns.2)
        let flat = SIMD2(look.x, look.z)
        if simd_length(flat) > 1e-4 { lastLook = simd_normalize(flat) }
        // A failed mark's reason stays up a few seconds (it was replaced at once, so nothing said why).
        if let p = markProblem, frame.timestamp < p.until {
            onDetail?(.hold, p.text)
            return
        }
        if let u = proposal {
            onDetail?(.hold, "Found \(u.summary): outlined. Tap Use this, or aim at its other end and tap Mark corner.")
            return
        }
        onDetail?(.hold, corners.isEmpty ? Self.firstMarkText : "Now aim at its other end and tap Mark corner.")
    }
    static let firstMarkText = "Aim the crosshair at one end of the spot (a shelf's edge, or a cupboard's top corner) and tap Mark corner."
    private var markProblem: (text: String, until: TimeInterval)?
    private func problem(_ text: String, _ frame: ARFrame) -> Bool {
        markProblem = (text, frame.timestamp + 3)
        return false
    }

    /// The crosshair's point now, in room coordinates. Two marks give the spot: its front runs between
    /// them. Marks at one height are a shelf's two ends (a session marked a top shelf's edge that way and
    /// was refused as "too flat" each time): the spot is the space on the shelf, 35 cm above its edge.
    /// Marks at different heights are a cupboard's opposite corners. False, with the reason shown, if
    /// it didn't take.
    @discardableResult
    func markCorner() -> Bool {
        guard placingSpot, let frame = arSession.currentFrame, let jump = meshJump else { return false }
        let query = frame.raycastQuery(from: CGPoint(x: 0.5, y: 0.5), allowing: .estimatedPlane, alignment: .any)
        guard let hit = arSession.raycast(query).first else {
            return problem("Couldn't find a surface there. Aim right at the edge and tap Mark corner again.", frame)
        }
        let p = simd_make_float3(jump * hit.worldTransform.columns.3)
        let cam = simd_make_float3((jump * frame.camera.transform).columns.3)
        guard simd_distance(p, cam) > 0.2, simd_distance(p, cam) < 4 else {
            return problem("That's too close or too far: stand a metre or two back and tap Mark corner again.", frame)
        }
        markProblem = nil
        corners.append(p)
        guard corners.count == 2 else {
            proposeShelf(at: p, jump: jump)
            return true
        }
        let found = proposal  // what the mesh showed at the first mark: its depth and boards, if it's this spot
        clearProposal()  // marking the other end instead
        let a = corners[0], b = corners[1]
        var span = SIMD3<Float>(b.x - a.x, 0, b.z - a.z)
        let width = simd_length(span)
        guard width > 0.15 else {
            corners = [a]  // the same place twice: keep the first, try the other end again
            return problem("Both marks are in the same place: aim at the spot's other end and tap Mark corner.", frame)
        }
        span /= width
        // Its front faces the person: level, square to the line between the marks.
        var normal = SIMD3<Float>(-span.z, 0, span.x)
        if simd_dot(normal, SIMD3(-lastLook.x, 0, -lastLook.y)) < 0 { normal = -normal }
        let measured = abs(a.y - b.y)
        let shelf = measured < 0.25
        let height: Float = shelf ? 0.35 : measured
        // The front's middle, on the nearer mark's plane (shelf fronts stand proud of the wall behind).
        var front = (a + b) / 2
        if shelf { front.y = Swift.max(a.y, b.y) + height / 2 }
        let nearer = simd_dot(a, normal) > simd_dot(b, normal) ? a : b
        front += normal * (simd_dot(nearer - front, normal))
        // The marks give its ends; the mesh, where it agrees (same facing, its front within 15 cm), gives
        // the depth, the boards and the shelf's exact height (the marks are on its edge, give or take).
        var depth: Float = 0.4, boards: [Float]? = nil
        if let u = found, simd_dot(u.normal, normal) > 0.9, abs(simd_dot(u.front - front, normal)) < 0.15 {
            depth = u.depth
            front += normal * simd_dot(u.front - front, normal)
            let bottom = front.y - height / 2, top = front.y + height / 2
            if shelf, let board = u.boards.min(by: { abs($0 - bottom) < abs($1 - bottom) }), abs(board - bottom) < 0.15 {
                front.y = board + height / 2
            }
            boards = u.boards.filter { $0 > front.y - height / 2 - 0.05 && $0 < top + 0.05 }
        }
        placingSpot = false
        onSpotPlaced?(front, normal, width, height, depth, boards)
        return true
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
        captureView = RoomCaptureView(frame: view.bounds)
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
        captureView.captureSession.run(configuration: RoomCaptureSession.Configuration())
        running = true
        overlay.start()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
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
        if meshPaused, let config = arSession.configuration {
            // The last round's session, paused: the same configuration again keeps its origin and the
            // mesh built so far (turning meshing off between rounds threw the mesh away, so each round
            // started bare: "didn't seem to show the mesh", and every switch re-measured the room's place).
            meshPaused = false
            meshJump = sessionToRoom
            arSession.run(config)
        } else {
            let config = ARWorldTrackingConfiguration()
            config.sceneReconstruction = .mesh
            preSwitchPose = arSession.currentFrame.map { sessionToRoom * $0.camera.transform }
            switchTime = ProcessInfo.processInfo.systemUptime
            meshJump = nil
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
        // ("the 3d view is still super choppy"). The next round resumes it as it was, mesh and all; a next
        // room's scan starts RoomPlan on it, which picks up from the same place.
        arSession.pause()
        meshPaused = true
        return mesh
    }

    /// The photo-real pass's session is paused between rounds (see finishMeshPass).
    private var meshPaused = false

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
        guard running || meshPass, !encoding, keyframes.count < Self.maxKeyframes + (meshPass ? 150 : 0),
              let frame = captureView.captureSession.arSession.currentFrame,
              case .normal = frame.camera.trackingState else { return }
        if meshPass, meshJump == nil {
            guard frame.timestamp > switchTime + 0.05, let pre = preSwitchPose else { return }
            meshJump = LiDARMesh.yawTranslation(pre * frame.camera.transform.inverse)
        }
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
            let result = await Task.detached(priority: .utility) { () -> (CoverageSnapshot, simd_float4x4)? in
                // Undo the switch's jump, then fit the mesh onto RoomPlan's walls and floor, as the save
                // does: the jump, measured from the phone's pose either side of the switch, left a real
                // session's outlines and shelf finds 15-20 cm high and turned ("alignment for detailing
                // was off"). The fit goes back into the jump, so the outlines, marks and frames use it.
                guard var m = LiDARMesh.harvest(anchors: anchors) else { return nil }
                m.apply(jump)
                var fix = matrix_identity_float4x4
                if m.positions.count > 3000 {
                    fix = m.fit(to: room)
                } else {
                    let floorY = room.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0
                    let ceilingY = room.walls.map { $0.transform.columns.3.y + $0.dimensions.y / 2 }.max() ?? floorY + 2.4
                    m.apply(LiDARMesh.rotationY(0, translation: SIMD3(0, m.levelOffset(floorY: floorY, ceilingY: ceilingY), 0)))
                }
                // Every vertex and triangle: thinning the vertices to 120k (as this did) thinned them
                // more the bigger the mesh grew, so coverage fell as the person scanned more.
                let snapshot = Coverage.fromMesh(room: room, points: m.positions, faces: m.faces, frames: frames, camera: pose,
                                                 target: target)
                return (snapshot, fix)
            }.value
            computingCoverage = false
            if meshPass, let fix = result?.1, meshJump == jump { realign(fix) }
            if meshPass, let snapshot = result?.0 {
                coverageTarget = snapshot.target
                overlay.snapshot = snapshot
                onCoverage?(snapshot)
            }
        }
    }

    /// The live fit's correction, taken into the session-to-room jump when it's believable (a sparse or
    /// one-wall mesh can't pin the room down: past 10 degrees or 60 cm it's more likely a wrong match).
    var onRealign: ((_ moved: Float, _ turned: Float) -> Void)?
    private func realign(_ fix: simd_float4x4) {
        guard let jump = meshJump else { return }
        let moved = simd_length(simd_make_float3(fix.columns.3)), turned = abs(atan2(fix.columns.2.x, fix.columns.0.x))
        guard moved < 0.6, turned < 0.17, moved > 0.005 || turned > 0.002 else { return }
        meshJump = fix * jump
        if moved > 0.02 || turned > 0.01 { onRealign?(moved, turned) }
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

    func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
        DispatchQueue.main.async {
            self.latestRoom = room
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
