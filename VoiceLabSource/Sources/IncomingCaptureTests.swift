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
        // Exercise the real recording writer across delayed ScreenCaptureKit
        // handoff, including one fully duplicated and one partial PCM packet.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("metaxy-capture-clock-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let base = ProcessInfo.processInfo.systemUptime - 10
            let writer = try SessionRecording(directory: root, metadata: ["source": "capture_clock_test"], started: base)
            var router = IncomingCaptureSelector(started: base)
            func record(_ packet: CapturedPCM) {
                writer.event("original_capture", direction: .incoming, flow: "test", track: .incomingOriginal,
                             pcm: packet.data, pcmStartUptime: packet.capturedAt, clockSource: "capture_host_time")
            }
            for n in 0..<50 {
                let time = base + Double(n) * 0.04
                if let packet = router.admit(.tap, packet: CapturedPCM(data: silence, enqueuedAt: time, capturedAt: time)) { record(packet) }
            }
            let stale = router.admit(.screen, packet: CapturedPCM(data: first, enqueuedAt: base + 2, capturedAt: base + 1.88))
            SelfTests.assert(stale == nil && router.selected == .screen, "delayed alternate capture selects its path without duplicating old audio")
            let partial = router.admit(.screen, packet: CapturedPCM(data: first, enqueuedAt: base + 2.04,
                routeEpoch: 7, containsPostReleaseClock: true, capturedAt: base + 1.98))
            SelfTests.assert(partial.map { $0.data.count >= 956 && $0.data.count <= 960 &&
                ($0.capturedAt ?? 0) >= base + 2 && $0.routeEpoch == 7 && $0.containsPostReleaseClock } == true,
                "handoff trims only overlapping samples and retains capture time and routing metadata")
            if let partial { record(partial) }
            let resumed = router.admit(.tap, packet: CapturedPCM(data: silence, enqueuedAt: base + 2.5, capturedAt: base + 2.48))
            if let resumed { record(resumed) }
            SelfTests.assert(resumed != nil && writer.finish(), "recording survives alternate-source handoff and restores tap clock with genuine gap")
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: writer.directory.appendingPathComponent("manifest.json"))) as! [String: Any]
            let track = (manifest["tracks"] as! [[String: Any]])[0]
            let clocks = track["clock_map"] as! [[String: Any]]
            SelfTests.assert(manifest["complete"] as? Bool == true && (track["sample_count"] as? Int ?? 0) > 49_000 &&
                (clocks.last?["session_start_ms"] as? Double ?? 0) >= 2480 - 0.001,
                "handoff writes complete original WAV with preserved real capture gap")
        } catch { SelfTests.assert(false, "capture clock regression: " + error.localizedDescription) }
    }
}
