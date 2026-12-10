import Foundation

// Only a Scribe committed_transcript is an irreversible input to MT or speech.
// Partial messages are replacements (also used for keepalives), never deltas.
enum StreamingASRParser {
    private static let fatalEvents: Set<String> = [
        "error", "auth_error", "quota_exceeded", "transcriber_error", "input_error",
        "invalid_request", "commit_throttled", "unaccepted_terms", "rate_limited",
        "queue_overflow", "resource_exhausted", "session_time_limit_exceeded",
        "chunk_size_exceeded", "insufficient_audio_activity"
    ]

    static func kind(_ event: [String: Any]) throws -> String {
        guard let kind = event["message_type"] as? String else {
            throw CallError("Некорректное событие Scribe.")
        }
        if fatalEvents.contains(kind) {
            throw CallError("Scribe: " + kind)
        }
        // Do not include arbitrary provider messages (potential transcripts or
        // credentials) in errors/telemetry.
        if kind.hasSuffix("_error") || event["error"] != nil {
            throw CallError("Scribe: ошибка API.")
        }
        return kind
    }

    static func committed(_ event: [String: Any]) throws -> String? {
        guard try kind(event) == "committed_transcript" else { return nil }
        guard let text = event["text"] as? String else {
            throw CallError("Scribe не вернул текст подтверждённого сегмента.")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct StreamingASRCommit {
    let ordinal: Int
    let source: String
    let receivedAt: Double
    let firstPartialAt: Double?
    let lastRevisionAt: Double?
    let partialRevisions: Int
}

// There is deliberately no textual deduplication of commits. Two successive
// identical final strings may be two genuinely repeated spoken phrases.
struct StreamingASRState {
    private(set) var partial = ""
    private(set) var nextOrdinal = 1
    private var firstPartialAt: Double?
    private var lastRevisionAt: Double?
    private var revisions = 0

    mutating func accept(_ event: [String: Any], now: Double) throws -> StreamingASRCommit? {
        let kind = try StreamingASRParser.kind(event)
        if kind == "partial_transcript" {
            guard let revision = event["text"] as? String else {
                throw CallError("Некорректная гипотеза Scribe.")
            }
            // Repeated keepalive messages don't alter the stable age.
            if revision != partial {
                partial = revision
                if firstPartialAt == nil && !revision.isEmpty { firstPartialAt = now }
                lastRevisionAt = now
                revisions += 1
            }
            return nil
        }
        guard kind == "committed_transcript" else { return nil }
        let text = try StreamingASRParser.committed(event)
        defer {
            partial = ""
            firstPartialAt = nil
            lastRevisionAt = nil
            revisions = 0
        }
        guard let text else { return nil }
        let commit = StreamingASRCommit(ordinal: nextOrdinal, source: text,
                                        receivedAt: now, firstPartialAt: firstPartialAt,
                                        lastRevisionAt: lastRevisionAt, partialRevisions: revisions)
        nextOrdinal += 1
        return commit
    }
}

struct StreamingSourceSegment {
    let firstOrdinal: Int
    let lastOrdinal: Int
    let source: String
    let firstCommitAt: Double
    let lastCommitAt: Double
    var count: Int { lastOrdinal - firstOrdinal + 1 }

    init(_ commit: StreamingASRCommit) {
        firstOrdinal = commit.ordinal
        lastOrdinal = commit.ordinal
        source = commit.source
        firstCommitAt = commit.receivedAt
        lastCommitAt = commit.receivedAt
    }

    private init(firstOrdinal: Int, lastOrdinal: Int, source: String,
                 firstCommitAt: Double, lastCommitAt: Double) {
        self.firstOrdinal = firstOrdinal
        self.lastOrdinal = lastOrdinal
        self.source = source
        self.firstCommitAt = firstCommitAt
        self.lastCommitAt = lastCommitAt
    }

    func appending(_ commit: StreamingASRCommit) -> Self {
        .init(firstOrdinal: firstOrdinal, lastOrdinal: commit.ordinal,
              source: source + " " + commit.source, firstCommitAt: firstCommitAt,
              lastCommitAt: commit.receivedAt)
    }
}

// Scribe's fast turn predictor/VAD can commit at a mid-sentence pause.
// Briefly join only clearly incomplete *committed* fragments. Never trim,
// reword, discard, interpret partials, or wait indefinitely for the next turn.
struct StreamingFragmentBuffer {
    static let maximumHold: Double = 0.65
    static let maximumCommits = 3
    static let maximumJoinedCharacters = 500
    private(set) var pending: StreamingSourceSegment?
    var deadline: Double? { pending.map { $0.firstCommitAt + Self.maximumHold } }

    private static let incompleteTails: Set<String> = [
        "a", "an", "the", "of", "to", "for", "with", "from", "at", "in", "on", "and", "or",
        "but", "if", "because", "that", "which", "than", "not",
        "и", "или", "но", "а", "что", "чтобы", "если", "потому", "когда",
        "в", "во", "на", "у", "к", "ко", "с", "со", "по", "за", "из", "от", "для", "без", "не"
    ]

    static func likelyIncomplete(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tail = trimmed.last else { return false }
        if trimmed.hasSuffix("...") || tail == "…" || ",:;—–-".contains(tail) { return true }
        // A definite end mark takes precedence; e.g. a genuine standalone "No."
        // or quoted command must not wait merely because it is brief.
        if ".!?。！？".contains(tail) { return false }
        if tail.isNumber { return true } // a paused phone number / quantity
        let word = trimmed.split { !$0.isLetter }.last.map { String($0).lowercased() } ?? ""
        return incompleteTails.contains(word)
    }

    mutating func accept(_ commit: StreamingASRCommit) -> [StreamingSourceSegment] {
        var ready: [StreamingSourceSegment] = []
        if let previous = pending,
           commit.receivedAt >= previous.firstCommitAt + Self.maximumHold ||
           previous.source.count + 1 + commit.source.count > Self.maximumJoinedCharacters ||
           previous.lastOrdinal + 1 != commit.ordinal {
            ready.append(previous)
            pending = nil
        }
        let combined = pending?.appending(commit) ?? StreamingSourceSegment(commit)
        pending = nil
        if Self.likelyIncomplete(combined.source),
           combined.count < Self.maximumCommits,
           combined.source.count <= Self.maximumJoinedCharacters,
           commit.receivedAt < combined.firstCommitAt + Self.maximumHold {
            pending = combined
        } else {
            ready.append(combined)
        }
        return ready
    }

    mutating func expire(now: Double) -> StreamingSourceSegment? {
        guard let pending, let deadline, now >= deadline else { return nil }
        self.pending = nil
        return pending
    }

    mutating func reset() { pending = nil }
}

// AsyncStream provides FIFO delivery with bounded storage. Its drop/termination
// result is NOT ignored: overrun must stop the flow rather than silently omit
// or replay speech. Each stage has precisely one worker.
struct StreamingBoundedQueue<Element> {
    let stream: AsyncStream<Element>
    private let continuation: AsyncStream<Element>.Continuation
    private let stage: String
    init(capacity: Int, stage: String) {
        let pair = AsyncStream<Element>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
        stream = pair.stream
        continuation = pair.continuation
        self.stage = stage
    }
    func offer(_ item: Element) throws {
        switch continuation.yield(item) {
        case .enqueued: return
        case .dropped:
            throw CallError("Очередь " + stage + " переполнена. Перевод остановлен без повтора фраз.")
        case .terminated:
            throw CancellationError()
        @unknown default:
            throw CallError("Не удалось поставить фразу в очередь " + stage + ".")
        }
    }
    func finish() { continuation.finish() }
}

// Source and translated text from the last completed MT turns only. Whole
// pairs are evicted to preserve identifiers/numbers, rather than slicing text.
struct StreamingRecentContext {
    private(set) var pairs: [StreamingContextPair] = []
    static let maximumPairs = 4
    static let maximumCharacters = 3000

    mutating func append(source: String, target: String) {
        pairs.append(StreamingContextPair(source: source, target: target))
        while pairs.count > Self.maximumPairs ||
                pairs.reduce(0, { $0 + $1.source.count + $1.target.count }) > Self.maximumCharacters {
            pairs.removeFirst()
        }
    }
}

private struct StreamingMTJob {
    let segment: StreamingSourceSegment
    let enqueuedAt: Double
}

struct StreamingVoiceJob {
    let segment: StreamingSourceSegment
    let clause: Int
    let text: String
    let enqueuedAt: Double
}

// HTTP remains the default and the baseline. The optional experimental mode
// uses one TTD WebSocket per committed (possibly joined) ASR segment.
enum StreamingVoiceMode { case http, dialogueWS }

struct StreamingDialogueEnd {
    let segment: StreamingSourceSegment
    let lastClause: Int
    let enqueuedAt: Double
}

enum StreamingDialogueWork {
    case clause(StreamingVoiceJob)
    case segmentEnd(StreamingDialogueEnd)

    var segment: StreamingSourceSegment {
        switch self {
        case .clause(let job): return job.segment
        case .segmentEnd(let end): return end.segment
        }
    }
    var clauseNumber: Int {
        switch self {
        case .clause(let job): return job.clause
        case .segmentEnd(let end): return end.lastClause
        }
    }
}

// Pure order guard. Only a successful MT completion enqueues segmentEnd.
// The single consumer cannot open the next connection until finish() returns
// for this one. No textual deduplication (repeated source/target words count).
struct StreamingDialogueOrder {
    enum Action: Equatable { case open, append, finish }
    private(set) var active: StreamingSourceSegment?
    private(set) var acceptedClauses = 0
    private(set) var lastFinishedOrdinal = 0

    mutating func accept(_ work: StreamingDialogueWork) throws -> Action {
        let segment = work.segment
        guard segment.firstOrdinal > 0, segment.lastOrdinal >= segment.firstOrdinal else {
            throw CallError("TTS WS: некорректный номер сегмента.")
        }
        func sameSegment(_ a: StreamingSourceSegment, _ b: StreamingSourceSegment) -> Bool {
            a.firstOrdinal == b.firstOrdinal && a.lastOrdinal == b.lastOrdinal
        }
        switch work {
        case .clause(let job):
            guard !job.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CallError("TTS WS: пустая фраза.")
            }
            if let active {
                guard sameSegment(active, segment), job.clause == acceptedClauses + 1 else {
                    throw CallError("TTS WS: нарушен порядок фраз.")
                }
                acceptedClauses += 1
                return .append
            }
            guard segment.firstOrdinal == lastFinishedOrdinal + 1, job.clause == 1 else {
                throw CallError("TTS WS: нарушен порядок сегментов.")
            }
            active = segment
            acceptedClauses = 1
            return .open
        case .segmentEnd(let end):
            guard let active, sameSegment(active, segment),
                  acceptedClauses > 0, end.lastClause == acceptedClauses else {
                throw CallError("TTS WS: некорректное завершение сегмента.")
            }
            lastFinishedOrdinal = segment.lastOrdinal
            self.active = nil
            acceptedClauses = 0
            return .finish
        }
    }

    mutating func reset() {
        active = nil
        acceptedClauses = 0
        lastFinishedOrdinal = 0
    }
}

@MainActor final class StreamingCascade {
    let target: String, eleven: String, textKey: String, session: URLSession
    private let voiceMode: StreamingVoiceMode
    private var asr = StreamingASRState()
    private var fragments = StreamingFragmentBuffer()
    private var context = StreamingRecentContext()
    private var fragmentTimer: Task<Void, Never>?
    private var mtWorker: Task<Void, Never>?
    private var voiceWorker: Task<Void, Never>?
    private let mtQueue = StreamingBoundedQueue<StreamingMTJob>(capacity: 6, stage: "MT")
    private let voiceQueue = StreamingBoundedQueue<StreamingVoiceJob>(capacity: 10, stage: "TTS")
    // The WS queue includes end sentinels. Admission is explicit; the socket's
    // own command queue has an independent 8-command bound.
    private let dialogueQueue = StreamingBoundedQueue<StreamingDialogueWork>(capacity: 16, stage: "TTS WS")
    private var dialogueOrder = StreamingDialogueOrder()
    private var activeDialogue: StreamingDialogueVoice?
    private var activeDialogueBegun: Double?
    private var lastAudioPreparedAt: Double?
    private var started = false
    private var stopped = false
    private static let mtQueueAgeLimit: Double = 8
    private static let voiceQueueAgeLimit: Double = 12
    private static let playbackHighWaterSeconds: Double = 1.8
    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    init(target: String, eleven: String, textKey: String, session: URLSession, voiceMode: StreamingVoiceMode = .http) {
        self.target = target
        self.eleven = eleven
        self.textKey = textKey
        self.session = session
        self.voiceMode = voiceMode
    }

    func request(source: String) -> URLRequest {
        // Documented Scribe v3 Live WebSocket turn prediction also keeps the
        // silence VAD fallback active. No periodic/manual forced mid-word cut.
        // Native 24k PCM is accepted by Scribe; avoid a lossy 24k->16k resample.
        var query = [
            "model_id": "scribe_v3_live", "audio_format": "pcm_24000",
            "commit_strategy": "turn_prediction", "vad_silence_threshold_secs": "0.55",
            "vad_threshold": "0.4", "min_speech_duration_ms": "100",
            "min_silence_duration_ms": "100", "no_verbatim": "false", "multilang_mode": "true"
        ].map { URLQueryItem(name: $0.key, value: $0.value) }
        if source != target, !source.isEmpty { query.append(URLQueryItem(name: "language_code", value: source)) }
        query += TechnicalGlossary.asrHints().map { URLQueryItem(name: "keyterms", value: $0) }
        return wsRequest(requestURL("wss://api.elevenlabs.io/v1/speech-to-text/realtime", query: query), key: eleven)
    }

    func noteAudioPrepared() {
        // This time measures local packet preparation, not a network RTT.
        lastAudioPreparedAt = Self.now
    }

    func audio(_ pcm: Data, level: Double) -> [String: Any] {
        noteAudioPrepared()
        return ["message_type": "input_audio_chunk", "sample_rate": 24000,
                "audio_base_64": pcm.base64EncodedString(), "commit": false]
    }

    static func segment(_ event: [String: Any]) throws -> String? {
        try StreamingASRParser.committed(event)
    }

    private func checkActive(_ flow: Flow) throws {
        try Task.checkCancellation()
        guard started, !stopped, !flow.isClosed else { throw CancellationError() }
    }

    private func record(_ event: String, flow: Flow, segment: StreamingSourceSegment,
                        extra: [String: Any] = [:]) {
        var fields = extra
        fields["segment"] = segment.firstOrdinal
        fields["segment_last"] = segment.lastOrdinal
        fields["segment_elapsed_ms"] = max(0, Self.now - segment.firstCommitAt) * 1000
        flow.noteCascadeEvent(event,fields:fields)
    }

    private func failure(_ error: Error, stage: String, flow: Flow,
                         segment: StreamingSourceSegment? = nil, clause: Int? = nil) {
        guard !stopped, !flow.isClosed, !Task.isCancelled else { return }
        var fields: [String: Any] = ["stage": stage]
        if let clause { fields["clause"] = clause }
        if let segment {
            record("cascade_stage_failure", flow: flow, segment: segment, extra: fields)
        } else {
            flow.noteCascadeEvent("cascade_stage_failure",fields:fields)
        }
        if voiceMode == .dialogueWS {
            // No automatic fallback/reconnect of a partially audible MT/TTS
            // segment. Restore original audio through Flow's normal fail-open.
            flow.failure("Потоковый каскад WS: " + error.localizedDescription)
        } else {
            flow.failure(error)
        }
    }

    private func enqueue(_ segment: StreamingSourceSegment, flow: Flow) throws {
        try checkActive(flow)
        let now = Self.now
        do { try mtQueue.offer(.init(segment: segment, enqueuedAt: now)) }
        catch {
            record("cascade_stage_failure", flow: flow, segment: segment, extra: ["stage": "mt_admission"])
            throw error
        }
        record("cascade_mt_enqueued", flow: flow, segment: segment,
               extra: ["fragment_hold_ms": max(0, now - segment.firstCommitAt) * 1000])
    }

    func receive(_ event: [String: Any], flow: Flow) throws {
        try checkActive(flow)
        let now = Self.now
        let commit: StreamingASRCommit?
        do { commit = try asr.accept(event, now: now) }
        catch {
            flow.noteCascadeEvent("cascade_stage_failure",fields:["stage":"asr"])
            throw error
        }
        guard let commit else { return }
        var fields: [String: Any] = ["asr_partial_revisions": commit.partialRevisions]
        if let first = commit.firstPartialAt { fields["asr_partial_to_commit_ms"] = max(0, now - first) * 1000 }
        if let last = commit.lastRevisionAt { fields["asr_last_revision_to_commit_ms"] = max(0, now - last) * 1000 }
        if let prepared = lastAudioPreparedAt { fields["audio_prepare_to_commit_ms"] = max(0, now - prepared) * 1000 }
        record("cascade_asr_commit", flow: flow, segment: .init(commit), extra: fields)
        try flow.consumeTranslation(["type": "session.input_transcript.delta", "delta": commit.source + " "])
        try checkActive(flow)
        for segment in fragments.accept(commit) { try enqueue(segment, flow: flow) }
        if let pending = fragments.pending {
            record("cascade_fragment_buffered", flow: flow, segment: pending)
        }
        scheduleFragmentExpiry(flow: flow)
    }

    private func scheduleFragmentExpiry(flow: Flow) {
        fragmentTimer?.cancel()
        fragmentTimer = nil
        guard let deadline = fragments.deadline else { return }
        fragmentTimer = Task { [weak self, weak flow] in
            do { try await Task.sleep(for: .seconds(max(0, deadline - Self.now))) }
            catch { return }
            guard let self, let flow, !Task.isCancelled, !self.stopped, !flow.isClosed else { return }
            // Clear our own handle before a failure may synchronously close Flow.
            self.fragmentTimer = nil
            if let segment = self.fragments.expire(now: Self.now) {
                do { try self.enqueue(segment, flow: flow) }
                catch { self.failure(error, stage: "fragment_flush", flow: flow, segment: segment) }
            } else {
                self.scheduleFragmentExpiry(flow: flow)
            }
        }
    }

    func start(flow: Flow) {
        guard !started, !stopped, !flow.isClosed else { return }
        started = true
        // Separate single workers: segment n+1 MT may overlap n's TTS/playback.
        // TTS consumes complete target clauses in the exact same FIFO order.
        let mtStream = mtQueue.stream
        mtWorker = Task { [weak self, weak flow] in
            for await job in mtStream {
                guard let self, let flow, !self.stopped, !Task.isCancelled, !flow.isClosed else { return }
                do { try await self.translate(job, flow: flow) }
                catch {
                    self.mtWorker = nil
                    self.failure(error, stage: "mt", flow: flow, segment: job.segment)
                    return
                }
            }
        }
        if flow.rendersAudio || flow.collectsAudio {
            if voiceMode == .dialogueWS {
                let stream = dialogueQueue.stream
                voiceWorker = Task { [weak self, weak flow] in
                    for await work in stream {
                        guard let self, let flow, !self.stopped, !Task.isCancelled, !flow.isClosed else { return }
                        do { try await self.processDialogue(work, flow: flow) }
                        catch {
                            self.voiceWorker = nil
                            self.closeActiveDialogue()
                            self.failure(error, stage: "tts_ws", flow: flow, segment: work.segment, clause: work.clauseNumber)
                            return
                        }
                    }
                }
            } else {
                let voiceStream = voiceQueue.stream
                voiceWorker = Task { [weak self, weak flow] in
                    for await job in voiceStream {
                        guard let self, let flow, !self.stopped, !Task.isCancelled, !flow.isClosed else { return }
                        do { try await self.speak(job, flow: flow) }
                        catch {
                            self.voiceWorker = nil
                            self.failure(error, stage: "tts", flow: flow, segment: job.segment, clause: job.clause)
                            return
                        }
                    }
                }
            }
        }
    }

    private func translate(_ job: StreamingMTJob, flow: Flow) async throws {
        try checkActive(flow)
        let segment = job.segment, begun = Self.now
        let q = max(0, begun - job.enqueuedAt)
        guard q <= Self.mtQueueAgeLimit else { throw CallError("Очередь MT слишком устарела. Перевод остановлен.") }
        record("cascade_mt_started", flow: flow, segment: segment, extra: ["mt_queue_ms": q * 1000])
        let needsVoice = flow.rendersAudio || flow.collectsAudio
        var clauseNumber = 0
        let guarded = flow.guardSpeechActs && TranslationSpeechActGuard.kind(segment.source) != .ordinary
        var deferredClauses:[String]=[]
        // No speculative MT from uncommitted ASR: even stable-looking revisions
        // can change a number, negation or name. Start as soon as committed.
        let translated = try await StreamingTextProvider.translate(
            source: segment.source, context: context.pairs, target: target, key: textKey, session: session
        ) { clause in
            try self.checkActive(flow)
            guard !clause.isEmpty else { throw CallError("MT вернул пустую фразу.") }
            clauseNumber += 1
            if clauseNumber == 1 {
                self.record("cascade_mt_first_clause", flow: flow, segment: segment,
                            extra: ["mt_first_clause_ms": max(0, Self.now - begun) * 1000])
            }
            if guarded {
                deferredClauses.append(clause)
                return
            }
            if needsVoice {
                do {
                    let job = StreamingVoiceJob(segment: segment, clause: clauseNumber,
                                                text: clause, enqueuedAt: Self.now)
                    if self.voiceMode == .dialogueWS {
                        try self.dialogueQueue.offer(.clause(job))
                    } else {
                        try self.voiceQueue.offer(job)
                    }
                } catch {
                    self.record("cascade_stage_failure", flow: flow, segment: segment,
                                extra: ["stage": "tts_admission", "clause": clauseNumber])
                    throw error
                }
            }
        }
        try checkActive(flow)
        // The provider callback partitions the translation; do not synthesize
        // the complete result again (even if it was a single emitted clause).
        guard clauseNumber > 0, !translated.isEmpty else {
            throw CallError("MT завершился без подтверждённых фраз.")
        }
        if guarded {
            guard TranslationSpeechActGuard.accepted(source:segment.source,translation:translated) else{
                // No rejected text is voiced or inserted into the bilingual
                // context. Source transcription is already visible locally.
                self.record("cascade_speech_act_rejected",flow:flow,segment:segment,extra:["guard_reason":"question_or_request"])
                flow.status="Вопрос не озвучен: перевод не прошёл проверку. Проверьте оригинал в субтитрах."
                return
            }
            if needsVoice {
                for (index,clause) in deferredClauses.enumerated(){
                    let voiceJob=StreamingVoiceJob(segment:segment,clause:index+1,text:clause,enqueuedAt:Self.now)
                    if voiceMode == .dialogueWS {try dialogueQueue.offer(.clause(voiceJob))}
                    else{try voiceQueue.offer(voiceJob)}
                }
            }
        }
        try flow.consumeTranslation(["type": "session.output_transcript.delta", "delta": translated + " "])
        try checkActive(flow)
        if needsVoice, voiceMode == .dialogueWS {
            // End is never enqueued for a failed/incomplete MT response.
            // The MT worker cannot begin the next segment before this sentinel.
            do {
                try dialogueQueue.offer(.segmentEnd(.init(segment: segment, lastClause: clauseNumber,
                                                          enqueuedAt: Self.now)))
            } catch {
                record("cascade_stage_failure", flow: flow, segment: segment,
                       extra: ["stage": "tts_ws_end_admission", "clause": clauseNumber])
                throw error
            }
        }
        context.append(source: segment.source, target: translated)
        record("cascade_mt_completed", flow: flow, segment: segment,
               extra: ["mt_total_ms": max(0, Self.now - begun) * 1000, "clauses": clauseNumber])
    }

    private func waitForPlayback(flow: Flow, until deadline: Double) async throws {
        try checkActive(flow)
        while (flow.playback?.queuedSeconds ?? 0) > Self.playbackHighWaterSeconds {
            guard Self.now < deadline else {
                throw CallError("Очередь воспроизведения TTS не успевает. Перевод остановлен.")
            }
            try await Task.sleep(for: .milliseconds(40))
            try checkActive(flow)
        }
    }

    private func processDialogue(_ work: StreamingDialogueWork, flow: Flow) async throws {
        try checkActive(flow)
        let action = try dialogueOrder.accept(work)
        let segment = work.segment
        switch (action, work) {
        case (.open, .clause(let job)):
            guard activeDialogue == nil else { throw CallError("TTS WS: предыдущий сегмент ещё активен.") }
            try await waitForPlayback(flow: flow, until: job.enqueuedAt + Self.voiceQueueAgeLimit)
            let begun = Self.now
            let q = max(0, begun - job.enqueuedAt)
            guard q <= Self.voiceQueueAgeLimit else { throw CallError("Очередь TTS WS слишком устарела.") }
            record("cascade_tts_started", flow: flow, segment: segment,
                   extra: ["clause": 1, "tts_queue_ms": q * 1000, "transport": "ttd_ws"])
            let dialogue = makeDialogue(segment: segment, begun: begun, flow: flow)
            activeDialogue = dialogue
            activeDialogueBegun = begun
            try dialogue.append(job.text)
            await Task.yield()

        case (.append, .clause(let job)):
            guard var dialogue = activeDialogue else { throw CallError("TTS WS: отсутствует активный сегмент.") }
            guard Self.now - job.enqueuedAt <= Self.voiceQueueAgeLimit else {
                throw CallError("Очередь фраз TTS WS слишком устарела.")
            }
            if !dialogue.canAccept(job.text) {
                // A long monologue: finish the current socket (its audio plays
                // out in order) and continue on a fresh one instead of failing.
                try await dialogue.finish()
                try checkActive(flow)
                record("cascade_tts_rotated", flow: flow, segment: segment, extra: ["transport": "ttd_ws"])
                dialogue = makeDialogue(segment: segment, begun: Self.now, flow: flow)
                activeDialogue = dialogue
            }
            try dialogue.append(job.text)
            await Task.yield()

        case (.finish, .segmentEnd(let end)):
            guard let dialogue = activeDialogue, let begun = activeDialogueBegun else {
                throw CallError("TTS WS: отсутствует завершаемый сегмент.")
            }
            guard Self.now - end.enqueuedAt <= Self.voiceQueueAgeLimit else {
                throw CallError("Очередь завершения TTS WS слишком устарела.")
            }
            // Only is_final (not flush or per-turn audio) completes the segment.
            // No next voice work can run before this await returns.
            try await dialogue.finish()
            try checkActive(flow)
            record("cascade_tts_completed", flow: flow, segment: segment,
                   extra: ["clause": end.lastClause, "clauses": end.lastClause,
                           "tts_total_ms": max(0, Self.now - begun) * 1000, "transport": "ttd_ws"])
            activeDialogue = nil
            activeDialogueBegun = nil

        default:
            throw CallError("TTS WS: неожиданный тип задания.")
        }
    }

    private func makeDialogue(segment: StreamingSourceSegment, begun: Double, flow: Flow) -> StreamingDialogueVoice {
            var firstPCM = false
            let dialogue = StreamingDialogueVoice(
                target: target, key: eleven, session: session,
                onFailure: { [weak self, weak flow] error in
                    guard let self, let flow else { return }
                    // Report asynchronous socket errors even if MT has not
                    // yet produced the next clause/sentinel.
                    self.failure(error, stage: "tts_ws_transport", flow: flow, segment: segment)
                }
            ) { [weak self, weak flow] pcm in
                guard let self, let flow else { throw CancellationError() }
                try self.checkActive(flow)
                guard !pcm.isEmpty, pcm.count % 2 == 0 else { throw CallError("Некорректный PCM от TTS WS.") }
                if !firstPCM {
                    firstPCM = true
                    self.record("cascade_tts_first_audio", flow: flow, segment: segment,
                                extra: ["clause": 1, "tts_first_audio_ms": max(0, Self.now - begun) * 1000,
                                        "transport": "ttd_ws"])
                }
                try await self.waitForPlayback(flow: flow, until: Self.now + Self.voiceQueueAgeLimit)
                try self.checkActive(flow)
                try flow.consumeTranslation(["type": "session.output_audio.delta", "delta": pcm.base64EncodedString()])
            }
            return dialogue
    }

    private func closeActiveDialogue() {
        let dialogue = activeDialogue
        activeDialogue = nil
        activeDialogueBegun = nil
        dialogueOrder.reset()
        dialogue?.cancel()
    }

    private func speak(_ job: StreamingVoiceJob, flow: Flow) async throws {
        try checkActive(flow)
        let segment = job.segment
        let deadline = job.enqueuedAt + Self.voiceQueueAgeLimit
        try await waitForPlayback(flow: flow, until: deadline)
        let begun = Self.now
        let q = max(0, begun - job.enqueuedAt)
        guard q <= Self.voiceQueueAgeLimit else { throw CallError("Очередь TTS слишком устарела. Перевод остановлен.") }
        record("cascade_tts_started", flow: flow, segment: segment,
               extra: ["clause": job.clause, "tts_queue_ms": q * 1000])
        var firstPCM = false
        try await StreamingVoiceProvider.synthesize(job.text, target: target, key: eleven, session: session) { pcm in
            try self.checkActive(flow)
            guard !pcm.isEmpty, pcm.count % 2 == 0 else { throw CallError("Некорректный PCM от TTS.") }
            if !firstPCM {
                firstPCM = true
                // This is first received PCM, not first audible playback.
                self.record("cascade_tts_first_audio", flow: flow, segment: segment,
                            extra: ["clause": job.clause, "tts_first_audio_ms": max(0, Self.now - begun) * 1000])
            }
            // Throttle the packet consumer to maintain a small render reserve.
            // Never discard voiced chunks or retry after partial audio delivery.
            try await self.waitForPlayback(flow: flow, until: Self.now + Self.voiceQueueAgeLimit)
            try self.checkActive(flow)
            try flow.consumeTranslation(["type": "session.output_audio.delta", "delta": pcm.base64EncodedString()])
        }
        try checkActive(flow)
        guard firstPCM else { throw CallError("TTS не вернул аудио.") }
        record("cascade_tts_completed", flow: flow, segment: segment,
               extra: ["clause": job.clause, "tts_total_ms": max(0, Self.now - begun) * 1000])
    }

    deinit {
        // Normal teardown is synchronous stop(); this is a final safeguard if
        // an owner disappears while the workers are idle.
        fragmentTimer?.cancel()
        mtQueue.finish()
        voiceQueue.finish()
        dialogueQueue.finish()
        mtWorker?.cancel()
        voiceWorker?.cancel()
        if let activeDialogue {
            Task { @MainActor in activeDialogue.cancel() }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        closeActiveDialogue()
        fragmentTimer?.cancel()
        fragmentTimer = nil
        fragments.reset()
        mtQueue.finish()
        voiceQueue.finish()
        dialogueQueue.finish()
        mtWorker?.cancel()
        voiceWorker?.cancel()
        mtWorker = nil
        voiceWorker = nil
    }
}
