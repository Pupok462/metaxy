import Foundation
import CoreML

/// State belongs to one continuous stream and one serial analysis queue.
final class SileroSpeechDetector {
    private let model: MLModel
    private var h: MLMultiArray
    private var c: MLMultiArray
    private let audio: MLMultiArray
    private var context = [Float](repeating: 0, count: 64)
    enum Failure: Error { case missingModel, invalidOutput, invalidFrame }

    init(modelURL: URL? = Bundle.main.url(forResource: "SileroVAD", withExtension: "mlmodelc")) throws {
        guard let modelURL else { throw Failure.missingModel }
        let configuration = MLModelConfiguration()
        // This small FP32 model does not contend with translation on the GPU/ANE.
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: modelURL, configuration: configuration)
        h = try MLMultiArray(shape: [1, 128], dataType: .float32)
        c = try MLMultiArray(shape: [1, 128], dataType: .float32)
        audio = try MLMultiArray(shape: [1, 1, 576], dataType: .float32)
        reset()
    }
    func reset() {
        context = Array(repeating: 0, count: 64)
        for i in 0..<128 { h[i] = 0; c[i] = 0 }
    }
    func probability(_ samples: [Float]) throws -> Float {
        guard samples.count == 512, samples.allSatisfy({ $0.isFinite }) else { throw Failure.invalidFrame }
        for i in 0..<64 { audio[i] = NSNumber(value: context[i]) }
        for i in 0..<512 { audio[i + 64] = NSNumber(value: samples[i]) }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": audio, "h": h, "c": c]))
        guard let p = output.featureValue(for: "probability")?.multiArrayValue,
              let hn = output.featureValue(for: "h_out")?.multiArrayValue,
              let cn = output.featureValue(for: "c_out")?.multiArrayValue,
              p.count == 1, hn.count == 128, cn.count == 128 else { throw Failure.invalidOutput }
        let value = p[0].floatValue
        guard value.isFinite, (0...1).contains(value),
              (0..<128).allSatisfy({ hn[$0].floatValue.isFinite && cn[$0].floatValue.isFinite }) else {
            throw Failure.invalidOutput
        }
        context = Array(samples.suffix(64))
        h = hn; c = cn
        return value
    }
}

/// Fixed-ratio, anti-aliased 24 -> 16 kHz analysis copy. Original PCM is never resampled here.
struct VADResampler {
    private var history = [Float](repeating: 0, count: 24)
    static let coefficients: [[Float]] = (0..<2).map { phase in
        let values: [Double] = (0...24).map { tap in
            let distance = Double(tap - 12) + Double(phase) / 2
            let x = 2 * 0.30 * distance
            let sinc = abs(x) < 1e-10 ? 1 : sin(.pi * x) / (.pi * x)
            return 0.60 * sinc * (0.54 - 0.46 * cos(2 * .pi * Double(tap) / 24))
        }
        let sum = values.reduce(0, +)
        return values.map { Float($0 / sum) }
    }
    mutating func process(_ pcm: Data) -> [Float] {
        precondition(pcm.count == 1_536) // 768 original frames = 512 analysis frames
        let samples = pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Float] in
            (0..<768).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32_768 }
        }
        let input = history + samples
        let output = (0..<512).map { index -> Float in
            let end = 24 + index * 3 / 2
            let taps = Self.coefficients[index % 2]
            var value: Float = 0
            for tap in 0...24 { value += input[end - tap] * taps[tap] }
            return value
        }
        history = Array(samples.suffix(24))
        return output
    }
}

/// A low posterior alone is not permission to delete audio. Require a stable,
/// low-level acoustic floor too; retain 192 ms on BOTH sides of every quiet run.
struct OriginalPauseConfirmation {
    private var floor = AmbientFloor()
    private var quietStart: Int?
    private var nextFrame: Int?
    private var publishedEnd = 0
    static let edgeFrames = 4_608 // 192 ms each; >=384 ms pause remains natural

    mutating func consume(_ pcm: Data, startFrame: Int, probability: Float) -> Range<Int>? {
        if nextFrame != startFrame {
            self = Self()
        }
        let end = startFrame + pcm.count / 2
        nextFrame = end
        // Analyze a complete 32 ms window. Recalibrating from 8 ms slices
        // makes ordinary broadband noise look unstable by sampling variance.
        let acousticPause = pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            floor.pause(raw, offset: 0, frames: raw.count / 2,
                        allowRecalibration: probability.isFinite && (0...0.10).contains(probability)) != nil
        }
        guard probability.isFinite, probability >= 0, probability <= 0.10, acousticPause else {
            quietStart = nil
            return nil
        }
        if quietStart == nil { quietStart = startFrame; publishedEnd = startFrame + Self.edgeFrames }
        let safeEnd = end - Self.edgeFrames
        guard let start = quietStart, end - start >= 3 * Self.edgeFrames, safeEnd > publishedEnd else { return nil }
        let range = publishedEnd..<safeEnd
        publishedEnd = safeEnd
        return range
    }
}

/// Bounded side channel: never waits for inference on capture/render. Dropped
/// analysis jobs create source-time gaps and reset context; they never drop PCM.
final class OriginalPauseAnalyzer: @unchecked Sendable {
    typealias Completion = (UInt64, Range<Int>) -> Void
    private let queue = DispatchQueue(label: "audio.between.original-vad", qos: .utility)
    private let admission = NSLock()
    private var pendingBytes = 0
    private var stopped = false
    private var failed = false
    private var rejectedPackets = 0
    private var analyzedFrames = 0
    private var detector: SileroSpeechDetector?
    private var epoch: UInt64?
    private var expectedFrame: Int?
    private var pending = Data()
    private var pendingStart = 0
    private var resampler = VADResampler()
    private var confirmation = OriginalPauseConfirmation()
    private let completion: Completion
    private let makeDetector: () throws -> SileroSpeechDetector
    static let maximumPendingBytes = 24_000 // 500 ms of analysis, independent of PCM queue

    init(makeDetector: @escaping () throws -> SileroSpeechDetector = { try SileroSpeechDetector() },
         completion: @escaping Completion) {
        self.makeDetector = makeDetector
        self.completion = completion
    }

    func submit(_ pcm: Data, epoch: UInt64, startFrame: Int) {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return }
        let accepted = admission.withLock { () -> Bool in
            guard !stopped, !failed else { return false }
            guard pcm.count <= Self.maximumPendingBytes - pendingBytes else {
                rejectedPackets += 1
                return false
            }
            pendingBytes += pcm.count
            return true
        }
        guard accepted else { return }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.admission.withLock { self.pendingBytes -= pcm.count } }
            guard self.admission.withLock({ !self.stopped && !self.failed }) else { return }
            do { try self.process(pcm, epoch: epoch, startFrame: startFrame) }
            catch {
                self.admission.withLock { self.failed = true }
                self.pending = Data()
                self.detector = nil
                // No microphone data, credentials or provider content in diagnostics.
                NSLog("Metaxy: local VAD unavailable; original PCM preserved, tempo catch-up remains active")
            }
        }
    }

    private func process(_ pcm: Data, epoch: UInt64, startFrame: Int) throws {
        if detector == nil { detector = try makeDetector() }
        if self.epoch != epoch || expectedFrame != startFrame {
            detector?.reset()
            pending = Data()
            pendingStart = startFrame
            resampler = VADResampler()
            confirmation = OriginalPauseConfirmation()
        }
        self.epoch = epoch
        expectedFrame = startFrame + pcm.count / 2
        pending.append(pcm)
        while pending.count >= 1_536 {
            guard admission.withLock({ !stopped }) else { return }
            let frame = Data(pending.prefix(1_536))
            pending.removeFirst(1_536)
            let p = try detector!.probability(resampler.process(frame))
            admission.withLock { analyzedFrames += 1 }
            if let range = confirmation.consume(frame, startFrame: pendingStart, probability: p) {
                completion(epoch, range)
            }
            pendingStart += 768
        }
    }

    func close() { admission.withLock { stopped = true } }
    func snapshot() -> (failed: Bool, pendingBytes: Int, rejectedPackets: Int, analyzedFrames: Int) {
        admission.withLock { (failed, pendingBytes, rejectedPackets, analyzedFrames) }
    }
    // Offline tests can drain the analyzer without sleeping or touching a device.
    func finishAnalysisForTesting() { queue.sync {} }
}
