import RoomPlan
import SceneKit
import XCTest
@testable import RoomScan

/// Builds a saved scan's 3D model exactly as the app does and renders it from several viewpoints to PNGs,
/// so the photo-real model can be tuned on a scan pulled off the phone instead of scanning again.
///
///   SCAN_DIR: the folder holding scan folders (a copy of the app's Documents/Scans)
///   SCAN_ID:  which one (default: the newest)
///   OUT_DIR:  where the PNGs go
/// Passed through xcodebuild as TEST_RUNNER_SCAN_DIR etc.; skipped when SCAN_DIR isn't set (CI).
final class RenderScan: XCTestCase {
    func testRender() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["SCAN_DIR"], let out = env["OUT_DIR"] else { throw XCTSkip("SCAN_DIR / OUT_DIR not set") }
        let library = ScanLibrary(root: URL(fileURLWithPath: dir, isDirectory: true))
        let scan = try XCTUnwrap(env["SCAN_ID"].flatMap { id in library.scans.first { $0.id == id } } ?? library.scans.first,
                                 "no scans in \(dir)")
        let outURL = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let room = try JSONDecoder().decode(CapturedRoom.self, from: library.json(for: scan))
        let part = Dollhouse.Part(room: room, elevations: library.elevations(for: scan),
                                  photos: library.photos(for: scan).map { $0.0 },
                                  names: library.names(for: scan), floor: library.floorImage(for: scan),
                                  mesh: library.mesh(for: scan),
                                  // FRAMES=F or M: only the quick pass's frames, or only the 3D pass's.
                                  frames: library.keyframes(for: scan).filter { env["FRAMES"].map($0.1.lastPathComponent.hasPrefix) ?? true })
        LiDARMesh.fillUnpainted = env["NOFILL"] != "1"
        let started = Date()
        let model = Dollhouse.build([part])
        let seconds = Date().timeIntervalSince(started)
        // DOUBLE=1: every surface drawn from both sides, to tell holes (missing mesh) from surfaces facing away.
        if env["DOUBLE"] == "1" {
            model.scene.rootNode.enumerateHierarchy { node, _ in node.geometry?.materials.forEach { $0.isDoubleSided = true } }
        }

        let centres = room.walls.map { simd_make_float3($0.transform.columns.3) }
        let reach = centres.map { simd_distance($0, model.center) }.max() ?? 2
        var views: [(String, simd_float4x4)] = [("start", model.start)]
        // Round the room from above at 45°, then straight down.
        for (i, a) in stride(from: Float(0), to: 2 * .pi, by: .pi / 2).enumerated() {
            let r = Swift.max(2.5, reach * 1.8)
            let cam = SCNNode()
            cam.simdPosition = model.center + SIMD3(sin(a) * r * 0.7, r * 0.7, cos(a) * r * 0.7)
            cam.simdLook(at: model.center)
            views.append(("orbit\(i)", cam.simdTransform))
        }
        let top = SCNNode()
        top.simdPosition = model.center + SIMD3(0, Swift.max(3, reach * 2.2), 0.01)
        top.simdLook(at: model.center)
        views.append(("top", top.simdTransform))
        // Standing in the middle, looking each way.
        for (i, a) in stride(from: Float(0), to: 2 * .pi, by: .pi / 2).enumerated() {
            let cam = SCNNode()
            cam.simdPosition = model.eye
            cam.simdOrientation = simd_quatf(angle: a, axis: SIMD3(0, 1, 0)) * simd_quatf(angle: -0.15, axis: SIMD3(1, 0, 0))
            views.append(("inside\(i)", cam.simdTransform))
        }

        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = model.scene
        renderer.pointOfView = model.camera
        renderer.autoenablesDefaultLighting = true
        model.scene.background.contents = UIColor.black
        for (name, transform) in views {
            model.camera.simdTransform = transform
            let walking = name.hasPrefix("inside")
            for node in model.scene.rootNode.childNodes where node.name?.hasPrefix("ceiling:") == true { node.isHidden = !walking }
            let image = renderer.snapshot(atTime: 0, with: CGSize(width: 1170, height: 1560), antialiasingMode: .multisampling4X)
            try XCTUnwrap(image.pngData()).write(to: outURL.appendingPathComponent("\(name).png"))
        }
        let info = "scan \(scan.id): built in \(String(format: "%.1f", seconds)) s, \(views.count) views\n"
        try info.write(to: outURL.appendingPathComponent("info.txt"), atomically: true, encoding: .utf8)
    }
}
