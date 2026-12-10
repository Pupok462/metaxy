import Foundation

@MainActor enum OpenAICaptionSmoke {
    /// Drive the same incoming text-only Flow and transcript callbacks as a call.
    /// All microphone, system audio capture and rendering devices stay closed.
    static func run(key: String, textKey: String = "", engine: VoiceEngine = .openAICaptions, eleven: String = "", workspace: String = "", switchOn speaker: Device? = nil, progress: @escaping (String) -> Void) async throws -> String {
        let pcm = try ProviderSmoke.rawPCM("en")
        let flow = Flow(rendersAudio: false, engine: engine)
        let packets = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingOldest(64))
        flow.continuation = packets.continuation
        var sourceFinal = "", targetFinal = ""
        var failure: String?
        flow.onFailure = { failure = $0 }
        defer { flow.close(); packets.continuation.finish() }
        progress("Проверяем английскую речь и русский перевод · " + engine.title)
        try await flow.connect(key: key, language: "ru", source: "en", eleven: eleven, textKey: textKey, workspace: workspace)
        let start = ProcessInfo.processInfo.systemUptime
        var offset = 0
        var firstSource: Double?
        var firstTarget: Double?
        flow.onText = { translated, text in
            if translated { targetFinal += text } else { sourceFinal += text }
            if engine != .openAICaptions, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                if translated, firstTarget == nil { firstTarget = elapsed }
                if !translated, firstSource == nil { firstSource = elapsed }
            }
        }
        flow.onCaptionDraft = { translated, display in
            guard !display.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let latency = ProcessInfo.processInfo.systemUptime - start
            if translated, firstTarget == nil, targetFinal.isEmpty {
                firstTarget = latency
                progress("Русские субтитры · " + display)
            } else if !translated, firstSource == nil, sourceFinal.isEmpty {
                firstSource = latency
                progress("Английские субтитры · " + display)
            }
        }
        if let speaker {
            // Exercise real headphone output on one connected flow, with
            // fixture PCM only. The synthetic source has no original to mute.
            for mode in [ListeningMode.mixed,.originalAndSubtitles,.mixed] {
                try flow.applyIncomingPresentation(mode,speaker:speaker,volume:0.35,setMute:{ _ in })
                guard flow.rendersAudio == mode.playsAudio, (flow.playback != nil) == mode.playsAudio else {
                    throw CallError("Не удалось переключить озвучку тестовой фразы.")
                }
            }
        }
        flow.start(packets.stream)
        let frameBytes = 1_920
        while ProcessInfo.processInfo.systemUptime - start < 35 {
            try Task.checkCancellation()
            if let failure { throw CallError(failure) }
            let end = min(offset + frameBytes, pcm.count)
            var frame = pcm.subdata(in: offset..<end)
            offset = end
            frame.append(Data(repeating: 0, count: frameBytes - frame.count))
            guard case .enqueued = packets.continuation.yield(CapturedPCM(data: frame)) else {
                throw CallError("Очередь синтетического аудио недоступна.")
            }
            try await Task.sleep(for: .milliseconds(40))
            let stats = flow.snapshot()
            guard speaker != nil || ((engine != .openAICaptions || stats.received == 0) && flow.collectedAudio.isEmpty && !stats.renderedVoice && flow.playback == nil) else {
                throw CallError("Режим субтитров получил или воспроизвёл голос.")
            }
            if offset == pcm.count, (speaker == nil || stats.renderedVoice),
               (engine != .openAICaptions || sourceFinal.lowercased().contains("language")),
               targetFinal.range(of: "[А-Яа-яЁё]", options: .regularExpression) != nil,
               targetFinal.lowercased().contains("язык"),
               engine == .openAICaptions || ["бэкенд", "бэкен", "бэкэнд", "бекенд", "backend", "серверн"].contains(where: targetFinal.lowercased().contains) {
                guard let firstTarget, engine != .openAICaptions || firstSource != nil else {
                    throw CallError("Финальные субтитры получены, но промежуточный английский или русский текст не появился.")
                }
                let sourceTiming = firstSource.map { String(format: " · английский текст %.2f с", $0) } ?? ""
                if speaker != nil {
                    return "PASS · озвучка вкл/выкл/вкл на одном соединении · русский текст и вывод голоса подтверждены"
                }
                return "PASS · " + engine.title + sourceTiming + String(format: " · русский %.2f с · локальное воспроизведение 0 с", firstTarget) + "\nEN · " + sourceFinal + "\nRU · " + targetFinal
            }
        }
        let en = sourceFinal.isEmpty ? "нет" : sourceFinal
        let ru = targetFinal.isEmpty ? "нет" : targetFinal
        throw CallError("За 35 секунд проверка не получила оба полных субтитра. EN · " + en + "\nRU · " + ru)
    }
}
