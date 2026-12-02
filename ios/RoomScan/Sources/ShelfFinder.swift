import simd

/// Finds built-in shelving in the LiDAR mesh from one point on it (the owner: "what if we used lidar to
/// better identify the space"). Shelves are flat, level boards: from the board nearest the point it
/// follows that board sideways to its ends, then looks for the other boards stacked in the same
/// footprint. Everything in the room's coordinates (y up).
enum ShelfFinder {
    struct Unit: Equatable {
        var front: SIMD3<Float>   // the middle of its front
        var normal: SIMD3<Float>  // out of its front, level, toward where it was seen from
        var along: SIMD3<Float>   // across its front, level
        var width: Float
        var height: Float
        var depth: Float
        var boards: [Float]       // the boards' heights, low to high
        var bottom: Float
        var top: Float

        /// "Shelving, 3 shelves, 182 × 40 cm"-style summary for the person to confirm.
        var summary: String {
            let n = boards.count
            return "\(n) shel\(n == 1 ? "f" : "ves"), \(Int((width * 100).rounded())) cm wide, \(Int((depth * 100).rounded())) cm deep"
        }
    }

    /// Triangles near the point, with what the search needs of each.
    private struct Tri { var c: SIMD3<Float>; var n: SIMD3<Float>; var area: Float; var v: [SIMD3<Float>] }

    static let cell: Float = 0.03

    /// - Parameters:
    ///   - point: where the crosshair met a surface (on a board, or the space above one)
    ///   - look: the way the camera faced (its front faces back toward it)
    ///   - wallAxes: the room's wall directions, level; shelves are built square to them
    ///   - floorY / ceilingY: left out of the boards
    static func find(positions: [SIMD3<Float>], faces: [UInt32], point p: SIMD3<Float>, look: SIMD3<Float>,
                     wallAxes: [SIMD3<Float>], floorY: Float, ceilingY: Float?) -> Unit? {
        // Near triangles only: a room's mesh is a few hundred thousand.
        var tris: [Tri] = []
        let reach: Float = 2.5
        for t in 0..<(faces.count / 3) {
            let a = positions[Int(faces[t * 3])], b = positions[Int(faces[t * 3 + 1])], c = positions[Int(faces[t * 3 + 2])]
            let ctr = (a + b + c) / 3
            let d = ctr - p
            guard abs(d.x) < reach, abs(d.z) < reach else { continue }
            let cr = simd_cross(b - a, c - a), l = simd_length(cr)
            guard l > 1e-8 else { continue }
            tris.append(Tri(c: ctr, n: cr / l, area: l / 2, v: [a, b, c]))
        }
        var ceiling = ceilingY ?? .infinity
        // The ceiling as the mesh has it: RoomPlan's wall tops can stand above it, and a closet's ceiling
        // came out as a fourth "board". The highest broad downward-facing layer near the walls' top.
        var down: [Int: Float] = [:]
        for t in tris where t.n.y < -0.92 { down[Int((t.c.y / 0.04).rounded(.down)), default: 0] += t.area }
        if let top = down.filter({ $0.value > 0.3 }).keys.max() {
            let y = Float(top) * 0.04
            if ceilingY.map({ y > $0 - 0.4 }) ?? (y > p.y + 0.3) { ceiling = Swift.min(ceiling, y) }
        }
        let level = tris.filter { abs($0.n.y) > 0.92 && $0.c.y > floorY + 0.06 && $0.c.y < ceiling - 0.08 }
        guard !level.isEmpty else { return nil }

        // Square to the wall the person faces.
        var flatLook = SIMD3<Float>(look.x, 0, look.z)
        guard simd_length(flatLook) > 1e-3 else { return nil }
        flatLook = simd_normalize(flatLook)
        var normal = -flatLook
        var best: Float = -1
        for axis in wallAxes {
            let a = simd_normalize(SIMD3(axis.x, 0, axis.z))
            let n = SIMD3<Float>(-a.z, 0, a.x)
            for s in [n, -n] where simd_dot(s, -flatLook) > best { best = simd_dot(s, -flatLook); normal = s }
        }
        let along = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), normal))
        func uv(_ q: SIMD3<Float>) -> SIMD2<Float> { SIMD2(simd_dot(q, along), simd_dot(q, normal)) }

        // The board: among the level surfaces at or below the point (the crosshair is often on what stands
        // on the shelf, or the wall above it), the highest that is nearly as wide as the widest there: the
        // top of a box on a shelf is level too, but narrow.
        let pp = uv(p)
        let near = level.filter { simd_distance(uv($0.c), pp) < 0.4 && $0.c.y < p.y + 0.08 && $0.c.y > p.y - 0.6 }
        var heights: [Float] = []
        for t in near.sorted(by: { $0.c.y > $1.c.y }) where !heights.contains(where: { abs($0 - t.c.y) < 0.04 }) {
            heights.append(t.c.y)
        }
        let candidates = heights.compactMap { h -> Board? in
            let seeds = near.filter { abs($0.c.y - h) < 0.04 }
            guard let seed = seeds.min(by: { simd_distance(uv($0.c), pp) < simd_distance(uv($1.c), pp) }) else { return nil }
            return board(level: level, height: h, seed: uv(seed.c), uv: uv)
        }
        guard let widest = candidates.map(\.width).max(), widest >= 0.25,
              let b = candidates.first(where: { $0.width >= widest * 0.7 }) else { return nil }
        let y0 = b.y, uLo = b.uLo, uHi = b.uHi, vLo = b.vLo, vHi = b.vHi
        let width = uHi - uLo, depth = vHi - vLo + cell
        guard width >= 0.25, depth >= 0.1, depth <= 0.9 else { return nil }

        // The other boards in that footprint: level layers covering most of its width (a box standing on
        // a shelf covers only part of it).
        let inside = level.filter {
            let q = uv($0.c)
            return q.x > uLo + 0.03 && q.x < uHi - 0.03 && q.y > vLo - 0.03 && q.y < vHi + 0.03
        }
        var layers: [Float: Set<Int>] = [:]
        for t in inside {
            let key = (t.c.y / 0.02).rounded() * 0.02
            layers[key, default: []].insert(Int(((uv(t.c).x - uLo) / 0.05).rounded(.down)))
        }
        let span = Swift.max(1, Int((width / 0.05).rounded(.up)))
        var boards = layers.filter { Float($0.value.count) / Float(span) >= 0.6 }.map(\.key).sorted()
        boards.append(y0)
        boards.sort()
        // A board's top and underside are one board (the mesh had a closet shelf's 8 cm apart).
        var merged: [Float] = []
        for b in boards { if let last = merged.last, b - last < 0.1 { continue } else { merged.append(b) } }

        let lowest = merged.first ?? y0, highest = merged.last ?? y0
        let bottom = lowest < floorY + 0.35 ? floorY : lowest
        let top = Swift.min(highest + 0.35, ceiling)
        let mid = (uLo + uHi) / 2
        let front = along * mid + normal * (vHi + cell / 2) + SIMD3(0, (bottom + top) / 2, 0)
        return Unit(front: front, normal: normal, along: along, width: width, height: top - bottom, depth: depth,
                    boards: merged, bottom: bottom, top: top)
    }

    private struct Board { var y: Float; var uLo: Float; var uHi: Float; var vLo: Float; var vHi: Float; var width: Float { uHi - uLo } }

    /// A board at about this height, from the point seen on it: its triangles on a grid, gaps of a cell
    /// closed (what stands on it hides it), the part joined to that point; its depth there, then along
    /// it as far as it keeps that depth (a board turning a corner stops there: the next wall is its own spot).
    private static func board(level: [Tri], height: Float, seed: SIMD2<Float>, uv: (SIMD3<Float>) -> SIMD2<Float>) -> Board? {
        var y0 = height
        let close = level.filter { abs($0.c.y - y0) < 0.02 && simd_distance(uv($0.c), seed) < 0.5 }
        let w = close.reduce(Float(0)) { $0 + $1.area }
        if w > 0 { y0 = close.reduce(Float(0)) { $0 + $1.c.y * $1.area } / w }
        let boardTris = level.filter { abs($0.c.y - y0) < 0.035 }
        guard !boardTris.isEmpty else { return nil }
        let grid = Grid(boardTris.flatMap { [$0.c] + $0.v }.map(uv))
        guard let start = grid.nearest(to: seed) else { return nil }
        let region = grid.flood(from: start)
        let here = region.filter { abs(grid.centre($0).x - seed.x) < 0.15 }
        guard let vLo = here.map({ grid.centre($0).y }).min(), let vHi = here.map({ grid.centre($0).y }).max() else { return nil }
        let band = region.filter { let v = grid.centre($0).y; return v > vLo - 0.04 && v < vHi + 0.04 }
        let columns = Set(band.map(\.x))
        var lo = start.x, hi = start.x
        while columns.contains(lo - 1) || columns.contains(lo - 2) { lo -= columns.contains(lo - 1) ? 1 : 2 }
        while columns.contains(hi + 1) || columns.contains(hi + 2) { hi += columns.contains(hi + 1) ? 1 : 2 }
        return Board(y: y0, uLo: grid.origin.x + Float(lo) * cell, uHi: grid.origin.x + Float(hi + 1) * cell, vLo: vLo, vHi: vHi)
    }

    /// Occupied cells of a level grid in (along, out) coordinates.
    private struct Grid {
        var origin: SIMD2<Float>
        var cells: Set<SIMD2<Int>>

        init(_ points: [SIMD2<Float>]) {
            let o = points.reduce(SIMD2<Float>(repeating: .infinity)) { simd_min($0, $1) }
            origin = o
            var c = Set<SIMD2<Int>>()
            for q in points {
                c.insert(SIMD2(Int(((q.x - o.x) / ShelfFinder.cell).rounded(.down)), Int(((q.y - o.y) / ShelfFinder.cell).rounded(.down))))
            }
            // Close one-cell gaps.
            var closed = c
            for k in c { for dx in -1...1 { for dy in -1...1 { if c.contains(k &+ SIMD2(2 * dx, 2 * dy)) { closed.insert(k &+ SIMD2(dx, dy)) } } } }
            cells = closed
        }

        func centre(_ k: SIMD2<Int>) -> SIMD2<Float> {
            origin + (SIMD2<Float>(Float(k.x), Float(k.y)) + 0.5) * ShelfFinder.cell
        }

        func nearest(to q: SIMD2<Float>) -> SIMD2<Int>? {
            cells.min { simd_distance(centre($0), q) < simd_distance(centre($1), q) }
        }

        func flood(from s: SIMD2<Int>) -> Set<SIMD2<Int>> {
            var seen: Set<SIMD2<Int>> = [s], stack = [s]
            while let k = stack.popLast() {
                for d in [SIMD2(1, 0), SIMD2(-1, 0), SIMD2(0, 1), SIMD2(0, -1)] {
                    let n = k &+ d
                    if cells.contains(n), !seen.contains(n) { seen.insert(n); stack.append(n) }
                }
            }
            return seen
        }
    }
}
