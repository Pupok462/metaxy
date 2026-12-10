import Foundation

struct MeetingModelOption: Identifiable, Equatable {
    let id: String
    let title: String
}

/// Discovery only: no user turns, prompts, completions, or meeting content.
enum MeetingModelCatalog {
    static func options(_ rows: [[String: Any]], id: String, title: String? = nil) throws -> [MeetingModelOption] {
        var seen = Set<String>()
        let result = rows.compactMap { row -> MeetingModelOption? in
            guard row["hidden"] as? Bool != true,
                  let name = row[id] as? String, !name.isEmpty, name.count <= 200,
                  name.rangeOfCharacter(from: .controlCharacters) == nil, seen.insert(name).inserted else { return nil }
            let label = title.flatMap { row[$0] as? String } ?? name
            return MeetingModelOption(id: name, title: label.count <= 200 && label.rangeOfCharacter(from: .controlCharacters) == nil ? label : name)
        }
        guard !result.isEmpty else { throw CallError("Подключение вернуло пустой список моделей.") }
        return result
    }
    static func request(draft: MeetingProcessingDraft, key: String) throws -> URLRequest {
        guard !draft.route.isCLI, var url = URLComponents(string: draft.endpoint),
              let host = url.host, ["http", "https"].contains(url.scheme), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              url.scheme == "https" || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased()),
              key.rangeOfCharacter(from: .controlCharacters) == nil else { throw CallError("Проверь адрес сервера и API-ключ. Для внешнего сервера нужен HTTPS.") }
        url.path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        url.path = "/" + (url.path.isEmpty ? "" : url.path + "/") + (draft.route == .ollama ? "api/tags" : "models")
        guard let address = url.url else { throw CallError("Некорректный адрес сервера.") }
        var request = URLRequest(url: address, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        return request
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    static func http(draft: MeetingProcessingDraft, key: String, session supplied: URLSession? = nil) async throws -> [MeetingModelOption] {
        var request = try request(draft: draft, key: key)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false; configuration.urlCache = nil
        let session = supplied ?? URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { if supplied == nil { session.invalidateAndCancel() } }
        var models: [MeetingModelOption] = [], cursors = Set<String>()
        for _ in 0..<20 {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw CallError("Сервер не вернул список моделей.") }
            guard response.statusCode != 401 && response.statusCode != 403 else { throw CallError("Провайдер не принял API-ключ или запретил доступ к моделям.") }
            guard response.statusCode == 200, data.count <= 8_388_608,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = json[draft.route == .ollama ? "models" : "data"] as? [[String: Any]] else { throw CallError("Не удалось получить каталог моделей. Проверь адрес API и подключение.") }
            models += try options(rows, id: draft.route == .ollama ? "name" : "id")
            guard json["has_more"] as? Bool == true else {
                var seen = Set<String>(); return models.filter { seen.insert($0.id).inserted }
            }
            guard let cursor = json["last_id"] as? String ?? rows.last?["id"] as? String,
                  cursors.insert(cursor).inserted, var url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false) else { break }
            url.queryItems = [URLQueryItem(name: "after", value: cursor)]; request.url = url.url
        }
        throw CallError("Каталог слишком большой или сервер повторяет страницы. Укажи модель вручную в дополнительных настройках.")
    }

    @MainActor static func cli(draft: MeetingProcessingDraft) async throws -> [MeetingModelOption] {
        guard [.codex, .claude].contains(draft.route),
              let executable = MeetingProcessingDraft.findExecutable(draft.executable.isEmpty ? draft.route.rawValue : draft.executable) else { throw CallError("Программа подключения не найдена.") }
        let process = MeetingAccountProcess()
        let claude = draft.route == .claude
        let args = claude ? ["-p", "--safe-mode", "--setting-sources", "", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}", "--tools", "", "--no-session-persistence", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
            : ["-c", "model_provider=\"openai\"", "app-server"]
        let initial: [String: Any] = claude
            ? ["type": "control_request", "request_id": "between-models", "request": ["subtype": "initialize", "hooks": NSNull(), "skills": []]]
            : ["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "between_models", "version": "1.0"]]]
        var initialized = false, handled = 0, requestID = 2, models: [MeetingModelOption] = [], cursors = Set<String>()
        _ = try await process.run(executable: executable, arguments: args, timeout: 30, initialInput: [initial]) { output in
            let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
            for line in lines.dropFirst(handled).dropLast() {
                handled += 1
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                if claude {
                    guard object["type"] as? String == "control_response",
                          let response = object["response"] as? [String: Any], response["request_id"] as? String == "between-models" else { continue }
                    guard response["subtype"] as? String == "success", let result = response["response"] as? [String: Any],
                          let rows = result["models"] as? [[String: Any]] else { throw CallError("Claude Code не вернул каталог моделей. Проверь вход и обновление программы.") }
                    models = try options(rows, id: "value", title: "displayName"); return true
                }
                guard let id = object["id"] as? Int else { continue }
                if id == 1 && !initialized {
                    guard object["result"] != nil else { throw CallError("Codex не поддерживает получение каталога.") }
                    initialized = true
                    try process.send(["method": "initialized", "params": [:]])
                    try process.send(["id": requestID, "method": "model/list", "params": ["limit": 100, "includeHidden": false, "modelProvider": "openai"]])
                } else if id == requestID {
                    guard let result = object["result"] as? [String: Any], let rows = result["data"] as? [[String: Any]] else { throw CallError("Codex не вернул каталог моделей. Проверь вход и обновление программы.") }
                    models += try options(rows, id: "model", title: "displayName")
                    guard let cursor = result["nextCursor"] as? String, !cursor.isEmpty else { return true }
                    guard cursors.insert(cursor).inserted, cursors.count < 20 else { throw CallError("Codex повторяет страницы каталога.") }
                    requestID += 1
                    try process.send(["id": requestID, "method": "model/list", "params": ["limit": 100, "includeHidden": false, "modelProvider": "openai", "cursor": cursor]])
                }
            }
            return false
        }
        guard !models.isEmpty else { throw CallError("Программа не вернула список моделей.") }
        var seen = Set<String>(); return models.filter { seen.insert($0.id).inserted }
    }
}
