import ARKit
import RoomPlan
import Foundation
import UIKit
import simd

/// A unit to detail after the quick pass: where its front is, in the room's coordinates (the quick
/// pass's), so the camera can be walked to it and what's captured lands on it in the plan.
struct DetailTarget: Equatable {
    var object: Int              // index into the room's objects
    var label: String            // how the hints say it ("the tall shelving on the left wall")
    var front: SIMD3<Float>      // the middle of its front face
    var normal: SIMD3<Float>     // out of its front, level, unit length
    var along = SIMD3<Float>(1, 0, 0)  // across its front, level, unit length
    var width: Float = 0
    var height: Float = 0
}

/// A spot RoomPlan missed, added by standing in front of it ("Didn't catch the shelf on the right", a
/// feedback note). Kept with the scan in spots.json, in the room's coordinates, and treated like a
/// unit from then on: in the spots list and map, detailed, taped, with its own page in the report.
/// Its size is a placeholder until it's taped: the LiDAR finds where its front is, not its edges.
struct AddedSpot: Codable, Identifiable, Hashable {
    var id: Int                  // 1, 2, … within the scan
    var name: String
    var front: [Float]           // x, y, z: the middle of its front, where the camera's centre met it
    var normal: [Float]          // x, y, z: out of its front, level
    var width: Float = 0.9
    var height: Float = 1.0
    var depth: Float = 0.4
    /// Its shelf boards' heights, where the LiDAR mesh confirmed them (the shelf finder): then its depth is
    /// measured too, and it's drawn like a unit RoomPlan found. Nil: only marked.
    var boards: [Float]?
    var confirmed: Bool { boards.map { !$0.isEmpty } ?? false }

    /// Its stand-in for an index into the room's objects, past any RoomPlan will have.
    static let objectBase = 1000
    var object: Int { Self.objectBase + id }
    /// What its measurements and products are filed under.
    var key: String { "Added \(id)" }
    var frontPoint: SIMD3<Float> { SIMD3(front[0], front[1], front[2]) }
    var normalVector: SIMD3<Float> { SIMD3(normal[0], normal[1], normal[2]) }
    var along: SIMD3<Float> { simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), normalVector)) }
    var center: SIMD3<Float> { frontPoint - normalVector * (depth / 2) }
}

/// Names a unit by what it looks like and where it stands, for someone who has just walked round a
/// stranger's room: "Tall shelving, left wall". "1 Storage" meant nothing on site. Where is told
/// from the way in: the pose the scan started at (the person usually starts at the door).
enum UnitNames {
    static func kind(width: Float, height: Float, bottom: Float) -> String {
        if bottom > 1.0 { return "High shelf" }
        if height >= 1.5 { return "Tall shelving" }
        if height < 1.0 { return width > 1.2 ? "Low cabinet" : "Low unit" }
        return "Shelving"
    }

    /// Which wall, seen from the way in: "far wall", "left wall", "right wall", "near wall". Told by the
    /// way the unit faces (its back is to its wall): told by the direction to it from the way in, a walk-in
    /// closet's three walls of shelves all came out "left wall".
    static func place(of p: SIMD3<Float>, facing normal: SIMD3<Float>, entry: simd_float4x4?) -> String? {
        guard let entry else { return nil }
        let e = SIMD2(entry.columns.3.x, entry.columns.3.z)
        var f = SIMD2(-entry.columns.2.x, -entry.columns.2.z)
        guard simd_length(f) > 1e-3 else { return nil }
        f = simd_normalize(f)
        guard simd_length(SIMD2(p.x, p.z) - e) > 0.3 else { return "by the way in" }
        var v = SIMD2(-normal.x, -normal.z)
        guard simd_length(v) > 1e-3 else { return nil }
        v = simd_normalize(v)
        let ahead = simd_dot(v, f), cross = f.x * v.y - f.y * v.x
        if ahead > 0.7 { return "far wall" }
        if ahead < -0.5 { return "near wall" }
        return cross > 0 ? "right wall" : "left wall"
    }
}

/// In the camera view while detailing: the unit's front outlined where it stands, or, while it's off
/// screen or behind the phone, an arrow at the screen's edge pointing the way to turn. The text card
/// alone ("to your left") was slow to follow, from the left to behind and back as the person turned.
final class DetailOverlay: UIView {
    weak var session: ARSession?
    var target: DetailTarget? { didSet { if target == nil { clear() } } }
    /// From the room's coordinates to the AR session's (the photo-real pass moves the session's origin).
    var roomToSession: simd_float4x4?

    /// Add spot's trace: the points so far (room coordinates), and where the crosshair meets a surface now.
    var trace: [SIMD3<Float>] = []
    var aim: SIMD3<Float>?

    private let outline = CAShapeLayer()
    private let arrow = CAShapeLayer()
    private let traced = CAShapeLayer()
    private let dots = CAShapeLayer()
    private let band = CAShapeLayer()
    private var link: CADisplayLink?
    /// Sizes on the overlay when the person has Sizes on, in feet and inches (or centimetres): each
    /// traced edge, the one to the crosshair, and the unit being detailed's width and height.
    var showSizes = false
    private lazy var labels = LabelPool(in: self)
    private let units = Units(imperial: ScanMeasurements.imperial)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for l in [outline, arrow, traced, band, dots] { layer.addSublayer(l) }
        traced.strokeColor = UIColor.systemYellow.cgColor
        traced.fillColor = nil
        traced.lineWidth = 4
        traced.lineJoin = .round
        traced.lineCap = .round
        band.strokeColor = UIColor.systemYellow.withAlphaComponent(0.8).cgColor
        band.fillColor = nil
        band.lineWidth = 2
        band.lineDashPattern = [6, 5]
        dots.fillColor = UIColor.systemYellow.cgColor
        dots.strokeColor = UIColor.black.withAlphaComponent(0.4).cgColor
        dots.lineWidth = 1
        outline.strokeColor = UIColor.cyan.cgColor
        outline.fillColor = UIColor.cyan.withAlphaComponent(0.12).cgColor
        outline.lineWidth = 3
        outline.lineJoin = .round
        arrow.fillColor = UIColor.cyan.cgColor
        arrow.strokeColor = UIColor.black.withAlphaComponent(0.3).cgColor
        arrow.lineWidth = 1
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        for l in [outline, arrow, traced, band, dots] { l.frame = bounds }
    }

    func start() {
        guard link == nil else { return }
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() {
        link?.invalidate()
        link = nil
        clear()
    }

    private func label(_ text: String, at p: CGPoint) { if showSizes { labels.put(text, at: p) } }
    private func endLabels() { labels.end() }

    private func clear() {
        labels.end()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in [outline, arrow, traced, band, dots] { l.path = nil }
        CATransaction.commit()
    }

    @objc private func tick() {
        guard let toSession = roomToSession, let frame = session?.currentFrame else { clear(); return }
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let orientation = window?.windowScene?.interfaceOrientation ?? .portrait
        let cam = frame.camera
        let vp = cam.projectionMatrix(for: orientation, viewportSize: size, zNear: 0.05, zFar: 20) * cam.viewMatrix(for: orientation)
        let w = Float(size.width), h = Float(size.height)
        func clip(_ p: SIMD3<Float>) -> SIMD4<Float> { vp * (toSession * SIMD4(p, 1)) }
        func screen(_ c: SIMD4<Float>) -> CGPoint {
            CGPoint(x: CGFloat((c.x / c.w + 1) / 2 * w), y: CGFloat((1 - c.y / c.w) / 2 * h))
        }
        drawTrace({ c in c.w > 0.05 ? screen(c) : nil }, clip: clip)
        // Each traced edge's length at its middle, and the one the next point would make.
        func sizeLabel(_ a: SIMD3<Float>, _ b: SIMD3<Float>, lift: CGFloat = 0) {
            let c = clip((a + b) / 2)
            guard c.w > 0.05, simd_distance(a, b) > 0.05 else { return }
            let p = screen(c)
            guard p.x > 0, p.y > 0, p.x < CGFloat(w), p.y < CGFloat(h) else { return }
            label(units.ftIn(simd_distance(a, b)), at: CGPoint(x: p.x, y: p.y - 18 - lift))
        }
        for (a, b) in zip(trace, trace.dropFirst()) { sizeLabel(a, b) }
        if let last = trace.last, let a = aim { sizeLabel(last, a) }
        defer { endLabels() }
        guard let t = target else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outline.path = nil
            arrow.path = nil
            CATransaction.commit()
            return
        }
        let up = SIMD3<Float>(0, 1, 0)
        let hw = t.along * (t.width / 2), hh = up * (t.height / 2)
        let corners = [t.front - hw - hh, t.front + hw - hh, t.front + hw + hh, t.front - hw + hh].map(clip)
        let centre = clip(t.front)
        let inView = centre.w > 0.1 && {
            let s = screen(centre)
            return s.x > 0 && s.y > 0 && s.x < CGFloat(w) && s.y < CGFloat(h)
        }()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if corners.allSatisfy({ $0.w > 0.1 }) {
            let p = CGMutablePath()
            p.addLines(between: corners.map(screen))
            p.closeSubpath()
            outline.path = p
            // Its width under its bottom edge, its height by its right edge.
            let s = corners.map(screen)
            label(units.ftIn(t.width), at: CGPoint(x: (s[0].x + s[1].x) / 2, y: (s[0].y + s[1].y) / 2 + 18))
            label(units.ftIn(t.height), at: CGPoint(x: (s[1].x + s[2].x) / 2 + 30, y: (s[1].y + s[2].y) / 2))
        } else {
            outline.path = nil
        }
        if inView {
            arrow.path = nil
        } else {
            // Toward the unit on screen. Dividing by |w| (not w) keeps the sides right for a point behind
            // the phone, where the perspective divide would mirror them.
            var d = CGPoint(x: CGFloat(centre.x / Swift.max(abs(centre.w), 1e-3)), y: CGFloat(-centre.y / Swift.max(abs(centre.w), 1e-3)))
            if abs(d.x) < 1e-3 && abs(d.y) < 1e-3 { d = CGPoint(x: 1, y: 0) }
            let len = (d.x * d.x + d.y * d.y).squareRoot()
            let u = CGPoint(x: d.x / len, y: d.y / len)
            // The point on an inset ellipse in that direction, the arrow pointing outward.
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)
            let tip = CGPoint(x: mid.x + u.x * (size.width / 2 - 36), y: mid.y + u.y * (size.height / 2 - 120))
            let back = CGPoint(x: tip.x - u.x * 34, y: tip.y - u.y * 34)
            let side = CGPoint(x: -u.y * 18, y: u.x * 18)
            let p = CGMutablePath()
            p.addLines(between: [tip, CGPoint(x: back.x + side.x, y: back.y + side.y), CGPoint(x: back.x - side.x, y: back.y - side.y)])
            p.closeSubpath()
            arrow.path = p
        }
        CATransaction.commit()
    }
}

extension DetailOverlay {
    /// The trace as a yellow line with a dot per point, and a dashed line from the last point to the
    /// crosshair (where the next point would go). Parts behind the phone are left out.
    fileprivate func drawTrace(_ screen: (SIMD4<Float>) -> CGPoint?, clip: (SIMD3<Float>) -> SIMD4<Float>) {
        let pts = trace.map { screen(clip($0)) }
        let line = CGMutablePath(), marks = CGMutablePath(), rubber = CGMutablePath()
        var pen = false
        for p in pts {
            guard let p else { pen = false; continue }
            if pen { line.addLine(to: p) } else { line.move(to: p) }
            pen = true
            marks.addEllipse(in: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14))
        }
        if let last = pts.last ?? nil, let a = aim, let ap = screen(clip(a)) {
            rubber.move(to: last)
            rubber.addLine(to: ap)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        traced.path = line
        dots.path = marks
        band.path = rubber
        CATransaction.commit()
    }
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

    /// `holding`: the person is already in front of it, holding still (a spot just added): straight to the tilt.
    /// Its front is captured: held still in front of it a second (at the tilt step, or done).
    var isHeld: Bool { held }

    init(target: DetailTarget, holding: Bool = false) {
        self.target = target
        held = holding
        tiltSince = -1
    }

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
            if tiltSince < 0 { tiltSince = time; pitchLow = pitch; pitchHigh = pitch }
            pitchLow = Swift.min(pitchLow, pitch)
            pitchHigh = Swift.max(pitchHigh, pitch)
            // About 23° of tilt in all, or five seconds. (35° and eight seconds: in a feedback session
            // no unit reached the tilt, and each waited out the eight seconds.)
            return pitchHigh - pitchLow > 0.4 || time - tiltSince > 5 ? .done : .tilt
        }

        let toFront = SIMD2(target.front.x - cam.x, target.front.z - cam.z)
        let distance = simd_length(toFront)
        let n = SIMD2(target.normal.x, target.normal.z)
        // Above eye level (a high shelf): standing close underneath and looking up is how it's seen; a
        // session got "Step back a little" eight times in 44 s under one.
        let high = target.front.y - cam.y > 0.4
        let inFront = simd_dot(SIMD2(cam.x - target.front.x, cam.z - target.front.z), n) > (high ? 0.1 : 0.3)
        let towards = distance > 1e-3 ? toFront / distance : flat
        if !inFront || distance > Self.farthest {
            anchor = nil
            return .walk(Self.direction(towards, heading: flat))
        }
        if distance < (high ? 0.15 : Self.nearest) {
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
        case .done: return target.label.prefix(1).uppercased() + target.label.dropFirst() + " done."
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

    static func wrap(_ a: Float) -> Float {
        var a = a
        while a > .pi { a -= 2 * .pi }
        while a < -.pi { a += 2 * .pi }
        return a
    }
}

/// Labels on the camera view, reused frame to frame: put the ones this frame needs, then end() hides the rest.
final class LabelPool {
    private weak var view: UIView?
    private var labels: [UILabel] = []
    private var used = 0

    init(in view: UIView) { self.view = view }

    func put(_ text: String, at p: CGPoint, size: CGFloat = 14) {
        if used == labels.count {
            let l = UILabel()
            l.textColor = .white
            l.backgroundColor = UIColor.black.withAlphaComponent(0.6)
            l.textAlignment = .center
            l.layer.cornerRadius = 6
            l.layer.masksToBounds = true
            view?.addSubview(l)
            labels.append(l)
        }
        let l = labels[used]
        used += 1
        l.font = .monospacedDigitSystemFont(ofSize: size, weight: .bold)
        l.text = text
        let fit = l.intrinsicContentSize
        l.bounds = CGRect(x: 0, y: 0, width: fit.width + 10, height: fit.height + 4)
        l.center = p
        l.isHidden = false
    }

    func end() {
        for l in labels[used...] { l.isHidden = true }
        used = 0
    }
}

/// Sizes over the camera view, when the person turns Sizes on: each wall's length and each unit's
/// width × depth × height (RoomPlan's, and the spots added by hand), in feet and inches (or centimetres
/// outside the US). In the room's coordinates, drawn through `roomToSession`.
final class SizesOverlay: UIView {
    weak var session: ARSession?
    var roomToSession: simd_float4x4?
    struct Item { var at: SIMD3<Float>; var text: String; var wall: Bool }
    var items: [Item] = []
    private lazy var labels = LabelPool(in: self)
    private var link: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var running: Bool {
        get { link != nil }
        set {
            if newValue, link == nil {
                let l = CADisplayLink(target: self, selector: #selector(tick))
                l.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 20, preferred: 15)
                l.add(to: .main, forMode: .common)
                link = l
            } else if !newValue {
                link?.invalidate()
                link = nil
                labels.end()
            }
        }
    }

    /// The items for a room as RoomPlan has it, and the spots added by hand.
    static func items(room: CapturedRoom?, added: [AddedSpot]) -> [Item] {
        let units = Units(imperial: ScanMeasurements.imperial)
        func size(_ w: Float, _ d: Float, _ h: Float) -> String { "\(units.ftIn(w)) × \(units.ftIn(d)) × \(units.ftIn(h))" }
        var out: [Item] = []
        for w in room?.walls ?? [] {
            out.append(Item(at: simd_make_float3(w.transform.columns.3), text: units.ftIn(w.dimensions.x), wall: true))
        }
        for o in room?.objects ?? [] {
            out.append(Item(at: simd_make_float3(o.transform.columns.3),
                            text: size(o.dimensions.x, o.dimensions.z, o.dimensions.y), wall: false))
        }
        for a in added {
            out.append(Item(at: a.frontPoint, text: size(a.width, a.depth, a.height), wall: false))
        }
        return out
    }

    @objc private func tick() {
        guard let toSession = roomToSession, let frame = session?.currentFrame, !items.isEmpty else { labels.end(); return }
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let orientation = window?.windowScene?.interfaceOrientation ?? .portrait
        let cam = frame.camera
        let vp = cam.projectionMatrix(for: orientation, viewportSize: size, zNear: 0.05, zFar: 20) * cam.viewMatrix(for: orientation)
        let eye = simd_make_float3(cam.transform.columns.3)
        for item in items {
            let p = toSession * SIMD4(item.at, 1)
            guard simd_distance(simd_make_float3(p), eye) < 7 else { continue }
            let c = vp * p
            guard c.w > 0.1 else { continue }
            let x = CGFloat((c.x / c.w + 1) / 2) * size.width, y = CGFloat((1 - c.y / c.w) / 2) * size.height
            guard x > 20, y > 60, x < size.width - 20, y < size.height - 60 else { continue }
            labels.put(item.text, at: CGPoint(x: x, y: y), size: item.wall ? 15 : 13)
        }
        labels.end()
    }
}
