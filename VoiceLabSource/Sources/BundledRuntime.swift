import Foundation

/// The installer supplies only service Python. Models and provider connections
/// are managed by the user; explicit developer overrides keep precedence.
enum BundledRuntime {
    static var root: URL? { Bundle.main.resourceURL?.appendingPathComponent("TranscriberRuntime") }
    static var python: String? {
        let candidates = [root?.appendingPathComponent("python/bin/python3").path,
                          "/opt/homebrew/bin/python3", "/usr/bin/python3"].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func toolPATH(inherited: String?) -> String {
        ["/opt/homebrew/bin", "/usr/local/bin", inherited ?? "/usr/bin:/bin"].joined(separator: ":")
    }

    static var externalFFmpeg: URL? {
        let fm = FileManager.default
        let path = toolPATH(inherited: ProcessInfo.processInfo.environment["PATH"])
        return path.components(separatedBy: ":")
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).appendingPathComponent("ffmpeg") }
            .first { candidate in
                var isDirectory = ObjCBool(false)
                return fm.fileExists(atPath: candidate.path, isDirectory: &isDirectory)
                    && !isDirectory.boolValue && fm.isExecutableFile(atPath: candidate.path)
            }
    }
}
