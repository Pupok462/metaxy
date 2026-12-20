import AppKit
import SwiftUI

@MainActor
struct ProviderTaskRows: View {
    @Environment(\.firstLaunchTarget) private var firstLaunchTarget
    @Environment(\.firstLaunchNavigation) private var firstLaunchNavigation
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
                let guided = task == .speech && firstLaunchTarget == .modelConnections
                SettingsRow(title: task.title, icon: task.icon, value: summary(task), stacked: true, guided: guided, translateValue: false) {
                    if vm.firstLaunchSetupActive {
                        if guided { firstLaunchNavigation(.keys) }
                    } else { open(task.page) }
                }
                .firstLaunchAnchor(task == .speech ? "models.connections" : "models.task." + task.rawValue)
                .disabled(vm.firstLaunchSetupActive && !guided)
                .accessibilityIdentifier("connections.task." + task.rawValue)
            }
        }
    }
    private func summary(_ task: ModelTask) -> String {
        if task == .speech { return L10n.text(ModelChooser.availableModels(vm).isEmpty ? "Не настроено" : vm.translationModelSummary) }
        if task == .captions {
            if let recognizer = vm.captionRecognizer, vm.credentialReady(recognizer) { return L10n.text(recognizer.chooserName) }
            return L10n.text(ModelChooser.availableModels(vm).isEmpty ? "Не настроено" : "Из модели перевода")
        }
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
    @State private var message = ""

    init(vm: Interpreter, pages: PreferencesNavigation, screen: ModelSettingsPage) {
        self.vm = vm; self.pages = pages; self.screen = screen; processing = vm.meetingProcessing
        _store = StateObject(wrappedValue: ModelConnectionsStore(defaults: vm.meetingProcessing.defaults))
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
        ProviderTaskRows(vm: vm, open: pages.open)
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
                        if task == .speech || task == .captions {
                            pages.open(.connectionFlow(.provider(.key(provider.slots[0], nil), task)))
                        } else if let task, ModelConnectionKind.cloud.adapters(for: task).count == 1,
                                  let adapter = ModelConnectionKind.cloud.adapters(for: task).first {
                            add(adapter, kind: .cloud, task: task, service: provider.rawValue)
                        } else { pages.open(.connectionFlow(.service(provider, task))) }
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
        else if let binding = task.binding {
            VStack(alignment: .leading, spacing: 3) {
                let records = store.document.connections.filter { task.accepts($0.adapter) }
                let selected = store.document.bindings[binding]
                if records.isEmpty { ModelConnectionsEmptyState() }
                ForEach(records) { record in
                    let name = record.localizedName()
                    let model = record.model.trimmingCharacters(in: .whitespacesAndNewlines)
                    let detail = record.adapter == .appleSpeech || model.isEmpty || name == model ? nil : model
                    HStack(spacing: 4) {
                        VoiceSettingChoice(title: name, detail: detail, selected: selected == record.id, translateTitle: false) {
                            choose(record.id, for: binding)
                        }.uiSmokeTarget(record.name)
                        editButton(name) { pages.open(.connectionFlow(.editor(record, nil))) }
                    }
                }
                if !records.isEmpty && task != .text {
                    Divider().padding(.horizontal, 8).padding(.vertical, 3)
                    HStack(spacing: 4) {
                        let title = task == .diarization ? "Отключено" : "Не назначено"
                        VoiceSettingChoice(title: title, selected: selected == nil) {
                            choose(nil, for: binding)
                        }.uiSmokeTarget(title)
                        Color.clear.frame(width: SettingsPanelStyle.row).accessibilityHidden(true)
                    }
                }
                if task == .meetings && !records.isEmpty {
                    Divider().padding(.vertical, 4)
                    SettingsRow(title: "Язык и участники встречи", icon: "person.2") { pages.open(.meetingTranscription) }
                    SettingsRow(title: "Разделение голосов", icon: "person.2.wave.2", value: store.connection(for: DiarizationConfiguration.task)?.localizedName() ?? L10n.text("Отключено"), stacked: true, translateValue: false) { pages.open(ModelTask.diarization.page) }
                }
            }
        }
    }
    private func voiceChoices(_ task: ModelTask, direction: Direction? = nil) -> some View {
        let captions = task == .captions
        let choices = captions ? SelectableModel.choices(for: .captionTranscription).filter { vm.credentialReady($0.engine) } : ModelChooser.availableModels(vm)
        return VStack(alignment: .leading, spacing: 2) {
            if captions && !choices.isEmpty {
                VoiceSettingChoice(title: "Из модели перевода", selected: vm.captionRecognizer == nil) { vm.captionRecognizer = nil }
                    .disabled(vm.active || vm.diagnosticActivityInProgress)
            }
            if choices.isEmpty { ModelConnectionsEmptyState() }
            ForEach(choices) { model in
                HStack(spacing: 2) {
                    VoiceSettingChoice(title: model.name, selected: captions ? vm.captionRecognizer == model.engine : direction == .incoming ? vm.inEngine == model.engine : direction == .outgoing ? vm.outEngine == model.engine : vm.inEngine == model.engine && (!vm.duplex || vm.outEngine == model.engine)) {
                        if captions { vm.captionRecognizer = model.engine }
                        else { vm.selectTranslationModel(model.engine) }
                    }.disabled(captions ? vm.active || vm.diagnosticActivityInProgress : vm.switchingModels || vm.translationPaused || vm.diagnosticActivityInProgress)
                    editButton(model.name) { pages.open(.connectionFlow(.provider(.actions(model.engine), task))) }
                }
            }
            if vm.switchingModels { ProgressView().controlSize(.small) }
            if !vm.modelSwitchStatus.isEmpty { note(vm.modelSwitchStatus) }
        }
    }
    private func choose(_ id: UUID?, for binding: String) {
        message = ""
        guard store.document.bindings[binding] != id else { return }
        do {
            if binding == ModelTask.text.binding, let id {
                try store.assignText(id) { try processing.activateModelConnection($0) }
            } else { try store.assign(id, to: binding) }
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
        Button(action: action) {
            Image(systemName: "gearshape").font(.system(size: 13))
                .frame(width: SettingsPanelStyle.row, height: SettingsPanelStyle.row)
                .contentShape(Rectangle())
        }
            .buttonStyle(StudioGlassPressStyle()).foregroundStyle(.secondary).accessibilityLabel(L10n.format("Изменить подключение {0}", name))
            .uiSmokeTarget("Изменить подключение " + name).help(L10n.text("Изменить подключение"))
    }
    private func sectionLabel(_ value: String) -> some View { Text(L10n.text(value)).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary).padding(8) }
    private func note(_ value: String) -> some View { Text(L10n.text(value)).modifier(VoiceSettingNote()).fixedSize(horizontal: false, vertical: true) }
}

struct ModelConnectionsEmptyState: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(L10n.text("Подключи модель"))
                .font(SettingsPanelStyle.bodyFont).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 28)
        .accessibilityIdentifier("connections.empty")
    }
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
    @State private var lifecycleEdited = false
    @State private var arguments = ""
    @State private var message = ""
    @State private var models: [MeetingModelOption] = []
    @State private var catalogVisible = false
    @State private var modelQuery = ""
    @State private var loading = false
    @State private var requestID = UUID()
    @State private var catalogTask: Task<Void, Never>?
    @State private var advanced = false
    @State private var deleting = false
    @FocusState private var focusedField: String?
    private var existing: Bool { store.document.connections.contains { $0.id == record.id } }
    private var saveTitle: String { assignment == nil ? "Сохранить" : "Сохранить и выбрать" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if loading || !message.isEmpty {
                            HStack(alignment: .top, spacing: 7) {
                                if loading { ProgressView().controlSize(.small) }
                                Text(L10n.text(message)).font(SettingsPanelStyle.detailFont)
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }.padding(.vertical, 4).id("status")
                        }
                        if record.adapter.isHTTP {
                            httpFields
                        } else {
                            nameField
                            if ![.appleSpeech, .sherpaONNX].contains(record.adapter) {
                                field("Модель / ID", text: $record.model)
                            }
                        }
                        if record.adapter == .sherpaONNX {
                            Text(L10n.text("pyannote 3.0 + speaker embedding · встроены в приложение")).font(SettingsPanelStyle.detailFont)
                            field("Segmentation · ONNX", text: Binding(get: { record.segmentationModel ?? "" }, set: { record.segmentationModel = $0 }))
                            editorAction("Выбрать segmentation…", icon: "folder") { chooseDiarizationModel(segmentation: true) }
                            field("Speaker embedding · ONNX", text: Binding(get: { record.embeddingModel ?? "" }, set: { record.embeddingModel = $0 }))
                            editorAction("Выбрать embedding…", icon: "folder") { chooseDiarizationModel(segmentation: false) }
                            Text(L10n.text("Пустые поля используют встроенные модели. Другие файлы должны быть совместимы с sherpa-onnx: pyannote segmentation и speaker embedding. Для иной архитектуры выбери свою команду.")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                        }
                        if record.adapter == .whisperCLI { editorAction("Выбрать файл модели…", icon: "folder", action: chooseModelFile) }
                        if record.adapter.stt != nil {
                            field("Мой язык · auto или ru-RU", text: $record.locale)
                            Text(L10n.text("auto — язык моей речи в приложении")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                            field("Язык собеседника · en-US", text: $record.incomingLocale)
                        }
                        if record.adapter == .appleSpeech {
                            Text(L10n.text("Модель выбирает macOS. Аудио обрабатывается на устройстве; язык нужно подготовить заранее.")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                            editorAction("Подготовить мой язык", icon: "arrow.down.circle") { prepareLocale(record.locale) }.disabled(loading)
                            editorAction("Подготовить язык собеседника", icon: "arrow.down.circle") { prepareLocale(record.incomingLocale) }.disabled(loading)
                        }
                        if record.adapter.isCommand || record.adapter == .whisperCLI {
                            field(record.adapter == .whisperCLI ? "Программа · пусто для встроенной Whisper" : "Исполняемый файл", text: $record.executable)
                            editorAction("Выбрать программу…", icon: "folder", action: chooseExecutable)
                            if [.sttCommand, .diarizationCommand, .textCommand].contains(record.adapter) || (record.adapter == .whisperCLI && !record.executable.isEmpty) {
                                Text(L10n.text("Аргументы · JSON-массив строк")).font(SettingsPanelStyle.detailFont)
                                inputSurface("Аргументы · JSON-массив строк", height: 68) {
                                    TextEditor(text: $arguments).font(.system(size: 11, design: .monospaced)).scrollContentBackground(.hidden)
                                }
                                Text(L10n.text(record.adapter == .diarizationCommand ? "{audio_file}, {model}, {speakers}, {output_file}; JSON: {\"segments\":[{\"start\":0,\"end\":1,\"speaker\":\"voice-1\"}]}" : record.adapter.stt != nil ? "{audio_file}, {model}, {locale}, {output_file}; ответ — JSON с text или segments." : "Текст поступает в stdin, ответ — в stdout. Модель: {model}."))
                                    .font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                                if record.adapter == .textCommand {
                                    VoiceSettingSwitch(title: "Ответ из {output_file}", icon: "doc.text",
                                                       value: Binding(get: { record.fileOutput ?? false }, set: { record.fileOutput = $0 }))
                                }
                            }
                            VoiceSettingSwitch(title: "Доверяю выбранной программе", icon: "checkmark.shield", value: $record.executableTrusted)
                        }
                        if record.adapter.isHTTP || record.adapter.isCommand {
                            VoiceSettingSwitch(title: "Разрешить передачу данных сервису", icon: "arrow.up.right", value: $record.cloudAllowed)
                        }
                        if [.codex, .claude].contains(record.adapter) {
                            accountControls
                            editorAction("Получить список моделей", icon: "list.bullet", action: toggleCatalog).disabled(loading)
                            if catalogVisible { catalogChoices }
                        }
                        advancedControls.id("advanced")
                    }.padding(.horizontal, 6).padding(.bottom, 6)
                }
                .onChange(of: advanced) { _, isOpen in if isOpen { scroll.scrollTo("advanced", anchor: .bottom) } }
                .onChange(of: catalogVisible) { _, isOpen in if isOpen { scroll.scrollTo("catalog", anchor: .top) } }
                .onChange(of: message) { _, value in if !value.isEmpty { scroll.scrollTo("status", anchor: .top) } }
            }.frame(height: 244)
            Divider().padding(.horizontal, 6)
            HStack(spacing: 10) {
                Button(L10n.text("Отмена"), action: done)
                    .font(SettingsPanelStyle.bodyFont).controlSize(.large).buttonStyle(.borderless)
                    .foregroundStyle(.secondary).uiSmokeTarget("Отмена")
                Button(action: save) {
                    Text(L10n.text(saveTitle)).frame(maxWidth: .infinity)
                }.buttonStyle(SettingsGlassAction(prominent: true))
                    .accessibilityIdentifier("provider.connection.save").uiSmokeTarget(saveTitle)
            }.padding(.horizontal, 6).padding(.bottom, 4)
        }
        .font(SettingsPanelStyle.fieldFont)
        .onAppear { arguments = String(decoding: (try? JSONEncoder().encode(record.arguments)) ?? Data("[]".utf8), as: UTF8.self); processing.cancelAccount(resetStatus: true) }
        .onChange(of: record.endpoint) { _, _ in record.lifecycle = nil; lifecycleEdited = false; cancelCatalog() }
        .onChange(of: record.model) { _, _ in record.lifecycle = nil; lifecycleEdited = false }
        .onChange(of: record.executable) { _, _ in record.executableTrusted = false; cancelCatalog(); processing.cancelAccount(resetStatus: true) }
        .onChange(of: record.cloudAllowed) { _, _ in if record.adapter.isHTTP || record.adapter.isCommand { cancelCatalog() } }
        .onChange(of: key) { _, _ in record.lifecycle = nil; lifecycleEdited = false; cancelCatalog() }
        .onDisappear { catalogTask?.cancel(); requestID = UUID(); key = ""; processing.cancelAccount() }
    }
    private var nameField: some View {
        field("Название", text: Binding(get: { record.localizedName() }, set: { record.name = $0 }))
    }

    private var httpFields: some View {
        Group {
            field("Базовый URL", text: $record.endpoint)
            VStack(alignment: .leading, spacing: 3) {
                fieldLabel("API-ключ")
                inputSurface("API-ключ") {
                    SecureField(L10n.text(record.keychainReference == nil ? "Необязательно" : "Ключ сохранён"), text: $key)
                        .accessibilityHint(record.keychainReference == nil ? "" : L10n.text("Новый ключ · пусто сохраняет текущий"))
                        .help(record.keychainReference == nil ? "" : L10n.text("Новый ключ · пусто сохраняет текущий"))
                }
            }
            CredentialLifecycleControls(metadata: Binding(get: { record.lifecycle }, set: { record.lifecycle = $0; lifecycleEdited = true }),
                fingerprint: CredentialLifecycleMetadata.fingerprint(key: record.keychainReference ?? "", scope: record.endpoint + "/" + record.model))
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    fieldLabel("Модель / ID")
                    Spacer(minLength: 4)
                    Button(action: toggleCatalog) {
                        Label(L10n.text("Список моделей"), systemImage: catalogVisible ? "chevron.up" : "list.bullet")
                            .font(SettingsPanelStyle.detailFont)
                    }.buttonStyle(.borderless).disabled(loading)
                        .accessibilityIdentifier("provider.connection.catalog").uiSmokeTarget("Список моделей")
                }
                inputSurface("Модель / ID") { TextField("", text: $record.model) }
            }
            if catalogVisible { catalogChoices }
        }
    }

    private var catalogChoices: some View {
        let filtered = models.filter { modelQuery.isEmpty || $0.title.localizedCaseInsensitiveContains(modelQuery) || $0.id.localizedCaseInsensitiveContains(modelQuery) }
        return LazyVStack(alignment: .leading, spacing: 0) {
            if models.count > 6 {
                inputSurface("Найти модель") { TextField(L10n.text("Найти модель"), text: $modelQuery) }.padding(.bottom, 4)
            }
            if filtered.isEmpty {
                Text(L10n.text("Ничего не найдено")).modifier(VoiceSettingNote())
            }
            ForEach(filtered) { model in
                VoiceSettingChoice(title: model.title, detail: model.title == model.id ? nil : model.id,
                                   selected: record.model == model.id, translateTitle: false) {
                    record.model = model.id
                    catalogVisible = false
                }
            }
        }.id("catalog")
    }

    private var advancedControls: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            SettingsRow(title: "Дополнительно", icon: "slider.horizontal.3", expanded: advanced,
                        disclosure: advanced) {
                advanced.toggle()
                if !advanced { deleting = false }
            }
            if advanced {
                if record.adapter.isHTTP { nameField }
                HStack {
                    Text(L10n.text("Ожидание, сек.")).font(SettingsPanelStyle.bodyFont)
                    Spacer()
                    inputSurface("Ожидание, сек.") {
                        TextField("", value: $record.timeoutSeconds, format: .number).multilineTextAlignment(.trailing)
                    }.frame(width: 82)
                }.padding(.vertical, 4)
                if existing { deletionControls }
            }
        }
    }

    private var deletionControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            if deleting {
                Text(L10n.text("Задачи этого подключения останутся без назначения. Ключ сохранится для уже начатых операций."))
                    .modifier(VoiceSettingNote())
                HStack {
                    Button(L10n.text("Отмена")) { deleting = false }
                        .buttonStyle(.borderless)
                    Spacer(minLength: 4)
                    Button(L10n.text("Удалить подключение"), role: .destructive) {
                        do { try store.remove(record.id); done() }
                        catch { message = Wire.redactSecrets(error.localizedDescription) }
                    }.buttonStyle(.borderless)
                }
            } else {
                editorAction("Удалить…", icon: "trash") { deleting = true }
            }
        }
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
        VStack(alignment: .leading, spacing: 3) {
            fieldLabel(title)
            inputSurface(title) { TextField("", text: text) }
        }
    }
    private func fieldLabel(_ title: String) -> some View {
        Text(L10n.text(title)).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
    private func inputSurface<Content: View>(_ title: String, height: CGFloat = 30, @ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        return content()
            .textFieldStyle(.plain).focused($focusedField, equals: title)
            .accessibilityLabel(L10n.text(title))
            .padding(.horizontal, 9).frame(height: height)
            .background(.primary.opacity(0.055), in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(focusedField == title ? 0.48 : 0.16), lineWidth: 0.8).allowsHitTesting(false) }
    }
    private func editorAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(L10n.text(title), systemImage: icon) }
            .buttonStyle(SoftMenuRow())
            .uiSmokeTarget(title)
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
            try store.save(next, key: key, lifecycleOverride: lifecycleEdited ? record.lifecycle : nil, assigningTo: assignment, activateText: { try processing.activateModelConnection($0) })
            key = ""
            saved(store.document.connections.first { $0.id == next.id } ?? next)
        } catch { message = Wire.redactSecrets(error.localizedDescription) }
    }
    private func cancelCatalog() {
        catalogTask?.cancel()
        requestID = UUID()
        models = []
        catalogVisible = false
        modelQuery = ""
        loading = false
        message = ""
    }
    private func toggleCatalog() {
        if models.isEmpty { refreshModels() }
        else {
            modelQuery = ""
            catalogVisible.toggle()
        }
    }
    private func refreshModels() {
        cancelCatalog()
        do {
            let next = try candidate()
            if next.adapter.isHTTP {
                try ModelConnectionsStore.validateEndpoint(next.endpoint, cloudAllowed: next.cloudAllowed)
            } else if !next.cloudAllowed {
                throw CallError("Сначала разреши подключение к сервису.")
            }
            if next.adapter.isCommand, !next.executableTrusted { throw CallError("Сначала подтверди доверие программе.") }
            var draft: MeetingProcessingDraft
            if next.adapter == .openAITranscription {
                draft = MeetingProcessingDraft(route: .api); draft.endpoint = next.endpoint
            } else { draft = try next.textDraft() }
            let credential = key.isEmpty ? next.keychainReference.map { KeyStore.loadProvider($0) } ?? "" : key
            let request = requestID
            loading = true
            message = "Загрузка моделей…"
            catalogTask = Task {
                do {
                    let options = try await (draft.route.isCLI ? MeetingModelCatalog.cli(draft: draft) : MeetingModelCatalog.http(draft: draft, key: credential))
                    try Task.checkCancellation(); guard requestID == request else { return }
                    let fingerprint = CredentialLifecycleMetadata.fingerprint(key: record.keychainReference ?? "", scope: record.endpoint + "/" + record.model)
                    var lifecycle = record.lifecycle ?? CredentialLifecycleMetadata(fingerprint: fingerprint)
                    lifecycle.checkedAt = Date(); record.lifecycle = lifecycle
                    models = options
                    catalogVisible = true
                    message = ""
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
