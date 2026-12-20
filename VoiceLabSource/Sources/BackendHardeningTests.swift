import Foundation
import Darwin

/// Offline checks for the 01.12 backend review fixes: recording retention,
/// JSON safety of telemetry, and helper-vs-sibling app ownership.
enum BackendHardeningTests {
    static func run() {
        let check = SelfTests.assert
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("voicelab-retention-" + UUID().uuidString, isDirectory: true)
        let suite = "local.voicelab.qa.retention." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { try? fm.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        do {
            try SessionRecording.prepareRoot(root)
            let mode = (try fm.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber)?.intValue
            check(mode == 0o700, "recordings: root is private to the user")
            let excluded = try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            // Foundation's resource query can report false in a restricted
            // build process even when macOS Time Machine confirms exclusion.
            // Verify the effective state with the system utility, never skip it.
            var confirmedExcluded = excluded == true
            if !confirmedExcluded {
                let utility = Process()
                utility.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
                utility.arguments = ["isexcluded", root.path]
                let output = Pipe()
                utility.standardOutput = output
                utility.standardError = Pipe()
                try utility.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                utility.waitUntilExit()
                confirmedExcluded = utility.terminationStatus == 0 &&
                    String(decoding: data, as: UTF8.self).hasPrefix("[Excluded]")
            }
            check(confirmedExcluded, "recordings: root excluded from backups")

            func session(_ name: String, manifest: Bool, complete: Bool = true) throws -> URL {
                let dir = root.appendingPathComponent(name, isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                if manifest { try JSONSerialization.data(withJSONObject: ["complete": complete]).write(to: dir.appendingPathComponent("manifest.json")) }
                return dir
            }
            let recordingDir = try session("recording", manifest: true)
            let foreignDir = try session("foreign", manifest: false)
            let activeDir = try session("active", manifest: true, complete: false)
            var removed: [URL] = []
            // Pretend we are 31 days in the future: everything is "old".
            let future = Date().addingTimeInterval(31 * 86_400)
            check(RecordingRetention.stored(in: defaults) == .month, "recordings: existing installations default to 30 days")
            SessionRecording.pruneExpired(in: root, now: future, defaults: defaults) { removed.append($0) }
            check(removed.map(\.lastPathComponent) == [recordingDir.lastPathComponent],
                  "recordings: only expired sessions written by the recorder are pruned")
            check(!removed.contains { $0.lastPathComponent == foreignDir.lastPathComponent }, "recordings: unrelated folders are never touched")
            check(!removed.contains { $0.lastPathComponent == activeDir.lastPathComponent }, "recordings: unfinished recordings are never pruned")
            removed.removeAll()
            SessionRecording.pruneExpired(in: root, now: Date(), defaults: defaults) { removed.append($0) }
            check(removed.isEmpty, "recordings: fresh sessions are kept")
            let created = try recordingDir.resourceValues(forKeys: [.creationDateKey]).creationDate!
            for policy in RecordingRetention.allCases {
                policy.persist(in: defaults)
                check(RecordingRetention.stored(in: defaults) == policy, "recordings: retention choice persists: \(policy.rawValue)")
                let days = policy == .forever ? 10_000 : policy.rawValue
                var before: [URL] = [], after: [URL] = []
                SessionRecording.pruneExpired(in: root, now: created.addingTimeInterval(Double(days) * 86_400 - 1), defaults: defaults) { before.append($0) }
                SessionRecording.pruneExpired(in: root, now: created.addingTimeInterval(Double(days) * 86_400 + 1), defaults: defaults) { after.append($0) }
                check(before.isEmpty && after.map(\.lastPathComponent) == (policy == .forever ? [] : [recordingDir.lastPathComponent]),
                      "recordings: exact retention boundary and no-delete policy: \(policy.rawValue)")
            }
            defaults.set("invalid", forKey: RecordingRetention.storageKey)
            check(RecordingRetention.stored(in: defaults) == .forever, "recordings: unreadable policy cannot accidentally enable deletion")
            defaults.set(45, forKey: RecordingRetention.storageKey)
            check(RecordingRetention.stored(in: defaults) == .forever, "recordings: unknown policy preserves recordings")
            RecordingRetention.month.persist(in: defaults)
            let lock = open(recordingDir.appendingPathComponent(".voicelab.lock").path, O_RDWR | O_CREAT, 0o600)
            check(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0, "recordings: processor lock fixture acquired")
            if lock >= 0 {
                defer { flock(lock, LOCK_UN); close(lock) }
                let locked = SessionRecording.pruneExpired(in: root, now: future, defaults: defaults) { _ in }
                check(locked.isEmpty, "recordings: a meeting being processed is retained")
            }
        } catch {
            check(false, "recordings: retention fixture failed: \(error)")
        }

        let unsafe: [String: Any] = ["ms": Double.nan, "nested": ["x": Double.infinity, "ok": 1.5], "list": [Double.nan, 2.0]]
        let safe = SessionRecording.jsonSafe(unsafe)
        check(JSONSerialization.isValidJSONObject(safe), "recordings: non-finite telemetry cannot crash JSON encoding")

        let previous = Source.isRegularApp
        defer { Source.isRegularApp = previous }
        let chrome = Source(id: 100, name: "Chrome", bundle: "com.google.Chrome")
        Source.isRegularApp = { $0 == 200 }
        check(!chrome.ownsProcess(pid: 200, bundleID: "com.google.Chrome.canary"),
              "capture: a sibling Dock app sharing the bundle prefix is not a helper")
        check(chrome.ownsProcess(pid: 300, bundleID: "com.google.Chrome.helper.renderer"),
              "capture: real helpers of the selected app are still captured")

        let slots: [String: KeyStore.SmokeKeyAccess] = ["a": .available("sk-revoked"), "b": .available("sk-other"),
                                                        "c": .missing, "d": .unavailable(-25293), "e": .available("sk-revoked")]
        check(KeyStore.revokedCopies(of: "sk-revoked", in: ["a", "b", "c", "d", "e"]) { slots[$0] ?? .missing } == ["a", "e"],
              "keychain: disconnect removes only legacy copies of the same key")
        check(KeyStore.revokedCopies(of: "", in: ["a"]) { slots[$0] ?? .missing }.isEmpty,
              "keychain: nothing is removed when no key was loaded")
        check(StreamingHTTP.retryable(status: 429) && StreamingHTTP.retryable(status: 503) &&
              !StreamingHTTP.retryable(status: 401) && !StreamingHTTP.retryable(status: 400),
              "network: only rate limits and server errors are retried, never auth or bad requests")
        check(StreamingHTTP.retryable(URLError(.timedOut)) && !StreamingHTTP.retryable(CallError("x")) &&
              !StreamingHTTP.retryable(URLError(.cancelled)),
              "network: transient transport errors retry, cancellation does not")
        check(StreamingHTTP.delay(attempt: 0, retryAfter: nil) == 0.4 && StreamingHTTP.delay(attempt: 1, retryAfter: nil) == 1.2 &&
              StreamingHTTP.delay(attempt: 0, retryAfter: "30") == 30 && StreamingHTTP.delay(attempt: 0, retryAfter: "1") == 1,
              "network: backoff preserves Retry-After for the caller to enforce its budget")
        let frame = Data((0..<40_000).map { UInt8($0 % 251) })
        var other = frame; other[0] ^= 0xFF
        check(ProviderEventLedger.digest(frame) == ProviderEventLedger.digest(frame) &&
              ProviderEventLedger.digest(frame) != ProviderEventLedger.digest(other) &&
              ProviderEventLedger.digest(frame) != ProviderEventLedger.digest(frame.prefix(39_998)),
              "events: large audio frames keep exact-replay identity with a bounded hash")
        var history = TranscriptHistory()
        let chunk = String(repeating: "я", count: 1_000)
        for _ in 0..<300 { history.append(chunk, direction: .incoming, translated: false) }
        check(history.truncated && history.incomingOriginal.count <= 240_000 && history.incomingOriginal.count >= 200_000,
              "transcript: long calls stay bounded without per-delta full recounts")
        let leaked = Wire.redactSecrets("invalid_api_key: Incorrect API key provided: sk-proj-****abcd. Token abcdefghijklmnopqrstuvwxyz0123456789")
        check(!leaked.contains("abcd") && !leaked.contains("0123456789") && leaked.contains("invalid_api_key"),
              "errors: masked and raw keys are redacted, the error code stays readable")
    }
}
