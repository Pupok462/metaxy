import AppKit
import SwiftUI

/// Moving a transparent host can invalidate SwiftUI's enter/exit pair while
/// the pointer stays still. Read the anchor's current screen geometry so an
/// attached face cannot lose its hover, or remain open after the pointer left.
struct OrbAttachedHintHover: NSViewRepresentable {
    let changed: (Bool, CGRect?) -> Void
    func makeNSView(context: Context) -> Anchor { Anchor(changed: changed) }
    func updateNSView(_ view: Anchor, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.stop() }

    final class Anchor: NSView {
        var changed: (Bool, CGRect?) -> Void
        private var timer: Timer?
        private var hovered = false
        init(changed: @escaping (Bool, CGRect?) -> Void) {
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
            hovered = inside; changed(inside, window.map { $0.convertToScreen(convert(bounds, to: nil)) })
        }
        func stop() {
            timer?.invalidate(); timer = nil
            if hovered { hovered = false; changed(false, nil) }
        }
    }
}

/// Ink and layout only. The scene unions the attachment into its own lens.
/// Parent, neck and hint must share one material and one outside rim.
struct OrbAttachedHint {
    let text: String
    let attachment: StickyGlassAttachment

    static func resolve(text: String, parent: CGRect, screen: CGRect,
                        avoiding occupied: [CGRect], anchor: CGRect? = nil, parentRadius: CGFloat = OrbPanelStyle.corner) -> Self? {
        guard !parent.isEmpty, !screen.isNull else { return nil }
        let safe = screen.insetBy(dx: 3, dy: 3)
        let width = min(safe.width, ceil((text as NSString).size(withAttributes:
            [.font: NSFont.systemFont(ofSize: OrbWheelHint.fontSize, weight: .medium)]).width) + 26)
        let height = OrbWheelHint.maximumSize.height
        let obstacles = occupied.filter { !$0.isNull && !$0.isEmpty }.map { $0.insetBy(dx: -3, dy: -3) }
        let child: CGRect
        if let anchor {
            // Four faces aligned to the actual control. Pick the closest face
            // that fits the screen and does not cover the orb, captions or panel.
            let x = min(max(anchor.midX - width / 2, safe.minX), safe.maxX - width)
            let y = min(max(anchor.midY - height / 2, safe.minY), safe.maxY - height)
            let candidates = [
                CGRect(x: x, y: parent.maxY + 8, width: width, height: height),
                CGRect(x: x, y: parent.minY - height - 8, width: width, height: height),
                CGRect(x: parent.maxX + 8, y: y, width: width, height: height),
                CGRect(x: parent.minX - width - 8, y: y, width: width, height: height)
            ].filter { safe.contains($0) && !$0.intersects(parent) && !obstacles.contains(where: $0.intersects) }
            func distance(_ rect: CGRect) -> CGFloat {
                let dx = max(rect.minX - anchor.midX, 0, anchor.midX - rect.maxX)
                let dy = max(rect.minY - anchor.midY, 0, anchor.midY - rect.maxY)
                return dx * dx + dy * dy
            }
            child = candidates.min { distance($0) < distance($1) } ?? .null
        } else {
            child = StickyOrbGeometry.panel(size: CGSize(width: width, height: height),
                around: parent, in: screen, gap: 8, avoiding: obstacles)
        }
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

/// One hover implementation for every settings-header action.
struct SettingsHeaderAction: View {
    let symbol: String
    let caption: String
    let identifier: String
    var showHint: ((String?, CGRect?) -> Void)? = nil
    let action: () -> Void
    @State private var hintTask: Task<Void, Never>?

    private func hover(_ inside: Bool, anchor: CGRect?) {
        hintTask?.cancel(); hintTask = nil
        guard inside else { showHint?(nil, nil); return }
        hintTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(OrbSurface.hintDwell))
            guard !Task.isCancelled else { return }
            showHint?(L10n.text(caption), anchor)
        }
    }
    private var button: some View {
        Button { hover(false, anchor: nil); action() } label: {
            Image(systemName: symbol).frame(width: 26, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(StudioGlassPressStyle())
        .accessibilityLabel(L10n.text(caption)).accessibilityIdentifier(identifier)
        .uiSmokeTarget(caption).onDisappear { hover(false, anchor: nil) }
    }
    var body: some View {
        if showHint == nil { button.help(L10n.text(caption)) }
        else { button.background(OrbAttachedHintHover(changed: { hover($0, anchor: $1) })) }
    }
}
