import Foundation

/// One heartbeat represents both ends of the same call. Publishing them together
/// prevents the UI from drawing one direction with the previous tick's state.
struct CallFlowPresentation {
    struct Channel {
        var stats = FlowStats()
        var phase: Phase = .idle
        var status = "Готов"

        @MainActor mutating func sample(_ flow: Flow, preservingStatus: Bool) {
            stats = flow.snapshot()
            phase = flow.phase
            if !preservingStatus { status = flow.status }
        }
    }

    var incoming = Channel()
    var outgoing = Channel()
}
