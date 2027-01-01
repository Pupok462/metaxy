import Foundation
import Darwin

@MainActor enum ChildProcessLifecycleTests {
    static func run() async {
        func check(_ value: Bool, _ message: String) { SelfTests.assert(value, "child supervision: " + message) }
        let python = ProcessInfo.processInfo.environment["METAXY_SELFTEST_PYTHON"] ?? "/usr/bin/python3"
        let timeout: TimeInterval = 10
        let cleanupMargin: TimeInterval = 4
        func fixture(_ script: String, cancel: Bool = false) async -> (Int32, Data, TimeInterval, pid_t) {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = ["-c", script]
            process.standardOutput = pipe; process.standardError = pipe
            TranscriptHQProcessSupervisor.prepare(process: process)
            do { try process.run() } catch { check(false, "synthetic process starts"); return (-999, Data(), 0, 0) }
            let parent = process.processIdentifier
            // An independent deadline prevents a broken helper from leaving its owned
            // process group alive while the suite waits for the regression to finish.
            let watchdog = DispatchWorkItem {
                if process.isRunning && getpgid(parent) == parent { _ = kill(-parent, SIGKILL) }
            }
            let start = ProcessInfo.processInfo.systemUptime
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout + cleanupMargin + 1, execute: watchdog)
            var output = Data()
            let task = Task {
                await TranscriptHQProcessSupervisor.run(process: process, pipe: pipe, timeout: timeout, grace: 0.2, pollInterval: 0.02) { output.append($0) }
            }
            if cancel { try? await Task.sleep(for: .milliseconds(250)); task.cancel() }
            let status = await task.value
            watchdog.cancel()
            return (status, output, ProcessInfo.processInfo.systemUptime - start, parent)
        }
        let normal = await fixture("print('synthetic-progress', flush=True)")
        check(normal.0 == 0 && String(decoding: normal.1, as: UTF8.self).contains("synthetic-progress"), "normal exit preserves progress (status \(normal.0), elapsed \(normal.2)s, bytes \(normal.1.count))")
        let failed = await fixture("import sys; sys.exit(7)")
        check(failed.0 == 7, "nonzero exit is preserved")
        let large = await fixture("import sys; sys.stdout.write('X' * 100000 + 'END'); sys.stdout.flush()")
        check(large.0 == 0 && large.1.count == 100003 && large.1.suffix(3) == Data("END".utf8), "final buffered progress is fully drained")
        let hanging = """
        import signal, subprocess, sys, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        child = subprocess.Popen([sys.executable, '-c', 'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)'])
        print(child.pid, flush=True)
        time.sleep(60)
        """
        // Model slow startup before the PID is printed. The watchdog must
        // fire after the elapsed limit so its rescue cannot pass this check.
        let timed = await fixture("import time; time.sleep(1.8)\n" + hanging)
        check(timed.0 == -1 && timed.2 < timeout + cleanupMargin && kill(timed.3, 0) == -1, "TERM-ignoring parent times out and is reaped")
        let child = Int32(String(decoding: timed.1, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        check(child != nil, "descendant PID was captured")
        if let child {
            for _ in 0..<50 where kill(child, 0) == 0 { try? await Task.sleep(for: .milliseconds(20)) }
            if kill(child, 0) == 0 {
                // A terminated orphan can remain a zombie briefly until launchd reaps it.
                let ps = Process(), output = Pipe()
                ps.executableURL = URL(fileURLWithPath: "/bin/ps")
                ps.arguments = ["-o", "stat=", "-p", String(child)]
                ps.standardOutput = output; ps.standardError = FileHandle.nullDevice
                do {
                    try ps.run(); ps.waitUntilExit()
                    let state = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    check(state.isEmpty || state.hasPrefix("Z"), "descendant is gone or awaiting zombie reaping")
                } catch { check(false, "descendant state is inspectable") }
            }
        }
        let cancelled = await fixture(hanging, cancel: true)
        check(cancelled.0 == -1 && cancelled.2 < 5 && kill(cancelled.3, 0) == -1, "cancellation terminates and reaps parent")
        let heldPipe = await fixture("import subprocess,sys; subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)']); print('done',flush=True)")
        check(heldPipe.0 == 0 && heldPipe.2 < 5, "exited parent with descendant holding stdout completes")
        let broken = Process(), brokenPipe = Pipe()
        broken.executableURL = URL(fileURLWithPath: python)
        broken.arguments = ["-c", "print('must-not-run', flush=True)"]
        broken.standardOutput = brokenPipe; broken.standardError = brokenPipe
        TranscriptHQProcessSupervisor.prepare(process: broken)
        do {
            try broken.run()
            var output = Data()
            let result = await TranscriptHQProcessSupervisor.run(process: broken, pipe: brokenPipe, timeout: 1, grace: 0.2, pollInterval: 0.02, beforeAcknowledgement: {
                _ = kill(broken.processIdentifier, SIGKILL)
                broken.waitUntilExit()
            }) { output.append($0) }
            check(result == -1 && output.isEmpty, "closed bootstrap pipe reports failure without SIGPIPE or starting payload")
        } catch { check(false, "broken bootstrap fixture starts") }
    }
}
