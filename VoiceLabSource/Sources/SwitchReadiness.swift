import Foundation

enum SwitchBoundary: String {
    case drained, phrasePause, deadline
    var preservesQueue: Bool { self != .drained }
}

// Strict drain is preferred; a live conversation must not wait indefinitely for
// both people to achieve perfect silence. Each direction uses its own clock.
struct SwitchReadiness {
    private var firstCaptureAt: Double?
    private var lastSpeechAt: Double?
    private var lastAudioAt: Double?
    private(set) var lastTextAt: Double?
    private var awaitingCascade = Set<Int>()

    mutating func capture(at now: Double, level: Double) {
        if firstCaptureAt == nil { firstCaptureAt = now }
        if level > 0.23 { lastSpeechAt = now }
    }

    mutating func audio(at now: Double) { lastAudioAt = now }
    mutating func text(at now: Double) { lastTextAt = now }

    // Scribe can merge consecutive committed fragments into one MT/TTS segment.
    mutating func cascade(_ event: String, fields: [String: Any], needsVoice: Bool) {
        guard let first = fields["segment"] as? Int else { return }
        if event == "cascade_asr_commit" {
            awaitingCascade.insert(first)
        } else if event == "cascade_speech_act_rejected" ||
                    event == (needsVoice ? "cascade_tts_completed" : "cascade_mt_completed") {
            let last = fields["segment_last"] as? Int ?? first
            awaitingCascade = awaitingCascade.filter { $0 < first || $0 > last }
        }
    }

    func drained(at now: Double, needsVoice: Bool, pendingAudio: Bool) -> Bool {
        guard let firstCaptureAt, awaitingCascade.isEmpty else { return false }
        if let lastSpeechAt {
            let delivered = needsVoice ? lastAudioAt : lastTextAt
            guard let delivered, delivered >= lastSpeechAt else { return false }
        }
        let latest = max(lastSpeechAt ?? firstCaptureAt, lastAudioAt ?? firstCaptureAt,
                         lastTextAt ?? firstCaptureAt)
        return LiveModelSwitchPolicy.canCommit(quietSeconds: now - latest, pendingVoice: pendingAudio,
                                               ready: true, active: true)
    }
    func boundary(at now: Double, waited: Double, needsVoice: Bool, pendingAudio: Bool) -> SwitchBoundary? {
        guard let firstCaptureAt else { return nil }
        if drained(at: now, needsVoice: needsVoice, pendingAudio: pendingAudio) { return .drained }
        // Prefer an individual speech pause after a short grace period. Do not
        // require post-noise PCM or an empty renderer: that PCM will drain.
        let speechPause = now - (lastSpeechAt ?? firstCaptureAt)
        let lastOutput = max(lastAudioAt ?? firstCaptureAt, lastTextAt ?? firstCaptureAt)
        if waited >= 2.5, speechPause >= 0.7, now - lastOutput >= 0.5, awaitingCascade.isEmpty {
            return .phrasePause
        }
        // Explicit selection is bounded even when background noise or an
        // uninterrupted utterance prevents a clean boundary. Preserve PCM
        // already received, but the unfinished old provider tail may be lost.
        if waited >= 7 { return .deadline }
        return nil
    }

}

enum PreparedSocketHealth {
    static let freshHandshakeSeconds = 3.0

    static func hasUnreadBacklog(continuousOutput: Bool, age: Double) -> Bool {
        continuousOutput && age >= freshHandshakeSeconds
    }

    static func usable(state: URLSessionTask.State, closeCode: URLSessionWebSocketTask.CloseCode) -> Bool {
        state == .running && closeCode == .invalid
    }
}

// An API setup acknowledgement is mandatory. WebSocket pong is useful as a
// diagnostic, not a hard prerequisite: some servers/frameworks only process
// control frames while actively receiving provider messages.
enum CandidateProbe: String {
    case pong, timeout, callbackError, closed, staleHandshake
    var acceptsLiveTransport: Bool { self == .pong || self == .timeout }
}
