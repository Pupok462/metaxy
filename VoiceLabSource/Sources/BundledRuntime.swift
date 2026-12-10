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
}
