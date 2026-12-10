import AppKit
import SwiftUI

/// Moving a transparent host can invalidate SwiftUI's enter/exit pair while
/// the pointer stays still. Read the anchor's current screen geometry so an
/// attached face cannot lose its hover, or remain open after the pointer left.
struct OrbAttachedHintHover: NSViewRepresentable {
    let changed: (Bool) -> Void
    func makeNSView(context: Context) -> Anchor { Anchor(changed: changed) }
    func updateNSView(_ view: Anchor, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.stop() }

    final class Anchor: NSView {
        var changed: (Bool) -> Void
        private var timer: Timer?
        private var hovered = false
        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateHover() }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        private func updateHover() {
            let pointer = NSEvent.mouseLocation
            let inside = window.map { window in
                window.isVisible && !isHiddenOrHasHiddenAncestor &&
                window.convertToScreen(convert(bounds, to: nil)).contains(pointer) &&
                NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: 0) == window.windowNumber
            } ?? false
            guard inside != hovered else { return }
            hovered = inside; changed(inside)
        }
        func stop() {
            timer?.invalidate(); timer = nil
            if hovered { hovered = false; changed(false) }
        }
    }
}

/// Ink and layout only. The scene unions the attachment into its own lens.
/// Parent, neck and hint must share one material and one outside rim.
struct OrbAttachedHint {
    let text: String
    let attachment: StickyGlassAttachment

    static func resolve(text: String, parent: CGRect, screen: CGRect,
                        avoiding occupied: [CGRect], parentRadius: CGFloat = OrbPanelStyle.corner) -> Self? {
        guard !parent.isEmpty, !screen.isNull else { return nil }
        let safe = screen.insetBy(dx: 3, dy: 3)
        let width = min(safe.width, ceil((text as NSString).size(withAttributes:
            [.font: NSFont.systemFont(ofSize: OrbWheelHint.fontSize, weight: .medium)]).width) + 26)
        let height = OrbWheelHint.maximumSize.height
        let obstacles = occupied.filter { !$0.isNull && !$0.isEmpty }.map { $0.insetBy(dx: -3, dy: -3) }
        let child = StickyOrbGeometry.panel(size: CGSize(width: width, height: height),
            around: parent, in: screen, gap: 8, avoiding: obstacles)
        guard !child.isNull, child.width >= width - 0.5, child.height >= height - 0.5,
              safe.contains(child), !parent.intersects(child),
              !obstacles.contains(where: { $0.intersects(child) }) else { return nil }
        return Self(text: text, attachment: StickyGlassAttachment(parent: parent, child: child,
            parentRadius: parentRadius, childRadius: height / 2, startWidth: 3.2, endWidth: 3.2))
    }
}

/// Native-size ink travels with the glass; its reveal is clipped to the growing
/// drop rather than scaling the letters or exposing the final label at once.
struct OrbAttachedHintInk: View {
    @ObservedObject var motion: SourceBornMotion
    let text: String
    let canvas: CGRect
    var body: some View {
        let pose=motion.pose, viewport=pose.viewport
        let delta=CGPoint(x:viewport.midX-pose.target.midX,y:viewport.midY-pose.target.midY)
        OrbWheelHintLabel(text:text)
            .frame(width:pose.content.width,height:pose.content.height)
            .transaction { $0.animation=nil }
            .position(x:pose.content.midX+delta.x-canvas.minX,y:canvas.maxY-pose.content.midY-delta.y)
            .frame(width:canvas.width,height:canvas.height,alignment:.topLeading)
            .mask {
                Capsule().frame(width:viewport.width,height:viewport.height)
                    .position(x:viewport.midX-canvas.minX,y:canvas.maxY-viewport.midY)
            }
            .opacity(pose.ink)
            .allowsHitTesting(false)
            .accessibilityHidden(!pose.settled)
            .accessibilityIdentifier("settings.readiness.hint")
    }
}
