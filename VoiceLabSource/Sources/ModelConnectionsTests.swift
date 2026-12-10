import Foundation

@MainActor enum ModelConnectionsTests {
    static func run() {
        func check(_ value: Bool, _ title: String) { SelfTests.assert(value, "model connections: " + title) }
        func rejects(_ title: String, _ action: () throws -> Void) {
            do { try action(); check(false, title) } catch { check(true, title) }
        }
        let suite = "model-connections-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defaults.set(fixture.appendingPathComponent("processors.json").path, forKey: "VOICE_LAB_PROCESSOR_CONFIG")
        defer { defaults.removePersistentDomain(forName: suite) }
        var keys: [String: String] = [:]
        do {
            try settingsFlow(check: check)
            let localAdapter: STTAdapterKind = BundledRuntime.asrModel == nil ? .appleSpeech : .whisperCLI
            check(try ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults).adapter == localAdapter, "new dictation uses installed local speech backend")
            check(try ModelConnectionsStore.sttConfiguration(for: .meetingTranscription, defaults: defaults).adapter == localAdapter, "new meeting uses installed local speech backend")
            check(try ModelConnectionsStore.diarizationConfiguration(defaults: defaults).adapter == "sherpaONNX", "shared local diarization enabled")
            var old = ModelConnectionsStore.initial(defaults: defaults)
            old.schemaVersion = 1
            old.connections.removeAll { $0.adapter.isDiarization }; old.bindings.removeValue(forKey: DiarizationConfiguration.task)
            defaults.set(try JSONEncoder().encode(old), forKey: ModelConnectionsStore.storageKey)
            let upgraded = try ModelConnectionsStore.read(defaults: defaults)
            check(upgraded.schemaVersion == 2 && upgraded.bindings["dictation"] == old.bindings["dictation"] && upgraded.bindings[DiarizationConfiguration.task] != nil, "v1 migration adds diarization without changing ASR")
            defaults.removeObject(forKey: ModelConnectionsStore.storageKey)
            defaults.set("/tmp/explicit-model.bin", forKey: "VOICE_LAB_ASR_MODEL")
            let legacy = try ModelConnectionsStore.sttConfiguration(for: .meetingTranscription, defaults: defaults)
            check(legacy.adapter == .whisperCLI && legacy.model == "/tmp/explicit-model.bin", "explicit legacy Whisper path preserved")
            let store = ModelConnectionsStore(defaults: defaults, writeKey: { keys[$0] = $1 })
            let bundled = store.connection(for: DiarizationConfiguration.task)!
            try store.assign(nil, to: DiarizationConfiguration.task)
            check(try ModelConnectionsStore.diarizationConfiguration(defaults: defaults).adapter == "disabled", "explicit disable survives reload")
            try store.assign(bundled.id, to: DiarizationConfiguration.task)
            var diarization = ModelConnectionRecord(adapter: .diarizationCommand)
            diarization.executable = "/tmp/custom-diarizer"; diarization.executableTrusted = true
            try store.save(diarization); try store.assign(diarization.id, to: DiarizationConfiguration.task)
            check(try ModelConnectionsStore.diarizationConfiguration(defaults: defaults).adapter == "command", "custom diarization task resolves independently")
            rejects("diarization cannot serve ASR") { try store.assign(diarization.id, to: "dictation") }
            var invalidONNX = bundled; invalidONNX.segmentationModel = "/missing/model.onnx"
            rejects("missing custom ONNX fails validation") { try store.save(invalidONNX) }
            try store.assign(bundled.id, to: DiarizationConfiguration.task)
            var first = ModelConnectionRecord(adapter: .openAITranscription)
            first.name = "Work"; first.model = "speech-model"; first.cloudAllowed = true
            try store.save(first, key: "fixture-first")
            var second = first; second.id = UUID(); second.name = "Personal"
            try store.save(second, key: "fixture-second")
            let savedFirst = store.document.connections.first { $0.id == first.id }!
            let savedSecond = store.document.connections.first { $0.id == second.id }!
            check(savedFirst.keychainReference != savedSecond.keychainReference && keys.count == 2, "same provider has independent credentials")
            check(keys[savedFirst.keychainReference!] == "fixture-first", "credential stored in scoped Keychain slot")
            let bytes = defaults.data(forKey: ModelConnectionsStore.storageKey)!
            let json = String(decoding: bytes, as: UTF8.self)
            check(!json.contains("fixture-first") && !json.contains("fixture-second"), "snapshot contains no secrets")
            check(store.connection(for: "dictation")?.adapter.rawValue == localAdapter.rawValue, "adding does not activate a connection")
            try store.assign(first.id, to: "dictation")
            let running = try ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults)
            check(running.connectionID == first.id && running.model == "speech-model", "runtime resolves assigned task")
            var rotated = savedFirst; rotated.model = "new-speech-model"
            try store.save(rotated, key: "fixture-rotated")
            let next = try ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults)
            check(next.model == "new-speech-model" && running.model == "speech-model", "operation snapshot survives later edits")
            check(next.keychainReference != running.keychainReference && keys[running.keychainReference!] == "fixture-first", "rotation preserves old operation credential")
            let keyCount = keys.count
            try store.save(store.connection(for: "dictation")!)
            check(keys.count == keyCount, "blank key preserves current credential")
            var text = ModelConnectionRecord(adapter: .textAPI)
            text.name = "Text local"; text.endpoint = "http://127.0.0.1:1234/v1"; text.model = "local-model"
            try store.save(text)
            rejects("text model cannot be assigned to ASR") { try store.assign(text.id, to: "dictation") }
            rejects("ASR model cannot be assigned to text") { try store.assign(first.id, to: "meetingProcessing") }
            rejects("unknown task cannot be assigned") { try store.assign(first.id, to: "invented") }
            let before = store.document
            rejects("failed activation preserves binding") { try store.assignText(text.id) { _ in throw CallError("fixture projection failed") } }
            check(store.document == before, "text projection failure is not committed")
            var projected: ModelConnectionRecord?
            try store.assignText(text.id) { projected = $0 }
            check(projected?.id == text.id && store.connection(for: "meetingProcessing")?.id == text.id, "successful text projection commits binding")
            rejects("active text removal requires replacement") { try store.remove(text.id) }
            try store.assign(nil, to: "dictation")
            rejects("explicitly unassigned task never falls back") { _ = try ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults) }
            try store.assign(second.id, to: "dictation"); try store.remove(second.id)
            rejects("deleted assigned connection leaves task unassigned") { _ = try ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults) }
            check(store.connection(for: "meetingTranscription")?.id == legacy.connectionID, "deletion preserves unrelated task")
            let reloaded = ModelConnectionsStore(defaults: defaults, writeKey: { _, _ in check(false, "reload cannot write Keychain") })
            check(reloaded.document == store.document, "document round trip preserves connections and bindings")
            var unsafe = first; unsafe.cloudAllowed = false
            rejects("external API requires explicit cloud permission") { try store.save(unsafe) }
            unsafe.cloudAllowed = true; unsafe.endpoint = "http://example.test/v1"
            rejects("external HTTP rejected") { try store.save(unsafe) }
            unsafe.endpoint = "https://user:password@example.test/v1"
            rejects("URL credentials rejected") { try store.save(unsafe) }
            unsafe.endpoint = "https://example.test/v1?api_key=fixture"
            rejects("query secrets rejected") { try store.save(unsafe) }
            var command = ModelConnectionRecord(adapter: .sttCommand)
            command.model = "custom-model"; command.executable = "/tmp/stt-fixture"
            rejects("untrusted executable rejected") { try store.save(command) }
            command.executableTrusted = true; command.executable = "/bin/sh"
            rejects("shell executable rejected") { try store.save(command) }
            command.executable = "/tmp/stt-fixture"; command.arguments = ["--model", "{model}"]
            rejects("ASR command requires audio placeholder") { try store.save(command) }
            command.arguments = ["--audio", "{audio_file}"]; try store.save(command)
            check(store.document.connections.contains { $0.id == command.id }, "trusted argv saved without execution")
            var whisperCommand = ModelConnectionRecord(adapter: .whisperCLI)
            whisperCommand.executable = "/tmp/stt-fixture"; whisperCommand.arguments = ["{audio_file}"]
            rejects("external Whisper executable requires trust") { try store.save(whisperCommand) }
            command.timeoutSeconds = .nan
            rejects("nonfinite timeout rejected") { try store.save(command) }
            command.timeoutSeconds = 10; command.locale = "ru RU"
            rejects("invalid locale rejected") { try store.save(command) }
            let failing = ModelConnectionsStore(defaults: defaults, writeKey: { _, _ in throw CallError("fixture Keychain unavailable") })
            let stable = failing.document
            rejects("Keychain failure prevents save") { try failing.save(first, key: "fixture-new") }
            let durable = try JSONDecoder().decode(ModelConnectionsDocument.self, from: defaults.data(forKey: ModelConnectionsStore.storageKey)!)
            check(failing.document == stable && durable == stable, "Keychain failure preserves durable document")
            defaults.set(Data("{broken".utf8), forKey: ModelConnectionsStore.storageKey)
            let corrupt = ModelConnectionsStore(defaults: defaults, writeKey: { _, _ in check(false, "corrupt snapshot cannot write credentials") })
            check(!corrupt.error.isEmpty, "corruption is visible")
            rejects("corrupt snapshot cannot silently seed defaults") { _ = try ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults) }
            rejects("corrupt snapshot cannot be overwritten by save") { try corrupt.save(first, key: "fixture-new") }
            check(defaults.data(forKey: ModelConnectionsStore.storageKey) == Data("{broken".utf8), "unreadable settings preserved")
            try migration(defaults: defaults, fixture: fixture, check: check)
        } catch { check(false, "unexpected failure: " + error.localizedDescription) }
    }
    private static func settingsFlow(check: (Bool, String) -> Void) throws {
        let suite = "model-settings-flow-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ModelConnectionsStore(defaults: defaults, writeKey: { _, _ in })
        var local = ModelConnectionRecord(adapter: .appleSpeech)
        local.setupKind = ModelConnectionKind.local.rawValue
        let oldMeetings = store.document.bindings["meetingTranscription"]
        try store.save(local, assigningTo: "dictation")
        check(store.connection(for: "dictation")?.id == local.id && store.document.bindings["meetingTranscription"] == oldMeetings,
              "wizard saves and assigns only its originating task")
        local.name = "Edited Apple"
        try store.save(local)
        check(store.connection(for: "dictation")?.name == local.name && store.document.bindings["meetingTranscription"] == oldMeetings,
              "editor preserves all task assignments")
        let before = store.document
        var text = ModelConnectionRecord(adapter: .textAPI)
        text.endpoint = "http://127.0.0.1:1234/v1"; text.model = "local-text"
        do { try store.save(text, assigningTo: "dictation"); check(false, "wizard rejects incompatible task") } catch { }
        check(store.document == before, "incompatible save leaves document unchanged")
        do {
            try store.save(text, assigningTo: "meetingProcessing", activateText: { _ in throw CallError("fixture activation failure") })
            check(false, "wizard rejects failed text activation")
        } catch { }
        let durable = try ModelConnectionsStore.read(defaults: defaults)
        check(store.document == before && durable == before,
              "failed save-and-select preserves durable connection and binding")
        var activated: UUID?
        try store.save(text, assigningTo: "meetingProcessing", activateText: { activated = $0.id })
        check(activated == text.id && store.connection(for: "meetingProcessing")?.id == text.id,
              "save-and-select activates text before committing assignment")
        check(ModelConnectionKind.allCases.filter { $0.supports(.speech) } == [.cloud], "voice wizard only offers supported connection types")
        check(ModelConnectionKind.local.adapters(for: .dictation) == [.appleSpeech, .whisperCLI], "dictation wizard filters incompatible adapters")
        check(!ModelConnectionKind.local.adapters.contains(.ollama) && ModelConnectionKind.api.adapters.contains(.ollama), "Ollama connects through a server, independently of its location")
        var ollama = ModelConnectionRecord(adapter: .ollama)
        ollama.setupKind = ModelConnectionKind.local.rawValue
        check(ModelConnectionKind.owning(ollama) == .api, "existing Ollama connection remains reachable under server connections")
        check(ModelConnectionKind.program.adapters(for: .text) == [.codex, .claude, .textCommand], "text wizard filters incompatible programs")
        check(ModelConnectionKind.owning(local) == .local, "connection type survives save")
        let pages = PreferencesNavigation()
        pages.open(.models)
        pages.open(ModelTask.dictation.page)
        pages.open(.connectionFlow(.types(.dictation)))
        pages.open(.connectionFlow(.kind(.local, .dictation)))
        pages.open(.connectionFlow(.editor(local, .dictation, selectOnSave: true)))
        pages.finishConnection(for: .dictation)
        check(pages.page == ModelTask.dictation.page, "wizard returns to originating task")
        pages.back()
        check(pages.page == .models, "completed wizard returns through connections overview")
        pages.back()
        check(pages.page == .home, "connections overview returns to settings home")
        pages.open(.models)
        pages.open(.speechModel); pages.open(.directions)
        pages.open(.connectionFlow(.direction(.incoming)))
        pages.open(.connectionFlow(.types(.speech)))
        pages.finishConnection(for: .speech)
        check(pages.page == .connectionFlow(.direction(.incoming)), "voice connection retains direction origin")
        pages.start(.models); pages.open(.connectionFlow(.saved(local)))
        pages.returnTo(ModelTask.dictation.page)
        pages.back()
        check(pages.page == .models, "global assignment returns to connections before settings home")
        pages.back()
        check(pages.page == .home, "global assignment has one connections parent")
        pages.start(.home); pages.open(.models)
        pages.open(.connectionFlow(.types(nil))); pages.open(.connectionFlow(.saved(local)))
        pages.returnTo(.models)
        check(pages.page == .models, "global completion returns to connections without retaining wizard history")
        pages.back()
        check(pages.page == .home && !pages.canGoBack, "global completion retains only the settings parent")
    }
    private static func migration(defaults: UserDefaults, fixture: URL, check: @escaping (Bool, String) -> Void) throws {
        defer { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        let url = fixture.appendingPathComponent("processors.json")
        let backend: [String: Any] = ["type": "subscription", "provider": "custom", "model": "custom-model",
            "command": ["/tmp/text-fixture", "--custom-flag", "{output_file}"], "output": "file", "timeout_seconds": 42]
        let api: [String: Any] = ["type": "api", "protocol": "openai", "provider": "legacy_team", "model": "legacy-model",
            "base_url": "https://example.test/v1", "credential_env": "VOICE_LAB_LLM_KEY_LEGACY_TEAM"]
        let bytes = try JSONSerialization.data(withJSONObject: ["schema_version": 1, "default_backend": "legacy",
            "processors": [], "backends": ["legacy": backend, "api": api]])
        try bytes.write(to: url)
        defaults.removeObject(forKey: ModelConnectionsStore.storageKey)
        let first = ModelConnectionsStore.initial(defaults: defaults)
        let second = ModelConnectionsStore.initial(defaults: defaults)
        check(first == second, "legacy imports have stable identity")
        let imported = first.connections.first { $0.adapter == .textCommand }!
        let projected = try imported.textDraft().backend()
        check(projected["command"] as? [String] == backend["command"] as? [String] && projected["output"] as? String == "file", "legacy custom argv and file output preserved")
        check(imported.timeoutSeconds == 42 && !imported.executableTrusted && !imported.cloudAllowed, "import grants no command trust or cloud permission")
        let unchanged = try Data(contentsOf: url)
        check(first.bindings["meetingProcessing"] == nil && unchanged == bytes, "import does not activate or rewrite existing pipeline")
        check(first.connections.first { $0.model == "legacy-model" }?.keychainReference == "legacy_team", "legacy credential reference preserved without merging slots")
        defaults.removeObject(forKey: "VOICE_LAB_ASR_MODEL")
        var apiConnection = ModelConnectionRecord(adapter: .textAPI)
        apiConnection.name = "Projection"; apiConnection.model = "text-model"; apiConnection.cloudAllowed = true
        apiConnection.timeoutSeconds = 77
        var keys: [String: String] = [:]
        let keyed = ModelConnectionsStore(defaults: defaults, writeKey: { keys[$0] = $1 })
        try keyed.save(apiConnection, key: "fixture-project-key")
        let controller = MeetingProcessingController(configURL: url, defaults: defaults,
            storeKey: { _, _ in check(false, "projection must reuse scoped credential") }, loadKey: { keys[$0] ?? "" })
        try keyed.assignText(apiConnection.id) { try controller.activateModelConnection($0) }
        let projectedObject = try TranscriptHQDocument.json(url).0
        let selectedID = projectedObject["default_backend"] as? String
        let selected = (projectedObject["backends"] as? [String: [String: Any]])?[selectedID ?? ""]
        check(selectedID == "connection-" + apiConnection.id.uuidString && selected?["timeout_seconds"] as? Double == 77,
              "real text activation projects selected identity and timeout into pipeline")
        let config = TranscriptHQConfiguration(python: URL(fileURLWithPath: "/usr/bin/python3"), script: url, processors: url)
        let env = try config.childEnvironment(allowsCloud: true, inherited: [:], credential: { keys[$0] })
        let reference = keyed.connection(for: "meetingProcessing")!.keychainReference!
        check(env["VOICE_LAB_LLM_KEY_" + reference.uppercased()] == "fixture-project-key" && env.values.filter { $0 == "fixture-project-key" }.count == 1,
              "pipeline receives only the selected connection credential")
        let projectedData = try Data(contentsOf: url)
        check(controller.activeModel == "text-model" && !String(decoding: projectedData, as: UTF8.self).contains("fixture-project-key"),
              "active native model matches pipeline without writing secret to disk")
    }
}
