import AppKit
import CoreGraphics
import SwiftUI
import ApplicationServices
import Combine

/// Runs in its own process with synthetic state. The native controls and navigation
/// are the same ones used by the settings window. Only the fixture owns the panel.
@MainActor
enum NativeUISmoke {
    private static let fixturePrefix = "local.voicelab.qa.fixture."

    static var hasWindowServer: Bool {
        var count: UInt32 = 0
        return CGSessionCopyCurrentDictionary() != nil
            && CGGetActiveDisplayList(0, nil, &count) == .success && count > 0
    }

    static let unavailable = "Для нативной проверки Metaxy требуется активный дисплей macOS. Откройте тестовое приложение в графическом сеансе."

    static var collectingTargets = false
    private struct Cadence: Codable {
        let layoutP95Ms: Double
        let updateIntervalP95Ms: Double
        let longestIntervalMs: Double
        let intervalsOver33Ms: Int
    }
    /// The production-style trial lets AppKit/SwiftUI render on its normal
    /// run loop. Interval measures delivery of hover state updates, not GPU
    /// frame rate or a claim every intermediate card reached the display.
    private struct ScheduledCadence: Codable {
        let targetIntervalMs: Double
        let updateIntervalP95Ms: Double
        let eventMutationP95Ms: Double
        let dispatchLatenessP95Ms: Double
        let longestIntervalMs: Double
        let intervalsOver33Ms: Int
        let missedFrameSlots: Int
        let selections: Int
        let materializedPreviews: Int
        let settledPreview: String
    }

    private struct Result: Codable {
        var status = "running"
        var error: String?
        var checks: [String] = []
        var snapshots = 0
        var hoverBaseline: Cadence?
        var hoverWithDuplexPCM: Cadence?
        var scheduledHoverBaseline: ScheduledCadence?
        var scheduledHoverWithDuplexPCM: ScheduledCadence?
        var audioPacketsPerDirection = 0
        var audioObservedSecondsPerDirection: [Double]?
        var stageErrors: [String] = []
        var hardwareLoopback: String?
    }

    static func run(directory: URL, loopback: (() async throws -> String)? = nil) async -> Int32 {
        var report = Result()
        let output = directory.appendingPathComponent("ui-smoke.json")
        func writeReport() throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: output, options: .atomic)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try writeReport()
            guard hasWindowServer else { throw CallError(unavailable) }
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.accessory)
            guard let manifest = Bundle.main.url(forResource: "BuildInputs", withExtension: "sha256") else {
                throw CallError("Отсутствует манифест тестируемой сборки.")
            }
            try Data(contentsOf: manifest).write(to: directory.appendingPathComponent("BuildInputs.sha256"), options: .atomic)
            let snapshots = directory.appendingPathComponent("snapshots", isDirectory: true)
            do {
                try StudioSnapshots.write(to: snapshots)
                for name in ["settings-home", "settings-models", "settings-shortcuts", "settings-diagnostics",
                             "settings-microphone-picker", "model-key", "source-drawer", "radial-edge", "hover-settings"] {
                    try verifyImage(snapshots.appendingPathComponent(name + ".png"))
                    report.checks.append(name + ".png")
                }
            } catch { report.stageErrors.append("snapshots — " + error.localizedDescription) }
            report.snapshots = (try? FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "png" }.count) ?? 0
            try writeReport()
            if let loopback {
                do { report.hardwareLoopback = try await loopback() }
                catch { report.stageErrors.append("BlackHole — " + error.localizedDescription) }
                try writeReport()
            }
            collectingTargets = true
            defer { collectingTargets = false }
            let suite = fixturePrefix + UUID().uuidString
            guard let defaults = UserDefaults(suiteName: suite) else { throw CallError("Не удалось создать настройки для UI-теста.") }
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(directory.appendingPathComponent("fixture-processors.json").path, forKey: "VOICE_LAB_PROCESSOR_CONFIG")
            let review = NotebookReview(archive: directory.appendingPathComponent("fixture-review.json"))
            let vm = Interpreter(notebookReview: review, defaults: defaults)
            vm.microphoneAuthorization = { .authorized }
            let pages = PreferencesNavigation()
            pages.previewReview = review
            pages.previewCallInput = .virtualOnly
            pages.previewMicPermission = .authorized
            let navigation = StudioInterfaceState()
            let shortcuts = ShortcutConfiguration(defaults: defaults)
            let view = ContentView(vm: vm, navigation: navigation, shortcuts: shortcuts,
                                   showMiniPanel: {}, pages: pages)
            let frame = CGRect(x: 0, y: 0, width: 700, height: 640)
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = "Metaxy UI smoke"
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            let host = NSHostingView(rootView: view)
            host.frame = frame
            panel.contentView = host
            panel.isFloatingPanel = true
            panel.level = .floating
            let desktop = NSScreen.main?.visibleFrame ?? frame
            panel.setFrameOrigin(CGPoint(x: desktop.maxX - frame.width - 12, y: desktop.minY + 12))
            panel.orderFrontRegardless()
            let axApp = AXUIElementCreateApplication(getpid())
            _ = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            defer { panel.orderOut(nil) }

            func navigate(_ button: String, to page: PreferencesPage) async throws {
                try await press(button, panel: panel)
                guard await waitUntil({ pages.page == page }) else {
                    throw CallError("Нажатие «" + button + "» оставило экран «" + pages.page.title + "».")
                }
                report.checks.append(button + " → " + page.title)
                try writeReport()
            }
            do {
                try await navigate("Устройства", to: .devices)
                try await navigate("Назад", to: .home)
                try await navigate("Подключения", to: .models)
                try await navigate("Диктовка", to: ModelTask.dictation.page)
                try await press("Whisper · локально", panel: panel)
                guard await waitUntil({ pages.page == ModelTask.dictation.page
                    && (try? ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults).adapter) == .whisperCLI }) else {
                    throw CallError("Выбор модели диктовки не сохранился на текущем экране.")
                }
                report.checks.append("task: dictation assignment saved directly on the picker")
                try await navigate("Назад", to: .models)
                guard try ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults).adapter == .whisperCLI else {
                    throw CallError("После выхода с экрана назначение диктовки потерялось.")
                }
                try await navigate("Диктовка", to: ModelTask.dictation.page)
                try await press("Не назначено", panel: panel)
                guard await waitUntil({
                    guard let document = try? ModelConnectionsStore.read(defaults: defaults) else { return false }
                    return document.bindings["dictation"] == nil
                }) else {
                    throw CallError("Отключение модели диктовки не сохранилось.")
                }
                report.checks.append("task: dictation can be unassigned directly")
                try await navigate("Подключить новую", to: .connectionFlow(.types(.dictation)))
                try await navigate(ModelConnectionKind.local.title, to: .connectionFlow(.kind(.local, .dictation)))
                let beforeCreation = try ModelConnectionsStore.read(defaults: defaults)
                try await press("Apple · на устройстве", panel: panel)
                try await press("Сохранить и выбрать", panel: panel)
                guard await waitUntil({ pages.page == ModelTask.dictation.page }) else { throw CallError("Мастер не вернулся к задаче.") }
                let created = try ModelConnectionsStore.read(defaults: defaults)
                guard let assigned = created.bindings["dictation"],
                      !beforeCreation.connections.contains(where: { $0.id == assigned }),
                      created.connections.first(where: { $0.id == assigned })?.adapter == .appleSpeech else {
                    throw CallError("Новое подключение не сохранено и не выбрано одной операцией.")
                }
                report.checks.append("wizard: save-and-select persists connection and returns to task")
                try await press("Изменить подключение Whisper · локально", panel: panel)
                guard await waitUntil({
                    if case .connectionFlow(.editor(let record, nil, false)) = pages.page { return record.adapter == .whisperCLI }
                    return false
                }) else { throw CallError("Шестерёнка не открыла настройки Whisper.") }
                try await press("Сохранить", panel: panel)
                guard await waitUntil({ pages.page == ModelTask.dictation.page }),
                      try ModelConnectionsStore.read(defaults: defaults).bindings["dictation"] == assigned else {
                    throw CallError("Редактирование изменило назначение или потеряло исходный экран.")
                }
                report.checks.append("editor: gear saves and returns without changing assignment")
                try await navigate("Назад", to: .models)
                try await navigate("Перевод речи", to: .speechModel)
                try await navigate("Подключить новую", to: .connectionFlow(.kind(.cloud, .speech)))
                try await navigate("Soniox", to: .connectionFlow(.provider(.key(.soniox, nil), .speech)))
                try await navigate("Назад", to: .connectionFlow(.kind(.cloud, .speech)))
                try await navigate("Назад", to: .speechModel)
                try await navigate("Назад", to: .models)
                try await navigate("Субтитры звонка", to: .captionSource)
                try await navigate("Назад", to: .models)
                try await navigate("Записи встреч", to: ModelTask.meetings.page)
                try await navigate("Язык и участники встречи", to: .meetingTranscription)
                try await navigate("Назад", to: ModelTask.meetings.page)
                try await navigate("Разделение голосов", to: ModelTask.diarization.page)
                try await navigate("Назад", to: ModelTask.meetings.page)
                try await navigate("Назад", to: .models)
                try await navigate("Назад", to: .home)
                try await navigate("Горячие клавиши", to: .shortcuts)
                try await navigate("Назад", to: .home)
                try await navigate("Готовность к звонку", to: .diagnosticReadiness)
                try await navigate("Назад", to: .home)
            } catch { report.stageErrors.append("navigation — " + error.localizedDescription) }

            if ProcessInfo.processInfo.environment["VOICE_LAB_NAVIGATION_ONLY"] == "1" {
                report.status = report.stageErrors.isEmpty ? "passed" : "failed"
                report.error = report.stageErrors.isEmpty ? nil : report.stageErrors.joined(separator: "\n")
                try writeReport()
                return report.stageErrors.isEmpty ? 0 : 1
            }

            let surface = OrbSurface(expanded: true, defaults: defaults)
            let screen = CGRect(x: 0, y: 0, width: 1280, height: 800)
            let placement = surface.arrange(at: CGPoint(x: 640, y: 400), in: screen)
            surface.placement = placement
            surface.panelFrame = placement.bounds.intersection(screen)
            let legacyOpaque = panel.isOpaque, legacyBackground = panel.backgroundColor, legacyShadow = panel.hasShadow
            let remote = NSHostingView(rootView: StudioSnapshots.hoverFixture(vm: vm, navigation: navigation,
                                                                              shortcuts: shortcuts, surface: surface))
            remote.frame = CGRect(origin: .zero, size: surface.panelFrame.size)
            panel.setContentSize(remote.frame.size)
            panel.contentView = remote
            let legacySizingOptions = remote.sizingOptions
            func sweep() async throws -> Cadence {
                var layout: [Double] = [], intervals: [Double] = []
                var previous = ProcessInfo.processInfo.systemUptime
                for index in 0..<45 {
                    let control = RadialMenuLayout.controls[index % RadialMenuLayout.controls.count]
                    guard let point = placement.symbols[control], placement.control(at: point) == control else {
                        throw CallError("Сектор не совпадает с положением символа " + control.rawValue)
                    }
                    let start = ProcessInfo.processInfo.systemUptime
                    if index > 0 { intervals.append((start - previous) * 1000) }
                    previous = start
                    surface.trackPointer(inMenu: false, sector: control, now: start, debounce: false)
                    remote.layoutSubtreeIfNeeded()
                    remote.displayIfNeeded()
                    guard surface.preview == control else { throw CallError("Потеряно наведение на " + control.rawValue) }
                    layout.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    try await Task.sleep(for: .milliseconds(16))
                }
                func p95(_ samples: [Double]) -> Double { samples.sorted()[Int(ceil(Double(samples.count) * 0.95)) - 1] }
                return Cadence(layoutP95Ms: p95(layout), updateIntervalP95Ms: p95(intervals),
                               longestIntervalMs: intervals.max() ?? 0, intervalsOver33Ms: intervals.filter { $0 > 33 }.count)
            }
            // Preserve the earlier forced-layout/display measurement exactly,
            // but distinguish it from natural hover event cadence. The old
            // relative sleep adds render work to every 16 ms interval.
            func scheduledSweep() async throws -> ScheduledCadence {
                NativeUISmoke.collectingTargets = false
                _ = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
                // Match the production transparent, fixed-size FirstClickHost.
                // Its disabled sizing options avoid asking SwiftUI to measure
                // intrinsic/ideal sizes during each animating glass frame.
                remote.sizingOptions = []
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hasShadow = false
                surface.preview = nil
                surface.hovered = nil
                // Let the previous forced-display trial finish animating so
                // the scheduled test starts from the same settled wheel.
                try await Task.sleep(for: .milliseconds(350))
                let clock = ContinuousClock()
                let step: Duration = .milliseconds(16)
                var deadline = clock.now
                var previousStart: ContinuousClock.Instant?
                var intervals: [Double] = [], mutations: [Double] = [], lateness: [Double] = []
                var missed = 0
                var materialized = 0
                let commits = surface.$preview.dropFirst().removeDuplicates().sink { value in
                    if value != nil { materialized += 1 }
                }
                defer { commits.cancel() }
                func ms(_ duration: Duration) -> Double {
                    let parts = duration.components
                    return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1_000_000_000_000_000
                }
                func p95(_ values: [Double]) -> Double { values.sorted()[Int(ceil(Double(values.count) * 0.95)) - 1] }
                for index in 0..<45 {
                    try await clock.sleep(until: deadline, tolerance: .milliseconds(1))
                    let start = clock.now
                    if let previousStart { intervals.append(ms(previousStart.duration(to: start))) }
                    previousStart = start
                    lateness.append(max(0, ms(deadline.duration(to: start))))
                    let control = RadialMenuLayout.controls[index % RadialMenuLayout.controls.count]
                    guard let point = placement.symbols[control], placement.control(at: point) == control else {
                        throw CallError("Сектор не совпадает с положением символа " + control.rawValue)
                    }
                    // Production updates the highlighted wedge and preview for
                    // the same pointer sample. Don't synchronously force AX or
                    // display work into this synthetic pointer callback.
                    if surface.hovered != control { surface.hovered = control }
                    surface.trackPointer(inMenu: false, sector: control, now: ProcessInfo.processInfo.systemUptime)
                    guard surface.hovered == control else {
                        throw CallError("Потеряна немедленная подсветка сектора " + control.rawValue)
                    }
                    if index == 0, surface.preview != control {
                        throw CallError("Первое наведение не открыло превью " + control.rawValue)
                    }
                    mutations.append(ms(start.duration(to: clock.now)))
                    deadline = deadline.advanced(by: step)
                    // Count missed slots rather than issuing a burst of
                    // artificial catch-up events with near-zero intervals.
                    while deadline <= clock.now {
                        missed += 1
                        deadline = deadline.advanced(by: step)
                    }
                }
                // The final stationary pointer must materialize the desired
                // page; transient sweeps may coalesce their heavyweight ink.
                let expected = RadialMenuLayout.controls[44 % RadialMenuLayout.controls.count]
                guard await waitUntil({ surface.preview == expected && surface.pendingHoverPreview == nil }) else {
                    throw CallError("Устойчивое наведение не открыло " + expected.rawValue)
                }
                try await Task.sleep(for: .milliseconds(350))
                return ScheduledCadence(targetIntervalMs: 16,
                    updateIntervalP95Ms: p95(intervals), eventMutationP95Ms: p95(mutations),
                    dispatchLatenessP95Ms: p95(lateness), longestIntervalMs: intervals.max() ?? 0,
                    intervalsOver33Ms: intervals.filter { $0 > 33 }.count, missedFrameSlots: missed,
                    selections: mutations.count, materializedPreviews: materialized, settledPreview: expected.rawValue)
            }
            report.hoverBaseline = try await sweep()
            report.scheduledHoverBaseline = try await scheduledSweep()
            try writeReport()
            let incoming = Flow(rendersAudio: false), outgoing = Flow(rendersAudio: false)
            let first = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingNewest(64))
            let second = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingNewest(64))
            incoming.startLocal(first.stream, passthrough: false)
            outgoing.startLocal(second.stream, passthrough: false)
            let feed = Task.detached { () -> Int in
                let pcm = AudioCodec.encode((0..<480).map { Float(0.1 * sin(Double($0) * 0.1)) })
                var count = 0
                while !Task.isCancelled {
                    first.continuation.yield(CapturedPCM(data: pcm))
                    second.continuation.yield(CapturedPCM(data: pcm))
                    count += 1
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return count
            }
            let heartbeat = Task { @MainActor in
                while !Task.isCancelled {
                    vm.publishFlowSample(incoming: incoming, outgoing: outgoing)
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            defer {
                heartbeat.cancel(); feed.cancel(); incoming.close(); outgoing.close()
                first.continuation.finish(); second.continuation.finish()
            }
            // Repeat legacy instrumentation for the apples-to-apples result;
            // then remove it again for normal run-loop scheduling.
            NativeUISmoke.collectingTargets = true
            _ = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            remote.sizingOptions = legacySizingOptions
            panel.isOpaque = legacyOpaque
            panel.backgroundColor = legacyBackground
            panel.hasShadow = legacyShadow
            surface.hovered = nil
            report.hoverWithDuplexPCM = try await sweep()
            let observedBefore = [incoming.snapshot().telemetry.voiceSeconds, outgoing.snapshot().telemetry.voiceSeconds]
            report.scheduledHoverWithDuplexPCM = try await scheduledSweep()
            let observedAfter = [incoming.snapshot().telemetry.voiceSeconds, outgoing.snapshot().telemetry.voiceSeconds]
            report.audioObservedSecondsPerDirection = observedAfter
            // A level snapshot intentionally returns zero after 800 ms of
            // idle/cancel. Monotonic decoded PCM evidence must advance while
            // the feeder is still live through the scheduled hover trial.
            guard !incoming.isClosed, !outgoing.isClosed,
                  zip(observedBefore,observedAfter).allSatisfy({ $0.1 > $0.0 }) else {
                throw CallError("Дуплексная тестовая нагрузка не дошла до обоих аудиопотоков во время наведения.")
            }
            feed.cancel()
            report.audioPacketsPerDirection = await feed.value
            report.checks.append("180 пересечений секторов: принудительный render и естественный график, включая два локальных потока PCM 24 кГц")
            guard report.stageErrors.isEmpty else { throw CallError(report.stageErrors.joined(separator: "\n")) }
            report.status = "passed"
            try writeReport()
            print("UI smoke PASS: " + output.path)
            return 0
        } catch {
            report.error = error.localizedDescription
            report.status = "failed"
            try? writeReport()
            FileHandle.standardError.write(Data(("UI smoke: " + error.localizedDescription + "\n").utf8))
            return hasWindowServer ? 1 : 69
        }
    }

    private static func waitUntil(_ predicate: () -> Bool) async -> Bool {
        for _ in 0..<45 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    private static func buttons(in panel: NSPanel) -> [(NSAccessibilityProtocol, String)] {
        // NSHostingView exports SwiftUI controls as virtual accessibility elements.
        // Walk both the native view tree and exposed AX children and deduplicate.
        var queue: [AnyObject] = [panel]
        var seen = Set<ObjectIdentifier>()
        var hits: [(NSAccessibilityProtocol, String)] = []
        while let entry = queue.popLast() {
            guard seen.insert(ObjectIdentifier(entry)).inserted else { continue }
            if let view = entry as? NSView { queue.append(contentsOf: view.subviews) }
            if let window = entry as? NSWindow, let content = window.contentView { queue.append(content) }
            guard let ax = entry as? NSAccessibilityProtocol else { continue }
            if ax.accessibilityRole() == .button, ax.isAccessibilityEnabled() {
                let name = ax.accessibilityLabel() ?? ax.accessibilityTitle() ?? ""
                hits.append((ax, name))
            }
            queue.append(contentsOf: (ax.accessibilityChildren() ?? []).map { $0 as AnyObject })
        }
        return hits
    }

    private static func press(_ name: String, panel: NSPanel) async throws {
        try await Task.sleep(for: .milliseconds(220))
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        let names = SmokeButtonMarker.registry.allObjects
        if let target = names.first(where: { $0.name == name && $0.window === panel && !$0.isHiddenOrHasHiddenAncestor }) {
            target.scrollToVisible(target.bounds)
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        // Query from another process, as the attached-settings fixture does.
        // SwiftUI can drop its in-process virtual AX children after a state change.
        let snapshot = try await externalAccessibility()
        if let label = snapshot.rows.first(where: { $0.role == "AXButton" &&
            ($0.label == L10n.text(name) || $0.label.hasPrefix(L10n.text(name) + ",")) })?.label {
            let result = try await externalAccessibility(pressLabel: label)
            guard result.trusted, result.pressStatus == AXError.success.rawValue else {
                throw CallError("Системный AX не принял нажатие «" + name + "».")
            }
            return
        }
        // SwiftUI exports native AX actions. Posting mouse events to this
        // nonactivating fixture window can leave a valid control untouched.
        if let control = buttons(in: panel).first(where: { $0.1 == name || $0.1.hasPrefix(name + ",") })?.0,
           control.accessibilityPerformPress() { return }
        if let target = names.first(where: { $0.name == name && $0.window === panel && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty }) {
            let location = target.convert(CGPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
            guard let owner = panel.contentView, owner.hitTest(owner.convert(location, from: nil)) != nil else {
                throw CallError("Контрол «" + name + "» не прошёл hitTest.")
            }
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0) else {
                    throw CallError("Не удалось создать событие тестового окна.")
                }
                NSApp.postEvent(event, atStart: false)
            }
            return
        }
        var control: NSAccessibilityProtocol?
        let found = await waitUntil {
            panel.contentView?.layoutSubtreeIfNeeded()
            control = buttons(in: panel).first { $0.1 == name || $0.1.hasPrefix(name + ",") }?.0
            return control != nil
        }
        guard found, let control else {
            let actual = buttons(in: panel).map(\.1).filter { !$0.isEmpty }.joined(separator: ", ")
            throw CallError("Кнопка «" + name + "» отсутствует в AX-дереве. Видны " + actual)
        }
        guard control.accessibilityFrame().width > 0, control.accessibilityFrame().height > 0,
              control.accessibilityPerformPress() else {
            throw CallError("Кнопка «" + name + "» не приняла нативное нажатие.")
        }
    }

    private struct ExternalAXSnapshot: Decodable, Sendable {
        struct Row: Decodable, Sendable { let role: String; let label: String }
        let trusted: Bool
        let rows: [Row]
        let pressStatus: Int32?
    }
    private static func externalAccessibility(pressLabel: String? = nil) async throws -> ExternalAXSnapshot {
        let executable = Bundle.main.executableURL!
        let pid = getpid()
        return try await Task.detached {
            let process = Process(); let output = Pipe()
            process.executableURL = executable
            process.arguments = ["--v2-orb-ax", String(pid)] + (pressLabel.map { [$0] } ?? [])
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CallError("Внешняя проверка AX завершилась с ошибкой.") }
            return try JSONDecoder().decode(ExternalAXSnapshot.self, from: data)
        }.value
    }

    private static func verifyImage(_ file: URL) throws {
        let bytes = try Data(contentsOf: file)
        guard let image = NSBitmapImageRep(data: bytes), image.pixelsWide > 30, image.pixelsHigh > 30 else {
            throw CallError("Не читается нативный снимок " + file.lastPathComponent)
        }
        var intensities: [Double] = []
        for y in stride(from: 0, to: image.pixelsHigh, by: max(1, image.pixelsHigh / 40)) {
            for x in stride(from: 0, to: image.pixelsWide, by: max(1, image.pixelsWide / 40)) {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.1 else { continue }
                intensities.append(Double(color.redComponent + color.greenComponent + color.blueComponent) / 3)
            }
        }
        guard let low = intensities.min(), let high = intensities.max(), high - low > 0.05 else {
            throw CallError("Пустая или однотонная отрисовка " + file.lastPathComponent)
        }
    }
}


/// The fixture measures the actual laid-out button and delivers AppKit events
/// to its own window. The view is omitted in the shipping app's normal path.
@MainActor
private final class SmokeButtonMarker: NSView {
    static let registry = NSHashTable<SmokeButtonMarker>.weakObjects()
    var name = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
private struct SmokeButtonGeometry: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> SmokeButtonMarker {
        let view = SmokeButtonMarker()
        SmokeButtonMarker.registry.add(view)
        return view
    }
    func updateNSView(_ nsView: SmokeButtonMarker, context: Context) { nsView.name = name }
}
extension View {
    @ViewBuilder @MainActor func uiSmokeTarget(_ name: String) -> some View {
        if NativeUISmoke.collectingTargets {
            self.background { SmokeButtonGeometry(name: name).allowsHitTesting(false).accessibilityHidden(true) }
        } else { self }
    }
}
