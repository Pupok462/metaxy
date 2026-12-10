import Foundation

/// One pass over PCM16 on the capture lane. The realtime coordinator reads
/// the aggregate instead of allocating a Float array and scanning PCM again.
struct PCMAnalysis: Sendable {
    let samples: Int
    let squaredSum: Double
    let peak: Double
    let clipped: Int

    init(_ pcm: Data) {
        samples = pcm.count / 2
        var squares = 0.0, maximum = 0.0, clipping = 0
        pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for index in 0..<(pcm.count / 2) {
                let value = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                let magnitude = abs(Double(value) / 32768)
                squares += magnitude * magnitude
                maximum = max(maximum, magnitude)
                if value >= 32767 || value <= -32767 { clipping += 1 }
            }
        }
        squaredSum = squares
        peak = maximum
        clipped = clipping
    }

    private init(silenceSamples count: Int) {
        samples = count; squaredSum = 0; peak = 0; clipped = 0
    }
    static func silence(samples: Int) -> Self { .init(silenceSamples: max(0, samples)) }
    var rms: Double { samples > 0 ? sqrt(squaredSum / Double(samples)) : 0 }
    var level: Double { min(1, max(0, (20 * log10(max(rms, 0.00001)) + 55) / 55)) }
}

// Aggregate diagnostics only: no PCM, text, device identifiers or timestamp
// history is retained (just the last enqueue time for interval measurement).
// Durations and levels describe 24 kHz mono PCM16 input.
struct FlowTelemetry {
    private struct Window {
        static let capacity = 256
        private var values: [Double] = []
        private var cursor = 0
        private(set) var count = 0
        mutating func append(_ value: Double) {
            guard value.isFinite, value >= 0 else { return }
            count += 1
            if values.count < Self.capacity { values.append(value) }
            else {
                values[cursor] = value
                cursor = (cursor + 1) % Self.capacity
            }
        }
        func percentile(_ fraction: Double) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            return sorted[Int(ceil(Double(sorted.count) * fraction)) - 1]
        }
        var max: Double { values.max() ?? 0 }
    }
    private var gaps = Window()
    private var excessGaps = Window()
    private var rtts = Window()
    private var previousEnqueue: Double?
    private var samples = 0
    private var voicedSamples = 0
    private var clippedSamples = 0
    private var squaredSum = 0.0
    private(set) var inputPeak = 0.0
    private(set) var pingFailures = 0

    // Same approximately -42.35 dBFS energy threshold as Flow.level > 0.23.
    // This is an energy gate, not a speech detector.
    static let voiceRMS = pow(10.0, -42.35 / 20.0)

    var inputGapP95: Double { gaps.percentile(0.95) }  // raw enqueue-to-enqueue seconds
    var inputGapMax: Double { gaps.max }
    var inputGapCount: Int { gaps.count }
    var inputExcessGapP95: Double { excessGaps.percentile(0.95) }
    var inputExcessGapMax: Double { excessGaps.max }
    var voiceSeconds: Double { Double(voicedSamples) / 24_000 }
    var quietSeconds: Double { Double(samples - voicedSamples) / 24_000 }
    var clippedFraction: Double { samples > 0 ? Double(clippedSamples) / Double(samples) : 0 }
    var inputRMS: Double { samples > 0 ? sqrt(squaredSum / Double(samples)) : 0 }
    var rttP50: Double { rtts.percentile(0.50) }
    var rttP95: Double { rtts.percentile(0.95) }
    var rttMax: Double { rtts.max }
    var rttCount: Int { rtts.count }

    mutating func noteInput(pcm: Data, enqueuedAt: Double) {
        noteInput(analysis: PCMAnalysis(pcm), enqueuedAt: enqueuedAt)
    }

    mutating func noteInput(analysis: PCMAnalysis, enqueuedAt: Double) {
        let count = analysis.samples
        guard count > 0 else { return }
        let cadence = Double(count) / 24_000
        // Measure capture queue enqueue times, not the potentially delayed
        // consumer time. Packet duration accounts for the engine's cadence.
        if enqueuedAt.isFinite {
            if let previous = previousEnqueue {
                if enqueuedAt >= previous {
                    let gap = enqueuedAt - previous
                    gaps.append(gap)
                    excessGaps.append(max(0, gap - cadence))
                    previousEnqueue = enqueuedAt
                }
            } else {
                previousEnqueue = enqueuedAt
            }
        }
        samples += count
        squaredSum += analysis.squaredSum
        clippedSamples += analysis.clipped
        inputPeak = max(inputPeak, analysis.peak)
        if analysis.rms > Self.voiceRMS { voicedSamples += count }
    }

    mutating func noteRTT(_ seconds: Double) { rtts.append(seconds) }
    mutating func notePingFailure() { pingFailures += 1 }
}
