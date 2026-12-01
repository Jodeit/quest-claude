import Foundation
import simd

/// A unit to detail after the quick pass: where its front is, in the room's coordinates (the quick
/// pass's), so the camera can be walked to it and what's captured lands on it in the plan.
struct DetailTarget: Equatable {
    var object: Int              // index into the room's objects
    var label: String            // as the plan names it ("2 Storage")
    var front: SIMD3<Float>      // the middle of its front face
    var normal: SIMD3<Float>     // out of its front, level, unit length
}

/// Walks the person to one unit and through what its details need: stand about a metre in front of it,
/// facing it, and hold still a second (the frames kept then are its straight-on front, which the
/// shelves are read from), then tilt slowly up and down over it (the LiDAR mesh then sees its shelves'
/// tops, which confirm or reject the edges found in the photo). Fed the camera pose in room
/// coordinates about four times a second.
struct DetailGuide {
    enum Step: Equatable {
        case walk(String)   // direction to the unit: "ahead", "to your left", …
        case stepBack
        case turn(String)
        case hold
        case tilt
        case done
    }

    let target: DetailTarget
    private var anchor: (position: SIMD3<Float>, yaw: Float, since: TimeInterval)?
    private var held = false
    private var tiltSince: TimeInterval = 0
    private var pitchLow: Float = .infinity, pitchHigh: Float = -.infinity

    init(target: DetailTarget) { self.target = target }

    /// Distances in metres: a front photo from closer than half a metre cuts the unit off; from beyond
    /// about two, its shelves are a few pixels high.
    static let nearest: Float = 0.5, farthest: Float = 2.2

    mutating func update(pose: simd_float4x4, time: TimeInterval) -> Step {
        let cam = simd_make_float3(pose.columns.3)
        let look = -simd_make_float3(pose.columns.2)
        var flat = SIMD2(look.x, look.z)
        flat = simd_length(flat) > 1e-4 ? simd_normalize(flat) : SIMD2(0, -1)
        let pitch = asin(Swift.max(-1, Swift.min(1, look.y)))
        let yaw = atan2(flat.x, flat.y)

        if held {
            pitchLow = Swift.min(pitchLow, pitch)
            pitchHigh = Swift.max(pitchHigh, pitch)
            // About 23° of tilt in all, or five seconds. (35° and eight seconds: in a feedback session
            // no unit reached the tilt, and each waited out the eight seconds.)
            return pitchHigh - pitchLow > 0.4 || time - tiltSince > 5 ? .done : .tilt
        }

        let toFront = SIMD2(target.front.x - cam.x, target.front.z - cam.z)
        let distance = simd_length(toFront)
        let n = SIMD2(target.normal.x, target.normal.z)
        let inFront = simd_dot(SIMD2(cam.x - target.front.x, cam.z - target.front.z), n) > 0.3
        let towards = distance > 1e-3 ? toFront / distance : flat
        if !inFront || distance > Self.farthest {
            anchor = nil
            return .walk(Self.direction(towards, heading: flat))
        }
        if distance < Self.nearest {
            anchor = nil
            return .stepBack
        }
        let facing = simd_dot(towards, flat)
        if facing < 0.85 {
            anchor = nil
            // Nearly facing it: "a little to your left", not "turn to face it, ahead" (which a session showed).
            let side = Self.direction(towards, heading: flat)
            return .turn(facing > 0.5 ? "a little " + (side == "ahead" ? "to your right" : side) : side)
        }
        // Facing it from a good distance: hold still a second. Loose enough to hold looking up at a
        // high shelf: 8 cm and 9° kept restarting the second for a closet's top shelf.
        if let a = anchor, simd_distance(a.position, cam) < 0.12, abs(Self.wrap(yaw - a.yaw)) < 0.25 {
            if time - a.since >= 1 {
                held = true
                tiltSince = time
                pitchLow = pitch
                pitchHigh = pitch
                return .tilt
            }
        } else {
            anchor = (cam, yaw, time)
        }
        return .hold
    }

    func text(_ step: Step) -> String {
        switch step {
        case let .walk(d): return "Go to \(target.label), \(d), and stand about a metre in front of it."
        case .stepBack: return "Step back a little: about a metre from \(target.label)."
        case let .turn(d): return "Turn to face \(target.label), \(d)."
        case .hold: return "Hold still on \(target.label)…"
        case .tilt: return "Got its front. Now tilt slowly up and down over its shelves."
        case .done: return "\(target.label) done."
        }
    }

    /// Where a direction lies from the way the phone points, top view (x right, z toward the viewer).
    static func direction(_ d: SIMD2<Float>, heading: SIMD2<Float>) -> String {
        let ahead = simd_dot(d, heading)
        let cross = heading.x * d.y - heading.y * d.x
        if ahead > 0.8 { return "ahead" }
        if ahead < -0.35 { return "behind you" }
        return cross > 0 ? "to your right" : "to your left"
    }

    private static func wrap(_ a: Float) -> Float {
        var a = a
        while a > .pi { a -= 2 * .pi }
        while a < -.pi { a += 2 * .pi }
        return a
    }
}
