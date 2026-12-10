import AppKit
import ApplicationServices
import Combine

/// Offline synthetic inputs, real production presentation handlers and native
/// windows. This entry does not initialize devices, start a call, or use a key.
@MainActor enum HiddenOrbUISmoke {
    @MainActor struct Controls {
        let surface: OrbSurface
        let navigation: StudioInterfaceState
        let pages: PreferencesNavigation
        let panels: HiddenOrbPresentation
        let show: () -> Void
        let setHidden: (Bool) -> Void
        let detector: (String) -> Void
        let postReview: (UUID) -> Void
        let settings: (StudioSection, UUID?) -> Void
        let keyboard: () -> Void
        let transport: () -> Void
        let resize: () -> Void
        let layout: () -> Void
        let move: (CGPoint, Bool) -> Void
        let remote: () -> NSWindow?
        let edgeActive: () -> Bool
        let event: (ActivityEvent) -> Void
        let menu: () -> NSMenu
        let cleanup: () -> Void
    }
    private struct AXRow: Codable {
        let role: String, label: String, value: String
        var text: String { [role, label, value].joined(separator: " | ") }
    }
    private struct AXSnapshot: Codable {
        let trusted: Bool
        let rows: [AXRow]
        let pressStatus: Int32?
    }
    private struct Shot: Encodable {
        let name: String, file: String
        let windowNumber: Int
        let frame: [Double]
        let accessibility: [String]
        let hitZones: [[Double]]
    }
    private struct Report: Encodable {
        var status = "running"
        let mode = "Synthetic state; production show/layout/observers; native WindowServer/AX; no provider or microphone capture. Existing interface drop sounds may play."
        let pid = getpid()
        var checks: [String] = []
        var shots: [Shot] = []
        var steps: [String] = []
        var inputProbes: [InputProbe] = []
        var inputFailures: [String] = []
        var clickDiagnostics: [String] = []
        var historyGeometry: HistoryGeometry?
        var controlGeometry: [ControlGeometry] = []
        var repairReadiness: RepairReadiness?
        var hiddenVisibilityViolations = 0
        var error: String?
    }
    private struct RepairReadiness: Encodable {
        let startedAtUptime, elapsedSeconds: Double
        let secondsSinceAXCompleted: Double?
        let polls: Int
        let faceReady, detailsReady: Bool
    }
    private struct HistoryGeometry: Encodable {
        let sampledAtUptime: Double
        let secondsSinceMouseUpPosted: Double
        let windowNumber: Int
        let panelVisible: Bool
        let panelIgnoresMouseEvents: Bool
        let contentIsFlipped: Bool?
        let historyOpen: Bool
        let orbHidden: Bool
        let captionsEnabled: Bool
        let extendsUp: Bool
        let panelFrame, captionDock, captionScreen, headerScreen, historyScreen: [Double]
        let contentBounds, floatingHeader, draggedHeader: [Double]?
        let expectedHistoryLocal, expectedPaintedHistory: [Double]
        let expectedCorner: Double
        let actualPaintedRegions: [[Double]]
    }
    private struct ControlGeometry: Encodable {
        let name: String
        let sampledAtUptime: Double
        let lastAXAction: String?
        let lastAXStartedAt, lastAXCompletedAt, lastPlacementPublishedAt: Double?
        let page, drawer, submenu, deviceRoute: String
        let flags: [String: Bool]
        let frames: [String: [Double]]
        let paintedRegions: [[Double]]
        let expectedFaces: [[Double]]
        let windowNumber: Int?
    }
    private struct InputProbe: Encodable {
        let name: String
        let point: [Double]
        let painted: Bool
        let acceptedByMask: Bool
        let hostMouseDowns: Int
        let underlayMouseDowns: Int
        let regions: [[Double]]
        let diagnostics: [String]
    }
    private static func rect(_ value: CGRect) -> [Double] { [value.minX, value.minY, value.width, value.height].map(Double.init) }
    private static func settle() async { try? await Task.sleep(for: .milliseconds(260)) }
    private static func child(_ args: [String]) async throws -> Data {
        let executable = Bundle.main.executableURL!
        return try await Task.detached {
            let process = Process(), output = Pipe()
            process.executableURL = executable; process.arguments = args; process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CallError("Synthetic child failed: " + String(decoding: data, as: UTF8.self)) }
            return data
        }.value
    }
    private static func ax(_ press: String? = nil) async throws -> AXSnapshot {
        let result = try await child(["--v2-orb-ax", String(getpid())] + (press.map { [$0] } ?? []))
        return try JSONDecoder().decode(AXSnapshot.self, from: result)
    }

    /// A separate process exercises real caption input without opening a call.
    static func captionDocking(directory: URL) async -> Int32 {
        var checks: [String] = []
        func write(_ status: String, error: String? = nil) throws {
            var report: [String: Any] = ["status": status, "checks": checks,
                "mode": "Synthetic session; production native caption drag and snap; no devices or providers."]
            if let error { report["error"] = error }
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: directory.appendingPathComponent("caption-docking-smoke.json"), options: .atomic)
        }
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw CallError(label) }
            checks.append(label)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write("running")
            guard NativeUISmoke.hasWindowServer, let screen = NSScreen.main else { throw CallError(NativeUISmoke.unavailable) }
            NSApp.setActivationPolicy(.accessory)
            let suite = "local.voicelab.hidden-qa." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(false, forKey: OrbSurface.hiddenPreferenceKey)
            defaults.set(NSStringFromPoint(CGPoint(x: screen.visibleFrame.midX + 22, y: screen.visibleFrame.midY + 22)),
                         forKey: "studio.panel.topRight")
            let vm = Interpreter(notebookReview: NotebookReview(archive: directory.appendingPathComponent("empty-review.json")), defaults: defaults)
            let application = StudioApplication(vm: vm, defaults: defaults, presentationFixture: true)
            let controls = application.hiddenOrbFixture()
            defer { controls.cleanup() }
            controls.surface.setCaptions(true)
            controls.show(); await settle()
            func waitForCaptionInput() async throws {
                // A layout change (including wheel collapse/reopen) also moves
                // the retained ink. Never start a native grab before its gate.
                for _ in 0..<80 where !controls.surface.captionMotion.pose.settled {
                    try? await Task.sleep(for:.milliseconds(25))
                }
                try check(controls.surface.captionMotion.pose.settled,"caption input becomes ready")
            }
            try await waitForCaptionInput()
            guard let panel = controls.remote(), let placement = controls.surface.placement,
                  let host = panel.contentView as? OrbGroupDragHost<StudioRemote> else { throw CallError("Caption fixture missing") }
            let hub = placement.hub, dock = placement.captionDock
            try check(!dock.isNull, "caption dock exists")
            func header() -> CGRect {
                let current = controls.surface.placement ?? placement
                return controls.surface.captionDocking.header(dock: current.captionDock, in: current.captionScreen)
            }
            func capture(_ name: String) throws {
                panel.contentView?.displayIfNeeded()
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-x", "-o", "-l", String(panel.windowNumber), directory.appendingPathComponent(name + ".png").path]
                try process.run(); process.waitUntilExit()
                try check(process.terminationStatus == 0, "native capture: " + name)
            }
            let pointer = NSEvent.mouseLocation, top = NSScreen.screens.first?.frame.maxY ?? 0
            var lastPoint = pointer
            func post(_ type: CGEventType, _ point: CGPoint) {
                lastPoint = point
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: point.x, y: top - point.y),
                        mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            defer {
                if NSEvent.pressedMouseButtons & 1 != 0 { post(.leftMouseUp, lastPoint) }
                CGWarpMouseCursorPosition(CGPoint(x: pointer.x, y: top - pointer.y))
            }
            func pull(_ delta: CGPoint) async throws {
                try await waitForCaptionInput()
                let before = header()
                let tile = CaptionStackLayout.currentTile(in: header(), history: false, extendsUp: false)
                let start = CGPoint(x: tile.midX, y: tile.midY)
                try check(!host.canStartGroupDrag(start), "captions bypass whole-group drag")
                post(.mouseMoved, start); await settle()
                post(.leftMouseDown, start)
                try? await Task.sleep(for: .milliseconds(40))
                for step in 1...8 {
                    let t = CGFloat(step) / 8
                    post(.leftMouseDragged, CGPoint(x: start.x + delta.x * t, y: start.y + delta.y * t))
                    try? await Task.sleep(for: .milliseconds(30))
                }
                let expected = CaptionDocking.fit(before.offsetBy(dx:delta.x,dy:delta.y),in:placement.captionScreen)
                try check(hypot(header().minX-expected.minX,header().minY-expected.minY)<1,"native drag reaches the pointer destination")
                try check(controls.surface.placement?.hub == hub, "caption drag leaves orb fixed")
                try check(controls.surface.captionMotion.pose.content == header() &&
                          controls.surface.captionMotion.pose.settled, "caption ink tracks the pointer with an active hit region")
            }
            try capture("attached")
            let initialHeader = header()
            let initialTile = CaptionStackLayout.currentTile(in: initialHeader, history: false, extendsUp: false)
            let clickPoint = CGPoint(x: initialTile.midX, y: initialTile.midY)
            post(.mouseMoved, clickPoint); await settle()
            post(.leftMouseDown, clickPoint); post(.leftMouseUp, clickPoint); await settle()
            try check(!controls.surface.history && header() == initialHeader && controls.surface.placement?.hub == hub,
                      "clicking a caption opens no empty history and leaves its position unchanged")
            try await pull(CGPoint(x: 0, y: 24))
            try check(controls.surface.captionDocking.strength(dock: dock) > 0 &&
                      controls.surface.captionDocking.strength(dock: dock) < 1, "short pull thins the neck")
            try capture("short-pull")
            post(.leftMouseUp, lastPoint)
            try? await Task.sleep(for: .milliseconds(70))
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                try check(controls.surface.captionDocking.draggedHeader != nil && abs(header().minY - dock.minY) < 24,
                          "release animates back toward the dock")
            }
            await settle()
            try check(controls.surface.captionDocking.floating == nil && header() == dock, "short release finishes attached")
            try await pull(CGPoint(x: 0, y: -120))
            try check(controls.surface.captionDocking.strength(dock: dock) == 0, "long pull breaks the caption neck")
            post(.leftMouseUp, lastPoint); await settle()
            try check(controls.surface.captionDocking.floating != nil && abs(header().minY - dock.minY + 120) < 1,
                      "detached captions stay at the drop point")
            try capture("detached")
            try await pull(CGPoint(x: 0, y: 100))
            try check(controls.surface.captionDocking.strength(dock: dock) > 0, "nearby captions regain a short neck")
            post(.leftMouseUp, lastPoint); await settle()
            try check(controls.surface.captionDocking.floating == nil &&
                      CaptionDocking.Contact(hub: hub, radius: StickyOrbGeometry.orbRadius, visibleCount: 1).gap(to: header()) <= 8 &&
                      controls.surface.placement?.hub == hub,
                      "nearby release keeps its contact without moving the orb")
            try check(defaults.string(forKey: "studio.captions.floatingHeader") == nil, "reattachment clears persisted floating position")
            try capture("reattached")
            let opposite = CaptionDocking.fit(CGRect(
                x: dock.midX > hub.x ? hub.x - StickyOrbGeometry.orbRadius - 14 - dock.width
                    : hub.x + StickyOrbGeometry.orbRadius + 14,
                y: hub.y - CaptionStackLayout.latestCenterFromBottom,
                width: dock.width, height: dock.height), in: placement.captionScreen)
            try await pull(CGPoint(x: opposite.minX - header().minX, y: opposite.minY - header().minY))
            let contact = CaptionDocking.Contact(hub: hub, radius: StickyOrbGeometry.orbRadius, visibleCount: 1)
            try check(controls.surface.captionDocking.strength(dock: dock) == 0 &&
                      controls.surface.captionDocking.strength(dock: dock, contact: contact) > 0,
                      "opposite-side tile edge regains a neck away from the original dock")
            try capture("opposite-side-capture")
            post(.leftMouseUp, lastPoint); await settle()
            try check(controls.surface.captionDocking.floating == nil && controls.surface.captionDocking.attachment != nil &&
                      hypot(header().minX - opposite.minX, header().minY - opposite.minY) < 14 && contact.gap(to: header()) <= 8,
                      "native edge release stays on the dropped side instead of returning to the original dock")
            try check(defaults.data(forKey: "studio.captions.orbAttachment") != nil,
                      "arbitrary orb contact is persisted for relaunch")
            // The owner's video returns an empty caption to a bare, expanded
            // wheel. A successful state transition is insufficient if the
            // destination itself parks the visible row far away from the ring.
            controls.surface.expanded = false
            controls.surface.drawer = nil
            controls.surface.expanded = true
            controls.layout(); await settle(); await settle()
            guard let wheel = controls.surface.placement else { throw CallError("Bare wheel placement missing") }
            let wheelHub = wheel.visibleHub(radial: true)
            let wheelContact = CaptionDocking.Contact(hub: wheelHub, radius: wheel.radius, visibleCount: 0)
            try capture("bare-wheel-dock")
            try check(wheelContact.gap(to: wheel.captionDock) <= CaptionDocking.captureDistance,
                      "bare wheel docks the visible empty caption beside its rim, not behind an invisible preview")
            for overlapsHub in [true, false] {
                try await waitForCaptionInput()
                let before = header()
                let tile = CaptionStackLayout.currentTile(in: before, history: false, extendsUp: false)
                // Grab away from the centre so a tile-edge capture cannot
                // accidentally pass solely because the cursor crosses the hub.
                let start = CGPoint(x: tile.midX - tile.width / 4, y: tile.midY + 8)
                let target = CaptionDocking.fit(CGRect(
                    x: overlapsHub ? wheelHub.x - before.width / 2
                        : (before.midX > wheelHub.x ? wheelHub.x - wheel.radius - 14 - before.width
                            : wheelHub.x + wheel.radius + 14),
                    y: wheelHub.y - CaptionStackLayout.latestCenterFromBottom,
                    width: before.width, height: before.height), in: wheel.captionScreen)
                let delta = CGPoint(x: target.minX - before.minX, y: target.minY - before.minY)
                post(.mouseMoved, start); await settle(); post(.leftMouseDown, start)
                try? await Task.sleep(for: .milliseconds(40))
                for step in 1...8 {
                    let t = CGFloat(step) / 8
                    post(.leftMouseDragged, CGPoint(x: start.x + delta.x * t, y: start.y + delta.y * t))
                    try? await Task.sleep(for: .milliseconds(30))
                }
                let moved = header()
                try check(controls.surface.captionDocking.draggedHeader != nil &&
                          abs(moved.minX - target.minX) < 1 && abs(moved.minY - target.minY) < 1 &&
                          wheelContact.gap(to: moved) <= CaptionDocking.captureDistance,
                          "off-centre native grab reaches the bare wheel: overlaps hub \(overlapsHub)")
                if !overlapsHub {
                    try check(hypot(lastPoint.x - wheelHub.x, lastPoint.y - wheelHub.y) > wheel.radius + 6,
                              "bare-wheel edge capture keeps the pointer outside the wheel")
                }
                post(.leftMouseUp, lastPoint); await settle()
                let joined = header()
                try check(controls.surface.captionDocking.floating == nil && joined == controls.surface.placement?.captionDock &&
                          wheelContact.gap(to: joined) <= CaptionDocking.captureDistance &&
                          controls.surface.placement?.ringFrame == wheel.ringFrame,
                          "bare-wheel release settles visibly joined without moving the wheel: overlaps hub \(overlapsHub)")
                try capture(overlapsHub ? "bare-wheel-overlap-reattached" : "bare-wheel-edge-reattached")
            }
            for step in 0..<8 {
                let angle = CGFloat(step) * .pi / 4
                let normal = CGPoint(x: cos(angle), y: sin(angle))
                let before = header()
                let empty = CGRect(origin: .zero, size: before.size)
                let core = CaptionStackLayout.currentTile(in: empty, history: false, extendsUp: false)
                    .insetBy(dx: CaptionStackLayout.cornerRadius, dy: CaptionStackLayout.cornerRadius)
                let anchor = CGPoint(x: abs(normal.x) < 0.001 ? 0.5 : (normal.x > 0 ? 0 : 1),
                                     y: abs(normal.y) < 0.001 ? 0.5 : (normal.y > 0 ? 0 : 1))
                let reach = wheel.radius + 14 + CaptionStackLayout.cornerRadius
                let target = CaptionDocking.fit(empty.offsetBy(
                    dx: wheelHub.x + normal.x * reach - core.minX - anchor.x * core.width,
                    dy: wheelHub.y + normal.y * reach - core.minY - anchor.y * core.height), in: wheel.captionScreen)
                try await pull(CGPoint(x: target.minX - before.minX, y: target.minY - before.minY))
                try check(wheelContact.gap(to: header()) <= CaptionDocking.captureDistance,
                          "native drag reaches rim contact at \(step * 45) degrees")
                post(.leftMouseUp, lastPoint); await settle()
                let joined = header()
                try check(controls.surface.captionDocking.floating == nil &&
                          hypot(joined.minX - target.minX, joined.minY - target.minY) < 14 &&
                          abs(wheelContact.gap(to: joined) - 7) < 0.1,
                          "native release retains the selected orb contact at \(step * 45) degrees")
                try capture("rim-\(step * 45)-degrees")
                let selected = controls.surface.captionDocking.attachment
                controls.surface.expanded = false; controls.layout(); await settle()
                let compact = header()
                try check(controls.surface.captionDocking.attachment == selected &&
                          abs(contact.gap(to: compact) - 7) < 0.1,
                          "collapsing the wheel preserves contact at \(step * 45) degrees")
                controls.surface.expanded = true; controls.layout(); await settle()
                try check(hypot(header().minX - joined.minX, header().minY - joined.minY) < 0.1,
                          "reopening the wheel restores the same contact at \(step * 45) degrees")
            }
            // The visual neck and drop handler must agree with a drawer open,
            // too. Previously only this handler disabled edge capture there.
            controls.settings(.home, nil); controls.layout(); await settle(); await settle()
            guard let open = controls.surface.placement else { throw CallError("Settings placement missing") }
            let openHub = open.visibleHub(radial: controls.surface.wheelOpen)
            let openDock = open.captionDock
            let radius = controls.surface.wheelOpen ? open.radius : StickyOrbGeometry.orbRadius
            let target = CaptionDocking.fit(CGRect(
                x: openDock.midX > openHub.x ? openHub.x - radius - 14 - openDock.width
                    : openHub.x + radius + 14,
                y: openHub.y - CaptionStackLayout.latestCenterFromBottom,
                width: openDock.width, height: openDock.height), in: open.captionScreen)
            let openHeader = controls.surface.captionDocking.header(dock: openDock, in: open.captionScreen)
            let tile = CaptionStackLayout.currentTile(in: openHeader, history: false, extendsUp: false)
            let start = CGPoint(x: tile.midX, y: tile.midY)
            let delta = CGPoint(x: target.minX - openHeader.minX, y: target.minY - openHeader.minY)
            post(.mouseMoved, start); await settle(); post(.leftMouseDown, start)
            try? await Task.sleep(for: .milliseconds(40))
            for step in 1...8 {
                let t = CGFloat(step) / 8
                post(.leftMouseDragged, CGPoint(x: start.x + delta.x * t, y: start.y + delta.y * t))
                try? await Task.sleep(for: .milliseconds(30))
            }
            let openContact = CaptionDocking.Contact(hub: openHub, radius: radius, visibleCount: 1)
            try check(controls.surface.captionDocking.draggedHeader != nil &&
                      controls.surface.captionDocking.strength(dock: openDock) == 0 &&
                      abs(controls.surface.captionDocking.header(dock: openDock, in: open.captionScreen).minX - target.minX) < 1 &&
                      abs(controls.surface.captionDocking.header(dock: openDock, in: open.captionScreen).minY - target.minY) < 1,
                      "native settings-open drag really moves captions to the opposite tile edge")
            try check(controls.surface.drawer == .settings &&
                      controls.surface.captionDocking.strength(dock: openDock, contact: openContact) > 0,
                      "nearby caption edge regains its glue neck with settings open")
            try capture("settings-edge-capture")
            post(.leftMouseUp, lastPoint); await settle()
            try check(controls.surface.captionDocking.floating == nil &&
                      hypot(header().minX - target.minX, header().minY - target.minY) < 14 && openContact.gap(to: header()) <= 8 &&
                      controls.surface.placement?.visibleHub(radial: controls.surface.wheelOpen) == openHub && controls.surface.drawer == .settings,
                      "short-range edge release attaches with settings open without moving the orb or closing settings")
            try capture("settings-reattached")
            try write("passed")
            print("PASS: caption docking native smoke (\(checks.count) checks)")
            return 0
        } catch {
            try? write("failed", error: error.localizedDescription)
            print("FAIL: caption docking native smoke: " + error.localizedDescription)
            return 1
        }
    }

    static func restart(suite: String, expected: Bool) async -> Int32 {
        guard suite.hasPrefix("local.voicelab.hidden-qa."), let defaults = UserDefaults(suiteName: suite),
              NativeUISmoke.hasWindowServer else { return 2 }
        NSApp.setActivationPolicy(.accessory)
        let vm = Interpreter(notebookReview: NotebookReview(archive: FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".json")), defaults: defaults)
        let application = StudioApplication(vm: vm, defaults: defaults, presentationFixture: true)
        let controls = application.hiddenOrbFixture()
        defer { controls.cleanup() }
        controls.show(); controls.detector("qa.synthetic.call"); controls.resize()
        await settle()
        let savedCaption = defaults.string(forKey: "studio.captions.floatingHeader").map(NSRectFromString)
        let captionRestored = savedCaption == controls.surface.captionDocking.floating
        let passed = captionRestored && controls.surface.hidden == expected && (controls.remote()?.isVisible == true) == !expected &&
            !controls.edgeActive() && controls.panels.panel(.controls)?.isVisible != true
        print("restart hidden=\(controls.surface.hidden) remote=\(controls.remote()?.isVisible == true) captionsRestored=\(captionRestored) passed=\(passed)")
        return passed ? 0 : 1
    }

    static func run(directory: URL, problemsOnly: Bool = false) async -> Int32 {
        var report = Report()
        func write() throws {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: directory.appendingPathComponent("hidden-orb-smoke.json"), options: .atomic)
        }
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw CallError(label) }
            report.checks.append(label)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write()
            guard NativeUISmoke.hasWindowServer, let screen = NSScreen.main else { throw CallError(NativeUISmoke.unavailable) }
            NSApp.setActivationPolicy(.accessory)
            if let manifest = Bundle.main.url(forResource: "BuildInputs", withExtension: "sha256") {
                try Data(contentsOf: manifest).write(to: directory.appendingPathComponent("BuildInputs.sha256"))
            }
            let suite = "local.voicelab.hidden-qa." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: OrbSurface.hiddenPreferenceKey)
            defaults.set(NSStringFromPoint(CGPoint(x: screen.visibleFrame.minX + 120, y: screen.visibleFrame.midY + 22)), forKey: "studio.panel.topRight")
            defaults.synchronize()
            let restartHidden = try await child(["--v2-hidden-orb-restart", suite, "true"])
            try restartHidden.write(to: directory.appendingPathComponent("restart-hidden.txt"))
            try check(String(decoding: restartHidden, as: UTF8.self).contains("passed=true"), "a separate launched process restores hidden and suppresses startup/detector/screen-change show")
            let reviewURL = directory.appendingPathComponent("synthetic-reviews.json"), exactID = UUID()
            let entries = [NotebookReview.Entry(id: UUID(), date: Date(), result: "SYNTHETIC NEWER REPORT"),
                NotebookReview.Entry(id: exactID, date: Date(timeIntervalSinceNow: -60), result: "W8 SYNTHETIC EXACT REVIEW")]
            try JSONEncoder().encode(entries).write(to: reviewURL)
            let vm = Interpreter(notebookReview: NotebookReview(archive: reviewURL), defaults: defaults)
            vm.devices = [Device(id: 42, uid: "synthetic-monitor", name: "Наушники", input: 0, output: 2, transport: 0)]
            vm.speakerUID = "synthetic-monitor"; vm.duplex = false; vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
            if problemsOnly { vm.active = true } // Presentation flag only: no capture or provider connection.
            let application = StudioApplication(vm: vm, defaults: defaults, presentationFixture: true)
            let captions = [CaptionPhrase(id: .init(direction: .incoming, number: 1), text: "Синтетический звонок: обсуждаем план на неделю.", began: Date(), updated: Date().addingTimeInterval(3600))]
            let controls = application.hiddenOrbFixture(captions: captions)
            defer { controls.cleanup() }
            var lastAXAction: String?, lastAXStartedAt: Double?, lastAXCompletedAt: Double?
            var lastPlacementPublishedAt: Double?
            let placementWatch = controls.surface.$placement.dropFirst().sink { _ in
                lastPlacementPublishedAt = ProcessInfo.processInfo.systemUptime
            }
            defer { placementWatch.cancel() }
            func controlGeometry(_ name: String) throws {
                let panel = controls.panels.panel(.controls), placement = controls.surface.placement
                var frames: [String: [Double]] = [:], faces: [[Double]] = []
                func frame(_ name: String, _ value: CGRect?) {
                    guard let value, !value.isNull, !value.isInfinite else { return }
                    frames[name] = rect(value)
                }
                func face(_ box: CGRect, corner: CGFloat) {
                    guard !box.isNull, let panel else { return }
                    let local = CGRect(x: box.minX - panel.frame.minX, y: panel.frame.maxY - box.maxY, width: box.width, height: box.height)
                    faces.append(rect(local) + [Double(corner)])
                }
                frame("host", panel?.frame); frame("contentBounds", panel?.contentView?.bounds)
                frame("remote", controls.remote()?.frame)
                for (index, screen) in NSScreen.screens.enumerated() { frame("screen\(index)", screen.visibleFrame) }
                var flags = ["hidden": controls.surface.hidden, "sessionSetup": controls.surface.sessionSetup,
                    "controlsVisible": panel?.isVisible == true, "remoteVisible": controls.remote()?.isVisible == true,
                    "ignoresMouseEvents": panel?.ignoresMouseEvents == true,
                    "submenuIsCaptions": controls.surface.modelSubmenu == .captions,
                    "pageIsModels": controls.pages.page == .models, "canGoBack": controls.pages.canGoBack,
                    "repairRequested": controls.navigation.activityRepairTarget != nil]
                if let placement {
                    frame("capsule", placement.capsule); frame("captionSources", placement.captionSources)
                    frame("placementScreen", placement.captionScreen); frame("transport", placement.otherPreviews[.transport])
                    flags["hostContainsCaptionSources"] = panel?.frame.contains(placement.captionSources) == true
                    flags["remoteContainsCapsule"] = controls.remote()?.frame.contains(placement.capsule) == true
                    flags["stickyAuxiliary"] = placement.stickyAuxiliary
                    let models = controls.surface.drawer == .settings && (controls.pages.page == .models || controls.pages.page == .speechModel)
                    let device = controls.surface.drawer == .settings && controls.pages.page == .devices && controls.surface.deviceRoute != nil
                    let nested = (device || (models && controls.surface.modelSubmenu != nil)) && !placement.captionSources.isNull
                    flags["nestedFaceRequested"] = nested
                    var expected = CGRect.null
                    if controls.surface.drawer != nil {
                        expected = placement.capsule
                        face(placement.capsule, corner: OrbPanelStyle.corner)
                        if nested { expected = expected.union(placement.captionSources); face(placement.captionSources, corner: 11) }
                    } else if controls.surface.sessionSetup, let box = placement.otherPreviews[.transport] {
                        expected = box; face(box, corner: OrbPanelStyle.corner)
                    }
                    frame("expectedHostUnclipped", expected)
                    frame("expectedHostClipped", expected.intersection(placement.captionScreen))
                }
                let snapshot = ControlGeometry(name: name, sampledAtUptime: ProcessInfo.processInfo.systemUptime,
                    lastAXAction: lastAXAction, lastAXStartedAt: lastAXStartedAt, lastAXCompletedAt: lastAXCompletedAt,
                    lastPlacementPublishedAt: lastPlacementPublishedAt,
                    page: String(describing: controls.pages.page), drawer: String(describing: controls.surface.drawer),
                    submenu: String(describing: controls.surface.modelSubmenu), deviceRoute: String(describing: controls.surface.deviceRoute),
                    flags: flags, frames: frames,
                    paintedRegions: controls.panels.hitRegions(.controls).map { rect($0.rect) + [Double($0.corner)] },
                    expectedFaces: faces, windowNumber: panel?.windowNumber)
                report.controlGeometry.append(snapshot)
                try write()
                print("control geometry: " + String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self))
            }
            var violations = 0
            let watch = Timer(timeInterval: 0.016, repeats: true) { _ in
                MainActor.assumeIsolated {
                    if controls.surface.hidden && (controls.remote()?.isVisible == true || controls.edgeActive()) { violations += 1 }
                }
            }
            RunLoop.main.add(watch, forMode: .common)
            defer { watch.invalidate() }
            func background(_ name: String) async throws {
                await settle()
                try check(controls.surface.hidden && controls.remote()?.isVisible != true && !controls.edgeActive() &&
                    controls.panels.panel(.controls)?.isVisible != true, "hidden background: " + name)
                let allowed = Set(SystemHUD.shared.visibleWindows.map(\.windowNumber) +
                    [controls.panels.panel(.captions)].compactMap { $0?.isVisible == true ? $0?.windowNumber : nil })
                try check(NSApp.windows.filter(\.isVisible).allSatisfy { allowed.contains($0.windowNumber) }, "no substitute orb/capsule/window: " + name)
                report.steps.append(name)
            }
            func capture(_ name: String, _ window: NSWindow, zones: [CGRect] = []) async throws {
                await settle()
                try check(window.isVisible && window.windowNumber > 0, "native visible capture: " + name)
                let file = directory.appendingPathComponent(name + ".png")
                let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-x", "-o", "-l", String(window.windowNumber), file.path]
                try process.run(); process.waitUntilExit()
                try check(process.terminationStatus == 0 && NSImage(contentsOf: file) != nil, "WindowServer pixels: " + name)
                let snapshot = try await ax()
                try check(snapshot.trusted, "external accessibility inspection: " + name)
                report.shots.append(Shot(name: name, file: file.lastPathComponent, windowNumber: window.windowNumber,
                    frame: rect(window.frame), accessibility: snapshot.rows.map(\.text), hitZones: zones.map(rect)))
                try write()
            }
            func press(_ title: String) async throws {
                let snapshot = try await ax(), translated = L10n.text(title)
                guard let label = snapshot.rows.first(where: { $0.role == "AXButton" && ($0.label == translated || $0.label.hasPrefix(translated + ",")) })?.label else {
                    try JSONEncoder().encode(snapshot).write(to: directory.appendingPathComponent("missing-button-ax.json"))
                    throw CallError("Missing AX button: " + title)
                }
                lastAXAction = label; lastAXStartedAt = ProcessInfo.processInfo.systemUptime
                let pressed = try await ax(label)
                lastAXCompletedAt = ProcessInfo.processInfo.systemUptime
                try check(pressed.pressStatus == 0, "native AXPress: " + title)
                await settle()
                try controlGeometry("after AXPress: " + title)
            }
            func waitForControls(_ name: String, faces: Int, labels: [String] = []) async throws -> AXSnapshot {
                let deadline = ProcessInfo.processInfo.systemUptime + 2
                repeat {
                    let snapshot = try await ax()
                    if controls.panels.panel(.controls)?.isVisible == true &&
                        controls.panels.hitRegions(.controls).count == faces &&
                        labels.allSatisfy({ label in snapshot.rows.contains { $0.text.contains(L10n.text(label)) } }) {
                        return snapshot
                    }
                    try await Task.sleep(for: .milliseconds(25))
                } while ProcessInfo.processInfo.systemUptime < deadline
                throw CallError("Native controls did not become ready within two seconds: " + name)
            }
            func closeSettings() async throws {
                // Preserve the original Orbiz header: only Home has an X;
                // nested/direct pages leave through the existing Back action.
                for _ in 0..<8 where controls.surface.drawer != nil {
                    let home = controls.pages.page == .home && controls.surface.modelSubmenu == nil && controls.surface.deviceRoute == nil
                    try await press(home ? "Закрыть настройки" : "Назад")
                }
                try check(controls.surface.drawer == nil, "original Back/Close dismisses settings without adding controls")
            }
            func inputCheck(_ value: Bool, _ label: String) throws {
                if value { report.checks.append(label) }
                else { report.inputFailures.append(label) }
                try write()
            }
            func trace(_ value: String) throws {
                report.clickDiagnostics.append(value)
                try write()
            }
            func probe(_ name: String, kind: HiddenOrbPanelKind, point: CGPoint, painted: Bool) async throws {
                if kind == .controls { try controlGeometry("before input: " + name) }
                let result = try await inputProbe(name, controls: controls, kind: kind, point: point, painted: painted)
                report.inputProbes.append(result)
                try write()
                try inputCheck(result.acceptedByMask == painted, "painted shape agrees with input mask: " + name)
                try inputCheck(painted ? result.hostMouseDowns == 1 && result.underlayMouseDowns == 0 : result.hostMouseDowns == 0 && result.underlayMouseDowns == 1,
                          "real native exact-shape click: " + name)
            }
            func controlCorner(_ name: String, corner: CGFloat, point: CGPoint, painted: Bool) async throws {
                try controlGeometry("before face lookup: " + name)
                guard let region = controls.panels.hitRegions(.controls).first(where: { $0.corner == corner }) else {
                    throw CallError("Missing exact control face: " + name)
                }
                try await probe(name, kind: .controls, point: CGPoint(x: region.rect.minX + point.x, y: region.rect.minY + point.y), painted: painted)
            }
            if problemsOnly {
                for hidden in [false, true] {
                    controls.setHidden(hidden)
                    for reason in ActivityState.Reason.allCases {
                        let attention: ActivityState.Attention = [.incomingFailed, .outgoingFailed, .sharedLoopbackBlocked].contains(reason)
                            ? .error(reason: reason, message: reason.message) : .needsAction(reason: reason, target: reason.target)
                        controls.event(.attentionChanged(attention)); await settle()
                        guard let alert = SystemHUD.shared.store.entries.first(where: { $0.item.kind == .alert })?.item else { throw CallError("Problem HUD missing") }
                        try await press(alert.title + ". " + alert.subtitle)
                        let expected: PreferencesPage = reason.target == .incomingSource ? .meetingApplication
                            : (reason.target == .incomingTranslation || reason.target == .ownTranslation ? .directions : .devices)
                        try check(controls.pages.page == expected && controls.pages.problem == attention && controls.navigation.activityRepairTarget == nil,
                            "HUD opens exact problem and repair controls: \(reason), hidden \(hidden)")
                        try check(controls.surface.hidden == hidden && (!hidden || controls.remote()?.isVisible != true), "HUD preserves hidden orb preference")
                        let snapshot = try await ax()
                        try check(snapshot.rows.contains { $0.text.contains(L10n.text(reason.message)) }, "full problem is visible in app: \(reason)")
                        if reason.target == .incomingTranslation || reason.target == .ownTranslation {
                            try check(snapshot.rows.contains { $0.text.contains(L10n.text("Переподключить перевод")) }, "translation problem exposes reconnect action")
                        }
                        let window = hidden ? controls.panels.panel(.controls) : controls.remote()
                        guard let window else { throw CallError("Problem controls window missing") }
                        try await capture("problem-\(reason.rawValue)-hidden-\(hidden)", window)
                        try await closeSettings()
                        controls.event(.attentionChanged(.none)); await settle()
                        try check(!SystemHUD.shared.store.entries.contains { $0.item.kind == .alert }, "resolved problem dismisses notification")
                    }
                }
                report.status = "passed"; try write(); print("PASS: problem notifications (\(report.checks.count) checks)")
                return 0
            }
            controls.show(); try await background("launch")
            try check(controls.menu().items.contains { $0.title == L10n.text("Шар скрыт") && $0.state == .on }, "persistent hidden checkbox remains reachable in status menu")
            controls.detector("qa.synthetic.call"); try await background("meeting detector")
            vm.active = true
            let sessionID = UUID()
            controls.event(.connected(.init(sessionID: sessionID, sourceIdentity: "qa.synthetic.call", sourceName: "Synthetic Call", myLanguage: "ru", peerLanguage: "en", outputDevice: "Наушники")))
            try await background("connected")
            try check(SystemHUD.shared.store.entries.contains { $0.item.kind == .connection }, "connection HUD remains visible independently")
            try await capture("hidden-connection-hud", SystemHUD.shared.visibleWindows.first!)
            controls.event(.recordingStarted(sessionID: sessionID)); try await background("recording started")
            try check(SystemHUD.shared.store.entries.contains { $0.item.kind == .recording }, "recording HUD remains independent")
            vm.subtitlesEnabled = true; try await background("captions enabled")
            guard let captionPanel = controls.panels.panel(.captions) else { throw CallError("Standalone captions missing") }
            try check(captionPanel.isVisible && captionPanel.frame.width <= 400 && captionPanel.frame.height <= CaptionStackLayout.headerHeight + 1, "caption host is content bounded")
            try await capture("hidden-captions", captionPanel, zones: controls.panels.hitZones(.captions))
            let historyMouseUpPostedAt = try await hitTest(controls: controls, panel: captionPanel, check: check, inputCheck: inputCheck, trace: trace)
            let historyFrame = captionPanel.frame
            try check(controls.surface.history, "clicking a recorded caption opens inline history")
            controls.layout(); await settle()
            try check(captionPanel.frame == historyFrame, "inline history keeps the same native host frame")
            guard let placement = controls.surface.placement else { throw CallError("Open-history placement missing") }
            let header = controls.surface.captionDocking.standaloneHeader(dock: placement.captionDock, in: placement.captionScreen)
            // WindowServer rounds the native host origin to physical pixels.
            // Its SwiftUI content is laid out in that rendered frame, not the
            // unrounded persisted placement (which can differ by 0.5 points).
            let renderedHeader = captionPanel.frame
            let currentTile = CaptionStackLayout.currentTile(in: renderedHeader, history: false, extendsUp: false)
            let history = CGRect(x: renderedHeader.minX, y: currentTile.minY, width: renderedHeader.width, height: CaptionStackLayout.stackHeight)
            let historyLocal = CGRect(x: history.minX - captionPanel.frame.minX, y: captionPanel.frame.maxY - history.maxY, width: history.width, height: history.height)
            let paintedHistory = historyLocal.insetBy(dx: CaptionStackLayout.horizontalPadding, dy: 0)
            // Snapshot before the prerequisite, without waiting or forcing layout.
            // Both the JSON report and stdout retain the values if it throws.
            let sampledAt = ProcessInfo.processInfo.systemUptime
            let geometry = HistoryGeometry(sampledAtUptime: sampledAt,
                secondsSinceMouseUpPosted: sampledAt - historyMouseUpPostedAt,
                windowNumber: captionPanel.windowNumber, panelVisible: captionPanel.isVisible,
                panelIgnoresMouseEvents: captionPanel.ignoresMouseEvents,
                contentIsFlipped: captionPanel.contentView?.isFlipped,
                historyOpen: controls.surface.history, orbHidden: controls.surface.hidden,
                captionsEnabled: controls.surface.captions, extendsUp: controls.surface.extendsUp,
                panelFrame: rect(captionPanel.frame), captionDock: rect(placement.captionDock),
                captionScreen: rect(placement.captionScreen), headerScreen: rect(header), historyScreen: rect(history),
                contentBounds: captionPanel.contentView.map { rect($0.bounds) },
                floatingHeader: controls.surface.captionDocking.floating.map(rect),
                draggedHeader: controls.surface.captionDocking.draggedHeader.map(rect),
                expectedHistoryLocal: rect(historyLocal), expectedPaintedHistory: rect(paintedHistory),
                expectedCorner: Double(CaptionStackLayout.cornerRadius),
                actualPaintedRegions: controls.panels.hitRegions(.captions).map { rect($0.rect) + [Double($0.corner)] })
            report.historyGeometry = geometry
            try write()
            print("history geometry: " + String(decoding: try JSONEncoder().encode(geometry), as: UTF8.self))
            try check(controls.surface.history && controls.panels.hitRegions(.captions).contains { $0.rect == paintedHistory && $0.corner == CaptionStackLayout.cornerRadius }, "open history publishes its painted inset face, excluding horizontal padding")
            try await capture("hidden-open-history", captionPanel, zones: controls.panels.hitZones(.captions))
            try await probe("open history left transparent padding", kind: .captions, point: CGPoint(x: historyLocal.minX + 3, y: historyLocal.minY + 70), painted: false)
            try await probe("open history right transparent padding", kind: .captions, point: CGPoint(x: historyLocal.maxX - 3, y: historyLocal.minY + 70), painted: false)
            try await probe("open history painted body", kind: .captions, point: CGPoint(x: paintedHistory.midX, y: paintedHistory.midY), painted: true)
            try check(controls.surface.history, "history remains open throughout its native side-padding probes")
            controls.surface.history = false; controls.layout(); await settle()
            try await dragCaptions(controls: controls, panel: captionPanel, check: check)
            try check(defaults.string(forKey: "studio.captions.floatingHeader").map(NSRectFromString) == controls.surface.captionDocking.floating, "native caption drag persists its exact standalone frame")
            defaults.synchronize()
            let restartCaptions = try await child(["--v2-hidden-orb-restart", suite, "true"])
            try restartCaptions.write(to: directory.appendingPathComponent("restart-captions.txt"))
            try check(String(decoding: restartCaptions, as: UTF8.self).contains("captionsRestored=true passed=true"), "a separate process restores dragged caption position while remaining hidden")
            try await background("caption click, transparent pass-through and drag")
            vm.notebookSpeaking = true; vm.notebookSpeechText = "Синтетическая собственная реплика"
            try await background("own speech")
            vm.notebookSpeaking = false
            vm.listeningMode = .translationOnly; vm.outgoingMode = .translation
            try await background("peer and own translation presentation")
            vm.inPhase = .failed; vm.inStatus = "Синтетический сбой входящего перевода"
            try await background("translation failure")
            try check(SystemHUD.shared.store.entries.contains { $0.item.kind == .alert }, "failure appears in persistent HUD only")
            if let alert = SystemHUD.shared.visibleWindows.first(where: { ($0.contentView as? SystemHUDView)?.item.kind == .alert }) {
                try await capture("hidden-error-hud", alert)
            }
            guard let alert = SystemHUD.shared.store.entries.first(where: { $0.item.kind == .alert })?.item,
                  alert.persistent, alert.button == "Открыть настройки" else { throw CallError("Persistent repair HUD missing") }
            // SystemHUD exposes its whole actionable capsule as one AXButton;
            // its visible button text is accessibilityHelp, not the AX label.
            try await press(alert.title + ". " + alert.subtitle)
            try check(controls.pages.page == .directions && controls.pages.problem?.target == .incomingTranslation && controls.navigation.activityRepairTarget == nil && controls.remote()?.isVisible != true, "HUD repair opens exact problem and controls without revealing orb")
            guard let repair = controls.panels.panel(.controls) else { throw CallError("Explicit repair host missing") }
            // The parent sheet can still be settling after press()'s short
            // delay. Wait for its real painted face AND accessible ink;
            // a visible backing window alone is not an interactive repair.
            let expectedRepairMessage = L10n.text("Не удалось выполнить перевод. Повтори подключение. Если ошибка повторяется, выбери другую модель.")
            let repairWaitStarted = ProcessInfo.processInfo.systemUptime
            let repairDeadline = repairWaitStarted + 2
            var repairAX: AXSnapshot?
            var repairFaceReady = false, repairDetailsReady = false, repairPolls = 0
            repeat {
                repairAX = try await ax(); repairPolls += 1
                repairDetailsReady = repairAX?.trusted == true && repairAX?.rows.contains {
                    $0.text.contains(expectedRepairMessage)
                } == true
                let faces = controls.panels.hitRegions(.controls)
                if let capsule = controls.surface.placement?.capsule, faces.count == 1,
                   let face = faces.first {
                    let expected = CGRect(x: capsule.minX - repair.frame.minX,
                        y: repair.frame.maxY - capsule.maxY, width: capsule.width, height: capsule.height)
                    repairFaceReady = abs(face.rect.minX - expected.minX) < 2 &&
                        abs(face.rect.minY - expected.minY) < 2 &&
                        abs(face.rect.width - expected.width) < 2 &&
                        abs(face.rect.height - expected.height) < 2 && face.corner == OrbPanelStyle.corner
                } else { repairFaceReady = false }
                if repairFaceReady && repairDetailsReady { break }
                let remaining = repairDeadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                try await Task.sleep(for: .seconds(min(0.05, remaining)))
            } while ProcessInfo.processInfo.systemUptime < repairDeadline
            let repairWaitFinished = ProcessInfo.processInfo.systemUptime
            report.repairReadiness = RepairReadiness(startedAtUptime: repairWaitStarted,
                elapsedSeconds: repairWaitFinished - repairWaitStarted,
                secondsSinceAXCompleted: lastAXCompletedAt.map { repairWaitFinished - $0 },
                polls: repairPolls, faceReady: repairFaceReady, detailsReady: repairDetailsReady)
            if let repairAX {
                try JSONEncoder().encode(repairAX).write(to: directory.appendingPathComponent("repair-readiness-ax.json"))
            }
            try controlGeometry(repairFaceReady && repairDetailsReady ? "repair readiness ready" : "repair readiness timeout")
            try check(repairFaceReady && repairDetailsReady && repairWaitFinished <= repairDeadline,
                "repair painted face and AX failure details become ready within two seconds")
            guard let repairAX else { throw CallError("Repair accessibility inspection missing") }
            try check(repairAX.rows.contains { $0.text.contains(expectedRepairMessage) }, "repair shows the complete actionable failure message")
            try check(vm.inStatus == "Синтетический сбой входящего перевода" && !repairAX.rows.contains { $0.text.contains(vm.inStatus) }, "repair preserves raw diagnostics in the session without exposing them as user copy")
            try await capture("hidden-repair", repair, zones: controls.panels.hitZones(.controls))
            try controlGeometry("repair shape prerequisite")
            try check(controls.panels.hitRegions(.controls).count == 1, "repair input union contains only its outer painted face")
            try check(controls.pages.page == .directions && controls.surface.hidden, "repair routes directly to the original direction controls")
            try await capture("hidden-repair-models", controls.panels.panel(.controls)!)
            try await closeSettings()
            try await background("explicit repair closed")
            vm.inPhase = .idle; vm.inStatus = "Готово"; try await background("recovered")
            vm.subtitlesEnabled = false; try await background("captions disabled")
            try check(controls.panels.panel(.captions)?.isVisible != true, "disabled captions leave no replacement window")
            controls.resize(); controls.show(); try await background("screen change and repeated show")
            vm.active = false; controls.event(.callEnded(sessionID: sessionID)); try await background("call ended")
            controls.event(.processingProgress(.init(sessionID: sessionID, fraction: 0.5, message: "Синтетическая обработка")))
            controls.postReview(exactID); try await background("processing and automatic post-call review")
            SystemHUD.shared.close()
            controls.settings(.home, nil); await settle()
            try controlGeometry("hidden settings prerequisite")
            try check(controls.panels.panel(.controls)?.isVisible == true && controls.remote()?.isVisible != true, "explicit hidden Settings opens only reused content host")
            let homeLabels = ["Устройства", "Подключения", "Горячие клавиши", "Язык приложения", "Готовность к звонку"]
            let home = try await waitForControls("Settings home", faces: 1, labels: homeLabels)
            for label in homeLabels {
                try check(home.rows.contains { $0.text.contains(L10n.text(label)) }, "original Settings content: " + label)
            }
            try await capture("hidden-settings-home", controls.panels.panel(.controls)!, zones: controls.panels.hitZones(.controls))
            try controlGeometry("settings shape prerequisite")
            try check(controls.panels.hitRegions(.controls).count == 1, "settings input union contains only its outer painted face")
            try await controlCorner("settings transparent radius18 corner", corner: OrbPanelStyle.corner, point: CGPoint(x: 3, y: 7), painted: false)
            let settingsFace = controls.panels.hitRegions(.controls)[0].rect
            for (name, point) in [
                ("settings top-right transparent corner", CGPoint(x: settingsFace.maxX - 3, y: settingsFace.minY + 7)),
                ("settings bottom-left transparent corner", CGPoint(x: settingsFace.minX + 3, y: settingsFace.maxY - 7)),
                ("settings bottom-right transparent corner", CGPoint(x: settingsFace.maxX - 3, y: settingsFace.maxY - 7))
            ] {
                try await probe(name, kind: .controls, point: point, painted: false)
            }
            try await press("Устройства"); try await press("Микрофон")
            _ = try await waitForControls("nested microphone", faces: 2)
            try controlGeometry("nested popout prerequisite")
            let nestedPlacement = controls.surface.placement!, nestedPanel = controls.panels.panel(.controls)!
            let requestedHost = nestedPlacement.capsule.union(nestedPlacement.captionSources).intersection(nestedPlacement.captionScreen)
            // AppKit can align the host origin by one backing pixel. The content
            // still uses the requested frame, so compare its exact local face.
            let nestedFace = CGRect(x: nestedPlacement.captionSources.minX - requestedHost.minX,
                y: requestedHost.maxY - nestedPlacement.captionSources.maxY,
                width: nestedPlacement.captionSources.width, height: nestedPlacement.captionSources.height)
            let backingPixel = 1 / nestedPanel.backingScaleFactor
            try check(controls.surface.deviceRoute == .microphone && nestedPanel.frame.size == requestedHost.size &&
                abs(nestedPanel.frame.minX - requestedHost.minX) <= backingPixel &&
                abs(nestedPanel.frame.minY - requestedHost.minY) <= backingPixel &&
                CGRect(origin: .zero, size: nestedPanel.frame.size).contains(nestedFace) &&
                controls.panels.hitRegions(.controls).contains { region in
                    abs(region.corner - 11) < 0.001 &&
                    abs(region.rect.minX - nestedFace.minX) <= backingPixel &&
                    abs(region.rect.minY - nestedFace.minY) <= backingPixel &&
                    abs(region.rect.width - nestedFace.width) <= backingPixel &&
                    abs(region.rect.height - nestedFace.height) <= backingPixel
                }, "original nested popout is preserved and bounded")
            try await capture("hidden-settings-popout", controls.panels.panel(.controls)!, zones: controls.panels.hitZones(.controls))
            try controlGeometry("nested shape prerequisite")
            try check(controls.panels.hitRegions(.controls).count == 2, "nested settings input union contains the two independently painted faces")
            try await controlCorner("nested popout visible radius11 corner", corner: 11, point: CGPoint(x: 3, y: 4), painted: true)
            try await press("Назад"); try await press("Назад"); try await closeSettings()
            try await background("hidden settings closed")
            controls.settings(.coaching, exactID); await settle()
            let review = try await ax()
            try controlGeometry("exact review prerequisite")
            try check(controls.pages.reviewFocusID == exactID && review.rows.contains { $0.text.contains("W8 SYNTHETIC EXACT REVIEW") } && !review.rows.contains { $0.text.contains("SYNTHETIC NEWER REPORT") }, "explicit review keeps exact older review ID")
            try await capture("hidden-exact-review", controls.panels.panel(.controls)!)
            try await closeSettings()
            controls.keyboard(); await settle()
            try controlGeometry("keyboard prerequisite")
            try check(controls.pages.page == .shortcuts && controls.surface.hidden && controls.remote()?.isVisible != true, "keyboard controls use old shortcuts page without showing orb")
            try await closeSettings()
            controls.transport(); await settle()
            try controlGeometry("manual setup prerequisite")
            try check(controls.surface.sessionSetup && controls.panels.panel(.controls)?.isVisible == true && controls.remote()?.isVisible != true, "explicit manual setup remains reachable with hidden orb")
            try await capture("hidden-session-setup", controls.panels.panel(.controls)!, zones: controls.panels.hitZones(.controls))
            try controlGeometry("setup shape prerequisite")
            try check(controls.panels.hitRegions(.controls).count == 1, "session setup ignores legacy inner zones and keeps only its outer painted face")
            try await controlCorner("session setup transparent radius18 corner", corner: OrbPanelStyle.corner, point: CGPoint(x: 3, y: 7), painted: false)
            try await press("Закрыть запуск сеанса")
            try await background("manual setup closed")
            controls.setHidden(false); await settle()
            try controlGeometry("explicit show prerequisite")
            try check(controls.remote()?.isVisible == true && controls.panels.panel(.controls)?.isVisible != true && controls.panels.panel(.captions)?.isVisible != true, "explicit Show restores one original orb and closes hidden hosts")
            controls.settings(.home, nil); await settle()
            try controlGeometry("visible attached prerequisite")
            try check(controls.surface.placement?.stickyAuxiliary == true && controls.remote()!.frame.contains(controls.surface.placement!.capsule), "visible settings retain attached Orbiz geometry")
            try await capture("shown-attached-settings", controls.remote()!)
            controls.setHidden(true); try await background("hide an existing attached-settings orb")
            controls.setHidden(false); await settle()
            try check(controls.remote()?.isVisible == true && controls.surface.drawer == nil, "Show after hiding an existing panel restores one compact original orb")
            defaults.synchronize()
            controls.cleanup()
            let restartShown = try await child(["--v2-hidden-orb-restart", suite, "false"])
            try restartShown.write(to: directory.appendingPathComponent("restart-shown.txt"))
            try check(String(decoding: restartShown, as: UTF8.self).contains("passed=true"), "separate process restores explicit Show preference")
            report.hiddenVisibilityViolations = violations
            try check(violations == 0, "16 ms watchdog observed no orb or edge-input reappearance while hidden")
            guard report.inputFailures.isEmpty else { throw CallError(report.inputFailures.joined(separator: "; ")) }
            report.status = "passed"; try write(); print("PASS: hidden orb native lifecycle (\(report.checks.count) checks)")
            return 0
        } catch {
            report.status = "failed"; report.error = error.localizedDescription; try? write()
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); return 1
        }
    }

    private static func hitTest(controls: Controls, panel: NSWindow, check: (Bool, String) throws -> Void, inputCheck: (Bool, String) throws -> Void, trace: (String) throws -> Void) async throws -> TimeInterval {
        let zones = controls.panels.hitZones(.captions)
        guard let tile = zones.max(by: { $0.width * $0.height < $1.width * $1.height }) else { throw CallError("Caption hit zones absent") }
        let underlay = NSPanel(contentRect: panel.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        underlay.isReleasedWhenClosed = false
        // Keep this synthetic receiver below captions even after AppKit raises
        // a clicked window. A normal application window also lies below floating.
        underlay.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        underlay.hidesOnDeactivate = false; underlay.backgroundColor = .darkGray
        let catcher = HiddenOrbClickCatcher(); underlay.contentView = catcher
        underlay.order(.below, relativeTo: panel.windowNumber)
        var events: [String] = []
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            MainActor.assumeIsolated { events.append("timestamp=\(event.timestamp) observedAtUptime=\(ProcessInfo.processInfo.systemUptime) type=\(event.type.rawValue) receiver=\(event.windowNumber) point=\(event.locationInWindow)") }
            return event
        }
        let original = NSEvent.mouseLocation
        defer {
            if let monitor { NSEvent.removeMonitor(monitor) }
            underlay.orderOut(nil); underlay.close()
            CGWarpMouseCursorPosition(CGPoint(x: original.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - original.y))
        }
        var lastMouseUpPostedAt: TimeInterval = 0
        func click(_ local: CGPoint) async throws {
            let position = CGPoint(x: panel.frame.minX + local.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - (panel.frame.maxY - local.y))
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: .left)?.post(tap: .cghidEventTap)
            await settle()
            try trace("initial click local=\(local) requestedCG=\(position) actualNS=\(NSEvent.mouseLocation) pressed=\(NSEvent.pressedMouseButtons) host=\(panel.windowNumber) passThrough=\(panel.ignoresMouseEvents) underlay=\(underlay.windowNumber) visible=\(underlay.isVisible) ignores=\(underlay.ignoresMouseEvents) bounds=\(catcher.bounds) order=\(windowOrder(at: position))")
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: position, mouseButton: .left)?.post(tap: .cghidEventTap)
            lastMouseUpPostedAt = ProcessInfo.processInfo.systemUptime
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: position, mouseButton: .left)?.post(tap: .cghidEventTap)
            await settle()
            try trace("initial click received=\(events) underlayCount=\(catcher.clicks) history=\(controls.surface.history) actualNS=\(NSEvent.mouseLocation) passThrough=\(panel.ignoresMouseEvents)")
        }
        let empty = CGPoint(x: 1, y: 1)
        try check(!HiddenOrbPresentation.contains(empty, regions: controls.panels.hitRegions(.captions)), "caption host has an actually transparent test point")
        try await click(empty)
        try inputCheck(catcher.clicks == 1 && !controls.surface.history, "real native click passes through caption transparency to the bounded underlay")
        try await click(CGPoint(x: tile.midX, y: tile.midY))
        try inputCheck(catcher.clicks == 1 && controls.surface.history, "native caption click opens inline history and does not reach the underlay (underlay=\(catcher.clicks), history=\(controls.surface.history), passThrough=\(panel.ignoresMouseEvents))")
        return lastMouseUpPostedAt
    }
    private static func inputProbe(_ name: String, controls: Controls, kind: HiddenOrbPanelKind, point: CGPoint, painted: Bool) async throws -> InputProbe {
        guard let panel = controls.panels.panel(kind), panel.isVisible else { throw CallError("Missing input-probe panel: " + name) }
        let regions = controls.panels.hitRegions(kind)
        let underlay = NSPanel(contentRect: panel.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        underlay.isReleasedWhenClosed = false
        underlay.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        underlay.hidesOnDeactivate = false; underlay.backgroundColor = .darkGray
        let catcher = HiddenOrbClickCatcher(); underlay.contentView = catcher
        underlay.order(.below, relativeTo: panel.windowNumber)
        var received = 0
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            MainActor.assumeIsolated { if event.window === panel { received += 1 } }
            return event
        }
        let original = NSEvent.mouseLocation, top = NSScreen.screens.first?.frame.maxY ?? 0
        defer {
            if let monitor { NSEvent.removeMonitor(monitor) }
            underlay.orderOut(nil); underlay.close()
            CGWarpMouseCursorPosition(CGPoint(x: original.x, y: top - original.y))
        }
        let position = CGPoint(x: panel.frame.minX + point.x, y: top - panel.frame.maxY + point.y)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: .left)?.post(tap: .cghidEventTap)
        await settle()
        let accepted = !panel.ignoresMouseEvents
        let before = "requestedCG=\(position) actualNS=\(NSEvent.mouseLocation) pressed=\(NSEvent.pressedMouseButtons) host=\(panel.windowNumber) passThrough=\(panel.ignoresMouseEvents) underlay=\(underlay.windowNumber) visible=\(underlay.isVisible) ignores=\(underlay.ignoresMouseEvents) order=\(windowOrder(at: position))"
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: position, mouseButton: .left)?.post(tap: .cghidEventTap)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: position, mouseButton: .left)?.post(tap: .cghidEventTap)
        await settle()
        return InputProbe(name: name, point: [Double(point.x), Double(point.y)], painted: painted,
            acceptedByMask: accepted, hostMouseDowns: received, underlayMouseDowns: catcher.clicks,
            regions: regions.map { rect($0.rect) + [Double($0.corner)] },
            diagnostics: [before, "after actualNS=\(NSEvent.mouseLocation) passThrough=\(panel.ignoresMouseEvents)"])
    }
    /// WindowServer order at the actual CG point, without window names or user content.
    private static func windowOrder(at point: CGPoint) -> [String] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary), frame.contains(point) else { return nil }
            return "window=\(row[kCGWindowNumber as String] ?? "?") pid=\(row[kCGWindowOwnerPID as String] ?? "?") layer=\(row[kCGWindowLayer as String] ?? "?") frame=\(frame)"
        }
    }

    private static func dragCaptions(controls: Controls, panel: NSWindow, check: (Bool, String) throws -> Void) async throws {
        guard let tile = controls.panels.hitZones(.captions).max(by: { $0.width * $0.height < $1.width * $1.height }) else { throw CallError("Caption drag hit zones absent") }
        let original = NSEvent.mouseLocation, frame = panel.frame
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        defer { CGWarpMouseCursorPosition(CGPoint(x: original.x, y: top - original.y)) }
        let start = CGPoint(x: frame.minX + tile.midX, y: top - (frame.maxY - tile.midY))
        func post(_ type: CGEventType, _ point: CGPoint) {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
        post(.mouseMoved, start); await settle()
        post(.leftMouseDown, start); await settle()
        for step in 1...4 {
            post(.leftMouseDragged, CGPoint(x: start.x + CGFloat(step) * 6, y: start.y - CGFloat(step) * 4))
            await settle()
        }
        post(.leftMouseUp, CGPoint(x: start.x + 24, y: start.y - 16)); await settle()
        try check(!controls.surface.history && controls.surface.captionDocking.floating != nil &&
            abs(panel.frame.minX - frame.minX - 24) < 1 && abs(panel.frame.minY - frame.minY - 16) < 1,
            "native short drag moves captions exactly 24×16 without reattaching to the absent orb")
    }
}

@MainActor private final class HiddenOrbClickCatcher: NSView {
    var clicks = 0
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { clicks += 1 }
}
