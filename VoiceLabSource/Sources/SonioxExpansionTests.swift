import Foundation

enum SonioxExpansionTests {
    @MainActor static func run() {
        let config = SonioxWire.setup(source: "en", target: "ru")
        SelfTests.assert(config["model"] as? String == "stt-rt-v6" && config["audio_format"] as? String == "pcm_s16le" && config["sample_rate"] as? Int == 24_000 && config["num_channels"] as? Int == 1, "Soniox STT uses raw 24k mono PCM")
        let translation = config["translation"] as? [String: String]
        SelfTests.assert(translation == ["type": "one_way", "target_language": "ru"] && config["api_key"] == nil, "Soniox uses target-only translation and no config credential")
        SelfTests.assert(SonioxWire.request(SonioxWire.sttURL, key: "test-key").value(forHTTPHeaderField: "Authorization") == "Bearer test-key", "Soniox uses upgrade Authorization header")
        let tts = SonioxWire.ttsSetup(target: "ru", streamID: "fixture")
        SelfTests.assert(tts["model"] as? String == "tts-rt-v2" && tts["audio_format"] as? String == "pcm_s16le" && tts["sample_rate"] as? Int == 24_000 && tts["stream_id"] as? String == "fixture", "Soniox TTS matches playback format")
        func token(_ text: String, _ final: Bool, _ status: String, _ language: String) -> [String: Any] {
            ["text": text, "is_final": final, "translation_status": status, "language": language]
        }
        let unstable = ["tokens": [token("Guess", false, "original", "en"), token("Гипотеза", false, "translation", "ru")]]
        SelfTests.assert((try? SonioxWire.tokens(unstable, target: "ru")) == [], "Soniox never speaks replaceable non-final tokens")
        let settled = ["tokens": [token("Hello", true, "original", "en"), token(" hello", true, "original", "en"), token("При", true, "translation", "ru"), token("вет", true, "translation", "ru"), token(" привет", true, "translation", "ru"), token("<end>", true, "none", "en")]]
        SelfTests.assert((try? SonioxWire.tokens(settled, target: "ru")) == [.source("Hello hello"), .translation("Привет привет"), .endpoint], "Soniox final fragments preserve subword whitespace and actual repetitions; endpoint is not text")
        let sameLanguage = ["tokens": [token("Да", true, "none", "ru"), token("<end>", true, "none", "ru"), token("bonjour", true, "none", "fr"), token("wrong target", true, "translation", "en")]]
        SelfTests.assert((try? SonioxWire.tokens(sameLanguage, target: "ru")) == [.source("Да"), .translation("Да"), .endpoint, .source("bonjour")], "Soniox passthrough only when non-translated text is already target language")
        let adapter = SonioxExpansion()
        let pcm = Data([0x00, 0x01, 0x02, 0x03])
        if case .data(let bytes)? = try? adapter.append(pcm) { SelfTests.assert(bytes == pcm, "Soniox sends binary PCM without conversion") }
        else { SelfTests.assert(false, "Soniox sends binary PCM") }
        SelfTests.assert((try? adapter.append(Data([1]))) == nil, "Soniox rejects malformed PCM16")
        do {
            _ = try SonioxWire.tokens(["error_code": 401, "error_type": "auth_failed", "error_message": "secret-key-fixture"], target: "ru")
            SelfTests.assert(false, "Soniox server errors are not swallowed")
        } catch {
            SelfTests.assert(!error.localizedDescription.contains("secret-key-fixture"), "Soniox sanitizes provider error text")
        }
        adapter.stop()
        SelfTests.assert(!adapter.pendingVoice, "Soniox stop releases pending voice")
    }
}
