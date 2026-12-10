import Foundation

@MainActor private final class RecordingInputSpy: RecordingInputs {
    var starts: [Source] = []
    var replacements: [Source] = []
    var microphones: [Device] = []
    var stopped = 0
    func start(source: Source, mic: Device, writer: SessionRecording) throws {
        starts.append(source)
        microphones.append(mic)
    }
    func replaceIncoming(source: Source, writer: SessionRecording) throws { replacements.append(source) }
    func refreshIncoming(for source: Source) {}
    func updateMicrophone(_ mic: Device?, writer: SessionRecording) {
        if let mic, microphones.last != mic { microphones.append(mic) }
    }
    func stop() { stopped += 1 }
}

@MainActor enum CallSourceHandoffTests {
    static func run() async {
        func check(_ ok: Bool, _ description: String) { SelfTests.assert(ok, "source handoff: " + description) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = Source(id: 7301, name: "Call A", bundle: "qa.call.a", launchDate: Date(timeIntervalSince1970: 100))
        let b = Source(id: 7302, name: "Call B", bundle: "qa.call.b", launchDate: Date(timeIntervalSince1970: 101))
        let mic = Device(id: 31, uid: "qa-mic-a", name: "Mic A", input: 1, output: 0, transport: 0)
        let alternate = Device(id: 32, uid: "qa-mic-b", name: "Mic B", input: 1, output: 0, transport: 0)
        let bus = Device(id: 33, uid: "qa-bus", name: "BlackHole 2ch", input: 2, output: 2, transport: 0)
        let devices = [mic, alternate, bus]
        let inputs = RecordingInputSpy()
        var recorder: SessionRecording?
        var selectedMic: [String] = []
        var route = SharedLoopbackSafety.State.exclusiveSelected
        var catalog = [a, b]
        var routing = CallRoutingDependencies()
        routing.listSources = { catalog }
        routing.presence = { source in catalog.contains(source) ? .present : .replaced }
        routing.loopback = { _, _ in route }
        routing.devices = { devices }
        routing.defaultMic = { mic.id }
        routing.makeRecorder = { metadata in
            var synthetic = metadata; synthetic["source"] = "synthetic_fixture"
            let writer = try SessionRecording(directory: root, metadata: synthetic)
            recorder = writer
            return writer
        }
        routing.makeRecordingInputs = { inputs }
        routing.startOutgoingGraph = { device, _, _ in selectedMic.append(device.uid) }
        routing.persistMic = { _, _ in }
        let suite = "VoiceLab.SelfTests.Handoff.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = Interpreter(notebookReview: NotebookReview(archive: root.appendingPathComponent("review.json")), routing: routing, defaults: defaults)
        vm.sources = catalog
        vm.sourceID = a.id
        vm.micUID = mic.uid
        vm.virtualUID = bus.uid
        vm.devices = devices
        vm.duplex = true
        vm.outgoingMode = .original
        vm.listeningMode = .originalAndSubtitles
        vm.subtitlesEnabled = false
        vm.pinSessionSource(a, automaticallyStarted: false)
        vm.active = true
        check(!vm.selectOrbSource(.running(b.id)) && vm.source == a, "unconfirmed incoming handoff keeps current call")
        check(vm.selectOrbSource(.running(b.id), confirmed: b) && vm.source == b,
              "confirmed handoff switches actual session and opens the verified outgoing route")
        vm.toggleSessionRecording()
        check(!vm.isRecording, "record control cannot start capture without confirmation of current source")
        vm.toggleSessionRecording(confirmedSource: b)
        check(vm.isRecording && inputs.starts == [b] && inputs.microphones == [mic], "recording starts both originals on agreed call")
        guard let writer = recorder else { check(false, "fixture recording opened"); return }
        let reloadSessionID = vm.activitySessionID
        check(vm.reloadTranslation() && vm.isRecording && recorder === writer && inputs.starts == [b] && inputs.stopped == 0 &&
              vm.activitySessionID == reloadSessionID && vm.source == b,
              "translation reload keeps the same recording writer, original capture and session")
        func writeWord(_ sample: UInt8) {
            writer.event("qa_mic", direction: .outgoing, flow: "qa", track: .outgoingOriginal, pcm: Data([sample, 0]))
        }
        writeWord(1)
        check(!vm.selectOrbSource(.running(a.id)) && vm.source == b && inputs.replacements.isEmpty,
              "old translation consent cannot authorize recording a previous call")
        check(!vm.selectOrbSource(.running(a.id), confirmed: a) && vm.source == b,
              "confirmation from a pre-recording dialog cannot authorize a recording handoff")
        let before = selectedMic.count
        route = .unverified
        check(vm.selectOrbSource(.running(a.id), confirmed: a, confirmedRecording: true) && vm.source == a && vm.outboundHandoffBlocked,
              "unverified destination holds the outgoing route while the confirmed input changes")
        check(inputs.replacements == [a] && inputs.starts == [b] && inputs.stopped == 0 && selectedMic.count == before,
              "source change leaves the same microphone reader and recording writer running")
        writeWord(2)
        route = .occupied
        vm.selectOutgoingMode(.original)
        check(vm.outboundHandoffBlocked && selectedMic.count == before, "a competing reader cannot resume transmission")
        route = .exclusiveSelected
        vm.selectOutgoingMode(.original)
        check(!vm.outboundHandoffBlocked && selectedMic.count > before, "explicit resume opens only a verified destination")
        check(vm.selectMicrophone(alternate.uid) && selectedMic.last == alternate.uid && inputs.microphones == [mic, alternate],
              "changing the microphone during the call rebinds recording and playback route")
        writeWord(3)
        check(vm.selectOrbSource(.automatic) && !vm.startedAutomatically && vm.source == a,
              "manual start keeps its lifetime when source selection returns to automatic")
        let replacement = Source(id: a.id, name: "New process", bundle: a.bundle, launchDate: Date(timeIntervalSince1970: 102))
        catalog = [replacement, b]
        vm.refreshPickerSources()
        check(vm.source == a && vm.source != replacement, "refresh cannot substitute a relaunched process for the active source")
        vm.toggleSessionRecording()
        vm.finishCallRecording()
        await vm.waitForShutdownWrites()
        check(!vm.isRecording && inputs.stopped == 1, "call end drains its same pair of readers once")
        do {
            let wav = try Data(contentsOf: writer.directory.appendingPathComponent(Track.outgoingOriginal.rawValue + ".wav"))
            check(Data(wav.dropFirst(44)) == Data([1,0,2,0,3,0]), "recorded mic samples span the two sources in order")
            let timeline = try String(contentsOf: writer.directory.appendingPathComponent("timeline.jsonl"), encoding: .utf8)
            check(timeline.contains("source_changed") && timeline.contains("microphone_changed"),
                  "single recording timeline identifies source and microphone changes")
        } catch { check(false, "read completed recording: " + error.localizedDescription) }
    }
}
