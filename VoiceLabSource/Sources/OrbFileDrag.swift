import AppKit
import SwiftUI

/// Screen coordinates in, hub-relative drawing coordinates out.
struct OrbFileTarget: Equatable {
    var direction: CGVector
    var proximity: CGFloat
    var accepts: Bool

    init(pointer: CGPoint, placement: OrbPlacement, radial: Bool, edge: OrbEdge?,
         motion: OrbFileMotion = .init(), peek: CGFloat = 0) {
        let hub = placement.visibleHub(radial: radial)
        let dx = pointer.x - hub.x, dy = hub.y - pointer.y
        let distance = hypot(dx, dy)
        let radius = radial ? placement.radius : StickyOrbGeometry.orbRadius
        let reach = radius + 22
        let screen = placement.captionScreen
        let safe = screen.insetBy(dx: 18, dy: 18)
        if distance > radius + 82 {
            direction = .zero
            proximity = 0
            accepts = false
            return
        }
        if let edge, !radial {
            let shift = min(24, max(-24, dy))
            let y = min(safe.maxY, max(safe.minY, hub.y - shift))
            direction = CGVector(dx: edge.inward * 44, dy: hub.y - y)
        } else {
            let angle = distance > 2 ? atan2(dy, dx) : (hub.x > screen.midX ? CGFloat.pi : 0)
            // At a corner rotate toward the nearest visible point on the rim.
            var candidate = CGVector.zero
            for i in 0...36 {
                let turn = CGFloat((i + 1) / 2) * .pi / 18 * (i.isMultiple(of: 2) ? 1 : -1)
                candidate = CGVector(dx: cos(angle + turn) * reach, dy: sin(angle + turn) * reach)
                if safe.contains(CGPoint(x: hub.x + candidate.dx, y: hub.y - candidate.dy)) { break }
            }
            direction = candidate
        }
        let gap = hypot(dx - direction.dx, dy - direction.dy)
        let onGrip = !radial && edge != nil && abs(dx) <= 27 && abs(dy) <= OrbEdgePose.halfHeight
        // The visible bead trails the cursor while changing direction. Keep the
        // painted contour live as well as the destination under the pointer.
        let proposed = distance <= reach || gap <= 26 || onGrip
        accepts = screen.contains(pointer) && (proposed || motion.contains(
            CGPoint(x: dx, y: dy), radius: radius, dock: radial ? nil : edge, peek: peek))
        proximity = accepts ? 1 : min(1, max(0, (radius + 82 - distance) / 44))
    }
}

/// Reuses the jelly display link. A stationary drag stops drawing after one glint.
struct OrbFileMotion {
    var target: OrbFileTarget?
    private(set) var ready: CGFloat = 0
    private(set) var amount: CGFloat = 0
    private(set) var direction = CGVector.zero
    private(set) var sweep: CGFloat = 0

    mutating func step(_ dt: CGFloat, reduced: Bool) -> Bool {
        let gain = reduced ? 1 : 1 - exp(-min(dt, 0.05) * 17)
        func approach(_ value: CGFloat, _ goal: CGFloat) -> CGFloat {
            abs(value - goal) < 0.002 ? goal : value + (goal - value) * gain
        }
        ready = approach(ready, target == nil ? 0 : 1)
        amount = approach(amount, target?.proximity ?? 0)
        if let target {
            if target.proximity == 0 {
                // Keep the last approach angle during retraction.
                if amount == 0 { direction = .zero }
            } else if reduced || amount < 0.01 || direction == .zero {
                direction = target.direction
            } else {
                let angle = atan2(direction.dy, direction.dx)
                let delta = atan2(target.direction.dy, target.direction.dx) - angle
                let next = angle + atan2(sin(delta), cos(delta)) * gain
                let length = approach(hypot(direction.dx, direction.dy), hypot(target.direction.dx, target.direction.dy))
                direction = CGVector(dx: cos(next) * length, dy: sin(next) * length)
                if hypot(direction.dx - target.direction.dx, direction.dy - target.direction.dy) < 0.1 {
                    direction = target.direction
                }
            }
            sweep = reduced ? 1 : min(1, sweep + dt / 0.78)
            return ready != 1 || amount != target.proximity || sweep < 1 || (target.proximity > 0 && direction != target.direction)
        }
        if ready == 0 { sweep = 0; direction = .zero }
        return ready != 0 || amount != 0
    }

    func tip(at hub: CGPoint, radius: CGFloat, docked: Bool) -> CGPoint {
        let length = max(1, hypot(direction.dx, direction.dy))
        let start = docked ? 0 : max(0, radius - 18)
        let scale = amount + (1 - amount) * start / length
        return CGPoint(x: hub.x + direction.dx * scale, y: hub.y + direction.dy * scale)
    }

    func contains(_ point: CGPoint, radius: CGFloat, dock: OrbEdge?, peek: CGFloat) -> Bool {
        guard amount > 0 else { return false }
        let orb = CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)
        let path = contour(orb: orb, edge: dock.map { OrbEdgePose(side: $0) }, peek: peek)
        return path.contains(point) || path.strokedPath(StrokeStyle(lineWidth: 6)).contains(point)
    }

    /// Smooth union sampled perpendicular to the line joining the two drops.
    /// The dock uses its actual wall profile, sheared toward the file.
    func contour(orb: CGRect, edge: OrbEdgePose?, peek: CGFloat) -> Path {
        let radius = orb.width / 2 + (orb.width <= 41 ? 2.5 * ready : 0)
        let hub = CGPoint(x: orb.midX, y: orb.midY)
        let tip = tip(at: hub, radius: radius, docked: edge != nil)
        let dx = tip.x - hub.x, dy = tip.y - hub.y
        let wall = edge.map { OrbMeniscus(pose: $0, peek: peek) }
        let distance = edge == nil ? hypot(dx, dy) : abs(dx)
        let bead: CGFloat = edge == nil ? 18 : 18 * amount
        let depth = OrbEdgePose.depth(peek: peek)
        let far = max(edge == nil ? radius : depth, distance + bead)
        let near: CGFloat = edge == nil ? -radius : 0
        let blend = 20 * amount
        let axis = atan2(dy, dx)
        let cosine = cos(axis), sine = sin(axis)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            if let edge {
                return CGPoint(x: hub.x + x * edge.side.inward, y: hub.y + y + dy * x / max(1, far))
            }
            return CGPoint(x: hub.x + x * cosine - y * sine, y: hub.y + x * sine + y * cosine)
        }
        var top = [CGPoint](), bottom = [CGPoint]()
        for index in 0...144 {
            let x = near + (far - near) * (1 - cos(.pi * CGFloat(index) / 144)) / 2
            var low: CGFloat = 0, high = max(radius, OrbEdgePose.halfHeight) + 2
            for _ in 0..<13 {
                let y = (low + high) / 2
                let a = wall.map { x - $0.wall(y) } ?? (hypot(x, y) - radius)
                let b = hypot(x - distance, y) - bead
                let h = max(0, blend - abs(a - b))
                if min(a, b) - h * h / max(0.001, 4 * blend) < 0 { low = y } else { high = y }
            }
            top.append(point(x, -low))
            bottom.append(point(x, low))
        }
        var path = Path()
        path.addLines(top + bottom.reversed())
        if edge != nil {
            path.addLine(to: point(-4, OrbEdgePose.halfHeight))
            path.addLine(to: point(-4, -OrbEdgePose.halfHeight))
        }
        path.closeSubpath()
        return path
    }
}

struct OrbFileGlyph: View {
    let motion: OrbFileMotion
    let width: CGFloat

    var body: some View {
        let size = width * 0.83
        let glyph = Image(systemName: "tray.and.arrow.down")
            .font(.system(size: size, weight: .medium))
        glyph.foregroundStyle(MetaxyIdentity.activeInk)
            .overlay {
                if motion.sweep < 1 {
                    LinearGradient(colors: [.clear, Color(red: 0.66, green: 0.85, blue: 1), .white, .clear],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .offset(x: (motion.sweep - 0.5) * size * 4)
                        .mask(glyph)
                }
            }
            .shadow(color: MetaxyIdentity.activeInk.opacity(0.28), radius: 4)
            .opacity(motion.ready)
    }
}
