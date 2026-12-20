import Foundation
import CryptoKit

// Proof is scoped to this adapter revision and exact credential; only a
// SHA256 fingerprint is stored, never the credential or spoken content.
enum ProviderValidation {
    struct Proof {
        let engine: VoiceEngine
        let fingerprint: String
        init(engine: VoiceEngine, key: String, workspace: String = "") {
            self.engine = engine
            self.fingerprint = ProviderValidation.fingerprint(engine: engine, key: key, workspace: workspace)
        }
        func matches(key: String, workspace: String = "") -> Bool {
            !key.isEmpty && (engine != .qwen || ExternalTranslation.validWorkspace(workspace)) && fingerprint == ProviderValidation.fingerprint(engine: engine, key: key, workspace: workspace)
        }
    }
    static let revision="2"
    private static let defaults=UserDefaults(suiteName:"local.vladimir.voicelab.provider-validation") ?? .standard
    static func fingerprint(engine: VoiceEngine, key: String, workspace: String = "") -> String {
        // Keep the existing byte sequence for every previously validated provider.
        let scope = "VoiceLab/expansion/" + revision + "/" + engine.rawValue + "/"
        let material = engine == .qwen ? scope + engine.model + "/" + workspace + "/" + key : scope + key
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func stored(engine: VoiceEngine, key: String, workspace: String = "") -> Bool {
        guard !key.isEmpty, engine != .qwen || ExternalTranslation.validWorkspace(workspace) else { return false }
        return defaults.string(forKey: "providerValidated." + engine.rawValue) ==
            fingerprint(engine: engine, key: key, workspace: workspace)
    }
    static func smokeError(engine: VoiceEngine, error: Error) -> String {
        if let provider = engine.expansion {
            return ExpansionSafety.localized(provider, error: error).localizedDescription
        }
        if let error = error as? CallError { return error.localizedDescription }
        return "Qwen: проверьте сеть, ключ, workspace и доступ к модели (код \((error as NSError).code))."
    }
    static func save(engine:VoiceEngine,key:String){
        save(Proof(engine: engine, key: key))
    }
    static func save(_ proof: Proof) {
        defaults.set(proof.fingerprint, forKey: "providerValidated." + proof.engine.rawValue)
    }
    static func clear(engine:VoiceEngine){defaults.removeObject(forKey:"providerValidated."+engine.rawValue)}
}

// Capability results describe exactly the endpoint or pipeline stage probed.
// A legacy stored key without this record is usable but not labelled verified.
// Records are bound to the key and scope, so results cannot follow replacements.
enum CredentialCapability: String, CaseIterable, Codable, Hashable, Sendable {
    case live, realtimeTranslate, captionASR, responses, elevenScribe, elevenTTS, elevenDialogue, nativeDuplex

    var title: String {
        switch self {
        case .live: return "GPT-Live"
        case .realtimeTranslate: return "Realtime Translate"
        case .captionASR: return "Потоковые субтитры (ASR)"
        case .responses: return "Текстовый перевод (Responses)"
        case .elevenScribe: return "ElevenLabs Scribe WS"
        case .elevenTTS: return "ElevenLabs TTS HTTP"
        case .elevenDialogue: return "ElevenLabs Dialogue WS"
        case .nativeDuplex: return "Голос RU ↔ EN"
        }
    }
}

struct CredentialCapabilityState: Codable, Equatable {
    let fingerprint: String
    let passed: Set<CredentialCapability>
    let failed: Set<CredentialCapability>

    init(slot: StudioCredential, key: String, workspace: String, passed: Set<CredentialCapability>, failed: Set<CredentialCapability>) {
        fingerprint = Self.fingerprint(slot: slot, key: key, workspace: workspace)
        self.passed = passed
        self.failed = failed.subtracting(passed)
    }

    private static func fingerprint(slot: StudioCredential, key: String, workspace: String) -> String {
        // Length-delimited scope and key; no plaintext credential is persisted.
        let scope = slot == .qwen ? workspace : ""
        let material = "VoiceLab/capabilities/1/" + slot.rawValue + "/" + String(scope.utf8.count) + "/" + scope + "/" + key
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func matches(slot: StudioCredential, key: String, workspace: String) -> Bool {
        !key.isEmpty && fingerprint == Self.fingerprint(slot: slot, key: key, workspace: workspace)
    }
}

extension ProviderValidation {
    static func loadCapabilities(_ slot: StudioCredential, key: String, workspace: String) -> CredentialCapabilityState? {
        guard let data = defaults.data(forKey: "credentialCapabilities." + slot.rawValue),
              let state = try? JSONDecoder().decode(CredentialCapabilityState.self, from: data),
              state.matches(slot: slot, key: key, workspace: workspace) else { return nil }
        return state
    }

    static func saveCapabilities(_ state: CredentialCapabilityState, slot: StudioCredential) {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: "credentialCapabilities." + slot.rawValue)
        }
    }

    static func clearCapabilities(_ slot: StudioCredential) {
        defaults.removeObject(forKey: "credentialCapabilities." + slot.rawValue)
    }
}


// Only explicit authentication/permission failures are evidence of denied
// capability. Timeouts, overload, quota, model output quality, malformed
// responses and opaque WebSocket failures are inconclusive.
enum CredentialProbeFailure: Error, Equatable, Sendable {
    case invalidKey, accessDenied, modelUnavailable
    case creditsExhausted, usageLimitExceeded
    case http(Int)
    case transport(URLError.Code)
    case socket(Int)
    case unexpectedResponse

    static func isDefinitiveDenial(_ error: Error) -> Bool {
        Self(error).isDefinitiveDenial
    }

    var isDefinitiveDenial: Bool {
        switch self {
        case .invalidKey, .accessDenied, .modelUnavailable, .http(401), .http(403): return true
        default: return false
        }
    }

    init(_ error: Error) {
        if let failure = error as? Self { self = failure; return }
        if let session = error as? ProviderSessionFailure, let underlying = session.underlyingError { self.init(underlying); return }
        // Foundation can throw an NSError that does not cast back to URLError.
        let systemError = error as NSError
        if systemError.domain == NSURLErrorDomain {
            self = .transport(URLError.Code(rawValue: systemError.code))
            return
        }
        if systemError.domain == NSPOSIXErrorDomain {
            self = systemError.code == Int(ETIMEDOUT) ? .transport(.timedOut) : .socket(systemError.code)
            return
        }
        guard let call = error as? CallError else { self = .unexpectedResponse; return }
        let message = call.message
        let code = call.providerCode ?? String(message.prefix { $0 != ":" })
        switch code {
        case "invalid_api_key", "authentication_error": self = .invalidKey; return
        case "insufficient_permissions", "permission_denied", "missing_scope": self = .accessDenied; return
        case "model_not_found": self = .modelUnavailable; return
        case "credit_balance_exhausted": self = .creditsExhausted; return
        case "api_key_spend_limit_exceeded", "organization_usage_limit_exceeded", "organization_spend_limit_exceeded", "project_spend_limit_exceeded":
            self = .usageLimitExceeded
            return
        case "rate_limit_exceeded", "insufficient_quota": self = .http(429); return
        default: break
        }
        if message == "Scribe: auth_error" || message == "ElevenLabs Native: API вернул ошибку (auth_error)." {
            self = .invalidKey
            return
        }
        if message.hasPrefix("DeepL Voice недоступен для этого ключа или тарифа.") ||
           (message.hasPrefix("Pinch: API-ключ") && message.hasSuffix("(403).")) {
            self = .accessDenied
            return
        }
        if message.hasPrefix("Pinch: API-ключ") && message.hasSuffix("(401).") {
            self = .invalidKey
            return
        }
        let knownHTTPPrefixes = ["OpenAI streaming translation HTTP ", "Eleven dialogue WS: server error HTTP ",
                                 "DeepL Voice не создал сеанс (HTTP ", "Pinch: не удалось создать сеанс (HTTP "]
        if let prefix = knownHTTPPrefixes.first(where: { message.hasPrefix($0) }),
           let status = Int(message.dropFirst(prefix.count).prefix(while: \.isNumber)),
           (100...599).contains(status) {
            self = .http(status)
        } else {
            self = .unexpectedResponse
        }
    }

    var status: String {
        switch self {
        case .invalidKey: return L10n.text("Ключ отклонён")
        case .accessDenied: return L10n.text("Доступ отклонён")
        case .modelUnavailable: return L10n.text("Модель недоступна")
        case .creditsExhausted: return L10n.text("Закончились кредиты API")
        case .usageLimitExceeded: return L10n.text("Достигнут лимит расходов или использования API")
        case .http(let code):
            let reason: String
            switch code {
            case 401: reason = "Ключ отклонён"
            case 403: reason = "Доступ отклонён"
            case 408: reason = "Истекло время ожидания"
            case 429: reason = "Лимит запросов или квота"
            case 500...599: reason = "Сбой сервиса"
            default: reason = "Сервис отклонил запрос"
            }
            return L10n.text(reason) + " (HTTP \(code))"
        case .transport(let code):
            switch code {
            case .timedOut: return L10n.text("Истекло время ожидания")
            case .cannotFindHost, .dnsLookupFailed: return L10n.text("Не удалось найти сервер (DNS)")
            case .notConnectedToInternet: return L10n.text("Нет подключения к сети")
            case .badServerResponse: return L10n.text("Сервис не подтвердил подключение")
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return L10n.text("Ошибка защищённого соединения (TLS)")
            default: return L10n.text("Ошибка соединения") + " (\(code.rawValue))"
            }
        case .socket(let code): return L10n.text("Ошибка соединения") + " (POSIX \(code))"
        case .unexpectedResponse: return L10n.text("Сервис не вернул ожидаемый результат")
        }
    }
}

// Explicit lifecycle evidence; unknown legacy records have no metadata.
struct CredentialLifecycleMetadata: Codable, Hashable, Sendable {
    enum Source: String, Codable, Sendable { case user, provider }
    enum Status: String, Sendable { case unknown, future, soon, expired }
    var fingerprint: String
    var expiresAt: Date?
    var source: Source?
    var observedAt: Date?
    var checkedAt: Date?

    init(fingerprint: String, expiresAt: Date? = nil, source: Source? = nil, observedAt: Date? = nil, checkedAt: Date? = nil) {
        self.fingerprint = fingerprint; self.expiresAt = expiresAt; self.source = source
        self.observedAt = observedAt; self.checkedAt = checkedAt
    }
    static func fingerprint(key: String, scope: String) -> String {
        let material = "Metaxy/lifecycle/1/" + String(scope.utf8.count) + "/" + scope + "/" + key
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func matches(key: String, scope: String) -> Bool {
        !key.isEmpty && fingerprint == Self.fingerprint(key: key, scope: scope)
    }
    func status(now: Date = Date()) -> Status {
        guard let expiresAt else { return .unknown }
        if expiresAt <= now { return .expired }
        return expiresAt.timeIntervalSince(now) <= 7 * 86400 ? .soon : .future
    }
    static func load(slot: String, key: String, scope: String, defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: "credentialLifecycle." + slot),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.matches(key: key, scope: scope) else { return nil }
        return value
    }
    func save(slot: String, defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: "credentialLifecycle." + slot) }
    }
}
