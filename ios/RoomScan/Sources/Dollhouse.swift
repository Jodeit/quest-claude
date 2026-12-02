import ImageIO
import QuickLook
import RoomPlan
import SceneKit
import SwiftUI
import UIKit
import simd

/// The scan as a dollhouse: walls wearing their elevation photos, the floor, furniture as see-through
/// boxes with their spot names, and photo pins where each photo was taken. Walls are one-sided and
/// face the room, so any wall between you and the room is see-through from behind: turn the model
/// and you look in.
enum Dollhouse {
    struct Model {
        let scene: SCNScene
        let camera: SCNNode
        let center: SIMD3<Float>
        let eye: SIMD3<Float>          // standing in the middle of the room, for walk mode
        let start: simd_float4x4       // the dollhouse view's camera, to go back to
    }

    /// One room's worth: the scan and what the app made from it.
    struct Part {
        let room: CapturedRoom
        let elevations: [(Elevation, URL)]
        let photos: [ScanPhoto]
        let names: [String: String]
        var floor: (WallElevations.FloorImage, URL)? = nil
        /// The LiDAR mesh and the frames to paint it with: the photo-real model, when there is one.
        var mesh: LiDARMesh? = nil
        var frames: [(Keyframe, URL)] = []
        /// Spots added by hand (Add spot), drawn like the units RoomPlan found.
        var added: [AddedSpot] = []
    }

    /// One room, or every room of a home (they share coordinates, so they fit together). Tappable
    /// nodes are named "object:<room>:<index>" and "photo:<room>:<index>".
    static func build(_ parts: [Part]) -> Model {
        let scene = SCNScene()
        let all = parts.flatMap { $0.room.walls.map { simd_make_float3($0.transform.columns.3) } }
        let centre = all.isEmpty ? .zero : all.reduce(.zero, +) / Float(all.count)
        for (r, part) in parts.enumerated() { add(part, index: r, to: scene.rootNode) }

        // Look in from above one corner.
        let reach = all.map { simd_distance($0, centre) }.max() ?? 3
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.05
        camera.camera?.zFar = 300
        let r = Swift.max(3, reach * 2.4)
        camera.simdPosition = centre + SIMD3(r * 0.55, r * 0.9, r * 0.75)
        camera.simdLook(at: centre)
        scene.rootNode.addChildNode(camera)
        let floorY = parts.flatMap { $0.room.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 } }.min() ?? centre.y - 1.2
        return Model(scene: scene, camera: camera, center: centre, eye: SIMD3(centre.x, floorY + 1.55, centre.z),
                     start: camera.simdTransform)
    }

    private static func add(_ part: Part, index r: Int, to root: SCNNode) {
        let room = part.room, elevations = part.elevations, photos = part.photos, names = part.names
        let wallCentres = room.walls.map { simd_make_float3($0.transform.columns.3) }
        let centroid = wallCentres.isEmpty ? .zero : wallCentres.reduce(.zero, +) / Float(wallCentres.count)
        let floorY = room.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0

        // The photo-real model replaces the photo-draped walls and floor when there is one.
        if let mesh = part.mesh {
            let ceilingY = room.walls.map { $0.transform.columns.3.y + $0.dimensions.y / 2 }.max()
            let ends = room.walls.flatMap { w -> [SIMD3<Float>] in
                let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0) * (w.dimensions.x / 2)
                return [c - x, c + x]
            }
            var bounds: (SIMD3<Float>, SIMD3<Float>)?
            if let first = ends.first {
                let lo = ends.reduce(first) { simd_min($0, $1) }, hi = ends.reduce(first) { simd_max($0, $1) }
                bounds = (SIMD3(lo.x - 0.4, floorY - 0.3, lo.z - 0.4), SIMD3(hi.x + 0.4, (ceilingY ?? hi.y + 2) + 0.3, hi.z + 0.4))
            }
            // Painted with the 3D pass's own photos (M…): they share the mesh's coordinates. The quick
            // pass's photos (F…) are placed through the hand-over between the two passes, which can be
            // off, and painted things onto the wrong surfaces ("puts the computer monitor in front of me
            // toward the back corner").
            let own = part.frames.filter { $0.1.lastPathComponent.hasPrefix("M") }
            let nodes = mesh.texturedNodes(frames: own.isEmpty ? part.frames : own, ceilingY: ceilingY, bounds: bounds)
            nodes.model.name = "mesh:\(r)"
            nodes.ceiling.name = "ceiling:\(r)"
            nodes.ceiling.isHidden = true  // shown when walking
            root.addChildNode(nodes.model)
            root.addChildNode(nodes.ceiling)
        } else {
        // Walls, facing the room.
        for (i, w) in room.walls.enumerated() {
            let elevation = elevations.first { $0.0.wall == i }
            let c = simd_make_float3(w.transform.columns.3)
            let z = simd_make_float3(w.transform.columns.2)
            let flipped = elevation?.0.flipped ?? (simd_dot(centroid - c, z) < 0)
            let transform = flipped ? w.transform * simd_float4x4(simd_quatf(angle: .pi, axis: SIMD3(0, 1, 0))) : w.transform
            let plane = wallGeometry(width: w.dimensions.x, height: w.dimensions.y, transform: transform,
                                     holes: room.doors + room.openings)
            let m = SCNMaterial()
            if let url = elevation?.1, let image = displayImage(url) {
                m.diffuse.contents = image
                m.lightingModel = .constant  // a photo already has its light
            } else {
                m.diffuse.contents = UIColor(white: 0.92, alpha: 1)
                m.lightingModel = .lambert
            }
            m.isDoubleSided = false
            plane.materials = [m]
            let node = SCNNode(geometry: plane)
            node.name = "wall:\(r):\(i)"
            node.simdTransform = transform
            root.addChildNode(node)
        }

        // Floor: RoomPlan's outline, else the walls' bounding box.
        var outline: [SIMD2<Float>] = []
        if let f = room.floors.first, f.polygonCorners.count > 2 {
            outline = f.polygonCorners.map { p in
                let w = f.transform * SIMD4<Float>(p.x, p.y, p.z, 1)
                return SIMD2(w.x, w.z)
            }
        } else if !wallCentres.isEmpty {
            let xs = room.walls.flatMap { w -> [Float] in
                let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0)
                return [c.x - x.x * w.dimensions.x / 2, c.x + x.x * w.dimensions.x / 2]
            }
            let zs = room.walls.flatMap { w -> [Float] in
                let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0)
                return [c.z - x.z * w.dimensions.x / 2, c.z + x.z * w.dimensions.x / 2]
            }
            if let x0 = xs.min(), let x1 = xs.max(), let z0 = zs.min(), let z1 = zs.max() {
                outline = [SIMD2(x0, z0), SIMD2(x1, z0), SIMD2(x1, z1), SIMD2(x0, z1)]
            }
        }
        if outline.count > 2 {
            let path = UIBezierPath()
            path.move(to: CGPoint(x: CGFloat(outline[0].x), y: CGFloat(-outline[0].y)))
            for p in outline.dropFirst() { path.addLine(to: CGPoint(x: CGFloat(p.x), y: CGFloat(-p.y))) }
            path.close()
            let shape = SCNShape(path: path, extrusionDepth: 0.02)
            let m = SCNMaterial()
            m.diffuse.contents = UIColor(red: 0.80, green: 0.74, blue: 0.66, alpha: 1)
            m.lightingModel = .lambert
            shape.materials = [m]
            let node = SCNNode(geometry: shape)
            // The path is drawn in x and -z; turn it to lie flat at the floor.
            node.eulerAngles.x = -.pi / 2
            node.position.y = floorY - 0.02
            node.name = "floor:\(r)"
            root.addChildNode(node)
        }
        // The floor photo, laid on top: a plane over the floor's bounds, transparent outside it.
        if let floor = part.floor, let image = displayImage(floor.1) {
            let f = floor.0
            let plane = SCNPlane(width: CGFloat(f.maxX - f.minX), height: CGFloat(f.maxZ - f.minZ))
            let m = SCNMaterial()
            m.diffuse.contents = image
            m.lightingModel = .constant
            m.transparencyMode = .aOne
            plane.materials = [m]
            let node = SCNNode(geometry: plane)
            // Flat, facing up; the image's top edge lies toward -z, as it was drawn.
            node.eulerAngles.x = -.pi / 2
            node.simdPosition = SIMD3((f.minX + f.maxX) / 2, f.y + 0.002, (f.minZ + f.maxZ) / 2)
            node.name = "floor:\(r)"
            root.addChildNode(node)
        }

        }

        // Furniture and fixtures: see-through boxes, named as on the plan (barely there over the
        // photo-real model, but still tappable).
        for (i, o) in room.objects.enumerated() {
            let box = SCNBox(width: CGFloat(o.dimensions.x), height: CGFloat(o.dimensions.y),
                             length: CGFloat(o.dimensions.z), chamferRadius: 0.01)
            let m = SCNMaterial()
            m.diffuse.contents = UIColor(white: 1, alpha: part.mesh == nil ? 0.4 : 0.06)
            m.transparencyMode = .dualLayer
            m.lightingModel = .lambert
            box.materials = [m]
            let node = SCNNode(geometry: box)
            node.name = "object:\(r):\(i)"
            node.simdTransform = o.transform
            root.addChildNode(node)
            let key = "\(i + 1) \(FloorPlanPDF.objectLabel(o.category))"
            if let tag = label(FloorPlanPDF.shown(key, names)) {
                tag.simdPosition = simd_make_float3(o.transform.columns.3) + SIMD3(0, o.dimensions.y / 2 + 0.12, 0)
                tag.name = "tag:\(r):\(i)"
                root.addChildNode(tag)
            }
            if let size = sizeTag(o.dimensions.x, o.dimensions.z, o.dimensions.y) {
                size.simdPosition = simd_make_float3(o.transform.columns.3)
                root.addChildNode(size)
            }
        }

        // Spots added by hand, drawn as RoomPlan draws its units: a box standing against its wall with its
        // name over it, as deep as the LiDAR measured it. One the mesh confirmed shows its shelf boards
        // ("the spots we have firm conviction on should feel more like a RoomPlan captured object").
        for a in part.added {
            let box = SCNBox(width: CGFloat(a.width), height: CGFloat(a.height), length: CGFloat(a.depth), chamferRadius: 0.01)
            let m = SCNMaterial()
            m.diffuse.contents = UIColor(white: 1, alpha: part.mesh == nil ? 0.4 : 0.06)
            m.transparencyMode = .dualLayer
            m.lightingModel = .lambert
            box.materials = [m]
            let node = SCNNode(geometry: box)
            node.name = "added:\(r):\(a.object)"
            // Its axes: across its front, up, out of its front.
            node.simdTransform = simd_float4x4(SIMD4(a.along, 0), SIMD4(0, 1, 0, 0), SIMD4(a.normalVector, 0), SIMD4(a.center, 1))
            root.addChildNode(node)
            for b in a.boards ?? [] where abs(b - a.center.y) < a.height / 2 + 0.05 {
                let board = SCNBox(width: CGFloat(a.width), height: 0.02, length: CGFloat(a.depth), chamferRadius: 0.003)
                let bm = SCNMaterial()
                bm.diffuse.contents = UIColor(white: 0.97, alpha: part.mesh == nil ? 0.95 : 0.25)
                bm.lightingModel = .lambert
                board.materials = [bm]
                let bn = SCNNode(geometry: board)
                bn.simdPosition = SIMD3(0, b - 0.01 - a.center.y, 0)
                bn.name = "board"
                node.addChildNode(bn)
            }
            if let tag = label(a.name) {
                tag.simdPosition = a.center + SIMD3(0, a.height / 2 + 0.12, 0)
                tag.name = "tag:added:\(r):\(a.object)"
                root.addChildNode(tag)
            }
            if let size = sizeTag(a.width, a.depth, a.height) {
                size.simdPosition = a.center
                root.addChildNode(size)
            }
        }

        // Photo pins: where each photo was taken.
        for (i, photo) in photos.enumerated() {
            let sphere = SCNSphere(radius: 0.05)
            let m = SCNMaterial()
            m.diffuse.contents = UIColor(red: 0.6, green: 0.2, blue: 0.45, alpha: 1)
            sphere.materials = [m]
            let node = SCNNode(geometry: sphere)
            node.name = "photo:\(r):\(i)"
            node.simdPosition = simd_make_float3(photo.pose.columns.3)
            root.addChildNode(node)
        }
    }

    /// A wall as rectangles around its doors and open doorways, so they stay open to look through;
    /// texture coordinates place each piece on its part of the wall's photo. Windows aren't cut:
    /// their glass is in the photo. In the wall's own frame (x across, y up, facing +z).
    static func wallGeometry(width: Float, height: Float, transform: simd_float4x4,
                             holes: [CapturedRoom.Surface]) -> SCNGeometry {
        let inv = transform.inverse
        var cuts: [(u0: Float, u1: Float, v0: Float, v1: Float)] = []
        for h in holes {
            let p = inv * h.transform.columns.3
            guard abs(p.z) < 0.3, abs(p.x) < width / 2 + 0.1 else { continue }
            cuts.append((Swift.max(-width / 2, p.x - h.dimensions.x / 2), Swift.min(width / 2, p.x + h.dimensions.x / 2),
                         Swift.max(-height / 2, p.y - h.dimensions.y / 2), Swift.min(height / 2, p.y + h.dimensions.y / 2)))
        }
        var us = Set<Float>([-width / 2, width / 2])
        for c in cuts { us.insert(c.u0); us.insert(c.u1) }
        let edges = us.sorted()
        var verts: [SCNVector3] = [], coords: [CGPoint] = [], idx: [UInt32] = []
        func quad(_ u0: Float, _ u1: Float, _ v0: Float, _ v1: Float) {
            let n = UInt32(verts.count)
            for (u, v) in [(u0, v0), (u1, v0), (u1, v1), (u0, v1)] {
                verts.append(SCNVector3(u, v, 0))
                coords.append(CGPoint(x: CGFloat((u + width / 2) / width), y: CGFloat(1 - (v + height / 2) / height)))
            }
            idx += [n, n + 1, n + 2, n, n + 2, n + 3]
        }
        for k in 0..<(edges.count - 1) {
            let u0 = edges[k], u1 = edges[k + 1]
            guard u1 - u0 > 1e-4 else { continue }
            let over = cuts.filter { $0.u0 <= u0 + 1e-4 && $0.u1 >= u1 - 1e-4 }.sorted { $0.v0 < $1.v0 }
            var v = -height / 2
            for c in over {
                if c.v0 > v { quad(u0, u1, v, c.v0) }
                v = Swift.max(v, c.v1)
            }
            if v < height / 2 { quad(u0, u1, v, height / 2) }
        }
        return SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(textureCoordinates: coords)],
                           elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
    }

    /// A measured distance: a line between two points, a dot at each end and its length on a tag.
    static func measureNode(_ a: SIMD3<Float>, _ b: SIMD3<Float>, text: String, tag: CGFloat = 0.11) -> SCNNode {
        let group = SCNNode()
        group.name = "measure"
        let red = UIColor(red: 0.85, green: 0.1, blue: 0.35, alpha: 1)
        for p in [a, b] {
            let dot = SCNNode(geometry: SCNSphere(radius: 0.015))
            dot.geometry?.firstMaterial?.diffuse.contents = red
            dot.geometry?.firstMaterial?.readsFromDepthBuffer = false
            dot.renderingOrder = 10
            dot.simdPosition = p
            group.addChildNode(dot)
        }
        let length = simd_distance(a, b)
        if length > 0.005 {
            let bar = SCNNode(geometry: SCNCylinder(radius: 0.005, height: CGFloat(length)))
            bar.geometry?.firstMaterial?.diffuse.contents = red
            bar.geometry?.firstMaterial?.readsFromDepthBuffer = false
            bar.renderingOrder = 10
            bar.simdPosition = (a + b) / 2
            let dir = simd_normalize(b - a)
            let up: SIMD3<Float> = abs(dir.y) > 0.95 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
            bar.simdLook(at: b, up: up, localFront: SIMD3(0, 1, 0))
            group.addChildNode(bar)
        }
        if !text.isEmpty, let node = label(text, height: tag) {
            node.simdPosition = (a + b) / 2 + SIMD3(0, Float(tag) * 0.75, 0)
            node.renderingOrder = 11
            group.addChildNode(node)
        }
        return group
    }

    /// An image for the screen, at most `maxSide` pixels on its longer side, decoded small from the start
    /// (ImageIO's thumbnailing). The 3D view was choppy with every photo at full size: the photo-real
    /// model alone paints with up to 120 camera frames of 1920 px, a texture each.
    static func displayImage(_ url: URL, maxSide: Int = 1024) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxSide,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    /// A unit's width × depth × height in its middle, seen through its box; hidden until Sizes is on
    /// (see showSizes).
    static func sizeText(_ m: Float) -> String { Units(imperial: ScanMeasurements.imperial).ftIn(m) }

    static func sizeTag(_ w: Float, _ d: Float, _ h: Float) -> SCNNode? {
        let units = Units(imperial: ScanMeasurements.imperial)
        guard let node = label("\(units.ftIn(w)) × \(units.ftIn(d)) × \(units.ftIn(h))", height: 0.09) else { return nil }
        node.name = sizeName
        node.renderingOrder = 12
        node.enumerateHierarchy { n, _ in n.geometry?.firstMaterial?.readsFromDepthBuffer = false }
        node.isHidden = !UserDefaults.standard.bool(forKey: sizesKey)
        return node
    }

    /// Whether sizes show: on the camera view while scanning and in the 3D views. One setting for all.
    static let sizesKey = "showSizes"
    static let sizeName = "size"

    /// Shows or hides the size tags (and wall dimension lines) in a built scene.
    static func showSizes(_ root: SCNNode, _ on: Bool) {
        root.enumerateChildNodes { n, _ in if n.name == sizeName { n.isHidden = !on } }
    }

    /// A name tag that always faces the viewer.
    static func label(_ text: String, height: CGFloat = 0.11) -> SCNNode? {
        let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 36, weight: .semibold),
                                                    .foregroundColor: UIColor.black]
        let size = (text as NSString).size(withAttributes: attrs)
        let pad: CGFloat = 14
        let box = CGSize(width: size.width + pad * 2, height: size.height + pad)
        let image = UIGraphicsImageRenderer(size: box).image { _ in
            UIColor(white: 1, alpha: 0.88).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: box), cornerRadius: box.height / 2).fill()
            (text as NSString).draw(at: CGPoint(x: pad, y: pad / 2), withAttributes: attrs)
        }
        let plane = SCNPlane(width: height * box.width / box.height, height: height)
        let m = SCNMaterial()
        m.diffuse.contents = image
        m.lightingModel = .constant
        m.isDoubleSided = true
        plane.materials = [m]
        let node = SCNNode(geometry: plane)
        node.constraints = [SCNBillboardConstraint()]
        return node
    }

    /// The model as a USDZ file, which any iPhone, iPad or Mac opens (and shows in AR).
    static func exportUSDZ(_ model: Model, name: String) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name) dollhouse.usdz")
        try? FileManager.default.removeItem(at: url)
        return model.scene.write(to: url, options: nil, delegate: nil, progressHandler: nil) ? url : nil
    }
}

struct DollhouseView: View {
    @EnvironmentObject private var library: ScanLibrary
    @Environment(\.dismiss) private var dismiss
    /// One room, or a home's rooms (scanned in one session).
    let scans: [SavedScan]
    var title: String { scans.count == 1 ? scans[0].name : "Home" }

    @State private var model: Dollhouse.Model?
    @State private var failure: String?
    @State private var info: String?
    @State private var photoURL: URL?
    @State private var usdzURL: URL?
    @State private var spots: [[String]] = []  // per room: each object's plan label
    @State private var measuring = false
    @State private var walking = false
    @State private var firstPoint: (point: SIMD3<Float>, room: Int)?
    @State private var pending: (a: SIMD3<Float>, b: SIMD3<Float>, room: Int)?
    @State private var measureName = ""
    @State private var askName = false
    @State private var showMeasurements: SavedScan?
    @AppStorage(Dollhouse.sizesKey) private var showSizes = false
    /// The LiDAR mesh painted from the camera frames, in place of RoomPlan's walls and boxes. Off by default:
    /// in a cluttered closet it came out torn, each little triangle painted from another frame ("dollhouse
    /// looks like garbage"); the clean model, its walls carrying their photos, reads at a glance.
    @AppStorage("dollhouseMesh") private var showMesh = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                if let model {
                    SceneViewer(model: model, walk: walking, preferSurface: measuring) { name, point in
                        if measuring { measureTap(name, point) } else if let name { tapped(name) }
                    }
                    .ignoresSafeArea(edges: .bottom)
                } else if let failure {
                    Text(failure).foregroundStyle(.secondary).padding()
                } else {
                    ProgressView("Building the dollhouse…")
                }
                Text(measuring ? (firstPoint == nil ? "Measuring: tap the first point." : "Now tap the second point.")
                     : info ?? (walking ? "One finger looks around; two fingers walk and side-step; pinch steps forward."
                                : "Drag to turn, pinch to zoom. Tap a box or a photo pin."))
                    .font(.callout)
                    .padding(10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        measuring.toggle()
                        firstPoint = nil
                    } label: { Label(measuring ? "Stop measuring" : "Measure", systemImage: "ruler") }
                    .disabled(model == nil)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        walking.toggle()
                    } label: {
                        Label(walking ? "Dollhouse" : "Walk", systemImage: walking ? "cube.transparent" : "figure.walk")
                    }
                    .disabled(model == nil)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        showMesh.toggle()
                    } label: { Label(showMesh ? "Clean" : "Mesh", systemImage: showMesh ? "cube" : "cube.transparent.fill") }
                    .disabled(model == nil)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        showSizes.toggle()
                    } label: { Label(showSizes ? "Hide sizes" : "Sizes", systemImage: showSizes ? "ruler.fill" : "ruler") }
                    .disabled(model == nil)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        showMeasurements = scans.first
                    } label: { Label("Measurements", systemImage: "list.number") }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if let model { usdzURL = Dollhouse.exportUSDZ(model, name: title) }
                    } label: { Label("Share 3D", systemImage: "square.and.arrow.up") }
                    .disabled(model == nil)
                }
            }
            .onChange(of: showSizes) { _, on in if let model { Dollhouse.showSizes(model.scene.rootNode, on) } }
            .sheet(item: $usdzURL) { url in ShareSheet(items: [url]) }
            .quickLookPreview($photoURL)
            .sheet(item: $showMeasurements) { scan in MeasurementsView(scan: scan) }
            .alert("Save this measurement?", isPresented: $askName) {
                TextField("What it is (e.g. Pantry shelf width)", text: $measureName)
                Button("Save") { saveMeasure() }
                Button("Discard", role: .cancel) { clearPending() }
            } message: {
                if let p = pending { Text("≈ \(FloorPlanPDF.fine(simd_distance(p.a, p.b))) in the model. Add the tape measurement later under Measurements.") }
            }
            .task(id: showMesh) {
                model = nil
                await load()
            }
        }
    }

    private func load() async {
        guard model == nil else { return }
        do {
            var parts: [Dollhouse.Part] = []
            spots = []
            for scan in scans {
                let room = try JSONDecoder().decode(CapturedRoom.self, from: library.json(for: scan))
                spots.append(room.objects.enumerated().map {
                    "\($0.offset + 1) \(FloorPlanPDF.objectLabel($0.element.category))"
                })
                parts.append(Dollhouse.Part(room: room, elevations: library.elevations(for: scan),
                                            photos: library.photos(for: scan).map { $0.0 },
                                            names: library.names(for: scan), floor: library.floorImage(for: scan),
                                            mesh: showMesh ? library.mesh(for: scan) : nil,
                                            frames: showMesh ? library.keyframes(for: scan) : [],
                                            added: library.addedSpots(for: scan)))
            }
            let ready = parts
            // Painting a LiDAR mesh takes a few seconds; off the main thread.
            let built = await Task.detached(priority: .userInitiated) { Dollhouse.build(ready) }.value
            for scan in scans {
                for m in library.measurements(for: scan).custom where m.a.count == 3 && m.b.count == 3 {
                    let text = m.confirmed.map { "✓ " + FloorPlanPDF.fine($0) } ?? FloorPlanPDF.fine(m.length)
                    built.scene.rootNode.addChildNode(Dollhouse.measureNode(SIMD3(m.a[0], m.a[1], m.a[2]),
                                                                           SIMD3(m.b[0], m.b[1], m.b[2]), text: text))
                }
            }
            Dollhouse.showSizes(built.scene.rootNode, showSizes)
            model = built
        } catch {
            failure = "Couldn't read the scan: \(error.localizedDescription)"
        }
    }

    /// Measuring: the first tap marks a point, the second draws the distance and asks to save it.
    private func measureTap(_ name: String?, _ point: SIMD3<Float>?) {
        guard let point, let model else { return }
        let room = name.flatMap { n -> Int? in
            let parts = n.split(separator: ":")
            return parts.count >= 2 ? Int(parts[1]) : nil
        } ?? 0
        if let first = firstPoint {
            let node = Dollhouse.measureNode(first.point, point, text: FloorPlanPDF.fine(simd_distance(first.point, point)))
            node.name = "measure:pending"
            model.scene.rootNode.addChildNode(node)
            pending = (first.point, point, first.room)
            firstPoint = nil
            measureName = ""
            askName = true
        } else {
            firstPoint = (point, min(room, scans.count - 1))
            let dot = Dollhouse.measureNode(point, point, text: "")
            dot.name = "measure:first"
            model.scene.rootNode.addChildNode(dot)
        }
    }

    private func saveMeasure() {
        guard let p = pending, p.room < scans.count else { return }
        let scan = scans[p.room]
        var m = library.measurements(for: scan)
        let label = measureName.trimmingCharacters(in: .whitespaces)
        m.custom.append(.init(label: label.isEmpty ? "Measurement \(m.custom.count + 1)" : label,
                              a: [p.a.x, p.a.y, p.a.z], b: [p.b.x, p.b.y, p.b.z], length: simd_distance(p.a, p.b)))
        library.setMeasurements(m, for: scan)
        model?.scene.rootNode.childNodes.filter { $0.name == "measure:pending" }.forEach { $0.name = "measure" }
        model?.scene.rootNode.childNodes.filter { $0.name == "measure:first" }.forEach { $0.removeFromParentNode() }
        pending = nil
    }

    private func clearPending() {
        model?.scene.rootNode.childNodes.filter { $0.name?.hasPrefix("measure:") == true }.forEach { $0.removeFromParentNode() }
        pending = nil
    }

    private func tapped(_ name: String) {
        let parts = name.split(separator: ":")
        guard parts.count == 3, let r = Int(parts[1]), let i = Int(parts[2]), r < scans.count else { return }
        let scan = scans[r]
        if parts[0] == "photo" {
            let photos = library.photos(for: scan)
            if i < photos.count { photoURL = photos[i].1 }
        } else if parts[0] == "object", r < spots.count, i < spots[r].count {
            let key = spots[r][i]
            let here = library.products(for: scan).filter { $0.location == key }
            let what = here.isEmpty ? "No products here yet."
                : here.map { "\($0.qty) × \($0.product)" }.joined(separator: "\n")
            let place = FloorPlanPDF.shown(key, library.names(for: scan))
            var shelves = ""
            if let f = library.storageFronts(for: scan).first(where: { $0.0.object == i })?.0, !f.shelves.isEmpty {
                let t = library.measurements(for: scan).confirmed["\(key)|shelf thickness"]
                shelves = "\nShelf openings \(FloorPlanPDF.openingsText(f, thickness: t)) (estimates: check with a tape)"
            }
            info = (scans.count > 1 ? "\(scan.name) · " : "") + "\(place)\(shelves)\n\(what)"
        } else if parts[0] == "added", let a = library.addedSpots(for: scan).first(where: { $0.object == i }) {
            let here = library.products(for: scan).filter { $0.location == a.key }
            let what = here.isEmpty ? "No products here yet."
                : here.map { "\($0.qty) × \($0.product)" }.joined(separator: "\n")
            let size = "\(FloorPlanPDF.fine(a.width)) wide, \(FloorPlanPDF.fine(a.depth)) deep"
                + (a.confirmed ? " (measured by the LiDAR)" : " (depth a guess: tape it)")
            info = (scans.count > 1 ? "\(scan.name) · " : "") + "\(a.name)\n\(size)\n\(what)"
        }
    }
}

/// The room just scanned, as a 3D model to check before leaving: walls wearing the photos taken (hatched
/// where no photo saw them: the gaps), each wall's length along its foot, the ceiling height, units as
/// labelled boxes. Turn it with a finger. Shown behind the saved screen instead of RoomPlan's gray render,
/// which had nothing to check the scan against.
struct RoomPreview: View {
    @EnvironmentObject private var library: ScanLibrary
    let scan: SavedScan
    /// Rebuilt when this changes (the wall photos arriving, a detailed 3D, a spot added).
    let version: String
    /// The units (RoomPlan's and those added by hand): tinted orange until detailed, then green, and
    /// tappable, which is where detailing starts now (the owner: "the detail spots could be more
    /// embedded into the 3D model, and then we could save the space at the bottom").
    var units: [ScanSession.UnitCheck] = []
    var detailed: Set<Int> = []
    var onUnit: (ScanSession.UnitCheck) -> Void = { _ in }
    @State private var model: Dollhouse.Model?
    @State private var hidden: [String] = []
    @AppStorage(Dollhouse.sizesKey) private var showSizes = false

    var body: some View {
        ZStack(alignment: .top) {
            if let model {
                SceneViewer(model: model) { name, _ in tapped(name) }
                    .id(version)
            } else {
                Color(uiColor: .systemGroupedBackground)
                ProgressView().padding(.top, 160)
            }
            VStack(spacing: 6) {
                Text("Tap a unit to detail it, a wall to hide it. Hatched: no photo there.")
                    .font(.caption2)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                Button {
                    showSizes.toggle()
                } label: { Label(showSizes ? "Hide sizes" : "Show sizes", systemImage: "ruler") }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                if !hidden.isEmpty {
                    Button {
                        for name in hidden { model?.scene.rootNode.childNode(withName: name, recursively: false)?.isHidden = false }
                        hidden = []
                    } label: { Label("Show all walls", systemImage: "eye") }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                }
            }
            .padding(.top, 56)
        }
        .task(id: version) { await load() }
        .onChange(of: showSizes) { _, on in if let model { Dollhouse.showSizes(model.scene.rootNode, on) } }
    }

    /// A wall: hidden, to see in past it ("tap a wall and hide it"). A unit: offered for detailing.
    private func tapped(_ name: String?) {
        guard let name else { return }
        if name.hasPrefix("wall:") {
            model?.scene.rootNode.childNode(withName: name, recursively: false)?.isHidden = true
            hidden.append(name)
        } else if name.hasPrefix("object:"), let i = Int(name.split(separator: ":").last ?? ""),
                  let unit = units.first(where: { $0.object == i }) {
            onUnit(unit)
        } else if name.hasPrefix("added:"), let i = Int(name.split(separator: ":").last ?? ""),
                  let unit = units.first(where: { $0.object == i }) {
            onUnit(unit)
        }
    }

    /// The units in their colours, with the names the list uses; spots added by hand as boxes of their own.
    private func markUnits(_ root: SCNNode) {
        for (n, u) in units.enumerated() {
            let colour = (detailed.contains(u.object) || u.hasPhoto ? UIColor.systemGreen : UIColor.systemOrange)
                .withAlphaComponent(0.45)
            let node: SCNNode
            if u.object < AddedSpot.objectBase {
                guard let existing = root.childNode(withName: "object:0:\(u.object)", recursively: false) else { continue }
                node = existing
                root.childNode(withName: "tag:0:\(u.object)", recursively: false)?.removeFromParentNode()
            } else if let existing = root.childNode(withName: "added:0:\(u.object)", recursively: false) {
                node = existing  // drawn with the room, like RoomPlan's units
                root.childNode(withName: "tag:added:0:\(u.object)", recursively: false)?.removeFromParentNode()
            } else {
                let box = SCNBox(width: CGFloat(u.width), height: CGFloat(u.height), length: 0.4, chamferRadius: 0.01)
                node = SCNNode(geometry: box)
                node.name = "added:\(u.object)"
                // Its axes: across its front, up, out of its front; standing behind its front.
                let x = u.along, y = SIMD3<Float>(0, 1, 0), z = u.normal
                let c = u.front - z * 0.2
                node.simdTransform = simd_float4x4(SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(c, 1))
                root.addChildNode(node)
            }
            let m = SCNMaterial()
            m.diffuse.contents = colour
            m.transparencyMode = .dualLayer
            m.lightingModel = .lambert
            node.geometry?.materials = [m]
            if let tag = Dollhouse.label("\(n + 1) · \(u.label)", height: 0.18) {
                let top = node.simdWorldPosition + SIMD3(0, (u.height > 0 ? u.height : 0.5) / 2 + 0.18, 0)
                tag.simdPosition = top
                tag.renderingOrder = 11
                root.addChildNode(tag)
            }
        }
    }

    private func load() async {
        guard let room = try? JSONDecoder().decode(CapturedRoom.self, from: library.json(for: scan)) else { return }
        let part = Dollhouse.Part(room: room, elevations: library.elevations(for: scan),
                                  photos: library.photos(for: scan).map { $0.0 }, names: library.names(for: scan),
                                  floor: library.floorImage(for: scan), added: library.addedSpots(for: scan))
        let built = await Task.detached(priority: .userInitiated) { Dollhouse.build([part]) }.value
        hidden = []
        markUnits(built.scene.rootNode)
        let floorY = room.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0
        let centres = room.walls.map { simd_make_float3($0.transform.columns.3) }
        let middle = centres.isEmpty ? SIMD3<Float>(0, 0, 0) : centres.reduce(.zero, +) / Float(centres.count)
        for w in room.walls {
            // Each wall's length along its foot, a little into the room so it's not hidden in the wall.
            let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0) * (w.dimensions.x / 2)
            var inward = middle - c
            inward.y = 0
            inward = simd_length(inward) > 1e-3 ? simd_normalize(inward) * 0.12 : .zero
            let a = SIMD3(c.x - x.x, floorY + 0.03, c.z - x.z) + inward, b = SIMD3(c.x + x.x, floorY + 0.03, c.z + x.z) + inward
            let dim = Dollhouse.measureNode(a, b, text: Dollhouse.sizeText(w.dimensions.x), tag: 0.24)
            dim.name = Dollhouse.sizeName
            built.scene.rootNode.addChildNode(dim)
        }
        // From higher up and further back than the dollhouse's corner view: the whole room in the space
        // above the panel, looking down into it (from the corner, close up, it showed one wall's top).
        let reach = centres.map { simd_distance($0, middle) }.max() ?? 2
        let r = Swift.max(2.5, reach * 2.6)
        built.camera.simdPosition = built.center + SIMD3(r * 0.25, r * 1.15, r * 0.75)
        built.camera.simdLook(at: built.center)
        if let w = room.walls.max(by: { $0.dimensions.y < $1.dimensions.y }) {
            // The ceiling height, up one corner.
            let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0) * (w.dimensions.x / 2)
            var inward = middle - c
            inward.y = 0
            inward = simd_length(inward) > 1e-3 ? simd_normalize(inward) * 0.12 : .zero
            let foot = SIMD3(c.x - x.x, floorY, c.z - x.z) + inward
            let dim = Dollhouse.measureNode(foot, foot + SIMD3(0, w.dimensions.y, 0),
                                            text: "Ceiling " + Dollhouse.sizeText(w.dimensions.y), tag: 0.24)
            dim.name = Dollhouse.sizeName
            built.scene.rootNode.addChildNode(dim)
        }
        Dollhouse.showSizes(built.scene.rootNode, showSizes)
        model = built
    }
}

/// The room in a scans list row: a 3D picture of it from above (the owner: "a preview of the room
/// instead of the icons"), across the row's full width ("the thumbnail isn't large enough to tell what
/// the scan is"); drawn once and kept in the scan's folder, redrawn when the wall photos arrive (they
/// drop it).
struct ScanThumbnail: View {
    @EnvironmentObject private var library: ScanLibrary
    let scan: SavedScan
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "cube.transparent").font(.title2).foregroundStyle(.secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: scan) { image = await Dollhouse.thumbnail(for: scan, library: library) }
    }
}

extension Dollhouse {
    /// Wide, for the full-width row (thumb.png was the small one beside the name).
    static let thumbnailFile = "thumb-wide.png"

    @MainActor
    static func thumbnail(for s: SavedScan, library: ScanLibrary) async -> UIImage? {
        let url = library.folder(s).appendingPathComponent(thumbnailFile)
        if let saved = UIImage(contentsOfFile: url.path) { return saved }
        try? FileManager.default.removeItem(at: library.folder(s).appendingPathComponent("thumb.png"))
        guard let room = try? JSONDecoder().decode(CapturedRoom.self, from: library.json(for: s)) else { return nil }
        let part = Part(room: room, elevations: library.elevations(for: s), photos: [], names: library.names(for: s),
                        floor: library.floorImage(for: s))
        let model = await Task.detached(priority: .utility) { build([part]) }.value
        // No name tags at this size; looking steeply down into the room from above one side, close enough
        // that the room fills the picture (it was a speck in the middle).
        model.scene.rootNode.childNodes.filter { $0.name?.hasPrefix("tag:") == true || $0.name == sizeName }.forEach { $0.removeFromParentNode() }
        let centres = room.walls.map { simd_make_float3($0.transform.columns.3) }
        let reach = centres.map { simd_distance($0, model.center) }.max() ?? 2
        let r = Swift.max(1.6, reach * 1.25)
        model.camera.simdPosition = model.center + SIMD3(r * 0.2, r * 1.25, r * 0.6)
        model.camera.simdLook(at: model.center)
        model.scene.background.contents = UIColor.clear
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = model.scene
        renderer.pointOfView = model.camera
        renderer.autoenablesDefaultLighting = true
        let image = renderer.snapshot(atTime: 0, with: CGSize(width: 960, height: 480), antialiasingMode: .multisampling4X)
        try? image.pngData()?.write(to: url)
        return image
    }
}

/// SceneKit's view with orbit controls, reporting the name of what's tapped.
struct SceneViewer: UIViewRepresentable {
    let model: Dollhouse.Model
    var walk = false
    var preferSurface = false
    /// The name of what was tapped (photo, object, wall, floor, mesh; nil for unnamed) and where on it.
    let onTap: (String?, SIMD3<Float>?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.scene = model.scene
        view.pointOfView = model.camera
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.target = SCNVector3(model.center.x, model.center.y, model.center.z)
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X  // smooth edges (2X looked jagged)
        view.preferredFramesPerSecond = 60
        view.backgroundColor = .systemGroupedBackground
        let c = context.coordinator
        view.addGestureRecognizer(UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:))))
        // Walking: one finger looks, two fingers walk and side-step, pinch steps forward.
        let look = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.look(_:)))
        look.maximumNumberOfTouches = 1
        let move = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.move(_:)))
        move.minimumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:)))
        for g in [look, move, pinch] as [UIGestureRecognizer] {
            g.delegate = c
            view.addGestureRecognizer(g)
        }
        return view
    }

    /// Walk: stand in the room at eye height, with the ceiling back on. Dollhouse: back to turning
    /// the model from outside, ceiling off.
    func updateUIView(_ view: SCNView, context: Context) {
        let c = context.coordinator
        c.preferSurface = preferSurface
        guard c.walking != walk else { return }
        c.walking = walk
        let camera = model.camera
        for node in model.scene.rootNode.childNodes where node.name?.hasPrefix("ceiling:") == true {
            node.isHidden = !walk
        }
        if walk {
            view.allowsCameraControl = false
            c.camera = camera
            c.position = model.eye
            c.yaw = 0
            c.pitch = -0.1
            c.apply()
        } else {
            camera.simdTransform = model.start
            view.allowsCameraControl = true
            view.defaultCameraController.interactionMode = .orbitTurntable
            view.defaultCameraController.target = SCNVector3(model.center.x, model.center.y, model.center.z)
        }
        view.pointOfView = camera
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let onTap: (String?, SIMD3<Float>?) -> Void
        var walking = false
        var preferSurface = false
        weak var camera: SCNNode?
        var position = SIMD3<Float>(0, 0, 0)
        var yaw: Float = 0
        var pitch: Float = 0
        init(onTap: @escaping (String?, SIMD3<Float>?) -> Void) { self.onTap = onTap }

        func apply() {
            camera?.simdPosition = position
            camera?.simdOrientation = simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)) * simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0))
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { walking || g is UITapGestureRecognizer }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            g is UIPinchGestureRecognizer || other is UIPinchGestureRecognizer
        }

        @objc func look(_ g: UIPanGestureRecognizer) {
            guard walking, let v = g.view else { return }
            let t = g.translation(in: v)
            g.setTranslation(.zero, in: v)
            yaw += Float(t.x) * 0.005
            pitch = Swift.min(1.2, Swift.max(-1.2, pitch + Float(t.y) * 0.005))
            apply()
        }

        @objc func move(_ g: UIPanGestureRecognizer) {
            guard walking, let v = g.view else { return }
            let t = g.translation(in: v)
            g.setTranslation(.zero, in: v)
            let forward = SIMD3<Float>(-sin(yaw), 0, -cos(yaw)), right = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
            position += forward * (Float(-t.y) * 0.008) + right * (Float(t.x) * 0.008)
            apply()
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            guard walking else { return }
            let forward = SIMD3<Float>(-sin(yaw), 0, -cos(yaw))
            position += forward * Float(g.scale - 1) * 1.5
            g.scale = 1
            apply()
        }

        /// Reports the first named thing hit (skipping tags and measurement marks), with the point
        /// on its surface.
        @objc func tap(_ g: UITapGestureRecognizer) {
            guard let view = g.view as? SCNView else { return }
            var named: [(String, SIMD3<Float>)] = []
            for hit in view.hitTest(g.location(in: view), options: nil) {
                var node: SCNNode? = hit.node
                while let n = node {
                    if let name = n.name {
                        if name.hasPrefix("measure") { break }
                        if ["photo:", "object:", "added:", "wall:", "floor:", "mesh:"].contains(where: { name.hasPrefix($0) }) {
                            named.append((name, hit.simdWorldCoordinates))
                            break
                        }
                    }
                    node = n.parent
                }
            }
            // Measuring lands on the real surface (the mesh) rather than a RoomPlan box in front of it.
            if preferSurface, let surface = named.first(where: { $0.0.hasPrefix("mesh:") }) {
                onTap(surface.0, surface.1)
            } else if let first = named.first {
                onTap(first.0, first.1)
            } else {
                onTap(nil, nil)
            }
        }
    }
}
