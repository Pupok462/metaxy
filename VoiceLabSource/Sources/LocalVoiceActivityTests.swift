import Foundation

@MainActor final class FakeLocalVoiceMeter: LocalVoiceMeter {
    private(set) var starts: [Device] = []
    private(set) var stops = 0
    private(set) var onLevel: ((Double) -> Void)?
    func start(device: Device, onLevel: @escaping (Double) -> Void) {
        starts.append(device); self.onLevel = onLevel
    }
    func stop() { stops += 1; onLevel = nil }
    func emit(_ level: Double) { onLevel?(level) }
}

@MainActor enum LocalVoiceActivityTests {
    static func run() {
        let suite = "test.voicelab.local-voice." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let meter = FakeLocalVoiceMeter()
        let vm = Interpreter(defaults: defaults, voiceMeter: meter)
        defer { vm.stop(); defaults.removePersistentDomain(forName: suite) }
        let mic = Device(id: 31, uid: "qa-local-mic", name: "Local mic", input: 1, output: 0, transport: 0)
        vm.devices = [mic]; vm.micUID = mic.uid
        vm.active = true; vm.duplex = true; vm.outgoingMode = .translation
        vm.key = ""; vm.elevenKey = ""; vm.textKey = ""
        vm.outPhase = .failed; vm.inPhase = .failed
        _ = vm.beginCallTranslationPress(keyboard: true, now: 10)
        SelfTests.assert(meter.starts == [mic] && vm.localVoiceFeedbackActive,
            "local voice: actual bind starts the selected microphone with no credentials and both cloud directions failed")
        meter.emit(0.7)
        SelfTests.assert(vm.orbMicrophoneFeedback && vm.orbVoiceLevel == 0.7 && vm.outStats.inputLevel == 0,
            "local voice: orb consumes local speech independently of provider telemetry")
        meter.emit(0)
        SelfTests.assert(vm.orbVoiceLevel == 0, "local voice: silence stops the speech signal while the bind stays held")
        for value in [Double.nan, .infinity, -.infinity, -1] {
            meter.emit(value)
            SelfTests.assert(vm.orbVoiceLevel == 0, "local voice: invalid samples cannot animate")
        }
        meter.emit(2)
        SelfTests.assert(vm.orbVoiceLevel == 1, "local voice: telemetry is bounded")
        _ = vm.beginCallTranslationPress(keyboard: true, now: 10.1)
        SelfTests.assert(meter.starts.count == 1, "local voice: repeated key-down does not start another capture")
        _ = vm.endCallTranslationPress(completed: false, keyboard: false, now: 11)
        SelfTests.assert(vm.localVoiceFeedbackActive, "local voice: a different control cannot release the held bind")
        let stale = meter.onLevel
        _ = vm.endCallTranslationPress(completed: false, keyboard: true, now: 11)
        stale?(0.9)
        SelfTests.assert(!vm.localVoiceFeedbackActive && vm.localVoiceLevel == 0 && meter.onLevel == nil,
            "local voice: cancelled key-up stops capture and rejects late frames")

        // A flow replacement clears translation press ownership. It must not eat the local key-up.
        _ = vm.beginCallTranslationPress(keyboard: true, now: 12)
        vm.selectOutgoingMode(.original)
        meter.emit(0.6)
        SelfTests.assert(vm.localVoiceFeedbackActive && vm.orbVoiceLevel == 0.6,
            "local voice: replacing the failed outgoing flow preserves held microphone feedback")
        _ = vm.endCallTranslationPress(completed: false, keyboard: true, now: 13)
        SelfTests.assert(!vm.localVoiceFeedbackActive && meter.onLevel == nil,
            "local voice: key-up still stops capture after translation ownership disappeared")

        // Failed admission to translation also leaves a local press that must be releasable.
        _ = vm.beginCommandTranslationHold()
        meter.emit(0.8)
        SelfTests.assert(vm.localVoiceFeedbackActive && vm.orbVoiceLevel == 0.8,
            "local voice: bare Command meters even when translation cannot start")
        vm.endCommandTranslationHold()
        SelfTests.assert(!vm.localVoiceFeedbackActive, "local voice: Command release stops a failed-start meter")

        vm.beginLocalVoiceFeedback(.legacyHold); vm.endHeldTranslation()
        SelfTests.assert(!vm.localVoiceFeedbackActive, "local voice: legacy bind release works without a translation token")
        vm.beginLocalVoiceFeedback(.keyboard)
        vm.togglePauseTranslation()
        SelfTests.assert(!vm.localVoiceFeedbackActive, "local voice: pausing releases local capture")
        let count = meter.starts.count
        vm.beginLocalVoiceFeedback(.keyboard)
        SelfTests.assert(meter.starts.count == count, "local voice: paused sessions cannot reopen the microphone")
        vm.stop()
        SelfTests.assert(!vm.localVoiceFeedbackActive && meter.onLevel == nil, "local voice: stop releases capture")
        vm.active = true; vm.outgoingMode = .original
        vm.beginLocalVoiceFeedback(.keyboard)
        vm.selectOutgoingMode(.muted)
        SelfTests.assert(!vm.localVoiceFeedbackActive && meter.onLevel == nil, "local voice: muting also releases local capture")

        let preview = Interpreter(previewMicrophoneLevel: 0.4, defaults: defaults, voiceMeter: meter)
        SelfTests.assert(preview.orbMicrophoneFeedback && preview.orbVoiceLevel == 0.4,
            "local voice: existing microphone sound test drives the same orb")
        preview.stop()
        projection()
    }

    private static func projection() {
        func visual(_ input: ActivityState.Input, level: Double = 0.7, reduced: Bool = false) -> ActivityOrbVisual {
            .init(state: ActivityState(input), level: level, reduced: reduced, contrast: false, time: 0,
                  held: true, microphoneFeedback: true)
        }
        for input in [ActivityState.Input(active: true),
                      .init(active: true, ownVoiceOn: true, outgoingFailure: "quota_exceeded"),
                      .init(active: true, ownVoiceOn: true, incomingFailure: "cloudReceive"),
                      .init(active: true, ownVoiceOn: true, outboundHandoffBlocked: true)] {
            SelfTests.assert(visual(input).voiceSpeaking && !visual(input, level: 0).voiceSpeaking,
                "local voice: held speech animates and silence settles regardless of translation readiness")
        }
        let failed = visual(.init(active: true, ownVoiceOn: true, outgoingFailure: "quota_exceeded"))
        SelfTests.assert(!failed.ownVoiceActive && failed.voiceSpeaking &&
            failed.voiceInk == visual(.init(active: true)).voiceInk,
            "local voice: failed translation moves in white without falsely showing blue readiness")
        SelfTests.assert(!visual(.init(active: true), reduced: true).voiceSpeaking &&
            !visual(.init(active: true, paused: true)).voiceSpeaking &&
            !visual(.init(active: true, interrupting: true)).voiceSpeaking,
            "local voice: Reduce Motion, pause and interruption remain respected")
    }
}
