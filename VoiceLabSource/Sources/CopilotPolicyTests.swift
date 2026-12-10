import Foundation

@MainActor enum CopilotPolicyTests {
    static func run() {
        let check=SelfTests.assert
        check(ControlHealth.current(active:true, failed:false, queue:0, sending:0, original:0) == .normal, "overlay: healthy control is neutral")
        check(ControlHealth.current(active:false, failed:true, queue:2, sending:2, original:1) == .normal, "overlay: inactive lanes ignore old errors and delay")
        check(ControlHealth.current(active:true, failed:true, queue:2, sending:2, original:0) == .failed, "overlay: a failed held transfer wins over a queue warning")
        check(ControlHealth.current(active:true, failed:false, queue:0, sending:0, original:1) == .delayed, "overlay: one second of delayed original marks that button")
        check(QuickOutgoingPolicy.finishingTurn(route:.pending,sealed:true) && QuickOutgoingPolicy.finishingTurn(route:.draining,sealed:false), "controls: repeated finish cannot cancel a sealed or draining turn")
        check(!QuickOutgoingPolicy.finishingTurn(route:.pending,sealed:false) && !QuickOutgoingPolicy.finishingTurn(route:.translation,sealed:false), "controls: the first finish still seals a connecting or translated turn")
        check(OutgoingCutAction.available(mode: .original, catchingUpOriginal: false) == nil, "UI: an idle microphone has no interrupt action")
        check(OutgoingCutAction.available(mode: .original, catchingUpOriginal: true) == .skipOriginal, "UI: a delayed original offers an explicit skip")
        check(OutgoingCutAction.available(mode: .translation, catchingUpOriginal: false) == .interruptTranslation, "UI: only active translation offers interrupt")
        check(OutgoingCutAction.available(mode: .muted, catchingUpOriginal: true) == nil, "UI: a muted microphone has no queue action")
        typealias D=QuickOutgoingPolicy.Decision
        func action(active:Bool=true,duplex:Bool=true,paused:Bool=false,switching:Bool=false,
                    mode:OutgoingMode = .original,consent:Bool=true,key:Bool=true,route:Bool=true)->D {
            QuickOutgoingPolicy.decide(active:active,duplex:duplex,paused:paused,switching:switching,
                mode:mode,hasProviderConsent:consent,credentialReady:key,routesReady:route)
        }
        func blocked(_ d:D)->Bool{if case .blocked=d{return true};return false}
        check(action() == .change(.translation),"copilot: original → one command activates outgoing translation")
        check(action(mode:.translation) == .change(.original),"copilot: repeated command returns to original")
        check(action(mode:.translation,consent:false,key:false) == .change(.original),"copilot: returning to original requires no cloud credential")
        check(blocked(action(mode:.muted)),"copilot: hotkey never unmutes intentional silence")
        check(blocked(action(active:false)) && blocked(action(duplex:false)),"copilot: no accidental start, no virtual mic => no switch")
        check(blocked(action(paused:true)) && blocked(action(switching:true)),"copilot: global pause and in-flight model switch preserved")
        check(blocked(action(consent:false)) && blocked(action(key:false)) && blocked(action(route:false)),"copilot: missing prior provider consent/key/route blocks translation before teardown")
        check(blocked(action(mode:.translation,route:false)),"copilot: unavailable physical mic cannot advertise original ready")
        check(StudioPreset.languageCopilot.incoming == .originalAndSubtitles && StudioPreset.languageCopilot.outgoing == .original && StudioPreset.languageCopilot.subtitles,"copilot preset: live English plus translated captions")
        check(QuickOutgoingPolicy.expectsOutgoingCloud(mode:.original,copilot:true,duplex:true) && !QuickOutgoingPolicy.expectsOutgoingCloud(mode:.original,copilot:false,duplex:true),"copilot: prospective outgoing provider included in pre-call consent only when armed")
        check(!QuickOutgoingPolicy.expectsOutgoingCloud(mode:.translation,copilot:true,duplex:false),"copilot: no virtual mic implies no planned outgoing API")
        check(!QuickOutgoingPolicy.failOpen(configured:true,copilot:true) && QuickOutgoingPolicy.failOpen(configured:true,copilot:false),"copilot: provider failure cannot silently broadcast raw Russian; legacy fallback unchanged")
        let pause=PausePolicy.modes(incoming:.translationOnly,outgoing:.translation,manual:false,talking:false,copilot:true)
        check(pause.0 == .originalAndSubtitles && pause.1 == .muted,"copilot: global pause must not transmit raw Russian")
        let ordinaryPause=PausePolicy.modes(incoming:.originalAndSubtitles,outgoing:.original,manual:false,talking:false,copilot:true)
        check(ordinaryPause.1 == .original,"copilot: global pause leaves already original voice intact")
        var edges=ShortcutEdges()
        check(edges.triggered(id:2,pressed:true) && !edges.triggered(id:2,pressed:true),"hotkey T one action per physical press; repeat ignored")
        check(edges.triggered(id:1,pressed:true) && !edges.triggered(id:2,pressed:false) && !edges.triggered(id:1,pressed:true),"global V and outgoing T have independent press/release state")
        check(edges.triggered(id:2,pressed:true) && !edges.triggered(id:1,pressed:false),"outgoing T works again after its release")
        let vm=Interpreter()
        check(vm.inEngine == .live && vm.outEngine == .live,"exact personal favorite is the fresh default")
        vm.listeningMode = .mixed;vm.subtitlesEnabled=true;vm.outgoingMode = .original
        vm.outPhase = .live
        check(vm.quickOutgoingStatus == "Мой голос · без перевода", "original microphone status describes the audio route")
        vm.outPhase = .failed
        check(vm.quickOutgoingStatus == "Сбой · проверь выход", "a failed original route shows the fault")
        vm.outPhase = .idle
        let incoming=vm.listeningMode
        vm.toggleOutgoingTranslation()
        check(!vm.active && vm.outgoingMode == .original && vm.listeningMode == incoming && vm.subtitlesEnabled,"VM hotkey outside a session does not mutate audio mode or captions")
        vm.active=true;vm.duplex=true;vm.outgoingMode = .muted
        let muteFeedback = vm.toggleOutgoingTranslation()
        check(muteFeedback != nil && muteFeedback == vm.notice, "controls: muted translation toggle returns the same blocking reason to every surface")
        check(vm.outgoingMode == .muted && vm.listeningMode == incoming && vm.subtitlesEnabled,"VM mute guard retains incoming/captions and never opens voice")
        vm.outgoingMode = .original
        vm.toggleOutgoingTranslation()
        check(vm.outgoingMode == .original && vm.listeningMode == incoming && vm.subtitlesEnabled,"VM missing consent guard leaves existing output and incoming untouched")
        vm.active=false
        check(vm.restorableEngine(VoiceEngine.translate.selectionKey) == .translate && vm.restorableEngine("liveTechnical") == .liveTechnical,
              "explicit fast and existing Technical settings restore independently")
        check(VoiceEngine.translate.supportsWarmMicrophone && !VoiceEngine.translate.isLive && !VoiceEngine.qwen.supportsWarmMicrophone,
              "optional fast profile supports warm hold without GPT-Live input controls")
        check(vm.restorableEngine("translate")==nil && vm.restorableEngine("gemini")==nil && vm.restorableEngine("live") == .live,"archived settings cannot restore reviewed weak engines; exact remains")
    }
}
