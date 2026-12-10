import AVFoundation
import AudioToolbox

@MainActor
enum OutgoingMonitorTests {
    static func run() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        func packet(_ level: Float) -> AVAudioPCMBuffer {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
            buffer.frameLength = 480
            buffer.floatChannelData![0].update(repeating: level, count: 480)
            return buffer
        }
        let monitor = OutgoingMonitor()
        let first = packet(0.4), original = packet(0.9), last = packet(0.2)
        monitor.timeline.schedule(id: 0, buffer: first, translated: true, cursor: 0)
        monitor.timeline.schedule(id: 1, buffer: original, translated: false, cursor: 0)
        monitor.timeline.schedule(id: 2, buffer: last, translated: true, cursor: 0)
        SelfTests.assert(monitor.timeline.clips.map(\.start) == [0, 960], "self-monitor keeps the original microphone slot silent and in order")

        // Join halfway through the first clip and render through a real AVAudioPlayerNode.
        var result = [Float](repeating: 0, count: 1200)
        monitor.enqueue(cursor: 240, localCursor: 0) { buffer, start in
            for i in 0..<Int(buffer.frameLength) { result[Int(start) + i] = buffer.floatChannelData![0][i] }
        }
        SelfTests.assert(result == Array(repeating: Float(0.4), count: 240) + Array(repeating: 0, count: 480) + Array(repeating: 0.2, count: 480),
                         "self-monitor joins mid-phrase, preserves mic gap and schedules the next translation on time")
        monitor.enqueue(cursor: 300, localCursor: 60) { _, _ in SelfTests.assert(false, "duplicate monitor audio") }
        monitor.timeline.complete(0)
        SelfTests.assert(monitor.timeline.clips.map(\.id) == [2], "completed monitor audio cannot be replayed")
        monitor.resetQueue()
        SelfTests.assert(monitor.timeline.clips.isEmpty, "interrupt clears queued monitor translation")
        // Some headless macOS runners have no AudioComponent registrar. Creating
        // a native player there raises an Objective-C exception before Swift can catch it.
        var mixer = AudioComponentDescription(componentType: kAudioUnitType_Mixer, componentSubType: kAudioUnitSubType_MultiChannelMixer,
                                              componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard AudioComponentFindNext(nil, &mixer) != nil else {
            print("SKIP: native monitor render requires registered macOS audio units")
            return
        }
        monitor.timeline.schedule(id: 0, buffer: first, translated: true, cursor: 0)
        monitor.timeline.schedule(id: 1, buffer: original, translated: false, cursor: 0)
        monitor.timeline.schedule(id: 2, buffer: last, translated: true, cursor: 0)
        let graph = AVAudioEngine(), player = AVAudioPlayerNode()
        graph.attach(player)
        graph.connect(player, to: graph.mainMixerNode, format: format)
        do {
            try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1200)
            try graph.start()
            defer { player.stop(); graph.stop() }
            player.volume = 0.5
            monitor.schedule(on: player, cursor: 240)
            let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1200)!
            let status = try graph.renderOffline(1200, to: out)
            SelfTests.assert(status == .success && out.frameLength == 1200, "self-monitor renders the current phrase offline")
            let pcm = out.floatChannelData![0]
            SelfTests.assert(abs(pcm[120] - 0.2) < 0.001 && abs(pcm[480]) < 0.001 && abs(pcm[1050] - 0.1) < 0.001,
                             "self-monitor joins mid-word, applies local gain, silences original, and plays the next translation on time")
            SelfTests.assert(first.floatChannelData![0][0] == 0.4 && original.floatChannelData![0][0] == 0.9,
                             "monitor gain leaves the call buffers intact")
        } catch { SelfTests.assert(false, "self-monitor offline audio graph: " + error.localizedDescription) }
    }
}
