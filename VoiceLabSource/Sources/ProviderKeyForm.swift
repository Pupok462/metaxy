import SwiftUI

enum StudioCredential: String, CaseIterable, Hashable {
    case openAI, responses, eleven, pinch, qwen, soniox, deepl, byteplus

    var service: String? { self == .openAI ? nil : rawValue }
    var title: String {
        switch self {
        case .openAI: return "Голос и субтитры OpenAI"
        case .responses: return "Responses для ElevenLabs"
        default: return "Ключ API"
        }
    }
    @MainActor var field: ReferenceWritableKeyPath<Interpreter, String> {
        switch self {
        case .openAI: return \.key
        case .responses: return \.textKey
        case .eleven: return \.elevenKey
        case .pinch: return \.pinchKey
        case .qwen: return \.qwenKey
        case .soniox: return \.sonioxKey
        case .deepl: return \.deeplKey
        case .byteplus: return \.byteplusKey
        }
    }
    var validatedEngine: VoiceEngine? {
        switch self {
        case .openAI, .responses: return nil
        case .eleven: return .elevenNative
        default: return VoiceEngine(rawValue: rawValue)
        }
    }

    var capabilities: [CredentialCapability] {
        switch self {
        case .openAI: return [.live, .realtimeTranslate, .captionASR, .responses]
        case .responses: return [.responses]
        case .eleven: return [.elevenScribe, .elevenTTS, .elevenDialogue, .nativeDuplex]
        default: return [.nativeDuplex]
        }
    }

    // A model-specific replacement must still serve the selected model.
    func requiredCapabilities(for engine: VoiceEngine?) -> Set<CredentialCapability> {
        guard let engine else { return [] }
        switch self {
        case .openAI:
            if engine == .translate { return [.realtimeTranslate] }
            if engine == .openAICaptions { return [.captionASR] }
            return engine.isLive ? [.live] : []
        case .responses: return [.responses]
        case .eleven: return engine.isCascade ? [.elevenScribe, engine == .cascade ? .elevenTTS : .elevenDialogue] : [.nativeDuplex]
        default: return [.nativeDuplex]
        }
    }
}

enum CredentialProbeResult: Equatable, Sendable {
    case passed
    case issue(CredentialProbeFailure)
}

struct CredentialProbeReport {
    var results: [CredentialCapability: CredentialProbeResult] = [:]
    var proof: ProviderValidation.Proof?

    var passed: Set<CredentialCapability> { Set(results.filter { $0.value == .passed }.keys) }
    var failed: Set<CredentialCapability> { issues(denied: true) }
    var inconclusive: Set<CredentialCapability> { issues(denied: false) }

    private func issues(denied: Bool) -> Set<CredentialCapability> {
        Set(results.compactMap { capability, result in
            guard case .issue(let failure) = result, failure.isDefinitiveDenial == denied else { return nil }
            return capability
        })
    }
}

// Only these closures perform durable mutations. Tests inject memory-only
// fixtures; a failed storage operation never changes model availability.
struct CredentialMutationStorage {
    let write: (StudioCredential, String?) throws -> Void
    let clearEvidence: (StudioCredential) -> Void
    let saveWorkspace: (String) -> Void
    var lifecycleDefaults: UserDefaults? = nil

    static let system = Self(write: { slot, value in
        if let value {
            if let service = slot.service { try KeyStore.saveProvider(value, name: service) }
            else { try KeyStore.save(value) }
        } else { try KeyStore.removeCredential(provider: slot.service) }
    }, clearEvidence: { slot in
        if let engine = slot.validatedEngine { ProviderValidation.clear(engine: engine) }
        ProviderValidation.clearCapabilities(slot)
    }, saveWorkspace: { UserDefaults.standard.set($0, forKey: "qwenWorkspace") }, lifecycleDefaults: .standard)
}

@MainActor extension Interpreter {
    var diagnosticActivityInProgress: Bool {
        keysLoading || checking || validatingModelCredential || testingModels || testingOutput || testingMic
    }

    var canManageCredentials: Bool { !active && !diagnosticActivityInProgress && openingSource == nil }

    func capabilityState(_ slot: StudioCredential) -> CredentialCapabilityState? {
        guard let value = credentialCapabilities[slot],
              value.matches(slot: slot, key: self[keyPath: slot.field], workspace: qwenWorkspace) else { return nil }
        return value
    }

    // Keep legacy untested keys selectable until explicit verification. A
    // newly probed key must establish the actual capabilities it advertises;
    // later inconclusive probes do not erase an existing positive result.
    func credentialCapabilitiesPermit(_ engine: VoiceEngine) -> Bool {
        func permits(_ slot: StudioCredential, _ required: Set<CredentialCapability>) -> Bool {
            capabilityState(slot).map { required.isSubset(of: $0.passed) } ?? true
        }
        if engine.isCascade {
            return permits(.eleven, StudioCredential.eleven.requiredCapabilities(for: engine)) && permits(.responses, [.responses])
        }
        if engine == .openAICaptions {
            return permits(.openAI, [.captionASR]) && permits(textKey.isEmpty ? .openAI : .responses, [.responses])
        }
        if engine.isLive { return permits(.openAI, [.live]) }
        if engine == .translate { return permits(.openAI, [.realtimeTranslate]) }
        // Native/expansion availability comes from the existing duplex proof,
        // including validation recorded by the separate provider setup tool.
        return true
    }

    func capabilityStatus(_ slot: StudioCredential) -> String {
        if lockedCredentials.contains(slot) { return "Доступ не подтверждён" }
        guard !self[keyPath: slot.field].isEmpty else { return "Не подключён" }
        if let state = capabilityState(slot) {
            if state.passed.isEmpty { return state.failed.isEmpty ? "Доступ не подтверждён" : "Проверка не пройдена" }
            if state.failed.isEmpty && state.passed.isSuperset(of: slot.capabilities) { return "Проверено" }
            return "Частичный доступ"
        }
        if slot.capabilities == [.nativeDuplex], let engine = slot.validatedEngine, credentialReady(engine) {
            return "Проверено RU ↔ EN"
        }
        return "Ключ сохранён · не проверен"
    }

    var credentialReadinessSummary: String {
        if keysLoading { return "Загрузка…" }
        if selectedEngines.isEmpty { return "Не требуется" }
        if selectedEngines.contains(where: { !hasCredential($0) }) { return "Нужны данные" }
        if !credentialsReady { return "Проверить доступ" }
        return "Ключи указаны"
    }

    var credentialReadinessDetail: String {
        if keysLoading { return "Загружаем подключения…" }
        let unavailable = selectedEngines.filter { !credentialReady($0) }
        guard !unavailable.isEmpty else { return credentialReadinessSummary }
        let missing = unavailable.filter { !hasCredential($0) }
        if !missing.isEmpty {
            return "Добавь данные: " + missing.map(\.chooserName).sorted().joined(separator: ", ")
        }
        return "Проверь доступ или выбери другую модель: " + unavailable.map(\.chooserName).sorted().joined(separator: ", ")
    }

    func modelCredentialStatus(_ engine: VoiceEngine) -> String {
        guard credentialReady(engine) else { return "Доступ к модели не подтверждён" }
        if engine.requiresDuplexValidation { return "Проверено RU ↔ EN" }
        func verified(_ slot: StudioCredential, _ requirements: Set<CredentialCapability>) -> Bool {
            capabilityState(slot).map { requirements.isSubset(of: $0.passed) } ?? false
        }
        if engine.isCascade {
            return verified(.eleven, StudioCredential.eleven.requiredCapabilities(for: engine)) && verified(.responses, [.responses])
                ? "Компоненты проверены · полный перевод не тестировался" : "Ключи сохранены · не все этапы проверены"
        }
        if engine == .openAICaptions {
            return verified(.openAI, [.captionASR]) && verified(textKey.isEmpty ? .openAI : .responses, [.responses])
                ? "Подключение ASR и текст проверены · речь не тестировалась" : "Ключ указан · распознавание и перевод не проверены полностью"
        }
        return verified(.openAI, engine == .translate ? [.realtimeTranslate] : [.live])
            ? "Подключение проверено · речь не тестировалась" : "Ключ сохранён · модель не проверялась"
    }

    func updateCredential(_ slot: StudioCredential, value: String?, workspace: String,
                          storage: CredentialMutationStorage = .system) throws {
        guard canManageCredentials else { throw CallError("Дождись окончания сеанса или проверки.") }
        try commitCredential(slot, value: value, workspace: workspace, storage: storage)
    }

    private func commitCredential(_ slot: StudioCredential, value: String?, workspace: String,
                                  storage: CredentialMutationStorage = .system) throws {
        let old = self[keyPath: slot.field]
        let new = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let scope = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeChanged = slot == .qwen && scope != qwenWorkspace
        if value != nil {
            guard !new.isEmpty else { throw CallError("Введи ключ API.") }
            if slot == .qwen && !ExternalTranslation.validWorkspace(scope) { throw CallError("Укажи корректный Workspace ID для Singapore.") }
        }
        try storage.write(slot, value == nil ? nil : new)
        if old != new || scopeChanged || value == nil {
            storage.lifecycleDefaults?.removeObject(forKey: "credentialLifecycle." + slot.rawValue)
            storage.clearEvidence(slot)
            credentialCapabilities.removeValue(forKey: slot)
        }
        lockedCredentials.remove(slot)
        self[keyPath: slot.field] = new
        if slot == .qwen {
            qwenWorkspace = value == nil ? "" : scope
            storage.saveWorkspace(qwenWorkspace)
        }
        consent = false
        notice = value == nil ? "Ключ отключён." : "Ключ сохранён в Связке ключей."
    }

    private func applyCredentialReport(_ report: CredentialProbeReport, slot: StudioCredential, key: String, workspace: String,
                                       saveState: ((CredentialCapabilityState, StudioCredential) -> Void)? = nil,
                                       lifecycleDefaults: UserDefaults? = nil) {
        let lifecycleScope = slot.rawValue + "/" + (slot == .qwen ? workspace : "")
        let lifecycleStore = lifecycleDefaults ?? (saveState == nil ? UserDefaults.standard : nil)
        var lifecycle = lifecycleStore.flatMap { CredentialLifecycleMetadata.load(slot: slot.rawValue, key: key, scope: lifecycleScope, defaults: $0) }
            ?? CredentialLifecycleMetadata(fingerprint: CredentialLifecycleMetadata.fingerprint(key: key, scope: lifecycleScope))
        lifecycle.checkedAt = Date()
        if let lifecycleStore { lifecycle.save(slot: slot.rawValue, defaults: lifecycleStore) }
        let previous = capabilityState(slot)
        var passed = (previous?.passed ?? []).subtracting(report.failed).union(report.passed)
        let failed = (previous?.failed ?? []).subtracting(report.passed).union(report.failed)
        // Inconclusive network/transport/quota failures never invalidate a
        // valid earlier proof. Preserve a legacy duplex proof too.
        if report.inconclusive.contains(.nativeDuplex), let engine = slot.validatedEngine,
           credentialReady(engine) { passed.insert(.nativeDuplex) }
        if !passed.isEmpty || !failed.isEmpty {
            let state = CredentialCapabilityState(slot: slot, key: key, workspace: workspace, passed: passed, failed: failed)
            if state != previous {
                credentialCapabilities[slot] = state
                if let saveState { saveState(state, slot) }
                else { ProviderValidation.saveCapabilities(state, slot: slot) }
                consent = false
            }
        }
        if let proof = report.proof { acceptCredentialProof(proof) }
        else if report.failed.contains(.nativeDuplex), let engine = slot.validatedEngine {
            revokeCredentialProof(engine)
        }
        notice = slot.displayName + ": " + capabilityStatus(slot)
        if !report.inconclusive.isEmpty { notice += ". Не все проверки завершились; прежние результаты сохранены." }
    }

    func connectModelCredential(_ slot: StudioCredential, candidate: String, workspace: String, target: VoiceEngine?,
                                probe: ((String, String) async throws -> CredentialProbeReport)? = nil) async throws {
        guard canManageCredentials else { throw CallError("Дождись окончания сеанса или проверки.") }
        let key = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CallError("Вставь API-ключ.") }
        if slot == .qwen && !ExternalTranslation.validWorkspace(scope) { throw CallError("Проверь Workspace ID.") }
        let original = self[keyPath: slot.field], originalWorkspace = qwenWorkspace
        let before = VoiceEngine.liveChoices.filter(credentialReady)
        validatingModelCredential = true
        defer { validatingModelCredential = false }
        let report: CredentialProbeReport
        do {
            if let probe { report = try await probe(key, scope) }
            else { report = try await slot.probe(candidate: key, workspace: scope) }
        } catch {
            try Task.checkCancellation()
            throw CallError("Проверка не пройдена. Проверь ключ, сеть и доступ к модели.")
        }
        try Task.checkCancellation()
        guard !active, !keysLoading, !checking, !testingModels, !testingMic, !testingOutput,
              original == self[keyPath: slot.field], slot != .qwen || originalWorkspace == qwenWorkspace else {
            throw CallError("Параметры или сеанс изменились. Открой форму заново.")
        }
        var required = slot.requiredCapabilities(for: target)
        if slot == .openAI, target == .openAICaptions, textKey.isEmpty { required.insert(.responses) }
        guard !report.passed.isEmpty, report.passed.isSuperset(of: required) else {
            throw CallError("Ключ не прошёл проверку нужных возможностей. Старый ключ сохранён.")
        }
        try commitCredential(slot, value: key, workspace: scope)
        applyCredentialReport(report, slot: slot, key: key, workspace: scope)
        if let added = VoiceEngine.liveChoices.first(where: { !before.contains($0) && credentialReady($0) }) {
            announceConnectedModel(added)
        }
    }

    @discardableResult func revalidateModelCredential(_ slot: StudioCredential,
                                   onResult: ((CredentialCapability, CredentialProbeResult) -> Void)? = nil,
                                   saveState: ((CredentialCapabilityState, StudioCredential) -> Void)? = nil,
                                   lifecycleDefaults: UserDefaults? = nil,
                                   probe: ((String, String) async throws -> CredentialProbeReport)? = nil) async throws -> CredentialProbeReport {
        guard canManageCredentials else { throw CallError("Дождись окончания сеанса или проверки.") }
        let key = self[keyPath: slot.field], workspace = qwenWorkspace
        guard !key.isEmpty else { throw CallError("Сначала добавь ключ.") }
        if slot == .qwen && !ExternalTranslation.validWorkspace(workspace) { throw CallError("Проверь Workspace ID.") }
        validatingModelCredential = true
        defer { validatingModelCredential = false }
        let report: CredentialProbeReport
        if let probe { report = try await probe(key, workspace) }
        else { report = try await slot.probe(candidate: key, workspace: workspace, onResult: onResult) }
        try Task.checkCancellation()
        guard !active, !keysLoading, !checking, !testingModels, !testingMic, !testingOutput,
              self[keyPath: slot.field] == key, slot != .qwen || qwenWorkspace == workspace else {
            throw CallError("Ключ или сеанс изменился. Повтори проверку.")
        }
        // No write to Keychain. Retain original key even after failure; a new
        // validation can restore the capability without asking for it again.
        applyCredentialReport(report, slot: slot, key: key, workspace: workspace, saveState: saveState, lifecycleDefaults: lifecycleDefaults)
        return report
    }
}

private func credentialProbeSession(resourceTimeout: TimeInterval = 35) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = resourceTimeout
    config.urlCache = nil
    config.httpShouldSetCookies = false
    return URLSession(configuration: config)
}

extension StudioCredential {
    @MainActor func probe(candidate: String, workspace: String,
                          onResult: ((CredentialCapability, CredentialProbeResult) -> Void)? = nil,
                          check: (@MainActor (CredentialCapability) async throws -> Void)? = nil) async throws -> CredentialProbeReport {
        var report = CredentialProbeReport()

        @MainActor func run(_ capability: CredentialCapability) async throws -> CredentialProbeResult {
            try Task.checkCancellation()
            do {
                if let check { try await check(capability) }
                else { try await checkCapability(capability, key: candidate, workspace: workspace) }
                try Task.checkCancellation()
                return .passed
            } catch {
                try Task.checkCancellation()
                return .issue(CredentialProbeFailure(error))
            }
        }

        func record(_ capability: CredentialCapability, _ result: CredentialProbeResult) throws {
            try Task.checkCancellation()
            report.results[capability] = result
            onResult?(capability, result)
        }

        if self == .openAI {
            // Separate OpenAI endpoints can be verified without waiting for one another.
            try await withThrowingTaskGroup(of: (CredentialCapability, CredentialProbeResult).self) { group in
                for capability in capabilities {
                    group.addTask { try await (capability, run(capability)) }
                }
                for try await (capability, result) in group { try record(capability, result) }
            }
        } else {
            for capability in capabilities { try await record(capability, run(capability)) }
        }
        if report.results[.nativeDuplex] == .passed, let engine = validatedEngine {
            report.proof = ProviderValidation.Proof(engine: engine, key: candidate, workspace: workspace)
        }
        return report
    }

    // Each test exercises the same endpoint and configuration as a call.
    @MainActor private func checkCapability(_ capability: CredentialCapability, key: String, workspace: String) async throws {
        switch capability {
        case .live, .realtimeTranslate, .captionASR:
            let engine: VoiceEngine = capability == .live ? .live : capability == .realtimeTranslate ? .translate : .openAICaptions
            let flow = Flow(rendersAudio: false, engine: engine)
            defer { flow.close() }
            do {
                try await withTaskCancellationHandler {
                    try await flow.connect(key: key, language: "en", source: "ru")
                } onCancel: {
                    Task { @MainActor in flow.close() }
                }
            } catch {
                if flow.handshakeTimedOut { throw URLError(.timedOut) }
                if let status = flow.connectionHTTPStatus, (400...599).contains(status) {
                    throw CredentialProbeFailure.http(status)
                }
                throw error
            }
        case .responses:
            let session = credentialProbeSession(resourceTimeout: 20)
            defer { session.invalidateAndCancel() }
            let text = try await StreamingTextProvider.translate(source: "Привет.", context: [], target: "en", key: key,
                                                                 session: session, maxOutputTokens: 32, diagnostic: true) { _ in }
            guard !text.isEmpty else { throw CredentialProbeFailure.unexpectedResponse }
        case .elevenScribe:
            let session = credentialProbeSession()
            defer { session.invalidateAndCancel() }
            let cascade = StreamingCascade(target: "en", eleven: key, textKey: "", session: session, voiceMode: .dialogueWS)
            let ws = session.webSocketTask(with: cascade.request(source: "ru"))
            ws.resume()
            defer { ws.cancel(with: .goingAway, reason: nil) }
            let timeout = Task { try? await Task.sleep(for: .seconds(20)); if !Task.isCancelled { ws.cancel(with: .goingAway, reason: nil) } }
            defer { timeout.cancel() }
            try await withTaskCancellationHandler {
                while true {
                    try Task.checkCancellation()
                    let event = try Wire.decode(try await ws.receive())
                    _ = try StreamingCascade.segment(event)
                    if event["message_type"] as? String == "session_started" { break }
                }
            } onCancel: { ws.cancel(with: .goingAway, reason: nil) }
        case .elevenTTS:
            let session = credentialProbeSession()
            defer { session.invalidateAndCancel() }
            try await synth("Test.", target: "en", key: key, session: session,
                            voice: ElevenVoiceSettings(defaults: .standard).voice(for: .outgoing)) { _ in }
        case .elevenDialogue:
            let session = credentialProbeSession()
            defer { session.invalidateAndCancel() }
            var bytes = 0
            try await StreamingDialogueVoice.synthesize("Test.", target: "en", key: key, session: session) { bytes += $0.count }
            guard bytes > 0 else { throw CredentialProbeFailure.unexpectedResponse }
        case .nativeDuplex:
            guard let engine = validatedEngine else { throw CallError("Неизвестная модель.") }
            _ = try await ProviderSmoke.duplex(engine: engine, key: key, eleven: self == .eleven ? key : "",
                                               textKey: "", workspace: workspace)
        }
    }
}
