import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreMedia
import CoreAudio
import AudioToolbox

enum AudioCodec {
    static let rate = 24_000
    static let packetBytes = 2_880  // 60 ms of mono 24 kHz signed PCM16

    static func encode(_ floats: [Float]) -> Data {
        var bytes = Data(count: floats.count * 2)
        bytes.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
            let output = storage.bindMemory(to: UInt8.self)
            for (index, sample) in floats.enumerated() {
                let clipped = max(-1, min(1, sample.isFinite ? sample : 0))
                let bits = UInt16(bitPattern: Int16(clipped * 32767))
                output[2 * index] = UInt8(truncatingIfNeeded: bits)
                output[2 * index + 1] = UInt8(bits >> 8)
            }
        }
        return bytes
    }
    static func decode(_ data: Data) -> [Float] {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var result = [Float](repeating: 0, count: bytes.count / 2)
            for index in result.indices {
                let sample = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                result[index] = Float(Int16(littleEndian: sample)) / 32768
            }
            return result
        }
    }
    static func resample(_ input: [Float], from inputRate: Double) -> [Float] {
        guard !input.isEmpty, inputRate > 0 else { return [] }
        if inputRate == Double(rate) { return input }
        let ratio = inputRate / Double(rate)
        let count = Int(Double(input.count) / ratio)
        return (0..<count).map { n in
            let j = min(input.count-1, Int(Double(n)*ratio))
            if ratio >= 1 {
                let end = min(input.count, max(j+1, Int(Double(n+1)*ratio)))
                return input[j..<end].reduce(0,+) / Float(end-j)
            }
            let f = Float(Double(n)*ratio - Double(j))
            return input[j] * (1-f) + input[min(j+1,input.count-1)] * f
        }
    }
    static func from(_ sampleBuffer: CMSampleBuffer) -> Data? {
        guard let (samples,rate)=samples(from:sampleBuffer) else{return nil}
        return encode(resample(samples,from:rate))
    }
    static func samples(from sampleBuffer: CMSampleBuffer) -> ([Float],Double)? {
        guard sampleBuffer.isValid, let desc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: desc)
        let n = CMSampleBufferGetNumSamples(sampleBuffer)
        guard n > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(n)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(n), into: pcm.mutableAudioBufferList) == noErr else { return nil }
        return monoSamples(pcm)
    }
    static func fromPCM(_ pcm: AVAudioPCMBuffer) -> Data? {
        guard let (samples,rate)=monoSamples(pcm) else{return nil}
        return encode(resample(samples,from:rate))
    }
    static func monoSamples(_ pcm: AVAudioPCMBuffer) -> ([Float],Double)? {
        let format = pcm.format
        let n = Int(pcm.frameLength)
        let channels = Int(format.channelCount)
        guard channels > 0,n > 0 else { return nil }
        var mono = [Float](repeating: 0, count: n)
        // Hot path (every capture buffer): read the ObjC format once, not per sample.
        let interleaved = format.isInterleaved
        if let source = pcm.floatChannelData {
            let scale = 1 / Float(channels)
            if channels == 1 {
                for i in 0..<n { mono[i] = source[0][i] }
            } else if interleaved {
                let s = source[0]
                for i in 0..<n { var sum: Float = 0; for c in 0..<channels { sum += s[i*channels+c] }; mono[i] = sum * scale }
            } else {
                for c in 0..<channels { let s = source[c]; for i in 0..<n { mono[i] += s[i] * scale } }
            }
        } else if let source = pcm.int16ChannelData {
            let scale = 1 / (32768 * Float(channels))
            if interleaved {
                let s = source[0]
                for i in 0..<n { var sum: Float = 0; for c in 0..<channels { sum += Float(s[i*channels+c]) }; mono[i] = sum * scale }
            } else {
                for c in 0..<channels { let s = source[c]; for i in 0..<n { mono[i] += Float(s[i]) * scale } }
            }
        } else { return nil }
        return (mono,format.sampleRate)
    }
}

final class CaptureReceiver: NSObject, SCStreamOutput, SCStreamDelegate {
    let continuation: AsyncStream<CapturedPCM>.Continuation
    private let packetizer: Packetizer
    let onError: @Sendable (String) -> Void
    init(continuation: AsyncStream<CapturedPCM>.Continuation, packetBytes: Int = AudioCodec.packetBytes,
         onOverflow: @escaping @Sendable () -> Void = {}, onError: @escaping @Sendable (String) -> Void) {
        self.continuation = continuation
        self.onError = onError
        self.packetizer = Packetizer(continuation, packetBytes: packetBytes, onOverflow: onOverflow)
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, let (samples, rate) = AudioCodec.samples(from: sampleBuffer) else { return }
        let stamp = stream.synchronizationClock.map {
            CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), from: $0, to: CMClockGetHostTimeClock())
        } ?? .invalid
        packetizer.push(samples, rate: rate, capturedAt: stamp.isNumeric ? CMTimeGetSeconds(stamp) : nil)
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        continuation.finish()
        onError(error.localizedDescription)
    }
}

enum PlaybackPolicy:Equatable {
    case fast, accuracy, passthrough
    var prebufferFrames:Int { self == .accuracy ? PlaybackJitterBuffer().targetFrames : 0 }
    var maximumFrames:Int {
        switch self {
        case .accuracy: return AudioCodec.rate * 12
        case .fast: return AudioCodec.rate * 3
        case .passthrough: return AudioCodec.rate * 3 / 10
        }
    }
    var mayDropQueue:Bool { self == .passthrough }
    var startupDelay: TimeInterval { self == .accuracy ? PlaybackJitterBuffer().startupDeadline : 0 }
    func overflow(pending:Int,incoming:Int)->Bool { pending + incoming > maximumFrames }
}

// Interarrival excess above the previous audio duration estimates the extra
// playout reserve needed. A new phrase after a long gap starts a fresh estimate.
struct PlaybackJitterBuffer {
    private var precedingArrival: TimeInterval?
    private var precedingDuration: TimeInterval = 0
    private var jitter: TimeInterval = 0
    var targetFrames: Int {
        Int(((0.160 + min(0.160, jitter)) * Double(AudioCodec.rate)).rounded())
    }
    var startupDeadline: TimeInterval { Double(targetFrames) / Double(AudioCodec.rate) + 0.020 }

    mutating func observe(frames: Int, at now: TimeInterval) {
        guard frames > 0 else { return }
        if let precedingArrival {
            let excess = now - precedingArrival - precedingDuration
            if excess >= 0.750 || now < precedingArrival {
                jitter = 0
            } else {
                jitter = max(jitter * 0.90, min(0.160, max(0, excess)))
            }
        }
        precedingArrival = now
        precedingDuration = Double(frames) / Double(AudioCodec.rate)
    }
}

// Queue drains can be expected sentence pauses. Short refills within 750ms
// are a useful but not definitive starvation signal; never count them as
// lost voice or infer provider semantics from them.
struct PlaybackContinuity {
    private(set) var drains=0
    private(set) var shortRefills=0
    private(set) var maxShortGap:Double=0
    private var drainedAt:Double?
    mutating func drained(at now:Double){
        drains += 1; drainedAt=now
    }
    mutating func refill(at now:Double){
        guard let drainedAt else{return}
        self.drainedAt=nil
        let gap=max(0,now-drainedAt)
        if gap < 0.750 { shortRefills += 1;maxShortGap=max(maxShortGap,gap) }
    }
}

// Reduce only excess *digital-zero* PCM, never quiet speech, consonants,
// breath, or a mixed voice/silence buffer. Retain a natural minimum pause
// and a startup/jitter reserve, so we don't turn translated speech into a rush.
struct SilenceQueueCompactor {
    static let minimumPauseFrames=4_320 // 180 ms
    static let targetQueuedFrames=9_600 // 400 ms
    private(set) var trailingSilenceFrames=0
    private(set) var trimmedFrames=0
    private(set) var hasNonzeroInput=false
    private var skippedIdleSilence=false

    // Once the pause has drained, the next nonzero packet can use the idle
    // output immediately. A transport underrun during speech still re-buffers.
    func resumesFromIdle(_ samples: [Float], queued: Int) -> Bool {
        skippedIdleSilence && queued == 0 && samples.contains(where: { $0 != 0 })
    }

    mutating func leadingFramesToSkip(_ samples: [Float]) -> Int {
        guard !hasNonzeroInput else { return 0 }
        let leading = samples.firstIndex(where: { $0 != 0 }) ?? samples.count
        trimmedFrames += leading
        if leading < samples.count { hasNonzeroInput = true }
        return leading
    }
    mutating func framesToKeep(_ samples:[Float],queued:Int,stopAtPause:Bool=false)->Int{
        guard !samples.isEmpty else{return 0}
        guard samples.allSatisfy({$0 == 0}) else{
            trailingSilenceFrames=0
            skippedIdleSilence=false
            return samples.count
        }
        let reserve=max(0,Self.minimumPauseFrames-trailingSilenceFrames)
        // The output clock already supplies silence without buffers. A 400 ms
        // reserve of zeros cannot protect subsequent speech against jitter.
        let headroom=stopAtPause ? 0 : max(0,Self.targetQueuedFrames-queued)
        let keep=min(samples.count,max(reserve,headroom))
        trailingSilenceFrames=min(Self.minimumPauseFrames,trailingSilenceFrames+samples.count)
        if stopAtPause && keep < samples.count { skippedIdleSilence=true }
        trimmedFrames+=samples.count-keep
        return keep
    }
}
// Hysteresis keeps brief provider bursts and the normal jitter reserve at 1x.
struct TranslationPlaybackTempo {
    private(set) var rate: Float = 1
    private(set) var recoveringOriginal = false

    mutating func update(queuedSeconds: Double, translationOnly: Bool, originalFIFOSeconds: Double? = nil) {
        if let fifo = originalFIFOSeconds {
            // Direct monitoring holds at most 100 ms outside the device. Only a
            // released, ordered handoff can build a larger original FIFO.
            let delay = queuedSeconds + fifo
            if fifo > 0.12 { recoveringOriginal = true }
            if delay <= 0.08 { recoveringOriginal = false }
            guard recoveringOriginal else { rate = 1; return }
            if delay >= 1.2 { rate = 1.20 }
            else if delay >= 0.4 { rate = 1.12 }
            else { rate = 1.06 }
            return
        }
        recoveringOriginal = false
        guard translationOnly, queuedSeconds > 0.45 else { rate = 1; return }
        if queuedSeconds >= 1.6 { rate = 1.20 }
        else if queuedSeconds >= 0.85 && rate == 1 { rate = 1.10 }
        else if queuedSeconds <= 1.10 && rate > 1.10 { rate = 1.10 }
    }
}
struct PlaybackProgress {
    private var buffers: [(id: UInt64, frames: Int)] = []
    private var nextID: UInt64 = 0
    private var deadline: TimeInterval?
    private(set) var pendingFrames = 0

    mutating func schedule(frames: Int, now: TimeInterval, startupDelay: TimeInterval) -> UInt64 {
        let id = nextID
        nextID &+= 1
        buffers.append((id, frames))
        pendingFrames += frames
        if deadline == nil {
            deadline = now + startupDelay + Double(frames) / Double(AudioCodec.rate) + 2
        }
        return id
    }

    @discardableResult
    mutating func complete(_ id: UInt64, now: TimeInterval) -> Bool {
        guard let index = buffers.firstIndex(where: { $0.id == id }) else { return false }
        pendingFrames -= buffers.remove(at: index).frames
        if index == 0 {
            deadline = buffers.first.map { now + Double($0.frames) / Double(AudioCodec.rate) + 2 }
        }
        return true
    }

    mutating func discard(keepDeadline: Bool) {
        buffers.removeAll(keepingCapacity: true)
        pendingFrames = 0
        if !keepDeadline { deadline = nil }
    }

    func stalled(at now: TimeInterval) -> Bool {
        pendingFrames > 0 && deadline.map { now > $0 } == true
    }
}

struct AudioConfigurationInterrupted: LocalizedError {
    var errorDescription: String? { "Конфигурация аудиовыхода изменилась во время воспроизведения перевода." }
}

struct RenderProvenance: Sendable, Equatable {
    enum Kind: String, Sendable { case provider, local }
    let flowID: String
    let wireGeneration: Int
    let kind: Kind
    let outputOrdinal: Int?

    init(flowID: String, wireGeneration: Int, kind: Kind, outputOrdinal: Int? = nil) {
        self.flowID = flowID
        self.wireGeneration = wireGeneration
        self.kind = kind
        self.outputOrdinal = outputOrdinal
    }
}

struct RenderEvidence {
    let level: Double
    let isVoice: Bool

    init(meanSquare: Double, gain: Double, sameMuteGeneration: Bool) {
        func meter(_ rms: Double) -> Double {
            min(1, max(0, (20 * log10(max(rms, 0.00001)) + 55) / 55))
        }
        let rms = sqrt(meanSquare)
        level = meter(rms * gain)
        isVoice = gain > 0 && sameMuteGeneration && meter(rms) > 0.18
    }
}

private struct PlaybackOutputFormat: Equatable {
    let rate: Double
    let channels: AVAudioChannelCount

    init(_ format: AVAudioFormat) {
        rate = format.sampleRate
        channels = format.channelCount
    }
}

@MainActor
final class AudioPlayback {
    private var engine = AVAudioEngine()
    private var node = AVAudioPlayerNode()
    private var timePitch = AVAudioUnitTimePitch()
    var outgoingMonitor: OutgoingMonitor?
    private var tempo = TranslationPlaybackTempo()
    private var remainingOriginalFIFO: Double?
    private func updateTempo(original: Bool = false) {
        let prior = tempo.rate
        let allOriginal = pendingFrames > 0 && pendingOriginalFrames == pendingFrames
        tempo.update(queuedSeconds: queuedSeconds,
                     translationOnly: policy != .passthrough && !original && pendingOriginalIDs.isEmpty,
                     originalFIFOSeconds: allOriginal ? remainingOriginalFIFO : nil)
        guard prior != tempo.rate else { return }
        outgoingMonitor?.setRate(tempo.rate)
        timePitch.rate = tempo.rate
        timePitch.bypass = tempo.rate == 1
    }
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var configured = false
    private var preparedOutputFormat: PlaybackOutputFormat?
    private(set) var lastVerificationInterruption = false
    private let outputDevice: AudioDeviceID?
    private var policy:PlaybackPolicy
    // Keep the old (larger) queue limit while already scheduled PCM drains.
    // Never reset a live player just because the translation provider changed.
    private var pendingModelSwitchPolicy:PlaybackPolicy?
    private var modelEvidenceEpoch=0
    private var startupTimer:Task<Void,Never>?
    init(outputDevice: AudioDeviceID? = nil,policy:PlaybackPolicy = .fast) { self.outputDevice = outputDevice;self.policy=policy }
    private func clearStartupTimer() { startupTimer?.cancel();startupTimer=nil }
    private func startWhenReady(resumingFromIdle: Bool = false) {
        guard engine.isRunning,!outputFormatChanged,!node.isPlaying,pendingFrames>0 else{return}
        if resumingFromIdle || pendingFrames >= (policy == .accuracy ? jitter.targetFrames : 0) {
            clearStartupTimer();node.play();return
        }
        guard startupTimer==nil else{return}
        let g=generation, delay=jitter.startupDeadline
        startupTimer=Task{[weak self] in
            try? await Task.sleep(for:.seconds(delay))
            guard !Task.isCancelled,let self,self.generation==g else{return}
            self.startupTimer=nil
            if self.pendingFrames>0 && self.engine.isRunning && !self.outputFormatChanged && !self.node.isPlaying{self.node.play(); self.outgoingMonitor?.render(alongside: self.node)}
        }
    }
    private var progress = PlaybackProgress()
    private var pendingVoiceIDs=Set<UInt64>()
    private var pendingOriginalIDs=Set<UInt64>()
    private var delayedOriginalIDs = Set<UInt64>()
    private var pendingOriginalFrames = 0
    // The local capture queue is bounded at 24 s. Preserve it behind earlier
    // audio even if the next translation begins before replay catches up.
    static let orderedOriginalLimit = AudioCodec.rate * 32
    var hasPendingVoice:Bool{!pendingVoiceIDs.isEmpty}
    var hasHandoffAudio: Bool {
        !delayedOriginalIDs.isEmpty || tempo.recoveringOriginal || !pendingVoiceIDs.isSubset(of: pendingOriginalIDs)
    }
    private(set) var continuity=PlaybackContinuity()
    private var jitter = PlaybackJitterBuffer()
    private var silenceCompactor=SilenceQueueCompactor()
    var compactedSilenceSeconds:Double{Double(silenceCompactor.trimmedFrames)/Double(AudioCodec.rate)}
    private var pendingFrames: Int { progress.pendingFrames }
    private var generation = 0
    private var muteGeneration = 0
    private(set) var droppedBuffers = 0
    private(set) var lastRenderedVoiceAt: Date?
    var recordingCompletion: ((RenderProvenance, [Float]) -> ((Double) -> Void)?)?
    var onRenderedVoice: ((Double, RenderProvenance?) -> Void)?
    var onPlayed:((Double,Double)->Void)?
    var onPlaybackAudit: ((RenderProvenance, Double, Double, UInt64) -> Void)?
    var isPlaybackStalled: Bool { progress.stalled(at: ProcessInfo.processInfo.systemUptime) }
    var queuedSeconds:Double { Double(pendingFrames)/24_000 }
    var volume: Float = 1 {
        didSet {
            if volume <= 0 && oldValue > 0 {
                muteGeneration += 1
                lastRenderedVoiceAt = nil
            }
            node.volume = volume
        }
    }

    private func rebuildGraph() {
        resetQueue(keepDeadline: true)
        engine.stop()
        engine=AVAudioEngine()
        node=AVAudioPlayerNode()
        timePitch=AVAudioUnitTimePitch()
        configured=false
        preparedOutputFormat=nil
    }

    private var outputFormatChanged: Bool {
        guard let preparedOutputFormat else { return false }
        return PlaybackOutputFormat(engine.outputNode.outputFormat(forBus: 0)) != preparedOutputFormat
    }

    func prepare() throws {
        // Starting a Bluetooth microphone can reconfigure the shared audio graph.
        // Rebind only to the explicitly selected device; never use a default fallback.
        let routeChanged = configured && outputDevice.map { engine.outputNode.auAudioUnit.deviceID != $0 } == true
        let formatChanged = configured && outputFormatChanged
        if configured && (routeChanged || formatChanged || !engine.isRunning) && pendingFrames > 0 {
            if !policy.mayDropQueue {
                stop()
                throw AudioConfigurationInterrupted()
            }
            droppedBuffers += 1
        }
        if let device=outputDevice {
            guard HAL.alive(device) else {
                stop()
                throw CallError("Выбранный аудиовыход больше не доступен.")
            }
        }
        if routeChanged || formatChanged {rebuildGraph()}
        if configured && !engine.isRunning {
            // Lost render buffers must not remain in the queue after an engine reset.
            resetQueue(keepDeadline: true)
            engine.reset()
            preparedOutputFormat=nil
        }
        if !configured {
            if let device = outputDevice {
                try engine.outputNode.auAudioUnit.setDeviceID(device)
                guard engine.outputNode.auAudioUnit.deviceID == device else {
                    throw CallError("Не удалось выбрать аудиовыход.")
                }
            }
            engine.attach(node)
            node.volume = volume
            engine.attach(timePitch)
            timePitch.bypass = true
            engine.connect(node, to: timePitch, format: format)
            engine.connect(timePitch, to: engine.mainMixerNode, format: format)
            configured = true
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        if let device = outputDevice, engine.outputNode.auAudioUnit.deviceID != device {
            stop()
            throw CallError("Аудиовыход отключился. Перевод остановлен.")
        }
        if preparedOutputFormat == nil {
            preparedOutputFormat = PlaybackOutputFormat(engine.outputNode.outputFormat(forBus: 0))
        }
    }

    func play(_ data: Data, provenance: RenderProvenance? = nil, originalFIFOSeconds: Double? = nil, orderedOriginal: Bool = false) throws {
        try play(AudioCodec.decode(data), provenance: provenance, originalFIFOSeconds: originalFIFOSeconds, orderedOriginal: orderedOriginal)
    }
    func play(_ decoded: [Float], provenance: RenderProvenance? = nil, originalFIFOSeconds: Double? = nil, orderedOriginal: Bool = false) throws {
        guard !decoded.isEmpty else { return }
        var samples = decoded
        let original = provenance?.kind == .local
        let compactsProvider = policy != .passthrough && !original
        // Skip provider lead-in without opening or repeatedly querying the output.
        if compactsProvider && !silenceCompactor.hasNonzeroInput && !samples.contains(where: { $0 != 0 }) {
            _ = silenceCompactor.leadingFramesToSkip(samples)
            return
        }
        var resumeWithoutPrebuffer = false
        if compactsProvider {
            let skip = silenceCompactor.leadingFramesToSkip(samples)
            guard skip < samples.count else { return }
            if skip > 0 { samples = Array(samples.dropFirst(skip)) }
            resumeWithoutPrebuffer = policy == .accuracy && silenceCompactor.resumesFromIdle(samples, queued: pendingFrames)
            let keep = silenceCompactor.framesToKeep(samples, queued: pendingFrames, stopAtPause: policy == .accuracy)
            guard keep > 0 else { return }
            if keep < samples.count { samples = Array(samples.prefix(keep)) }
            jitter.observe(frames: samples.count, at: ProcessInfo.processInfo.systemUptime)
        }
        try prepare()
        if policy == .passthrough && samples.count > policy.maximumFrames {
            throw CallError("Слишком большой пакет прямого звука микрофона.")
        }
        // Quality-first mode never silently discards buffered speech. A persistent overload
        // becomes an explicit flow failure; the caller's incoming route restores the original.
        if policy != .passthrough, original, samples.count > Self.orderedOriginalLimit - pendingOriginalFrames {
            throw CallError("Очередь своего голоса в виртуальном микрофоне превысила 32 секунды.")
        }
        // The previously spoken local phrase has a separate, fixed reserve.
        // Keep the normal provider cap even when both lanes share the player.
        let countedFrames = policy != .passthrough ? pendingFrames - pendingOriginalFrames : pendingFrames
        if !(policy != .passthrough && original) && policy.overflow(pending:countedFrames,incoming:samples.count) {
            if !policy.mayDropQueue {
                throw CallError("Очередь перевода превысила лимит \(policy.maximumFrames / AudioCodec.rate) с. Поток остановлен для сохранения разборчивости.")
            }
            droppedBuffers += 1
            resetQueue(keepDeadline: true)
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw CallError("Не удалось подготовить буфер для воспроизведения.") }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { bufferPointer in
            channel.update(from: bufferPointer.baseAddress!, count: samples.count)
        }
        let g = generation
        let count = samples.count
        let scheduled=ProcessInfo.processInfo.systemUptime
        if pendingFrames==0 && policy == .accuracy {continuity.refill(at:scheduled)}
        let id = progress.schedule(frames: count, now: scheduled, startupDelay: policy == .accuracy ? jitter.startupDeadline : 0)
        if original { pendingOriginalFrames += count }
        let meanSquare = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(count)
        if Self.protectsScheduledPCM(meanSquare:meanSquare){
            pendingVoiceIDs.insert(id)
            if original {
                pendingOriginalIDs.insert(id)
                if orderedOriginal { delayedOriginalIDs.insert(id) }
            }
        }
        remainingOriginalFIFO = original ? originalFIFOSeconds : nil
        updateTempo(original: original)
        let scheduledVolume = volume
        let muteEpoch = muteGeneration
        let evidenceEpoch = modelEvidenceEpoch
        let recordPlayed = provenance.flatMap {
            $0.kind == .provider && scheduledVolume > 0 ? recordingCompletion?($0, samples) : nil
        }
        if let monitor = outgoingMonitor {
            monitor.timeline.schedule(id: id, buffer: buffer, translated: provenance?.kind == .provider,
                                      cursor: OutgoingMonitor.cursor(node))
        }
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] event in
            guard event == .dataPlayedBack else { return }
            let completedAt = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                guard let self, self.generation == g, self.engine.isRunning, self.node.isPlaying, !self.outputFormatChanged,
                      self.outputDevice.map({ self.engine.outputNode.auAudioUnit.deviceID == $0 }) ?? true else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard self.progress.complete(id, now: now) else { return }
                self.outgoingMonitor?.timeline.complete(id)
                if self.pendingFrames == 0 { self.outgoingMonitor?.alignNextBurst() }
                if muteEpoch == self.muteGeneration, self.volume > 0 { recordPlayed?(completedAt) }
                if original { self.pendingOriginalFrames -= count }
                self.pendingVoiceIDs.remove(id)
                self.pendingOriginalIDs.remove(id)
                self.delayedOriginalIDs.remove(id)
                self.updateTempo()
                let delayMS = (now - scheduled) * 1000
                let durationMS = Double(count) / Double(AudioCodec.rate) * 1000
                if let provenance {
                    self.onPlaybackAudit?(provenance, delayMS, durationMS, id)
                }
                // Old-model PCM remains audible and completes normally, but
                // must not count toward the new model's first-render latency.
                if self.modelEvidenceEpoch == evidenceEpoch {
                    let gain = Double(min(scheduledVolume, self.volume))
                    let evidence = RenderEvidence(meanSquare: meanSquare, gain: gain, sameMuteGeneration: muteEpoch == self.muteGeneration)
                    if evidence.isVoice {
                        self.lastRenderedVoiceAt = Date()
                        self.onRenderedVoice?(evidence.level, provenance)
                    }
                    self.onPlayed?(delayMS, durationMS)
                }
                self.adoptPendingModelSwitchPolicyIfReady()
                // After a fully drained exact-voice queue, wait for the small
                // jitter reserve again. No scheduled voice buffers are removed.
                if self.policy == .accuracy && self.pendingFrames==0{self.continuity.drained(at:now);self.node.pause()}
            }
        }
        startWhenReady(resumingFromIdle: resumeWithoutPrebuffer)
        outgoingMonitor?.render(alongside: node)
    }
    func configureMonitor(device: Device?, gain: Float) {
        outgoingMonitor?.configure(device: device, gain: gain)
        outgoingMonitor?.render(alongside: node)
    }
    // Drop only the not-yet-played *translation* when explicitly switching
    // to original mic. Reuse the existing BlackHole graph and reject stale
    // completion callbacks from the old playback generation.
    static func protectsScheduledPCM(meanSquare: Double) -> Bool { meanSquare > 0 }

    // Changing to a smaller queue is safe once there is comfortable
    // headroom under the new bound. Keep the existing hard bound meanwhile.
    static func canAdoptModelSwitchPolicy(from current:PlaybackPolicy,to next:PlaybackPolicy,pendingFrames:Int)->Bool {
        next.maximumFrames >= current.maximumFrames || pendingFrames <= next.maximumFrames / 2
    }
    private func adoptPendingModelSwitchPolicyIfReady() {
        guard let next=pendingModelSwitchPolicy,
              Self.canAdoptModelSwitchPolicy(from:policy,to:next,pendingFrames:pendingFrames) else{return}
        policy=next
        pendingModelSwitchPolicy=nil
    }

    func prepareModelSwitch(to next:PlaybackPolicy,preserveQueued:Bool=false)->Bool{
        if preserveQueued && pendingFrames>0 {
            guard next != .passthrough else{return false}
            return preserveScheduledAudio(to:next)
        }
        guard !hasPendingVoice,verifyRoute() else{return false}
        resetQueue(keepDeadline:false)
        policy=next
        return engine.isRunning
    }
    private func preserveScheduledAudio(to next: PlaybackPolicy) -> Bool {
        // A repairing route verification could rebuild the graph and lose PCM.
        guard configured,engine.isRunning,!outputFormatChanged,
              outputDevice.map({ HAL.alive($0) && engine.outputNode.auAudioUnit.deviceID == $0 }) ?? true,
              verifyRoute() else{return false}
        modelEvidenceEpoch += 1
        lastRenderedVoiceAt=nil
        pendingModelSwitchPolicy=next
        adoptPendingModelSwitchPolicyIfReady()
        startWhenReady()
        return true
    }
    // A force-tap may cut queued translation, but never cut the user's
    // original PCM that was already scheduled before a rapid subsequent tap.
    func switchQuickRoute(to next:PlaybackPolicy,preserveScheduled:Bool=false)->Bool{
        if pendingFrames > 0 && (preserveScheduled || !pendingOriginalIDs.isEmpty) {
            return preserveScheduledAudio(to:next)
        }
        guard verifyRoute() else{return false}
        resetQueue(keepDeadline:false);policy=next
        return engine.isRunning
    }
    func interruptWithOriginal() -> Bool {
        resetQueue(keepDeadline:false)
        policy = .passthrough
        return verifyRoute() && engine.isRunning
    }
    func switchToPassthrough()->Bool {
        guard verifyRoute() else{return false}
        resetQueue(keepDeadline:false)
        policy = .passthrough
        return engine.isRunning
    }

    func verifyRoute() -> Bool {
        lastVerificationInterruption=false
        guard let device = outputDevice else { return true }
        guard HAL.alive(device) else { stop(); return false }
        if engine.isRunning && engine.outputNode.auAudioUnit.deviceID == device && !outputFormatChanged{return true}
        // The health check runs every 300 ms; a half-gone device must not get a
        // synchronous engine restart on the main thread 3× per second.
        let now=ProcessInfo.processInfo.systemUptime
        if let failed=lastPrepareFailure, now-failed<1 { return false }
        do {
            try prepare()
            let ok = engine.isRunning && engine.outputNode.auAudioUnit.deviceID == device
            lastPrepareFailure = ok ? nil : now
            return ok
        } catch is AudioConfigurationInterrupted {
            lastVerificationInterruption=true
            return false
        } catch {lastPrepareFailure=now;return false}
    }
    private var lastPrepareFailure: Double?
    private func resetQueue(keepDeadline: Bool) {
        generation += 1
        outgoingMonitor?.resetQueue()
        clearStartupTimer()
        if configured { node.stop() }
        progress.discard(keepDeadline: keepDeadline);pendingVoiceIDs.removeAll();pendingOriginalIDs.removeAll();delayedOriginalIDs.removeAll();pendingOriginalFrames=0
        adoptPendingModelSwitchPolicyIfReady()
        remainingOriginalFIFO = nil
        updateTempo()
        silenceCompactor=SilenceQueueCompactor()
        jitter=PlaybackJitterBuffer()
        lastRenderedVoiceAt = nil
    }
    func stop() {
        resetQueue(keepDeadline: false)
        outgoingMonitor?.configure(device: nil, gain: 0)
        engine.stop()
    }
}
