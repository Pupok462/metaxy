import Foundation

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
        guard allowRecalibration else { clearCandidate(); return nil }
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
