import Foundation

enum MeetingDetectionTests {
    @MainActor static func run() {
        let a = Source(id: 42, name: "ChatGPT", bundle: "com.openai.codex")
        let b = Source(id: 43, name: "Zoom", bundle: "us.zoom.xos")
        let both = MeetingSignal(source: a, input: true, output: true)
        let mic = MeetingSignal(source: a, input: true, output: false)
        let playback = MeetingSignal(source: b, input: false, output: true)
        let otherCall = MeetingSignal(source: b, input: true, output: true)
        SelfTests.assert(mic.hasCallActivity && !playback.hasCallActivity && !mic.isMeeting && !playback.isMeeting,
                         "meeting: microphone activity protects a call; playback alone is not participation")
        var tracker = MeetingTracker()
        func test(_ condition: Bool, _ message: String) { SelfTests.assert(condition, "meeting: " + message) }
        test(MeetingDetector.observeAudio([a], processes: []).first?.activity == .inactive,
             "a successful empty HAL snapshot proves audio was released")
        test(MeetingDetector.observeAudio([a], processes: nil).first?.activity == .unknown,
             "a failed HAL snapshot is not proof of leaving")
        test(MeetingSignal(source: a, input: false, output: true, participation: .active).isMeeting,
             "witnessed call controls can start a muted meeting")
        test(MeetingSignal(source: a, input: false, output: true, participation: .active).activity == .active,
             "call controls protect a muted meeting from inactivity stop")
        test(MeetingSignal(source: a, input: false, output: true, participation: .inactive).activity == .inactive,
             "leave screen is not masked by unrelated browser playback")
        test(!MeetingSignal(source: a, input: true, output: true, participation: .inactive).isMeeting,
             "an ended meeting cannot restart capture from a browser holding its audio devices")
        test(MeetingInterface.evidence(role: "AXButton", labels: ["Leave call"]) == .active &&
             MeetingInterface.evidence(role: "AXStaticText", labels: ["You left the meeting."]) == .inactive,
             "live call control and ended screen are distinct participation evidence")
        test(MeetingInterface.evidence(role: "AXButton", labels: ["Покинуть звонок (⌘+Ctrl+H)"]) == .active &&
             MeetingInterface.evidence(role: "AXButton", labels: ["Leave"], bundle: "us.zoom.xos") == .active,
             "localized call controls and app-specific leave controls protect muted calls")
        test(MeetingInterface.evidence(role: "AXButton", labels: ["Disconnect"]) == .unknown &&
             MeetingInterface.evidence(role: "AXStaticText", labels: ["Leave call"]) == .unknown,
             "ordinary website controls and prose never authorize automatic capture")
        var zoomHome = MeetingInterface.Scan()
        zoomHome.note(role: "AXButton", labels: ["Начать новую конференцию"], bundle: b.bundle)
        test(zoomHome.result(complete: true) == .unknown, "one Home control does not prove a Zoom call ended")
        zoomHome.note(role: "AXButton", labels: ["Подключиться к конференции"], bundle: b.bundle)
        test(zoomHome.result(complete: true) == .inactive && zoomHome.result(complete: false) == .unknown,
             "complete Zoom Home scan ends a call despite retained audio input; partial scan remains unknown")
        zoomHome.note(role: "AXButton", labels: ["Завершить"], bundle: b.bundle)
        test(zoomHome.result(complete: true) == .active && zoomHome.result(complete: false) == .active,
             "Russian Zoom end control protects a muted call even while Home is also open")
        test(MeetingInterface.evidence(role: "AXButton", labels: ["Завершить"]) == .unknown,
             "generic end button outside Zoom is not call evidence")

        test(CallInputRoute.classify([[4], [4]], expected: 4) == .virtualOnly, "selected input across helpers")
        test(CallInputRoute.classify([[4], [5]], expected: 4) == .mixed, "parallel physical input is visible")
        test(CallInputRoute.classify([[5]], expected: 4) == .otherInput, "physical mic bypass is detected")
        test(CallInputRoute.classify([[4], []], expected: 4) == .unknown, "invisible helper cannot prove correct routing")
        test(CallInputRoute.classify([], expected: 4) == .unknown, "system default cannot prove call input")
        let selectedReader = SharedLoopbackSafety.Reader(owner: .selected, devices: [4])
        let unrelatedReader = SharedLoopbackSafety.Reader(owner: .other, devices: [4])
        let unknownReader = SharedLoopbackSafety.Reader(owner: .unknown, devices: [4])
        let hiddenReader = SharedLoopbackSafety.Reader(owner: .other, devices: [])
        let selectedPhysical = SharedLoopbackSafety.Reader(owner: .selected, devices: [5])
        test(SharedLoopbackSafety.classify([selectedReader], expected: 4) == .exclusiveSelected, "single selected BlackHole reader is confirmed")
        test(SharedLoopbackSafety.classify([selectedReader, unrelatedReader], expected: 4) == .occupied, "competing virtual mic reader blocks transmission")
        test(SharedLoopbackSafety.classify([selectedReader, unknownReader], expected: 4) == .occupied, "observed unidentified BlackHole reader is blocked")
        test(SharedLoopbackSafety.classify([selectedReader, hiddenReader], expected: 4) == .unverified, "device-less input cannot prove exclusive handoff")
        test(SharedLoopbackSafety.classify([selectedReader, selectedPhysical], expected: 4) == .unverified, "selected app using both physical and virtual inputs is unverified")
        test(SharedLoopbackSafety.classify([], expected: 4) == .unverified, "no observed reader is not proof of exclusive routing")
        func observed(_ active: [UInt32?], devices: [[UInt32]?] = [[4], [4]]) -> [SharedLoopbackSafety.Reader]? {
            CallInputSnapshot.read(processes: Array(0..<UInt32(active.count)), running: { active[Int($0)] },
                                   devices: { devices[Int($0)] }, owner: { $0 == 0 ? .selected : .other })
        }
        test(observed([1, nil]) == nil, "selected reader plus failed activity query cannot prove exclusivity")
        test(CallInputRoute.observe(a, expected: 4, snapshot: { _ in observed([1, nil]) }) == .unknown &&
             SharedLoopbackSafety.observe(source: a, expected: 4, snapshot: { _ in observed([1, nil]) }) == .unverified,
             "both actual route admission paths preserve activity query uncertainty")
        test(observed([1, 2]) == nil, "malformed input activity cannot prove inactivity")
        test(observed([1, 1], devices: [[4], nil]) == nil, "failed active reader device query remains unknown")
        let inactiveOther = observed([1, 0])
        test(inactiveOther.map { SharedLoopbackSafety.classify($0, expected: 4) } == .exclusiveSelected,
             "a positively inactive second process does not block the selected reader")
        test(CallInputSnapshot.read(processes: nil, running: { _ in 0 }, devices: { _ in [] }, owner: { _ in .other }) == nil,
             "failed process list cannot prove exclusive routing")
        test(CallInputSnapshot.read(processes: [], running: { _ in 0 }, devices: { _ in [] }, owner: { _ in .other })?.isEmpty == true,
             "successful empty process list remains distinct from query failure")
        var malformedRead = false
        test(CallInputSnapshot.ids(byteCount: 5) { _, _ in malformedRead = true; return true } == nil && !malformedRead,
             "unaligned HAL list size is rejected before buffer access")
        test(CallInputSnapshot.ids(byteCount: 4) { size, data in
            data.storeBytes(of: UInt32(4), as: UInt32.self); size = 8; return true
        } == nil, "racing HAL list size cannot produce a partial confirmed snapshot")
        test(CallInputSnapshot.ids(byteCount: nil) { _, _ in true } == nil &&
             CallInputSnapshot.ids(byteCount: 0) { _, _ in false } == [],
             "failed and successful empty HAL list reads stay distinct")
        test(CallInputSnapshot.scalar(UInt32(0)) { _, _ in false } == nil &&
             CallInputSnapshot.scalar(pid_t(0)) { size, _ in size = 2; return true } == nil,
             "failed activity scalar and truncated PID cannot establish identity")
        test(CallInputSnapshot.scalar(UInt32(0)) { size, _ in size = 8; return true } == nil,
             "racing scalar byte count remains unknown")
        test(CallInputSnapshot.scalar(pid_t(0)) { _, data in
            data.storeBytes(of: pid_t(42), as: pid_t.self); return true
        } == 42, "exact successful PID scalar remains usable")
        var queriedOwnInput = false
        test(CallInputSnapshot.read(processes: [42], running: { _ in queriedOwnInput = true; return nil },
                                    devices: { _ in queriedOwnInput = true; return nil }, owner: { _ in nil })?.isEmpty == true && !queriedOwnInput,
             "positively identified self PID is excluded before unsupported input queries")
        // Test the actual published consent state and user-visible disclosure
        // without touching persisted policy or real provider credentials.
        let disclosureVM = Interpreter()
        disclosureVM.duplex = false
        disclosureVM.consent = true
        let listeningText = StudioPresentation.consentText(disclosureVM)
        disclosureVM.duplex = false
        test(disclosureVM.consent && StudioPresentation.consentText(disclosureVM) == listeningText,
             "assigning unchanged duplex preserves existing consent")
        disclosureVM.duplex = true
        test(!disclosureVM.consent && StudioPresentation.consentText(disclosureVM) != listeningText &&
             StudioPresentation.consentText(disclosureVM).contains("общий системный вход"),
             "enabling duplex invalidates pre-call consent to show shared virtual microphone disclosure")
        disclosureVM.consent = true
        disclosureVM.duplex = false
        test(!disclosureVM.consent, "disabling duplex invalidates the changed disclosure too")
        let originalPolicy = disclosureVM.reviewPolicy
        var persistedReview: NotebookReviewPolicy?
        disclosureVM.consent = true
        disclosureVM.setReviewPolicy(originalPolicy, persist: { persistedReview = $0 })
        test(disclosureVM.consent && persistedReview == nil, "unchanged review policy keeps consent and avoids a write")
        let oldReviewText = StudioPresentation.consentText(disclosureVM)
        let changedPolicy: NotebookReviewPolicy = originalPolicy == .automatic ? .disabled : .automatic
        disclosureVM.setReviewPolicy(changedPolicy, persist: { persistedReview = $0 })
        test(!disclosureVM.consent && persistedReview == changedPolicy && StudioPresentation.consentText(disclosureVM) != oldReviewText,
             "new review retention or processor scope requires fresh pre-call consent")
        disclosureVM.duplex = true
        disclosureVM.comparisonEnabled = true
        disclosureVM.key = "fixture-openai"
        disclosureVM.textKey = "fixture-responses"
        disclosureVM.elevenKey = ""
        let beforeProviderText = StudioPresentation.consentText(disclosureVM)
        disclosureVM.consent = true
        disclosureVM.elevenKey = "fixture-eleven"
        test(!disclosureVM.consent && StudioPresentation.consentText(disclosureVM) != beforeProviderText &&
             disclosureVM.eligibleTranslationProviders.contains("ElevenLabs"),
             "a newly eligible comparison provider invalidates the previously disclosed providers")
        disclosureVM.consent = true
        disclosureVM.comparisonEnabled = false
        test(!disclosureVM.consent, "changing comparison scope invalidates consent")
        disclosureVM.consent = true
        disclosureVM.recordConsent = true
        test(!disclosureVM.consent, "arming recording before the call invalidates no-recording consent")
        let original = Source(id: a.id, name: a.name, bundle: a.bundle, launchDate: Date(timeIntervalSince1970: 1))
        let replaced = Source(id: a.id, name: a.name, bundle: a.bundle, launchDate: Date(timeIntervalSince1970: 2))
        test(original != replaced && Source.selected(active:true,pinned:original,catalog:[replaced],pid:a.id) == original,
             "same PID/bundle with new launch identity cannot retarget active capture")
        test(!original.ownsProcess(pid: original.id, bundleID: b.bundle), "reused PID of an unrelated bundle is not owned")
        test(!original.ownsProcess(pid: b.id, bundleID: original.bundle, allowHelpers: false), "ambiguous sibling instance is not owned")
        var grantsForSource = SessionSourceConsent()
        grantsForSource.allowTranslation(a)
        grantsForSource.allowTranslation(b)
        grantsForSource.beginRecording(b)
        test(grantsForSource.needsConfirmation(for: a, recording: true) && !grantsForSource.needsConfirmation(for: a, recording: false),
             "translation-only source requires new recording-specific consent")
        grantsForSource.allowRecording(a)
        test(!grantsForSource.needsConfirmation(for: a, recording: true), "confirmed source can return within the recording")
        grantsForSource.endRecording()
        test(grantsForSource.needsConfirmation(for: a, recording: true), "stopping recording clears capture authorization")
        var manualEnd = MeetingEndTracker(startedAutomatically: false)
        var automaticEnd = MeetingEndTracker(startedAutomatically: true)
        test(!manualEnd.observe(hasActivity: false, now: 0) && !manualEnd.observe(hasActivity: false, now: 60),
             "manual non-meeting audio stays connected without a duration limit")
        _ = manualEnd.observe(activity: .active, now: 62)
        var premature = false
        for second in 64..<109 { premature = manualEnd.observe(activity: .inactive, now: Double(second)) || premature }
        test(!premature && manualEnd.observe(activity: .inactive, now: 109),
             "manual session follows the witnessed meeting and stops on leaving")
        for second in 0..<45 { premature = automaticEnd.observe(activity: .inactive, now: Double(second)) || premature }
        test(!premature && automaticEnd.observe(hasActivity: false, now: 45), "auto-start session stops after 45 observed inactive seconds")
        automaticEnd.resetActivity()
        test(!automaticEnd.observe(hasActivity: false, now: 50), "hand-off resets inactivity clock, not start origin")
        test(!automaticEnd.observe(hasActivity: false, now: 5000), "sleep or a polling gap cannot end a call from elapsed time alone")
        var interruptedEnd = MeetingEndTracker(startedAutomatically: true)
        for second in 0..<44 { _ = interruptedEnd.observe(activity: .inactive, now: Double(second)) }
        test(!interruptedEnd.observe(activity: .unknown, now: 44) && !interruptedEnd.observe(activity: .inactive, now: 45),
             "failed observations reset the continuous inactivity proof")
        var mutedStart = MeetingTracker()
        let mutedCall = MeetingSignal(source: a, input: false, output: false, participation: .active)
        test(mutedStart.update([mutedCall], now: 0) == nil && mutedStart.update([mutedCall], now: 2) == nil &&
             mutedStart.update([mutedCall], now: 4) == a, "call controls start a muted call after the normal debounce")
        test(!RouteSelection.liveMicrophoneChangeBlocked(switching: false, capturingOwnCaptions: false, interrupting: false,
             heldOrDraining: false, manualMicOpen: false, connecting: false, delayedOriginal: false,
             translating: true, drainedTranslation: true), "live mic change can use a drained phrase boundary")
        test(RouteSelection.liveMicrophoneChangeBlocked(switching: false, capturingOwnCaptions: false, interrupting: false,
             heldOrDraining: false, manualMicOpen: false, connecting: false, delayedOriginal: false,
             translating: true, drainedTranslation: false), "live mic cannot cut provider output still in flight")
        test(tracker.update([mic, playback], now: 0) == nil, "input and playback in different apps cannot trigger")
        test(tracker.update([both], now: 2) == nil && tracker.update([both], now: 4) == nil, "short duplex burst stays idle")
        test(tracker.update([both], now: 6) == a, "sustained duplex in one process group selects it")
        test(tracker.update([both, otherCall], now: 8) == nil, "two meetings require explicit choice")
        _ = tracker.update([both], now: 10)
        test(tracker.update([both], now: 60) == nil, "system sleep does not satisfy debounce")
        tracker.suppress(a)
        test(tracker.update([both], now: 62) == nil && tracker.update([both], now: 64) == nil && tracker.update([both], now: 66) == nil, "manual stop suppresses exact call")
        for seconds in stride(from: 68, through: 90, by: 2) { _ = tracker.update([MeetingSignal(source: a, input: false, output: false)], now: Double(seconds)) }
        _ = tracker.update([both], now: 92)
        _ = tracker.update([both], now: 94)
        test(tracker.update([both], now: 96) == a, "a later meeting can rearm")
        let vm = Interpreter()
        vm.sources = [a, b]
        vm.autoSource = false
        vm.sourceID = b.id
        test(!vm.autoSource && vm.source == b, "manual source is pinned for this session")
        vm.active = true
        test(vm.selectOrbSource(.automatic) && vm.active && vm.autoSource && vm.source == b && vm.awaitingLiveAutoSource,
             "returning to automatic while detection settles preserves the current live route")
        let permit = MeetingPermit(source: a, providers: ["OpenAI"])
        let grants = [a.bundle: ["OpenAI"]]
        test(permit.matches(a, ["OpenAI"], grants: grants), "explicit same-app same-providers grant")
        test(!permit.matches(a, ["OpenAI"], grants: [:]), "no implicit automatic grant")
        let virtualPermit = MeetingPermit(source: a, providers: ["OpenAI"], usesSharedLoopback: true)
        test(!virtualPermit.matches(a, ["OpenAI"], usesSharedLoopback: true, grants: grants) &&
             virtualPermit.matches(a, ["OpenAI"], usesSharedLoopback: true, grants: [a.bundle: virtualPermit.grantScope.sorted()]),
             "auto-start duplex requires explicit shared virtual microphone disclosure")
        test(!permit.matches(b, ["OpenAI"], grants: grants), "grant does not move to another app")
        test(!permit.matches(a, ["OpenAI", "Other"], grants: grants), "provider changes require new permission")
        test(!permit.matches(a, ["OpenAI"], grants: [a.bundle: ["Other"]]), "revoked or replaced grant cannot finish pending startup")
        let localReview = MeetingPermit(source: a, providers: ["OpenAI"], reviewPolicy: .local)
        let autoReview = MeetingPermit(source: a, providers: ["OpenAI"], reviewPolicy: .automatic)
        test(!localReview.matches(a, ["OpenAI"], reviewPolicy:.local, grants:grants),
             "an existing same-provider grant does not authorize retention")
        let localGrant = [a.bundle: localReview.grantScope.sorted()]
        let autoGrant = [a.bundle: autoReview.grantScope.sorted()]
        test(localReview.matches(a, ["OpenAI"], reviewPolicy:.local, grants:localGrant) &&
             !autoReview.matches(a, ["OpenAI"], reviewPolicy:.automatic, grants:localGrant),
             "local review requires only its own consent; OpenAI coaching requires additional scope")
        test(autoReview.matches(a, ["OpenAI"], reviewPolicy:.automatic, grants:autoGrant) &&
             !autoReview.matches(a, ["OpenAI"], reviewPolicy:.local, grants:autoGrant),
             "review policy changes invalidate a pending auto-start permit")
    }
}
