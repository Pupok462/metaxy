import Foundation

@MainActor enum MeetingProcessingControlsTests {
    static func run() {
        func check(_ value: Bool, _ label: String) { SelfTests.assert(value, "Meeting controls: " + label) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-controls-" + UUID().uuidString)
        let suite = "local.voicelab.qa.processing." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let original = root.appendingPathComponent("synthetic.wav")
            let writer = try WAVTrack(url: original)
            try writer.append(AudioCodec.encode((0..<24000).map { Float(sin(Double($0) * 2 * .pi * 180 / 24000)) * 0.1 }))
            try writer.close()
            let before = try MeetingRecordingImport.hash(original)
            let library = root.appendingPathComponent("library")
            let imported = try MeetingRecordingImport.prepare(original, root: library)
            let repeated = try MeetingRecordingImport.prepare(original, root: library)
            check(imported == repeated && imported.complete && abs(imported.duration - 1) < 0.01, "audio import is deduplicated and has the actual duration")
            check(try MeetingRecordingImport.hash(original) == before && MeetingRecordingImport.hash(imported.directory.appendingPathComponent("Исходник.wav")) == before, "source and preserved original bytes stay unchanged")
            let manifest = try TranscriptHQDocument.json(imported.directory.appendingPathComponent("manifest.json")).0
            let tracks = manifest["tracks"] as? [[String: Any]] ?? []
            check(tracks.count == 1 && tracks[0]["mixed"] as? Bool == true && tracks[0]["id"] as? String == "incoming-original", "mixed imports do not invent the owner's identity")
            var callConfig = TranscriptHQConfiguration(python: original, script: original)
            callConfig.stt = STTConfiguration(connectionID: UUID(), adapter: .appleSpeech, locale: "ru-RU", incomingLocale: "en-US")
            let captureHash = try MeetingRecordingImport.hash(imported.directory.appendingPathComponent("manifest.json"))
            try FileJob(preset: .transcript, target: "en", source: "ru").write(to: imported.directory, defaults: defaults)
            let fileConfig = try callConfig.forFile(in: imported.directory)
            check(fileConfig.language == "ru" && fileConfig.stt?.incomingLocale == "ru" && fileConfig.stt?.locale == "ru", "Russian transcript-only file overrides the English call language for ASR")
            let unchangedCaptureHash = try MeetingRecordingImport.hash(imported.directory.appendingPathComponent("manifest.json"))
            check(callConfig.stt?.incomingLocale == "en-US" && unchangedCaptureHash == captureHash, "file language leaves call settings and capture manifest unchanged")
            try FileJob(preset: .translatedText, target: "ru", source: "en").write(to: imported.directory, defaults: defaults)
            check(try callConfig.forFile(in: imported.directory).stt?.incomingLocale == "en", "changing the file language invalidates the ASR connection snapshot")
            try FileJob(preset: .transcript, target: "en", source: "auto").write(to: imported.directory, defaults: defaults)
            let automatic = try callConfig.forFile(in: imported.directory)
            check(automatic.language == "auto" && automatic.stt?.locale == "auto" && automatic.stt?.incomingLocale == "auto", "file ASR automatically detects the source language")
            check(automatic.stt?.adapter == .whisperCLI && automatic.stt?.model == "auto", "automatic imports use the bundled multilingual recognizer with its available model")
            let automaticEnvironment = try automatic.childEnvironment(allowsCloud: false, inherited: [:], credential: { _ in nil })
            let customEnvironment = try automatic.childEnvironment(allowsCloud: false, inherited: ["PATH": ":relative:/usr/bin"], credential: { _ in nil })
            check(automaticEnvironment["PATH"] == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
                  && customEnvironment["PATH"] == "/opt/homebrew/bin:/usr/local/bin::relative:/usr/bin",
                  "tool search preserves default and custom child PATH values")
            let automaticSTT = try JSONDecoder().decode(STTConfiguration.self, from: Data(automaticEnvironment["METAXY_STT_CONFIG"]!.utf8))
            check(automaticSTT.model == "auto" && automaticSTT.incomingLocale == "auto", "automatic file recognition passes launch validation and reaches the child process")
            check(callConfig.stt?.adapter == .appleSpeech && callConfig.stt?.incomingLocale == "en-US", "automatic file recognition leaves the call connection unchanged")
            var keyProbes = 0
            let deniedKey = KeyStore.savedCredential("openai") { _ in
                keyProbes += 1
                return keyProbes == 1 ? .unavailable(-25308) : .available("old")
            }
            check(deniedKey == nil && keyProbes == 1, "denied file credential must never fall back to another account")
            var prompts = 0, reads: [String] = []
            let read: (String) -> String? = { reads.append($0); return "synthetic" }
            _ = try automatic.fileEnvironment(folder: imported.directory, credential: read) { prompts += 1; return false }
            check(prompts == 0 && reads.isEmpty, "local files do not request call consent or read secrets")
            for provider in [FileVoiceProvider.openai, .elevenlabs] {
                try FileJob(preset: .multivoice, target: "en", voice: provider).write(to: imported.directory, defaults: defaults)
                prompts = 0; reads = []
                let denied = try? automatic.fileEnvironment(folder: imported.directory, credential: read) { prompts += 1; return false }
                check(denied == nil && prompts == 1 && reads.isEmpty, "cloud dubbing is gated before Keychain lookup")
                var remote = automatic
                remote.stt = STTConfiguration(connectionID: UUID(), adapter: .openAITranscription, endpoint: "https://example.test/v1",
                    model: "fixture", keychainReference: "connection_fixture", cloudAllowed: true)
                prompts = 0
                let allowed = try remote.fileEnvironment(folder: imported.directory, credential: read) { prompts += 1; return true }
                check(prompts == 1 && allowed[provider.environment!] == "synthetic" && allowed["METAXY_STT_KEY"] == "synthetic",
                      "external STT and voice share one file-only confirmation")
                reads = []
                let retry = try? remote.fileEnvironment(folder: imported.directory, credential: read) { false }
                check(retry == nil && reads.isEmpty, "retry cannot reuse a previous file grant")
            }
            let declined = TranscriptHQ(configuration: {
                TranscriptHQConfiguration(python: URL(fileURLWithPath: "/usr/bin/python3"),
                    script: Bundle.main.resourceURL!.appendingPathComponent("Transcriber/transcribe.py"))
            }, credential: read, currentConsent: { true }, fileConsent: { _ in false })
            _ = declined.processManually(imported)
            check(declined.canProcess(imported.sessionID) && !declined.isProcessing(imported.sessionID)
                && declined.latest?.failed == false && reads.isEmpty,
                "declined import remains available without using automatic call permission")
            try FileJob(preset: .subtitles, target: "en", subtitleLanguage: "source", voice: .openai).write(to: imported.directory, defaults: defaults)
            var captions = callConfig
            captions.processors = root.appendingPathComponent("unused-cloud-config.json")
            prompts = 0
            _ = try captions.forFile(in: imported.directory).fileEnvironment(folder: imported.directory, credential: read) { prompts += 1; return false }
            check(prompts == 0 && reads.isEmpty, "original subtitles ignore unused cloud voice and text settings")
            try FileManager.default.removeItem(at: imported.directory.appendingPathComponent(FileJob.fileName))
            if let ffmpeg = Bundle.main.resourceURL?.appendingPathComponent("TranscriberRuntime/ffmpeg"), FileManager.default.isExecutableFile(atPath: ffmpeg.path) {
                for format in ["m4a", "mp3", "aiff", "caf", "mp4", "aac", "flac", "ogg", "opus", "webm", "mov", "mkv", "wma", "m4b", "3gp", "mpeg", "mpg", "avi", "m4v", "wave", "aif"] {
                    let folder = root.appendingPathComponent("format-" + format)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let encoded = folder.appendingPathComponent("synthetic." + format)
                    let encoder = Process(); encoder.executableURL = ffmpeg
                    let options = format == "wave" ? ["-f", "wav"] : format == "3gp" ? ["-c:a", "aac"] : []
                    encoder.arguments = ["-nostdin", "-y", "-v", "error", "-i", original.path] + options + [encoded.path]
                    encoder.standardOutput = FileHandle.nullDevice; encoder.standardError = FileHandle.nullDevice
                    try encoder.run(); encoder.waitUntilExit()
                    check(encoder.terminationStatus == 0, format + " fixture encoded")
                    if encoder.terminationStatus == 0 {
                        let before = try MeetingRecordingImport.hash(encoded)
                        let recording = try MeetingRecordingImport.prepare(folder, root: library)
                        let imported = try TranscriptHQDocument.json(recording.directory.appendingPathComponent("manifest.json")).0
                        let tracks = imported["tracks"] as? [[String: Any]] ?? []
                        check(recording.complete && abs(recording.duration - 1) < 0.2 && tracks.first?["mixed"] as? Bool == true, format + " enters shared speaker pipeline")
                        check(try MeetingRecordingImport.hash(encoded) == before, format + " source preserved")
                    }
                }
            } else {
                try externalFFmpegFallback(root: root, audio: original)
                try externalWebMImport(root: root, audio: original)
            }
            check(try MeetingRecordingImport.prepare(imported.directory, root: library) == imported, "existing library session processes in place")
            let unknown = root.appendingPathComponent("ambiguous")
            try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: original, to: unknown.appendingPathComponent("a.wav"))
            try FileManager.default.copyItem(at: original, to: unknown.appendingPathComponent("b.wav"))
            do { _ = try MeetingRecordingImport.prepare(unknown, root: library); check(false, "ambiguous folder rejected") }
            catch { check(true, "ambiguous folder rejected without guessing track roles") }
            let config = root.appendingPathComponent("settings/processors.json")
            let settings = MeetingProcessingController(configURL: config, defaults: defaults)
            check(settings.retention == .month, "retention initially uses the existing 30-day policy")
            settings.retention = .forever
            settings.automatically = false; settings.language = "en"; settings.speakers = 3
            settings.select(.ollama); settings.draft.model = "synthetic-only"; settings.save()
            check(settings.savedRoute == .ollama && !settings.requiresConsent, "local route saves without cloud consent")
            let restored = MeetingProcessingController(configURL: config, defaults: defaults)
            check(restored.retention == .forever && RecordingRetention.stored(in: defaults) == .forever, "disabling deletion survives recreation and reaches recorder policy")
            check(!restored.automatically && restored.language == "en" && restored.speakers == 3 && restored.draft.model == "synthetic-only", "mode, ASR and provider settings survive recreation")
            settings.select(.api)
            check(settings.savedRoute == .ollama, "an incomplete draft does not replace the active provider")
            let configuration = TranscriptHQConfiguration(python: URL(fileURLWithPath: "/usr/bin/python3"), script: config, processors: config)
            let (frozen, snapshot) = try configuration.frozen()
            defer { if let snapshot { try? FileManager.default.removeItem(at: snapshot) } }
            let frozenBytes = try Data(contentsOf: frozen.processors!)
            settings.select(.localOpenAI); settings.draft.model = "another-model"; settings.save()
            check(try Data(contentsOf: frozen.processors!) == frozenBytes && Data(contentsOf: config) != frozenBytes, "a running attempt retains its selected backend when settings change")
            let hq = TranscriptHQ(configuration: { throw CallError("synthetic expected validation failure") }, automaticProcessing: { false })
            hq.submit(imported)
            check(hq.latest?.waitingForManual == true && hq.canProcess(imported.sessionID), "saved recording exposes Process when automatic processing is off")
            check(hq.process(imported.sessionID) && hq.latest?.failed == true, "Process on the saved recording starts the same processing flow")
            check(hq.processManually(imported) && hq.latest?.failed == true && hq.latest?.waitingForManual == false, "manual import starts even with automatic processing off and exposes failures")
            check(hq.canRetry(imported.sessionID), "failed manual import can be retried")
            let file = FileDropController(defaults: defaults)
            check(file.prepare([original], hq: hq) && file.canStart, "file screen enables the first run")
            file.runID = imported.sessionID
            file.preset = .translatedText; file.target = "en"
            check(file.canStart && file.job.modes == ["translate"], "rerun uses the current options after a failed attempt")
            check(file.job.source == "auto", "audio ignores the saved source language and detects it automatically")
            check(FileJobPreset.available(.audio) == [.transcript, .translatedText], "audio has only transcript and optional text translation")
            let pages = PreferencesNavigation()
            pages.start(.videoFile); pages.open(.videoProcessing(.subtitles)); pages.open(.fileSubtitles)
            pages.back()
            check(pages.page == .videoProcessing(.subtitles), "subtitle language returns to the processing page")
            pages.back()
            check(pages.page == .videoFile, "processing back returns to the three video choices")
            file.importing = true
            file.start(root: library) // An in-flight import must reject another start synchronously.
            check(file.importing && !file.canStart, "a second click is blocked during import")
            check(!file.prepare([root.appendingPathComponent("another.mp4")], hq: hq) && file.file == original,
                  "selecting another file cannot replace an in-flight import")
        } catch { check(false, "unexpected fixture error: " + error.localizedDescription) }
    }

    private static func externalFFmpegFallback(root: URL, audio: URL) throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("fallback-input")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.copyItem(at: audio, to: folder.appendingPathComponent("source.wav"))
        let failingFFmpeg = root.appendingPathComponent("failing-ffmpeg")
        try """
        #!/bin/sh
        for argument; do output="$argument"; done
        printf 'partial WAV' > "$output" && printf 'attempted' > "$0.attempted"
        exit 1

        """.write(to: failingFFmpeg, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failingFFmpeg.path)

        let fallback = try MeetingRecordingImport.prepare(folder, root: root.appendingPathComponent("fallback-library"),
                                                          externalFFmpeg: failingFFmpeg)
        let native = try MeetingRecordingImport.prepare(audio, root: root.appendingPathComponent("native-library"),
                                                        externalFFmpeg: nil)
        let unlaunchable = try MeetingRecordingImport.prepare(audio, root: root.appendingPathComponent("launch-failure-library"),
                                                              externalFFmpeg: root.appendingPathComponent("missing-ffmpeg"))
        let wav = "incoming-original.wav"
        let nativeHash = try MeetingRecordingImport.hash(native.directory.appendingPathComponent(wav))
        SelfTests.assert(native.complete && abs(native.duration - 1) < 0.01,
                         "Meeting controls: service-only app imports WAV without FFmpeg")
        SelfTests.assert(try fallback.complete && fallback.duration == native.duration
                         && fm.fileExists(atPath: failingFFmpeg.path + ".attempted")
                         && MeetingRecordingImport.hash(fallback.directory.appendingPathComponent(wav)) == nativeHash,
                         "Meeting controls: failed external FFmpeg falls back to native WAV conversion after partial output")
        SelfTests.assert(try unlaunchable.complete && unlaunchable.duration == native.duration
                         && MeetingRecordingImport.hash(unlaunchable.directory.appendingPathComponent(wav)) == nativeHash,
                         "Meeting controls: external FFmpeg launch failure falls back to native WAV conversion")
    }

    private static func externalWebMImport(root: URL, audio: URL) throws {
        let fm = FileManager.default
        let searchPath = ["/opt/homebrew/bin", "/usr/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
        guard let ffmpeg = searchPath.filter({ $0.hasPrefix("/") })
            .map({ URL(fileURLWithPath: $0).appendingPathComponent("ffmpeg") })
            .first(where: { fm.isExecutableFile(atPath: $0.path) && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false }) else {
            print("SKIP: External WebM import requires FFmpeg")
            return
        }
        let source = root.appendingPathComponent("external-ffmpeg.webm")
        let encoder = Process()
        encoder.executableURL = ffmpeg
        encoder.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=black:s=160x90:r=10:d=1",
                             "-i", audio.path, "-map", "0:v:0", "-map", "1:a:0", "-c:v", "libvpx-vp9", "-c:a", "libopus", source.path]
        encoder.standardOutput = FileHandle.nullDevice
        encoder.standardError = FileHandle.nullDevice
        do {
            try encoder.run()
        } catch {
            print("SKIP: External WebM import requires a runnable FFmpeg encoder")
            return
        }
        encoder.waitUntilExit()
        guard encoder.terminationStatus == 0 else {
            print("SKIP: External WebM import requires the FFmpeg VP9 and Opus encoders")
            return
        }
        let hash = try MeetingRecordingImport.hash(source)
        let recording: ClosedCallRecording
        do {
            recording = try MeetingRecordingImport.prepare(source, root: root.appendingPathComponent("webm-library"))
        } catch {
            SelfTests.assert(false, "Meeting controls: service-only app imports WebM with external FFmpeg (\(error.localizedDescription))")
            return
        }
        let manifest = try TranscriptHQDocument.json(recording.directory.appendingPathComponent("manifest.json")).0
        let track = (manifest["tracks"] as? [[String: Any]])?.first
        SelfTests.assert(recording.complete && abs(recording.duration - 1) < 0.05 && track?["sample_rate"] as? Int == 24000
                         && track?["channels"] as? Int == 1 && track?["sample_format"] as? String == "pcm_s16le",
                         "Meeting controls: service-only app imports WebM with external FFmpeg as 24 kHz mono PCM")
        let preserved = try MeetingRecordingImport.hash(recording.directory.appendingPathComponent("Исходник.webm"))
        SelfTests.assert(try MeetingRecordingImport.hash(source) == hash && preserved == hash,
                         "Meeting controls: external FFmpeg preserves the selected WebM and its saved copy")
    }

    /// Runs the exact manual-import controller and packaged local ASR. The LLM
    /// response is a local fixture; no provider account or microphone is used.
    static func smoke(directory: URL) async -> Int32 {
        let suite = "local.voicelab.qa.manual." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var checks: [String] = [], failure: String?, session: URL?
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw CallError(label) }; checks.append(label)
        }
        do {
            let fm = FileManager.default
            guard !fm.fileExists(atPath: directory.path),
                  let model = ProcessInfo.processInfo.environment["VOICE_LAB_QA_ASR_MODEL"], fm.isReadableFile(atPath: model) else {
                throw CallError("Use a new fixture directory and an explicit VOICE_LAB_QA_ASR_MODEL.")
            }
            try SessionRecording.prepareRoot(directory)
            let source = directory.appendingPathComponent("Speech.wav")
            let writer = try WAVTrack(url: source); try writer.append(ProviderSmoke.rawPCM("en")); try writer.close()
            let before = try MeetingRecordingImport.hash(source)
            let configFile = directory.appendingPathComponent("settings/processors.json")
            defaults.set(configFile.path, forKey: "VOICE_LAB_PROCESSOR_CONFIG")
            let settings = MeetingProcessingController(defaults: defaults)
            settings.automatically = false; settings.language = "en"; settings.speakers = 1; settings.asrModel = model
            var configuration = try TranscriptHQConfiguration.configured(environment: [:], defaults: defaults)
            let command = directory.appendingPathComponent("fixture-llm.py")
            try Data(#"""
import json,sys
data=json.loads(sys.stdin.read().split("INPUT_JSON:\n",1)[1])
assert data["transcript"]["segments"]
if data["dependency_outputs"]:
    out={"markdown":"## Краткое содержание\nТестовая фраза про язык разработки.\n\n## На чём закончили\nШаг не согласован.\n\n## Моя речь\nВ смешанной записи личность говорящего не установлена. Это тестовый ответ LLM."}
else:
    out={"segments":[{"id":s["id"],"text":s["text"]} for s in data["transcript"]["segments"]]}
print(json.dumps(out,ensure_ascii=False))
"""#.utf8).write(to: command)
            settings.select(.command)
            settings.draft.provider = "synthetic"
            settings.draft.commandJSON = String(data: try JSONSerialization.data(withJSONObject: [configuration.python.path, command.path]), encoding: .utf8)!
            settings.save()
            try check(settings.savedRoute == .command, "native settings saved the custom local fixture route")
            configuration = try .configured(environment: [:], defaults: defaults)
            let hq = TranscriptHQ(configuration: { configuration }, credential: { _ in nil }, currentConsent: { true }, automaticProcessing: { false })
            let library = directory.appendingPathComponent("Recordings")
            settings.importRecording(source, hq: hq, root: library)
            let deadline = ProcessInfo.processInfo.systemUptime + 180
            while ProcessInfo.processInfo.systemUptime < deadline {
                if !settings.importing, let job = hq.latest, job.complete || job.failed { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let job = hq.latest else { throw CallError(settings.message) }; session = job.directory
            try check(job.complete && !job.failed, "manual import completed through real packaged ASR and fixture LLM: " + job.message)
            let raw = try TranscriptHQDocument.json(job.directory.appendingPathComponent("transcript.json")).0
            let segments = raw["segments"] as? [[String: Any]] ?? []
            let speech = segments.compactMap { $0["text"] as? String }.joined(separator: " ").lowercased()
            try check(speech.contains("programming") || speech.contains("backend"), "real speech was transcribed without an ASR fixture")
            try check(segments.allSatisfy { $0["speaker_id"] as? String != "self" }, "mixed import did not invent the owner's speaker identity")
            for name in ["Транскрипт.md", "Разбор переводов.md", "Переводы.md"] {
                try check(fm.fileExists(atPath: job.directory.appendingPathComponent("Материалы/" + name).path), "material exported: " + name)
            }
            try check(try MeetingRecordingImport.hash(source) == before && MeetingRecordingImport.hash(job.directory.appendingPathComponent("Исходник.wav")) == before, "input and preserved original hashes are unchanged")
            let repeated = try MeetingRecordingImport.prepare(source, root: library)
            try check(repeated.sessionID == job.id && (try fm.contentsOfDirectory(atPath: library.path)).filter { !$0.hasPrefix(".") }.count == 1, "repeated manual selection uses the same meeting folder")
            let settingsFiles = try fm.contentsOfDirectory(atPath: configFile.deletingLastPathComponent().path)
            try check(!settingsFiles.contains { $0.hasPrefix(".processing-") }, "completed processing removed its private configuration snapshot")
        } catch { failure = error.localizedDescription }
        let report: [String: Any] = ["status": failure == nil ? "passed" : "failed", "real_local_asr": true, "llm": "local synthetic CLI", "checks": checks,
            "session": session?.path as Any? ?? NSNull(), "error": failure as Any? ?? NSNull()]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: directory.appendingPathComponent("manual-processing-smoke.json")) }
        print(failure.map { "FAIL: " + $0 } ?? "Passed manual processing smoke (\(checks.count) checks)")
        return failure == nil ? 0 : 1
    }
}
