import CoreGraphics
import Foundation
import RoomPlan
import UIKit
import simd

/// A storage unit seen straight on, to scale, with the shelves found in it. RoomPlan gives a unit as
/// one box; projecting the kept frames onto its front face turns every shelf edge into a horizontal
/// line at its true height, which is what's measured here. Estimates, for a tape to confirm.
struct StorageFront: Codable, Hashable {
    var object: Int          // index into the room's objects
    var file: String         // the front image, in the elevations folder
    var width, height, depth: Float
    var flipped: Bool        // the front is the box's -z face
    var shelves: [Float]     // edges found, metres up from the unit's bottom, lowest first
    /// Per shelf edge: did the LiDAR mesh find a flat, upward-facing surface there? Nil without a mesh.
    var confirmed: [Bool]? = nil
    /// The boards' thickness, when known; nil means the typical ¾".
    var shelfThickness: Float? = nil

    /// A closet or bookcase shelf is usually ¾" (19 mm) board.
    static let typicalShelf: Float = 0.019

    /// Each shelf is a board sitting on its edge line (the line found is the strong shadow edge under
    /// its front): from `shelf` up to `shelf + thickness`. The clear openings run from one board's top
    /// to the next one's underside (and from the unit's bottom, and to its top), lowest first. A
    /// tape-measured thickness can be passed in.
    func clear(thickness: Float? = nil) -> [(bottom: Float, top: Float)] {
        let t = thickness ?? shelfThickness ?? Self.typicalShelf
        var out: [(Float, Float)] = []
        var floor: Float = 0
        for s in shelves.sorted() {
            if s - floor > 0.05 { out.append((floor, s)) }
            floor = Swift.min(height, s + t)
        }
        if height - floor > 0.05 { out.append((floor, height)) }
        return out
    }

    /// The clear openings' heights, lowest first (boards taken off).
    func openings(thickness: Float? = nil) -> [Float] { clear(thickness: thickness).map { $0.top - $0.bottom } }
    var openings: [Float] { openings() }
}

extension WallElevations {
    /// Front images and shelves for every storage unit, saved as storage.json beside the elevations.
    static func renderStorageFronts(_ room: CapturedRoom, views: [View], occluders: Occluders, to dir: URL,
                                    added: [AddedSpot] = []) {
        var made: [StorageFront] = []
        for (i, o) in room.objects.enumerated() where o.category == .storage {
            autoreleasepool {
                if let f = renderFront(i, o, views: views, occluders: occluders, to: dir) { made.append(f) }
            }
        }
        for spot in added {
            autoreleasepool {
                if let f = renderFront(spot, views: views, occluders: occluders, to: dir) { made.append(f) }
            }
        }
        if let data = try? JSONEncoder().encode(made) {
            try? data.write(to: dir.appendingPathComponent("storage.json"))
        }
    }

    static func loadStorageFronts(from dir: URL) -> [(StorageFront, URL)] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("storage.json")),
              let list = try? JSONDecoder().decode([StorageFront].self, from: data) else { return [] }
        return list.map { ($0, dir.appendingPathComponent($0.file)) }
    }

    private static func renderFront(_ index: Int, _ o: CapturedRoom.Object, views: [View], occluders: Occluders,
                                    to dir: URL) -> StorageFront? {
        let t = o.transform
        return renderFront(index, c: simd_make_float3(t.columns.3), x: simd_normalize(simd_make_float3(t.columns.0)),
                           z: simd_normalize(simd_make_float3(t.columns.2)), width: o.dimensions.x, height: o.dimensions.y,
                           depth: o.dimensions.z, views: views, occluders: occluders, to: dir)
    }

    /// A spot added by hand, as a box standing behind its front.
    static func renderFront(_ spot: AddedSpot, views: [View], occluders: Occluders, to dir: URL) -> StorageFront? {
        renderFront(spot.object, c: spot.center, x: spot.along, z: spot.normalVector, width: spot.width, height: spot.height,
                    depth: spot.depth, views: views, occluders: occluders, to: dir)
    }

    /// A box's front, from its middle `c`, its across and out axes `x` and `z`, and its size.
    private static func renderFront(_ index: Int, c: SIMD3<Float>, x: SIMD3<Float>, z: SIMD3<Float>, width: Float,
                                    height: Float, depth: Float, views: [View], occluders: Occluders,
                                    to dir: URL) -> StorageFront? {
        guard width > 0.15, height > 0.15 else { return nil }
        // The front is the side the camera mostly was.
        var side: Float = 0
        for v in views where simd_distance(v.position, c) < 8 { side += simd_dot(v.position - c, z) > 0 ? 1 : -1 }
        let flipped = side < 0
        let normal = flipped ? -z : z, along = flipped ? -x : x
        let front = c + normal * (depth / 2)
        let up = SIMD3<Float>(0, 1, 0)
        func world(_ u: Float, _ v: Float) -> SIMD3<Float> { front + along * (u - width / 2) + up * (v - height / 2) }

        let probes = [world(width / 2, height / 2), world(width * 0.15, height * 0.15), world(width * 0.85, height * 0.85)]
        var scored: [(View, Float)] = []
        for v in views {
            guard simd_dot(v.position - front, normal) > 0.2 else { continue }
            let look = simd_dot(v.forward, -normal)
            guard look > 0.3 else { continue }
            let seen = probes.filter { v.project($0) != nil }.count
            if seen > 0 { scored.append((v, Float(seen) * look)) }
        }
        let chosen = scored.sorted { $0.1 > $1.1 }.prefix(framesPerWall).compactMap { Bitmap($0.0) }
        guard !chosen.isEmpty else { return nil }

        let ppm = Swift.min(300, 1200 / Swift.max(width, height))
        let w = Swift.max(1, Int(width * ppm)), h = Swift.max(1, Int(height * ppm))
        var out = [UInt8](repeating: 255, count: w * h * 4)
        var lum = [Float](repeating: 236, count: w * h)
        for j in 0..<h {
            let v = (Float(h - j) - 0.5) / ppm
            for i in 0..<w {
                let p = world((Float(i) + 0.5) / ppm, v)
                var rgb = SIMD3<Float>(0, 0, 0), total: Float = 0
                for bm in chosen {
                    guard let px = bm.view.project(p), bm.usable(px.0, px.1) else { continue }
                    let toCam = bm.view.position - p
                    let dist = simd_length(toCam)
                    let facing = simd_dot(toCam / dist, normal)
                    guard facing > 0.3, !occluders.blocked(bm.view.position, p, skip: -1) else { continue }
                    let edge = Swift.min(1, Swift.min(Swift.min(px.0, bm.w - px.0), Swift.min(px.1, bm.h - px.1)) / (0.12 * bm.w))
                    let weight = blendWeight(facing: facing, edge: edge, dist: dist, sharpness: bm.view.sharpness)
                    guard weight > 0 else { continue }
                    rgb += bm.sample(px.0, px.1) * weight
                    total += weight
                }
                let o = (j * w + i) * 4
                if total > 0 {
                    let color = rgb / total
                    out[o] = UInt8(Swift.min(255, color.x)); out[o + 1] = UInt8(Swift.min(255, color.y))
                    out[o + 2] = UInt8(Swift.min(255, color.z))
                    lum[j * w + i] = 0.299 * color.x + 0.587 * color.y + 0.114 * color.z
                } else {
                    // Not photographed: hatched, as on the wall elevations, so it doesn't read as a pale
                    // panel (a unit's report page showed a gray quarter-disc that wasn't there). The shelf
                    // search sees it as flat (lum stays 236), so the hatching can't pass for edges.
                    let shade: UInt8 = ((i + j) / 6) % 2 == 0 ? 222 : 240
                    out[o] = shade; out[o + 1] = shade; out[o + 2] = shade
                }
            }
        }

        // Shelf edges: rows where brightness jumps between one row and the next across a quarter or
        // more of the width, at least 8 cm apart. (Tried on a real closet: shelf fronts, the tops
        // and bottoms of units.)
        var strong = [Float](repeating: 0, count: h)
        for j in 0..<(h - 1) {
            var n = 0
            for i in 0..<w where abs(lum[(j + 1) * w + i] - lum[j * w + i]) > 18 { n += 1 }
            strong[j] = Float(n) / Float(w)
        }
        var profile = [Float](repeating: 0, count: h)
        for j in 0..<h {
            let lo = Swift.max(0, j - 2), hi = Swift.min(h - 1, j + 2)
            profile[j] = strong[lo...hi].reduce(0, +) / 5
        }
        // A shelf's front runs across the unit: some row near the peak must jump along one unbroken
        // stretch (small gaps, like a cable, bridged) of at least 55% of the width. The lids of stacked
        // boxes and bins jump across a quarter to a half: on a real closet that test dropped the two box
        // lids taken for shelves and kept the four real shelves.
        let bridge = Swift.max(2, Int(Float(w) * 0.03))
        func span(_ j: Int) -> Float {
            var best = 0, run = 0, miss = 0
            for i in 0..<w {
                if abs(lum[(j + 1) * w + i] - lum[j * w + i]) > 18 {
                    run = run == 0 ? 1 : run + 1 + miss
                    miss = 0
                } else if run > 0 {
                    miss += 1
                    if miss > bridge { run = 0; miss = 0 }
                }
                best = Swift.max(best, run)
            }
            return Float(best) / Float(w)
        }
        var peaks: [Int] = []
        for j in profile.indices.sorted(by: { profile[$0] > profile[$1] }) {
            guard profile[j] >= 0.25 else { break }
            guard peaks.allSatisfy({ abs($0 - j) > Int(0.08 * ppm) }) else { continue }
            let lo = Swift.max(0, j - 3), hi = Swift.min(h - 2, j + 3)
            guard (lo...hi).contains(where: { span($0) >= 0.55 }) else { continue }
            peaks.append(j)
        }
        // Edges right at the unit's top or bottom are its own edges, not shelves.
        let margin = Int(0.03 * ppm)
        let shelves = peaks.filter { $0 > margin && $0 < h - margin }.map { Float(h - $0) / ppm }.sorted()

        let name = "S\(index + 1).jpg"
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let image: CGImage? = out.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }
        guard let image, let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.85),
              (try? jpeg.write(to: dir.appendingPathComponent(name))) != nil else { return nil }
        return StorageFront(object: index, file: name, width: width, height: height, depth: depth,
                            flipped: flipped, shelves: shelves)
    }
}
