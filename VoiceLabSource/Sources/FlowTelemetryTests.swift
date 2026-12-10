import Foundation

enum FlowTelemetryTests {
    private static func check(_ condition: Bool, _ label: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL: FlowTelemetry \(label)\n".utf8))
            exit(1)
        }
        print("PASS: FlowTelemetry \(label)")
    }
    private static func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.000001 }
    private static func packet(_ samples: [Int16]) -> Data {
        var data = Data()
        for sample in samples {
            let bits = UInt16(bitPattern: sample)
            data.append(UInt8(truncatingIfNeeded: bits))
            data.append(UInt8(bits >> 8))
        }
        return data
    }
    static func run() {
        var empty = FlowTelemetry()
        empty.noteInput(pcm: Data(), enqueuedAt: 1)
        empty.noteRTT(.nan)
        empty.noteRTT(-1)
        check(empty.inputGapCount == 0 && empty.rttCount == 0 &&
              empty.inputRMS == 0 && empty.inputPeak == 0 && empty.clippedFraction == 0,
              "empty or invalid samples do not fabricate readings")
        // Real capture computes this pass once; the UI and telemetry receive
        // the same metrics without decoding the packet again on MainActor.
        let measured = PCMAnalysis(packet([0, 16384, -16384, 32767, -32768]))
        check(measured.samples == 5 && measured.peak == 1 && measured.clipped == 2 &&
              near(measured.rms, sqrt((0.25 + 0.25 + pow(32767.0/32768,2) + 1)/5)),
              "combined capture analysis matches PCM16 energy and clipping")
        var muted = FlowTelemetry()
        muted.noteInput(analysis: .silence(samples: measured.samples), enqueuedAt: 1)
        check(muted.inputPeak == 0 && muted.inputRMS == 0 && muted.voiceSeconds == 0 &&
              near(muted.quietSeconds, Double(measured.samples)/24_000),
              "intentional mute exposes timing but not original signal")
        for cadence in [0.04, 0.06, 0.2] {
            var t = FlowTelemetry()
            let n = Int(24_000 * cadence)
            let tone = packet(Array(repeating: Int16(16_384), count: n))
            let quiet = Data(repeating: 0, count: n * 2)
            t.noteInput(pcm: tone, enqueuedAt: 10)
            t.noteInput(pcm: quiet, enqueuedAt: 10 + cadence)
            t.noteInput(pcm: tone, enqueuedAt: 10 + cadence * 2 + 0.3)
            check(near(t.voiceSeconds, cadence * 2) && near(t.quietSeconds, cadence),
                  "energy duration at \(cadence) s cadence")
            check(near(t.inputGapP95, cadence + 0.3) && near(t.inputGapMax, cadence + 0.3) &&
                  near(t.inputExcessGapMax, 0.3) && t.inputGapCount == 2,
                  "raw enqueue gap and excess over \(cadence) s nominal frame")
            check(near(t.inputPeak, 0.5) && near(t.inputRMS, sqrt(1.0 / 6.0)),
                  "sample-weighted RMS and peak at \(cadence) s cadence")
        }
        var t = FlowTelemetry()
        t.noteInput(pcm: packet([-32768, -32767, 32767, 0, 100, -100, 16384, -16384]), enqueuedAt: 2)
        check(near(t.clippedFraction, 3.0 / 8) && t.inputPeak == 1, "positive and negative PCM clipping rails")
        t.noteRTT(0.25); t.noteRTT(0.05); t.noteRTT(0.10)
        t.notePingFailure()
        check(near(t.rttP50, 0.1) && near(t.rttP95, 0.25) && near(t.rttMax, 0.25) &&
              t.rttCount == 3 && t.pingFailures == 1, "RTT nearest ranks and failure count")
        for _ in 0..<256 { t.noteRTT(0.04) }
        check(near(t.rttP95, 0.04) && near(t.rttMax, 0.04) && t.rttCount == 259,
              "RTT window evicts old spikes, total valid sample count remains")
        let pcm = Data(repeating: 0, count: 1920)
        var gap = FlowTelemetry()
        gap.noteInput(pcm: pcm, enqueuedAt: 1)
        gap.noteInput(pcm: pcm, enqueuedAt: 2)
        for i in 1...256 { gap.noteInput(pcm: pcm, enqueuedAt: 2 + Double(i) * 0.04) }
        gap.noteInput(pcm: pcm, enqueuedAt: 0)
        gap.noteInput(pcm: pcm, enqueuedAt: .nan)
        check(near(gap.inputGapP95, 0.04) && near(gap.inputGapMax, 0.04) &&
              gap.inputGapCount == 257, "gap window and out-of-order/invalid timestamps")
    }
}
