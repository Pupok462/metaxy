import Foundation

/// Presentation only: preserve the provider error in session diagnostics and
/// recognize an exact code rather than guessing from translated error prose.
struct CallFailurePresentation {
    let title: String
    let message: String

    init?(_ diagnostic: String) {
        let code = diagnostic.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first
        guard code == "credit_balance_exhausted" else { return nil }
        title = "Нет кредитов API"
        message = "Закончились кредиты OpenAI API. Проверь баланс или выбери другой подключённый движок."
    }

    /// Raw provider diagnostics remain in the flow/session, not in user copy.
    static func userMessage(_ diagnostic: String) -> String {
        if let known = Self(diagnostic) { return known.message }
        let code = diagnostic.split(separator: ":", maxSplits: 1).first.map(String.init) ?? diagnostic
        switch code {
        case "invalid_api_key", "authentication_error": return "Модель не приняла ключ. Обнови подключение или выбери другую модель."
        case "insufficient_quota", "rate_limit_exceeded": return "Лимит модели исчерпан. Повтори позже или выбери другую подключённую модель."
        default: return "Не удалось выполнить перевод. Повтори подключение. Если ошибка повторяется, выбери другую модель."
        }
    }
}

/// UI-independent snapshot of the live session. Features remain independent of
/// attention: rendering chooses `priority`, without losing the enabled features.
struct ActivityState: Equatable {
    enum Target: String, Equatable {
        case callMicrophone, ownMonitorOutput, incomingSource
        case incomingTranslation, ownTranslation
    }

    enum Reason: String, CaseIterable, Equatable {
        case incomingFailed, outgoingFailed, sharedLoopbackBlocked
        case callInputUnknown, callInputOther, callInputMixed
        case monitorUnavailable, silentIncoming

        var target: Target {
            switch self {
            case .incomingFailed: return .incomingTranslation
            case .outgoingFailed: return .ownTranslation
            case .sharedLoopbackBlocked, .callInputUnknown, .callInputOther, .callInputMixed: return .callMicrophone
            case .monitorUnavailable: return .ownMonitorOutput
            case .silentIncoming: return .incomingSource
            }
        }

        var message: String {
            switch self {
            case .incomingFailed: return "Перевод собеседника не работает. Проверь подключение."
            case .outgoingFailed: return "Перевод своего голоса не работает. Проверь подключение."
            case .sharedLoopbackBlocked: return "Голос остановлен: безопасный вход звонка не подтверждён. Проверь виртуальный микрофон."
            case .callInputUnknown: return "Вход звонка не подтверждён. Проверь микрофон в звонке."
            case .callInputOther: return "В звонке выбран другой микрофон. Выбери виртуальный вход."
            case .callInputMixed: return "У звонка несколько входов. Проверь виртуальный микрофон."
            case .monitorUnavailable: return "Свой перевод не слышно: устройство вывода недоступно."
            case .silentIncoming: return "Нет звука собеседника. Проверь источник звонка."
            }
        }
    }

    enum Attention: Equatable {
        case none
        case needsAction(reason: Reason, target: Target)
        case error(reason: Reason, message: String)

        var target: Target? {
            switch self {
            case .none: return nil
            case .needsAction(_, let target): return target
            case .error(let reason, _): return reason.target
            }
        }
        var message: String? {
            switch self {
            case .none: return nil
            case .needsAction(let reason, _): return reason.message
            case .error(let reason, let message):
                if reason == .incomingFailed || reason == .outgoingFailed {
                    if message == reason.message { return reason.message }
                    return CallFailurePresentation.userMessage(message)
                }
                return message
            }
        }
    }

    enum Priority: Int, Comparable {
        case idle, features, needsAction, error
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Input {
        var active = false
        var paused = false
        var speaking = false
        var interrupting = false
        var captionsOn = false
        var peerVoiceOn = false
        var ownVoiceOn = false
        var recording = false
        var incomingFailure: String?
        var outgoingFailure: String?
        var outboundHandoffBlocked = false
        var outboundHandoffMessage: String?
        var callMicrophoneRequired = false
        var callInputRoute: CallInputRoute = .unknown
        var monitorUnavailable = false
        var silentIncomingHint: String?
    }

    let active: Bool
    let paused: Bool
    let speaking: Bool
    let interrupting: Bool
    let captionsOn: Bool
    let peerVoiceOn: Bool
    let ownVoiceOn: Bool
    let recording: Bool
    let attention: Attention

    init(_ input: Input = Input()) {
        active = input.active
        paused = input.active && input.paused
        interrupting = input.active && !input.paused && input.interrupting
        speaking = input.active && !input.paused && !input.interrupting && input.speaking
        captionsOn = input.active && input.captionsOn
        peerVoiceOn = input.active && input.peerVoiceOn
        ownVoiceOn = input.active && input.ownVoiceOn
        recording = input.active && input.recording
        attention = Self.attention(for: input)
    }

    var priority: Priority {
        switch attention {
        case .error: return .error
        case .needsAction: return .needsAction
        case .none:
            return speaking || interrupting || captionsOn || peerVoiceOn || ownVoiceOn || recording ? .features : .idle
        }
    }

    private static func attention(for input: Input) -> Attention {
        guard input.active else { return .none }
        // A known safety block must not be hidden behind an incidental flow error.
        if input.outboundHandoffBlocked {
            return .error(reason: .sharedLoopbackBlocked,
                          message: shortMessage(input.outboundHandoffMessage ?? "", reason: .sharedLoopbackBlocked))
        }
        if let failure = input.outgoingFailure {
            return .error(reason: .outgoingFailed, message: shortMessage(failure, reason: .outgoingFailed))
        }
        if let failure = input.incomingFailure {
            return .error(reason: .incomingFailed, message: shortMessage(failure, reason: .incomingFailed))
        }
        if input.callMicrophoneRequired {
            let reason: Reason?
            switch input.callInputRoute {
            case .unknown: reason = .callInputUnknown
            case .otherInput: reason = .callInputOther
            case .mixed: reason = .callInputMixed
            case .virtualOnly: reason = nil
            }
            if let reason { return .needsAction(reason: reason, target: .callMicrophone) }
        }
        if input.monitorUnavailable { return .needsAction(reason: .monitorUnavailable, target: .ownMonitorOutput) }
        if input.silentIncomingHint != nil { return .needsAction(reason: .silentIncoming, target: .incomingSource) }
        return .none
    }

    private static func shortMessage(_ value: String, reason: Reason) -> String {
        let line = value.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).first ?? ""
        return line.isEmpty ? reason.message : String(line.prefix(180))
    }
}

struct ActivityConnection: Equatable {
    let sessionID: UUID
    var sourceIdentity = ""
    var sourceName: String
    var myLanguage: String
    var peerLanguage: String
    var outputDevice: String
}

/// Supplied by the processing owner; this model neither starts nor owns a job.
struct ActivityProcessingProgress: Equatable {
    let sessionID: UUID
    let fraction: Double?
    let message: String

    init(sessionID: UUID, fraction: Double?, message: String = "") {
        self.sessionID = sessionID
        self.fraction = fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        self.message = message
    }
}

struct ActivitySnapshot: Equatable {
    var state = ActivityState()
    var connection: ActivityConnection?
    // Keep preferences outside connection too: the wheel can change language
    // while idle, and that still deserves a HUD confirmation.
    var myLanguage = "ru"
    var peerLanguage = "en"
    var ownVolume = 0.0
    var outputDevice = ""
    var processing: ActivityProcessingProgress?
}

enum ActivityEvent: Equatable {
    enum Voice: String { case own, peer }
    enum Kind: Hashable {
        case connected, recording, translationOwn, translationPeer, language, volume, callEnded, processing, attention
    }
    case connected(ActivityConnection)
    case recordingStarted(sessionID: UUID)
    case translationChanged(voice: Voice, enabled: Bool)
    case languageChanged(myLanguage: String, peerLanguage: String)
    case volumeChanged(value: Double, device: String)
    case callEnded(sessionID: UUID)
    case processingProgress(ActivityProcessingProgress)
    case attentionChanged(ActivityState.Attention)

    var kind: Kind {
        switch self {
        case .connected: return .connected
        case .recordingStarted: return .recording
        case .translationChanged(let voice, _): return voice == .own ? .translationOwn : .translationPeer
        case .languageChanged: return .language
        case .volumeChanged: return .volume
        case .callEnded: return .callEnded
        case .processingProgress: return .processing
        case .attentionChanged: return .attention
        }
    }
}

/// First update is a silent baseline, even when subscribing during a call.
/// A consumer created before a call can pass `initial: interpreter.activitySnapshot`.
/// Subsequent identical snapshots produce no events. Session replacement emits
/// ended(old), connected(new), then new recording/translation/attention changes.
struct ActivityEventTracker {
    private var previous: ActivitySnapshot?

    init(initial: ActivitySnapshot? = nil) { previous = initial }

    mutating func update(_ snapshot: ActivitySnapshot) -> [ActivityEvent] {
        defer { previous = snapshot }
        guard let old = previous else { return [] }
        let oldConnection = old.state.active ? old.connection : nil
        let connection = snapshot.state.active ? snapshot.connection : nil
        let sessionChanged = oldConnection?.sessionID != connection?.sessionID
        var events: [ActivityEvent] = []
        if sessionChanged, let oldConnection { events.append(.callEnded(sessionID: oldConnection.sessionID)) }
        let sourceChanged = oldConnection?.sourceIdentity != connection?.sourceIdentity || oldConnection?.sourceName != connection?.sourceName
        if sessionChanged || sourceChanged, let connection { events.append(.connected(connection)) }
        if let connection, snapshot.state.recording && (sessionChanged || !old.state.recording) {
            events.append(.recordingStarted(sessionID: connection.sessionID))
        }
        // A call end is one event, not two extra translation-off chimes. An
        // interruption keeps ownVoiceOn enabled and never toggles its chime.
        if connection != nil {
            let oldOwn = sessionChanged ? false : old.state.ownVoiceOn
            let oldPeer = sessionChanged ? false : old.state.peerVoiceOn
            if oldOwn != snapshot.state.ownVoiceOn { events.append(.translationChanged(voice: .own, enabled: snapshot.state.ownVoiceOn)) }
            if oldPeer != snapshot.state.peerVoiceOn { events.append(.translationChanged(voice: .peer, enabled: snapshot.state.peerVoiceOn)) }
        }
        if !sessionChanged, old.myLanguage != snapshot.myLanguage || old.peerLanguage != snapshot.peerLanguage {
            events.append(.languageChanged(myLanguage: snapshot.myLanguage, peerLanguage: snapshot.peerLanguage))
        }
        if old.ownVolume != snapshot.ownVolume {
            let value = snapshot.ownVolume.isFinite ? min(1, max(0, snapshot.ownVolume)) : 0
            events.append(.volumeChanged(value: value, device: snapshot.outputDevice))
        }
        // Ending the old session clears its HUD. A replacement must reassert
        // its own nonempty attention even when the reason is unchanged.
        let newSessionAttention = sessionChanged && connection != nil && snapshot.state.attention != .none
        if newSessionAttention || old.state.attention != snapshot.state.attention {
            events.append(.attentionChanged(snapshot.state.attention))
        }
        if old.processing != snapshot.processing, let progress = snapshot.processing { events.append(.processingProgress(progress)) }
        return events
    }
}

@MainActor extension Interpreter {
    var activityState: ActivityState {
        let ownTranslation = duplex && (outgoingMode == .translation || callTranslationHeld || finishingTranslatedTurn || notebookInterrupting)
        return ActivityState(.init(
            active: active, paused: translationPaused,
            speaking: notebookSpeaking || (outgoingMode.needsMicrophone && outStats.inputLevel > 0.02),
            interrupting: notebookInterrupting, captionsOn: subtitlesEnabled,
            peerVoiceOn: listeningMode.playsAudio, ownVoiceOn: ownTranslation, recording: isRecording,
            incomingFailure: inPhase == .failed ? inStatus : nil,
            outgoingFailure: duplex && outPhase == .failed ? outStatus : nil,
            outboundHandoffBlocked: duplex && outboundHandoffBlocked,
            outboundHandoffMessage: outboundHandoffBlockMessage,
            callMicrophoneRequired: duplex && outgoingMode.needsMicrophone,
            callInputRoute: callInputRoute, monitorUnavailable: monitorUnavailable,
            silentIncomingHint: silentIncomingHint))
    }

    var activitySnapshot: ActivitySnapshot {
        let device = monitorDevice?.name ?? "Выход не выбран"
        let connection = active ? activitySessionID.map {
            ActivityConnection(sessionID: $0, sourceIdentity: source.map { "\($0.bundle):\($0.id)" } ?? "",
                               sourceName: source?.name ?? "Звонок",
                               myLanguage: target, peerLanguage: outTarget, outputDevice: device)
        } : nil
        return ActivitySnapshot(state: activityState, connection: connection,
                                myLanguage: target, peerLanguage: outTarget,
                                ownVolume: ownTranslationVolume, outputDevice: device)
    }
}
