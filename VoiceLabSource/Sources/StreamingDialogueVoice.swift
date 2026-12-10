import Foundation

// EXPERIMENTAL; NOT selected by the stable HTTP cascade. Verified against the
// documented protocol (not a live credential test):
// https://elevenlabs.io/docs/api-reference/text-to-dialogue/ttd-websocket
// https://elevenlabs.io/docs/eleven-api/guides/how-to/websockets/realtime-tdd
//
// One connection spans all immutable MT clauses in one committed source
// segment. `flush` forces short-buffer audio, but is NOT documented to close
// a turn. A `new_turn` begins another turn and finalizes the preceding one;
// we intentionally do not create an artificial next turn just to delimit
// audio. `close_socket` followed by `is_final` is the authoritative segment
// boundary. The next source segment may start only after `finish()` succeeds.
// Integration: construct -> append per StreamingTextProvider callback ->
// await finish() (all audio delivered); cancel on invalidation/error. Do NOT
// enqueue a second copy or fall back after an audio callback may have escaped.

struct DialogueVoiceFrame {
    let audio: Data?
    let finalForTurn: Bool
    let final: Bool
}

enum DialogueVoiceWire {
    static let maximumMessageBytes = 2 * 1024 * 1024

    static func request(target: String, key: String) -> URLRequest {
        let url = requestURL("wss://api.elevenlabs.io/v1/text-to-dialogue/stream-input", query: [
            URLQueryItem(name: "model_id", value: "eleven_v4_turbo"),
            URLQueryItem(name: "output_format", value: "pcm_24000"),
            URLQueryItem(name: "language_code", value: target)
        ])
        return wsRequest(url, key: key)
    }

    static func registration(voice: String) throws -> String {
        try encode(["voices": [voice]])
    }

    static func input(_ clause: String, voice: String) throws -> String {
        // Trailing space preserves token boundaries across incremental inputs.
        try encode(["inputs": [["text": clause + " ", "voice_id": voice, "new_turn": false]]])
    }

    static func flush() throws -> String { try encode(["flush": true]) }
    static func keepAlive() throws -> String { try encode(["keep_alive": true]) }
    static func close() throws -> String { try encode(["close_socket": true]) }

    private static func encode(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static func parse(_ message: Data) throws -> DialogueVoiceFrame {
        guard message.count <= maximumMessageBytes,
              let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any] else {
            throw CallError("Eleven dialogue WS: invalid message")
        }
        // Do not echo server error bodies: they may contain transcript text.
        if object["error"] != nil && !(object["error"] is NSNull) {
            throw CallError("Eleven dialogue WS: server error")
        }
        if let code = object["status_code"] as? Int, code >= 400 {
            throw CallError("Eleven dialogue WS: server error HTTP \(code)")
        }
        if let type = object["type"] as? String, type == "error" {
            throw CallError("Eleven dialogue WS: server error")
        }
        func flag(_ name: String) throws -> Bool {
            guard let value = object[name] else { return false }
            // NSNumber bridges 0/1 to Bool; reject non-JSON-boolean fields.
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw CallError("Eleven dialogue WS: invalid final marker")
            }
            return number.boolValue
        }
        let finalForTurn = try flag("is_final_audio_for_turn")
        let final = try flag("is_final")
        var audio: Data?
        if let value = object["audio"], !(value is NSNull) {
            guard let raw = value as? String, let bytes = Data(base64Encoded: raw) else {
                throw CallError("Eleven dialogue WS: invalid PCM base64")
            }
            audio = bytes
        }
        guard audio != nil || finalForTurn || final else {
            throw CallError("Eleven dialogue WS: unrecognized response")
        }
        return DialogueVoiceFrame(audio: audio, finalForTurn: finalForTurn, final: final)
    }
}

// Pure audio/terminal state, shared by the socket receiver and offline tests.
// A frame may split a PCM sample, so framer spans frame and turn boundaries.
struct DialogueVoiceAudioAssembler {
    private var framer = StreamingPCMFramer()
    private(set) var completed = false
    private(set) var receivedPCM = false
    private(set) var turnMarkers = 0

    mutating func consume(_ frame: DialogueVoiceFrame, closeRequested: Bool) throws -> [Data] {
        guard !completed else { throw CallError("Eleven dialogue WS: audio after final") }
        guard !frame.final || closeRequested else { throw CallError("Eleven dialogue WS: unexpected final") }
        var packets = [Data]()
        if let audio = frame.audio {
            for byte in audio {
                if let packet = framer.append(byte) { packets.append(packet) }
            }
        }
        if frame.finalForTurn { turnMarkers += 1 }
        // is_final_audio_for_turn alone cannot finish this source segment;
        // an arbitrary number of future clauses can still arrive.
        if frame.final {
            if let tail = try framer.finish() { packets.append(tail) }
            guard receivedPCM || !packets.isEmpty else { throw CallError("Eleven dialogue WS: empty audio") }
            completed = true
        }
        receivedPCM = receivedPCM || !packets.isEmpty
        return packets
    }

    func requireCompletion() throws {
        guard completed else { throw CallError("Eleven dialogue WS: disconnected before is_final") }
    }
}

import CoreFoundation

@MainActor final class StreamingDialogueVoice {
    private enum Command: Sendable {
        case clause(String)
        case keepAlive
    }
    private enum Side: Sendable {
        case sentClose
        case receivedFinal
    }
    private let socket: URLSessionWebSocketTask
    private let voice: String
    private let emit: (Data) async throws -> Void
    private let onFailure: ((Error) -> Void)?
    private let commands = AsyncThrowingStream<Command, Error>.makeStream(bufferingPolicy: .bufferingOldest(8))
    private var worker: Task<Void, Error>?
    private var failure: Error?
    private var closedInput = false
    private var closeRequested = false
    private var finished = false
    private var keepAliveQueued = false
    private var acceptedCharacters = 0
    private var acceptedClauses = 0
    private let startedAt = ContinuousClock.now
    private var progressAt = ContinuousClock.now
    private var sentAt = ContinuousClock.now
    // Callbacks may schedule PCM then throw. Mark before awaiting, never retry
    // or replay this unit even on a transport/final/PCM error.
    private(set) var audioMayHaveEscaped = false

    init(target: String, key: String, session: URLSession, voice: String = elevenVoice,
         onFailure: ((Error) -> Void)? = nil, emit: @escaping (Data) async throws -> Void) {
        socket = session.webSocketTask(with: DialogueVoiceWire.request(target: target, key: key))
        socket.maximumMessageSize = DialogueVoiceWire.maximumMessageBytes
        self.voice = voice
        self.emit = emit
        self.onFailure = onFailure
        socket.resume()
        worker = Task { [self] in
            do {
                try await run()
                finished = true
            } catch {
                if failure == nil { failure = error }
                closedInput = true
                // Failure can precede the next MT clause. Notify the owning
                // flow immediately, but never on an intentional cancellation.
                if !Task.isCancelled { onFailure?(failure ?? error) }
                throw failure ?? error
            }
        }
    }

    /// True while this socket can take one more clause within its text and
    /// lifetime bounds. A long monologue rotates to a fresh socket instead of
    /// aborting the call (the hard limits below stay as a safety net).
    func canAccept(_ clause: String) -> Bool {
        let bytes = clause.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
        return failure == nil && !closedInput && !finished
            && acceptedCharacters + bytes <= 16_384 && acceptedClauses < 48
            && startedAt.duration(to: ContinuousClock.now) < .seconds(45)
    }

    // Synchronous bounded enqueue. A producer must provide only immutable,
    // nonempty target clauses from a committed ASR segment, once and in order.
    func append(_ clause: String) throws {
        try Task.checkCancellation()
        if let failure { throw failure }
        guard !closedInput, !finished else { throw CallError("Eleven dialogue WS: input already closed") }
        let text = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CallError("Eleven dialogue WS: empty clause") }
        guard text.utf8.count <= 4096, acceptedCharacters + text.utf8.count <= 16_384, acceptedClauses < 48 else {
            let error = CallError("Eleven dialogue WS: source segment exceeds text bound")
            abort(error)
            throw error
        }
        switch commands.continuation.yield(.clause(text)) {
        case .enqueued:
            acceptedCharacters += text.utf8.count
            acceptedClauses += 1
        case .dropped, .terminated:
            let error = CallError("Eleven dialogue WS: clause queue overflow or closed")
            abort(error)
            throw error
        @unknown default:
            let error = CallError("Eleven dialogue WS: invalid queue state")
            abort(error)
            throw error
        }
    }

    // Ends input once and waits for the documented is_final marker; does not
    // merely wait for one chunk or for the per-turn marker. No retry.
    func finish() async throws {
        if finished { return }
        if !closedInput {
            if acceptedClauses == 0 { abort(CallError("Eleven dialogue WS: empty source segment")) }
            closedInput = true
            commands.continuation.finish()
        }
        let socket = self.socket
        guard let worker else { throw failure ?? CallError("Eleven dialogue WS: missing session") }
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await worker.value
            try Task.checkCancellation()
        }, onCancel: {
            worker.cancel()
            socket.cancel(with: .goingAway, reason: nil)
        })
    }

    func cancel() {
        guard !finished else { return }
        abort(CancellationError())
    }

    // Smoke-test/convenience API for a single already-complete segment.
    // For real streaming, construct and append during streamed MT instead.
    static func synthesize(_ text: String, target: String, key: String, session: URLSession,
                           emit: @escaping (Data) async throws -> Void) async throws {
        try Task.checkCancellation()
        let dialogue = StreamingDialogueVoice(target: target, key: key, session: session, emit: emit)
        defer { dialogue.cancel() }
        try dialogue.append(text)
        try await dialogue.finish()
    }

    private func abort(_ error: Error) {
        if failure == nil { failure = error }
        closedInput = true
        commands.continuation.finish(throwing: error)
        worker?.cancel()
        socket.cancel(with: .goingAway, reason: nil)
    }

    private func run() async throws {
        let socket = self.socket
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of: Side.self) { group in
                // Serialize all client sends through one loop. The receiver
                // runs concurrently so first PCM arrives before final text.
                group.addTask { @MainActor [self] in try await sendLoop(); return .sentClose }
                group.addTask { @MainActor [self] in try await receiveLoop(); return .receivedFinal }
                group.addTask { @MainActor [self] in
                    try await timerLoop()
                    throw CallError("Eleven dialogue WS: timer unexpectedly stopped")
                }
                defer {
                    group.cancelAll()
                    // Necessary even when an async receive is waiting, and on
                    // a callback failure after speech has escaped.
                    commands.continuation.finish()
                    socket.cancel(with: .goingAway, reason: nil)
                }
                var sent = false
                var received = false
                while let side = try await group.next() {
                    switch side {
                    case .sentClose: sent = true
                    case .receivedFinal: received = true
                    }
                    if sent && received { return }
                }
                throw CallError("Eleven dialogue WS: session ended before final")
            }
        }, onCancel: { socket.cancel(with: .goingAway, reason: nil) })
    }

    private func sendLoop() async throws {
        try await send(DialogueVoiceWire.registration(voice: voice), progress: true)
        for try await command in commands.stream {
            try Task.checkCancellation()
            switch command {
            case .clause(let text):
                try await send(DialogueVoiceWire.input(text, voice: voice), progress: true)
                // Use a distinct control frame so buffered text is already
                // submitted when flush executes. Never assume this is final.
                try await send(DialogueVoiceWire.flush(), progress: false)
            case .keepAlive:
                keepAliveQueued = false
                if !closeRequested { try await send(DialogueVoiceWire.keepAlive(), progress: false) }
            }
        }
        try Task.checkCancellation()
        closeRequested = true // final can arrive before send() returns
        try await send(DialogueVoiceWire.close(), progress: true)
    }

    private func send(_ text: String, progress: Bool) async throws {
        try Task.checkCancellation()
        try await socket.send(.string(text))
        sentAt = .now
        if progress { progressAt = sentAt }
    }

    private func receiveLoop() async throws {
        var assembler = DialogueVoiceAudioAssembler()
        while !assembler.completed {
            try Task.checkCancellation()
            let incoming = try await socket.receive()
            try Task.checkCancellation()
            let data: Data
            switch incoming {
            case .string(let message): data = Data(message.utf8)
            case .data(let message): data = message
            @unknown default: throw CallError("Eleven dialogue WS: unsupported frame type")
            }
            let frame = try DialogueVoiceWire.parse(data)
            let packets = try assembler.consume(frame, closeRequested: closeRequested)
            if frame.final || frame.finalForTurn || !(frame.audio?.isEmpty ?? true) { progressAt = .now }
            for packet in packets {
                try Task.checkCancellation()
                audioMayHaveEscaped = true
                try await emit(packet)
                try Task.checkCancellation()
                progressAt = .now
                await Task.yield()
            }
        }
        try assembler.requireCompletion()
    }

    private func timerLoop() async throws {
        while true {
            try await Task.sleep(for: .seconds(1))
            try Task.checkCancellation()
            let now = ContinuousClock.now
            guard startedAt.duration(to: now) < .seconds(60) else { throw CallError("Eleven dialogue WS: session timeout") }
            guard progressAt.duration(to: now) < .seconds(15) else { throw CallError("Eleven dialogue WS: no-progress timeout") }
            if !closedInput, !keepAliveQueued, sentAt.duration(to: now) >= .seconds(8) {
                // If the bounded queue is full, text traffic is already waiting;
                // dropping only this idle control is safe. Never drop clauses.
                if case .enqueued = commands.continuation.yield(.keepAlive) { keepAliveQueued = true }
            }
        }
    }
}
