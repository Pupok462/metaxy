import Foundation

/// One durable configuration for the bundled folder pipeline. Secrets live in Keychain.
enum MeetingProcessingSettings {
    static var directory: URL { SessionRecording.root.deletingLastPathComponent().appendingPathComponent("Processing") }
    static var configURL: URL { directory.appendingPathComponent("processors.json") }
    static let automaticKey = "voiceLab.meetings.processAutomatically"
    static func automatic(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: automaticKey) == nil || defaults.bool(forKey: automaticKey)
    }

    static func save(backend: [String: Any], model: String, key: String,
                     to url: URL = configURL, defaults: UserDefaults = .standard,
                     storeKey: (String, String) throws -> Void = { try KeyStore.saveProvider($1, name: $0) },
                     backendID: String = "voicelab", automatically: Bool? = nil) throws {
        guard let provider = backend["provider"] as? String, !provider.isEmpty, provider.count <= 100,
              provider.range(of: "^[A-Za-z0-9_]+$", options: .regularExpression) != nil,
              let name = backend["model"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.count <= 200, name.rangeOfCharacter(from: .controlCharacters) == nil else { throw CallError("Укажи провайдера и модель.") }
        if backend["type"] as? String == "subscription" {
            guard let command = backend["command"] as? [String], let executable = command.first, !executable.isEmpty,
                  !command.contains(where: { $0.contains("\0") }),
                  backend["output"] as? String != "file" || command.contains(where: { $0.contains("{output_file}") }) else { throw CallError("Укажи команду CLI в виде JSON-массива аргументов. Файловый ответ требует {output_file}.") }
            if provider.lowercased() == "claude" || URL(fileURLWithPath: executable).lastPathComponent == "claude" {
                func argument(_ flag: String, equals value: String) -> Bool {
                    let indices = command.indices.filter { command[$0] == flag }
                    return indices.count == 1 && indices[0] + 1 < command.count && command[indices[0] + 1] == value
                }
                guard argument("--setting-sources", equals: ""), argument("--mcp-config", equals: "{\"mcpServers\":{}}"),
                      command.filter({ $0 == "--strict-mcp-config" }).count == 1 else { throw CallError("Для Claude выбери готовый вариант «Claude Code» или укажи изолированные настройки и пустой MCP.") }
            }
        } else {
            guard let value = backend["base_url"] as? String, let endpoint = URL(string: value),
                  ["http", "https"].contains(endpoint.scheme ?? ""), endpoint.host != nil,
                  endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
                  backend["type"] as? String != "api" || endpoint.scheme == "https" || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(endpoint.host?.lowercased() ?? "") else { throw CallError("Укажи адрес сервера без ключа в URL. Внешний API требует HTTPS.") }
        }
        if !model.isEmpty, !FileManager.default.isReadableFile(atPath: model) { throw CallError("Файл модели распознавания недоступен.") }
        var object: [String: Any] = ["schema_version": 1, "processors": [], "backends": [:]]
        if FileManager.default.fileExists(atPath: url.path) {
            object = try TranscriptHQDocument.json(url).0
            guard object["schema_version"] as? Int == 1 else { throw CallError("Неизвестная версия настроек обработки.") }
        }
        var backends = object["backends"] as? [String: Any] ?? [:]
        backends[backendID] = backend
        object["backends"] = backends; object["default_backend"] = backendID
        try SessionRecording.prepareRoot(url.deletingLastPathComponent())
        if !key.isEmpty { try storeKey(provider, key) }
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        if model.isEmpty { defaults.removeObject(forKey: "VOICE_LAB_ASR_MODEL") }
        else { defaults.set(model, forKey: "VOICE_LAB_ASR_MODEL") }
        if let automatically { defaults.set(automatically, forKey: automaticKey) }
    }
}

enum MeetingProcessingRoute: String, CaseIterable, Identifiable {
    case ollama, localOpenAI, api, claude, codex, command
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ollama: return "Локально · Ollama"
        case .localOpenAI: return "Локально · LM Studio / совместимый сервер"
        case .api: return "API · OpenAI compatible"
        case .claude: return "Подписка · Claude Code"
        case .codex: return "Подписка · Codex"
        case .command: return "Другая команда CLI · вручную"
        }
    }
    var isCLI: Bool { [.claude, .codex, .command].contains(self) }
    var backendID: String { "voicelab-" + rawValue }
}

/// The UI and saved configuration share these command templates. No shell or
/// provider call is needed to choose a route; authentication remains in its CLI.
struct MeetingProcessingDraft {
    var route: MeetingProcessingRoute
    var provider: String
    var model = ""
    var endpoint: String
    var executable = ""
    var commandJSON = "[]"
    var fileOutput = false
    init(route: MeetingProcessingRoute) {
        self.route = route
        switch route {
        case .ollama: provider = "ollama"; endpoint = "http://127.0.0.1:11434"
        case .localOpenAI: provider = "lmstudio"; endpoint = "http://127.0.0.1:1234/v1"
        case .api: provider = "openai"; endpoint = "https://api.openai.com/v1"
        case .claude, .codex:
            provider = route.rawValue; endpoint = ""; executable = Self.findExecutable(route.rawValue) ?? ""
        case .command: provider = "custom"; endpoint = ""
        }
    }
    static func findExecutable(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        let candidates = name.contains("/") ? [(name as NSString).expandingTildeInPath] : folders.map { $0 + "/" + name }
        return candidates.first { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
    }
    func backend() throws -> [String: Any] {
        let selectedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard route.isCLI || !selectedModel.isEmpty else { throw CallError("Укажи название установленной модели или ID модели API.") }
        var value: [String: Any] = ["type": route.isCLI ? "subscription" : route == .api ? "api" : "local",
                                    "provider": provider, "model": selectedModel.isEmpty ? "cli-default" : selectedModel,
                                    "timeout_seconds": 300]
        if route == .command {
            guard let data = commandJSON.data(using: .utf8), let args = try JSONSerialization.jsonObject(with: data) as? [String],
                  let first = args.first, !first.isEmpty, !args.contains(where: { $0.contains("\0") }),
                  !fileOutput || args.contains(where: { $0.contains("{output_file}") }) else {
                throw CallError("Укажи команду массивом строк. Для файлового ответа добавь {output_file}.")
            }
            value["command"] = args; value["output"] = fileOutput ? "file" : "stdout"
        } else if route.isCLI {
            guard let path = Self.findExecutable(executable.isEmpty ? route.rawValue : executable) else {
                throw CallError("CLI не найден. Установи его, войди в свой аккаунт и выбери исполняемый файл.")
            }
            var args: [String]
            if route == .claude {
                args = [path, "-p", "--safe-mode", "--setting-sources", "", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}", "--tools", "", "--no-session-persistence", "--output-format", "text"]
                if !selectedModel.isEmpty { args += ["--model", "{model}"] }
            } else {
                args = [path, "--ask-for-approval", "never", "--no-daemon", "exec", "--ignore-user-config", "--ignore-rules", "--ephemeral", "--skip-git-repo-check", "--sandbox", "read-only", "-c", "project_doc_max_bytes=0", "-c", "web_search=\"disabled\"", "-c", "agents.enabled=false", "--disable", "shell_tool", "--disable", "apps", "--disable", "browser_use", "--disable", "computer_use", "--disable", "hooks", "--disable", "plugins", "--enable", "skip_host_skill_discovery"]
                if !selectedModel.isEmpty { args += ["-m", "{model}"] }
                args += ["-o", "{output_file}", "-"]
            }
            value["command"] = args; value["output"] = route == .codex ? "file" : "stdout"
        } else {
            value["base_url"] = endpoint; value["protocol"] = route == .ollama ? "ollama" : "openai"
            if route == .api { value["credential_env"] = "VOICE_LAB_LLM_KEY_" + provider.uppercased() }
        }
        return value
    }
    init(backend: [String: Any]) {
        let provider = backend["provider"] as? String ?? "custom"
        let kind = backend["type"] as? String
        let route: MeetingProcessingRoute = kind == "subscription" ? .command : kind == "api" ? .api : backend["protocol"] as? String == "ollama" ? .ollama : .localOpenAI
        self.init(route: route)
        self.provider = provider; model = backend["model"] as? String ?? ""
        if model == "cli-default" { model = "" }
        endpoint = backend["base_url"] as? String ?? endpoint
        fileOutput = backend["output"] as? String == "file"
        if let args = backend["command"] as? [String] {
            executable = args.first ?? ""
            commandJSON = String(decoding: (try? JSONSerialization.data(withJSONObject: args)) ?? Data(), as: UTF8.self)
            // Keep arbitrary existing commands editable instead of silently
            // replacing their flags with a preset on the next save.
            if let preset = MeetingProcessingRoute(rawValue: provider), [.claude, .codex].contains(preset) {
                var standard = MeetingProcessingDraft(route: preset)
                standard.model = model; standard.executable = executable
                if let generated = try? standard.backend(), generated["command"] as? [String] == args { self.route = preset }
            }
        }
    }
}

/// Shared diarization stage and LLM reconcile pass. Non-secret values in defaults;
/// the child receives them as METAXY_DIARIZATION_CONFIG and METAXY_RECONCILE.
enum MeetingDiarization: String, CaseIterable, Identifiable {
    case bundled, command, off
    var id: String { rawValue }
    static let modeKey = "VOICE_LAB_DIARIZATION_MODE"
    static let commandKey = "VOICE_LAB_DIARIZATION_COMMAND"
    static let reconcileKey = "VOICE_LAB_RECONCILE"
    var title: String {
        switch self {
        case .bundled: return "Встроенная модель"
        case .command: return "Своя программа"
        case .off: return "Выключено"
        }
    }
    static func stored(_ defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: modeKey).flatMap(Self.init(rawValue:)) ?? .bundled
    }
    static func reconcile(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: reconcileKey) == nil || defaults.bool(forKey: reconcileKey)
    }
    /// The configuration JSON for the child, or a user-facing error for an unusable command.
    static func configuration(mode: Self, commandJSON: String) throws -> String {
        switch mode {
        case .bundled: return "{\"adapter\":\"sherpaONNX\"}"
        case .off: return "{\"adapter\":\"disabled\"}"
        case .command:
            guard let data = commandJSON.data(using: .utf8),
                  let argv = try? JSONSerialization.jsonObject(with: data) as? [String], let executable = argv.first,
                  executable.hasPrefix("/"), argv.count <= 257, !argv.contains(where: { $0.contains("\0") }),
                  argv.dropFirst().contains(where: { $0.contains("{audio_file}") }) else {
                throw CallError("Укажи программу разделения голосов JSON-массивом: абсолютный путь и аргументы с {audio_file}.")
            }
            let object: [String: Any] = ["adapter": "command", "executable": executable, "arguments": Array(argv.dropFirst())]
            return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
    }
    static func configuration(_ defaults: UserDefaults = .standard) throws -> String {
        try configuration(mode: stored(defaults), commandJSON: defaults.string(forKey: commandKey) ?? "")
    }
    static func legacyConfiguration(_ defaults: UserDefaults) throws -> DiarizationConfiguration {
        let json = try configuration(defaults)
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        return DiarizationConfiguration(adapter: object["adapter"] as! String,
            executable: object["executable"] as? String ?? "", arguments: object["arguments"] as? [String] ?? [])
    }
    /// Diagnostic only: whether the bundled diarizer and its models are installed.
    static func bundledModelsAvailable(resources: URL? = Bundle.main.resourceURL) -> Bool {
        guard let runtime = resources?.appendingPathComponent("TranscriberRuntime") else { return false }
        return ["sherpa-onnx-diarize-darwin-arm64", "diarization-models/sherpa-onnx-pyannote-segmentation-3-0/model.onnx",
                "diarization-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx"].allSatisfy {
            FileManager.default.fileExists(atPath: runtime.appendingPathComponent($0).path)
        }
    }
}
