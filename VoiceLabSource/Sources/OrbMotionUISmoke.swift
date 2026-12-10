import AppKit
import SwiftUI

/// Isolated native mouse input against the production group and its drag host.
/// Never starts a session, captures audio or contacts a provider.
@MainActor enum OrbMotionUISmoke {
    private struct Report: Encodable {
        var status = "running"
        let pid = getpid()
        var checks: [String] = []
        var steps: [String] = []
        var error: String?
    }
    private static func pause(_ milliseconds: Int = 250) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }
    private static func post(_ type: CGEventType, at screen: CGPoint) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        CGEvent(mouseEventSource: nil, mouseType: type,
                mouseCursorPosition: CGPoint(x: screen.x, y: top - screen.y), mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    private static func drag(_ start: CGPoint, by delta: CGPoint, sample: () -> Void = {}) async {
        post(.mouseMoved, at: start); await pause()
        post(.leftMouseDown, at: start); await pause(70)
        for i in 1...10 {
            post(.leftMouseDragged, at: CGPoint(x: start.x + delta.x * CGFloat(i) / 10,
                                               y: start.y + delta.y * CGFloat(i) / 10))
            await pause(20); sample()
        }
        post(.leftMouseUp, at: CGPoint(x: start.x + delta.x, y: start.y + delta.y))
        await pause(350)
    }
    private static func click(_ point: CGPoint) async {
        post(.mouseMoved, at: point); await pause()
        post(.leftMouseDown, at: point); await pause(40)
        post(.leftMouseUp, at: point); await pause()
    }
    private static func capture(_ window: NSWindow, to file: URL) async {
        let number = window.windowNumber
        _ = try? await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(number), file.path]
            try process.run(); process.waitUntilExit()
        }.value
    }

    static func run(directory: URL) async -> Int32 {
        var report = Report()
        func write() throws {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: directory.appendingPathComponent("orb-motion-smoke.json"), options: .atomic)
        }
        func check(_ passed: Bool, _ label: String) throws {
            guard passed else { throw CallError(label) }
            report.checks.append(label)
        }
        var controls: HiddenOrbUISmoke.Controls?
        let originalPointer = NSEvent.mouseLocation
        defer {
            post(.leftMouseUp, at: NSEvent.mouseLocation)
            controls?.cleanup()
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            CGWarpMouseCursorPosition(CGPoint(x: originalPointer.x, y: top - originalPointer.y))
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write()
            guard NativeUISmoke.hasWindowServer, let screen = NSScreen.main else { throw CallError(NativeUISmoke.unavailable) }
            NSApp.setActivationPolicy(.accessory)
            let suite = "local.voicelab.motion-qa." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let bounds = screen.visibleFrame
            defaults.set(NSStringFromPoint(CGPoint(x: bounds.midX - 178, y: bounds.midY + 22)), forKey: "studio.panel.topRight")
            let vm = Interpreter(notebookReview: NotebookReview(archive: directory.appendingPathComponent("empty-review.json")), defaults: defaults)
            vm.subtitlesEnabled = true; vm.active = true
            let application = StudioApplication(vm: vm, defaults: defaults, presentationFixture: true)
            let fixture = application.hiddenOrbFixture()
            controls = fixture
            fixture.show(); fixture.settings(.home, nil); fixture.layout()
            await pause(800)
            guard let window = fixture.remote(), let placement = fixture.surface.placement, let host = window.contentView else {
                throw CallError("Production remote did not appear")
            }
            let visual = ActivityOrbVisual(state: vm.activityState, level: 0, reduced: false, contrast: false, time: 0)
            try check(visual.drops.isEmpty, "production fixture has no floating feature satellites")
            await capture(window, to: directory.appendingPathComponent("01-before.png"))
            let hub = placement.visibleHub(radial: fixture.surface.wheelOpen)
            let caption = placement.captionDock
            let grab = CGPoint(x: placement.capsule.midX + 30, y: placement.capsule.maxY - 16)
            report.steps.append("panel grab \(grab), hub \(hub), capsule \(placement.capsule)")
            if let dragHost = host as? OrbGroupDragHost<StudioRemote> {
                report.steps.append("free-space target accepts pan \(dragHost.acceptsGroupDrag(at: grab))")
                let point = window.convertPoint(fromScreen: grab)
                var hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
                var path: [String] = []
                while let view = hit, view !== host {
                    path.append(String(describing: type(of: view))); hit = view.superview
                }
                report.steps.append("free-space native hit path \(path)")
            }
            var peakTrail: CGFloat = 0
            await drag(grab, by: CGPoint(x: 48, y: 24)) {
                let offset = fixture.surface.jelly.pose.attachmentOffset
                peakTrail = max(peakTrail, hypot(offset.dx, offset.dy))
            }
            let after = fixture.surface.placement!
            let moved = after.visibleHub(radial: fixture.surface.wheelOpen)
            report.steps.append("after panel drag hub \(moved), drawer \(String(describing: fixture.surface.drawer))")
            try check(abs(moved.x - hub.x - 48) < 1 && abs(moved.y - hub.y - 24) < 1,
                      "native free-space panel drag moves the hub exactly 48×24")
            try check(fixture.surface.drawer == .settings && fixture.surface.wheelOpen && !fixture.surface.dragging,
                      "the settings panel and wheel stay open after release")
            try check(abs(after.captionDock.minX - caption.minX - 48) <= 19 && abs(after.captionDock.minY - caption.minY - 24) <= 19,
                      "attached captions travel with the group within the bounded spring")
            try check(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? peakTrail == 0 : peakTrail > 1,
                      "native panel drag drives inertia, respecting Reduce Motion")
            // Native drawing can be delayed by concurrent local builds. Wait
            // for the observable rest state instead of assuming a frame rate.
            for _ in 0..<50 {
                if !fixture.surface.jelly.moving && fixture.surface.jelly.pose.attachmentOffset == .zero { break }
                await pause(100)
            }
            try check(!fixture.surface.jelly.moving && fixture.surface.jelly.pose.attachmentOffset == .zero,
                      "panel and hub display link sleeps after release")
            let rested = fixture.surface.placement!
            try check(abs(rested.captionDock.minX - caption.minX - 48) < 1 && abs(rested.captionDock.minY - caption.minY - 24) < 1,
                      "caption spring returns exactly to the group dock")
            await capture(window, to: directory.appendingPathComponent("02-panel-drag.png"))
            if let dragHost = host as? OrbGroupDragHost<StudioRemote> {
                try check(!dragHost.canStartGroupDrag(CGPoint(x: after.captionDock.midX, y: after.captionDock.midY)),
                          "independent caption dragging keeps ownership of its own input")
            }
            await drag(moved, by: CGPoint(x: 24, y: -12))
            let orbMoved = fixture.surface.placement!.visibleHub(radial: fixture.surface.wheelOpen)
            try check(abs(orbMoved.x - moved.x - 24) < 1 && abs(orbMoved.y - moved.y + 12) < 1 && fixture.surface.drawer == .settings,
                      "dragging the original hub also preserves attached settings")
            let current = fixture.surface.placement!
            let closeButton = CGPoint(x: current.capsule.maxX - 19,
                                      y: current.capsule.maxY - fixture.surface.headerHeight / 2)
            if let dragHost = host as? OrbGroupDragHost<StudioRemote> {
                report.steps.append("close target \(closeButton), accepts pan \(dragHost.acceptsGroupDrag(at: closeButton))")
            }
            await drag(closeButton, by: CGPoint(x: 24, y: 12)); await pause(1500)
            let afterButton = fixture.surface.placement!
            let buttonMoved = afterButton.visibleHub(radial: fixture.surface.wheelOpen)
            report.steps.append("after close-button drag hub \(buttonMoved), drawer \(String(describing: fixture.surface.drawer))")
            try check(fixture.surface.drawer == .settings && abs(buttonMoved.x - orbMoved.x - 24) < 1 && abs(buttonMoved.y - orbMoved.y - 12) < 1,
                      "dragging the actual settings close button moves the group without closing settings")
            await click(CGPoint(x: afterButton.capsule.maxX - 19,
                                y: afterButton.capsule.maxY - fixture.surface.headerHeight / 2))
            try check(fixture.surface.drawer == nil && fixture.surface.placement!.visibleHub(radial: fixture.surface.wheelOpen) == buttonMoved,
                      "native settings button still clicks without moving the group")
            let beforeSector = fixture.surface.placement!
            guard let sector = beforeSector.symbols[.language] else { throw CallError("Language sector missing") }
            if let dragHost = host as? OrbGroupDragHost<StudioRemote> {
                report.steps.append("language target \(sector), accepts pan \(dragHost.acceptsGroupDrag(at: sector)), caption dock \(beforeSector.captionDock)")
            }
            await drag(sector, by: CGPoint(x: -24, y: -12)); await pause(1500)
            let sectorMoved = fixture.surface.placement!.visibleHub(radial: fixture.surface.wheelOpen)
            report.steps.append("after language drag hub \(sectorMoved), pinned \(String(describing: fixture.surface.pinned)), drawer \(String(describing: fixture.surface.drawer))")
            try check(abs(sectorMoved.x - buttonMoved.x + 24) < 1 && abs(sectorMoved.y - buttonMoved.y + 12) < 1 && fixture.surface.pinned != .language,
                      "dragging the wheel's language icon moves the group without opening its picker")
            guard let languageAfter = fixture.surface.placement?.symbols[.language] else { throw CallError("Moved language sector missing") }
            await click(languageAfter)
            try check(fixture.surface.pinned == .language && fixture.surface.placement!.visibleHub(radial: fixture.surface.wheelOpen) == sectorMoved,
                      "wheel language icon still opens its picker on a short click after dragging")
            await capture(window, to: directory.appendingPathComponent("03-after.png"))
            for section in [StudioSection.source, .models, .home] {
                fixture.settings(section, nil); fixture.layout(); await pause(500)
                guard let current = fixture.surface.placement,
                      let dragHost = host as? OrbGroupDragHost<StudioRemote> else { throw CallError("Panel drag host missing") }
                let face = current.capsule
                // Exercise free borders and body padding, not just the header
                // used by the original acceptance test.
                let candidates = [CGPoint(x: face.midX, y: face.minY + 4),
                                  CGPoint(x: face.minX + 4, y: face.midY),
                                  CGPoint(x: face.maxX - 4, y: face.midY)]
                guard let free = candidates.first(where: { dragHost.acceptsGroupDrag(at: $0) }) else {
                    throw CallError("No draggable free panel body for \(section)")
                }
                let origin = current.visibleHub(radial: fixture.surface.wheelOpen)
                await drag(free, by: CGPoint(x: -18, y: 10)); await pause(1500)
                let end = fixture.surface.placement!.visibleHub(radial: fixture.surface.wheelOpen)
                try check(abs(end.x - origin.x + 18) < 1 && abs(end.y - origin.y - 10) < 1,
                          "native \(section) panel border drag moves the group without closing the panel")
            }
            try await controlSafety(in: bounds, check: check)
            report.status = "passed"; try write(); return 0
        } catch {
            report.status = "failed"; report.error = error.localizedDescription
            if let window = controls?.remote() { await capture(window, to: directory.appendingPathComponent("failure.png")) }
            try? write(); print("Orb motion smoke failed: \(error.localizedDescription)"); return 1
        }
    }

    private static func controlSafety(in bounds: CGRect, check: (Bool, String) throws -> Void) async throws {
        let state = OrbDragControlState()
        let window = PassivePanel(contentRect: CGRect(x: bounds.midX - 180, y: bounds.midY - 170, width: 360, height: 340),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.acceptsTextEntry = true; window.level = .screenSaver
        let host = OrbGroupDragHost(rootView: OrbDragControlView(state: state))
        host.canStartGroupDrag = { _ in true }
        var origin: CGPoint?
        host.moveGroup = { delta, finished in
            if origin == nil { origin = window.frame.origin }
            window.setFrameOrigin(CGPoint(x: origin!.x + delta.x, y: origin!.y + delta.y))
            if finished { origin = nil }
            state.moves += 1
            if finished { state.lastDrop = delta }
        }
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        await pause()
        func find(_ key: String) throws -> CGRect {
            guard let marker = state.markers[key], let window = marker.window else { throw CallError("Native control absent: \(key)") }
            return window.convertToScreen(marker.convert(marker.bounds, to: nil))
        }
        let button = try find("button")
        await click(CGPoint(x: button.midX, y: button.midY))
        try check(state.clicks == 1 && state.moves == 0, "group pan preserves SwiftUI button clicks")
        await drag(CGPoint(x: button.midX, y: button.midY), by: CGPoint(x: 42, y: 16))
        try check(state.clicks == 1 && state.lastDrop == CGPoint(x: 42, y: 16),
                  "SwiftUI button drag moves the group instead of firing its action")
        let toggle = try find("toggle")
        await drag(CGPoint(x: toggle.midX, y: toggle.midY), by: CGPoint(x: 35, y: 12))
        try check(!state.enabled && state.lastDrop == CGPoint(x: 35, y: 12),
                  "checkbox drag moves the group without toggling its value")
        let toggleAfter = try find("toggle")
        await click(CGPoint(x: toggleAfter.midX, y: toggleAfter.midY))
        try check(state.enabled, "checkbox still toggles on a short click after dragging")
        let nativeSwitch = try find("switch")
        await drag(CGPoint(x: nativeSwitch.maxX - 18, y: nativeSwitch.midY), by: CGPoint(x: -25, y: -12))
        try check(!state.switchEnabled && state.lastDrop == CGPoint(x: -25, y: -12),
                  "native switch knob drags the group without toggling its value")
        let switchAfter = try find("switch")
        await click(CGPoint(x: switchAfter.maxX - 18, y: switchAfter.midY))
        try check(state.switchEnabled, "native switch still toggles on a short click after dragging")
        let row = try find("row")
        await drag(CGPoint(x: row.midX, y: row.midY), by: CGPoint(x: -30, y: 14))
        try check(state.clicks == 1 && state.lastDrop == CGPoint(x: -30, y: 14),
                  "button inside a scroll view drags the group without selecting the row")
        let rowAfter = try find("row")
        await click(CGPoint(x: rowAfter.midX, y: rowAfter.midY))
        try check(state.clicks == 2, "scroll-view row still responds to a short click")
        let protectedMoves = state.moves
        let slider = try find("slider"), previous = state.volume
        await drag(CGPoint(x: slider.minX + slider.width * previous, y: slider.midY), by: CGPoint(x: 55, y: 0))
        try check(state.volume > previous + 0.05 && state.moves == protectedMoves, "group pan preserves slider dragging")
        let field = try find("field")
        await drag(CGPoint(x: field.minX + 35, y: field.midY), by: CGPoint(x: 45, y: 0))
        try check(window.firstResponder is NSTextView && state.moves == protectedMoves, "group pan preserves text-field focus and selection")
        let scroll = try find("scroll")
        await drag(CGPoint(x: scroll.midX, y: scroll.minY + 14), by: CGPoint(x: 0, y: 35))
        try check(state.moves == protectedMoves, "scroll-view text drags do not move the group")
    }
}

@MainActor private final class OrbDragControlState: ObservableObject {
    @Published var volume = 0.3
    @Published var text = "Synthetic drag selection"
    @Published var enabled = false
    @Published var switchEnabled = false
    var clicks = 0, moves = 0
    var lastDrop: CGPoint?
    var markers: [String: NSView] = [:]
}
private struct OrbDragControlView: View {
    @ObservedObject var state: OrbDragControlState
    var body: some View {
        VStack(spacing: 14) {
            Button("Synthetic button") { state.clicks += 1 }
                .buttonStyle(OrbLensPress(direction: CGVector(dx: 1, dy: 0)))
                .background(OrbDragControlMarker(key: "button", state: state))
            Toggle("Synthetic checkbox", isOn: $state.enabled).toggleStyle(.checkbox)
                .background(OrbDragControlMarker(key: "toggle", state: state))
            Toggle("Synthetic switch", isOn: $state.switchEnabled).toggleStyle(.switch)
                .background(OrbDragControlMarker(key: "switch", state: state))
            Slider(value: $state.volume).accessibilityLabel("Synthetic volume")
                .background(OrbDragControlMarker(key: "slider", state: state))
            TextField("Synthetic text", text: $state.text).textFieldStyle(.roundedBorder)
                .background(OrbDragControlMarker(key: "field", state: state))
            ScrollView {
                VStack {
                    Button("Synthetic list row") { state.clicks += 1 }
                        .background(OrbDragControlMarker(key: "row", state: state))
                    Text(Array(repeating: "Synthetic scrollable text", count: 20).joined(separator: "\n")).textSelection(.enabled)
                }
            }.frame(height: 100)
                .background(OrbDragControlMarker(key: "scroll", state: state))
        }.padding(18).frame(width: 360, height: 340).background(.regularMaterial)
    }
}

/// Window-space measurement only; never intercepts the mouse or adds AX controls.
private struct OrbDragControlMarker: NSViewRepresentable {
    let key: String
    let state: OrbDragControlState
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker {
        let view = Marker(); state.markers[key] = view; return view
    }
    func updateNSView(_ view: Marker, context: Context) {}
}
