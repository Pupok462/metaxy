import Foundation

// These passive inputs belong to the recording, so a model change, muted
// outgoing route or disabled caption stream cannot cut either original track.
// Incoming source handoffs must not restart the independent physical mic.
@MainActor
protocol RecordingInputs: AnyObject {
    func start(source: Source, mic: Device, writer: SessionRecording) throws
    func replaceIncoming(source: Source, writer: SessionRecording) throws
    func refreshIncoming(for source: Source)
    func updateMicrophone(_ mic: Device?, writer: SessionRecording)
    func stop()
}

@MainActor
final class OriginalRecordingInputs: RecordingInputs {
    private var incomingCapture: Capture?
    private var incomingTask: Task<Void, Never>?
    private var incomingChannel: AsyncStream<CapturedPCM>.Continuation?
    private var incomingGeneration = UUID()
    private let incomingReaders = DispatchGroup()

    private var micCapture: CameraMic?
    private var micTask: Task<Void, Never>?
    private var micChannel: AsyncStream<CapturedPCM>.Continuation?
    private var micRoute: Device?
    private var micGeneration = UUID()
    private let micReaders = DispatchGroup()

    func channel(_ direction: Direction, writer: SessionRecording) -> AsyncStream<CapturedPCM>.Continuation {
        let pair = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let group = direction == .incoming ? incomingReaders : micReaders
        group.enter()
        Task.detached(priority: .utility) {
            defer { group.leave() }
            for await packet in pair.stream {
                writer.event("original_capture", direction: direction, flow: "recording",
                             fields: ["capture_uptime_s": packet.enqueuedAt],
                             track: direction.original, pcm: packet.data, pcmStartUptime: packet.capturedAt, clockSource: "capture_host_time")
            }
        }
        if direction == .incoming { incomingChannel = pair.continuation }
        else { micChannel = pair.continuation }
        return pair.continuation
    }

    func start(source: Source, mic: Device, writer: SessionRecording) throws {
        guard source.presence() == .present else { throw CallError("Источник для записи больше не запущен.") }
        updateMicrophone(mic, writer: writer)
        try replaceIncoming(source: source, writer: writer)
    }

    /// Retire and drain only the incoming track. The writer, mic capture,
    /// outgoing reader and WAV offsets remain uninterrupted.
    func replaceIncoming(source: Source, writer: SessionRecording) throws {
        guard source.presence() == .present else { throw CallError("Источник для записи больше не запущен.") }
        stopIncoming()
        let generation = incomingGeneration
        let failed: @Sendable (String) -> Void = { [weak self, weak writer] message in
            Task { @MainActor in
                guard self?.incomingGeneration == generation else { return }
                writer?.onError?(message)
            }
        }
        let capture = IncomingCapture(source: source)
        let incoming = channel(.incoming, writer: writer)
        incomingChannel = incoming
        let overflow: @Sendable () -> Void = { failed("Прервана запись: переполнена очередь захвата оригинала.") }
        incomingCapture = capture
        let microphoneReady = micTask
        incomingTask = Task {
            // Some HAL drivers cannot start a physical input while a private
            // aggregate is starting. Establish the mic first, without blocking UI.
            await microphoneReady?.value
            guard !Task.isCancelled, incomingGeneration == generation else { return }
            do {
                // Passive recording needs the same digital-silence recovery as
                // translation; a successful process tap can still emit only zeros.
                try await capture.start(mute: false, output: incoming, packetBytes: 3840,
                                        slots: 64, overflow: overflow)
                if Task.isCancelled || incomingGeneration != generation { capture.stop() }
            } catch {
                capture.stop(); incoming.finish()
                guard !Task.isCancelled, incomingGeneration == generation else { return }
                await withCheckedContinuation { continuation in
                    incomingReaders.notify(queue: .global(qos: .utility)) { continuation.resume() }
                }
                guard !Task.isCancelled, incomingGeneration == generation else { return }
                // A failed tap finishes its continuation. Use a fresh stream for ScreenCaptureKit.
                let alternate = channel(.incoming, writer: writer)
                let screen = ScreenFallback()
                incomingCapture = screen
                do {
                    try await screen.start(source: source, continuation: alternate,
                                           packetBytes: 3840, onOverflow: overflow, onError: failed)
                    if Task.isCancelled || incomingGeneration != generation { screen.stop() }
                } catch {
                    if !Task.isCancelled, incomingGeneration == generation {
                        failed("Не удалось записать звук звонка: " + error.localizedDescription)
                    }
                }
            }
        }
    }

    func refreshIncoming(for source: Source) {
        (incomingCapture as? IncomingCapture)?.refreshProcesses()
    }

    private func stopIncoming() {
        incomingGeneration = UUID()
        incomingTask?.cancel()
        incomingCapture?.stop()
        incomingChannel?.finish()
        incomingTask = nil; incomingCapture = nil; incomingChannel = nil
        // Drain bounded detached readers before the new source writes to the
        // same WAV; only the incoming reader is joined during source handoff.
        incomingReaders.wait()
    }

    func updateMicrophone(_ mic: Device?, writer: SessionRecording) {
        guard micRoute?.uid != mic?.uid || micRoute?.id != mic?.id else { return }
        stopMicrophone()
        micRoute = mic
        guard let mic else {
            writer.onError?("Запись прервана: физический микрофон отключён.")
            return
        }
        let generation = micGeneration
        let failed: @Sendable (String) -> Void = { [weak self, weak writer] message in
            Task { @MainActor in
                guard self?.micGeneration == generation else { return }
                writer?.onError?(message)
            }
        }
        let microphone = CameraMic()
        micCapture = microphone
        let outgoing = channel(.outgoing, writer: writer)
        micChannel = outgoing
        micTask = Task {
            do {
                try Task.checkCancellation()
                try await microphone.start(device: mic, continuation: outgoing, packetBytes: 3840,
                                           onOverflow: { failed("Переполнена очередь записи микрофона.") },
                                           onError: failed)
                if Task.isCancelled { microphone.stop() }
                else { writer.event("recording_mic_ready", direction: .outgoing, flow: "recording") }
            } catch {
                if !Task.isCancelled { failed("Не удалось записать микрофон: " + error.localizedDescription) }
            }
        }
    }

    private func stopMicrophone() {
        micGeneration = UUID()
        micTask?.cancel(); micCapture?.stop(); micChannel?.finish()
        micTask = nil; micCapture = nil; micChannel = nil; micRoute = nil
        micReaders.wait()
    }

    func stop() {
        stopIncoming()
        stopMicrophone()
    }
}
