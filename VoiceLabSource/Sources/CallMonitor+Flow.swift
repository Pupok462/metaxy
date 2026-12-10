import Foundation

/// The panel and the session timeline must flag the same queue delay.
enum CallDelayPolicy {
    static func isDelayed(outputQueue: Double, pendingSend: Double, originalQueue: Double) -> Bool {
        outputQueue >= 1.5 || pendingSend >= 1 || originalQueue >= 1
    }
}

extension CallMonitor {
    /// Both the live call and the diagnostic stream use identical units and keys.
    @MainActor func logFlow(_ event: Event, flow: Flow?, stats: FlowStats, held: Bool,
                            subtitles: Bool, context: CallMonitorContext) {
        let telemetry = stats.telemetry
        var values: [CallMonitor.Metric:Double] = [
            .fifoSeconds:stats.originalFIFO.current, .fifoPeakSeconds:stats.originalFIFO.peak,
            .outputQueueSeconds:stats.queue, .inputQueueMs:stats.captureQueueP95*1000, .inputQueuePeakMs:stats.captureQueuePeak*1000,
            .pendingSendMs:stats.pendingSendSeconds*1000, .sendMs:stats.sendP95*1000, .sendPeakMs:stats.sendPeak*1000,
            .inputLevel:stats.inputLevel, .outputLevel:stats.outputLevel, .subtitles:subtitles ? 1 : 0,
            .capturedVoiceSeconds:telemetry.voiceSeconds, .capturedQuietSeconds:telemetry.quietSeconds, .captureGapP95Ms:telemetry.inputGapP95*1000,
            .pingFailures:Double(telemetry.pingFailures), .rttSamples:Double(telemetry.rttCount), .drops:Double(stats.dropped),
            .sentSeconds:stats.sent, .receivedSeconds:stats.received, .voicedSeconds:stats.providerVoicedSeconds,
            .isHeld:held ? 1 : 0, .renderedVoice:stats.renderedVoice ? 1 : 0
        ]
        if let flow {
            values[.wireGeneration] = Double(flow.monitorWireGeneration)
            values[.isWaitingForSpeech] = flow.microphoneWaitingForSpeech ? 1 : 0
        }
        if stats.received > 0 { values[.providerGapSeconds] = stats.providerAudioGap }
        if telemetry.rttCount > 0 { values[.rttMs] = telemetry.rttP95*1000 }
        if let first = stats.firstVoiceLatency { values[.firstVoiceSeconds] = first }
        if let render = stats.firstRenderLatency { values[.firstRenderSeconds] = render }
        if event == .fault, let code = stats.transportErrorCode { values[.osError] = Double(code) }
        self.event(event, values: values, context: context)
    }
}
