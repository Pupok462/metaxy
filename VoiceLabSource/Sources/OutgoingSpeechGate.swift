import Foundation

// The outgoing GPT-Live socket consumes 24 kHz mono PCM16. This gate runs
// after capture admission, so its lookback can contain only admitted input.
struct OutgoingSpeechGate {
    enum Decision: Equatable {
        case append(Data)
        case enterIdle(Data)
        case idle
        case resume(Data)
    }

    static let initialQuietFrames = 11_520 // 480 ms at a silent startup
    static let tailFrames = 30_720         // 1.28 s protects short interword pauses
    static let lookbackBytes = 5_760     // 120 ms of quiet onsets
    private var floor = AmbientFloor()
    private var lowRoom = LowFrequencyRoomFloor()
    private var sawSignal = false
    private var quietFrames = 0
    private var lookback = Data()
    private(set) var isIdle = false

    mutating func admit(_ pcm: Data) -> Decision {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return .append(pcm) }
        let quiet = pcm.withUnsafeBytes { raw -> Bool in
            var allQuiet = true
            var offset = 0
            while offset < raw.count {
                let frames = min(240, (raw.count - offset) / 2)
                if floor.pause(raw, offset: offset, frames: frames, allowRecalibration: !isIdle) == nil {
                    allQuiet = false
                }
                offset += frames * 2
            }
            let lowRoomQuiet = lowRoom.matches(raw)
            return allQuiet || lowRoomQuiet
        }
        if !quiet {
            sawSignal = true
            quietFrames = 0
            guard isIdle else { return .append(pcm) }
            isIdle = false
            // Exact zeros carry no onset. A whisper or a low-energy consonant
            // might, so retain every sample of a nonzero lookback.
            let attack = lookback.contains(where: { $0 != 0 }) ? lookback + pcm : pcm
            lookback.removeAll(keepingCapacity: true)
            return .resume(attack)
        }
        if isIdle {
            if pcm.count >= Self.lookbackBytes {
                lookback = Data(pcm.suffix(Self.lookbackBytes))
            } else {
                let excess = lookback.count + pcm.count - Self.lookbackBytes
                if excess > 0 { lookback.removeFirst(excess) }
                lookback.append(pcm)
            }
            return .idle
        }
        quietFrames += pcm.count / 2
        if quietFrames >= (sawSignal ? Self.tailFrames : Self.initialQuietFrames) {
            isIdle = true
            return .enterIdle(pcm)
        }
        return .append(pcm)
    }
}

// Some microphone processing leaves very quiet, low-frequency room noise
// with strongly correlated adjacent samples. A quiet vowel is correlated
// too, but repeats at its pitch period. Leave periodic or uncertain PCM live.
private struct LowFrequencyRoomFloor {
    private var candidateFrames = 0
    private var calibrated = false

    mutating func matches(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let n = bytes.count / 2
        guard n >= 480 else { return false }
        func value(_ i: Int) -> Int {
            Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self)))
        }
        var energy = 0
        var differenceEnergy = 0
        var previous = value(0)
        for i in 0..<n {
            let sample = value(i)
            guard abs(sample) <= (calibrated ? 320 : 192) else { candidateFrames = 0; return false }
            energy += sample * sample
            differenceEnergy += (sample - previous) * (sample - previous)
            previous = sample
        }
        guard energy > 0, energy <= n * (calibrated ? 84 * 84 : 54 * 54),
              differenceEnergy <= n * (calibrated ? 8 * 8 : 4 * 4) else {
            candidateFrames = 0
            return false
        }
        // Test 80–600 Hz at 24 kHz. Evaluate every eighth sample, with a
        // shared analysis interval so lag length cannot hide a periodic vowel.
        var reference = 0
        for i in stride(from: 0, to: n - 304, by: 8) {
            let x = value(i)
            reference += x * x
        }
        for lag in stride(from: 40, through: 304, by: 8) {
            var cross = 0
            var shifted = 0
            for i in stride(from: 0, to: n - 304, by: 8) {
                let x = value(i + lag)
                shifted += x * x
                cross += value(i) * x
            }
            if cross > 0, Double(cross) * Double(cross) > (calibrated ? 0.72 : 0.55) * Double(reference) * Double(shifted) {
                candidateFrames = 0
                return false
            }
        }
        if !calibrated {
            candidateFrames += n
            if candidateFrames >= 19_200 { calibrated = true } // 800 ms
        }
        return calibrated
    }
}
