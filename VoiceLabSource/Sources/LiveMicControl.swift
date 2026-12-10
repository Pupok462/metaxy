import Foundation

/// An instance belongs to one WebSocket generation. Only the serial input pump
/// issues commands; the independent receiver delivers their acknowledgements.
@MainActor
final class LiveMicControl {
    private enum Result { case accepted, rejected, timeout }
    private struct Request {
        let id: String
        let reply: String
        let result: AsyncStream<Result>.Continuation
    }
    private var request: Request?
    private var retired: [String] = []
    private var closed = false
    private(set) var muted = false
    private(set) var enabled = true
    private let timeout: Duration

    // Two attempts must fit within the four-second outgoing capture reserve.
    // A healthy but jittery link can take over 1.5 s to acknowledge a command.
    init(timeout: Duration = .milliseconds(1800)) { self.timeout = timeout }

    func receive(_ event: [String: Any]) -> Bool {
        guard let type = event["type"] as? String, type == "error" || type == "session.input_audio.muted" || type == "session.input_audio.unmuted" else { return false }
        let error = event["error"] as? [String: Any]
        let correlation = event["client_event_id"] as? String ?? error?["client_event_id"] as? String ?? error?["event_id"] as? String
        guard let correlation else { return false }
        if retired.contains(correlation) { return true }
        guard let request, correlation == request.id else { return false }
        if type == request.reply { request.result.yield(.accepted) }
        else if type == "error" { request.result.yield(.rejected) }
        else { return false }
        return true
    }

    func close() {
        closed = true
        request?.result.finish()
        request = nil
    }

    typealias Send = ([String: String]) async throws -> Void

    private func command(mute: Bool, send: Send) async throws -> Result {
        guard !closed, request == nil else { throw CancellationError() }
        let id = UUID().uuidString
        let pair = AsyncStream<Result>.makeStream(bufferingPolicy: .bufferingOldest(1))
        request = Request(id: id, reply: mute ? "session.input_audio.muted" : "session.input_audio.unmuted",
                          result: pair.continuation)
        let timer = Task { [timeout] in
            try await Task.sleep(for: timeout)
            pair.continuation.yield(.timeout)
        }
        defer {
            timer.cancel()
            pair.continuation.finish()
            request = nil
            retired.append(id)
            if retired.count > 8 { retired.removeFirst() }
        }
        try await send(["type": mute ? "session.input_audio.mute" : "session.input_audio.unmute", "event_id": id])
        var iterator = pair.stream.makeAsyncIterator()
        guard let result = await iterator.next(), !closed else { throw CancellationError() }
        return result
    }

    func setMuted(_ value: Bool, send: Send) async throws {
        guard enabled, muted != value else { return }
        switch try await command(mute: value, send: send) {
        case .accepted:
            muted = value
        case .rejected where value:
            // Provider rejected muting an open input. Continue normal streaming.
            enabled = false
        default:
            // An ACK can be lost after the server changed state. Positively
            // reopen before flushing the saved speech. Never silently drop it.
            guard try await command(mute: false, send: send) == .accepted else {
                throw URLError(.networkConnectionLost)
            }
            muted = false
            enabled = false
        }
    }
}
