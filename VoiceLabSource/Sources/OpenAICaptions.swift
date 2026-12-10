import Foundation

extension ListeningMode {
    func incomingEngine(subtitles: Bool, voice: VoiceEngine, recognizer: VoiceEngine? = nil) -> VoiceEngine? {
        if playsAudio { return voice }
        guard subtitles else { return nil }
        return recognizer ?? voice
    }
}

// gpt-live-transcribe streams before commit and requires client-side turn boundaries.
// Prefer pauses. A hard limit bounds latency on uninterrupted speech and the
// amount of uncommitted audio retained by the service during long silence.
struct CaptionTurnBoundary {
    private var bytesSinceCommit = 0
    private var activeBytes = 0
    private var trailingSilence = 0
    private var heardSpeech = false

    mutating func shouldCommit(bytes: Int, level: Double, containsSignal: Bool? = nil) -> Bool {
        bytesSinceCommit += bytes
        // Flow.level clamps the quietest microphone samples to zero. Even
        // those must bound an utterance if the underlying PCM is nonzero.
        if activeBytes > 0 || (containsSignal ?? (level > 0)) { activeBytes += bytes }
        if level > 0.045 {
            heardSpeech = true
            trailingSilence = 0
        } else {
            trailingSilence += bytes
        }
        let pause = heardSpeech && trailingSilence >= 48_000 * 28 / 100
        let wordGap = heardSpeech && activeBytes >= 48_000 * 36 / 10 && trailingSilence >= 48_000 * 8 / 100
        // Count the speech cap from signal onset. Leading digital silence
        // must never cause a commit in the middle of the very first word.
        let limit = activeBytes >= 48_000 * 5 || (activeBytes == 0 && bytesSinceCommit >= 48_000 * 20)
        guard pause || wordGap || limit else { return false }
        self = CaptionTurnBoundary()
        return true
    }
}

// One Responses request normally begins as soon as one turn is final. If
// several finalize during an outstanding request, translate consecutive turns
// together, preserving the utterances and context across their ASR boundaries.
struct CaptionTranslationQueue {
    private var sources = [String]()
    private var characters = 0
    var isEmpty: Bool { sources.isEmpty }

    mutating func append(_ texts: [String]) throws {
        let added = texts.reduce(0) { $0 + $1.count }
        guard added + characters <= 65_536, sources.count + texts.count <= 1_024 else {
            throw CallError("Перевод субтитров не успевает обработать накопившуюся речь.")
        }
        sources.append(contentsOf: texts)
        characters += added
    }

    mutating func take() -> String? {
        guard !sources.isEmpty else { return nil }
        var batch = sources.removeFirst()
        characters -= batch.count
        while let next = sources.first, batch.count + 1 + next.count <= 600 {
            batch += "\n" + sources.removeFirst()
            characters -= next.count
        }
        return batch
    }
}

// The WebSocket orders commit acknowledgements. Completed transcripts for
// different items can arrive in a different order, including before their ack.
struct CaptionTranscriptTurns {
    private struct Item {
        var partial = ""
        var final: String?
    }
    private var items: [String: Item] = [:]
    private var observed = [String]()
    private var committed = [String]()
    private var finished = [String]()
    private(set) var firstReleasedID: String?

    private var ordered: [String] { committed + observed.filter { !committed.contains($0) } }
    var firstID: String? { ordered.first }
    var draft: String {
        ordered.compactMap { id in items[id].map { $0.final ?? $0.partial } }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
    var canPreview: Bool { firstID.map { !committed.contains($0) } ?? false }
    var firstPartial: String { firstID.flatMap { items[$0]?.partial } ?? "" }

    mutating func receive(_ event: [String: Any]) throws -> [String] {
        firstReleasedID = nil
        let kind = event["type"] as? String
        switch kind {
        case "input_audio_buffer.committed", "conversation.item.input_audio_transcription.delta",
             "conversation.item.input_audio_transcription.completed":
            break
        case "conversation.item.input_audio_transcription.failed":
            throw CallError("OpenAI не смог распознать фразу для субтитров.")
        case "error": throw CallError(Wire.error(event))
        case "session.closed": throw CallError("OpenAI закрыл сеанс субтитров.")
        default: return []
        }
        guard let id = event["item_id"] as? String, !id.isEmpty else {
            throw CallError("OpenAI прислал субтитры без идентификатора фразы.")
        }
        guard !finished.contains(id) else { return [] }
        if items[id] == nil {
            guard items.count < 24 else { throw CallError("OpenAI не завершает распознавание фраз.") }
            observed.append(id)
            items[id] = Item()
        }
        switch kind {
        case "input_audio_buffer.committed":
            if !committed.contains(id) { committed.append(id) }
        case "conversation.item.input_audio_transcription.delta":
            if let delta = event["delta"] as? String { items[id]?.partial += delta }
        default:
            guard let final = event["transcript"] as? String else { throw CallError("OpenAI прислал неполную расшифровку.") }
            items[id]?.final = final
        }
        var ready = [String]()
        while let id = committed.first, let final = items[id]?.final {
            committed.removeFirst()
            observed.removeAll { $0 == id }
            items.removeValue(forKey: id)
            finished.append(id)
            if finished.count > 64 { finished.removeFirst() }
            let text = final.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                if ready.isEmpty { firstReleasedID = id }
                ready.append(text)
            }
        }
        return ready
    }
}

@MainActor
final class OpenAICaptions {
    nonisolated static let endpoint = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!
    nonisolated static func configuration(source: String) -> [String: Any] {
        let transcription: [String: Any] = ["model": "gpt-live-transcribe", "delay": "low",
                                            "languages": [source], "keywords": TechnicalGlossary.asrHints(maxCount: 24)]
        let input: [String: Any] = ["format": ["type": "audio/pcm", "rate": 24000],
                                    "turn_detection": NSNull(), "transcription": transcription]
        return ["type": "session.update", "session": ["type": "transcription", "audio": ["input": input]]]
    }

    private let key: String
    private let target: String
    private let session: URLSession
    private var turns = CaptionTranscriptTurns()
    private var boundary = CaptionTurnBoundary()
    private var context = [StreamingContextPair]()
    private var queue = CaptionTranslationQueue()
    private var worker: Task<Void, Never>?
    private var preview: Task<String, Error>?
    private var previewID: String?
    private var previewSource = ""
    private(set) var draftTranslation = ""
    var draftSource: String { turns.draft }

    init(key: String, target: String, session: URLSession) {
        self.key = key
        self.target = target
        self.session = session
    }

    func shouldCommit(_ frame: Data, level: Double) -> Bool {
        boundary.shouldCommit(bytes: frame.count, level: level, containsSignal: level > 0 || frame.contains(where: { $0 != 0 }))
    }

    func receive(_ event: [String: Any], flow: Flow) throws {
        let kind = event["type"] as? String
        let final = try turns.receive(event)
        defer {
            if kind == "conversation.item.input_audio_transcription.delta" || kind == "conversation.item.input_audio_transcription.completed" || !final.isEmpty {
                flow.publishCaptionDraft(translated: false)
            }
        }
        if flow.sourceCaptionsOnly {
            for source in final {
                let prefix = flow.stats.originalText.isEmpty ? "" : "\n"
                try flow.consumeTranslation(["type":"session.input_transcript.delta", "delta":prefix + source])
            }
            return
        }
        if final.isEmpty, worker == nil, previewID != nil, previewID != turns.firstID {
            clearPreview()
            flow.publishCaptionDraft(translated: true)
        }
        if !final.isEmpty {
            try queue.append(final)
            for source in final {
                let separator = flow.stats.originalText.isEmpty ? "" : "\n"
                try flow.consumeTranslation(["type": "session.input_transcript.delta", "delta": separator + source])
            }
            if worker == nil {
                if previewID != nil && previewID != turns.firstReleasedID {
                    clearPreview()
                    flow.publishCaptionDraft(translated: true)
                }
                startWorker(flow)
            }
        } else if worker == nil, queue.isEmpty, turns.canPreview, let id = turns.firstID, id != previewID {
            // One provisional translation per item. Final recognition may revise
            // words, so previews only enter the overlay, never the saved transcript.
            let source = turns.firstPartial.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = source.split(whereSeparator: { $0.isWhitespace })
            if (words.count >= 2 && source.count >= 8) || words.count >= 3 || source.count >= 24 {
                clearPreview()
                previewID = id
                previewSource = source
                preview = Task { [weak self, weak flow] in
                    guard let self, let flow else { throw CancellationError() }
                    return try await self.translate(source, flow: flow, previewID: id)
                }
            }
        }
    }

    private func translate(_ source: String, flow: Flow, previewID: String? = nil) async throws -> String {
        let tokenLimit = min(2048, max(512, source.utf8.count * 2))
        return try await StreamingTextProvider.translate(source: source, context: context, target: target,
                                                  key: key, session: session, maxOutputTokens: tokenLimit, onText: { [weak self, weak flow] text in
            guard !Task.isCancelled, let self, let flow, !flow.isClosed else { return }
            if let previewID {
                guard self.previewID == previewID else { return }
            } else if self.preview != nil {
                // The full utterance has produced its first token. Supersede
                // the prefix atomically, including callbacks already enqueued.
                self.clearPreview()
            }
            self.draftTranslation = text
            flow.noteCaptionProgress()
        }, onClause: { _ in })
    }

    private func startWorker(_ flow: Flow) {
        worker = Task { [weak self, weak flow] in
            guard let self, let flow else { return }
            defer { self.worker = nil }
            do {
                while let source = self.queue.take() {
                    try Task.checkCancellation()
                    let translation: String
                    if let pending = self.preview, self.previewSource == source {
                        do {
                            translation = try await pending.value
                        } catch {
                            // A speculative request can fail before ASR confirms this turn.
                            // Give the authoritative source its normal translation attempt.
                            try Task.checkCancellation()
                            guard !flow.isClosed else { return }
                            self.clearPreview()
                            translation = try await self.translate(source, flow: flow)
                        }
                    } else {
                        // An in-flight prefix can still win time to first text
                        // while the definitive request connects. Any correction
                        // to the recognized prefix invalidates it immediately.
                        if self.preview != nil && !Self.extendsPrefix(self.previewSource, source: source) {
                            self.clearPreview()
                            flow.publishCaptionDraft(translated: true)
                        }
                        translation = try await self.translate(source, flow: flow)
                    }
                    try Task.checkCancellation()
                    guard !flow.isClosed else { return }
                    self.clearPreview()
                    self.context.append(StreamingContextPair(source: source, target: translation))
                    if self.context.count > 6 { self.context.removeFirst() }
                    let separator = flow.stats.text.isEmpty ? "" : "\n"
                    try flow.consumeTranslation(["type": "session.output_transcript.delta", "delta": separator + translation])
                }
            } catch {
                if !Task.isCancelled && !flow.isClosed {
                    flow.captionTranslationFailed(error)
                }
            }
        }
    }

    private static func extendsPrefix(_ prefix: String, source: String) -> Bool {
        guard !prefix.isEmpty, let range = source.range(of: prefix, options: [.anchored, .caseInsensitive]) else { return false }
        return range.upperBound == source.endIndex || !source[range.upperBound].isLetter && !source[range.upperBound].isNumber
    }

    private func clearPreview() {
        preview?.cancel()
        preview = nil
        previewID = nil
        previewSource = ""
        draftTranslation = ""
    }

    func stop() {
        worker?.cancel()
        worker = nil
        clearPreview()
        queue = CaptionTranslationQueue()
    }
}
