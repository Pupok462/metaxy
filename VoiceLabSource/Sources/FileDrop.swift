import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A dropped voice message or video: what to make from it.
/// The backend contract is `Transcriber/file_modes.py` (`file-job.json`).
enum FileJobKind: Equatable {
    case audio, video
    static func of(_ url: URL) -> FileJobKind {
        if let type = UTType(filenameExtension: url.pathExtension.lowercased()), type.conforms(to: .movie) || type.conforms(to: .video) {
            return .video
        }
        return ["mp4", "mov", "mkv", "webm", "avi", "m4v", "3gp", "mpeg", "mpg"].contains(url.pathExtension.lowercased()) ? .video : .audio
    }
}

enum FileJobPreset: String, CaseIterable, Identifiable {
    case transcript, translatedText, dubbed, subtitles, multivoice
    var id: String { rawValue }
    static func available(_ kind: FileJobKind) -> [Self] {
        kind == .audio ? [.transcript, .translatedText, .dubbed] : [.transcript, .subtitles, .multivoice]
    }
    var title: String {
        switch self {
        case .transcript: return "Текст с разметкой"
        case .translatedText: return "Перевод текстом"
        case .dubbed: return "Перевод голосом"
        case .subtitles: return "Субтитры"
        case .multivoice: return "Многоголосый перевод"
        }
    }
    var detail: String {
        switch self {
        case .transcript: return "Полный транскрипт: кто и когда говорил, очищенный текст и итоги"
        case .translatedText: return "Транскрипт и перевод по репликам"
        case .dubbed: return "Озвучка на другом языке поверх приглушённого оригинала"
        case .subtitles: return "Видео с дорожкой субтитров: включаются и выключаются в плеере. Плюс файлы SRT и VTT"
        case .multivoice: return "Каждый говорящий своим голосом поверх приглушённого оригинала, субтитры перевода — дорожкой в том же видео"
        }
    }
    var symbol: String {
        switch self {
        case .transcript: return "text.alignleft"
        case .translatedText: return "character.bubble"
        case .dubbed: return "waveform"
        case .subtitles: return "captions.bubble"
        case .multivoice: return "person.2.wave.2"
        }
    }
    var needsTarget: Bool { self != .transcript }
    var speaks: Bool { self == .dubbed || self == .multivoice }
}

enum FileVoiceProvider: String, CaseIterable, Identifiable {
    case auto, apple, openai, elevenlabs
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Автоматически"
        case .apple: return "Системные голоса Apple"
        case .openai: return "OpenAI"
        case .elevenlabs: return "ElevenLabs"
        }
    }
    /// Keychain provider name holding the key, if the voice is a cloud service.
    var credential: String? { self == .openai ? "openai" : self == .elevenlabs ? "eleven" : nil }
    var environment: String? { self == .openai ? "OPENAI_API_KEY" : self == .elevenlabs ? "ELEVENLABS_API_KEY" : nil }
}

struct FileJob: Equatable {
    static let fileName = "file-job.json"
    static let commandKey = "fileJob.localVoiceCommand"
    var preset: FileJobPreset
    var target: String
    var source = "ru"
    var subtitleLanguage = "target"
    var burnSubtitles = false
    var voice: FileVoiceProvider = .auto

    var modes: [String] {
        switch preset {
        case .transcript: return []
        case .translatedText: return ["translate", "subtitles"]
        case .dubbed: return ["translate", "dub"]
        case .subtitles: return subtitleLanguage == "source" ? ["subtitles"] : ["translate", "subtitles"]
        case .multivoice: return ["translate", "dub"]
        }
    }
    func json(defaults: UserDefaults = .standard) throws -> Data {
        var voiceObject: [String: Any] = ["provider": voice.rawValue]
        if let environment = voice.environment { voiceObject["credential_env"] = environment }
        // A configured local voice command (for example a cloning TTS) is used by "auto".
        if voice == .auto, let command = defaults.array(forKey: Self.commandKey) as? [String], !command.isEmpty {
            voiceObject["command"] = command
        }
        let subtitles: [String: Any] = ["language": preset == .subtitles ? subtitleLanguage : "target", "burn": burnSubtitles]
        let object: [String: Any] = ["schema_version": 1, "modes": modes, "source_language": source, "target_language": target,
                                     "subtitles": subtitles, "translation": ["provider": "auto"], "voice": voiceObject,
                                     "mix": ["original_volume": 0.2]]
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }
    func write(to folder: URL, defaults: UserDefaults = .standard) throws {
        let file = folder.appendingPathComponent(Self.fileName)
        try json(defaults: defaults).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    /// Child-only key for a cloud voice chosen in this folder's job.
    static func environment(folder: URL, credential: (String) -> String?) throws -> [String: String] {
        let file = folder.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let modes = object["modes"] as? [String], modes.contains("dub"),
              let voice = (object["voice"] as? [String: Any])?["provider"] as? String,
              let provider = FileVoiceProvider(rawValue: voice), let name = provider.credential,
              let variable = provider.environment else { return [:] }
        guard let key = credential(name), !key.isEmpty else {
            throw CallError(L10n.format("Для озвучки через {0} нужен ключ. Добавь его в «Подключения».", provider.title))
        }
        return [variable: key]
    }
}

struct FileTargetLanguage: Identifiable, Hashable {
    let code: String
    let name: String
    var id: String { code }
    static let all: [Self] = [
        .init(code: "ru", name: "Русский"), .init(code: "en", name: "Английский"), .init(code: "es", name: "Испанский"),
        .init(code: "de", name: "Немецкий"), .init(code: "fr", name: "Французский"), .init(code: "it", name: "Итальянский"),
        .init(code: "pt", name: "Португальский"), .init(code: "zh", name: "Китайский"), .init(code: "ja", name: "Японский"),
        .init(code: "ko", name: "Корейский"), .init(code: "tr", name: "Турецкий"), .init(code: "uk", name: "Украинский"),
        .init(code: "th", name: "Тайский"), .init(code: "vi", name: "Вьетнамский"), .init(code: "id", name: "Индонезийский"),
    ]
}

@MainActor final class FileDropController: ObservableObject {
    static let shared = FileDropController()
    static let presetKey = "fileJob.preset", audioPresetKey = "fileJob.preset.audio", videoPresetKey = "fileJob.preset.video", targetKey = "fileJob.target", voiceKey = "fileJob.voice"
    static let sourceKey = "fileJob.source"
    @Published var file: URL?
    @Published var kind: FileJobKind = .audio
    @Published var preset: FileJobPreset = .transcript
    @Published var target = "ru"
    @Published var source = "ru"
    @Published var subtitleLanguage = "target"
    @Published var burnSubtitles = false
    @Published var voice: FileVoiceProvider = .auto
    @Published var message = ""
    @Published var importing = false
    @Published var runID: UUID?
    private weak var hq: TranscriptHQ?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func accepts(_ url: URL) -> Bool {
        url.isFileURL && MeetingRecordingImport.extensions.contains(url.pathExtension.lowercased())
    }

    /// Select the first supported file and load the remembered choices. Returns false when nothing fits.
    @discardableResult func prepare(_ urls: [URL], hq: TranscriptHQ) -> Bool {
        guard !importing, let url = urls.first(where: Self.accepts) else { return false }
        self.hq = hq
        select(url)
        source = defaults.string(forKey: Self.sourceKey) ?? (defaults.string(forKey: "target").map { String($0.prefix(2)) } ?? "ru")
        target = defaults.string(forKey: Self.targetKey) ?? (defaults.string(forKey: "target").map { String($0.prefix(2)) } ?? "ru")
        voice = defaults.string(forKey: Self.voiceKey).flatMap(FileVoiceProvider.init(rawValue:)) ?? .auto
        return true
    }

    private func select(_ url: URL) {
        guard !importing else { return }
        file = url; kind = FileJobKind.of(url); message = ""; importing = false; runID = nil
        let available = FileJobPreset.available(kind)
        let kindKey = Self.presetKey(kind)
        let saved = [kindKey, Self.presetKey].lazy.compactMap { self.defaults.string(forKey: $0).flatMap(FileJobPreset.init(rawValue:)) }
            .first { available.contains($0) }
        preset = saved ?? available[kind == .video ? 1 : 0]
    }

    static func presetKey(_ kind: FileJobKind) -> String { kind == .video ? videoPresetKey : audioPresetKey }

    private func openPanel(kind: FileJobKind?, _ completion: @escaping (URL) -> Void) {
        let open = NSOpenPanel()
        open.title = L10n.text(kind == .audio ? "Голосовое сообщение" : kind == .video ? "Видео" : "Голосовое или видео")
        open.prompt = L10n.text("Выбрать"); open.canChooseDirectories = false; open.allowsMultipleSelection = false
        open.allowedContentTypes = MeetingRecordingImport.extensions.sorted()
            .filter { kind == nil || FileJobKind.of(URL(fileURLWithPath: "file.\($0)")) == kind }
            .compactMap { UTType(filenameExtension: $0) }
        // The orb's panel never activates the app, and an inactive app's open panel stays hidden.
        NSApp.activate()
        open.begin { result in
            guard result == .OK, let url = open.url else { return }
            completion(url)
        }
    }

    /// The same choice without drag and drop: pick a file, then open the page.
    func chooseFile(hq: TranscriptHQ, then open: @escaping () -> Void) {
        openPanel(kind: nil) { [weak self] url in
            guard let self, self.prepare([url], hq: hq) else { return }
            open()
        }
    }

    func choose(kind: FileJobKind) { openPanel(kind: kind) { [weak self] url in self?.select(url) } }

    var job: FileJob {
        FileJob(preset: preset, target: target, source: source, subtitleLanguage: subtitleLanguage, burnSubtitles: burnSubtitles, voice: voice)
    }

    var canStart: Bool {
        file != nil && hq != nil && !importing && !(runID.map { hq?.isProcessing($0) == true } ?? false)
    }

    func start(root: URL = SessionRecording.root) {
        guard canStart, let file, let hq else { return }
        if preset.speaks, let name = voice.credential, (TranscriptHQConfiguration.savedCredential(name) ?? "").isEmpty {
            message = L10n.format("Для озвучки через {0} нужен ключ. Добавь его в «Подключения».", voice.title)
            return
        }
        importing = true; message = "Готовлю файл…"; runID = nil
        defaults.set(preset.rawValue, forKey: Self.presetKey(kind)); defaults.set(target, forKey: Self.targetKey)
        defaults.set(voice.rawValue, forKey: Self.voiceKey)
        defaults.set(source, forKey: Self.sourceKey)
        let job = self.job, defaults = self.defaults
        Task {
            do {
                let recording = try await Task.detached(priority: .utility) { try MeetingRecordingImport.prepare(file, root: root) }.value
                // Selecting the same file in another page must not replace the
                // options of a running attempt in its deduplicated folder.
                guard !hq.isProcessing(recording.sessionID) else {
                    importing = false; message = ""; runID = recording.sessionID
                    return
                }
                try job.write(to: recording.directory, defaults: defaults)
                importing = false; message = ""
                _ = hq.processManually(recording)
                runID = recording.sessionID
            } catch {
                importing = false; message = Wire.redactSecrets(error.localizedDescription)
            }
        }
    }
}

private struct FileJobSeparator: View {
    var body: some View {
        Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5).padding(.leading, 38).padding(.trailing, 8)
    }
}

/// Shared frame of both file screens: the file, its modes, the kind-specific options, the result.
/// Every choice with a list opens its own page, like the rest of the settings.
private struct FileJobScreen<Options: View>: View {
    let kind: FileJobKind
    @ObservedObject var controller: FileDropController
    @ObservedObject var hq: TranscriptHQ
    @ObservedObject var vm: Interpreter
    @ObservedObject var settings: MeetingProcessingController
    let open: (PreferencesPage) -> Void
    @ViewBuilder var options: (FileJobPreset) -> Options

    var body: some View {
        let preset = controller.preset
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: controller.file?.lastPathComponent ?? "", icon: kind == .video ? "film" : "waveform",
                        value: "Другой файл", translateTitle: false) { controller.choose(kind: kind) }
            SettingsRow(title: "Язык файла", icon: "character.bubble", value: fileTargetName(controller.source),
                        translateValue: false) { open(.fileSource) }
            FileJobSeparator()
            ForEach(FileJobPreset.available(kind)) { option in
                VoiceSettingChoice(title: option.title, symbol: option.symbol, selected: preset == option) {
                    controller.preset = option
                }
            }
            Text(L10n.text(preset.detail)).modifier(VoiceSettingNote())
            options(preset)
            if !controller.message.isEmpty {
                Text(L10n.text(controller.message)).modifier(VoiceSettingNote()).textSelection(.enabled)
            }
            FileJobSeparator()
            FileJobFooter(controller: controller, hq: hq, vm: vm, settings: settings)
        }
        .padding(.horizontal, 6)
    }
}

private func fileTargetName(_ code: String) -> String {
    L10n.languageName(code, russian: FileTargetLanguage.all.first { $0.code == code }?.name ?? code)
}

private let fileSubtitleOptions: [(String, String)] = [
    ("source", "На языке оригинала"), ("target", "В переводе"), ("both", "Оригинал и перевод"),
]

private struct FileJobTargetRow: View {
    @ObservedObject var controller: FileDropController
    let open: (PreferencesPage) -> Void
    var body: some View {
        SettingsRow(title: "Перевести на", icon: "character.bubble", value: fileTargetName(controller.target),
                    translateValue: false) { open(.fileTarget) }
    }
}

private struct FileJobVoiceRow: View {
    let title: String
    @ObservedObject var controller: FileDropController
    let open: (PreferencesPage) -> Void
    var body: some View {
        SettingsRow(title: title, icon: "person.wave.2", value: controller.voice.title) { open(.fileVoice) }
    }
}

private struct FileJobProviderNote: View {
    @ObservedObject var controller: FileDropController
    private var note: String {
        if !controller.preset.speaks { return "Перевод — локальной моделью или моделью обработки текста из настроек." }
        return controller.voice == .auto || controller.voice == .apple
            ? "Перевод — локальной моделью или моделью обработки текста из настроек. Голоса — своя локальная озвучка, если настроена, иначе системные голоса Apple."
            : "Текст перевода уйдёт в выбранный сервис озвучки. Нужен его ключ в «Подключениях»."
    }
    var body: some View { Text(L10n.text(note)).modifier(VoiceSettingNote()) }
}

/// «Перевести на»: its own page with the searchable language list.
struct FileTargetChoices: View {
    @ObservedObject var controller: FileDropController
    let back: () -> Void
    var body: some View {
        MeetingLanguageChoices(languages: FileTargetLanguage.all.map { ($0.code, L10n.languageName($0.code, russian: $0.name)) },
                               selection: controller.target) {
            controller.target = $0; back()
        }
    }
}

struct FileSourceChoices: View {
    @ObservedObject var controller: FileDropController
    let back: () -> Void
    var body: some View {
        MeetingLanguageChoices(languages: FileTargetLanguage.all.map { ($0.code, L10n.languageName($0.code, russian: $0.name)) },
                               selection: controller.source) {
            controller.source = $0; back()
        }
    }
}

/// «Голоса»: who speaks the translation.
struct FileVoiceChoices: View {
    @ObservedObject var controller: FileDropController
    let back: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(FileVoiceProvider.allCases) { provider in
                VoiceSettingChoice(title: provider.title, selected: controller.voice == provider) {
                    controller.voice = provider; back()
                }
            }
            FileJobProviderNote(controller: controller)
        }.padding(.horizontal, 6)
    }
}

/// «Субтитры»: which language the subtitle track carries.
struct FileSubtitleChoices: View {
    @ObservedObject var controller: FileDropController
    let back: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(fileSubtitleOptions, id: \.0) { option in
                VoiceSettingChoice(title: option.1, selected: controller.subtitleLanguage == option.0) {
                    controller.subtitleLanguage = option.0; back()
                }
            }
        }.padding(.horizontal, 6)
    }
}

/// «Дополнительно»: burning the subtitles into the picture, for places that ignore a subtitle track.
struct FileAdvancedControls: View {
    @ObservedObject var controller: FileDropController
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VoiceSettingSwitch(title: "Вшить субтитры в изображение", icon: "rectangle.on.rectangle", value: $controller.burnSubtitles)
            Text(L10n.text(controller.burnSubtitles
                ? "Субтитры станут частью картинки — их будет видно везде, но выключить их уже нельзя."
                : "Субтитры идут отдельной дорожкой. В QuickTime выбери их язык в меню субтитров. Вшить стоит для Телеграма и соцсетей, если они не показывают дорожку."))
                .modifier(VoiceSettingNote())
        }.padding(.horizontal, 6)
    }
}

/// A dropped or chosen voice message.
struct VoiceFileControls: View {
    @ObservedObject var controller: FileDropController
    @ObservedObject var hq: TranscriptHQ
    @ObservedObject var vm: Interpreter
    @ObservedObject var settings: MeetingProcessingController
    let open: (PreferencesPage) -> Void

    var body: some View {
        FileJobScreen(kind: .audio, controller: controller, hq: hq, vm: vm, settings: settings, open: open) { preset in
            if preset.needsTarget {
                FileJobSeparator()
                FileJobTargetRow(controller: controller, open: open)
                if preset.speaks { FileJobVoiceRow(title: "Голос", controller: controller, open: open) }
            }
        }
    }
}

/// A dropped or chosen video.
struct VideoFileControls: View {
    @ObservedObject var controller: FileDropController
    @ObservedObject var hq: TranscriptHQ
    @ObservedObject var vm: Interpreter
    @ObservedObject var settings: MeetingProcessingController
    let open: (PreferencesPage) -> Void

    var body: some View {
        FileJobScreen(kind: .video, controller: controller, hq: hq, vm: vm, settings: settings, open: open) { preset in
            if preset.needsTarget {
                FileJobSeparator()
                if preset == .subtitles {
                    SettingsRow(title: "Субтитры", icon: "captions.bubble",
                                value: fileSubtitleOptions.first { $0.0 == controller.subtitleLanguage }?.1 ?? "В переводе") { open(.fileSubtitles) }
                }
                if preset != .subtitles || controller.subtitleLanguage != "source" {
                    FileJobTargetRow(controller: controller, open: open)
                }
                if preset.speaks { FileJobVoiceRow(title: "Голоса", controller: controller, open: open) }
                SettingsRow(title: "Дополнительно", icon: "slider.horizontal.3",
                            value: controller.burnSubtitles ? "Субтитры вшиты" : "") { open(.fileAdvanced) }
            }
        }
    }
}

private struct FileJobFooter: View {
    @ObservedObject var controller: FileDropController
    @ObservedObject var hq: TranscriptHQ
    @ObservedObject var vm: Interpreter
    @ObservedObject var settings: MeetingProcessingController

    @ViewBuilder var body: some View {
        if let id = controller.runID, let job = hq.jobs[id], !job.failed {
            if job.complete {
                SettingsRow(title: "Открыть «Материалы»", icon: "folder") {
                    NSWorkspace.shared.open(job.directory.appendingPathComponent("Материалы"))
                }
                if !job.fileError.isEmpty { Text(L10n.text(job.fileError)).modifier(VoiceSettingNote()).textSelection(.enabled) }
            } else {
                ProgressView(value: job.fraction).tint(StudioGlassPalette.activeTrack).padding(.horizontal, 8).padding(.top, 8)
                Text(L10n.text(job.message)).modifier(VoiceSettingNote())
            }
        } else if let id = controller.runID, let job = hq.jobs[id] {
            Text(L10n.text(job.fileError.isEmpty ? job.message : job.fileError)).modifier(VoiceSettingNote()).textSelection(.enabled)
        }
        // A completed/failed job keeps its result, but never hides the action
        // that applies the current options (including changes made after it).
        if controller.runID == nil || controller.runID.map({ !hq.isProcessing($0) }) == true {
            HStack(spacing: 8) {
                Text(L10n.text("Результат появится в папке «Материалы» этой записи.")).modifier(VoiceSettingNote())
                Button(L10n.text(controller.runID == nil ? "Обработать" : "Повторить")) {
                    if settings.requiresConsent && !vm.presentAutomaticCallConsent() { return }
                    controller.start()
                }.buttonStyle(SettingsGlassAction()).disabled(!controller.canStart)
            }
        }
    }
}
