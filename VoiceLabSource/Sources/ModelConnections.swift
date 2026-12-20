import Foundation
import Combine

enum STTTaskKind: String, Codable, CaseIterable, Sendable {
    case dictation, meetingTranscription
    var title: String { self == .dictation ? "Диктовка" : "Записи встреч" }
}

enum STTAdapterKind: String, Codable, CaseIterable, Sendable {
    case appleSpeech, whisperCLI, openAITranscription, command
}

/// Immutable operation snapshot. Credentials are resolved from Keychain by the runtime.
struct STTConfiguration: Codable, Equatable, Sendable {
    var connectionID: UUID
    var adapter: STTAdapterKind
    var endpoint = ""
    var model = "auto"
    var keychainReference: String?
    var locale = "auto"
    var incomingLocale = "en-US"
    var executable = ""
    var arguments: [String] = []
    var cloudAllowed = false
    var timeoutSeconds: Double = 300
}

struct DiarizationConfiguration: Codable, Equatable, Sendable {
    static let task = "meetingDiarization"
    var adapter = "sherpaONNX"
    var segmentationModel = ""
    var embeddingModel = ""
    var executable = ""
    var arguments: [String] = []
    var model = ""
    var timeoutSeconds: Double = 1800
}

enum ModelConnectionAdapter: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleSpeech, whisperCLI, openAITranscription, sttCommand
    case sherpaONNX, diarizationCommand
    case textAPI, ollama, textCommand, codex, claude
    var id: Self { self }
    var title: String {
        switch self {
        case .appleSpeech: return "Apple · на устройстве"
        case .whisperCLI: return "Whisper · локально"
        case .openAITranscription: return "Распознавание · API"
        case .sttCommand: return "Распознавание · своя команда"
        case .sherpaONNX: return "Разделение голосов · ONNX"
        case .diarizationCommand: return "Разделение голосов · своя команда"
        case .textAPI: return "Текст · совместимый API"
        case .ollama: return "Текст · Ollama"
        case .textCommand: return "Текст · своя команда"
        case .codex: return "Текст · Codex"
        case .claude: return "Текст · Claude Code"
        }
    }
    var stt: STTAdapterKind? {
        switch self {
        case .appleSpeech: return .appleSpeech
        case .whisperCLI: return .whisperCLI
        case .openAITranscription: return .openAITranscription
        case .sttCommand: return .command
        default: return nil
        }
    }
    var isDiarization: Bool { [.sherpaONNX, .diarizationCommand].contains(self) }
    var isCommand: Bool { [.sttCommand, .diarizationCommand, .textCommand, .codex, .claude].contains(self) }
    var isHTTP: Bool { [.openAITranscription, .textAPI, .ollama].contains(self) }
    var route: MeetingProcessingRoute? {
        switch self {
        case .textAPI: return .api
        case .ollama: return .ollama
        case .textCommand: return .command
        case .codex: return .codex
        case .claude: return .claude
        default: return nil
        }
    }
}

struct ModelConnectionRecord: Codable, Hashable, Identifiable, Sendable {
    var lifecycle: CredentialLifecycleMetadata?
    var setupKind: String?
    var service: String?
    var id = UUID()
    var name: String
    var adapter: ModelConnectionAdapter
    var endpoint = ""
    var model = ""
    var keychainReference: String?
    var locale = "auto"
    var incomingLocale = "en-US"
    var executable = ""
    var arguments: [String] = []
    var cloudAllowed = false
    var timeoutSeconds: Double = 300
    var executableTrusted = false
    var fileOutput: Bool?
    var segmentationModel: String?
    var embeddingModel: String?

    init(adapter: ModelConnectionAdapter) {
        self.adapter = adapter; name = adapter.title
        switch adapter {
        case .appleSpeech: model = "auto"
        case .whisperCLI: model = "large-v3"
        case .openAITranscription: endpoint = "https://api.openai.com/v1"
        case .textAPI: endpoint = "https://api.openai.com/v1"
        case .ollama: endpoint = "http://127.0.0.1:11434"
        case .sttCommand: arguments = ["--audio", "{audio_file}", "--language", "{locale}"]
        case .sherpaONNX: model = "pyannote 3.0 + speaker embedding"; timeoutSeconds = 1800
        case .diarizationCommand: arguments = ["--audio", "{audio_file}", "--speakers", "{speakers}"]; timeoutSeconds = 1800
        case .textCommand: arguments = ["--model", "{model}"]
        case .codex, .claude: executable = MeetingProcessingDraft.findExecutable(adapter.rawValue) ?? ""
        }
    }
    /// Built-in defaults follow the interface language; custom names stay opaque.
    /// The stored name is never rewritten when the interface language changes.
    func localizedName(language: AppLanguage = L10n.language) -> String {
        if name == adapter.title { return L10n.text(adapter.title, language: language) }
        if let service {
            let suffix = adapter.stt != nil ? "Распознавание" : "Текст"
            if name == service + " · " + suffix {
                return service + " · " + L10n.text(suffix, language: language)
            }
        }
        return name
    }
    func diarizationConfiguration() throws -> DiarizationConfiguration {
        guard adapter.isDiarization else { throw CallError("Подключение не поддерживает разделение голосов.") }
        return DiarizationConfiguration(adapter: adapter == .sherpaONNX ? "sherpaONNX" : "command",
            segmentationModel: segmentationModel ?? "", embeddingModel: embeddingModel ?? "",
            executable: executable, arguments: arguments, model: model, timeoutSeconds: timeoutSeconds)
    }
    func sttConfiguration() throws -> STTConfiguration {
        guard let kind = adapter.stt else { throw CallError("Подключение не поддерживает распознавание речи.") }
        return STTConfiguration(connectionID: id, adapter: kind, endpoint: endpoint, model: model,
            keychainReference: keychainReference, locale: locale, incomingLocale: incomingLocale,
            executable: executable, arguments: arguments, cloudAllowed: cloudAllowed, timeoutSeconds: timeoutSeconds)
    }
    func textDraft() throws -> MeetingProcessingDraft {
        guard let route = adapter.route else { throw CallError("Подключение не поддерживает обработку текста.") }
        var draft = MeetingProcessingDraft(route: route)
        // Each connection has an independent credential slot, including two accounts of one provider.
        draft.provider = [.codex, .claude].contains(adapter) ? adapter.rawValue : (keychainReference ?? "connection_" + id.uuidString.replacingOccurrences(of: "-", with: "_"))
        draft.endpoint = endpoint; draft.model = model; draft.executable = executable
        draft.fileOutput = fileOutput ?? false
        if adapter == .textCommand {
            draft.commandJSON = String(decoding: try JSONEncoder().encode([executable] + arguments), as: UTF8.self)
        }
        return draft
    }
}

struct ModelConnectionsDocument: Codable, Equatable, Sendable {
    var schemaVersion = 2
    var connections: [ModelConnectionRecord] = []
    var bindings: [String: UUID] = [:]
}

@MainActor final class ModelConnectionsStore: ObservableObject {
    nonisolated static let storageKey = "VOICE_LAB_MODEL_CONNECTIONS_V1"
    @Published private(set) var document: ModelConnectionsDocument
    @Published private(set) var error = ""
    let defaults: UserDefaults
    private let deleteKey: (String) throws -> Void
    private let writeKey: (String, String) throws -> Void

    init(defaults: UserDefaults = .standard,
         writeKey: @escaping (String, String) throws -> Void = { try KeyStore.saveProvider($1, name: $0) },
         deleteKey: @escaping (String) throws -> Void = { try KeyStore.removeCredential(provider: $0) }) {
        self.defaults = defaults; self.writeKey = writeKey; self.deleteKey = deleteKey
        do { document = try Self.read(defaults: defaults) }
        catch { document = ModelConnectionsDocument(); self.error = error.localizedDescription }
    }
    nonisolated static func read(defaults: UserDefaults) throws -> ModelConnectionsDocument {
        guard let stored = defaults.object(forKey: storageKey) else { return initial(defaults: defaults) }
        guard let data = stored as? Data, var result = try? JSONDecoder().decode(ModelConnectionsDocument.self, from: data),
              [1, 2].contains(result.schemaVersion), Set(result.connections.map(\.id)).count == result.connections.count else {
            throw CallError("Настройки подключений повреждены или имеют неизвестную версию. Автоматическая замена отключена.")
        }
        if result.schemaVersion == 1 {
            result.schemaVersion = 2
            addDefaultDiarization(to: &result)
        }
        return result
    }
    nonisolated private static func addDefaultDiarization(to document: inout ModelConnectionsDocument, activate: Bool = true) {
        var record = ModelConnectionRecord(adapter: .sherpaONNX)
        record.id = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
        if !document.connections.contains(where: { $0.id == record.id }) { document.connections.append(record) }
        if activate { document.bindings[DiarizationConfiguration.task] = record.id }
    }
    nonisolated static func diarizationConfiguration(defaults: UserDefaults) throws -> DiarizationConfiguration {
        let document = try read(defaults: defaults)
        guard let id = document.bindings[DiarizationConfiguration.task] else { return DiarizationConfiguration(adapter: "disabled") }
        guard let record = document.connections.first(where: { $0.id == id }) else { throw CallError("Подключение разделения голосов не найдено.") }
        try validate(record)
        return try record.diarizationConfiguration()
    }
    nonisolated static func initial(defaults: UserDefaults) -> ModelConnectionsDocument {
        var apple = ModelConnectionRecord(adapter: .appleSpeech)
        apple.id = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        var whisper = ModelConnectionRecord(adapter: .whisperCLI)
        whisper.id = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
        let legacy = defaults.string(forKey: "VOICE_LAB_ASR_MODEL") ?? ""
        whisper.model = legacy.isEmpty ? "large-v3" : legacy
        whisper.locale = defaults.string(forKey: "VOICE_LAB_ASR_LANGUAGE") ?? "auto"
        var document = ModelConnectionsDocument(connections: [apple, whisper], bindings: [
            STTTaskKind.dictation.rawValue: apple.id,
            STTTaskKind.meetingTranscription.rawValue: legacy.isEmpty ? apple.id : whisper.id])
        // Optional local models are never activated for a fresh profile.
        addDefaultDiarization(to: &document, activate: false)
        // Read existing profiles without rewriting the pipeline or granting new trust.
        // The current processor stays active until the user explicitly applies a connection.
        let url = defaults.string(forKey: "VOICE_LAB_PROCESSOR_CONFIG").map { URL(fileURLWithPath: $0) } ?? MeetingProcessingSettings.configURL
        if let object = try? TranscriptHQDocument.json(url).0, object["schema_version"] as? Int == 1,
           let backends = object["backends"] as? [String: [String: Any]] {
            for backendID in backends.keys.sorted() {
                let backend = backends[backendID]!
                let draft = MeetingProcessingDraft(backend: backend)
                let adapter: ModelConnectionAdapter
                switch draft.route {
                case .api, .localOpenAI: adapter = .textAPI
                case .ollama: adapter = .ollama
                case .codex: adapter = .codex
                case .claude: adapter = .claude
                case .command: adapter = .textCommand
                }
                var record = ModelConnectionRecord(adapter: adapter)
                let digest = TranscriptHQDocument.sha(Data((url.path + ":" + backendID).utf8))
                var offset = digest.startIndex
                let uuid = [8, 4, 4, 4, 12].map { count -> String in
                    let end = digest.index(offset, offsetBy: count)
                    defer { offset = end }; return String(digest[offset..<end])
                }.joined(separator: "-")
                record.id = UUID(uuidString: uuid)!
                record.name = String((draft.route.shortTitle + " · " + backendID).prefix(120))
                record.endpoint = draft.endpoint; record.model = draft.model; record.executable = draft.executable
                record.fileOutput = draft.fileOutput
                if let command = backend["command"] as? [String] { record.arguments = Array(command.dropFirst()) }
                if let provider = backend["provider"] as? String,
                   backend["credential_env"] as? String == "VOICE_LAB_LLM_KEY_" + provider.uppercased() {
                    record.keychainReference = provider
                }
                record.timeoutSeconds = backend["timeout_seconds"] as? Double ?? 300
                document.connections.append(record)
            }
        }
        return document
    }
    nonisolated static func sttConfiguration(for task: STTTaskKind, defaults: UserDefaults = .standard) throws -> STTConfiguration {
        let document = try read(defaults: defaults)
        guard let id = document.bindings[task.rawValue], let record = document.connections.first(where: { $0.id == id }) else {
            throw CallError("Для задачи «\(task.title)» не выбрано подключение.")
        }
        try validate(record)
        let config = try record.sttConfiguration(); try validateSTT(config); return config
    }
    nonisolated static func validateSTT(_ config: STTConfiguration) throws {
        guard config.timeoutSeconds.isFinite, (5...3600).contains(config.timeoutSeconds),
              !config.model.isEmpty, config.model.count <= 1000,
              config.model.rangeOfCharacter(from: .controlCharacters) == nil,
              validLocale(config.locale), validLocale(config.incomingLocale) else {
            throw CallError("Проверь модель, язык и время ожидания (5–3600 секунд).")
        }
        if config.adapter == .openAITranscription { try validateEndpoint(config.endpoint, cloudAllowed: config.cloudAllowed) }
        if config.adapter == .command || (config.adapter == .whisperCLI && !config.executable.isEmpty) {
            try validateCommand(config.executable, config.arguments, audio: true)
        }
    }
    nonisolated private static func validLocale(_ value: String) -> Bool {
        value == "auto" || value.range(of: "^[A-Za-z]{2,3}([-_][A-Za-z0-9]{2,8})*$", options: .regularExpression) != nil
    }
    nonisolated static func validateEndpoint(_ value: String, cloudAllowed: Bool) throws {
        guard let url = URL(string: value), let host = url.host?.lowercased(),
              ["https", "http"].contains(url.scheme ?? ""), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw CallError("Укажи базовый URL без ключа, параметров и пароля.") }
        let loopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard loopback || (url.scheme == "https" && cloudAllowed) else {
            throw CallError("Для внешнего сервера нужны HTTPS и разрешение на передачу данных.")
        }
    }
    nonisolated static func validateCommand(_ executable: String, _ arguments: [String], audio: Bool) throws {
        let shells = ["sh", "bash", "zsh", "fish", "dash", "env", "osascript"]
        guard executable.hasPrefix("/"), !executable.contains("\0"),
              !shells.contains(URL(fileURLWithPath: executable).lastPathComponent),
              arguments.count <= 256, arguments.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 16_384 }),
              !audio || arguments.contains(where: { $0.contains("{audio_file}") }) else {
            throw CallError("Выбери исполняемый файл и аргументы без shell. Для аудио нужен {audio_file}.")
        }
    }
    nonisolated static func validate(_ record: ModelConnectionRecord) throws {
        guard !record.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, record.name.count <= 120,
              record.name.rangeOfCharacter(from: .controlCharacters) == nil else { throw CallError("Укажи название подключения.") }
        guard record.timeoutSeconds.isFinite, (5...3600).contains(record.timeoutSeconds) else { throw CallError("Время ожидания должно быть от 5 до 3600 секунд.") }
        if record.adapter.isCommand || (record.adapter == .whisperCLI && !record.executable.isEmpty) {
            guard record.executableTrusted else { throw CallError("Подтверди доверие выбранной программе перед сохранением.") }
            if [.sttCommand, .diarizationCommand, .textCommand].contains(record.adapter) { try validateCommand(record.executable, record.arguments, audio: record.adapter != .textCommand) }
        }
        if [.codex, .claude].contains(record.adapter), !record.cloudAllowed { throw CallError("Разреши передачу текста выбранному сервису.") }
        if record.adapter == .sherpaONNX {
            for path in [record.segmentationModel ?? "", record.embeddingModel ?? ""] where !path.isEmpty {
                guard path.hasPrefix("/"), URL(fileURLWithPath: path).pathExtension.lowercased() == "onnx",
                      FileManager.default.isReadableFile(atPath: path) else { throw CallError("Выбери читаемый файл совместимой ONNX-модели или оставь поле пустым для встроенной.") }
            }
        } else if record.adapter == .diarizationCommand { _ = try record.diarizationConfiguration() }
        else if record.adapter.stt != nil { try validateSTT(record.sttConfiguration()) }
        else {
            if record.adapter.isHTTP { try validateEndpoint(record.endpoint, cloudAllowed: record.cloudAllowed) }
            _ = try record.textDraft().backend()
        }
    }
    func connection(for task: String) -> ModelConnectionRecord? {
        document.connections.first { $0.id == document.bindings[task] }
    }
    private func persist(_ next: ModelConnectionsDocument) throws {
        // Never replace an unreadable snapshot with an empty UI draft.
        guard error.isEmpty else { throw CallError(error) }
        let data = try JSONEncoder().encode(next)
        defaults.set(data, forKey: Self.storageKey); document = next
    }
    func save(_ record: ModelConnectionRecord, key: String = "", lifecycleOverride: CredentialLifecycleMetadata? = nil, assigningTo task: String? = nil, activateText: ((ModelConnectionRecord) throws -> Void)? = nil) throws {
        guard error.isEmpty else { throw CallError(error) }
        if let task {
            let compatible = task == "meetingProcessing" ? record.adapter.route != nil : task == DiarizationConfiguration.task ? record.adapter.isDiarization : STTTaskKind(rawValue: task) != nil && record.adapter.stt != nil
            guard compatible else { throw CallError("Подключение не поддерживает выбранную задачу.") }
        }
        let activeText = document.bindings["meetingProcessing"] == record.id || task == "meetingProcessing"
        guard !activeText || activateText != nil else { throw CallError("Активное текстовое подключение нужно обновить вместе с обработчиком.") }
        var candidate = record
        try Self.validate(candidate)
        if let previous = document.connections.first(where: { $0.id == candidate.id }),
           previous.endpoint != candidate.endpoint || previous.model != candidate.model || previous.keychainReference != candidate.keychainReference {
            candidate.lifecycle = nil
        }
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        var createdReference: String?
        var committed = false
        defer {
            if !committed, let createdReference { try? deleteKey(createdReference) }
        }
        if !secret.isEmpty {
            guard candidate.adapter.isHTTP else { throw CallError("Этот адаптер не использует API-ключ.") }
            let reference = "connection_" + candidate.id.uuidString.replacingOccurrences(of: "-", with: "_") + "_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
            try writeKey(reference, secret); candidate.lifecycle = nil; createdReference = reference; candidate.keychainReference = reference
        }
        if var explicit = lifecycleOverride, explicit.source == .user || explicit.expiresAt == nil {
            explicit.fingerprint = CredentialLifecycleMetadata.fingerprint(key: candidate.keychainReference ?? "", scope: candidate.endpoint + "/" + candidate.model)
            if candidate.keychainReference != record.keychainReference || !secret.isEmpty { explicit.checkedAt = nil }
            candidate.lifecycle = explicit
        }
        var next = document
        if let index = next.connections.firstIndex(where: { $0.id == candidate.id }) { next.connections[index] = candidate }
        else { next.connections.append(candidate) }
        if let task { next.bindings[task] = candidate.id }
        let data = try JSONEncoder().encode(next)
        if activeText { try activateText?(candidate) }
        defaults.set(data, forKey: Self.storageKey); document = next
        committed = true
    }
    func assign(_ id: UUID?, to task: String) throws {
        guard STTTaskKind(rawValue: task) != nil || task == DiarizationConfiguration.task else { throw CallError("Для текстовой задачи требуется сохранить настройки обработчика вместе с назначением.") }
        var next = document
        if let id {
            guard let record = next.connections.first(where: { $0.id == id }),
                  (task == DiarizationConfiguration.task ? record.adapter.isDiarization : record.adapter.stt != nil) else {
                throw CallError("Подключение не поддерживает выбранную задачу.")
            }
            try Self.validate(record); next.bindings[task] = id
        } else { next.bindings.removeValue(forKey: task) }
        try persist(next)
    }
    func assignText(_ id: UUID, activate: (ModelConnectionRecord) throws -> Void) throws {
        guard error.isEmpty else { throw CallError(error) }
        guard let record = document.connections.first(where: { $0.id == id }), record.adapter.route != nil else {
            throw CallError("Подключение не поддерживает обработку текста.")
        }
        try Self.validate(record)
        var next = document; next.bindings["meetingProcessing"] = id
        let encoded = try JSONEncoder().encode(next)
        try activate(record)
        defaults.set(encoded, forKey: Self.storageKey); document = next
    }
    func remove(_ id: UUID) throws {
        guard document.bindings["meetingProcessing"] != id else { throw CallError("Сначала выбери другое подключение для обработки текста.") }
        var next = document
        next.connections.removeAll { $0.id == id }; next.bindings = next.bindings.filter { $0.value != id }
        try persist(next)
    }
}
