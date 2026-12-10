import AppKit
import SwiftUI

/// A click opens the controls; a drag moves the floating window without taking
/// keyboard focus away from the call. VoiceOver uses the same button action.
struct OrbInteraction: NSViewRepresentable {
    let status: String
    let activate: () -> Void
    var collapsing = false
    var docked = false
    var move: ((CGPoint,Bool) -> Void)?
    var label: String?
    var hint: String?
    var clickPath: ((CGRect) -> Path)?

    final class Button: NSButton {
        var activate: () -> Void = {}
        private var pressLocation: NSPoint?
        private var previousPointer: NSPoint?
        private var overshoot: CGFloat = 0
        var move: ((CGPoint,Bool) -> Void)?
        var clickPath: ((CGRect) -> Path)?
        var edgeOvershootEnabled = true
        private var dragged = false
        private var appliedLabel: String?
        private var appliedTooltip: String?
        private var appliedStatus: String?

        func updatePresentation(label: String, tooltip: String, status: String) {
            // Parent view can update at every glass frame. Avoid redundant
            // AppKit accessibility/layout notifications for unchanged values.
            if appliedLabel != label { setAccessibilityLabel(label); appliedLabel = label }
            if appliedTooltip != tooltip { toolTip = tooltip; appliedTooltip = tooltip }
            if appliedStatus != status { setAccessibilityValue(status); appliedStatus = status }
        }

        @objc func openControls() { activate() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from:superview)
            guard containsClick(at: local) else { return nil }
            return super.hitTest(point)
        }
        private func containsClick(at point: NSPoint) -> Bool {
            clickPath?(bounds).contains(point) ?? NSBezierPath(ovalIn:bounds).contains(point)
        }
        override func mouseDown(with event: NSEvent) {
            pressLocation = window?.convertPoint(toScreen:event.locationInWindow)
            previousPointer = pressLocation
            overshoot = 0
            dragged = false
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start = pressLocation else { return }
            // A queued event belongs to the window's previous frame. Its
            // local coordinates cannot be converted using the new origin.
            // Share the group drag host's stable screen-space pointer.
            let now = NSEvent.mouseLocation
            // The pointer can stop at the last pixel before an off-centre grab
            // finishes pressing the lens. Consume physical motion only there.
            if edgeOvershootEnabled, let last = previousPointer {
                overshoot = OrbEdgePose.overshoot(overshoot, from: last.x, to: now.x,
                                                  delta: event.deltaX, screen: window?.screen?.frame)
            }
            previousPointer = now
            let dx = now.x - start.x + overshoot, dy = now.y - start.y
            guard dragged || hypot(dx, dy) > 4 else { return }
            dragged = true
            move?(NSPoint(x:dx,y:dy),false)
        }
        override func mouseUp(with event: NSEvent) {
            let clicked = pressLocation != nil && !dragged && containsClick(at: convert(event.locationInWindow, from: nil))
            if dragged, let start=pressLocation {
                let now = NSEvent.mouseLocation
                move?(CGPoint(x:now.x-start.x+overshoot,y:now.y-start.y),true)
            }
            pressLocation = nil
            previousPointer = nil
            if clicked { activate() }
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button(frame: .zero)
        button.isBordered = false
        button.title = ""
        button.target = button
        button.action = #selector(Button.openControls)
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Button, context: Context) -> CGSize? {
        guard label != nil, let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateNSView(_ button: Button, context: Context) {
        button.updatePresentation(label: L10n.text(label ?? (collapsing ? "Свернуть Metaxy" : "Развернуть Metaxy")),
            tooltip: L10n.text(hint ?? (docked ? "Нажми для управления · тяни от края, чтобы отцепить" :
            (collapsing ? "Свернуть · потяни для перемещения" : "Открыть управление · потяни к краю, чтобы закрепить"))),
            status: L10n.text(status))
        button.edgeOvershootEnabled = label == nil
        button.activate = activate
        button.move = move
        button.clickPath = clickPath
    }
}

enum OrbPanelLayout {
    static let compact = NSSize(width: 44, height: 44)

    static func frame(size requested: NSSize, anchor: NSPoint, in bounds: NSRect) -> NSRect {
        let size = NSSize(width: min(bounds.width, requested.width), height: min(bounds.height, requested.height))
        let origin = NSPoint(x: max(bounds.minX, min(anchor.x, bounds.maxX) - size.width),
                             y: max(bounds.minY, min(anchor.y, bounds.maxY) - size.height))
        return NSRect(origin: origin, size: size)
    }
}
