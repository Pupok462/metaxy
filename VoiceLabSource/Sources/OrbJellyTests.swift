import SwiftUI

/// Offline geometry and physics checks for the soft dock and the soft drop.
enum OrbJellyTests {
    @MainActor static func nativeFileDrop() {
        guard NativeUISmoke.hasWindowServer else {
            print("SKIP: native file drop requires WindowServer")
            return
        }
        let check = SelfTests.assert
        let bounds = CGRect(x: 0, y: 0, width: 1024, height: 768)
        let window = NSWindow(contentRect: CGRect(x: 100, y: 120, width: 300, height: 220),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = OrbGroupDragHost(rootView: Color.clear)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // A native drag over passive glass must reach the registered host
        // even when no underlying SwiftUI button covers the release point.
        let hub = CGPoint(x: window.frame.midX, y: window.frame.midY)
        var placement = RadialMenuLayout.place(at: hub, screen: bounds, captions: nil)
        placement.captionScreen = bounds
        let bead = CGPoint(x: hub.x + 56, y: hub.y + 6)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let audio = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/drop-on.wav")
        board.writeObjects([audio as NSURL])
        var received: [URL] = []
        host.dropFiles = { received += $0; return true }
        host.fileDragActive = { true }
        host.acceptsDropAt = { OrbFileTarget(pointer: $0, placement: placement, radial: false, edge: nil).accepts }
        let basePoint = window.convertPoint(fromScreen: bead)
        let hit = host.hitTest(host.superview?.convert(basePoint, from: nil) ?? basePoint)
        check(hit === host && host.receiveFiles(board, at: bead) && received.map(\.path) == [audio.path],
                  "native host receives one audio file on the projected bead outside the hub")
        check(!host.receiveFiles(board, at: CGPoint(x: hub.x + 120, y: hub.y)) && received.map(\.path) == [audio.path],
                  "native host rejects the desktop beyond the bead")
    }

    static func fileDrag() {
        let check = SelfTests.assert
        let screen = CGRect(x: -20, y: 7, width: 1280, height: 800)
        for edge in [nil, OrbEdge.left, OrbEdge.right] {
            for radial in [false, true] {
                let hub = CGPoint(x: edge?.wall(in: screen) ?? screen.midX, y: screen.midY)
                var placement = RadialMenuLayout.place(at: hub, screen: screen, captions: nil, edge: edge)
                placement.captionScreen = screen
                let radius = radial ? placement.radius : StickyOrbGeometry.orbRadius
                let origin = placement.visibleHub(radial: radial)
                let sign = edge?.inward ?? 1
                let pointer = CGPoint(x: origin.x + sign * (radius + 22), y: origin.y)
                var motion = OrbFileMotion()
                let target = OrbFileTarget(pointer: pointer, placement: placement, radial: radial, edge: edge)
                motion.target = target
                for _ in 0..<90 { _ = motion.step(1 / 60, reduced: false) }
                check(target.accepts && motion.amount == 1 && motion.sweep == 1, "file drag: full capture and single shimmer")
                let rect = CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
                let dock = radial ? nil : edge.map { OrbEdgePose(side: $0) }
                let path = motion.contour(orb: rect, edge: dock, peek: 1)
                let connected = (1...Int(radius + 22)).allSatisfy { path.contains(CGPoint(x: sign * CGFloat($0), y: 0)) }
                check(connected, "file drag: one connected lens from hub to drop")
                let tip = motion.tip(at: .zero, radius: radius, docked: dock != nil)
                let outer = CGPoint(x: tip.x + sign * 16, y: tip.y)
                check(abs(outer.x) > radius && path.contains(outer) &&
                      motion.contains(outer, radius: radius, dock: dock?.side, peek: 1),
                      "file drag: outer bead belongs to the rendered drop destination")
                let release = CGPoint(x: origin.x + outer.x, y: origin.y - outer.y)
                let drop = OrbFileTarget(pointer: release, placement: placement, radial: radial,
                                         edge: edge, motion: motion, peek: 1)
                check(drop.accepts, "file drag: release inside bead outside original button")
                let cursor = CGPoint(x: origin.x + tip.x + sign * 24, y: origin.y - tip.y)
                check(OrbFileTarget(pointer: cursor, placement: placement, radial: radial, edge: edge,
                                    motion: motion, peek: 1).accepts,
                      "file drag: Finder cursor can lead a preview overlapping the bead")
                let far = CGPoint(x: origin.x + sign * 230, y: origin.y)
                let pass = OrbFileTarget(pointer: far, placement: placement, radial: radial, edge: edge)
                motion.target = pass
                _ = motion.step(0, reduced: true)
                check(!pass.accepts && motion.ready == 1 && motion.amount == 0, "file drag: passing by only shows the glyph")
                motion.target = nil
                for _ in 0..<90 { _ = motion.step(1 / 60, reduced: false) }
                check(motion.ready == 0 && motion.sweep == 0, "file drag: cancel returns to rest")
            }
        }
    }

    static func run() {
        fileDrag()
        let check = SelfTests.assert
        func settle(_ body: inout OrbJellyBody, frames: Int = 240, each: (OrbJellyBody) -> Void = { _ in }) {
            for _ in 0..<frames { body.step(1 / 60); each(body) }
        }

        var body = OrbJellyBody()
        check(body.settled, "jelly: a resting surface needs no display link")
        body.peek.target = 1
        body.step(1 / 60)
        check(body.pose.peek > 0 && body.pose.peek < 0.2, "jelly: hover grows the surface instead of jumping")
        var highest: CGFloat = 0
        settle(&body) { highest = max(highest, $0.pose.peek) }
        check(highest > 1.04 && highest < 1.3 && body.settled && abs(body.pose.peek - 1) < 0.01,
              "jelly: hover overshoots softly and comes to rest")
        check(body.pose.attachmentOffset == .zero, "panel inertia: hovering never displaces attached panels")

        var slow = OrbJellyBody(), fast = OrbJellyBody()
        slow.peek.target = 1; fast.peek.target = 1
        for _ in 0..<6 { slow.step(1 / 60) }
        for _ in 0..<12 { fast.step(1 / 120) }
        check(abs(slow.pose.peek - fast.pose.peek) < 0.01, "jelly: 60 and 120 Hz displays move alike")

        var drag = OrbJellyBody()
        for _ in 0..<30 { drag.carry(CGVector(dx: 10, dy: 0)); drag.step(1 / 60) }
        check(drag.pose.offset.dx < -6 && drag.pose.offset.dx >= -OrbJellyBody.maxOffset * 1.25 && abs(drag.pose.offset.dy) < 0.01,
              "jelly: the tail trails a dragged drop and stays bounded")
        check(drag.pose.attachmentOffset.dx < -12 && drag.pose.attachmentOffset.dx >= -OrbJellyBody.maxAttachmentOffset,
              "panel inertia: attached panels lag behind a dragged group within 18 points")
        var swing: CGFloat = 0
        var panelSwing: CGFloat = 0
        settle(&drag) { swing = max(swing, $0.pose.offset.dx); panelSwing = max(panelSwing, $0.pose.attachmentOffset.dx) }
        check(swing < 0.001 && drag.settled && hypot(drag.pose.offset.dx, drag.pose.offset.dy) < 0.1,
              "jelly: a stopped drop returns round without crossing centre")
        check(panelSwing < 0.001 && hypot(drag.pose.attachmentOffset.dx, drag.pose.attachmentOffset.dy) < 0.1,
              "panel inertia: release settles without recoil or persistent drift")
        drag.carry(CGVector(dx: 50, dy: -30)); drag.step(1 / 60); drag.rest()
        check(drag.pose.attachmentOffset == .zero && drag.settled,
              "panel inertia: reduced-motion rest clears the panel spring immediately")

        // Release and hold the pointer still: a subpixel overshoot is visible
        // as several pixels of glass/mark tremor on a Retina display.
        for hz in [30, 60, 120] {
            for direction in [CGVector(dx: 1, dy: 0), CGVector(dx: -1, dy: 0),
                              CGVector(dx: 0, dy: 1), CGVector(dx: 0, dy: -1),
                              CGVector(dx: 0.6, dy: 0.8), CGVector(dx: -0.6, dy: -0.8)] {
                var held = OrbJellyBody()
                let dt = CGFloat(1) / CGFloat(hz)
                for _ in 0..<hz / 2 {
                    held.carry(CGVector(dx: direction.dx * 600 * dt, dy: direction.dy * 600 * dt))
                    held.step(dt)
                }
                var crossesCentre = false
                for _ in 0..<hz {
                    held.step(dt)
                    for offset in [held.pose.offset, held.pose.attachmentOffset] {
                        if offset.dx * direction.dx + offset.dy * direction.dy > 0.001 { crossesCentre = true }
                    }
                }
                check(!crossesCentre && held.settled,
                      "drag release: orb and panels settle without recoil at \(hz) Hz, \(direction)")
                held.rest()
                check(held.pose.offset == .zero && held.pose.attachmentOffset == .zero,
                      "drag release: the last frame is exactly at rest")
            }
        }

        let screen = CGRect(x: -20, y: 7, width: 1280, height: 800)
        for side in [OrbEdge.left, .right] {
            let pose = OrbEdgePose(side: side)
            let hub = CGPoint(x: side.wall(in: screen), y: 420)
            for lean in [CGFloat(-20), -9, 0, 9, 20] {
                for peek in [CGFloat(-0.2), 0, 0.6, 1, 1.3] {
                    let soft = OrbJellyPose(peek: peek, offset: CGVector(dx: 0, dy: lean))
                    let path = OrbHubHitRegion.clickPath(at: hub, pose: pose, radial: false, peek: false, jelly: soft)
                    let reach = pose.reach(peek: peek)
                    let crown = CGPoint(x: hub.x + side.inward * (reach - 0.4), y: hub.y + lean * (reach - 0.4) / reach)
                    check(path.contains(crown), "jelly: the crown leans to the pointer")
                    let columns = EdgeInputMask.columns(path: path, clipping: screen) {
                        hub.y + lean / reach * side.distance($0, in: screen)
                    }
                    let inside = columns.allSatisfy { c in
                        [0.001, 0.5, 0.999].allSatisfy { x in [0.001, 0.5, 0.999].allSatisfy { y in
                            path.contains(CGPoint(x: c.minX + c.width * x, y: c.minY + c.height * y))
                        } }
                    }
                    check(columns.count >= Int(reach) - 3 && inside, "jelly: native click strips stay inside a leaning contour")
                    let ink = OrbHubInkLayout.make(hub: hub, pose: pose, radial: false, peek: false, screen: screen, jelly: soft)
                    check(ink.width >= 7 && OrbHubInkLayout.inkEnvelope(center: ink.center, width: ink.width).allSatisfy {
                        path.contains($0) && screen.contains($0)
                    }, "jelly: the mark stays inside the moving glass")
                    // Drawing is y-down: the painted contour must match the click contour.
                    let orb = CGRect(x: hub.x - 20, y: -hub.y - 20, width: 40, height: 40)
                    let drawn = StickyGlassSilhouette(orb: orb, menu: .zero, submenu: .zero, edgePose: pose).softened(soft).path(in: orb)
                    check(drawn.contains(CGPoint(x: crown.x, y: -crown.y)), "jelly: painted and clickable contours agree")
                }
            }
        }
        let free = CGPoint(x: 600, y: 420)
        for angle in stride(from: CGFloat(0), to: 2 * .pi, by: .pi / 6) {
            let soft = OrbJellyPose(offset: CGVector(dx: 14 * cos(angle), dy: 14 * sin(angle)))
            let path = OrbHubHitRegion.clickPath(at: free, pose: nil, radial: false, peek: false, jelly: soft)
            check(path.contains(CGPoint(x: free.x + 25 * cos(angle), y: free.y + 25 * sin(angle))) &&
                  !path.contains(CGPoint(x: free.x - 21 * cos(angle), y: free.y - 21 * sin(angle))),
                  "jelly: a free drop stretches only toward its tail")
            let ink = OrbHubInkLayout.make(hub: free, pose: nil, radial: false, peek: false, screen: screen, jelly: soft)
            check(ink.width >= 20 && OrbHubInkLayout.inkEnvelope(center: ink.center, width: ink.width).allSatisfy { path.contains($0) },
                  "jelly: the mark stays inside a stretched drop")
        }
        // Docking and tear-off: the contour must move continuously, stay
        // smooth, and meet the resting dock and the free circle exactly.
        for side in [OrbEdge.left, .right] {
            let rect = CGRect(x: side == .left ? 100 : 28, y: 340, width: 72, height: 160)
            func glass(_ pose: OrbEdgePose, peek: CGFloat = 0) -> Path {
                OrbEdgeGlass(side: side, spread: pose.spread, pull: pose.pull, peek: peek).path(in: rect)
            }
            func tip(_ path: Path) -> CGFloat {
                side == .left ? path.boundingRect.maxX - 100 : 100 - path.boundingRect.minX
            }
            func halfHeight(_ path: Path, _ x: CGFloat) -> CGFloat {
                let px = 100 + side.inward * x
                guard path.contains(CGPoint(x: px, y: 420)) else { return 0 }
                var low: CGFloat = 0, high: CGFloat = 80
                for _ in 0..<14 {
                    let middle = (low + high) / 2
                    if path.contains(CGPoint(x: px, y: 420 + middle)) { low = middle } else { high = middle }
                }
                return low
            }
            var states: [OrbEdgePose] = (0...60).map { OrbEdgePose(side: side, spread: CGFloat($0) / 60) }
            states += (0...84).map { OrbEdgePose(side: side, pull: CGFloat($0) / 2) }
            var last: Path?
            var snapped = false, worst: CGFloat = 0, tips = true, body = true
            for pose in states {
                let path = glass(pose)
                // The union swells the crown slightly, but never backwards.
                let lead = tip(path) - pose.reach(peek: 0)
                tips = tips && lead > -0.6 && lead < 4.8
                if pose.pull > 0, let last { tips = tips && tip(path) >= tip(last) - 0.05 }
                let ink = OrbHubInkLayout.make(hub: CGPoint(x: side.wall(in: screen), y: 420), pose: pose, radial: false, peek: false, screen: screen)
                body = body && ink.width >= 12
                if let last {
                    for x in stride(from: CGFloat(0.5), through: 60, by: 1.5) where x < min(tip(path), tip(last)) - 4 && x > 1 {
                        let a = halfHeight(path, x), b = halfHeight(last, x)
                        // The neck itself opens in one step when it breaks.
                        if a == 0 || b == 0 { snapped = snapped || pose.pull > 24 } else { worst = max(worst, abs(a - b)) }
                    }
                }
                last = path
            }
            check(tips, "tear-off: the far end follows the hand at every stage")
            check(worst < 8, "tear-off: the contour changes without jumps, worst \(worst)")
            check(snapped && body, "tear-off: the neck thins and breaks late, the mark always fits the body")
            let dock = glass(OrbEdgePose(side: side)), almost = glass(OrbEdgePose(side: side, spread: 0.9999))
            let lifted = glass(OrbEdgePose(side: side, pull: 0.01))
            check(stride(from: CGFloat(0.7), to: 15, by: 0.7).allSatisfy {
                // Path.contains flattens the dock's cubics by up to 2 points.
                abs(halfHeight(dock, $0) - halfHeight(almost, $0)) < 2.5 && abs(halfHeight(dock, $0) - halfHeight(lifted, $0)) < 2.5
            }, "tear-off: the liquid body lands exactly on the resting dock")
            let released = glass(OrbEdgePose(side: side, pull: OrbEdgePose.detachDistance))
            check(abs(released.boundingRect.width - 40) < 0.2 && abs(released.boundingRect.height - 40) < 0.2 &&
                  abs(released.boundingRect.midX - (100 + side.inward * 42)) < 0.2,
                  "tear-off: the released body is exactly the free circle")
        }
        let plain = OrbHubHitRegion.clickPath(at: free, pose: nil, radial: false, peek: false)
        check(OrbHubHitRegion.clickPath(at: free, pose: nil, radial: false, peek: false, jelly: OrbJellyPose()) == plain,
              "jelly: at rest the free drop is the exact circle")
    }
}
