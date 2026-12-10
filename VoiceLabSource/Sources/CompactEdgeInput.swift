import AppKit
import SwiftUI

/// WindowServer routes an NSPanel's entire rectangular frame, even when
/// SwiftUI paints transparent pixels. Conservative one-point columns put the
/// click surfaces wholly inside the same contour that draws the dock.
enum EdgeInputMask {
    /// `axis` is the ridge of a leaning contour; nil keeps the straight one.
    static func columns(path: Path, clipping bounds: CGRect, width: CGFloat = 1,
                        axis: ((CGFloat) -> CGFloat)? = nil) -> [CGRect] {
        let available = path.boundingRect.intersection(bounds)
        guard !available.isNull, !available.isEmpty, width > 0, width.isFinite else { return [] }
        let inset: CGFloat = 0.125

        func span(at x: CGFloat) -> (CGFloat, CGFloat)? {
            let centerY = min(available.maxY, max(available.minY, axis?(x) ?? available.midY))
            guard path.contains(CGPoint(x: x, y: centerY)) else { return nil }
            var outside = available.minY, inside = centerY
            for _ in 0..<13 {
                let y = (outside + inside) / 2
                if path.contains(CGPoint(x: x, y: y)) { inside = y } else { outside = y }
            }
            let bottom = inside
            outside = available.maxY; inside = centerY
            for _ in 0..<13 {
                let y = (outside + inside) / 2
                if path.contains(CGPoint(x: x, y: y)) { inside = y } else { outside = y }
            }
            return (bottom, inside)
        }

        var result: [CGRect] = []
        var x = available.minX
        while x < available.maxX {
            let nextX = min(available.maxX, x + width)
            let epsilon = min(0.001, (nextX - x) / 4)
            // A stable dock has a vertically convex, monotone tapered contour.
            // Sample both limits rather than extending a rectangle to the
            // (larger) center cross-section.
            if let left = span(at: x + epsilon),
               let middle = span(at: (x + nextX) / 2),
               let right = span(at: nextX - epsilon) {
                let low = ceil((max(left.0, middle.0, right.0) + inset) * 2) / 2
                let high = floor((min(left.1, middle.1, right.1) - inset) * 2) / 2
                if high > low {
                    result.append(CGRect(x: x, y: low, width: nextX - x, height: high - low))
                }
            }
            x = nextX
        }
        return result
    }
}

private final class EdgeInputPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class EdgeInputView: NSView {
    weak var owner: CompactEdgeInputSurface?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { owner?.contextMenu(event, view: self); return }
        owner?.begin(event, view: self)
    }
    override func mouseDragged(with event: NSEvent) { owner?.drag(event) }
    override func mouseUp(with event: NSEvent) { owner?.end(event) }
    override func rightMouseDown(with event: NSEvent) { owner?.contextMenu(event, view: self) }
    override func mouseMoved(with event: NSEvent) { owner?.onPointerMove?() }
    override func scrollWheel(with event: NSEvent) { owner?.scroll(event) }
    // A file dragged from Finder lands on these strips while the orb is
    // docked; hand it to the same drop target as the free orb.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { owner?.dropTarget?.draggingEntered(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { owner?.dropTarget?.draggingUpdated(sender) ?? [] }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        // Neighbouring strips are 1 pt wide: crossing one is not leaving the orb.
        DispatchQueue.main.async { [weak owner] in
            guard let owner, !owner.contains(NSEvent.mouseLocation) else { return }
            owner.dropTarget?.draggingExited(sender)
        }
    }
    override func draggingEnded(_ sender: NSDraggingInfo) { owner?.dropTarget?.draggingEnded(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { owner?.dropTarget?.performDragOperation(sender) ?? false }
}

/// The renderer remains one NSPanel and all state/gesture intents are still
/// owned by StudioApplication. These pooled rectangular input panels only
/// replace WindowServer hit routing while the compact dock is alone.
@MainActor
final class CompactEdgeInputSurface {
    var onActivate: (() -> Void)?
    var onMove: ((CGPoint, Bool) -> Void)?
    var onContextMenu: ((NSEvent, NSView) -> Void)?
    var onPointerMove: (() -> Void)?
    var onScroll: ((NSEvent) -> Void)?
    var onCaptureEnded: (() -> Void)?
    weak var dropTarget: NSView?

    private struct Press {
        let panel: NSWindow
        let start: CGPoint
        let path: Path
        var previous: CGPoint
        var overshoot: CGFloat = 0
        var dragged = false
        var translation = CGPoint.zero
        var lastEventAt: TimeInterval
    }

    private var panels: [EdgeInputPanel] = []
    private var appliedFrames: [CGRect] = []
    private var press: Press?
    private var path = Path()
    private var clip = CGRect.null
    private var framedPath = Path()
    private var framedAt: TimeInterval = 0

    var isCapturing: Bool { press != nil }
    func contains(_ point: CGPoint) -> Bool {
        panels.contains { $0.isVisible && $0.frame.insetBy(dx: -1, dy: -1).contains(point) }
    }
    var isActive: Bool { !appliedFrames.isEmpty || isCapturing }
    var windowNumbers: Set<Int> { Set(panels.filter(\.isVisible).map(\.windowNumber)) }

    /// While the jelly moves, every press is still tested against the exact
    /// current contour; only the pooled windows follow at a bounded rate.
    func show(path: Path, clipping bounds: CGRect, level: NSWindow.Level = .floating,
              moving: Bool = false, axis: ((CGFloat) -> CGFloat)? = nil) {
        guard !isCapturing else { return }
        self.path = path
        if framedPath == path && clip == bounds && !appliedFrames.isEmpty &&
            panels.prefix(appliedFrames.count).allSatisfy(\.isVisible) { return }
        let now = ProcessInfo.processInfo.systemUptime
        if moving, clip == bounds, !appliedFrames.isEmpty, now - framedAt < 0.04 { return }
        framedPath = path
        framedAt = now
        clip = bounds
        let frames = EdgeInputMask.columns(path: path, clipping: bounds, axis: axis)
        guard frames != appliedFrames || panels.prefix(frames.count).contains(where: { !$0.isVisible }) else { return }
        appliedFrames = frames
        while panels.count < frames.count { panels.append(makePanel(level: level)) }
        for (index, panel) in panels.enumerated() {
            guard frames.indices.contains(index) else {
                if panel.isVisible { panel.orderOut(nil) }
                continue
            }
            let frame = frames[index]
            if panel.frame != frame { panel.setFrame(frame, display: false) }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    func hide() {
        guard !isCapturing else { return }
        appliedFrames = []
        path = Path()
        framedPath = Path()
        clip = .null
        for panel in panels where panel.isVisible { panel.orderOut(nil) }
    }

    func finishAndHide() {
        if let press, press.dragged { onMove?(press.translation, true) }
        press = nil
        hide()
    }

    /// A drag retains the window which owned its original mouseDown, even
    /// when moveOrb detaches the lens or crosses to another monitor.
    func retainCaptureOnly() {
        guard let press, press.dragged else { return }
        for panel in panels where panel !== press.panel && panel.isVisible { panel.orderOut(nil) }
        appliedFrames = []
    }

    /// A missed mouseUp (for example after a display/Space switch) must not
    /// leave a stale strip intercepting clicks forever. Allow normal AppKit
    /// release delivery first, and end an actual drag without opening controls.
    func recoverLostRelease() {
        guard let press, NSEvent.pressedMouseButtons == 0,
              ProcessInfo.processInfo.systemUptime - press.lastEventAt > 0.20 else { return }
        if press.dragged { onMove?(press.translation, true) }
        self.press = nil
        onCaptureEnded?()
    }

    private func makePanel(level: NSWindow.Level) -> EdgeInputPanel {
        let panel = EdgeInputPanel(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                                   styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: level.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.hasShadow = false
        // Keep a backing surface without visibly painting over the glass.
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.001)
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        let view = EdgeInputView(frame: panel.contentView?.bounds ?? .zero)
        view.owner = self
        view.autoresizingMask = [.width, .height]
        view.setAccessibilityElement(false)
        view.registerForDraggedTypes([.fileURL])
        panel.contentView = view
        return panel
    }

    fileprivate func scroll(_ event: NSEvent) {
        guard isActive, !isCapturing, path.contains(screenPoint(event)) else { return }
        onScroll?(event)
    }

    fileprivate func begin(_ event: NSEvent, view: NSView) {
        guard let panel = view.window, press == nil else { return }
        let point = panel.convertPoint(toScreen: event.locationInWindow)
        guard path.contains(point) else { return }
        press = Press(panel: panel, start: point, path: path, previous: point,
                      lastEventAt: ProcessInfo.processInfo.systemUptime)
    }

    private func screenPoint(_ event: NSEvent) -> CGPoint {
        event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    fileprivate func drag(_ event: NSEvent) {
        guard var current = press else { return }
        let now = screenPoint(event)
        let area = NSScreen.screens.first { $0.frame.contains(now) }?.frame ?? current.panel.screen?.frame
        current.overshoot = OrbEdgePose.overshoot(current.overshoot, from: current.previous.x,
                                                  to: now.x, delta: event.deltaX, screen: area)
        current.previous = now
        current.translation = CGPoint(x: now.x - current.start.x + current.overshoot, y: now.y - current.start.y)
        current.lastEventAt = ProcessInfo.processInfo.systemUptime
        if current.dragged || hypot(current.translation.x, current.translation.y) > 4 {
            current.dragged = true
            press = current
            retainCaptureOnly()
            onMove?(current.translation, false)
        } else { press = current }
    }

    fileprivate func end(_ event: NSEvent) {
        guard let current = press else { return }
        let now = screenPoint(event)
        if current.dragged {
            onMove?(CGPoint(x: now.x - current.start.x + current.overshoot, y: now.y - current.start.y), true)
        } else if current.path.contains(now) {
            onActivate?()
        }
        press = nil
        onCaptureEnded?()
    }

    fileprivate func contextMenu(_ event: NSEvent, view: NSView) {
        guard path.contains(screenPoint(event)) else { return }
        onContextMenu?(event, view)
    }
}
