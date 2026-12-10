import Foundation

enum CallMonitorTests {
    static func run() {
        let check = SelfTests.assert
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("voicelab-monitor-test-" + UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let monitor = CallMonitor(directory: dir, maxFileBytes: 1400, retainedSessions: 2)
        monitor.event(.holdDown) // idle activity must not create a call
        check(!fm.fileExists(atPath: dir.path), "monitor: idle does not create files")
        monitor.start()
        monitor.event(.holdDown, values: [.fifoSeconds: 3.08, .rttMs: .infinity],
                      context: CallMonitorContext(direction: .outgoing, phase: .live))
        monitor.event(.fault, context: CallMonitorContext(failure: .captureBacklog))
        monitor.event(.holdUp)
        monitor.end(cause:.sourceExited,waitForWrites:true)
        do {
            let lines = CallMonitor.latestLines(directory: dir)
            let rows = try lines.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] ?? [:] }
            check(rows.compactMap { $0["event"] as? String } == ["start", "holdDown", "fault", "holdUp", "end"],
                  "monitor: per-call wall and monotonic timeline survives close")
            check((rows.last?["context"] as? [String:String])?["stopCause"] == "sourceExited",
                  "monitor: session end records the exact stop cause")
            let values = rows[1]["values"] as? [String: Double]
            let tags = rows[1]["context"] as? [String: String]
            check(values == ["fifoSeconds": 3.08] && tags?["direction"] == "outgoing" && tags?["phase"] == "live",
                  "monitor: typed safe context, finite values only")
            check(Set(rows.compactMap { $0["session"] as? String }).count == 1 && rows.allSatisfy { $0["elapsed"] is Double && $0["time"] is String },
                  "monitor: stable session ID, monotonic offsets and wall clock")
            guard let file = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first(where: { !$0.lastPathComponent.hasSuffix(".1.jsonl") })
            else { check(false, "monitor: missing file"); return }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("{\"incomplete".utf8))
            try handle.close()
            check(CallMonitor.latestLines(limit: 1, directory: dir) == Array(lines.suffix(1)), "monitor: ignores truncated crash tail")
            let unrelated = dir.appendingPathComponent("personal.txt")
            try Data().write(to: unrelated)
            for _ in 0..<3 {
                Thread.sleep(forTimeInterval: 0.003)
                monitor.start()
                for i in 0..<80 { monitor.event(.sample, values: [.drops: Double(i)]) }
                monitor.end(waitForWrites: true)
            }
            let names = try fm.contentsOfDirectory(atPath: dir.path)
            check(names.filter { $0.hasSuffix(".jsonl") }.count == 4 && names.contains("personal.txt"),
                  "monitor: retains two bounded segments per recent session, leaves unrelated files")
            check(CallMonitor.latestLines(limit: 1, directory: dir).last?.contains("\"end\"") == true && !monitor.writingFailed,
                  "monitor: newest session includes end")
            var permissions = try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber
            check(permissions?.intValue == 0o700, "monitor: session directory is private")
            if let name = names.first(where: { $0.hasSuffix(".jsonl") }) {
                permissions = try fm.attributesOfItem(atPath: dir.appendingPathComponent(name).path)[.posixPermissions] as? NSNumber
                check(permissions?.intValue == 0o600, "monitor: session file is private")
            }
        } catch { check(false, "monitor: filesystem test failed") }
    }
}
