import Foundation

/// The UI vocabulary is independent of the runtime adapters and their storage.
enum ModelTask: String, CaseIterable, Hashable {
    case speech, captions, dictation, meetings, text, diarization
    static let main: [Self] = [.speech, .captions, .dictation, .meetings, .text]
    var title: String {
        switch self {
        case .speech: return "Перевод речи"
        case .captions: return "Субтитры звонка"
        case .dictation: return "Диктовка"
        case .meetings: return "Записи встреч"
        case .text: return "Обработка текста"
        case .diarization: return "Разделение голосов"
        }
    }
    var icon: String {
        switch self {
        case .speech: return "waveform"
        case .captions: return "captions.bubble"
        case .dictation: return "mic"
        case .meetings: return "doc.text"
        case .text: return "sparkles"
        case .diarization: return "person.2.wave.2"
        }
    }
    var binding: String? {
        switch self {
        case .dictation: return STTTaskKind.dictation.rawValue
        case .meetings: return STTTaskKind.meetingTranscription.rawValue
        case .text: return "meetingProcessing"
        case .diarization: return DiarizationConfiguration.task
        default: return nil
        }
    }
    var page: PreferencesPage {
        switch self {
        case .speech: return .speechModel
        case .captions: return .captionSource
        default: return .connectionFlow(.task(self))
        }
    }
    /// Speech has one connection type, so start at the service picker.
    var connectionPage: PreferencesPage {
        .connectionFlow(self == .speech || self == .captions ? .kind(.cloud, self) : .types(self))
    }
    static func displayed(on page: PreferencesPage) -> Self? {
        switch page {
        case .speechModel: return .speech
        case .captionSource: return .captions
        case .connectionFlow(.task(let task)): return task
        default: return nil
        }
    }
    func accepts(_ adapter: ModelConnectionAdapter) -> Bool {
        switch self {
        case .dictation, .meetings: return adapter.stt != nil
        case .text: return adapter.route != nil
        case .diarization: return adapter.isDiarization
        case .speech, .captions: return false
        }
    }
    var providers: [Connection] {
        let capability: ModelPurpose = self == .captions ? .captionTranscription : .voiceTranslation
        return Connection.allCases.filter { provider in
            SelectableModel.choices(for: capability).contains { model in
                StudioCredential.used(by: model.engine).contains { $0.provider == provider }
            }
        }
    }
}

enum ModelConnectionKind: String, CaseIterable, Hashable {
    case cloud, local, api, program
    var title: String {
        switch self {
        case .cloud: return "Облачный сервис"
        case .local: return "Локальная модель"
        case .api: return "Сервер по адресу"
        case .program: return "Программа / CLI"
        }
    }
    var subtitle: String {
        switch self {
        case .cloud: return "Выбрать сервис и добавить API-ключ"
        case .local: return "Запуск модели прямо в приложении"
        case .api: return "Локальный или удалённый сервер"
        case .program: return "Codex, Claude Code или своя команда"
        }
    }
    var icon: String {
        switch self {
        case .cloud: return "cloud"
        case .local: return "desktopcomputer"
        case .api: return "network"
        case .program: return "terminal"
        }
    }
    var adapters: [ModelConnectionAdapter] {
        switch self {
        case .cloud: return [.openAITranscription, .textAPI]
        case .local: return [.appleSpeech, .whisperCLI, .sherpaONNX]
        case .api: return [.openAITranscription, .textAPI, .ollama]
        case .program: return [.codex, .claude, .sttCommand, .diarizationCommand, .textCommand]
        }
    }
    func adapters(for task: ModelTask?) -> [ModelConnectionAdapter] {
        adapters.filter { task?.accepts($0) ?? true }
    }
    func supports(_ task: ModelTask?) -> Bool {
        guard let task else { return true }
        if task == .speech || task == .captions { return self == .cloud }
        return !adapters(for: task).isEmpty
    }
    static func owning(_ adapter: ModelConnectionAdapter) -> Self {
        if Self.local.adapters.contains(adapter) { return .local }
        if Self.program.adapters.contains(adapter) { return .program }
        return .api
    }
    static func owning(_ record: ModelConnectionRecord) -> Self {
        if record.adapter == .ollama { return .api }
        return record.setupKind.flatMap(Self.init(rawValue:)) ?? owning(record.adapter)
    }
}

enum ModelSettingsPage: Hashable {
    case overview
    case task(ModelTask)
    case types(ModelTask?)
    case kind(ModelConnectionKind, ModelTask?)
    case editor(ModelConnectionRecord, ModelTask?, selectOnSave: Bool = false)
    case service(Connection, ModelTask?)
    case provider(ModelProviderPage, ModelTask?)
    case saved(ModelConnectionRecord)
    case direction(Direction)
    var title: String {
        switch self {
        case .overview: return "Подключения"
        case .task(let task): return task.title
        case .types: return "Новое подключение"
        case .kind(let kind, _): return kind.title
        case .editor(let record, _, _): return record.name
        case .service(let provider, _): return provider.rawValue
        case .provider(let page, _):
            switch page {
            case .providers: return "Облачный сервис"
            case .actions: return "Подключение модели"
            case .ownVoice: return "Голос ElevenLabs"
            case .manage(let provider): return provider.rawValue
            case .key(let slot, _): return slot.displayName
            case .revalidate(let slot): return "Проверка · " + slot.displayName
            case .disconnect(let slot): return "Отключить " + slot.displayName
            }
        case .saved: return "Подключение сохранено"
        case .direction(let direction): return direction == .incoming ? "Собеседник → я" : "Я → собеседник"
        }
    }
}
