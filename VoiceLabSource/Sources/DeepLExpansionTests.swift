import Foundation

// Deterministic protocol fixtures. No network, keychain, microphone or billing.
@MainActor enum DeepLExpansionTests {
    private static func check(_ condition: Bool, _ name: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL: DeepL: \(name)\n".utf8))
            exit(1)
        }
        print("PASS: DeepL: \(name)")
    }
    private static func rejects(_ block: () throws -> Void) -> Bool {
        do { try block(); return false } catch { return true }
    }
    static func run() {
        do {
            for pair in [("ru", "en"), ("en", "ru")] {
                let body = DeepLExpansion.sessionBody(source: pair.0, target: pair.1)
                check(body["source_language"] as? String == pair.0 &&
                      body["source_language_mode"] as? String == "fixed" &&
                      body["target_languages"] as? [String] == [pair.1] &&
                      body["target_media_languages"] as? [String] == [pair.1] &&
                      body["source_media_content_type"] as? String == "audio/pcm;encoding=s16le;rate=16000" &&
                      body["target_media_content_type"] as? String == "audio/pcm;encoding=s16le;rate=24000",
                      "native PCM speech-to-speech \(pair.0) → \(pair.1)")
            }
            let endpoint = try DeepLExpansion.validatedStreamingURL("wss://api.deepl.com/v3/voice/realtime/connect", token: "a+b/c==")
            check(endpoint.absoluteString.contains("a%2Bb/c%3D%3D"), "encode exact one-time token")
            for address in ["ws://api.deepl.com", "wss://evil.com",
                            "wss://deepl.com.evil.com", "wss://attacker-deepl.com",
                            "wss://api.deepl.com:8080", "wss://user@api.deepl.com",
                            "wss://api.deepl.com?token=another", "wss://api.deepl.com#fragment"] {
                check(rejects { _ = try DeepLExpansion.validatedStreamingURL(address, token: "fixture") },
                      "reject untrusted streaming URL")
            }

            let packet = Data([1, 0, 2, 0]).base64EncodedString()
            let event: [String: Any] = [
                "source_transcript_update": ["concluded": [["text": "Привет"]], "tentative": [["text": " черновик"]]],
                "target_transcript_update": ["language": "en-US", "concluded": [["text": "Hello"], ["text": " there", "start_time": 2]]],
                "target_media_chunk": ["language": "en", "headers": 0,
                                       "content_type": "audio/pcm; encoding=s16le; rate=24000;",
                                       "data": [packet, packet], "text": "Hello there"]
            ]
            let normalized = try DeepLExpansion.normalized(event, target: "en")
            check(normalized.count == 5, "concluded text + each complete PCM packet; no double-append of media text")
            check(normalized[0]["delta"] as? String == "Привет" &&
                  normalized[0]["type"] as? String == "session.input_transcript.delta" &&
                  normalized[1]["delta"] as? String == "Hello" &&
                  normalized[2]["delta"] as? String == " there" &&
                  normalized[2]["start_ms"] as? Int == 2 &&
                  normalized[3]["delta"] as? String == packet &&
                  normalized[3]["type"] as? String == "session.output_audio.delta" &&
                  normalized[4]["delta"] as? String == packet, "append-only normalization preserves stable text, timing and repeated PCM")
            check(try DeepLExpansion.normalized(["target_media_chunk": ["language": "ru", "data": [packet]]], target: "en").isEmpty,
                  "do not route audio for another target language")
            check(try DeepLExpansion.normalized(["target_transcript_update": ["language": "en", "tentative": [["text": "Draft"]]]], target: "en").isEmpty,
                  "do not append tentative text")
            let adapter = DeepLExpansion()
            let append = try Wire.decode(adapter.append(Data(repeating: 0, count: 4800)))
            let source = append["source_media_chunk"] as? [String: String]
            let pcm = Data(base64Encoded: source?["data"] ?? "")
            check(pcm?.count == 3200, "100ms internal 24k PCM → 100ms wire 16k PCM")
            check(rejects { _ = try adapter.append(Data([0, 1])) }, "reject incomplete frame group")
            check(rejects { _ = try DeepLExpansion.normalized(["target_media_chunk": ["data": [packet], "content_type": "audio/webm"]], target: "en") },
                  "reject unnegotiated audio format")
            check(rejects { _ = try DeepLExpansion.normalized(["target_media_chunk": ["data": ["AQ=="]]], target: "en") },
                  "reject malformed PCM16")
            check(rejects { _ = try DeepLExpansion.normalized(["end_of_stream": [:]], target: "en") }, "detect server termination")
            do {
                _ = try DeepLExpansion.normalized(["error": ["error_message": "fixture-secret"]], target: "en")
                check(false, "reject server error")
            } catch {
                check(!error.localizedDescription.contains("fixture-secret"), "sanitize provider errors")
            }
        } catch {
            check(false, "unexpected fixture error: \(error)")
        }
    }
}
