import Foundation

// DeepL Voice is a native streaming speech-to-speech API, available on eligible
// paid DeepL API subscriptions (not the ordinary Translator/Voice app plans).
// Official protocol:
// https://developers.deepl.com/api-reference/voice/request-session
// https://developers.deepl.com/api-reference/voice/websocket-streaming
// https://developers.deepl.com/docs/voice/real-time-voice-quickstart
//
// DeepL accepts 16 kHz PCM input but can produce the app's native 24 kHz PCM.
// Session creation uses the long-lived key; only the ephemeral, single-use
// token is passed to the WebSocket. Never log the returned URL/token or body.

@MainActor
final class DeepLExpansion: ExpansionAdapter {
    private var targetLanguage = ""
    private static let inputType = "audio/pcm;encoding=s16le;rate=16000"
    private static let outputType = "audio/pcm;encoding=s16le;rate=24000"

    static func sessionBody(source: String, target: String) -> [String: Any] {
        var body: [String: Any] = [
            "source_media_content_type": inputType,
            "message_format": "json",
            "target_languages": [target],
            "target_media_languages": [target],
            "target_media_content_type": outputType
        ]
        if !source.isEmpty && source.lowercased() != "auto" {
            body["source_language"] = source
            body["source_language_mode"] = "fixed"
        }
        return body
    }

    // DeepL may return a different host/path at any time. A strict hostname
    // boundary, TLS-only transport and no credentials/fragment in the URL
    // prevent leaking the session token to a lookalike or redirected host.
    static func validatedStreamingURL(_ address: String, token: String) throws -> URL {
        guard !token.isEmpty,
              var components = URLComponents(string: address),
              components.scheme?.lowercased() == "wss",
              let host = components.host?.lowercased(),
              host == "deepl.com" || host.hasSuffix(".deepl.com"),
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.fragment == nil else {
            throw CallError("DeepL вернул недопустимый адрес аудиопотока.")
        }
        var query = components.queryItems ?? []
        guard !query.contains(where: { $0.name.lowercased() == "token" }) else {
            throw CallError("DeepL вернул неоднозначный адрес аудиопотока.")
        }
        query.append(URLQueryItem(name: "token", value: token))
        components.queryItems = query
        // URL query codecs frequently treat a raw plus as a space. The API
        // returns a one-time token, which may contain a literal plus.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else {
            throw CallError("DeepL вернул недопустимый адрес аудиопотока.")
        }
        return url
    }

    func connect(in session: URLSession, key: String, target: String, source: String,
                 auxiliaryKey: String) async throws -> URLSessionWebSocketTask {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CallError("Укажите ключ DeepL API с доступом к Voice.")
        }
        guard !target.isEmpty else { throw CallError("Не задан язык перевода DeepL.") }
        var request = URLRequest(url: URL(string: "https://api.deepl.com/v3/voice/realtime")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("DeepL-Auth-Key " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: Self.sessionBody(source: source, target: target))

        let response: (Data, URLResponse)
        do {
            response = try await session.data(for: request, delegate: DeepLRedirectBlocker())
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            // Keep the error class for recovery without retaining request info.
            throw URLError(error.code)
        } catch {
            throw CallError("Не удалось создать сеанс DeepL Voice.")
        }
        try Task.checkCancellation()
        guard let http = response.1 as? HTTPURLResponse else {
            throw CallError("Некорректный ответ DeepL Voice.")
        }
        guard http.statusCode == 200 else {
            switch http.statusCode {
            case 401, 403:
                throw CallError("DeepL Voice недоступен для этого ключа или тарифа. Нужна оплаченная подписка DeepL API с доступом к переводу речи.")
            case 429, 456:
                throw CallError("DeepL Voice: превышен лимит запросов или квота.")
            default:
                throw CallError("DeepL Voice не создал сеанс (HTTP \(http.statusCode)).")
            }
        }
        guard let payload = try? JSONSerialization.jsonObject(with: response.0) as? [String: Any],
              let address = payload["streaming_url"] as? String,
              let token = payload["token"] as? String else {
            throw CallError("DeepL не вернул адрес аудиопотока и токен.")
        }
        let url = try Self.validatedStreamingURL(address, token: token)
        let delegate = DeepLHandshakeDelegate()
        let ws = session.webSocketTask(with: url)
        ws.delegate = delegate
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            delegate.opened.continuation.finish()
            ws.cancel(with: .goingAway, reason: nil)
        }
        var accepted = false
        defer {
            timeout.cancel()
            delegate.opened.continuation.finish()
            if !accepted { ws.cancel(with: .goingAway, reason: nil) }
        }
        // The documented protocol has no "session started" JSON message.
        // didOpenWithProtocol is proof of an authenticated HTTP 101 upgrade;
        // resume() or task.state alone would not be a readiness signal.
        ws.resume()
        var iterator = delegate.opened.stream.makeAsyncIterator()
        let opened = await iterator.next()
        try Task.checkCancellation()
        guard let opened else { throw URLError(.timedOut) }
        guard opened, ws.closeCode == .invalid else {
            throw CallError("DeepL не подтвердил подключение к Voice API.")
        }
        targetLanguage = target
        accepted = true
        return ws
    }

    nonisolated func append(_ pcm: Data) throws -> URLSessionWebSocketTask.Message {
        // Internal frames (40, 100 ms et al.) have an exact 3:2 ratio; do not
        // silently discard an incomplete resampler group or an oversized chunk.
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 6), pcm.count <= 48_000 else {
            throw CallError("DeepL: недопустимый размер входного PCM-фрейма.")
        }
        let data = ExternalTranslation.to16k(pcm)
        let body: [String: Any] = ["source_media_chunk": ["data": data.base64EncodedString()]]
        return .string(try Wire.encode(body))
    }

    static func normalized(_ event: [String: Any], target: String) throws -> [[String: Any]] {
        if event["error"] != nil {
            // Do not echo an arbitrary server error_message (can contain data).
            throw CallError("DeepL Voice отклонил аудиопоток. Проверьте доступ, формат и лимиты.")
        }
        if event["end_of_stream"] != nil || event["end_of_target_media"] != nil {
            throw CallError("DeepL завершил аудиопоток.")
        }
        var events = [[String: Any]]()
        func sameLanguage(_ language: String) -> Bool {
            if target.isEmpty { return true }
            // "en" may be reported with the specific en-US / en-GB variant.
            let a = language.lowercased().split(separator: "-").first
            let b = target.lowercased().split(separator: "-").first
            return a != nil && a == b
        }
        func transcripts(_ update: [String: Any], translated: Bool) {
            if translated, let language = update["language"] as? String, !sameLanguage(language) { return }
            // Tentative text can be revised. Flow consumes append-only deltas,
            // so only concluded segments are emitted, exactly once by protocol.
            for segment in update["concluded"] as? [[String: Any]] ?? [] {
                guard let text = segment["text"] as? String, !text.isEmpty else { continue }
                var normalized: [String: Any] = [
                    "type": translated ? "session.output_transcript.delta" : "session.input_transcript.delta",
                    "delta": text
                ]
                if let start = segment["start_time"] as? NSNumber { normalized["start_ms"] = start }
                if let end = segment["end_time"] as? NSNumber { normalized["end_ms"] = end }
                events.append(normalized)
            }
        }
        if let source = event["source_transcript_update"] as? [String: Any] {
            transcripts(source, translated: false)
        }
        if let translation = event["target_transcript_update"] as? [String: Any] {
            transcripts(translation, translated: true)
        }
        if let media = event["target_media_chunk"] as? [String: Any] {
            if let language = media["language"] as? String, !sameLanguage(language) { return events }
            if let format = media["content_type"] as? String {
                let components = Set(format.lowercased().split(separator: ";").map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                })
                guard components == Set(outputType.split(separator: ";").map(String.init)) else {
                    throw CallError("DeepL вернул неподдерживаемый формат аудио.")
                }
            }
            guard (media["headers"] as? NSNumber)?.intValue ?? 0 == 0,
                  let packets = media["data"] as? [String] else {
                throw CallError("DeepL вернул некорректные PCM-пакеты.")
            }
            for packet in packets {
                guard let pcm = Data(base64Encoded: packet), pcm.count.isMultiple(of: 2) else {
                    throw CallError("DeepL вернул повреждённый PCM-пакет.")
                }
                if !pcm.isEmpty {
                    events.append(["type": "session.output_audio.delta", "delta": packet])
                }
            }
            // The media chunk also includes the text used for synthesis. It
            // overlaps with target transcript updates and cannot be appended.
        }
        return events
    }

    func consume(_ message: URLSessionWebSocketTask.Message, flow: Flow) async throws {
        for event in try Self.normalized(Wire.decode(message), target: targetLanguage) {
            try flow.consumeTranslation(event)
        }
    }

    func start(flow: Flow) {}
    func stop() {}
}

// Block redirects for HTTPS (long-lived key) and WSS (short-lived token).
private class DeepLRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class DeepLHandshakeDelegate: DeepLRedirectBlocker, URLSessionWebSocketDelegate, @unchecked Sendable {
    let opened = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        opened.continuation.yield(true)
        opened.continuation.finish()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        opened.continuation.yield(false)
        opened.continuation.finish()
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        opened.continuation.yield(false)
        opened.continuation.finish()
    }
}
