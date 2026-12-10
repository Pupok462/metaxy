import AVFoundation
import CoreAudio

// Offsets are in the call player's 24 kHz input clock, before time stretching.
// Original microphone packets occupy time but are never copied to the monitor.
struct MonitorTimeline {
    struct Clip {
        let id: UInt64
        let start: AVAudioFramePosition
        let buffer: AVAudioPCMBuffer
    }
    private(set) var clips: [Clip] = []
    private var end: AVAudioFramePosition = 0

    mutating func schedule(id: UInt64, buffer: AVAudioPCMBuffer, translated: Bool, cursor: AVAudioFramePosition) {
        let start = max(cursor, end)
        end = start + AVAudioFramePosition(buffer.frameLength)
        if translated { clips.append(Clip(id: id, start: start, buffer: buffer)) }
    }

    mutating func complete(_ id: UInt64) {
        if let index = clips.firstIndex(where: { $0.id == id }) { clips.remove(at: index) }
    }

    // A listener joining in the middle of a queued phrase hears just its remainder.
    static func remaining(_ clip: Clip, at cursor: AVAudioFramePosition) -> AVAudioPCMBuffer? {
        let skip = max(0, cursor - clip.start)
        guard skip < clip.buffer.frameLength else { return nil }
        if skip == 0 { return clip.buffer }
        let frames = clip.buffer.frameLength - AVAudioFrameCount(skip)
        guard let slice = AVAudioPCMBuffer(pcmFormat: clip.buffer.format, frameCapacity: frames),
              let target = slice.floatChannelData?[0], let source = clip.buffer.floatChannelData?[0] else { return nil }
        slice.frameLength = frames
        target.update(from: source.advanced(by: Int(skip)), count: Int(frames))
        return slice
    }
}

@MainActor
final class OutgoingMonitor {
    var timeline = MonitorTimeline()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var pitch: AVAudioUnitTimePitch?
    private var deviceID: AudioDeviceID?
    private var lastScheduled: UInt64?
    private var clockOffset: AVAudioFramePosition?
    private var rate: Float = 1
    private var retryAfter: TimeInterval = 0
    var onUnavailable: ((Bool) -> Void)?

    static func cursor(_ player: AVAudioPlayerNode) -> AVAudioFramePosition {
        // Right after start a graph can report a render time with neither clock
        // valid; asking the player about it raises an Objective-C exception.
        let rendered = player.lastRenderTime.flatMap { $0.isSampleTimeValid || $0.isHostTimeValid ? $0 : nil }
        return max(0, rendered.flatMap { player.playerTime(forNodeTime: $0) }?.sampleTime ?? 0)
    }

    func configure(device: Device?, gain: Float) {
        let destination = gain > 0 && device?.speaker == true ? device?.id : nil
        if destination != deviceID {
            disconnect()
            deviceID = destination
            retryAfter = 0
            onUnavailable?(false)
        }
        player?.volume = gain
        guard let id = destination else { return }
        if let engine, engine.isRunning, engine.outputNode.auAudioUnit.deviceID == id { return }
        guard ProcessInfo.processInfo.systemUptime >= retryAfter else { return }
        disconnect()
        let graph = AVAudioEngine()
        do {
            try graph.outputNode.auAudioUnit.setDeviceID(id)
            guard graph.outputNode.auAudioUnit.deviceID == id else { throw CallError("Выход недоступен") }
            let node = AVAudioPlayerNode(), tempo = AVAudioUnitTimePitch()
            let format = AVAudioFormat(standardFormatWithSampleRate: Double(AudioCodec.rate), channels: 1)!
            graph.attach(node)
            graph.attach(tempo)
            graph.connect(node, to: tempo, format: format)
            graph.connect(tempo, to: graph.mainMixerNode, format: format)
            node.volume = gain
            tempo.rate = rate
            tempo.bypass = rate == 1
            try graph.start()
            guard graph.outputNode.auAudioUnit.deviceID == id else { throw CallError("Выход изменился") }
            engine = graph
            player = node
            pitch = tempo
            onUnavailable?(false)
        } catch {
            graph.stop()
            retryAfter = ProcessInfo.processInfo.systemUptime + 3
            onUnavailable?(true)
        }
    }

    func setRate(_ value: Float) {
        rate = value
        pitch?.rate = value
        pitch?.bypass = value == 1
    }

    func alignNextBurst() { clockOffset = nil }

    func render(alongside primary: AVAudioPlayerNode) {
        guard primary.isPlaying, let player, let engine, engine.isRunning,
              engine.outputNode.auAudioUnit.deviceID == deviceID,
              !timeline.clips.isEmpty else { return }
        schedule(on: player, cursor: Self.cursor(primary))
    }

    func schedule(on player: AVAudioPlayerNode, cursor: AVAudioFramePosition) {
        enqueue(cursor: cursor, localCursor: Self.cursor(player)) { buffer, start in
            player.scheduleBuffer(buffer, at: AVAudioTime(sampleTime: start, atRate: buffer.format.sampleRate))
        }
        if !player.isPlaying { player.play() }
    }

    func enqueue(cursor: AVAudioFramePosition, localCursor: AVAudioFramePosition,
                 schedule: (AVAudioPCMBuffer, AVAudioFramePosition) -> Void) {
        guard let newest = timeline.clips.last, lastScheduled.map({ newest.id > $0 }) ?? true else { return }
        if clockOffset == nil { clockOffset = localCursor - cursor }
        for clip in timeline.clips where lastScheduled.map({ clip.id > $0 }) ?? true {
            lastScheduled = clip.id
            guard let buffer = MonitorTimeline.remaining(clip, at: cursor) else { continue }
            let start = max(localCursor, max(cursor, clip.start) + (clockOffset ?? 0))
            schedule(buffer, start)
        }
    }

    func resetQueue() {
        timeline = MonitorTimeline()
        player?.stop()
        lastScheduled = nil
        clockOffset = nil
    }

    private func disconnect() {
        player?.stop()
        engine?.stop()
        player = nil
        pitch = nil
        engine = nil
        lastScheduled = nil
        clockOffset = nil
    }
}
