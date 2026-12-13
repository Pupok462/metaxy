import AppKit

/// Real attached file pages, isolated process and preferences. Never starts a job,
/// captures audio, initializes devices or contacts a provider.
@MainActor enum FilePagesUISmoke {
    private struct Row: Codable { let role: String, label: String, value: String }
    private struct Snapshot: Codable { let trusted: Bool; let rows: [Row]; let pressStatus: Int32? }
    private struct Report: Encodable {
        var status = "running"
        var checks: [String] = []
        var screens: [String: [String]] = [:]
        var error: String?
    }
    private static func accessibility(press: String? = nil) async throws -> Snapshot {
        guard let executable = Bundle.main.executableURL else { throw CallError("Missing fixture executable") }
        let pid = getpid()
        let data = try await Task.detached {
            let process = Process(), pipe = Pipe()
            process.executableURL = executable
            process.arguments = ["--v2-orb-ax", String(pid)] + (press.map { [$0, "last"] } ?? [])
            process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            try process.run()
            let result = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CallError("AX child failed") }
            return result
        }.value
        return try JSONDecoder().decode(Snapshot.self, from: data)
    }
    static func run(directory: URL) async -> Int32 {
        var report = Report()
        func write() throws {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: directory.appendingPathComponent("file-pages.json"), options: .atomic)
        }
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw CallError(label) }; report.checks.append(label)
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(450)) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard NativeUISmoke.hasWindowServer, let screen = NSScreen.main else { throw CallError(NativeUISmoke.unavailable) }
            NSApp.setActivationPolicy(.accessory)
            NSApp.appearance = NSAppearance(named: .darkAqua)
            let suite = "local.voicelab.qa.file-pages." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(["stage": "complete", "step": "orb"], forKey: FirstLaunchProgress.key)
            defaults.set(NSStringFromPoint(CGPoint(x: screen.visibleFrame.midX + 190, y: screen.visibleFrame.midY + 140)), forKey: "studio.panel.topRight")
            defaults.set(directory.appendingPathComponent("fixture-processors.json").path, forKey: "VOICE_LAB_PROCESSOR_CONFIG")
            let vm = Interpreter(notebookReview: NotebookReview(archive: directory.appendingPathComponent("fixture-review.json")), defaults: defaults)
            let owner = StudioApplication(vm: vm, defaults: defaults, presentationFixture: true)
            let controls = owner.firstLaunchFixture()
            defer { controls.cleanup() }
            let file = FileDropController.shared
            file.prepare([directory.appendingPathComponent("direct.mp4")], hq: vm.transcriptHQ)
            file.target = "ru"; file.subtitleLanguage = "target"; file.burnSubtitles = false
            controls.settings(.records); controls.pages.start(.videoFile)
            await settle()
            guard let window = controls.remote() else { throw CallError("Missing fixture window") }
            func snapshot(_ name: String) async throws -> [Row] {
                await settle()
                let ax = try await accessibility()
                try check(ax.trusted, name + ": AX available")
                report.screens[name] = ax.rows.map { [$0.role, $0.label, $0.value].joined(separator: " | ") }
                try await TranscriptHQTests.screenshot(window, name: name, directory: directory)
                try write()
                return ax.rows
            }
            func contains(_ rows: [Row], _ title: String) -> Bool {
                let label = L10n.text(title)
                return rows.contains { $0.label == label || $0.label.hasPrefix(label + ",") || $0.value == label }
            }
            func press(_ title: String) async throws {
                let rows = try await accessibility().rows
                let text = L10n.text(title)
                guard let row = rows.first(where: { $0.label == text || $0.label.hasPrefix(text + ",") }) else {
                    throw CallError("Missing control: " + title)
                }
                let ax = try await accessibility(press: row.label)
                try check(ax.pressStatus == 0, "AXPress: " + title)
                await settle()
            }
            let entry = try await snapshot("video-types")
            try check(!contains(entry, "Обработать") && !contains(entry, "Язык файла") && !contains(entry, "Другой файл"), "video entry has only the result choice, no processing action or source controls")
            for title in ["Текст с разметкой", "Субтитры", "Многоголосый перевод"] { try check(contains(entry, title), "video choice: " + title) }
            try await press("Субтитры")
            try check(controls.pages.page == .videoProcessing(.subtitles), "subtitles opens a separate processing page")
            let subtitles = try await snapshot("video-subtitles")
            try check(contains(subtitles, "Обработать") && contains(subtitles, "Язык субтитров") && contains(subtitles, "Вшить субтитры в видео") && !contains(subtitles, "Дополнительно"), "subtitles exposes language, burn switch and processing")
            try await press("Вшить субтитры в видео")
            try check(file.burnSubtitles, "subtitle switch changes the actual burn option")
            try await press("Язык субтитров")
            try check(controls.pages.page == .fileSubtitles, "subtitle language picker opens")
            try await press("На языке оригинала")
            try check(controls.pages.page == .videoProcessing(.subtitles) && file.subtitleLanguage == "source", "original language selection returns to subtitle settings")
            try await press("Назад"); try await press("Многоголосый перевод")
            let dub = try await snapshot("video-multivoice")
            try check(contains(dub, "Перевести на") && contains(dub, "Вшить субтитры в видео") && !contains(dub, "Дополнительно"), "multivoice has direct settings")
            let job = try JSONSerialization.jsonObject(with: file.job.json()) as! [String: Any]
            try check((job["subtitles"] as? [String: Any])?["language"] as? String == "target", "multivoice captions always use the translation language")
            try await press("Назад"); try await press("Текст с разметкой")
            let text = try await snapshot("video-transcript")
            try check(contains(text, "Обработать"), "video transcript has its own processing action")
            file.prepare([directory.appendingPathComponent("voice.ogg")], hq: vm.transcriptHQ)
            file.preset = .transcript; controls.pages.start(.voiceFile)
            let audio = try await snapshot("audio-transcript")
            try check(contains(audio, "Перевод текста") && contains(audio, "Обработать") && !contains(audio, "Перевести на") && !contains(audio, "Перевод голосом") && !contains(audio, "Язык файла"), "audio shows a transcript with optional translation")
            try await press("Перевод текста")
            let translation = try await snapshot("audio-translation")
            try check(file.preset == .translatedText && contains(translation, "Перевести на") && file.job.modes == ["translate"], "audio translation adds only the target language and translates the processed transcript")
            try await press("Перевод текста")
            try check(file.preset == .transcript, "audio translation can be disabled")
            report.status = "passed"; try write()
            return 0
        } catch {
            report.status = "failed"; report.error = error.localizedDescription; try? write()
            return 1
        }
    }
}
