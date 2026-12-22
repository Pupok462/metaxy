import AppKit
import SwiftUI

extension MeetingProcessingRoute {
    var shortTitle: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .ollama: return "Ollama"
        case .localOpenAI: return "LM Studio"
        case .api: return "API"
        case .command: return "Своя CLI-команда"
        }
    }
}

@MainActor final class MeetingProcessingController: ObservableObject {
    let defaults: UserDefaults
    let configURL: URL
    @Published var draft: MeetingProcessingDraft {
        didSet {
            if Self.connectionIdentity(draft) != Self.connectionIdentity(oldValue) { cancelModels(); models = [] }
        }
    }
    @Published var key = "" { didSet { if key != oldValue { cancelModels(); models = [] } } }
    @Published var message = ""
    @Published var importing = false
    @Published var automatically: Bool { didSet { defaults.set(automatically, forKey: MeetingProcessingSettings.automaticKey) } }
    @Published var retention: RecordingRetention { didSet { retention.persist(in: defaults) } }
    @Published var asrModel: String
    @Published var language: String { didSet { defaults.set(language, forKey: "VOICE_LAB_ASR_LANGUAGE") } }
    @Published var speakers: Int { didSet { defaults.set(String(speakers), forKey: "VOICE_LAB_ASR_SPEAKERS") } }
    @Published var reconcile: Bool { didSet { defaults.set(reconcile, forKey: MeetingDiarization.reconcileKey) } }
    @Published private(set) var savedRoute: MeetingProcessingRoute?
    @Published private(set) var account: MeetingAccountStatus = .unknown
    @Published private(set) var signingIn = false
    @Published private(set) var loginURL: URL?
    @Published var loginCode = ""
    @Published private(set) var models: [MeetingModelOption] = []
    @Published private(set) var loadingModels = false
    @Published private(set) var modelMessage = ""
    private var modelTask: Task<Void, Never>?
    private var modelRequest = UUID()
    private var accountTask: Task<Void, Never>?
    private var accountProcess: MeetingAccountProcess?
    private var accountRequest = UUID()
    private let storeKey: (String, String) throws -> Void
    private let loadKey: (String) -> String
    private let catalog: (MeetingProcessingDraft, String) async throws -> [MeetingModelOption]
    private var drafts: [MeetingProcessingRoute: MeetingProcessingDraft] = [:]
    private var savedDraft: MeetingProcessingDraft?
    private static func connectionIdentity(_ draft: MeetingProcessingDraft) -> [String] {
        [draft.route.rawValue, draft.provider, draft.endpoint, draft.executable, draft.commandJSON]
    }
    var apiPreset: String {
        if draft.provider == "openai" && draft.endpoint == "https://api.openai.com/v1" { return "openai" }
        if draft.provider == "openrouter" && draft.endpoint == "https://openrouter.ai/api/v1" { return "openrouter" }
        return "custom"
    }
    func selectAPI(_ preset: String) {
        key = ""; draft.model = ""; message = ""
        draft.provider = preset
        draft.endpoint = preset == "openai" ? "https://api.openai.com/v1" : preset == "openrouter" ? "https://openrouter.ai/api/v1" : ""
    }
    func cancelModels() {
        modelRequest = UUID(); modelTask?.cancel(); modelTask = nil; loadingModels = false; modelMessage = ""
    }
    func refreshModels() {
        cancelModels(); models = []
        let selected = draft, request = modelRequest
        if selected.route == .command { modelMessage = "У своей команды нет каталога. Укажи модель в дополнительных настройках."; return }
        let credential = selected.route == .api ? (key.isEmpty ? loadKey(selected.provider) : key.trimmingCharacters(in: .whitespacesAndNewlines)) : ""
        if selected.route == .api && credential.isEmpty { modelMessage = "Сначала введи API-ключ в подключении."; return }
        loadingModels = true
        modelTask = Task { [weak self] in
            do {
                let values = try await self?.catalog(selected, credential) ?? []
                try Task.checkCancellation()
                guard let self, self.modelRequest == request else { return }
                self.models = values; self.modelMessage = "Модели выбранного подключения. Доступ к генерации проверится при обработке."
            } catch is CancellationError { return }
            catch {
                guard let self, self.modelRequest == request else { return }
                self.modelMessage = (error as? CallError)?.localizedDescription ?? "Не удалось загрузить модели. Проверь подключение и повтори. Ручной ввод доступен в дополнительных настройках."
            }
            guard let self, self.modelRequest == request else { return }
            self.loadingModels = false
        }
    }
    var requiresConsent: Bool {
        guard FileManager.default.fileExists(atPath: configURL.path) else { return false }
        let configuration = TranscriptHQConfiguration(python: URL(fileURLWithPath: "/usr/bin/python3"), script: configURL, processors: configURL)
        return (try? configuration.childEnvironment(allowsCloud: false, credential: { _ in nil })) == nil
    }
    init(configURL: URL? = nil, defaults: UserDefaults = .standard,
         storeKey: @escaping (String, String) throws -> Void = { try KeyStore.saveProvider($1, name: $0) },
         loadKey: @escaping (String) -> String = { KeyStore.loadProvider($0) },
         catalog: @escaping (MeetingProcessingDraft, String) async throws -> [MeetingModelOption] = { draft, key in
             try await (draft.route.isCLI ? MeetingModelCatalog.cli(draft: draft) : MeetingModelCatalog.http(draft: draft, key: key))
         }) {
        self.defaults = defaults
        self.storeKey = storeKey; self.loadKey = loadKey
        self.catalog = catalog
        self.configURL = configURL ?? (defaults.string(forKey: "VOICE_LAB_PROCESSOR_CONFIG").map { URL(fileURLWithPath: $0) } ?? MeetingProcessingSettings.configURL)
        automatically = MeetingProcessingSettings.automatic(defaults: defaults)
        retention = RecordingRetention.stored(in: defaults)
        asrModel = defaults.string(forKey: "VOICE_LAB_ASR_MODEL") ?? ""
        language = defaults.string(forKey: "VOICE_LAB_ASR_LANGUAGE") ?? "auto"
        speakers = Int(defaults.string(forKey: "VOICE_LAB_ASR_SPEAKERS") ?? "0") ?? 0
        reconcile = MeetingDiarization.reconcile(defaults)
        draft = MeetingProcessingDraft(route: .codex)
        if let object = try? TranscriptHQDocument.json(self.configURL).0,
           let backends = object["backends"] as? [String: [String: Any]] {
            for backend in backends.values { let profile = MeetingProcessingDraft(backend: backend); drafts[profile.route] = profile }
            if let selected = object["default_backend"] as? String, let backend = backends[selected] {
                draft = MeetingProcessingDraft(backend: backend); savedDraft = draft; savedRoute = draft.route
            }
        }
    }
    func select(_ route: MeetingProcessingRoute, persist: Bool = true) {
        cancelAccount()
        account = .unknown
        drafts[draft.route] = draft
        draft = drafts[route] ?? MeetingProcessingDraft(route: route)
        key = ""; message = ""
        // A complete preset is immediately selectable. Incomplete routes remain
        // drafts; the parent shows the active saved provider until Save succeeds.
        if persist {
            if (try? draft.backend()) != nil { save() }
            else { message = "Укажи модель и подключение, затем сохрани." }
        }
    }
    var activeModel: String {
        savedDraft?.model ?? draft.model
    }
    func selectActive() {
        guard let savedDraft else { return }
        cancelAccount(); account = .unknown
        drafts[draft.route] = draft
        draft = savedDraft; key = ""; message = ""
    }
    @discardableResult func save() -> Bool {
        do {
            try MeetingProcessingSettings.save(backend: draft.backend(), model: asrModel, key: key, to: configURL,
                defaults: defaults, storeKey: storeKey, backendID: draft.route.backendID)
            savedDraft = draft; savedRoute = draft.route; drafts[draft.route] = draft; key = ""
            message = "Сохранено. Подключение проверится при обработке."
            return true
        } catch { message = Wire.redactSecrets(error.localizedDescription); return false }
    }
    /// The center projects a validated connection into the existing folder pipeline.
    /// The per-connection provider name also scopes Keychain lookup in childEnvironment.
    func activateModelConnection(_ record: ModelConnectionRecord) throws {
        try ModelConnectionsStore.validate(record)
        let candidate = try record.textDraft()
        var backend = try candidate.backend()
        backend["timeout_seconds"] = record.timeoutSeconds
        try MeetingProcessingSettings.save(backend: backend, model: asrModel, key: "", to: configURL,
            defaults: defaults, storeKey: storeKey, backendID: "connection-" + record.id.uuidString)
        cancelModels(); cancelAccount(); draft = candidate; key = ""
        savedDraft = candidate; savedRoute = candidate.route; drafts[candidate.route] = candidate
        message = "Подключение выбрано для следующей обработки."
    }
    func connectAPI() {
        guard draft.route == .api else { return }
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !loadKey(draft.provider).isEmpty else {
            message = "Введи API-ключ."; return
        }
        key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if save() { message = "Подключение сохранено. Ответ модели проверится при обработке." }
    }
    func useAccount() {
        guard account == .signedIn, [.codex, .claude].contains(draft.route) else { return }
        if save() { message = "Аккаунт подключён. Ответ модели проверится при обработке." }
    }
    func cancelAccount(resetStatus: Bool = false) {
        accountRequest = UUID(); accountTask?.cancel(); accountTask = nil
        accountProcess?.cancel(); accountProcess = nil
        signingIn = false; loginURL = nil; loginCode = ""
        if resetStatus || account == .checking { account = .unknown }
    }
    func checkAccount(login: Bool = false, activateAfterLogin: Bool = true) {
        cancelAccount()
        let route = draft.route
        guard [.codex, .claude].contains(route) else { return }
        guard let executable = MeetingProcessingDraft.findExecutable(draft.executable.isEmpty ? route.rawValue : draft.executable) else {
            account = .missing; return
        }
        draft.executable = executable
        let request = accountRequest, process = MeetingAccountProcess()
        accountProcess = process; account = .checking; signingIn = login; message = ""
        accountTask = Task { [weak self] in
            do {
                let result = try await process.run(executable: executable, arguments: MeetingAccountProcess.arguments(route, login: login), timeout: login ? 300 : 15) { [weak self] output in
                    guard let self, self.accountRequest == request, login else { return false }
                    self.loginURL = MeetingAccountProcess.loginURL(in: output)
                    return false
                }
                try Task.checkCancellation()
                guard let self, self.accountRequest == request else { return }
                self.signingIn = false; self.loginURL = nil; self.loginCode = ""
                if login {
                    guard result.code == 0 else {
                        self.account = .failed; self.message = "Вход не завершён. Попробуй ещё раз."; self.accountProcess = nil
                        return
                    }
                    // A successful browser command alone does not prove subscription auth.
                    let status = MeetingAccountProcess(); self.accountProcess = status
                    let verified = try await status.run(executable: executable, arguments: MeetingAccountProcess.arguments(route, login: false), timeout: 15)
                    try Task.checkCancellation()
                    guard self.accountRequest == request else { return }
                    self.account = .parse(route: route, code: verified.code, output: verified.output)
                    if self.account == .signedIn, activateAfterLogin { self.useAccount() }
                } else { self.account = .parse(route: route, code: result.code, output: result.output) }
            } catch is CancellationError { return }
            catch {
                guard let self, self.accountRequest == request else { return }
                self.account = .failed; self.message = "Не удалось завершить подключение. Повтори вход или проверь программу в дополнительных настройках."
            }
            guard let self, self.accountRequest == request else { return }
            self.signingIn = false; self.loginURL = nil; self.loginCode = ""; self.accountProcess = nil
        }
    }
    func submitLoginCode() {
        do { try accountProcess?.submit(code: loginCode.trimmingCharacters(in: .whitespacesAndNewlines)); loginCode = "" }
        catch { message = "Не удалось передать код входа. Попробуй войти ещё раз." }
    }
    var accountInstallURL: URL {
        URL(string: draft.route == .claude ? "https://code.claude.com/docs/en/setup" : "https://developers.openai.com/codex/cli")!
    }
    func chooseASR() {
        let panel = NSOpenPanel(); panel.title = L10n.text("Локальная модель Whisper (.bin)"); panel.canChooseDirectories = false
        panel.begin { [weak self] result in
            guard result == .OK, let file = panel.url, let self else { return }
            self.asrModel = file.path; self.defaults.set(file.path, forKey: "VOICE_LAB_ASR_MODEL")
        }
    }
    func chooseExecutable() {
        let panel = NSOpenPanel(); panel.title = L10n.text("Исполняемый файл CLI"); panel.canChooseDirectories = false
        panel.begin { [weak self] result in
            guard result == .OK, let file = panel.url, let self else { return }
            self.draft.executable = file.path
        }
    }
    func openFolder(_ folder: URL = SessionRecording.root) {
        do {
            try SessionRecording.prepareRoot(folder)
            if !NSWorkspace.shared.open(folder) { throw CallError("Не удалось открыть папку в Finder.") }
        } catch { message = Wire.redactSecrets(error.localizedDescription) }
    }
    func chooseRecording(hq: TranscriptHQ) {
        let panel = NSOpenPanel(); panel.title = L10n.text("Обработать аудио или папку встречи")
        panel.prompt = L10n.text("Обработать"); panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.begin { [weak self] result in
            guard result == .OK, let file = panel.url, let self else { return }
            self.importRecording(file, hq: hq)
        }
    }
    func importRecording(_ file: URL, hq: TranscriptHQ, root: URL = SessionRecording.root) {
        guard !importing else { return }
        importing = true; message = "Импортирую запись…"
        Task {
            do {
                let recording = try await Task.detached(priority: .utility) { try MeetingRecordingImport.prepare(file, root: root) }.value
                message = ""; importing = false
                _ = hq.processManually(recording)
            } catch { importing = false; message = Wire.redactSecrets(error.localizedDescription) }
        }
    }
}

struct MeetingRecordingControls: View {
    @ObservedObject var vm: Interpreter
    @ObservedObject var settings: MeetingProcessingController
    @ObservedObject var hq: TranscriptHQ
    let open: (PreferencesPage) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VoiceSettingSwitch(title: "Автозапись звонков", icon: "mic", value: Binding(get: { vm.recordingEnabled }, set: vm.setRecordingEnabled))
            Text(L10n.text(vm.recordingState)).modifier(VoiceSettingNote()).textSelection(.enabled)
            VoiceSettingSwitch(title: "Обрабатывать после записи", icon: "sparkles", value: $settings.automatically)
            SettingsRow(title: "Срок хранения", icon: "clock.arrow.circlepath", value: settings.retention.title) {
                open(.recordingRetention)
            }
            SettingsRow(title: "Голосовое или видео…", icon: "square.and.arrow.down") { FileDropController.shared.chooseFile(hq: hq) { open(FileDropController.shared.kind == .video ? .videoFile : .voiceFile) } }
            SettingsRow(title: "Разбор звонков", icon: "clock.arrow.circlepath") { open(.coaching) }
            SettingsRow(title: "Открыть папку записей", icon: "folder") { settings.openFolder() }
            if let job = hq.latest, hq.canProcess(job.id) || hq.canRetry(job.id) || hq.canReprocess(job.id) {
                HStack {
                    if hq.canProcess(job.id) { Button(L10n.text("Обработать")) { if job.isFile || !settings.requiresConsent || vm.presentAutomaticCallConsent() { _ = hq.process(job.id) } } }
                    if hq.canRetry(job.id) { Button(L10n.text("Повторить")) { if job.isFile || !settings.requiresConsent || vm.presentAutomaticCallConsent() { _ = hq.retry(job.id) } } }
                    if hq.canReprocess(job.id) { Button(L10n.text("Обработать снова")) { if job.isFile || !settings.requiresConsent || vm.presentAutomaticCallConsent() { _ = hq.reprocess(job.id) } } }
                }.buttonStyle(SettingsGlassAction()).padding(6)
            }
            if !settings.message.isEmpty { Text(L10n.text(settings.message)).modifier(VoiceSettingNote()).textSelection(.enabled) }
        }.padding(.horizontal, 6)
    }
}

struct MeetingRecordingRetentionControls: View {
    @ObservedObject var settings: MeetingProcessingController
    let back: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(RecordingRetention.allCases) { policy in
                VoiceSettingChoice(title: policy.title, selected: settings.retention == policy) {
                    settings.retention = policy
                    back()
                }
            }
            Text(L10n.text(settings.retention == .forever
                ? "Автоудаление выключено. Записи сохраняются, пока ты не удалишь их сам."
                : "После выбранного срока папка встречи переносится в Корзину при начале новой записи.")).modifier(VoiceSettingNote())
        }.padding(.horizontal, 6)
    }
}

struct MeetingLLMControls: View {
    @ObservedObject var settings: MeetingProcessingController
    let open: (PreferencesPage) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "Подключить ChatGPT", icon: "bubble.left", value: "По подписке", stacked: true) { connect(.codex) }
            SettingsRow(title: "Подключить Claude", icon: "sparkles", value: "По подписке", stacked: true) { connect(.claude) }
            SettingsRow(title: "Ввести API-ключ", icon: "key", value: "Выбрать провайдера", stacked: true) { connect(.api) }
            Divider().padding(.vertical, 4)
            if let route = settings.savedRoute {
                Text(L10n.text("Выбрано: ") + (route == .codex ? "ChatGPT" : route.shortTitle)).modifier(VoiceSettingNote())
            }
            SettingsRow(title: "Модель", icon: "cube", value: settings.activeModel.isEmpty ? L10n.text("По умолчанию") : settings.activeModel, stacked: true, translateValue: false) { settings.selectActive(); open(.meetingModel) }
            SettingsRow(title: "Дополнительно", icon: "slider.horizontal.3", value: "Локально и вручную", stacked: true) { open(.meetingAdvanced) }
        }.padding(.horizontal, 6)
    }
    private func connect(_ route: MeetingProcessingRoute) {
        settings.select(route, persist: false); open(.meetingConnection)
    }
}

struct MeetingModelControls: View {
    @ObservedObject var settings: MeetingProcessingController
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if settings.draft.route.isCLI {
                VoiceSettingChoice(title: "По умолчанию", selected: settings.draft.model.isEmpty) { settings.draft.model = ""; settings.save() }
            }
            if settings.loadingModels { ProgressView().controlSize(.small).padding(8) }
            ForEach(settings.models) { model in
                VoiceSettingChoice(title: model.title, selected: settings.draft.model == model.id) {
                    settings.draft.model = model.id; settings.save()
                }
            }
            Button(L10n.text("Обновить список")) { settings.refreshModels() }.buttonStyle(SettingsGlassAction()).disabled(settings.loadingModels).padding(8)
            if !settings.modelMessage.isEmpty { Text(L10n.text(settings.modelMessage)).modifier(VoiceSettingNote()) }
            if !settings.message.isEmpty { Text(L10n.text(settings.message)).modifier(VoiceSettingNote()) }
        }.padding(6).task { settings.refreshModels() }.onDisappear { settings.cancelModels() }
    }
}

struct MeetingConnectionControls: View {
    @ObservedObject var settings: MeetingProcessingController
    var open: (PreferencesPage) -> Void = { _ in }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if [.codex, .claude].contains(settings.draft.route) {
                Text(settings.draft.route == .codex ? "ChatGPT" : "Claude").font(SettingsPanelStyle.titleFont).padding(.horizontal, 8)
                Text(L10n.text(settings.account.title)).modifier(VoiceSettingNote()).accessibilityIdentifier("meeting.account.status")
                if settings.account == .checking {
                    ProgressView().controlSize(.small)
                    if settings.signingIn {
                        Text(L10n.text("Заверши вход в браузере. Эта страница обновится автоматически.")).modifier(VoiceSettingNote())
                        if let url = settings.loginURL {
                            Button(L10n.text("Открыть страницу входа")) { NSWorkspace.shared.open(url) }
                        }
                        if settings.draft.route == .claude {
                            SecureField(L10n.text("Код из браузера, если запрошен"), text: $settings.loginCode).textFieldStyle(.roundedBorder)
                            Button(L10n.text("Передать код"), action: settings.submitLoginCode).disabled(settings.loginCode.isEmpty)
                        }
                    }
                    Button(L10n.text("Отменить вход")) { settings.cancelAccount() }
                } else if settings.account == .signedIn {
                    Button(L10n.text("Использовать аккаунт"), action: settings.useAccount)
                } else if settings.account == .missing {
                    Button(L10n.text("Установить программу…")) { NSWorkspace.shared.open(settings.accountInstallURL) }
                } else {
                    Button(L10n.text("Войти через браузер")) { settings.checkAccount(login: true) }
                }
                if settings.account != .checking {
                    Button(L10n.text("Проверить вход")) { settings.checkAccount() }
                }
                Text(L10n.text("Вход по подписке через ") + (settings.draft.route == .codex ? "Codex." : "Claude Code.")).modifier(VoiceSettingNote())
            } else if settings.draft.route == .api {
                Picker(L10n.text("Провайдер"), selection: Binding(get: { settings.apiPreset }, set: settings.selectAPI)) {
                    Text("OpenAI").tag("openai"); Text("OpenRouter").tag("openrouter"); Text(L10n.text("Совместимый API")).tag("custom")
                }.font(SettingsPanelStyle.bodyFont)
                if settings.apiPreset == "custom" {
                    TextField(L10n.text("Название провайдера"), text: $settings.draft.provider).textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text("Провайдер"))
                    TextField("https://…/v1", text: $settings.draft.endpoint).textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text("Адрес сервера"))
                }
                SecureField(L10n.text("API-ключ"), text: $settings.key).textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text("Ключ API обработки"))
                Button(L10n.text("Получить модели")) { settings.refreshModels() }.disabled(settings.loadingModels)
                if settings.loadingModels { ProgressView().controlSize(.small) }
                if !settings.models.isEmpty {
                    Picker(L10n.text("Модель"), selection: $settings.draft.model) {
                        Text(L10n.text("Выбери модель")).tag("")
                        if !settings.draft.model.isEmpty && !settings.models.contains(where: { $0.id == settings.draft.model }) { Text(settings.draft.model).tag(settings.draft.model) }
                        ForEach(settings.models) { Text($0.title).tag($0.id) }
                    }.font(SettingsPanelStyle.bodyFont).accessibilityLabel(L10n.text("Модель обработки"))
                }
                if !settings.modelMessage.isEmpty { Text(L10n.text(settings.modelMessage)).modifier(VoiceSettingNote()) }
                Button(L10n.text("Подключить"), action: settings.connectAPI).disabled(settings.draft.model.isEmpty)
                Text(L10n.text("Ключ хранится в Связке ключей macOS. Список моделей не запускает генерацию.")).modifier(VoiceSettingNote())
            } else { MeetingConnectionEditor(settings: settings) }
            if [.codex, .claude, .api].contains(settings.draft.route) {
                SettingsRow(title: "Дополнительно", icon: "slider.horizontal.3") { open(.meetingAdvanced) }
                if !settings.message.isEmpty { Text(L10n.text(settings.message)).modifier(VoiceSettingNote()).textSelection(.enabled) }
            }
        }.buttonStyle(SettingsGlassAction()).padding(8)
            .task { if [.codex, .claude].contains(settings.draft.route) { settings.checkAccount() } }
            .onDisappear { settings.cancelAccount(); settings.cancelModels() }
    }
}

struct MeetingAdvancedControls: View {
    @ObservedObject var settings: MeetingProcessingController
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(MeetingProcessingRoute.allCases) { route in
                VoiceSettingChoice(title: route.shortTitle, selected: settings.draft.route == route) { settings.select(route, persist: false) }
            }
            Divider().padding(.vertical, 4)
            MeetingConnectionEditor(settings: settings)
        }.padding(6)
    }
}

/// Manual overrides stay available, including existing custom command profiles.
struct MeetingConnectionEditor: View {
    @ObservedObject var settings: MeetingProcessingController
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            field("Модель · пусто — по умолчанию CLI", text: $settings.draft.model)
            if settings.draft.route == .api || settings.draft.route == .command { field("Провайдер", text: $settings.draft.provider) }
            if settings.draft.route == .command {
                field("Команда · JSON-массив аргументов", text: $settings.draft.commandJSON)
                VoiceSettingSwitch(title: "Ответ из {output_file}", icon: "doc", value: $settings.draft.fileOutput)
                Text(L10n.text("Запрос передаётся через stdin. Команда запускается без shell.")).modifier(VoiceSettingNote())
            } else if settings.draft.route.isCLI {
                field("Исполняемый файл", text: $settings.draft.executable)
                HStack {
                    Button(L10n.text("Выбрать CLI…"), action: settings.chooseExecutable)
                    Button(L10n.text("Найти")) { settings.draft.executable = MeetingProcessingDraft.findExecutable(settings.draft.route.rawValue) ?? "" }
                }.buttonStyle(SettingsGlassAction())
            } else {
                field("Адрес сервера", text: $settings.draft.endpoint)
                if settings.draft.route == .api {
                    SecureField(L10n.text("Ключ · пусто — сохранённый"), text: $settings.key).textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text("Ключ API обработки"))
                }
            }
            Button(L10n.text("Сохранить")) { settings.save() }.buttonStyle(SettingsGlassAction())
            if !settings.message.isEmpty { Text(L10n.text(settings.message)).modifier(VoiceSettingNote()).textSelection(.enabled) }
        }.padding(8)
    }
    private func field(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text(title)).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
            TextField("", text: text).textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text(title))
        }
    }
}

struct MeetingTranscriptionControls: View {
    @ObservedObject var settings: MeetingProcessingController
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text(L10n.text("Язык записи")).accessibilityHidden(true)
                    Picker(L10n.text("Язык записи"), selection: $settings.language) {
                        Text(L10n.text("Автоматически")).tag("auto")
                        Text(L10n.languageName("ru", russian: "Русский")).tag("ru")
                        Text(L10n.languageName("en", russian: "Английский")).tag("en")
                    }.labelsHidden().frame(maxWidth: .infinity)
                }
                GridRow {
                    Text(L10n.text("Участников")).accessibilityHidden(true)
                    Picker(L10n.text("Участников"), selection: $settings.speakers) {
                        Text(L10n.text("Автоматически")).tag(0)
                        ForEach(1...8, id: \.self) { Text(String($0)).tag($0) }
                    }.labelsHidden().frame(maxWidth: .infinity)
                }
            }.font(SettingsPanelStyle.bodyFont).padding(.horizontal, 8)
            if !settings.message.isEmpty { Text(L10n.text(settings.message)).modifier(VoiceSettingNote()).textSelection(.enabled) }
            Text(L10n.text("Звонки распознаёт Whisper. Разделение голосов выбирается в «Записи встреч». Модель обработки текста делает только учебный разбор сохранённых переводов. Исходная запись и транскрипт сохраняются без изменений.")).modifier(VoiceSettingNote())
        }.padding(8)
    }
}
