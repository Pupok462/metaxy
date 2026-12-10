import Foundation

// Soniox guarantees that final tokens are emitted once. Non-final tokens are
// replaceable snapshots, so never append or synthesize those irreversibly.
// Do not deduplicate by text: the speaker may actually repeat a word.
enum SonioxTokenEvent: Equatable {
    case source(String)
    case translation(String)
    case endpoint
}

enum SonioxWire {
    static let sttURL = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
    static let ttsURL = URL(string: "wss://tts-rt.soniox.com/tts-websocket")!
    static let sttModel = "stt-rt-v6"
    static let ttsModel = "tts-rt-v2"

    static func request(_ url: URL, key: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        return request
    }

    static func setup(source: String, target: String) -> [String: Any] {
        var config: [String: Any] = [
            "model": sttModel, "audio_format": "pcm_s16le", "sample_rate": 24000,
            "num_channels": 1, "enable_endpoint_detection": true, "max_endpoint_delay_ms": 500,
            "enable_language_identification": true,
            "translation": ["type": "one_way", "target_language": target]
        ]
        // Hints improve recognition without prohibiting code-switching.
        if !source.isEmpty && source != "auto" {
            config["language_hints"] = source == target ? [source] : [source, target]
        }
        return config
    }

    static func ttsSetup(target: String, streamID: String) -> [String: Any] {
        ["model": ttsModel, "language": target, "voice": "Adrian", "audio_format": "pcm_s16le",
         "sample_rate": 24000, "stream_id": streamID]
    }

    static func checkError(_ object: [String: Any], stage: String) throws {
        if let number = object["error_code"] as? Int, number != 0 {
            // Provider message can contain input/credentials; use only the stable code.
            let raw = object["error_type"] as? String ?? "unknown"
            let kind = raw.range(of: "^[a-zA-Z0-9_]{1,60}$", options: .regularExpression) != nil ? raw : "unknown"
            throw CallError("Soniox \(stage): \(number) (\(kind)). Проверьте ключ, разрешения и лимиты.")
        }
    }

    static func tokens(_ object: [String: Any], target: String) throws -> [SonioxTokenEvent] {
        try checkError(object, stage: "STT")
        guard let tokens = object["tokens"] as? [[String: Any]] else { return [] }
        var result = [SonioxTokenEvent]()
        // Coalesce neighboring final subwords from the same stream without
        // changing the provider's whitespace. Preserve endpoint order.
        var original = "", translation = ""
        func flush() {
            if !original.isEmpty { result.append(.source(original)); original = "" }
            if !translation.isEmpty { result.append(.translation(translation)); translation = "" }
        }
        for token in tokens {
            guard token["is_final"] as? Bool == true, let text = token["text"] as? String, !text.isEmpty else { continue }
            if text == "<end>" || text == "<fin>" {
                flush(); result.append(.endpoint); continue
            }
            switch token["translation_status"] as? String ?? "none" {
            case "translation":
                // One-way mode should only output the requested target.
                if let language = token["language"] as? String, language != target { continue }
                translation += text
            case "original": original += text
            case "none":
                original += text
                // Already-target speech that the service marks not translated
                // can be spoken as-is; unknown or foreign language cannot.
                if token["language"] as? String == target { translation += text }
            default: break
            }
        }
        flush()
        return result
    }
}

@MainActor final class SonioxExpansion: ExpansionAdapter {
    private enum VoiceAction {
        case text(String, Double)
        case end
    }
    private struct VoiceStream {
        let id: String
        let began: Double
        var sentEnd = false
        var receivedEnd = false
        var receivedPCM = false
    }
    private var session: URLSession?
    private var sttSocket: URLSessionWebSocketTask?
    private var ttsSocket: URLSessionWebSocketTask?
    private var key = ""
    private var target = "en"
    private var generation = UUID()
    private var stopped = true
    private var voiceStarted = false
    private var voiceStream: VoiceStream?
    private var queuedActions = 0
    private var voiceContinuation: AsyncStream<VoiceAction>.Continuation?
    private var sender: Task<Void, Never>?
    private var receiver: Task<Void, Never>?
    private var keepalive: Task<Void, Never>?
    private var idleFlush: Task<Void, Never>?
    private var utteranceOpen = false
    private var sourceOpen = false
    private var translationOpen = false

    var pendingVoice: Bool { queuedActions > 0 || voiceStream != nil || (voiceStarted && utteranceOpen) }
    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    func connect(in session: URLSession, key: String, target: String, source: String, auxiliaryKey: String) async throws -> URLSessionWebSocketTask {
        stop()
        guard !key.isEmpty else { throw CallError("Введите ключ Soniox (STT + TTS).") }
        stopped = false
        self.session = session; self.key = key; self.target = target
        let epoch = generation
        let ws = session.webSocketTask(with: SonioxWire.request(SonioxWire.sttURL, key: key))
        sttSocket = ws
        ws.resume()
        // STT has a documented application-level ping: after config, pong is
        // deferred until the stream has started. No user or synthetic audio
        // is sent during preparation. A socket upgrade alone is not readiness.
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, self.generation == epoch else { return }
            ws.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        do {
            try await withTaskCancellationHandler(operation: {
                try await ws.send(.string(try Wire.encode(SonioxWire.setup(source: source, target: target))))
                try await ws.send(.string(try Wire.encode(["type": "ping", "id": 1])))
                while true {
                    try Task.checkCancellation()
                    guard !stopped, generation == epoch else { throw CancellationError() }
                    let value = try Wire.decode(try await ws.receive())
                    try SonioxWire.checkError(value, stage: "STT")
                    if value["type"] as? String == "pong", value["id"] as? Int == 1 { break }
                    if value["finished"] as? Bool == true { throw CallError("Soniox завершил STT до готовности.") }
                }
            }, onCancel: { ws.cancel(with: .goingAway, reason: nil) })
            try checkActive(epoch)
            return ws
        } catch {
            ws.cancel(with: .goingAway, reason: nil)
            if generation == epoch { stop() }
            throw error
        }
    }

    nonisolated func append(_ pcm: Data) throws -> URLSessionWebSocketTask.Message {
        guard !pcm.isEmpty, pcm.count % 2 == 0 else { throw CallError("Soniox: требуется PCM16 LE 24 кГц.") }
        return .data(pcm)
    }

    func consume(_ message: URLSessionWebSocketTask.Message, flow: Flow) async throws {
        guard !stopped, flow.ownsExpansion(self) else { throw CancellationError() }
        let object = try Wire.decode(message)
        for event in try SonioxWire.tokens(object, target: target) {
            switch event {
            case .source(let text):
                try flow.consumeTranslation(["type": "session.input_transcript.delta", "delta": text])
                sourceOpen = true
            case .translation(let text):
                try flow.consumeTranslation(["type": "session.output_transcript.delta", "delta": text])
                translationOpen = true
                if voiceStarted && (utteranceOpen || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    try enqueue(.text(text, Self.now))
                    utteranceOpen = true
                    scheduleIdleClose(flow: flow)
                }
            case .endpoint:
                if sourceOpen { try flow.consumeTranslation(["type": "session.input_transcript.delta", "delta": " "]); sourceOpen = false }
                if translationOpen { try flow.consumeTranslation(["type": "session.output_transcript.delta", "delta": " "]); translationOpen = false }
                try endUtterance()
            }
        }
        if object["finished"] as? Bool == true { throw CallError("Soniox: поток STT завершён.") }
    }

    func start(flow: Flow) {
        guard !stopped, !voiceStarted, flow.ownsExpansion(self), flow.rendersAudio || flow.collectsAudio, let session else { return }
        // Text-only sessions don't open TTS or incur synthesis usage. Soniox
        // TTS has no no-text application-level stream-ready acknowledgement;
        // permission/model failures surface as JSON in the receiver below.
        voiceStarted = true
        let epoch = generation
        let ws = session.webSocketTask(with: SonioxWire.request(SonioxWire.ttsURL, key: key))
        ttsSocket = ws
        let queue = AsyncStream<VoiceAction>.makeStream(bufferingPolicy: .bufferingOldest(128))
        voiceContinuation = queue.continuation
        ws.resume()
        sender = Task { @MainActor [weak self, weak flow] in
            guard let self, let flow else { return }
            do {
                for await command in queue.stream {
                    try self.checkActive(epoch)
                    guard flow.ownsExpansion(self) else { throw CancellationError() }
                    defer { if self.generation == epoch { self.queuedActions = max(0, self.queuedActions - 1) } }
                    switch command {
                    case .text(let text, let enqueued):
                        guard Self.now - enqueued < 20 else { throw CallError("Soniox: текст слишком долго ожидал озвучивания.") }
                        try await self.send(text: text, ws: ws, epoch: epoch)
                    case .end:
                        try await self.finishStream(ws: ws, epoch: epoch)
                    }
                }
            } catch { self.report(error, flow: flow, epoch: epoch) }
        }
        receiver = Task { @MainActor [weak self, weak flow] in
            guard let self, let flow else { return }
            do {
                while !Task.isCancelled {
                    let object = try Wire.decode(try await ws.receive())
                    try self.checkActive(epoch)
                    guard flow.ownsExpansion(self) else { throw CancellationError() }
                    try await self.receiveVoice(object, flow: flow, epoch: epoch)
                }
            } catch { self.report(error, flow: flow, epoch: epoch) }
        }
        keepalive = Task { @MainActor [weak self, weak flow] in
            guard let self, let flow else { return }
            do {
                while !Task.isCancelled {
                    try self.checkActive(epoch)
                    guard flow.ownsExpansion(self) else { throw CancellationError() }
                    // Prewarm transport without starting a synthesis stream.
                    try await ws.send(.string(try Wire.encode(["keep_alive": true])))
                    try await Task.sleep(for: .seconds(20))
                }
            } catch { self.report(error, flow: flow, epoch: epoch) }
        }
    }

    private func enqueue(_ action: VoiceAction) throws {
        guard let voiceContinuation else { throw CallError("Soniox: очередь TTS не готова.") }
        switch voiceContinuation.yield(action) {
        case .enqueued: queuedActions += 1
        case .dropped: throw CallError("Soniox: переполнена очередь TTS; звук не будет повторён.")
        case .terminated: throw CancellationError()
        @unknown default: throw CallError("Soniox: ошибка очереди TTS.")
        }
    }

    private func scheduleIdleClose(flow: Flow) {
        idleFlush?.cancel()
        let epoch = generation
        idleFlush = Task { @MainActor [weak self, weak flow] in
            // Soniox TTS terminates an unfinished stream after a few seconds
            // without text. Normally STT's final <end> closes this first.
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self, let flow, self.generation == epoch, !self.stopped, flow.ownsExpansion(self) else { return }
            do { try self.endUtterance() } catch { self.report(error, flow: flow, epoch: epoch) }
        }
    }

    private func endUtterance() throws {
        idleFlush?.cancel(); idleFlush = nil
        guard utteranceOpen else { return }
        utteranceOpen = false
        try enqueue(.end)
    }

    private func send(text: String, ws: URLSessionWebSocketTask, epoch: UUID) async throws {
        // A single active synthesis stream maintains conversation order even
        // when later translation tokens arrive during prior audio delivery.
        if let voiceStream, Self.now - voiceStream.began >= 45 {
            try await finishStream(ws: ws, epoch: epoch)
        }
        if voiceStream == nil {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let id = UUID().uuidString
            voiceStream = VoiceStream(id: id, began: Self.now)
            try await ws.send(.string(try Wire.encode(SonioxWire.ttsSetup(target: target, streamID: id))))
            try checkActive(epoch)
        }
        guard let id = voiceStream?.id, voiceStream?.sentEnd == false else { throw CallError("Soniox: некорректное состояние TTS.") }
        // Soniox permits up to 5000 characters per text frame.
        guard text.count <= 5000 else { throw CallError("Soniox: слишком длинный фрагмент TTS.") }
        try await ws.send(.string(try Wire.encode(["stream_id": id, "text": text, "text_end": false])))
        try checkActive(epoch)
    }

    private func finishStream(ws: URLSessionWebSocketTask, epoch: UUID) async throws {
        guard let id = voiceStream?.id else { return }
        voiceStream?.sentEnd = true
        try await ws.send(.string(try Wire.encode(["stream_id": id, "text": "", "text_end": true])))
        let deadline = Self.now + 30
        // `audio_end` is not completion. Wait for terminal acknowledgement,
        // including every preceding PCM frame, before starting the next stream.
        while voiceStream?.id == id {
            try checkActive(epoch)
            guard Self.now < deadline else { throw CallError("Soniox: TTS не подтвердил завершение.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try checkActive(epoch)
    }

    private func receiveVoice(_ object: [String: Any], flow: Flow, epoch: UUID) async throws {
        try SonioxWire.checkError(object, stage: "TTS")
        guard let id = object["stream_id"] as? String else { return }
        guard let current = voiceStream, current.id == id else { throw CallError("Soniox: неожиданный идентификатор TTS.") }
        if let encoded = object["audio"] as? String, !encoded.isEmpty {
            guard !current.receivedEnd, let pcm = Data(base64Encoded: encoded), !pcm.isEmpty, pcm.count % 2 == 0 else {
                throw CallError("Soniox: повреждённый PCM TTS.")
            }
            // Bound the render reserve without discarding or replaying voiced
            // data. Capture/STT remains independent of this backpressure.
            let deadline = Self.now + 12
            while let playback = flow.playback, playback.queuedSeconds > 0.8 {
                try checkActive(epoch)
                guard Self.now < deadline else { throw CallError("Soniox: очередь воспроизведения отстала.") }
                try await Task.sleep(for: .milliseconds(20))
            }
            try checkActive(epoch)
            guard voiceStream?.id == id, flow.ownsExpansion(self) else { throw CancellationError() }
            try flow.consumeTranslation(["type": "session.output_audio.delta", "delta": encoded])
            voiceStream?.receivedPCM = true
        }
        if object["audio_end"] as? Bool == true { voiceStream?.receivedEnd = true }
        if object["terminated"] as? Bool == true {
            guard voiceStream?.receivedPCM == true, voiceStream?.receivedEnd == true, voiceStream?.sentEnd == true else {
                throw CallError("Soniox: TTS завершён без полного аудио.")
            }
            voiceStream = nil
        }
    }

    private func checkActive(_ epoch: UUID) throws {
        try Task.checkCancellation()
        guard !stopped, generation == epoch else { throw CancellationError() }
    }

    private func report(_ error: Error, flow: Flow, epoch: UUID) {
        guard !Task.isCancelled, !stopped, generation == epoch, flow.ownsExpansion(self) else { return }
        flow.expansionFailure(self, error: error)
    }

    func stop() {
        // Change ownership first; a suspended receive/send cannot render
        // anything after a live switch, even if cancellation arrives late.
        generation = UUID(); stopped = true; voiceStarted = false
        idleFlush?.cancel(); idleFlush = nil
        voiceContinuation?.finish(); voiceContinuation = nil
        sender?.cancel(); sender = nil; receiver?.cancel(); receiver = nil; keepalive?.cancel(); keepalive = nil
        ttsSocket?.cancel(with: .goingAway, reason: nil); ttsSocket = nil
        sttSocket?.cancel(with: .goingAway, reason: nil); sttSocket = nil
        session = nil; key = ""; queuedActions = 0; voiceStream = nil
        utteranceOpen = false; sourceOpen = false; translationOpen = false
    }
}
