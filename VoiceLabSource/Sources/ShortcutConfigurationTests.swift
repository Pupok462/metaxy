import Foundation
import Carbon.HIToolbox

@MainActor private final class FakeShortcutRegistrationBackend: ShortcutRegistrationBackend {
    var installAllowed = true
    var blocked = Set<ShortcutChord>()
    var refuseUnregister = Set<UInt32>()
    var active: [UInt32: ShortcutChord] = [:]
    var operations: [String] = []
    private var receiver: ((UInt32, Bool) -> Void)?

    func install(receive: @escaping (UInt32, Bool) -> Void) -> Bool {
        operations.append("install")
        guard installAllowed else { return false }
        receiver = receive
        return true
    }
    func register(_ chord: ShortcutChord, id: UInt32) -> Bool {
        operations.append("add:" + String(id))
        guard !blocked.contains(chord), !active.values.contains(chord) else { return false }
        active[id] = chord
        return true
    }
    func unregister(_ id: UInt32) -> Bool {
        operations.append("remove:" + String(id))
        guard !refuseUnregister.contains(id) else { return false }
        active.removeValue(forKey: id)
        return true
    }
    func stop() {
        operations.append("stop")
        active.removeAll()
    }
    func event(_ id: UInt32, pressed: Bool) { receiver?(id, pressed) }
    func id(_ chord: ShortcutChord) -> UInt32? { active.first { $0.value == chord }?.key }
}

@MainActor enum ShortcutConfigurationTests {
    /// Exercise the installed hotkey callbacks against actual session transitions,
    /// substituting only audio hardware. No capture, credentials or API requests.
    static func unifiedTranslationGestures() {
        for (engine, manual) in [(VoiceEngine.streamingCascadeWS, false), (.streamingCascadeWS, true), (.liveTechnical, false)] {
            func check(_ value: Bool, _ name: String) {
                SelfTests.assert(value, "one-key translation (\(engine.selectionKey), manual=\(manual)): " + name)
            }
            let suite = "test.voicelab.one-key." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(false, forKey: "languageCopilot")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            let source = Source(id: 7391, name: "Synthetic gesture call", bundle: "qa.gestures")
            let mic = Device(id: 31, uid: "qa-mic", name: "Mic", input: 1, output: 0, transport: 0)
            let bus = Device(id: 33, uid: "qa-bus", name: "BlackHole 2ch", input: 2, output: 2, transport: 0)
            var routes: [OutgoingMode] = []
            var routing = CallRoutingDependencies()
            routing.listSources = { [source] }; routing.presence = { _ in .present }
            routing.loopback = { _, _ in .exclusiveSelected }
            routing.devices = { [mic, bus] }; routing.defaultMic = { mic.id }
            routing.startOutgoingGraph = { _, _, mode in routes.append(mode) }
            let monitor = CallMonitor(directory: root.appendingPathComponent("monitor"))
            let vm = Interpreter(notebookReview: NotebookReview(archive: root.appendingPathComponent("review.json")),
                                 routing: routing, defaults: defaults, callMonitor: monitor, voiceMeter: FakeLocalVoiceMeter())
            defer {
                vm.stop(); monitor.end(waitForWrites: true)
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
            vm.setRecordingEnabled(false)
            vm.sources = [source]; vm.autoSource = false; vm.sourceID = source.id
            vm.devices = [mic, bus]; vm.micUID = mic.uid; vm.virtualUID = bus.uid
            vm.comparisonEnabled = false; vm.duplex = true; vm.manualMicrophone = manual
            vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
            vm.key = "synthetic"; vm.elevenKey = "synthetic"; vm.textKey = "synthetic"
            vm.outEngine = engine; vm.outgoingMode = .translation
            vm.startReadySession() // Establish provider consent, using the simulated graph.
            vm.selectOutgoingMode(.original)
            let session = vm.activitySessionID
            let backend = FakeShortcutRegistrationBackend()
            let config = ShortcutConfiguration(defaults: defaults, backend: backend)
            defer { config.stop() }
            var now: TimeInterval = 100
            var feedback: String?
            config.install(onHoldRelease: { action, completed in
                if action == .outgoing { feedback = vm.endCallTranslationPress(completed: completed, keyboard: true, now: now) }
            }) { action in
                if action == .outgoing { feedback = vm.beginCallTranslationPress(keyboard: true, now: now) }
            }
            guard var id = backend.id(ShortcutAction.outgoing.defaultChord!) else {
                check(false, "translation key registers"); continue
            }
            func down() { now += 1; backend.event(id, pressed: true) }
            func up(after duration: TimeInterval) { now += duration; backend.event(id, pressed: false) }
            down()
            check(feedback == nil && vm.callTranslationHeld && vm.outgoingMode == .translation,
                  "key down immediately starts a temporary translation without fast mode")
            let opened = routes.count
            backend.event(id, pressed: true)
            check(routes.count == opened, "key repeats do not reopen the audio route")
            up(after: 0.1)
            check(feedback == nil && !vm.callTranslationHeld && vm.outgoingMode == .translation,
                  "short release latches continuous translation on the same key")
            down(); up(after: 0.1)
            check(vm.outgoingMode == .original && !vm.callTranslationHeld, "next tap turns continuous translation off")
            down(); up(after: 0.6)
            check(vm.outgoingMode == .original && !vm.callTranslationHeld,
                  "long press translates only until physical release")
            down(); now += 0.1; config.interruptKeyboardInput()
            check(vm.outgoingMode == .original && !vm.callTranslationHeld,
                  "sleep or focus cancellation finishes a temporary press without latching")
            up(after: 0.1)
            check(vm.outgoingMode == .original, "late key-up after cancellation cannot turn translation on")
            down(); up(after: 0.1)
            down(); now += 0.1; config.interruptKeyboardInput(); up(after: 0.1)
            check(vm.outgoingMode == .translation && !vm.callTranslationHeld,
                  "cancelling a stop press preserves preexisting continuous translation")
            down(); up(after: 0.6)
            check(vm.outgoingMode == .original, "holding while continuous translation is on also turns it off at release")
            down()
            vm.selectOutgoingMode(.original) // A new route invalidates the old press owner.
            vm.selectTranslationForSpeech()
            up(after: 0.6)
            check(vm.outgoingMode == .translation && !vm.callTranslationHeld,
                  "a stale release cannot stop a separately opened translation route")
            vm.selectOutgoingMode(.original)
            down()
            let replacement = ShortcutChord(keyCode: UInt16(kVK_F12), modifiers: UInt32(controlKey | optionKey))
            check(config.rebind(.outgoing, to: replacement) && vm.outgoingMode == .original && !vm.callTranslationHeld,
                  "rebinding during a hold releases the old temporary route")
            backend.event(id, pressed: false)
            id = backend.id(replacement)!
            down(); up(after: 0.1)
            check(vm.outgoingMode == .translation && config.bindings[.holdTranslation] == nil,
                  "a custom single binding supports both gestures without a second binding")
            down(); up(after: 0.1)
            _ = vm.beginCallTranslationPress(keyboard: false, now: now)
            _ = vm.endCallTranslationPress(completed: true, keyboard: true, now: now + 0.6)
            check(vm.callTranslationHeld, "keyboard release cannot finish an on-screen press")
            _ = vm.endCallTranslationPress(completed: true, keyboard: false, now: now + 0.6)
            check(vm.outgoingMode == .original && !vm.callTranslationHeld,
                  "on-screen hold uses the same release behavior")
            vm.selectOutgoingMode(.muted)
            let before = routes.count
            down(); up(after: 0.1)
            check(vm.outgoingMode == .muted && routes.count == before && !vm.callTranslationHeld,
                  "translation key cannot unmute a muted microphone")
            check(vm.active && vm.activitySessionID == session && !vm.subtitlesEnabled &&
                  vm.listeningMode == .originalAndSubtitles && vm.manualMicrophone == manual,
                  "gestures preserve the call, incoming route, captions and microphone preference")
        }
        for language in AppLanguage.allCases {
            let detail = ShortcutAction.outgoing.detail
            SelfTests.assert(language == .russian || L10n.text(detail, language: language) != detail,
                             "one-key translation: settings explanation is localized in " + language.rawValue)
        }
    }

    static func reloadShortcuts() {
        func check(_ value: Bool, _ name: String) { SelfTests.assert(value, "reload shortcuts: " + name) }
        let suite = "test.voicelab.reload-shortcuts." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let chord = ShortcutAction.reloadTranslation.defaultChord!
        check(chord.label == "⌃⌥⇧R", "recovery is distinct from incoming voice toggle")
        let custom = ShortcutAction.outgoing.defaultChord!
        defaults.set(try! JSONEncoder().encode(["outgoing": custom]), forKey: ShortcutConfiguration.v8StorageKey)
        let backend = FakeShortcutRegistrationBackend()
        let config = ShortcutConfiguration(defaults: defaults, backend: backend)
        check(config.bindings == [.outgoing: custom, .reloadTranslation: chord], "v8 gains only the new action and preserves all explicit unbindings")
        var actions: [ShortcutAction] = []
        config.install { actions.append($0) }
        if let id = backend.id(chord) {
            backend.event(id, pressed: true); backend.event(id, pressed: true); backend.event(id, pressed: false)
            check(actions == [.reloadTranslation], "one reconnect request per physical key press")
        } else { check(false, "recovery chord registers") }
        check(config.rebind(.reloadTranslation, to: nil), "recovery chord can be disabled")
        config.stop()
        check(ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend()).bindings[.reloadTranslation] == nil,
              "explicitly disabled recovery stays disabled after restart")
        defaults.removeObject(forKey: ShortcutConfiguration.storageKey)
        defaults.set(try! JSONEncoder().encode(["captions": chord]), forKey: ShortcutConfiguration.v8StorageKey)
        let conflict = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(conflict.bindings == [.captions: chord], "migration preserves a custom action using the new chord")
    }

    static func volumeShortcuts() {
        func check(_ value: Bool, _ name: String) { SelfTests.assert(value, "volume shortcuts: " + name) }
        let suite = "local.voicelab.volume-shortcuts." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let up = ShortcutAction.ownVolumeUp.defaultChord!, down = ShortcutAction.ownVolumeDown.defaultChord!
        check(up.label == "⌃⌥↑" && down.label == "⌃⌥↓" && Set(ShortcutConfiguration.defaultBindings.values).count == ShortcutConfiguration.defaultBindings.count, "defaults do not collide within app")
        let old = ["captions": up, "outgoing": ShortcutAction.outgoing.defaultChord!]
        defaults.set(try! JSONEncoder().encode(old), forKey: ShortcutConfiguration.v7StorageKey)
        let migrated = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(migrated.bindings[.captions] == up && migrated.bindings[.ownVolumeUp] == nil && migrated.bindings[.ownVolumeDown] == down && migrated.bindings[.ownMonitor] == nil, "v7 migration adds only free new chords, preserves custom and unbound old actions")
        defaults.set(try! JSONEncoder().encode([String: ShortcutChord]()), forKey: ShortcutConfiguration.storageKey)
        check(ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend()).bindings.isEmpty, "v8 explicit unbindings survive reload")
        defaults.removePersistentDomain(forName: suite)
        let backend = FakeShortcutRegistrationBackend()
        var voiceOver = true
        let config = ShortcutConfiguration(defaults: defaults, backend: backend, voiceOverEnabled: { voiceOver })
        var actions: [ShortcutAction] = []
        config.install { actions.append($0) }
        check(backend.id(up) == nil && backend.id(down) == nil && config.isAvailable(.ownMonitor) && config.status.contains("VoiceOver"), "active VoiceOver reserves arrows without changing M")
        let before = config.bindings
        check(!config.rebind(.ownVolumeUp, to: up) && config.bindings == before, "conflicting rebind preserves profile")
        voiceOver = false; config.refreshVoiceOverAvailability()
        check(config.isAvailable(.ownVolumeUp) && config.isAvailable(.ownVolumeDown), "VoiceOver off restores both saved volume chords")
        if let id = backend.id(up), let lower = backend.id(down) {
            backend.event(id, pressed: true); backend.event(id, pressed: true); backend.event(id, pressed: false)
            backend.event(lower, pressed: true); backend.event(lower, pressed: false)
            check(actions == [.ownVolumeUp, .ownVolumeDown], "one volume action per physical press; repeated key-down ignored")
        } else { check(false, "both arrows registered") }
        voiceOver = true; config.refreshVoiceOverAvailability()
        check(backend.id(up) == nil && backend.id(down) == nil && config.bindings == before, "VoiceOver activation unregisters volume arrows without rewriting profile")
        config.stop()
    }

    /// Learning can register and edit keys without invoking the live action.
    /// Exercise Carbon edge delivery through the same backend seam as production.
    static func onboardingBindings() {
        func check(_ value: Bool, _ name: String) { SelfTests.assert(value, "onboarding shortcuts: " + name) }
        let suite = "test.voicelab.onboarding-shortcuts." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var allowed = false
        var now: TimeInterval = 10
        let backend = FakeShortcutRegistrationBackend()
        let config = ShortcutConfiguration(defaults: defaults, backend: backend, clock: { now }, executionAllowed: { allowed })
        var events: [String] = []
        config.install(onMonitorHold: { events.append($0 ? "quiet" : "restore") },
                       onHoldRelease: { action, completed in events.append((completed ? "up " : "cancel ") + action.rawValue) }) {
            events.append("down " + $0.rawValue)
        }
        defer { config.stop() }
        let dictationDefault = ShortcutChord(keyCode: UInt16(kVK_ANSI_D), modifiers: UInt32(controlKey | optionKey))
        let actionDefaults = ShortcutAction.allCases.compactMap(\.defaultChord)
        check(actionDefaults.count == ShortcutAction.allCases.count && actionDefaults.allSatisfy(\.valid) &&
              Set(actionDefaults).count == actionDefaults.count, "every action defines a valid distinct default chord")
        check(ShortcutAction.allCases.filter { $0 != .holdTranslation }.allSatisfy {
            config.bindings[$0] == $0.defaultChord && config.isAvailable($0)
        } && config.bindings[.holdTranslation] == nil, "fresh profile registers all primary actions while keeping the optional second translation key disabled")
        check(ShortcutAction.dictation.title == "Диктовка" && ShortcutAction.dictation.defaultChord == dictationDefault &&
              config.bindings[.dictation] == dictationDefault && config.isAvailable(.dictation), "dictation starts with Control-Option-D")
        check(ShortcutAction.outgoing.defaultChord?.keycaps == ["⌘", "Точка"] &&
              dictationDefault.keycaps == ["⌃", "⌥", "D"], "learning row separates modifier and physical key caps")
        let transport = backend.id(ShortcutAction.transport.defaultChord!)!
        let outgoing = backend.id(ShortcutAction.outgoing.defaultChord!)!
        let monitor = backend.id(ShortcutAction.ownMonitor.defaultChord!)!
        backend.event(transport, pressed: true)
        backend.event(outgoing, pressed: true)
        backend.event(monitor, pressed: true)
        check(events.isEmpty, "execution gate blocks commands and monitoring before tracking key down")
        allowed = true
        backend.event(transport, pressed: true)
        backend.event(transport, pressed: false)
        backend.event(outgoing, pressed: false)
        backend.event(monitor, pressed: false)
        check(events == ["down transport"], "blocked down leaves no stale repeat state or unmatched release")
        events.removeAll()
        backend.event(outgoing, pressed: true)
        allowed = false
        backend.event(outgoing, pressed: false)
        backend.event(outgoing, pressed: false)
        check(events == ["down outgoing", "cancel outgoing"], "closing execution gate still releases an old hold exactly once without latching")
        events.removeAll()
        allowed = true
        backend.event(monitor, pressed: true)
        allowed = false
        now += 0.1
        backend.event(monitor, pressed: false)
        check(events == ["quiet", "restore"], "closing gate restores held monitoring without executing its short-tap toggle")
        events.removeAll()

        config.beginCapture(.dictation)
        backend.event(transport, pressed: true)
        backend.event(transport, pressed: true)
        backend.event(transport, pressed: false)
        check(config.capturing == .dictation && config.bindings[.dictation] == dictationDefault && events.isEmpty &&
              config.status.contains("другому действию"), "registered conflicting chord reaches capture while execution is gated")
        config.capture(ShortcutChord(keyCode: UInt16(kVK_ANSI_A), modifiers: 0))
        check(config.capturing == .dictation && config.bindings[.dictation] == dictationDefault,
              "invalid captured typing preserves editor and prior binding")
        let candidate = ShortcutChord(keyCode: UInt16(kVK_F12), modifiers: UInt32(controlKey | optionKey))
        backend.blocked.insert(candidate)
        config.capture(candidate)
        check(config.capturing == .dictation && config.bindings[.dictation] == dictationDefault && !config.status.isEmpty,
              "OS conflict stays editable without persisting a failed binding")
        backend.blocked.remove(candidate)
        config.capture(candidate)
        check(config.capturing == nil && config.bindings[.dictation] == candidate && config.isAvailable(.dictation),
              "focused capture registers and saves dictation while live execution is suspended")
        let dictation = backend.id(candidate)!
        backend.event(dictation, pressed: true)
        backend.event(dictation, pressed: false)
        check(events.isEmpty, "newly captured binding also respects execution gate")
        config.executionAllowed = { true }
        backend.event(dictation, pressed: true)
        backend.event(dictation, pressed: true)
        backend.event(dictation, pressed: false)
        check(events == ["down dictation"], "replacing gate enables the new binding once per physical press")
        events.removeAll()

        config.executionAllowed = { false }
        config.beginCapture(.dictation)
        backend.event(dictation, pressed: true)
        backend.event(dictation, pressed: true)
        backend.event(dictation, pressed: false)
        check(config.capturing == nil && events.isEmpty && config.bindings[.dictation] == candidate,
              "capturing the unchanged global chord completes without executing it")
        config.beginCapture(.dictation)
        config.cancelCapture()
        config.capture(ShortcutAction.transport.defaultChord!)
        check(config.capturing == nil && config.bindings[.dictation] == candidate,
              "Escape or parent dismissal cancellation cannot commit a late chord")
        let restored = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(restored.bindings[.dictation] == candidate, "explicit dictation binding round trips in the existing storage format")
        check(config.reset(.dictation) && config.bindings[.dictation] == dictationDefault &&
              backend.id(candidate) == nil && backend.id(dictationDefault) != nil,
              "reset restores the dictation default and releases the custom chord")
        check(config.rebind(.dictation, to: nil) && backend.id(dictationDefault) == nil,
              "explicitly disabling dictation releases the default chord")
        check(ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend()).bindings[.dictation] == nil,
              "explicitly unbound dictation survives reload")

        let custom = ShortcutChord(keyCode: UInt16(kVK_ANSI_Y), modifiers: UInt32(controlKey | shiftKey))
        for key in [ShortcutConfiguration.legacyStorageKey, ShortcutConfiguration.previousStorageKey,
                    ShortcutConfiguration.v3StorageKey, ShortcutConfiguration.v4StorageKey, ShortcutConfiguration.v5StorageKey,
                    ShortcutConfiguration.v6StorageKey, ShortcutConfiguration.v7StorageKey, ShortcutConfiguration.v8StorageKey,
                    ShortcutConfiguration.storageKey] {
            let profileSuite = suite + "." + key
            let profile = UserDefaults(suiteName: profileSuite)!
            profile.set(try! JSONEncoder().encode(["outgoing": custom]), forKey: key)
            let migrated = ShortcutConfiguration(defaults: profile, backend: FakeShortcutRegistrationBackend())
            check(migrated.bindings[.outgoing] == custom && migrated.bindings[.dictation] == nil,
                  "migration preserves custom chord and unbound dictation from " + key)
            profile.removePersistentDomain(forName: profileSuite)
        }
    }

    static func run() {
        SelfTests.assert(ShortcutChord(keyCode: UInt16(kVK_ANSI_Period), modifiers: UInt32(cmdKey)).label == "⌘Точка",
                         "shortcuts: display the physical period key unambiguously")
        volumeShortcuts()
        reloadShortcuts()
        onboardingBindings()
        unifiedTranslationGestures()
        let check = SelfTests.assert
        let suite = "local.voicelab.shortcuts-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = ShortcutAction.transport.defaultChord!
        let outgoing = ShortcutAction.outgoing.defaultChord!
        let incoming = ShortcutAction.incoming.defaultChord!
        let captions = ShortcutAction.captions.defaultChord!
        let candidate = ShortcutChord(keyCode: UInt16(kVK_ANSI_Y), modifiers: UInt32(controlKey | shiftKey))
        let reserved = ShortcutChord(keyCode: UInt16(kVK_ANSI_X), modifiers: UInt32(cmdKey | optionKey))
        let alternative = ShortcutChord(keyCode: UInt16(kVK_F12), modifiers: UInt32(controlKey | optionKey))
        check(transport.label == "⌃⌥V" && outgoing.label == "⌘Точка", "shortcuts: Command-period toggles outgoing translation by default")
        check(!ShortcutChord(keyCode: UInt16(kVK_ANSI_A), modifiers: 0).valid &&
              !ShortcutChord(keyCode: UInt16(kVK_ANSI_A), modifiers: UInt32(shiftKey)).valid,
              "shortcuts: unmodified and shift-only typing cannot become global shortcuts")
        check(!ShortcutChord(keyCode: UInt16(kVK_Command), modifiers: UInt32(controlKey)).valid &&
              !ShortcutChord(keyCode: UInt16(kVK_Escape), modifiers: UInt32(controlKey)).valid,
              "shortcuts: rejects modifier-only keys and reserved capture cancellation Escape")
        check(!ShortcutChord(keyCode: UInt16(kVK_ANSI_T), modifiers: UInt32(controlKey) | 0x80000000).valid &&
              candidate.valid && reserved.valid && alternative.valid,
              "shortcuts: rejects unsupported modifiers while standard key codes and F-keys accepted")

        let backend = FakeShortcutRegistrationBackend()
        var actions: [ShortcutAction] = []
        let config = ShortcutConfiguration(defaults: defaults, backend: backend)
        check(config.bindings == ShortcutConfiguration.defaultBindings && config.display(.incoming) == "⌃⌥R" &&
              config.display(.captions) == "⌃⌥C", "shortcuts: listening and captions have distinct defaults")
        config.install { actions.append($0) }
        check(config.isAvailable(.transport) && config.isAvailable(.outgoing) && config.isAvailable(.incoming) && config.isAvailable(.captions) && !config.isAvailable(.holdTranslation) && config.isAvailable(.interruptOriginal) && backend.active.count == ShortcutConfiguration.defaultBindings.count,
              "shortcuts: registers configured actions only")
        let old = backend.id(outgoing)!
        let tID = backend.id(transport)!
        backend.event(old, pressed: true)
        backend.event(old, pressed: true)
        backend.event(tID, pressed: true)
        backend.event(old, pressed: false)
        backend.event(tID, pressed: true)
        check(actions == [.outgoing, .transport], "shortcuts: repeats suppressed and press/release independent")

        let before = backend.operations
        check(!config.rebind(.outgoing, to: transport) && backend.operations == before &&
              backend.id(outgoing) == old && config.display(.outgoing) == outgoing.label,
              "shortcuts: duplicate rejected without touching old global registration")
        backend.blocked.insert(reserved)
        check(!config.rebind(.outgoing, to: reserved) && backend.id(outgoing) == old &&
              config.bindings[.outgoing] == outgoing,
              "shortcuts: OS collision keeps old binding instead of persisting unusable key")
        let stillOld = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(stillOld.bindings[.outgoing] == outgoing,
              "shortcuts: failed bind does not overwrite saved configuration")

        backend.refuseUnregister.insert(old)
        check(!config.rebind(.outgoing, to: candidate) && backend.id(outgoing) == old &&
              backend.id(candidate) == nil && config.display(.outgoing) == outgoing.label,
              "shortcuts: failed release rolls back freshly registered candidate")
        backend.refuseUnregister.remove(old)
        check(config.rebind(.outgoing, to: candidate), "shortcuts: transactional rebind succeeds")
        let new = backend.id(candidate)!
        check(new != old && backend.operations.suffix(2) == ["add:" + String(new), "remove:" + String(old)] &&
              backend.id(outgoing) == nil && config.isAvailable(.outgoing),
              "shortcuts: registers candidate before old release, with new identity")
        backend.event(old, pressed: true)
        backend.event(old, pressed: false)
        check(actions.count == 2, "shortcuts: delayed events from prior registration identity ignored")
        backend.event(new, pressed: true)
        backend.event(new, pressed: true)
        backend.event(new, pressed: false)
        check(actions == [.outgoing, .transport, .outgoing], "shortcuts: new assigned chord works once per press")
        let reloaded = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(reloaded.bindings[.outgoing] == candidate, "shortcuts: new chord loaded from persisted preferences")

        backend.event(tID, pressed: false)
        config.beginCapture(.incoming)
        backend.event(tID, pressed: true)
        backend.event(tID, pressed: true)
        backend.event(tID, pressed: false)
        check(config.capturing == .incoming && config.bindings[.incoming] == incoming && actions.count == 3,
              "shortcuts: capturing duplicate global chord neither activates audio nor silently rebinds")
        config.capture(alternative)
        check(config.capturing == nil && config.isAvailable(.incoming) && backend.id(alternative) != nil,
              "shortcuts: focused capture enables optional incoming action")
        let inID = backend.id(alternative)!
        backend.event(inID, pressed: true)
        backend.event(inID, pressed: false)
        check(actions.last == .incoming && actions.count == 4, "shortcuts: optional incoming action dispatch")
        config.beginCapture(.captions)
        config.cancelCapture()
        config.capture(candidate)
        check(config.bindings[.captions] == captions && config.capturing == nil,
              "shortcuts: cancellation cannot commit captured candidate afterward")

        config.beginCapture(.outgoing)
        backend.event(new, pressed: true)
        backend.event(new, pressed: true)
        backend.event(new, pressed: false)
        check(config.capturing == nil && actions.count == 4 && config.bindings[.outgoing] == candidate,
              "shortcuts: entering same chord to capture is not dispatched as audio command")
        check(config.rebind(.transport, to: nil) && !config.isAvailable(.transport) &&
              backend.id(transport) == nil, "shortcuts: disable unregisters configured shortcut")
        let disabledReload = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(disabledReload.display(.transport) == nil && disabledReload.bindings[.incoming] == alternative,
              "shortcuts: explicit disabled action survives restart rather than restoring default")
        check(config.reset(.transport) && config.display(.transport) == transport.label &&
              config.isAvailable(.transport), "shortcuts: reset restores legacy default binding")
        check(config.reset(.incoming) && config.isAvailable(.incoming) && config.bindings[.incoming] == incoming,
              "shortcuts: reset incoming restores its default listening chord")
        config.stop()
        backend.event(new, pressed: true)
        check(actions.count == 4 && backend.active.isEmpty && config.available.isEmpty,
              "shortcuts: teardown removes registrations and suppresses queued events")
        config.install { actions.append($0) }
        let restarted = backend.id(candidate)!
        check(restarted != new, "shortcuts: restart doesn't reuse registration identities")
        backend.event(new, pressed: true)
        backend.event(restarted, pressed: true)
        check(actions.count == 5 && actions.last == .outgoing, "shortcuts: post-restart only current identities dispatch")
        config.stop()

        // Install failure or saved chord held by another app does not claim
        // that the intended key is active. Retry after rename is possible.
        let blockedBackend = FakeShortcutRegistrationBackend()
        blockedBackend.blocked.insert(candidate)
        let blockedConfig = ShortcutConfiguration(defaults: defaults, backend: blockedBackend)
        blockedConfig.install { _ in }
        check(!blockedConfig.isAvailable(.outgoing) && blockedConfig.display(.outgoing) == candidate.label &&
              !blockedConfig.status.isEmpty && blockedConfig.isAvailable(.transport),
              "shortcuts: startup conflict exposes unavailable configured chord while other keys stay usable")
        check(blockedConfig.rebind(.outgoing, to: alternative) && blockedConfig.isAvailable(.outgoing),
              "shortcuts: unavailable stored binding can be repaired")
        blockedConfig.stop()

        let unifiedBackend = FakeShortcutRegistrationBackend()
        let unified = ShortcutConfiguration(defaults: defaults, backend: unifiedBackend)
        var unifiedEdges: [String] = []
        unified.install(onHoldRelease:{ action, completed in
            unifiedEdges.append((completed ? "up " : "cancel ") + action.rawValue)
        }) {
            unifiedEdges.append("down " + $0.rawValue)
        }
        let unifiedT = unifiedBackend.id(alternative)!
        let unifiedX = unifiedBackend.id(ShortcutAction.interruptOriginal.defaultChord!)!
        let bothDown = ["down outgoing", "down interruptOriginal"]
        for (first, second, releases) in [
            (unifiedT, unifiedX, ["up outgoing", "up interruptOriginal"]),
            (unifiedX, unifiedT, ["up interruptOriginal", "up outgoing"])
        ] {
            unifiedEdges.removeAll()
            unifiedBackend.event(unifiedT,pressed:true)
            unifiedBackend.event(unifiedT,pressed:true)
            unifiedBackend.event(unifiedX,pressed:true)
            unifiedBackend.event(first,pressed:false)
            unifiedBackend.event(first,pressed:false)
            unifiedBackend.event(second,pressed:false)
            check(unifiedEdges == bothDown + releases,
                  "unified call: translation and interrupt deliver one matched edge pair in either release order")
        }
        unifiedEdges.removeAll()
        unifiedBackend.event(unifiedT,pressed:true)
        unifiedBackend.event(unifiedX,pressed:true)
        unified.interruptKeyboardInput()
        unifiedBackend.event(unifiedX,pressed:false)
        unifiedBackend.event(unifiedT,pressed:false)
        check(unifiedEdges == bothDown + ["cancel outgoing", "cancel interruptOriginal"],
              "unified call: session interruption cancels translation before the interrupt override")
        unifiedEdges.removeAll()
        unifiedBackend.event(unifiedT,pressed:true)
        unified.beginCapture(.outgoing)
        unifiedBackend.event(unifiedT,pressed:false)
        unified.cancelCapture()
        unifiedBackend.event(unifiedT,pressed:true)
        check(unified.rebind(.outgoing, to: candidate), "unified call: rebind while translation is held")
        unifiedBackend.event(unifiedT,pressed:false)
        check(unifiedEdges == ["down outgoing", "cancel outgoing", "down outgoing", "cancel outgoing"],
              "unified call: capture and rebind cancel held translation without a subsequent tap")
        unified.stop()

        let denied = FakeShortcutRegistrationBackend()
        denied.installAllowed = false
        let noSystem = ShortcutConfiguration(defaults: defaults, backend: denied)
        noSystem.install { _ in check(false, "shortcut installation failure must not execute any action") }
        check(noSystem.available.isEmpty && !noSystem.rebind(.transport, to: candidate) &&
              !noSystem.status.isEmpty, "shortcuts: registration-handler failure stays fail-closed")
        noSystem.stop()

        let profileSuite = suite + ".migration"
        let profile = UserDefaults(suiteName: profileSuite)!
        defer { profile.removePersistentDomain(forName: profileSuite) }
        let oldToggle = ShortcutChord(keyCode: UInt16(kVK_ANSI_T), modifiers: UInt32(controlKey | optionKey))
        let legacyPair = ["holdTranslation": outgoing, "outgoing": oldToggle]
        for key in [ShortcutConfiguration.previousStorageKey, ShortcutConfiguration.v6StorageKey] {
            profile.set(try! JSONEncoder().encode(legacyPair), forKey: key)
            let backend = FakeShortcutRegistrationBackend()
            let migrated = ShortcutConfiguration(defaults: profile, backend: backend)
            var edges: [String] = []
            migrated.install(onHoldRelease: { action, completed in
                if action == .outgoing { edges.append(completed ? "up" : "cancel") }
            }) { action in
                if action == .outgoing { edges.append("down") }
            }
            check(migrated.bindings[.holdTranslation] == nil && migrated.isAvailable(.outgoing), "legacy Command-period hold becomes the unified shortcut")
            if let id = backend.id(outgoing) {
                backend.event(id, pressed: true)
                backend.event(id, pressed: true)
                backend.event(id, pressed: false)
                check(edges == ["down", "up"], "migrated binding delivers both edges and ignores repeat")
                backend.event(id, pressed: true)
                backend.event(id, pressed: false)
                check(edges == ["down", "up", "down", "up"], "migrated binding accepts a second press")
            } else { check(false, "migrated Command-period is registered") }
            migrated.stop()
            profile.removeObject(forKey: key)
        }
        profile.set(try! JSONEncoder().encode(["captions": outgoing, "outgoing": oldToggle]), forKey: ShortcutConfiguration.v6StorageKey)
        let conflict = ShortcutConfiguration(defaults: profile, backend: FakeShortcutRegistrationBackend())
        check(conflict.bindings[.captions] == outgoing && conflict.bindings[.outgoing] == oldToggle,
              "migration preserves a separately assigned Command-period")

        let legacyG = ShortcutAction.holdTranslation.defaultChord!
        defaults.removeObject(forKey: ShortcutConfiguration.storageKey)
        defaults.set(try! JSONEncoder().encode(["outgoing":candidate,"holdTranslation":legacyG]),forKey:ShortcutConfiguration.v5StorageKey)
        let upgraded = ShortcutConfiguration(defaults:defaults,backend:FakeShortcutRegistrationBackend())
        check(upgraded.bindings[.outgoing] == candidate && upgraded.bindings[.holdTranslation] == nil,
              "unified call: v5 migration preserves custom T and removes redundant default G")
        defaults.removeObject(forKey: ShortcutConfiguration.v5StorageKey)

        let legacy = [ShortcutAction.transport.rawValue: transport, ShortcutAction.outgoing.rawValue: candidate]
        defaults.set(try! JSONEncoder().encode(legacy), forKey: ShortcutConfiguration.storageKey)
        let preserved = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(preserved.bindings == [.transport: transport, .outgoing: candidate],
              "shortcuts: upgrading preserves custom and unassigned keys from previous profiles")

        defaults.removeObject(forKey: ShortcutConfiguration.storageKey)
        defaults.set(try! JSONEncoder().encode(legacy), forKey: ShortcutConfiguration.legacyStorageKey)
        let interrupt = ShortcutAction.interruptOriginal.defaultChord!
        let migrated = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        let hold = ShortcutAction.holdTranslation.defaultChord!
        check(migrated.bindings == [.transport: transport, .outgoing: candidate, .interruptOriginal: interrupt, .ownCaptions: ShortcutAction.ownCaptions.defaultChord!, .ownMonitor: ShortcutAction.ownMonitor.defaultChord!, .ownVolumeUp: ShortcutAction.ownVolumeUp.defaultChord!, .ownVolumeDown: ShortcutAction.ownVolumeDown.defaultChord!, .reloadTranslation: ShortcutAction.reloadTranslation.defaultChord!],
              "shortcuts: v1 profiles use T for both gestures without adding G")
        let prior = [ShortcutAction.outgoing.rawValue: candidate]
        defaults.set(try! JSONEncoder().encode(prior), forKey: ShortcutConfiguration.previousStorageKey)
        let v2 = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(v2.bindings == [.outgoing: candidate, .interruptOriginal: interrupt, .ownCaptions: ShortcutAction.ownCaptions.defaultChord!, .ownMonitor: ShortcutAction.ownMonitor.defaultChord!, .ownVolumeUp: ShortcutAction.ownVolumeUp.defaultChord!, .ownVolumeDown: ShortcutAction.ownVolumeDown.defaultChord!, .reloadTranslation: ShortcutAction.reloadTranslation.defaultChord!] && interrupt.label == "⌃⌥X",
              "shortcuts: v2 gains interrupt and preserves an unbound hold")
        defaults.removeObject(forKey: ShortcutConfiguration.previousStorageKey)
        let monitor = ShortcutAction.ownMonitor.defaultChord!
        defaults.set(try! JSONEncoder().encode([ShortcutAction.captions.rawValue:monitor]),forKey:ShortcutConfiguration.v4StorageKey)
        let v4 = ShortcutConfiguration(defaults:defaults,backend:FakeShortcutRegistrationBackend())
        check(v4.display(.captions) == "⌃⌥M" && v4.display(.ownMonitor) == nil,
              "shortcuts: monitor migration preserves an already assigned chord")
        defaults.removeObject(forKey:ShortcutConfiguration.v4StorageKey)
        let holdBackend = FakeShortcutRegistrationBackend()
        let holdConfig = ShortcutConfiguration(defaults: defaults, backend: holdBackend)
        var holdEdges: [String] = []
        holdConfig.install(onHoldRelease: { _, _ in holdEdges.append("up") }) { action in
            if action == .holdTranslation { holdEdges.append("down") }
        }
        check(holdConfig.rebind(.holdTranslation, to:hold), "shortcuts: optional legacy hold can still be explicitly bound")
        let holdID = holdBackend.id(hold)!
        holdBackend.event(holdID, pressed: true)
        holdBackend.event(holdID, pressed: true)
        holdBackend.event(holdID, pressed: false)
        holdBackend.event(holdID, pressed: false)
        check(holdEdges == ["down", "up"], "shortcuts: held translation emits exactly one down and one up")
        holdBackend.event(holdID, pressed: true)
        holdConfig.interruptKeyboardInput()
        holdBackend.event(holdID, pressed: false)
        holdBackend.event(holdID, pressed: true)
        check(holdEdges == ["down", "up", "down", "up", "down"], "shortcuts: sleep/session interrupt releases and enables a fresh press")
        _ = holdConfig.rebind(.holdTranslation, to: nil)
        holdBackend.event(holdID, pressed: false)
        check(holdEdges.last == "up" && holdEdges.count == 6,
              "shortcuts: rebinding a held key releases exactly once")
        let unboundHold = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(unboundHold.bindings[.holdTranslation] == nil, "shortcuts: explicitly disabled hold survives upgrade and reload")
        var gestures:[String] = []
        holdConfig.install(onHoldRelease:{ action, _ in gestures.append("up "+action.rawValue) }) { gestures.append("down "+$0.rawValue) }
        let interruptID = holdBackend.id(interrupt)!
        let captionID = holdBackend.id(ShortcutAction.ownCaptions.defaultChord!)!
        holdBackend.event(interruptID,pressed:true)
        holdBackend.event(captionID,pressed:true)
        holdBackend.event(captionID,pressed:false)
        holdBackend.event(interruptID,pressed:false)
        check(gestures == ["down interruptOriginal","up interruptOriginal"],"notebook: another shortcut cannot terminate an A5 interruption")
        holdBackend.event(captionID,pressed:true); holdConfig.interruptKeyboardInput()
        check(gestures.suffix(2) == ["down ownCaptions","up ownCaptions"],"notebook: sleep releases A3 capture")
        _ = holdConfig.rebind(.holdTranslation, to:hold)
        let liveHoldID = holdBackend.id(hold)!
        for releaseTranslationFirst in [false,true] {
            gestures.removeAll()
            holdBackend.event(liveHoldID,pressed:true)
            holdBackend.event(interruptID,pressed:true)
            holdBackend.event(interruptID,pressed:true)
            holdBackend.event(releaseTranslationFirst ? liveHoldID : interruptID,pressed:false)
            holdBackend.event(releaseTranslationFirst ? interruptID : liveHoldID,pressed:false)
            let releases = releaseTranslationFirst ? ["up holdTranslation","up interruptOriginal"] : ["up interruptOriginal","up holdTranslation"]
            check(gestures == ["down holdTranslation","down interruptOriginal"] + releases,
                  "interrupt: A5 can cut held translation; each physical release reaches its owner exactly once")
        }
        holdConfig.stop()

        var now: TimeInterval = 0
        let monitorBackend = FakeShortcutRegistrationBackend()
        let monitorConfig = ShortcutConfiguration(defaults:defaults,backend:monitorBackend,clock:{ now })
        var monitorEvents: [String] = []
        monitorConfig.install(onMonitorHold:{ monitorEvents.append($0 ? "quiet" : "restore") },
                              onHoldRelease:{ action, _ in monitorEvents.append("up " + action.rawValue) }) { monitorEvents.append($0.rawValue) }
        if let mic = monitorBackend.id(hold), let ear = monitorBackend.id(monitor) {
            for micFirst in [true,false] {
                monitorEvents = []
                monitorBackend.event(mic,pressed:true)
                monitorBackend.event(ear,pressed:true)
                monitorBackend.event(ear,pressed:true)
                now += 0.5
                monitorBackend.event(micFirst ? mic : ear,pressed:false)
                monitorBackend.event(micFirst ? ear : mic,pressed:false)
                check(monitorEvents == ["holdTranslation","quiet"] + (micFirst ? ["up holdTranslation","restore"] : ["restore","up holdTranslation"]),
                      "monitor: duck overlaps push-to-talk and restores on its own release")
            }
            monitorEvents = []
            monitorBackend.event(ear,pressed:true)
            now += 0.1
            monitorBackend.event(ear,pressed:false)
            check(monitorEvents == ["quiet","restore","ownMonitor"], "monitor: short tap toggles exactly once")
            monitorEvents = []
            monitorBackend.event(ear,pressed:true)
            monitorConfig.interruptKeyboardInput()
            monitorBackend.event(ear,pressed:false)
            check(monitorEvents == ["quiet","restore"], "monitor: cancellation restores gain without a tap")
        } else { check(false,"monitor: overlap gestures registered") }
        monitorConfig.stop()

        let malformed = [
            ShortcutAction.transport.rawValue: transport,
            ShortcutAction.outgoing.rawValue: transport,
            ShortcutAction.incoming.rawValue: ShortcutChord(keyCode: UInt16(kVK_ANSI_A), modifiers: 0)
        ]
        defaults.set(try! JSONEncoder().encode(malformed), forKey: ShortcutConfiguration.storageKey)
        let cleaned = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(cleaned.bindings == [.transport: transport], "shortcuts: malformed stored duplicates and invalid keys sanitized")
        defaults.set(Data("invalid JSON".utf8), forKey: ShortcutConfiguration.storageKey)
        let restored = ShortcutConfiguration(defaults: defaults, backend: FakeShortcutRegistrationBackend())
        check(restored.bindings == ShortcutConfiguration.defaultBindings, "shortcuts: corrupt preferences fall back to safe defaults")
    }
}
