import Foundation
import CoreMedia

// An outgoing flow has one capture consumer. A route epoch marks the first
// speech sample eligible for a new translation turn; it is independent of
// websocket generations, which identify the provider connection.
enum FastTalkRoute: Equatable, Sendable {
    case original
    case pending
    case translation
    case draining
    case closed
}

struct FastTalkStamp: Equatable, Sendable {
    let mode: FastTalkRoute
    let epoch: UInt64
    var route: FastTalkRoute { mode }
}

struct FastTalkAdmission: Equatable, Sendable {
    let stamp: FastTalkStamp
    let trimPrefix: Int
    let silence: Bool
    let voicePrefixCount: Int?
    init(stamp: FastTalkStamp, trimPrefix: Int, silence: Bool, voicePrefixCount: Int? = nil) {
        self.stamp = stamp
        self.trimPrefix = trimPrefix
        self.silence = silence
        self.voicePrefixCount = voicePrefixCount
    }
    var epoch: UInt64 { stamp.epoch }
    var route: FastTalkRoute { stamp.mode }
}

struct FastTalkOriginalSlice: Equatable, Sendable {
    let epoch: UInt64
    let sampleRange: Range<Int>
}

struct FastTalkCaptureSplit {
    let precedingOriginal: FastTalkOriginalSlice?
    let original: FastTalkOriginalSlice?
    let provider: FastTalkAdmission?
    var laterOriginals: [FastTalkOriginalSlice] = []
    var resumedResampler: StreamResampler?
    var providerAfterRelease = false
}

/// Thread-safe because a key action and AVCapture callback run on different
/// queues. The same epoch must be checked at the consumer, after packetizing;
/// a route may change while a producer is resampling or awaiting the consumer.
final class FastTalkCaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var mode: FastTalkRoute
    private var epoch: UInt64 = 0
    private var overflowEpoch: UInt64?
    // nil is used only by the initial route, before a user edge.
    private var boundary: CMTime?
    private var turnStart: CMTime?
    private var stopBoundary: CMTime?
    // A delayed mic callback can arrive after playback has returned to
    // original. Keep its local capture boundary at release, across that flip.
    private var originalStart: CMTime?
    private var originalEpoch: UInt64 = 0
    // Device frames may straddle both edges of a short tap. Retain the
    // previous local interval so its prefix precedes this turn's local suffix.
    private var precedingOriginal: (start: CMTime?, end: CMTime, epoch: UInt64)?

    // Future key intervals keep their own sample boundaries while the current
    // turn still owns the provider. Their PCM must never enter local playout.
    private final class QueuedTurn {
        let start: CMTime
        let epoch: UInt64
        var end: CMTime?
        var held = true
        var pcm = Data()
        var resampler = StreamResampler()
        init(start: CMTime, epoch: UInt64) { self.start = start; self.epoch = epoch }
    }
    private var queued: [QueuedTurn] = []
    private var resumedResampler: StreamResampler?
    private var queuedBytes = 0
    private var queueOverflow = false
    var hasQueuedTurns: Bool { lock.withLock { !queued.isEmpty } }
    var hasLatchedQueuedTurn: Bool { lock.withLock { queued.last.map { !$0.held && $0.end == nil } ?? false } }
    var capturingQueuedTurn: Bool { lock.withLock { queued.last.map { $0.end == nil } ?? false } }
    var queuedOverflowed: Bool { lock.withLock { queueOverflow } }

    func enqueueHold(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> Bool {
        lock.withLock {
            guard mode != .closed, stopBoundary != nil, queued.last.map({ $0.end != nil }) ?? true else { return false }
            guard queued.count < 32 else { queueOverflow = true; return false }
            queued.append(QueuedTurn(start:time, epoch:(queued.last?.epoch ?? epoch) + 1))
            return true
        }
    }

    func sealQueuedHold(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> Bool {
        lock.withLock {
            guard let turn = queued.last, turn.end == nil else { return false }
            turn.end = time
            return true
        }
    }

    func latchQueuedHold() -> Bool {
        lock.withLock {
            guard let turn = queued.last, turn.end == nil else { return false }
            turn.held = false
            return true
        }
    }

    func promoteQueuedHold() -> (epoch: UInt64, prefix: Data, held: Bool)? {
        lock.withLock {
            guard mode != .closed, let next = queued.first, !queueOverflow else { return nil }
            precedingOriginal = (stopBoundary,next.start,epoch)
            epoch = next.epoch
            mode = .pending
            turnStart = next.start
            boundary = next.start
            stopBoundary = next.end
            resumedResampler = next.resampler
            queued.removeFirst()
            queuedBytes -= next.pcm.count
            return (epoch,next.pcm,next.held)
        }
    }

    // Called under the same lock as promotion and the capture split.
    private func discardQueued() {
        epoch = queued.last?.epoch ?? epoch
        resumedResampler = nil
        queued.removeAll()
        queuedBytes = 0
        queueOverflow = false
    }

    var turnSealed: Bool { lock.withLock { stopBoundary != nil } }

    /// Keep the release timestamp even if the websocket is still connecting.
    func sealPending(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        lock.withLock {
            if mode == .pending && stopBoundary == nil { stopBoundary = time }
        }
    }

    init(initial: FastTalkRoute = .original) {
        self.mode = initial
    }

    var snapshot: FastTalkStamp {
        lock.withLock { FastTalkStamp(mode: mode, epoch: epoch) }
    }
    var currentEpoch: UInt64 { snapshot.epoch }
    var currentRoute: FastTalkRoute { snapshot.mode }

    /// Pending->translation and translation->draining retain the same
    /// admitted turn. PCM already admitted before the stop edge may drain.
    /// No other transition can inherit a packet from the prior route.
    @discardableResult
    func transition(to next: FastTalkRoute,
                    at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> UInt64 {
        lock.withLock {
            guard mode != .closed, next != mode else { return epoch }
            let previous = mode
            let previousEpoch = epoch
            let retainsTurn = previous == .pending && next == .translation
                || previous == .translation && next == .draining
            if next == .closed || next == .original { discardQueued() }
            if !retainsTurn { epoch &+= 1 }
            if previous == .original && (next == .pending || next == .translation) {
                precedingOriginal = (originalStart, time, originalEpoch)
            }
            mode = next
            if next == .original {
                originalStart = stopBoundary ?? time
                originalEpoch = stopBoundary == nil ? epoch : previousEpoch
            }
            if next == .pending || (next == .translation && previous != .pending) {
                stopBoundary = nil
                turnStart = time
            } else if next == .original || next == .closed {
                stopBoundary = nil
                turnStart = nil
            }
            if next == .draining && stopBoundary == nil { stopBoundary = time }
            // An accepted handshake must not move the actual tap boundary
            // forward. Otherwise audio captured while connecting disappears.
            if !(previous == .pending && next == .translation) {
                boundary = time
            }
            return epoch
        }
    }

    func noteProviderDrop(epoch packetEpoch: UInt64, isSilence: Bool) {
        lock.withLock {
            guard packetEpoch == epoch, mode != .closed, mode != .original else { return }
            // Post-release zeros only clock the provider. Lost voiced input
            // is reported once and can never be mistaken for a later turn.
            if stopBoundary == nil || !isSilence { overflowEpoch = epoch }
        }
    }
    func takeProviderOverflow() -> Bool {
        lock.withLock {
            defer { overflowEpoch = nil }
            return overflowEpoch == epoch
        }
    }

    /// Hard interruption starts a new local capture interval even when the
    /// previous mode was already original and catching up.
    @discardableResult
    func interruptWithOriginal(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> UInt64 {
        lock.withLock {
            guard mode != .closed else { return epoch }
            discardQueued()
            epoch &+= 1
            mode = .original
            boundary = time
            originalStart = time
            originalEpoch = epoch
            turnStart = nil
            stopBoundary = nil
            precedingOriginal = nil
            return epoch
        }
    }

    func accepts(epoch expected: UInt64) -> Bool {
        lock.withLock { mode != .closed && epoch == expected }
    }

    /// Conservative admission for a caller that cannot trim a sample buffer.
    /// A late original callback never becomes cloud speech. With no clock the
    /// initial original route may still play locally; after an edge we need a
    /// valid timestamp before admitting raw audio.
    func admit(capturedAt time: CMTime) -> FastTalkStamp? {
        lock.withLock {
            guard mode != .closed else { return nil }
            if stopBoundary != nil { return nil }
            if let boundary {
                guard boundary.isNumeric, time.isNumeric, CMTimeCompare(time,boundary) >= 0 else { return nil }
            } else if mode != .original {
                return nil
            }
            return FastTalkStamp(mode: mode, epoch: epoch)
        }
    }

    /// If the host-clock sample buffer straddles the key edge, crop the old
    /// portion rather than losing the very first post-tap syllable. Round
    /// toward the safe (later) sample and discard an entirely old buffer.
    func admit(capturedAt time: CMTime, sampleCount: Int, sampleRate: Double) -> FastTalkAdmission? {
        lock.withLock { admissionLocked(time, sampleCount, sampleRate) }
    }

    /// Classify both destinations from the same gate snapshot. Only provider
    /// samples enter its packetizer; a later route change cannot reinterpret
    /// a local suffix as provider input.
    func split(capturedAt time: CMTime, sampleCount: Int, sampleRate: Double, samples: [Float] = []) -> FastTalkCaptureSplit {
        lock.withLock {
            let none = FastTalkCaptureSplit(precedingOriginal: nil, original: nil, provider: nil)
            guard mode != .closed, sampleCount > 0, sampleRate.isFinite, sampleRate > 0 else { return none }
            let localStart = mode == .original ? originalStart : stopBoundary
            let local: FastTalkOriginalSlice?
            if localStart != nil || mode == .original {
                local = localSlice(start: localStart, end: queued.first?.start, epoch: mode == .original ? originalEpoch : epoch,
                                   at: time, count: sampleCount, rate: sampleRate)
            } else {
                local = nil
            }
            let preceding = precedingOriginal.flatMap {
                localSlice(start: $0.start, end: $0.end, epoch: $0.epoch, at: time, count: sampleCount, rate: sampleRate)
            }
            let provider = mode == .original ? nil : admissionLocked(time, sampleCount, sampleRate)
            let afterRelease = stopBoundary.map {
                $0.isNumeric && time.isNumeric && CMTimeCompare(time,$0) >= 0
            } ?? false
            var laterOriginals: [FastTalkOriginalSlice] = []
            for (index, turn) in queued.enumerated() {
                if !queueOverflow, samples.count == sampleCount,
                   let slice = localSlice(start:turn.start,end:turn.end,epoch:turn.epoch,at:time,count:sampleCount,rate:sampleRate) {
                    let pcm = AudioCodec.encode(turn.resampler.push(Array(samples[slice.sampleRange]),rate:sampleRate))
                    if pcm.count <= 32 * 48_000 - queuedBytes {
                        turn.pcm.append(pcm)
                        queuedBytes += pcm.count
                    } else { queueOverflow = true }
                }
                if let end = turn.end, let local = localSlice(start:end,end:index+1 < queued.count ? queued[index+1].start : nil,
                    epoch:turn.epoch,at:time,count:sampleCount,rate:sampleRate) { laterOriginals.append(local) }
            }
            let resume = provider == nil ? nil : resumedResampler
            if provider != nil { resumedResampler = nil }
            return FastTalkCaptureSplit(precedingOriginal: preceding, original: local, provider: provider,
                                        laterOriginals:laterOriginals, resumedResampler:resume, providerAfterRelease:provider != nil && afterRelease)
        }
    }

    private func localSlice(start: CMTime?, end: CMTime?, epoch: UInt64,
                            at time: CMTime, count: Int, rate: Double) -> FastTalkOriginalSlice? {
        var first = 0
        var last = count
        if let start {
            guard let index = sampleOffset(at: start, from: time, rate: rate, roundUp: true),
                  index < Double(count) else { return nil }
            first = Int(max(0, index))
        }
        if let end {
            guard let index = sampleOffset(at: end, from: time, rate: rate, roundUp: false), index > 0 else { return nil }
            last = Int(min(Double(count), index))
        }
        guard first < last else { return nil }
        return FastTalkOriginalSlice(epoch: epoch, sampleRange: first..<last)
    }

    private func admissionLocked(_ time: CMTime, _ sampleCount: Int, _ sampleRate: Double) -> FastTalkAdmission? {
        guard mode != .closed, sampleCount > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let stamp = FastTalkStamp(mode: mode, epoch: epoch)
        if let stop = stopBoundary {
            // A delayed device callback can straddle the stop edge.
            // Keep only complete samples inside the admitted speech interval.
            guard let start = turnStart,
                  time.isNumeric, start.isNumeric, stop.isNumeric else {
                return FastTalkAdmission(stamp: stamp, trimPrefix: 0, silence: true)
            }
            guard let lower = sampleOffset(at: start, from: time, rate: sampleRate, roundUp: true),
                  let upper = sampleOffset(at: stop, from: time, rate: sampleRate, roundUp: false) else {
                return FastTalkAdmission(stamp: stamp, trimPrefix: 0, silence: true)
            }
            let first = Int(min(Double(sampleCount), max(0, lower)))
            let last = Int(min(Double(sampleCount), max(0, upper)))
            guard last > first else {
                return FastTalkAdmission(stamp: stamp, trimPrefix: 0, silence: true)
            }
            return FastTalkAdmission(stamp: stamp, trimPrefix: first, silence: false,
                                     voicePrefixCount: last - first)
        }
        guard let boundary else {
            guard mode == .original else { return nil }
            return FastTalkAdmission(stamp: stamp, trimPrefix: 0, silence: false)
        }
        guard boundary.isNumeric, time.isNumeric else { return nil }
        if CMTimeCompare(time, boundary) >= 0 {
            return FastTalkAdmission(stamp: stamp, trimPrefix: 0, silence: false)
        }
        guard let rounded = sampleOffset(at: boundary, from: time, rate: sampleRate, roundUp: true),
              rounded > 0, rounded < Double(sampleCount) else { return nil }
        return FastTalkAdmission(stamp: stamp, trimPrefix: Int(rounded), silence: false)
    }

    private func sampleOffset(at edge: CMTime, from time: CMTime, rate: Double, roundUp: Bool) -> Double? {
        let delta = CMTimeSubtract(edge, time)
        guard delta.isNumeric else { return nil }
        if rate == rate.rounded(), rate <= Double(Int32.max), rate >= 1 {
            let scaled = CMTimeConvertScale(delta, timescale: Int32(rate),
                                            method: roundUp ? .roundTowardPositiveInfinity : .roundTowardNegativeInfinity)
            return scaled.isNumeric ? Double(scaled.value) : nil
        }
        let offset = CMTimeGetSeconds(delta) * rate
        guard offset.isFinite else { return nil }
        return roundUp ? ceil(offset) : floor(offset)
    }
}

/// Bound the *post-tap* PCM pending provider readiness through the connection deadline in 24kHz,
/// mono, signed 16-bit samples. Never drop the beginning to make room for a
/// later chunk: overflow invalidates the entire turn. Epoch matches are
/// required both when appending and releasing.
struct FastTalkBuffer {
    static let bytesPerSecond = 48_000
    static let connectionDeadline: Double = 10
    private let byteLimit: Int
    private var activeEpoch: UInt64?
    private var packets: [Data] = []
    private(set) var bufferedBytes = 0

    init(maxSeconds: Double = Self.connectionDeadline) {
        let seconds = maxSeconds.isFinite ? min(Self.connectionDeadline, max(0, maxSeconds)) : Self.connectionDeadline
        byteLimit = Int(seconds * Double(Self.bytesPerSecond))
    }

    var isArmed: Bool { activeEpoch != nil }
    var packetCount: Int { packets.count }
    var bufferedSeconds: Double { Double(bufferedBytes) / Double(Self.bytesPerSecond) }

    mutating func begin(epoch: UInt64) {
        reset()
        activeEpoch = epoch
    }

    @discardableResult
    mutating func append(data: Data, epoch: UInt64) -> Bool {
        guard activeEpoch == epoch else { return false }
        // PCM sample alignment and integer bounds are checked before storing.
        guard !data.isEmpty, data.count.isMultiple(of: 2), data.count <= byteLimit - bufferedBytes else {
            reset()
            return false
        }
        packets.append(data)
        bufferedBytes += data.count
        return true
    }

    mutating func take(epoch: UInt64) -> [Data] {
        guard activeEpoch == epoch else { return [] }
        let result = packets
        reset()
        return result
    }

    mutating func reset() {
        packets.removeAll(keepingCapacity: false)
        bufferedBytes = 0
        activeEpoch = nil
    }
}

/// Do not unmute original speech before already scheduled translated voice
/// drains, and never assume a quiet *first* provider response has finished a
/// sentence. The timeout is separate: caller closes the old provider before
/// admitting a new original/translated turn and reports any truncated tail.
enum FastTalkDrainPolicy {
    static let minimumStopDelay: Double = 0.45
    static let outputQuietDelay: Double = 1.0
    static let maximumDrainSeconds: Double = 10

    static func canFinish(elapsed: Double, quiet: Double, pendingVoice: Bool, receivedAudio: Bool) -> Bool {
        elapsed.isFinite && quiet.isFinite && elapsed >= minimumStopDelay
            && quiet >= outputQuietDelay && !pendingVoice && receivedAudio
    }

    static func expired(elapsed: Double, quiet: Double) -> Bool {
        elapsed.isFinite && quiet.isFinite &&
            min(elapsed, quiet) >= maximumDrainSeconds
    }
}
