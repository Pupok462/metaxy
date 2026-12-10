import AppKit

extension OrbPlacement {
    /// Move the actual panel geometry, so glass, text and mouse regions keep
    /// one position throughout the spring. The hub stays under the hand.
    func trailingPanels(by offset: CGVector, radial: Bool, in screen: CGRect) -> OrbPlacement {
        guard offset != .zero else { return self }
        var result = self
        let obstacle = radial ? ringFrame : StickyOrbGeometry.orbFrame(at: hub)
        func moved(_ rect: CGRect) -> CGRect {
            guard !rect.isNull, !rect.isEmpty else { return rect }
            let destination = CaptionDocking.fit(rect.offsetBy(dx: offset.dx, dy: offset.dy), in: screen)
            let clearance = obstacle.insetBy(dx: -2, dy: -2)
            guard !rect.intersects(clearance), destination.intersects(clearance) else { return destination }
            // A trailing panel can stretch its neck, but cannot pass through
            // the wheel when the hand reverses direction.
            var lo: CGFloat = 0, hi: CGFloat = 1
            for _ in 0..<12 {
                let t = (lo + hi) / 2
                let candidate = rect.offsetBy(dx: (destination.minX - rect.minX) * t,
                                              dy: (destination.minY - rect.minY) * t)
                if candidate.intersects(clearance) { hi = t } else { lo = t }
            }
            return rect.offsetBy(dx: (destination.minX - rect.minX) * lo,
                                 dy: (destination.minY - rect.minY) * lo)
        }
        result.capsule = moved(capsule)
        result.captionDock = moved(captionDock)
        result.sourcePicker = moved(sourcePicker)
        result.modelPreview = moved(modelPreview)
        result.otherPreviews = otherPreviews.mapValues { moved($0) }
        result.captionSources = moved(captionSources)
        result.layoutEditor = moved(layoutEditor)
        result.hint = moved(hint)
        result.actions = moved(actions)
        result.reservedCapsules = moved(reservedCapsules)
        return result
    }
}
