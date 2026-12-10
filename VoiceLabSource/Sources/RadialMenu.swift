import AppKit
import SwiftUI

/// AppKit screen coordinates. Hit paths, glass faces and glyphs share one layout.
struct OrbPlacement: Equatable {
    var capsule: CGRect
    var captionDock: CGRect = .null
    var captionScreen: CGRect = .null
    var hub: CGPoint
    var symbols: [OrbControl: CGPoint] = [:]
    var disk: CGRect = .zero
    var ringFrame: CGRect
    var radius: CGFloat { ringFrame.width / 2 }
    var sectors: [OrbControl: Path] = [:]
    var faces: [OrbControl: Path] = [:]
    var sectorAngles: [OrbControl: ClosedRange<CGFloat>] = [:]
    var actions: CGRect = .zero
    var sourcePicker: CGRect = .null
    var modelPreview: CGRect = .null
    var otherPreviews: [OrbControl: CGRect] = [:]
    var captionSources: CGRect = .null
    var layoutEditor: CGRect = .null
    var hint: CGRect = .null
    var stickyModels = false
    var stickyAuxiliary = false
    /// Reserve both compact and radial caption/pill layouts in the same host.
    var reservedCapsules: CGRect = .null

    var ringCenter: CGPoint { CGPoint(x: ringFrame.midX, y: ringFrame.midY) }

    func visibleHub(radial: Bool) -> CGPoint { radial ? ringCenter : hub }

    func control(at point: CGPoint) -> OrbControl? {
        let dx = point.x - ringCenter.x, dy = point.y - ringCenter.y
        let distance = hypot(dx, dy)
        guard distance >= RadialMenuLayout.coreRadius, distance <= radius,
              point.x >= disk.minX, point.x <= disk.maxX, point.y >= disk.minY, point.y <= disk.maxY else { return nil }
        let direction = atan2(dy, dx)
        return RadialMenuLayout.controls.first { id in
            guard let sector = sectorAngles[id] else { return false }
            var turn = (sector.upperBound - direction).truncatingRemainder(dividingBy: 2 * .pi)
            if turn < 0 { turn += 2 * .pi }
            return turn <= sector.upperBound - sector.lowerBound
        }
    }

    var bounds: CGRect {
        var rect = capsule.union(CGRect(x:hub.x-28,y:hub.y-28,width:56,height:56))
        if !sourcePicker.isNull { rect = rect.union(sourcePicker) }
        if !modelPreview.isNull { rect = rect.union(modelPreview) }
        for preview in otherPreviews.values where !preview.isNull {
            rect = rect.union(preview)
        }
        if !captionSources.isNull { rect = rect.union(captionSources) }
        if !layoutEditor.isNull { rect = rect.union(layoutEditor) }
        if !hint.isNull { rect = rect.union(hint) }
        if !actions.isEmpty { rect = rect.union(actions) }
        if !disk.isEmpty { rect = rect.union(disk) }
        if !reservedCapsules.isEmpty { rect = rect.union(reservedCapsules) }
        return rect
    }
}

enum RadialMenuLayout {
    static let radius: CGFloat = 76
    static let coreRadius: CGFloat = 24
    static let legacyControls: [OrbControl] = [.speech, .source, .models, .settings, .transport]
    static let previousControls: [OrbControl] = [.transport, .source, .models, .settings, .speech]
    static let controls: [OrbControl] = [.ownVoice, .captions, .language, .dictation, .settings]

    static func migratedOrder(_ saved: [String]) -> [OrbControl] {
        if saved == legacyControls.map(\.rawValue) || saved == previousControls.map(\.rawValue) { return controls }
        var order: [OrbControl] = []
        for raw in saved {
            if let control = OrbControl(rawValue: raw), controls.contains(control), !order.contains(control) { order.append(control) }
        }
        return order + controls.filter { !order.contains($0) }
    }
    // Reserve the same space for every preview so hovering does not move the ring.
    static let cardSize = CGSize(width:380,height:350)

    /// The play/pause symbol is wider than the other SF Symbols. Near a
    /// folded corner, preserve the full clickable sector and shrink only its
    /// ink as far as needed to avoid clipping (including its hover scale).
    static func glyphFontSize(_ control: OrbControl, at center: CGPoint, in screen: CGRect) -> CGFloat {
        guard control == .transport, !screen.isNull, !screen.isEmpty else { return 17 }
        let horizontalClearance = min(center.x - screen.minX, screen.maxX - center.x)
        // The 17pt playpause glyph needs 14.5pt on either side when hovered,
        // plus the shadow clearance. No change in the free wheel.
        return min(17, max(1, 17 * (horizontalClearance - 1.5) / 14.5))
    }

    static func clamp(_ anchor: CGPoint, to screen: CGRect) -> CGPoint {
        CGPoint(x:min(max(anchor.x,screen.minX),screen.maxX), y:min(max(anchor.y,screen.minY),screen.maxY))
    }

    // Keep the visible orb inside the usable display.
    static func clampHub(_ anchor: CGPoint, to screen: CGRect) -> CGPoint {
        let insetX = min(StickyOrbGeometry.orbRadius, screen.width / 2)
        let insetY = min(StickyOrbGeometry.orbRadius, screen.height / 2)
        return clamp(anchor, to: screen.insetBy(dx: insetX, dy: insetY))
    }

    /// Divide the part of the annulus inside the display into equal selectable
    /// areas. The radius stays fixed as room behind the grip disappears.
    static func place(at anchor: CGPoint, screen: CGRect, captions: CGSize?,
                      order: [OrbControl] = controls, edge: OrbEdge? = nil) -> OrbPlacement {
        let reach = min(radius, min(screen.width, screen.height) / 2)
        let inner = min(coreRadius, reach)
        var center = anchor
        if let edge { center.x = edge.wall(in: screen) }
        func pressure(_ distance: CGFloat, from outer: CGFloat, to inner: CGFloat) -> CGFloat {
            let t = min(1, max(0, (outer - distance) / max(1, outer - inner)))
            return t * t * (3 - 2 * t)
        }
        let left = center.x - screen.minX, right = screen.maxX - center.x
        let sideDistance = min(left, right)
        let sidePressure = pressure(sideDistance, from: reach, to: inner + 22)
        // Keep the ring clear while it turns from the horizontal edge toward
        // the side. Give that clearance back continuously on approach to the
        // corner, with the last grip diameter tracking the pointer directly.
        let alignment = pressure(sideDistance, from: reach + 144, to: reach + 56)
        let safeY = min(max(center.y, screen.minY + reach), screen.maxY - reach)
        let cornerApproach = pressure(sideDistance, from: reach, to: inner)
        center.y += (safeY - center.y) * alignment * (1 - cornerApproach)
        let bottom = center.y - screen.minY, top = screen.maxY - center.y
        let verticalPressure = pressure(min(bottom, top), from: reach, to: inner + 22)
        let ringFrame = CGRect(x: center.x - reach, y: center.y - reach, width: 2 * reach, height: 2 * reach)
        let disk = ringFrame.intersection(screen)
        var layout = OrbPlacement(capsule: CGRect(origin: anchor, size: .zero), hub: anchor, disk: disk, ringFrame: ringFrame)
        let regularStart = 0.9 * CGFloat.pi
        // Orient the seam toward the side before both walls cut into the ring.
        // This keeps the same action at each end while the side fan folds in half.
        let verticalDistance = min(bottom, top)
        let steeringDistance = verticalDistance + max(0, reach - verticalDistance)
            * alignment
        let verticalTurn: CGFloat = (bottom < top ? 1.5 * .pi : 0.5 * .pi) - regularStart
        let horizontalTurn: CGFloat = (left < right ? .pi : 0) - regularStart
        let sideRotation = pressure(sideDistance, from: reach + 56, to: reach - 8) * (1 - pressure(steeringDistance, from: reach, to: inner + 22))
        let verticalRotation = pressure(steeringDistance, from: reach + 56, to: reach - 8)
        let start = regularStart + verticalTurn * verticalRotation * (1 - sideRotation) + horizontalTurn * sideRotation
        let step = 2 * CGFloat.pi / 180
        func extent(_ angle: CGFloat, inset: CGFloat = 0) -> CGFloat {
            let x = cos(angle), y = sin(angle)
            var r = reach
            if abs(x) > 1e-8 { r = min(r, x > 0 ? (right - inset * sidePressure) / x : -(left - inset * sidePressure) / x) }
            if abs(y) > 1e-8 { r = min(r, y > 0 ? (top - inset * verticalPressure) / y : -(bottom - inset * verticalPressure) / y) }
            return max(0, r)
        }
        var areas: [CGFloat] = [0]
        let straightSide = edge != nil && verticalDistance >= reach
        let folding = !straightSide && disk.size != ringFrame.size
        if folding {
            for i in 0..<180 {
                let r = extent(start - (CGFloat(i) + 0.5) * step, inset: 12)
                areas.append(areas[i] + max(0, r * r - inner * inner))
            }
        }
        func angle(at fraction: CGFloat) -> CGFloat {
            if straightSide, let edge { return edge.inward * .pi / 2 - fraction * .pi }
            guard folding, let total = areas.last, total > 0 else { return start - fraction * 2 * .pi }
            if fraction == 0 { return start }
            if fraction == 1 { return start - 2 * .pi }
            let target = fraction * total
            let i = (areas.firstIndex { $0 > target } ?? 180) - 1
            let part = (target - areas[i]) / max(1e-10, areas[i + 1] - areas[i])
            return start - (CGFloat(i) + part) * step
        }
        func point(_ angle: CGFloat, _ r: CGFloat) -> CGPoint {
            CGPoint(x: center.x + r * cos(angle), y: center.y + r * sin(angle))
        }

        let n = CGFloat(max(1, order.count))
        let symbolRadius = inner + (0.51 + 0.10 * max(sidePressure, verticalPressure)) * (reach - inner)
        for (i, id) in order.enumerated() {
            let first = angle(at: CGFloat(i) / n), last = angle(at: CGFloat(i + 1) / n)
            let middle = angle(at: (CGFloat(i) + 0.5) / n)
            let symbolReach = extent(middle, inset: folding ? 12 : 0)
            let compact = folding || edge != nil
            // Stagger adjacent glyphs as two walls compress the arc. The
            // annulus keeps its original radius and each entire slice is clickable.
            let corner = pressure(sideDistance, from: reach, to: 10) * pressure(verticalDistance, from: reach, to: 10)
            let lift: CGFloat = i.isMultiple(of: 2) ? 10 : -9
            let ideal = point(middle, min(symbolReach, symbolRadius + corner * lift))
            let glyphMargin: CGFloat = compact ? 11 : 16.5
            let symbol = clamp(ideal, to: screen.insetBy(dx: glyphMargin, dy: glyphMargin))
            let samples = max(2, Int(ceil((first - last) / step)))
            let angles = (0...samples).map { first + (last - first) * CGFloat($0) / CGFloat(samples) }
            let outline = angles.map { point($0, extent($0)) } +
                angles.reversed().map { point($0, min(inner, extent($0))) }
            var hit = Path()
            hit.addLines(outline)
            hit.closeSubpath()
            let inset = outline.map {
                CGPoint(x: symbol.x + 0.956 * ($0.x - symbol.x), y: symbol.y + 0.956 * ($0.y - symbol.y))
            }
            layout.symbols[id] = symbol
            layout.sectorAngles[id] = last...first
            layout.sectors[id] = hit
            layout.faces[id] = roundedPolygon(inset)
        }
        layout.actions = panel(size: cardSize, near: center, in: screen, avoiding: [disk])
        if let captions {
            layout.capsule = panel(size: captions, near: center, in: screen, avoiding: [disk, layout.actions])
        }
        return layout
    }

    private static func roundedPolygon(_ points: [CGPoint]) -> Path {
        var result = Path()
        func trim(_ a:CGPoint,toward b:CGPoint)->CGPoint {
            let f = min(0.47,4.5/max(0.001,hypot(b.x-a.x,b.y-a.y)))
            return CGPoint(x:a.x+(b.x-a.x)*f,y:a.y+(b.y-a.y)*f)
        }
        for i in points.indices {
            let p = points[i], a = trim(p,toward:points[(i+points.count-1)%points.count])
            let b = trim(p,toward:points[(i+1)%points.count])
            if i == 0 { result.move(to:a) } else { result.addLine(to:a) }
            result.addQuadCurve(to:b,control:p)
        }
        result.closeSubpath()
        return result
    }

    /// Compare available rectangles on all four sides. Preserve the desired
    /// size when possible, then prefer the nearest position to the grip.
    static func panel(size:CGSize,near hub:CGPoint,in screen:CGRect,avoiding obstacles:[CGRect])->CGRect {
        let safe = screen.insetBy(dx:3,dy:3)
        var free = [safe]
        for obstacle in obstacles {
            let occupied = obstacle.insetBy(dx:-7,dy:-7)
            free = free.flatMap { area -> [CGRect] in
                let cut = area.intersection(occupied)
                guard !cut.isNull else { return [area] }
                return [
                    CGRect(x:area.minX,y:area.minY,width:cut.minX-area.minX,height:area.height),
                    CGRect(x:cut.maxX,y:area.minY,width:area.maxX-cut.maxX,height:area.height),
                    CGRect(x:area.minX,y:area.minY,width:area.width,height:cut.minY-area.minY),
                    CGRect(x:area.minX,y:cut.maxY,width:area.width,height:area.maxY-cut.maxY)
                ].filter { $0.width > 0 && $0.height > 0 }
            }
        }
        var best = CGRect.zero, bestArea: CGFloat = -1, bestDistance = CGFloat.infinity
        for area in free {
            let w = min(size.width,area.width), h = min(size.height,area.height)
            let rect = CGRect(x:min(max(hub.x-w/2,area.minX),area.maxX-w),
                              y:min(max(hub.y-h/2,area.minY),area.maxY-h),width:w,height:h)
            let distance = hypot((hub.x-rect.midX)*0.9,hub.y-rect.midY)
            if w*h > bestArea || (w*h == bestArea && distance < bestDistance) {
                best = rect; bestArea = w*h; bestDistance = distance
            }
        }
        return best
    }
}
