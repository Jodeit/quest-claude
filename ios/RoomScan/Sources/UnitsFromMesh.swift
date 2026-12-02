import Foundation
import RoomPlan
import simd

/// What the LiDAR mesh says about RoomPlan's storage units, now that the mesh builds during the room's
/// scan (the shared session): whether a unit RoomPlan left floating really stands on the floor, and
/// where its shelf boards are when the photos found no shelf edges.
///
/// The same closet's tall shelving came out floor-standing and 2.19 m high in one scan, and 46 cm off
/// the floor and 1.72 m high in the next ("sometimes it catches the storage on the back as floating and
/// sometimes not"); boxes on its shelves hid the edges the photos look for, so it had no openings
/// ("I was expecting to see the open dimensions for the shelves in the storage unit on the back wall").
enum UnitsFromMesh {
    /// A unit's frame: its middle, across its front (x), out of it (z), and its size.
    struct Box {
        var center: SIMD3<Float>
        var x: SIMD3<Float>
        var z: SIMD3<Float>
        var size: SIMD3<Float>  // width, height, depth
        var bottom: Float { center.y - size.y / 2 }
    }

    static func box(_ t: simd_float4x4, _ d: SIMD3<Float>) -> Box {
        func level(_ v: SIMD4<Float>) -> SIMD3<Float> {
            let h = SIMD3<Float>(v.x, 0, v.z), l = simd_length(h)
            return l > 1e-6 ? h / l : SIMD3(1, 0, 0)
        }
        return Box(center: simd_make_float3(t.columns.3), x: level(t.columns.0), z: level(t.columns.2), size: d)
    }

    /// Whether the space under a unit is filled down to the floor: mesh in its footprint in most 5 cm
    /// layers between the floor and its bottom. A unit over a hanging rail stands well above the floor's
    /// reach (only units starting under 80 cm up are looked at); one RoomPlan cut short stands on boxes
    /// and its own lower shelves.
    static func standsOnFloor(_ b: Box, floorY: Float, mesh: LiDARMesh) -> Bool {
        let gap = b.bottom - floorY
        guard gap > 0.08, gap < 0.8, b.size.y > 0.6 else { return false }
        let layers = Int(((gap - 0.07) / 0.05).rounded(.down))
        guard layers > 0 else { return false }
        var counts = [Int](repeating: 0, count: layers)
        let hw = b.size.x / 2 - 0.05, hd = b.size.z / 2
        for p in mesh.positions {
            let y = p.y - floorY - 0.05
            guard y >= 0, y < Float(layers) * 0.05 else { continue }
            let l = p - b.center
            guard abs(simd_dot(l, b.x)) < hw, abs(simd_dot(l, b.z)) < hd else { continue }
            counts[Int(y / 0.05)] += 1
        }
        let filled = counts.filter { $0 >= 3 }.count
        return Float(filled) / Float(layers) >= 0.6
    }

    /// Its shelf boards' tops, metres up from its bottom, lowest first: level, upward-facing layers of the
    /// mesh inside its footprint that cover most of its width (a box standing on a shelf covers only part
    /// of it; a board's front strip shows even with boxes on it). Its own top is left out.
    static func boards(_ b: Box, mesh: LiDARMesh) -> [Float] { boards(b, mesh: mesh, coverage: nil) }

    /// `coverage`: filled with each 2 cm layer's share of the width, for tuning.
    static func boards(_ b: Box, mesh: LiDARMesh, coverage: UnsafeMutablePointer<[Float: Float]>?) -> [Float] {
        var layers: [Int: Set<Int>] = [:]
        let hw = b.size.x / 2 - 0.03, hd = b.size.z / 2 + 0.05
        for t in 0..<mesh.triangleCount {
            let p0 = mesh.positions[Int(mesh.faces[t * 3])], p1 = mesh.positions[Int(mesh.faces[t * 3 + 1])]
            let p2 = mesh.positions[Int(mesh.faces[t * 3 + 2])]
            let cr = simd_cross(p1 - p0, p2 - p0), l = simd_length(cr)
            guard l > 1e-8, cr.y / l > 0.92 else { continue }
            let c = (p0 + p1 + p2) / 3
            let y = c.y - b.bottom
            guard y > 0.04, y < b.size.y - 0.03 else { continue }
            let d = c - b.center
            let u = simd_dot(d, b.x)
            guard abs(u) < hw, abs(simd_dot(d, b.z)) < hd else { continue }
            layers[Int((y / 0.02).rounded()), default: []].insert(Int(((u + hw) / 0.05).rounded(.down)))
        }
        let span = Swift.max(1, Int((2 * hw / 0.05).rounded(.up)))
        // A board's top over three 2 cm layers together (the mesh's surface wavers a centimetre or two), and
        // 40% of the width: boxes on the boards of a closet's cubby unit hid more than half of each.
        var share: [Int: Float] = [:]
        for k in layers.keys {
            let cols = (layers[k - 1] ?? []).union(layers[k] ?? []).union(layers[k + 1] ?? [])
            share[k] = Float(cols.count) / Float(span)
        }
        if let coverage { for (k, v) in share { coverage.pointee[Float(k) * 0.02] = v } }
        // The best layer of each run of qualifying layers.
        var found: [Float] = []
        var best: (k: Int, v: Float)?
        for k in share.keys.sorted() {
            guard let v = share[k], v >= 0.4 else { continue }
            if let b = best, k - b.k <= 4 {
                if v > b.v { best = (k, v) }
            } else {
                if let b = best { found.append(Float(b.k) * 0.02) }
                best = (k, v)
            }
        }
        if let b = best { found.append(Float(b.k) * 0.02) }
        found = found.filter { $0 > 0.1 }
        // A board's top and its neighbour bins are one board.
        var merged: [Float] = []
        for y in found { if let last = merged.last, y - last < 0.08 { merged[merged.count - 1] = y } else { merged.append(y) } }
        return merged
    }

    /// The room's JSON with each floating unit that really stands on the floor taken down to it: every
    /// view (plan, 3D, report, measurements) reads the room from it. Returns the units changed.
    static func ground(_ json: Data, mesh: LiDARMesh) -> (Data, [Int]) {
        guard var root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let walls = root["walls"] as? [[String: Any]],
              var objects = root["objects"] as? [[String: Any]] else { return (json, []) }
        let floors = walls.compactMap { w -> Float? in
            guard let t = w["transform"] as? [Double], t.count == 16, let d = w["dimensions"] as? [Double], d.count == 3 else { return nil }
            return Float(t[13] - d[1] / 2)
        }
        guard let floorY = floors.min() else { return (json, []) }
        var changed: [Int] = []
        for i in objects.indices {
            guard let t = objects[i]["transform"] as? [Double], t.count == 16,
                  let d = objects[i]["dimensions"] as? [Double], d.count == 3 else { continue }
            let m = simd_float4x4(SIMD4(Float(t[0]), Float(t[1]), Float(t[2]), Float(t[3])),
                                  SIMD4(Float(t[4]), Float(t[5]), Float(t[6]), Float(t[7])),
                                  SIMD4(Float(t[8]), Float(t[9]), Float(t[10]), Float(t[11])),
                                  SIMD4(Float(t[12]), Float(t[13]), Float(t[14]), Float(t[15])))
            let b = box(m, SIMD3(Float(d[0]), Float(d[1]), Float(d[2])))
            guard standsOnFloor(b, floorY: floorY, mesh: mesh) else { continue }
            let top = Double(b.center.y + b.size.y / 2)
            var nt = t, nd = d
            nd[1] = top - Double(floorY)
            nt[13] = Double(floorY) + nd[1] / 2
            objects[i]["transform"] = nt
            objects[i]["dimensions"] = nd
            changed.append(i)
        }
        guard !changed.isEmpty else { return (json, []) }
        root["objects"] = objects
        guard let out = try? JSONSerialization.data(withJSONObject: root),
              (try? JSONDecoder().decode(CapturedRoom.self, from: out)) != nil else { return (json, []) }
        return (out, changed)
    }

    /// Fronts whose photos found no shelf edges get the mesh's boards (each board's underside, as the
    /// photo's edges are, a typical board's thickness under its top), marked confirmed. An added spot's
    /// boards come from its own find.
    static func fillShelves(_ fronts: [StorageFront], room: CapturedRoom, mesh: LiDARMesh?, added: [AddedSpot]) -> [StorageFront] {
        var out = fronts
        for i in out.indices where out[i].shelves.isEmpty {
            var tops: [Float] = []
            if out[i].object < room.objects.count, let mesh {
                let o = room.objects[out[i].object]
                tops = boards(box(o.transform, o.dimensions), mesh: mesh)
            } else if let a = added.first(where: { $0.object == out[i].object }), let b = a.boards {
                let bottom = a.frontPoint.y - a.height / 2
                tops = b.map { $0 - bottom }.filter { $0 > 0.04 && $0 < a.height - 0.03 }
            }
            guard !tops.isEmpty else { continue }
            out[i].shelves = tops.map { Swift.max(0, $0 - StorageFront.typicalShelf) }
            out[i].confirmed = tops.map { _ in true }
        }
        return out
    }
}
