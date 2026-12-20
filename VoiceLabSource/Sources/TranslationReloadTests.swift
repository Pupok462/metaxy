import AppKit
import Foundation

@MainActor enum TranslationReloadTests {
    static func run() {
        func check(_ value: Bool, _ name: String) { SelfTests.assert(value, "translation reload: " + name) }
        let suite = "test.voicelab.reload." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "languageCopilot") // This fixture exercises local routes without provider credentials.
        var steps: [String] = []
        let driver = LanguageStreamDriver(closeIncoming: { steps.append("close-in") }, closeOutgoing: { steps.append("close-out") },
            openOutgoing: { steps.append("open-out") }, openIncoming: { steps.append("open-in") })
        let vm = Interpreter(defaults: defaults, languageStreamDriver: driver)
        vm.subtitlesEnabled = false; vm.listeningMode = .originalAndSubtitles; vm.outgoingMode = .original
        check(!vm.canReloadTranslation && !vm.reloadTranslation(now: 100) && steps.isEmpty, "idle action never starts a call")
        let dispatchReload: () -> Void
        if NativeUISmoke.hasWindowServer {
            _ = NSApplication.shared
            let application = StudioApplication(vm: vm, defaults: defaults, presentationFixture: true)
            let menu = NSMenu(); menu.autoenablesItems = false
            application.menuNeedsUpdate(menu)
            let title = L10n.text("Переподключить перевод")
            check(menu.items.contains { $0.title == title && !$0.isEnabled }, "native status menu exposes a disabled action before the call")
            dispatchReload = {
                application.menuNeedsUpdate(menu)
                guard let index = menu.items.firstIndex(where: { $0.title == title }) else { check(false, "reload action exists"); return }
                check(menu.items[index].isEnabled && menu.items[index].target === application, "failed or connecting streams keep the recovery action enabled")
                menu.performActionForItem(at: index)
            }
        } else {
            print("SKIP: native reload menu requires WindowServer, testing the action directly")
            dispatchReload = { _ = vm.reloadTranslation(now: ProcessInfo.processInfo.systemUptime) }
        }
        vm.active = true; vm.recordConsent = true; vm.manualMicrophone = true
        vm.inEngine = .qwen; vm.outEngine = .liveTechnical; vm.target = "ja"; vm.outTarget = "ru"
        vm.micUID = "qa-mic"; vm.virtualUID = "qa-loop"; vm.speakerUID = "qa-speaker"
        vm.inPhase = .failed; vm.outPhase = .connecting
        let source = vm.sourceSelection, session = vm.activitySessionID
        dispatchReload()
        check(steps == ["close-in", "close-out", "open-out", "open-in"], "reload closes both old streams before opening replacements; steps: \(steps); \(Wire.redactSecrets(vm.notice))")
        check(vm.active && vm.recordConsent && vm.activitySessionID == session && vm.sourceSelection == source,
              "session identity, source and recording consent survive")
        check(vm.inEngine == .qwen && vm.outEngine == .liveTechnical && vm.target == "ja" && vm.outTarget == "ru" &&
              vm.micUID == "qa-mic" && vm.virtualUID == "qa-loop" && vm.speakerUID == "qa-speaker" && vm.manualMicrophone,
              "models, languages, fixed device UIDs and manual microphone setting survive")
        steps.removeAll()
        let now = ProcessInfo.processInfo.systemUptime
        check(!vm.reloadTranslation(now: now) && steps.isEmpty, "repeated emergency taps do not create duplicate connections")
        vm.listeningMode = .muted; vm.outgoingMode = .muted
        check(vm.reloadTranslation(now: now + 2) && vm.listeningMode == .muted && vm.outgoingMode == .muted,
              "a later retry preserves disabled directions")
        vm.togglePauseTranslation()
        steps.removeAll()
        check(vm.reloadTranslation(now: now + 4) && vm.translationPaused && vm.outgoingMode == .muted && !vm.subtitlesEnabled,
              "recovery cannot resume a paused translation or open a muted microphone")
        vm.togglePauseTranslation()
        vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = true; vm.inEngine = .live
        steps.removeAll()
        check(!vm.reloadTranslation(now: now + 6) && steps.isEmpty, "missing credentials are rejected before closing a working route")
        vm.key = "synthetic-credential"
        check(!vm.reloadTranslation(now: now + 8) && steps.isEmpty, "reconnection cannot introduce a provider without existing call consent")
        vm.active = false
        recoverModelSelection(defaults: defaults)
    }

    private static func recoverModelSelection(defaults: UserDefaults) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reload-model-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = Source(id: 7317, name: "Synthetic reload", bundle: "qa.reload")
        var routing = CallRoutingDependencies()
        routing.presence = { _ in .present }; routing.listSources = { [source] }
        var steps: [String] = [], modelsAtClose: [VoiceEngine] = [], modelsAtOpen: [VoiceEngine] = []
        var switchReady = false
        weak var observed: Interpreter?
        let driver = LanguageStreamDriver(closeIncoming: {
            steps.append("close-in"); if let model = observed?.inEngine { modelsAtClose.append(model) }
        }, closeOutgoing: { steps.append("close-out") }, openOutgoing: { steps.append("open-out") }, openIncoming: {
            steps.append("open-in"); if let model = observed?.inEngine { modelsAtOpen.append(model) }
        }, canSwitchLive: { _ in switchReady })
        let monitor = CallMonitor(directory: root.appendingPathComponent("monitor"))
        let vm = Interpreter(notebookReview: NotebookReview(archive: root.appendingPathComponent("review.json")),
                             routing: routing, defaults: defaults, languageStreamDriver: driver, callMonitor: monitor)
        observed = vm
        vm.setRecordingEnabled(false)
        vm.sources = [source]; vm.autoSource = false; vm.sourceID = source.id
        vm.duplex = false; vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
        vm.key = "synthetic-credential"; vm.inEngine = .live
        vm.startReadySession() // Local route only; records existing OpenAI consent, with no capture or API.
        let session = vm.activitySessionID
        vm.subtitlesEnabled = true
        vm.selectModel(.liveTechnical, direction: .incoming)
        SelfTests.assert(vm.active && session != nil && vm.activitySessionID == session && vm.inEngine == .liveTechnical &&
                         steps == ["close-in", "close-out", "open-out", "open-in"],
                         "translation reload: selecting a model on an unready stream reconnects it in the same session")
        SelfTests.assert(modelsAtClose == [.live] && modelsAtOpen == [.liveTechnical] && !vm.switchingModels,
                         "translation reload: previous models close before the new selection is applied")
        SelfTests.assert(defaults.string(forKey: "inEngine") == VoiceEngine.liveTechnical.selectionKey,
                         "translation reload: recovery persists the selected model")
        SelfTests.assert(vm.outEngine == .liveTechnical && defaults.string(forKey: "outEngine") == VoiceEngine.liveTechnical.selectionKey,
                         "translation reload: selecting a speech model persists the same engine for both directions")
        switchReady = true
        steps.removeAll(); modelsAtClose.removeAll(); modelsAtOpen.removeAll()
        vm.selectModel(.liveTechnical, direction: .incoming)
        SelfTests.assert(vm.inEngine == vm.outEngine && !vm.switchingModels && steps.isEmpty,
                         "translation reload: selecting the common model again cannot start independent handoffs")
        let now = ProcessInfo.processInfo.systemUptime
        vm.cancelModelSwitch()
        SelfTests.assert(vm.reloadTranslation(now: now + 2) && vm.inEngine == vm.outEngine && vm.activitySessionID == session &&
                         steps == ["close-in", "close-out", "open-out", "open-in"],
                         "translation reload: recovery preserves the common model and session on switch-ready streams")
        vm.active = false; vm.stop(); monitor.end(waitForWrites: true)
    }
}
