import Foundation

/// A complete install owns its Python and baseline models. Explicit developer
/// overrides and saved user connections keep their existing precedence.
enum BundledRuntime {
    static var root: URL? { Bundle.main.resourceURL?.appendingPathComponent("TranscriberRuntime") }
    static var asrModel: URL? {
        guard let url = root?.appendingPathComponent("models/ggml-large-v3-turbo.bin"),
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }
    static var python: String? {
        let candidates = [root?.appendingPathComponent("python/bin/python3").path,
                          "/opt/homebrew/bin/python3", "/usr/bin/python3"].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
