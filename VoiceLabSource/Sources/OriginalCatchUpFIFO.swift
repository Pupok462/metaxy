import Foundation

/// Original PCM is stored unchanged. Only asynchronous, source-indexed pause
/// confirmations can remove samples, and only while an ordered queue is delayed.
/// All methods are serialized by FastOriginalPlayout's lock.
struct OriginalCatchUpFIFO {
    private let byteLimit: Int
    private var storage = Data()
    private var readOffset = 0
    private(set) var endFrame = 0
    private var pauses: [Range<Int>] = []
    private var ordered = false
    private var lastSample: Int16 = 0
    private var blendRemaining = 0
    private var blendFrom: Int16 = 0
    private(set) var skippedFrames = 0
    private static let liveReserveFrames = 2_880 // 120 ms; tempo handles the remainder
    private static let blendFrames = 120 // 5 ms, inside the protected quiet tail

    init(maxSeconds: Double = 24) {
        let seconds = maxSeconds.isFinite ? min(24, max(0, maxSeconds)) : 24
        byteLimit = Int(seconds * 24_000) * 2
    }
    var bufferedBytes: Int { storage.count - readOffset }
    var bufferedSeconds: Double { Double(bufferedBytes) / 48_000 }
    private var headFrame: Int { endFrame - bufferedBytes / 2 }

    mutating func appendLive(_ pcm: Data, limit: Int) -> Bool {
        guard pcm.count.isMultiple(of: 2), limit >= 2 else { return false }
        let limit = min(byteLimit, limit - limit % 2)
        let retained = Data(storage.suffix(min(bufferedBytes, max(0, limit - pcm.count))))
        storage = retained + pcm.suffix(limit)
        readOffset = 0
        endFrame += pcm.count / 2
        ordered = false
        pauses.removeAll(keepingCapacity: true)
        blendRemaining = 0
        return true
    }

    /// Admission is atomic: neither an oversized packet nor malformed PCM evicts words.
    @discardableResult mutating func append(_ pcm: Data) -> Bool {
        guard pcm.count.isMultiple(of: 2), pcm.count <= byteLimit - bufferedBytes else { return false }
        storage.append(pcm)
        endFrame += pcm.count / 2
        ordered = true
        return true
    }

    /// The analyzer has already excluded both word edges. Late results can only
    /// affect their original samples, never newer audio occupying the same buffer.
    mutating func confirmPause(_ range: Range<Int>) {
        let start = max(headFrame, range.lowerBound)
        let end = min(endFrame, range.upperBound)
        guard ordered, start < end else { return }
        let head = headFrame
        pauses.removeAll { $0.upperBound <= head }
        if let last = pauses.last, start <= last.upperBound {
            pauses[pauses.count - 1] = min(start, last.lowerBound)..<max(end, last.upperBound)
        } else { pauses.append(start..<end) }
    }

    mutating func pop(maxBytes: Int) -> Data? {
        guard maxBytes >= 2, bufferedBytes > 0 else { return nil }
        let budget = maxBytes - maxBytes % 2
        var result = Data()
        while result.count < budget && bufferedBytes > 0 {
            let head = headFrame
            pauses.removeAll { $0.upperBound <= head }
            if ordered, let pause = pauses.first, pause.contains(headFrame) {
                let skip = min(pause.upperBound - headFrame,
                               max(0, bufferedBytes / 2 - Self.liveReserveFrames))
                if skip > 0 {
                    readOffset += skip * 2
                    skippedFrames += skip
                    blendFrom = lastSample
                    blendRemaining = Self.blendFrames
                    continue
                }
            }
            var count = min(bufferedBytes, budget - result.count)
            if let pause = pauses.first, pause.lowerBound > headFrame {
                count = min(count, (pause.lowerBound - headFrame) * 2)
            }
            var part = storage.subdata(in: readOffset..<(readOffset + count))
            if blendRemaining > 0 {
                part.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    for index in 0..<min(count / 2, blendRemaining) {
                        let value = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                        let weight = Double(Self.blendFrames - blendRemaining + 1) / Double(Self.blendFrames)
                        let blended = Int16((Double(blendFrom) * (1 - weight) + Double(value) * weight).rounded())
                        raw.storeBytes(of: blended.littleEndian, toByteOffset: index * 2, as: Int16.self)
                        blendRemaining -= 1
                    }
                }
            }
            lastSample = part.withUnsafeBytes { Int16(littleEndian: $0.loadUnaligned(fromByteOffset: count - 2, as: Int16.self)) }
            result.append(part)
            readOffset += count
        }
        if readOffset == storage.count {
            discardBufferedAudio()
        } else if readOffset >= 48_000 && readOffset >= bufferedBytes {
            storage = storage.subdata(in: readOffset..<storage.count)
            readOffset = 0
        }
        return result
    }

    mutating func disableCompaction() { ordered = false; pauses.removeAll(); blendRemaining = 0 }

    mutating func discardBufferedAudio() {
        storage = Data()
        readOffset = 0
        pauses.removeAll(keepingCapacity: true)
        ordered = false
        blendRemaining = 0
        // Keep source time monotonic so a late confirmation cannot hit fresh PCM.
    }
    mutating func reset() { self = Self(maxSeconds: Double(byteLimit) / 48_000) }
}
