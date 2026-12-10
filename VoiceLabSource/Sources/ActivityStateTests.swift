import Foundation

@MainActor enum ActivityStateTests {
    static func run() {
        func check(_ value: Bool, _ label: String) { SelfTests.assert(value, "activity: " + label) }
        let features = ActivityState.Input(active: true, speaking: true, captionsOn: true,
                                          peerVoiceOn: true, ownVoiceOn: true, recording: true)
        let featureState = ActivityState(features)
        check(featureState.speaking && !featureState.interrupting && featureState.captionsOn &&
              featureState.peerVoiceOn && featureState.ownVoiceOn && featureState.recording,
              "all enabled features remain distinct")
        check(featureState.priority == .features, "features have their own priority")

        var input = features
        input.interrupting = true
        check(ActivityState(input).interrupting && !ActivityState(input).speaking && ActivityState(input).ownVoiceOn,
              "interrupt is distinct from speaking and retains the enabled translation")
        input.paused = true
        check(ActivityState(input).paused && !ActivityState(input).speaking && !ActivityState(input).interrupting && ActivityState(input).recording,
              "pause stops gestures but never the independent recording")

        var covered = Set<ActivityState.Reason>()
        func expect(_ value: ActivityState.Input, _ attention: ActivityState.Attention, _ reason: ActivityState.Reason) {
            let state = ActivityState(value)
            check(state.attention == attention, "reason " + reason.rawValue)
            check(state.attention.target == reason.target, "target " + reason.rawValue)
            check(state.attention.message?.isEmpty == false, "message " + reason.rawValue)
            check(state.priority > .features, "attention outranks enabled features: " + reason.rawValue)
            check(state.captionsOn && state.peerVoiceOn && state.ownVoiceOn && state.recording,
                  "attention preserves independent features: " + reason.rawValue)
            covered.insert(reason)
        }
        input = features; input.incomingFailure = "Нет соединения"
        expect(input, .error(reason: .incomingFailed, message: "Нет соединения"), .incomingFailed)
        input = features; input.outgoingFailure = "Сбой своего голоса"
        expect(input, .error(reason: .outgoingFailed, message: "Сбой своего голоса"), .outgoingFailed)
        input = features; input.outboundHandoffBlocked = true
        expect(input, .error(reason: .sharedLoopbackBlocked, message: ActivityState.Reason.sharedLoopbackBlocked.message), .sharedLoopbackBlocked)
        check(ActivityState(input).attention.message?.contains("другое приложение") == false,
              "unknown safety-block cause never invents a competing application")
        for (route, reason) in [(CallInputRoute.unknown, ActivityState.Reason.callInputUnknown),
                                (.otherInput, .callInputOther), (.mixed, .callInputMixed)] {
            input = features; input.callMicrophoneRequired = true; input.callInputRoute = route
            expect(input, .needsAction(reason: reason, target: .callMicrophone), reason)
        }
        input = features; input.monitorUnavailable = true
        expect(input, .needsAction(reason: .monitorUnavailable, target: .ownMonitorOutput), .monitorUnavailable)
        input = features; input.silentIncomingHint = "Нет звука от приложения"
        expect(input, .needsAction(reason: .silentIncoming, target: .incomingSource), .silentIncoming)
        check(covered == Set(ActivityState.Reason.allCases), "every attention reason has a probe")

        input.callMicrophoneRequired = true; input.monitorUnavailable = true
        input.incomingFailure = "Входящий поток остановлен"
        check(ActivityState(input).priority == .error && ActivityState(input).attention.target == .incomingTranslation,
              "failed flow outranks route, monitor and silent-input actions")
        input.outgoingFailure = "Исходящий поток остановлен"
        check(ActivityState(input).attention == .error(reason: .outgoingFailed, message: "Исходящий поток остановлен"),
              "simultaneous errors have deterministic outgoing-first priority")
        input.outboundHandoffBlocked = true
        check(ActivityState(input).attention.target == .callMicrophone, "known loopback safety block outranks generic flow failures")
        input.active = false
        let idle = ActivityState(input)
        check(idle.attention == .none && idle.priority == .idle && !idle.speaking && !idle.interrupting &&
              !idle.captionsOn && !idle.peerVoiceOn && !idle.ownVoiceOn && !idle.recording,
              "ended session ignores stale flags and failures")
        input = features; input.callInputRoute = .otherInput
        check(ActivityState(input).attention == .none, "no microphone warning when outgoing route is not needed")
        input.callMicrophoneRequired = true; input.callInputRoute = .virtualOnly
        check(ActivityState(input).attention == .none, "confirmed virtual-only route needs no action")
        input.incomingFailure = "  \n  "
        check(ActivityState(input).attention.message == ActivityState.Reason.incomingFailed.message, "empty error gets actionable fallback")
        input.incomingFailure = "Короткая причина\nПодробности диагностики"
        check(ActivityState(input).attention.message == CallFailurePresentation.userMessage("Короткая причина"), "HUD uses an actionable message instead of an unknown diagnostic")

        let creditError = "credit_balance_exhausted: You have no credits remaining. Add credits at https://example.invalid/billing"
        for outgoing in [false, true] {
            var failed = features
            if outgoing { failed.outgoingFailure = creditError } else { failed.incomingFailure = creditError }
            let attention = ActivityState(failed).attention
            check(attention.message == "Закончились кредиты OpenAI API. Проверь баланс или выбери другой подключённый движок.",
                  "exhausted API credits have an actionable message: " + (outgoing ? "outgoing" : "incoming"))
            check(attention == .error(reason: outgoing ? .outgoingFailed : .incomingFailed, message: creditError),
                  "friendly credit presentation preserves diagnostic state: " + (outgoing ? "outgoing" : "incoming"))
        }
        check(CallFailurePresentation("  credit_balance_exhausted: denied\nprovider detail  ")?.title == "Нет кредитов API",
              "credit error code tolerates outer whitespace")
        for unrelated in ["credit_balance_exhausted_extra: failed", "server_error: credit_balance_exhausted", "You have no credits remaining", "insufficient_quota: denied"] {
            check(CallFailurePresentation(unrelated) == nil, "credit copy never guesses from prose or another code: " + unrelated)
        }
        check(ActivityState.Attention.error(reason: .sharedLoopbackBlocked, message: creditError).message == creditError,
              "credit presentation never changes routing safety messages")

        let session = UUID(), nextSession = UUID()
        let connection = ActivityConnection(sessionID: session, sourceIdentity: "test.call:1", sourceName: "Test call",
                                            myLanguage: "ru", peerLanguage: "en", outputDevice: "Test headphones")
        var snapshot = ActivitySnapshot(state: featureState, connection: connection, ownVolume: 0.3, outputDevice: "Test headphones")
        var tracker = ActivityEventTracker()
        check(tracker.update(snapshot).isEmpty, "first subscription is a silent baseline, including enabled translation")
        check(tracker.update(snapshot).isEmpty, "identical state produces no HUD or chime")
        tracker = ActivityEventTracker(initial: ActivitySnapshot(ownVolume: 0.3))
        check(tracker.update(snapshot) == [.connected(connection), .recordingStarted(sessionID: session),
                                           .translationChanged(voice: .own, enabled: true), .translationChanged(voice: .peer, enabled: true)],
              "new call produces connection, recording and independent translation events in order")
        check(tracker.update(snapshot).isEmpty, "repeated connection and recording cannot duplicate HUD")
        var changed = features; changed.ownVoiceOn = false
        snapshot.state = ActivityState(changed)
        check(tracker.update(snapshot) == [.translationChanged(voice: .own, enabled: false)], "own translation off has a distinct event")
        changed.peerVoiceOn = false; snapshot.state = ActivityState(changed)
        check(tracker.update(snapshot) == [.translationChanged(voice: .peer, enabled: false)], "peer translation off has a distinct event")
        snapshot.connection?.peerLanguage = "de"
        snapshot.peerLanguage = "de"
        check(tracker.update(snapshot) == [.languageChanged(myLanguage: "ru", peerLanguage: "de")], "language event reports both current languages")
        snapshot.connection?.myLanguage = "en"
        snapshot.myLanguage = "en"
        check(tracker.update(snapshot) == [.languageChanged(myLanguage: "en", peerLanguage: "de")], "own language changes are observable")
        snapshot.ownVolume = 0
        check(tracker.update(snapshot) == [.volumeChanged(value: 0, device: "Test headphones")], "zero volume remains a volume event")
        changed.monitorUnavailable = true; snapshot.state = ActivityState(changed)
        check(tracker.update(snapshot) == [.attentionChanged(.needsAction(reason: .monitorUnavailable, target: .ownMonitorOutput))],
              "monitor loss is attention, not a volume event")
        changed.monitorUnavailable = false; snapshot.state = ActivityState(changed)
        check(tracker.update(snapshot) == [.attentionChanged(.none)], "resolved attention is observable for confirmation HUD")
        changed.recording = false; snapshot.state = ActivityState(changed)
        check(tracker.update(snapshot).isEmpty, "recording opt-out does not fabricate call-ended event")
        changed.recording = true; snapshot.state = ActivityState(changed)
        check(tracker.update(snapshot) == [.recordingStarted(sessionID: session)], "recording restart emits once for current session")
        snapshot.connection?.sourceIdentity = "test.other:2"
        snapshot.connection?.sourceName = "Other test call"
        check(tracker.update(snapshot) == [.connected(snapshot.connection!)], "source handoff refreshes connection without ending recording/session")
        snapshot.connection = ActivityConnection(sessionID: nextSession, sourceIdentity: "test.other:2", sourceName: "Other test call",
                                                 myLanguage: "en", peerLanguage: "de", outputDevice: "Test headphones")
        check(tracker.update(snapshot) == [.callEnded(sessionID: session), .connected(snapshot.connection!), .recordingStarted(sessionID: nextSession)],
              "replacement session ends previous ID and starts a new recording event")
        let repeatedAttention = ActivityState.Attention.needsAction(reason: .monitorUnavailable, target: .ownMonitorOutput)
        var warning = ActivityState.Input(active: true, monitorUnavailable: true)
        var warningSnapshot = ActivitySnapshot(state: ActivityState(warning), connection: connection)
        var warningTracker = ActivityEventTracker(initial: warningSnapshot)
        warningSnapshot.connection = snapshot.connection
        check(warningTracker.update(warningSnapshot) == [.callEnded(sessionID: session), .connected(snapshot.connection!), .attentionChanged(repeatedAttention)],
              "replacement session reasserts unchanged warning after old HUD is closed")
        check(warningTracker.update(warningSnapshot).isEmpty, "replacement warning is emitted only once")
        warning.incomingFailure = "Synthetic failure"
        warningSnapshot.state = ActivityState(warning)
        warningTracker = ActivityEventTracker(initial: warningSnapshot)
        warningSnapshot.connection = connection
        check(warningTracker.update(warningSnapshot) == [.callEnded(sessionID: nextSession), .connected(connection),
                                                        .attentionChanged(.error(reason: .incomingFailed, message: "Synthetic failure"))],
              "replacement session reasserts unchanged error too")
        snapshot.state = ActivityState(); snapshot.connection = nil
        check(tracker.update(snapshot) == [.callEnded(sessionID: nextSession)], "call end emits once without extra translation-off chimes")
        check(tracker.update(snapshot).isEmpty, "duplicate end does nothing")
        snapshot.peerLanguage = "fr"
        check(tracker.update(snapshot) == [.languageChanged(myLanguage: "en", peerLanguage: "fr")],
              "language wheel confirms changes while no call is active")
        let progress = ActivityProcessingProgress(sessionID: nextSession, fraction: 0.25, message: "Распознавание")
        snapshot.processing = progress
        check(tracker.update(snapshot) == [.processingProgress(progress)], "processing progress works after call end")
        check(tracker.update(snapshot).isEmpty, "identical processing progress is coalesced")
        check(ActivityProcessingProgress(sessionID: session, fraction: .nan).fraction == nil &&
              ActivityProcessingProgress(sessionID: session, fraction: -1).fraction == 0 &&
              ActivityProcessingProgress(sessionID: session, fraction: 2).fraction == 1,
              "unknown and out-of-range progress cannot corrupt HUD ring")
        check(ActivityEvent.translationChanged(voice: .own, enabled: true).kind != ActivityEvent.translationChanged(voice: .peer, enabled: true).kind,
              "own and peer events have independent coalescing keys")

        let defaults = UserDefaults(suiteName: "ActivityStateTests." + UUID().uuidString)!
        let interpreter = Interpreter(defaults: defaults)
        interpreter.active = true; interpreter.duplex = false
        interpreter.subtitlesEnabled = true; interpreter.listeningMode = .mixed
        interpreter.notebookSpeaking = true; interpreter.outPhase = .failed
        check(interpreter.activityState.speaking && interpreter.activityState.captionsOn && interpreter.activityState.peerVoiceOn &&
              !interpreter.activityState.ownVoiceOn && interpreter.activityState.attention == .none,
              "runtime adapter ignores disabled duplex failure and maps captions/peer/speech separately")
        interpreter.inPhase = .failed; interpreter.inStatus = "Synthetic incoming failure"
        check(interpreter.activityState.attention == .error(reason: .incomingFailed, message: "Synthetic incoming failure"),
              "runtime adapter maps live incoming failure")
        interpreter.inPhase = .idle; interpreter.outPhase = .idle; interpreter.duplex = true
        interpreter.outgoingMode = .translation
        check(interpreter.activityState.ownVoiceOn && interpreter.activityState.attention == .needsAction(reason: .callInputUnknown, target: .callMicrophone),
              "runtime adapter keeps unknown call input actionable for enabled outgoing route")
        interpreter.active = false

        // Exercise real handoff policy through its fake system boundary: the
        // same blocked flag represents two materially different safe reasons.
        for route in [SharedLoopbackSafety.State.unverified, .occupied] {
            let a = Source(id: 8101, name: "Activity A", bundle: "qa.activity.a")
            let b = Source(id: 8102, name: "Activity B", bundle: "qa.activity.b")
            let mic = Device(id: 81, uid: "qa-activity-mic", name: "Test microphone", input: 1, output: 0, transport: 0)
            let bus = Device(id: 82, uid: "qa-activity-bus", name: "BlackHole 2ch", input: 2, output: 2, transport: 0)
            var routing = CallRoutingDependencies()
            routing.listSources = { [a, b] }; routing.presence = { _ in .present }
            routing.loopback = { _, _ in route }
            routing.startOutgoingGraph = { _, _, _ in check(false, "blocked fixture cannot start audio graph") }
            let blocked = Interpreter(routing: routing, defaults: defaults)
            blocked.sources = [a, b]; blocked.sourceID = a.id; blocked.devices = [mic, bus]
            blocked.micUID = mic.uid; blocked.virtualUID = bus.uid; blocked.duplex = true
            blocked.outgoingMode = .original; blocked.listeningMode = .originalAndSubtitles; blocked.subtitlesEnabled = false
            blocked.pinSessionSource(a, automaticallyStarted: false); blocked.active = true
            check(blocked.selectOrbSource(.running(b.id), confirmed: b) && blocked.outboundHandoffBlocked,
                  "synthetic handoff enters actual safety block: " + String(describing: route))
            let message = blocked.activityState.attention.message ?? ""
            check(blocked.activityState.attention == .error(reason: .sharedLoopbackBlocked, message: blocked.outboundHandoffBlockMessage ?? ""),
                  "adapter preserves actual handoff block reason: " + String(describing: route))
            if route == .unverified {
                check(message.contains("не подтверждён") && !message.contains("другое"),
                      "unverified handoff asks to confirm input without claiming another application")
            } else {
                check(message.contains("другое или неопознанное приложение"),
                      "occupied handoff accurately identifies competing or unidentified reader")
            }
            blocked.active = false
        }
    }
}
