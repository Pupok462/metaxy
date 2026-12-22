import AppKit
import AVFoundation
import CoreAudio

@MainActor enum CallReadinessTests {
    static func run() async {
        func check(_ value: Bool, _ label: String) { SelfTests.assert(value, "call setup: " + label) }
        check((try? CallScreenAccess.requireExistingGrant { false }) == nil, "no automatic screen request without prior grant")
        check((try? CallScreenAccess.requireExistingGrant { true }) != nil, "previously approved screen fallback remains available")
        var probes = 0
        let blocked = KeyStore.callCredential("openai") { _, _ in
            probes += 1
            return .unavailable(-25308)
        }
        check(blocked == nil && probes == 1, "locked call key never cascades to other accounts")
        let available = KeyStore.callCredential("openai") { name, _ in
            name == "responses" ? .available("fixture") : .missing
        }
        check(available == "fixture", "call analysis can use a silently available key")
        let suite = "VoiceLab.ReadinessTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = Interpreter(defaults: defaults)
        let source = Source(id: 8100, name: "Synthetic call", bundle: "test.call")
        let mic = Device(id: 8101, uid: "mic", name: "Synthetic mic", input: 1, output: 0, transport: kAudioDeviceTransportTypeBuiltIn)
        let speaker = Device(id: 8102, uid: "speaker", name: "Synthetic speaker", input: 0, output: 2, transport: kAudioDeviceTransportTypeBuiltIn)
        let virtual = Device(id: 8103, uid: "virtual", name: "BlackHole 2ch", input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
        vm.sources = [source]; vm.sourceID = source.id; vm.autoSource = false
        vm.devices = [mic, speaker, virtual]; vm.micUID = mic.uid; vm.speakerUID = speaker.uid; vm.virtualUID = virtual.uid
        vm.key = "synthetic-test-only"; vm.microphoneAuthorization = { .authorized }
        vm.consent = true
        check(vm.readyForAutomaticCall, "authorized devices allow automatic startup")
        check(vm.canStart, "complete configuration uses the shared checklist")
        vm.active = true; vm.outPhase = .failed; vm.outStatus = "Synthetic protected stop"
        let failedTransmission = vm.callReadiness.first { $0.id == .virtualMicrophone }
        check(failedTransmission?.ready == false && failedTransmission?.detail == vm.outStatus,
              "an installed driver cannot hide an active transmission failure")
        vm.active = false
        check(vm.callReadiness.first { $0.id == .virtualMicrophone }?.ready == true,
              "a retired failure does not block a new session")
        vm.outPhase = .idle; vm.outStatus = ""
        vm.microphoneAuthorization = { .denied }
        check(vm.firstStartBlocker?.id == .microphone && !vm.canStart, "a device does not imply microphone permission")
        vm.reportStartIssue(.microphone)
        let hud = SystemHUD(rendersWindows: NativeUISmoke.hasWindowServer), bridge = SystemHUDSessionBridge(vm: vm, hud: hud)
        defer { hud.close() }
        var opened: CallReadiness.ID?
        hud.onFixReadiness = { opened = $0 }
        bridge.update()
        check(hud.store.entries.contains { $0.item.kind == .alert && $0.item.persistent }, "blocked launch remains visible")
        if NativeUISmoke.hasWindowServer {
            let alert = hud.visibleWindows.compactMap { $0.contentView as? SystemHUDView }.first { $0.item.kind == .alert }
            check(alert?.accessibilityPerformPress() == true && opened == .microphone, "whole notification opens the exact repair target")
        } else {
            print("SKIP: native HUD press requires WindowServer, testing the registered action directly")
            check(hud.performAction(.alert) && opened == .microphone, "notification action opens the exact repair target")
        }
        vm.microphoneAuthorization = { .authorized }; bridge.update()
        check(vm.startIssue == nil && !hud.store.entries.contains { $0.item.kind == .alert }, "repair clears both checklist issue and notification")
        vm.reportStartIssue(.application, message: "Источник изменился. Повтори выбор."); bridge.update()
        check(vm.startIssue != nil, "transient routing failure is not cleared by a stale ready catalog")
        vm.startIssue = nil; bridge.update()
        vm.microphoneAuthorization = { .denied }
        let meeting = MeetingSignal(source: source, input: true, output: true)
        for second in [0.0, 2.0, 4.0] { vm.handleMeetingSignals([meeting], now: second) }
        check(vm.startIssue?.target == .microphone && !vm.active, "automatic detection routes a blocked launch to the same checklist")
        let detectedIssue = vm.startIssue?.id
        vm.handleMeetingSignals([meeting], now: 6)
        check(vm.startIssue?.id == detectedIssue, "meeting polling does not repeat an unchanged repair notification")
        vm.duplex = false; vm.setRecordingEnabled(false); bridge.update()
        check(vm.startIssue == nil, "changing to a mode that does not need the failed route clears the issue")
        vm.duplex = true
        vm.microphoneAuthorization = { .notDetermined }
        check(!vm.readyForAutomaticCall && vm.automaticCallBlocker?.id == .microphone, "automatic meeting waits for microphone setup")
        check(vm.readyBeforeConsent && vm.callReadiness.first { $0.id == .microphone }?.ready == false,
              "first permission request is allowed during launch without claiming readiness")
        vm.duplex = false; vm.setRecordingEnabled(false); vm.microphoneAuthorization = { .denied }; vm.devices = [speaker]
        check(vm.readyBeforeConsent, "incoming-only mode does not require an unused microphone or virtual route")
        vm.configureFirstLaunchMode(.captions)
        vm.consent=true
        check(vm.firstLaunchConfiguration.ready && !vm.duplex && vm.subtitlesEnabled && !vm.active && !vm.isRecording,
              "onboarding captions configure useful translation without unused routes or capture")
        vm.sources=[]
        check(vm.firstLaunchConfiguration.ready,"setup completion defers only the unopened call application")
        vm.key=""
        check(!vm.firstLaunchConfiguration.ready && vm.firstLaunchConfiguration.missing.contains("Подключение моделей"),
              "missing selected model connection blocks onboarding completion")
        vm.key="synthetic-test-only"; vm.consent=true
        vm.subtitlesEnabled=false; vm.consent=true
        check(!vm.firstLaunchConfiguration.ready,"original audio alone is not translation readiness")
        vm.configureFirstLaunchMode(.both); vm.devices=[mic,speaker,virtual]; vm.consent=true
        vm.microphoneAuthorization={ .notDetermined }
        check(!vm.firstLaunchConfiguration.ready && vm.firstLaunchConfiguration.missing.contains("Микрофон"),
              "deferred first microphone prompt is not completed setup")
        vm.microphoneAuthorization={ .authorized }; vm.consent=true
        check(vm.firstLaunchConfiguration.ready,"outgoing translation accepts its actual required routes")
        vm.firstLaunchSetupActive=true; vm.acceptAutomaticCallConsent()
        vm.sources=[source]; vm.sourceID=source.id
        for second in [20.0,22.0,24.0] { vm.handleMeetingSignals([meeting],now:second) }
        vm.start(); vm.toggleDictation(); vm.startReadySession()
        check(!vm.active && !vm.isRecording && !vm.dictation.state.isActive,
              "consent, detected call, manual start, delayed permission commit and dictation cannot capture during onboarding")
        vm.configureFirstLaunchMode(.captions); vm.setRecordingEnabled(true)
        vm.microphoneAuthorization={ .denied }
        check(vm.firstLaunchConfiguration.missing.contains("Микрофон"),
              "recording consent adds microphone readiness even for captions-only")
        vm.setRecordingEnabled(false); vm.firstLaunchSetupActive=false
        vm.microphoneAuthorization={ .authorized }
        vm.sources = []
        check(vm.firstStartBlocker?.id == .application, "missing source has an actionable checklist target")
        check(CallReadiness.ID.output.deviceRoute == .listening && CallReadiness.ID.microphone.deviceRoute == .microphone && CallReadiness.ID.virtualMicrophone.deviceRoute == .call,
              "audio errors route to their specific controls")
        let raw = "server_error: internal trace at secret.invalid"
        check(!CallFailurePresentation.userMessage(raw).contains("secret.invalid"), "provider diagnostics are not shown as user instructions")
    }
}
