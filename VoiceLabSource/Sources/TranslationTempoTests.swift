import Foundation

enum TranslationTempoTests {
    static func run() {
        var silence = SilenceQueueCompactor()
        let quietWord = [Float](repeating: 1 / 32768, count: 240)
        _ = silence.leadingFramesToSkip(quietWord)
        _ = silence.framesToKeep(quietWord, queued: 0, stopAtPause: true)
        // The device drains every interval. This used to schedule all 14 s.
        let zero = [Float](repeating: 0, count: 2400)
        var kept = 0
        for _ in 0..<140 { kept += silence.framesToKeep(zero, queued: 0, stopAtPause: true) }
        SelfTests.assert(kept == 4320 && silence.trimmedFrames == 14 * 24000 - 4320,
                         "accuracy playout rests after 180ms of digital silence even on an empty device queue")
        SelfTests.assert(!silence.resumesFromIdle(quietWord, queued: 1) && !silence.resumesFromIdle(zero, queued: 0) &&
                         silence.resumesFromIdle(quietWord, queued: 0), "resume immediately only on new speech after a drained deliberate pause")
        let mixed = [Float](repeating: 0, count: 230) + [Float](repeating: -1 / 32768, count: 10)
        SelfTests.assert(silence.framesToKeep(mixed, queued: 0, stopAtPause: true) == mixed.count &&
                         !silence.resumesFromIdle(quietWord, queued: 0), "preserve a one-LSB onset plus its complete mixed buffer and rearm jitter protection for speech")
        var tempo = TranslationPlaybackTempo()
        // Continuous non-silent 40 ms synthetic speech packets, at 115% of wall-clock capacity.
        let packet = Array(repeating: Float(0.17), count: 960)
        var queuedFrames = 0.0
        var maximumFrames = 0.0
        for _ in 0..<18_000 {
            queuedFrames += Double(packet.count)
            tempo.update(queuedSeconds: queuedFrames / 24_000, translationOnly: true)
            maximumFrames = max(maximumFrames, queuedFrames)
            queuedFrames = max(0, queuedFrames - Double(packet.count) * Double(tempo.rate) / 1.15)
        }
        SelfTests.assert(maximumFrames < 2 * 24_000, "12 minutes of synthetic voiced PCM at 115% load stay below two seconds in the playout simulation")
        tempo.update(queuedSeconds: 3, translationOnly: false)
        SelfTests.assert(tempo.rate == 1, "unbuffered microphone PCM uses normal speed")
        // Model a paced, continuously voiced mic after the measured three-second
        // handoff. A 1x reader leaves the same three seconds queued forever.
        var delay = 3.08 + 0.28
        for _ in 0..<1_700 {
            let hardware = min(0.28, delay)
            tempo.update(queuedSeconds: hardware, translationOnly: false, originalFIFOSeconds: delay - hardware)
            delay = max(0.02, delay + 0.02 * (1 - Double(tempo.rate)))
        }
        SelfTests.assert(delay <= 0.081 && tempo.rate == 1,
                         "ordered original catches up within 34s under uninterrupted speech, with 3.08s FIFO and 280ms device queue")
        tempo.update(queuedSeconds: 0.28, translationOnly: false, originalFIFOSeconds: 0.10)
        SelfTests.assert(tempo.rate == 1, "ordinary 100ms microphone monitor keeps normal pitch and speed")
        tempo.update(queuedSeconds: 0.28, translationOnly: false, originalFIFOSeconds: 2.0)
        SelfTests.assert(tempo.rate == 1.20, "delayed original uses bounded pitch-preserving acceleration")
        tempo.update(queuedSeconds: 0.28, translationOnly: false)
        SelfTests.assert(tempo.rate == 1, "interrupt or mixed playout restores normal original tempo immediately")
        tempo.update(queuedSeconds: 0.8, translationOnly: true)
        SelfTests.assert(tempo.rate == 1, "brief translated speech bursts retain normal speed")
        tempo.update(queuedSeconds: 1.8, translationOnly: true)
        tempo.update(queuedSeconds: 1.3, translationOnly: true)
        SelfTests.assert(tempo.rate == 1.20, "catch-up has hysteresis at moderate backlog")
        tempo.update(queuedSeconds: 0.4, translationOnly: true)
        SelfTests.assert(tempo.rate == 1, "drained translated queue restores normal speed")
    }
}
