import Foundation

// Pinch Relay 2 speech-to-speech API (https://startpinch.com/docs/api-reference).
// Our two audio directions are separate, one-way sessions. The only bearer
// credential goes to the documented HTTPS session endpoint; the WS is signed.
private final class PinchNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum PinchWire {
    static let host = "ws.startpinch.com"
    static let model = "relay-2"

    struct Ticket: Decodable {
        let sessionID: String
        let wsURL: String
        let expiresIn: Int
        let modelVersionID: String

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case wsURL = "ws_url"
            case expiresIn = "expires_in"
            case modelVersionID = "model_version_id"
        }
    }

    static func sessionRequest(key: String, source: String, target: String) throws -> URLRequest {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !key.contains(where: { $0.isNewline }) else {
            throw CallError("Введите корректный API-ключ Pinch.")
        }
        let from = source.lowercased(), to = target.lowercased()
        guard Set([from, to]) == Set(["ru", "en"]) else {
            throw CallError("Pinch Relay 2 в этой версии настроен только на RU ↔ EN.")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/v1/session"
        components.queryItems = [
            .init(name: "sourceLanguage", value: from),
            .init(name: "targetLanguage", value: to),
            .init(name: "audioOutputEnabled", value: "true"),
            .init(name: "modelName", value: model),
            .init(name: "mode", value: "s2tt"),
            .init(name: "twoWay", value: "false"),
            .init(name: "finalizeMode", value: "stable")
        ]
        guard let url = components.url else { throw CallError("Некорректный адрес API Pinch.") }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.httpMethod = "GET"
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    // A signed URL is itself a temporary secret. Never expose it in errors or
    // allow URLs outside the documented origin/path to reach the WebSocket task.
    static func validatedSocketURL(_ value: String) throws -> URL {
        guard let components = URLComponents(string: value),
              components.scheme == "wss",
              components.host?.lowercased() == host,
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.fragment == nil,
              components.percentEncodedPath == "/session",
              let tokenItems = components.queryItems,
              tokenItems.count == 1, tokenItems[0].name == "token",
              let token = tokenItems[0].value, !token.isEmpty,
              let url = components.url else {
            throw CallError("Pinch вернул непроверенный адрес WebSocket.")
        }
        return url
    }

    static func ticket(_ data: Data, status: Int) throws -> (Ticket, URL) {
        switch status {
        case 200: break
        case 401: throw CallError("Pinch: API-ключ не принят (401).")
        case 402: throw CallError("Pinch: недостаточно средств или бесплатных кредитов (402).")
        case 403: throw CallError("Pinch: API-ключ не имеет доступа к переводу в реальном времени (403).")
        case 503: throw CallError("Pinch: нет свободных ресурсов (503).")
        default: throw CallError("Pinch: не удалось создать сеанс (HTTP \(status)).")
        }
        guard data.count <= 16_384,
              let ticket = try? JSONDecoder().decode(Ticket.self, from: data),
              !ticket.sessionID.isEmpty, !ticket.modelVersionID.isEmpty,
              ticket.sessionID.utf8.count <= 256, ticket.modelVersionID.utf8.count <= 256,
              ticket.expiresIn > 0 else {
            throw CallError("Pinch: некорректные данные сеанса.")
        }
        return (ticket, try validatedSocketURL(ticket.wsURL))
    }

    static func json(_ msg: URLSessionWebSocketTask.Message) throws -> [String: Any] {
        guard case .string(let s) = msg,
              let event = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any],
              event["type"] is String else {
            throw CallError("Pinch: некорректное сообщение протокола.")
        }
        // Provider error text can echo user-provided parameters or a token.
        if event["type"] as? String == "error" {
            throw CallError("Pinch отклонил запрос. Проверьте доступ, модель и параметры сеанса.")
        }
        return event
    }

    static func checkReady(_ event: [String: Any], sessionID: String) throws {
        guard event["type"] as? String == "ready", event["session_id"] as? String == sessionID else {
            throw CallError("Pinch: сеанс WebSocket не подтвердил готовность.")
        }
    }

    // Server's first ready may be followed by an immediate configuration
    // error. A neutral, nonempty context is a documented no-audio operation.
    // Never include any raw event text, user data or signed URL in diagnostics.
    static let readinessProbe = "{\"type\":\"update_metadata\",\"metadata\":{\"context\":\"A conversation.\"}}"
    static func checkMetadataAck(_ event: [String: Any]) throws {
        guard event["type"] as? String == "metadata_ack" else {
            throw CallError("Pinch: параметры не подтверждены (type=other).")
        }
        guard let value = event["applied"] else {
            throw CallError("Pinch: параметры не подтверждены (type=metadata_ack, applied=missing).")
        }
        guard let applied = value as? [String: Any] else {
            let shape = value is [Any] ? "array" : "non-object"
            throw CallError("Pinch: параметры не подтверждены (type=metadata_ack, applied=\(shape)).")
        }
        guard let context = applied["context"] else {
            throw CallError("Pinch: параметры не подтверждены (type=metadata_ack, applied.context=missing).")
        }
        guard let accepted = context as? Bool else {
            throw CallError("Pinch: параметры не подтверждены (type=metadata_ack, applied.context=non-bool).")
        }
        guard accepted else {
            throw CallError("Pinch: параметры не подтверждены (type=metadata_ack, applied.context=false).")
        }
    }

    // Harmless server housekeeping can precede the explicit acknowledgement.
    // Repeated ready must still belong to the same session. Never drain
    // unknown or media events silently during preparation.
    static func metadataProbeAccepted(_ event: [String: Any], sessionID: String) throws -> Bool {
        switch event["type"] as? String {
        case "metadata_ack":
            try checkMetadataAck(event)
            return true
        case "ready":
            try checkReady(event, sessionID: sessionID)
            return false
        case "ping", "pong", "heartbeat", "keepalive":
            return false
        case "translated_transcript", "original_transcript":
            throw CallError("Pinch: параметры не подтверждены (type=unsolicited-transcript).")
        default:
            throw CallError("Pinch: параметры не подтверждены (type=other).")
        }
    }

    // 24 kHz PCM16 -> 16 kHz PCM16, a 3:2 area-averaged downsample.
    // 40ms capture packets contain 960 samples, hence no fractional tail.
    static func inputPCM(_ pcm: Data) throws -> Data {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 6) else {
            throw CallError("Pinch: некорректный размер PCM16 кадра.")
        }
        var result = Data(count: pcm.count * 2 / 3)
        pcm.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            result.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                for i in 0..<(source.count / 6) {
                    func sample(_ index: Int) -> Int32 {
                        Int32(Int16(littleEndian: source.loadUnaligned(fromByteOffset: i * 6 + index * 2, as: Int16.self)))
                    }
                    let a = sample(0), b = sample(1), c = sample(2)
                    target.storeBytes(of: Int16((2*a+b)/3).littleEndian, toByteOffset: i * 4, as: Int16.self)
                    target.storeBytes(of: Int16((b+2*c)/3).littleEndian, toByteOffset: i * 4+2, as: Int16.self)
                }
            }
        }
        return result
    }

    // Server binary frames are standalone 24 kHz mono Float32 LE.
    // Convert to the internal 24 kHz signed PCM16 LE without resampling.
    static func outputPCM(_ binary: Data) throws -> Data {
        guard !binary.isEmpty, binary.count.isMultiple(of: 4) else {
            throw CallError("Pinch: некорректный размер Float32 кадра.")
        }
        var result = Data(count: binary.count / 2)
        binary.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            result.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                for i in 0..<(source.count / 4) {
                    let bits = UInt32(littleEndian: source.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))
                    let sample = Float(bitPattern: bits)
                    let clipped = sample.isFinite ? max(-1, min(1, sample)) : 0
                    let pcm = Int16(clamping: Int(clipped * 32768))
                    target.storeBytes(of: pcm.littleEndian, toByteOffset: i * 2, as: Int16.self)
                }
            }
        }
        return result
    }
}

// Stable-mode finals are documented prefix-extensions per correlation_id,
// not deltas. Interim hypotheses may be revised and never enter our append-only
// caption log. Deduplicate each lane separately, retaining repeated utterances
// when the provider gives them different segment IDs.
struct PinchTranscriptAccumulator {
    private struct Key: Hashable {
        let kind: String
        let segment: String
    }
    private var finals: [Key: String] = [:]
    private var insertionOrder: [Key] = []
    private var lastCharacter: [String: Character] = [:]

    mutating func consume(_ event: [String: Any]) -> [String: Any]? {
        guard let kind = event["type"] as? String,
              kind == "original_transcript" || kind == "translated_transcript",
              event["is_final"] as? Bool == true,
              let segment = event["correlation_id"] as? String, !segment.isEmpty,
              let text = event["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let key = Key(kind: kind, segment: segment)
        var delta: String
        if let previous = finals[key] {
            // Discard replays and conflicting/non-prefix replacements:
            // once emitted, stable text cannot be edited by this UI.
            guard text.utf8.count > previous.utf8.count,
                  text.utf8.starts(with: previous.utf8) else { return nil }
            delta = String(decoding: text.utf8.dropFirst(previous.utf8.count), as: UTF8.self)
        } else {
            delta = text
            if let last = lastCharacter[kind], !last.isWhitespace,
               let first = text.first, !first.isWhitespace { delta = " " + delta }
            insertionOrder.append(key)
            if insertionOrder.count > 2048 {
                finals.removeValue(forKey: insertionOrder.removeFirst())
            }
        }
        finals[key] = text
        if let last = delta.last { lastCharacter[kind] = last }
        var normalized: [String: Any] = [
            "type": kind == "translated_transcript" ? "session.output_transcript.delta" : "session.input_transcript.delta",
            "delta": delta
        ]
        for field in ["start_ms", "end_ms"] {
            if let ms = event[field] as? NSNumber { normalized[field] = ms }
        }
        return normalized
    }
}

@MainActor final class PinchExpansion: ExpansionAdapter {
    private var transcripts = PinchTranscriptAccumulator()
    private(set) var modelVersionID: String?

    func connect(in session: URLSession, key: String, target: String, source: String, auxiliaryKey: String) async throws -> URLSessionWebSocketTask {
        transcripts = PinchTranscriptAccumulator()
        modelVersionID = nil
        let request = try PinchWire.sessionRequest(key: key, source: source, target: target)
        let noRedirect = PinchNoRedirect()
        let body: Data
        let response: URLResponse
        do {
            // URLRequest's timeout bounds inactivity. Also bound the entire
            // operation so a slow trickle cannot postpone readiness forever.
            (body, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                group.addTask {
                    try await session.data(for: request, delegate: noRedirect)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(12))
                    throw CallError("Pinch: время создания сеанса истекло.")
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else {
                    throw CallError("Pinch: не получен ответ создания сеанса.")
                }
                return result
            }
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let safe = error as? CallError { throw safe }
            throw CallError("Pinch: сетевой запрос создания сеанса не выполнен.")
        }
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https", http.url?.host?.lowercased() == PinchWire.host,
              http.url?.path == "/v1/session" else {
            throw CallError("Pinch: не получен проверенный HTTP-ответ.")
        }
        let (ticket, url) = try PinchWire.ticket(body, status: http.statusCode)
        let ws = session.webSocketTask(with: url)
        ws.delegate = noRedirect
        ws.resume()
        // The deadline cancels the socket, so URLSession.receive and send
        // unblock together. No detached pending receiver survives a timeout.
        let deadline = Task {
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { ws.cancel(with: .goingAway, reason: nil) }
        }
        var ready = false
        defer {
            deadline.cancel()
            if !ready { ws.cancel(with: .goingAway, reason: nil) }
        }
        do {
            try await withTaskCancellationHandler(operation: {
                let first = try PinchWire.json(try await ws.receive())
                try PinchWire.checkReady(first, sessionID: ticket.sessionID)
                try await ws.send(.string(PinchWire.readinessProbe))
                while !Task.isCancelled {
                    let event = try PinchWire.json(try await ws.receive())
                    if try PinchWire.metadataProbeAccepted(event, sessionID: ticket.sessionID) { return }
                }
                throw CancellationError()
            }, onCancel: {
                ws.cancel(with: .goingAway, reason: nil)
            })
            try Task.checkCancellation()
            guard ws.state == .running, ws.closeCode == .invalid else {
                throw CallError("Pinch: WebSocket завершился до готовности.")
            }
            ready = true
            modelVersionID = ticket.modelVersionID
            return ws
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let safe = error as? CallError { throw safe }
            throw CallError("Pinch: WebSocket не подтвердил готовность за отведённое время.")
        }
    }

    nonisolated func append(_ pcm: Data) throws -> URLSessionWebSocketTask.Message {
        .data(try PinchWire.inputPCM(pcm))
    }

    func consume(_ message: URLSessionWebSocketTask.Message, flow: Flow) async throws {
        switch message {
        case .data(let binary):
            let pcm = try PinchWire.outputPCM(binary)
            try flow.consumeTranslation(["type": "session.output_audio.delta", "delta": pcm.base64EncodedString()])
        case .string:
            let event = try PinchWire.json(message)
            if let normalized = transcripts.consume(event) {
                try flow.consumeTranslation(normalized)
            }
        @unknown default:
            throw CallError("Pinch: неизвестный тип WebSocket кадра.")
        }
    }
}
