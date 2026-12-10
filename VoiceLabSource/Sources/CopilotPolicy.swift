import Foundation

/// A cut during translation discards the current turn. A cut during delayed
/// original playback skips already buffered original audio. Idle audio needs neither.
enum OutgoingCutAction {
    case interruptTranslation, skipOriginal

    static func available(mode: OutgoingMode, catchingUpOriginal: Bool) -> Self? {
        switch mode {
        case .translation: return .interruptTranslation
        case .original: return catchingUpOriginal ? .skipOriginal : nil
        case .muted: return nil
        }
    }
}

struct OutgoingIncident {
    let reason: String
    let occurredAt: Date
    var acknowledged = false

    var summary: String {
        "Последний сбой выхода (" + occurredAt.formatted(date: .omitted, time: .standard) + "): " + reason
    }
}

/// One independent outgoing toggle used by the hotkey and on-screen button.
/// It never starts a session, resumes a global pause or opens a muted mic.
enum QuickOutgoingPolicy {
    static func expectsOutgoingCloud(mode:OutgoingMode,copilot:Bool,duplex:Bool)->Bool {
        duplex && (mode.needsCloud || copilot)
    }
    static func failOpen(configured:Bool,copilot:Bool)->Bool { configured && !copilot }
    static func finishingTurn(route: FastTalkRoute?, sealed: Bool) -> Bool {
        route == .draining || (route == .pending && sealed)
    }

    static func resumesAfterInterrupt(mode: OutgoingMode, finishing: Bool, manualTurn: Bool) -> Bool {
        mode == .translation && !finishing && !manualTurn
    }

    enum Decision: Equatable {
        case change(OutgoingMode)
        case blocked(String)
    }
    static func decide(active:Bool,duplex:Bool,paused:Bool,switching:Bool,
                       mode:OutgoingMode,hasProviderConsent:Bool,credentialReady:Bool,
                       routesReady:Bool)->Decision {
        guard active else{return .blocked("Сначала начни сеанс Metaxy.")}
        guard duplex else{return .blocked("Для переключения своего голоса включи виртуальный микрофон в настройках до звонка.")}
        guard !paused else{return .blocked("Сначала возобнови сеанс.")}
        guard !switching else{return .blocked("Дождись окончания смены модели.")}
        guard mode != .muted else{return .blocked("Микрофон в тишине. Выбери «Мой голос» вручную.")}
        if mode == .original {
            guard hasProviderConsent else{return .blocked("Исходящий провайдер не согласован. Перезапусти сеанс с языковым помощником.")}
            guard credentialReady else{return .blocked("Подключи исходящую модель до звонка.")}
            guard routesReady else{return .blocked("Проверь физический и виртуальный микрофоны.")}
            return .change(.translation)
        }
        guard routesReady else{return .blocked("Проверь физический и виртуальный микрофоны.")}
        return .change(.original)
    }
}

/// Carbon sends repeated press events while a key stays down. Keep independent
/// edge state per shortcut, so releasing one key never resets another key.
struct ShortcutEdges {
    private var down=Set<UInt32>()
    mutating func triggered(id:UInt32,pressed:Bool)->Bool {
        if pressed{return down.insert(id).inserted}
        down.remove(id);return false
    }
}

/// Starting incoming voice also opens captions; the caption switch remains independent.
enum QuickIncomingMode {
    case captions, voice

    func isSelected(mode: ListeningMode, subtitles: Bool) -> Bool {
        switch self {
        case .captions: return subtitles
        case .voice: return mode.playsAudio
        }
    }

    func destination(mode: ListeningMode, subtitles: Bool) -> (ListeningMode, Bool) {
        switch self {
        case .captions: return (mode, !subtitles)
        case .voice: return mode.playsAudio ? (.originalAndSubtitles, subtitles) : (.translationOnly, true)
        }
    }
}

/// One physical press has one owner and one completion. Cancellation can finish
/// a temporary turn, but can never turn it into continuous translation.
enum CallTranslationPressPolicy {
    static let tapLimit: TimeInterval = 0.25
    enum Intent: Equatable { case start, stop, retry }
    enum Release: Equatable { case latch, finish, toggle, none }
    static func release(_ intent: Intent, duration: TimeInterval, completed: Bool) -> Release {
        let tap = completed && duration >= 0 && duration < tapLimit
        switch intent {
        case .start: return tap ? .latch : .finish
        case .stop: return completed ? .toggle : .none
        case .retry: return tap ? .toggle : .none
        }
    }
}
