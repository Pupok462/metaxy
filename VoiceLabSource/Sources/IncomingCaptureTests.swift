import Foundation

enum IncomingCaptureTests {
    static func run() {
        let source = Source(id: 123, name: "ChatGPT", bundle: "com.openai.codex")
        SelfTests.assert(source.ownsProcess(pid: 456, bundleID: "com.openai.codex.helper.renderer") &&
                         !source.ownsProcess(pid: 456, bundleID: "com.openai.codexother") &&
                         !source.ownsProcess(pid: 456, bundleID: ""), "incoming capture stays inside the selected app")
        let silence = Data(repeating: 0, count: 1920)
        // The bundled English question is actual speech at the live 24 kHz PCM format.
        let speech = (try? Data(contentsOf: Bundle.main.url(forResource: "ProviderSmoke-en", withExtension: "pcm")!)) ?? Data()
        guard let first = stride(from: 0, to: max(0, speech.count - 1920), by: 1920)
            .map({ speech.subdata(in: $0..<$0+1920) }).first(where: { $0.contains { $0 != 0 } }) else {
            SelfTests.assert(false, "bundled English speech fixture is readable")
            return
        }
        for voice in [false, true] {
            var router = IncomingCaptureSelector(started: 0)
            func frame(_ pcm: Data, _ time: Double) -> CapturedPCM { CapturedPCM(data: pcm, enqueuedAt: time) }
            for n in 0..<450 {
                let t = Double(n) * 0.04
                let a = router.accepts(.tap, packet: frame(silence, t))
                let b = router.accepts(.screen, packet: frame(silence, t))
                if !a || b { SelfTests.assert(false, "silence must not duplicate the clock"); return }
            }
            let acceptsFirst = router.accepts(.screen, packet: frame(first, 18))
            let duplicate = router.accepts(.tap, packet: frame(first, 18.01))
            let captured = acceptsFirst ? first : silence
            var telemetry = FlowTelemetry()
            telemetry.noteInput(pcm: captured, enqueuedAt: 18)
            let mode: ListeningMode = voice ? .translationOnly : .originalAndSubtitles
            SelfTests.assert(mode.needsCloud(subtitles: !voice) && telemetry.inputPeak > 0 && !duplicate && router.selected == .screen,
                             "incoming \(voice ? "voice" : "captions"): recover English audio from selected app after 18s digital silence")
            SelfTests.assert(router.accepts(.tap, packet: frame(silence, 18.5)) && router.selected == .tap,
                             "incoming capture restores the clock if alternate audio stops sending frames")
        }
    }
}
