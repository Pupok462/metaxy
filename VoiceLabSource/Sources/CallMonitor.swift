import Foundation

struct CallMonitorContext {
    var direction: Direction? = nil
    var engine: VoiceEngine? = nil
    var phase: Phase? = nil
    var fastRoute: FastTalkRoute? = nil
    var failure: DiagnosticFailure? = nil
    var recovery: RecoveryReason? = nil
    var outMode: OutgoingMode? = nil
    var inMode: ListeningMode? = nil

    var callInput: CallInputRoute? = nil

    fileprivate var tags: [String: String] {
        let values: [String: String?] = [
            "direction": direction?.rawValue, "engine": engine?.rawValue,
            "phase": phase.map { String(describing: $0) }, "fastRoute": fastRoute.map { String(describing: $0) },
            "failure": failure?.rawValue, "recovery": recovery.map { String(describing: $0) },
            "callInput": callInput?.rawValue, "outMode": outMode?.rawValue, "inMode": inMode?.rawValue
        ]
        return values.compactMapValues { $0 }
    }
}

/// Local diagnostic telemetry. No public event API accepts caller-provided text.
final class CallMonitor {
    enum StopCause: String { case manual, appQuit, sourceExited, meetingEnded }
    enum Event: String { case start, end, callInputChanged, holdDown, holdUp, modeChange, interrupt, warmReady, warmFailed, fault, recovered, sample, stall, routeChange, modelChange, retryScheduled }
    enum Metric: String {
        case outPhase, inPhase, fastRoute, outEngine, inEngine, outMode, inMode
        case fifoSeconds, fifoPeakSeconds, outputQueueSeconds, inputQueueMs, sendMs, rttMs, pingFailures, drops
        case sentSeconds, receivedSeconds, voicedSeconds, providerGapSeconds, firstVoiceSeconds, firstRenderSeconds
        case faultCode, recoveryCode, isHeld, wireGeneration, playbackGapSeconds, pendingSendMs
        case capturedVoiceSeconds, capturedQuietSeconds, captureGapP95Ms, inputLevel, outputLevel, retryDelaySeconds, subtitles
        case sendPeakMs, inputQueuePeakMs, rttSamples, hasRoute, isMuted, isWaitingForSpeech, renderedVoice, warmMs, osError
    }

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LiveCallTranslator/Monitor", isDirectory: true)
    private struct Session {
        let id = UUID()
        let date = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
    }
    private struct Entry {
        let session: Session
        let time = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let event: Event
        let values: [Metric: Double]
        let tags: [String: String]
        var skipped = 0
    }
    private let root: URL
    private let maxBytes: UInt64
    private let retention: Int
    private let lock = NSLock()
    private var active: Session?
    private var pending = [Entry]()
    private var busy = false
    private var skipped = 0
    private var failure = false
    var writingFailed: Bool { lock.withLock { failure } }
    private let io = DispatchQueue(label: "VoiceLab.call-monitor", qos: .utility)
    private let fm = FileManager.default
    private let version = String((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev").prefix(64))
    private let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(directory: URL = CallMonitor.directory, maxFileBytes: UInt64 = 2_000_000, retainedSessions: Int = 12) {
        root = directory
        maxBytes = max(1024, maxFileBytes)
        retention = max(1, retainedSessions)
    }
    func start() {
        lock.withLock {
            guard active == nil else { return }
            let session = Session()
            active = session
            enqueue(Entry(session: session, event: .start, values: [:], tags: [:]))
        }
    }
    func event(_ kind: Event, values: [Metric: Double] = [:], context: CallMonitorContext = .init()) {
        guard kind != .start && kind != .end else { return }
        let tags = context.tags
        lock.withLock {
            guard let active else { return }
            enqueue(Entry(session: active, event: kind, values: values, tags: tags))
        }
    }
    func end(cause: StopCause = .manual, waitForWrites: Bool = false) {
        lock.withLock {
            if let active { enqueue(Entry(session: active, event: .end, values: [:], tags: ["stopCause":cause.rawValue])) }
            active = nil
        }
        if waitForWrites { flush() }
    }
    func flush() { io.sync {} }

    // Called under lock. Backpressure on the diagnostic disk must never block capture.
    private func enqueue(_ input: Entry) {
        if pending.count >= 512 {
            if input.event == .sample { skipped += 1; return }
            let oldest = pending.firstIndex { $0.event == .sample }
                ?? pending.firstIndex { $0.event != .start && $0.event != .end } ?? 0
            let evicted = pending.remove(at: oldest)
            skipped += 1 + evicted.skipped
        }
        var entry = input
        entry.skipped = skipped
        skipped = 0
        pending.append(entry)
        if !busy {
            busy = true
            io.async { self.drain() }
        }
    }
    private func drain() {
        while true {
            let batch: [Entry] = lock.withLock {
                guard !pending.isEmpty else { busy = false; return [] }
                let next = pending
                pending.removeAll(keepingCapacity: true)
                return next
            }
            if batch.isEmpty { return }
            for entry in batch {
                do { try write(entry); lock.withLock { failure = false } }
                catch { lock.withLock { failure = true } }
            }
        }
    }
    private func write(_ entry: Entry) throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let date = iso.string(from: entry.session.date).filter { "0123456789TZ".contains($0) }
        let stem = "session-" + date + "-" + entry.session.id.uuidString
        let current = root.appendingPathComponent(stem + ".jsonl")
        let rotated = root.appendingPathComponent(stem + ".1.jsonl")
        var fields: [String: Any] = [
            "session": entry.session.id.uuidString, "version": version, "time": iso.string(from: entry.time),
            "elapsed": max(0, entry.uptime - entry.session.uptime), "event": entry.event.rawValue, "context": entry.tags,
            "values": Dictionary(uniqueKeysWithValues: entry.values.filter { $0.value.isFinite }.map { ($0.key.rawValue, $0.value) })
        ]
        if entry.skipped > 0 { fields["monitorDropped"] = entry.skipped }
        var data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        data.append(0x0A)

        let size = (try? current.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > 0 && UInt64(size + data.count) > maxBytes {
            if fm.fileExists(atPath: rotated.path) { try fm.removeItem(at: rotated) }
            try fm.moveItem(at: current, to: rotated)
        }
        if !fm.fileExists(atPath: current.path) {
            guard fm.createFile(atPath: current.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let file = try FileHandle(forWritingTo: current)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: data)
        if entry.event == .start {
            let old = try Self.stems(in: root).filter { $0 != stem }.dropFirst(retention - 1)
            for retired in old {
                for suffix in [".jsonl", ".1.jsonl"] {
                    let url = root.appendingPathComponent(retired + suffix)
                    if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
                }
            }
        }
    }

    fileprivate static func stems(in directory: URL) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let stems = names.compactMap { name -> String? in
            let suffix = name.hasSuffix(".1.jsonl") ? ".1.jsonl" : ".jsonl"
            guard name.hasPrefix("session-"), name.hasSuffix(suffix) else { return nil }
            let stem = String(name.dropLast(suffix.count))
            guard stem.count == 8 + 19 + 1 + 36, UUID(uuidString: String(stem.suffix(36))) != nil else { return nil }
            return stem
        }
        return Set(stems).sorted(by: >)
    }

    static func latestLines(limit: Int = 120, directory: URL = CallMonitor.directory) -> [String] {
        guard limit > 0, let stems = try? stems(in: directory) else { return [] }
        for stem in stems {
            var lines: [String] = []
            for suffix in [".1.jsonl", ".jsonl"] {
                let path = directory.appendingPathComponent(stem + suffix)
                guard let data = try? Data(contentsOf: path) else { continue }
                for line in data.split(separator: 10) {
                    guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                          let id = object["session"] as? String, stem.hasSuffix(id),
                          object["event"] is String, let string = String(bytes: line, encoding: .utf8) else { continue }
                    lines.append(string)
                }
            }
            if !lines.isEmpty { return Array(lines.suffix(limit)) }
        }
        return []
    }
}
