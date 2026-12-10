import AVFoundation
import CoreAudio
import Foundation

/// Recognize the test marker without retaining any input audio. Twenty-ms
/// windows work on either side of Core Audio's sample-rate conversion.
private final class LoopbackToneDetector: @unchecked Sendable {
    private let window: Int
    private let rate: Double
    private var samples = 0, rises = 0, consecutive = 0
    private var last = Float.zero, windowPeak = Float.zero
    private(set) var stage = 0
    private(set) var peak = Float.zero
    static let tones: [Double] = [600, 1800, 600]

    init(rate: Double) {
        self.rate = rate
        self.window = max(1, Int((0.02 * rate).rounded()))
    }

    func observe(_ raw: Float) {
        let value = raw.isFinite ? raw : 0
        peak = max(peak, abs(value))
        guard stage < Self.tones.count else { return }
        if last <= 0 && value > 0 { rises += 1 }
        last = value
        windowPeak = max(windowPeak, abs(value))
        samples += 1
        guard samples == window else { return }
        let frequency = Double(rises) * rate / Double(window)
        let matched = windowPeak > 0.002 && abs(frequency - Self.tones[stage]) <= 75
        consecutive = matched ? consecutive + 1 : 0
        if consecutive == 3 { stage += 1; consecutive = 0 }
        samples = 0
        rises = 0
        windowPeak = 0
    }
}

/// Callback-local statistics only; PCM is never copied to a file or retained.
/// Treat each channel independently so mono mixing or a planar HAL layout
/// cannot hide the marker on a second output channel.
private final class LoopbackCaptureMeter: @unchecked Sendable {
    private var channels: [LoopbackToneDetector]
    private(set) var callbacks = 0, dataBuffers = 0, nullBuffers = 0, frames = 0, maxFrameCount = 0
    private(set) var maxChannels = 0
    private(set) var firstSampleTime: Double?
    private(set) var lastSampleTime: Double?

    init(rate: Double, channelCount: Int) {
        channels = (0..<max(1, channelCount)).map { _ in LoopbackToneDetector(rate: rate) }
    }

    var stage: Int { channels.map(\.stage).max() ?? 0 }
    var peak: Float { channels.map(\.peak).max() ?? 0 }

    func observe(_ input: UnsafePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>) {
        callbacks += 1
        if time.pointee.mFlags.contains(.sampleTimeValid) {
            if firstSampleTime == nil { firstSampleTime = time.pointee.mSampleTime }
            lastSampleTime = time.pointee.mSampleTime
        }
        var channelOffset = 0, callbackFrames = 0
        for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            let width = max(1, Int(buffer.mNumberChannels))
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / width
            if let ptr = buffer.mData?.assumingMemoryBound(to: Float.self), count > 0 {
                dataBuffers += 1
                callbackFrames = max(callbackFrames, count)
                for c in 0..<width where channelOffset + c < channels.count {
                    let detector = channels[channelOffset + c]
                    for frame in 0..<count { detector.observe(ptr[frame * width + c]) }
                }
            } else {
                nullBuffers += 1
            }
            channelOffset += width
        }
        maxChannels = max(maxChannels, channelOffset)
        frames += callbackFrames
        maxFrameCount = max(maxFrameCount, callbackFrames)
    }

    func report(rate: Double) -> String {
        "tones=\(stage)/3 callbacks=\(callbacks) buffers=\(dataBuffers) null=\(nullBuffers) peak=\(String(format: "%.6f", peak)) inputRate=\(Int(rate)) frames=\(frames) maxFramesPerCallback=\(maxFrameCount) channels=\(maxChannels) inputClockFrames=\(Int(max(0, (lastSampleTime ?? 0) - (firstSampleTime ?? 0))))"
    }
}

@MainActor enum BlackHoleRouteProbe {
    private static func marker(rate: Int) -> [Float] {
        // More than three 20 ms windows remain during each steady tone,
        // even if an IO callback or format converter crosses a boundary.
        LoopbackToneDetector.tones.flatMap { frequency in
            (0..<(rate / 5)).map { index in Float(0.05 * sin(2 * .pi * frequency * Double(index) / Double(rate))) }
        }
    }

    static func verifyDetector() {
        for rate in [24_000, 44_100, 48_000] {
            let meter = LoopbackToneDetector(rate: Double(rate))
            for _ in 0..<rate { meter.observe(0) }
            SelfTests.assert(meter.stage == 0 && meter.peak == 0, "loopback QA: silence cannot pass at " + String(rate) + " Hz")
            marker(rate: rate).forEach(meter.observe)
            SelfTests.assert(meter.stage == 3 && meter.peak > 0.04, "loopback QA: complete marker recognized at " + String(rate) + " Hz")
        }
    }

    /// This property applies only to the new reader's IOProc, not the device's
    /// system-wide settings. Do not let an otherwise read-only duplex callback
    /// also submit zero-filled output to the virtual driver's mixer.
    private static func disableReaderOutput(device: AudioDeviceID, io: AudioDeviceIOProcID) -> OSStatus {
        let count = HAL.ids(kAudioDevicePropertyStreams, on: device, scope: kAudioObjectPropertyScopeOutput).count
        guard count > 0 else { return noErr }
        var address = HAL.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeOutput)
        let capacity = MemoryLayout<AudioHardwareIOProcStreamUsage>.size + (count - 1) * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: capacity)
        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(io, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(capacity), raw)
    }

    private static func microphonePermission() -> String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    private static func muteState(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> String {
        let channels = HAL.channels(device, scope)
        return (0...channels).map { channel in
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: scope, mElement: UInt32(channel))
            var state: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &state) != noErr { return "?" }
            return String(state)
        }.joined(separator: "/")
    }

    /// Explicit QA mode only. Test the production AudioPlayback -> exact virtual
    /// device -> HAL input path. Never open a physical microphone or set defaults.
    static func runIfIdle() async throws -> String {
        guard let device = VirtualMicrophone.preferred(in: HAL.devices()) else {
            return "SKIP: Metaxy / BlackHole is unavailable"
        }
        guard HAL.number(device.id, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(1)) == 0 else {
            return "SKIP: \(device.name) is in use or its activity is unknown"
        }
        let permission = microphonePermission()
        guard permission != "denied", permission != "restricted" else {
            // Do not change or override an explicit privacy denial. A virtual
            // HAL input can legitimately work with AVFoundation status
            // notDetermined, so use actual callback/render evidence there.
            return "SKIP: Input permission denied or restricted (tcc=\(permission)); use the normal authorized Metaxy app for --loopback-smoke."
        }
        let player = AudioPlayback(outputDevice: device.id, policy: .fast)
        defer { player.stop() }
        var playedBuffers = 0, playedFrames = 0, renderDelayMS = 0.0
        player.onPlayed = { delay, duration in
            playedBuffers += 1
            playedFrames += Int((duration * Double(AudioCodec.rate) / 1000).rounded())
            renderDelayMS = max(renderDelayMS, delay)
        }
        // Establish the exact output route before measuring the input format;
        // starting an AVAudioEngine can negotiate the device's sample rate.
        try player.prepare()
        guard let stream = HAL.ids(kAudioDevicePropertyStreams, on: device.id, scope: kAudioDevicePropertyScopeInput).first,
              let format = HAL.number(stream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription()),
              format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32, format.mSampleRate >= 8000 else {
            return "SKIP: \(device.name) input stream format cannot be verified"
        }
        let reader = DispatchQueue(label: "voicelab.qa.loopback")
        let meter = LoopbackCaptureMeter(rate: format.mSampleRate, channelCount: device.input)
        var io: AudioDeviceIOProcID?
        try HAL.check(AudioDeviceCreateIOProcIDWithBlock(&io, device.id, reader) { _, input, time, _, _ in
            meter.observe(input, time: time)
        }, "Не удалось открыть тестовый вход \(device.name)")
        guard let io else { throw CallError("Нет обработчика входа \(device.name)") }
        defer { AudioDeviceDestroyIOProcID(device.id, io) }
        let streamUsage = disableReaderOutput(device: device.id, io: io)
        try HAL.check(AudioDeviceStart(device.id, io), "Не удалось запустить тестовый вход \(device.name)")
        defer { AudioDeviceStop(device.id, io) }

        // Let the input callback start before playback. Do not miss the marker
        // simply because of initial driver or HAL scheduling.
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(25))
            if reader.sync(execute: { meter.callbacks > 0 && meter.frames > 0 }) { break }
        }
        let own = ProcessInfo.processInfo.processIdentifier
        let otherReader = HAL.ids(kAudioHardwarePropertyProcessObjectList).contains { object in
            guard HAL.number(object, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1,
                  HAL.number(object, kAudioProcessPropertyPID, pid_t(0)) != own else { return false }
            return HAL.ids(kAudioProcessPropertyDevices, on: object, scope: kAudioObjectPropertyScopeInput).contains(device.id)
        }
        guard !otherReader else { return "SKIP: another app started using \(device.name) before the marker" }
        let pcm = AudioCodec.encode(marker(rate: AudioCodec.rate))
        try player.play(pcm)
        for _ in 0..<90 {
            try await Task.sleep(for: .milliseconds(40))
            if reader.sync(execute: { meter.stage == 3 }) && playedBuffers > 0 { break }
        }
        let input = reader.sync { meter.report(rate: format.mSampleRate) }
        let heard = reader.sync { meter.stage }
        let output = "renderCallbacks=\(playedBuffers) renderedFrames=\(playedFrames) expectedFrames=\(pcm.count / 2) renderDelayMs=\(Int(renderDelayMS)) queuedMs=\(Int(player.queuedSeconds * 1000)) renderStalled=\(player.isPlaybackStalled)"
        let actualRate = HAL.number(device.id, kAudioDevicePropertyActualSampleRate, Float64(0))
            .map { String(format: "%.1f", $0) } ?? "?"
        let diagnostics = input + " " + output + " actualRate=\(actualRate) tcc=\(microphonePermission()) readerOutputStatus=\(streamUsage) inputMute=\(muteState(device.id, scope: kAudioDevicePropertyScopeInput)) outputMute=\(muteState(device.id, scope: kAudioDevicePropertyScopeOutput))"
        if heard == 3 && playedBuffers > 0 {
            return "PASS: AudioPlayback → \(device.name) → HAL input. " + diagnostics
        }
        throw CallError("\(device.name) marker not verified. " + diagnostics)
    }
}
