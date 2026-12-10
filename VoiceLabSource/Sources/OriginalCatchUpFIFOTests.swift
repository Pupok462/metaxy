import Foundation

enum OriginalCatchUpFIFOTests {
    static func run() {
        let check = SelfTests.assert
        func pcm(_ sample: Int16, frames: Int) -> Data {
            let samples = Array(repeating: sample.littleEndian, count: frames)
            return samples.withUnsafeBytes { Data($0) }
        }

        var fifo = OriginalCatchUpFIFO()
        let start = pcm(-3_300, frames: 4_800)
        let quietSpeech = pcm(35, frames: 480)
        let end = pcm(.min, frames: 320)
        let tick = 960 // 20 ms
        let noiseFloor = pcm(-3, frames: 480)
        check(fifo.append(start), "catch-up: original speech retained during translated tail")
        for _ in 0..<40 { _ = fifo.append(noiseFloor) }
        _ = fifo.append(quietSpeech)
        _ = fifo.append(end)
        var heard = Data()
        var withinBudget = true
        while let packet = fifo.pop(maxBytes: tick + 1) {
            withinBudget = withinBudget && packet.count <= tick && packet.count.isMultiple(of: 2)
            heard.append(packet)
        }
        check(withinBudget && fifo.bufferedBytes == 0 && fifo.bufferedSeconds == 0,
              "catch-up: every replay read fits one playout tick")
        let expected = start + pcm(-3, frames: 4_320) + quietSpeech + end
        check(heard == expected,
              "catch-up: short natural pause, quiet onset and final syllable heard exactly once in order")

        // Maintain a standing 40 ms jitter buffer for a long stretch of silence.
        let silence = pcm(0, frames: 480)
        _ = fifo.append(silence + silence)
        var directIsUnchanged = true
        for _ in 0..<100 {
            _ = fifo.append(silence)
            directIsUnchanged = directIsUnchanged && (fifo.pop(maxBytes: tick) == silence)
        }
        check(directIsUnchanged && fifo.bufferedBytes == 2 * tick,
              "catch-up: ordinary paced capture retains every quiet frame")

        fifo.reset()
        _ = fifo.append(start)
        var caughtUp = false
        for _ in 0..<100 {
            _ = fifo.append(noiseFloor)
            _ = fifo.pop(maxBytes: tick)
            if fifo.bufferedBytes == 0 { caughtUp = true; break }
        }
        check(caughtUp, "catch-up: a speaker pause returns a delayed stream to live pacing")
        _ = fifo.append(quietSpeech)
        check(fifo.pop(maxBytes: tick) == quietSpeech, "catch-up: first live word after the pause is intact")

        var limited = OriginalCatchUpFIFO(maxSeconds: 0.03)
        _ = limited.append(quietSpeech)
        check(!limited.append(end + end) && !limited.append(Data([1])) && limited.pop(maxBytes: 1) == nil,
              "catch-up: malformed, oversized and subsample operations preserve the queue")
        check(limited.pop(maxBytes: Int.max) == quietSpeech, "catch-up: overflow never evicts an already admitted word")
        _ = limited.append(end)
        limited.reset()
        check(limited.bufferedBytes == 0 && limited.pop(maxBytes: tick) == nil,
              "catch-up: stop or mute drops held audio before the next turn")

        // Model a quiet microphone with a measurable broadband floor. Use the
        // same room statistics and entirely different samples on both sides.
        for level in [-55.0, -48.0] {
            let roomRMS = 32_768 * pow(10, level / 20)
            var seed: UInt32 = 1_966_161
            func sound(frames: Int, voice: Bool = false) -> Data {
                var samples = [Int16]()
                for frame in 0..<frames {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let uniform = Double(seed) / Double(UInt32.max) * 2 - 1
                    let noise = roomRMS * sqrt(3) * uniform
                    let attack = min(1, Double(frame) / 480) // 20 ms quiet onset
                    let tone = voice ? attack * roomRMS * 1.6 * sin(2 * .pi * 168 * Double(frame) / 24_000) : 0
                    samples.append(Int16((noise + tone).rounded()).littleEndian)
                }
                return samples.withUnsafeBytes { Data($0) }
            }
            func feed(_ data: Data, into fifo: inout OriginalCatchUpFIFO, quantum: Int) {
                var offset = 0
                while offset < data.count {
                    let end = min(data.count, offset + 2 * quantum)
                    _ = fifo.append(data.subdata(in: offset..<end))
                    offset = end
                }
            }
            for quantum in [64, 256] {
                var hardware = OriginalCatchUpFIFO()
                for _ in 0..<180 {
                    let noise = sound(frames: 480)
                    feed(noise, into: &hardware, quantum: quantum)
                    _ = hardware.pop(maxBytes: tick)
                }
                _ = hardware.append(start)
                for _ in 0..<60 { feed(sound(frames: 480), into: &hardware, quantum: quantum) }
                let voice = sound(frames: 4_800, voice: true)
                feed(voice, into: &hardware, quantum: quantum)
                var result = Data()
                while let packet = hardware.pop(maxBytes: tick) { result.append(packet) }
                check(result.count < start.count + voice.count + 30_000 && result.suffix(voice.count) == voice,
                      "catch-up: \(quantum)-frame device preserves quiet voice and catches up at \(Int(level)) dBFS")
            }
            var mic = OriginalCatchUpFIFO()
            var direct = true
            for _ in 0..<100 {
                let noise = sound(frames: 480)
                _ = mic.appendLive(noise,limit:4_800)
                if mic.pop(maxBytes: tick) != noise { direct = false }
            }
            var released = OriginalCatchUpFIFO()
            released.inheritRoom(from:mic)
            mic = released
            _ = mic.append(start)
            for _ in 0..<40 { _ = mic.append(sound(frames: 480)) }
            let phrase = sound(frames: 4_800, voice: true)
            _ = mic.append(phrase)
            var replay = Data()
            while let packet = mic.pop(maxBytes: tick) { replay.append(packet) }
            check(direct && replay.starts(with: start) && replay.suffix(phrase.count) == phrase,
                  "catch-up: voiced onset at measured room level retained sample for sample (\(Int(level)) dBFS)")
            check(replay.count < start.count + phrase.count + 24_000,
                  "catch-up: 800 ms of audible room noise shortened after calibration (\(Int(level)) dBFS)")
            _ = mic.append(start)
            for _ in 0..<100 {
                _ = mic.append(sound(frames: 480))
                _ = mic.pop(maxBytes: tick)
                if mic.bufferedBytes == 0 { break }
            }
            check(mic.bufferedBytes == 0, "catch-up: paced stream returns live at \(Int(level)) dBFS room floor")
        }

        // Many reads across the internal storage reclamation boundary.
        var ordered = OriginalCatchUpFIFO()
        var expectedLong = Data()
        for index in 0..<200 {
            let part = pcm(Int16(index + 100), frames: 480)
            _ = ordered.append(part)
            expectedLong.append(part)
        }
        var heardLong = Data()
        while let packet = ordered.pop(maxBytes: 1_678) { heardLong.append(packet) }
        check(heardLong == expectedLong, "catch-up: long delayed speech replays in sample order across storage reclamation")
    }
}
