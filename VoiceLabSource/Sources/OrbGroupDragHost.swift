import AppKit
import SwiftUI

/// Resolves a click versus a group drag before delivering button input.
/// A moving button stays under the pointer, so SwiftUI press recognition alone
/// can fire its action after a pan. Only genuine clicks are replayed unchanged.
@MainActor final class OrbGroupDragHost<Content: View>: NSHostingView<Content> {
    var canStartGroupDrag: (CGPoint) -> Bool = { _ in false }
    var moveGroup: ((CGPoint, Bool) -> Void)?
    /// Voice messages and videos dropped on Orbiz; returns false when nothing fits.
    var dropFiles: (([URL]) -> Bool)? { didSet { registerForDraggedTypes(dropFiles == nil ? [] : [.fileURL]) } }
    /// A Finder drag over the orb: screen location (nil once it leaves, ends or drops) and whether the file fits.
    var dropHover: ((_ location: CGPoint?, _ accepted: Bool) -> Void)?
    var acceptsDropAt: ((CGPoint) -> Bool)?
    var fileDragActive: () -> Bool = { false }

    // SwiftUI's decorative glass has hit testing disabled. During a file drag
    // the registered AppKit destination owns the bead, including its neck.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if fileDragActive(), let window {
            let location = superview?.convert(point, to: nil) ?? point
            if acceptsDropAt?(window.convertPoint(toScreen: location)) == true { return self }
        }
        return super.hitTest(point)
    }

    private var grab: CGPoint?
    private var down: NSEvent?
    private var monitor: Any?
    private var replay: [NSEvent] = []
    private var panning = false

    required init(rootView: Content) {
        super.init(rootView: rootView)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            return self.route(event)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    static func protects(role: String) -> Bool {
        ["AXSlider", "AXTextField", "AXTextArea", "AXComboBox", "AXScrollBar"].contains(role)
    }

    func acceptsGroupDrag(at screen: CGPoint) -> Bool {
        guard canStartGroupDrag(screen), let window else { return false }
        let windowPoint = window.convertPoint(fromScreen: screen)
        // NSView.hitTest expects its superview coordinates, even when this
        // SwiftUI host is flipped. Converting into self mirrored the controls.
        let local = superview?.convert(windowPoint, from: nil) ?? windowPoint
        var view = hitTest(local)
        while let current = view, current !== self {
            if current is NSTextView { return false }
            if current is NSControl && !(current is NSButton || current is NSSegmentedControl || current is NSSwitch) { return false }
            view = current.superview
        }
        var element = accessibilityHitTest(screen) as? NSAccessibilityProtocol
        // SwiftUI buttons/sliders are often virtual AX elements, not NSControls.
        for _ in 0..<32 {
            guard let current = element else { break }
            let role = current.accessibilityRole()?.rawValue ?? ""
            if Self.protects(role: role) { return false }
            if let currentView = current as? NSView, currentView === self { break }
            element = current.accessibilityParent() as? NSAccessibilityProtocol
        }
        return true
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

    private func screenPoint(_ info: NSDraggingInfo) -> CGPoint {
        // Edge strips forward events in the strip window's coordinates.
        info.draggingDestinationWindow?.convertPoint(toScreen: info.draggingLocation) ?? NSEvent.mouseLocation
    }

    private func droppedFiles(_ board: NSPasteboard) -> [URL] {
        (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter(FileDropController.accepts)
    }

    private func reportDrop(_ info: NSDraggingInfo) -> NSDragOperation {
        let board = info.draggingPasteboard
        guard dropFiles != nil, board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            dropHover?(nil, false)
            return []
        }
        let screen = screenPoint(info)
        let accepted = !droppedFiles(board).isEmpty
        dropHover?(screen, accepted)
        return accepted && acceptsDropAt?(screen) == true ? .copy : []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { reportDrop(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { reportDrop(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropHover?(nil, false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropHover?(nil, false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        receiveFiles(sender.draggingPasteboard, at: screenPoint(sender))
    }

    func receiveFiles(_ board: NSPasteboard, at screen: CGPoint) -> Bool {
        defer { dropHover?(nil, false) }
        guard acceptsDropAt?(screen) == true else { return false }
        let files = droppedFiles(board)
        return !files.isEmpty && dropFiles?(files) == true
    }

    private func route(_ event: NSEvent) -> NSEvent? {
        // Preserve the original click count, modifiers and event ordering.
        // Replayed events bypass this arbiter exactly once.
        if let index = replay.firstIndex(where: { $0.type == event.type && $0.timestamp == event.timestamp && $0.eventNumber == event.eventNumber }) {
            replay.remove(at: index); return event
        }
        if event.type == .leftMouseDown {
            guard event.window === window else { return event }
            grab = nil; down = nil; panning = false
            let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            guard acceptsGroupDrag(at: point) else { return event }
            grab = point; down = event
            return nil
        }
        guard let grab, let down else { return event }
        let now = NSEvent.mouseLocation
        let delta = CGPoint(x: now.x - grab.x, y: now.y - grab.y)
        if event.type == .leftMouseDragged {
            if !panning && hypot(delta.x, delta.y) < 4 { return nil }
            panning = true; moveGroup?(delta, false)
            return nil
        }
        self.grab = nil; self.down = nil
        if panning {
            panning = false; moveGroup?(delta, true)
        } else {
            replay = [down, event]
            // Queue both events: native NSButtons may synchronously track the
            // mouse down until they dequeue its matching mouse up.
            NSApp.postEvent(event, atStart: true)
            NSApp.postEvent(down, atStart: true)
        }
        return nil
    }
}
