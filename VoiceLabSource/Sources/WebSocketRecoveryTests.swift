import Foundation

@MainActor enum WebSocketRecoveryTests {
    static func run() {
        let check = SelfTests.assert
        var heartbeat = WebSocketHeartbeat()
        let connection = heartbeat.begin(now:0)
        guard case .ping(let ping) = heartbeat.poll(connection:connection,now:0) else { fatalError("missing probe") }
        for t in stride(from:5.0,through:120,by:5) {
            heartbeat.received(connection:connection,now:t)
            let result = heartbeat.poll(connection:connection,now:t)
            check(result == (t == 5 ? .slow(5) : .idle), "recovery: ongoing data keeps delayed pong alive at \(Int(t))s without extra pings")
        }
        check(heartbeat.completed(connection:connection,ping:ping,succeeded:true,now:121) == .pong(seconds:121,late:true),
              "recovery: late successful pong remains liveness evidence, not an RTT sample")
        check(heartbeat.poll(connection:connection,now:141) == .dead, "recovery: connection dies 20s after last actual evidence")
        check(heartbeat.poll(connection:connection,now:142) == .idle, "recovery: dead connection reports failure once")

        let silent = heartbeat.begin(now:200)
        _ = heartbeat.poll(connection:silent,now:200)
        check(heartbeat.poll(connection:silent,now:220) == .dead, "recovery: silent half-open socket reaches deadline")
        let errors = heartbeat.begin(now:300)
        for t in stride(from:300.0,through:315,by:5) {
            guard case .ping(let id) = heartbeat.poll(connection:errors,now:t) else { fatalError("missing probe") }
            check(heartbeat.completed(connection:errors,ping:id,succeeded:false,now:t) == .failed, "recovery: failed ping is not liveness")
        }
        check(heartbeat.poll(connection:errors,now:320) == .dead, "recovery: repeated ping errors cannot evade dead-socket timeout")
        let quiet = heartbeat.begin(now:400)
        for t in stride(from:400.0,through:480,by:5) {
            guard case .ping(let id) = heartbeat.poll(connection:quiet,now:t) else { fatalError("missing probe") }
            _ = heartbeat.completed(connection:quiet,ping:id,succeeded:true,now:t+0.1)
        }
        check(heartbeat.health?.connection == quiet, "recovery: healthy silent call survives on pong evidence")

        let old = heartbeat.begin(now:500)
        guard case .ping(let oldPing) = heartbeat.poll(connection:old,now:500) else { fatalError("missing probe") }
        let replacement = heartbeat.begin(now:501)
        check(heartbeat.completed(connection:old,ping:oldPing,succeeded:true,now:502) == .ignored,
              "recovery: old pong cannot clear replacement's probe or provide health")
        heartbeat.received(connection:old,now:503)
        check(heartbeat.health == nil && heartbeat.poll(connection:old,now:900) == .idle,
              "recovery: old receive and timer callbacks cannot touch replacement")
        guard case .ping(let newPing) = heartbeat.poll(connection:replacement,now:504) else { fatalError("missing probe") }
        heartbeat.stop()
        check(heartbeat.completed(connection:replacement,ping:newPing,succeeded:false,now:505) == .ignored &&
              heartbeat.poll(connection:replacement,now:900) == .idle, "recovery: stop invalidates all pending callbacks")

        var incoming = RetryBudget(), outgoing = RetryBudget()
        for cycle in 0..<4 {
            check(incoming.take(.transientNetwork) == 2, "recovery: independent outage \(cycle+1) receives bounded retry")
            let id = UUID(), start = Double(cycle)*100
            var restoredEarly = false
            for offset in 0..<60 {
                if incoming.observeHealth(.init(connection:id,evidenceAt:start+Double(offset)),now:start+Double(offset)) { restoredEarly = true }
            }
            check(!restoredEarly, "recovery: budget is not restored before stable minute")
            check(incoming.observeHealth(.init(connection:id,evidenceAt:start+60),now:start+60) && incoming.used == 0,
                  "recovery: confirmed stable minute restores budget")
        }
        _ = outgoing.take(.transientNetwork)
        check(incoming.used == 0 && outgoing.used == 1, "recovery: directions retain independent budgets")
        var burst = RetryBudget()
        check(burst.take(.transientNetwork) == 2 && burst.take(.transientNetwork) == 5 && burst.take(.transientNetwork) == nil,
              "recovery: persistent outage stops after two retries")
        let id = UUID()
        _ = burst.observeHealth(.init(connection:id,evidenceAt:0),now:0)
        check(!burst.observeHealth(.init(connection:id,evidenceAt:0),now:60) && burst.used == 2,
              "recovery: wall time without new evidence never restores budget")
        _ = burst.observeHealth(.init(connection:id,evidenceAt:100),now:100)
        check(!burst.observeHealth(.init(connection:id,evidenceAt:161),now:161), "recovery: suspended observation cannot earn stable time")
        for t in 162...215 { _ = burst.observeHealth(.init(connection:id,evidenceAt:Double(t)),now:Double(t)) }
        check(!burst.observeHealth(.init(connection:UUID(),evidenceAt:216),now:216) && burst.used == 2,
              "recovery: socket replacement restarts stable window")
        var stalls = RetryBudget()
        check(stalls.take(.providerStall) == 2 && stalls.take(.providerStall) == nil, "recovery: repeated provider stall remains restricted")
        let healed = UUID()
        for t in 0...60 { _ = stalls.observeHealth(.init(connection:healed,evidenceAt:Double(t)),now:Double(t)) }
        check(stalls.take(.providerStall) == 2, "recovery: stable recovery restores provider-stall allowance")

        for reason in ["connection_lost", "expired", "close_requested", "remote_hangup", "content", "unknown"] {
            let event: [String:Any] = ["type":"session.closed","reason":reason]
            let flow = Flow(rendersAudio:false,engine:.live)
            let capture = FakeCapture(); flow.capture = capture
            var failures = 0; flow.onFailure = { _ in failures += 1 }
            let expected:RecoveryReason = ["connection_lost","expired"].contains(reason) ? .transientNetwork : .none
            check(flow.handleProviderTermination(event) && flow.isClosed && flow.recoveryReason == expected,
                  "recovery: actual Flow handles Live close \(reason)")
            _ = flow.handleProviderTermination(event)
            flow.failure(URLError(.networkConnectionLost))
            check(failures == 1 && capture.stopCount == 1, "recovery: competing close/receive failure releases capture and notifies only once")
            let typed = ProviderSessionFailure.event(event,engine:.live)!
            check(DiagnosticFailure.providerClosed.translationRecovery(error:typed) == expected,
                  "recovery: fast-path diagnostic preserves structured close policy")
        }
        let translation = Flow(rendersAudio:false,engine:.translate)
        _ = translation.handleProviderTermination(["type":"session.closed"])
        check(translation.recoveryReason == .transientNetwork, "recovery: unexpected reasonless Translation close recovers")
        check(ProviderSessionFailure.event(["type":"session.closed"],engine:.live)?.recovery == RecoveryReason.none,
              "recovery: missing Live reason is conservative")
        for (type,code,expected) in [("server_error","internal_error",RecoveryReason.transientNetwork),
                                     ("invalid_request_error","unknown_parameter",.none),
                                     ("server_error","insufficient_quota",.none),
                                     ("authentication_error","invalid_api_key",.none),
                                     ("unknown","unknown",.none)] {
            let flow = Flow(rendersAudio:false,engine:.live)
            _ = flow.handleProviderTermination(["type":"error","error":["type":type,"code":code,"message":"temporary network problem"]])
            check(flow.recoveryReason == expected, "recovery: structured error \(type)/\(code), never message guessing")
        }
        let stopped = Flow(rendersAudio:false,engine:.live)
        let capture = FakeCapture();stopped.capture=capture
        var failures=0;stopped.onFailure={_ in failures+=1}
        stopped.close()
        _ = stopped.handleProviderTermination(["type":"session.closed","reason":"connection_lost"])
        stopped.failure(URLError(.networkConnectionLost))
        check(failures == 0 && capture.stopCount == 1 && stopped.recoveryReason == .none,
              "recovery: user stop does not schedule reconnect from late failures")
        for code in [1001,1006,1011,1012,1013] {
            check(ProviderSessionFailure.transport(URLError(.cancelled),closeCode:code) == .transientNetwork,
                  "recovery: unexpected transport close \(code) is retryable")
        }
        for code in [1000,1002,1003,1007,1008,1009,1010] {
            check(ProviderSessionFailure.transport(URLError(.networkConnectionLost),closeCode:code) == .none,
                  "recovery: terminal transport close \(code) overrides generic network error")
        }
        for stage in [DiagnosticFailure.cloudSend, .cloudReceive] {
            let failure = ProviderSessionFailure.transportFailure(URLError(.networkConnectionLost),closeCode:1008,diagnostic:stage)
            check(RecoveryReason.classify(failure) == .none && stage.translationRecovery(error:failure) == .none,
                  "recovery: terminal close wins regardless of send/receive race at \(stage)")
            check((failure.underlyingError as NSError?)?.code == URLError.networkConnectionLost.rawValue,
                  "recovery: typed transport failure preserves original diagnostic code")
            let flow = Flow(rendersAudio:false,engine:.live)
            flow.failure(failure)
            check(flow.stats.diagnosticFailure == stage && flow.stats.transportErrorCode == URLError.networkConnectionLost.rawValue,
                  "recovery: actual Flow retains transport stage and diagnostic code")
        }
        let explicit = ProviderSessionFailure.event(["type":"session.closed","reason":"content"],engine:.live)!
        check(ProviderSessionFailure.transportFailure(explicit,closeCode:1006,diagnostic:.cloudReceive).recovery == .none,
              "recovery: abnormal transport close cannot overwrite an explicit final provider event")
    }
}
