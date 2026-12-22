import AppKit
import SwiftUI
import CryptoKit

/// Explicit runtime settings. Nothing falls back to the independent live recorder.
struct TranscriptHQConfiguration: Sendable {
    var python: URL
    var script: URL
    var processors: URL?
    var model: URL? = nil
    var language = "auto"
    var speakers = 0
    var stt: STTConfiguration? = nil
    /// Snapshot of the shared model-center selection for every STT adapter.
    var diarization = DiarizationConfiguration()
    /// LLM review of disputed speakers and words (algorithmic attribution always runs).
    var reconcile = true
    var callProcessing = false
    static func configured(environment: [String: String] = ProcessInfo.processInfo.environment,
                           defaults: UserDefaults = .standard) throws -> Self {
        func value(_ key: String) -> String? { environment[key] ?? defaults.string(forKey: key) }
        guard let runtime = value("VOICE_LAB_PYTHON") ?? BundledRuntime.python,
              let script = value("VOICE_LAB_TRANSCRIBE_SCRIPT") ?? Bundle.main.resourceURL?.appendingPathComponent("Transcriber/transcribe.py").path,
              runtime.hasPrefix("/"), script.hasPrefix("/") else {
            throw CallError("Локальный Python не найден. Открой настройки обработки встречи.")
        }
        let saved = MeetingProcessingSettings.configURL
        var configuration = Self(python: URL(fileURLWithPath: runtime), script: URL(fileURLWithPath: script),
                                 processors: value("VOICE_LAB_PROCESSOR_CONFIG").map { URL(fileURLWithPath: $0) }
                                    ?? (FileManager.default.fileExists(atPath: saved.path) ? saved : nil))
        configuration.model = value("VOICE_LAB_ASR_MODEL").flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        configuration.language = value("VOICE_LAB_ASR_LANGUAGE") ?? "auto"
        configuration.speakers = Int(value("VOICE_LAB_ASR_SPEAKERS") ?? "0") ?? 0
        configuration.reconcile = MeetingDiarization.reconcile(defaults)
        configuration.stt = try ModelConnectionsStore.sttConfiguration(for: .meetingTranscription, defaults: defaults)
        if let override = value("METAXY_DIARIZATION_CONFIG") {
            guard let object = try JSONSerialization.jsonObject(with: Data(override.utf8)) as? [String: Any] else {
                throw CallError("Некорректная настройка разделения голосов.")
            }
            var complete = try JSONSerialization.jsonObject(with: JSONEncoder().encode(DiarizationConfiguration())) as! [String: Any]
            complete.merge(object) { _, override in override }
            configuration.diarization = try JSONDecoder().decode(DiarizationConfiguration.self,
                from: JSONSerialization.data(withJSONObject: complete))
        } else if defaults.object(forKey: ModelConnectionsStore.storageKey) == nil,
                  defaults.object(forKey: MeetingDiarization.modeKey) != nil {
            configuration.diarization = try MeetingDiarization.legacyConfiguration(defaults)
        } else {
            configuration.diarization = try ModelConnectionsStore.diarizationConfiguration(defaults: defaults)
        }
        // Preserve a deliberate environment override for legacy deployments
        // until the user saves a connection in the new settings center.
        if defaults.object(forKey: ModelConnectionsStore.storageKey) == nil, let model = value("VOICE_LAB_ASR_MODEL"), !model.isEmpty {
            configuration.stt?.adapter = .whisperCLI
            configuration.stt?.model = model
            configuration.stt?.locale = configuration.language
        }
        try configuration.validate()
        return configuration
    }
    func validate() throws {
        let resolved = script.resolvingSymlinksInPath()
        let live = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/meeting-transcribe").resolvingSymlinksInPath().path
        guard resolved.lastPathComponent == "transcribe.py", ["mt-work", "Transcriber"].contains(resolved.deletingLastPathComponent().lastPathComponent),
              !resolved.path.hasPrefix(live + "/"), FileManager.default.isReadableFile(atPath: resolved.path),
              FileManager.default.isExecutableFile(atPath: python.path) else {
            throw CallError("Встроенный обработчик или локальный Python недоступны. Открой настройки обработки встречи.")
        }
    }
    func arguments(session: URL) -> [String] {
        [script.path, "--voicelab", session.path, "--language", language, "--speakers", String(speakers)]
            + (model.map { ["--model", $0.path] } ?? [])
            + (processors.map { ["--voicelab-processor-config", $0.path] } ?? [])
    }
    /// Call originals use local Whisper and the selected diarization adapter. Translation targets are irrelevant.
    func forCall() -> Self {
        var copy = self
        copy.stt = STTConfiguration(connectionID: stt?.connectionID ?? UUID(), adapter: .whisperCLI,
            model: model?.path ?? (stt?.adapter == .whisperCLI ? stt!.model : "auto"),
            locale: language, incomingLocale: language, timeoutSeconds: 3600)
        copy.callProcessing = true
        copy.reconcile = false
        return copy
    }
    /// Imported files have their own language, independent of either call direction.
    func forFile(in folder: URL) throws -> Self {
        let job = folder.appendingPathComponent(FileJob.fileName)
        guard FileManager.default.fileExists(atPath: job.path) else { return forCall() }
        let manifest = try TranscriptHQDocument.json(folder.appendingPathComponent("manifest.json")).0
        guard manifest["source"] as? String == "manual_import" else { return self }
        let object = try TranscriptHQDocument.json(job).0
        guard let source = object["source_language"] as? String else { return self }
        guard source == "auto" || FileTargetLanguage.all.contains(where: { $0.code == source }) else { throw CallError("Не выбран язык файла.") }
        var copy = self
        if object["modes"] as? [String] == ["subtitles"],
           (object["subtitles"] as? [String: Any])?["language"] as? String == "source" {
            copy.processors = nil
        }
        copy.language = source
        copy.stt?.locale = source
        copy.stt?.incomingLocale = source
        // Apple requires a known locale. Imported files use the existing local
        // multilingual recognizer instead of guessing from the call or Mac language.
        if source == "auto", copy.stt?.adapter == .appleSpeech {
            copy.stt?.adapter = .whisperCLI
            copy.stt?.model = model?.path ?? "auto"
            copy.stt?.executable = ""
            copy.stt?.arguments = []
        }
        return copy
    }
    /// Freeze the selected backend for the whole ASR + LLM attempt. Keeping the
    /// snapshot beside its source preserves relative custom processor paths.
    func frozen() throws -> (Self, URL?) {
        guard let processors else { return (self, nil) }
        let data: Data
        do { data = try TranscriptHQDocument.json(processors).1 }
        catch {
            guard callProcessing else { throw error }
            var copy = self; copy.processors = nil
            return (copy, nil)
        }
        let snapshot = processors.deletingLastPathComponent().appendingPathComponent(".processing-" + UUID().uuidString + ".json")
        do {
            try data.write(to: snapshot, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshot.path)
        } catch {
            try? FileManager.default.removeItem(at: snapshot)
            guard callProcessing else { throw error }
            var copy = self; copy.processors = nil
            return (copy, nil)
        }
        var copy = self; copy.processors = snapshot
        return (copy, snapshot)
    }
    /// Child-only credentials: no inherited API keys, no secrets in argv/files/logs.
    func childEnvironment(allowsCloud: Bool, inherited: [String: String] = ProcessInfo.processInfo.environment,
                          credential: (String) -> String?) throws -> [String: String] {
        let allowed = ["HOME", "PATH", "TMPDIR", "LANG", "LC_ALL", "USER", "SHELL"]
        var environment = inherited.filter { allowed.contains($0.key) }
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", environment["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        guard ["sherpaONNX", "command", "disabled"].contains(diarization.adapter) else {
            throw CallError("Некорректная настройка разделения голосов.")
        }
        environment["METAXY_DIARIZATION_CONFIG"] = String(decoding: try JSONEncoder().encode(diarization), as: UTF8.self)
        environment["METAXY_RECONCILE"] = reconcile ? "1" : "0"
        if let stt {
            try ModelConnectionsStore.validateSTT(stt)
            let host = URL(string: stt.endpoint)?.host?.lowercased() ?? ""
            let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
            guard stt.adapter != .openAITranscription || local || allowsCloud else {
                throw CallError("WAV сохранены. Нет согласия на передачу записи в выбранный STT API.")
            }
            let key = stt.keychainReference.flatMap(credential) ?? ""
            environment.merge(try STTRuntime.environment(configuration: stt, credential: key, inherited: environment)) { _, new in new }
        }
        guard let processors else { return environment }
        do {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: processors)) as? [String: Any]
            guard let backends = object?["backends"] as? [String: [String: Any]] else { throw CallError("Некорректная конфигурация обработчиков.") }
            // Call learning uses only the default backend. Other automatic
            // processors remain available to imported-file jobs.
            var configurations: [[String: Any]] = []
            let defaultBackend = object?["default_backend"] as? String
            func select(_ selection: Any?) {
                if let inline = selection as? [String: Any] { configurations.append(inline); return }
                let name = selection as? String ?? "default"
                if let key = name == "default" ? defaultBackend : name, let backend = backends[key] { configurations.append(backend) }
            }
            select("default")
            for path in (callProcessing ? [] : object?["processors"] as? [String] ?? []) {
                let root = processors.deletingLastPathComponent().resolvingSymlinksInPath()
                let file = root.appendingPathComponent(path).resolvingSymlinksInPath()
                guard file.path.hasPrefix(root.path + "/"),
                      let spec = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else { throw CallError("Некорректная конфигурация обработчика.") }
                guard spec["trigger"] as? String == "auto" else { continue }
                if spec["command"] != nil {
                    if !allowsCloud { throw CallError("Обработка не запущена · WAV сохранены. Нет согласия на анализ внешним обработчиком.") }
                } else { select(spec["backend"]) }
            }
            for backend in configurations where (backend["enabled"] as? Bool) != false {
                let kind = backend["type"] as? String
                let endpoint = (backend["base_url"] as? String).flatMap(URL.init(string:))
                let local = kind == "local" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(endpoint?.host?.lowercased() ?? "")
                guard allowsCloud || local else { throw CallError("Обработка не запущена · WAV сохранены. Нет согласия на анализ выбранным провайдером.") }
                guard kind == "api" else { continue }
                guard let provider = backend["provider"] as? String,
                      !provider.isEmpty, provider.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" }),
                      let name = backend["credential_env"] as? String,
                      name == "VOICE_LAB_LLM_KEY_" + provider.uppercased() else {
                    throw CallError("Некорректное имя ключа обработчика.")
                }
                if let key = credential(provider), !key.isEmpty { environment[name] = key }
            }
        } catch {
            guard callProcessing else { throw error }
            // Optional learning must not block local call ASR or gain credentials
            // when the selected external processor has no separate consent.
            environment = environment.filter { !$0.key.hasPrefix("VOICE_LAB_LLM_KEY_") }
            environment["METAXY_CALL_LEARNING"] = "0"
        }
        return environment
    }
    /// Resolve once the job reaches the front of the queue, against the frozen
    /// settings. Probe with no secrets to keep local jobs free of prompts.
    func fileEnvironment(folder: URL, credential: (String) -> String?, confirm: () -> Bool) throws -> [String: String] {
        func prepare(_ external: Bool, _ read: (String) -> String?) throws -> [String: String] {
            var values = try FileJob.environment(folder: folder, allowsCloud: external, credential: read)
            values.merge(try childEnvironment(allowsCloud: external, credential: read)) { _, new in new }
            return values
        }
        let external = (try? prepare(false, { _ in nil })) == nil
        if external {
            // Validate before asking, so a malformed configuration never looks like a consent failure.
            _ = try prepare(true, { _ in "preflight" })
            guard confirm() else { throw CancellationError() }
        }
        return try prepare(external, credential)
    }
}

struct TranscriptHQProgress: Equatable, Sendable {
    let stage: String
    let status: String
    let fraction: Double
    var detail = ""
    var stageFraction: Double?
    static func parse(_ data: Data, sessionID: UUID) -> Self? {
        guard let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              row["event"] as? String == "voicelab_progress",
              (row["session_id"] as? String).flatMap(UUID.init(uuidString:)) == sessionID,
              let stage = row["stage"] as? String, let status = row["status"] as? String,
              ["running", "complete", "error", "busy"].contains(status),
              let fraction = row["progress"] as? Double, fraction.isFinite, (0...1).contains(fraction),
              fraction != 1 || (stage == "complete" && status == "complete") else { return nil }
        let detail = (row["detail"] as? String).map { String($0.prefix(300)) } ?? ""
        let stageFraction = row["stage_fraction"] as? Double
        if let stageFraction, !(0...1).contains(stageFraction) { return nil }
        return Self(stage: stage, status: status, fraction: fraction, detail: detail, stageFraction: stageFraction)
    }
    var message: String {
        if stage.hasPrefix("diarization:") { return "Разделяем голоса и распознаём реплики" }
        switch stage {
        case "complete": return "Транскрипт готов"
        case "transcript-ready", "transcript-cached", "backend-probe": return "Транскрипт готов · готовим дополнительные материалы"
        case "processor:reconcile": return "Сверяем голоса и спорные слова"
        case "align": return "Сопоставляем текст и голоса"
        case "processor:clean": return "Причесываем текст"
        case "processor:review": return "Готовим разбор"
        case "processor:learning": return "Готовим разбор переводов"
        case "processors-failed": return "Транскрипт готов, разбор нет"
        case "busy": return "Эта запись уже обрабатывается"
        case "file:cues": return "Готовим реплики"
        case "file:translate": return "Переводим"
        case "file:subtitles": return "Делаем субтитры"
        case "file:dub": return "Озвучиваем перевод"
        case "file-complete": return "Готово · результат в папке «Материалы»"
        case "file-failed": return detail.isEmpty ? "Транскрипт готов, перевод или озвучка нет" : detail
        case _ where stage.hasPrefix("diarize"): return "Разделяем голоса"
        default: return status == "error" ? "Обработка не завершена" : "Распознаём запись"
        }
    }
}

struct TranscriptHQDocument {
    struct Segment: Identifiable {
        var id: String
        var milliseconds: Double
        var speaker: String
        var raw: String
        var clean: String
    }
    var segments: [Segment] = []
    var cleanAvailable = false
    var cleanStatus = "Причесанный текст ещё не готов"
    var review = ""
    var reviewStatus = "Разбор ещё не готов"
    var reconciled = false
    var reconcileStatus = "Сверка спорных мест ещё не выполнена"
    var unresolvedSpeakers = 0
    /// Partial results that remain usable: diarization or reconcile did not finish.
    var warning = ""
    var qualityStatus = ""
    var error = ""
    struct LiveText: Identifiable {
        let id: String
        let title: String
        var text: String
    }
    var liveText: [LiveText] = []
    static func readLiveText(session: URL, sessionID: UUID) -> [LiveText] {
        let file = session.appendingPathComponent("live-text.jsonl")
        guard (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1_024 * 1_024,
              let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { return [] }
        var result: [LiveText] = []
        for line in text.split(separator: "\n") {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  (row["session_id"] as? String).flatMap(UUID.init(uuidString:)) == sessionID,
                  let kind = row["kind"] as? String, ["source", "translation"].contains(kind),
                  let delta = row["text"] as? String else { return [] }
            let direction = row["direction"] as? String ?? "unknown"
            let group = direction + ":" + (row["flow"] as? String ?? "unknown") + ":" + kind
            if let index = result.firstIndex(where: { $0.id == group }) { result[index].text += delta }
            else { result.append(.init(id: group, title: (direction == "outgoing" ? "Я" : "Собеседник") + " · " + (kind == "translation" ? "перевод" : "текст приложения"), text: delta)) }
        }
        return result
    }
    static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func json(_ url: URL) throws -> ([String: Any], Data) {
        let data = try Data(contentsOf: url)
        guard data.count <= 64 * 1_024 * 1_024, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CallError("Некорректный файл результата.") }
        return (object, data)
    }
    static func output(_ processor: String, session: URL, rawHash: String, sessionID: UUID) throws -> [String: Any] {
        try outputData(processor, session: session, rawHash: rawHash, sessionID: sessionID).0
    }
    static func outputData(_ processor: String, session: URL, rawHash: String, sessionID: UUID) throws -> ([String: Any], Data, [String: Any]) {
        let base = session.appendingPathComponent("processors/" + processor)
        let (status, _) = try json(base.appendingPathComponent("status.json"))
        guard status["status"] as? String == "complete", status["schema_version"] as? Int == 1,
              status["processor_id"] as? String == processor,
              (status["session_id"] as? String).flatMap(UUID.init(uuidString:)) == sessionID,
              status["transcript_version"] as? String == rawHash,
              let run = status["run_id"] as? String, !run.isEmpty,
              run.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else { throw CallError("Результат не готов или относится к другой версии записи.") }
        let file = base.appendingPathComponent(run + "/" + processor + ".json").resolvingSymlinksInPath()
        guard file.path.hasPrefix(session.resolvingSymlinksInPath().path + "/"),
              let hashes = status["output_sha256"] as? [String: String] else { throw CallError("Неверный путь результата.") }
        let (result, data) = try json(file)
        guard hashes[processor + ".json"] == sha(data), result["schema_version"] as? Int == 1,
              (result["session_id"] as? String).flatMap(UUID.init(uuidString:)) == sessionID else { throw CallError("Проверка результата не пройдена.") }
        return (result, data, status)
    }
    static func speakerName(_ id: String, speakers: [[String: Any]]) -> String {
        let entry = speakers.first { $0["id"] as? String == id }
        if let name = entry?["name"] as? String, !name.isEmpty { return name }
        if let label = entry?["label"] as? String, !label.isEmpty { return label }
        let peers = speakers.filter { $0["id"] as? String != "self" }
        let number = peers.firstIndex { $0["id"] as? String == id }.map { $0 + 1 }
        return id == "self" ? "Я" : peers.count > 1 ? "Собеседник \(number ?? 1)" : "Собеседник"
    }
    static func read(session: URL, sessionID: UUID) -> Self {
        var document = Self()
        document.liveText = readLiveText(session: session, sessionID: sessionID)
        do {
            let (raw, bytes) = try json(session.appendingPathComponent("transcript.json"))
            guard raw["schema_version"] as? Int == 1,
                  (raw["session_id"] as? String).flatMap(UUID.init(uuidString:)) == sessionID,
                  let segments = raw["segments"] as? [[String: Any]] else { throw CallError("Транскрипт принадлежит другой записи или повреждён.") }
            let rawSpeakers = raw["speakers"] as? [[String: Any]] ?? []
            var ids: [String] = []
            var seenIDs = Set<String>()
            for segment in segments {
                guard let id = segment["id"] as? String, seenIDs.insert(id).inserted,
                      let start = segment["start_ms"] as? Double, start.isFinite, start >= 0,
                      let text = segment["text_raw"] as? String, let speaker = segment["speaker_id"] as? String else { throw CallError("Некорректные реплики транскрипта.") }
                ids.append(id)
                document.segments.append(.init(id: id, milliseconds: start, speaker: speakerName(speaker, speakers: rawSpeakers), raw: text, clean: text))
            }
            let rawHash = sha(bytes)
            let quality = raw["quality"] as? [String: Any] ?? [:]
            document.qualityStatus = quality["status"] as? String ?? ""
            var warnings = quality["issues"] as? [String] ?? []
            let diarization = ((raw["provenance"] as? [String: Any])?["diarization"] as? [String: [String: Any]] ?? [:]).values.compactMap { $0["status"] as? String }
            if diarization.contains("models_missing") { warnings.append("модели разделения голосов не найдены") }
            else if diarization.contains("failed") { warnings.append("голоса не разделены") }
            if !FileManager.default.fileExists(atPath: session.appendingPathComponent(FileJob.fileName).path) {
                // Calls show immutable ASR, even if an older clean/reconcile is
                // still stored in the recording's processor history.
                document.cleanStatus = ""
                document.reconcileStatus = ""
                document.reviewStatus = ""
                if let (index, _) = try? json(session.appendingPathComponent("Материалы/.exports.json")),
                   index["pipeline"] as? String == "call-v1",
                   index["transcript_sha256"] as? String == rawHash,
                   (index["session_id"] as? String).flatMap(UUID.init(uuidString:)) == sessionID,
                   let hashes = index["files"] as? [String: String],
                   let artifacts = index["context_artifacts"] as? [String: [String: String]],
                   ["manifest.json", "live-text.jsonl"].allSatisfy({ name in
                       let path = session.appendingPathComponent(name)
                       if !FileManager.default.fileExists(atPath: path.path) { return artifacts[name] == nil }
                       return (try? Data(contentsOf: path)).map { sha($0) == artifacts[name]?["sha256"] } ?? false
                   }),
                   let data = try? Data(contentsOf: session.appendingPathComponent("Материалы/Разбор переводов.md")),
                   sha(data) == hashes["Разбор переводов.md"] {
                    document.review = String(decoding: data, as: UTF8.self)
                }
                document.warning = warnings.joined(separator: " · ")
                return document
            }
            // The derived version after reconcile: every raw segment exactly once, in order.
            var base = segments, baseSpeakers = rawSpeakers, baseHash: String?
            do {
                let (value, data, _) = try outputData("reconcile", session: session, rawHash: rawHash, sessionID: sessionID)
                guard let derived = value["segments"] as? [[String: Any]], let speakers = value["speakers"] as? [[String: Any]] else { throw CallError("Сверка повреждена.") }
                var order: [String] = [], shown: [Segment] = [], derivedIDs = Set<String>()
                for item in derived {
                    guard let id = item["id"] as? String, derivedIDs.insert(id).inserted,
                          let start = item["start_ms"] as? Double, start.isFinite, start >= 0,
                          let speaker = item["speaker_id"] as? String, speakers.contains(where: { $0["id"] as? String == speaker }),
                          let text = item["text"] as? String, let rawText = item["text_raw"] as? String,
                          let sources = item["source_ids"] as? [String], sources.count == 1, ids.contains(sources[0]) else { throw CallError("Сверка ссылается на неизвестные реплики.") }
                    if order.last != sources[0] { order.append(sources[0]) }
                    shown.append(.init(id: id, milliseconds: start, speaker: speakerName(speaker, speakers: speakers), raw: rawText, clean: text))
                }
                guard order == ids else { throw CallError("Сверка потеряла или переставила реплики.") }
                base = derived; baseSpeakers = speakers; baseHash = sha(data)
                document.segments = shown; document.reconciled = true
                document.unresolvedSpeakers = (value["unresolved"] as? [String])?.count ?? 0
                switch (value["llm"] as? [String: Any])?["status"] as? String {
                case "complete": document.reconcileStatus = "Спорные места сверены"
                case "disabled": document.reconcileStatus = "Сверка спорных мест выключена"
                default: document.reconcileStatus = "Спорных мест нет"
                }
            } catch {
                let reason = statusError("reconcile", session: session, sessionID: sessionID, rawHash: rawHash).map(failureText)
                document.reconcileStatus = "Сверка спорных мест не выполнена" + (reason.map { " · " + $0 } ?? "")
                if reason != nil { warnings.append("сверка спорных мест не выполнена (" + reason!.lowercased() + ")") }
            }
            if document.unresolvedSpeakers > 0 { warnings.append("\(document.unresolvedSpeakers) реплик без точного говорящего") }
            do {
                let (clean, _, status) = try outputData("clean", session: session, rawHash: rawHash, sessionID: sessionID)
                // clean names the exact version it changed; it must be the version shown.
                let declared = status["base"] as? [String: Any]
                let expected = declared?["status"] == nil ? declared?["sha256"] as? String : nil
                guard expected == baseHash else { throw CallError("Причесанный текст относится к другой версии.") }
                guard let cleaned = clean["segments"] as? [[String: Any]], cleaned.count == base.count,
                      NSArray(array: clean["speakers"] as? [Any] ?? []).isEqual(to: baseSpeakers) else { throw CallError("Структура причесанного текста изменилась.") }
                for (index, item) in cleaned.enumerated() {
                    var before = base[index], after = item
                    guard let text = after.removeValue(forKey: "text") as? String else { throw CallError("Нет текста реплики.") }
                    before.removeValue(forKey: "text")
                    guard NSDictionary(dictionary: before).isEqual(to: after) else { throw CallError("Время или авторы реплик изменились.") }
                    document.segments[index].clean = text
                }
                document.cleanAvailable = true; document.cleanStatus = "Причесанный текст готов"
            } catch { document.cleanStatus = "Доступен исходный текст · причесанный результат не прошёл проверку или ещё не готов" }
            do {
                let review = try output("review", session: session, rawHash: rawHash, sessionID: sessionID)
                guard document.cleanAvailable, let markdown = review["markdown"] as? String else { throw CallError("Разбор недоступен.") }
                document.review = markdown; document.reviewStatus = "Разбор готов"
            } catch { document.reviewStatus = "Разбор не завершён или не прошёл проверку" }
            document.warning = warnings.joined(separator: " · ")
        } catch { document.error = "Текст пока недоступен: " + error.localizedDescription }
        return document
    }
    /// The short error code of a processor that failed on this transcript version.
    static func statusError(_ name: String, session: URL, sessionID: UUID, rawHash: String) -> String? {
        guard let (status, _) = try? json(session.appendingPathComponent("processors/" + name + "/status.json")),
              status["schema_version"] as? Int == 1, status["processor_id"] as? String == name,
              (status["session_id"] as? String).flatMap(UUID.init(uuidString:)) == sessionID,
              status["transcript_version"] as? String == rawHash, ["error", "blocked"].contains(status["status"] as? String ?? ""),
              let code = (status["error"] as? [String: Any])?["code"] as? String else { return nil }
        return code
    }
    // Do not echo provider output or an untrusted arbitrary error string.
    static func failureText(_ code: String) -> String {
        switch code {
        case "backend_not_configured", "invalid_config": return "Модель разбора не настроена"
        case "missing_credential": return "Нужен ключ выбранного провайдера"
        case "disabled", "unavailable", "model_unavailable": return "Модель разбора недоступна"
        case "timeout": return "Модель разбора не ответила"
        case "http_error", "process_error": return "Ошибка выбранного провайдера"
        case "invalid_output", "output_limit": return "Ответ модели не прошёл проверку"
        default: return "Разбор не завершён"
        }
    }
    static func failureReason(session: URL, sessionID: UUID) -> String {
        guard let (_, raw) = try? json(session.appendingPathComponent("transcript.json")) else { return "Разбор не завершён" }
        for name in ["clean", "review"] {
            guard let code = statusError(name, session: session, sessionID: sessionID, rawHash: sha(raw)),
                  code != "dependency_not_complete", code != "dependency_invalid_status" else { continue }
            return failureText(code)
        }
        return "Разбор не завершён или не прошёл проверку"
    }
}

@MainActor
final class TranscriptHQ: ObservableObject {
    struct Job: Identifiable, Equatable {
        var id: UUID
        var directory: URL
        var fraction: Double = 0
        var message = "Ожидает обработки"
        var complete = false
        var failed = false
        var waitingForManual = false
        var rawAvailable = false
        /// A completed job whose diarization or reconcile pass did not finish.
        var warning = ""
        /// Reason a dropped-file mode (translation, subtitles, dub) did not finish.
        var fileError = ""
        /// The dropped-file outputs were written for this attempt.
        var fileDone = false
        var attemptID = UUID()
        var isFile = false
        var fileName = ""
        var phase = ""
        var phaseStart = 0.0
        var phaseBase = 0.0
        var estimate = ""
        mutating func updateEstimate(_ event: TranscriptHQProgress, now: Double) {
            guard let value = event.stageFraction, value < 1 else {
                phase = ""
                estimate = ""
                return
            }
            if phase != event.stage || value < phaseBase {
                phase = event.stage
                phaseStart = now
                phaseBase = value
                estimate = ""
                return
            }
            let delta = value - phaseBase
            guard delta > 0, now - phaseStart >= 2 else { return }
            let seconds = (now - phaseStart) * (1 - value) / delta
            guard seconds.isFinite, seconds < 864000 else { estimate = ""; return }
            let remaining = max(1, Int(seconds.rounded()))
            estimate = remaining >= 3600
                ? String(format: "≈%d:%02d:%02d", remaining / 3600, remaining / 60 % 60, remaining % 60)
                : String(format: "≈%d:%02d", remaining / 60, remaining % 60)
        }
        var title: String {
            if isFile {
                if failed { return "Ошибка обработки файла" }
                if complete { return "Файл готов" }
                if waitingForManual { return "Ожидает обработки" }
                return "\(Int(fraction * 100))% · " + L10n.text(message)
            }
            return complete || waitingForManual ? "Звонок записан" : failed ? (rawAvailable ? "Транскрипт готов, разбор нет" : "Транскрипт не готов") : "Готовим запись"
        }
    }
    private struct Request {
        let recording: ClosedCallRecording
        let permitsExternalProcessing: Bool
        let fixture: URL?
    }
    @Published private(set) var jobs: [UUID: Job] = [:]
    @Published private(set) var latestID: UUID?
    private var activeFile: UUID?
    private var pendingFiles: [(Request, Bool)] = []
    var latest: Job? { (activeFile ?? latestID).flatMap { jobs[$0] } }
    var queuedCount: Int { pendingFiles.count }
    var onQueuedFileFailure: ((Job) -> Void)?
    private func advanceFile(_ id: UUID) {
        guard activeFile == id else { return }
        activeFile = nil
        guard !pendingFiles.isEmpty else { return }
        if let failed = jobs[id], failed.failed { onQueuedFileFailure?(failed) }
        let (next, cloud) = pendingFiles.removeFirst()
        start(next, allowsCloud: cloud)
    }
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var requests: [UUID: Request] = [:]
    private let openDirectory: (URL) -> Bool
    private let syntheticFixture: URL?
    private let configuration: () throws -> TranscriptHQConfiguration
    private let credentialOverride: ((String) -> String?)?
    private let currentConsent: () -> Bool
    private let fileConsent: @MainActor (String) -> Bool
    private let automaticProcessing: () -> Bool
    init(configuration: @escaping () throws -> TranscriptHQConfiguration = { try .configured() },
         credential: ((String) -> String?)? = nil, syntheticFixture: URL? = nil,
         currentConsent: (() -> Bool)? = nil,
         fileConsent: @escaping @MainActor (String) -> Bool = { _ in false },
         automaticProcessing: @escaping () -> Bool = { MeetingProcessingSettings.automatic() },
         openDirectory: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.configuration = configuration; self.credentialOverride = credential; self.syntheticFixture = syntheticFixture
        self.currentConsent = currentConsent ?? { UserDefaults.standard.bool(forKey: Interpreter.automaticConsentKey) }
        self.automaticProcessing = automaticProcessing
        self.fileConsent = fileConsent; self.openDirectory = openDirectory
    }
    func submit(_ recording: ClosedCallRecording, allowsCloud: Bool = false, permitsExternalProcessing: Bool = true, testFixture: URL? = nil) {
        guard jobs[recording.sessionID] == nil else { return }
        let request = Request(recording: recording, permitsExternalProcessing: permitsExternalProcessing, fixture: testFixture ?? syntheticFixture)
        requests[recording.sessionID] = request
        if recording.complete && !automaticProcessing() {
            var job = Job(id: recording.sessionID, directory: recording.directory)
            job.waitingForManual = true; job.message = "Запись сохранена · нажми «Обработать»"
            jobs[recording.sessionID] = job; latestID = recording.sessionID
            return
        }
        start(request, allowsCloud: allowsCloud)
    }
    func canProcess(_ id: UUID) -> Bool {
        jobs[id]?.waitingForManual == true && tasks[id] == nil && requests[id]?.recording.complete == true
    }
    func isProcessing(_ id: UUID) -> Bool {
        activeFile == id || tasks[id] != nil || pendingFiles.contains { $0.0.recording.sessionID == id }
    }

    /// Explicit import starts even when automatic processing is disabled.
    /// An existing running job is focused, never launched a second time.
    @discardableResult func processManually(_ recording: ClosedCallRecording) -> Bool {
        guard !isProcessing(recording.sessionID) else { return false }
        let request = requests[recording.sessionID] ?? Request(recording: recording, permitsExternalProcessing: true, fixture: syntheticFixture)
        requests[recording.sessionID] = request
        start(request, allowsCloud: true)
        return true
    }
    @discardableResult func process(_ id: UUID) -> Bool {
        guard canProcess(id), let request = requests[id] else { return false }
        start(request, allowsCloud: true)
        return true
    }
    func canRetry(_ id: UUID) -> Bool {
        jobs[id]?.failed == true && tasks[id] == nil && requests[id]?.recording.complete == true
    }
    @discardableResult func retry(_ id: UUID) -> Bool {
        guard canRetry(id), let request = requests[id] else { return false }
        // An explicit retry may use a newly accepted unified grant. Immutable
        // session restrictions (such as app quit) still apply inside start.
        start(request, allowsCloud: true)
        return true
    }
    func canReprocess(_ id: UUID) -> Bool {
        jobs[id]?.complete == true && tasks[id] == nil && requests[id]?.recording.complete == true
    }
    @discardableResult func reprocess(_ id: UUID) -> Bool {
        guard canReprocess(id), let request = requests[id] else { return false }
        // Explicitly use today's model and consent. The backend retains raw ASR
        // and resolves processor revisions against the current configuration.
        start(request, allowsCloud: true)
        return true
    }
    private func start(_ request: Request, allowsCloud: Bool) {
        let recording = request.recording
        let id = recording.sessionID
        var initial = Job(id: id, directory: recording.directory)
        if FileManager.default.fileExists(atPath: recording.directory.appendingPathComponent(FileJob.fileName).path) {
            initial.isFile = true
            let manifest = try? TranscriptHQDocument.json(recording.directory.appendingPathComponent("manifest.json")).0
            initial.fileName = (manifest?["original_import"] as? [String: Any])?["name"] as? String ?? recording.directory.lastPathComponent
            if activeFile != nil {
                initial.message = "В очереди"
                pendingFiles.append((request, allowsCloud))
                jobs[id] = initial
                return
            }
            activeFile = id
        }
        latestID = id
        jobs[id] = initial
        let attemptID = jobs[id]!.attemptID
        guard recording.complete else { fail(id, attemptID: attemptID, "Запись сохранена частично · автоматическая обработка не запущена"); return }
        var snapshot: URL?
        do {
            let configured = try configuration().forFile(in: recording.directory); try configured.validate()
            let (config, file) = try configured.frozen(); snapshot = file
            let permitted = allowsCloud && request.permitsExternalProcessing
            let credential: (String) -> String? = credentialOverride ?? { provider in
                config.callProcessing ? KeyStore.callCredential(provider) : KeyStore.savedCredential(provider)
            }
            var environment: [String: String]
            if initial.isFile {
                environment = try config.fileEnvironment(folder: recording.directory, credential: credential) {
                    permitted && self.fileConsent(initial.fileName)
                }
            } else {
                environment = try config.childEnvironment(allowsCloud: permitted && currentConsent(), credential: credential)
            }
            var arguments = config.arguments(session: recording.directory)
            // This entry is used only by the isolated synthetic fixture. Production
            // submission never supplies a fixture, and cannot set a skip flag.
            if let testFixture = request.fixture {
                let (manifest, _) = try TranscriptHQDocument.json(recording.directory.appendingPathComponent("manifest.json"))
                guard manifest["source"] as? String == "synthetic_fixture" else { throw CallError("Тестовый режим запрещён для живой записи.") }
                arguments += ["--voicelab-test-fixture", testFixture.path]
                environment["VOICELAB_ALLOW_TEST_FIXTURES"] = "1"
            }
            let process = Process(), pipe = Pipe()
            process.executableURL = config.python; process.arguments = arguments
            process.environment = environment
            process.currentDirectoryURL = config.script.deletingLastPathComponent()
            process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            // Consent validation and launch share this MainActor turn, with no
            // suspension where a revoked grant could be replaced by a snapshot.
            TranscriptHQProcessSupervisor.prepare(process: process)
            try process.run()
            let timeoutSeconds = jobs[id]?.isFile == true ? 86_400 : 3_600
            tasks[id] = Task { [weak self, snapshot] in
                defer { if let snapshot { try? FileManager.default.removeItem(at: snapshot) } }
                guard let self else { return }
                let worker = Task.detached(priority: .utility) { [weak self] () -> (Int32, Bool) in
                    var final = false, pending = Data(), oversized = false
                    let status = await TranscriptHQProcessSupervisor.run(process: process, pipe: pipe, timeout: TimeInterval(timeoutSeconds)) { data in
                        pending.append(data)
                        while let end = pending.firstIndex(of: 10) {
                            let line = pending.prefix(upTo: end); pending.removeSubrange(...end)
                            if !oversized, let progress = TranscriptHQProgress.parse(Data(line), sessionID: id) {
                                final = progress.stage == "complete" && progress.status == "complete" && progress.fraction == 1
                                await self?.receive(id, attemptID: attemptID, progress: progress)
                            }
                            oversized = false
                        }
                        if pending.count > 65_536 { pending.removeAll(); oversized = true }
                    }
                    return (status, final)
                }
                let outcome = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                finish(id, attemptID: attemptID, exitCode: outcome.0, terminalComplete: outcome.1)
            }
        } catch {
            if let snapshot { try? FileManager.default.removeItem(at: snapshot) }
            if initial.isFile && error is CancellationError {
                initial.waitingForManual = true
                initial.message = "Обработка файла отменена"
                jobs[id] = initial
                advanceFile(id)
            } else {
                fail(id, attemptID: attemptID, error.localizedDescription)
            }
        }
    }
    private func fail(_ id: UUID, attemptID: UUID, _ message: String) {
        guard var job = jobs[id], job.attemptID == attemptID else { return }
        job.rawAvailable = TranscriptHQDocument.read(session: job.directory, sessionID: id).error.isEmpty
        job.failed = true; job.message = message; jobs[id] = job
        advanceFile(id)
    }
    func finish(_ id: UUID, attemptID: UUID, exitCode: Int32, terminalComplete: Bool) {
        guard var job = jobs[id], job.attemptID == attemptID, !job.complete, !job.failed else { return }
        let document = TranscriptHQDocument.read(session: job.directory, sessionID: id)
        job.rawAvailable = document.error.isEmpty
        if !job.isFile && exitCode == 0 && terminalComplete && job.rawAvailable {
            job.fraction = 1; job.complete = true; job.message = document.warning.isEmpty ? "Транскрипт готов" : "Транскрипт готов · есть замечания"; job.warning = document.warning
        } else if job.isFile, job.fileDone, [0, 2].contains(exitCode), job.rawAvailable, job.fileError.isEmpty {
            // The final event can precede process exit. Apply the same checks as at next launch.
            job.fileDone = FileJob.hasResult(in: job.directory, id: id, clean: document.cleanAvailable)
            if job.fileDone {
                job.fraction = 1; job.complete = true
                job.warning = document.warning
            } else {
                job.failed = true
                job.fileError = "Проверка результата не пройдена."
                job.message = job.fileError
            }
        } else {
            job.failed = true; job.fraction = min(job.fraction, 0.99)
            job.message = exitCode == 3 ? "Эта запись уже обрабатывается" : job.rawAvailable
                ? TranscriptHQDocument.failureReason(session: job.directory, sessionID: id)
                : "Распознавание не завершено · WAV сохранены"
            if !job.fileError.isEmpty { job.message = job.fileError }
        }
        job.estimate = ""
        if job.failed { job.fileDone = false }
        if job.complete && job.isFile {
            job.message = "Готово · результат в папке «Материалы»"
            _ = openDirectory(job.directory.appendingPathComponent("Материалы", isDirectory: true))
        }
        // Retire this attempt before publishing its terminal, retryable state.
        tasks.removeValue(forKey: id); jobs[id] = job
        advanceFile(id)
    }
    func receive(_ id: UUID, attemptID: UUID, progress: TranscriptHQProgress) {
        guard var job = jobs[id], job.attemptID == attemptID, !job.complete, !job.failed else { return }
        // A stdout success is provisional until exit status and durable files agree.
        if job.isFile { job.updateEstimate(progress, now: ProcessInfo.processInfo.systemUptime) }
        job.fraction = max(job.fraction, min(0.99, progress.fraction)); job.message = progress.message
        if ["transcript-ready", "transcript-cached"].contains(progress.stage) {
            job.rawAvailable = TranscriptHQDocument.read(session: job.directory, sessionID: id).error.isEmpty
        }
        if progress.stage == "file-failed" { job.fileError = progress.message }
        if job.isFile && progress.stage == "file-complete" && progress.status == "running" { job.fileDone = true }
        jobs[id] = job
    }
    /// Notification actions reveal the exact recording folder, without a second app interface.
    @discardableResult func open(_ id: UUID) -> Bool {
        guard let job = jobs[id] else { return false }
        return openDirectory(job.directory)
    }
    /// Discover closed native sessions without replaying capture or cloud work.
    func restoreHistory(in root: URL = SessionRecording.root) {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        for folder in files.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                  let manifest = try? TranscriptHQDocument.json(folder.appendingPathComponent("manifest.json")).0,
                  manifest["schema_version"] as? Int == 1,
                  let id = (manifest["session_id"] as? String).flatMap(UUID.init(uuidString:)), jobs[id] == nil,
                  let closed = manifest["complete"] as? Bool else { continue }
            let recording = ClosedCallRecording(sessionID: id, directory: folder, duration: (manifest["duration_ms"] as? Double ?? 0) / 1_000, complete: closed)
            let document = TranscriptHQDocument.read(session: folder, sessionID: id)
            var job = Job(id: id, directory: folder)
            let jobURL = folder.appendingPathComponent(FileJob.fileName)
            job.isFile = FileManager.default.fileExists(atPath: jobURL.path)
            job.fileName = (manifest["original_import"] as? [String: Any])?["name"] as? String ?? folder.lastPathComponent
            let ready: Bool
            if job.isFile {
                job.fileDone = closed && document.error.isEmpty && FileJob.hasResult(in: folder, id: id, clean: document.cleanAvailable)
                ready = job.fileDone
            } else {
                ready = document.error.isEmpty
            }
            job.complete = ready; job.waitingForManual = closed && !ready; job.failed = !closed && !ready
            job.rawAvailable = document.error.isEmpty; job.fraction = ready ? 1 : 0; job.warning = ready ? document.warning : ""
            job.message = ready ? "Транскрипт готов" : closed ? "Сохранено · можно запустить обработку" : "Незавершённая запись · доступна папка"
            if job.fileDone { job.message = "Готово · результат в папке «Материалы»" }
            jobs[id] = job; requests[id] = Request(recording: recording, permitsExternalProcessing: true, fixture: nil)
            if latestID == nil { latestID = id }
        }
    }
}
