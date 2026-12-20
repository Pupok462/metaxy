import Foundation

enum OriginalPauseVADTests {
    static func run() {
        let check = SelfTests.assert
        let zero = Data(count: 1_536)
        var confirmation = OriginalPauseConfirmation()
        var ranges: [Range<Int>] = []
        for i in 0..<32 {
            if let range = confirmation.consume(zero, startFrame: i * 768, probability: 0.01) { ranges.append(range) }
        }
        check(ranges.first?.lowerBound == 4_608 && ranges.last?.upperBound == 32 * 768 - 4_608,
              "VAD: a sustained confirmed pause retains both 192 ms edges")
        check(confirmation.consume(zero, startFrame: 32 * 768, probability: 0.11) == nil,
              "VAD: uncertain posterior immediately revokes permission")
        check(confirmation.consume(zero, startFrame: 33 * 768, probability: .nan) == nil,
              "VAD: invalid posterior cannot authorize deletion")
        check(confirmation.consume(zero, startFrame: 100 * 768, probability: 0) == nil,
              "VAD: an analysis gap clears all silence history")
        var tonal = OriginalPauseConfirmation()
        var toneDeleted = false
        for frame in 0..<100 {
            let pcm = (0..<768).map { Int16(120 * sin(2 * .pi * 168 * Double(frame * 768 + $0) / 24_000)).littleEndian }
                .withUnsafeBytes { Data($0) }
            if tonal.consume(pcm, startFrame: frame * 768, probability: 0) != nil { toneDeleted = true }
        }
        check(!toneDeleted, "VAD: even a confidently wrong model cannot remove a quiet periodic voice or tone")
        var learning = OriginalPauseConfirmation()
        var noiseSeed: UInt32 = 42
        let noise = (0..<768).map { _ -> Int16 in
            noiseSeed = noiseSeed &* 1_664_525 &+ 1_013_904_223
            return Int16((Double(noiseSeed) / Double(UInt32.max) * 2 - 1) * 120).littleEndian
        }.withUnsafeBytes { Data($0) }
        for i in 0..<64 { _ = learning.consume(noise, startFrame: i * 768, probability: 0.99) }
        var learnedFromSpeech = false
        for i in 64..<82 {
            if learning.consume(noise, startFrame: i * 768, probability: 0) != nil { learnedFromSpeech = true }
        }
        check(!learnedFromSpeech, "VAD: speech-labelled noise cannot calibrate the ambient floor")
        do { _ = try SileroSpeechDetector(modelURL: nil); check(false, "VAD: missing model rejected") }
        catch { check(true, "VAD: missing model is an explicit recoverable failure") }

        do {
            let url = Bundle.main.url(forResource: "SileroVAD", withExtension: "json")!
            let ledger = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
            let references = ledger["reference"] as! [[String: Any]]
            let detector = try SileroSpeechDetector()
            var maxError: Float = 0
            var timings: [Double] = []
            for reference in references {
                detector.reset()
                var resampler = VADResampler()
                let name = reference["fixture"] as! String
                let fixture = try Data(contentsOf: Bundle.main.resourceURL!.appendingPathComponent(name))
                let pcm = Data(count: 48_000) + fixture.prefix(192_000) + Data(count: 48_000)
                let expected = reference["probabilities"] as! [Double]
                for i in expected.indices {
                    let samples = resampler.process(pcm.subdata(in: i * 1_536..<(i + 1) * 1_536))
                    let start = ProcessInfo.processInfo.systemUptime
                    let p = try detector.probability(samples)
                    timings.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                    maxError = max(maxError, abs(p - Float(expected[i])))
                }
            }
            check(maxError < 0.0001, "Silero 6.2.1: streaming context, FIR and CoreML probabilities match upstream PyTorch (<1e-4)")
            timings.sort()
            print(String(format: "VAD performance: %d frames; inference p50 %.3f ms, p95 %.3f ms; parity error %.8f",
                         timings.count, timings[timings.count / 2], timings[timings.count * 95 / 100], maxError))
            check(timings[timings.count * 95 / 100] < 32,
                  "Silero: offline p95 inference fits the 32 ms analysis cadence")
        } catch { check(false, "Silero: bundled model and reference vectors load and run: \(error)") }

        // Actual asynchronous adapter, not a fake detector. Slow producers let its
        // bounded queue drain; ordinary output never waits for this barrier.
        let resultLock = NSLock()
        var confirmed: [(UInt64, Range<Int>)] = []
        let analyzer = OriginalPauseAnalyzer { epoch, range in resultLock.withLock { confirmed.append((epoch, range)) } }
        for i in 0..<64 {
            analyzer.submit(zero, epoch: 7, startFrame: i * 768)
            analyzer.finishAnalysisForTesting()
        }
        check(!analyzer.snapshot().failed && !confirmed.isEmpty && confirmed.allSatisfy { $0.0 == 7 },
              "Silero: real asynchronous analysis confirms a long quiet pause on its source epoch")
        let count = confirmed.count
        analyzer.submit(zero, epoch: 8, startFrame: 0)
        analyzer.finishAnalysisForTesting()
        check(confirmed.count == count, "Silero: a new epoch cannot inherit previous silence or recurrent state")
        analyzer.submit(Data(count: OriginalPauseAnalyzer.maximumPendingBytes + 2), epoch: 8, startFrame: 768)
        check(analyzer.snapshot().rejectedPackets == 1 && analyzer.snapshot().pendingBytes == 0,
              "Silero: overload rejects analysis only and bounds pending memory")
        analyzer.close()
        analyzer.submit(zero, epoch: 8, startFrame: 768)
        analyzer.finishAnalysisForTesting()
        check(confirmed.count == count, "Silero: shutdown rejects new work")
        let failed = OriginalPauseAnalyzer(makeDetector: { throw SileroSpeechDetector.Failure.missingModel }) { _, _ in
            check(false, "VAD: a failed model must never authorize deletion")
        }
        failed.submit(zero, epoch: 0, startFrame: 0)
        failed.finishAnalysisForTesting()
        check(failed.snapshot().failed && failed.snapshot().pendingBytes == 0,
              "VAD: loading failure disables only the analyzer and releases pending memory")
        failed.close()
        verifyPlayout()

    }

    private static func verifyPlayout() {
        let check = SelfTests.assert
        guard let url = Bundle.main.url(forResource: "ProviderSmoke-ru", withExtension: "pcm"),
              let fixture = try? Data(contentsOf: url) else { check(false, "VAD: speech fixture available"); return }
        for gain: Float in [1, 0.03] {
            let voice = fixture.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data in
                (0..<raw.count / 2).map {
                    Int16((Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) * gain).rounded()).littleEndian
                }.withUnsafeBytes { Data($0) }
            }
            var seed: UInt32 = 42
            let noise = (0..<72_000).map { _ -> Int16 in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return Int16((Double(seed) / Double(UInt32.max) * 2 - 1) * 120).littleEndian
            }.withUnsafeBytes { Data($0) }
            let input = voice + noise + voice
            let playout = FastOriginalPlayout()
            // Odd 256-frame device callbacks must not change model windows.
            for start in stride(from: 0, to: input.count, by: 512) {
                playout.capture(input.subdata(in: start..<min(input.count, start + 512)), epoch: 1)
                playout.finishVADForTesting()
            }
            check(playout.pop(maxBytes: 960) == nil, "VAD integration: original remains held behind translation")
            playout.release(through: 1)
            var heard = Data()
            while let part = playout.pop(maxBytes: 960) { heard.append(part) }
            check(heard.starts(with: voice) && heard.suffix(voice.count) == voice,
                  "VAD integration: both synthetic phrases survive byte-for-byte, including quiet speech (gain \(gain))")
            print("VAD integration: gain=\(gain) removed=\(playout.snapshotPauseReduction()) s input=\(input.count) output=\(heard.count)")
            check(playout.snapshotPauseReduction() > 1 && heard.count < input.count - 48_000,
                  "VAD integration: calibrated noisy pause removes over one second of backlog (gain \(gain))")
            check(!playout.overflowed, "VAD integration: bounded real FIFO does not overflow")
            playout.close()
        }
    }

}
