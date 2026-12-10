import Foundation

// Intercepts every request from the fixture's ephemeral session. The only permitted
// endpoint returns text SSE so any attempted synthesis fails the test.
final class CaptionTextFixture: URLProtocol {
    private static let lock = NSLock()
    private static var paths = [String]()
    static var requests: [String] { lock.withLock { paths } }
    private static var translation: ((String) -> String?)?
    private static var hold = false
    private static var held = [Int: () -> Void]()
    private var ordinal = 0
    static func reset(hold: Bool = false, translation: ((String) -> String?)? = nil) {
        lock.withLock { paths.removeAll(); held.removeAll(); self.hold = hold; self.translation = translation }
    }
    static func isHeld(_ index: Int) -> Bool { lock.withLock { held[index] != nil } }
    static func release(_ index: Int) {
        let deliver = lock.withLock { held.removeValue(forKey: index) }
        deliver?()
    }
    private func currentSegment() -> String? {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let input = request.httpBodyStream {
            input.open()
            defer { input.close() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            while bytes.count < 64_000 {
                let count = input.read(&chunk, maxLength: chunk.count)
                guard count >= 0 else { return nil }
                if count == 0 { break }
                bytes.append(contentsOf: chunk.prefix(count))
            }
        }
        guard let payload = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let value = payload["input"] as? String,
              let input = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any] else { return nil }
        return input["current_segment"] as? String
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { _ = Self.lock.withLock { Self.held.removeValue(forKey: ordinal) } }
    override func startLoading() {
        guard let url = request.url else { return }
        let requestNumber = Self.lock.withLock {
            Self.paths.append(url.path)
            self.ordinal = Self.paths.count
            return self.ordinal
        }
        guard url.path == "/v1/responses", request.value(forHTTPHeaderField: "Accept") == "text/event-stream" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let answer: String
        if let translated = Self.lock.withLock({ Self.translation }) {
            guard let source = currentSegment(), let target = translated(source) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData))
                return
            }
            answer = target
        } else {
            answer = requestNumber == 1 ? "Какой язык" : "Какой язык вы использовали?"
        }
        let events: [[String: Any]] = [
            ["type":"response.output_text.delta","delta":answer,"output_index":0,"content_index":0],
            ["type":"response.completed","response":["status":"completed","output":[["type":"message","content":[["type":"output_text","text":answer]]]]]]
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                      headerFields: ["Content-Type":"text/event-stream"])!
        let deliver = { [self] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for event in events {
                let data = try! JSONSerialization.data(withJSONObject: event)
                client?.urlProtocol(self, didLoad: Data("data: ".utf8) + data + Data("\n\n".utf8))
            }
            client?.urlProtocolDidFinishLoading(self)
        }
        let held = Self.lock.withLock {
            if Self.hold { Self.held[requestNumber] = deliver }
            return Self.hold
        }
        if !held { deliver() }
    }
}

@MainActor enum OpenAICaptionTests {
    static func run() {
        let check = SelfTests.assert
        let recognizers = SelectableModel.choices(for: .captionTranscription).map(\.engine)
        check(recognizers.contains(.openAICaptions) && Set(recognizers).isDisjoint(with: VoiceEngine.liveChoices),
              "chooser: standalone transcribers have their own selection role")
        for voice in VoiceEngine.liveChoices {
            check(ListeningMode.originalAndSubtitles.incomingEngine(subtitles: true, voice: voice) == voice &&
                  ListeningMode.originalAndSubtitles.incomingEngine(subtitles: true, voice: voice, recognizer: .openAICaptions) == .openAICaptions &&
                  ListeningMode.translationOnly.incomingEngine(subtitles: true, voice: voice, recognizer: .openAICaptions) == voice &&
                  ListeningMode.originalAndSubtitles.incomingEngine(subtitles: false, voice: voice) == nil &&
                  ListeningMode.translationOnly.incomingEngine(subtitles: true, voice: voice) == voice &&
                  ListeningMode.mixed.incomingEngine(subtitles: false, voice: voice) == voice,
                  "captions: toggle subtitles and return to the selected voice model (\(voice.rawValue))")
        }
        let captionProfile = ListeningMode.originalAndSubtitles.incomingEngine(subtitles: true, voice: .liveTechnical)!
        let spokenProfile = ListeningMode.translationOnly.incomingEngine(subtitles: true, voice: .liveTechnical)!
        let silent = Flow(rendersAudio: false, engine: captionProfile)
        let voiced = Flow(rendersAudio: true, engine: spokenProfile)
        var displayed = "", spokenText = ""
        silent.onText = { if $0 { displayed += $1 } }
        voiced.onText = { if $0 { spokenText += $1 } }
        for delta in ["Какой язык ", "вы использовали ", "для бэкенда?"] {
            let event = ["type": "session.output_transcript.delta", "delta": delta]
            try! silent.consumeTranslation(event)
            try! voiced.consumeTranslation(event)
        }
        try! silent.consumeTranslation(["type": "session.output_audio.delta", "delta": Data(repeating: 3, count: 1920).base64EncodedString()])
        check(silent.engine == voiced.engine && displayed == "Какой язык вы использовали для бэкенда?" && displayed == spokenText &&
              silent.playback == nil && !silent.snapshot().renderedVoice, "Technical captions use the voice transcript stream and never play returned PCM")
        silent.close(); voiced.close()
        check(!VoiceEngine.liveChoices.contains(.openAICaptions),
              "captions: internal text route is independent of the voice-model chooser")
        for language in ["en","ru"] {
            let session = OpenAICaptions.configuration(source: language)["session"] as? [String:Any]
            let audio = session?["audio"] as? [String:Any]
            let input = audio?["input"] as? [String:Any]
            let asr = input?["transcription"] as? [String:Any]
            let format = input?["format"] as? [String:Any]
            check(session?["type"] as? String == "transcription" && audio?["output"] == nil &&
                  (asr?["languages"] as? [String]) == [language] && format?["rate"] as? Int == 24_000,
                  "captions: transcribe the selected \(language) audio without requesting provider speech")
        }
        var boundary = CaptionTurnBoundary()
        check(!boundary.shouldCommit(bytes: 1_920, level: 0.65) &&
              !boundary.shouldCommit(bytes: 6 * 1_920, level: 0) &&
              boundary.shouldCommit(bytes: 1_920, level: 0),
              "captions: flush after a short end-of-phrase pause")
        check(!boundary.shouldCommit(bytes: 1_920, level: 0),
              "captions: reset between turns instead of committing each silent packet")

        var turns = CaptionTranscriptTurns()
        do {
            _ = try turns.receive(["type":"conversation.item.input_audio_transcription.delta","item_id":"A","delta":"How"])
            check(turns.draft == "How", "captions: English original appears on the first ASR delta")
            _ = try turns.receive(["type":"input_audio_buffer.committed","item_id":"A"])
            let early = try turns.receive(["type":"conversation.item.input_audio_transcription.completed","item_id":"B","transcript":"Next."])
            _ = try turns.receive(["type":"input_audio_buffer.committed","item_id":"B"])
            let ordered = try turns.receive(["type":"conversation.item.input_audio_transcription.completed","item_id":"A","transcript":"How soon?"])
            let duplicate = try turns.receive(["type":"conversation.item.input_audio_transcription.completed","item_id":"A","transcript":"How soon?"])
            check(early.isEmpty && ordered == ["How soon?","Next."] && duplicate.isEmpty && turns.draft.isEmpty,
                  "captions: out-of-order completions reconcile drafts once in spoken order")
        } catch { check(false, "captions: ordered ASR events should parse") }
    }

    static func verifyStreaming() async {
        let check = SelfTests.assert
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [CaptionTextFixture.self]
        let session = URLSession(configuration: cfg)
        CaptionTextFixture.reset()
        let flow = Flow(rendersAudio: false, engine: .openAICaptions)
        let captions = OpenAICaptions(key: "fixture", target: "ru", session: session)
        defer { captions.stop(); flow.close(); session.invalidateAndCancel() }
        var sources = [String](), targets = [String]()
        flow.onText = { translated, text in
            if translated { targets.append(text) } else { sources.append(text) }
        }
        func waitFor(_ condition: () -> Bool) async -> Bool {
            let end = ContinuousClock.now.advanced(by: .seconds(3))
            while !condition() && ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
            return condition()
        }
        do {
            // Hold both HTTP replies until the final recognition arrives.
            // A full-turn request must not erase the earlier in-flight prefix.
            CaptionTextFixture.reset(hold: true)
            let partial = "Which language"
            let final = "Which language did you use?"
            try captions.receive(["type":"conversation.item.input_audio_transcription.delta","item_id":"A","delta":partial], flow: flow)
            check(await waitFor { CaptionTextFixture.isHeld(1) } && captions.draftSource == partial &&
                  sources.isEmpty && targets.isEmpty,
                  "captions: two words start provisional translation before the speech turn ends")
            try captions.receive(["type":"input_audio_buffer.committed","item_id":"A"], flow: flow)
            try captions.receive(["type":"conversation.item.input_audio_transcription.completed","item_id":"A","transcript":final], flow: flow)
            check(await waitFor { CaptionTextFixture.isHeld(2) } && CaptionTextFixture.isHeld(1),
                  "captions: matching prefix remains in flight alongside final translation")
            CaptionTextFixture.release(1)
            check(await waitFor { captions.draftTranslation == "Какой язык" } && targets.isEmpty,
                  "captions: delayed preliminary Russian text is visible while final translation is pending")
            CaptionTextFixture.release(2)
            check(await waitFor { !targets.isEmpty } && sources == [final] &&
                  targets == ["Какой язык вы использовали?"] && captions.draftTranslation.isEmpty,
                  "captions: final bilingual transcript replaces provisional text without repetition")
            check(CaptionTextFixture.requests == ["/v1/responses","/v1/responses"] &&
                  flow.stats.received == 0 && !flow.stats.renderedVoice && flow.playback == nil,
                  "captions: only streamed text translation was requested and no audio was produced")
            // Simulate a transport error on the speculative translation. The same
            // words can subsequently become the final ASR result without revision.
            let confirmed = "Please wait."
            var attempts = 0
            CaptionTextFixture.reset { source in
                guard source == confirmed else { return nil }
                attempts += 1
                return attempts == 1 ? nil : "Подождите."
            }
            try captions.receive(["type":"conversation.item.input_audio_transcription.delta","item_id":"B","delta":confirmed], flow: flow)
            check(await waitFor { CaptionTextFixture.requests.count == 1 },
                  "captions: provisional request attempted before final recognition")
            try captions.receive(["type":"input_audio_buffer.committed","item_id":"B"], flow: flow)
            try captions.receive(["type":"conversation.item.input_audio_transcription.completed","item_id":"B","transcript":confirmed], flow: flow)
            check(await waitFor { flow.stats.text.hasSuffix("Подождите.") } && CaptionTextFixture.requests.count == 2 &&
                  flow.phase != .failed,
                  "captions: failed preview retries confirmed source once and keeps the flow alive")
        } catch { check(false, "captions: end-to-end offline text fixture failed") }
    }
}
