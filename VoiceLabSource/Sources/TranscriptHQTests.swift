import AppKit
import AVFoundation
import SwiftUI

@MainActor private final class HQFixtureInputs: RecordingInputs {
    func start(source: Source, mic: Device, writer: SessionRecording) throws { TranscriptHQTests.writeAudio(writer) }
    func replaceIncoming(source: Source, writer: SessionRecording) throws {}
    func refreshIncoming(for source: Source) {}
    func updateMicrophone(_ mic: Device?, writer: SessionRecording) {}
    func stop() {}
}

private final class HQPacketProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CapturedPCM] = []
    func append(_ packet: CapturedPCM) { lock.withLock { storage.append(packet) } }
    var packets: [CapturedPCM] { lock.withLock { storage } }
}

/// Holds only the synthetic finalizer, not the recorder/audio queues.
private actor HQFinalizationGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func finish(_ writer: SessionRecording, captureFailed: Bool) async -> Bool {
        entered = true
        await withCheckedContinuation { continuation = $0 }
        return await Task.detached(priority: .utility) { writer.finish(captureFailed: captureFailed) }.value
    }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor enum TranscriptHQTests {
    static func writeAudio(_ writer: SessionRecording) {
        let pcm = AudioCodec.encode((0..<24_000).map { Float(sin(Double($0) * 2 * .pi * 180 / 24_000)) * 0.1 })
        for direction in [Direction.incoming, .outgoing] {
            for second in [1.0, 5.0] {
                writer.event("pcm", direction: direction, flow: "synthetic", track: direction.original, pcm: pcm,
                             pcmStartUptime: writer.started + second, clockSource: "synthetic_host_time")
            }
        }
        writer.event("played", direction: .outgoing, flow: "synthetic", track: .outgoingTranslation, pcm: pcm)
        writer.event("source_text", direction: .outgoing, flow: "synthetic", fields: ["text": "да договорились"])
        writer.event("translation_text", direction: .outgoing, flow: "synthetic", fields: ["text": "Yes, "])
        writer.event("translation_text", direction: .outgoing, flow: "synthetic", fields: ["text": "agreed."])
        writer.event("translation_text", direction: .incoming, flow: "synthetic", fields: ["text": "До завтра."])
    }
    static func writeJSON(_ value: Any, _ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
    }
    static func run() {
        func check(_ value: Bool, _ message: String) { SelfTests.assert(value, "Transcript HQ: " + message) }
        var progressJob = TranscriptHQ.Job(id: UUID(), directory: URL(fileURLWithPath: "/"))
        progressJob.updateEstimate(.init(stage: "file:translate", status: "running", fraction: 0.65, stageFraction: 0), now: 10)
        progressJob.updateEstimate(.init(stage: "file:translate", status: "running", fraction: 0.75, stageFraction: 0.5), now: 20)
        check(progressJob.estimate == "≈0:10", "phase estimate from measured speed")
        progressJob.updateEstimate(.init(stage: "file:subtitles", status: "running", fraction: 0.85), now: 21)
        check(progressJob.estimate.isEmpty, "reset estimate between stages")
        for wasExpanded in [false, true] {
            let surface = OrbSurface(expanded: wasExpanded)
            surface.showSettings()
            surface.finishFileSelection(wasExpanded: wasExpanded)
            check(surface.drawer == nil && surface.expanded == wasExpanded, "accepted file restores prior wheel state")
        }
        ringThroughput()
        let ring = TapRing(capacity: 16)
        func writeRing(_ stamp: Double?) {
            [Float](repeating: 0.1, count: 4).withUnsafeBufferPointer { pcm in
                var buffer = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: UnsafeMutableRawPointer(mutating: pcm.baseAddress)))
                let format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
                withUnsafePointer(to: &buffer) { ring.write($0, format: format, capturedAt: stamp) }
            }
        }
        writeRing(10); writeRing(15); writeRing(nil)
        let first = ring.drainTimed(16, sampleRate: 48_000), second = ring.drainTimed(16, sampleRate: 48_000), unknown = ring.drainTimed(16, sampleRate: 48_000)
        check(first.samples.count == 4 && first.capturedAt == 10 && second.samples.count == 4 && second.capturedAt == 15 && unknown.samples.count == 4 && unknown.capturedAt == nil, "tap ring preserves capture gaps and missing clock instead of flattening callbacks")
        let wire = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingOldest(0))
        let probe = HQPacketProbe()
        let packetizer = Packetizer(wire.continuation, packetBytes: 4, onDroppedPacket: { probe.append($0) })
        packetizer.push(Data(repeating: 0, count: 8), capturedAt: 10)
        check(probe.packets.count == 2 && probe.packets[0].capturedAt == 10 && abs((probe.packets[1].capturedAt ?? 0) - 10 - 2.0 / 24_000) < 1e-8, "packet timestamps advance by PCM sample count")
        packetizer.push(Data(repeating: 0, count: 2), capturedAt: 20)
        packetizer.push(Data(), capturedAt: nil)
        packetizer.push(Data(repeating: 0, count: 2), capturedAt: 25)
        check(probe.packets.count == 3 && probe.packets.last?.data.count == 2 && probe.packets.last?.capturedAt == 20, "capture gap emits the previous short span with its original clock")
        packetizer.push(Data(repeating: 0, count: 2), capturedAt: 25 + 1.0 / 24_000)
        check(probe.packets.last?.data.count == 4 && probe.packets.last?.capturedAt == 25 && probe.packets.reduce(0, { $0 + $1.data.count }) == 14, "new span retains its clock and every PCM byte across the gap; empty callbacks do not erase clocks")
        packetizer.push(Data(repeating: 0, count: 2), capturedAt: nil)
        packetizer.push(Data(repeating: 0, count: 4), capturedAt: 27)
        check(probe.packets.suffix(2).map { $0.data.count } == [2, 4] && probe.packets[4].capturedAt == nil && probe.packets[5].capturedAt == 27, "genuinely unknown capture remains unknown without poisoning the next known span")
        packetizer.reset(); packetizer.push(Data(repeating: 0, count: 4), capturedAt: 30)
        check(probe.packets.last?.capturedAt == 30, "new capture lifetime starts from its own clock")
        wire.continuation.finish()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hq-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let gapWriter = try SessionRecording(directory: root, metadata: ["source": "synthetic_capture_gap"])
            let gapWire = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingOldest(0))
            let gapPackets = HQPacketProbe()
            let gapPacketizer = Packetizer(gapWire.continuation, packetBytes: 1920, onDroppedPacket: { gapPackets.append($0) })
            gapPacketizer.push(Data(repeating: 0x21, count: 960), capturedAt: gapWriter.started + 1)
            gapPacketizer.push(Data(repeating: 0x43, count: 1920), capturedAt: gapWriter.started + 5)
            for packet in gapPackets.packets {
                gapWriter.event("pcm", direction: .incoming, flow: "synthetic", track: .incomingOriginal,
                                pcm: packet.data, pcmStartUptime: packet.capturedAt, clockSource: "synthetic_host_time")
            }
            gapWire.continuation.finish()
            check(gapWriter.finish(), "packetizer gap reaches the recorder without a missing-clock failure")
            let gapManifest = try TranscriptHQDocument.json(gapWriter.directory.appendingPathComponent("manifest.json")).0
            let gapTrack = (gapManifest["tracks"] as! [[String: Any]])[0]
            let gapMap = gapTrack["clock_map"] as! [[String: Any]]
            let gapPCM = try Data(contentsOf: gapWriter.directory.appendingPathComponent("incoming-original.wav")).dropFirst(44)
            check(gapMap.count == 2 && abs((gapMap[0]["session_start_ms"] as! Double) - 1000) < 0.001
                  && abs((gapMap[1]["session_start_ms"] as! Double) - 5000) < 0.001
                  && gapPCM == Data(repeating: 0x21, count: 960) + Data(repeating: 0x43, count: 1920),
                  "recorded short tail and next span preserve the measured four-second gap and every PCM byte")
            let id = UUID()
            // Adding the fixture offsets across a binary clock boundary exposes rounding.
            let writer = try SessionRecording(
                directory: root,
                metadata: ["source": "synthetic_fixture", "session_id": id.uuidString],
                started: 2.0.nextDown
            )
            writeAudio(writer); check(writer.finish(), "synthetic recorder closes")
            let (manifest, _) = try TranscriptHQDocument.json(writer.directory.appendingPathComponent("manifest.json"))
            let texts = TranscriptHQDocument.readLiveText(session: writer.directory, sessionID: id)
            check(texts.count == 3 && texts.contains(where: { $0.text == "Yes, agreed." }), "original and translated text deltas share one session folder and retain order")
            check(TranscriptHQDocument.readLiveText(session: writer.directory, sessionID: UUID()).isEmpty, "live translations cannot be shown under a foreign session")
            check((manifest["artifacts"] as? [String: String])?["live_text"] == "live-text.jsonl", "manifest indexes live translations alongside audio and workflow")
            let restored = TranscriptHQ(configuration: { throw CallError("must not launch during history discovery") }, credential: { _ in nil })
            restored.restoreHistory(in: root)
            check(restored.jobs[id]?.waitingForManual == true && restored.canProcess(id) && !restored.canRetry(id), "history restores closed recordings as ready for manual processing without launching work or claiming a failure")
            let suiteName = "local.voicelab.processing.tests." + UUID().uuidString
            let settingsDefaults = UserDefaults(suiteName: suiteName)!
            defer { settingsDefaults.removePersistentDomain(forName: suiteName) }
            let settingsFile = root.appendingPathComponent("settings/processors.json")
            try writeJSON(["schema_version": 1, "processors": ["extra.json"], "backends": ["old": ["model": "keep"]]], settingsFile)
            var storedKey = ""
            try MeetingProcessingSettings.save(backend: ["type": "api", "provider": "synthetic", "model": "fixture", "base_url": "https://example.test/v1", "credential_env": "VOICE_LAB_LLM_KEY_SYNTHETIC"], model: "", key: "synthetic-private-key", to: settingsFile, defaults: settingsDefaults, storeKey: { _, key in storedKey = key })
            let (savedSettings, savedBytes) = try TranscriptHQDocument.json(settingsFile)
            check(storedKey == "synthetic-private-key" && !String(decoding: savedBytes, as: UTF8.self).contains(storedKey), "native processing settings store secrets only through Keychain boundary")
            check(savedSettings["processors"] as? [String] == ["extra.json"] && (savedSettings["backends"] as? [String: Any])?["old"] != nil, "native settings preserve custom processors and other backends")
            check(MeetingProcessingSettings.automatic(defaults: settingsDefaults), "automatic processing remains the default until explicitly changed")
            for route in MeetingProcessingRoute.allCases {
                var draft = MeetingProcessingDraft(route: route)
                draft.model = route.isCLI ? "" : "synthetic-model"
                draft.executable = "/usr/bin/true"
                if route == .command { draft.commandJSON = "[\"/usr/bin/true\"]" }
                let backend = try draft.backend()
                try MeetingProcessingSettings.save(backend: backend, model: "", key: "", to: settingsFile, defaults: settingsDefaults, backendID: route.backendID, automatically: false)
                let decoded = MeetingProcessingDraft(backend: backend)
                let roundTripped = try decoded.backend()
                check(decoded.route == route && NSDictionary(dictionary: roundTripped).isEqual(to: backend), "route configuration round-trips without losing its arguments: " + route.rawValue)
                if route == .claude || route == .codex {
                    let argv = backend["command"] as! [String]
                    check(!argv.contains("{model}") && backend["model"] as? String == "cli-default", "subscription can use its CLI default model: " + route.rawValue)
                    draft.model = "explicit-model"
                    check((try draft.backend()["command"] as? [String])?.contains("{model}") == true, "explicit CLI model is forwarded: " + route.rawValue)
                }
            }
            let profiles = try TranscriptHQDocument.json(settingsFile).0["backends"] as! [String: Any]
            check(MeetingProcessingRoute.allCases.allSatisfy { profiles[$0.backendID] != nil } && profiles["old"] != nil, "all processing routes retain separate profiles alongside existing custom backends")
            check(!MeetingProcessingSettings.automatic(defaults: settingsDefaults), "manual mode is saved independently of provider configuration")
            let imports = try (0..<3).map { index -> ClosedCallRecording in
                let folder = root.appendingPathComponent("queue-\(index)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: folder.appendingPathComponent(FileJob.fileName))
                return ClosedCallRecording(sessionID: UUID(), directory: folder, duration: 1, complete: true)
            }
            weak var observedQueue: TranscriptHQ?
            var launches = [UUID]()
            let queue = TranscriptHQ(configuration: {
                if let active = observedQueue?.latest?.id { launches.append(active) }
                if launches.count == 1, let queue = observedQueue {
                    _ = queue.processManually(imports[1])
                    _ = queue.processManually(imports[2])
                    check(queue.queuedCount == 2 && queue.latest?.id == imports[0].sessionID, "queued imports preserve active HUD")
                    check(!queue.processManually(imports[1]), "queued file cannot start twice")
                }
                throw CallError("synthetic launch failure")
            })
            observedQueue = queue
            _ = queue.processManually(imports[0])
            check(launches == imports.map { $0.sessionID } && queue.queuedCount == 0, "file FIFO advances after failure")
            let export = imports[0]
            let exportID = export.sessionID.uuidString
            let materials = export.directory.appendingPathComponent("Материалы")
            let subtitle = materials.appendingPathComponent("captions.srt")
            let options = export.directory.appendingPathComponent(FileJob.fileName)
            let transcript = export.directory.appendingPathComponent("transcript.json")
            try writeJSON(["schema_version": 1, "session_id": exportID, "complete": true], export.directory.appendingPathComponent("manifest.json"))
            try writeJSON(["schema_version": 1, "session_id": exportID, "segments": []], transcript)
            try writeJSON(["modes": ["subtitles"]], options)
            try writeJSON(["session_id": exportID, "files": ["captions.srt"],
                           "job_sha256": TranscriptHQDocument.sha(Data(contentsOf: options)),
                           "transcript_sha256": TranscriptHQDocument.sha(Data(contentsOf: transcript))],
                          materials.appendingPathComponent(".file-modes.json"))
            try Data("subtitle".utf8).write(to: subtitle)
            let history = TranscriptHQ()
            history.restoreHistory(in: root)
            check(history.jobs[export.sessionID]?.fileDone == true, "restored media needs no meeting review")
            try Data().write(to: subtitle)
            check(!FileJob.hasResult(in: export.directory, id: export.sessionID, clean: true), "empty result is never ready")
            try FileManager.default.removeItem(at: subtitle)
            try FileManager.default.createSymbolicLink(at: subtitle, withDestinationURL: options)
            check(!FileJob.hasResult(in: export.directory, id: export.sessionID, clean: true), "linked result is never ready")
            try FileManager.default.removeItem(at: subtitle)
            check(!FileJob.hasResult(in: export.directory, id: export.sessionID, clean: true), "missing export cannot restore success")
            try writeJSON(["modes": [String]()], options)
            let markdown = materials.appendingPathComponent("Транскрипт.md")
            try Data("verified".utf8).write(to: markdown)
            try writeJSON(["session_id": exportID, "clean": true,
                           "transcript_sha256": TranscriptHQDocument.sha(Data(contentsOf: transcript)),
                           "files": ["Транскрипт.md": TranscriptHQDocument.sha(Data(contentsOf: markdown))]],
                          materials.appendingPathComponent(".exports.json"))
            check(FileJob.hasResult(in: export.directory, id: export.sessionID, clean: true), "current text export is ready")
            try Data("stale".utf8).write(to: markdown)
            check(!FileJob.hasResult(in: export.directory, id: export.sessionID, clean: true), "stale text export cannot restore success")
            var configReads = 0
            let manual = TranscriptHQ(configuration: { configReads += 1; throw CallError("synthetic manual launch") }, credential: { _ in nil }, automaticProcessing: { false })
            let manualRecording = ClosedCallRecording(sessionID: id, directory: writer.directory, duration: 6, complete: true)
            manual.submit(manualRecording, allowsCloud: true); manual.submit(manualRecording)
            check(configReads == 0 && manual.latest?.waitingForManual == true && manual.latest?.failed == false && manual.jobs.count == 1, "manual close saves a waiting job without inspecting configuration or launching processing")
            check(manual.process(id) && configReads == 1 && manual.latest?.failed == true && !manual.process(id), "explicit manual processing starts once, uses current configuration and exposes configuration failure")
            var invalid = MeetingProcessingDraft(route: .api); invalid.model = "model"; invalid.endpoint = "http://remote.example.test/v1"
            check((try? MeetingProcessingSettings.save(backend: invalid.backend(), model: "", key: "", to: settingsFile, defaults: settingsDefaults)) == nil, "settings reject an insecure remote API before saving")
            invalid = MeetingProcessingDraft(route: .command); invalid.provider = "claude"; invalid.commandJSON = "[\"/usr/bin/true\"]"
            check((try? MeetingProcessingSettings.save(backend: invalid.backend(), model: "", key: "", to: settingsFile, defaults: settingsDefaults)) == nil, "custom Claude command must retain isolated configuration")
            let bundled = try TranscriptHQConfiguration.configured(environment: ["VOICE_LAB_PYTHON": "/usr/bin/python3"], defaults: settingsDefaults)
            check(bundled.script.deletingLastPathComponent().lastPathComponent == "Transcriber", "installed app discovers its bundled backend without a scratch path")
            let tracks = manifest["tracks"] as! [[String: Any]]
            let originals = tracks.filter { ($0["id"] as? String)?.hasSuffix("original") == true }
            check(originals.count == 2 && originals.allSatisfy { $0["sample_count"] as? Int == 48_000 }, "two original WAVs contain complete PCM")
            let maps = originals.map { $0["clock_map"] as? [[String: Any]] ?? [] }
            let firstStart = maps[0].first?["session_start_ms"] as? Double ?? .nan
            let firstEnd = maps[0].first?["session_end_ms"] as? Double ?? .nan
            let secondStart = maps[0].last?["session_start_ms"] as? Double ?? .nan
            let toleranceMS = 0.001
            let gap = secondStart - firstEnd
            let clocksMatch = maps[0].count == 2 && NSArray(array: maps[0]).isEqual(to: maps[1])
                && abs(firstStart - 1_000) < toleranceMS && abs(secondStart - 5_000) < toleranceMS
                && abs(gap - 3_000) < toleranceMS
            let details = clocksMatch ? "" : " (maps: \(maps))"
            check(clocksMatch, "original clocks align and retain three-second gap" + details)
            let translation = tracks.first { $0["role"] as? String == "self_translation" }!
            check(translation["clock_status"] as? String == "unknown" && (translation["clock_map"] as? [Any])?.isEmpty == true && translation["sample_count"] as? Int == 24_000,
                  "translation PCM retained with explicitly unknown output clock")
            let missing = try SessionRecording(directory: root, metadata: ["source": "real_live_session"])
            missing.event("pcm", direction: .incoming, flow: "test", track: .incomingOriginal, pcm: Data([1, 0]))
            check(!missing.finish(), "production PCM without capture timestamp fails honestly")
            let overlap = try SessionRecording(directory: root, metadata: ["source": "real_live_session"])
            let pcm = Data(repeating: 0, count: 48_000)
            overlap.event("pcm", direction: .incoming, flow: "test", track: .incomingOriginal, pcm: pcm, pcmStartUptime: overlap.started + 1)
            overlap.event("pcm", direction: .incoming, flow: "test", track: .incomingOriginal, pcm: pcm, pcmStartUptime: overlap.started + 1.5)
            check(!overlap.finish(), "overlapping capture clocks are not silently rewritten")
            let failedManifest = try TranscriptHQDocument.json(overlap.directory.appendingPathComponent("manifest.json")).0
            let failedTimeline = try String(contentsOf: overlap.directory.appendingPathComponent("timeline.jsonl"), encoding: .utf8)
            check((failedManifest["recording_error"] as? String)?.contains("incoming-original") == true && failedTimeline.contains("recording_failed"),
                  "recording failure retains its reason in manifest and timeline")
            // Eight minutes of a slightly faster hardware clock, callback jitter
            // and a real capture gap. The old forward clamp accumulated >1 ms
            // and stopped otherwise valid recordings after a few minutes.
            let drifting = try SessionRecording(directory: root, metadata: ["source": "real_live_session"])
            let driftingPCM = Data(repeating: 0x21, count: 144_000)
            let driftingStarts: [Double] = (0..<160).map { index in
                let elapsed = Double(index) * 3_000.0 * (1.0 - 0.000007)
                let jitter: Double = index.isMultiple(of: 2) ? 0.25 : -0.25
                let gap: Double = index >= 80 ? 5_000.0 : 0.0
                return 1_000.0 + elapsed + jitter + gap
            }
            for begin in driftingStarts {
                drifting.event("pcm", direction: .outgoing, flow: "test", track: .outgoingOriginal,
                               pcm: driftingPCM, pcmStartUptime: drifting.started + begin / 1_000)
            }
            check(drifting.finish(), "small hardware-clock drift does not accumulate into a recording failure")
            let driftManifest = try TranscriptHQDocument.json(drifting.directory.appendingPathComponent("manifest.json")).0
            let driftTrack = (driftManifest["tracks"] as! [[String: Any]])[0]
            let driftMap = driftTrack["clock_map"] as! [[String: Any]]
            let driftBytes = try Data(contentsOf: drifting.directory.appendingPathComponent("outgoing-original.wav"))
            check(driftTrack["sample_count"] as? Int == 160 * 72_000 && driftBytes.count == 44 + 160 * driftingPCM.count
                  && driftBytes.dropFirst(44).allSatisfy { $0 == 0x21 }, "clock rounding preserves every original PCM byte")
            check(driftMap.count == driftingStarts.count && driftMap.enumerated().allSatisfy { index, span in
                abs((span["session_start_ms"] as! Double) - driftingStarts[index]) < 0.00001
                    && abs((span["session_end_ms"] as! Double) - (span["session_start_ms"] as! Double) - 3_000) <= 1
                    && (index == 0 || (span["session_start_ms"] as! Double) >= (driftMap[index - 1]["session_end_ms"] as! Double))
            }, "clock spans retain measured starts without overlap or more than one millisecond of tail rounding")
            check((driftMap[80]["session_start_ms"] as! Double) - (driftMap[79]["session_end_ms"] as! Double) > 4_999,
                  "hardware drift correction does not flatten a real capture gap")
            let disconnected = try SessionRecording(directory: root, metadata: ["source": "real_live_session"])
            let disconnectReason = "Запись прервана: физический микрофон отключён."
            disconnected.onError = { _ in SelfTests.assert(false, "capture failure must not re-enter the pause callback") }
            disconnected.noteCaptureFailure(disconnectReason)
            disconnected.noteCaptureFailure("later failure must not replace the original cause")
            check(!disconnected.finish(captureFailed: true), "capture disconnect finalizes as partial")
            let disconnectManifest = try TranscriptHQDocument.json(disconnected.directory.appendingPathComponent("manifest.json")).0
            let disconnectTimeline = try String(contentsOf: disconnected.directory.appendingPathComponent("timeline.jsonl"), encoding: .utf8)
            check(disconnectManifest["recording_error"] as? String == disconnectReason && disconnectTimeline.components(separatedBy: "recording_failed").count == 2,
                  "capture disconnect persists the first cause exactly once without callback recursion")
            var progress: [String: Any] = ["event": "voicelab_progress", "session_id": id.uuidString, "stage": "processor:clean", "status": "running", "progress": 0.8]
            check(TranscriptHQProgress.parse(try JSONSerialization.data(withJSONObject: progress), sessionID: id)?.fraction == 0.8, "full-chain progress parses")
            progress["progress"] = 1.0
            check(TranscriptHQProgress.parse(try JSONSerialization.data(withJSONObject: progress), sessionID: id) == nil, "nonterminal 100 percent is rejected")
            progress["stage"] = "complete"; progress["status"] = "complete"
            check(TranscriptHQProgress.parse(try JSONSerialization.data(withJSONObject: progress), sessionID: UUID()) == nil, "another session cannot alter progress")
            let configURL = root.appendingPathComponent("config.json")
            try writeJSON(["default_backend": "api", "backends": ["api": ["type": "api", "provider": "openai", "credential_env": "VOICE_LAB_LLM_KEY_OPENAI"]]], configURL)
            let config = TranscriptHQConfiguration(python: URL(fileURLWithPath: "/usr/bin/python3"), script: root.appendingPathComponent("mt-work/transcribe.py"), processors: configURL)
            var nativeConfig = config
            nativeConfig.processors = nil
            nativeConfig.stt = STTConfiguration(connectionID: UUID(), adapter: .appleSpeech, locale: "ru-RU", incomingLocale: "en-US")
            let nativeEnvironment = try nativeConfig.childEnvironment(allowsCloud: false, inherited: ["UNRELATED_KEY": "do-not-pass"], credential: { _ in nil })
            check(nativeEnvironment["METAXY_STT_CONFIG"] != nil && nativeEnvironment["UNRELATED_KEY"] == nil, "native STT is available without cloud consent and unrelated credentials")
            check(nativeEnvironment["METAXY_DIARIZATION_CONFIG"]?.contains("sherpaONNX") == true, "shared diarization reaches Python with native STT")
            let callConfig = nativeConfig.forCall()
            check(callConfig.stt?.adapter == .whisperCLI && callConfig.stt?.locale == "auto" && callConfig.stt?.incomingLocale == "auto",
                  "call Whisper detects both original languages independently of directional locales")
            check(callConfig.diarization.adapter == nativeConfig.diarization.adapter && !callConfig.reconcile, "call retains selected diarization adapter and disables text reconciliation")
            let frozenNative = try nativeConfig.frozen().0
            nativeConfig.stt?.locale = "de-DE"
            nativeConfig.diarization.adapter = "disabled"
            check(frozenNative.diarization.adapter == "sherpaONNX", "operation retains selected diarization model")
            check(frozenNative.stt?.locale == "ru-RU", "STT snapshot survives settings changes during processing")
            nativeConfig.stt = STTConfiguration(connectionID: UUID(), adapter: .openAITranscription, endpoint: "https://example.test/v1", model: "fixture", keychainReference: "connection_fixture", cloudAllowed: true)
            check((try? nativeConfig.childEnvironment(allowsCloud: false, credential: { _ in "fixture-key" })) == nil, "remote STT also requires recording analysis consent")
            let remoteSTT = try nativeConfig.childEnvironment(allowsCloud: true, credential: { $0 == "connection_fixture" ? "fixture-key" : nil })
            check(remoteSTT["METAXY_STT_KEY"] == "fixture-key" && !(remoteSTT["METAXY_STT_CONFIG"] ?? "").contains("fixture-key"), "STT uses selected Keychain slot without secret serialization")
            let environment = try config.childEnvironment(allowsCloud: true, inherited: ["PATH": "/usr/bin", "OPENAI_API_KEY": "inherited-secret", "VOICE_LAB_LLM_KEY_OTHER": "secret"], credential: { _ in "synthetic-secret" })
            check(environment["VOICE_LAB_LLM_KEY_OPENAI"] == "synthetic-secret" && environment["OPENAI_API_KEY"] == nil && environment["VOICE_LAB_LLM_KEY_OTHER"] == nil && !config.arguments(session: writer.directory).joined().contains("synthetic-secret"), "credentials are child-only, never argv or inherited keys")
            check((try? config.childEnvironment(allowsCloud: false, credential: { _ in "secret" })) == nil, "recording permission cannot authorize cloud analysis")
            let callEnvironment = try config.forCall().childEnvironment(allowsCloud: false, credential: { _ in "must-not-use" })
            check(callEnvironment["METAXY_CALL_LEARNING"] == "0" && callEnvironment["VOICE_LAB_LLM_KEY_OPENAI"] == nil, "optional call learning without cloud consent cannot block local ASR or receive a key")
            for backend: [String: Any] in [
                ["type": "subscription", "provider": "synthetic", "command": ["synthetic"]],
                ["type": "local", "base_url": "https://remote.example.test"],
            ] {
                try writeJSON(["default_backend": "selected", "backends": ["selected": backend]], configURL)
                check((try? config.childEnvironment(allowsCloud: false, credential: { _ in nil })) == nil, "subscription or remote local backend cannot bypass separate analysis consent")
            }
            try writeJSON(["default_backend": "selected", "backends": ["selected": ["type": "local", "base_url": "http://127.0.0.1:11434"]]], configURL)
            check((try? config.childEnvironment(allowsCloud: false, credential: { _ in nil })) != nil, "explicit loopback local processing remains available without external analysis consent")
            let external = root.appendingPathComponent("external.json")
            try writeJSON(["id": "external", "trigger": "auto", "command": ["synthetic-command"]], external)
            try writeJSON(["backends": [:], "processors": ["external.json"]], configURL)
            check((try? config.childEnvironment(allowsCloud: false, credential: { _ in nil })) == nil, "external processor command cannot bypass analysis consent")
            let localBackend: [String: Any] = ["type": "local", "base_url": "http://localhost:11434"]
            let cloudBackend: [String: Any] = ["type": "api", "provider": "openai", "credential_env": "VOICE_LAB_LLM_KEY_OPENAI"]
            try writeJSON(["id": "external", "trigger": "manual", "command": ["synthetic-command"]], external)
            try writeJSON(["default_backend": "local", "backends": ["local": localBackend, "unused": cloudBackend], "processors": ["external.json"]], configURL)
            var requestedKeys: [String] = []
            let localEnvironment = try config.childEnvironment(allowsCloud: false, credential: { requestedKeys.append($0); return "must-not-be-read" })
            check(requestedKeys.isEmpty && localEnvironment["VOICE_LAB_LLM_KEY_OPENAI"] == nil, "unused cloud backend and manual command do not block local processing or receive keys")
            try writeJSON(["id": "external", "trigger": "auto", "backend": "unused"], external)
            check((try? config.childEnvironment(allowsCloud: false, credential: { _ in nil })) == nil, "automatic named external backend is consent gated")
            try writeJSON(["id": "external", "trigger": "auto", "backend": ["type": "local", "base_url": "https://remote.example.test"]], external)
            check((try? config.childEnvironment(allowsCloud: false, credential: { _ in nil })) == nil, "automatic inline remote backend is consent gated")
            let segment: [String: Any] = ["id": "one", "start_ms": 1_250, "end_ms": 1_750, "speaker_id": "self", "track": "outgoing-original", "text_raw": "исходная реплика", "text": "исходная реплика", "timing_spans": [["start_ms": 1_250, "end_ms": 1_750]]]
            let speakers: [[String: Any]] = [["id": "self", "name": "Я", "source": "track"]]
            let raw: [String: Any] = ["schema_version": 1, "session_id": id.uuidString, "segments": [segment], "speakers": speakers]
            try writeJSON(raw, writer.directory.appendingPathComponent("transcript.json"))
            let coreHistory = TranscriptHQ(configuration: { throw CallError("history must not run models") }, credential: { _ in nil })
            coreHistory.restoreHistory(in: root)
            check(coreHistory.jobs[id]?.complete == true && coreHistory.jobs[id]?.rawAvailable == true,
                  "core transcript is ready in history before optional clean or review")
            let hash = TranscriptHQDocument.sha(try Data(contentsOf: writer.directory.appendingPathComponent("transcript.json")))
            // Legacy imported-file derived versions retain their separate coverage.
            try writeJSON([:], writer.directory.appendingPathComponent(FileJob.fileName))
            let failureStatus = writer.directory.appendingPathComponent("processors/clean/status.json")
            for (code, reason) in [("backend_not_configured", "Модель разбора не настроена"), ("unavailable", "Модель разбора недоступна"), ("timeout", "Модель разбора не ответила")] {
                try writeJSON(["schema_version": 1, "session_id": id.uuidString, "processor_id": "clean", "status": "error", "transcript_version": hash, "error": ["code": code, "message": "must-not-echo-provider-output"]], failureStatus)
                check(TranscriptHQDocument.failureReason(session: writer.directory, sessionID: id) == reason, "durable partial failure preserves short reason: " + code)
            }
            try writeJSON(["schema_version": 1, "session_id": UUID().uuidString, "processor_id": "clean", "status": "error", "transcript_version": hash, "error": ["code": "unavailable"]], failureStatus)
            check(TranscriptHQDocument.failureReason(session: writer.directory, sessionID: id) != "Модель разбора недоступна", "another session status cannot supply a failure reason")
            var cleanSegment = segment; cleanSegment["text"] = "Исходная реплика."
            func cleanOutput(_ segment: [String: Any], run: String = "run-1") throws {
                let base = writer.directory.appendingPathComponent("processors/clean")
                let output = base.appendingPathComponent("run-1/clean.json")
                try writeJSON(["schema_version": 1, "session_id": id.uuidString, "segments": [segment], "speakers": speakers], output)
                try writeJSON(["schema_version": 1, "session_id": id.uuidString, "processor_id": "clean", "status": "complete", "run_id": run, "transcript_version": hash, "output_sha256": ["clean.json": TranscriptHQDocument.sha(try Data(contentsOf: output))]], base.appendingPathComponent("status.json"))
            }
            try cleanOutput(cleanSegment)
            let valid = TranscriptHQDocument.read(session: writer.directory, sessionID: id)
            check(valid.cleanAvailable && valid.segments[0].raw != valid.segments[0].clean, "verified clean and original remain independently available")
            try FileManager.default.removeItem(at: writer.directory.appendingPathComponent(FileJob.fileName))
            let callDocument = TranscriptHQDocument.read(session: writer.directory, sessionID: id)
            check(!callDocument.cleanAvailable && !callDocument.reconciled && callDocument.segments[0].clean == callDocument.segments[0].raw,
                  "call history ignores legacy cleaned text and retains original ASR")
            try writeJSON([:], writer.directory.appendingPathComponent(FileJob.fileName))
            cleanSegment["start_ms"] = 9_000; try cleanOutput(cleanSegment)
            check(!TranscriptHQDocument.read(session: writer.directory, sessionID: id).cleanAvailable, "clean timing tampering falls back to raw despite matching output hash")
            try cleanOutput(segment, run: "../outside")
            check(!TranscriptHQDocument.read(session: writer.directory, sessionID: id).cleanAvailable, "processor path traversal is rejected")
            // Reconcile -> clean chain: clean must be derived from the version shown.
            try? FileManager.default.removeItem(at: writer.directory.appendingPathComponent("processors"))
            let peerSegment: [String: Any] = ["id": "two", "start_ms": 2_000, "end_ms": 3_000, "speaker_id": "peer", "track": "incoming-original", "text_raw": "спорная реплика", "text": "спорная реплика",
                                              "speaker_attribution": ["method": "ambiguous", "reason": "overlap", "candidates": [["speaker_id": "peer-cluster-1", "seconds": 1], ["speaker_id": "peer-cluster-2", "seconds": 0.8]]]]
            let chainSpeakers: [[String: Any]] = speakers + [["id": "peer", "name": "Собеседник", "source": "track"], ["id": "peer-cluster-1", "label": "Собеседник 1", "source": "cluster"], ["id": "peer-cluster-2", "label": "Собеседник 2", "source": "cluster"]]
            try writeJSON(["schema_version": 1, "session_id": id.uuidString, "segments": [segment, peerSegment], "speakers": chainSpeakers,
                           "provenance": ["diarization": ["incoming-original": ["status": "complete"], "outgoing-original": ["status": "not_applicable"]]]], writer.directory.appendingPathComponent("transcript.json"))
            let chainHash = TranscriptHQDocument.sha(try Data(contentsOf: writer.directory.appendingPathComponent("transcript.json")))
            func processorOutput(_ name: String, _ value: [String: Any], extra: [String: Any] = [:], status: String = "complete") throws -> String {
                let base = writer.directory.appendingPathComponent("processors/" + name)
                let output = base.appendingPathComponent("run-1/" + name + ".json")
                try writeJSON(value, output)
                let digest = TranscriptHQDocument.sha(try Data(contentsOf: output))
                try writeJSON(["schema_version": 1, "session_id": id.uuidString, "processor_id": name, "status": status, "run_id": "run-1", "transcript_version": chainHash,
                               "output_sha256": [name + ".json": digest]].merging(extra) { _, new in new }, base.appendingPathComponent("status.json"))
                return digest
            }
            var reconciledPeer = peerSegment; reconciledPeer["speaker_id"] = "peer-cluster-2"; reconciledPeer["source_ids"] = ["two"]
            reconciledPeer["speaker_attribution"] = ["method": "llm_reconciled", "evidence": "text_only"]
            var reconciledOwn = segment; reconciledOwn["source_ids"] = ["one"]
            let derived: [String: Any] = ["schema_version": 1, "session_id": id.uuidString, "segments": [reconciledOwn, reconciledPeer], "speakers": chainSpeakers,
                                          "unresolved": [], "llm": ["status": "complete"]]
            let reconcileHash = try processorOutput("reconcile", derived)
            var cleanOwn = reconciledOwn, cleanPeer = reconciledPeer
            cleanOwn["text"] = "Исходная реплика."; cleanPeer["text"] = "Спорная реплика."
            let cleanValue: [String: Any] = ["schema_version": 1, "session_id": id.uuidString, "segments": [cleanOwn, cleanPeer], "speakers": chainSpeakers]
            _ = try processorOutput("clean", cleanValue, extra: ["base": ["processor": "reconcile", "file": "reconcile.json", "run_id": "run-1", "sha256": reconcileHash]])
            var chain = TranscriptHQDocument.read(session: writer.directory, sessionID: id)
            check(chain.reconciled && chain.cleanAvailable && chain.segments[1].speaker == "Собеседник 2" && chain.segments[1].clean == "Спорная реплика." && chain.segments[1].raw == "спорная реплика" && chain.warning.isEmpty,
                  "verified reconcile and its clean are shown with the corrected speaker and original text alongside")
            _ = try processorOutput("clean", cleanValue, extra: ["base": ["processor": "reconcile", "file": "reconcile.json", "run_id": "run-1", "sha256": String(repeating: "0", count: 64)]])
            check(!TranscriptHQDocument.read(session: writer.directory, sessionID: id).cleanAvailable, "clean derived from another reconcile version is not shown")
            var orphan = derived; orphan["segments"] = [reconciledPeer]
            _ = try processorOutput("reconcile", orphan)
            var rawClean = cleanValue; rawClean["segments"] = [cleanOwn.filter { $0.key != "source_ids" }, cleanPeer.merging(["speaker_id": "peer", "speaker_attribution": peerSegment["speaker_attribution"]!]) { _, new in new }.filter { $0.key != "source_ids" }]
            _ = try processorOutput("clean", rawClean, extra: ["base": ["processor": "reconcile", "file": "reconcile.json", "status": "unavailable", "fallback": "transcript", "code": "dependency_not_complete"]])
            chain = TranscriptHQDocument.read(session: writer.directory, sessionID: id)
            check(!chain.reconciled && chain.cleanAvailable && chain.segments.count == 2 && chain.segments[1].speaker == "Собеседник", "reconcile that loses a source segment is ignored; clean on raw fallback stays valid")
            try writeJSON(["schema_version": 1, "session_id": id.uuidString, "processor_id": "reconcile", "status": "error", "run_id": "run-2", "transcript_version": chainHash, "output_sha256": [:], "error": ["code": "timeout", "message": "must-not-echo"]],
                          writer.directory.appendingPathComponent("processors/reconcile/status.json"))
            chain = TranscriptHQDocument.read(session: writer.directory, sessionID: id)
            check(chain.cleanAvailable && chain.warning.contains("сверка спорных мест не выполнена") && chain.warning.contains("не ответила") && !chain.warning.contains("must-not-echo"),
                  "reconcile timeout leaves a usable result and a short retryable warning")
            var failedRaw = try TranscriptHQDocument.json(writer.directory.appendingPathComponent("transcript.json")).0
            failedRaw["provenance"] = ["diarization": ["incoming-original": ["status": "models_missing"]]]
            try writeJSON(failedRaw, writer.directory.appendingPathComponent("transcript.json"))
            check(TranscriptHQDocument.read(session: writer.directory, sessionID: id).warning.contains("модели разделения голосов не найдены"), "missing diarization models are reported, not shown as one speaker")
            try? FileManager.default.removeItem(at: writer.directory.appendingPathComponent("processors"))
            for (stage, message) in [("diarize:incoming-original", "Разделяем голоса"), ("processor:reconcile", "Сверяем голоса и спорные слова"), ("align", "Сопоставляем текст и голоса")] {
                check(TranscriptHQProgress(stage: stage, status: "running", fraction: 0.5).message == message, "progress names the stage: " + stage)
            }
            var diarized = config; diarized.processors = nil; diarized.diarization.adapter = "disabled"; diarized.reconcile = false
            let diarizedEnvironment = try diarized.childEnvironment(allowsCloud: false, credential: { _ in nil })
            check(diarizedEnvironment["METAXY_DIARIZATION_CONFIG"]?.contains("disabled") == true && diarizedEnvironment["METAXY_RECONCILE"] == "0", "diarization and reconcile settings reach the child process")
            diarized.diarization.adapter = "magic"
            check((try? diarized.childEnvironment(allowsCloud: false, credential: { _ in nil })) == nil, "unknown diarization adapter is rejected before launch")
            check((try? MeetingDiarization.configuration(mode: .command, commandJSON: "[\"relative\", \"{audio_file}\"]")) == nil
                  && (try? MeetingDiarization.configuration(mode: .command, commandJSON: "[\"/usr/bin/true\"]")) == nil
                  && (try? MeetingDiarization.configuration(mode: .command, commandJSON: "[\"/usr/bin/true\", \"{audio_file}\"]"))?.contains("\"adapter\":\"command\"") == true,
                  "own diarization program needs an absolute path and {audio_file}")
            let diarizationDefaults = UserDefaults(suiteName: suiteName + ".diarization")!
            defer { diarizationDefaults.removePersistentDomain(forName: suiteName + ".diarization") }
            check(MeetingDiarization.stored(diarizationDefaults) == .bundled && MeetingDiarization.reconcile(diarizationDefaults), "bundled diarization and LLM reconcile are on by default")
            diarizationDefaults.set("off", forKey: MeetingDiarization.modeKey); diarizationDefaults.set(false, forKey: MeetingDiarization.reconcileKey)
            let configuredOff = try TranscriptHQConfiguration.configured(environment: ["VOICE_LAB_PYTHON": "/usr/bin/python3"], defaults: diarizationDefaults)
            check(configuredOff.diarization.adapter == "disabled" && !configuredOff.reconcile, "saved settings are frozen into the processing configuration")
            let first = ClosedCallRecording(sessionID: UUID(), directory: root, duration: 2, complete: false)
            let second = ClosedCallRecording(sessionID: UUID(), directory: root, duration: 2, complete: false)
            let hq = TranscriptHQ(configuration: { throw CallError("synthetic-unconfigured") }, credential: { _ in nil })
            hq.submit(first); hq.submit(second); hq.submit(first)
            check(hq.jobs.count == 2 && hq.latestID == second.sessionID && hq.latest?.failed == true && hq.latest?.fraction == 0,
                  "duplicate/older closures cannot hijack latest job or claim success")
            check(hq.latest?.title == "Транскрипт не готов" && !hq.retry(second.sessionID), "incomplete recording has no false raw-ready label or unsafe retry")
        } catch { check(false, error.localizedDescription) }
    }

    static func ringThroughput() {
        func check(_ value: Bool, _ message: String) { SelfTests.assert(value, "tap pump: " + message) }
        let rate = 48_000.0, frames = 256, gap = 0.000003
        let interval = Double(frames) / rate + gap
        let ring = TapRing(capacity: 96_000)
        func write(_ ring: TapRing, at stamp: Double?) {
            [Float](repeating: 0.1, count: frames).withUnsafeBufferPointer { pcm in
                var buffer = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: UnsafeMutableRawPointer(mutating: pcm.baseAddress)))
                let format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
                withUnsafePointer(to: &buffer) { ring.write($0, format: format, capturedAt: stamp) }
            }
        }
        var produced = 0, consumed = 0, peakBacklog = 0, preserved = true
        for pump in 1...500 { // Ten seconds, well beyond the old 0.68 s failure.
            while Double(produced + 1) * interval <= Double(pump) * 0.02 {
                write(ring, at: 10 + Double(produced) * interval); produced += 1
            }
            peakBacklog = max(peakBacklog, ring.backlogFrames)
            for span in ring.drainTimedSpans(Int(rate / 5), sampleRate: rate) {
                preserved = preserved && span.samples.count == frames && abs((span.capturedAt ?? 0) - (10 + Double(consumed) * interval)) < 1e-9
                consumed += 1
            }
        }
        check(produced == consumed && ring.backlogFrames == 0 && peakBacklog <= 1_024 && !ring.overflowed.load(ordering: .acquiring), "256-frame callbacks with 3 µs gaps sustain 48 kHz at a 20 ms pump without overflow")
        check(preserved, "each micro-gap and span timestamp is retained without smoothing")
        for index in 0..<6 { write(ring, at: 30 + Double(index) * interval) }
        let limited = ring.drainTimedSpans(1_000, sampleRate: rate)
        check(limited.map { $0.samples.count } == [256, 256, 256, 232] && ring.backlogFrames == 536, "multiple spans share one total pump cap")
        let rest = ring.drainTimedSpans(1_000, sampleRate: rate)
        check(rest.map { $0.samples.count } == [24, 256, 256] && abs((rest.first?.capturedAt ?? 0) - (30 + 3 * interval + 232 / rate)) < 1e-9, "budget split resumes at the exact remaining sample time")
        write(ring, at: nil); write(ring, at: 40)
        let mixed = ring.drainTimedSpans(1_000, sampleRate: rate)
        check(mixed.count == 2 && mixed[0].capturedAt == nil && mixed[1].capturedAt == 40, "unknown and known spans stay separate within the same pump")
        write(ring, at: 41)
        check(ring.drainTimedSpans(0, sampleRate: rate).isEmpty && ring.drainTimedSpans(-1, sampleRate: rate).isEmpty && ring.backlogFrames == 256, "nonpositive budget consumes nothing")
    }

    /// Exercises the real captured legacy policy and stop→HQ boundary. Only
    /// fake sources/inputs and a marker-writing local CLI are used, never HAL.
    static func consentSmoke(directory: URL, python: URL) async throws -> [String] {
        let configFile = directory.appendingPathComponent("config.json")
        let script = directory.appendingPathComponent("mt-work/transcribe.py")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("import pathlib,sys\np=pathlib.Path(sys.argv[2])/'invocations.txt'\np.write_text(p.read_text()+'x' if p.exists() else 'x')\nsys.exit(2)\n".utf8).write(to: script)
        let external = directory.appendingPathComponent("external.json")
        try writeJSON(["id": "external", "trigger": "auto", "command": ["synthetic-never-executed"]], external)
        let local: [String: Any] = ["type": "local", "base_url": "http://127.0.0.1:11434"]
        let kinds: [(String, [String: Any])] = [
            ("api", ["type": "api", "provider": "openai", "credential_env": "VOICE_LAB_LLM_KEY_OPENAI"]),
            ("subscription", ["type": "subscription", "provider": "synthetic", "command": ["synthetic-never-executed"]]),
            ("remote-local", ["type": "local", "base_url": "https://remote.example.test"]),
            ("command", local), ("loopback", local)
        ]
        var results: [[String: Any]] = []
        for unified in [false, true] {
            for (kind, backend) in kinds {
                let name = kind + (unified ? "-unified" : "-legacy")
                let suite = "local.voicelab.qa.hq.consent." + UUID().uuidString
                let defaults = UserDefaults(suiteName: suite)!
                defer { defaults.removePersistentDomain(forName: suite) }
                defaults.set(NotebookReviewPolicy.automatic.rawValue, forKey: NotebookReviewPolicy.storageKey)
                try writeJSON(["default_backend": "selected", "backends": ["selected": backend], "processors": kind == "command" ? ["external.json"] : []], configFile)
                let config = TranscriptHQConfiguration(python: python, script: script, processors: configFile)
                let processing = TranscriptHQ(configuration: { config }, credential: { _ in nil }, currentConsent: { defaults.bool(forKey: Interpreter.automaticConsentKey) }, automaticProcessing: { true })
                let source = Source(id: 8188, name: "Synthetic consent", bundle: "qa.synthetic.hq.consent")
                let mic = Device(id: 405, uid: "qa-hq-mic", name: "Synthetic mic", input: 1, output: 0, transport: 0)
                let speaker = Device(id: 406, uid: "qa-hq-speaker", name: "Synthetic speaker", input: 0, output: 2, transport: 0)
                var routing = CallRoutingDependencies()
                routing.presence = { _ in .present }; routing.listSources = { [source] }; routing.devices = { [mic, speaker] }
                routing.makeRecordingInputs = { HQFixtureInputs() }
                routing.makeRecorder = { metadata in
                    var values = metadata; values["source"] = "synthetic_fixture"
                    return try SessionRecording(directory: directory.appendingPathComponent(name), metadata: values)
                }
                let review = NotebookReview(archive: directory.appendingPathComponent("legacy.json"), sessionRoot: directory)
                let vm = Interpreter(notebookReview: review, routing: routing, defaults: defaults, transcriptHQ: processing)
                vm.sources = [source]; vm.autoSource = false; vm.sourceID = source.id
                vm.devices = [mic, speaker]; vm.micUID = mic.uid; vm.speakerUID = speaker.uid
                vm.duplex = false; vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
                vm.recordConsent = true; vm.consent = true
                if unified { vm.acceptAutomaticCallConsent() }
                vm.startReadySession()
                guard vm.active, vm.isRecording, vm.reviewConsentDescription == NotebookReviewPolicy.automatic.consentDescription else { throw CallError("Legacy policy capture failed: " + name) }
                vm.stop(); await vm.waitForShutdownWrites()
                for _ in 0..<200 {
                    if processing.latest?.failed == true { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                guard let closed = vm.lastClosedRecording, let job = processing.latest, job.failed else { throw CallError("Consent probe did not terminate: " + name) }
                let marker = closed.directory.appendingPathComponent("invocations.txt")
                let shouldRun = true // Local call ASR survives missing optional LLM consent.
                guard FileManager.default.fileExists(atPath: marker.path) == shouldRun,
                      shouldRun || job.message.contains("Нет согласия") else { throw CallError("Consent boundary failed: " + name) }
                if kind == "loopback" && !unified {
                    guard processing.retry(closed.sessionID), !processing.retry(closed.sessionID) else { throw CallError("Local-only retry was blocked or duplicated.") }
                    for _ in 0..<200 {
                        if processing.latest?.failed == true { break }
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    guard (try String(contentsOf: marker, encoding: .utf8)) == "xx" else { throw CallError("Local retry requires external consent.") }
                }
                results.append(["case": name, "child_started": shouldRun, "session_id": closed.sessionID.uuidString, "status": "passed"])
            }
        }
        try writeJSON(results, directory.appendingPathComponent("consent-evidence.json"))
        return ["Local call ASR starts with every saved optional backend, including without external consent", "Optional backend consent is checked independently; local-only retry remains permitted"]
    }

    static func consentRaceSmoke(directory: URL, python: URL) async throws -> [String] {
        let script = directory.appendingPathComponent("mt-work/transcribe.py")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("import pathlib,sys\np=pathlib.Path(sys.argv[2])/'invocations.txt'\np.write_text(p.read_text()+'x' if p.exists() else 'x')\nsys.exit(2)\n".utf8).write(to: script)
        var results: [[String: Any]] = []
        for name in ["delayed-remote-revoke", "delayed-loopback-revoke", "initial-denied-new-grant", "initial-denied-grant-during-finish", "app-quit-restricted"] {
            let initialGrant = !name.hasPrefix("initial-denied")
            let local = name == "delayed-loopback-revoke"
            let quit = name == "app-quit-restricted"
            let suite = "local.voicelab.qa.hq.race." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let configFile = directory.appendingPathComponent(name + ".json")
            try writeJSON(["default_backend": "selected", "processors": [], "backends": ["selected": ["type": "local", "base_url": local ? "http://127.0.0.1:11434" : "https://remote.example.test"]]], configFile)
            let config = TranscriptHQConfiguration(python: python, script: script, processors: configFile)
            let processing = TranscriptHQ(configuration: { config }, credential: { _ in nil }, currentConsent: { defaults.bool(forKey: Interpreter.automaticConsentKey) }, automaticProcessing: { true })
            let source = Source(id: 8288, name: "Synthetic delayed finish", bundle: "qa.synthetic.hq.delayed")
            let mic = Device(id: 405, uid: "qa-hq-mic", name: "Synthetic mic", input: 1, output: 0, transport: 0)
            let speaker = Device(id: 406, uid: "qa-hq-speaker", name: "Synthetic speaker", input: 0, output: 2, transport: 0)
            let gate = HQFinalizationGate()
            var routing = CallRoutingDependencies()
            routing.presence = { _ in .present }; routing.listSources = { [source] }; routing.devices = { [mic, speaker] }
            routing.makeRecordingInputs = { HQFixtureInputs() }
            routing.makeRecorder = { metadata in
                var values = metadata; values["source"] = "synthetic_fixture"
                return try SessionRecording(directory: directory.appendingPathComponent(name), metadata: values)
            }
            let review = NotebookReview(archive: directory.appendingPathComponent("legacy.json"), sessionRoot: directory)
            let vm = Interpreter(notebookReview: review, routing: routing, defaults: defaults, transcriptHQ: processing,
                                 recordingFinalizer: { writer, failed in await gate.finish(writer, captureFailed: failed) })
            vm.sources = [source]; vm.autoSource = false; vm.sourceID = source.id
            vm.devices = [mic, speaker]; vm.micUID = mic.uid; vm.speakerUID = speaker.uid
            vm.duplex = false; vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
            vm.recordConsent = true; vm.consent = true
            if initialGrant { vm.acceptAutomaticCallConsent() }
            vm.startReadySession()
            guard vm.active, vm.isRecording else { throw CallError("Delayed fixture did not start: " + name) }
            vm.stop(cause: quit ? .appQuit : .manual)
            for _ in 0..<200 {
                if await gate.entered { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard await gate.entered, vm.lastClosedRecording == nil, processing.jobs.isEmpty else {
                await gate.release(); throw CallError("Finalization was not held before HQ submission: " + name)
            }
            if name.hasPrefix("delayed-") { defaults.set(false, forKey: Interpreter.automaticConsentKey) }
            if name == "initial-denied-grant-during-finish" { defaults.set(true, forKey: Interpreter.automaticConsentKey) }
            await gate.release()
            for _ in 0..<200 {
                if processing.latest?.failed == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard let closed = vm.lastClosedRecording, closed.complete, let job = processing.latest, job.failed else { throw CallError("Delayed recording did not close: " + name) }
            let marker = closed.directory.appendingPathComponent("invocations.txt")
            let firstCount = (try? String(contentsOf: marker, encoding: .utf8).count) ?? 0
            guard firstCount == 1 else { throw CallError("Optional consent blocked local call ASR: " + name) }
            let files = try FileManager.default.contentsOfDirectory(at: closed.directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "wav" || $0.lastPathComponent == "manifest.json" }
            let hashes = try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, TranscriptHQDocument.sha(try Data(contentsOf: $0))) })
            guard files.filter({ $0.pathExtension == "wav" }).count == 3,
                  files.filter({ $0.lastPathComponent.hasSuffix("original.wav") }).allSatisfy({ (try? Data(contentsOf: $0).count) == 96_044 }) else { throw CallError("Delayed finish lost WAV data: " + name) }
            defaults.set(true, forKey: Interpreter.automaticConsentKey)
            guard processing.retry(closed.sessionID) else { throw CallError("Explicit retry unavailable: " + name) }
            for _ in 0..<200 {
                if processing.latest?.failed == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let retryCount = (try? String(contentsOf: marker, encoding: .utf8).count) ?? 0
            let expected = firstCount + 1
            guard processing.latest?.failed == true, retryCount == expected,
                  try files.allSatisfy({ hashes[$0.lastPathComponent] == TranscriptHQDocument.sha(try Data(contentsOf: $0)) }) else { throw CallError("Explicit grant/restriction retry or WAV safety failed: " + name) }
            results.append(["case": name, "session_id": closed.sessionID.uuidString, "first_invocations": firstCount,
                            "retry_invocations": retryCount, "hashes_before": hashes,
                            "hashes_after": try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, TranscriptHQDocument.sha(try Data(contentsOf: $0))) }), "status": "passed"])
        }
        try writeJSON(results, directory.appendingPathComponent("consent-races-evidence.json"))
        return ["Delayed recording finish keeps local ASR available after optional processing consent is revoked",
                "Explicit retry preserves WAV hashes and does not override optional external-processing restrictions"]
    }

    static func screenshot(_ window: NSWindow, name: String, directory: URL) async throws {
        let file = directory.appendingPathComponent(name + ".png"), number = window.windowNumber
        let code = await Task.detached { () -> Int32 in
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(number), file.path]
            do { try process.run(); process.waitUntilExit(); return process.terminationStatus } catch { return -1 }
        }.value
        guard code == 0, NSImage(contentsOf: file) != nil else { throw CallError("Снимок окна недоступен.") }
    }
    static func pressButton(_ name: String, in window: NSWindow) async -> Bool {
        var queue: [AnyObject] = [window], seen = Set<ObjectIdentifier>()
        while let entry = queue.popLast() {
            guard seen.insert(ObjectIdentifier(entry)).inserted else { continue }
            if let control = entry as? NSSegmentedControl, control.isEnabled {
                for index in 0..<control.segmentCount where control.label(forSegment: index) == name {
                    guard control.isEnabled(forSegment: index) else { continue }
                    control.selectedSegment = index
                    if control.sendAction(control.action, to: control.target) { return true }
                }
            }
            if let view = entry as? NSView { queue.append(contentsOf: view.subviews) }
            if let window = entry as? NSWindow, let content = window.contentView { queue.append(content) }
        }
        // SwiftUI's in-process NSAccessibilityProtocol proxy can perform an
        // action but still return false. Falling back after that would press a
        // toggle twice. Use one exported macOS AXPress for SwiftUI controls,
        // while yielding MainActor so this process can service its request.
        guard let executable = Bundle.main.executableURL else { return false }
        let pid = getpid()
        return await Task.detached {
            let process = Process(), output = Pipe()
            process.executableURL = executable
            process.arguments = ["--v2-orb-ax", String(pid), name]
            process.standardOutput = output; process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let passed = process.terminationStatus == 0 && result?["trusted"] as? Bool == true && result?["pressStatus"] as? Int == 0
                if !passed {
                    let trusted = result?["trusted"] as? Bool ?? false
                    let count = (result?["rows"] as? [Any])?.count ?? 0
                    let press = (result?["pressStatus"] as? Int).map(String.init) ?? "not attempted"
                    FileHandle.standardError.write(Data("UI AXPress \(name): helper=\(process.terminationStatus), trusted=\(trusted), elements=\(count), action=\(press)\n".utf8))
                }
                return passed
            } catch {
                FileHandle.standardError.write(Data("UI AXPress \(name): \(error.localizedDescription)\n".utf8))
                return false
            }
        }.value
    }

    static func smoke(directory: URL) async -> Int32 {
        let suite = "local.voicelab.qa.hq." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let hud = SystemHUD()
        var checks: [String] = [], captures: [String] = [], sessions: [String] = []
        var failure: String?, controlsWindow: NSWindow?
        var openedFolders: [URL] = []
        defer { defaults.removePersistentDomain(forName: suite); hud.close(); controlsWindow?.close() }
        do {
            guard NativeUISmoke.hasWindowServer else { throw CallError(NativeUISmoke.unavailable) }
            guard FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/") else { throw CallError("Synthetic HQ fixture requires an isolated Foundation home (CFFIXED_USER_HOME).") }
            NSApp.setActivationPolicy(.accessory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var config = try TranscriptHQConfiguration.configured(defaults: defaults)
            let fixture = directory.appendingPathComponent("synthetic-asr.json")
            try writeJSON(["synthetic": true, "tracks": [
                "outgoing-original": ["segments": [["start": 0.25, "end": 0.75, "text": "да договорились"], ["start": 1.25, "end": 1.75, "text": "согласую бюджет с командой"]]],
                "incoming-original": ["segments": [["start": 0.25, "end": 0.75, "text": "ответ собеседника"], ["start": 1.25, "end": 1.75, "text": "до завтра"]], "diarization": [[0, 2, "Говорящий 1"]]]
            ]], fixture)
            let command = directory.appendingPathComponent("synthetic-llm.py")
            try Data(#"""
import json,sys,time
text=sys.stdin.read(); data=json.loads(text.split("INPUT_JSON:\n",1)[1]); time.sleep(1)
assert data["meeting_context"]["live_text"]
assert any(row["kind"]=="translation" and row["direction"]=="incoming" for row in data["meeting_context"]["live_text"])
assert "transcript" not in data and "dependency_outputs" not in data
out={"markdown":"## Полезные выражения собеседника\nYes, agreed. — согласие. Цитата из сохранённого перевода; не языковая ошибка пользователя."}
print(json.dumps(out,ensure_ascii=False))
"""#.utf8).write(to: command)
            let configFile = directory.appendingPathComponent("processor-config.json")
            try writeJSON(["schema_version": 1, "default_backend": "synthetic", "processors": [], "backends": ["synthetic": ["type": "subscription", "provider": "synthetic", "model": "synthetic", "command": [config.python.path, command.path], "timeout_seconds": 10]]], configFile)
            config.processors = configFile
            defaults.set(false, forKey: MeetingProcessingSettings.automaticKey)
            let processing = TranscriptHQ(configuration: { config }, credential: { _ in nil }, syntheticFixture: fixture, currentConsent: { defaults.bool(forKey: Interpreter.automaticConsentKey) }, automaticProcessing: { MeetingProcessingSettings.automatic(defaults: defaults) }, openDirectory: { openedFolders.append($0); return true })
            let source = Source(id: 8088, name: "Synthetic meeting", bundle: "qa.synthetic.hq")
            let mic = Device(id: 405, uid: "qa-hq-mic", name: "Synthetic mic", input: 1, output: 0, transport: 0)
            let speaker = Device(id: 406, uid: "qa-hq-speaker", name: "Synthetic speaker", input: 0, output: 2, transport: 0)
            var writers: [SessionRecording] = []
            var routing = CallRoutingDependencies()
            routing.presence = { _ in .present }; routing.listSources = { [source] }; routing.devices = { [mic, speaker] }
            routing.makeRecordingInputs = { HQFixtureInputs() }
            routing.makeRecorder = { metadata in
                var values = metadata; values["source"] = "synthetic_fixture"
                let writer = try SessionRecording(directory: directory.appendingPathComponent("sessions"), metadata: values)
                writers.append(writer); return writer
            }
            let review = NotebookReview(archive: directory.appendingPathComponent("legacy.json"), sessionRoot: directory.appendingPathComponent("sessions"))
            let vm = Interpreter(notebookReview: review, routing: routing, defaults: defaults, transcriptHQ: processing)
            // This window is a QA-only host for the production orb controls.
            // The app itself has no standalone meeting/settings windows.
            let uiSettings = directory.appendingPathComponent("ui-settings/processors.json")
            let controls = MeetingProcessingController(configURL: uiSettings, defaults: defaults)
            let controlHost = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
            controlHost.isReleasedWhenClosed = false; controlsWindow = controlHost
            func showControls(_ content: AnyView) async throws {
                controlHost.contentView = NSHostingView(rootView: content.padding(12).frame(width: 320, height: 620, alignment: .top).background(Color(nsColor: .windowBackgroundColor)))
                controlHost.center(); controlHost.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
                try await Task.sleep(for: .milliseconds(250))
            }
            let recordingControls = AnyView(MeetingRecordingControls(vm: vm, settings: controls, hq: processing, open: { _ in }))
            let bridge = SystemHUDSessionBridge(vm: vm, hud: hud)
            hud.onOpenTranscript = { processing.open($0) }
            vm.sources = [source]; vm.autoSource = false; vm.sourceID = source.id
            vm.devices = [mic, speaker]; vm.micUID = mic.uid; vm.speakerUID = speaker.uid
            vm.duplex = false; vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
            vm.acceptAutomaticCallConsent(); vm.startReadySession()
            guard let writer = writers.first, vm.active, vm.isRecording else { throw CallError("Запись не стартовала.") }
            vm.stop(); await vm.waitForShutdownWrites()
            for _ in 0..<100 where vm.lastClosedRecording == nil { try await Task.sleep(for: .milliseconds(10)) }
            guard let closed = vm.lastClosedRecording, closed.complete, processing.jobs[closed.sessionID] != nil else { throw CallError("Закрытие записи не создало задание.") }
            sessions.append(writer.directory.path)
            guard processing.jobs[closed.sessionID]?.waitingForManual == true,
                  !FileManager.default.fileExists(atPath: writer.directory.appendingPathComponent("transcript.json").path) else { throw CallError("Ручной режим запустил обработку автоматически.") }
            bridge.update()
            guard let waitingView = hud.visibleWindows.compactMap({ $0.contentView as? SystemHUDView }).first(where: { $0.item.kind == .callEnd }),
                  !waitingView.item.showsProgress, !waitingView.item.persistent, waitingView.item.button == "Открыть",
                  waitingView.accessibilityPerformPress() else { throw CallError("Ручной режим потерял действие HUD или оставил постоянный прогресс.") }
            try await Task.sleep(for: .milliseconds(300))
            guard openedFolders.last == closed.directory else { throw CallError("Уведомление не открыло точную папку ручной записи.") }
            try await showControls(recordingControls)
            try await screenshot(controlHost, name: "manual-controls", directory: directory); captures.append("manual-controls.png")
            guard await pressButton("Обработать", in: controlHost), !processing.canProcess(closed.sessionID),
                  !processing.process(closed.sessionID) else { throw CallError("Кнопка ручной обработки не запустила ровно одно задание.") }
            checks += ["Manual mode saves complete call without launching ASR or LLM", "Waiting HUD opens exact folder; orb Process button launches exactly once"]
            let immutable = try FileManager.default.contentsOfDirectory(at: writer.directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "wav" || $0.lastPathComponent == "manifest.json" }
            let hashes = try Dictionary(uniqueKeysWithValues: immutable.map { ($0.lastPathComponent, TranscriptHQDocument.sha(try Data(contentsOf: $0))) })
            var observed: [Double] = []
            for _ in 0..<600 {
                bridge.update()
                if let job = processing.jobs[closed.sessionID] {
                    observed.append(job.fraction)
                    if job.fraction >= 0.6 && job.fraction < 1 && !job.failed && !captures.contains("processing-ring.png"), let panel = hud.visibleWindows.first(where: { ($0.contentView as? SystemHUDView)?.item.kind == .callEnd }) {
                        try await screenshot(panel, name: "processing-ring", directory: directory); captures.append("processing-ring.png")
                    }
                    if job.complete || job.failed { break }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard processing.jobs[closed.sessionID]?.complete == true else { throw CallError(processing.jobs[closed.sessionID]?.message ?? "Задание потеряно.") }
            bridge.update()
            guard let panel = hud.visibleWindows.first(where: { ($0.contentView as? SystemHUDView)?.item.kind == .callEnd }), let view = panel.contentView as? SystemHUDView else { throw CallError("HUD отсутствует.") }
            try await screenshot(panel, name: "completed-ring", directory: directory); captures.append("completed-ring.png")
            guard view.accessibilityPerformPress(), openedFolders.last == closed.directory else { throw CallError("HUD не открывает точную папку готовой встречи.") }
            try await Task.sleep(for: .milliseconds(300))
            try await screenshot(controlHost, name: "completed-controls", directory: directory); captures.append("completed-controls.png")
            let document = TranscriptHQDocument.read(session: writer.directory, sessionID: closed.sessionID)
            guard !document.cleanAvailable, !document.reconciled, document.segments.count == 4, !document.review.isEmpty,
                  document.liveText.contains(where: { $0.text == "Yes, agreed." }),
                  document.segments.filter({ $0.milliseconds == 1_250 }).count == 2,
                  document.segments.filter({ $0.milliseconds == 5_250 }).count == 2 else { throw CallError("Текст или совпадение часов не подтверждены.") }
            for file in immutable where hashes[file.lastPathComponent] != TranscriptHQDocument.sha(try Data(contentsOf: file)) { throw CallError("Обработчик изменил исходные WAV/manifest.") }
            processing.submit(closed)
            guard processing.jobs.count == 1 else { throw CallError("Повторное закрытие дублирует обработку.") }
            checks += ["Production finishCallRecording → full public CLI → ASR → optional translation learning", "Two original tracks align at 1250 and 5250 ms; gap retained", "Translation PCM retained with unknown clock; no invented delta", "Raw WAV and manifest hashes unchanged", "Final HUD action opens exact folder with original ASR and learning", "Repeated closed session does not enqueue duplicate"]
            let translations = try String(contentsOf: writer.directory.appendingPathComponent("Материалы/Переводы.md"), encoding: .utf8)
            guard translations.contains("Yes, agreed."),
                  !NSApp.windows.contains(where: { ["Transcript HQ", "Встречи Между", "Встречи Between", "Встречи Metaxy", "Обработка встречи"].contains($0.title) && $0.isVisible }) else { throw CallError("Переводы не экспортированы или осталось старое окно встречи.") }
            checks += ["Translations exported to meeting folder and passed to optional learning", "No standalone meeting, history or processing-settings window is created"]
            for expected in [true, false] {
                guard await pressButton("Обрабатывать после записи", in: controlHost) else { throw CallError("Нативное действие переключателя обработки недоступно.") }
                // Observe the persisted state after MainActor has serviced
                // the exported accessibility action.
                for _ in 0..<100 where MeetingProcessingSettings.automatic(defaults: defaults) != expected {
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard MeetingProcessingSettings.automatic(defaults: defaults) == expected else { throw CallError("Переключатель обработки не сохранил состояние \(expected).") }
            }
            guard !FileManager.default.fileExists(atPath: uiSettings.path) else { throw CallError("Смена ручного режима неожиданно создала конфигурацию LLM.") }
            try await screenshot(controlHost, name: "settings-manual-unconfigured", directory: directory); captures.append("settings-manual-unconfigured.png")
            checks.append("Orb automatic/manual toggle applies immediately without a configured provider")
            var connectionPage: PreferencesPage?, fixtureKey = ""
            let simple = MeetingProcessingController(configURL: directory.appendingPathComponent("simple-connection.json"), defaults: defaults,
                storeKey: { _, value in fixtureKey = value }, loadKey: { _ in fixtureKey },
                catalog: { _, _ in [MeetingModelOption(id: "account-model", title: "Dynamic API model")] })
            try await showControls(AnyView(MeetingLLMControls(settings: simple, open: { connectionPage = $0 })))
            guard await pressButton("Ввести API-ключ, Выбрать провайдера", in: controlHost),
                  connectionPage == .meetingConnection, simple.draft.route == .api else { throw CallError("Простая кнопка API не открыла подключение.") }
            simple.key = "synthetic-credential"
            try await showControls(AnyView(MeetingConnectionControls(settings: simple)))
            guard await pressButton("Получить модели", in: controlHost) else { throw CallError("Получение каталога из API недоступно.") }
            for _ in 0..<100 where simple.loadingModels { try await Task.sleep(for: .milliseconds(10)) }
            guard simple.models.map(\.id) == ["account-model"] else { throw CallError("Интерфейс не получил каталог выбранного подключения.") }
            simple.draft.model = "account-model"
            try await screenshot(controlHost, name: "simple-api-catalog", directory: directory); captures.append("simple-api-catalog.png")
            guard await pressButton("Подключить", in: controlHost) else { throw CallError("Подключение API недоступно.") }
            for _ in 0..<100 where simple.savedRoute != .api { try await Task.sleep(for: .milliseconds(10)) }
            guard simple.savedRoute == .api && fixtureKey == "synthetic-credential" && simple.key.isEmpty else { throw CallError("Простое подключение не сохранило модель и ключ через адаптер.") }
            try await showControls(AnyView(MeetingModelControls(settings: simple)))
            guard await pressButton("Dynamic API model", in: controlHost) else { throw CallError("Модель из каталога нельзя выбрать.") }
            try await screenshot(controlHost, name: "simple-model-list", directory: directory); captures.append("simple-model-list.png")
            checks.append("Simple API button → native catalog fetch → connect → dynamic model selection; credential adapter only, no external provider request")
            for route in MeetingProcessingRoute.allCases {
                var draft = MeetingProcessingDraft(route: route)
                draft.model = route.isCLI ? "" : "synthetic-model"; draft.executable = "/usr/bin/true"
                if route == .command { draft.commandJSON = "[\"/usr/bin/true\"]" }
                try MeetingProcessingSettings.save(backend: draft.backend(), model: "", key: "", to: uiSettings, defaults: defaults, backendID: route.backendID, automatically: false)
                let profile = MeetingProcessingController(configURL: uiSettings, defaults: defaults)
                try await showControls(AnyView(MeetingConnectionEditor(settings: profile)))
                guard await pressButton("Сохранить", in: controlHost) else { throw CallError("Настройка не сохранилась: " + route.rawValue) }
                let saved = try TranscriptHQDocument.json(uiSettings).0
                guard saved["default_backend"] as? String == route.backendID,
                      !MeetingProcessingSettings.automatic(defaults: defaults) else { throw CallError("Интерфейс изменил выбранный способ или ручной режим.") }
                let capture = "settings-" + route.rawValue
                try await screenshot(controlHost, name: capture, directory: directory); captures.append(capture + ".png")
            }
            try await showControls(recordingControls)
            checks.append("All six orb connection forms reload and save independent profiles without a provider request; manual mode persists")
            try writeJSON(["hashes": hashes, "fractions": observed], directory.appendingPathComponent("pipeline-evidence.json"))
            // Missing optional configuration completes the call with original ASR.
            let absent = directory.appendingPathComponent("unconfigured.json")
            try writeJSON(["schema_version": 1, "backends": [:], "processors": []], absent); config.processors = absent
            defaults.set(true, forKey: MeetingProcessingSettings.automaticKey)
            vm.autoSource = false; vm.sourceID = source.id
            vm.startReadySession()
            guard vm.active, vm.isRecording, let currentID = vm.activitySessionID, currentID != closed.sessionID else { throw CallError("Новый synthetic-сеанс не стартовал.") }
            bridge.update()
            bridge.consume(.attentionChanged(.error(reason: .incomingFailed, message: "Synthetic current alert")))
            let currentHUD = hud.store.entries.filter { [.alert, .recording].contains($0.item.kind) }.map(\.item)
            bridge.consume(.callEnded(sessionID: closed.sessionID))
            guard currentHUD.count == 2, hud.store.entries.filter({ [.alert, .recording].contains($0.item.kind) }).map(\.item) == currentHUD else { throw CallError("Старый callEnd удалил alert/recording нового активного звонка.") }
            checks.append("Old callEnded preserves both alert and recording HUD owned by newer active session")
            vm.stop()
            await vm.waitForShutdownWrites()
            for _ in 0..<100 where vm.lastClosedRecording?.sessionID != currentID { try await Task.sleep(for: .milliseconds(10)) }
            guard let second = vm.lastClosedRecording, second.sessionID != closed.sessionID else { throw CallError("Следующий сеанс потерян.") }
            sessions.append(second.directory.path)
            bridge.update()
            guard hud.store.entries.allSatisfy({ ![.alert, .recording].contains($0.item.kind) }) else { throw CallError("Real stop retained active recording/alert HUD.") }
            // Force the late-end ordering: the current ID already has an HQ job.
            let ownedHQ = hud.store.entries.filter { $0.item.kind == .callEnd }.map(\.item)
            bridge.consume(.recordingStarted(sessionID: currentID))
            bridge.consume(.attentionChanged(.error(reason: .incomingFailed, message: "Synthetic late current alert")))
            guard hud.store.entries.filter({ [.alert, .recording].contains($0.item.kind) }).count == 2 else { throw CallError("Current cleanup regression missing both HUDs.") }
            bridge.consume(.callEnded(sessionID: currentID))
            guard hud.store.entries.allSatisfy({ ![.alert, .recording].contains($0.item.kind) }),
                  hud.store.entries.filter({ $0.item.kind == .callEnd }).map(\.item) == ownedHQ else { throw CallError("Current callEnd with HQ failed to clean activity or replaced HQ.") }
            checks.append("Current owning callEnd clears recording and alert even when HQ job already exists; HQ card retained")
            for _ in 0..<600 {
                bridge.update()
                if processing.jobs[second.sessionID]?.complete == true || processing.jobs[second.sessionID]?.failed == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let optional = processing.latest, optional.id == second.sessionID, optional.complete,
                  !optional.failed, optional.rawAvailable,
                  try TranscriptHQDocument.json(second.directory.appendingPathComponent("Материалы/.exports.json")).0["learning"] as? Bool == false else {
                throw CallError("Отсутствие необязательной модели блокирует готовый транскрипт.")
            }
            bridge.update()
            let latestHUD = hud.store.entries.filter { $0.item.kind == .callEnd }.map(\.item)
            bridge.consume(.callEnded(sessionID: closed.sessionID))
            bridge.consume(.processingProgress(.init(sessionID: closed.sessionID, fraction: 1, message: "stale activity completion")))
            bridge.update()
            guard latestHUD.count == 1, latestHUD[0].tone == .success,
                  hud.store.entries.filter({ $0.item.kind == .callEnd }).map(\.item) == latestHUD else { throw CallError("Старое событие Activity перезаписало актуальный HUD.") }
            if let panel = hud.visibleWindows.first(where: { ($0.contentView as? SystemHUDView)?.item.kind == .callEnd }) { try await screenshot(panel, name: "optional-unavailable-ring", directory: directory); captures.append("optional-unavailable-ring.png") }
            checks += ["Missing optional backend completes original ASR without a learning result", "Latest of multiple sessions owns HUD; no stale Activity completion overwrite"]
            let preservedFiles = try FileManager.default.contentsOfDirectory(at: second.directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "wav" || ["manifest.json", "transcript.json"].contains($0.lastPathComponent) }
            let preservedHashes = try Dictionary(uniqueKeysWithValues: preservedFiles.map { ($0.lastPathComponent, TranscriptHQDocument.sha(try Data(contentsOf: $0))) })
            func unchanged() throws -> Bool {
                try preservedFiles.allSatisfy { preservedHashes[$0.lastPathComponent] == TranscriptHQDocument.sha(try Data(contentsOf: $0)) }
            }
            config.processors = configFile
            // Exercise Retry on a genuine core-process failure, independently of
            // optional learning availability or external-processing consent.
            let coreScript = config.script
            let failingScript = directory.appendingPathComponent("mt-work/transcribe.py")
            let invocationMarker = directory.appendingPathComponent("core-invocations.txt")
            try FileManager.default.createDirectory(at: failingScript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("import pathlib,sys\np=pathlib.Path(__file__).parents[1]/'core-invocations.txt'\np.write_text(p.read_text()+'x' if p.exists() else 'x')\nsys.exit(2)\n".utf8).write(to: failingScript)
            config.script = failingScript
            guard processing.reprocess(second.sessionID) else { throw CallError("Повторная обработка готового ASR недоступна.") }
            for _ in 0..<200 {
                if processing.latest?.failed == true { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard let failed = processing.latest, failed.failed, failed.rawAvailable, try unchanged() else { throw CallError("Ошибка распознавания не сохранила основной результат.") }
            defaults.set(false, forKey: Interpreter.automaticConsentKey)
            guard processing.retry(second.sessionID), !processing.retry(second.sessionID) else { throw CallError("Локальный повтор заблокирован или дублирован.") }
            for _ in 0..<200 {
                if processing.latest?.failed == true { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard let revoked = processing.latest, revoked.failed, revoked.rawAvailable,
                  try String(contentsOf: invocationMarker, encoding: .utf8) == "xx", try unchanged() else { throw CallError("Необязательное согласие заблокировало локальный повтор.") }
            config.script = coreScript
            let revokedAttempt = revoked.attemptID
            defaults.set(true, forKey: Interpreter.automaticConsentKey)
            bridge.update()
            guard let retryView = hud.visibleWindows.compactMap({ $0.contentView as? SystemHUDView }).first(where: { $0.item.kind == .callEnd }),
                  retryView.accessibilityPerformPress() else { throw CallError("HUD не открыл встречу для повтора.") }
            try await Task.sleep(for: .milliseconds(300))
            guard openedFolders.last == second.directory else { throw CallError("HUD повтора открыл другую встречу.") }
            guard await pressButton("Повторить", in: controlHost) else { throw CallError("AXPress кнопки «Повторить» недоступен.") }
            // AXPress acknowledges delivery, not completion of SwiftUI's action.
            // Yield MainActor until the action produces a new attempt before
            // inspecting its state or testing duplicate-request protection.
            let initialRetryAttempt = processing.latest?.attemptID
            var retryActionWaits = 0
            for _ in 0..<100 where processing.latest?.attemptID == revokedAttempt {
                retryActionWaits += 1
                try await Task.sleep(for: .milliseconds(10))
            }
            try writeJSON(["initial_attempt": initialRetryAttempt?.uuidString ?? "none",
                           "revoked_attempt": revokedAttempt.uuidString,
                           "observed_attempt": processing.latest?.attemptID.uuidString ?? "none",
                           "waits": retryActionWaits], directory.appendingPathComponent("retry-action-wait.json"))
            guard let retry = processing.latest, !retry.failed, !retry.complete,
                  retry.attemptID != revokedAttempt else { throw CallError("Действие «Повторить» не создало активную новую попытку.") }
            guard !processing.retry(second.sessionID) else { throw CallError("Повторное нажатие создало дубликат обработки.") }
            processing.submit(second, allowsCloud: true)
            processing.receive(second.sessionID, attemptID: failed.attemptID, progress: .init(stage: "complete", status: "complete", fraction: 1))
            processing.finish(second.sessionID, attemptID: failed.attemptID, exitCode: 0, terminalComplete: true)
            processing.receive(second.sessionID, attemptID: revokedAttempt, progress: .init(stage: "processors", status: "failed", fraction: 0.95))
            processing.finish(second.sessionID, attemptID: revokedAttempt, exitCode: 2, terminalComplete: false)
            guard processing.latest == retry, !processing.canRetry(second.sessionID), processing.jobs.count == 2 else { throw CallError("Старые callbacks или повторное закрытие изменили новую попытку.") }
            for _ in 0..<600 {
                bridge.update()
                if processing.latest?.complete == true || processing.latest?.failed == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard processing.latest?.complete == true, processing.latest?.attemptID == retry.attemptID,
                  !processing.retry(second.sessionID), try unchanged() else { throw CallError("Повтор не завершился или изменил исходные данные.") }
            bridge.update()
            if let panel = hud.visibleWindows.first(where: { ($0.contentView as? SystemHUDView)?.item.kind == .callEnd }) { try await screenshot(panel, name: "retried-ring", directory: directory); captures.append("retried-ring.png") }
            processing.open(second.sessionID)
            guard !TranscriptHQDocument.read(session: second.directory, sessionID: second.sessionID).segments.isEmpty else { throw CallError("Повтор не открыл основной транскрипт.") }
            try await Task.sleep(for: .milliseconds(300))
            guard openedFolders.last == second.directory,
                  processing.canReprocess(second.sessionID), await pressButton("Обработать снова", in: controlHost),
                  let reprocessing = processing.latest, !reprocessing.complete, !reprocessing.failed,
                  reprocessing.attemptID != retry.attemptID, !processing.reprocess(second.sessionID) else {
                throw CallError("Готовая встреча не запускает ровно одну явную повторную обработку.")
            }
            for _ in 0..<600 {
                if processing.latest?.complete == true || processing.latest?.failed == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard processing.latest?.complete == true, try unchanged() else { throw CallError("Повторная обработка готовой встречи изменила оригиналы или не завершилась.") }
            try writeJSON(["session_id": second.sessionID.uuidString, "hashes_before": preservedHashes,
                           "hashes_after": try Dictionary(uniqueKeysWithValues: preservedFiles.map { ($0.lastPathComponent, TranscriptHQDocument.sha(try Data(contentsOf: $0))) }),
                           "failed_attempt": failed.attemptID.uuidString, "revoked_attempt": revokedAttempt.uuidString, "completed_attempt": retry.attemptID.uuidString], directory.appendingPathComponent("retry-evidence.json"))
            checks += ["Revoked optional consent permits local ASR retry while preserving raw/WAV", "Orb Retry reloads selected config and completes call processing without duplicate", "Old attempt progress/finish cannot mutate or retire current attempt", "Retry preserves raw transcript, manifest and every WAV hash; successful job cannot retry"]
            checks.append("Completed meeting has an explicit Reprocess action, deduplicates active attempts and preserves immutable originals")
            vm.active = false
            checks += try await consentSmoke(directory: directory.appendingPathComponent("consent"), python: config.python)
            checks += try await consentRaceSmoke(directory: directory.appendingPathComponent("consent-races"), python: config.python)
        } catch { failure = error.localizedDescription }
        try? writeJSON(["status": failure == nil ? "passed" : "failed", "synthetic": true, "checks": checks, "images": captures, "sessions": sessions, "error": failure as Any? ?? NSNull()], directory.appendingPathComponent("hq-smoke.json"))
        if let failure { FileHandle.standardError.write(Data((failure + "\n").utf8)) }
        return failure == nil ? 0 : 1
    }
}
