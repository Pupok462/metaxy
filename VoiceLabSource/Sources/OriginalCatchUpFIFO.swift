import Foundation

/// Locally captured original speech waiting for its turn at the virtual microphone.
/// The caller serializes access and budgets reads against the playout clock.
struct OriginalCatchUpFIFO {
    private static let bytesPerSecond = 48_000    // 24 kHz, mono PCM16LE
    private static let analysisFrames = 240      // 10 ms
    private static let naturalPauseFrames = 4_320 // 180 ms

    private static let catchUpThresholdBytes = 5_760 // 120 ms

    private let byteLimit: Int
    private var storage = Data()
    private var readOffset = 0
    private var quietFrames = 0
    private var catchingUp = false
    private var room = AmbientFloor()
    private var quietLookback = Data()

    init(maxSeconds: Double = 24) {
        let seconds = maxSeconds.isFinite ? min(24, max(0, maxSeconds)) : 24
        byteLimit = Int(seconds * Double(Self.bytesPerSecond / 2)) * 2
    }

    var bufferedBytes: Int { storage.count - readOffset }
    var bufferedSeconds: Double { Double(bufferedBytes) / Double(Self.bytesPerSecond) }

    // Ordinary microphone monitoring follows the device clock. A blocked
    // consumer resumes with recent PCM, including soft consonants and room
    // tone. Only an intentional translation handoff needs pause analysis.
    mutating func inheritRoom(from previous: Self) {
        room = previous.room
    }

    mutating func appendLive(_ pcm: Data, limit: Int) -> Bool {
        guard pcm.count.isMultiple(of: 2) else { return false }
        // Learn the room while the user is live. Deliver these bytes intact.
        // Calibration takes longer than many pauses after a short held turn.
        pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count {
                let frames = min(Self.analysisFrames,(raw.count-offset)/2)
                _ = room.pause(raw,offset:offset,frames:frames,allowRecalibration:true)
                offset += frames*2
            }
        }
        if pcm.count >= limit {
            storage = Data(pcm.suffix(limit))
            readOffset = 0
        } else {
            let discard = bufferedBytes + pcm.count - limit
            if discard > 0 { readOffset += discard }
            if readOffset > 0 {
                storage = storage.subdata(in: readOffset..<storage.count)
                readOffset = 0
            }
            storage.append(pcm)
        }
        return true
    }

    /// Append atomically. An oversized voiced packet never evicts older syllables.
    @discardableResult
    mutating func append(_ pcm: Data) -> Bool {
        guard pcm.count.isMultiple(of: 2) else { return false }
        guard !pcm.isEmpty else { return true }
        let oldCount = storage.count
        let oldQuiet = quietFrames
        let oldCatchUp = catchingUp
        let oldRoom = room
        let oldLookback = quietLookback
        if bufferedBytes >= Self.catchUpThresholdBytes { catchingUp = true }
        let accepted = pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            while start < bytes.count {
                let remaining = (bytes.count - start) / 2
                // Split a callback evenly so an odd hardware quantum (e.g. 256
                // frames) has two analyzable halves instead of a 16-frame tail.
                let windows = (remaining - 1) / Self.analysisFrames + 1
                let frames = remaining / windows
                let retain: Int
                let pause = room.pause(raw, offset: start, frames: frames, allowRecalibration: !catchingUp)
                if let pause {
                    // Once caught up, pass the actual room sound through normally.
                    retain = catchingUp ? min(frames, Self.naturalPauseFrames - quietFrames) : frames
                    quietFrames = min(Self.naturalPauseFrames, quietFrames + frames)
                    if pause == .room && retain < frames {
                        // A quiet onset can resemble room sound for a few milliseconds.
                        // Remember the last 40 ms and restore it when speech begins.
                        let skipped = (frames - retain) * 2
                        quietLookback.append(bytes.baseAddress!.advanced(by: start + retain * 2), count: skipped)
                        if quietLookback.count > 1_920 { quietLookback = Data(quietLookback.suffix(1_920)) }
                    } else if pause == .digital {
                        quietLookback = Data()
                    }
                } else {
                    guard quietLookback.count <= byteLimit - bufferedBytes else { return false }
                    storage.append(quietLookback)
                    quietLookback = Data()
                    retain = frames
                    quietFrames = 0
                }
                guard retain * 2 <= byteLimit - bufferedBytes else { return false }
                if retain > 0 {
                    storage.append(bytes.baseAddress!.advanced(by: start), count: retain * 2)
                }
                start += frames * 2
            }
            return true
        }
        if !accepted {
            storage.removeLast(storage.count - oldCount)
            quietFrames = oldQuiet
            catchingUp = oldCatchUp
            room = oldRoom
            quietLookback = oldLookback
        }
        return accepted
    }

    /// Consume only complete samples and never hand off more than one playout budget.
    mutating func pop(maxBytes: Int) -> Data? {
        guard maxBytes >= 2, bufferedBytes > 0 else { return nil }
        let count = min(bufferedBytes, maxBytes - maxBytes % 2)
        let result = storage.subdata(in: readOffset..<(readOffset + count))
        readOffset += count
        if readOffset == storage.count {
            discardBufferedAudio()
        } else if readOffset >= 48_000 && readOffset >= bufferedBytes {
            storage = storage.subdata(in: readOffset..<storage.count)
            readOffset = 0
        }
        return result
    }

    mutating func reset() {
        discardBufferedAudio()
        room = AmbientFloor()
    }

    mutating func discardBufferedAudio() {
        storage = Data()
        readOffset = 0
        quietFrames = 0
        catchingUp = false
        quietLookback = Data()
    }
}

// A floor is learned only from sustained, low-energy broadband sound. Match both
// the level and the shape of the calibrated room sound before shortening a pause.
// A tonal fan, music, loud background or uncertain window is left in the stream.
struct AmbientFloor {
    enum Pause { case digital, room }

    private struct Window {
        var power: Double
        var crossings: Double
        var correlation: Double

        func resembles(_ other: Window) -> Bool {
            power > other.power * 0.59 && power < other.power * 1.58
                && abs(crossings - other.crossings) < 0.10
                && abs(correlation - other.correlation) < 0.19
        }

        mutating func learn(_ other: Window, weight: Double) {
            power += weight * (other.power - power)
            crossings += weight * (other.crossings - crossings)
            correlation += weight * (other.correlation - correlation)
        }
    }

    private var floor: Window?
    private var candidate: Window?
    private var candidateFrames = 0

    private var shortHistory = Data()

    mutating func pause(_ bytes: UnsafeRawBufferPointer, offset: Int, frames: Int, allowRecalibration: Bool) -> Pause? {
        if frames >= 240 {
            shortHistory = Data()
            return classify(bytes, offset: offset, frames: frames, elapsed: frames, allowRecalibration: allowRecalibration)
        }
        // Low-latency devices can deliver less than a full window. Classify
        // with a short trailing context, without delaying their admission.
        let input = bytes.bindMemory(to: UInt8.self)
        shortHistory.append(input.baseAddress!.advanced(by: offset), count: frames * 2)
        if shortHistory.count > 480 { shortHistory = Data(shortHistory.suffix(480)) }
        let context = shortHistory
        return context.withUnsafeBytes { (history: UnsafeRawBufferPointer) in
            classify(history, offset: 0, frames: history.count / 2, elapsed: frames, allowRecalibration: allowRecalibration)
        }
    }

    private mutating func classify(_ bytes: UnsafeRawBufferPointer, offset: Int, frames: Int,
                                   elapsed: Int, allowRecalibration: Bool) -> Pause? {
        func sample(_ frame: Int) -> Int {
            let raw = bytes.loadUnaligned(fromByteOffset: offset + frame * 2, as: Int16.self)
            return Int(Int16(littleEndian: raw))
        }

        var peak = 0
        var energy = 0
        var crossings = 0
        var adjacent = 0
        var spaced = 0
        var previous = 0
        for frame in 0..<frames {
            let value = sample(frame)
            peak = max(peak, abs(value))
            if peak > 1_024 {
                clearCandidate()
                return nil
            }
            energy += value * value
            if frame > 0 {
                if (value < 0) != (previous < 0) { crossings += 1 }
                adjacent += previous * value
            }
            if frame >= 8 { spaced += sample(frame - 8) * value }
            previous = value
        }
        if peak <= 24 && energy <= frames * 64 {
            clearCandidate()
            return .digital
        }
        // At least 5 ms of signal to assess texture. Tiny device/edge slices
        // containing nonzero room audio are passed through conservatively.
        guard frames >= 120, energy > 0 else { clearCandidate(); return nil }
        let power = Double(energy) / Double(frames)
        let zcr = Double(crossings) / Double(frames - 1)
        let lag1 = Double(adjacent) / Double(energy)
        let lag8 = Double(spaced) / Double(energy)
        // A normal vowel or sustained tonal sound has correlated samples;
        // broadband room hiss has frequent zero crossings and low periodicity.
        guard power <= 180 * 180, zcr > 0.13, zcr < 0.76,
              abs(lag1) < 0.68, abs(lag8) < 0.45 else {
            clearCandidate()
            return nil
        }
        let window = Window(power: power, crossings: zcr, correlation: lag1)
        if var learned = floor, window.resembles(learned) {
            if allowRecalibration {
                learned.learn(window, weight: 0.01)
                floor = learned
            }
            clearCandidate()
            return .room
        }
        guard floor == nil || allowRecalibration else { return nil }
        if var tracking = candidate, window.resembles(tracking) {
            tracking.learn(window, weight: 0.04)
            candidate = tracking
            candidateFrames += elapsed
        } else {
            candidate = window
            candidateFrames = elapsed
        }
        if candidateFrames >= 18_000 { // 750 ms of consistent acoustic evidence
            floor = candidate
            clearCandidate()
            return .room
        }
        return nil
    }

    private mutating func clearCandidate() {
        candidate = nil
        candidateFrames = 0
    }
}
