import Foundation
import CoreGraphics

/// Global AppKit screen coordinates (positive Y is up).
enum StickyOrbGeometry {
    static let orbRadius: CGFloat = 20
    static let orbDiameter = 2 * orbRadius
    static let gap: CGFloat = 12
    static let submenuGap: CGFloat = 10

    enum Side: CaseIterable {
        case right, left, above, below

        var horizontal: Bool { self == .right || self == .left }

        func area(nextTo source: CGRect, inside safe: CGRect, gap: CGFloat) -> CGRect {
            switch self {
            case .right:
                let x = max(safe.minX, source.maxX + gap)
                return CGRect(x: x, y: safe.minY, width: max(0, safe.maxX - x), height: safe.height)
            case .left:
                let x = min(safe.maxX, source.minX - gap)
                return CGRect(x: safe.minX, y: safe.minY, width: max(0, x - safe.minX), height: safe.height)
            case .above:
                let y = max(safe.minY, source.maxY + gap)
                return CGRect(x: safe.minX, y: y, width: safe.width, height: max(0, safe.maxY - y))
            case .below:
                let y = min(safe.maxY, source.minY - gap)
                return CGRect(x: safe.minX, y: safe.minY, width: safe.width, height: max(0, y - safe.minY))
            }
        }

        func place(size: CGSize, inside area: CGRect, anchor: CGPoint,
                   childTopInset: CGFloat?) -> CGRect {
            let w = min(size.width, area.width), h = min(size.height, area.height)
            let idealY = childTopInset.map { anchor.y - h + $0 } ?? (anchor.y - h / 2)
            let x = min(max(anchor.x - w / 2, area.minX), area.maxX - w)
            let y = min(max(idealY, area.minY), area.maxY - h)
            switch self {
            case .right: return CGRect(x: area.minX, y: y, width: w, height: h)
            case .left: return CGRect(x: area.maxX - w, y: y, width: w, height: h)
            case .above: return CGRect(x: x, y: area.minY, width: w, height: h)
            case .below: return CGRect(x: x, y: area.maxY - h, width: w, height: h)
            }
        }
    }

    private struct Candidate {
        let frame: CGRect
        let gap: CGFloat
        let alignment: CGFloat
        let clearance: CGFloat
        let side: Side

        func preferred(to other: Candidate, submenu: Bool, facing: Side?) -> Bool {
            let area = frame.width * frame.height, otherArea = other.frame.width * other.frame.height
            if abs(area - otherArea) > 0.01 { return area > otherArea }
            if abs(gap - other.gap) > 0.01 { return gap < other.gap }
            if let facing, (side == facing) != (other.side == facing) { return side == facing }
            if submenu && side.horizontal != other.side.horizontal { return side.horizontal }
            if abs(alignment - other.alignment) > 0.01 { return alignment < other.alignment }
            return clearance > other.clearance
        }
    }

    static func orbFrame(at hub: CGPoint) -> CGRect {
        CGRect(x: hub.x - orbRadius, y: hub.y - orbRadius,
               width: 2 * orbRadius, height: 2 * orbRadius)
    }

    /// Center the menu on the facing side. Near the physical display corner,
    /// use a diagonal so the glass pulls naturally out of the rounded corner.
    static func panel(size: CGSize, around source: CGRect, in screen: CGRect,
                      gap: CGFloat = gap, avoiding obstacles: [CGRect] = [], facing: Side? = nil) -> CGRect {
        let safe = screen.insetBy(dx: 3, dy: 3)
        let hub = CGPoint(x: source.midX, y: source.midY)
        let left = hub.x - safe.minX, right = safe.maxX - hub.x
        let bottom = hub.y - safe.minY, top = safe.maxY - hub.y
        let cornerDistance = orbRadius + 16
        if max(source.width, source.height) <= 2 * orbRadius + 0.5 &&
            min(left, right) < cornerDistance && min(bottom, top) < cornerDistance {
            let offset = max(source.width, source.height) / 2 + gap * 0.17
            let x = left <= right ? hub.x + offset : hub.x - offset - size.width
            let y = bottom <= top ? hub.y + offset : hub.y - offset - size.height
            let diagonal = CGRect(x: x, y: y, width: size.width, height: size.height)
            if safe.contains(diagonal) && !obstacles.contains(where: { $0.intersects(diagonal) }) { return diagonal }
        }
        return best(size: size, source: source, anchor: hub, safe: safe,
                    gap: gap, obstacles: obstacles, childTopInset: nil, facing: facing)
    }

    /// Resolve which face of the circular source the preview sits beside.
    static func side(of panel: CGRect, around source: CGRect) -> Side? {
        guard !panel.isNull && !panel.isEmpty else { return nil }
        let edges: [(Side, CGFloat)] = [
            (.right, panel.minX - source.maxX), (.left, source.minX - panel.maxX),
            (.above, panel.minY - source.maxY), (.below, source.minY - panel.maxY)
        ]
        return edges.filter { $0.1 >= 0 }.min(by: { $0.1 < $1.1 })?.0
    }

    /// Align the first submenu row to the parent's footer when possible.
    /// The parent remains stationary and the submenu avoids both other shapes.
    static func submenu(size: CGSize, parent: CGRect, anchorY: CGFloat,
                        avoiding obstacle: CGRect, in screen: CGRect) -> CGRect {
        let safe = screen.insetBy(dx: 3, dy: 3)
        let anchor = CGPoint(x: parent.midX, y: anchorY)
        let result = best(size: size, source: parent, anchor: anchor, safe: safe,
                          gap: submenuGap, obstacles: [obstacle.insetBy(dx: -3, dy: -3)],
                          childTopInset: min(size.height / 2, 16))
        if result.size == size { return result }
        // Subtracting an obstacle fragments free space into rectangles. A large
        // editor can span those fragments without intersecting the obstacle.
        let xs = [parent.maxX + submenuGap, parent.minX - submenuGap - size.width,
                  safe.minX, safe.maxX - size.width,
                  obstacle.maxX + 3, obstacle.minX - 3 - size.width]
        let ys = [anchorY - size.height + 16, parent.maxY + submenuGap,
                  parent.minY - submenuGap - size.height, safe.minY, safe.maxY - size.height,
                  obstacle.maxY + 3, obstacle.minY - 3 - size.height]
        var candidates: [CGRect] = []
        for x in xs { for y in ys {
            let frame = CGRect(x: min(max(x, safe.minX), safe.maxX - size.width),
                               y: min(max(y, safe.minY), safe.maxY - size.height),
                               width: size.width, height: size.height)
            if safe.contains(frame) && !frame.intersects(parent) && !frame.intersects(obstacle.insetBy(dx: -3, dy: -3)) {
                candidates.append(frame)
            }
        }}
        return candidates.min { a, b in
            hypot(a.midX - anchor.x, a.maxY - anchor.y) < hypot(b.midX - anchor.x, b.maxY - anchor.y)
        } ?? result
    }

    private static func best(size: CGSize, source: CGRect, anchor: CGPoint,
                             safe: CGRect, gap: CGFloat, obstacles: [CGRect],
                             childTopInset: CGFloat?, facing: Side? = nil) -> CGRect {
        guard safe.width > 0 && safe.height > 0 else { return .null }
        var best: Candidate?
        for side in Side.allCases {
            var free = [side.area(nextTo: source, inside: safe, gap: gap)]
            for obstacle in obstacles {
                free = free.flatMap { subtract(obstacle, from: $0) }
            }
            for area in free where area.width > 0 && area.height > 0 {
                let rect = side.place(size: size, inside: area, anchor: anchor,
                                      childTopInset: childTopInset)
                let dx = max(source.minX - rect.maxX, rect.minX - source.maxX, 0)
                let dy = max(source.minY - rect.maxY, rect.minY - source.maxY, 0)
                let actualAnchor = side.horizontal && childTopInset != nil
                    ? rect.maxY - min(childTopInset ?? 0, rect.height / 2)
                    : side.horizontal ? rect.midY : rect.midX
                let requestedAnchor = side.horizontal ? anchor.y : anchor.x
                let candidate = Candidate(frame: rect, gap: hypot(dx, dy),
                                          alignment: abs(actualAnchor - requestedAnchor),
                                          clearance: side.horizontal ? area.width - rect.width : area.height - rect.height,
                                          side: side)
                if best.map({ candidate.preferred(to: $0, submenu: childTopInset != nil, facing: facing) }) ?? true {
                    best = candidate
                }
            }
        }
        return best?.frame ?? .null
    }

    private static func subtract(_ obstacle: CGRect, from area: CGRect) -> [CGRect] {
        let cut = area.intersection(obstacle)
        guard !cut.isNull && !cut.isEmpty else { return [area] }
        return [
            CGRect(x: area.minX, y: area.minY, width: cut.minX - area.minX, height: area.height),
            CGRect(x: cut.maxX, y: area.minY, width: area.maxX - cut.maxX, height: area.height),
            CGRect(x: area.minX, y: area.minY, width: area.width, height: cut.minY - area.minY),
            CGRect(x: area.minX, y: cut.maxY, width: area.width, height: area.maxY - cut.maxY)
        ].filter { $0.width > 0 && $0.height > 0 }
    }
}
