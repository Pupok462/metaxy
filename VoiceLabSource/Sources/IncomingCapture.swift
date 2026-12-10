import Foundation

// Keep a single PCM clock going to the model. Ordinary pauses alone never
// switch the source. The alternate capture must deliver actual audio first.
struct IncomingCaptureSelector {
    enum Path { case tap, screen }
    private(set) var selected = Path.tap
    private var lastSignal: Double?
    private var lastAccepted: Double?
    private var capturedEnd: Double?
    private let started: Double
    init(started: Double) { self.started = started }

    func silent(at now: Double) -> Bool { now - (lastSignal ?? started) >= 1.5 }

    mutating func accepts(_ path: Path, packet: CapturedPCM) -> Bool {
        admit(path, packet: packet) != nil
    }

    mutating func admit(_ path: Path, packet: CapturedPCM) -> CapturedPCM? {
        let signal = packet.analysis.peak > 0 // already computed once per packet
        guard packet.enqueuedAt >= (lastAccepted ?? started) - 0.12 else { return nil }
        if path != selected {
            // ScreenCaptureKit may stop sending frames during a pause. Keep
            // the transport clock alive with the physical tap in that case.
            let screenClockMissing = selected == .screen && packet.enqueuedAt - (lastAccepted ?? started) >= 0.35
            guard screenClockMissing || (signal && silent(at: packet.enqueuedAt)) else { return nil }
            selected = path
        }
        lastAccepted = max(lastAccepted ?? started, packet.enqueuedAt)
        if signal { lastSignal = packet.enqueuedAt }
        // Both sources use host time, but their callbacks can arrive at different
        // delays. Remove duplicate samples at handoff without inventing a clock
        // or letting delayed packets invalidate the recording's original track.
        guard let stamp = packet.capturedAt, stamp.isFinite else { return packet }
        let overlap = max(0, (capturedEnd ?? stamp) - stamp)
        let samples = packet.data.count / 2
        guard overlap < Double(samples) / 24000 else { return nil }
        let trim = min(samples, Int(ceil(overlap * 24000)))
        let begin = stamp + Double(trim) / 24000
        capturedEnd = begin + Double(samples - trim) / 24000
        guard trim > 0 else { return packet }
        return CapturedPCM(data: packet.data.subdata(in: trim * 2..<packet.data.count),
                           enqueuedAt: packet.enqueuedAt, routeEpoch: packet.routeEpoch,
                           containsPostReleaseClock: packet.containsPostReleaseClock, capturedAt: begin)
    }
    mutating func screenStopped() { selected = .tap; lastSignal = nil }
}

@MainActor
final class IncomingCapture: Capture {
    private var tap = ProcessTap()
    private var tapListener: Task<Void,Never>?
    private var screen: ScreenFallback?
    private var tasks: [Task<Void, Never>] = []
    private var stopped = false
    private var selector = IncomingCaptureSelector(started: ProcessInfo.processInfo.systemUptime)
    private var output: AsyncStream<CapturedPCM>.Continuation?
    private(set) var captureHint: String?
    private let source: Source
    init(source: Source) { self.source = source }

    func start(mute: Bool, output: AsyncStream<CapturedPCM>.Continuation, packetBytes: Int, slots: Int,
               overflow: @escaping @Sendable () -> Void) async throws {
        self.output = output
        let primary = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(slots))
        try await tap.start(source: source, mute: mute, continuation: primary.continuation,
                            packetBytes: packetBytes, onOverflow: overflow)
        guard !stopped, !Task.isCancelled else { tap.stop(); throw CancellationError() }
        tapListener = listen(primary.stream, path: .tap, overflow: overflow)
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, !self.stopped else { return }
                if self.selector.silent(at: ProcessInfo.processInfo.systemUptime) {
                    if self.screen == nil {
                        await self.probeScreen(packetBytes: packetBytes, slots: slots, overflow: overflow)
                        return
                    }
                }
            }
        })
    }

    private func probeScreen(packetBytes: Int, slots: Int, overflow: @escaping @Sendable () -> Void) async {
        let candidate = ScreenFallback()
        screen = candidate
        let pair = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingOldest(slots))
        tasks.append(listen(pair.stream, path: .screen, overflow: overflow))
        let failed: @Sendable (String) -> Void = { [weak self] _ in
            Task { @MainActor in self?.screenFailed() }
        }
        do {
            try await candidate.start(source: source, continuation: pair.continuation, packetBytes: packetBytes,
                                      onOverflow: { failed("overflow") }, onError: failed)
            if Task.isCancelled || stopped { candidate.stop() }
        } catch { pair.continuation.finish(); screenFailed() }
    }

    private func screenFailed() {
        guard !stopped else { return }
        screen?.stop(); screen = nil
        selector.screenStopped()
        captureHint = "Проверь источник и доступ Metaxy к записи системного звука"
    }

    private func listen(_ stream: AsyncStream<CapturedPCM>, path: IncomingCaptureSelector.Path,
                        overflow: @escaping @Sendable () -> Void) -> Task<Void,Never> {
        Task { [weak self] in
            for await packet in stream {
                guard let self, !self.stopped, !Task.isCancelled else { return }
                if path == .screen && self.screen == nil { return }
                guard let admitted = self.selector.admit(path, packet: packet), let output = self.output else { continue }
                if case .dropped = output.yield(admitted) { overflow(); return }
            }
        }
    }

    func setOriginalMuted(_ value:Bool) throws {
        // If HAL rejects an update, the session rebuilds capture asynchronously.
        try tap.setOriginalMuted(value)
    }

    func refreshProcesses() { tap.refreshProcesses(for: source) }

    func stop() {
        stopped = true
        tapListener?.cancel(); tapListener=nil
        for task in tasks { task.cancel() }
        tasks.removeAll()
        tap.stop(); screen?.stop(); screen = nil
        output?.finish(); output = nil
    }
}
