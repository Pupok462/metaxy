import AppKit
import SwiftUI

@MainActor
struct ProviderTaskRows: View {
    @ObservedObject var vm: Interpreter
    let open: (PreferencesPage) -> Void
    @StateObject private var store: ModelConnectionsStore
    init(vm: Interpreter, open: @escaping (PreferencesPage) -> Void) {
        self.vm = vm; self.open = open
        _store = StateObject(wrappedValue: ModelConnectionsStore(defaults: vm.meetingProcessing.defaults))
    }
    var body: some View {
        VStack(spacing: 0) {
            ForEach(ModelTask.main, id: \.self) { task in
                SettingsRow(title: task.title, icon: task.icon, value: summary(task), stacked: true, translateValue: false) { open(task.page) }
                    .accessibilityIdentifier("connections.task." + task.rawValue)
            }
        }
    }
    private func summary(_ task: ModelTask) -> String {
        if task == .speech { return L10n.text(vm.translationModelSummary) }
        if task == .captions { return vm.captionRecognizer.map { L10n.text($0.chooserName) } ?? L10n.text("Из модели перевода") }
        if let binding = task.binding, let record = store.connection(for: binding) {
            return record.localizedName() + (record.adapter == .appleSpeech || record.model.isEmpty ? "" : " · " + record.model)
        }
        if task == .text { return vm.meetingProcessing.savedRoute.map { L10n.text($0.shortTitle) + " · " + vm.meetingProcessing.activeModel } ?? L10n.text("Не настроено") }
        return L10n.text("Не назначено")
    }
}

@MainActor
struct ProviderCenterControls: View {
    @Environment(\.firstLaunchTarget) private var firstLaunchTarget
    @Environment(\.firstLaunchNavigation) private var firstLaunchNavigation
    @ObservedObject var vm: Interpreter
    @ObservedObject var pages: PreferencesNavigation
    @ObservedObject var processing: MeetingProcessingController
    @StateObject private var store: ModelConnectionsStore
    let screen: ModelSettingsPage
    @State private var selected: UUID?
    @State private var message = ""

    init(vm: Interpreter, pages: PreferencesNavigation, screen: ModelSettingsPage) {
        self.vm = vm; self.pages = pages; self.screen = screen; processing = vm.meetingProcessing
        _store = StateObject(wrappedValue: ModelConnectionsStore(defaults: vm.meetingProcessing.defaults))
        if case .task(let task) = screen, let binding = task.binding {
            _selected = State(initialValue: (try? ModelConnectionsStore.read(defaults: vm.meetingProcessing.defaults))?.bindings[binding])
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            contents
            if !store.error.isEmpty { note(store.error).foregroundStyle(StudioGlassPalette.warning) }
            if !message.isEmpty { note(message).accessibilityIdentifier("provider.center.message") }
        }.padding(.horizontal, 6).accessibilityIdentifier("provider.center")
    }
    @ViewBuilder private var contents: some View {
        switch screen {
        case .overview: overview
        case .types(let task): types(task)
        case .kind(let kind, let task): kindChoices(kind, task: task)
        case .service(let provider, let task): serviceChoices(provider, task: task)
        case .task(let task): taskChoices(task)
        case .editor(let record, let task, let select):
            ProviderConnectionEditor(record: record, store: store, processing: processing, automaticLocale: vm.target,
                assignment: select ? task?.binding : nil, done: pages.back, saved: { saved in
                    if select, let task { pages.finishConnection(for: task) }
                    else if select { pages.replace(.connectionFlow(.saved(saved))) }
                    else { pages.back() }
                }).id(record.id)
        case .provider(let page, let task):
            ModelProviderPanel(vm: vm, page: page, navigate: { next in
                if let next { pages.open(.connectionFlow(.provider(next, task))) }
                else if let task { pages.finishConnection(for: task) }
                else { pages.returnTo(.models) }
            }, embedded: true).id(page)
        case .saved(let record): saved(record)
        case .direction(let direction): voiceChoices(.speech, direction: direction)
        }
    }
    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            ProviderTaskRows(vm: vm, open: pages.open).disabled(vm.firstLaunchSetupActive)
            Divider().padding(.horizontal, 8).padding(.vertical, 4)
            let guided = firstLaunchTarget == .modelConnections
            SettingsRow(title: "Добавить подключение", icon: "plus.circle", guided: guided) {
                if vm.firstLaunchSetupActive {
                    if guided { firstLaunchNavigation(.keys) }
                } else { pages.open(.connectionFlow(.types(nil))) }
            }.firstLaunchAnchor("models.connections")
                .disabled(vm.firstLaunchSetupActive && !guided)
        }
    }
    private func types(_ task: ModelTask?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let task { note("Подключение для задачи «" + task.title + "»") }
            ForEach(ModelConnectionKind.allCases.filter { $0.supports(task) }, id: \.self) { kind in
                SettingsRow(title: kind.title, icon: kind.icon, value: kind.subtitle, stacked: true) {
                    pages.open(.connectionFlow(.kind(kind, task)))
                }.disabled(vm.firstLaunchSetupActive)
            }
            if task == nil { note("Сохранённые подключения находятся внутри своего типа. Их также можно изменить шестерёнкой рядом с моделью в задаче.") }
        }
    }
    private func kindChoices(_ kind: ModelConnectionKind, task: ModelTask?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if kind == .cloud {
                ForEach(task == .speech || task == .captions ? task!.providers : task == nil ? Connection.allCases : [.openAI]) { provider in
                    let configured = provider.slots.contains { !vm[keyPath: $0.field].isEmpty }
                    SettingsRow(title: provider.rawValue, icon: provider.providerIcon, value: configured ? "Ключ добавлен" : "Подключить") {
                        pages.open(.connectionFlow(.service(provider, task)))
                    }
                }
            } else {
                let records = task == nil ? store.document.connections.filter { ModelConnectionKind.owning($0) == kind } : []
                if !records.isEmpty {
                    sectionLabel("Мои подключения")
                    ForEach(records) { record in
                        SettingsRow(title: record.localizedName(), icon: "slider.horizontal.3", value: record.model.isEmpty ? L10n.text(record.adapter.title) : record.model, stacked: true, translateTitle: false, translateValue: false) {
                            pages.open(.connectionFlow(.editor(record, nil)))
                        }
                    }
                    Divider().padding(.vertical, 5)
                }
                sectionLabel("Новое подключение")
                ForEach(kind.adapters(for: task)) { adapter in
                    SettingsRow(title: adapter.title, icon: "plus.circle") { add(adapter, kind: kind, task: task) }
                }
            }
        }
    }
    private func serviceChoices(_ provider: Connection, task: ModelTask?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if task == nil || task == .speech || task == .captions {
                SettingsRow(title: "Речь и субтитры звонка", icon: "waveform", value: provider.slots.contains { !vm[keyPath: $0.field].isEmpty } ? "Изменить подключение" : "Добавить API-ключ", stacked: true) {
                    pages.open(.connectionFlow(.provider(vm.providerDestination(provider), task)))
                }
            }
            if provider == .openAI, task != .speech && task != .captions {
                ForEach(store.document.connections.filter { $0.service == provider.rawValue && (task?.accepts($0.adapter) ?? true) }) { record in
                    SettingsRow(title: record.localizedName(), icon: "slider.horizontal.3", value: record.model, stacked: true, translateTitle: false, translateValue: false) { pages.open(.connectionFlow(.editor(record, nil))) }
                }
                ForEach(ModelConnectionKind.cloud.adapters(for: task)) { adapter in
                    SettingsRow(title: adapter == .openAITranscription ? "Распознавание записей" : "Обработка текста", icon: "plus.circle") {
                        add(adapter, kind: .cloud, task: task, service: provider.rawValue)
                    }
                }
            } else if task != nil && task != .speech && task != .captions {
                note("Для этой задачи используй совместимый API сервиса.")
                SettingsRow(title: ModelConnectionKind.api.title, icon: "network") { pages.open(.connectionFlow(.kind(.api, task))) }
            }
        }
    }
    private func add(_ adapter: ModelConnectionAdapter, kind: ModelConnectionKind, task: ModelTask?, service: String? = nil) {
        var record = ModelConnectionRecord(adapter: adapter)
        record.setupKind = kind.rawValue; record.service = service
        if let service { record.name = service + (adapter.stt != nil ? " · Распознавание" : " · Текст") }
        pages.open(.connectionFlow(.editor(record, task, selectOnSave: true)))
    }
    @ViewBuilder private func taskChoices(_ task: ModelTask) -> some View {
        if task == .speech || task == .captions { voiceChoices(task) }
        else {
            VStack(alignment: .leading, spacing: 3) {
                let records = store.document.connections.filter { task.accepts($0.adapter) }
                if records.isEmpty { note("Подключи модель для этой задачи.") }
                if task != .text {
                    VoiceSettingChoice(title: task == .diarization ? "Отключено" : "Не назначено", selected: selected == nil) { selected = nil }
                }
                ForEach(records) { record in
                    HStack(spacing: 2) {
                        Button { selected = record.id } label: {
                            HStack(spacing: 9) {
                                OrbSelectionMark(selected: selected == record.id)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: record.localizedName()).font(SettingsPanelStyle.bodyFont).lineLimit(1)
                                    Text(record.model.isEmpty || record.adapter == .appleSpeech ? L10n.text(record.adapter.title) : record.model)
                                        .font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }.padding(.horizontal, 8).frame(minHeight: SettingsPanelStyle.stackedRow).contentShape(Rectangle())
                        }.buttonStyle(.plain).uiSmokeTarget(record.name)
                            .accessibilityAddTraits(selected == record.id ? .isSelected : [])
                        editButton(record.localizedName()) { pages.open(.connectionFlow(.editor(record, nil))) }
                    }
                }
                Divider().padding(.vertical, 4)
                SettingsRow(title: "Подключить новую", icon: "plus.circle") { pages.open(.connectionFlow(.types(task))) }
                if task == .meetings {
                    Divider().padding(.vertical, 4)
                    SettingsRow(title: "Язык и участники встречи", icon: "person.2") { pages.open(.meetingTranscription) }
                    SettingsRow(title: "Разделение голосов", icon: "person.2.wave.2", value: store.connection(for: DiarizationConfiguration.task)?.localizedName() ?? L10n.text("Отключено"), stacked: true, translateValue: false) { pages.open(ModelTask.diarization.page) }
                }
                HStack {
                    Spacer()
                    Button(L10n.text("Применить")) { apply(task) }.accessibilityIdentifier("provider.task.apply").uiSmokeTarget("Применить")
                }.buttonStyle(SettingsGlassAction()).padding(6)
                note(task == .text ? "Обрабатываются текст встречи и инструкции. Изменения применяются к следующей операции." : "Изменения применяются к следующей операции.")
            }
        }
    }
    private func voiceChoices(_ task: ModelTask, direction: Direction? = nil) -> some View {
        let captions = task == .captions
        let choices = captions ? SelectableModel.choices(for: .captionTranscription).filter { vm.credentialReady($0.engine) } : ModelChooser.availableModels(vm)
        return VStack(alignment: .leading, spacing: 2) {
            if captions {
                VoiceSettingChoice(title: "Из модели перевода", selected: vm.captionRecognizer == nil) { vm.captionRecognizer = nil }
                    .disabled(vm.active || vm.diagnosticActivityInProgress)
            }
            if choices.isEmpty { note("Пока нет подключённых моделей. Добавь подключение ниже.") }
            ForEach(choices) { model in
                HStack(spacing: 2) {
                    VoiceSettingChoice(title: model.name, selected: captions ? vm.captionRecognizer == model.engine : direction == .incoming ? vm.inEngine == model.engine : direction == .outgoing ? vm.outEngine == model.engine : vm.inEngine == model.engine && (!vm.duplex || vm.outEngine == model.engine)) {
                        if captions { vm.captionRecognizer = model.engine }
                        else if let direction { vm.selectModel(model.engine, direction: direction) }
                        else { vm.selectTranslationModel(model.engine) }
                    }.disabled(captions ? vm.active || vm.diagnosticActivityInProgress : vm.switchingModels || vm.translationPaused || vm.diagnosticActivityInProgress)
                    editButton(model.name) { pages.open(.connectionFlow(.provider(.actions(model.engine), task))) }
                }
            }
            Divider().padding(.vertical, 4)
            SettingsRow(title: "Подключить новую", icon: "plus.circle") { pages.open(.connectionFlow(.types(task))) }
            if task == .speech && direction == nil {
                SettingsRow(title: "По направлениям", icon: "arrow.left.arrow.right", value: vm.duplex && vm.inEngine != vm.outEngine ? "Разные модели" : "Одна модель") { pages.open(.directions) }
            }
            if vm.switchingModels { ProgressView().controlSize(.small) }
            if !vm.modelSwitchStatus.isEmpty { note(vm.modelSwitchStatus) }
        }
    }
    private func apply(_ task: ModelTask) {
        do {
            guard let binding = task.binding else { return }
            if task == .text {
                guard let selected else { throw CallError("Выбери подключение для обработки текста.") }
                try store.assignText(selected) { try processing.activateModelConnection($0) }
            } else { try store.assign(selected, to: binding) }
            pages.back()
        } catch { message = Wire.redactSecrets(error.localizedDescription) }
    }
    private func saved(_ record: ModelConnectionRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label { Text(verbatim: record.localizedName()) } icon: { Image(systemName: "checkmark.circle") }
                .font(SettingsPanelStyle.bodyFont).padding(8)
            note("Подключение сохранено. Выбери, где его использовать.")
            ForEach(ModelTask.allCases.filter { $0.accepts(record.adapter) }, id: \.self) { task in
                SettingsRow(title: task.title, icon: task.icon) {
                    do {
                        if task == .text { try store.assignText(record.id) { try processing.activateModelConnection($0) } }
                        else if let binding = task.binding { try store.assign(record.id, to: binding) }
                        pages.returnTo(task.page)
                    } catch { message = Wire.redactSecrets(error.localizedDescription) }
                }
            }
            Button(L10n.text("Готово")) { pages.returnTo(.models) }.buttonStyle(SettingsGlassAction()).padding(8)
        }
    }
    private func editButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "gearshape").font(.system(size: 12)).frame(width: 30, height: 30).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(L10n.format("Изменить подключение {0}", name))
            .uiSmokeTarget("Изменить подключение " + name).help(L10n.text("Изменить подключение"))
    }
    private func sectionLabel(_ value: String) -> some View { Text(L10n.text(value)).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary).padding(8) }
    private func note(_ value: String) -> some View { Text(L10n.text(value)).modifier(VoiceSettingNote()).fixedSize(horizontal: false, vertical: true) }
}

@MainActor struct ProviderConnectionEditor: View {
    @State var record: ModelConnectionRecord
    @ObservedObject var store: ModelConnectionsStore
    @ObservedObject var processing: MeetingProcessingController
    let automaticLocale: String
    var assignment: String? = nil
    let done: () -> Void
    var saved: (ModelConnectionRecord) -> Void = { _ in }
    @State private var key = ""
    @State private var arguments = ""
    @State private var message = ""
    @State private var models: [MeetingModelOption] = []
    @State private var loading = false
    @State private var requestID = UUID()
    @State private var catalogTask: Task<Void, Never>?
    @State private var deleting = false
    private var existing: Bool { store.document.connections.contains { $0.id == record.id } }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.text(record.adapter.title)).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                    field("Название", text: Binding(get: { record.localizedName() }, set: { record.name = $0 }))
                    if record.adapter.isHTTP { field("Базовый URL", text: $record.endpoint) }
                    if ![.appleSpeech, .sherpaONNX].contains(record.adapter) { field("Модель / ID", text: $record.model) }
                    if record.adapter == .sherpaONNX {
                        Text(L10n.text("pyannote 3.0 + speaker embedding · встроены в приложение")).font(SettingsPanelStyle.detailFont)
                        field("Segmentation · ONNX", text: Binding(get: { record.segmentationModel ?? "" }, set: { record.segmentationModel = $0 }))
                        Button(L10n.text("Выбрать segmentation…")) { chooseDiarizationModel(segmentation: true) }
                        field("Speaker embedding · ONNX", text: Binding(get: { record.embeddingModel ?? "" }, set: { record.embeddingModel = $0 }))
                        Button(L10n.text("Выбрать embedding…")) { chooseDiarizationModel(segmentation: false) }
                        Text(L10n.text("Пустые поля используют встроенные модели. Другие файлы должны быть совместимы с sherpa-onnx: pyannote segmentation и speaker embedding. Для иной архитектуры выбери свою команду.")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                    }
                    if record.adapter == .whisperCLI { Button(L10n.text("Выбрать файл модели…")) { chooseModelFile() } }
                    if record.adapter.stt != nil {
                        field("Мой язык · auto или ru-RU", text: $record.locale)
                        Text(L10n.text("auto — язык моей речи в приложении")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                        field("Язык собеседника · en-US", text: $record.incomingLocale)
                    }
                    if record.adapter == .appleSpeech {
                        Text(L10n.text("Модель выбирает macOS. Аудио обрабатывается на устройстве; язык нужно подготовить заранее.")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                        Button(L10n.text("Подготовить мой язык")) { prepareLocale(record.locale) }.disabled(loading)
                        Button(L10n.text("Подготовить язык собеседника")) { prepareLocale(record.incomingLocale) }.disabled(loading)
                    }
                    if record.adapter.isHTTP {
                        SecureField(L10n.text(record.keychainReference == nil ? "API-ключ · если нужен" : "Новый ключ · пусто сохраняет текущий"), text: $key).textFieldStyle(.roundedBorder)
                        Text(L10n.text(record.keychainReference == nil ? "Ключ ещё не сохранён" : "Ключ сохранён отдельно в Keychain")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                    }
                    if record.adapter.isCommand || record.adapter == .whisperCLI {
                        field(record.adapter == .whisperCLI ? "Программа · пусто для встроенной Whisper" : "Исполняемый файл", text: $record.executable)
                        Button(L10n.text("Выбрать программу…")) { chooseExecutable() }
                        if [.sttCommand, .diarizationCommand, .textCommand].contains(record.adapter) || (record.adapter == .whisperCLI && !record.executable.isEmpty) {
                            Text(L10n.text("Аргументы · JSON-массив строк")).font(SettingsPanelStyle.detailFont)
                            TextEditor(text: $arguments).font(.system(size: 11, design: .monospaced)).frame(height: 68).border(.secondary.opacity(0.3))
                            Text(L10n.text(record.adapter == .diarizationCommand ? "{audio_file}, {model}, {speakers}, {output_file}; JSON: {\"segments\":[{\"start\":0,\"end\":1,\"speaker\":\"voice-1\"}]}" : record.adapter.stt != nil ? "{audio_file}, {model}, {locale}, {output_file}; ответ — JSON с text или segments." : "Текст поступает в stdin, ответ — в stdout. Модель: {model}."))
                                .font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                            if record.adapter == .textCommand {
                                Toggle(L10n.text("Ответ из {output_file}"), isOn: Binding(get: { record.fileOutput ?? false }, set: { record.fileOutput = $0 })).toggleStyle(.checkbox)
                            }
                        }
                        Toggle(L10n.text("Доверяю выбранной программе"), isOn: $record.executableTrusted).toggleStyle(.checkbox)
                    }
                    if record.adapter.isHTTP || record.adapter.isCommand {
                        Toggle(L10n.text("Разрешить передачу данных сервису"), isOn: $record.cloudAllowed).toggleStyle(.checkbox)
                    }
                    if [.codex, .claude].contains(record.adapter) { accountControls }
                    HStack {
                        Text(L10n.text("Ожидание, сек.")).font(SettingsPanelStyle.detailFont)
                        TextField("300", value: $record.timeoutSeconds, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                    }
                    if record.adapter.isHTTP || [.codex, .claude].contains(record.adapter) {
                        Button(L10n.text("Получить список моделей")) { refreshModels() }.disabled(loading)
                        ForEach(models) { model in
                            Button { record.model = model.id } label: {
                                HStack { Text(model.title).lineLimit(2); Spacer(); if record.model == model.id { Image(systemName: "checkmark") } }
                            }.buttonStyle(.plain)
                        }
                    }
                    if loading { ProgressView().controlSize(.small) }
                    if !message.isEmpty { Text(L10n.text(message)).font(SettingsPanelStyle.detailFont).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                    if existing {
                        Divider()
                        if deleting {
                            Text(L10n.text("Задачи этого подключения останутся без назначения. Ключ сохранится для уже начатых операций.")).font(SettingsPanelStyle.detailFont)
                            HStack {
                                Button(L10n.text("Отмена")) { deleting = false }
                                Button(L10n.text("Удалить подключение"), role: .destructive) {
                                    do {
                                        if store.document.bindings["meetingProcessing"] == record.id { throw CallError("Сначала выбери другое подключение для обработки текста.") }
                                        try store.remove(record.id); done()
                                    } catch { message = error.localizedDescription }
                                }
                            }
                        } else { Button(L10n.text("Удалить…"), role: .destructive) { deleting = true } }
                    }
                }.padding(.horizontal, 6).padding(.bottom, 8)
            }.frame(height: 260)
            HStack {
                Button(L10n.text("Отмена"), action: done)
                Spacer()
                Button(L10n.text(assignment == nil ? "Сохранить" : "Сохранить и выбрать")) { save() }.accessibilityIdentifier("provider.connection.save").uiSmokeTarget(assignment == nil ? "Сохранить" : "Сохранить и выбрать")
            }.buttonStyle(SettingsGlassAction()).padding(6)
        }
        .font(SettingsPanelStyle.fieldFont)
        .onAppear { arguments = String(decoding: (try? JSONEncoder().encode(record.arguments)) ?? Data("[]".utf8), as: UTF8.self); processing.cancelAccount(resetStatus: true) }
        .onChange(of: record.endpoint) { _, _ in cancelCatalog() }
        .onChange(of: record.executable) { _, _ in record.executableTrusted = false; cancelCatalog(); processing.cancelAccount(resetStatus: true) }
        .onChange(of: key) { _, _ in cancelCatalog() }
        .onDisappear { catalogTask?.cancel(); requestID = UUID(); key = ""; processing.cancelAccount() }
    }
    private var accountControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text(processing.account.title)).font(SettingsPanelStyle.detailFont)
            if processing.account == .checking {
                ProgressView().controlSize(.small)
                if let url = processing.loginURL {
                    Button(L10n.text("Открыть страницу входа")) { NSWorkspace.shared.open(url) }
                }
                if record.adapter == .claude, processing.signingIn {
                    SecureField(L10n.text("Код входа"), text: $processing.loginCode).textFieldStyle(.roundedBorder)
                    Button(L10n.text("Отправить код")) { processing.submitLoginCode() }
                }
                Button(L10n.text("Остановить вход")) { processing.cancelAccount() }
            } else {
                HStack {
                    Button(L10n.text("Проверить аккаунт")) { checkAccount(login: false) }
                    Button(L10n.text("Войти…")) { checkAccount(login: true) }
                }
            }
            Text(L10n.text("Вход сохраняет авторизацию CLI. Подключение назначается задаче отдельно после сохранения.")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
        }
    }
    private func checkAccount(login: Bool) {
        guard record.executableTrusted, record.cloudAllowed else {
            message = "Сначала подтверди доверие программе и подключение к сервису."; return
        }
        guard let route = record.adapter.route else { return }
        do { try ModelConnectionsStore.validateCommand(record.executable, [], audio: false) }
        catch { message = error.localizedDescription; return }
        processing.select(route, persist: false); processing.draft.executable = record.executable
        processing.checkAccount(login: login, activateAfterLogin: false)
        message = ""
    }
    private func field(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.text(title)).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
            TextField(L10n.text(title), text: text).textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text(title))
        }
    }
    private func candidate() throws -> ModelConnectionRecord {
        var result = record
        if [.sttCommand, .diarizationCommand, .textCommand].contains(record.adapter) || (record.adapter == .whisperCLI && !record.executable.isEmpty) {
            guard let data = arguments.data(using: .utf8), let args = try? JSONDecoder().decode([String].self, from: data) else { throw CallError("Аргументы должны быть JSON-массивом строк.") }
            result.arguments = args
        }
        return result
    }
    private func save() {
        do {
            let next = try candidate()
            try store.save(next, key: key, assigningTo: assignment, activateText: { try processing.activateModelConnection($0) })
            key = ""
            saved(store.document.connections.first { $0.id == next.id } ?? next)
        } catch { message = Wire.redactSecrets(error.localizedDescription) }
    }
    private func cancelCatalog() { catalogTask?.cancel(); requestID = UUID(); models = []; loading = false }
    private func refreshModels() {
        cancelCatalog()
        do {
            let next = try candidate()
            guard next.cloudAllowed || (next.adapter.isHTTP && (try? ModelConnectionsStore.validateEndpoint(next.endpoint, cloudAllowed: false)) != nil) else {
                throw CallError("Сначала разреши подключение к сервису.")
            }
            if next.adapter.isCommand, !next.executableTrusted { throw CallError("Сначала подтверди доверие программе.") }
            var draft: MeetingProcessingDraft
            if next.adapter == .openAITranscription {
                draft = MeetingProcessingDraft(route: .api); draft.endpoint = next.endpoint
            } else { draft = try next.textDraft() }
            let credential = key.isEmpty ? next.keychainReference.map { KeyStore.loadProvider($0) } ?? "" : key
            let request = requestID; loading = true
            catalogTask = Task {
                do {
                    let options = try await (draft.route.isCLI ? MeetingModelCatalog.cli(draft: draft) : MeetingModelCatalog.http(draft: draft, key: credential))
                    try Task.checkCancellation(); guard requestID == request else { return }
                    models = options; message = "Каталог получен. Доступ к нужной задаче проверится при её выполнении."
                } catch { guard requestID == request else { return }; message = Wire.redactSecrets(error.localizedDescription) }
                if requestID == request { loading = false }
            }
        } catch { message = Wire.redactSecrets(error.localizedDescription) }
    }
    private func chooseExecutable() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        record.executable = url.path; record.executableTrusted = false
    }
    private func chooseModelFile() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { record.model = url.path }
    }
    private func chooseDiarizationModel(segmentation: Bool) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            if segmentation { record.segmentationModel = url.path } else { record.embeddingModel = url.path }
        }
    }
    private func prepareLocale(_ value: String) {
        let locale = value == "auto" ? automaticLocale : value
        loading = true; message = "Подготовка языка…"
        catalogTask = Task {
            do { try await AppleSpeechSTT.prepareLocale(locale); try Task.checkCancellation(); message = "Язык подготовлен. Распознавание проверится при запуске." }
            catch { message = Wire.redactSecrets(error.localizedDescription) }
            loading = false
        }
    }
}
