import SwiftUI

/// The moment between the wall and a free drop. Two liquid bodies, a mound on
/// the wall and a round drop, are joined by a smooth union, so the neck thins,
/// snaps and retracts without corners. All lengths are measured from the wall.
struct OrbMeniscus {
    static let samples = 72
    let moundDepth: CGFloat, moundHalf: CGFloat
    let center: CGFloat, radius: CGFloat
    let blend: CGFloat

    static func ease(_ t: CGFloat) -> CGFloat {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }

    /// `stretch` carries the tail of a moving drop through the contact.
    init(pose: OrbEdgePose, peek: CGFloat, stretch: CGFloat = 0) {
        let depth = OrbEdgePose.depth(peek: peek), free = StickyOrbGeometry.orbRadius
        // The drop starts as wide and flat as the crown it rises from.
        let broad = free * 1.3, tip = pose.reach(peek: peek) + stretch
        if pose.pull > 0 {
            let f = min(1, pose.pull / OrbEdgePose.detachDistance)
            let drained = Self.ease(f / 0.95)
            moundDepth = depth * (1 - drained)
            moundHalf = OrbEdgePose.halfHeight * (1 - 0.62 * drained)
            radius = broad + (free - broad) * Self.ease(f / 0.85)
            blend = 19 * Self.ease(f / 0.22)
        } else {
            let s = min(1, max(0, pose.spread))
            moundDepth = depth * Self.ease(s)
            moundHalf = free + (OrbEdgePose.halfHeight - free) * Self.ease(s)
            radius = free + (broad - free) * s
            blend = 16 * Self.ease(s / 0.35) * Self.ease((1 - s) / 0.45)
        }
        center = tip - radius
    }

    /// The resting dock's own silhouette, normalised to depth 1 and half
    /// height 1, so a landed drop matches the dock exactly.
    private static let mound: [CGFloat] = {
        var table = [CGFloat](repeating: 0, count: 129)
        let curves: [[CGPoint]] = [
            [.init(x:0,y:25),.init(x:0,y:20),.init(x:2,y:16),.init(x:4,y:14)],
            [.init(x:4,y:14),.init(x:7,y:11),.init(x:8,y:8),.init(x:8,y:0)],
        ]
        var points: [CGPoint] = []
        for c in curves {
            for i in 0...200 {
                let t = CGFloat(i) / 200, m = 1 - t
                let a = m*m*m, b = 3*m*m*t, d = 3*m*t*t, e = t*t*t
                points.append(CGPoint(x: (a*c[0].x + b*c[1].x + d*c[2].x + e*c[3].x) / 8,
                                      y: (a*c[0].y + b*c[1].y + d*c[2].y + e*c[3].y) / 25))
            }
        }
        var index = points.count - 1 // y grows from the crown to the wall
        for i in 0..<table.count {
            let y = CGFloat(i) / 128
            while index > 0, points[index].y < y { index -= 1 }
            let p = points[index], q = points[min(points.count - 1, index + 1)]
            let span = p.y - q.y
            table[i] = span > 0.000001 ? q.x + (p.x - q.x) * min(1, max(0, (y - q.y) / span)) : p.x
        }
        table[128] = 0
        return table
    }()

    private func wall(_ y: CGFloat) -> CGFloat {
        guard moundHalf > 0, y < moundHalf else { return 0 }
        let u = y / moundHalf * 128
        let i = min(127, Int(u))
        return moundDepth * (Self.mound[i] + (Self.mound[i+1] - Self.mound[i]) * (u - CGFloat(i)))
    }

    /// Negative inside. Grows with |y| in every column.
    private func field(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
        let a = x - wall(y)
        let b = hypot(x - center, y) - radius
        guard blend > 0.001 else { return min(a, b) }
        let h = max(0, blend - abs(a - b)) / blend
        return min(a, b) - h * h * blend / 4
    }

    private func half(_ x: CGFloat) -> CGFloat? {
        guard field(x, 0) < 0 else { return nil }
        var low: CGFloat = 0, high: CGFloat = 80
        for _ in 0..<18 {
            let middle = (low + high) / 2
            if field(x, middle) < 0 { low = middle } else { high = middle }
        }
        return low
    }

    private func edge(_ inside: CGFloat, _ outside: CGFloat) -> CGFloat {
        var a = inside, b = outside
        for _ in 0..<22 {
            let m = (a + b) / 2
            if field(m, 0) < 0 { a = m } else { b = m }
        }
        return a
    }

    /// Pieces along the axis: one connected body, or a drop and what is left
    /// of the mound after the neck has snapped.
    func pieces() -> [[CGPoint]] {
        let far = center + radius + blend + moundDepth + 4
        let steps = 160
        var spans: [(CGFloat, CGFloat)] = []
        var start: CGFloat?
        var previous: CGFloat = 0
        for i in 0...steps {
            let x = far * CGFloat(i) / CGFloat(steps)
            let inside = field(x, 0) < 0
            if inside, start == nil { start = i == 0 ? 0 : edge(x, previous) }
            if !inside, let s = start { spans.append((s, edge(previous, x))); start = nil }
            previous = x
        }
        return spans.compactMap { span in
            guard span.1 - span.0 > 0.05 else { return nil }
            var line: [CGPoint] = []
            for i in 0...Self.samples {
                // Cosine spacing follows the vertical tangents at both ends.
                let t = (1 - cos(.pi * CGFloat(i) / CGFloat(Self.samples))) / 2
                let x = span.0 + (span.1 - span.0) * t
                let end = i == 0 ? span.0 > 0 : i == Self.samples
                line.append(CGPoint(x: x, y: end ? 0 : half(x) ?? 0))
            }
            return line
        }
    }

    func path(side: OrbEdge, in rect: CGRect) -> Path {
        let wallX = side == .left ? rect.minX : rect.maxX
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: wallX + side.inward * x, y: rect.midY + y) }
        var path = Path()
        for line in pieces() {
            guard let first = line.first else { continue }
            path.move(to: at(first.x, -first.y))
            for p in line.dropFirst() { path.addLine(to: at(p.x, -p.y)) }
            for p in line.dropLast().reversed() { path.addLine(to: at(p.x, p.y)) }
            if first.x == 0 {
                // Keep the straight closing seam beyond the display.
                path.addLine(to: at(-4, first.y))
                path.addLine(to: at(-4, -first.y))
            }
            path.closeSubpath()
        }
        return path
    }
}
