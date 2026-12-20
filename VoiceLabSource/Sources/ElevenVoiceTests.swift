import Foundation

@MainActor enum ElevenVoiceTests {
    static func run() {
        func check(_ value: Bool, _ label: String) { SelfTests.assert(value, "Eleven own voice: " + label) }
        check(VoiceEngine.cascade.supportsWarmMicrophone, "hold uses sample-bounded input and drains after key-up")
        var turn = CascadeTurnProgress()
        turn.sentCommit(final: false)
        turn.receivedCommit(hasText: true)
        turn.sentCommit(final: true)
        check(!turn.finished, "earlier translated audio cannot finish an unacknowledged final commit")
        turn.completedPhrase()
        check(!turn.finished, "completed TTS still waits for the final ASR acknowledgement")
        turn.receivedCommit(hasText: true)
        check(!turn.finished, "final phrase remains owned through translation and synthesis")
        turn.completedPhrase()
        check(turn.finished, "release completes only after every admitted phrase is synthesized")
        var silent = CascadeTurnProgress()
        silent.sentCommit(final: true)
        silent.receivedCommit(hasText: false)
        check(silent.finished, "empty final transcript releases without waiting for nonexistent audio")
        let short = Cascade(target: "en", eleven: "synthetic", textKey: "synthetic", session: .shared)
        check(!short.prepareCommit(sampleCount: 1_440, level: 0.8), "short speech is buffered before release")
        for _ in 0..<3 { _ = short.prepareCommit(sampleCount: 1_440, level: 0, finishing: true) }
        check(!short.turn.finalCommitPrepared, "tiny segments collect sealed silence before commit")
        check(short.prepareCommit(sampleCount: 1_440, level: 0, finishing: true) && short.turn.commits == 1,
              "key-up explicitly commits a phrase shorter than the automatic clause boundary")
        check(!short.prepareCommit(sampleCount: 1_440, level: 0, finishing: true) && short.turn.commits == 1,
              "post-release clocks never duplicate the final commit")
        let suite = "local.metaxy.eleven-voice-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let empty = ElevenVoiceSettings(defaults: defaults)
        check(empty.voice(for: .outgoing) == elevenVoice && empty.voice(for: .incoming) == elevenVoice,
              "empty settings preserve standard voice")
        do {
            let settings = try ElevenVoiceSettings(id: "  SyntheticVoice1234567  ", name: " Demo ")
            settings.save(in: defaults)
            let restored = ElevenVoiceSettings(defaults: defaults)
            check(restored == settings && restored.name == "Demo", "trimmed local selection survives reopening")
            check(restored.voice(for: .outgoing) == "SyntheticVoice1234567" && restored.voice(for: .incoming) == elevenVoice,
                  "personal voice is restricted to outgoing translation")
            let request = try ElevenVoiceSettings.request(text: "Good morning.", target: "en", key: "synthetic-key",
                                                         voice: restored.voice(for: .outgoing), ownVoicePreset: true)
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let preset = body["voice_settings"] as? [String: Double]
            check(request.url?.path == "/v1/text-to-speech/SyntheticVoice1234567/stream" &&
                  request.url?.query == "output_format=pcm_24000" && request.httpMethod == "POST",
                  "accepted cascade uses selected HTTP voice and PCM at 24 kHz")
            check(body["model_id"] as? String == "eleven_v4_turbo" && body["language_code"] as? String == "en" &&
                  preset?["stability"] == 0.5 && preset?["similarity_boost"] == 0.75,
                  "speech preset matches accepted demo")
            check(request.value(forHTTPHeaderField: "xi-api-key") == "synthetic-key", "key remains in request header")
            let cascade = Cascade(target: "en", eleven: "synthetic", textKey: "synthetic", session: .shared,
                                  voice: restored.voice(for: .outgoing))
            check(cascade.voice == restored.id, "cascade keeps voice snapshot for its session")
            let reset = try ElevenVoiceSettings(id: "", name: "")
            reset.save(in: defaults)
            check(ElevenVoiceSettings(defaults: defaults).voice(for: .outgoing) == elevenVoice, "clear restores standard voice")
        } catch { check(false, "valid voice configuration: \(error.localizedDescription)") }
        for bad in ["../voice", "voice?key=x", "voice/other", "голос", String(repeating: "a", count: 129)] {
            do { _ = try ElevenVoiceSettings(id: bad, name: ""); check(false, "reject unsafe path") }
            catch { check(true, "invalid Voice ID cannot alter request path") }
        }
        defaults.set("../corrupt", forKey: ElevenVoiceSettings.idKey)
        check(ElevenVoiceSettings(defaults: defaults).voice(for: .outgoing) == elevenVoice, "invalid persisted ID falls back safely")
        check(VoiceEngine.liveChoices.contains(.cascade) && VoiceProfile.ownVoice.incoming == .cascade && VoiceProfile.ownVoice.outgoing == .cascade,
              "own voice is selectable and maps both translation directions")
        check(StudioCredential.eleven.requiredCapabilities(for: .cascade) == [.elevenScribe, .elevenTTS] &&
              StudioCredential.eleven.requiredCapabilities(for: .streamingCascadeWS) == [.elevenScribe, .elevenDialogue],
              "HTTP cascade does not require Dialogue WS entitlement")
    }
}
