import Foundation

/// This meter owns no translator, output route or recording. Its only consumer is the orb.
@MainActor protocol LocalVoiceMeter: AnyObject {
    func start(device: Device, onLevel: @escaping (Double) -> Void)
    func stop()
}

@MainActor final class LocalMicrophoneMeter: LocalVoiceMeter {
    private var capture: CameraMic?
    private var task: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var continuation: AsyncStream<CapturedPCM>.Continuation?
    private var generation = UUID()

    func start(device: Device, onLevel: @escaping (Double) -> Void) {
        stop()
        let generation = UUID()
        self.generation = generation
        let capture = CameraMic()
        self.capture = capture
        let channel = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingNewest(2))
        continuation = channel.continuation
        task = Task { @MainActor [weak self] in
            do {
                try await capture.start(device: device, continuation: channel.continuation,
                                        onError: { _ in channel.continuation.finish() })
                for await packet in channel.stream {
                    guard !Task.isCancelled, let self, self.generation == generation else { break }
                    let level = packet.analysis.level
                    onLevel(level.isFinite ? min(1, max(0, level)) : 0)
                    self.expiry?.cancel()
                    // A disconnected device must not leave the last syllable animating forever.
                    self.expiry = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                        guard self?.generation == generation else { return }
                        onLevel(0)
                    }
                }
            } catch { /* Capture failure does not change translation state. */ }
            guard let self, self.generation == generation else { return }
            self.stop()
            onLevel(0)
        }
    }

    func stop() {
        generation = UUID()
        task?.cancel(); task = nil
        expiry?.cancel(); expiry = nil
        continuation?.finish(); continuation = nil
        capture?.stop(); capture = nil
    }
}

enum LocalVoiceFeedbackOwner: Hashable { case command, keyboard, button, legacyHold }
