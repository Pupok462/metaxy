import Foundation

@MainActor enum StreamingProviderTests {
    private static func check(_ condition: Bool, _ name: String) {
        guard condition else { FileHandle.standardError.write(Data("FAIL: \(name)\n".utf8)); exit(1) }
        print("PASS: \(name)")
    }

    private static func event(_ type: String, _ fields: [String: Any] = [:], sequence: Int? = nil) -> StreamingSSEEvent {
        var body = fields
        body["type"] = type
        if let sequence { body["sequence_number"] = sequence }
        let json = try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return StreamingSSEEvent(name: type, data: String(decoding: json, as: UTF8.self))
    }

    private static func delta(_ text: String, sequence: Int? = nil, part: Int = 0) -> StreamingSSEEvent {
        event("response.output_text.delta", ["delta": text, "output_index": 0, "content_index": part], sequence: sequence)
    }

    private static func done(_ text: String, sequence: Int? = nil, part: Int = 0) -> StreamingSSEEvent {
        event("response.output_text.done", ["text": text, "output_index": 0, "content_index": part], sequence: sequence)
    }

    private static func terminal(_ texts: [String], sequence: Int? = nil) -> StreamingSSEEvent {
        event("response.completed", ["response": ["status": "completed", "output": [["type": "message", "content": texts.map { ["type": "output_text", "text": $0] }]]]], sequence: sequence)
    }

    private static func decode(_ stream: String) throws -> [StreamingSSEEvent] {
        var decoder = StreamingSSEDecoder()
        var events = [StreamingSSEEvent]()
        // Every byte is its own input fragment, including multibyte Cyrillic
        // and CRLF framing across the fragments.
        for byte in stream.utf8 {
            if let event = try decoder.append(byte) { events.append(event) }
        }
        return events
    }

    private static func wire(_ event: StreamingSSEEvent) -> String {
        "event: \(event.name ?? "message")\r\ndata: \(event.data)\r\n\r\n"
    }

    static func run() {
        do {
            let multilingual = "\u{feff}: ping\r\nevent: response.output_text.delta\r\nid: 4\r\ndata: {\"type\":\"response.output_text.delta\",\r\ndata: \"delta\":\"Привет, 世界\"}\r\n\r\n: keepalive\r\n\r\n"
            let parsed = try decode(multilingual)
            check(parsed.count == 1 && parsed[0].name == "response.output_text.delta", "streaming SSE: BOM, CRLF, comments, event fields")
            let json = try JSONSerialization.jsonObject(with: Data(parsed[0].data.utf8)) as? [String: Any]
            check(json?["delta"] as? String == "Привет, 世界", "streaming SSE: multibyte UTF-8 and multiline data")
            check(try decode("data: first\r\rdata: second\n\n").map(\.data) == ["first", "second"], "streaming SSE: lone CR and lone LF")
            check(try decode("data: truncated\n").isEmpty, "streaming SSE: incomplete final event not dispatched")

            var splitter = StreamingClauseBuffer()
            check(splitter.append("Dr.").isEmpty, "streaming clause: wait after an ambiguous period")
            check(splitter.append(" Smith says latency is 3.").isEmpty, "streaming clause: title plus split decimal held")
            check(splitter.append("14 ms; we did not deploy it. ") == ["Dr. Smith says latency is 3.14 ms;"], "streaming clause: decimal stays whole and independent semicolon released")
            check(splitter.append("Actually, we deployed only the test.") == ["we did not deploy it."], "streaming clause: sentence releases with negation intact")
            check(splitter.finish() == ["Actually, we deployed only the test."], "streaming clause: completed trailing correction")
            var russian = StreamingClauseBuffer()
            check(russian.append("Мы сохранили версию 1.2, т. е. PostgreSQL. ").isEmpty, "streaming clause: dotted version and Russian abbreviation held")
            check(russian.append("Не Redis.") == ["Мы сохранили версию 1.2, т. е. PostgreSQL."], "streaming clause: Cyrillic sentence boundary")
            check(russian.finish() == ["Не Redis."], "streaming clause: negative correction kept")
            var quote = StreamingClauseBuffer()
            check(quote.append("A. B. Smith (see Fig. 2. Next diagram) asked: \"Really?\" he said. ").isEmpty, "streaming clause: initials, parentheses and dialogue not fragmented")
            check(quote.append("Yes.") == ["A. B. Smith (see Fig. 2. Next diagram) asked: \"Really?\" he said."], "streaming clause: full quoted sentence")
            var hesitation = StreamingClauseBuffer()
            check(hesitation.append("Uh... No, not 12.").isEmpty, "streaming clause: hesitation and terminal numeric punctuation held")
            check(hesitation.append(" Sorry, 13.") == ["Uh... No, not 12."], "streaming clause: wait for lookahead after hesitation")
            check(hesitation.finish() == ["Sorry, 13."], "streaming clause: preserve self-correction")

            let full = "We do not use RAG. Actually, only for tests."
            let events = [event("response.created", sequence: 1), delta("We do not use RAG.", sequence: 2),
                          delta(" Actually, only for tests.", sequence: 3), done(full, sequence: 4),
                          event("response.content_part.done", sequence: 5), terminal([full], sequence: 6)]
            var assembler = StreamingTranslationAssembler()
            var clauses: [String] = []
            for (i, sse) in try decode(events.map(wire).joined()).enumerated() {
                let pieces = try assembler.consume(sse)
                clauses += pieces
                if i == 2 { check(pieces == ["We do not use RAG."], "streaming MT: first complete clause emitted before response.done") }
                if i == 3 || i == 4 { check(pieces.isEmpty, "streaming MT: done snapshots do not replay text") }
            }
            check(assembler.completed && clauses == ["We do not use RAG.", "Actually, only for tests."], "streaming MT: terminal flush exactly once")
            check(try assembler.result() == full, "streaming MT: full target preserved")
            check(try assembler.consume(StreamingSSEEvent(name: nil, data: "[DONE]")).isEmpty, "streaming MT: no duplicate after terminal")

            var snapshot = StreamingTranslationAssembler()
            check(try snapshot.consume(done("A valid translation.")).isEmpty, "streaming MT: text snapshot alone awaits terminal")
            check(try snapshot.consume(terminal(["A valid translation."])) == ["A valid translation."], "streaming MT: snapshot-only text appears once")
            var multipart = StreamingTranslationAssembler()
            _ = try multipart.consume(delta("First clause."))
            _ = try multipart.consume(done("First clause."))
            check(try multipart.consume(delta(" Second clause.", part: 1)) == ["First clause."], "streaming MT: ordered next content part")
            _ = try multipart.consume(done(" Second clause.", part: 1))
            check(try multipart.consume(terminal(["First clause.", " Second clause."])) == ["Second clause."], "streaming MT: multipart terminal no replay")

            for kind in ["error", "response.failed", "response.incomplete", "response.cancelled", "response.refusal.delta"] {
                var failed = StreamingTranslationAssembler()
                _ = try failed.consume(delta("Incomplete target"))
                do {
                    _ = try failed.consume(event(kind))
                    check(false, "streaming MT: rejects \(kind)")
                } catch { check(!failed.completed, "streaming MT: rejects \(kind) without flushing partial text") }
            }
            let billingFailures = [event("error", ["code": "credit_balance_exhausted"]),
                                   event("response.failed", ["response": ["error": ["code": "credit_balance_exhausted",
                                                                                   "message": "private provider detail"]]])]
            for failure in billingFailures {
                var failed = StreamingTranslationAssembler()
                do { _ = try failed.consume(failure); check(false, "streaming MT: billing rejection throws") }
                catch {
                    check(CredentialProbeFailure(error) == .creditsExhausted &&
                          !error.localizedDescription.contains("private provider detail"),
                          "streaming MT: billing failure retains code without provider text")
                }
            }
            var truncated = StreamingTranslationAssembler()
            _ = try truncated.consume(delta("A sentence."))
            _ = try truncated.consume(done("A sentence."))
            do { _ = try truncated.result(); check(false, "streaming MT: disconnect before completion") }
            catch { check(true, "streaming MT: disconnect before completion") }
            do { _ = try truncated.consume(StreamingSSEEvent(name: nil, data: "[DONE]")); check(false, "streaming MT: premature [DONE]") }
            catch { check(true, "streaming MT: premature [DONE] rejected") }
            do { _ = try truncated.consume(terminal(["Different text."])); check(false, "streaming MT: inconsistent terminal") }
            catch { check(true, "streaming MT: inconsistent terminal rejected") }
            var invalidSequence = StreamingTranslationAssembler()
            _ = try invalidSequence.consume(delta("First ", sequence: 5))
            do { _ = try invalidSequence.consume(delta("First ", sequence: 5)); check(false, "streaming MT: replayed sequence") }
            catch { check(true, "streaming MT: replayed sequence rejected") }

            let original = Data((0..<((StreamingPCMFramer.packetBytes * 2) + 38)).map { UInt8(truncatingIfNeeded: $0) })
            var framer = StreamingPCMFramer()
            var pcm: [Data] = []
            for byte in original {
                if let packet = framer.append(byte) { pcm.append(packet) }
            }
            if let tail = try framer.finish() { pcm.append(tail) }
            check(pcm.map(\.count) == [1920, 1920, 38], "streaming TTS: exact 40 ms PCM16 packets and even tail")
            check(pcm.reduce(into: Data()) { $0.append($1) } == original, "streaming TTS: packet framing preserves every byte in order")
            check(try framer.finish() == nil, "streaming TTS: no duplicate final packet")
            var malformed = StreamingPCMFramer()
            _ = malformed.append(0x03)
            do { _ = try malformed.finish(); check(false, "streaming TTS: odd trailing byte") }
            catch { check(true, "streaming TTS: odd trailing byte rejected") }
        } catch {
            check(false, "streaming provider test unexpected error: \(error.localizedDescription)")
        }
    }
}
