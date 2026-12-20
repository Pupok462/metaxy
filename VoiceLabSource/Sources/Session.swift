import Foundation
import SwiftUI
import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import UniformTypeIdentifiers

@MainActor
final class Interpreter:ObservableObject {
    @Published var key=""{didSet{if !active && oldValue != key{consent=false}}}
    @Published var elevenKey=""{didSet{if !active && oldValue != elevenKey{invalidateExpansion(.elevenNative);consent=false}}}
    @Published var textKey=""{didSet{if !active && oldValue != textKey{consent=false}}}
    @Published var geminiKey=""{didSet{if !active && oldValue != geminiKey{consent=false}}}
    @Published var qwenKey=""{didSet{if oldValue != qwenKey{invalidateExpansion(.qwen)}}}
    @Published var sonioxKey=""{didSet{if oldValue != sonioxKey{invalidateExpansion(.soniox)}}}
    @Published var pinchKey=""{didSet{if oldValue != pinchKey{invalidateExpansion(.pinch)}}}
    @Published var byteplusKey=""{didSet{if oldValue != byteplusKey{invalidateExpansion(.byteplus)}}}
    @Published var deeplKey=""{didSet{if oldValue != deeplKey{invalidateExpansion(.deepl)}}}
    @Published private(set) var expansionStatus:[VoiceEngine:String]=[:]
    @Published private(set) var validatedExpansion:Set<VoiceEngine>=[]{didSet{if !active && oldValue != validatedExpansion{consent=false}}}
    private func invalidateExpansion(_ engine:VoiceEngine){validatedExpansion.remove(engine);expansionStatus.removeValue(forKey:engine);if !active{consent=false}}
    @Published var palabraKey=""{didSet{if !active && oldValue != palabraKey{consent=false}}}
    @Published var qwenWorkspace=""{didSet{if oldValue != qwenWorkspace{invalidateExpansion(.qwen)}}}
    @Published var captionRecognizer: VoiceEngine? {
        didSet {
            if oldValue != captionRecognizer && !active && !keysLoading {
                consent = false
                saveSettings()
            }
        }
    }
    @Published var comparisonEnabled=true{didSet{if !active && oldValue != comparisonEnabled{consent=false}}}
    @Published private(set) var switchingModels=false
    @Published private(set) var modelSwitchStatus=""
    private var switchTask:Task<Void,Never>?
    private var pendingModelSelection: (incoming: VoiceEngine, outgoing: VoiceEngine)?
    private var microphonePermissionTask:Task<Void,Never>?
    private var switchID=UUID()
    private var consentedProviders=Set<String>()
    @Published private(set) var reviewPolicy: NotebookReviewPolicy
    @Published private(set) var postCallReviewID: UUID?
    private var sessionReviewPolicy: NotebookReviewPolicy = .disabled

    var reviewConsentDescription: String { (active ? sessionReviewPolicy : reviewPolicy).consentDescription }

    func setReviewPolicy(_ policy: NotebookReviewPolicy, persist: ((NotebookReviewPolicy) -> Void)? = nil) {
        guard !active, reviewPolicy != policy else { return }
        reviewPolicy = policy
        if let persist { persist(policy) }
        else { defaults.set(policy.rawValue, forKey: NotebookReviewPolicy.storageKey) }
        consent = false
    }

    func setAutomaticReview(_ enabled: Bool) {
        setReviewPolicy(reviewPolicy.settingAutomatic(enabled))
    }

    private var meetingGrantScope: Set<String> {
        eligibleProviders.union(reviewPolicy.grantScope).union(duplex ? [SharedLoopbackSafety.consentScope] : [])
    }
    var sharedLoopbackConsentDescription: String {
        duplex ? " Виртуальный микрофон — общий системный вход. Подключи его только к выбранному звонку; macOS не всегда раскрывает всех его слушателей." : ""
    }
    @Published private(set) var meetingPromptBundle: String?
    @Published private(set) var autoMeetingStatus = "Ожидаю активный микрофон и звук приложения."
    @Published private var autoMeetingGrants: [String: [String]]
    private var meetingTracker = MeetingTracker()
    private var detectedMeeting: Source?
    private var liveMeetingTracker = MeetingTracker()
    @Published private(set) var liveDetectedMeeting: Source?
    @Published private(set) var awaitingLiveAutoSource = false
    // The catalog is dynamic and PIDs can be reused. Never derive the active
    // capture identity from a newly refreshed list of running applications.
    @Published private(set) var activeSource: Source?
    private var sourceConsents = SessionSourceConsent()
    private var manualSourceBundle: String?
    private var meetingEnd = MeetingEndTracker()
    private var sourceUnavailableSince: TimeInterval?
    private var checkingMeeting = false

    static let automaticConsentKey = "voiceLab.calls.consent.v2"
    @Published private(set) var automaticConsentAccepted: Bool = false
    @Published private(set) var recordingEnabled: Bool = true
    @Published private(set) var lastClosedRecording: ClosedCallRecording?
    @Published private(set) var recordingDiscardError: String?
    private var discardingRecordings: [UUID: Task<String?, Never>] = [:]
    private var recordingSkippedForCall = false
    private var recordingCaptureError: String?
    var callConsentGranted: Bool { automaticConsentAccepted || consent }
    var autoConnectGranted: Bool { automaticConsentAccepted }

    /// This new grant is never inferred from legacy per-provider or per-app grants.
    func acceptAutomaticCallConsent() {
        automaticConsentAccepted = true
        defaults.set(true, forKey: Self.automaticConsentKey)
        if reviewPolicy == .disabled { setReviewPolicy(.local) }
        consent = true
    }
    @discardableResult func presentAutomaticCallConsent() -> Bool {
        if automaticConsentAccepted { return true }
        let alert = NSAlert()
        alert.messageText = L10n.text("Metaxy сам подключается к звонкам, записывает все дорожки и делает разбор")
        alert.informativeText = L10n.text("Подтверди согласие участников на запись и обработку речи. Аудио сохраняется на этом Mac. Срок хранения и автоудаление настраиваются в «Запись и обработка». Перевод и разбор используют провайдеров, выбранных в настройках; при облачном провайдере речь или текст отправляются ему. Запись можно выключить для одного звонка или целиком в настройках.") + L10n.text(sharedLoopbackConsentDescription)
        alert.addButton(withTitle: L10n.text("Разрешить"))
        alert.addButton(withTitle: L10n.text("Не сейчас"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        acceptAutomaticCallConsent(); return true
    }
    func setRecordingEnabled(_ enabled: Bool) {
        guard recordingEnabled != enabled else { return }
        recordingEnabled = enabled
        defaults.set(enabled, forKey: "voiceLab.calls.recording.v2")
        if !enabled {
            if isRecording { pauseSessionRecording() }
            recordingState = "Запись выключена в настройках"
        } else if active && automaticConsentAccepted && !recordingSkippedForCall {
            beginSessionRecording()
        } else { recordingState = "Запись включится со следующего звонка" }
    }

    /// Called from the common-mode menu-bar timer, even when the orb is hidden.
    // Manual language selection is a user-controlled launch, not an automatic permit.
    var manualLaunchSetupOpen = false
    // Separate from drawer ownership: confirming consent or pausing the tour
    // must not start a detected call before explicit setup completion.
    @Published var firstLaunchSetupActive = false

    func pollAutoMeeting() {
        guard openingSource == nil, !checkingMeeting, !diagnosticActivityInProgress else { return }
        let running = Source.list()
        checkingMeeting = true
        Task { [weak self] in
            let signals = await Task.detached(priority: .utility) { MeetingDetector.observe(running) }.value
            guard let self else { return }
            self.checkingMeeting = false
            guard self.openingSource == nil, !self.diagnosticActivityInProgress else { return }
            self.handleMeetingSignals(signals)
        }
    }

    func handleMeetingSignals(_ signals: [MeetingSignal], now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if active {
            let candidate = liveMeetingTracker.update(signals, now: now)
            if liveDetectedMeeting != candidate { liveDetectedMeeting = candidate }
            if awaitingLiveAutoSource, let candidate, !needsSourceConsent(candidate) {
                _ = selectOrbSource(.automatic)
            }
            if let session = source,
               meetingEnd.observe(activity: signals.first(where: { $0.source == session })?.activity ?? .unknown, now: now) {
                stop("Встреча завершилась. Запись и перевод остановлены.",cause:.meetingEnded)
            }
            return
        }
        let visible = autoSource ? signals : signals.filter { $0.source.id == sourceID }
        detectedMeeting = meetingTracker.update(visible, now: now)
        guard let next = detectedMeeting else {
            if autoSource && sourceID != 0 { sourceID = 0 }
            if meetingPromptBundle != nil { meetingPromptBundle = nil }
            if autoMeetingStatus != "Ожидаю активный микрофон и звук приложения." {
                autoMeetingStatus = "Ожидаю активный микрофон и звук приложения."
            }
            return
        }
        if !sources.contains(next) { sources = Source.list() }
        guard sources.contains(next) else { return }
        if sourceID != next.id { sourceID = next.id }
        let permit = MeetingPermit(source: next, providers: eligibleProviders, reviewPolicy: reviewPolicy, usesSharedLoopback: duplex)
        if !manualLaunchSetupOpen, !firstLaunchSetupActive, autoConnectGranted, !anotherVersionRunning, readyBeforeConsent {
            startSession(automatic: permit)
        } else {
            let message = "Обнаружен разговор в " + next.name + "."
            if autoMeetingStatus != message { autoMeetingStatus = message }
            if meetingPromptBundle != next.bundle { meetingPromptBundle = next.bundle }
            if !manualLaunchSetupOpen, !firstLaunchSetupActive, !diagnosticActivityInProgress, let blocker = firstStartBlocker,
               startIssue?.target != blocker.id || startIssue?.message != blocker.detail {
                reportStartIssue(blocker.id)
            }
        }
    }
    @Published var routesOpen=false
    @Published var keysOpen=false
    @Published var detailsOpen=false
    @Published var sources:[Source]=[]
    @Published private(set) var installedSources:[InstalledCallSource]=[]
    @Published private(set) var openingSource:String?
    @Published private(set) var sourceLaunchError:String?

    var sourceSelection:SourceChoice.ID? {
        if autoSource {return .automatic}
        if let source {return .running(source.id)}
        if let saved=manualSourceBundle,installedSources.contains(where:{$0.bundle==saved}) {
            return .installed(saved)
        }
        return nil
    }
    var sourceChoices:[SourceChoice] {
        SourceChoice.catalog(running:sources,installed:installedSources,selected:sourceSelection)
    }
    var sourceTitle:String? {
        if let source {return source.name}
        guard !autoSource,let saved=manualSourceBundle else{return nil}
        return installedSources.first(where:{$0.bundle==saved})?.name
    }
    var canChooseSource:Bool {
        !active && (!checking || keysLoading) && !validatingModelCredential && !testingMic && !testingOutput && !testingModels && openingSource == nil
    }

    func refreshPickerSources() {
        var running = routing.listSources()
        // checkRoutes owns teardown when the captured process disappears.
        // Never introduce duplicate ForEach IDs when its PID was reused.
        if active, let source, !running.contains(where: { $0.id == source.id }) { running.append(source) }
        if running != sources { sources = running }
    }

    func orbSourceTarget(_ choice: SourceChoice.ID) -> Source? {
        switch choice {
        case .automatic: return liveDetectedMeeting
        case .running(let pid): return sources.first { $0.id == pid }
        case .installed: return nil
        }
    }

    func needsSourceConsent(_ target: Source) -> Bool {
        active && !automaticConsentAccepted && sourceConsents.needsConfirmation(for: target, recording: isRecording)
    }

    var sourceHandoffConsentDescription: String {
        let providers = consentedProviders.sorted().joined(separator: ", ")
        return L10n.text("Обработка речи: ") + (providers.isEmpty ? L10n.text("локально") : providers) + "." + L10n.text(reviewConsentDescription) + L10n.text(sharedLoopbackConsentDescription)
    }

    @discardableResult
    func selectOrbSource(_ choice: SourceChoice.ID, confirmed: Source? = nil, confirmedRecording: Bool = false) -> Bool {
        guard active else {
            guard canChooseSource else { return false }
            chooseSource(choice)
            return true
        }
        guard !switchingModels else { return false }
        guard let next = orbSourceTarget(choice) else {
            if choice == .automatic {
                // Keep the current tap and recording until a real replacement exists.
                autoSource = true
                manualSourceBundle = nil
                awaitingLiveAutoSource = true
                return true
            }
            return false
        }
        guard routing.listSources().contains(next), routing.presence(next) == .present else { return false }
        if needsSourceConsent(next) {
            guard confirmed == next,
                  !isRecording || sourceConsents.recorded.contains(next) || confirmedRecording else {
                notice = "Подтверди согласие участников нового звонка на перевод и, если запись включена, на локальную запись."
                return false
            }
        }
        let changing = next != source
        if changing && (heldOutgoingToken != nil || finishingTranslatedTurn || notebookInterrupting || notebookSpeaking) {
            notice = "Сначала закончи текущую реплику, затем меняй приложение звонка."
            return false
        }
        awaitingLiveAutoSource = false
        autoSource = choice == .automatic
        manualSourceBundle = autoSource ? nil : next.bundle
        meetingEnd.resetActivity()
        guard changing else { return true }
        // Incoming tap ownership changes. Do not transmit any queued voice
        // from the previous call into the new one. Keep the recording writer
        // and its independent physical-mic track running.
        closeIncoming()
        if duplex { closeOutgoing() }
        activeSource = next
        sourceID = next.id
        followCallDevices()
        sourceConsents.allowTranslation(next)
        consent = true
        sourceUnavailableSince = nil
        callInputRoute = .unknown
        routeCheckAt = .distantPast
        incomingBudget = RetryBudget()
        outgoingBudget = RetryBudget()
        sharedLoopbackBlocked = false
        handoffRequiresExclusive = duplex
        if isRecording, let recorder {
            do {
                guard let recordingInputs else { throw CallError("Захват записи недоступен.") }
                sourceConsents.allowRecording(next)
                try recordingInputs.replaceIncoming(source: next, writer: recorder)
                recordConsent = true
                recorder.event("source_changed", direction: .incoming, flow: "session", fields: ["app": next.bundle])
            } catch { pauseSessionRecording(error: error.localizedDescription) }
        }
        if duplex { startOutgoing() }
        beginIncomingAfterOutgoing()
        if sharedLoopbackBlocked { notice = sharedLoopbackWarning }
        return true
    }

    func refreshSourceCatalog() {
        let installed=InstalledCallSource.discover(savedBundle:defaults.string(forKey:"bundle"))
        if installedSources != installed {installedSources=installed}
    }

    func chooseSource(_ id:SourceChoice.ID) {
        guard canChooseSource else{return}
        sourceLaunchError=nil
        switch id {
        case .automatic: selectSource(0)
        case .running(let pid): selectSource(pid)
        case .installed(let bundle):
            guard let app=installedSources.first(where:{$0.bundle==bundle}) else{return}
            openingSource=bundle
            Task { [weak self] in
                guard let self else{return}
                defer {self.openingSource=nil}
                do {
                    let configuration=NSWorkspace.OpenConfiguration()
                    configuration.activates=true
                    let launched=try await NSWorkspace.shared.openApplication(at:app.url,configuration:configuration)
                    guard launched.bundleIdentifier == app.bundle else {throw CallError("Открылось другое приложение.")}
                    // Launch completion can precede registration of a regular
                    // application, especially for clients with a startup window.
                    for _ in 0..<24 {
                        let running=Source.list()
                        if let chosen=running.first(where:{$0.id==launched.processIdentifier && $0.bundle==app.bundle}), !self.active {
                            self.sources=running
                            self.selectSource(chosen.id)
                            self.refreshSourceCatalog()
                            self.notice=""
                            return
                        }
                        try await Task.sleep(for:.milliseconds(250))
                    }
                    throw CallError("Приложение запущено, но ещё не появилось в списке источников.")
                } catch {
                    self.sourceLaunchError="Не удалось выбрать "+app.name+". "+error.localizedDescription
                }
            }
        }
    }
    @Published var sourceID:pid_t=0{didSet{if oldValue != sourceID{consent=false;recordConsent=false}}}
    @Published var autoSource=true
    @Published private(set) var anotherVersionRunning=false
    @Published var devices:[Device]=[]
    @Published var speakerUID=""
    @Published var autoSpeaker=true
    @Published var autoMic=true
    @Published var micUID=""
    @Published var virtualUID=""
    @Published var target="ru"
    @Published var outTarget="en"
    @Published var listeningMode:ListeningMode = .originalAndSubtitles{didSet{if !active && oldValue != listeningMode{consent=false}}}
    @Published var outgoingMode:OutgoingMode = .original{didSet{if !active && oldValue != outgoingMode{consent=false}}}
    @Published var subtitlesEnabled=false{didSet{if !active && oldValue != subtitlesEnabled{consent=false}}}
    @Published private(set) var translationPaused=false
    @Published private(set) var testingOutput=false
    @Published private(set) var testingMic=false
    @Published private(set) var micTestLevel:Double=0
    @Published private(set) var micTestStatus="Микрофон ещё не проверен"
    let autoReconnect = true
    @Published private(set) var lastRouteEvent=""
    @Published private(set) var callInputRoute: CallInputRoute = .unknown
    @Published private(set) var outgoingIncident: OutgoingIncident?
    private var sharedLoopbackBlocked = false
    private var handoffRequiresExclusive = false
    var outboundHandoffBlocked: Bool { sharedLoopbackBlocked }
    var outboundHandoffBlockMessage: String? { sharedLoopbackBlocked ? sharedLoopbackWarning : nil }
    var startedAutomatically: Bool { meetingEnd.startedAutomatically }
    private var sharedLoopbackWarning = "Виртуальный микрофон слушает другое приложение. Голос остановлен; отключи другой вход и выбери режим речи заново."

    private func protectOutgoingLoopback(source: Source, loop: AudioDeviceID?) -> Bool {
        let state = routing.loopback(source, loop)
        guard state == .occupied || (handoffRequiresExclusive && state != .exclusiveSelected) else { return !sharedLoopbackBlocked }
        sharedLoopbackWarning = state == .occupied
            ? "Виртуальный микрофон слушает другое или неопознанное приложение. Голос остановлен; отключи другой вход и выбери режим речи заново."
            : "Вход нового звонка через виртуальный микрофон не подтверждён. Голос остановлен; проверь микрофон звонка и выбери режим речи заново."
        if !sharedLoopbackBlocked || outgoing != nil {
            sharedLoopbackBlocked = true
            closeOutgoing()
            outPhase = .failed
            outStatus = sharedLoopbackWarning
            notice = sharedLoopbackWarning
            lastRouteEvent = sharedLoopbackWarning
            rememberOutgoingIncident(sharedLoopbackWarning)
        }
        return false
    }

    private func rememberOutgoingIncident(_ reason: String) {
        outgoingIncident = OutgoingIncident(reason: reason, occurredAt: Date())
        if active { logMonitor(.fault, .outgoing) }
    }

    func acknowledgeOutgoingIncident() {
        outgoingIncident?.acknowledged = true
    }
    private let callMonitor: CallMonitor
    private var nextMonitorSample = 0.0
    private var monitorStates: [Direction: MonitorFlowState] = [:]
    private var monitorStalls: Set<Direction> = []
    var monitorWriteFailed: Bool { callMonitor.writingFailed }
    private var micTestTask:Task<Void,Never>?
    private var micTestContinuation:AsyncStream<CapturedPCM>.Continuation?
    private var incomingRetry:Task<Void,Never>?,outgoingRetry:Task<Void,Never>?
    private var incomingBudget=RetryBudget(),outgoingBudget=RetryBudget()
    private var lastTranslationReload: TimeInterval?
    private var callActivity: NSObjectProtocol?
    private var sessionUptime=0.0
    @Published private(set) var transcriptAvailable=false
    @Published private(set) var liveCaptions = LiveCaptionPhrases()
    private var transcript=TranscriptHistory()
    let transcriptHQ: TranscriptHQ
    let meetingProcessing: MeetingProcessingController
    let notebookReview: NotebookReview

    private let routing: CallRoutingDependencies
    private var deviceFollowing = CallDeviceFollowing()

    private func automaticDeviceIDs(in available: [Device]) -> (mic: AudioDeviceID, output: AudioDeviceID) {
        deviceFollowing.resolve(source: source, observation: source.map { routing.callDevices($0) } ?? .init(),
            devices: available, defaultMic: routing.defaultMic(), defaultOutput: routing.defaultOutput())
    }

    func followCallDevices() {
        let automatic = automaticDeviceIDs(in: devices)
        speakerUID = RouteSelection.output(speakers, selected: speakerUID, automatic: autoSpeaker, defaultID: automatic.output)
        micUID = RouteSelection.choose(mics, selected: micUID, automatic: autoMic, defaultID: automatic.mic)
    }

    func selectSpeaker(_ uid: String?) {
        guard !active, !diagnosticActivityInProgress, uid == nil || speakers.contains(where: { $0.uid == uid }) else { return }
        autoSpeaker = uid == nil
        if let uid { speakerUID = uid } else { followCallDevices() }
        persistPreferences()
    }
    private let voiceMeter: any LocalVoiceMeter
    private let languageStreamDriver: LanguageStreamDriver?
    private let recordingFinalizer: @Sendable (SessionRecording, Bool) async -> Bool
    init(notebookReview: NotebookReview? = nil, previewMicrophoneLevel: Double? = nil, routing: CallRoutingDependencies? = nil, defaults: UserDefaults = .standard, languageStreamDriver: LanguageStreamDriver? = nil, transcriptHQ: TranscriptHQ? = nil, callMonitor: CallMonitor? = nil, voiceMeter: (any LocalVoiceMeter)? = nil, recordingFinalizer: (@Sendable (SessionRecording, Bool) async -> Bool)? = nil) {
        self.voiceMeter = voiceMeter ?? LocalMicrophoneMeter()
        self.callMonitor = callMonitor ?? CallMonitor()
        self.meetingProcessing = MeetingProcessingController(defaults: defaults)
        self.transcriptHQ = transcriptHQ ?? TranscriptHQ(configuration: { try .configured(defaults: defaults) }, currentConsent: { defaults.bool(forKey: Self.automaticConsentKey) }, automaticProcessing: { MeetingProcessingSettings.automatic(defaults: defaults) })
        self.recordingFinalizer = recordingFinalizer ?? { writer, captureFailed in
            await Task.detached(priority: .utility) { writer.finish(captureFailed: captureFailed) }.value
        }
        self.defaults = defaults
        self.languageStreamDriver = languageStreamDriver
        self.automaticConsentAccepted = defaults.bool(forKey: Self.automaticConsentKey)
        self.recordingEnabled = defaults.object(forKey: "voiceLab.calls.recording.v2") as? Bool ?? true
        self.reviewPolicy = NotebookReviewPolicy.stored(in: defaults)
        self.autoMeetingGrants = defaults.dictionary(forKey: "voiceLab.meetingGrants.v1") as? [String: [String]] ?? [:]
        self.ownTranslationVolume = Self.savedMonitorVolume(in: defaults)
        self.routing = routing ?? CallRoutingDependencies()
        self.notebookReview = notebookReview ?? NotebookReview()
        if let previewMicrophoneLevel {
            testingMic = true
            micTestLevel = min(1, max(0, previewMicrophoneLevel))
            micTestStatus = "Говорите в микрофон"
        }
    }
    @Published private(set) var notebookInterrupting = false
    private var interruptKeyboard = false
    private var speechKeyboard = false
    private var resumeNotebookTranslation: UUID?
    private var resumeNotebookMicOpen = false

    var notebookInterruptAvailable: Bool {
        active && duplex && !translationPaused && !switchingModels &&
        (notebookInterrupting || (originalCutAction == .interruptTranslation && !outgoingFallbackActive))
    }

    func toggleNotebookInterrupt() {
        if notebookInterrupting { endNotebookInterrupt(keyboard:interruptKeyboard) }
        else { beginNotebookInterrupt() }
    }
    private var notebookUsage: [String] = []

    private func noteUsage(_ description: String) {
        guard active else { return }
        let seconds = Int(max(0, ProcessInfo.processInfo.systemUptime - sessionUptime))
        notebookUsage.append(String(format:"%02d:%02d",seconds/60,seconds%60) + " " + description)
        if notebookUsage.count > 320 { notebookUsage.removeFirst() }
    }

    func beginNotebookInterrupt(keyboard: Bool = false) {
        guard !notebookInterrupting, notebookInterruptAvailable else { return }
        let resumeContinuous = continuousTranslationRequested
        resumeNotebookMicOpen = !manualMicrophone || talking || manualOpenOnReady == outToken
        interruptWithOriginal()
        guard outgoingMode == .original else { return }
        // Once the translated turn was sealed, the requested destination was already original.
        guard resumeContinuous else { noteUsage("A5: сброс очереди, прямой голос"); return }
        interruptKeyboard = keyboard
        notebookInterrupting = true
        resumeNotebookTranslation = outToken
        noteUsage("A5: временно говорит своим голосом")
    }

    func endNotebookInterrupt(keyboard: Bool = false) {
        guard keyboard == interruptKeyboard, notebookInterrupting else { return }
        let resume = resumeNotebookTranslation == outToken && active && duplex && !translationPaused && outgoingMode == .original
        notebookInterrupting = false
        resumeNotebookTranslation = nil
        if resume {
            if resumeNotebookMicOpen { selectTranslationForSpeech() }
            else { selectOutgoingMode(.translation) }
            noteUsage(outgoingMode == .translation ? "A5: вернулся к переводу" : "A5: не удалось вернуть перевод")
        }
    }

    func toggleNotebookTranslation() {
        if notebookInterrupting { endNotebookInterrupt(keyboard:interruptKeyboard); return }
        guard duplex, !translationPaused, !switchingModels, !finishingTranslatedTurn else { return }
        if outPhase == .failed && outgoingMode == .translation && active { selectTranslationForSpeech(); return }
        if outgoingMode == .translation { selectOutgoingMode(.original) }
        else { selectTranslationForSpeech() }
    }
    @Published var notebookSpeaking = false
    @Published var notebookSpeechText = ""
    private var notebookSpeechFlow: Flow?
    private var notebookSpeechTask: Task<Void,Never>?

    var notebookMicrophoneReady: Bool {
        consentedProviders.contains("OpenAI") && !key.isEmpty && mics.contains { $0.uid == micUID }
    }

    func beginNotebookSpeech(keyboard: Bool = false) {
        guard !notebookSpeaking else { return }
        guard active, !translationPaused else { notice = "Сначала запусти сеанс."; return }
        guard consentedProviders.contains("OpenAI"), !key.isEmpty else { notice = "Для субтитров своей речи нужен разрешённый OpenAI с ключом."; return }
        guard let device = mics.first(where: { $0.uid == micUID }) else { notice = "Выбери физический микрофон в настройках."; return }
        let flow = Flow(rendersAudio:false,engine:.openAICaptions)
        flow.sourceCaptionsOnly = true
        let capture = CameraMic()
        let pair = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(250))
        flow.capture = capture
        flow.continuation = pair.continuation
        noteUsage("A3: субтитры собственной речи при удержании")
        notebookSpeechFlow = flow
        speechKeyboard = keyboard
        notebookSpeaking = true
        notebookSpeechText = "Подключаю микрофон…"
        flow.onCaptionDraft = { [weak self] translated, text in
            if !translated && !text.isEmpty { self?.notebookSpeechText = SubtitleText.tail(text) }
        }
        flow.onFailure = { [weak self] message in self?.endNotebookSpeech(); self?.notice = message }
        notebookSpeechTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await capture.start(device:device,continuation:pair.continuation,packetBytes:1920,
                    onOverflow:{ Task { @MainActor in if !flow.isClosed { flow.failure("Субтитры не успевают за микрофоном. Повтори удержание.") } } },
                    onError:{ message in Task { @MainActor in if !flow.isClosed { flow.failure(message) } } })
                try Task.checkCancellation()
                self.notebookSpeechText = "Слушаю…"
                try await flow.connect(key:self.key,language:self.target,source:self.target)
                try Task.checkCancellation()
                flow.start(pair.stream)
            } catch {
                guard self.notebookSpeechFlow === flow else { return }
                self.endNotebookSpeech()
                self.notice = error.localizedDescription
            }
        }
    }

    func endNotebookSpeech(keyboard: Bool? = nil) {
        guard keyboard == nil || keyboard == speechKeyboard else { return }
        if let flow = notebookSpeechFlow {
            let captured = flow.snapshot().originalText
            if !captured.isEmpty && outgoingMode != .translation { appendTranscript("\n"+captured,direction:.outgoing,translated:false) }
        }
        notebookSpeechTask?.cancel()
        notebookSpeechTask = nil
        notebookSpeechFlow?.close()
        notebookSpeechFlow = nil
        notebookSpeaking = false
        notebookSpeechText = ""
    }

    var captionHistory: [TranscriptHistory.Turn] { transcript.turns }
    private var prePause:(ListeningMode,OutgoingMode,Bool)?
    private var routeCheckAt=Date.distantPast
    private var outgoingGraphReady=false
    private var inDeviceID:AudioDeviceID?
    private var outMicDeviceID:AudioDeviceID?
    private var outLoopDeviceID:AudioDeviceID?
    private var testPlayer:AudioPlayback?
    private var testTask:Task<Void,Never>?
    @Published var inEngine:VoiceEngine = .live{didSet{if oldValue != inEngine && !active{consent=false}}}
    @Published var outEngine:VoiceEngine = .live{didSet{if oldValue != outEngine && !active{consent=false}}}
    @Published var testingModels=false
    @Published var benchmarkText=""
    private var benchmarkTask:Task<Void,Never>?
    @Published var duplex=true{didSet{if oldValue != duplex && !active{consent=false}}}
    @Published private(set) var copilotEnabled=false{didSet{if !active && oldValue != copilotEnabled{consent=false}}}
    @Published var manualMicrophone=false
    @Published var failOpenOriginal=true
    @Published private(set) var outgoingFallbackActive=false
    @Published private(set) var talking=false
    @Published private(set) var fastWarmReady=false
    @Published private var heldOutgoingToken: UUID?
    private struct CallTranslationPress {
        let began: TimeInterval
        let token: UUID
        let intent: CallTranslationPressPolicy.Intent
        let keyboard: Bool
    }
    @Published private var callTranslationPress: CallTranslationPress?
    private struct IncomingTranslationPress {
        let began: TimeInterval
        let token: UUID
        let intent: CallTranslationPressPolicy.Intent
        let keyboard: Bool
        let mode: ListeningMode
        let subtitles: Bool
    }
    private var incomingTranslationPress: IncomingTranslationPress?
    @Published private(set) var commandHoldActive = false
    private var commandHoldToken: UUID?
    var callTranslationHeld: Bool { commandHoldActive || heldOutgoingToken != nil }

    @Published private(set) var localVoiceLevel: Double = 0
    @Published private(set) var localVoiceFeedbackActive = false
    private var voiceFeedbackOwners: Set<LocalVoiceFeedbackOwner> = []
    private var voiceFeedbackGeneration = UUID()
    private var voiceFeedbackDevice: Device?
    private var voiceFeedbackWatchdog: Task<Void, Never>?
    var orbVoiceLevel: Double { testingMic ? micTestLevel : localVoiceFeedbackActive ? localVoiceLevel : outStats.inputLevel }
    var orbMicrophoneFeedback: Bool { testingMic || localVoiceFeedbackActive }

    /// Key ownership outlives outgoing flow replacement and cloud failures.
    func beginLocalVoiceFeedback(_ owner: LocalVoiceFeedbackOwner) {
        guard callTranslationGestureAvailable, voiceFeedbackOwners.insert(owner).inserted else { return }
        refreshLocalVoiceFeedback()
        voiceFeedbackWatchdog?.cancel()
        voiceFeedbackWatchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(Self.holdWatchdogSeconds)) } catch { return }
            self?.cancelLocalVoiceFeedback()
        }
    }

    func endLocalVoiceFeedback(_ owner: LocalVoiceFeedbackOwner) {
        voiceFeedbackOwners.remove(owner)
        if voiceFeedbackOwners.isEmpty { cancelLocalVoiceFeedback() }
    }

    private func refreshLocalVoiceFeedback() {
        guard !voiceFeedbackOwners.isEmpty else { return }
        let mic = mics.first { $0.uid == micUID }
        guard mic != voiceFeedbackDevice else { return }
        voiceFeedbackGeneration = UUID()
        let generation = voiceFeedbackGeneration
        voiceMeter.stop()
        voiceFeedbackDevice = mic
        localVoiceLevel = 0
        localVoiceFeedbackActive = mic != nil
        if let mic {
            voiceMeter.start(device: mic) { [weak self] level in
                guard let self, self.voiceFeedbackGeneration == generation, !self.voiceFeedbackOwners.isEmpty else { return }
                self.localVoiceLevel = level.isFinite ? min(1, max(0, level)) : 0
            }
        }
    }

    private func cancelLocalVoiceFeedback() {
        voiceFeedbackGeneration = UUID()
        voiceFeedbackOwners.removeAll()
        voiceFeedbackWatchdog?.cancel(); voiceFeedbackWatchdog = nil
        voiceMeter.stop(); voiceFeedbackDevice = nil
        localVoiceFeedbackActive = false; localVoiceLevel = 0
    }

    /// Bare Command is temporary. Holding it while continuous translation is
    /// already on does not take ownership of that existing user choice.
    @discardableResult func beginCommandTranslationHold() -> String? {
        guard !commandHoldActive, callTranslationPress == nil else { return nil }
        guard callTranslationGestureAvailable else { return nil }
        beginLocalVoiceFeedback(.command)
        guard outgoingMode == .original, !finishingTranslatedTurn else { return nil }
        if let message = beginHeldTranslation() { return message }
        guard heldOutgoingToken != nil else { return nil }
        commandHoldToken = outToken
        commandHoldActive = true
        return nil
    }

    func endCommandTranslationHold() {
        endLocalVoiceFeedback(.command)
        let token = commandHoldToken
        commandHoldToken = nil
        commandHoldActive = false
        guard token == outToken, active, !translationPaused else { return }
        if heldOutgoingToken != nil { endHeldTranslation() }
        else if outgoingMode == .translation { selectOutgoingMode(.original) }
    }
    private var queuedContinuousTranslation: Bool { outgoing?.fastGate?.hasLatchedQueuedTurn == true }
    private var continuousTranslationRequested: Bool {
        notebookInterrupting || queuedContinuousTranslation ||
            QuickOutgoingPolicy.resumesAfterInterrupt(mode: outgoingMode, finishing: finishingTranslatedTurn,
                manualTurn: callTranslationHeld || outgoing?.isHeldFastTurn == true)
    }
    var callTranslationGestureAvailable: Bool {
        active && duplex && !translationPaused && !switchingModels && outgoingMode != .muted && !notebookInterrupting
    }
    var callTranslationStatus: String {
        if notebookInterrupting { return "Пауза" }
        if outPhase == .failed || outgoing?.fastCloudFailure != nil { return "Сбой" }
        if callTranslationHeld { return "Держу" }
        if queuedContinuousTranslation { return "Вкл." }
        if finishingTranslatedTurn { return "Завершаю" }
        return outgoingMode == .translation ? "Вкл." : "Выкл."
    }
    var callInterruptHint: String {
        if notebookInterrupting { return "Отпусти для возврата" }
        return continuousTranslationRequested
            ? "Удерживай для своего голоса" : "Нажми для остановки"
    }
    var callTranslationHint: String {
        if notebookInterrupting { return "Отпусти «Перебить»" }
        if outPhase == .failed || outgoing?.fastCloudFailure != nil { return "Нажми для повтора" }
        if callTranslationHeld { return "Отпусти для завершения" }
        if queuedContinuousTranslation { return "Постоянный · в очереди" }
        if finishingTranslatedTurn { return "Доигрываю перевод…" }
        if outgoingMode == .translation { return "Постоянный перевод" }
        return "Нажми или удерживай"
    }
    var callPanelStatus: String {
        if translationPaused { return "Перевод на паузе" }
        if notebookInterrupting { return "Сейчас твой голос" }
        if outPhase == .failed || outgoing?.fastCloudFailure != nil { return "Проверь подключение" }
        if callTranslationHeld {
            return outPhase == .connecting || outgoing?.fastRoute == .pending ? "Запоминаю речь…" : "Говори по-русски"
        }
        if finishingTranslatedTurn { return "Доигрываю перевод…" }
        if outgoingMode == .translation {
            return active ? (outPhase == .connecting || outgoing?.fastRoute == .pending ? "Подключаю перевод…" : "Собеседник слышит " + outTarget.uppercased()) : "Перевод выбран"
        }
        if listeningMode.playsAudio { return inPhase == .failed ? "Сбой входящего перевода" : "Слышу перевод · " + target.uppercased() }
        if subtitlesEnabled { return inPhase == .failed ? "Сбой субтитров" : "Субтитры включены" }
        return ownTranslationVolume > 0 ? "Твой голос · громкость настроена" : "Всё выключено"
    }

    @discardableResult func beginCallTranslationPress(keyboard: Bool = false, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard callTranslationPress == nil, !callTranslationHeld else { return nil }
        guard callTranslationGestureAvailable else {
            return active ? "Перевод сейчас недоступен. Проверь микрофон и состояние сеанса." : "Сначала запусти сеанс."
        }
        beginLocalVoiceFeedback(keyboard ? .keyboard : .button)
        let intent: CallTranslationPressPolicy.Intent
        if outgoingMode == .translation && outPhase == .failed { intent = .retry }
        else if continuousTranslationRequested { intent = .stop }
        else if canHoldTranslation || finishingTranslatedTurn {
            if let error = beginHeldTranslation() { return error }
            guard heldOutgoingToken != nil else { return notice }
            intent = .start
        } else { return "Дождись подключения микрофона и нажми снова." }
        callTranslationPress = CallTranslationPress(began: now, token: outToken, intent: intent, keyboard: keyboard)
        return nil
    }

    @discardableResult func endCallTranslationPress(completed: Bool, keyboard: Bool = false, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        endLocalVoiceFeedback(keyboard ? .keyboard : .button)
        guard let press = callTranslationPress, press.keyboard == keyboard else { return nil }
        callTranslationPress = nil
        guard press.token == outToken, active, !translationPaused else { return nil }
        let release = CallTranslationPressPolicy.release(press.intent, duration: now - press.began, completed: completed)
        return completeCallTranslationPress(press.intent, release: release)
    }

    private func completeCallTranslationPress(_ intent: CallTranslationPressPolicy.Intent, release: CallTranslationPressPolicy.Release) -> String? {
        switch release {
        case .latch:
            guard heldOutgoingToken == outToken else { return nil }
            // Warm flows must latch their buffered turn; ordinary engines
            // already have an open translation route and only release ownership.
            if outgoing?.fastGate != nil, outgoing?.latchFastTranslation() != true {
                endHeldTranslation()
                return notice
            }
            heldOutgoingToken = nil
            logMonitor(.holdUp, .outgoing)
            notice = "Постоянный перевод включён."
        case .finish: endHeldTranslation()
        case .toggle:
            switch intent {
            case .stop:
                if queuedContinuousTranslation {
                    _ = outgoing?.fastGate?.sealQueuedHold()
                    // The queued request now has its release boundary.
                    objectWillChange.send()
                } else if continuousTranslationRequested {
                    toggleNotebookTranslation()
                }
            case .retry: if outgoingMode == .translation && outPhase == .failed { toggleNotebookTranslation() }
            case .start: break
            }
        case .none: break
        }
        return nil
    }

    private var manualOpenOnReady: UUID?
    private var fastWarm:Flow?
    private var fastWarmTask:Task<Void,Never>?
    private var fastWarmID=UUID()
    private var warmOnDemand = false
    private var fastWarmFailures=0
    private var fastWarmLastAttempt=0.0
    private var fastTalkEligible:Bool{copilotEnabled && duplex && outEngine.supportsWarmMicrophone && !manualMicrophone && !translationPaused}
    var fastTalkEnabled:Bool{active && outgoing?.fastRoute != nil}
    var heldTranslationFailed: Bool { outgoing?.fastCloudFailure != nil }
    var finishingTranslatedTurn: Bool {
        guard outgoing?.fastCloudFailure == nil else { return false }
        return QuickOutgoingPolicy.finishingTurn(route: outgoing?.fastRoute, sealed: outgoing?.fastGate?.turnSealed == true)
    }
    var fastTalkActionTitle:String{
        if finishingTranslatedTurn {
            return outgoing?.pendingVoice == true ? "Доигрываю перевод…" : "Жду ответ модели…"
        }
        if outgoing?.fastCloudFailure != nil { return "Вернуть мой голос" }
        if manualMicrophone && outgoingMode == .translation{return talking ? "Закончить речь":"Тап и говори"}
        switch outgoing?.fastRoute{
        case .original:return "Тап и говори"
        case .pending, .translation:return "Выключить перевод"
        case .draining:return "Доигрываю перевод…"
        default:return outgoingMode == .translation ? "Мой голос":"Перевести"
        }
    }


    @Published var consent=false
    @Published var recordConsent=false{didSet{if !active && oldValue != recordConsent{consent=false}}}
    @Published var recordingState="Запись включится после разрешения подключения к звонкам"
    @Published private(set) var isRecording = false
    private var recordingGeneration = UUID()
    private var savingRecordings: [UUID: (SessionRecording, Bool)] = [:]
    private var recorder:SessionRecording?
    private var recordingInputs: (any RecordingInputs)?
    private func startOriginalRecordingTracks(_ writer: SessionRecording) throws {
        guard let source, let microphone = mics.first(where: { $0.uid == micUID }) else {
            throw CallError("Для записи выбери приложение звонка и физический микрофон.")
        }
        let inputs = routing.makeRecordingInputs()
        recordingInputs = inputs
        try inputs.start(source: source, mic: microphone, writer: writer)
    }
    private func stopOriginalRecordingTracks() {
        recordingInputs?.stop()
        recordingInputs = nil
    }

    @Published var active=false
    private(set) var activitySessionID: UUID?
    @Published var validatingModelCredential = false
    @Published var credentialCapabilities: [StudioCredential: CredentialCapabilityState] = [:] {
        didSet { if !active && oldValue != credentialCapabilities { consent = false } }
    }
    @Published var checking=false
    @Published private(set) var keysLoading=false
    @Published private var flowPresentation = CallFlowPresentation()
    var inStatus: String {
        get { flowPresentation.incoming.status }
        set { if inStatus != newValue { flowPresentation.incoming.status = newValue } }
    }
    var outStatus: String {
        get { flowPresentation.outgoing.status }
        set { if outStatus != newValue { flowPresentation.outgoing.status = newValue } }
    }
    var inStats: FlowStats {
        get { flowPresentation.incoming.stats }
        set { flowPresentation.incoming.stats = newValue }
    }
    var outStats: FlowStats {
        get { flowPresentation.outgoing.stats }
        set { flowPresentation.outgoing.stats = newValue }
    }
    var inPhase: Phase {
        get { flowPresentation.incoming.phase }
        set { if inPhase != newValue { flowPresentation.incoming.phase = newValue } }
    }
    var outPhase: Phase {
        get { flowPresentation.outgoing.phase }
        set { if outPhase != newValue { flowPresentation.outgoing.phase = newValue } }
    }
    @Published var volume=0.9{didSet{incoming?.playback?.volume=Float(volume)}}
    @Published var ownTranslationVolume = 0.0 {
        didSet {
            defaults.set(ownTranslationVolume, forKey: "studio.monitor.volume")
            let audible = ownTranslationVolume > 0 ? ownTranslationVolume : oldValue
            if audible > 0 { defaults.set(audible, forKey: "studio.monitor.lastAudible") }
            updateOutgoingMonitor()
        }
    }
    @Published private(set) var monitorDucked = false
    static func monitorOutputGain(_ level: Double, ducked: Bool) -> Float {
        Float(level * (ducked ? 0.25 : 1))
    }
    func setMonitorDucked(_ pressed: Bool) {
        guard monitorDucked != pressed else { return }
        monitorDucked = pressed
        updateOutgoingMonitor()
    }
    var showsOwnMonitorSlider: Bool { duplex && (outgoingMode == .translation || heldOutgoingToken != nil || finishingTranslatedTurn) }
    private static func savedMonitorVolume(in defaults: UserDefaults) -> Double {
        for key in ["studio.monitor.volume", "studio.monitor.lastAudible", "studio.monitor.gain", "ownTranslationVolume"] {
            if let level = defaults.object(forKey: key) as? Double, (0...1).contains(level) { return level }
        }
        return 0.3
    }
    func toggleOwnMonitor() {
        guard duplex else { return }
        let previous = defaults.double(forKey: "studio.monitor.lastAudible")
        ownTranslationVolume = ownTranslationVolume > 0 ? 0 : (previous > 0 && previous <= 1 ? previous : 0.3)
    }
    /// Changes the saved listening level, never the temporary 25% hold gain.
    @discardableResult func stepOwnTranslationVolume(_ steps: Int) -> Double {
        let current = ownTranslationVolume.isFinite ? min(1, max(0, ownTranslationVolume)) : 0
        let change = Double(min(20, max(-20, steps))) * 0.05
        let next = min(1, max(0, ((current + change) * 100).rounded() / 100))
        if ownTranslationVolume != next { ownTranslationVolume = next }
        return next
    }
    @Published private(set) var monitorUnavailable = false
    var monitorDevice: Device? { speakers.first { $0.uid == speakerUID } }
    private func updateOutgoingMonitor() {
        guard outgoingGraphReady else { return }
        outgoing?.playback?.configureMonitor(device: monitorDevice, gain: Self.monitorOutputGain(ownTranslationVolume,ducked:monitorDucked))
    }
    @Published var notice="Выберите приложение звонка."
    private var incoming:Flow?,outgoing:Flow?
    private var inTask:Task<Void,Never>?,outTask:Task<Void,Never>?,heartbeat:Task<Void,Never>?
    private var inToken=UUID(),outToken=UUID()
    private var initialized=false
    private var sleepObserver: NSObjectProtocol?
    private var accumulatedCost:Double=0
    private var inLastAccounted:Double=0,outLastAccounted:Double=0
    var elevenVoiceSettings: ElevenVoiceSettings { ElevenVoiceSettings(defaults: defaults) }
    func saveElevenVoice(id: String, name: String) throws {
        guard canManageCredentials else { throw CallError("Останови сеанс перед сменой голоса.") }
        let settings = try ElevenVoiceSettings(id: id, name: name)
        objectWillChange.send()
        settings.save(in: defaults)
    }

    private let defaults: UserDefaults

    var speakers:[Device]{devices.filter{$0.speaker}}
    var mics:[Device]{devices.filter{$0.microphone}}
    var virtuals:[Device]{devices.filter{$0.loopback}}
    var incomingCloudEngine: VoiceEngine? { listeningMode.incomingEngine(subtitles: subtitlesEnabled, voice: inEngine, recognizer: captionRecognizer) }
    var cost:Double{accumulatedCost+max(0,inStats.sent-inLastAccounted)/60*(incoming?.engine.rate ?? incomingCloudEngine?.rate ?? 0)+max(0,outStats.sent-outLastAccounted)/60*outEngine.rate}
    var selectedEngines:Set<VoiceEngine>{
        var engines:Set<VoiceEngine>=[]
        if let incomingCloudEngine { engines.insert(incomingCloudEngine) }
        if QuickOutgoingPolicy.expectsOutgoingCloud(mode:outgoingMode,copilot:copilotEnabled,duplex:duplex){engines.insert(outEngine)}
        return engines
    }
    func keyForEngine(_ engine:VoiceEngine)->String{
        if let provider=engine.expansion{
            switch provider{case .soniox:return sonioxKey;case .pinch:return pinchKey;case .byteplus:return byteplusKey;case .deepl:return deeplKey;case .elevenNative:return elevenKey}
        }
        switch engine.external{case .gemini:return geminiKey;case .qwen:return qwenKey;case .palabra,.palabraDelta2:return palabraKey;case nil:return key}
    }
    func hasCredential(_ engine:VoiceEngine)->Bool{
        if engine.isCascade{return !elevenKey.isEmpty && !textKey.isEmpty}
        if engine == .qwen{return !qwenKey.isEmpty && ExternalTranslation.validWorkspace(qwenWorkspace)}
        return !keyForEngine(engine).isEmpty
    }
    func credentialReady(_ engine:VoiceEngine)->Bool{
        hasCredential(engine) && (!engine.requiresDuplexValidation || validatedExpansion.contains(engine)) && credentialCapabilitiesPermit(engine)
    }
    func acceptCredentialProof(_ proof: ProviderValidation.Proof) {
        guard proof.matches(key: keyForEngine(proof.engine), workspace: qwenWorkspace) else { return }
        validatedExpansion.insert(proof.engine)
        expansionStatus[proof.engine] = "RU ↔ EN ✓"
        ProviderValidation.save(proof)
    }

    func revokeCredentialProof(_ engine: VoiceEngine) {
        invalidateExpansion(engine)
        ProviderValidation.clear(engine: engine)
    }

    @Published private(set) var connectedModel: VoiceEngine?
    private var clearConnectedModel: Task<Void, Never>?
    func announceConnectedModel(_ model: VoiceEngine) {
        clearConnectedModel?.cancel()
        connectedModel = model
        clearConnectedModel = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.connectedModel = nil }
        }
    }
    func preflightStatus(for engine: VoiceEngine) -> String {
        if let status = expansionStatus[engine] { return status }
        if engine == .qwen, !qwenKey.isEmpty, !ExternalTranslation.validWorkspace(qwenWorkspace) {
            return "Нужен Workspace ID"
        }
        return hasCredential(engine) ? "Нужен тест" : "Нет ключа"
    }
    func restorableEngine(_ raw: String?) -> VoiceEngine? {
        guard let raw, let engine = VoiceEngine.liveChoices.first(where: { $0.selectionKey == raw }),
              !engine.requiresDuplexValidation || credentialReady(engine) else { return nil }
        return engine
    }
    func modelAvailableForLiveSwitch(_ engine: VoiceEngine) -> Bool {
        !active || engine.providerNames.isSubset(of: consentedProviders)
    }
    var eligibleTranslationProviders:Set<String>{
        let engines = comparisonEnabled ? selectedEngines.union(VoiceEngine.liveChoices.filter { credentialReady($0) }) : selectedEngines
        return engines.reduce(into:Set<String>()){$0.formUnion($1.providerNames)}
    }
    var eligibleProviders:Set<String>{
        var providers = eligibleTranslationProviders
        if reviewPolicy.sendsToOpenAI { providers.insert("OpenAI") }
        return providers
    }
    var configuredModelCount:Int{VoiceEngine.liveChoices.filter{credentialReady($0)}.count}
    var missingProviderLabels:[String]{selectedEngines.filter{!credentialReady($0)}.map{$0.title}.sorted()}
    func saveComparisonKeys(){
        guard canManageCredentials else{return}
        do{
            for (name,value) in [("gemini",geminiKey),("qwen",qwenKey),("soniox",sonioxKey),("pinch",pinchKey),("byteplus",byteplusKey),("deepl",deeplKey)]{
                let trimmed=value.trimmingCharacters(in:.whitespacesAndNewlines)
                if !trimmed.isEmpty{try KeyStore.saveProvider(trimmed,name:name)}
            }
            geminiKey=geminiKey.trimmingCharacters(in:.whitespacesAndNewlines)
            qwenKey=qwenKey.trimmingCharacters(in:.whitespacesAndNewlines)
            sonioxKey=sonioxKey.trimmingCharacters(in:.whitespacesAndNewlines)
            pinchKey=pinchKey.trimmingCharacters(in:.whitespacesAndNewlines)
            byteplusKey=byteplusKey.trimmingCharacters(in:.whitespacesAndNewlines)
            deeplKey=deeplKey.trimmingCharacters(in:.whitespacesAndNewlines)
            palabraKey=palabraKey.trimmingCharacters(in:.whitespacesAndNewlines)
            qwenWorkspace=qwenWorkspace.trimmingCharacters(in:.whitespacesAndNewlines)
            defaults.set(qwenWorkspace,forKey:"qwenWorkspace")
            consent=false;notice="Ключи дополнительных провайдеров сохранены."
        }catch{notice="Не удалось сохранить ключи провайдеров."}
    }
    var microphoneAuthorization: () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) }
    @Published var startIssue: CallReadiness.Issue?
    var credentialsReady:Bool{selectedEngines.allSatisfy{credentialReady($0)}}
    var readyBeforeConsent:Bool {
        !active && openingSource == nil && !diagnosticActivityInProgress && !callReadiness.contains { $0.id != .consent && $0.blocksStart }
    }
    var canStart:Bool{readyBeforeConsent && callConsentGranted}

    var currentPreset:StudioPreset?{
        if copilotEnabled && duplex && listeningMode == .originalAndSubtitles && subtitlesEnabled && outgoingMode != .muted{return .languageCopilot}
        return StudioPreset.allCases.first{ $0 != .languageCopilot && $0.incoming==listeningMode && $0.outgoing==outgoingMode && $0.subtitles==subtitlesEnabled && (duplex || $0.outgoing != .translation) }
    }
    var source:Source?{Source.selected(active: active, pinned: activeSource, catalog: sources, pid: sourceID)}
    func restoreCallTransmissionPreference() {
        // The bundled call route is always available. Preserve an old disabled
        // route as an ordinary mute, so the visible microphone control can undo it.
        if defaults.object(forKey: "duplex") as? Bool == false {
            defaults.set(true, forKey: "duplex")
            defaults.set(OutgoingMode.muted.rawValue, forKey: "outgoingMode")
        }
        duplex = true
        // A deliberately muted microphone stays muted. Translated modes belong to one call.
        outgoingMode = defaults.string(forKey: "outgoingMode") == OutgoingMode.muted.rawValue ? .muted : .original
    }
    func initialize(){
        guard !initialized else{return}
        initialized=true
        // Property observers must not persist a partially restored profile.
        keysLoading=true;checking=true
        qwenWorkspace=defaults.string(forKey:"qwenWorkspace") ?? ""
        if let stored = defaults.string(forKey: "captionRecognizer") {
            captionRecognizer = SelectableModel.choices(for: .captionTranscription).first { $0.engine.rawValue == stored }?.engine
        } else {
            captionRecognizer = defaults.bool(forKey: "separateCaptionModel") ? .openAICaptions : nil
        }
        comparisonEnabled=defaults.object(forKey:"comparisonEnabled") as? Bool ?? true
        autoSource=true
        autoSpeaker=defaults.object(forKey:"autoSpeaker") as? Bool ?? true
        autoMic=defaults.object(forKey:"autoMic") as? Bool ?? true
        failOpenOriginal=defaults.object(forKey:"failOpenOriginal") as? Bool ?? true
        restoreCallTransmissionPreference()
        volume=max(0.05,min(1,defaults.object(forKey:"volume") as? Double ?? 0.9))
        if let s=defaults.string(forKey:"speakerUID"){speakerUID=s}
        if let s=defaults.string(forKey:"micUID"){micUID=s}
        if let s=defaults.string(forKey:"virtualUID"){virtualUID=s}
        if let s=defaults.string(forKey:"target"){target=s}
        if let s=defaults.string(forKey:"outTarget"){outTarget=s}
        // Hold-to-translate is a built-in interaction, not a saved feature gate.
        // Ignore legacy opt-outs, including the old tap-only microphone mode.
        manualMicrophone=false
        copilotEnabled=duplex
        let savedIn=defaults.string(forKey:"inEngine"),savedOut=defaults.string(forKey:"outEngine")
        // SecItemCopyMatching may synchronously request the user's Keychain
        // approval. Never call it on the SwiftUI/AppKit main actor at startup.
        refresh()
        notice="Загружаем ключи из Связки ключей. Если macOS спросит разрешение, подтверди его."
        // Sleep kills taps, BlackHole and sockets. Fail open: stop and return
        // the original call audio; never restart a paid session on wake.
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                self.stop("Mac ушёл в сон — перевод остановлен, оригинал звонка возвращён. После пробуждения начни сеанс заново.")
            }
        }
        // The Keychain prompt can hide behind other windows; say so instead
        // of an endless "loading" state. Loading itself is not cut short:
        // clearing keysLoading early would let saveSettings persist a partial profile.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, self.keysLoading else { return }
            self.notice = "Связка ключей ждёт подтверждения. Найди окно macOS «Связка ключей» (может быть за другими окнами) и нажми «Разрешить»."
        }
        Task{[weak self] in
            let loaded=await Task.detached(priority:.userInitiated){
                var values=["openai":KeyStore.load()]
                // Gemini is historical and cannot be selected; don't trigger
                // an unnecessary Keychain prompt for its archived key.
                for name in ["eleven","responses","qwen","soniox","pinch","byteplus","deepl"]{
                    values[name]=KeyStore.loadProvider(name)
                }
                return values
            }.value
            guard let self else{return}
            self.key=loaded["openai"] ?? ""
            self.elevenKey=loaded["eleven"] ?? "";self.textKey=loaded["responses"] ?? ""
            self.qwenKey=loaded["qwen"] ?? "";self.sonioxKey=loaded["soniox"] ?? ""
            self.pinchKey=loaded["pinch"] ?? "";self.byteplusKey=loaded["byteplus"] ?? "";self.deeplKey=loaded["deepl"] ?? ""
            for slot in StudioCredential.allCases {
                if let state = ProviderValidation.loadCapabilities(slot, key: self[keyPath: slot.field], workspace: self.qwenWorkspace) {
                    self.credentialCapabilities[slot] = state
                }
            }
            for engine in VoiceEngine.liveChoices where engine.requiresDuplexValidation {
                if ProviderValidation.stored(engine:engine,key:self.keyForEngine(engine),workspace:self.qwenWorkspace){
                    self.validatedExpansion.insert(engine);self.expansionStatus[engine]="RU ↔ EN ✓"
                }
            }
            if let saved=self.restorableEngine(savedIn) ?? self.restorableEngine(savedOut) {
                self.inEngine=saved; self.outEngine=saved
            }
            self.keysLoading=false;self.checking=false;self.notice="";self.refresh()
        }
    }
    func refresh(quiet:Bool=false){
        guard !active else{return}
        let previousSource=source, oldSource=sourceID
        anotherVersionRunning=NSWorkspace.shared.runningApplications.contains{app in
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
            (app.bundleIdentifier?.hasPrefix("local.vladimir.livecalltranslator") ?? false)
        }
        sources=Source.list();refreshSourceCatalog();devices=HAL.devices()
        if autoSource {
            sourceID = detectedMeeting.flatMap { sources.contains($0) ? $0.id : nil } ?? 0
        } else if !sources.contains(where: { $0.id == sourceID && $0.bundle == manualSourceBundle }) {
            sourceID = sources.first(where: { $0.bundle == manualSourceBundle })?.id ?? 0
        }
        followCallDevices()
        // Preserve an explicitly selected missing loop; switching to another
        // virtual device would silently break the calling application's mic.
        if virtualUID.isEmpty{virtualUID=VirtualMicrophone.preferred(in:virtuals)?.uid ?? ""}
        if previousSource != source {consent=false;recordConsent=false}
        if !quiet{
            if sources.isEmpty || sourceID==0 {if notice.isEmpty || oldSource != sourceID{notice="Откройте Zoom, Meet или выберите приложение."}}
            else if notice=="Выберите приложение звонка." || notice=="Откройте Zoom, Meet или выберите приложение."{notice=""}
        }
    }
    func selectSource(_ pid:pid_t){
        guard !active, pid == 0 || sources.contains(where:{$0.id==pid}) else{return}
        detectedMeeting = nil
        meetingPromptBundle = nil
        meetingTracker = MeetingTracker()
        autoSource=(pid==0)
        manualSourceBundle = sources.first(where: { $0.id == pid })?.bundle
        if pid == 0 { sourceID = 0; consent = false; refresh(); pollAutoMeeting() }
        else { sourceID = pid; consent = false; followCallDevices() }
        saveSettings()
    }
    func saveProviderKeys(){
        guard canManageCredentials else{return}
        do{
            elevenKey=elevenKey.trimmingCharacters(in:.whitespacesAndNewlines);textKey=textKey.trimmingCharacters(in:.whitespacesAndNewlines)
            if !elevenKey.isEmpty{try KeyStore.saveProvider(elevenKey,name:"eleven")}
            if !textKey.isEmpty{try KeyStore.saveProvider(textKey,name:"responses")}
            notice="Ключи провайдеров сохранены в Связке ключей."
        }catch{notice=error.localizedDescription}
    }
    func forgetProviderKeys(){
        guard canManageCredentials else{return}
        KeyStore.forgetProvider("eleven");KeyStore.forgetProvider("responses")
        elevenKey="";textKey="";notice="Ключи этой версии удалены."
    }
    @Published private(set) var callProbeStatus = ""
    func testOutput(callProbe: Bool = false){
        guard canManageCredentials else{return}
        refresh()
        guard !anotherVersionRunning else{notice="Закройте предыдущую версию, прежде чем проверять аудио.";return}
        let selected = callProbe ? virtuals.first { $0.uid == virtualUID && $0.loopback } : speakers.first { $0.uid == speakerUID }
        guard let dev=selected else {
            if callProbe { callProbeStatus="Выбери виртуальный микрофон." }
            else { notice="Выберите физические наушники или динамики." }
            return
        }
        testingOutput=true
        if callProbe { callProbeStatus="Отправляю английский вопрос в "+dev.name+"…" }
        else { notice="Проверка: должен быть слышен короткий тихий сигнал." }
        testTask=Task{[weak self] in
            guard let self else{return}
            defer{self.testPlayer?.stop();self.testPlayer=nil;self.testingOutput=false;self.testTask=nil}
            do{
                let player=AudioPlayback(outputDevice:dev.id,policy:callProbe ? .accuracy : .fast);self.testPlayer=player;player.volume=callProbe ? 1 : 0.45
                try player.prepare()
                if callProbe {
                    let pcm = try ProviderSmoke.rawPCM("en")
                    try player.play(pcm)
                    let deadline = ContinuousClock.now.advanced(by:.seconds(Double(pcm.count)/48000 + 3))
                    while player.lastRenderedVoiceAt == nil && ContinuousClock.now < deadline {
                        try await Task.sleep(for:.milliseconds(80))
                    }
                    self.callProbeStatus = player.lastRenderedVoiceAt != nil
                        ? "Вопрос о языке бэкенда проигран в "+dev.name+". Проверь слова на стороне звонка."
                        : "Драйвер не подтвердил вывод. Проверь виртуальный микрофон."
                    return
                }
                let pcm=AudioCodec.encode((0..<12000).map{i in
                    let edge=min(1.0,min(Double(i)/700,Double(11999-i)/700))
                    return Float(sin(Double(i)*2*Double.pi*660/24000)*0.12*edge)
                })
                try player.play(pcm)
                try? await Task.sleep(for:.seconds(1.4))
                self.notice=player.lastRenderedVoiceAt != nil ? "Драйвер завершил воспроизведение. Если сигнала не было слышно, проверьте громкость наушников." : "Нет подтверждения воспроизведения. Выберите выход повторно."
            }catch{
                if callProbe { self.callProbeStatus="Проверка входа звонка: "+error.localizedDescription }
                else { self.notice="Проверка аудио: "+error.localizedDescription }
            }
        }
    }
    // Explicit, short, local-only microphone meter. No API, player, virtual mic,
    // persistent file, or transcript is created.
    func testMicrophone(){
        guard canManageCredentials else{return}
        refresh()
        guard !anotherVersionRunning else{micTestStatus="Закройте предыдущую версию Metaxy.";return}
        guard let device=mics.first(where:{$0.uid==micUID}) else{micTestStatus="Выберите физический микрофон.";return}
        testingMic=true;micTestLevel=0;micTestStatus="Разрешите микрофон, затем говорите 5 секунд."
        let capture=CameraMic()
        let pair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingNewest(12))
        micTestContinuation=pair.continuation
        micTestTask=Task{[weak self] in
            guard let self else{return}
            defer{capture.stop();self.micTestContinuation=nil;self.micTestTask=nil;self.testingMic=false;self.micTestLevel=0}
            do{
                try await capture.start(device:device,continuation:pair.continuation,onError:{_ in pair.continuation.finish()})
                try Task.checkCancellation()
                self.micTestStatus="Говорите обычным голосом — микрофон проверяется локально."
                let deadline=Task{try? await Task.sleep(for:.seconds(5));if !Task.isCancelled{pair.continuation.finish()}}
                defer{deadline.cancel()}
                var peak=0.0,frames=0
                for await packet in pair.stream{
                    try Task.checkCancellation()
                    let level=packet.analysis.level;peak=max(peak,level);frames+=1;self.micTestLevel=level
                }
                try Task.checkCancellation()
                self.micTestStatus=frames==0 ? "Аудиофреймы не получены. Проверьте разрешение и устройство." : (peak>0.24 ? "Сигнал микрофона получен. В API ничего не отправлено." : "Аудиофреймы есть, но речь не обнаружена. Повторите тест.")
            }catch is CancellationError{self.micTestStatus="Проверка микрофона остановлена."}
            catch{self.micTestStatus="Микрофон: "+error.localizedDescription}
        }
    }
    func cancelMicrophoneTest(){
        guard testingMic else{return}
        micTestStatus="Останавливаем локальную проверку…";micTestTask?.cancel();micTestContinuation?.finish()
    }
    var diagnosticReport:String{
        func route(_ list:[Device],_ uid:String)->String{
            guard let d=list.first(where:{$0.uid==uid}) else{return L10n.text("недоступен")}
            // No custom device name, serial, UID, meeting title or participant data.
            return L10n.text("доступен · входов \(d.input), выходов \(d.output), транспорт \(d.transport)")
        }
        func stats(_ value:FlowStats)->String{
            let latency=value.firstVoiceLatency.map{String(format:"%.2f", $0)} ?? L10n.text("нет")
            let rendered=value.firstRenderLatency.map{String(format:"%.2f", $0)} ?? L10n.text("нет")
            let common=String(format:L10n.text("отправлено %.1f с; PCM API %.1f с; очередь аудиовыхода %.2f с; сбросы %d; драйвер подтвердил голос %@; первый PCM API %@ с; первый голос подтверждён драйвером %@ с; убрано цифровой тишины %.2f с; очередь захвата p95 %.0f мс / max %.0f мс; отправка p95 %.0f мс / max %.0f мс"),value.sent,value.received,value.queue,value.dropped,value.renderedVoice ? L10n.text("да"):L10n.text("нет"),latency,rendered,value.compactedSilence,value.captureQueueP95*1000,value.captureQueuePeak*1000,value.sendP95*1000,value.sendPeak*1000)
            let t=value.telemetry
            let rtt=t.rttCount > 0 ? String(format:L10n.text("WebSocket RTT p50 %.0f / p95 %.0f / max %.0f мс (%d проб)"),t.rttP50*1000,t.rttP95*1000,t.rttMax*1000,t.rttCount) : L10n.text("WebSocket RTT нет измерений")
            let capture=String(format:L10n.text("интервал захвата p95 %.0f мс / max %.0f мс (избыток p95 %.0f мс); энергия речи %.1f с / тишины %.1f с; клиппинг %.3f%%; RMS %.3f; пик %.3f"),t.inputGapP95*1000,t.inputGapMax*1000,t.inputExcessGapP95*1000,t.voiceSeconds,t.quietSeconds,t.clippedFraction*100,t.inputRMS,t.inputPeak)
            let wire = String(format:L10n.text("; PCM API выше порога голоса %.1f с; незавершённая отправка %.0f мс"), value.providerVoicedSeconds, value.pendingSendSeconds*1000)
            let local=String(format:L10n.text("; FIFO оригинала %.2f с / max %.2f с"),value.originalFIFO.current,value.originalFIFO.peak)
            let cause=value.diagnosticFailure.map { L10n.text("; причина сбоя ") + $0.rawValue } ?? ""
            return common+wire+local+cause+String(format:L10n.text("; опустошения очереди %d; короткие возобновления %d / max %.0f мс; с последнего PCM API %.2f с"),value.playbackDrains,value.playbackShortRefills,value.playbackMaxShortGap*1000,value.providerAudioGap)+"; "+rtt+L10n.text("; ping ошибок/таймаутов \(t.pingFailures); ")+capture+(value.connectionSeconds.map{String(format:L10n.text("; подключение %.2f с"),$0)} ?? "")+(value.cascadeTelemetry.report.isEmpty ? "" : "; "+value.cascadeTelemetry.report)
        }
        let version=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? L10n.text("версия неизвестна")
        let noSecrets=[
            L10n.text("Metaxy \(version) — техническая диагностика"),
            "macOS: "+ProcessInfo.processInfo.operatingSystemVersionString,
            L10n.text("Источник: ")+(source?.bundle ?? L10n.text("не выбран")),
            L10n.text("Сеанс: ")+(active ? L10n.text("активен"):L10n.text("остановлен"))+L10n.text("; пауза: ")+(translationPaused ? L10n.text("да"):L10n.text("нет")),
            L10n.text("Вход: ")+listeningMode.rawValue+" / "+(incomingCloudEngine?.benchmarkID ?? "local")+" / "+String(describing:inPhase),
            L10n.text("Выход: ")+outgoingMode.rawValue+" / "+outEngine.benchmarkID+" / "+String(describing:outPhase),
            L10n.text("Субтитры: ")+(subtitlesEnabled ? L10n.text("да"):L10n.text("нет"))+L10n.text("; виртуальный микрофон: ")+(duplex ? L10n.text("включён"):L10n.text("выключен")),
            L10n.text("Физический выход (")+(autoSpeaker ? L10n.text("авто"):L10n.text("фикс."))+"): "+route(speakers,speakerUID),
            L10n.text("Наблюдаемый вход приложения звонка: ") + callInputRoute.rawValue,
            L10n.text("Физический микрофон (")+(autoMic ? L10n.text("авто"):L10n.text("фикс."))+"): "+route(mics,micUID),
            L10n.text("Виртуальный маршрут: ")+route(virtuals,virtualUID),
            L10n.text("Разрешение микрофона (код macOS): ")+String(AVCaptureDevice.authorizationStatus(for:.audio).rawValue),
            L10n.text("Ключи выбранных моделей заполнены: ")+(credentialsReady ? L10n.text("да"):L10n.text("нет")),
            L10n.text("Автоповтор: ")+(autoReconnect ? L10n.text("вкл"):L10n.text("выкл"))+L10n.text("; вход \(incomingBudget.used)/2; выход \(outgoingBudget.used)/2"),
            L10n.text("Вход: ")+stats(inStats),L10n.text("Выход: ")+stats(outStats),
            L10n.text("Отчёт не содержит ключей, текста разговора, аудио, названий встреч или UID устройств. Время первого PCM и вывода отсчитывается от первого голосового пакета в локальной очереди; p95 — последние 256 измерений. Подтверждение драйвера не гарантирует физическую слышимость или смысловую синхронность.")
        ]
        return noSecrets.joined(separator:"\n")
    }
    func copyDiagnostics(){
        NSPasteboard.general.clearContents();NSPasteboard.general.setString(diagnosticReport,forType:.string)
        notice="Техническая диагностика скопирована. Ключи и содержание звонка не включены."
    }
    func saveKey(){
        guard canManageCredentials else{return}
        key=key.trimmingCharacters(in:.whitespacesAndNewlines)
        do{guard !key.isEmpty else{throw CallError("Введите ключ.")};try KeyStore.save(key);notice="Ключ сохранён в Связке ключей."}
        catch{notice=error.localizedDescription}
    }
    func forgetKey(){guard canManageCredentials else{return};KeyStore.forget();key="";notice="Ключ удалён."}
    func checkExpansion(){
        guard canManageCredentials else{return}
        let candidates=VoiceEngine.liveChoices.filter{$0.requiresDuplexValidation && hasCredential($0)}
        guard !candidates.isEmpty else{notice="Добавьте ключ хотя бы одного нового провайдера.";return}
        checking=true;notice="Проверяем новые модели на синтетической речи RU ↔ EN…"
        for engine in candidates{expansionStatus[engine]="Тест…"}
        let jobs=candidates.map{($0,keyForEngine($0),elevenKey,textKey,qwenWorkspace)}
        Task{[weak self] in
            guard let self else{return}
            defer{self.checking=false}
            await withTaskGroup(of:(ProviderValidation.Proof,Bool,Bool,String).self){group in
                for (engine,key,eleven,textKey,workspace) in jobs {
                    group.addTask {
                        let proof = ProviderValidation.Proof(engine: engine, key: key, workspace: workspace)
                        do {
                            let outputs=try await ProviderSmoke.duplex(engine:engine,key:key,eleven:eleven,textKey:textKey,workspace:workspace)
                            return (proof,true,false,outputs.map{$0.short}.joined(separator:"; "))
                        }catch{return (proof,false,CredentialProbeFailure.isDefinitiveDenial(error),ProviderValidation.smokeError(engine:engine,error:error))}
                    }
                }
                var details:[String]=[]
                for await (proof,ok,denied,detail) in group {
                    let engine = proof.engine
                    guard proof.matches(key: self.keyForEngine(engine), workspace: self.qwenWorkspace) else {
                        details.append(engine.title + ": параметры доступа изменились. Повторите проверку.")
                        self.notice = details.joined(separator: " · ")
                        continue
                    }
                    if ok { self.acceptCredentialProof(proof) }
                    else if denied { self.revokeCredentialProof(engine); self.expansionStatus[engine]="Доступ отклонён" }
                    else { self.expansionStatus[engine] = self.validatedExpansion.contains(engine) ? "Повторная проверка не завершена" : "Тест не завершён" }
                    details.append((ok ? "✓ " : denied ? "✗ " : "… ")+engine.title+": "+detail)
                    self.notice=details.joined(separator:" · ")
                }
                self.consent=false
            }
        }
    }
    func checkAPI(){
        guard canManageCredentials,credentialsReady else{return}
        checking=true;notice="Проверяем подключение…"
        Task{[weak self] in
            guard let self else{return}
            defer{self.checking=false}
            var results:[String]=[]
            let checks = self.comparisonEnabled ? self.selectedEngines.union(VoiceEngine.liveChoices.filter { self.credentialReady($0) }) : self.selectedEngines
            for engine in checks.sorted(by: { $0.rawValue < $1.rawValue }) {
                let flow=Flow(rendersAudio:false,engine:engine)
                do{try await flow.connect(key:self.keyForEngine(engine),language:"en",source:"ru",eleven:self.elevenKey,textKey:self.textKey,workspace:self.qwenWorkspace,voice:self.elevenVoiceSettings.voice(for:flow.direction));results.append(engine == .openAICaptions ? "✓ OpenAI: потоковое распознавание готово, перевод текста проверяется на речи" : engine.isCascade ? "✓ Scribe подключён; перевод и озвучка проверяются во время речи" : "✓ "+engine.model)}
                catch{results.append("✗ "+engine.model+": "+error.localizedDescription)}
                flow.close()
            }
            self.notice=results.joined(separator:" · ")
        }
    }
    func runBenchmark(){
        guard canManageCredentials,!key.isEmpty else{return}
        testingModels=true;benchmarkText="Готовим одинаковый локальный тест речи. Микрофон и звонки не захватываются."
        benchmarkTask=Task{[weak self] in
            guard let self else{return}
            defer{self.testingModels=false;self.benchmarkTask=nil}
            do{
                self.benchmarkText=try await VoiceBenchmark.run(key:self.key,progress:{[weak self] line in self?.benchmarkText=line})
            }catch{self.benchmarkText="Тест: "+error.localizedDescription}
        }
    }
    var captionTestEngine: VoiceEngine { captionRecognizer ?? inEngine }
    func runCaptionSmoke() { runCaptionSmoke(switching:false) }
    func runCaptionSmoke(switching: Bool) {
        let engine = switching ? inEngine : captionTestEngine
        let speaker = switching ? speakers.first { $0.uid == speakerUID } : nil
        if switching && speaker == nil { benchmarkText = "Выбери подключённый аудиовыход."; return }
        guard canManageCredentials, credentialReady(engine) else { return }
        testingModels = true
        benchmarkText = "Проверяем английские и русские субтитры на синтетической фразе."
        benchmarkTask = Task { [weak self] in
            guard let self else { return }
            defer { self.testingModels = false; self.benchmarkTask = nil }
            do {
                self.benchmarkText = try await OpenAICaptionSmoke.run(key: self.keyForEngine(engine), textKey: self.textKey, engine: engine, eleven: self.elevenKey, workspace: self.qwenWorkspace, switchOn:speaker) { [weak self] message in
                    self?.benchmarkText = message
                }
            } catch {
                self.benchmarkText = "Тест субтитров: " + error.localizedDescription
            }
        }
    }
    func runWarmResumeSmoke() {
        guard canManageCredentials, !key.isEmpty else { return }
        testingModels = true
        benchmarkText = "Проверяем возобновление перевода после паузы. Микрофон не используется."
        benchmarkTask = Task { [weak self] in
            guard let self else { return }
            defer { self.testingModels = false; self.benchmarkTask = nil }
            do {
                self.benchmarkText = try await WarmResumeSmoke.run(key: self.key) { self.benchmarkText = $0 }
            } catch {
                self.benchmarkText = "Проверка паузы: " + error.localizedDescription
            }
        }
    }

    func runFastTalkSmoke(monologue: Bool = false){
        guard canManageCredentials,!key.isEmpty else{return}
        testingModels=true;benchmarkText="Проверяем быстрый тап на синтетической фразе, без микрофона."
        benchmarkTask=Task{[weak self] in
            guard let self else{return}
            defer{self.testingModels=false;self.benchmarkTask=nil}
            do{self.benchmarkText=try await FastTalkSmoke.run(key:self.key,engine:self.outEngine.supportsWarmMicrophone ? self.outEngine:.liveTechnical,monologue:monologue,progress:{[weak self] t in self?.benchmarkText=t})}
            catch{self.benchmarkText="Быстрый тест: "+error.localizedDescription}
        }
    }
    func runModelSwitchSmoke(){
        guard canManageCredentials,!key.isEmpty else{return}
        testingModels=true;benchmarkText="Тест смены моделей на синтетической речи; микрофон и звонки не захватываются."
        benchmarkTask=Task{[weak self] in
            guard let self else{return}
            defer{self.testingModels=false;self.benchmarkTask=nil}
            do {
                let progress: (String) -> Void = { [weak self] text in self?.benchmarkText=text }
                if self.credentialReady(.pinch) {
                    self.benchmarkText=try await CrossProviderSwitchSmoke.run(openAI:self.key,pinch:self.pinchKey,progress:progress)
                } else {
                    self.benchmarkText=try await LiveSwitchSmoke.run(key:self.key,progress:progress)
                }
            } catch { self.benchmarkText="Тест переключения: "+error.localizedDescription }
        }
    }
    func cancelBenchmark(){benchmarkTask?.cancel()}
    func exportTranscript(){
        guard transcriptAvailable,let window=NSApp.keyWindow else{return}
        let alert=NSAlert()
        alert.messageText=L10n.text("Сохранить текст звонка?")
        alert.informativeText=L10n.text("Сохраните разговор только с согласия участников. Данные записываются в локальный файл; аудио не сохраняется.")
        alert.addButton(withTitle:L10n.text("Сохранить текст…"));alert.addButton(withTitle:L10n.text("Отмена"))
        alert.beginSheetModal(for:window){[weak self,weak window] answer in
            guard answer == .alertFirstButtonReturn,let self,let window else{return}
            Task{@MainActor [self] in
                let document=self.transcript.document
                let panel=NSSavePanel()
                panel.allowedContentTypes=[.plainText];panel.nameFieldStringValue="Metaxy-transcript.txt"
                panel.beginSheetModal(for:window){[weak self] response in
                    guard response == .OK,let url=panel.url,let self else{return}
                    Task{@MainActor in
                        do{try document.write(to:url,atomically:true,encoding:.utf8);self.notice="Текст сеанса сохранён."}
                        catch{self.notice="Не удалось сохранить текст: "+error.localizedDescription}
                    }
                }
            }
        }
    }
    private func appendTranscript(_ text:String,direction:Direction,translated:Bool){
        if translated && subtitlesEnabled { liveCaptions.append(text, direction: direction) }
        transcript.append(text,direction:direction,translated:translated,seconds:max(0,ProcessInfo.processInfo.systemUptime-sessionUptime))
        if !transcriptAvailable && transcript.hasText{transcriptAvailable=true}
        // Paint the first text delta on arrival, independently of the level-meter timer.
        guard subtitlesEnabled else { return }
        switch direction {
        case .incoming:
            guard let current = incoming?.stats else { return }
            if translated { inStats.text = current.text } else { inStats.originalText = current.originalText }
        case .outgoing:
            guard let current = outgoing?.stats else { return }
            if translated { outStats.text = current.text } else { outStats.originalText = current.originalText }
        }
    }
    func openRecordingsFolder(){
        try? SessionRecording.prepareRoot()
        NSWorkspace.shared.open(SessionRecording.root)
    }
    func openBenchmarkFolder(){
        try? FileManager.default.createDirectory(at:VoiceBenchmark.root,withIntermediateDirectories:true)
        NSWorkspace.shared.open(VoiceBenchmark.root)
    }
    func persistPreferences(){if !translationPaused{saveSettings()}}

    var languagePair: MeetingLanguagePair { .init(mine: target, peer: outTarget) }
    var favoriteLanguagePairs: [MeetingLanguagePair] { FavoriteLanguagePairs.load(from: defaults, current: languagePair) }
    var canChangeLanguages: Bool {
        !switchingModels && !translationPaused && !notebookSpeaking && !callTranslationHeld && !finishingTranslatedTurn && !diagnosticActivityInProgress
    }

    @discardableResult func cycleFavoriteLanguagePair() -> Bool {
        let favorites = favoriteLanguagePairs
        guard let next = FavoriteLanguagePairs.next(after: languagePair, in: favorites) else { return false }
        // Save the default before changing the pair, so repeated clicks cycle
        // the same list rather than rebuilding it from each new selection.
        guard canChangeLanguages else { notice = "Дождись завершения текущего действия, затем смени язык."; return false }
        FavoriteLanguagePairs.save(favorites, to: defaults)
        return selectLanguagePair(next, remember: false)
    }

    @discardableResult func selectLanguagePair(_ pair: MeetingLanguagePair, remember: Bool = true) -> Bool {
        guard pair.isSupported, canChangeLanguages else { return false }
        guard pair != languagePair else { return true }
        let favorites = favoriteLanguagePairs
        let restartIncoming = active && incomingCloudEngine != nil
        // A fast original route may contain a prepared translator carrying
        // the old source/target. Close that generation too, including retries.
        let restartOutgoing = active && duplex && (outgoingMode.needsCloud || fastTalkEligible)
        let driver = languageStreamDriver ?? LanguageStreamDriver(
            closeIncoming: { self.closeIncoming() }, closeOutgoing: { self.closeOutgoing() },
            openOutgoing: { self.startOutgoing() }, openIncoming: { self.beginIncomingAfterOutgoing() })
        driver.replace(incoming: restartIncoming, outgoing: restartOutgoing) {
            target = pair.mine
            outTarget = pair.peer
            if remember { FavoriteLanguagePairs.save(FavoriteLanguagePairs.normalized(favorites + [pair], current: pair), to: defaults) }
            persistPreferences()
        }
        recorder?.event("languages_changed", direction: .incoming, flow: "session", fields: ["mine": pair.mine, "peer": pair.peer])
        notice = "Язык: " + pair.mine.uppercased() + " ↔ " + pair.peer.uppercased()
        return true
    }

    var dictationProviderFactory: (() -> (any DictationProvider)?)?
    lazy var dictation: DictationSession = {
        let provider: (any DictationProvider)?
        if let factory = dictationProviderFactory { provider = factory() }
        else {
            provider = ConfiguredDictationProvider(configuration: { [weak self] in
                guard let self else { throw CancellationError() }
                var config = try ModelConnectionsStore.sttConfiguration(for: .dictation, defaults: defaults)
                if config.locale == "auto", config.adapter == .appleSpeech { config.locale = target }
                return config
            }, microphone: { [weak self] in self?.mics.first { $0.uid == self?.micUID } }, feedback: { [weak self] title, subtitle in
                self?.dictationFeedback(.init(kind: .confirmation, title: title, subtitle: subtitle, symbol: "text.bubble"))
            })
        }
        let session = DictationSession(provider: provider)
        session.onChange = { [weak self] in self?.objectWillChange.send() }
        session.onFailure = { [weak self] message in
            self?.notice = message
            self?.dictationFeedback(.init(kind: .confirmation, title: "Диктовка остановлена", subtitle: message, symbol: "mic.slash"))
        }
        return session
    }()

    var dictationFeedback: (SystemHUDItem) -> Void = { SystemHUD.shared.show($0) }

    func toggleDictation() {
        guard !firstLaunchSetupActive || dictation.state.isActive else { notice="Закончите настройку перед диктовкой."; return }
        if dictation.state == .unavailable {
            dictationFeedback(.init(kind: .confirmation, title: "Диктовка не настроена",
                subtitle: "Выбери подключение в настройках моделей", symbol: "mic.slash"))
        }
        Task { @MainActor [weak self] in
            guard let self, !self.firstLaunchSetupActive || self.dictation.state.isActive else { return }
            if let message = await dictation.toggle() {
                notice = message
                if dictation.state != .unavailable {
                    dictationFeedback(.init(kind: .confirmation, title: "Диктовка не завершена", subtitle: message, symbol: "mic.slash"))
                }
            }
        }
    }
    private func saveSettings(){
        guard !keysLoading else{return}
        defaults.set(speakerUID,forKey:"speakerUID");defaults.set(micUID,forKey:"micUID");defaults.set(virtualUID,forKey:"virtualUID")
        defaults.set(target,forKey:"target");defaults.set(outTarget,forKey:"outTarget")
        defaults.set(captionRecognizer?.rawValue ?? "fromTranslation", forKey: "captionRecognizer")
        defaults.set(inEngine.selectionKey,forKey:"inEngine");defaults.set(outEngine.selectionKey,forKey:"outEngine");defaults.set(comparisonEnabled,forKey:"comparisonEnabled")
        defaults.set(autoSpeaker,forKey:"autoSpeaker");defaults.set(autoMic,forKey:"autoMic")
        defaults.set(duplex,forKey:"duplex");defaults.set(volume,forKey:"volume")
        defaults.set(failOpenOriginal,forKey:"failOpenOriginal")
    }
    func start() { startSession(automatic: nil) }

    private func startSession(automatic permit: MeetingPermit?) {
        guard !firstLaunchSetupActive else { notice="Закончите настройку перед запуском звонка."; return }
        guard !diagnosticActivityInProgress else {
            notice = "Дождись окончания текущего действия и повтори запуск."
            return
        }
        refresh()
        if let permit {
            // A foreground browser may have changed between HAL polling and
            // refresh. Pin this attempt to its witnessed process or abort.
            guard detectedMeeting == permit.source, sources.contains(permit.source),
                  autoSource || sourceID == permit.source.id else { return }
            sourceID = permit.source.id
        }
        @MainActor func permissionIsCurrent() -> Bool {
            guard permit != nil else { return callConsentGranted }
            return autoConnectGranted
        }
        guard readyBeforeConsent && permissionIsCurrent() else {
            reportStartIssue(firstStartBlocker?.id ?? .consent)
            return
        }
        guard let requestedSource = source, routing.presence(requestedSource) == .present else {
            reportStartIssue(.application, message: "Приложение звонка больше не запущено. Выбери источник снова.")
            return
        }
        if let permit {
            meetingTracker.suppress(permit.source)
            meetingPromptBundle = nil
        }
        if (duplex && outgoingMode.needsMicrophone) || (recordingEnabled && automaticConsentAccepted) {
            checking=true
            notice="Проверяем доступ к микрофону. Если macOS спросит, разрешите Metaxy."
            microphonePermissionTask=Task{[weak self] in
                guard let self else{return}
                do{
                    try await CameraMic.requirePermission(onRequest:{NSApp.activate(ignoringOtherApps:true)})
                    try Task.checkCancellation()
                    self.checking=false;self.microphonePermissionTask=nil
                    guard self.readyBeforeConsent && permissionIsCurrent(),
                          self.source == requestedSource, self.routing.presence(requestedSource) == .present else{self.reportStartIssue(self.firstStartBlocker?.id ?? .application, message: "Настройки или источник изменились. Проверь готовность и повтори запуск.");return}
                    if let permit, !(Source.list().contains(permit.source) &&
                        MeetingDetector.observe([permit.source]).contains(where: { $0.isMeeting })) {
                        self.notice = "Встреча закончилась до подключения."
                        return
                    }
                    self.meetingEnd = MeetingEndTracker(startedAutomatically: permit != nil)
                    self.meetingPromptBundle = nil
                    self.startReadySession()
                }catch{
                    guard !Task.isCancelled else{return}
                    self.checking=false;self.microphonePermissionTask=nil
                    self.reportStartIssue(.microphone, message: "Не удалось получить доступ к микрофону. Разреши доступ или повтори проверку.")
                    self.outStatus=error.localizedDescription
                }
            }
        } else {
            meetingEnd = MeetingEndTracker(startedAutomatically: permit != nil)
            meetingPromptBundle = nil
            startReadySession()
        }
    }
    func toggleSessionRecording(confirmedSource: Source? = nil) {
        if let confirmedSource {
            guard active, !isRecording, let source, confirmedSource == source, routing.presence(source) == .present else {
                notice = "Звонок изменился. Подтверди согласие на запись текущего звонка."
                return
            }
            beginSessionRecording()
            return
        }
        if !active {
            recordingGeneration = UUID()
            recordConsent.toggle()
            // The previously shown start consent may not have included audio recording.
            consent = false
            recordingState = recordConsent ? "Запись начнётся со следующего запуска" : "Запись выключена"
            return
        }
        if isRecording { pauseSessionRecording() }
        else {
            notice = "Подтверди согласие участников текущего звонка на локальную запись."
        }
    }

    private func beginSessionRecording() {
        guard !isRecording, !recordingSkippedForCall else { return }
        guard recordingCaptureError == nil else { recordingState = recordingCaptureError ?? "Ошибка записи"; return }
        guard let capturedSource = source, routing.presence(capturedSource) == .present else {
            recordConsent = false; recordingState = "Источник звонка недоступен"
            return
        }
        if let writer = recorder {
            do {
                try startOriginalRecordingTracks(writer)
                sourceConsents.beginRecording(capturedSource)
                incoming?.recording = writer; outgoing?.recording = writer
                writer.event("recording_resumed", direction: .incoming, flow: "session")
                recordConsent = true; isRecording = true; recordingState = "Идёт запись"
            } catch { pauseSessionRecording(error: error.localizedDescription) }
            return
        }
        let generation = UUID()
        recordingGeneration = generation
        do {
            let writer = try routing.makeRecorder([
                "source": "real_live_session", "session_id": (activitySessionID ?? generation).uuidString, "app": source?.bundle ?? "",
                "incoming_model": incomingCloudEngine?.model ?? "local", "outgoing_model": outEngine.model,
                "incoming_variant": incomingCloudEngine?.benchmarkID ?? "local", "outgoing_variant": outEngine.benchmarkID,
                "incoming_language": target, "outgoing_language": outTarget, "duplex": duplex,
                "incoming_mode": listeningMode.rawValue, "outgoing_mode": outgoingMode.rawValue,
                "subtitles": subtitlesEnabled
            ])
            writer.onError = { [weak self] error in
                Task { @MainActor in
                    guard let self, self.recordingGeneration == generation, self.recorder != nil else { return }
                    self.pauseSessionRecording(error: error)
                }
            }
            recorder = writer
            try startOriginalRecordingTracks(writer)
            sourceConsents.beginRecording(capturedSource)
            incoming?.recording = writer
            outgoing?.recording = writer
            writer.event("recording_started", direction: .incoming, flow: "session")
            recordConsent = true
            isRecording = true
            recordingState = "Идёт запись"
        } catch {
            let message = "Ошибка записи: " + error.localizedDescription
            if recorder != nil { pauseSessionRecording(error: message) }
            else { sourceConsents.endRecording(); recordConsent = false; recordingState = message }
        }
    }

    /// Pausing keeps the same session directory; no finalized handoff before call end.
    private func pauseSessionRecording(error: String? = nil) {
        guard let writer = recorder else { return }
        incoming?.recording = nil; outgoing?.recording = nil
        stopOriginalRecordingTracks()
        isRecording = false; recordConsent = false; sourceConsents.endRecording()
        if let error {
            recordingCaptureError = error
            writer.noteCaptureFailure(error)
        }
        writer.event("recording_paused", direction: .incoming, flow: "session", fields: ["capture_failed": error != nil])
        recordingState = error ?? "Запись выключена в настройках"
    }

    /// Production call-end boundary, shared with isolated capture regression fixtures.
    func finishCallRecording(waitForSave: Bool = false, permitsExternalProcessing: Bool = true) {
        let error = recordingCaptureError
        guard let writer = recorder else { return }
        incoming?.recording = nil
        outgoing?.recording = nil
        stopOriginalRecordingTracks()
        writer.event("recording_stopped", direction: .incoming, flow: "session",
                     fields: ["capture_failed": error != nil])
        recorder = nil
        isRecording = false
        recordConsent = false
        sourceConsents.endRecording()
        let generation = recordingGeneration
        let completedSession = activitySessionID ?? generation
        let duration = writer.nowMS() / 1000
        let initialConsent = automaticConsentAccepted
        recordingState = error ?? "Сохраняется запись"
        let completed: (Bool) -> Void = { [weak self] success in
            guard let self else { return }
            let closed = ClosedCallRecording(sessionID: completedSession, directory: writer.directory, duration: duration, complete: success)
            self.transcriptHQ.submit(closed, allowsCloud: initialConsent, permitsExternalProcessing: permitsExternalProcessing)
            self.lastClosedRecording = closed
            guard self.recordingGeneration == generation else { return }
            self.recordingState = error ?? (success ? "Запись сохранена локально" : "Запись сохранена частично")
        }
        let captureFailed = error != nil
        if waitForSave {
            completed(writer.finish(captureFailed: captureFailed))
        } else {
            savingRecordings[generation] = (writer, captureFailed)
            Task { @MainActor in
                let success = await recordingFinalizer(writer, captureFailed)
                savingRecordings.removeValue(forKey: generation)
                completed(success)
            }
        }
    }

    /// A per-call opt-out: retire capture before finalizing and moving only its folder.
    func discardCurrentCallRecording(trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        guard active, let writer = recorder else { return }
        recordingSkippedForCall = true
        recordingGeneration = UUID()
        let generation = recordingGeneration
        incoming?.recording = nil; outgoing?.recording = nil
        stopOriginalRecordingTracks()
        recorder = nil; isRecording = false; recordConsent = false
        sourceConsents.endRecording()
        recordingState = "Этот звонок не записывается · переношу запись в Корзину"
        let task = Task.detached(priority: .utility) { () -> String? in
            do { try writer.discard(trash: trash); return nil }
            catch { return error.localizedDescription }
        }
        discardingRecordings[generation] = task
        Task { @MainActor in
            let failure = await task.value
            self.discardingRecordings.removeValue(forKey: generation)
            guard self.recordingGeneration == generation else { return }
            self.recordingDiscardError = failure
            self.recordingState = failure.map { "Запись остановлена; не удалось перенести в Корзину: " + $0 } ?? "Этот звонок не записывается"
        }
    }

    func waitForRecordingDiscards() async {
        for task in discardingRecordings.values { _ = await task.value }
    }

    /// Used at the real call boundary and by isolated capture fixtures.
    func startCallRecordingIfEnabled() {
        recordingSkippedForCall = false
        recordingDiscardError = nil
        recordingCaptureError = nil
        if recordingEnabled && automaticConsentAccepted || recordConsent { beginSessionRecording() }
        else { recordingState = "Запись выключена" }
    }

    func pinSessionSource(_ source: Source, automaticallyStarted: Bool) {
        activeSource = source
        sourceConsents.reset()
        sourceConsents.allowTranslation(source)
        meetingEnd = MeetingEndTracker(startedAutomatically: automaticallyStarted)
        sharedLoopbackBlocked = false
        handoffRequiresExclusive = false
    }

    // Internal for isolated routing fixtures; production enters through startSession gates.
    func startReadySession(){
        // Recheck at the commit boundary: permission may have awaited while
        // the first-launch tour opened. No capture may cross that boundary.
        guard !firstLaunchSetupActive else { notice="Закончите настройку перед запуском звонка."; return }
        guard let chosen = source, routing.presence(chosen) == .present else {
            reportStartIssue(.application, message: "Приложение звонка закрылось до запуска сеанса.")
            return
        }
        startIssue = nil
        pinSessionSource(chosen, automaticallyStarted: meetingEnd.startedAutomatically)
        activitySessionID = UUID()
        outgoingIncident = nil
        callInputRoute = .unknown
        translationPaused=false;prePause=nil;routeCheckAt=Date.distantPast
        incomingBudget=RetryBudget();outgoingBudget=RetryBudget();lastTranslationReload=nil;lastRouteEvent="";sessionUptime=ProcessInfo.processInfo.systemUptime
        startCallRecordingIfEnabled()
        outgoingFallbackActive=false
        consentedProviders=eligibleTranslationProviders
        sessionReviewPolicy = reviewPolicy
        liveMeetingTracker = MeetingTracker()
        liveDetectedMeeting = detectedMeeting
        if callActivity == nil {
            callActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                reason: "Real-time call audio routing")
        }
        saveSettings();active=true
        notebookUsage.removeAll()
        noteUsage("Старт. Я слышу: "+listeningMode.rawValue+"; мой голос: "+outgoingMode.rawValue+"; субтитры: "+String(subtitlesEnabled))
        monitorStates.removeAll();monitorStalls.removeAll();nextMonitorSample=0
        callMonitor.start()
        accumulatedCost=0;inLastAccounted=0;outLastAccounted=0
        liveCaptions = LiveCaptionPhrases()
        inStats=FlowStats();outStats=FlowStats();transcript=TranscriptHistory();transcriptAvailable=false;notice="Открываем независимые потоки…"
        if duplex{startOutgoing();beginIncomingAfterOutgoing()}
        else{outPhase = .idle;outStatus="Виртуальный микрофон выключен";startIncoming()}
        heartbeat=Task{[weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for:.milliseconds(300))
                guard let self,self.active,!Task.isCancelled else{return}
                self.tick()
            }
        }
    }
    private func beginIncomingAfterOutgoing(){
        // Handshakes remain concurrent. HAL graph activation is serialized;
        // otherwise a synchronous tap/player setup can starve the mic queue.
        let wait=duplex && outPhase == .connecting && !outgoingGraphReady
        startIncoming(waitForOutgoingRoute:wait)
    }
    private func tick(){
        let now=Date()
        if now.timeIntervalSince(routeCheckAt)>1.0{routeCheckAt=now;checkRoutes()}
        incoming?.checkHealth(now:now);outgoing?.checkHealth(now:now)
        let monotonicNow = ProcessInfo.processInfo.systemUptime
        if incomingBudget.observeHealth(incoming?.recoveryHealth, now:monotonicNow) {
            recorder?.event("recovery_budget_restored",direction:.incoming,flow:incoming?.flowID ?? "session",fields:["healthy_seconds":RetryBudget.healthySeconds])
        }
        if outgoingBudget.observeHealth(outgoing?.recoveryHealth, now:monotonicNow) {
            recorder?.event("recovery_budget_restored",direction:.outgoing,flow:outgoing?.flowID ?? "session",fields:["healthy_seconds":RetryBudget.healthySeconds])
        }
        publishFlowSample(incoming: incoming, outgoing: outgoing)
        fastTalkTick()
        if !active{return}
        monitorHeartbeat()
    }
    func publishFlowSample(incoming: Flow?, outgoing: Flow?) {
        guard incoming != nil || outgoing != nil else { return }
        var sample = flowPresentation
        if let incoming { sample.incoming.sample(incoming, preservingStatus: incomingRetry != nil) }
        if let outgoing { sample.outgoing.sample(outgoing, preservingStatus: outgoingRetry != nil) }
        flowPresentation = sample
    }
    private func checkRoutes(){
        guard active else{return}
        if let source {
            let presence = routing.presence(source)
            if presence == .present {
                sourceUnavailableSince = nil
            } else {
                let now = ProcessInfo.processInfo.systemUptime
                if sourceUnavailableSince == nil { sourceUnavailableSince = now }
                // A missing LaunchServices observation can be transient. Never
                // follow a reused PID, even within this short grace period.
                if presence == .replaced || presence == .exited || now-(sourceUnavailableSince ?? now) >= 3 {
                    stop("Приложение звонка завершилось. Перевод выключен.",cause:.sourceExited)
                }
                return
            }
        }
        (incoming?.capture as? IncomingCapture)?.refreshProcesses()
        if let source, recorder != nil { recordingInputs?.refreshIncoming(for: source) }
        let latest=routing.devices()
        let prevSpeaker=speakerUID,prevMic=micUID
        if devices != latest { devices=latest }
        let automatic = automaticDeviceIDs(in: latest)
        let nextSpeaker=RouteSelection.output(speakers,selected:speakerUID,automatic:autoSpeaker,defaultID:automatic.output)
        let nextMic=RouteSelection.choose(mics,selected:micUID,automatic:autoMic,defaultID:automatic.mic)
        speakerUID=nextSpeaker;micUID=nextMic
        updateOutgoingMonitor()
        let nextOutputID=speakers.first(where:{$0.uid==nextSpeaker})?.id
        let selectedMic = mics.first(where:{$0.uid==nextMic})
        refreshLocalVoiceFeedback()
        let nextMicID = selectedMic?.id
        if let recorder { recordingInputs?.updateMicrophone(selectedMic, writer: recorder) }
        let nextLoopID=virtuals.first(where:{$0.uid==virtualUID})?.id
        if duplex, let source {
            let observed = CallInputRoute.observe(source, expected: nextLoopID)
            if observed != callInputRoute {
                callInputRoute = observed
                callMonitor.event(.callInputChanged, context: .init(direction: .outgoing, callInput: observed))
            }
            if outgoingMode.needsMicrophone { _ = protectOutgoingLoopback(source: source, loop: nextLoopID) }
        }
        let needOut=duplex && outgoingMode.needsMicrophone
        let outChanged=needOut && !sharedLoopbackBlocked && (prevMic != nextMic || outMicDeviceID != nextMicID || outLoopDeviceID != nextLoopID)
        let inChanged=listeningMode.playsAudio && (prevSpeaker != nextSpeaker || inDeviceID != nextOutputID)
        if (outChanged || inChanged) && switchingModels{cancelModelSwitch();notice="Аудиомаршрут изменён; переключение модели отменено."}
        if outChanged {
            if nextMicID != nil && nextLoopID != nil{closeOutgoing();startOutgoing();lastRouteEvent="Микрофон или виртуальный маршрут переподключён."}
            else if outgoing != nil{closeOutgoing();outPhase = .failed;outStatus="Физический или виртуальный микрофон отключён.";rememberOutgoingIncident(outStatus);notice=outStatus;lastRouteEvent=outStatus}
        }
        if inChanged{
            if let destination = speakers.first(where: { $0.uid == nextSpeaker }) {
                let waitingForMic = RouteStartupPolicy.waitForMic(duplex: duplex, connecting: outPhase == .connecting,
                    mic: mics.first(where: { $0.uid == nextMic }), speaker: destination)
                if incoming?.rebindIncoming(to: destination, volume: Float(volume), waitingForMic: waitingForMic) == true {
                    inDeviceID = destination.id
                    notice = "Перевод звучит через " + destination.name
                } else {
                    closeIncoming()
                    beginIncomingAfterOutgoing()
                    notice = "Переподключаем перевод к " + destination.name + ". Пока слышен оригинал."
                }
                lastRouteEvent = notice
            }else if incoming != nil{
                closeIncoming();inPhase = .failed;inStatus="Выход отключился. Оригинал возвращён.";notice=inStatus;lastRouteEvent=inStatus
            }
        }
        // Fixed disconnected routes never fall back; on reappearance the exact UID is re-opened.
    }
    private func closeIncoming(){
        incomingTranslationPress = nil
        incomingRetry?.cancel();incomingRetry=nil
        inToken=UUID();inTask?.cancel();inTask=nil
        if let f=incoming{inStats=f.snapshot();f.close()}
        accumulatedCost += max(0,inStats.sent-inLastAccounted)/60*(incoming?.engine.rate ?? 0)
        liveCaptions.preview("")
        incoming=nil;inStats=FlowStats();inLastAccounted=0;inDeviceID=nil
    }
    private func closeOutgoing(){
        commandHoldActive = false; commandHoldToken = nil
        callTranslationPress = nil
        notebookInterrupting = false
        resumeNotebookTranslation = nil
        heldOutgoingToken = nil; manualOpenOnReady = nil
        cancelFastWarm();fastWarmFailures=0;warmOnDemand=false
        outgoingRetry?.cancel();outgoingRetry=nil
        outgoingGraphReady=false
        monitorUnavailable=false
        outToken=UUID();outTask?.cancel();outTask=nil;talking=false
        if let f=outgoing{outStats=f.snapshot();f.close()}
        accumulatedCost += max(0,outStats.sent-outLastAccounted)/60*outEngine.rate
        outgoing=nil;outStats=FlowStats();outLastAccounted=0;outMicDeviceID=nil;outLoopDeviceID=nil
    }
    var currentVoiceProfile:VoiceProfile?{VoiceProfile.allCases.first{$0.incoming==inEngine && $0.outgoing==outEngine}}
    func applyVoiceProfile(_ profile:VoiceProfile){selectTranslationModel(profile.incoming)}
    func selectModel(_ engine:VoiceEngine,direction:Direction){
        selectTranslationModel(engine)
    }
    func selectTranslationModel(_ engine: VoiceEngine) {
        selectEngines(incoming: engine, outgoing: engine, label: engine.chooserName)
    }

    var translationModelSummary: String { inEngine.chooserName }

    func cancelModelSwitch(){
        switchID=UUID();switchTask?.cancel();switchTask=nil;switchingModels=false;modelSwitchStatus=""
        pendingModelSelection = nil
    }

    var canReloadTranslation: Bool { active && !diagnosticActivityInProgress }

    /// Replace only the live pipelines. The session, original-audio capture,
    /// transcript, consent and selected source keep their existing ownership.
    @discardableResult func reloadTranslation(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let requested = pendingModelSelection
        let reloaded = reconnectTranslation(incoming: requested?.incoming ?? inEngine, outgoing: requested?.outgoing ?? outEngine, now: now)
        if reloaded, requested != nil { saveSettings() }
        return reloaded
    }

    private func reconnectTranslation(incoming nextIn: VoiceEngine, outgoing nextOut: VoiceEngine, now: TimeInterval) -> Bool {
        guard active else { notice = "Сначала начните сеанс."; return false }
        guard !diagnosticActivityInProgress else { notice = "Дождитесь окончания проверки."; return false }
        guard lastTranslationReload.map({ now - $0 >= 1.5 }) ?? true else { return false }
        let restoreTranslation = outgoingFallbackActive && duplex && !translationPaused && outgoingMode != .muted
        var engines: Set<VoiceEngine> = []
        if let engine = listeningMode.incomingEngine(subtitles: subtitlesEnabled, voice: nextIn, recognizer: captionRecognizer) { engines.insert(engine) }
        if restoreTranslation || QuickOutgoingPolicy.expectsOutgoingCloud(mode: outgoingMode, copilot: copilotEnabled, duplex: duplex) { engines.insert(nextOut) }
        guard engines.allSatisfy({ credentialReady($0) }) else {
            notice = "Нет ключа выбранной модели. Текущий перевод не изменён."; return false
        }
        guard engines.allSatisfy({ $0.providerNames.isSubset(of: consentedProviders) }) else {
            notice = "Этот провайдер не был согласован до начала звонка. Завершите сеанс и подтвердите согласие на него."; return false
        }
        lastTranslationReload = now
        cancelModelSwitch()
        endNotebookSpeech()
        notice = "Переподключаем перевод с текущими настройками. Незавершённая фраза может оборваться."
        lastRouteEvent = notice
        let driver = languageStreamDriver ?? LanguageStreamDriver(
            closeIncoming: { self.closeIncoming() }, closeOutgoing: { self.closeOutgoing() },
            openOutgoing: { self.startOutgoing() }, openIncoming: { self.beginIncomingAfterOutgoing() })
        // Always close both directions, including any pending retries or warm
        // connections. Opening retains mute/pause and the manual-microphone gate.
        driver.replace(incoming: true, outgoing: true) {
            // Account for the old models while closing, then apply the new
            // selections before either replacement stream can start.
            inEngine = nextIn; outEngine = nextOut
            incomingBudget = RetryBudget(); outgoingBudget = RetryBudget()
            monitorStates.removeAll(); monitorStalls.removeAll(); nextMonitorSample = 0
            if restoreTranslation { outgoingFallbackActive = false; outgoingMode = .translation }
        }
        recorder?.event("translation_reload", direction: .incoming, flow: "session", fields: [
            "incoming": inEngine.benchmarkID, "outgoing": outEngine.benchmarkID, "paused": translationPaused
        ])
        return true
    }
    private func selectEngines(incoming nextIn:VoiceEngine,outgoing nextOut:VoiceEngine,label:String){
        guard VoiceEngine.liveChoices.contains(nextIn),VoiceEngine.liveChoices.contains(nextOut) else{notice="Выберите модель из доступных профилей.";return}
        guard !diagnosticActivityInProgress else{notice="Дождитесь окончания проверки.";return}
        guard !switchingModels else{notice="Переключение уже выполняется. Можно отменить его.";return}
        if !active{inEngine=nextIn;outEngine=nextOut;saveSettings();notice="Модели: "+label;return}
        guard !translationPaused else{notice="Сначала возобновите перевод.";return}
        let inChange=inEngine != nextIn
        let outChange=outEngine != nextOut
        if outChange,let route=outgoing?.fastRoute,route != .original {
            notice="Сначала закончи фразу быстрым переводом, затем смени модель.";return
        }
        let needsIn=listeningMode.playsAudio || (subtitlesEnabled && captionRecognizer == nil)
        let needsOut=duplex && outgoingMode.needsCloud
        // Copilot's original output sends no audio to the cloud, but its
        // planned translation provider must have been agreed before the call.
        if outChange && copilotEnabled && duplex && !needsOut {
            guard credentialReady(nextOut),nextOut.providerNames.isSubset(of:consentedProviders) else{
                notice="Эта исходящая модель не готова или не согласована до звонка.";modelSwitchStatus=notice;return
            }
        }
        let selected=[(inChange && needsIn,nextIn),(outChange && needsOut,nextOut)].filter{$0.0}.map{$0.1}
        guard selected.allSatisfy({credentialReady($0)}) else{notice="Нет ключа выбранной модели. Текущий перевод не изменён.";modelSwitchStatus=notice;return}
        guard selected.allSatisfy({$0.providerNames.isSubset(of:consentedProviders)}) else{notice="Этот провайдер не был согласован до начала звонка. Завершите сеанс и подтвердите согласие на него.";modelSwitchStatus=notice;return}
        if selected.isEmpty{inEngine=nextIn;outEngine=nextOut;incoming?.guardSpeechActs=currentVoiceProfile == .controlledIncoming;saveSettings();return}
        // One speech model is one choice. Independent live handoffs can leave
        // different engines behind when only one provider connection succeeds.
        // Replace both streams under the existing session before applying it.
        if nextIn == nextOut {
            if reconnectTranslation(incoming: nextIn, outgoing: nextOut, now: ProcessInfo.processInfo.systemUptime) { saveSettings() }
            modelSwitchStatus=notice;return
        }
        let incomingReady = languageStreamDriver?.canSwitchLive?(.incoming) ?? (incoming?.canSwitchLive == true)
        let outgoingReady = languageStreamDriver?.canSwitchLive?(.outgoing) ?? (outgoing?.canSwitchLive == true)
        if inChange && needsIn && !incomingReady || outChange && needsOut && !outgoingReady{
            if reconnectTranslation(incoming: nextIn, outgoing: nextOut, now: ProcessInfo.processInfo.systemUptime) { saveSettings() }
            modelSwitchStatus=notice;return
        }
        let id=UUID();switchID=id;switchingModels=true;modelSwitchStatus="Подключаем модели · текущий перевод продолжается"
        pendingModelSelection = (nextIn, nextOut)
        let oldIn=incoming,oldOut=outgoing
        let candidateIn=inChange && needsIn ? Flow(rendersAudio:listeningMode.playsAudio,engine:nextIn):nil
        let candidateOut=outChange && needsOut ? Flow(engine:nextOut,direction:.outgoing):nil
        // Apply preferences for disabled audio directions right away. Active
        // directions are committed separately and only after API setup.
        if inChange && !needsIn{inEngine=nextIn}
        if outChange && !needsOut{outEngine=nextOut}
        saveSettings()
        recorder?.event("model_switch_requested",direction:.incoming,flow:"session",fields:["incoming":nextIn.benchmarkID,"outgoing":nextOut.benchmarkID])
        switchTask=Task{[weak self] in
            guard let self else{return}
            defer{
                candidateIn?.close();candidateOut?.close()
                if self.switchID==id{self.switchingModels=false;self.switchTask=nil;self.pendingModelSelection=nil}
            }
            async let inc = self.switchDirection(.incoming,old:oldIn,candidate:candidateIn,language:self.target,source:self.outTarget,id:id)
            async let out = self.switchDirection(.outgoing,old:oldOut,candidate:candidateOut,language:self.outTarget,source:self.target,id:id)
            let results=await [inc,out]
            guard self.active,self.switchID==id,!Task.isCancelled else{return}
            let errors=results.compactMap{$0.error}
            let bounded=results.contains{$0.bounded}
            let actual=(self.inEngine==nextIn && self.outEngine==nextOut)
            if actual{
                self.modelSwitchStatus=bounded ? "Модели переключены. Полученный звук сохранён; конец незавершённой фразы мог измениться." : "Модели переключены · аудиоустройства не изменены"
            }else{
                self.modelSwitchStatus=(errors.isEmpty ? "Часть моделей не переключилась." : errors.joined(separator:" · "))+" Фактические модели показаны в списке."
            }
            self.notice=self.modelSwitchStatus
            self.recorder?.event("live_model_switch",direction:.incoming,flow:"session",fields:["incoming":self.inEngine.benchmarkID,"outgoing":self.outEngine.benchmarkID,"complete":actual,"bounded":bounded])
        }
    }
    private struct DirectionSwitchResult{
        var error:String?=nil
        var bounded=false
    }
    private func switchDirection(_ direction:Direction,old:Flow?,candidate:Flow?,language:String,source:String,id:UUID) async -> DirectionSwitchResult{
        guard let candidate else{return DirectionSwitchResult()}
        let name=direction == .incoming ? "Мне":"В звонок"
        defer{candidate.close()}
        @MainActor func valid()->Bool{
            active && switchID==id && !Task.isCancelled && old?.canSwitchLive == true &&
                (direction == .incoming ? incoming === old : outgoing === old)
        }
        var stage="handshake"
        do{
            guard let old,valid() else{throw CallError("Текущий поток не готов.")}
            try await candidate.connect(key:keyForEngine(candidate.engine),language:language,source:source,eleven:elevenKey,textKey:textKey,workspace:qwenWorkspace,voice:elevenVoiceSettings.voice(for:candidate.direction))
            guard valid() else{throw CancellationError()}
            recorder?.event("model_switch_candidate_ready",direction:direction,flow:"session",fields:["model":candidate.engine.benchmarkID,"connect_ms":(candidate.snapshot().connectionSeconds ?? 0)*1000])
            let start=ProcessInfo.processInfo.systemUptime
            var retried=false
            modelSwitchStatus=name+": новая модель готова, ждём короткую паузу"
            while valid(){
                let waited=ProcessInfo.processInfo.systemUptime-start
                if old.switchBoundary(waited:waited) != nil{
                    stage="probe"
                    if !candidate.candidateReady {
                        do{
                            try await candidate.probePreparedConnection()
                            recorder?.event("model_switch_probe",direction:direction,flow:"session",fields:["model":candidate.engine.benchmarkID,"result":candidate.candidateProbeResult?.rawValue ?? "unknown","idle_ms":candidate.preparedAge*1000])
                        }catch{
                            try Task.checkCancellation()
                            guard valid(),!retried else{throw error}
                            retried=true
                            recorder?.event("model_switch_probe",direction:direction,flow:"session",fields:["model":candidate.engine.benchmarkID,"result":candidate.candidateProbeResult?.rawValue ?? "unknown","idle_ms":candidate.preparedAge*1000,"retry":true])
                            stage="reconnect"
                            modelSwitchStatus=name+": переподключаем новую модель; прежняя работает"
                            candidate.resetPreparedTransport()
                            try await candidate.connect(key:keyForEngine(candidate.engine),language:language,source:source,eleven:elevenKey,textKey:textKey,workspace:qwenWorkspace,voice:elevenVoiceSettings.voice(for:candidate.direction))
                            guard valid() else{throw CancellationError()}
                            try candidate.acceptFreshPreparedConnection()
                            recorder?.event("model_switch_candidate_ready",direction:direction,flow:"session",fields:["model":candidate.engine.benchmarkID,"connect_ms":(candidate.snapshot().connectionSeconds ?? 0)*1000,"retry":true])
                        }
                    }
                    guard valid(),candidate.candidateReady else{throw CallError("Новое соединение изменилось.")}
                    stage="commit"
                    if let boundary=old.switchBoundary(waited:ProcessInfo.processInfo.systemUptime-start){
                        let stats=old.snapshot()
                        let next=candidate.engine
                        if old.usePreparedConnection(candidate,boundary:boundary){
                            if direction == .incoming{
                                accumulatedCost += max(0,stats.sent-inLastAccounted)/60*inEngine.rate
                                inLastAccounted=0;inEngine=next;inStats=old.snapshot();inPhase=old.phase
                            }else{
                                accumulatedCost += max(0,stats.sent-outLastAccounted)/60*outEngine.rate
                                outLastAccounted=0;outEngine=next;outStats=old.snapshot();outPhase=old.phase
                            }
                            incoming?.guardSpeechActs=currentVoiceProfile == .controlledIncoming
                            saveSettings()
                            modelSwitchStatus=name+": переключено · второй поток независим"
                            recorder?.event("model_switch_direction",direction:direction,flow:old.flowID,fields:["model":next.benchmarkID,"boundary":boundary.rawValue])
                            return DirectionSwitchResult(bounded:boundary.preservesQueue)
                        }
                        throw CallError("Аудиовыход изменился.")
                    }
                }
                guard waited<10 else{throw CallError("Нет свежих аудиофреймов.")}
                stage="boundary"
                try await Task.sleep(for:.milliseconds(60))
            }
            throw CancellationError()
        }catch{
            if valid(){
                recorder?.event("model_switch_direction_failed",direction:direction,flow:"session",fields:["model":candidate.engine.benchmarkID,"stage":stage,"probe":candidate.candidateProbeResult?.rawValue ?? "not_run"])
            }
            return DirectionSwitchResult(error:name+": "+(error is CallError ? error.localizedDescription:"Новое соединение не готово; прежняя модель сохранена."))
        }
    }
    func applyPreset(_ preset:StudioPreset){
        if switchingModels{cancelModelSwitch()}
        guard !diagnosticActivityInProgress else{notice="Дождитесь окончания проверки.";return}
        guard !translationPaused else{notice="Сначала возобновите перевод.";return}
        var nextDuplex=duplex
        if (preset.outgoing == .translation || preset == .languageCopilot) && !duplex{
            guard !active else{notice="Сначала завершите сеанс и включите виртуальный микрофон в настройках.";return}
            nextDuplex=true
        }
        if active{
            if preset == .languageCopilot && (!credentialReady(outEngine) || !outEngine.providerNames.isSubset(of:consentedProviders)){
                notice="Для языкового помощника согласуй исходящую модель до встречи.";return
            }
            let requestedInput = preset.incoming.incomingEngine(subtitles: preset.subtitles, voice: inEngine, recognizer: captionRecognizer)
            if requestedInput.map({ !$0.providerNames.isSubset(of: consentedProviders) }) == true || nextDuplex && preset.outgoing.needsCloud && !outEngine.providerNames.isSubset(of:consentedProviders){notice="Провайдер не согласован до начала звонка.";return}
            if requestedInput.map({ !credentialReady($0) }) == true || nextDuplex && preset.outgoing.needsCloud && !credentialReady(outEngine){notice="Для этого сценария нужны ключи выбранных моделей.";return}
            if preset.incoming.playsAudio && !speakers.contains(where:{$0.uid==speakerUID}){notice="Для этого сценария подключите наушники.";return}
            if nextDuplex && preset.outgoing.needsMicrophone && (!mics.contains(where:{$0.uid==micUID}) || !virtuals.contains(where:{$0.uid==virtualUID})){notice="Для этого сценария подключите физический и виртуальный микрофоны.";return}
        }
        let rebuildIncoming=active && (listeningMode != preset.incoming || (!listeningMode.playsAudio && subtitlesEnabled != preset.subtitles) || inPhase == .failed)
        let rebuildOutgoing=active && duplex && (outgoingMode != preset.outgoing || outPhase == .failed || copilotEnabled != (preset == .languageCopilot))
        outgoingFallbackActive=false
        if rebuildIncoming{closeIncoming()}
        if rebuildOutgoing{closeOutgoing()}
        // One atomic configuration change: at most one restart of each stream.
        copilotEnabled=preset == .languageCopilot;duplex=nextDuplex;listeningMode=preset.incoming;outgoingMode=preset.outgoing;subtitlesEnabled=preset.subtitles
        defaults.set(outgoingMode == .muted ? OutgoingMode.muted.rawValue : OutgoingMode.original.rawValue, forKey:"outgoingMode")
        if !active { consent=false }
        saveSettings()
        recorder?.event("preset_changed",direction:.incoming,flow:"session",fields:["preset":preset.rawValue])
        if rebuildOutgoing{startOutgoing()}
        if rebuildIncoming{beginIncomingAfterOutgoing()}
        notice="Сценарий: "+preset.title
    }
    private func scheduleRetry(_ direction:Direction,token:UUID,reason:RecoveryReason){
        let localPaused=translationPaused && direction == .outgoing && outgoingMode == .original && (reason == .captureBacklog || reason == .audioConfiguration)
        guard active,autoReconnect,(!translationPaused || localPaused),reason != .none else{return}
        // Reject duplicate and replaced-flow callbacks before spending a retry.
        if direction == .incoming { guard inToken == token, incomingRetry == nil else { return } }
        else { guard outToken == token, outgoingRetry == nil else { return } }
        let delay:Double?
        if direction == .incoming{delay=incomingBudget.take(reason)}else{delay=outgoingBudget.take(reason)}
        guard let delay else{
            if direction == .incoming { inStatus += " · лимит автоповторов исчерпан" }
            else { outStatus += " · лимит автоповторов исчерпан" }
            lastRouteEvent=(direction == .incoming ? "Вход":"Выход")+": лимит автоповторов исчерпан."
            return
        }
        callMonitor.event(.retryScheduled, values:[.retryDelaySeconds:delay], context:.init(direction:direction, recovery:reason))
        lastRouteEvent=(direction == .incoming ? "Вход":"Выход")+": временный сбой. Повтор через "+String(format:"%.0f",delay)+" с."
        let task=Task{[weak self] in
            try? await Task.sleep(for:.seconds(delay))
            guard let self,self.active,(!self.translationPaused || (localPaused && self.outgoingMode == .original)),self.autoReconnect,!Task.isCancelled,
                  let source=self.source,NSRunningApplication(processIdentifier:source.id)?.bundleIdentifier==source.bundle else{return}
            if direction == .incoming{
                guard self.inToken==token,self.inPhase == .failed else{return}
                if self.listeningMode.playsAudio && !HAL.devices().contains(where:{$0.uid==self.speakerUID && $0.speaker}) {
                    self.incomingRetry=nil;self.lastRouteEvent="Вход: ждём возвращения выбранного аудиовыхода.";return
                }
                self.incomingRetry=nil;self.closeIncoming();self.beginIncomingAfterOutgoing()
            }else{
                guard self.outToken==token,self.outPhase == .failed else{return}
                let devices=HAL.devices()
                if !devices.contains(where:{$0.uid==self.micUID && $0.microphone}) || !devices.contains(where:{$0.uid==self.virtualUID && $0.loopback}){
                    self.outgoingRetry=nil;self.lastRouteEvent="Выход: ждём возвращения микрофона или виртуального маршрута.";return
                }
                self.outgoingRetry=nil;self.closeOutgoing();self.startOutgoing()
            }
            self.lastRouteEvent=(direction == .incoming ? "Вход":"Выход")+": выполняется ограниченный автоматический повтор."
        }
        if direction == .incoming{incomingRetry?.cancel();incomingRetry=task;inStatus+=" · повтор"}
        else{outgoingRetry?.cancel();outgoingRetry=task;outStatus+=" · повтор"}
    }
    func selectListeningMode(_ mode: ListeningMode) {
        selectIncomingPresentation(mode, subtitles: subtitlesEnabled)
    }

    func selectSubtitles(_ enabled: Bool) {
        selectIncomingPresentation(listeningMode, subtitles: enabled)
    }

    /// Apply the audible route and its captions in one change. In particular,
    /// going from translated audio to captions opens only one new capture.
    func selectIncomingPresentation(_ mode: ListeningMode, subtitles: Bool) {
        guard !translationPaused else { notice = "Сначала возобнови перевод."; return }
        let routeChanged = mode != listeningMode
        let captionsChanged = subtitles != subtitlesEnabled
        let needsRetry = active && inPhase == .failed
        guard routeChanged || captionsChanged || needsRetry else { return }

        if active, let requested = mode.incomingEngine(subtitles: subtitles, voice: inEngine, recognizer: captionRecognizer) {
            guard requested.providerNames.isSubset(of: consentedProviders) else {
                notice = "Провайдер входа не согласован до начала звонка."; return
            }
            guard credentialReady(requested) else {
                notice = "Добавьте ключ входящей модели."; return
            }
        }
        if active && mode.playsAudio && !speakers.contains(where: { $0.uid == speakerUID }) {
            notice = "Подключите физический аудиовыход."; return
        }

        if switchingModels { cancelModelSwitch() }
        let requestedEngine = mode.incomingEngine(subtitles:subtitles,voice:inEngine,recognizer:captionRecognizer)
        var rebuild = active && (needsRetry || routeChanged || requestedEngine != incomingCloudEngine)
        if rebuild, !needsRetry, let flow=incoming, !flow.isClosed,
           flow.engine == requestedEngine, flow.engine.isLive || flow.engine == .translate {
            let speaker = speakers.first { $0.uid == speakerUID }
            if flow.capture == nil && inPhase == .connecting {
                // The in-flight handshake reads the latest mode before starting capture.
                rebuild = false
            } else if let capture = flow.capture as? IncomingCapture {
                do {
                    try flow.applyIncomingPresentation(mode,speaker:speaker,volume:Float(volume),setMute:capture.setOriginalMuted)
                    rebuild = false
                } catch {
                    // Unsupported in-place HAL changes use the normal async
                    // capture rebuild instead of starting a tap on the UI thread.
                    rebuild = true
                }
            }
            if !rebuild { inDeviceID = mode.playsAudio ? speaker?.id : nil }
        }
        if rebuild { closeIncoming() }
        listeningMode = mode
        if captionsChanged { liveCaptions.preview("") }
        subtitlesEnabled = subtitles
        if !active { consent = false }
        if active { logMonitor(.modeChange,.incoming) }
        saveSettings()
        recorder?.event("mode_changed", direction: .incoming, flow: "session",
                        fields: ["mode": mode.rawValue, "subtitles": subtitles])
        if rebuild { beginIncomingAfterOutgoing() }
    }

    var silentIncomingHint: String? {
        guard active, !translationPaused, incomingCloudEngine != nil,
              inStats.telemetry.inputPeak == 0, inStats.telemetry.quietSeconds >= 6 else { return nil }
        return (incoming?.capture as? IncomingCapture)?.captureHint ?? "Нет звука от " + (source?.name ?? "приложения звонка") + " · проверь источник"
    }

    var quickOutgoingStatus:String {
        if outgoingMode == .muted { return "Микрофон выключен" }
        if sharedLoopbackBlocked { return "Виртуальный микрофон занят другим приложением" }
        if outPhase == .failed { return "Сбой · проверь выход" }
        if active, outgoing?.fastCloudFailure != nil {
            return heldOutgoingToken == nil ? "Перевод остановлен · включи свой голос" : "Перевод остановлен · отпусти клавишу"
        }
        if outPhase == .connecting {
            return outgoingMode == .translation ? "Подключаем перевод" : "Подключаем микрофон"
        }
        if active, let gate = outgoing?.fastGate, gate.hasQueuedTurns {
            return gate.capturingQueuedTurn ? "Запись фразы · предыдущая в работе" : "Следующая фраза в очереди"
        }
        if active,let route=outgoing?.fastRoute{
            switch route{
            case .original:
                if let flow = outgoing, flow.catchingUpOriginal {
                    let delay = flow.originalPlayout.bufferedSeconds + outStats.queue
                    if delay >= 1 { return String(format:"Мой голос · задержка %.1f с",delay) }
                    return "Доигрываю очередь голоса"
                }
                return "Мой голос · без перевода"
            case .pending:return outgoing?.fastGate?.turnSealed == true
                ? "Фраза сохранена · жду подключения" : "Запоминаю речь · подключаю перевод"
            case .translation:return "Перевод → "+outTarget.uppercased()+" · говори"
            case .draining:return "Завершаю перевод · можно говорить"
            case .closed:break
            }
        }
        if active, outgoingMode == .translation, outgoing?.microphoneWaitingForSpeech == true { return "Перевод включён · жду речь" }
        if outgoingMode == .translation {
            if manualMicrophone && !talking{return "Перевод готов · ручной микрофон закрыт"}
            if outPhase == .waiting || outPhase == .live{return "Перевод готов · говори ("+outTarget.uppercased()+")"}
            return "Перевод выбран · ждём готовности"
        }
        return outPhase == .live ? "Мой голос · без перевода" : "Мой голос"
    }

    var canChooseMicrophone: Bool {
        guard !diagnosticActivityInProgress else { return false }
        guard active else { return true }
        let flow = outgoing
        let hasLiveTranslation = duplex && outgoingMode == .translation && outPhase != .failed && flow != nil
        return !RouteSelection.liveMicrophoneChangeBlocked(
            switching: switchingModels, capturingOwnCaptions: notebookSpeaking,
            interrupting: notebookInterrupting, heldOrDraining: heldOutgoingToken != nil || finishingTranslatedTurn,
            manualMicOpen: manualMicrophone && talking, connecting: outPhase == .connecting,
            delayedOriginal: flow?.catchingUpOriginal == true, translating: hasLiveTranslation,
            drainedTranslation: flow?.switchBoundaryReady == true)
    }

    /// Switch only the mic-dependent route. Reset the old graph and its tokens
    /// before reopening so late callbacks/readers cannot reach the new route.
    @discardableResult
    func selectMicrophone(_ uid: String?) -> Bool {
        guard canChooseMicrophone else {
            notice = "Дождись конца текущей реплики или подключения микрофона."
            return false
        }
        let latest = active ? routing.devices() : devices
        let available = latest.filter(\.microphone)
        let next = uid ?? RouteSelection.choose(available, selected: micUID, automatic: true, defaultID: automaticDeviceIDs(in: latest).mic)
        guard let mic = available.first(where: { $0.uid == next }) else {
            notice = "Микрофон больше недоступен."
            return false
        }
        let changed = micUID != next || (duplex && outgoingMode.needsMicrophone && outMicDeviceID != mic.id)
        autoMic = uid == nil
        micUID = next
        // Do not persist transient pause-mode choices during an active call.
        if let persist = routing.persistMic { persist(micUID, autoMic) }
        else {
            defaults.set(micUID, forKey: "micUID")
            defaults.set(autoMic, forKey: "autoMic")
        }
        guard active, changed else { return true }
        if latest != devices { devices = latest }
        if duplex && outgoingMode.needsMicrophone && !sharedLoopbackBlocked {
            closeOutgoing()
            outgoingBudget = RetryBudget()
            startOutgoing()
        }
        if let recorder {
            recordingInputs?.updateMicrophone(mic, writer: recorder)
            recorder.event("microphone_changed", direction: .outgoing, flow: "session")
        }
        routeCheckAt = .distantPast
        if outPhase != .failed && !sharedLoopbackBlocked {
            notice = "Микрофон: " + mic.name + ". Дождись готовности перед следующей фразой."
            lastRouteEvent = notice
        }
        return true
    }
    var canToggleOutgoingTranslation:Bool{
        active && duplex && !translationPaused && !switchingModels && outgoingMode != .muted
    }
    private func cancelFastWarm(){
        fastWarmID=UUID();fastWarmTask?.cancel();fastWarmTask=nil
        fastWarm?.close();fastWarm=nil;fastWarmReady=false
    }
    // Preconnect an entirely separate, audio-free session. One attempt while
    // original continues and one retry; no silence or microphone frames sent.
    private func maintainFastWarm(){
        guard active,fastTalkEligible,let flow=outgoing,!flow.isClosed,flow.fastCloudFailure == nil,
              flow.fastRoute == .original || flow.fastRoute == .pending else{return}
        if let candidate=fastWarm,candidate.engine != outEngine{cancelFastWarm();fastWarmFailures=0}
        // GPT-Live produces output even without microphone input. The parked
        // socket has no reader, so a recent pong cannot vouch for queued audio.
        if let candidate = fastWarm, candidate.expiredIdleAudio {
            cancelFastWarm()
            warmOnDemand = true
        }
        if warmOnDemand && flow.fastRoute == .original { return }
        if flow.fastRoute == .pending && commitFastWarmIfReady(){return}
        if let candidate=fastWarm{fastWarmReady=candidate.candidateReady;return}
        guard fastWarmTask==nil,fastWarmFailures<2,
              ProcessInfo.processInfo.systemUptime-fastWarmLastAttempt>=1 else{return}
        guard credentialReady(outEngine),outEngine.providerNames.isSubset(of:consentedProviders) else{return}
        let candidate=Flow(engine:outEngine,direction:.outgoing),id=UUID(),token=outToken,key=keyForEngine(outEngine)
        fastWarmID=id;fastWarm=candidate;fastWarmLastAttempt=ProcessInfo.processInfo.systemUptime
        fastWarmTask=Task{[weak self,weak flow] in
            guard let self,let flow else{candidate.close();return}
            defer {
                if self.fastWarmID==id {
                    self.fastWarmTask=nil;self.fastWarm=nil;self.fastWarmReady=false
                    candidate.close()
                }
            }
            @MainActor func valid()->Bool{
                self.active && self.outToken==token && self.fastWarmID==id && !Task.isCancelled && self.fastTalkEligible
                    && self.outEngine==candidate.engine && !flow.isClosed && flow.fastCloudFailure == nil &&
                    (flow.fastRoute == .original || flow.fastRoute == .pending)
            }
            do{
                try await candidate.connect(key:key,language:self.outTarget,source:self.target,eleven:self.elevenKey,textKey:self.textKey,workspace:self.qwenWorkspace,voice:self.elevenVoiceSettings.voice(for:candidate.direction))
                guard valid() else{return}
                try candidate.acceptFreshPreparedConnection()
                self.fastWarmFailures=0;self.fastWarmReady=true
                self.callMonitor.event(.warmReady,values:[.warmMs:(candidate.snapshot().connectionSeconds ?? 0)*1000],context:.init(direction:.outgoing,engine:candidate.engine))
                if flow.fastRoute == .pending && self.commitFastWarmIfReady(){return}
                // Refresh readiness off the hotkey path. If the server closes
                // the idle connection, only the candidate is discarded.
                while valid(){
                    try await Task.sleep(for:.seconds(1.4))
                    guard valid() else{return}
                    if flow.fastRoute == .pending && self.commitFastWarmIfReady(){return}
                    try await candidate.probePreparedConnection()
                    guard valid() else{return}
                    self.fastWarmReady=candidate.candidateReady
                    if flow.fastRoute == .pending && self.commitFastWarmIfReady(){return}
                }
            }catch{
                if valid(){
                    self.fastWarmFailures+=1
                    var metrics: [CallMonitor.Metric:Double] = [:]
                    let error = error as NSError
                    if error.domain == NSURLErrorDomain { metrics[.osError] = Double(error.code) }
                    self.callMonitor.event(.warmFailed,values:metrics,context:.init(direction:.outgoing,engine:candidate.engine))
                }
            }
        }
    }
    @discardableResult private func commitFastWarmIfReady()->Bool{
        guard let flow=outgoing,flow.fastRoute == .pending,let candidate=fastWarm,
              candidate.engine==outEngine,flow.adoptFastPrepared(candidate) else{return false}
        fastWarm=nil;cancelFastWarm();warmOnDemand=false
        talking = !flow.fastDraining
        outPhase = flow.phase; outStatus = flow.status
        notice = flow.fastDraining ? "Можно говорить. Собеседник услышит твой голос после перевода." : "Перевод готов · говори. Следующий тап завершит фразу."
        return true
    }
    private func finishFastTalk(force:Bool,preserveScheduled:Bool=false){
        guard let flow=outgoing,flow.fastRoute != nil else{return}
        cancelFastWarm()
        if flow.fastGate?.hasQueuedTurns == true {
            guard flow.advanceQueuedTurn(engine:outEngine) else {
                flow.failure("Не удалось продолжить очередь реплик. Повтори последнюю фразу.",diagnostic:.originalRender)
                return
            }
            if force { rememberOutgoingIncident("Предыдущая фраза могла прозвучать не полностью.") }
            fastWarmFailures=0; fastWarmLastAttempt=0
            talking = heldOutgoingToken != nil
            outPhase=flow.phase; outStatus=flow.status
            logMonitor(.modeChange,.outgoing)
            maintainFastWarm()
            return
        }
        guard flow.returnFastOriginal(preserveScheduled:preserveScheduled) else{flow.failure("Не удалось вернуть локальный голос. Виртуальный микрофон остановлен.",diagnostic:.originalRender);return}
        outgoingMode = .original;talking=false;outPhase=flow.phase;outStatus=flow.status
        logMonitor(.modeChange,.outgoing)
        fastWarmFailures=0;fastWarmLastAttempt=0
        if force {
            notice = "Истекло время ожидания перевода. Включён твой голос. Последняя фраза могла прозвучать не полностью."
            rememberOutgoingIncident(notice)
        } else {
            notice = "Мой голос · перевод закончен."
        }
        maintainFastWarm()
    }
    private func fastTalkTick(){
        outgoing?.checkFastPendingDeadline(now:ProcessInfo.processInfo.systemUptime)
        maintainFastWarm()
    }
    var canHoldTranslation: Bool {
        canToggleOutgoingTranslation && outgoingMode == .original &&
            (!fastTalkEligible || outgoing?.fastRoute == .original)
    }

    @discardableResult func beginHeldTranslation() -> String? {
        guard heldOutgoingToken == nil else { return nil }
        if finishingTranslatedTurn {
            guard canToggleOutgoingTranslation, let flow = outgoing, let gate = flow.fastGate else { return nil }
            guard gate.enqueueHold() else {
                if gate.queuedOverflowed {
                    flow.failure("Очередь реплик заполнена. Повтори последнюю фразу.", diagnostic: .fastPendingBufferFull)
                }
                return "Не удалось принять новую реплику."
            }
            heldOutgoingToken=outToken
            armHoldWatchdog()
            talking=true
            logMonitor(.holdDown,.outgoing)
            return nil
        }
        guard outgoingMode == .original else { return nil }
        guard canHoldTranslation else {
            notice = "Дождись подключения микрофона и нажми снова."
            return notice
        }
        callMonitor.event(.holdDown, values:[.isHeld:1], context:.init(direction:.outgoing, engine:outEngine, fastRoute:outgoing?.fastRoute))
        if outgoing?.fastRoute == .original {
            selectOutgoingMode(.translation, held: true)
        } else {
            selectTranslationForSpeech()
        }
        guard outgoingMode == .translation else { return notice }
        heldOutgoingToken = outToken
        armHoldWatchdog()
        return nil
    }

    /// A lost key-up (secure input, hotkey conflict) must not leave the
    /// microphone translated into the call indefinitely.
    static let holdWatchdogSeconds: Double = 90
    private var holdGeneration = 0
    private func armHoldWatchdog() {
        holdGeneration &+= 1
        let generation = holdGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.holdWatchdogSeconds))
            guard let self, self.holdGeneration == generation, self.heldOutgoingToken != nil else { return }
            self.endHeldTranslation()
            self.notice = "Удержание сброшено: клавиша перевода не отпускалась \(Int(Self.holdWatchdogSeconds)) с."
        }
    }

    func endHeldTranslation() {
        endLocalVoiceFeedback(.legacyHold)
        guard let token = heldOutgoingToken else { return }
        commandHoldActive = false; commandHoldToken = nil
        logMonitor(.holdUp, .outgoing)
        heldOutgoingToken = nil
        guard token == outToken && outgoingMode == .translation else { return }
        if outgoing?.fastGate?.sealQueuedHold() == true { talking=false; return }
        selectOutgoingMode(.original)
    }

    /// An explicit request to speak also opens a manually gated microphone.
    /// Scope a delayed opening to this exact outgoing flow generation.
    func selectTranslationForSpeech() {
        selectOutgoingMode(.translation)
        guard active, outgoingMode == .translation, manualMicrophone, !translationPaused,
              let flow = outgoing, !flow.isClosed, !talking else { return }
        if flow.phase == .live || flow.phase == .waiting {
            toggleSpeaking()
        } else if outPhase == .connecting {
            manualOpenOnReady = outToken
            notice = "Подключаю перевод. Говори, когда микрофон откроется."
        }
    }

    var originalCutAction: OutgoingCutAction? {
        guard active, duplex, !translationPaused else { return nil }
        return OutgoingCutAction.available(mode: outgoingMode, catchingUpOriginal: outgoing?.catchingUpOriginal == true)
    }

    var canInterruptWithOriginal: Bool { originalCutAction != nil }

    func interruptWithOriginal() {
        guard let action = originalCutAction else { return }
        cancelLocalVoiceFeedback()
        commandHoldActive = false; commandHoldToken = nil
        callTranslationPress = nil
        logMonitor(.interrupt,.outgoing)
        heldOutgoingToken=nil;manualOpenOnReady=nil
        if switchingModels { cancelModelSwitch() }
        cancelFastWarm()
        if let flow=outgoing, flow.fastRoute != nil, flow.interruptWithOriginal() {
            outgoingMode = .original;outgoingFallbackActive=false;talking=false
            outPhase=flow.phase;outStatus=flow.status
            fastWarmFailures=0;fastWarmLastAttempt=0
            maintainFastWarm()
            notice = action == .skipOriginal ? "Очередь пропущена. Говори своим голосом." : "Говори своим голосом."
        } else {
            // In a plain provider session the local graph owns a distinct
            // microphone capture. Closing the old one invalidates its work.
            closeOutgoing();outgoingFallbackActive=false;outgoingMode = .original
            talking=false;startOutgoing()
            notice="Перевод прерван. Подключается обычный микрофон."
        }
    }

    /// Returned text is actionable feedback for the mini-panel, menu and hotkey.
    @discardableResult func toggleOutgoingTranslation() -> String? {
        // Ending a turn is idempotent. Only the explicit interrupt action cuts speech.
        if finishingTranslatedTurn { return nil }
        if active, outgoingMode == .translation, outPhase == .failed, !translationPaused, !switchingModels {
            selectOutgoingMode(.translation)
            return nil
        }
        heldOutgoingToken = nil
        if manualOpenOnReady == outToken {
            manualOpenOnReady = nil
            selectOutgoingMode(.original)
            return nil
        }
        if active && duplex && manualMicrophone && outgoingMode == .translation && !translationPaused && !switchingModels {
            let wasTalking = talking
            toggleSpeaking()
            return wasTalking == talking ? notice : nil
        }
        let decision=QuickOutgoingPolicy.decide(active:active,duplex:duplex,paused:translationPaused,
            switching:switchingModels,mode:outgoingMode,hasProviderConsent:outEngine.providerNames.isSubset(of:consentedProviders),
            credentialReady:credentialReady(outEngine),routesReady:mics.contains{ $0.uid==micUID } && virtuals.contains{ $0.uid==virtualUID })
        switch decision {
        case .blocked(let reason):notice=reason;return reason
        case .change(let mode):
            if mode == .translation { selectTranslationForSpeech() } else { selectOutgoingMode(mode) }
            if outgoingMode == mode && outgoing?.fastRoute == nil {
                notice=mode == .translation ? "Подключаем перевод. Дождись готовности, затем говори ("+outTarget.uppercased()+")." : "Возвращаем обычный голос. Входящий звук и субтитры не изменены."
            }
            return outgoingMode == mode || (mode == .original && finishingTranslatedTurn) ? nil : notice
        }
    }
    func selectOutgoingMode(_ mode:OutgoingMode, held: Bool = false){
        if mode == .muted { cancelLocalVoiceFeedback() }
        commandHoldActive = false; commandHoldToken = nil
        let previousMode = outgoingMode, previousRoute = outgoing?.fastRoute
        defer {
            if active, previousMode != outgoingMode || previousRoute != outgoing?.fastRoute {
                logMonitor(.modeChange, .outgoing)
            }
        }
        notebookInterrupting = false; resumeNotebookTranslation = nil
        heldOutgoingToken = nil; manualOpenOnReady = nil
        guard !translationPaused else{notice="Сначала возобнови перевод.";return}
        if active && mode.needsMicrophone && sharedLoopbackBlocked {
            guard let source else { return }
            let state = routing.loopback(source, virtuals.first(where: { $0.uid == virtualUID })?.id)
            guard state != .occupied, !handoffRequiresExclusive || state == .exclusiveSelected else {
                notice = sharedLoopbackWarning
                return
            }
            // Only an explicit request reopens transmission after a competing
            // virtual-microphone consumer was detected.
            sharedLoopbackBlocked = false
        }
        if switchingModels{cancelModelSwitch()}
        if mode == outgoingMode {
            if outgoingFallbackActive {outgoingFallbackActive=false}
            if active && outPhase == .failed{outgoingBudget=RetryBudget();closeOutgoing();startOutgoing()}
            return
        }
        if active && duplex && mode.needsCloud && !outEngine.providerNames.isSubset(of:consentedProviders){notice="Провайдер исходящего перевода не согласован до начала звонка.";return}
        if active && duplex && mode.needsCloud && !credentialReady(outEngine){notice="Добавьте ключ исходящей модели.";return}
        if active && duplex && mode.needsMicrophone && (!mics.contains(where:{$0.uid==micUID}) || !virtuals.contains(where:{$0.uid==virtualUID})){notice="Подключите физический и виртуальный микрофоны.";return}
        if active,fastTalkEligible,let flow=outgoing,!flow.isClosed,let route=flow.fastRoute {
            if mode == .translation && route == .original && flow.phase == .live {
                guard flow.beginFastPending(engine:outEngine, held:held) else{
                    notice="Микрофон ещё настраивается. Дождись готовности."
                    return
                }
                outgoingMode = .translation;talking=true
                // Give a user turn its own retry budget, even when an idle
                // attempt was still connecting at the instant of the press.
                fastWarmFailures = 0
                fastWarmLastAttempt = 0
                notice="Начало речи сохраняется · подключаем перевод"
                if !commitFastWarmIfReady(){maintainFastWarm()}
                return
            }
            if mode == .original {
                if flow.fastCloudFailure != nil {
                    if !flow.finishFailedFastTurn() { flow.originalRenderFailed(CallError("Не удалось вернуть локальный голос.")) }
                    return
                }
                if route == .pending {
                    if flow.fastGate?.turnSealed == true { return }
                    flow.fastGate?.sealPending()
                    talking = false
                    notice = "Фраза сохранена. Можешь говорить дальше своим голосом."
                    return
                }
                if route == .translation {
                    if flow.beginFastDrain(){talking=false;notice="Можно говорить. Собеседник услышит твой голос после перевода.";return}
                }
                if route == .draining { return }
            }
        }
        translationPaused=false;prePause=nil
        if active{closeOutgoing()}
        outgoingFallbackActive=false
        outgoingMode=mode;if !active{consent=false}
        if mode == .muted || previousMode == .muted {
            defaults.set(mode == .muted ? OutgoingMode.muted.rawValue : OutgoingMode.original.rawValue, forKey:"outgoingMode")
        }
        recorder?.event("mode_changed",direction:.outgoing,flow:"session",fields:["mode":mode.rawValue])
        if active{startOutgoing()}
    }
    func togglePauseTranslation(){
        if switchingModels{cancelModelSwitch()}
        guard active else{return}
        if translationPaused,let modes=prePause{
            if modes.0.incomingEngine(subtitles: modes.2, voice: inEngine, recognizer: captionRecognizer).map({ !credentialReady($0) || !$0.providerNames.isSubset(of: consentedProviders) }) == true || duplex && modes.1.needsCloud && !credentialReady(outEngine){notice="Ключ модели недоступен. Перевод остаётся на паузе.";return}
            closeIncoming();closeOutgoing()
            listeningMode=modes.0;outgoingMode=modes.1;subtitlesEnabled=modes.2;translationPaused=false;prePause=nil
            if duplex{startOutgoing()};beginIncomingAfterOutgoing()
            notice="Возобновляем перевод."
        }else{
            let restoreMode: OutgoingMode = outgoingFallbackActive || continuousTranslationRequested
                ? .translation : outgoingMode == .muted ? .muted : .original
            endNotebookSpeech(); notebookInterrupting=false; resumeNotebookTranslation=nil
            cancelLocalVoiceFeedback()
            prePause=(listeningMode,restoreMode,subtitlesEnabled)
            outgoingFallbackActive=false
            let modes=PausePolicy.modes(incoming:listeningMode,outgoing:outgoingMode,manual:manualMicrophone,talking:talking,copilot:copilotEnabled)
            closeIncoming();closeOutgoing()
            listeningMode=modes.0;outgoingMode=modes.1;subtitlesEnabled=false;translationPaused=true
            if duplex{startOutgoing()};startIncoming()
            notice="Пауза: перевод не отправляется в API. Выключенные направления остаются выключенными."
        }
    }
    private func startIncoming(waitForOutgoingRoute:Bool=false){
        guard active else{return}
        guard let source, routing.presence(source) == .present else{inPhase = .failed;inStatus="Приложение звонка закрылось. Завершите сеанс и выберите его снова.";notice=inStatus;return}
        let mode=listeningMode, cloud=mode.needsCloud(subtitles:subtitlesEnabled)
        let selected=speakers.first(where:{$0.uid==speakerUID})
        inDeviceID=mode.playsAudio ? selected?.id : nil
        if !cloud && !mode.needsCapture {
            inPhase = .suspended;inStatus="Оригинал · без API";notice="Оригинал слышен; входящий перевод выключен.";return
        }
        inToken=UUID();let token=inToken
        let engine = mode.incomingEngine(subtitles: subtitlesEnabled, voice: inEngine, recognizer: captionRecognizer) ?? inEngine
        let flow=Flow(rendersAudio:mode.playsAudio,engine:engine),key=self.keyForEngine(engine),language=target
        flow.recording=isRecording ? recorder : nil;flow.direction = .incoming
        flow.guardSpeechActs=currentVoiceProfile == .controlledIncoming
        flow.onCaptionDraft = { [weak self] translated, text in
            guard let self, self.inToken == token, self.subtitlesEnabled else { return }
            if translated {
                self.liveCaptions.preview(self.incoming?.translationDraft ?? "")
                self.inStats.text = text
            } else { self.inStats.originalText = text }
        }
        flow.onText={[weak self] translated,text in
            guard let self, self.inToken == token else { return }
            self.appendTranscript(text,direction:.incoming,translated:translated)
        }
        incoming=flow;inPhase = .connecting;inStatus="Подключение…";inStats=FlowStats();inLastAccounted=0
        flow.onFailure={[weak self,weak flow] message in
            guard let self,let flow,self.inToken==token else{return}
            self.logMonitor(.fault,.incoming)
            self.inStatus=message+" Оригинал возвращён.";self.inPhase = .failed;self.inStats=flow.snapshot();self.notice=self.inStatus;self.lastRouteEvent="Вход: сбой, оригинал восстановлен."
            self.saveQualityDiagnostic(self.diagnosticReport+"\nСбой: входящий поток; класс восстановления \(flow.recoveryReason)")
            self.scheduleRetry(.incoming,token:token,reason:flow.recoveryReason)
        }
        inTask=Task{[weak self,weak flow] in
            guard let self,let flow else{return}
            do{
                // Start the incoming WebSocket concurrently with outgoing.
                // Only graph activation waits for a potentially changing
                // Bluetooth mic route; original remains audible meanwhile.
                if cloud{try await flow.connect(key:key,language:language,source:self.outTarget,eleven:self.elevenKey,textKey:self.textKey,workspace:self.qwenWorkspace,voice:self.elevenVoiceSettings.voice(for:flow.direction))}
                guard self.active,self.inToken==token,!Task.isCancelled,!flow.isClosed else{flow.close();return}
                if waitForOutgoingRoute {
                    let deadline=ProcessInfo.processInfo.systemUptime+25
                    while self.active && self.inToken==token && self.outPhase == .connecting && !self.outgoingGraphReady && ProcessInfo.processInfo.systemUptime<deadline {
                        flow.status="API готов · ждём аудиомаршрут микрофона"
                        try await Task.sleep(for:.milliseconds(50))
                    }
                    guard self.active,self.inToken==token,!Task.isCancelled,!flow.isClosed else{flow.close();return}
                }
                let mode = self.listeningMode
                let mute = mode.mutesOriginal
                let speaker = self.speakers.first { $0.uid == self.speakerUID }
                // The process tap is created below with this same mute policy.
                try flow.applyIncomingPresentation(mode,speaker:speaker,volume:Float(self.volume),setMute:{ _ in })
                guard self.active,self.inToken==token,!Task.isCancelled,!flow.isClosed else{flow.close();return}
                let frameBytes=cloud ? 1920:CaptureQueuePolicy.packetBytes(engine:flow.engine,cloud:cloud)
                let slots=CaptureQueuePolicy.slots(packetBytes:frameBytes,cloud:cloud)
                let onOverflow:@Sendable ()->Void = {[weak self] in Task{@MainActor in
                    guard let self,self.inToken==token else{return};self.incoming?.captureOverflow()
                }}
                let packets=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(slots))
                flow.continuation=packets.continuation
                do {
                    if cloud {
                        let capture = IncomingCapture(source: source)
                        flow.capture = capture
                        try await capture.start(mute: mute, output: packets.continuation, packetBytes: frameBytes, slots: slots, overflow: onOverflow)
                    } else {
                        let tap = ProcessTap()
                        flow.capture = tap
                        try await tap.start(source: source, mute: mute, continuation: packets.continuation, packetBytes: frameBytes, onOverflow: onOverflow)
                    }
                    flow.mutedOriginal = mode == .translationOnly
                }
                catch{
                    flow.capture?.stop()
                    if mute {throw CallError("Не удалось заглушить оригинал: "+error.localizedDescription+" Проверьте «Запись экрана и системного звука».")}
                    let fallback=ScreenFallback(),pair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(slots))
                    flow.capture=fallback;flow.continuation=pair.continuation
                    try await fallback.start(source:source,continuation:pair.continuation,packetBytes:frameBytes,onOverflow:onOverflow,onError:{[weak self] m in Task{@MainActor in if self?.inToken==token{self?.incoming?.failure(m,diagnostic:.captureDevice)}}})
                    guard self.active,self.inToken==token,!Task.isCancelled else{flow.close();return}
                    flow.start(pair.stream)
                    self.notice=mode == .originalAndSubtitles ? "Оригинал + субтитры: озвучка перевода выключена." : "Режим совместимости: оригинал остаётся слышен."
                    return
                }
                guard self.active,self.inToken==token,!Task.isCancelled else{flow.close();return}
                if cloud{flow.start(packets.stream)}else{flow.startLocal(packets.stream,passthrough:false)}
                self.notice=mode.help
            }catch{
                if self.inToken==token,!Task.isCancelled {flow.failure(error,diagnostic:cloud ? .other : .localStartup)}
                else{flow.close()}
            }
        }
    }
    private func startOutgoing(){
        guard active else{return}
        outgoingGraphReady=false
        guard duplex else{outPhase = .idle;outStatus="Виртуальный микрофон выключен";return}
        let mode=outgoingMode
        if mode == .muted{outPhase = .suspended;outStatus="Тишина в виртуальном микрофоне";return}
        guard let mic=mics.first(where:{$0.uid==micUID}),let loop=virtuals.first(where:{$0.uid==virtualUID}) else{
            outPhase = .failed;outStatus="Физический или виртуальный микрофон недоступен.";rememberOutgoingIncident(outStatus);notice=outStatus;return
        }
        guard let source, routing.presence(source) == .present else {
            outPhase = .failed; outStatus = "Приложение звонка недоступно."; notice = outStatus; return
        }
        guard protectOutgoingLoopback(source: source, loop: loop.id) else {
            outPhase = .failed; outStatus = sharedLoopbackWarning; notice = outStatus; return
        }
        if let startGraph = routing.startOutgoingGraph {
            outMicDeviceID = mic.id; outLoopDeviceID = loop.id
            handoffRequiresExclusive = false
            startGraph(mic, loop, mode)
            outPhase = .live; outStatus = "Активен"
            return
        }
        outMicDeviceID=mic.id;outLoopDeviceID=loop.id
        let cloud=mode.needsCloud
        outToken=UUID();let token=outToken
        let flow=Flow(engine:outEngine,direction:.outgoing),key=self.keyForEngine(outEngine),language=outTarget
        flow.recording=isRecording ? recorder : nil;flow.direction = .outgoing
        flow.allowOriginalFallback=OriginalFallbackPolicy.allowed(active:active,cloud:cloud,outgoing:true,manual:manualMicrophone,enabled:QuickOutgoingPolicy.failOpen(configured:failOpenOriginal,copilot:copilotEnabled))
        flow.onLocalFallback={[weak self,weak flow] reason in
            guard let self,let flow,self.active,self.outToken==token else{return}
            self.rememberOutgoingIncident(reason)
            self.outgoingFallbackActive=true;self.outgoingMode = .original
            self.outStatus=flow.status;self.outPhase=flow.phase
            self.notice="Перевод прервался · собеседнику передаётся ваш живой голос. Нажмите «Перевод», чтобы восстановить озвучку."
            self.lastRouteEvent=self.notice
            self.saveQualityDiagnostic(self.diagnosticReport+"\nАварийное переключение на оригинал")
        }
        flow.onText={[weak self] translated,text in self?.appendTranscript(text,direction:.outgoing,translated:translated)}
        talking=false;flow.inputEnabled = true
        let captureGate=manualMicrophone && cloud ? MicCaptureGate(initiallyOpen:false) : nil
        flow.captureGate=captureGate
        let fastGate=fastTalkEligible ? FastTalkCaptureGate(initial:.original) : nil
        if cloud { fastGate?.transition(to:.translation) }
        flow.fastGate=fastGate
        flow.onFastDrainReady={[weak self] expired in
            guard let self,self.active,self.outToken==token else{return}
            self.finishFastTalk(force:expired,preserveScheduled:expired)
        }
        flow.onFastCloudFailure = { [weak self, weak flow] reason in
            guard let self, let flow, self.active, self.outToken == token else { return }
            self.rememberOutgoingIncident(reason)
            self.outStatus = flow.status
        }
        flow.onFastReturnAfterFailure={[weak self,weak flow] reason, alreadyReported in
            guard let self,let flow,self.active,self.outToken==token else{return}
            if !alreadyReported { self.rememberOutgoingIncident(reason) }
            self.cancelFastWarm();self.outgoingMode = .original;self.talking=false
            self.outStatus=flow.status;self.outPhase=flow.phase
            self.logMonitor(.recovered,.outgoing)
            self.notice=reason+" Возвращён свой голос. Повтори фразу, которую переводил."
            self.fastWarmFailures=0;self.fastWarmLastAttempt=0
            self.maintainFastWarm()
        }
        outgoing=flow;outPhase = .connecting;outStatus="Подключение…";outStats=FlowStats();outLastAccounted=0
        if fastGate != nil && !cloud{fastWarmFailures=0;fastWarmLastAttempt=0;maintainFastWarm()}
        flow.onFailure={[weak self,weak flow] message in
            guard let self,let flow,self.outToken==token else{return}
            self.rememberOutgoingIncident(message)
            self.cancelFastWarm();self.talking=false;self.outStatus=message;self.outPhase = .failed;self.outStats=flow.snapshot()
            self.notice="Исходящий поток недоступен. Виртуальный микрофон молчит; выберите обычный микрофон в звонке или повторите подключение."
            self.lastRouteEvent="Выход: сбой, перевод остановлен."
            self.saveQualityDiagnostic(self.diagnosticReport+"\nСбой: исходящий поток; класс восстановления \(flow.recoveryReason)")
            // Startup/capture failures may require reopening the graph. A
            // cloud failure must not leave a continuously open mic silent.
            if OriginalFallbackPolicy.allowed(active:self.active,cloud:cloud,outgoing:true,manual:self.manualMicrophone,enabled:QuickOutgoingPolicy.failOpen(configured:self.failOpenOriginal,copilot:self.copilotEnabled)){
                self.closeOutgoing();self.outgoingFallbackActive=true;self.outgoingMode = .original
                self.startOutgoing()
                self.notice="Перевод недоступен · восстанавливаем живой голос в виртуальном микрофоне. Нажмите «Перевод» для новой попытки."
                self.lastRouteEvent=self.notice
                return
            }
            self.scheduleRetry(.outgoing,token:token,reason:flow.recoveryReason)
        }
        outTask=Task{[weak self,weak flow] in
            guard let self,let flow else{return}
            do{
                guard let mic=HAL.devices().first(where:{$0.uid==mic.uid && $0.microphone}),
                      let loop=HAL.devices().first(where:{$0.uid==loop.uid && $0.loopback}),mic.uid != loop.uid else{throw CallError("Физический или виртуальный микрофон отключён.")}
                flow.device=loop
                let playback=AudioPlayback(outputDevice:loop.id,policy:cloud ? (flow.engine == .translate ? .fast : .accuracy) : .passthrough)
                flow.playback=playback
                if cloud{try await flow.connect(key:key,language:language,source:self.target,eleven:self.elevenKey,textKey:self.textKey,workspace:self.qwenWorkspace,voice:self.elevenVoiceSettings.voice(for:flow.direction))}
                guard self.active,self.outToken==token,!Task.isCancelled else{flow.close();return}
                let frameBytes=fastGate != nil ? 960:(cloud ? 1920:CaptureQueuePolicy.packetBytes(engine:flow.engine,cloud:cloud))
                // The capture graph survives hot model switches. Reserve the larger
                // slot count here; the sender enforces the active model's age limit.
                let slots=CaptureQueuePolicy.slots(packetBytes:frameBytes,cloud:cloud || fastGate != nil,
                                                   outgoingLiveSpeech:true)
                let onOverflow:@Sendable ()->Void = {[weak self] in Task{@MainActor in
                    guard let self,self.outToken==token else{return};self.outgoing?.captureOverflow()
                }}
                let pair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(slots))
                flow.continuation=pair.continuation
                let local = flow.originalPlayout
                let capture=CameraMic(gate:captureGate,deferAdmission:true,fastGate:fastGate,
                    onLocalOriginal:{ data,epoch in local.capture(data,epoch:epoch) })
                flow.capture=capture
                try await capture.start(device:mic,continuation:pair.continuation,packetBytes:frameBytes,onOverflow:onOverflow,onError:{[weak self] m in Task{@MainActor in
                    guard let self,self.outToken==token else{return}
                    self.outgoing?.failure(m,diagnostic:.captureDevice)
                }})
                guard self.active,self.outToken==token,!Task.isCancelled,!flow.isClosed else{flow.close();return}
                try playback.prepare() // only after physical mic route settles
                guard !flow.isClosed else{return}
                let monitor = OutgoingMonitor()
                monitor.onUnavailable = { [weak self] failed in
                    guard let self, self.outToken == token, self.monitorUnavailable != failed else { return }
                    self.monitorUnavailable = failed
                }
                playback.outgoingMonitor = monitor
                self.outgoingGraphReady=true
                self.updateOutgoingMonitor()
                // Let the incoming graph finish before opening the mic gate.
                // It waits for graph readiness, not for this flow to send PCM.
                let deadline=ProcessInfo.processInfo.systemUptime+25
                while self.active,self.outToken==token,!Task.isCancelled,self.incoming?.phase == .connecting,ProcessInfo.processInfo.systemUptime<deadline {
                    flow.status="Аудиограф готов · ждём второй поток"
                    try await Task.sleep(for:.milliseconds(40))
                }
                guard self.active,self.outToken==token,!Task.isCancelled,!flow.isClosed else{flow.close();return}
                guard self.source == source, self.routing.presence(source) == .present,
                      self.protectOutgoingLoopback(source: source, loop: loop.id) else {
                    if self.outToken == token { self.stop("Источник звонка изменился до подключения микрофона.", cause:.sourceExited) }
                    return
                }
                if cloud{flow.start(pair.stream)}else{flow.startLocal(pair.stream,passthrough:true)}
                capture.activateCapture()
                self.handoffRequiresExclusive = false
                if self.manualOpenOnReady == token {
                    self.manualOpenOnReady = nil
                    self.toggleSpeaking()
                }
            }catch{
                if self.outToken==token,!Task.isCancelled{flow.failure(error,diagnostic:cloud ? .other : .localStartup)}
                else{flow.close()}
            }
        }
    }
    func returnOriginal(){
        guard active else{return}
        closeIncoming();listeningMode = .originalAndSubtitles;subtitlesEnabled=false
        translationPaused=false;prePause=nil;saveSettings();startIncoming()
    }
    @discardableResult
    func toggleIncomingMode(_ preset: QuickIncomingMode, fromShortcut: Bool = false) -> Bool {
        guard !translationPaused, !switchingModels,
              !fromShortcut || (active && listeningMode != .muted) else { return false }
        let (mode, captions) = preset.destination(mode: listeningMode, subtitles: subtitlesEnabled)
        selectIncomingPresentation(mode, subtitles: captions)
        return listeningMode == mode && subtitlesEnabled == captions
    }
    /// The incoming key uses the same tap/hold boundary as outgoing translation.
    @discardableResult func beginIncomingTranslationPress(keyboard: Bool = false, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard incomingTranslationPress == nil else { return nil }
        guard active, !translationPaused, !switchingModels, listeningMode != .muted else {
            return active ? "Перевод сейчас недоступен. Проверь состояние сеанса." : "Сначала запусти сеанс."
        }
        let mode = listeningMode, captions = subtitlesEnabled
        let intent: CallTranslationPressPolicy.Intent = mode.playsAudio ? (inPhase == .failed ? .retry : .stop) : .start
        if intent == .start {
            guard toggleIncomingMode(.voice, fromShortcut: true) else { return notice }
        }
        incomingTranslationPress = IncomingTranslationPress(began: now, token: inToken, intent: intent,
            keyboard: keyboard, mode: mode, subtitles: captions)
        return nil
    }

    @discardableResult func endIncomingTranslationPress(completed: Bool, keyboard: Bool = false, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard let press = incomingTranslationPress, press.keyboard == keyboard else { return nil }
        incomingTranslationPress = nil
        guard press.token == inToken, active, !translationPaused, !switchingModels else { return nil }
        switch CallTranslationPressPolicy.release(press.intent, duration: now - press.began, completed: completed) {
        case .finish:
            selectIncomingPresentation(press.mode, subtitles: press.subtitles)
        case .toggle:
            if press.intent == .retry { selectIncomingPresentation(listeningMode, subtitles: subtitlesEnabled) }
            else if !toggleIncomingMode(.voice, fromShortcut: true) { return notice }
        case .latch, .none: break
        }
        return nil
    }

    func toggleIncoming(){
        guard active else{return}
        if inPhase == .failed{
            closeIncoming();beginIncomingAfterOutgoing()
        }else if listeningMode.playsAudio || subtitlesEnabled{returnOriginal()}
        else{selectListeningMode(.translationOnly)}
    }
    func toggleSpeaking(){
        guard active,duplex,manualMicrophone,let flow=outgoing,!flow.isClosed,flow.phase == .live || flow.phase == .waiting else{notice="Микрофон ещё не готов к речи.";return}
        talking.toggle();flow.captureGate?.setOpen(talking)
        notice=talking ? "Микрофон открыт: говори." : "Микрофон закрыт. Новая речь не отправляется; предыдущий перевод может ещё договорить."
    }
    func toggleMic(){
        guard active,duplex else{return}
        if outPhase == .failed{selectOutgoingMode(outgoingMode)}
        else{selectOutgoingMode(outgoingMode == .muted ? .translation : .muted)}
    }
    func stop(_ reason:String="Перевод остановлен. Входящий оригинал возвращён; если в звонке выбран виртуальный микрофон, переключите его на обычный микрофон.", cause:CallMonitor.StopCause = .manual){
        cancelLocalVoiceFeedback()
        commandHoldActive = false; commandHoldToken = nil
        callTranslationPress = nil
        heldOutgoingToken = nil; manualOpenOnReady = nil
        endNotebookSpeech(); notebookInterrupting=false; resumeNotebookTranslation=nil
        let wasActive=active
        var reviewToPresent: UUID?
        if wasActive {
            logMonitor(.sample,.outgoing)
            logMonitor(.sample,.incoming)
        }
        if cause == .meetingEnded {
            // The finished call already supplied continuous inactivity. Only a
            // manual Stop should latch capture off for the remainder of a call.
            meetingTracker = MeetingTracker()
        } else if active || microphonePermissionTask != nil { meetingTracker.suppress(source) }
        meetingEnd = MeetingEndTracker()
        sourceUnavailableSince = nil
        detectedMeeting = nil
        meetingPromptBundle = nil
        if let microphonePermissionTask{microphonePermissionTask.cancel();self.microphonePermissionTask=nil;checking=false}
        cancelModelSwitch();cancelFastWarm();consentedProviders.removeAll()
        incomingRetry?.cancel();outgoingRetry?.cancel();incomingRetry=nil;outgoingRetry=nil
        inToken=UUID();outToken=UUID();inTask?.cancel();outTask?.cancel();heartbeat?.cancel()
        // Restore original first, independent of the API connection.
        if let f=incoming{inStats=f.snapshot();f.close()}
        if let f=outgoing{outStats=f.snapshot();f.close()}
        if wasActive {
            callMonitor.end(cause:cause)
            // Consent is captured at session start (including auto-start grant
            // scope); a later preference change cannot authorize this call.
            // On quit, retain approved local evidence without opening a new
            // network request that may not finish before shutdown.
            let policy: NotebookReviewPolicy = (cause == .appQuit || recorder != nil) && sessionReviewPolicy == .automatic ? .local : sessionReviewPolicy
            let reviewID = notebookReview.finish(transcript, usage:notebookUsage, key:textKey.isEmpty ? key : textKey, policy:policy, sessionDirectory: recorder?.directory, sessionID: activitySessionID)
            if policy.sendsToOpenAI { reviewToPresent = reviewID }
        }
        // Legacy review grants cover OpenAI only, not the selected HQ backends.
        let permitsExternalProcessing = cause != .appQuit
        sessionReviewPolicy = .disabled
        let finalDiagnostic=wasActive ? diagnosticReport : nil
        incoming=nil;outgoing=nil;heartbeat=nil;inTask=nil;outTask=nil
        // Audio is already closed. File synchronization and summary generation
        // run on a utility executor; keep the UI responsive after Stop.
        finishCallRecording(waitForSave: false, permitsExternalProcessing: permitsExternalProcessing)
        recordConsent=false
        listeningMode = .originalAndSubtitles
        outgoingMode = (prePause?.1 ?? outgoingMode) == .muted ? .muted : .original
        subtitlesEnabled = false
        setMonitorDucked(false)
        outgoingFallbackActive=false
        translationPaused=false;prePause=nil
        if let callActivity {
            ProcessInfo.processInfo.endActivity(callActivity)
            self.callActivity = nil
        }
        active=false;talking=false;inPhase = .idle;outPhase = .idle;inStatus="Остановлен";outStatus="Остановлен";notice=reason
        if wasActive {
            autoSource = true
            manualSourceBundle = nil
            sourceID = 0
            awaitingLiveAutoSource = false
            activeSource = nil
            sourceConsents.reset()
            sharedLoopbackBlocked = false
            handoffRequiresExclusive = false
            liveDetectedMeeting = nil
        }
        consent=false;saveSettings()
        if let finalDiagnostic{saveQualityDiagnostic(finalDiagnostic)}
        // Publish only after original audio is restored and the session is idle.
        // Pausing translation, repeated stop, local-only and quit never open it.
        if let reviewToPresent { postCallReviewID = reviewToPresent }
    }
    private let diagnosticIO = DispatchQueue(label: "VoiceLab.quality-diagnostics", qos: .utility)

    /// Called by the AppKit termination handshake after audio has stopped.
    /// Retained writers may already be finishing on utility tasks; finish is
    /// idempotent and its serial queue guarantees their final durable state.
    func waitForShutdownWrites() async {
        await waitForRecordingDiscards()
        notebookReview.cancelPendingAnalysis()
        let writers = Array(savingRecordings.values), monitor = callMonitor, diagnostics = diagnosticIO
        await Task.detached(priority: .utility) {
            for (writer, captureFailed) in writers { writer.finish(captureFailed: captureFailed) }
            monitor.flush()
            diagnostics.sync {}
        }.value
        await notebookReview.waitForWrites()
    }

    // Fallback for forced termination paths that bypass applicationShouldTerminate.
    func flushShutdownWritesSynchronously() {
        notebookReview.cancelPendingAnalysis()
        for (writer, captureFailed) in savingRecordings.values { writer.finish(captureFailed: captureFailed) }
        callMonitor.flush()
        diagnosticIO.sync {}
        notebookReview.flushSynchronously()
    }

    // Aggregate, content-free diagnostics; no call recording or transcript.
    private func saveQualityDiagnostic(_ report:String){
        diagnosticIO.async { Self.writeQualityDiagnostic(report) }
    }
    nonisolated private static func writeQualityDiagnostic(_ report: String) {
        let fm=FileManager.default
        let root=fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LiveCallTranslator/QualityDiagnostics",isDirectory:true)
        do{
            try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let stamp=ISO8601DateFormatter().string(from:Date()).replacingOccurrences(of:":",with:"-")
            let file=root.appendingPathComponent(stamp+"-"+String(UUID().uuidString.prefix(6))+".txt")
            try report.write(to:file,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        }catch{ /* Never interrupt a call or make cloud retries for a diagnostics failure. */ }
    }
}

private struct MonitorFlowState: Equatable {
    var flowID: String?
    var engine: VoiceEngine
    var phase: Phase
    var route: FastTalkRoute?
}
extension Interpreter {
    private func monitorHeartbeat() {
        let now = ProcessInfo.processInfo.systemUptime
        let sampleDue = now >= nextMonitorSample
        if sampleDue { nextMonitorSample = now + 2 }
        for direction in [Direction.incoming, .outgoing] {
            let out = direction == .outgoing
            let flow = out ? outgoing : incoming
            let state = MonitorFlowState(flowID:flow?.flowID, engine:flow?.engine ?? (out ? outEngine : inEngine),
                                         phase:out ? outPhase : inPhase, route:flow?.fastRoute)
            if let previous = monitorStates[direction], previous != state {
                logMonitor(previous.engine != state.engine ? .modelChange : .routeChange, direction)
            }
            monitorStates[direction] = state
            let stats = out ? outStats : inStats
            let delayed = CallDelayPolicy.isDelayed(outputQueue: stats.queue, pendingSend: stats.pendingSendSeconds, originalQueue: stats.originalFIFO.current)
            if delayed && monitorStalls.insert(direction).inserted { logMonitor(.stall,direction) }
            if !delayed && monitorStalls.remove(direction) != nil { logMonitor(.recovered,direction) }
            if sampleDue && flow != nil { logMonitor(.sample,direction) }
        }
    }

    private func logMonitor(_ event: CallMonitor.Event, _ direction: Direction) {
        let out = direction == .outgoing
        switch event {
        case .modeChange, .interrupt, .modelChange, .fault, .recovered:
            noteUsage(event.rawValue+" · "+(out ? "мой микрофон "+outgoingMode.rawValue : "собеседник "+listeningMode.rawValue)+", субтитры "+String(subtitlesEnabled))
        default: break
        }
        let flow = out ? outgoing : incoming
        let stats = flow?.snapshot() ?? (out ? outStats : inStats)
        let route = event == .fault ? (stats.failureRoute ?? flow?.fastRoute) : flow?.fastRoute
        let context = CallMonitorContext(direction:direction, engine:flow?.engine ?? (out ? outEngine : inEngine),
                       phase:flow?.phase ?? (out ? outPhase : inPhase), fastRoute:route,
                       failure:event == .fault ? stats.diagnosticFailure : nil, recovery:event == .fault ? flow?.recoveryReason : nil,
                       outMode:out ? outgoingMode : nil, inMode:out ? nil : listeningMode)
        callMonitor.logFlow(event, flow:flow, stats:stats, held:heldOutgoingToken != nil, subtitles:subtitlesEnabled, context:context)
    }
}
