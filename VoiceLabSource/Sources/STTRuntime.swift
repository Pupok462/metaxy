import Foundation

/// One operation owns a validated connection snapshot and its credential.
/// Configuration changes affect the next operation, never an in-flight recording.
struct STTRuntime: Sendable {
    let configuration: STTConfiguration
    let credential: String
    init(configuration: STTConfiguration, credential: String) throws {
        try ModelConnectionsStore.validateSTT(configuration)
        self.configuration = configuration; self.credential = credential
    }
    static func environment(configuration: STTConfiguration, credential: String,
                            inherited: [String: String] = ProcessInfo.processInfo.environment) throws -> [String: String] {
        let allowed = ["HOME", "PATH", "TMPDIR", "LANG", "LC_ALL", "USER", "SHELL"]
        var environment = inherited.filter { allowed.contains($0.key) }
        environment["PYTHONUNBUFFERED"] = "1"; environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["METAXY_STT_CONFIG"] = String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self)
        environment["METAXY_STT_APP"] = Bundle.main.executableURL?.path
        if !credential.isEmpty { environment["METAXY_STT_KEY"] = credential }
        return environment
    }
    func transcribe(_ audio: URL) async throws -> STTResult {
        let environment = try Self.environment(configuration: configuration, credential: credential)
        guard let script = Bundle.main.resourceURL?.appendingPathComponent("Transcriber/stt.py"),
              FileManager.default.isReadableFile(atPath: script.path),
              let python = ["/opt/homebrew/bin/python3", "/usr/bin/python3"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw CallError("Встроенный обработчик распознавания не найден.")
        }
        // Per-chunk timeout is enforced inside the adapter. This outer watchdog
        // also bounds bootstrap and any accidental child/pipe stall.
        let bytes = (try? audio.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let chunks = max(1, Int(ceil(Double(max(0, bytes - 44)) / 48_000 / 300)))
        let timeout = configuration.timeoutSeconds * Double(chunks) + 30
        let operation = Task.detached(priority: .userInitiated) {
            try Self.run(audio, python: python, script: script, environment: environment, timeout: timeout)
        }
        return try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
    }
    private static func run(_ audio: URL, python: String, script: URL, environment: [String: String], timeout: Double) throws -> STTResult {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("between-stt-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let output = folder.appendingPathComponent("result.json"), error = folder.appendingPathComponent("error.txt")
            FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
            FileManager.default.createFile(atPath: error.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let out = try FileHandle(forWritingTo: output), err = try FileHandle(forWritingTo: error)
            defer { try? out.close(); try? err.close() }
            let process = Process(); process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [script.path, audio.path]; process.environment = environment
            process.standardOutput = out; process.standardError = err; process.standardInput = FileHandle.nullDevice
            try process.run()
            defer {
                if process.isRunning {
                    process.terminate()
                    // SIGTERM lets the adapter close Whisper and command workers.
                    let grace = Date().addingTimeInterval(2)
                    while process.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.05) }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    process.waitUntilExit()
                }
            }
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning {
                try Task.checkCancellation()
                if Date() >= deadline {
                    throw CallError("Распознавание превысило время ожидания. WAV сохранён.")
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let data = try Data(contentsOf: error)
                let message = String(decoding: data.prefix(2048), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw CallError(message.isEmpty ? "Не удалось распознать запись." : message)
            }
            guard (try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 8 * 1024 * 1024 else { throw CallError("Ответ распознавания слишком большой.") }
            return try JSONDecoder().decode(STTResult.self, from: Data(contentsOf: output))
    }
}
