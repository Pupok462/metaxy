import CryptoKit
import Foundation

struct ProviderEventObservation {
    let ordinal: Int
    let priorOrdinal: Int?
    let isExactReplay: Bool
    let collision: Bool
}

// Each receiving socket owns a ledger. No text, audio, or provider identifier
// is returned to the recording layer. Frames without an event ID still have
// an ordinal so all normalized children can point back to their raw frame.
struct ProviderEventLedger {
    private struct Signature: Hashable {
        let id: String
        let type: String
        let digest: Data
    }
    private let capacity: Int
    private var ring: [Signature] = []
    private var oldest = 0
    private var ordinal = 0
    private var firstSeen: [Signature: Int] = [:]
    private var lastVariant: [String: Int] = [:]

    init(capacity: Int = 1024) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    mutating func observe(event: [String: Any], message: URLSessionWebSocketTask.Message) -> ProviderEventObservation {
        switch message {
        case .string(let text): return record(event: event, bytes: Data(text.utf8))
        case .data(let bytes): return record(event: event, bytes: bytes)
        @unknown default: return record(event: [:], bytes: Data())
        }
    }

    /// Replay identity for an event. Audio deltas are tens of KB; hashing the
    /// length plus the first and last 2 KB keeps exact-replay detection while
    /// avoiding a full SHA-256 of every audio frame on the flow actor.
    static func digest(_ bytes: Data) -> Data {
        guard bytes.count > 8192 else { return Data(SHA256.hash(data: bytes)) }
        var hasher = SHA256()
        var length = UInt64(bytes.count).littleEndian
        withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
        hasher.update(data: bytes.prefix(2048))
        hasher.update(data: bytes.suffix(2048))
        return Data(hasher.finalize())
    }

    mutating func observe(event: [String: Any], rawBytes: Data) -> ProviderEventObservation {
        record(event: event, bytes: rawBytes)
    }

    private mutating func record(event: [String: Any], bytes: @autoclosure () -> Data) -> ProviderEventObservation {
        ordinal += 1
        guard let id = event["event_id"] as? String, id.utf8.count <= 512,
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let type = (event["type"] ?? event["message_type"]) as? String,
              !type.isEmpty, type.utf8.count <= 256 else {
            return ProviderEventObservation(ordinal: ordinal, priorOrdinal: nil, isExactReplay: false, collision: false)
        }
        let key = Signature(id: id, type: type, digest: Self.digest(bytes()))
        if let prior = firstSeen[key] {
            return ProviderEventObservation(ordinal: ordinal, priorOrdinal: prior, isExactReplay: true, collision: false)
        }
        let prior = lastVariant[id]
        if ring.count == capacity {
            let evicted = ring[oldest]
            let previous = firstSeen.removeValue(forKey: evicted)
            if lastVariant[evicted.id] == previous { lastVariant.removeValue(forKey: evicted.id) }
            ring[oldest] = key
            oldest = (oldest + 1) % capacity
        } else {
            ring.append(key)
        }
        firstSeen[key] = ordinal
        lastVariant[id] = ordinal
        return ProviderEventObservation(ordinal: ordinal, priorOrdinal: prior, isExactReplay: false, collision: prior != nil)
    }
}
