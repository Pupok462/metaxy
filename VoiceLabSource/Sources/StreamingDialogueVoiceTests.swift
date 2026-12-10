import Foundation

@MainActor enum StreamingDialogueVoiceTests {
    private static func check(_ condition: Bool, _ message: String) {
        guard condition else { FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8)); exit(1) }
        print("PASS: \(message)")
    }
    private static func object(_ json: String) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
    }
    private static func parse(_ json: String) throws -> DialogueVoiceFrame {
        try DialogueVoiceWire.parse(Data(json.utf8))
    }
    private static func pcm(_ data: Data, final: Bool = false) throws -> DialogueVoiceFrame {
        try parse("{\"audio\":\"\(data.base64EncodedString())\",\"is_final\":\(final ? "true" : "false")}")
    }

    static func run() {
        do {
            let request = DialogueVoiceWire.request(target: "ru", key: "fake-offline-key")
            let url = request.url!
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            check(url.scheme == "wss" && url.host == "api.elevenlabs.io" && url.path == "/v1/text-to-dialogue/stream-input", "dialogue WS: dedicated TTD endpoint (not generic TTS)")
            check(q.contains(URLQueryItem(name: "model_id", value: "eleven_v4_turbo")) && q.contains(URLQueryItem(name: "output_format", value: "pcm_24000")) && q.contains(URLQueryItem(name: "language_code", value: "ru")), "dialogue WS: v4 Turbo, PCM24, target language")
            check(request.value(forHTTPHeaderField: "xi-api-key") == "fake-offline-key" && !url.absoluteString.contains("fake-offline-key"), "dialogue WS: auth only in header")
            let registration = try object(DialogueVoiceWire.registration(voice: "voice-test"))
            check(registration["voices"] as? [String] == ["voice-test"] && registration.count == 1, "dialogue WS: single registered voice")
            let input = try object(DialogueVoiceWire.input("Нет, 3.14 ms.", voice: "voice-test"))
            let first = (input["inputs"] as? [[String: Any]])?.first
            check(first?["text"] as? String == "Нет, 3.14 ms. " && first?["voice_id"] as? String == "voice-test" && first?["new_turn"] as? Bool == false, "dialogue WS: immutable text, token separator, same turn")
            check(try object(DialogueVoiceWire.flush())["flush"] as? Bool == true, "dialogue WS: explicit short-buffer flush")
            check(try object(DialogueVoiceWire.keepAlive())["keep_alive"] as? Bool == true, "dialogue WS: idle keepalive without generation")
            check(try object(DialogueVoiceWire.close())["close_socket"] as? Bool == true, "dialogue WS: explicit final socket flush")

            for bad in ["not JSON", "[]", "{}", "{\"error\":\"sensitive text\"}", "{\"status_code\":401}",
                        "{\"type\":\"error\"}", "{\"audio\":\"not base64!\"}", "{\"is_final\":1}", "{\"is_final_audio_for_turn\":\"true\"}"] {
                do { _ = try parse(bad); check(false, "dialogue WS: invalid/error frame rejected") }
                catch { check(!error.localizedDescription.contains("sensitive text"), "dialogue WS: invalid/error frame rejected without leaking body") }
            }

            let source = Data((0..<(2 * 1920 + 42)).map { UInt8(truncatingIfNeeded: $0) })
            var assembler = DialogueVoiceAudioAssembler()
            // First sample split between JSON frames; one marker after a short
            // flush is not an end-of-source indication.
            check(try assembler.consume(pcm(Data(source.prefix(1))), closeRequested: false).isEmpty, "dialogue WS: carry split PCM sample between frames")
            var packets = try assembler.consume(pcm(Data(source[1..<1921])), closeRequested: false)
            check(packets.map(\.count) == [1920], "dialogue WS: first 40 ms delivered before input closed")
            let turn = try parse("{\"is_final_audio_for_turn\":true}")
            check(try assembler.consume(turn, closeRequested: false).isEmpty && !assembler.completed && assembler.turnMarkers == 1, "dialogue WS: turn marker is advisory, never terminal")
            packets += try assembler.consume(pcm(Data(source[1921..<source.count])), closeRequested: true)
            check(packets.map(\.count) == [1920, 1920] && !assembler.completed, "dialogue WS: PCM keeps streaming while waiting for final")
            packets += try assembler.consume(parse("{\"is_final\":true}"), closeRequested: true)
            check(assembler.completed && packets.map(\.count) == [1920, 1920, 42], "dialogue WS: final flush emits even tail exactly once")
            check(packets.reduce(into: Data()) { $0.append($1) } == source, "dialogue WS: all PCM bytes remain in exact source order")
            try assembler.requireCompletion()
            do { _ = try assembler.consume(pcm(Data([0, 1])), closeRequested: true); check(false, "dialogue WS: late audio") }
            catch { check(true, "dialogue WS: no replay after terminal") }

            var early = DialogueVoiceAudioAssembler()
            do { _ = try early.consume(pcm(Data([0, 1]), final: true), closeRequested: false); check(false, "dialogue WS: premature final") }
            catch { check(!early.receivedPCM, "dialogue WS: premature final rejected before emitting PCM") }
            var empty = DialogueVoiceAudioAssembler()
            do { _ = try empty.consume(parse("{\"is_final\":true}"), closeRequested: true); check(false, "dialogue WS: empty final") }
            catch { check(!empty.completed, "dialogue WS: empty final rejected") }
            var odd = DialogueVoiceAudioAssembler()
            _ = try odd.consume(pcm(Data([1, 2, 3])), closeRequested: false)
            do { _ = try odd.consume(parse("{\"is_final\":true}"), closeRequested: true); check(false, "dialogue WS: odd tail") }
            catch { check(!odd.completed, "dialogue WS: truncated odd PCM tail rejected") }
            var disconnected = DialogueVoiceAudioAssembler()
            _ = try disconnected.consume(pcm(Data(repeating: 0, count: 1920)), closeRequested: false)
            do { try disconnected.requireCompletion(); check(false, "dialogue WS: disconnected before final") }
            catch { check(disconnected.receivedPCM && !disconnected.completed, "dialogue WS: disconnect after audio is failure, never an implicit success") }
        } catch {
            check(false, "dialogue WS: unexpected test failure \(error.localizedDescription)")
        }
    }
}
