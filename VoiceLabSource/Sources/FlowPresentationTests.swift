import Combine
import Foundation

@MainActor enum FlowPresentationTests {
    static func run() {
        let vm = Interpreter()
        let incoming = Flow(rendersAudio: false)
        let outgoing = Flow(rendersAudio: false)
        defer { incoming.close(); outgoing.close() }
        var changes = 0
        let observation = vm.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        vm.publishFlowSample(incoming: nil, outgoing: nil)
        SelfTests.assert(changes == 0, "UI snapshot: idle tick does not invalidate the view")
        vm.publishFlowSample(incoming: incoming, outgoing: outgoing)
        SelfTests.assert(changes == 1 && vm.inPhase == incoming.phase && vm.outPhase == outgoing.phase,
                         "UI snapshot: both flows publish together in one observation")
        vm.outPhase = outgoing.phase
        vm.inStatus = incoming.status
        SelfTests.assert(changes == 1, "UI snapshot: duplicate phase and status leave the view alone")
    }
}
