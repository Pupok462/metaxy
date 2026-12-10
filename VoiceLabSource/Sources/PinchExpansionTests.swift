import Foundation

// Pure protocol fixtures; no credential, network, microphone or paid usage.
@MainActor enum PinchExpansionTests {
    private static func check(_ condition: Bool, _ name: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL: Pinch: \(name)\n".utf8))
            exit(1)
        }
        print("PASS: Pinch: \(name)")
    }

    private static func rejects(_ block: () throws -> Void) -> Bool {
        do { try block(); return false } catch { return true }
    }

    private static func pcm16(_ values: [Int16]) -> Data {
        var data = Data()
        for value in values {
            var bits = value.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func floats(_ values: [Float]) -> Data {
        var data = Data()
        for value in values {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func run() {
        do {
            let request = try PinchWire.sessionRequest(key: "fixture-secret", source: "ru", target: "en")
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let query = Dictionary(uniqueKeysWithValues: components.queryItems!.map { ($0.name, $0.value ?? "") })
            check(request.httpMethod == "GET" && components.scheme == "https" &&
                  components.host == "ws.startpinch.com" && components.path == "/v1/session",
                  "documented HTTPS session endpoint")
            check(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-secret" &&
                  !request.url!.absoluteString.contains("fixture-secret"),
                  "bearer token not included in REST URL")
            check(query["modelName"] == "relay-2" && query["mode"] == "s2tt" &&
                  query["twoWay"] == "false" && query["audioOutputEnabled"] == "true" &&
                  query["sourceLanguage"] == "ru" && query["targetLanguage"] == "en" &&
                  query["finalizeMode"] == "stable", "explicit one-way realtime Relay 2 config")
            let reverse = try PinchWire.sessionRequest(key: "fixture-secret", source: "en", target: "ru")
            check(reverse.url!.query!.contains("sourceLanguage=en") &&
                  reverse.url!.query!.contains("targetLanguage=ru"), "EN → RU direction")
            check(rejects { _ = try PinchWire.sessionRequest(key: "x", source: "ru", target: "ru") },
                  "reject unsupported direction")

            let ticketJSON = Data(#"{"session_id":"ss_fixture","ws_url":"wss://ws.startpinch.com/session?token=temporary-secret","expires_in":60,"model_version_id":"fixture-build"}"#.utf8)
            let (ticket, socket) = try PinchWire.ticket(ticketJSON, status: 200)
            check(ticket.sessionID == "ss_fixture" && ticket.modelVersionID == "fixture-build" &&
                  socket.host == "ws.startpinch.com", "signed session/version response")
            for url in [
                "ws://ws.startpinch.com/session?token=x",
                "wss://ws.startpinch.com.evil.test/session?token=x",
                "wss://ws.startpinch.com@evil.test/session?token=x",
                "wss://user@ws.startpinch.com/session?token=x",
                "wss://ws.startpinch.com:444/session?token=x",
                "wss://ws.startpinch.com/other?token=x",
                "wss://ws.startpinch.com/session",
                "wss://ws.startpinch.com/session?token=",
                "wss://ws.startpinch.com/session?token=x#secret",
                "wss://ws.startpinch.com/session?token=x&token=y"
            ] {
                check(rejects { _ = try PinchWire.validatedSocketURL(url) }, "reject untrusted or malformed signed URL")
            }
            for code in [401, 402, 403, 503] {
                do {
                    _ = try PinchWire.ticket(Data("fixture-secret".utf8), status: code)
                    check(false, "reject HTTP \(code)")
                } catch {
                    check(error.localizedDescription.contains(String(code)) &&
                          !error.localizedDescription.contains("fixture-secret"), "sanitized HTTP \(code)")
                }
            }

            let ready = try PinchWire.json(.string(#"{"type":"ready","session_id":"ss_fixture","worker_id":"w_fixture"}"#))
            try PinchWire.checkReady(ready, sessionID: ticket.sessionID)
            check(rejects { try PinchWire.checkReady(ready, sessionID: "other") }, "ready session must match")
            let ack = try PinchWire.json(.string(#"{"type":"metadata_ack","applied":{"context":true}}"#))
            try PinchWire.checkMetadataAck(ack)
            let probe = try PinchWire.json(.string(PinchWire.readinessProbe))
            check((probe["metadata"] as? [String:Any])?["context"] as? String == "A conversation.",
                  "neutral nonempty readiness context")
            check(try PinchWire.metadataProbeAccepted(ack, sessionID: ticket.sessionID), "explicit metadata acknowledgement")
            check(try !PinchWire.metadataProbeAccepted(ready, sessionID: ticket.sessionID), "matching duplicate ready is harmless")
            check(try !PinchWire.metadataProbeAccepted(["type":"heartbeat"], sessionID: ticket.sessionID), "housekeeping before metadata ack")
            check(rejects { _ = try PinchWire.metadataProbeAccepted(["type":"unrecognized-secret"], sessionID: ticket.sessionID) },
                  "unknown startup events rejected without echo")
            check(rejects { try PinchWire.checkMetadataAck(["type":"metadata_ack","applied":["context":false]]) },
                  "reject unaccepted startup metadata")
            check(rejects { _ = try PinchWire.json(.data(Data([0, 1, 2]))) }, "no binary during handshake")
            do {
                _ = try PinchWire.json(.string(#"{"type":"error","error":"temporary-secret"}"#))
                check(false, "reject server error")
            } catch {
                check(!error.localizedDescription.contains("temporary-secret"), "provider error sanitized")
            }

            let resampled = try PinchWire.inputPCM(pcm16([300, 900, 1500, -300, -900, -1500]))
            check(resampled == pcm16([500, 1300, -500, -1300]), "exact 3:2 weighted PCM conversion")
            let packet = try PinchWire.inputPCM(Data(count: 1920))
            check(packet.count == 1280, "40 ms capture converts to exactly 40 ms 16 kHz")
            check(rejects { _ = try PinchWire.inputPCM(Data(count: 5)) }, "reject malformed PCM16")
            let converted = try PinchWire.outputPCM(floats([-2, -1, -0.5, 0, 0.5, 1, 2, .nan, .infinity]))
            check(converted == pcm16([-32768, -32768, -16384, 0, 16384, 32767, 32767, 0, 0]),
                  "float32 LE to saturated PCM16 LE")
            check(try PinchWire.outputPCM(Data(count: 1920*4)).count == 1920*2,
                  "80 ms output keeps sample rate and exact duration")
            check(rejects { _ = try PinchWire.outputPCM(Data(count: 5)) }, "reject malformed output")

            var assembler = PinchTranscriptAccumulator()
            func segment(_ text: String, id: String = "s1", kind: String = "translated_transcript",
                         final: Bool = true) -> [String: Any] {
                ["type":kind,"text":text,"correlation_id":id,"is_final":final,"start_ms":20,"end_ms":800]
            }
            check(assembler.consume(segment("Прив", final: false)) == nil, "interim snapshots not appended")
            let first = assembler.consume(segment("Привет"))
            check(first?["delta"] as? String == "Привет" &&
                  first?["type"] as? String == "session.output_transcript.delta" &&
                  first?["start_ms"] as? Int == 20, "stable translated text with timing")
            check(assembler.consume(segment("Привет, мир"))?["delta"] as? String == ", мир",
                  "prefix extension emits only its suffix")
            check(assembler.consume(segment("Привет, мир")) == nil &&
                  assembler.consume(segment("Привет")) == nil &&
                  assembler.consume(segment("Привет, друг")) == nil,
                  "duplicates, stale prefixes and unexpected revisions not appended")
            check(assembler.consume(segment("Привет, мир", id: "s2"))?["delta"] as? String == " Привет, мир",
                  "identical text on new utterance preserved")
            let original = assembler.consume(segment("Hello", kind: "original_transcript"))
            check(original?["delta"] as? String == "Hello" &&
                  original?["type"] as? String == "session.input_transcript.delta",
                  "source transcript tracked independently")
            print("PASS: Pinch protocol fixtures complete")
        } catch {
            FileHandle.standardError.write(Data("FAIL: Pinch: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
