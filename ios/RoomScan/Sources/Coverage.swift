import RoomPlan
import SwiftUI
import simd

/// How much of each wall the kept frames have seen, for guiding the scan: walls are cut into
/// 30 cm cells, and a cell counts once some frame saw it from the room side, reasonably head-on,
/// within 5 m. The same test the elevations depend on, without the occlusion check (it's live).
struct CoverageSnapshot {
    struct Wall: Identifiable {
        let id: Int
        let key: UUID           // RoomPlan's identifier: stays with the wall when the list reorders
        let a, b: SIMD2<Float>  // ends on the floor, top view (ARKit x, z)
        let length: Float
        let fraction: Float
    }

    /// A patch of wall or floor no kept frame has seen yet: its corners in the world, a hair off the
    /// surface toward the room. Only the gaps are kept (the overlay draws nothing else), with no
    /// heap array per cell, since the overlay walks them 15 times a second.
    struct Gap {
        let a, b, c, d: SIMD3<Float>
    }

    var walls: [Wall]
    var gaps: [Gap] = []
    var camera: SIMD2<Float>
    var heading: SIMD2<Float>  // where the phone points, top view, unit length
    var overall: Float         // length-weighted
    var hint: String?
    var weakWalls: Int         // longer than 60 cm and under 80% covered
    var label = "Wall photos"  // what the percentage is of
    /// Share of the floor within 2 m of the phone that some kept photo has seen, nil before any floor
    /// is known. The 360 views fill unseen floor by copying seen floor, which is where they go wrong.
    var floorNear: Float?
    /// The wall the hint is about. Passed back into the next computation, so the hint stays on one
    /// wall until it turns green instead of jumping to whichever is weakest that second.
    var target: UUID?
}

/// Whether RoomPlan's walls close round the room, top view: every end of every wall meets another wall
/// (at a corner, or against its side). Two walls of a corner, or three of four, leave ends open.
/// An open-plan room with a wall missing never closes, so this only ever asks, never blocks.
enum Outline {
    struct Check: Equatable {
        var walls: Int
        var openEnds: Int
        var closed: Bool { walls >= 3 && openEnds == 0 }
    }

    /// How close two walls' ends (or an end and another wall) count as meeting: RoomPlan's corners
    /// are usually within a few centimetres, but walls found early can stop short.
    static let reach: Float = 0.4

    static func check(_ room: CapturedRoom) -> Check {
        let segs: [(SIMD2<Float>, SIMD2<Float>)] = room.walls.compactMap { w in
            guard w.dimensions.x > 0.3 else { return nil }
            let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0)
            let half = x * (w.dimensions.x / 2)
            return (SIMD2(c.x - half.x, c.z - half.z), SIMD2(c.x + half.x, c.z + half.z))
        }
        var open = 0
        for (i, s) in segs.enumerated() {
            for end in [s.0, s.1] where !segs.indices.contains(where: { $0 != i && distance(end, segs[$0]) < reach }) {
                open += 1
            }
        }
        return Check(walls: segs.count, openEnds: open)
    }

    private static func distance(_ p: SIMD2<Float>, _ s: (SIMD2<Float>, SIMD2<Float>)) -> Float {
        let d = s.1 - s.0
        let len2 = simd_length_squared(d)
        let t = len2 > 0 ? simd_clamp(simd_dot(p - s.0, d) / len2, 0, 1) : 0
        return simd_distance(p, s.0 + d * t)
    }
}

enum Coverage {
    private static let cell: Float = 0.3

    /// The wall to send the person to: the one the hint was already about while it still needs work,
    /// else the weakest. A feedback session showed the hint going left, behind, ahead within three
    /// seconds as the weakest wall changed under a person turning round.
    private static func target(_ walls: [CoverageSnapshot.Wall], prefer: UUID?, skip: Set<UUID> = []) -> CoverageSnapshot.Wall? {
        let open = walls.filter { $0.length > 0.6 && $0.fraction < 0.85 && !skip.contains($0.key) }
        if let prefer, let w = open.first(where: { $0.key == prefer }) { return w }
        return open.min(by: { $0.fraction < $1.fraction })
    }

    /// `skip`: walls the hint has given up on (no better after a while: the rest of them can't be seen
    /// from where the person can stand), left out of the hint but not out of the map or the counts.
    static func compute(room: CapturedRoom, frames: [Keyframe], camera: simd_float4x4, target prefer: UUID? = nil,
                        skip: Set<UUID> = []) -> CoverageSnapshot {
        let cams = frames.map(Cam.init)
        let camPos = simd_make_float3(camera.columns.3)
        let flatCam = SIMD2(camPos.x, camPos.z)
        var heading = SIMD2(-camera.columns.2.x, -camera.columns.2.z)
        heading = simd_length(heading) > 1e-4 ? simd_normalize(heading) : SIMD2(0, -1)

        // A frame only counts where no other wall stands between it and the patch: on a real scan the
        // room's frames "saw" a closet's walls through the closet's wall, the map called them covered,
        // and nobody was told to go in, so their elevations came out with holes.
        let occluders = WallElevations.Occluders(room)
        var walls: [CoverageSnapshot.Wall] = []
        var gaps: [CoverageSnapshot.Gap] = []
        for (i, w) in room.walls.enumerated() where w.dimensions.x > 0.3 && w.dimensions.y > 0.3 {
            // The room side is where the cameras mostly were (as for the elevations).
            let c = simd_make_float3(w.transform.columns.3)
            let z = simd_make_float3(w.transform.columns.2)
            var side: Float = 0
            for k in cams where simd_distance(k.position, c) < 8 { side += simd_dot(k.position - c, z) > 0 ? 1 : -1 }
            if side == 0 { side = simd_dot(camPos - c, z) }
            let f = WallFrame(w, flipped: side < 0)
            let nu = Swift.max(1, Int(f.width / cell)), nv = Swift.max(1, Int(f.height / cell))
            var covered = 0
            let du = f.width / Float(nu), dv = f.height / Float(nv)
            // Only frames that could see some of this wall: on its room side (every point of a flat
            // wall is then too) and within reach of its farthest corner. Usually a small share of
            // them, and the per-cell test is the costly part.
            let reach = Cam.maxDistance + simd_length(SIMD2(f.width, f.height)) / 2
            let near = cams.filter { simd_dot($0.position - f.center, f.normal) > Cam.minDistance * Cam.minFacing
                && simd_distance($0.position, f.center) < reach }
            let lift = f.normal * 0.01  // a hair off the wall, toward the room, so it's drawn in front of it
            for a in 0..<nu {
                for b in 0..<nv {
                    let p = f.world(u: (Float(a) + 0.5) * du, v: (Float(b) + 0.5) * dv)
                    if near.contains(where: { $0.sees(p, normal: f.normal) && !occluders.blocked($0.position, p, skip: i) }) {
                        covered += 1; continue
                    }
                    let u0 = Float(a) * du, u1 = u0 + du, v0 = Float(b) * dv, v1 = v0 + dv
                    gaps.append(.init(a: f.world(u: u0, v: v0) + lift, b: f.world(u: u1, v: v0) + lift,
                                      c: f.world(u: u1, v: v1) + lift, d: f.world(u: u0, v: v1) + lift))
                }
            }
            let left = f.world(u: 0, v: 0), right = f.world(u: f.width, v: 0)
            walls.append(.init(id: i, key: w.identifier, a: SIMD2(left.x, left.z), b: SIMD2(right.x, right.z), length: f.width,
                               fraction: Float(covered) / Float(nu * nv)))
        }

        let floor = floorCells(room: room, cams: cams, around: camPos, occluders: occluders)
        gaps += floor.gaps

        let total = walls.reduce(Float(0)) { $0 + $1.length }
        let overall = total > 0 ? walls.reduce(Float(0)) { $0 + $1.fraction * $1.length } / total : 0
        // Tuned on real scans: walls about 70% covered already showed clear gray gaps, and a window wall
        // the map put at 75% (once walls in the way counted) came out with a hole in its elevation.
        let weak = walls.filter { $0.length > 0.6 && $0.fraction < 0.8 }
        // The quick pass: its job is the room itself (walls, openings, where the units stand), the frame
        // everything detailed later is placed in. The person is quoting an organizing job on a home
        // visit, as an alternative to a few photos and a tape: no chasing wall photos to green, or the
        // floor, here. Once the walls close round the room it's done; units that matter get detailed
        // after. (A session spent 1¼ of its 2½ minutes after the room had closed, on photo coverage.)
        var hint: String?
        if !walls.isEmpty {
            let outline = Outline.check(room)
            // Said plainly when walls' photos have gaps: "That's the whole room" with three walls weak had the
            // person think the scan had all it needed, and the report's elevations came out half gray.
            let thin = weak.count
            hint = !outline.closed ? "Keep walking round the edge of the room to find the rest of its walls."
                : thin == 0 ? "That's the whole room. Tap Done, then detail the spots where product goes."
                : "All its walls are found, but \(thin == 1 ? "one has" : "\(thin) have") gaps in the photos (red or orange on the map, "
                  + "gray in the report). Sweep \(thin == 1 ? "it" : "them") for wall photos, or tap Done."
        }
        return CoverageSnapshot(walls: walls, gaps: gaps, camera: flatCam, heading: heading, overall: overall, hint: hint,
                                weakWalls: weak.count, floorNear: floor.fraction, target: nil)
    }

    /// For the photo-real pass: how much of each RoomPlan wall the LiDAR mesh has reached, on a 10 cm
    /// grid (a cell counts once a mesh vertex lies within 6 cm of the wall there, or a triangle lying
    /// within 6 cm of it covers the cell's centre; doors, windows and openings left out). On a real
    /// scan the closet walls came out 66-83% covered while the main walls were 86-100%: this is what
    /// points the scanner back at them. `points` (and `faces`, three indices into them per triangle)
    /// in RoomPlan's coordinates. The floor around the phone is judged from the kept photos
    /// (`frames`), as in `compute`.
    static func fromMesh(room: CapturedRoom, points: [SIMD3<Float>], faces: [UInt32] = [], frames: [Keyframe],
                         camera: simd_float4x4, target prefer: UUID? = nil) -> CoverageSnapshot {
        let camPos = simd_make_float3(camera.columns.3)
        let flatCam = SIMD2(camPos.x, camPos.z)
        var heading = SIMD2(-camera.columns.2.x, -camera.columns.2.z)
        heading = simd_length(heading) > 1e-4 ? simd_normalize(heading) : SIMD2(0, -1)
        let centres = room.walls.map { simd_make_float3($0.transform.columns.3) }
        let centroid = centres.isEmpty ? SIMD3<Float>(0, 0, 0) : centres.reduce(.zero, +) / Float(centres.count)
        let holes = room.doors + room.windows + room.openings
        let step: Float = 0.1
        var walls: [CoverageSnapshot.Wall] = [], gaps: [CoverageSnapshot.Gap] = []
        for (i, w) in room.walls.enumerated() where w.dimensions.x > 0.3 && w.dimensions.y > 0.3 {
            let c = simd_make_float3(w.transform.columns.3), z = simd_make_float3(w.transform.columns.2)
            let f = WallFrame(w, flipped: simd_dot(centroid - c, z) < 0)
            let nu = Swift.max(1, Int(f.width / step)), nv = Swift.max(1, Int(f.height / step))
            var hit = [Bool](repeating: false, count: nu * nv)
            // Distance from the wall's plane first: one dot product rejects nearly every point.
            let n = f.normal, offset = simd_dot(f.center, n)
            points.withUnsafeBufferPointer { buf in
                for p in buf {
                    guard abs(simd_dot(p, n) - offset) < 0.06 else { continue }
                    let l = f.local(p)
                    guard l.u >= 0, l.u < f.width, l.v >= 0, l.v < f.height else { continue }
                    hit[Swift.min(nv - 1, Int(l.v / step)) * nu + Swift.min(nu - 1, Int(l.u / step))] = true
                }
            }
            // And the triangles lying on the wall, over every cell they cover. ARKit meshes a flat wall
            // with big triangles and few vertices, so vertices alone left most cells of a fully meshed
            // wall empty: a feedback session stalled at about 40% after three complete spots.
            if !faces.isEmpty {
                points.withUnsafeBufferPointer { P in
                    faces.withUnsafeBufferPointer { F in
                        var t = 0
                        while t + 2 < F.count {
                            let i0 = Int(F[t]), i1 = Int(F[t + 1]), i2 = Int(F[t + 2])
                            t += 3
                            guard i0 < P.count, i1 < P.count, i2 < P.count else { continue }
                            let p0 = P[i0], p1 = P[i1], p2 = P[i2]
                            guard abs(simd_dot(p0, n) - offset) < 0.06, abs(simd_dot(p1, n) - offset) < 0.06,
                                  abs(simd_dot(p2, n) - offset) < 0.06 else { continue }
                            let a = f.local(p0), b = f.local(p1), c = f.local(p2)
                            let a2 = SIMD2(a.u, a.v), b2 = SIMD2(b.u, b.v), c2 = SIMD2(c.u, c.v)
                            let lo = simd_min(a2, simd_min(b2, c2)), hi = simd_max(a2, simd_max(b2, c2))
                            let cu0 = Swift.max(0, Int(floor(lo.x / step))), cu1 = Swift.min(nu - 1, Int(floor(hi.x / step)))
                            let cv0 = Swift.max(0, Int(floor(lo.y / step))), cv1 = Swift.min(nv - 1, Int(floor(hi.y / step)))
                            guard cu0 <= cu1, cv0 <= cv1 else { continue }
                            func edge(_ p: SIMD2<Float>, _ q: SIMD2<Float>, _ r: SIMD2<Float>) -> Float {
                                (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
                            }
                            let area = edge(a2, b2, c2)
                            guard abs(area) > 1e-8 else { continue }
                            for cv in cv0...cv1 {
                                for cu in cu0...cu1 {
                                    let m = SIMD2((Float(cu) + 0.5) * step, (Float(cv) + 0.5) * step)
                                    let w0 = edge(b2, c2, m), w1 = edge(c2, a2, m), w2 = edge(a2, b2, m)
                                    let inside = area > 0 ? (w0 >= 0 && w1 >= 0 && w2 >= 0) : (w0 <= 0 && w1 <= 0 && w2 <= 0)
                                    if inside { hit[cv * nu + cu] = true }
                                }
                            }
                        }
                    }
                }
            }
            // The doors, windows and openings in this wall, once per wall rather than per cell.
            let wallHoles: [(centre: SIMD3<Float>, along: SIMD3<Float>, half: SIMD2<Float>)] = holes.compactMap { h in
                let hc = simd_make_float3(h.transform.columns.3)
                guard abs(simd_dot(hc - c, f.normal)) < 0.3 else { return nil }
                return (hc, simd_normalize(simd_make_float3(h.transform.columns.0)), SIMD2(h.dimensions.x, h.dimensions.y) / 2)
            }
            var covered = 0, counted = 0
            let lift = f.normal * 0.01
            for a in 0..<nu {
                for b in 0..<nv {
                    let u0 = Float(a) * f.width / Float(nu), u1 = u0 + f.width / Float(nu)
                    let v0 = Float(b) * f.height / Float(nv), v1 = v0 + f.height / Float(nv)
                    let mid = f.world(u: (u0 + u1) / 2, v: (v0 + v1) / 2)
                    let inHole = wallHoles.contains { h in
                        abs(simd_dot(mid - h.centre, h.along)) < h.half.x && abs(mid.y - h.centre.y) < h.half.y
                    }
                    if inHole { continue }
                    counted += 1
                    if hit[b * nu + a] { covered += 1; continue }
                    gaps.append(.init(a: f.world(u: u0, v: v0) + lift, b: f.world(u: u1, v: v0) + lift,
                                      c: f.world(u: u1, v: v1) + lift, d: f.world(u: u0, v: v1) + lift))
                }
            }
            let left = f.world(u: 0, v: 0), right = f.world(u: f.width, v: 0)
            walls.append(.init(id: i, key: w.identifier, a: SIMD2(left.x, left.z), b: SIMD2(right.x, right.z), length: f.width,
                               fraction: counted > 0 ? Float(covered) / Float(counted) : 1))
        }
        let floor = floorCells(room: room, cams: frames.map(Cam.init), around: camPos, occluders: WallElevations.Occluders(room))
        gaps += floor.gaps
        let total = walls.reduce(Float(0)) { $0 + $1.length }
        let overall = total > 0 ? walls.reduce(Float(0)) { $0 + $1.fraction * $1.length } / total : 0
        var hint: String?
        let worst = target(walls, prefer: prefer)
        if let worst {
            // The pass works spot by spot (StopTracker): send the person to the next spot, near the
            // wall the mesh hasn't reached. One full turn from the middle of a room left every wall
            // red at about 36%: the mesh needs the phone closer than that.
            hint = "Walk toward the wall \(direction(of: (worst.a + worst.b) / 2, from: flatCam, heading: heading)) "
                + "(red or orange on the map), stop about a metre from it and turn slowly all the way round."
        } else if let f = floor.fraction, f < floorHintBelow {
            hint = floorHint
        } else if !walls.isEmpty {
            hint = "The walls are well covered. Sweep any shelves and furniture you'll want to measure, then Finish."
        }
        return CoverageSnapshot(walls: walls, gaps: gaps, camera: flatCam, heading: heading, overall: overall, hint: hint,
                                weakWalls: walls.filter { $0.length > 0.6 && $0.fraction < 0.8 }.count, label: "3D scan",
                                floorNear: floor.fraction, target: worst?.key)
    }

    private static let floorReach: Float = 2
    private static let floorHintBelow: Float = 0.6
    private static let floorHint = "Tip the phone down and sweep the floor around you: it stays gray until a photo has seen it."

    /// 30 cm floor cells within `floorReach` of the phone (inside RoomPlan's floor outline, or the
    /// walls' box when there is none), each covered once a kept frame saw it from above; and the
    /// covered share, nil when there are no cells.
    private static func floorCells(room: CapturedRoom, cams: [Cam], around camPos: SIMD3<Float>, occluders: WallElevations.Occluders)
        -> (gaps: [CoverageSnapshot.Gap], fraction: Float?) {
        guard !room.walls.isEmpty else { return ([], nil) }
        let floorY = room.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0
        var outlines: [[SIMD2<Float>]] = []
        for f in room.floors where f.polygonCorners.count >= 3 {
            let t = f.transform
            let o = simd_make_float3(t.columns.3), ax = simd_make_float3(t.columns.0), ay = simd_make_float3(t.columns.1)
            outlines.append(f.polygonCorners.map { c in
                let w = o + c.x * ax + c.y * ay
                return SIMD2(w.x, w.z)
            })
        }
        var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var hi = -lo
        for w in room.walls {
            let c = simd_make_float3(w.transform.columns.3), x = simd_make_float3(w.transform.columns.0)
            for e in [c - x * w.dimensions.x / 2, c + x * w.dimensions.x / 2] {
                lo = simd_min(lo, SIMD2(e.x, e.z)); hi = simd_max(hi, SIMD2(e.x, e.z))
            }
        }
        func inside(_ p: SIMD2<Float>) -> Bool {
            if outlines.isEmpty { return p.x > lo.x && p.x < hi.x && p.y > lo.y && p.y < hi.y }
            return outlines.contains { poly in
                var inPoly = false
                var j = poly.count - 1
                for i in 0..<poly.count {
                    let a = poly[i], b = poly[j]
                    if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inPoly.toggle() }
                    j = i
                }
                return inPoly
            }
        }
        let up = SIMD3<Float>(0, 1, 0)
        let n = Int(ceil(floorReach / cell))
        let gx = (camPos.x / cell).rounded(.down), gz = (camPos.z / cell).rounded(.down)
        // Only frames above the floor and, across it, within reach of the cells round the phone.
        let reach = Cam.maxDistance + floorReach
        let flat = SIMD2(camPos.x, camPos.z)
        let near = cams.filter { $0.position.y - floorY > Cam.minDistance * Cam.minFacing
            && simd_distance(SIMD2($0.position.x, $0.position.z), flat) < reach }
        var gaps: [CoverageSnapshot.Gap] = []
        var covered = 0, total = 0
        for i in -n...n {
            for j in -n...n {
                let x0 = (gx + Float(i)) * cell, z0 = (gz + Float(j)) * cell
                let mid = SIMD2(x0 + cell / 2, z0 + cell / 2)
                guard simd_distance(mid, SIMD2(camPos.x, camPos.z)) < floorReach, inside(mid) else { continue }
                let p = SIMD3(mid.x, floorY, mid.y)
                total += 1
                if near.contains(where: { $0.sees(p, normal: up) && !occluders.blocked($0.position, p, skip: -1) }) { covered += 1; continue }
                let y = floorY + 0.01  // a hair above the floor, so it's drawn over it
                gaps.append(.init(a: SIMD3(x0, y, z0), b: SIMD3(x0 + cell, y, z0),
                                  c: SIMD3(x0 + cell, y, z0 + cell), d: SIMD3(x0, y, z0 + cell)))
            }
        }
        return (gaps, total == 0 ? nil : Float(covered) / Float(total))
    }

    /// "ahead", "to your left", "to your right" or "behind you", as the phone points now.
    private static func direction(of p: SIMD2<Float>, from cam: SIMD2<Float>, heading: SIMD2<Float>) -> String {
        let d = p - cam
        guard simd_length(d) > 1e-3 else { return "here" }
        let u = simd_normalize(d)
        let ahead = simd_dot(u, heading)
        // Top view with x right and z toward the viewer: positive cross is clockwise, to the right.
        let cross = heading.x * u.y - heading.y * u.x
        if ahead > 0.8 { return "ahead" }
        if ahead < -0.35 { return "behind you" }
        return cross > 0 ? "to your right" : "to your left"
    }

    private struct Cam {
        /// What counts as seeing a point: between these distances, and facing it at least this much.
        static let minDistance: Float = 0.3, maxDistance: Float = 5, minFacing: Float = 0.25
        let inverse: simd_float4x4
        let position: SIMD3<Float>
        let fx, fy, cx, cy, w, h: Float

        init(_ k: Keyframe) {
            let pose = k.pose
            inverse = pose.inverse
            position = simd_make_float3(pose.columns.3)
            fx = k.fx; fy = k.fy; cx = k.cx; cy = k.cy
            w = Float(k.width); h = Float(k.height)
        }

        func sees(_ p: SIMD3<Float>, normal: SIMD3<Float>) -> Bool {
            let toCam = position - p
            let dist = simd_length(toCam)
            guard dist > Cam.minDistance, dist < Cam.maxDistance, simd_dot(toCam, normal) > Cam.minFacing * dist else { return false }
            let c = inverse * SIMD4(p, 1)
            let depth = -c.z
            guard depth > 0.3 else { return false }
            let x = cx + fx * c.x / depth, y = cy - fy * c.y / depth
            return x > w * 0.04 && x < w * 0.96 && y > h * 0.04 && y < h * 0.96
        }
    }
}

/// The walls from above, turned so the way the phone points is up, coloured by coverage.
struct CoverageMap: View {
    /// Three colours, not a gradient: a hint naming a wall "until it turns green" has to mean the
    /// same thing on the map (a gradient showed 75% as green while the hint still named the wall).
    /// Green from 85%, where the hints stop asking; orange below, red under half.
    static func color(_ fraction: Float) -> Color {
        fraction >= 0.85 ? .green : fraction >= 0.5 ? .orange : .red
    }

    let snapshot: CoverageSnapshot
    /// The room scan's own map (photo coverage there is no longer the job); the 3D pass keeps its colours.
    private var quickPass: Bool { snapshot.label == "Wall photos" }

    var body: some View {
        VStack(spacing: 4) {
            Canvas { ctx, size in
                let s = snapshot
                // Turn so the heading points up the screen, and fit the walls around the phone.
                let angle = atan2(s.heading.y, s.heading.x)
                let phi = -Float.pi / 2 - angle
                let cs = cos(phi), sn = sin(phi)
                func rel(_ p: SIMD2<Float>) -> SIMD2<Float> {
                    let d = p - s.camera
                    return SIMD2(cs * d.x - sn * d.y, sn * d.x + cs * d.y)
                }
                let reach = s.walls.flatMap { [rel($0.a), rel($0.b)] }.map { Swift.max(abs($0.x), abs($0.y)) }.max() ?? 3
                let scale = CGFloat(Float(Swift.min(size.width, size.height)) / 2 / Swift.max(1.5, Swift.min(reach, 7)) * 0.92)
                let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                func pt(_ p: SIMD2<Float>) -> CGPoint {
                    let r = rel(p)
                    return CGPoint(x: mid.x + CGFloat(r.x) * scale, y: mid.y + CGFloat(r.y) * scale)
                }
                for w in s.walls {
                    var path = Path()
                    path.move(to: pt(w.a))
                    path.addLine(to: pt(w.b))
                    // The quick pass shows the room taking shape, walls in white: its coverage colours
                    // read as work left (red, orange) beside a hint saying the room was done.
                    ctx.stroke(path, with: .color(quickPass ? .white : CoverageMap.color(w.fraction)),
                               style: StrokeStyle(lineWidth: 4, lineCap: .round))
                }
                var wedge = Path()
                wedge.move(to: mid)
                wedge.addLine(to: CGPoint(x: mid.x - 9, y: mid.y - 18))
                wedge.addLine(to: CGPoint(x: mid.x + 9, y: mid.y - 18))
                wedge.closeSubpath()
                ctx.fill(wedge, with: .color(.white.opacity(0.5)))
                ctx.fill(Path(ellipseIn: CGRect(x: mid.x - 4, y: mid.y - 4, width: 8, height: 8)), with: .color(.white))
            }
            .frame(width: 130, height: 130)
            Text(quickPass ? "\(snapshot.walls.count) wall\(snapshot.walls.count == 1 ? "" : "s")"
                 : "\(snapshot.label) \(Int(snapshot.overall * 100))%").font(.caption2.weight(.semibold))
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// The photo-real pass's stop as a ring that turns with the phone (the way it points is up): the
/// 30-degree sectors already photographed in green, and whether the floor and ceiling have been
/// looked at. Done only when all three are.
struct StopRing: View {
    let progress: StopProgress

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Canvas { ctx, size in
                    let n = StopTracker.sectorCount
                    let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                    let radius = Swift.min(size.width, size.height) / 2 - 7
                    // Same top view as the coverage map (x right, z down the screen), turned so the
                    // phone's heading points up. A yaw of y faces (sin y, cos y) there.
                    let h = SIMD2(sin(progress.yaw), cos(progress.yaw))
                    let phi = -Float.pi / 2 - atan2(h.y, h.x)
                    let cs = cos(phi), sn = sin(phi)
                    let half = Angle.degrees(180 / Double(n) - 2)
                    for s in 0..<n {
                        let yaw = (Float(s) + 0.5) / Float(n) * 2 * Float.pi - Float.pi
                        let d = SIMD2(sin(yaw), cos(yaw))
                        let r = SIMD2(cs * d.x - sn * d.y, sn * d.x + cs * d.y)
                        let a = Angle.radians(Double(atan2(r.y, r.x)))
                        var arc = Path()
                        arc.addArc(center: mid, radius: radius, startAngle: a - half, endAngle: a + half, clockwise: false)
                        let done = progress.sectors.contains(s)
                        ctx.stroke(arc, with: .color(done ? .green : .white.opacity(0.3)),
                                   style: StrokeStyle(lineWidth: 10, lineCap: .butt))
                    }
                    var wedge = Path()
                    wedge.move(to: CGPoint(x: mid.x, y: mid.y - radius + 9))
                    wedge.addLine(to: CGPoint(x: mid.x - 7, y: mid.y - radius + 22))
                    wedge.addLine(to: CGPoint(x: mid.x + 7, y: mid.y - radius + 22))
                    wedge.closeSubpath()
                    ctx.fill(wedge, with: .color(.white))
                }
                VStack(spacing: 0) {
                    Text("Spot \(progress.id)").font(.caption2.weight(.semibold))
                    Text(progress.complete ? "Done" : "\(progress.percent)%").font(.caption.weight(.bold))
                        .foregroundStyle(progress.complete ? Color.green : Color.primary)
                }
            }
            .frame(width: 110, height: 110)
            HStack(spacing: 8) {
                Label("Floor", systemImage: progress.down ? "checkmark.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(progress.down ? Color.green : Color.primary)
                Label("Ceiling", systemImage: progress.up ? "checkmark.circle.fill" : "arrow.up.circle")
                    .foregroundStyle(progress.up ? Color.green : Color.primary)
            }
            .font(.caption2.weight(.semibold))
            .labelStyle(.titleAndIcon)
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Spot \(progress.id): \(progress.percent)% of the way round, floor \(progress.down ? "done" : "not yet"), "
                            + "ceiling \(progress.up ? "done" : "not yet")")
    }
}
