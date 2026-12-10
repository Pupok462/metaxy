import SwiftUI

enum OrbEdge: String {
    case left, right

    var inward: CGFloat { self == .left ? 1 : -1 }

    func wall(in screen: CGRect) -> CGFloat { self == .left ? screen.minX : screen.maxX }

    func distance(_ x: CGFloat, in screen: CGRect) -> CGFloat {
        (x - wall(in: screen)) * inward
    }
}

/// The compact grip stays anchored to the wall while the lens changes shape.
struct OrbEdgePose: Equatable {
    let side: OrbEdge
    var spread: CGFloat = 1
    var pull: CGFloat = 0
    static let detachDistance: CGFloat = 42

    static let halfHeight: CGFloat = 60
    static let grip = CGSize(width:76,height:2 * halfHeight + 12)
    static func depth(peek: CGFloat) -> CGFloat { 17 + 10 * peek }

    func glyphInset(peek: CGFloat) -> CGFloat {
        let fraction = min(1, pull / Self.detachDistance)
        return StickyOrbGeometry.orbRadius * (1 - spread) + Self.depth(peek:peek) / 2 * spread * (1 - fraction) + pull
    }
    /// Distance from the wall to the far end of the painted contour.
    func reach(peek: CGFloat) -> CGFloat {
        let f = min(1, pull / Self.detachDistance), radius = StickyOrbGeometry.orbRadius
        return pull + (2 * radius * (1 - spread) + Self.depth(peek: peek) * spread) * (1 - f) + radius * f
    }
    /// How much the body still behaves like a dock rather than a free drop.
    var softness: CGFloat {
        OrbMeniscus.ease(spread) * (1 - OrbMeniscus.ease(pull / Self.detachDistance))
    }
    func lean(_ offset: CGVector) -> CGFloat { offset.dy * softness }
    func stretch(_ offset: CGVector) -> CGFloat {
        max(0, offset.dx * side.inward) * OrbJellyDrop.tail * (1 - softness)
    }
    var wheelInset: CGFloat { StickyOrbGeometry.orbRadius * (1 - spread) + pull }
    var adhesion: CGFloat { spread * max(0, 1 - pull / Self.detachDistance) }

    func anchor(at y: CGFloat, in screen: CGRect) -> CGPoint {
        let radius = StickyOrbGeometry.orbRadius
        let margin = min(radius * (1 - adhesion), screen.height / 2)
        let bounded = min(max(y, screen.minY + margin), screen.maxY - margin)
        let nearBottom = bounded <= screen.midY
        let wallY = nearBottom ? screen.minY : screen.maxY
        let distance = abs(bounded - wallY)
        // A grab on the outside of the waveform can stop a few points short
        // of the corner. Ease the last part of that travel onto the junction.
        let t = min(1, max(0, (distance - 10) / 20))
        let attraction = adhesion * (1 - t * t * (3 - 2 * t))
        return CGPoint(x: side.wall(in: screen), y: bounded + (wallY - bounded) * attraction)
    }

    static func overshoot(_ held: CGFloat, from previous: CGFloat, to current: CGFloat,
                          delta: CGFloat, screen: CGRect?) -> CGFloat {
        let travel = current - previous
        if let screen, abs(travel) < 0.01,
           (current <= screen.minX + 1 && delta < 0 || current >= screen.maxX - 1 && delta > 0) {
            return min(24, max(-24, held + delta))
        }
        if held > 0 { return max(0, held + min(0, travel)) }
        return min(0, held + max(0, travel))
    }

    /// Follow the pointer through the whole contact band.
    /// A deliberate pull releases the dock without closing the open wheel.
    static func wheel(at point: CGPoint, in screen: CGRect, attached: OrbEdge?) -> Self? {
        if let attached {
            let distance = max(0, attached.distance(point.x, in: screen))
            if distance < detachDistance { return Self(side: attached, pull: distance) }
        }
        let side: OrbEdge = point.x < screen.midX ? .left : .right
        let distance = max(0, side.distance(point.x, in: screen))
        let radius = StickyOrbGeometry.orbRadius
        guard distance <= radius else { return nil }
        return Self(side: side, spread: 1 - distance / radius)
    }

    static func dragged(to point: CGPoint, in screen: CGRect, attached: OrbEdge?, finished: Bool) -> Self? {
        if let attached {
            let distance = max(0, attached.distance(point.x, in: screen))
            if distance < detachDistance {
                return Self(side: attached, pull: finished ? 0 : distance)
            }
        }
        let side: OrbEdge = point.x < screen.midX ? .left : .right
        let distance = side.distance(point.x, in: screen)
        guard distance <= StickyOrbGeometry.orbRadius else { return nil }
        let spread = min(1, (StickyOrbGeometry.orbRadius - distance) / 12)
        if finished { return Self(side: side) }
        return Self(side: side, spread: spread)
    }
}

/// Position only the glyph ink, never an extra background/hit layer. Fit the
/// largest speech pulse and recording dot to the actual visible glass at
/// every docking pressure, including when both screen edges clip the core.
struct OrbHubInkLayout {
    let center: CGPoint
    let width: CGFloat

    static func make(hub: CGPoint, pose: OrbEdgePose?, radial: Bool, peek: Bool, screen: CGRect,
                     jelly: OrbJellyPose? = nil) -> Self {
        let adhesion = pose?.adhesion ?? 0
        let amount = jelly?.peek ?? (peek ? 1 : 0)
        let inset = radial ? 4 * RadialMenuLayout.coreRadius / (3 * .pi) * adhesion
            : pose?.glyphInset(peek: amount) ?? 0
        let safe = screen.insetBy(dx: 0, dy: min(10, screen.height / 2))
        let soft = radial ? .zero : jelly?.offset ?? .zero
        // A docked mark sits on the sheared contour; a free one leans with it.
        let free = 1 - (pose?.softness ?? 0)
        let shiftX = soft.dx * 0.12 * free
        let shiftY = soft.dy * 0.12 * free + (pose.map { $0.lean(soft) * inset / $0.reach(peek: amount) } ?? 0)
        let center = CGPoint(x: hub.x + (pose?.side.inward ?? 0) * inset + shiftX,
                             y: min(max(hub.y + shiftY, safe.minY), safe.maxY))
        let desired = 26 + (12.5 + 3.5 * min(1, max(0, amount)) - 26) * adhesion
        let region = glassRegion(hub: hub, pose: pose, radial: radial, peek: peek, jelly: jelly)
        let display = screen.insetBy(dx: 0.25, dy: 0.25)
        func fits(_ width: CGFloat) -> Bool {
            inkEnvelope(center: center, width: width).allSatisfy { display.contains($0) && region.contains($0) }
        }
        if fits(desired) { return Self(center: center, width: desired) }
        // Fit just the ink; the real hit region, material and geometry stay put.
        var low: CGFloat = 0, high = desired
        for _ in 0..<9 {
            let middle = (low + high) / 2
            if fits(middle) { low = middle } else { high = middle }
        }
        return Self(center: center, width: low)
    }

    static func glassRegion(hub: CGPoint, pose: OrbEdgePose?, radial: Bool, peek: Bool, jelly: OrbJellyPose? = nil) -> Path {
        if radial {
            let r = RadialMenuLayout.coreRadius - 1 // visible wheel face
            return Path(ellipseIn: CGRect(x: hub.x - r, y: hub.y - r, width: 2*r, height: 2*r))
        }
        return OrbHubHitRegion.clickPath(at: hub, pose: pose, radial: false, peek: peek, jelly: jelly)
    }

    static func inkEnvelope(center: CGPoint, width: CGFloat) -> [CGPoint] {
        let halfW = width * 0.55 // maximum 1.1 speech pulse
        let halfH = halfW / OrbitMark.aspectRatio
        var points = [-halfW, halfW].flatMap { x in
            [-halfH, halfH].map { y in CGPoint(x: center.x+x, y: center.y+y) }
        }
        let r: CGFloat = width > 20 ? 3.5 : 2.25
        let dot = CGPoint(x: center.x + width * 0.39, y: center.y + width * 0.45)
        points += (0..<8).map { index in
            let angle = CGFloat(index) * .pi / 4
            return CGPoint(x: dot.x + r * cos(angle), y: dot.y + r * sin(angle))
        }
        return points
    }
}

/// The pointer may enter a forgiving reveal zone. Clicks must instead follow
/// the exact painted contour; a transparent halo is never a button.
enum OrbHubHitRegion {
    /// `flipped` is for AppKit controls whose y axis points down.
    static func clickPath(at hub: CGPoint, pose: OrbEdgePose?, radial: Bool, peek: Bool,
                          jelly: OrbJellyPose? = nil, flipped: Bool = false) -> Path {
        let amount = jelly?.peek ?? (peek ? 1 : 0)
        var soft = radial ? .zero : jelly?.offset ?? .zero
        if flipped { soft.dy = -soft.dy }
        if !radial, let pose {
            let frame = CGRect(x: pose.side == .left ? hub.x : hub.x - 72,
                               y: hub.y - OrbEdgePose.halfHeight,
                               width: 72, height: OrbEdgePose.halfHeight * 2)
            return OrbEdgeGlass(side: pose.side, spread: pose.spread, pull: pose.pull,
                                peek: amount, lean: pose.lean(soft), stretch: pose.stretch(soft)).path(in: frame)
        }
        if !radial, soft != .zero {
            let r = StickyOrbGeometry.orbRadius
            return OrbJellyDrop.path(in: CGRect(x: hub.x - r, y: hub.y - r, width: 2 * r, height: 2 * r), offset: soft)
        }
        let radius = radial ? RadialMenuLayout.coreRadius : StickyOrbGeometry.orbRadius
        return Path(ellipseIn: CGRect(x: hub.x - radius, y: hub.y - radius,
                                      width: radius * 2, height: radius * 2))
    }

    static func hoverContains(_ point: CGPoint, hub: CGPoint, pose: OrbEdgePose?, radial: Bool) -> Bool {
        guard pose != nil && !radial else {
            let radius = radial ? RadialMenuLayout.coreRadius : StickyOrbGeometry.orbRadius + 6
            return hypot(point.x - hub.x, point.y - hub.y) <= radius
        }
        let dx = (point.x - hub.x) / (OrbEdgePose.grip.width / 2)
        let dy = (point.y - hub.y) / (OrbEdgePose.grip.height / 2)
        return dx * dx + dy * dy <= 1
    }
}

/// The resting dock is one exact contour. Everything between the wall and a
/// free drop is the liquid union in `OrbMeniscus`.
struct OrbEdgeGlass: Shape {
    var side: OrbEdge
    var spread: CGFloat
    var pull: CGFloat
    var peek: CGFloat
    /// Jelly: how far the crown has slid along the wall, in the rect's axes.
    /// The shear is linear in depth, so every column stays one segment.
    var lean: CGFloat = 0
    var stretch: CGFloat = 0

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(spread, .init(pull, peek)) }
        set { spread = newValue.first; pull = newValue.second.first; peek = newValue.second.second }
    }

    func path(in rect: CGRect) -> Path {
        let wallX = side == .left ? rect.minX : rect.maxX
        let pose = OrbEdgePose(side: side, spread: spread, pull: pull)
        var path = Path()
        if spread == 1, pull == 0 {
            func landmark(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: wallX + side.inward * x * OrbEdgePose.depth(peek: peek) / 8,
                        y: rect.midY + y * OrbEdgePose.halfHeight / 25)
            }
            path.move(to: landmark(0, -25))
            path.addCurve(to: landmark(4, -14), control1: landmark(0, -20), control2: landmark(2, -16))
            path.addCurve(to: landmark(8, 0), control1: landmark(7, -11), control2: landmark(8, -8))
            path.addCurve(to: landmark(4, 14), control1: landmark(8, 8), control2: landmark(7, 11))
            path.addCurve(to: landmark(0, 25), control1: landmark(2, 16), control2: landmark(0, 20))
            // Keep the straight closing seam beyond the display. Only the
            // curved interior lip should catch a reflection along the wall.
            path.addLine(to: CGPoint(x: wallX - side.inward * 4, y: landmark(0, 25).y))
            path.addLine(to: CGPoint(x: wallX - side.inward * 4, y: landmark(0, -25).y))
            path.closeSubpath()
        } else {
            path = OrbMeniscus(pose: pose, peek: peek, stretch: stretch).path(side: side, in: rect)
        }
        guard lean != 0 else { return path }
        let k = lean * side.inward / pose.reach(peek: peek)
        return path.applying(CGAffineTransform(a: 1, b: k, c: 0, d: 1, tx: 0, ty: -k * wallX))
    }
}
