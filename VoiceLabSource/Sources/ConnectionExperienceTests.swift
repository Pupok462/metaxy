import AppKit

@MainActor enum ConnectionExperienceTests {
    static func run() {
        func check(_ value: Bool, _ label: String) { SelfTests.assert(value, "connection experience: " + label) }
        let suite = "local.metaxy.connections." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: "languageCopilot")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let source = Source(id: 7392, name: "Synthetic call", bundle: "qa.incoming")
        let mic = Device(id: 31, uid: "qa-mic", name: "Mic", input: 1, output: 0, transport: 0)
        let bus = Device(id: 33, uid: "qa-bus", name: "BlackHole 2ch", input: 2, output: 2, transport: 0)
        let speaker = Device(id: 34, uid: "qa-speaker", name: "Speaker", input: 0, output: 2, transport: 0)
        var routing = CallRoutingDependencies()
        routing.listSources = { [source] }; routing.presence = { _ in .present }
        routing.loopback = { _, _ in .exclusiveSelected }; routing.devices = { [mic, bus, speaker] }
        routing.defaultMic = { mic.id }; routing.startOutgoingGraph = { _, _, _ in }
        let monitor = CallMonitor(directory: root.appendingPathComponent("monitor"))
        let vm = Interpreter(notebookReview: NotebookReview(archive: root.appendingPathComponent("review.json")),
                             routing: routing, defaults: defaults, callMonitor: monitor, voiceMeter: FakeLocalVoiceMeter())
        defer {
            vm.stop(); monitor.end(waitForWrites: true)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        vm.inEngine = .live; vm.outEngine = .liveTechnical; vm.duplex = false
        vm.selectTranslationModel(.liveTechnical)
        check(vm.inEngine == .liveTechnical && vm.outEngine == .liveTechnical, "selection updates both directions even with duplex disabled")
        vm.selectModel(.live, direction: .outgoing)
        check(vm.inEngine == .live && vm.outEngine == .live, "legacy directional selection also uses the common model")
        vm.sources = [source]; vm.autoSource = false; vm.sourceID = source.id; vm.speakerUID = speaker.uid
        vm.devices = [mic, bus, speaker]; vm.micUID = mic.uid; vm.virtualUID = bus.uid
        vm.duplex = true; vm.comparisonEnabled = false; vm.setRecordingEnabled(false)
        vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
        vm.key = "synthetic"; vm.outgoingMode = .translation
        vm.startReadySession(); vm.selectOutgoingMode(.original)
        let backend = FakeConnectionShortcutBackend()
        let config = ShortcutConfiguration(defaults: defaults, backend: backend)
        var now: TimeInterval = 10
        var feedback: String?
        config.install(onHoldRelease: { action, completed in
            if action == .incoming { feedback = vm.endIncomingTranslationPress(completed: completed, keyboard: true, now: now) }
        }) { action in
            if action == .incoming { feedback = vm.beginIncomingTranslationPress(keyboard: true, now: now) }
        }
        defer { config.stop() }
        if let incoming = backend.id(ShortcutAction.incoming.defaultChord!), let outgoing = backend.id(ShortcutAction.outgoing.defaultChord!) {
            func down() { now += 1; backend.event(incoming, true) }
            func up(_ duration: TimeInterval) { now += duration; backend.event(incoming, false) }
            down(); check(feedback == nil && vm.listeningMode.playsAudio, "incoming starts on key down")
            up(0.1); check(vm.listeningMode.playsAudio, "incoming tap latches")
            down(); up(0.1); check(!vm.listeningMode.playsAudio, "second incoming tap disables voice")
            vm.subtitlesEnabled = false
            down(); up(0.5)
            check(!vm.listeningMode.playsAudio && !vm.subtitlesEnabled, "incoming hold restores original route and captions on release")
            down(); config.interruptKeyboardInput()
            check(!vm.listeningMode.playsAudio, "interrupted incoming press cannot latch")
            down(); _ = vm.endIncomingTranslationPress(completed: true, keyboard: false, now: now + 1)
            check(vm.listeningMode.playsAudio, "another input owner cannot end keyboard hold")
            up(0.5); check(!vm.listeningMode.playsAudio, "owning release finishes incoming hold")
            backend.event(outgoing, true); down()
            check(vm.listeningMode.playsAudio, "incoming can be held together with outgoing")
            up(0.5); backend.event(outgoing, false)
            check(!vm.listeningMode.playsAudio, "concurrent release restores incoming independently")
        } else { check(false, "both translation keys register") }
        check(ModelTask.speech.connectionPage == .connectionFlow(.kind(.cloud, .speech)), "speech plus skips the redundant type page")
        check(ModelTask.captions.connectionPage == .connectionFlow(.kind(.cloud, .captions)), "captions plus skips the redundant type page")
        do {
            var keys: [String: String] = [:]
            let store = ModelConnectionsStore(defaults: defaults, writeKey: { keys[$0] = $1 })
            var record = ModelConnectionRecord(adapter: .openAITranscription)
            record.model = "synthetic-stt"; record.cloudAllowed = true
            try store.save(record, key: "synthetic-key", assigningTo: ModelTask.dictation.binding)
            check(ModelTask.meetings.accepts(record.adapter) && store.document.connections.contains { $0.id == record.id },
                  "a saved dictation connection is immediately available to meetings")
            try store.assign(record.id, to: ModelTask.meetings.binding!)
            check(store.connection(for: ModelTask.dictation.binding!)?.id == record.id &&
                  store.connection(for: ModelTask.meetings.binding!)?.id == record.id && keys.count == 1,
                  "compatible tasks use the same connection and credential simultaneously")
        } catch { check(false, "shared connection: " + error.localizedDescription) }
        // A header on either side of a panel must retain the nearest available face.
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        for x: CGFloat in [450, 750] {
            let parent = CGRect(x: 400, y: 300, width: 400, height: 300)
            let anchor = CGRect(x: x, y: 565, width: 26, height: 28)
            let hint = OrbAttachedHint.resolve(text: "Connect a model", parent: parent, screen: screen, avoiding: [], anchor: anchor)
            check(hint != nil && abs(hint!.attachment.child.midX - anchor.midX) < 1 && hint!.attachment.child.minY == parent.maxY + 8,
                  "hint follows the actual icon rather than the panel centre")
        }
    }
}

@MainActor private final class FakeConnectionShortcutBackend: ShortcutRegistrationBackend {
    private var receiver: ((UInt32, Bool) -> Void)?
    private var bindings: [UInt32: ShortcutChord] = [:]
    func install(receive: @escaping (UInt32, Bool) -> Void) -> Bool { receiver = receive; return true }
    func register(_ chord: ShortcutChord, id: UInt32) -> Bool { bindings[id] = chord; return true }
    func unregister(_ id: UInt32) -> Bool { bindings.removeValue(forKey: id); return true }
    func stop() { bindings.removeAll() }
    func id(_ chord: ShortcutChord) -> UInt32? { bindings.first { $0.value == chord }?.key }
    func event(_ id: UInt32, _ pressed: Bool) { receiver?(id, pressed) }
}
