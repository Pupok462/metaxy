import SwiftUI
import AppKit
import Foundation
import AVFoundation
import CoreAudio
import UniformTypeIdentifiers

struct MicrophoneTestControl: View {
    let running: Bool
    let level: Double
    let status: String
    let canStart: Bool
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(L10n.text(running ? "Остановить проверку микрофона" : "Проверить микрофон локально"), action: action)
                    .disabled(!running && !canStart)
                if running {
                    ProgressView(value: level).frame(width: 84).accessibilityLabel(L10n.text("Уровень микрофона"))
                }
            }
            if !status.isEmpty { Text(L10n.text(status)).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

enum Connection: String, CaseIterable, Identifiable {
    case openAI = "OpenAI", eleven = "ElevenLabs", pinch = "Pinch", qwen = "Alibaba Qwen", soniox = "Soniox", deepL = "DeepL", bytePlus = "BytePlus"
    var id: Self { self }
}

enum PreferencesPage: Hashable {
    case connectionFlow(ModelSettingsPage)
    case diagnosticReadiness
    case home, models, speechModel, captionSource, directions, shortcuts, devices, records, meetings, coaching
    case recordingRetention, voiceFile, videoFile, fileTarget, fileVoice, fileSubtitles
    case videoProcessing(FileJobPreset)
    case meetingApplication, myLanguage, peerLanguage, appLanguage
    case meetingTranscription, meetingLLM, meetingModel, meetingConnection, meetingAdvanced, modelConnections
    var localizedTitle: String {
        if case .connectionFlow(.editor(let record, _, _)) = self { return record.localizedName() }
        return L10n.text(title)
    }
    var title: String {
        switch self {
        case .home: return "Настройки"
        case .appLanguage: return "Язык приложения"
        case .models: return "Подключения"
        case .modelConnections: return "Облачный сервис"
        case .connectionFlow(let screen): return screen.title
        case .speechModel: return "Перевод речи"
        case .captionSource: return "Субтитры звонка"
        case .directions: return "По направлениям"
        case .diagnosticReadiness: return "Готовность к звонку"
        case .shortcuts: return "Горячие клавиши"
        case .devices: return "Устройства"
        case .coaching: return "Разбор звонков"
        case .records: return "Запись и обработка"
        case .recordingRetention: return "Срок хранения"
        case .voiceFile: return "Голосовое сообщение"
        case .videoFile: return "Видео"
        case .fileTarget: return "Перевести на"
        case .fileVoice: return "Голоса"
        case .fileSubtitles: return "Язык субтитров"
        case .videoProcessing(let preset): return preset.title
        case .meetingTranscription: return "Язык и участники встречи"
        case .meetingLLM: return "Обработка текста"
        case .meetingModel: return "Модель"
        case .meetingConnection: return "Подключение"
        case .meetingAdvanced: return "Дополнительно"
        case .meetings: return "Языки"
        case .meetingApplication: return "Приложение звонка"
        case .myLanguage: return "Мой язык"
        case .peerLanguage: return "Язык собеседника"
        }
    }
}
extension StudioSection {
    var preferencesPage: PreferencesPage? {
        switch self {
        case .home: return .home
        case .appLanguage: return .appLanguage
        case .readiness: return .diagnosticReadiness
        case .diagnostics: return .diagnosticReadiness
        case .source: return .meetingApplication
        case .routes: return .devices
        case .keys: return .modelConnections
        case .shortcuts: return .shortcuts
        case .models: return .models
        case .records: return .records
        case .voiceFile: return .voiceFile
        case .videoFile: return .videoFile
        case .coaching: return .coaching
        case .consent: return .diagnosticReadiness
        }
    }
}

final class PreferencesNavigation: ObservableObject {
    @Published var providerPage: ModelProviderPage?
    @Published var problem: ActivityState.Attention?
    var previewReview: NotebookReview?
    var previewReviewHistory = false
    var previewCallInput: CallInputRoute?
    var previewMicPermission: AVAuthorizationStatus?
    @Published var readinessFocus: CallReadiness.ID?
    @Published private(set) var reviewFocusID: UUID?
    private var appliedRequest: UUID?
    private var parents: [PreferencesPage] = []
    @Published private(set) var page: PreferencesPage = .home
    func open(_ next: PreferencesPage) {
        problem = nil
        guard next != page else { return }
        parents.append(page)
        page = next
    }
    func start(_ next: PreferencesPage) {
        problem = nil
        parents.removeAll()
        reviewFocusID = nil
        page = next
    }
    func showCompletedReview(_ id: UUID) {
        problem = nil
        parents = [.home]
        reviewFocusID = id
        page = .coaching
    }
    /// Opening the drawer and SwiftUI's appearance/change callbacks can see
    /// the same request. Apply it once, preserving the requested report.
    @discardableResult func applyRequest(section: StudioSection, request: UUID?, reviewID: UUID?) -> Bool {
        guard let request, request != appliedRequest else { return false }
        appliedRequest = request
        if section == .coaching, let reviewID { showCompletedReview(reviewID) }
        else if let next = section.preferencesPage { start(next) }
        return true
    }
    var canGoBack: Bool { !parents.isEmpty }
    func back() { problem = nil; page = parents.popLast() ?? .home }
    func replace(_ next: PreferencesPage) { problem = nil; page = next }

    /// Complete a nested wizard without leaving its origin in the back stack.
    func returnTo(_ destination: PreferencesPage) {
        if page == destination { return }
        if let index = parents.lastIndex(of: destination) {
            parents = Array(parents.prefix(index))
            page = destination
        } else {
            let modelTask = ModelTask.allCases.contains { $0.page == destination }
            parents = destination == .home ? [] : modelTask ? [.home, .models] : [.home]
            page = destination
        }
    }

    func finishConnection(for task: ModelTask) {
        if task == .speech, let origin = parents.reversed().first(where: {
            if case .connectionFlow(.direction) = $0 { return true }
            return false
        }) { returnTo(origin) }
        else { returnTo(task.page) }
    }

}

private struct PreferencesSectionStyle: ViewModifier {
    let embedded: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if embedded { content.padding(.horizontal, SettingsPanelStyle.contentInset) }
        else { content.padding(16).studioCard() }
    }
}

private final class RecordingSettingsConsent: ObservableObject {
    @Published var source: Source?
}

struct CallReadinessRefreshButton: View {
    @ObservedObject var vm: Interpreter
    var showHint: ((String?, CGRect?) -> Void)? = nil
    var body: some View {
        SettingsHeaderAction(symbol: "arrow.clockwise", caption: "Повторно проверить готовность к звонку",
                             identifier: "settings.readiness.refresh", showHint: showHint) {
            vm.refresh(); vm.objectWillChange.send()
        }
    }
}

struct AddModelConnectionButton: View {
    let task: ModelTask
    @ObservedObject var pages: PreferencesNavigation
    var showHint: ((String?, CGRect?) -> Void)? = nil
    var body: some View {
        SettingsHeaderAction(symbol: "plus", caption: "Подключить новую",
                             identifier: "connections.add", showHint: showHint) {
            pages.open(task.connectionPage)
        }
    }
}

struct ContentView:View {
    @ObservedObject var vm: Interpreter
    @ObservedObject var navigation: StudioInterfaceState
    @ObservedObject var shortcuts: ShortcutConfiguration
    let showMiniPanel: () -> Void
    var embedded = false
    @ObservedObject var pages: PreferencesNavigation
    var activeDeviceRoute: DeviceRoute?
    var reportBodyHeight: ((PreferencesPage, CGFloat) -> Void)?
    var openDeviceRoute: ((DeviceRoute) -> Void)?
    var attachedProvider: ((ModelProviderPage) -> Void)?
    var modelPopout: ModelSubmenu?
    var openModelPopout: ((ModelSubmenu?) -> Void)?
    var interceptNavigation: ((StudioSection) -> Bool)?
    @StateObject private var recordingPrompt = RecordingSettingsConsent()
    @AppStorage(AppLanguage.storageKey) private var appLanguage = AppLanguage.stored().rawValue

    private func openProvider(_ page: ModelProviderPage) {
        if let attachedProvider { attachedProvider(page) } else { pages.providerPage = page }
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func deepLink(_ section: StudioSection, root: Bool = false) {
        if interceptNavigation?(section) == true { return }
        guard let next = section.preferencesPage else { showMiniPanel(); return }
        if root { pages.start(next) } else { pages.open(next) }
    }

    private func applyNavigationRequest() {
        guard pages.applyRequest(section: navigation.section, request: navigation.request, reviewID: navigation.reviewID) else { return }
        if navigation.section.preferencesPage == nil { showMiniPanel() }
    }

    private func repairReadiness(_ item: CallReadiness.Check) {
        pages.readinessFocus = item.id
        if item.id == .consent { return }
        if item.id == .microphone && vm.microphoneAuthorization() != .authorized {
            vm.requestMicrophoneAccess()
        } else if item.id == .otherVersion {
            if let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
                ($0.bundleIdentifier?.hasPrefix("local.vladimir.livecalltranslator") ?? false)
            }) { app.activate() }
            vm.refresh()
        } else if let route = item.id.deviceRoute {
            pages.open(.devices)
            openDeviceRoute?(route)
        } else { deepLink(item.section) }
    }

    private var readiness: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let issue = vm.startIssue {
                Text(L10n.text(issue.message)).font(.caption).foregroundStyle(StudioGlassPalette.warning)
                    .fixedSize(horizontal: false, vertical: true).padding(6)
            }
            ForEach(vm.callReadiness) { item in
                Button { repairReadiness(item) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: !item.required ? "minus.circle" : item.ready ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .foregroundStyle(!item.required || item.ready ? Color.secondary : StudioGlassPalette.warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.text(item.title))
                            Text(L10n.text(item.required ? item.detail : "Не требуется для этого режима"))
                                .font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    }.padding(7).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        .background(pages.readinessFocus == item.id ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).uiSmokeTarget(item.title)
                if item.id == .consent && pages.readinessFocus == .consent {
                    Text(StudioPresentation.consentText(vm)).font(.caption).fixedSize(horizontal: false, vertical: true).padding(7)
                    Button(L10n.text(vm.callConsentGranted ? "Согласие подтверждено" : "Подтвердить согласие")) {
                        _ = vm.presentAutomaticCallConsent()
                    }.buttonStyle(SettingsGlassAction()).disabled(vm.callConsentGranted).padding(7)
                }
            }
        }.font(SettingsPanelStyle.bodyFont).modifier(PreferencesSectionStyle(embedded: embedded))
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                vm.objectWillChange.send()
            }
    }

    private func link(_ title: String, icon: String, detail: String = "", to page: PreferencesPage) -> some View {
        SettingsRow(title: title, icon: icon, value: detail) { pages.open(page) }
    }

    private var home: some View {
        SettingsIndex(vm: vm) { deepLink($0) }
    }

    private var directions: some View {
        VStack(spacing: 0) {
            VoiceSettingSwitch(title: "Перевод собеседника голосом", icon: "speaker.wave.2", value: Binding(
                get: { vm.listeningMode.playsAudio }, set: { enabled in
                    if enabled != vm.listeningMode.playsAudio { _ = vm.toggleIncomingMode(.voice) }
                }
            ))
            Divider()
            ForEach([Direction.incoming, .outgoing], id: \.self) { direction in
                SettingsRow(title: direction == .incoming ? "Собеседник → я" : "Я → собеседник", icon: "person", value: (direction == .incoming ? vm.inEngine : vm.outEngine).chooserName, stacked: true) {
                    pages.open(.connectionFlow(.direction(direction)))
                }.disabled(direction == .outgoing && !vm.duplex)
                Divider()
            }
            Toggle(L10n.text("Смена модели в звонке"), isOn: $vm.comparisonEnabled)
                .toggleStyle(VoiceSettingSwitchStyle(tint: StudioGlassPalette.activeTrack))
                .disabled(vm.active)
        }.font(SettingsPanelStyle.bodyFont).padding(.horizontal, SettingsPanelStyle.contentInset)
    }

    private var meetings: some View {
        MeetingLanguageRows(vm: vm) { direction in
            pages.open(direction == .mine ? .myLanguage : .peerLanguage)
        }
    }

    private func languageChoices(_ direction: MeetingLanguageDirection) -> some View {
        MeetingLanguageChoices(languages: MeetingLanguageDirection.catalog,
                               selection: direction.value(in: vm)) { code in
            if direction.select(code, in: vm) { pages.back() }
        }.disabled(!vm.canChangeLanguages)
    }

    private var meetingApplications: some View {
        VStack(alignment: .leading, spacing: 0) {
            VoiceSettingChoice(title: "Автоматически", symbol: "arrow.triangle.2.circlepath", selected: vm.autoSource) {
                vm.chooseSource(.automatic)
                pages.back()
            }.disabled(!vm.canChooseSource)
            Divider()
            ForEach(vm.sourceChoices) { option in
                VoiceSettingChoice(title: option.name + (option.isInstalledOnly ? " · открыть" : ""), symbol: option.isInstalledOnly ? "arrow.up.forward.app" : "macwindow", selected: vm.sourceSelection == option.id) {
                    vm.chooseSource(option.id)
                    if !option.isInstalledOnly { pages.back() }
                }.disabled(!vm.canChooseSource)
            }
            if let error = vm.sourceLaunchError { Text(L10n.text(error)).foregroundStyle(StudioGlassPalette.warning).modifier(VoiceSettingNote()) }
            if let opening = vm.openingSource, let option = vm.sourceChoices.first(where: { $0.bundle == opening }) {
                Text(L10n.format("Открываю {0}…", option.name)).modifier(VoiceSettingNote())
            }
        }.padding(.horizontal, 6).onAppear { vm.refreshPickerSources() }
            .onChange(of: vm.openingSource) { previous, current in
                if let previous, current == nil, vm.source?.bundle == previous,
                   vm.sourceLaunchError == nil, pages.page == .meetingApplication {
                    pages.back()
                }
            }
    }

    private var records: some View {
        MeetingRecordingControls(vm: vm, settings: vm.meetingProcessing, hq: vm.transcriptHQ, open: pages.open)
    }


    @ViewBuilder var destination: some View {
        switch pages.page {
        case .home: home
        case .appLanguage: AppLanguageChoices()
        case .models: ProviderCenterControls(vm: vm, pages: pages, screen: .overview)
        case .modelConnections: ProviderCenterControls(vm: vm, pages: pages, screen: .kind(.cloud, nil))
        case .connectionFlow(let screen): ProviderCenterControls(vm: vm, pages: pages, screen: screen)
        case .speechModel: ProviderCenterControls(vm: vm, pages: pages, screen: .task(.speech))
        case .captionSource: ProviderCenterControls(vm: vm, pages: pages, screen: .task(.captions))
        case .directions: directions.padding(.horizontal, 8)
        case .diagnosticReadiness: readiness
        case .shortcuts: ShortcutSettingsView(configuration: shortcuts, compact: embedded).modifier(PreferencesSectionStyle(embedded: embedded))
        case .devices: DeviceSettings(vm: vm, activeRoute: activeDeviceRoute, openAttached: openDeviceRoute, shortcuts: shortcuts)
        case .meetings: meetings
        case .meetingApplication: meetingApplications
        case .myLanguage: languageChoices(.mine)
        case .peerLanguage: languageChoices(.peer)
        case .coaching: NotebookReviewPanel(vm: vm, previewReview: pages.previewReview, initiallyShowingHistory: pages.previewReviewHistory, focusID: pages.reviewFocusID)
        case .records: records
        case .recordingRetention: MeetingRecordingRetentionControls(settings: vm.meetingProcessing, back: pages.back)
        case .voiceFile: VoiceFileControls(controller: .shared, hq: vm.transcriptHQ, open: pages.open)
        case .videoFile: VideoFileControls(controller: .shared, open: pages.open)
        case .videoProcessing(let preset): VideoProcessingControls(preset: preset, controller: .shared, hq: vm.transcriptHQ, open: pages.open)
        case .fileTarget: FileTargetChoices(controller: .shared, back: pages.back)
        case .fileVoice: FileVoiceChoices(controller: .shared, back: pages.back)
        case .fileSubtitles: FileSubtitleChoices(controller: .shared, back: pages.back)
        case .meetingTranscription: MeetingTranscriptionControls(settings: vm.meetingProcessing)
        case .meetingLLM: ProviderCenterControls(vm: vm, pages: pages, screen: .task(.text))
        case .meetingModel: MeetingModelControls(settings: vm.meetingProcessing)
        case .meetingConnection: MeetingConnectionControls(settings: vm.meetingProcessing, open: pages.open)
        case .meetingAdvanced: MeetingAdvancedControls(settings: vm.meetingProcessing)
        }
    }

    var body: some View {
        let renderedPage = pages.page
        VStack(alignment: .leading, spacing: 0) {
            if !embedded {
            HStack(spacing: 12) {
                if pages.page != .home {
                    Button(action: pages.back) { Image(systemName: "chevron.left").frame(width: 30, height: 30).studioGlass(15, interactive: true) }
                        .buttonStyle(StudioGlassPressStyle()).accessibilityLabel(L10n.text("Назад")).uiSmokeTarget("Назад")
                }
                Text(pages.page.localizedTitle).font(.system(size: 22, weight: .semibold))
                Spacer()
                if !embedded { Button(action: showMiniPanel) { Image(systemName: "circle.circle").frame(width: 34, height: 34).studioGlass(17, interactive: true) }
                    .buttonStyle(StudioGlassPressStyle()).accessibilityLabel(L10n.text("Показать мини-панель")).help(L10n.text("Показать мини-панель")) }
                if pages.page == .diagnosticReadiness { CallReadinessRefreshButton(vm: vm) }
                if let task = ModelTask.displayed(on: pages.page) {
                    AddModelConnectionButton(task: task, pages: pages).disabled(vm.firstLaunchSetupActive)
                }
            }.padding(.horizontal, 24).padding(.top, 27).padding(.bottom, 16)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let problem = pages.problem {
                        ActivityProblemDetails(attention: problem, reconnect:
                            vm.canReloadTranslation && (problem.target == .incomingTranslation || problem.target == .ownTranslation)
                                ? { _ = vm.reloadTranslation(); return vm.notice } : nil)
                    }
                    destination
                }.font(SettingsPanelStyle.bodyFont)
                    .padding(.horizontal, embedded ? 0 : 24)
                    .padding(.top, embedded ? 4 : 0).padding(.bottom, embedded ? 6 : 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        reportBodyHeight?(renderedPage, ceil(height) + 6)
                    }
            }.id(pages.page)
        }.frame(minWidth: embedded ? 0 : 550, minHeight: embedded ? 0 : 420)
        .background { if !embedded { StudioAmbientBackground() } }.studioMonochrome()
        .environment(\.locale, L10n.language.locale)
        .id(appLanguage)
        .onChange(of: navigation.request) { _, _ in applyNavigationRequest() }
        .onAppear { applyNavigationRequest() }
        .onChange(of: vm.activityState.attention) { _, attention in
            if let problem = pages.problem {
                pages.problem = attention.target == problem.target ? attention : nil
            }
        }
        // The connected tour already folds and reveals the native page.
        // A second page animation would move its anchor after coach readiness.
        .animation(reduceMotion || vm.firstLaunchSetupActive ? nil : .easeOut(duration: 0.16), value: pages.page)
    }
}

@main struct Launcher {
    @MainActor static func main() {
        if let flag = CommandLine.arguments.firstIndex(where: { ["--apple-transcribe", "--stt-native-smoke"].contains($0) }) {
            guard CommandLine.arguments.count == flag + 3 else { exit(2) }
            let file = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
            let locale = CommandLine.arguments[flag + 2]
            Task {
                do {
                    let result: STTResult
                    if CommandLine.arguments[flag] == "--stt-native-smoke" {
                        let config = STTConfiguration(connectionID: UUID(), adapter: .appleSpeech, locale: locale)
                        result = try await STTRuntime(configuration: config, credential: "").transcribe(file)
                    } else {
                        result = try await AppleSpeechSTT.transcribe(file, locale: locale, installAssets: true)
                    }
                    print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self)); exit(0)
                } catch {
                    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(2)
                }
            }
            RunLoop.main.run(); return
        }
        if let flag=CommandLine.arguments.firstIndex(of:"--import-provider-key"),
           CommandLine.arguments.count==flag+2,
           let provider=ExpansionProvider(rawValue:CommandLine.arguments[flag+1]){
            // Local one-time input only. Terminal may disable echo; no
            // credential appears in the command, arguments or logs.
            guard let raw=readLine(),!raw.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{print("Ключ не получен.");exit(2)}
            let key=raw.trimmingCharacters(in:.whitespacesAndNewlines)
            do{try KeyStore.saveProvider(key,name:provider.credential);ProviderValidation.clear(engine:VoiceEngine(rawValue:provider.rawValue)!);print("Ключ сохранён: "+provider.provider)}
            catch{print("Не удалось записать ключ.");exit(1)}
            return
        }
        if let flag=CommandLine.arguments.firstIndex(of:"--provider-smoke"),
           CommandLine.arguments.count==flag+2,
           let engine=VoiceEngine(rawValue:CommandLine.arguments[flag+1]),
           engine.requiresDuplexValidation {
            let key = KeyStore.loadProvider(engine.expansion?.credential ?? engine.rawValue)
            let workspace = engine == .qwen ? (UserDefaults.standard.string(forKey:"qwenWorkspace") ?? "") : ""
            guard !key.isEmpty else { print("Нет ключа " + engine.title); exit(2) }
            guard engine != .qwen || ExternalTranslation.validWorkspace(workspace) else {
                print("Сохраните Qwen Workspace ID в настройках."); exit(2)
            }
            let proof = ProviderValidation.Proof(engine: engine, key: key, workspace: workspace)
            Task { @MainActor in
                do{
                    print("Тест "+engine.title+" RU ↔ EN: синтетические фразы, без микрофона.")
                    let results=try await ProviderSmoke.duplex(engine:engine,key:key,eleven:"",textKey:"",workspace:workspace)
                    for r in results{print("PASS: "+r.short+" · "+String(format:"%.2f с PCM",r.voice));print("Текст: "+r.text)}
                    ProviderValidation.save(proof);print("PASS: обе стороны.");exit(0)
                }catch{
                    if CredentialProbeFailure.isDefinitiveDenial(error) {
                        ProviderValidation.clear(engine:engine)
                        print("FAIL: "+ProviderValidation.smokeError(engine:engine,error:error));exit(1)
                    }
                    print("INCONCLUSIVE: "+ProviderValidation.smokeError(engine:engine,error:error)+" · Previous proof retained.");exit(1)
                }
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.contains("--cross-provider-switch") {
            Task { @MainActor in
                do {
                    let result = try await CrossProviderSwitchSmoke.run(
                        openAI: KeyStore.load(), pinch: KeyStore.loadProvider("pinch"), progress: { print($0) })
                    print(result)
                    exit(0)
                } catch {
                    print("FAIL: " + error.localizedDescription)
                    exit(1)
                }
            }
            RunLoop.main.run()
            return
        }
        let profileCaptionSmoke = CommandLine.arguments.contains("--profile-captions-smoke")
        if CommandLine.arguments.contains("--captions-smoke") || profileCaptionSmoke {
            let key = KeyStore.load()
            guard !key.isEmpty else { print("Сохраните ключ OpenAI в настройках подключения."); exit(2) }
            Task { @MainActor in
                do {
                    print(try await OpenAICaptionSmoke.run(key: key, textKey: KeyStore.loadProvider("responses"), engine: profileCaptionSmoke ? .liveTechnical : .openAICaptions, progress: { print($0) }))
                    exit(0)
                } catch {
                    print("FAIL: " + error.localizedDescription)
                    exit(1)
                }
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.contains("--own-voice-hold-smoke") || CommandLine.arguments.contains("--fast-translate-smoke") || CommandLine.arguments.contains("--fast-talk-smoke") || CommandLine.arguments.contains("--monologue-smoke") {
            // Direct stderr writes are unbuffered, including if the external
            // deadline terminates this diagnostic. Never emit a secret or
            // arbitrary provider error body.
            func stage(_ text: String) {
                FileHandle.standardError.write(Data(("PTT-SMOKE: " + text + "\n").utf8))
            }
            stage("checking configured Studio key without interaction")
            let ownVoice = CommandLine.arguments.contains("--own-voice-hold-smoke")
            let key: String
            switch ownVoice ? .available("") : KeyStore.loadCurrentForSmokeTest() {
            case .available(let stored):
                key = stored
                stage("configured key available")
            case .missing:
                stage("no configured Studio key; network not contacted")
                exit(2)
            case .unavailable(let status):
                stage("configured key unavailable without interaction (OSStatus \(status)); network not contacted")
                exit(2)
            }
            Task { @MainActor in
                do {
                    let eleven = ownVoice ? KeyStore.loadProvider("eleven") : ""
                    let textKey = ownVoice ? KeyStore.loadProvider("responses") : ""
                    guard !ownVoice || !eleven.isEmpty && !textKey.isEmpty else { stage("missing cascade credentials"); exit(2) }
                    let result = try await FastTalkSmoke.run(key: key, engine: ownVoice ? .cascade : CommandLine.arguments.contains("--fast-translate-smoke") ? .translate : .liveTechnical, monologue: CommandLine.arguments.contains("--monologue-smoke"), eleven: eleven, textKey: textKey, voice: ElevenVoiceSettings(defaults: .standard).voice(for: .outgoing), progress: stage)
                    print(result)
                    stage(result.hasPrefix("PASS") ? "finished PASS" : "finished PARTIAL")
                    exit(result.hasPrefix("PASS") ? 0 : 1)
                } catch {
                    if CredentialProbeFailure.isDefinitiveDenial(error) {
                        stage("FAIL: provider denied authentication or model access")
                    } else if let network = error as? URLError {
                        stage("FAIL: transport error (URLError \(network.code.rawValue))")
                    } else {
                        stage("FAIL: synthetic check did not complete; last stage shown above")
                    }
                    exit(1)
                }
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--loopback-smoke"]) {
            Task { @MainActor in
                do {
                    let result = try await BlackHoleRouteProbe.runIfIdle()
                    print(result)
                    exit(result.hasPrefix("PASS:") ? 0 : 69)
                } catch {
                    print("FAIL: " + error.localizedDescription)
                    exit(1)
                }
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.contains("--orb-language-test") {
            Task { @MainActor in
                OrbLanguageTests.run()
                exit(0)
            }
            RunLoop.main.run()
            return
        }
        // These fixtures access AppKit or the pointer before their first async step.
        // On a headless Mac return EX_UNAVAILABLE instead of aborting in AppKit.
        let displayFixtures: Set<String> = ["--first-launch-smoke", "--first-launch-preview",
            "--connection-health-smoke", "--v2-orb-glass-smoke", "--v2-orb-stability-smoke",
            "--v2-orb-motion-smoke", "--v2-volume-smoke"]
        if !displayFixtures.isDisjoint(with: CommandLine.arguments.dropFirst()), !NativeUISmoke.hasWindowServer {
            FileHandle.standardError.write(Data((NativeUISmoke.unavailable + "\n").utf8))
            exit(69)
        }
        if let flag=CommandLine.arguments.firstIndex(of:"--first-launch-smoke"), CommandLine.arguments.count == flag+2 {
            let directory=URL(fileURLWithPath:CommandLine.arguments[flag+1],isDirectory:true)
            let app=NSApplication.shared; app.setActivationPolicy(.accessory)
            Task { @MainActor in exit(await FirstLaunchUISmoke.run(directory:directory)) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--first-launch-preview") {
            let app=NSApplication.shared; app.setActivationPolicy(.regular)
            FirstLaunchUISmoke.preview(); app.run(); return
        }
        if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--connection-health-smoke" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in exit(await ConnectionHealthUISmoke.run()) }
            if NativeUISmoke.hasWindowServer { app.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.contains("--self-test") {
            Task { @MainActor in
                AppLocalizationTests.run()
                OrbLanguageTests.run()
                SelfTests.run()
                await CaptureDeviceStartupTests.run()
                await CallReadinessTests.run()
                FlowPresentationTests.run()
                BlackHoleRouteProbe.verifyDetector()
                await ProviderManagementTests.run()
                await ConnectionHealthTests.run()
                await ChildProcessLifecycleTests.run()
                await MeetingLLMConnectionTests.run()
                ModelConnectionsTests.run()
                await CallSourceHandoffTests.run()
                await SystemHUDTests.recording()
                await NotebookTests.run()
                await OpenAICaptionTests.verifyStreaming()
                await OpenAIMonologueTests.run()
                await LiveMicControlTests.run()
                CallMonitorTests.run()
                await OriginalHandoffIntegrationTests.run()
                exit(0)
            }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--file-pages-ui-smoke" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await FilePagesUISmoke.run(directory: directory)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--meeting-model-catalog-smoke" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await MeetingLLMConnectionTests.catalogSmoke(directory: directory)) }
            RunLoop.main.run()
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--caption-docking-smoke" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await HiddenOrbUISmoke.captionDocking(directory: directory)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--v2-orb-voice-smoke" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await OrbV2UISmoke.run(directory: directory, voiceIntegration: true)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--v2-orb-glass-smoke" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await OrbStabilityUISmoke.glassAppearance(directory: directory)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--v2-orb-stability-smoke" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await OrbStabilityUISmoke.run(directory: directory)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--v2-orb-motion-smoke" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await OrbMotionUISmoke.run(directory: directory)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count == 3, ["--v2-hidden-orb-smoke", "--v2-problem-smoke"].contains(CommandLine.arguments[1]) {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await HiddenOrbUISmoke.run(directory: directory, problemsOnly: CommandLine.arguments[1] == "--v2-problem-smoke")) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--v2-hidden-orb-restart",
           ["true", "false"].contains(CommandLine.arguments[3]) {
            Task { @MainActor in exit(await HiddenOrbUISmoke.restart(suite: CommandLine.arguments[2], expected: CommandLine.arguments[3] == "true")) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--meeting-processing-smoke" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await MeetingProcessingControlsTests.smoke(directory: directory)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--v2-hq-smoke") {
            guard CommandLine.arguments.count == flag + 2 else { exit(2) }
            let directory = URL(fileURLWithPath: CommandLine.arguments[flag + 1], isDirectory: true)
            Task { @MainActor in exit(await TranscriptHQTests.smoke(directory: directory)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--v2-orb-ax",
           let pid = Int32(CommandLine.arguments[2]) {
            exit(OrbV2UISmoke.inspectAccessibility(pid: pid,
                pressLabel: CommandLine.arguments.count >= 4 ? CommandLine.arguments[3] : nil,
                pressLast: CommandLine.arguments.count == 5 && CommandLine.arguments[4] == "last"))
        }
        if CommandLine.arguments.contains("--v2-orb-smoke") || CommandLine.arguments.contains("--v2-orb-hud-smoke") || CommandLine.arguments.contains("--v2-orb-wheel-smoke") || CommandLine.arguments.contains("--v2-orb-settings-smoke") || CommandLine.arguments.contains("--v2-orb-hover-smoke") {
            guard CommandLine.arguments.count == 3, ["--v2-orb-smoke", "--v2-orb-hud-smoke", "--v2-orb-wheel-smoke", "--v2-orb-settings-smoke", "--v2-orb-hover-smoke"].contains(CommandLine.arguments[1]) else {
                FileHandle.standardError.write(Data("Usage: --v2-orb-smoke|--v2-orb-hud-smoke|--v2-orb-wheel-smoke|--v2-orb-settings-smoke|--v2-orb-hover-smoke DIRECTORY\n".utf8))
                exit(2)
            }
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let hudIntegration = CommandLine.arguments[1] == "--v2-orb-hud-smoke"
            Task { @MainActor in exit(await OrbV2UISmoke.run(directory: directory, hudIntegration: hudIntegration, wheelIntegration: CommandLine.arguments[1] == "--v2-orb-wheel-smoke", settingsIntegration: CommandLine.arguments[1] == "--v2-orb-settings-smoke", hoverIntegration: CommandLine.arguments[1] == "--v2-orb-hover-smoke")) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.contains("--v2-volume-smoke") {
            guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--v2-volume-smoke" else { exit(2) }
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            Task { @MainActor in exit(await HUDUISmoke.runVolume(directory: directory)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--v2-hud-smoke") {
            guard CommandLine.arguments.count >= flag + 2 else { exit(2) }
            let directory = URL(fileURLWithPath: CommandLine.arguments[flag + 1], isDirectory: true)
            let args = CommandLine.arguments
            let state = args.firstIndex(of: "--hud-state").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            let hold = args.firstIndex(of: "--hud-hold").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 0
            Task { @MainActor in exit(await HUDUISmoke.run(directory: directory, state: state, hold: hold)) }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if CommandLine.arguments.contains("--ui-smoke") || CommandLine.arguments.contains("--ui-smoke-loopback") {
            guard CommandLine.arguments.count == 3, ["--ui-smoke", "--ui-smoke-loopback"].contains(CommandLine.arguments[1]) else {
                FileHandle.standardError.write(Data("Usage: --ui-smoke|--ui-smoke-loopback DIRECTORY\n".utf8))
                exit(2)
            }
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let checkLoopback = CommandLine.arguments[1] == "--ui-smoke-loopback"
            Task { @MainActor in
                let probe: (() async throws -> String)? = checkLoopback ? { try await BlackHoleRouteProbe.runIfIdle() } : nil
                exit(await NativeUISmoke.run(directory: directory, loopback: probe))
            }
            if NativeUISmoke.hasWindowServer { NSApplication.shared.run() } else { RunLoop.main.run() }
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--ui-snapshot") {
            guard CommandLine.arguments.count == flag + 2 else {
                FileHandle.standardError.write(Data("Укажите каталог для снимков интерфейса.\n".utf8))
                exit(2)
            }
            do { try StudioSnapshots.write(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1], isDirectory: true)) }
            catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(NativeUISmoke.hasWindowServer ? 1 : 69)
            }
            return
        }
        if Bundle.main.bundleIdentifier?.hasPrefix("local.vladimir.voicelab.provider-setup")==true{
            let app=NSApplication.shared
            let delegate=ProviderSetupApplication()
            app.setActivationPolicy(.regular);app.delegate=delegate
            withExtendedLifetime(delegate){app.run()}
            return
        }
        let app = NSApplication.shared
        let delegate = StudioApplication()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
