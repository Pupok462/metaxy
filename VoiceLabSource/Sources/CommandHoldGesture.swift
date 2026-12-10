import AppKit
import ApplicationServices

struct CommandHoldGesture {
    enum Effect: Equatable { case tap, begin, end }
    private enum Phase { case idle, pending(TimeInterval), held, blocked }
    private var phase = Phase.idle
    static let delay: TimeInterval = 0.24

    mutating func update(command: Bool, otherModifier: Bool = false, keyDown: Bool = false, now: TimeInterval) -> Effect? {
        guard command else {
            let effect: Effect?
            switch phase {
            case .held: effect = .end
            case .pending(let began) where !otherModifier && !keyDown && now - began < Self.delay: effect = .tap
            default: effect = nil
            }
            phase = .idle
            return effect
        }
        if otherModifier || keyDown { return cancel() }
        switch phase {
        case .idle: phase = .pending(now)
        case .pending(let began) where now - began >= Self.delay:
            phase = .held
            return .begin
        default: break
        }
        return nil
    }

    var isHeld: Bool { if case .held = phase { return true }; return false }
    mutating func cancel() -> Effect? {
        let effect: Effect? = isHeld ? .end : nil
        phase = .blocked
        return effect
    }
}

/// Passive observation: never swallows shortcuts and never asks for an OS
/// permission. Global keyboard monitoring requires Accessibility permission;
/// without it only the app's own key events can begin a hold.
@MainActor final class CommandHoldMonitor {
    private var gesture = CommandHoldGesture()
    private var local: Any?
    private var global: Any?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var begin: (() -> Void)?
    private var end: (() -> Void)?
    private var tap: (() -> Void)?
    private var enabled: () -> Bool = { true }
    private var modifiers: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }

    func install(enabled: @escaping () -> Bool = { true }, observeGlobal: Bool = true,
                 modifiers: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }, tap: @escaping () -> Void, begin: @escaping () -> Void, end: @escaping () -> Void) {
        stop()
        self.enabled = enabled
        self.modifiers = modifiers
        self.begin = begin
        self.end = end
        self.tap = tap
        local = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
        if observeGlobal { global = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
        }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.025, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.didActivateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            })
        }
    }

    private func observe(_ event: NSEvent) {
        // A global flags event alone is insufficient: without Accessibility
        // we may miss the chord's keyDown and mistake its release for a tap.
        guard enabled(), NSApp.isActive || AXIsProcessTrusted() else { cancel(); return }
        apply(gesture.update(command: event.modifierFlags.contains(.command),
                             otherModifier: !event.modifierFlags.intersection([.shift, .control, .option, .function]).isEmpty,
                             keyDown: event.type == .keyDown, now: ProcessInfo.processInfo.systemUptime))
    }

    private func sample() {
        guard enabled(), NSApp.isActive || AXIsProcessTrusted() else { cancel(); return }
        let flags = modifiers()
        apply(gesture.update(command: flags.contains(.command),
                             otherModifier: !flags.intersection([.shift, .control, .option, .function]).isEmpty,
                             now: ProcessInfo.processInfo.systemUptime))
    }

    private func apply(_ effect: CommandHoldGesture.Effect?) {
        switch effect { case .tap: tap?(); case .begin: begin?(); case .end: end?(); case nil: break }
    }
    private func cancel() { apply(gesture.cancel()) }

    /// Registered Carbon shortcuts can consume keyDown before passive event
    /// monitors see it. Their Command release must never become a second tap.
    func interruptKeyboardInput() { cancel() }

    func stop() {
        cancel()
        end?()
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        local = nil; global = nil
        timer?.invalidate(); timer = nil
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        begin = nil; end = nil; tap = nil
        gesture = CommandHoldGesture()
    }
}
