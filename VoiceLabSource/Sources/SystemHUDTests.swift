import AppKit

@MainActor private final class HUDRecordingFixtureInputs: RecordingInputs {
    let passive = OriginalRecordingInputs()
    var incoming: AsyncStream<CapturedPCM>.Continuation?
    var outgoing: AsyncStream<CapturedPCM>.Continuation?
    var starts = 0
    var stops = 0
    func start(source: Source, mic: Device, writer: SessionRecording) throws {
        starts += 1
        incoming = passive.channel(.incoming, writer: writer)
        outgoing = passive.channel(.outgoing, writer: writer)
    }
    func replaceIncoming(source: Source, writer: SessionRecording) throws {}
    func refreshIncoming(for source: Source) {}
    func updateMicrophone(_ mic: Device?, writer: SessionRecording) {}
    func packet(_ byte: UInt8) { incoming?.yield(CapturedPCM(data: Data([byte, 0]))); outgoing?.yield(CapturedPCM(data: Data([0, byte]))) }
    func stop() { stops += 1; passive.stop(); incoming = nil; outgoing = nil }
}

@MainActor enum SystemHUDTests {
    static func run() {
        func check(_ ok: Bool, _ name: String) { SelfTests.assert(ok, "system HUD: " + name) }
        var store = SystemHUDStore()
        let connection = SystemHUDItem(kind: .connection, title: "Connected", subtitle: "RU ⇄ EN · Device")
        store.show(connection, now: 0)
        store.show(.init(kind: .recording, title: "Recording", subtitle: ""), now: 0)
        var updated = connection; updated.subtitle = "RU ⇄ DE · Other device"
        store.show(updated, now: 2)
        check(store.entries.count == 2 && store.entries[0].item == updated, "same kind updates in place")
        store.expire(now: 3)
        check(store.entries.count == 1 && store.entries[0].deadline == 5, "last repeated event owns three-second deadline")
        store.expire(now: 5)
        check(store.entries.isEmpty, "ordinary HUD expires at three seconds")
        store.show(.init(kind: .volume, title: "Volume", subtitle: ""), now: 0)
        store.show(.init(kind: .volume, title: "Volume", subtitle: "New"), now: 1)
        store.expire(now: 2.19)
        check(store.entries.count == 1, "volume survives until 1.2 seconds after last adjustment")
        store.expire(now: 2.2)
        check(store.entries.isEmpty, "volume expires at 1.2 seconds")
        store.show(.init(kind: .alert, title: "Problem", subtitle: "", persistent: true), now: 0)
        store.show(connection, now: 0)
        store.show(.init(kind: .recording, title: "Recording", subtitle: ""), now: 0)
        store.show(.init(kind: .language, title: "Language", subtitle: ""), now: 0)
        check(store.entries.count == 3 && store.entries.first?.item.kind == .alert, "three-HUD cap retains unresolved alert")
        store.expire(now: 100)
        check(store.entries.count == 1 && store.entries.first?.deadline == nil, "alert persists beyond ordinary deadlines")
        store.dismiss(.alert)
        check(store.entries.isEmpty, "resolved alert explicitly dismisses")
        placement()
        if NativeUISmoke.hasWindowServer {
            geometry()
            productionCopy()
        } else {
            print("SKIP: HUD view geometry and SF Symbols require WindowServer")
        }
        check(!TranslationDropSound.enabled(NSNumber(value: false)) && TranslationDropSound.enabled(NSNumber(value: true)) && TranslationDropSound.enabled(nil), "interface sound preference respects disabled and absent values")
        soundPreferences()
        for resource in ["drop-on", "drop-off"] {
            check(Bundle.main.url(forResource: resource, withExtension: "wav").flatMap { try? Data(contentsOf: $0) }.map { $0.count > 44 && $0.prefix(4) == Data("RIFF".utf8) } == true, "bundled " + resource + " is a WAV")
        }
        let source = Source(id: 8001, name: "Synthetic Zoom", bundle: "us.zoom.xos")
        var detector = MeetingTracker()
        let active = MeetingSignal(source: source, input: true, output: true)
        check(detector.update([active], now: 0) == nil && detector.update([active], now: 2) == nil && detector.update([active], now: 4) == source, "detected call debounces before connection")
        var ending = MeetingEndTracker(startedAutomatically: true)
        check(!ending.observe(activity: .inactive, now: 0) && !ending.observe(activity: .unknown, now: 44) && !ending.observe(activity: .inactive, now: 60), "unknown HAL result resets proof of continuous inactivity")
        _ = ending.observe(activity: .active, now: 100)
        var endedEarly = false
        for second in 120..<165 { endedEarly = ending.observe(activity: .inactive, now: Double(second)) || endedEarly }
        check(!endedEarly && ending.observe(activity: .inactive, now: 165), "mute/rejoin resets timer; 45 observed inactive seconds end automatic call")
        check(MeetingSignal(source: source, input: false, output: true, participation: .active).activity == .active && MeetingSignal(source: source, input: true, output: false).activity == .active, "muted call controls or microphone usage protect an existing call")
        check(MeetingSignal(source: source, input: false, output: false, observed: false).activity == .unknown, "unobserved process is not inactive")
        detector.suppress(source)
        for seconds in stride(from: 6, through: 40, by: 2) { _ = detector.update([], now: Double(seconds)) }
        _ = detector.update([active], now: 42); _ = detector.update([active], now: 44)
        check(detector.update([active], now: 46) == nil, "unknown observations cannot undo a manual stop")
        var events = ActivityEventTracker(initial: ActivitySnapshot())
        let id = UUID()
        var connected = ActivitySnapshot(state: ActivityState(.init(active: true, recording: true)), connection: .init(sessionID: id, sourceName: source.name, myLanguage: "ru", peerLanguage: "de", outputDevice: "Synthetic Headphones"))
        let first = events.update(connected)
        check(first.contains(.connected(connected.connection!)) && first.contains(.recordingStarted(sessionID: id)), "connected call reports actual languages/device and recording")
        check(events.update(connected).isEmpty, "unchanged connected snapshot does not repeat HUD or sound")
        connected.state = ActivityState(); connected.connection = nil
        check(events.update(connected).filter { $0.kind == .callEnded } == [.callEnded(sessionID: id)], "detected/connected/ended sequence emits one end")
    }

    static func geometry() {
        func check(_ ok: Bool, _ name: String) { SelfTests.assert(ok, "system HUD geometry: " + name) }
        func near(_ a: CGFloat, _ b: CGFloat, _ tolerance: CGFloat = 0.01) -> Bool { abs(a - b) <= tolerance }
        let ordinary = SystemHUDItem(kind: .connection, title: "Подключено", subtitle: "RU ⇄ EN")
        let volume = SystemHUDItem.ownVolume(0.5, device: "MacBook Pro")
        for (item, expected, radius) in [(ordinary, NSSize(width: 272.5, height: 52), CGFloat(25.5)), (volume, NSSize(width: 292, height: 64), CGFloat(24))] {
            let view = SystemHUDView(item: item), capsule = view.capsule
            check(capsule.size == expected && view.profile.cornerRadius == radius, "visible capsule and continuous corner match the 2× reference for " + item.kind.rawValue)
            check(view.bounds.width == view.bounds.width.rounded() && capsule.maxX == view.bounds.maxX - 4,
                  "window uses integral points while reference capsule keeps exact size and right inset")
            check(view.outline == SystemHUDMetrics.shape(capsule, radius: radius), "one outline feeds glass, rim and hit-test: " + item.kind.rawValue)
            var agree = true
            for gx in 0...24 { for gy in 0...12 {
                let point = NSPoint(x: view.bounds.width * CGFloat(gx) / 24, y: view.bounds.height * CGFloat(gy) / 12)
                agree = agree && (view.shapeContains(point) == view.outline.contains(point)) && ((view.hitTest(point) != nil) == view.outline.contains(point))
            } }
            check(agree, "hit mask equals the drawn outline on a 25×13 grid: " + item.kind.rawValue)
            check(view.shapeContains(NSPoint(x: capsule.midX, y: capsule.midY)) && view.shapeContains(NSPoint(x: capsule.minX + 0.5, y: capsule.midY)),
                  "capsule centre and straight edge accept press")
            check(!view.shapeContains(capsule.origin) && !view.shapeContains(NSPoint(x: 2, y: capsule.midY)), "rounded corner and transparent margin reject press")
        }
        let volumeView = SystemHUDView(item: volume), box = volumeView.capsule
        let corner = NSPoint(x: box.minX + 8, y: box.minY + 9)
        check(volumeView.shapeContains(corner) && !SystemHUDView.contains(corner, in: box),
              "volume uses the 24 pt squircle, not a height/2 capsule mask")
        let volumeBounds = NSRect(origin: .zero, size: SystemHUDMetrics.panelSize(for: volume))
        let bar = SystemHUDView.volumeBar(in: volumeBounds, value: 0.5)
        check(bar.track.size == NSSize(width: 222.5, height: 4) && bar.fill.width == 111.25,
              "volume track matches the 445×8px system reference and level remains proportional")
        check(near(bar.track.minX - box.minX, 30.5) && near(box.maxX - bar.track.maxX, 39) && near(box.maxY - bar.track.midY, 41),
              "volume track sits at the measured reference insets of the drawn capsule")
        let ticks = SystemHUDView.volumeTicks(track: bar.track)
        check(ticks.count == 17 && near(ticks[0].x, bar.track.minX + 5, 0.25) && near(ticks[16].x, bar.track.maxX - 5, 0.25) && near(ticks[8].x, bar.track.midX, 0.25)
              && ticks.allSatisfy { near($0.y, bar.track.midY - 6) && ($0.x * 2).rounded() == $0.x * 2 },
              "17 pixel-snapped step dots span the track 5 pt inside each end, 6 pt below")
        check(SystemHUDView.volumeBar(in: volumeBounds, value: 0).fill.isEmpty, "zero volume draws an empty bar")
        let reference = HUDUISmoke.referenceFixtures[0].1
        let refView = SystemHUDView(item: reference), refLayout = refView.contentLayout, refBox = refView.capsule
        check(near(refBox.maxY - refLayout.titleBaseline, 23) && near(refBox.maxY - refLayout.subtitleBaseline, 38),
              "title/subtitle baselines at the measured 23/38 pt")
        check(near(refLayout.title.minX - refBox.minX, 56) && near(refLayout.subtitle.minX, refLayout.title.minX),
              "approved C copy shares one leading edge, with room for the contextual icon")
        check(near(refLayout.progress.midX, refBox.maxX - 26.1) && near(refLayout.progress.midY, refBox.midY) && near(refLayout.progress.width, 36.5),
              "progress ring centre and diameter match the reference")
        check(near(refLayout.icon.midX, refBox.minX + 29.5) && near(refLayout.icon.midY, refBox.midY), "icon centre matches the reference")
        let partial = SystemHUDItem(kind: .callEnd, title: "Разбор не выполнен", subtitle: "Нет обработчика", button: "Повторить")
        for item in [ordinary, partial, reference,
                     .init(kind: .alert, title: "Другой микрофон", subtitle: "Выбери виртуальный", button: "Открыть настройки"),
                     .init(kind: .language, title: "Язык перевода", subtitle: "RU ⇄ DE", symbol: "globe", trailingSymbol: "headphones"),
                     .init(kind: .callEnd, title: "Звонок записан · 12 мин", subtitle: "Готовим текст и разбор", progress: 0.5, showsProgress: true)] {
            let view = SystemHUDView(item: item), layout = view.contentLayout, box = view.capsule
            let trailing = item.button != nil ? layout.button : item.showsProgress ? layout.progress : layout.trailing
            check([layout.icon, layout.title, layout.subtitle].allSatisfy(box.contains), "content is inside compact capsule: " + item.title)
            check(layout.title.minY >= layout.subtitle.maxY && layout.title.minX >= layout.icon.maxX && layout.subtitle.minX >= layout.icon.maxX,
                  "title/subtitle/icon do not overlap: " + item.title)
            if item.button != nil || item.showsProgress || item.trailingSymbol != nil {
                check(box.contains(trailing) && max(layout.title.maxX, layout.subtitle.maxX) < trailing.minX, "text leaves space for trailing action/progress/symbol")
            }
            if item.button != nil {
                let chevron = SystemHUDContentLayout.symbolSize("chevron.right", pointSize: SystemHUDProfile.actionPointSize, weight: .medium)
                check(chevron.width <= layout.button.width && chevron.height <= layout.button.height
                      && near(layout.button.midX, box.maxX - SystemHUDProfile.actionCenterInset),
                      "small chevron fits without a separate labelled button")
            }
            check(layout.titleFits && layout.subtitleFits, "text fits at the system 12 pt size without truncation: " + item.title)
            check(view.accessibilityLabel() == item.title + ". " + item.subtitle, "full text remains available to accessibility")
        }
        let long = SystemHUDView(item: .init(kind: .connection, title: String(repeating: "Очень длинный заголовок ", count: 4), subtitle: "RU ⇄ EN"))
        check(!long.contentLayout.titleFits && long.contentLayout.titleSize == 12 && long.contentLayout.title.maxX <= long.capsule.maxX,
              "overlong text keeps the system font size and is clipped inside the capsule")
    }

    static func placement() {
        func check(_ ok: Bool, _ name: String) { SelfTests.assert(ok, "system HUD placement: " + name) }
        let screen = NSRect(x: -1512, y: 600, width: 1512, height: 982)
        let visible = NSRect(x: -1440, y: 600, width: 1440, height: 944)
        let layout = SystemHUDPlacement(screen: screen, visible: visible, safeAreaTop: 38)
        var top = layout.top
        var frames: [NSRect] = []
        for item in [HUDUISmoke.fixtures[0].1, .ownVolume(0.5, device: "MacBook Pro"), .recordingStarted] {
            let frame = layout.frame(for: item, top: top)
            let capsule = SystemHUDMetrics.capsule(in: NSRect(origin: .zero, size: frame.size), for: item)
                .offsetBy(dx: frame.minX, dy: frame.minY)
            check(abs(capsule.midX - screen.midX) <= 0.25, "mixed widths centre on physical display despite left Dock")
            check(screen.contains(frame) && frame.maxY < screen.maxY - 38, "HUD stays below notch on offset secondary display")
            let concealed = layout.concealedFrame(for: frame)
            check(concealed.minY >= screen.maxY && concealed.minX == frame.minX && concealed.size == frame.size,
                  "entry and exit are vertical from above screen, retaining capsule size")
            frames.append(frame); top = frame.minY - 4
        }
        check(frames[0].minY > frames[1].maxY && frames[1].minY > frames[2].maxY, "mixed-size centred stack has clear gaps")
        for centre: CGFloat in [-756.5, -756, 755.5, 756] {
            let notch = SystemHUDPlacement(screen: screen, visible: visible, safeAreaTop: 38, notchCenterX: centre)
            let centres = [HUDUISmoke.fixtures[0].1, .ownVolume(0.5, device: "MacBook Pro")].map { item -> CGFloat in
                let frame = notch.frame(for: item, top: notch.top)
                check(frame.minX == frame.minX.rounded(), "window origin is integral before native frame animation")
                return frame.minX + SystemHUDMetrics.capsule(in: NSRect(origin: .zero, size: frame.size), for: item).midX
            }
            check(abs(centres[0] - centres[1]) <= 0.25 && centres.allSatisfy { abs($0 - centre) <= 0.5 },
                  "mixed native windows align on positive and negative display coordinates: \(centre)")
        }
        let autoHiddenMenu = SystemHUDPlacement(screen: screen, visible: screen, safeAreaTop: 38)
        check(autoHiddenMenu.top < screen.maxY - 38, "auto-hidden menu bar does not move HUD into camera housing")
        let plain = SystemHUDPlacement(screen: screen, visible: visible, safeAreaTop: 0)
        check(plain.top < visible.maxY, "display without notch uses the same top-centre presentation below menu bar")
    }

    static func productionCopy() {
        func check(_ ok: Bool, _ name: String) { SelfTests.assert(ok, "system HUD production copy: " + name) }
        var items = [SystemHUDItem.recordingStarted, .recordingSkipped]
        check(SystemHUDItem.attention(.none) == nil, "no attention produces no warning")
        for reason in ActivityState.Reason.allCases {
            let error = [.incomingFailed, .outgoingFailed, .sharedLoopbackBlocked].contains(reason)
            let state: ActivityState.Attention = error ? .error(reason: reason, message: reason.message) : .needsAction(reason: reason, target: reason.target)
            guard let item = SystemHUDItem.attention(state) else { check(false, "missing " + reason.rawValue); continue }
            items.append(item)
            let view = SystemHUDView(item: item)
            check(item.kind == .alert && item.persistent && item.button == "Открыть настройки" && item.tone == (error ? .error : .warning), "existing severity and settings action retained: " + reason.rawValue)
            check(NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil) != nil
                  && item.symbol != "exclamationmark.triangle.fill" && item.symbol != "xmark.circle.fill",
                  "contextual symbol exists without a generic alarm badge: " + reason.rawValue)
            check(view.accessibilityLabel() == item.title + ". " + item.subtitle && view.accessibilityHelp() == state.message,
                  "compact label and exact complete help: " + reason.rawValue)
        }
        for reason in [ActivityState.Reason.incomingFailed, .outgoingFailed] {
            let original = "Provider returned an arbitrary detailed error. " + String(repeating: "Подробности без догадки о причине. ", count: 12)
            guard let item = SystemHUDItem.attention(.error(reason: reason, message: original)) else { check(false, "missing custom error"); continue }
            check(SystemHUDView(item: item).accessibilityHelp() == CallFailurePresentation.userMessage(original), "provider error help uses the same actionable copy as the visible notification: " + reason.rawValue)
        }
        items += HUDUISmoke.fixtures.filter { $0.0 != "long-text" }.map(\.1)
        items.append(.init(kind: .recording, title: "Запись остановлена", subtitle: "Не перенесена в Корзину", symbol: "exclamationmark", tone: .error))
        items.append(.init(kind: .callEnd, title: "Запись сохранена частично", subtitle: "Проверь дорожки звонка", symbol: "doc.text", tone: .warning))
        items.append(.init(kind: .callEnd, title: "Звонок записан · 120 мин", subtitle: "Запись готова к обработке", symbol: "doc.text", tone: .success))
        for item in items {
            let layout = SystemHUDView(item: item).contentLayout
            check(layout.titleFits && layout.subtitleFits && layout.titleSize == 12 && layout.subtitleSize == 12,
                  "important production text fits at 12 pt without truncation: " + item.title)
        }
    }

    static func soundPreferences() {
        func check(_ ok: Bool, _ name: String) { SelfTests.assert(ok, "interface sound preference: " + name) }
        var requests: [(key: CFString, domain: CFString, user: CFString, host: CFString)] = []
        func read(currentHost: NSNumber?, anyHost: NSNumber?) -> Bool {
            requests.removeAll()
            return TranslationDropSound.readInterfacesEnabled { key, domain, user, host in
                requests.append((key, domain, user, host))
                // Behave like CFPreferences: the UserDefaults spelling is not its global-domain constant.
                guard CFEqual(domain, kCFPreferencesAnyApplication) else { return nil }
                return CFEqual(host, kCFPreferencesCurrentHost) ? currentHost : anyHost
            }
        }
        check(!read(currentHost: false, anyHost: true), "current-host disabled setting suppresses sound")
        check(requests.count == 1 && requests.allSatisfy {
            CFEqual($0.key, "com.apple.sound.uiaudio.enabled" as CFString)
                && CFEqual($0.domain, kCFPreferencesAnyApplication)
                && CFEqual($0.user, kCFPreferencesCurrentUser)
                && CFEqual($0.host, kCFPreferencesCurrentHost)
        }, "production lookup uses the CF global domain and stops at a present false value")
        check(!read(currentHost: nil, anyHost: false), "any-host disabled setting suppresses sound when host override is absent")
        check(requests.count == 2 && CFEqual(requests[0].host, kCFPreferencesCurrentHost)
            && CFEqual(requests[1].host, kCFPreferencesAnyHost)
            && requests.allSatisfy { CFEqual($0.domain, kCFPreferencesAnyApplication) && CFEqual($0.user, kCFPreferencesCurrentUser) },
            "fallback reads the same global domain for the current user in host order")
        check(read(currentHost: true, anyHost: false) && requests.count == 1, "current-host enabled setting takes precedence")
        check(read(currentHost: nil, anyHost: true), "any-host enabled setting is honored")
        check(read(currentHost: nil, anyHost: nil) && requests.count == 2, "absent system setting keeps the default enabled")
        let key = "com.apple.sound.uiaudio.enabled" as CFString
        let actual = CFPreferencesCopyValue(key, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            ?? CFPreferencesCopyValue(key, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        check(TranslationDropSound.interfacesEnabled == TranslationDropSound.enabled(actual), "live getter matches a read-only CFPreferences global-domain lookup")
    }

    static func recording() async {
        await failedTranscriptExpires()
        func check(_ ok: Bool, _ name: String) { SelfTests.assert(ok, "automatic recording: " + name) }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("voicelab-hud-recording-" + UUID().uuidString)
        let suite = "local.voicelab.qa.hud." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { check(false, "isolated defaults created"); return }
        defer { defaults.removePersistentDomain(forName: suite); try? fm.removeItem(at: root) }
        defaults.set(["us.zoom.xos": ["OpenAI"]], forKey: "voiceLab.meetingGrants.v1")
        // Old switches must not silently disable built-in call behavior.
        defaults.set(false, forKey: "voiceLab.calls.automatic.v2")
        defaults.set(false, forKey: "autoReconnect")
        defaults.set(false, forKey: "languageCopilot")
        defaults.set(true, forKey: "manualMicrophone")
        let source = Source(id: 8002, name: "Synthetic Call", bundle: "qa.synthetic.call")
        let mic = Device(id: 400, uid: "qa-mic", name: "Synthetic microphone", input: 1, output: 0, transport: 0)
        let speaker = Device(id: 401, uid: "qa-speaker", name: "Synthetic speaker", input: 0, output: 2, transport: 0)
        let inputs = HUDRecordingFixtureInputs()
        var writers: [SessionRecording] = []
        var routing = CallRoutingDependencies()
        routing.presence = { _ in .present }; routing.listSources = { [source] }; routing.devices = { [mic, speaker] }
        routing.makeRecordingInputs = { inputs }
        routing.makeRecorder = { metadata in var synthetic = metadata; synthetic["source"] = "synthetic_fixture"; let writer = try SessionRecording(directory: root, metadata: synthetic); writers.append(writer); return writer }
        let vm = Interpreter(notebookReview: NotebookReview(archive: root.appendingPathComponent("review.json")), routing: routing, defaults: defaults)
        vm.microphoneAuthorization = { .authorized }
        func waitForPublishedRecording(_ directory: URL) async {
            // Durable writes can finish before the MainActor publishes the closed recording.
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            while vm.lastClosedRecording?.directory != directory && clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        vm.sources = [source]; vm.autoSource = false; vm.sourceID = source.id
        vm.devices = [mic, speaker]; vm.micUID = mic.uid; vm.speakerUID = speaker.uid
        vm.duplex = false; vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
        check(vm.recordingEnabled && !vm.automaticConsentAccepted && !vm.autoConnectGranted, "recording defaults on but legacy per-app grant cannot authorize v2")
        check(vm.autoReconnect && !vm.manualMicrophone,
              "legacy opt-outs cannot disable recovery or restore tap-only microphone mode")
        vm.acceptAutomaticCallConsent()
        check(vm.callConsentGranted && vm.autoConnectGranted && vm.credentialsReady && vm.readyBeforeConsent, "explicit unified consent permits original-only call without API keys")
        let restored = Interpreter(notebookReview: NotebookReview(archive: root.appendingPathComponent("unused.json")), defaults: defaults)
        check(restored.automaticConsentAccepted && restored.recordingEnabled && restored.autoConnectGranted, "unified consent persists across launches")
        check(restored.autoReconnect && !restored.manualMicrophone,
              "built-in call behavior survives relaunch with obsolete settings")
        restored.active = true
        check(restored.callTranslationGestureAvailable, "hold-to-translate needs no separate enabling switch")
        restored.active = false
        vm.pinSessionSource(source, automaticallyStarted: true); vm.active = true
        vm.startCallRecordingIfEnabled()
        check(vm.isRecording && inputs.starts == 1 && writers.count == 1, "production call boundary starts both passive originals automatically")
        guard let first = writers.first else { return }
        inputs.packet(1)
        // Existing caption pipeline retires while original readers remain owned by recording.
        let captions = Flow(rendersAudio: false, engine: .liveTechnical)
        vm.subtitlesEnabled = true
        vm.selectSubtitles(false); captions.close()
        inputs.packet(2)
        vm.selectModel(.liveTechnical, direction: .incoming)
        inputs.packet(3)
        check(vm.isRecording && inputs.starts == 1 && inputs.stops == 0 && vm.inEngine == .liveTechnical, "caption-off and model selection leave the same original readers running")
        vm.setRecordingEnabled(false)
        check(!vm.isRecording && vm.lastClosedRecording == nil && writers.count == 1, "global off pauses without publishing an unfinished call")
        inputs.packet(99)
        vm.setRecordingEnabled(true)
        inputs.packet(4)
        check(vm.isRecording && writers.count == 1 && inputs.starts == 2 && vm.lastClosedRecording == nil, "global off/on resumes original readers in the same call directory without handoff")
        vm.handleMeetingSignals([MeetingSignal(source: source, input: true, output: true)], now: 0)
        let releasedAudio = MeetingDetector.observeAudio([source], processes: [])
        for second in 2..<47 { vm.handleMeetingSignals(releasedAudio, now: Double(second)) }
        check(vm.active && vm.isRecording, "automatically connected recording waits through the end debounce")
        vm.handleMeetingSignals(releasedAudio, now: 47)
        check(!vm.active && !vm.isRecording && inputs.stops == 2, "automatic call end closes the actual passive original inputs")
        await vm.waitForShutdownWrites()
        await waitForPublishedRecording(first.directory)
        vm.manualLaunchSetupOpen = true // Observe the next call without opening real audio.
        vm.handleMeetingSignals(releasedAudio, now: 49)
        for second in [51, 53, 55] {
            vm.handleMeetingSignals([MeetingSignal(source: source, input: true, output: true)], now: Double(second))
        }
        check(vm.source == source && vm.autoMeetingStatus == "Обнаружен разговор в " + source.name + ".", "automatic completion rearms the next meeting in the same application immediately")
        vm.manualLaunchSetupOpen = false
        do {
            let incoming = try Data(contentsOf: first.directory.appendingPathComponent("incoming-original.wav"))
            let outgoing = try Data(contentsOf: first.directory.appendingPathComponent("outgoing-original.wav"))
            check(incoming.dropFirst(44) == Data([1,0,2,0,3,0,4,0]) && outgoing.dropFirst(44) == Data([0,1,0,2,0,3,0,4]), "both original WAVs contain uninterrupted ordered samples without translated audio")
            check(vm.lastClosedRecording?.directory == first.directory && vm.lastClosedRecording?.complete == true, "processing handoff publishes only finalized recording")
            check(vm.lastClosedRecording.flatMap { vm.transcriptHQ.jobs[$0.sessionID] } != nil, "closed recording creates an HQ job even when runtime configuration is unavailable")
            vm.pinSessionSource(source, automaticallyStarted: true); vm.active = true
            vm.startCallRecordingIfEnabled()
            check(vm.isRecording && writers.count == 2, "new call owns a separate recording directory")
            let discard = writers[1]
            inputs.packet(5)
            vm.setRecordingEnabled(false); vm.setRecordingEnabled(true)
            inputs.packet(6)
            check(writers.count == 2 && vm.lastClosedRecording?.directory == first.directory, "second call pause/resume retains one folder and no premature analysis handoff")
            let trashRoot = root.appendingPathComponent("synthetic-trash")
            try fm.createDirectory(at: trashRoot, withIntermediateDirectories: true)
            vm.discardCurrentCallRecording { folder in try FileManager.default.moveItem(at: folder, to: trashRoot.appendingPathComponent(folder.lastPathComponent)) }
            await vm.waitForRecordingDiscards()
            check(!vm.isRecording && !fm.fileExists(atPath: discard.directory.path) && fm.fileExists(atPath: first.directory.path), "skip moves only current recording and leaves previous call intact")
            check(fm.fileExists(atPath: trashRoot.appendingPathComponent(discard.directory.lastPathComponent).appendingPathComponent("manifest.json").path), "skip drains writer and preserves recoverable finalized folder in Trash adapter")
            check(vm.lastClosedRecording?.directory == first.directory, "discarded recording is never handed to analysis")
            vm.setRecordingEnabled(false); vm.setRecordingEnabled(true)
            check(!vm.isRecording && writers.count == 2, "global toggle cannot undo current-call skip")
            vm.pinSessionSource(source, automaticallyStarted: false)
            vm.startCallRecordingIfEnabled()
            check(vm.isRecording && writers.count == 3, "next call starts recording again after a per-call skip")
            vm.handleMeetingSignals([MeetingSignal(source: source, input: true, output: true)], now: 0)
            for second in 2...48 {
                vm.handleMeetingSignals([MeetingSignal(source: source, input: false, output: true, participation: .active)], now: Double(second))
            }
            check(vm.active && vm.isRecording, "muted call with witnessed controls retains the same recording")
            for second in 50..<95 {
                vm.handleMeetingSignals([MeetingSignal(source: source, input: false, output: true)], now: Double(second))
            }
            check(vm.active && vm.isRecording, "brief input release does not close a recording")
            vm.handleMeetingSignals([MeetingSignal(source: source, input: false, output: true)], now: 95)
            check(!vm.active && !vm.isRecording, "leaving a manually connected call stops real recording inputs despite browser playback")
            await vm.waitForShutdownWrites()
            await waitForPublishedRecording(writers[2].directory)
            check(vm.lastClosedRecording?.directory == writers[2].directory && vm.lastClosedRecording?.complete == true,
                  "meeting end finalizes the original tracks and hands off the exact recording")
            vm.setRecordingEnabled(false)
            check(defaults.bool(forKey: "voiceLab.calls.recording.v2") == false, "global disabled setting persists")
            vm.startCallRecordingIfEnabled()
            check(!vm.isRecording && writers.count == 3, "global disabled setting prevents a new call recording")
        } catch { check(false, "fixture files: " + error.localizedDescription) }
        vm.active = false
    }

    static func failedTranscriptExpires() async {
        func check(_ ok: Bool, _ name: String) { SelfTests.assert(ok, "failed transcript HUD: " + name) }
        let suite = "local.voicelab.qa.hud-failure." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { check(false, "isolated defaults"); return }
        defer { defaults.removePersistentDomain(forName: suite) }
        let processing = TranscriptHQ(configuration: { throw CallError("synthetic ASR failure") }, automaticProcessing: { true })
        let vm = Interpreter(defaults: defaults, transcriptHQ: processing)
        let hud = SystemHUD(rendersWindows: NativeUISmoke.hasWindowServer), bridge = SystemHUDSessionBridge(vm: vm, hud: hud)
        defer { hud.close() }
        let recording = ClosedCallRecording(sessionID: UUID(), directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), duration: 2, complete: true)
        processing.submit(recording)
        bridge.update()
        let entry = hud.store.entries.first { $0.item.kind == .callEnd }
        check(entry?.item.title == "Транскрипт не готов" && entry?.item.button == "Открыть", "failure keeps its explanation and exact-session action")
        check(entry?.deadline != nil && entry?.item.persistent == false, "terminal failure has an expiry deadline")
        try? await Task.sleep(for: .milliseconds(3300))
        bridge.update()
        check(!hud.store.entries.contains { $0.item.kind == .callEnd }, "timer removes failed notification and unrelated updates do not replay it")
        check(processing.jobs[recording.sessionID]?.failed == true && processing.canRetry(recording.sessionID), "expiry preserves failed job and manual retry")
    }
}
