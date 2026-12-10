import Foundation
import Darwin

enum MeetingAccountStatus: Equatable {
    case unknown, checking, signedOut, signedIn, otherAccount, missing, failed
    var title: String {
        switch self {
        case .unknown: return "Аккаунт ещё не проверен"
        case .checking: return "Проверяю вход…"
        case .signedOut: return "Нужно войти в аккаунт"
        case .signedIn: return "Вход по подписке выполнен"
        case .otherAccount: return "CLI использует другой способ оплаты"
        case .missing: return "Нужно установить программу подключения"
        case .failed: return "Не удалось проверить вход. Попробуй ещё раз."
        }
    }
    static func parse(route: MeetingProcessingRoute, code: Int32, output: String) -> Self {
        if route == .claude {
            guard let data = output.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let loggedIn = json["loggedIn"] as? Bool else { return .failed }
            guard loggedIn else { return .signedOut }
            guard code == 0 else { return .failed }
            return json["authMethod"] as? String == "claude.ai" ? .signedIn : .otherAccount
        }
        let value = output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if code == 0 && value == "logged in using chatgpt" { return .signedIn }
        if code == 0 && value.contains("api key") { return .otherAccount }
        if value.contains("not logged in") { return .signedOut }
        return .failed
    }
}

/// Only official CLI authentication commands. No shell, inherited API secrets,
/// raw auth output in UI/logs, or access to the CLI credential store.
@MainActor final class MeetingAccountProcess {
    struct Result { let code: Int32; let output: String }
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private final class Buffer: @unchecked Sendable {
        let lock = NSLock()
        var data = Data(), ended = false, overflow = false
        func append(_ chunk: Data) {
            lock.lock(); defer { lock.unlock() }
            if chunk.isEmpty { ended = true }
            if data.count + chunk.count > 1_048_576 { overflow = true }
            data.append(chunk.prefix(max(0, 1_048_576 - data.count)))
        }
        func snapshot() -> (String, Bool, Bool) {
            lock.lock(); defer { lock.unlock() }
            return (String(decoding: data, as: UTF8.self), ended, overflow)
        }
    }
    static func environment(_ source: [String: String]) -> [String: String] {
        source.filter { ["HOME", "PATH", "TMPDIR", "LANG", "LC_ALL", "USER", "SHELL"].contains($0.key) }
    }
    static func arguments(_ route: MeetingProcessingRoute, login: Bool) -> [String] {
        route == .claude ? (login ? ["auth", "login", "--claudeai"] : ["auth", "status", "--json"])
            : (login ? ["login"] : ["login", "status"])
    }
    static func loginURL(in text: String) -> URL? {
        let expression = try? NSRegularExpression(pattern: "https://[^\\s<>\"\\u001B]+")
        let range = NSRange(text.startIndex..., in: text)
        for match in expression?.matches(in: text, range: range) ?? [] {
            guard let r = Range(match.range, in: text), let url = URL(string: String(text[r])),
                  let host = url.host?.lowercased(), url.user == nil, url.password == nil,
                  ["auth.openai.com", "chatgpt.com", "claude.ai", "console.anthropic.com", "platform.claude.com"].contains(host) else { continue }
            return url
        }
        return nil
    }
    func submit(code: String) throws {
        guard process.isRunning, !code.isEmpty, code.count < 4096,
              code.rangeOfCharacter(from: .newlines) == nil else { throw CallError("Вставь код входа одной строкой.") }
        try input.fileHandleForWriting.write(contentsOf: Data((code + "\n").utf8))
    }
    func cancel() {
        if process.isRunning {
            process.terminate()
            let child = process
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
        try? input.fileHandleForWriting.close()
    }
    func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message); data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }
    func run(executable: String, arguments: [String], timeout: TimeInterval,
             environment: [String: String] = ProcessInfo.processInfo.environment,
             initialInput: [[String: Any]] = [],
             progress: (String) throws -> Bool = { _ in false }) async throws -> Result {
        let buffer = Buffer()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.environment = Self.environment(environment)
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = input; process.standardOutput = output; process.standardError = output
        output.fileHandleForReading.readabilityHandler = { handle in buffer.append(handle.availableData) }
        defer {
            cancel()
            output.fileHandleForReading.readabilityHandler = nil
            try? output.fileHandleForReading.close()
        }
        try Task.checkCancellation()
        do { try process.run() } catch { throw CallError("Не удалось запустить программу подключения.") }
        for message in initialInput { try send(message) }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            try Task.checkCancellation()
            let (text, ended, overflow) = buffer.snapshot()
            guard !overflow else { throw CallError("Программа подключения вернула слишком большой ответ.") }
            if try progress(text) { return Result(code: 0, output: text) }
            if !process.isRunning && ended { return Result(code: process.terminationStatus, output: text) }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CallError("Время ожидания входа истекло. Попробуй ещё раз.") }
            try await Task.sleep(for: .milliseconds(80))
        }
    }
}
