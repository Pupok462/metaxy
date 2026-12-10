import Foundation

/// The stock mono fixture follows the production input pump and receiver.
/// No recording, microphone, output device, or conferencing app is opened.
@MainActor enum WarmResumeSmoke {
    static func run(key: String, progress: @escaping (String) -> Void) async throws -> String {
        progress("Сравниваем Technical, непрерывный Technical и быстрый профиль на двух репликах с паузой 20 с.")
        async let current = report(key: key, label: "Technical с автопаузой", automaticPause: true, engine: .liveTechnical)
        async let continuous = report(key: key, label: "Technical непрерывно", automaticPause: false, engine: .liveTechnical)
        async let fast = report(key: key, label: "Быстрый", automaticPause: false, engine: .translate)
        let results = await [current, continuous, fast]
        try Task.checkCancellation()
        return results.joined(separator: "\n")
    }

    private static func report(key: String, label: String, automaticPause: Bool, engine: VoiceEngine) async -> String {
        do {
            let values = try await measure(key: key, automaticPause: automaticPause, engine: engine)
            return String(format: "%@: PASS · первый голос после паузы %.2f с · отправлено %.2f из 16 с тишины.", label, values.voice, values.idle)
        } catch {
            return label + ": " + error.localizedDescription
        }
    }

    private static func measure(key: String, automaticPause: Bool, engine: VoiceEngine = .liveTechnical) async throws -> (idle: Double, voice: Double) {
        // Repeat a complete question to compare identical acoustic onsets.
        let phrase = try ProviderSmoke.rawPCM("ru")
        let flow = Flow(rendersAudio: false, engine: engine, automaticLiveInputPause: automaticPause)
        flow.direction = .outgoing
        flow.capture = FakeCapture()
        flow.collectsAudio = true
        let stream = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingOldest(128))
        flow.continuation = stream.continuation
        defer { stream.continuation.finish(); flow.close() }
        try await flow.connect(key: key, language: "en", source: "ru")
        flow.start(stream.stream)
        let zero = Data(repeating: 0, count: 1920)
        let clock = ContinuousClock()
        var deadline = clock.now
        var resumedAt: ContinuousClock.Instant?
        var previousVoiced = 0.0
        var firstNewVoice: Double?
        func put(_ frame: Data) async throws {
            try Task.checkCancellation()
            guard !flow.isClosed else { throw CallError(flow.status) }
            guard case .enqueued = stream.continuation.yield(CapturedPCM(data: frame)) else {
                throw CallError("Тестовый поток захвата переполнен.")
            }
            deadline = max(deadline.advanced(by: .milliseconds(40)), clock.now)
            try await clock.sleep(until: deadline)
            if let resumedAt, firstNewVoice == nil, flow.snapshot().providerVoicedSeconds > previousVoiced {
                let elapsed = resumedAt.duration(to: clock.now).components
                firstNewVoice = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            }
        }
        func speak(_ phrase: Data) async throws {
            for offset in stride(from: 0, to: phrase.count, by: 1920) {
                var frame = Data(phrase[offset..<min(offset+1920, phrase.count)])
                frame.append(Data(repeating: 0, count: 1920-frame.count))
                try await put(frame)
            }
        }
        func quiet(_ frames: Int) async throws {
            for _ in 0..<frames { try await put(zero) }
        }
        try await speak(phrase)
        try await quiet(100)
        let before = flow.snapshot().sent
        try await quiet(400)
        let idleAudio = flow.snapshot().sent - before
        guard !automaticPause || (flow.microphoneWaitingForSpeech && idleAudio < 0.08) else {
            throw CallError(String(format: "API не подтвердил ожидание: за 16 с паузы ушло %.2f с PCM.", idleAudio))
        }
        let initial = flow.snapshot()
        guard ProviderSmoke.translatedArchitectureQuestion(initial.text), initial.providerVoicedSeconds > 0 else {
            throw CallError("Первая реплика: " + (initial.text.isEmpty ? "текст отсутствует" : String(initial.text.suffix(160))) + String(format: " · голос %.2f с", initial.providerVoicedSeconds))
        }
        resumedAt = clock.now
        previousVoiced = initial.providerVoicedSeconds
        try await speak(phrase)
        for _ in 0..<350 {
            let now = flow.snapshot()
            if let firstNewVoice,
               ProviderSmoke.translatedArchitectureQuestion(String(now.text.dropFirst(initial.text.count))) {
                return (idleAudio, firstNewVoice)
            }
            try await put(zero)
        }
        let second = String(flow.snapshot().text.dropFirst(initial.text.count))
        throw CallError("После паузы: " + (second.isEmpty ? "текст отсутствует" : String(second.suffix(160))) + (firstNewVoice == nil ? " · голос отсутствует" : " · голос получен"))
    }
}
