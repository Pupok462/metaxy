import Foundation

@MainActor private final class FakeDictationProvider: DictationProvider {
    var onFailure: ((String) -> Void)?
    var calls: [String] = []
    var fail = false
    var suspended: CheckedContinuation<Void, Never>?
    var suspendStart = false
    func start() async throws {
        calls.append("start")
        if suspendStart { await withCheckedContinuation { suspended = $0 } }
        if fail { throw CallError("Synthetic dictation failure") }
    }
    func stop() async throws {
        calls.append("stop")
        if fail { throw CallError("Synthetic dictation failure") }
    }
}

@MainActor enum DictationProviderTests {
    static func run() async {
        let check = SelfTests.assert
        let absent = DictationSession()
        let feedback = await absent.toggle()
        check(feedback != nil && absent.state == .unavailable && !absent.state.isActive, "dictation: absent provider gives feedback without fake active state")
        let suite = "test.voicelab.dictation-action." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = Interpreter(defaults: defaults)
        vm.dictationProviderFactory = { nil }
        let configured = Interpreter(defaults: defaults)
        check(configured.dictation.state == .idle, "dictation: native provider is available by default without opening microphone")
        var hudItems: [SystemHUDItem] = []
        vm.dictationFeedback = { hudItems.append($0) }
        WheelAction.dictation.perform(on: vm, settings: {})
        await Task.yield()
        check(vm.dictation.state == .unavailable && !vm.dictation.state.isActive, "wheel action: unavailable dictation stays inactive after its tap")
        check(hudItems.count == 1 && hudItems[0].kind == .confirmation && hudItems[0].title == "Диктовка не настроена"
            && hudItems[0].symbol == "mic.slash", "dictation: unavailable tap routes one honest confirmation through shared HUD")
        let provider = FakeDictationProvider()
        let session = DictationSession(provider: provider)
        check(session.state == .idle, "dictation: configured provider starts idle")
        let start = await session.toggle()
        check(start == nil && session.state == .active && provider.calls == ["start"], "dictation: active only after successful provider start")
        let stop = await session.toggle()
        check(stop == nil && session.state == .idle && provider.calls == ["start", "stop"], "dictation: second tap stops same provider")
        provider.fail = true
        let failure = await session.toggle()
        check(failure != nil && !session.state.isActive, "dictation: failed start cannot claim active capture")
        provider.fail = false
        provider.suspendStart = true
        let task = Task { await session.toggle() }
        while provider.suspended == nil { await Task.yield() }
        let count = provider.calls.count
        check(session.state == .starting && !session.state.isActive, "dictation: pending start is not active")
        _ = await session.toggle()
        check(provider.calls.count == count, "dictation: rapid taps cannot open duplicate captures")
        provider.suspended?.resume(); provider.suspended = nil
        _ = await task.value
        check(session.state == .active, "dictation: completion activates the one pending capture")
        provider.fail = true
        _ = await session.toggle()
        check(!session.state.isActive, "dictation: stop failure reports failure without retaining active display")
        provider.fail = false
        provider.suspendStart = false
        _ = await session.toggle()
        provider.onFailure?("Capture disappeared")
        check(session.state == .failed("Capture disappeared"), "dictation: asynchronous capture failure clears active state")
        provider.suspendStart = true
        let failedStart = Task { await session.toggle() }
        while provider.suspended == nil { await Task.yield() }
        provider.onFailure?("Capture failed during startup")
        provider.suspended?.resume(); provider.suspended = nil
        _ = await failedStart.value
        check(session.state == .failed("Capture failed during startup"), "dictation: late start completion cannot erase asynchronous failure")
        do {
            let config = STTConfiguration(connectionID: UUID(), adapter: .appleSpeech, locale: "ru-RU")
            let environment = try STTRuntime.environment(configuration: config, credential: "synthetic-stt-secret", inherited: ["PATH": "/usr/bin", "OTHER_API_KEY": "must-not-inherit"])
            check(environment["OTHER_API_KEY"] == nil && environment["METAXY_STT_KEY"] == "synthetic-stt-secret", "dictation: only selected credential crosses child boundary")
            check(environment["METAXY_STT_CONFIG"]?.contains("synthetic-stt-secret") == false, "dictation: credential is not serialized into configuration")
            let snapshot = try JSONDecoder().decode(STTConfiguration.self, from: Data(environment["METAXY_STT_CONFIG"]!.utf8))
            check(snapshot == config, "dictation: adapter receives exact immutable configuration")
        } catch { check(false, "dictation: configuration snapshot \(error)") }
    }
}
