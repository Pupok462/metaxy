import Foundation

@MainActor enum LiveMicControlTests {
    static func run() async {
        let check = SelfTests.assert
        let control = LiveMicControl(timeout: .milliseconds(25))
        var sent = [String]()
        var commandIDs = [String]()
        let peer: LiveMicControl.Send = { command in
            let type = command["type"]!
            sent.append(type)
            commandIDs.append(command["event_id"]!)
            let reply = type == "session.input_audio.mute" ? "session.input_audio.muted" : "session.input_audio.unmuted"
            check(!control.receive(["type":reply,"client_event_id":"stale"]), "live mic ignores unrelated command acknowledgement")
            check(control.receive(["type":reply,"client_event_id":command["event_id"]!]), "live mic receives matching acknowledgement")
        }
        do {
            try await control.setMuted(true, send: peer)
            try await control.setMuted(true, send: peer)
            check(control.muted && sent.count == 1, "one wire command throughout long silence")
            try await control.setMuted(false, send: peer)
            check(!control.muted && control.enabled && sent.count == 2, "warm socket reopens for speech after ACK")

            check(control.receive(["type":"error", "error":["event_id":commandIDs[0]]]), "late response to retired mute cannot fail a healthy stream")
            check(!control.receive(["type":"error", "error":["event_id":"another-request"]]), "unrelated provider failures remain visible")

            let delayed = LiveMicControl()
            var attempts = 0
            try await delayed.setMuted(true) { command in
                attempts += 1
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(750))
                    _ = delayed.receive(["type":"session.input_audio.muted", "client_event_id":command["event_id"]!])
                }
            }
            check(delayed.enabled && delayed.muted && attempts == 1, "750 ms acknowledgement keeps jittery live input connected")

            let unsupported = LiveMicControl()
            try await unsupported.setMuted(true) { command in
                _ = unsupported.receive(["type":"error", "error":["event_id":command["event_id"]!]])
            }
            check(!unsupported.enabled && !unsupported.muted, "rejected mute falls back to normal continuous streaming")

            let uncertain = LiveMicControl(timeout: .milliseconds(5))
            var count = 0
            try await uncertain.setMuted(true) { command in
                count += 1
                if count == 2 {
                    _ = uncertain.receive(["type":"session.input_audio.unmuted", "client_event_id":command["event_id"]!])
                }
            }
            check(count == 2 && !uncertain.muted && !uncertain.enabled, "ambiguous mute is reopened and confirmed before further audio")

            let lost = LiveMicControl(timeout: .milliseconds(5))
            do {
                try await lost.setMuted(true) { _ in }
                check(false, "an unconfirmed microphone state cannot be reported as ready")
            } catch {
                check((error as? URLError)?.code == .networkConnectionLost, "lost acknowledgements produce a recoverable transport error")
            }
            let closed = LiveMicControl()
            do {
                try await closed.setMuted(true) { _ in closed.close() }
                check(false, "closing old socket must cancel outstanding command")
            } catch {
                check(error is CancellationError, "switching sockets cancels old microphone acknowledgement")
            }
        } catch { check(false, "unexpected live mic test error: " + error.localizedDescription) }
    }
}
