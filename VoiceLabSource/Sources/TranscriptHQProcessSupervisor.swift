import Foundation
import Darwin

/// Owns only the Python job launched by TranscriptHQ. No app/audio processes.
enum TranscriptHQProcessSupervisor {
    static func prepare(process: Process) {
        let args = process.arguments ?? []
        // The payload cannot run until run() has verified group ownership.
        // Its stdin remains EOF after the private acknowledgement is consumed.
        process.standardInput = Pipe()
        process.arguments = ["-c", "import os,sys; os.setsid() if os.getpgrp()!=os.getpid() else None; ack=sys.stdin.buffer.read(1); os.execv(sys.executable,[sys.executable]+sys.argv[1:]) if ack == b\'G\' else sys.exit(125)"] + args
    }

    static func run(process: Process, pipe: Pipe, timeout: TimeInterval,
                    grace: TimeInterval = 0.5, pollInterval: TimeInterval = 0.02,
                    beforeAcknowledgement: (() -> Void)? = nil,
                    onData: (Data) async -> Void) async -> Int32 {
        let fd = pipe.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        defer { try? pipe.fileHandleForReading.close() }
        let pid = process.processIdentifier
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        var ownsGroup = false
        var stoppingAt: TimeInterval?
        var killedAt: TimeInterval?
        var timedOut = false
        var acknowledgementFailed = false
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            // setsid is performed before exec. Never signal a group until its
            // identity has been observed while the owned parent is alive.
            if !ownsGroup && process.isRunning && getpgid(pid) == pid {
                ownsGroup = true
                if let gate = process.standardInput as? Pipe {
                    let writer = gate.fileHandleForWriting
                    let gateFD = writer.fileDescriptor
                    // Suppress SIGPIPE only on this job's gate. Foundation's
                    // write(Data) can raise an Objective-C exception on EPIPE.
                    let configured = fcntl(gateFD, F_SETNOSIGPIPE, 1) == 0
                    beforeAcknowledgement?()
                    var byte: UInt8 = 71
                    var written: Int = -1
                    if configured {
                        repeat { written = Darwin.write(gateFD, &byte, 1) }
                        while written < 0 && errno == EINTR
                    }
                    acknowledgementFailed = written != 1
                    // close() is throwing, unlike the legacy closeFile API.
                    try? writer.close()
                } else {
                    acknowledgementFailed = true
                }
            }
            if stoppingAt == nil && (acknowledgementFailed || now >= deadline || Task.isCancelled || !process.isRunning) {
                timedOut = acknowledgementFailed || now >= deadline || Task.isCancelled
                stoppingAt = now
                if ownsGroup { _ = kill(-pid, SIGTERM) }
                else if process.isRunning { process.terminate() }
            }
            if let stop = stoppingAt, now - stop >= max(0, grace), killedAt == nil {
                if ownsGroup { _ = kill(-pid, SIGKILL) }
                else if process.isRunning { _ = kill(pid, SIGKILL) }
                killedAt = now
            }
            // Read at most one chunk per iteration: noisy descendants cannot
            // starve deadline evaluation. EOF is never required for completion.
            let count = read(fd, &bytes, bytes.count)
            if count > 0 { await onData(Data(bytes.prefix(count))) }
            if let killed = killedAt,
               (!process.isRunning && count <= 0) || now - killed >= 1 {
                return timedOut ? -1 : (process.isRunning ? -1 : process.terminationStatus)
            }
            // Drain ordinary buffered output without a polling sleep. Check the
            // monotonic deadline again after each chunk even under constant output.
            if count > 0 { continue }
            // Cancellation must not turn this bounded cleanup into a busy loop.
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.001, pollInterval)) {
                    continuation.resume()
                }
            }
        }
    }
}
