import Foundation

@MainActor enum OpenAIMonologueTests {
    private struct Cue: Sendable {
        let id: String
        let source: String
        let target: String

        init(_ index: Int) {
            id = "TKT-\(4_100 + index)"
            switch index % 4 {
            case 0:
                source = "\(id) Deploy Kubernetes v1.29.\(index) to staging."
                target = "\(id) Разверните Kubernetes v1.29.\(index) на стенде."
            case 1:
                source = "\(id) The p95 threshold is \(90 + index).5 ms; correction,"
                target = "\(id) Порог p95 равен \(90 + index).5 мс; поправка,"
            case 2:
                source = "\(id) use \(90 + index).25 ms without retries."
                target = "\(id) используйте \(90 + index).25 мс без повторов."
            default:
                source = "\(id) POST /v2/jobs returned HTTP 429 for tenant \(600 + index)."
                target = "\(id) POST /v2/jobs вернул HTTP 429 для клиента \(600 + index)."
            }
        }
    }

    /// 156 seconds of microphone samples on a deterministic virtual clock. The ASR
    /// peer supplies recognitions for each actual commit, with reordered completions.
    /// HTTP interception exercises the real MT queue, JSON body and SSE assembler.
    static func run() async {
        let check = SelfTests.assert
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [CaptionTextFixture.self]
        let session = URLSession(configuration: cfg)
        let cues = (0..<100).map(Cue.init)
        CaptionTextFixture.reset { current in
            var remainder = current[...]
            var result = [String]()
            while !remainder.isEmpty {
                remainder = remainder.drop(while: { $0.isWhitespace })
                if remainder.isEmpty { break }
                guard let cue = cues.first(where: { remainder.hasPrefix($0.source) }) else { return nil }
                result.append(cue.target)
                remainder = remainder.dropFirst(cue.source.count)
            }
            return result.isEmpty ? nil : result.joined(separator: "\n")
        }
        let flow = Flow(rendersAudio: false, engine: .openAICaptions)
        let adapter = OpenAICaptions(key: "fixture", target: "ru", session: session)
        defer { adapter.stop(); flow.close(); session.invalidateAndCancel(); CaptionTextFixture.reset() }

        var sourceText = "", targetText = ""
        flow.onText = { translated, text in
            if translated { targetText += text } else { sourceText += text }
        }
        let block = 960  // 40 ms at 24 kHz
        func tone(_ amplitude: Float) -> Data {
            AudioCodec.encode((0..<block).map { sin(Float($0) * 0.12) * amplitude })
        }
        let normal = tone(0.2), quiet = tone(0.0006), silence = tone(0)
        let normalLevel = Flow.level(normal), quietLevel = Flow.level(quiet)
        var commitTicks = [Int]()
        var firstSignalTick: Int?
        var longestVoicedTurn = 0
        var waiting = [Cue]()
        func completeOutOfOrder() throws {
            for cue in waiting.reversed() {
                let event: [String: Any] = ["type": "conversation.item.input_audio_transcription.completed",
                                            "item_id": cue.id, "transcript": cue.source]
                try adapter.receive(event, flow: flow)
                try adapter.receive(event, flow: flow)
            }
            waiting.removeAll()
        }
        do {
            for tick in 0..<3_900 {
                // 33.6 s of continuous, very quiet speech between normal segments;
                // short pauses elsewhere exercise both pause and hard boundaries.
                let quietSection = (1_050..<1_890).contains(tick)
                let pausing = tick >= 3_887 || (!quietSection && tick % 470 >= 460)
                let frame = pausing ? silence : quietSection ? quiet : normal
                let level = pausing ? 0 : quietSection ? quietLevel : normalLevel
                if !pausing && firstSignalTick == nil { firstSignalTick = tick }
                guard adapter.shouldCommit(frame, level: level) else { continue }
                if let first = firstSignalTick {
                    longestVoicedTurn = max(longestVoicedTurn, tick + 1 - first)
                }
                firstSignalTick = nil
                let cue = cues[commitTicks.count]
                commitTicks.append(tick + 1)
                try adapter.receive(["type": "conversation.item.input_audio_transcription.delta",
                                     "item_id": cue.id, "delta": cue.id], flow: flow)
                try adapter.receive(["type": "input_audio_buffer.committed", "item_id": cue.id], flow: flow)
                waiting.append(cue)
                if waiting.count == 4 { try completeOutOfOrder() }
            }
            try completeOutOfOrder()
        } catch {
            check(false, "monologue: accepts all committed ASR items while translation is delayed")
            return
        }
        check(commitTicks.count > 24 && longestVoicedTurn <= 125 && (commitTicks.last ?? 0) >= 3_880,
              "monologue: 156 s of simulated mic input including 33.6 s of quiet speech, bounded phrase latency")
        let spoken = Array(cues.prefix(commitTicks.count))
        let expectedSource = spoken.map(\.source).joined(separator: "\n")
        let expectedTarget = spoken.map(\.target).joined(separator: "\n")
        check(sourceText == expectedSource,
              "monologue: reordered and repeated recognitions preserve every technical identifier and self-correction")
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while targetText != expectedTarget && !flow.isClosed && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(targetText == expectedTarget && targetText == flow.stats.text && !flow.isClosed,
              "monologue: queued captions catch up after a delay, with every phrase translated once in spoken order")
        let requests = CaptionTextFixture.requests
        check(!requests.isEmpty && requests.count < spoken.count && requests.allSatisfy { $0 == "/v1/responses" } &&
              flow.stats.received == 0 && !flow.stats.renderedVoice && flow.playback == nil,
              "monologue: large backlog uses batched text translation and never requests speech synthesis")
    }
}
