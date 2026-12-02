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
        // PDF=1: the plan PDF as the app draws it, into OUT_DIR/plan.pdf.
        if env["PDF"] == "1" {
            try FloorPlanPDF.write(room, name: scan.name, date: scan.date, photos: library.photos(for: scan),
                                   elevations: library.elevations(for: scan), products: library.products(for: scan),
                                   names: library.names(for: scan), fronts: library.storageFronts(for: scan),
                                   measured: library.measurements(for: scan), added: library.addedSpots(for: scan),
                                   to: outURL.appendingPathComponent("plan.pdf"))
            return
        }
        let part = Dollhouse.Part(room: room, elevations: library.elevations(for: scan),
                                  photos: library.photos(for: scan).map { $0.0 },
                                  names: library.names(for: scan), floor: library.floorImage(for: scan),
                                  mesh: env["NOMESH"] == "1" ? nil : library.mesh(for: scan),
                                  // FRAMES=F or M: only the quick pass's frames, or only the 3D pass's.
                                  frames: library.keyframes(for: scan).filter { env["FRAMES"].map($0.1.lastPathComponent.hasPrefix) ?? true },
                                  added: library.addedSpots(for: scan))
        // UNITS=1: what the mesh says of each RoomPlan unit: stands on the floor or not, its boards (UnitsFromMesh).
        if env["UNITS"] == "1", let mesh = part.mesh {
            let (grounded, changed) = UnitsFromMesh.ground(try library.json(for: scan), mesh: mesh)
            let fixed = try JSONDecoder().decode(CapturedRoom.self, from: grounded)
            let floorY = fixed.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0
            let units = Units(imperial: true)
            var info = "grounded: \(changed.map { $0 + 1 })\n"
            for (i, o) in fixed.objects.enumerated() {
                let b = UnitsFromMesh.box(o.transform, o.dimensions)
                var cov: [Float: Float] = [:]
                let tops = UnitsFromMesh.boards(b, mesh: mesh, coverage: &cov)
                info += "  layers: " + cov.filter { $0.value >= 0.2 }.sorted { $0.key < $1.key }
                    .map { String(format: "%.2f:%.0f%%", $0.key, $0.value * 100) }.joined(separator: " ") + "\n"
                info += String(format: "object %d: w %.2f h %.2f d %.2f bottom %.2f, boards ", i + 1, o.dimensions.x, o.dimensions.y,
                               o.dimensions.z, b.bottom - floorY) + tops.map { String(format: "%.2f", $0) }.joined(separator: " ")
                let f = StorageFront(object: i, file: "", width: o.dimensions.x, height: o.dimensions.y, depth: o.dimensions.z,
                                     flipped: false, shelves: tops.map { max(0, $0 - StorageFront.typicalShelf) })
                info += "; openings " + f.openings().map(units.ftIn).joined(separator: ", ") + "\n"
            }
            try info.write(to: outURL.appendingPathComponent("units.txt"), atomically: true, encoding: .utf8)
            return
        }
        LiDARMesh.fillUnpainted = env["NOFILL"] != "1"
        let started = Date()
        let model = Dollhouse.build([part])
        let seconds = Date().timeIntervalSince(started)
        // SHELVES=1: what ShelfFinder finds from points along every wall, drawn in as boxes with their boards.
        var found: [ShelfFinder.Unit] = []
        if env["SHELVES"] == "1", let mesh = part.mesh {
            let floorY = room.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0
            let ceilingY = room.walls.map { $0.transform.columns.3.y + $0.dimensions.y / 2 }.max()
            let axes = room.walls.map { simd_make_float3($0.transform.columns.0) }
            for w in room.walls {
                let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0)
                var inward = simd_normalize(SIMD3(model.center.x - c.x, 0, model.center.z - c.z))
                let n = simd_normalize(simd_cross(x, SIMD3<Float>(0, 1, 0)))
                inward = simd_dot(n, inward) > 0 ? n : -n
                for s in stride(from: -w.dimensions.x / 2 + 0.2, through: w.dimensions.x / 2 - 0.2, by: 0.3) {
                    // SHELF_Y: only from these heights (as if tapping one shelf's edge), else every 30 cm.
                    let heights = env["SHELF_Y"].map { $0.split(separator: ",").compactMap { Float($0) } }
                        ?? Array(stride(from: floorY + 0.4, through: (ceilingY ?? floorY + 2.4) - 0.2, by: 0.3))
                    for h in heights {
                        var q = c + x * s + inward * 0.25
                        q.y = h
                        guard let u = ShelfFinder.find(positions: mesh.positions, faces: mesh.faces, point: q, look: -inward,
                                                       wallAxes: axes, floorY: floorY, ceilingY: ceilingY) else { continue }
                        if !found.contains(where: { simd_distance($0.front, u.front) < 0.25 && simd_dot($0.normal, u.normal) > 0.9 }) {
                            found.append(u)
                        }
                    }
                }
            }
            for u in found {
                let box = SCNBox(width: CGFloat(u.width), height: CGFloat(u.height), length: CGFloat(u.depth), chamferRadius: 0)
                let m = SCNMaterial()
                m.diffuse.contents = UIColor.systemPink.withAlphaComponent(0.25)
                m.fillMode = .lines
                box.materials = [m]
                let node = SCNNode(geometry: box)
                let ctr = u.front - u.normal * (u.depth / 2)
                node.simdTransform = simd_float4x4(SIMD4(u.along, 0), SIMD4(0, 1, 0, 0), SIMD4(u.normal, 0), SIMD4(ctr, 1))
                model.scene.rootNode.addChildNode(node)
                for b in u.boards {
                    let plane = SCNBox(width: CGFloat(u.width), height: 0.01, length: CGFloat(u.depth), chamferRadius: 0)
                    let bm = SCNMaterial()
                    bm.diffuse.contents = UIColor.systemYellow
                    bm.lightingModel = .constant
                    plane.materials = [bm]
                    let bn = SCNNode(geometry: plane)
                    bn.simdTransform = simd_float4x4(SIMD4(u.along, 0), SIMD4(0, 1, 0, 0), SIMD4(u.normal, 0), SIMD4(ctr.x, b, ctr.z, 1))
                    bn.opacity = 0.8
                    model.scene.rootNode.addChildNode(bn)
                }
            }
        }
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
        var hist = ""
        if env["SHELVES"] == "1", let mesh = part.mesh {
            // Level area by height (4 cm bins), up- and down-facing: where the boards are.
            var up = [Int: Float](), down = [Int: Float]()
            for t in 0..<mesh.triangleCount {
                let a = mesh.positions[Int(mesh.faces[t * 3])], b = mesh.positions[Int(mesh.faces[t * 3 + 1])], c = mesh.positions[Int(mesh.faces[t * 3 + 2])]
                let cr = simd_cross(b - a, c - a), l = simd_length(cr)
                guard l > 1e-8, abs(cr.y / l) > 0.92 else { continue }
                let k = Int((((a.y + b.y + c.y) / 3) / 0.04).rounded(.down))
                if cr.y > 0 { up[k, default: 0] += l / 2 } else { down[k, default: 0] += l / 2 }
            }
            for k in Set(up.keys).union(down.keys).sorted() where (up[k] ?? 0) + (down[k] ?? 0) > 0.02 {
                hist += String(format: "  y %.2f: up %.2f m2, down %.2f m2\n", Float(k) * 0.04, up[k] ?? 0, down[k] ?? 0)
            }
        }
        var info = hist + "scan \(scan.id): built in \(String(format: "%.1f", seconds)) s, \(views.count) views\n"
        for u in found {
            info += "unit: \(u.summary), \(Int(u.height * 100)) cm high, boards at "
                + u.boards.map { String(format: "%.2f", $0) }.joined(separator: " ") + "\n"
        }
        try info.write(to: outURL.appendingPathComponent("info.txt"), atomically: true, encoding: .utf8)
    }
}
