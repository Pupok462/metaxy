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
        kind == .audio ? [.transcript, .translatedText] : [.transcript, .subtitles, .multivoice]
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
        case .translatedText: return ["translate"]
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
    /// A review may be missing after a successful media export. Require the
    /// current input hashes and all advertised files before restoring success.
    static func hasResult(in folder: URL, id: UUID, clean: Bool) -> Bool {
        guard let (job, data) = try? TranscriptHQDocument.json(folder.appendingPathComponent(fileName)),
              let modes = job["modes"] as? [String] else { return false }
        let materials = folder.appendingPathComponent("Материалы")
        guard (try? materials.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return false }
        func validFile(_ name: String) -> Bool {
            guard !name.isEmpty, (name as NSString).lastPathComponent == name,
                  let info = try? materials.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            else { return false }
            return info.isRegularFile == true && info.isSymbolicLink != true && (info.fileSize ?? 0) > 0
        }
        if modes.isEmpty {
            guard clean, validFile("Транскрипт.md"),
                  let index = try? TranscriptHQDocument.json(materials.appendingPathComponent(".exports.json")).0,
                  (index["session_id"] as? String).flatMap(UUID.init(uuidString:)) == id,
                  index["clean"] as? Bool == true,
                  let raw = try? Data(contentsOf: folder.appendingPathComponent("transcript.json")),
                  index["transcript_sha256"] as? String == TranscriptHQDocument.sha(raw),
                  let hashes = index["files"] as? [String: String],
                  let markdown = try? Data(contentsOf: materials.appendingPathComponent("Транскрипт.md"))
            else { return false }
            return hashes["Транскрипт.md"] == TranscriptHQDocument.sha(markdown)
        }
        guard let (report, _) = try? TranscriptHQDocument.json(materials.appendingPathComponent(".file-modes.json")),
              (report["session_id"] as? String).flatMap(UUID.init(uuidString:)) == id,
              report["job_sha256"] as? String == TranscriptHQDocument.sha(data),
              let raw = try? Data(contentsOf: folder.appendingPathComponent("transcript.json")),
              report["transcript_sha256"] as? String == TranscriptHQDocument.sha(raw),
              let names = report["files"] as? [String], !names.isEmpty else { return false }
        return names.allSatisfy(validFile)
    }

    /// Ask only for this import. This must not change automatic call recording.
    @MainActor static func confirmExternalProcessing(_ file: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = L10n.format("Разрешить внешнюю обработку файла «{0}»?", file)
        alert.informativeText = L10n.text("Выбранные сервисы могут получить аудио или текст этого файла. Настройки записи звонков не изменятся.")
        alert.addButton(withTitle: L10n.text("Разрешить"))
        alert.addButton(withTitle: L10n.text("Не сейчас"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Check the selected file services before any Keychain lookup, including on retry.
    static func environment(folder: URL, allowsCloud: Bool, credential: (String) -> String?) throws -> [String: String] {
        let file = folder.appendingPathComponent(fileName)
        let object = try TranscriptHQDocument.json(file).0
        let modes = object["modes"] as? [String] ?? []
        let translation = object["translation"] as? [String: Any]
        let voice = object["voice"] as? [String: Any]
        let provider = (voice?["provider"] as? String).flatMap(FileVoiceProvider.init(rawValue:))
        let customVoice = voice?["provider"] as? String == "command" || (voice?["command"] != nil && (provider == nil || provider == .auto))
        let externalVoice = modes.contains("dub") && (provider?.credential != nil || customVoice)
        if !allowsCloud && (externalVoice || translation?["provider"] as? String == "backend") {
            throw CallError("Обработка файла отменена")
        }
        guard modes.contains("dub"), let provider, let name = provider.credential,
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
    @Published var subtitleLanguage = "target"
    @Published var burnSubtitles = false
    @Published var voice: FileVoiceProvider = .auto
    @Published var message = ""
    @Published var importing = false
    @Published var runID: UUID?
    var onAccepted: (() -> Void)?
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
        FileJob(preset: preset, target: target, source: "auto", subtitleLanguage: subtitleLanguage, burnSubtitles: burnSubtitles, voice: voice)
    }

    var canStart: Bool {
        file != nil && hq != nil && !importing && !(runID.map { hq?.isProcessing($0) == true } ?? false)
    }

    func start(root: URL = SessionRecording.root) {
        guard canStart, let file, let hq else { return }
        importing = true; message = "Готовлю файл…"; runID = nil
        defaults.set(preset.rawValue, forKey: Self.presetKey(kind)); defaults.set(target, forKey: Self.targetKey)
        defaults.set(voice.rawValue, forKey: Self.voiceKey)
        let job = self.job, defaults = self.defaults
        onAccepted?()
        if hq.latest?.isFile != true || hq.latest?.complete == true || hq.latest?.failed == true {
            SystemHUD.shared.show(.init(kind: .callEnd, title: "Готовлю файл…", subtitle: file.lastPathComponent,
                                        symbol: "doc.text", showsProgress: true, persistent: true))
        }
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
                SystemHUD.shared.show(.init(kind: .alert, title: "Ошибка обработки файла", subtitle: message,
                                            symbol: "exclamationmark", tone: .error))
                if hq.latest.map({ hq.isProcessing($0.id) }) != true { SystemHUD.shared.dismiss(.callEnd) }
            }
        }
    }
}

private func fileTargetName(_ code: String) -> String {
    L10n.languageName(code, russian: FileTargetLanguage.all.first { $0.code == code }?.name ?? code)
}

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
        }.padding(.horizontal, 6)
    }
}

/// A subtitle language is chosen in one step, including the original language.
struct FileSubtitleChoices: View {
    @ObservedObject var controller: FileDropController
    let back: () -> Void
    var body: some View {
        MeetingLanguageChoices(
            languages: [("source", L10n.text("На языке оригинала"))]
                + FileTargetLanguage.all.map { ($0.code, fileTargetName($0.code)) },
            selection: controller.subtitleLanguage == "source" ? "source" : controller.target
        ) { code in
            controller.subtitleLanguage = code == "source" ? "source" : "target"
            if code != "source" { controller.target = code }
            back()
        }
    }
}

/// A transcript is always produced; translation is an optional next stage.
struct VoiceFileControls: View {
    @ObservedObject var controller: FileDropController
    @ObservedObject var hq: TranscriptHQ
    let open: (PreferencesPage) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VoiceSettingSwitch(title: "Перевод текста", icon: "character.bubble", value: Binding(
                get: { controller.preset == .translatedText },
                set: { controller.preset = $0 ? .translatedText : .transcript }))
            if controller.preset == .translatedText {
                FileJobTargetRow(controller: controller, open: open)
            }
            FileJobStatus(controller: controller)
            FileJobFooter(controller: controller, hq: hq)
        }.padding(.horizontal, 6)
    }
}

/// The video entry page only chooses the next page, never starts processing.
struct VideoFileControls: View {
    @ObservedObject var controller: FileDropController
    let open: (PreferencesPage) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(FileJobPreset.available(.video)) { option in
                SettingsRow(title: option.title, icon: option.symbol) {
                    controller.preset = option
                    open(.videoProcessing(option))
                }
            }
        }.padding(.horizontal, 6)
    }
}

struct VideoProcessingControls: View {
    let preset: FileJobPreset
    @ObservedObject var controller: FileDropController
    @ObservedObject var hq: TranscriptHQ
    let open: (PreferencesPage) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if preset == .subtitles {
                SettingsRow(title: "Язык субтитров", icon: "character.bubble",
                            value: controller.subtitleLanguage == "source" ? L10n.text("На языке оригинала") : fileTargetName(controller.target),
                            translateValue: false) { open(.fileSubtitles) }
            } else if preset == .multivoice {
                FileJobTargetRow(controller: controller, open: open)
                FileJobVoiceRow(title: "Голоса", controller: controller, open: open)
            }
            if preset == .subtitles || preset == .multivoice {
                VoiceSettingSwitch(title: "Вшить субтитры в видео", icon: "captions.bubble", value: $controller.burnSubtitles)
            }
            FileJobStatus(controller: controller)
            FileJobFooter(controller: controller, hq: hq)
        }.padding(.horizontal, 6)
    }
}

private struct FileJobStatus: View {
    @ObservedObject var controller: FileDropController
    var body: some View {
        if !controller.message.isEmpty && !controller.importing {
            Text(L10n.text(controller.message)).modifier(VoiceSettingNote()).textSelection(.enabled)
        }
    }
}

private struct FileProcessAction: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(StudioGlassPalette.icon)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(StudioGlassPalette.icon.opacity(configuration.isPressed ? 0.18 : 0.09)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(StudioGlassPalette.icon.opacity(0.13), lineWidth: 0.5))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

private struct FileJobFooter: View {
    @ObservedObject var controller: FileDropController
    @ObservedObject var hq: TranscriptHQ

    @ViewBuilder var body: some View {
        if let id = controller.runID, let job = hq.jobs[id], !job.failed {
            if job.complete {
                SettingsRow(title: "Открыть «Материалы»", icon: "folder") {
                    let materials = job.directory.appendingPathComponent("Материалы")
                    let data = try? Data(contentsOf: materials.appendingPathComponent(".file-modes.json"))
                    let report = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    let media = (report?["files"] as? [String] ?? []).compactMap { name -> URL? in
                        guard (name as NSString).lastPathComponent == name else { return nil }
                        let url = materials.appendingPathComponent(name)
                        return ["mp4", "m4a"].contains(url.pathExtension) && FileManager.default.fileExists(atPath: url.path) ? url : nil
                    }
                    if media.isEmpty { NSWorkspace.shared.open(materials) }
                    else { NSWorkspace.shared.activateFileViewerSelecting(media) }
                }
                if !job.fileError.isEmpty { Text(L10n.text(job.fileError)).modifier(VoiceSettingNote()).textSelection(.enabled) }
            } else {
                if job.waitingForManual || job.message == "В очереди" {
                    Text(L10n.text(job.message)).modifier(VoiceSettingNote())
                } else {
                    ProgressView(value: job.fraction)
                        .tint(StudioGlassPalette.activeTrack).padding(.horizontal, 8).padding(.top, 8)
                        .accessibilityLabel(L10n.text(job.message))
                    Text([job.title, job.estimate].filter { !$0.isEmpty }.joined(separator: " · "))
                        .monospacedDigit().modifier(VoiceSettingNote())
                }
            }
        } else if let id = controller.runID, let job = hq.jobs[id] {
            Text(L10n.text(job.fileError.isEmpty ? job.message : job.fileError)).modifier(VoiceSettingNote()).textSelection(.enabled)
        }
        // A completed/failed job keeps its result, but never hides the action
        // that applies the current options (including changes made after it).
        if controller.runID == nil || controller.runID.map({ !hq.isProcessing($0) }) == true {
            Button {
                controller.start()
            } label: {
                HStack(spacing: 8) {
                    if controller.importing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "play.fill").font(.system(size: 11, weight: .semibold))
                    }
                    Text(L10n.text(controller.importing ? "Готовлю файл…" : controller.runID == nil ? "Обработать" : "Повторить"))
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(FileProcessAction())
            .accessibilityLabel(L10n.text(controller.importing ? "Готовлю файл…" : controller.runID == nil ? "Обработать" : "Повторить"))
            .disabled(!controller.canStart)
            .opacity(controller.canStart || controller.importing ? 1 : 0.45)
            .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 8)
        }
    }
}
