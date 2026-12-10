import Foundation
import CoreMedia

@MainActor enum FastTalkPolicyTests {
    static func run() {
        let latchedQueue = FastTalkCaptureGate(initial:.translation)
        latchedQueue.transition(to:.draining)
        SelfTests.assert(latchedQueue.enqueueHold() && latchedQueue.latchQueuedHold(), "call controls: a tap during drain promotes its queued turn to continuous")
        SelfTests.assert(latchedQueue.hasLatchedQueuedTurn, "call controls: continuous intent is available while the previous turn drains")
        if let next = latchedQueue.promoteQueuedHold() {
            SelfTests.assert(!next.held && !latchedQueue.turnSealed, "call controls: queued latch retains unsealed capture and continuous intent")
        } else { SelfTests.assert(false, "call controls: queued latch can be promoted") }

        let queuedStop = FastTalkCaptureGate(initial:.translation)
        queuedStop.transition(to:.draining)
        SelfTests.assert(queuedStop.enqueueHold() && queuedStop.latchQueuedHold() && queuedStop.sealQueuedHold() && !queuedStop.hasLatchedQueuedTurn,
                         "call controls: second tap cancels the latched queue intent at a real sample boundary")

        verifyAutomaticSilence()
        verifyFastTranslationPackets()
        let check = SelfTests.assert
        func t(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 48_000) }

        // Release a short hold before the blank provider has finished its handshake.
        let shortHold = FastTalkCaptureGate()
        let holdEpoch = shortHold.transition(to: .pending, at: t(4))
        shortHold.sealPending(at: CMTime(value: 196_800, timescale: 48_000))
        shortHold.sealPending(at: t(4.25))
        let earlyTail = shortHold.admit(capturedAt: CMTime(value: 196_320, timescale: 48_000), sampleCount: 960, sampleRate: 48_000)
        check(!PreparedSocketHealth.hasUnreadBacklog(continuousOutput: true, age: 0.5) &&
              PreparedSocketHealth.hasUnreadBacklog(continuousOutput: true, age: 120) &&
              !PreparedSocketHealth.hasUnreadBacklog(continuousOutput: false, age: 120),
              "fast warm: an idle continuous-output socket cannot be handed to the microphone")
        check(DiagnosticFailure.cloudReceive.translationRecovery(error: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))) == .transientNetwork &&
              DiagnosticFailure.cloudSend.translationRecovery(error: URLError(.userAuthenticationRequired)) == .none,
              "wire recovery: connection resets are retryable and credentials are terminal")
        check(earlyTail?.voicePrefixCount == 480 && earlyTail?.epoch == holdEpoch,
              "hold: release before handshake retains the final pre-release samples")
        check(shortHold.admit(capturedAt: t(4.11), sampleCount: 960, sampleRate: 48_000)?.silence == true,
              "hold: repeat release never reopens the capture boundary")
        _ = shortHold.transition(to: .translation, at: t(4.5))
        _ = shortHold.transition(to: .draining, at: t(4.5))
        check(shortHold.turnSealed && shortHold.admit(capturedAt: t(4.30), sampleCount: 960, sampleRate: 48_000)?.silence == true,
              "hold: later provider handshake cannot transmit speech after release")
        _ = shortHold.transition(to: .original, at: t(5))
        check(!shortHold.turnSealed && !shortHold.accepts(epoch: holdEpoch),
              "hold: automatic original route clears the released turn")
        // Use integer and half-sample edges to exercise the same host-clock
        // classifier as the AVCapture delegate, even with a delayed callback.
        let splitGate = FastTalkCaptureGate()
        func split(at frame: Int64) -> FastTalkCaptureSplit {
            splitGate.split(capturedAt: CMTime(value: frame, timescale: 48_000),
                            sampleCount: 10, sampleRate: 48_000)
        }
        check(split(at: 0).provider == nil && split(at: 0).original?.sampleRange == 0..<10,
              "capture: initial original is exclusively local")
        let splitTurn = splitGate.transition(to: .pending, at: CMTime(value: 10, timescale: 48_000))
        check(split(at: 10).original == nil, "capture: tap speech cannot leak into original")
        splitGate.sealPending(at: CMTime(value: 51, timescale: 96_000))
        let crossingRelease = split(at: 20)
        check(crossingRelease.provider?.voicePrefixCount == 5 &&
              crossingRelease.original == FastTalkOriginalSlice(epoch: splitTurn, sampleRange: 6..<10),
              "capture: fractional stop edge keeps complete samples on each side while handshake is pending")
        let bothEdges = splitGate.split(capturedAt: CMTime(value: 5, timescale: 48_000), sampleCount: 30, sampleRate: 48_000)
        check(bothEdges.precedingOriginal == FastTalkOriginalSlice(epoch: 0, sampleRange: 0..<5) &&
              bothEdges.provider?.trimPrefix == 5 && bothEdges.provider?.voicePrefixCount == 15 &&
              bothEdges.original == FastTalkOriginalSlice(epoch: splitTurn, sampleRange: 21..<30),
              "capture: single buffer spanning tap and release preserves both disjoint originals and the provider turn")
        let afterRelease = split(at: 30)
        check(!crossingRelease.providerAfterRelease && afterRelease.providerAfterRelease,
              "capture: only a timestamp-proven post-release callback marks the provider send boundary")
        check(afterRelease.provider?.silence == true && afterRelease.original?.sampleRange == 0..<10,
              "capture: entire post-stop voice goes local and provider receives silence")
        splitGate.transition(to: .translation, at: CMTime(value: 40, timescale: 48_000))
        splitGate.transition(to: .draining, at: CMTime(value: 45, timescale: 48_000))
        splitGate.transition(to: .original, at: CMTime(value: 50, timescale: 48_000))
        check(split(at: 45).provider == nil &&
              split(at: 45).original == FastTalkOriginalSlice(epoch: splitTurn, sampleRange: 0..<10),
              "capture: callback crossing render handoff retains original prefix and suffix with stable epoch")
        check(split(at: 16).original == nil && split(at: 20).original?.sampleRange == 6..<10,
              "capture: delayed buffers after render handoff still honor original release edge")
        check(splitGate.split(capturedAt: .invalid, sampleCount: 10, sampleRate: 48_000).original == nil,
              "capture: untimed speech after a route change stays closed")
        splitGate.transition(to: .pending, at: CMTime(value: 60, timescale: 48_000))
        let forced = splitGate.transition(to: .original, at: CMTime(value: 70, timescale: 48_000))
        check(split(at: 65).original == FastTalkOriginalSlice(epoch: forced, sampleRange: 5..<10),
              "capture: unsealed cancellation discards untranslated speech up to explicit return")
        splitGate.transition(to: .closed)
        check(split(at: 71).original == nil && split(at: 71).provider == nil,
              "capture: closing stops both outputs")
        let gate = FastTalkCaptureGate(initial: .original)
        let original = gate.snapshot
        check(original.mode == .original && gate.admit(capturedAt: .invalid)?.epoch == original.epoch,
              "fast talk: initial original may use a local-only device with no clock")
        let first = gate.transition(to: .pending, at: t(1.0))
        check(first != original.epoch && !gate.accepts(epoch: original.epoch),
              "fast talk: translation tap atomically rejects queued original PCM")
        check(gate.admit(capturedAt: t(0.99)) == nil && gate.admit(capturedAt: .invalid) == nil,
              "fast talk: late pre-tap and untimestamped callbacks never enter the provider")
        check(gate.admit(capturedAt: t(1.0)) == FastTalkStamp(mode:.pending,epoch:first),
              "fast talk: exact post-tap boundary captured while warming")
        let crossing = gate.admit(capturedAt: t(0.99), sampleCount: 1440, sampleRate: 48_000)
        check(crossing?.trimPrefix == 480 && crossing?.stamp.epoch == first && crossing?.silence == false,
              "fast talk: crop a straddling callback rather than lose the first post-tap syllable")
        check(gate.admit(capturedAt: t(0.95),sampleCount: 1920,sampleRate:48_000) == nil,
              "fast talk: wholly pre-tap callbacks discarded")
        let translated = gate.transition(to: .translation, at: t(1.5))
        check(translated == first && gate.accepts(epoch:first),
              "fast talk: warm handshake retains pending epoch and queued capture")
        check(gate.admit(capturedAt: t(1.1))?.epoch == first,
              "fast talk: handshake does not shift original capture boundary")
        let tail = gate.transition(to:.draining,at:t(2))
        check(tail == first && gate.accepts(epoch:first),
              "fast talk: stop edge preserves speech previously admitted for the provider tail")
        let drain = gate.admit(capturedAt:t(2.02),sampleCount:960,sampleRate:48_000)
        check(drain?.silence == true && drain?.stamp.epoch == first,
              "fast talk: new callbacks while draining produce only zero PCM")
        let straddle = gate.admit(capturedAt:t(1.99),sampleCount:960,sampleRate:48_000)
        check(straddle?.silence == false && (straddle?.voicePrefixCount ?? 0) >= 479 && (straddle?.voicePrefixCount ?? 0) <= 480,
              "fast talk: delayed stop-straddling callback retains only pre-stop voice")
        let beforeTurn = gate.admit(capturedAt:t(0.8),sampleCount:960,sampleRate:48_000)
        check(beforeTurn?.silence == true, "fast talk: delayed old callback cannot leak pre-tap voice during drain")
        let invalidDrain = gate.admit(capturedAt:.invalid,sampleCount:960,sampleRate:48_000)
        check(invalidDrain?.silence == true, "fast talk: no device timestamp while draining cannot reveal raw speech")
        let restored = gate.transition(to:.original,at:t(2.8))
        check(restored != first && !gate.accepts(epoch:first),
              "fast talk: return to original rejects every late translation/drain packet")
        check(gate.admit(capturedAt:t(2.79)) == nil && gate.admit(capturedAt:.invalid) == nil,
              "fast talk: late or untimestamped Russian callback cannot leak into original route")
        check(gate.admit(capturedAt:t(2.8))?.mode == .original,
              "fast talk: new original capture resumes exactly at safe boundary")

        let cancelled = gate.transition(to:.pending,at:t(3))
        let abandoned = gate.transition(to:.original,at:t(3.1))
        check(abandoned != cancelled && !gate.accepts(epoch:cancelled),
              "fast talk: cancellation invalidates pending capture and stale handshake")
        let closed = gate.transition(to:.closed,at:t(3.2))
        check(gate.admit(capturedAt:t(3.21)) == nil && !gate.accepts(epoch:closed),
              "fast talk: closed route admits no capture")
        check(gate.transition(to:.translation,at:t(4)) == closed && gate.currentRoute == .closed,
              "fast talk: stale callback cannot reopen a closed gate")

        let invalidEdge=FastTalkCaptureGate(initial:.original)
        _=invalidEdge.transition(to:.pending,at:.invalid)
        check(invalidEdge.admit(capturedAt:t(10)) == nil,
              "fast talk: invalid tap timestamp fails closed")

        // Keep a full provider stream across a stop and a second turn. Flush
        // padding can be dropped while late speech loss must still be visible.
        let capacityOne=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let pressureGate=FastTalkCaptureGate()
        let writer=Packetizer(capacityOne.continuation,packetBytes:2,onDroppedPacket:{ packet in
            if let epoch=packet.routeEpoch {
                pressureGate.noteProviderDrop(epoch:epoch,isSilence:packet.data.allSatisfy { $0==0 })
            }
        })
        let slow=pressureGate.transition(to:.translation)
        writer.push(Data([1,2]),routeEpoch:slow)
        pressureGate.transition(to:.draining)
        writer.push(Data([0,0]),routeEpoch:slow)
        check(!pressureGate.takeProviderOverflow(),"handoff: dropped post-release padding keeps local capture alive")
        writer.push(Data([1,2]),routeEpoch:slow)
        check(pressureGate.takeProviderOverflow(),"handoff: dropped voiced input explicitly reports the interrupted turn")
        pressureGate.interruptWithOriginal()
        writer.push(Data([1,2]),routeEpoch:slow)
        check(!pressureGate.takeProviderOverflow(),"handoff: stale pressure cannot close a fresh original route")
        let later=pressureGate.transition(to:.pending)
        writer.push(Data([2,3]),routeEpoch:later)
        check(pressureGate.takeProviderOverflow(),"handoff: provider stream remains available to subsequent turns")
        capacityOne.continuation.finish()

        var held = FastTalkBuffer()
        held.begin(epoch:first)
        let heldSpeech = Data(repeating:1,count:FastTalkBuffer.bytesPerSecond * 3)
        check(held.append(data:heldSpeech,epoch:first) && held.take(epoch:first) == [heldSpeech],
              "fast talk: cold connection preserves three seconds of held speech")
        var buffer = FastTalkBuffer(maxSeconds: 2)
        buffer.begin(epoch:first)
        let a = Data(repeating: 1,count:1920), b = Data(repeating:2,count:1920)
        check(!buffer.append(data:a,epoch:original.epoch) && buffer.bufferedBytes == 0,
              "fast talk: old original packet cannot be buffered")
        check(buffer.append(data:a,epoch:first) && buffer.append(data:b,epoch:first),
              "fast talk: bounded pending PCM accepts current epoch")
        check(buffer.take(epoch:original.epoch).isEmpty && buffer.packetCount == 2,
              "fast talk: stale release cannot clear a newer turn")
        check(buffer.take(epoch:first) == [a,b] && buffer.bufferedBytes == 0 && !buffer.isArmed,
              "fast talk: release preserves first-syllable ordering, exactly once")
        check(!buffer.append(data:a,epoch:first) && buffer.take(epoch:first).isEmpty,
              "fast talk: ended pending turn cannot append/replay PCM")
        buffer.begin(epoch:restored)
        check(buffer.append(data:Data(repeating:3,count:96_000),epoch:restored),
              "fast talk: two-second exact bound admitted")
        check(!buffer.append(data:a,epoch:restored) && !buffer.isArmed && buffer.bufferedBytes == 0,
              "fast talk: overflow clears the entire pending turn, never drops its beginning")
        buffer.begin(epoch:cancelled)
        _=buffer.append(data:a,epoch:cancelled)
        buffer.reset()
        check(buffer.take(epoch:cancelled).isEmpty && buffer.packetCount == 0,
              "fast talk: close clears memory")
        buffer.begin(epoch:abandoned)
        check(!buffer.append(data:Data([1]),epoch:abandoned) && !buffer.isArmed,
              "fast talk: malformed odd PCM fails closed")

        check(!FastTalkDrainPolicy.canFinish(elapsed:2,quiet:2,pendingVoice:false,receivedAudio:false),
              "fast talk: never declare a first response finished before any translated voice")
        check(!FastTalkDrainPolicy.canFinish(elapsed:3,quiet:2,pendingVoice:true,receivedAudio:true),
              "fast talk: scheduled translated speech drains before original unmute")
        check(!FastTalkDrainPolicy.canFinish(elapsed:0.1,quiet:2,pendingVoice:false,receivedAudio:true),
              "fast talk: no zero-delay route flip")
        check(!FastTalkDrainPolicy.canFinish(elapsed:3,quiet:0.3,pendingVoice:false,receivedAudio:true),
              "fast talk: brief provider gaps are not final")
        check(FastTalkDrainPolicy.canFinish(elapsed:3,quiet:1,pendingVoice:false,receivedAudio:true),
              "fast talk: drained response enables safe original route")
        check(!FastTalkDrainPolicy.expired(elapsed:9.9,quiet:10) && FastTalkDrainPolicy.expired(elapsed:10,quiet:10),
              "fast talk: provider stall has bounded timeout")
        check(!FastTalkDrainPolicy.expired(elapsed:15,quiet:0.3),
              "fast talk: active translation of a long turn survives the stall deadline")
    }
    private static func verifyFastTranslationPackets() {
        let check = SelfTests.assert
        let model = VoiceEngine.translate
        var frames = TranslationFrameBuffer()
        let syllable = Data(repeating: 7, count: 960)
        let zero = Data(repeating: 0, count: 960)
        for _ in 0..<9 { frames.append(syllable) }
        check(frames.take(size: model.capturePacketBytes) == nil, "fast profile: nine 20 ms mic frames retain every sample before a 200 ms append")
        frames.append(syllable)
        guard let full = frames.take(size: model.capturePacketBytes) else {
            check(false, "fast profile: expected a full translation engine frame")
            return
        }
        let message = model.append(full)
        check(message["type"] as? String == "session.input_audio_buffer.append" && full == Data(repeating: 7, count: 9_600),
              "fast profile: translation socket receives its own append type and exact 200 ms PCM")
        frames.append(syllable)
        frames.append(zero)
        frames.padFinalFrame(to: model.capturePacketBytes)
        check(frames.take(size: model.capturePacketBytes) == syllable + Data(repeating: 0, count: 8_640),
              "fast profile: first post-release clock flushes the last syllable without waiting another 160 ms")
        frames.padFinalFrame(to: model.capturePacketBytes)
        check(frames.count == 0, "fast profile: graceful close never duplicates a full frame")
    }

    private static func verifyAutomaticSilence() {
        var gate = OutgoingSpeechGate()
        let zero = Data(repeating: 0, count: 1_920)
        let whisper = AudioCodec.encode((0..<960).map { 0.002 * sin(Float($0) * 0.046) })
        let voice = AudioCodec.encode(Array(repeating: Float(0.25), count: 960))
        var source = UInt32(553_313)
        func room() -> Data {
            let samples: [Int16] = (0..<960).map { _ in
                source = source &* 1_664_525 &+ 1_013_904_223
                return Int16(Int(source >> 24) - 128).littleEndian
            }
            return samples.withUnsafeBytes { Data($0) }
        }
        let check = SelfTests.assert
        check(gate.admit(whisper) == .append(whisper), "warm input: first softly voiced frame passes immediately")
        var closed = 0
        var idleFrames = 0
        for _ in 0..<500 { // 20 s at 40 ms
            switch gate.admit(zero) {
            case .enterIdle(let last): if last == zero { closed += 1 }
            case .idle: idleFrames += 1
            default: break
            }
        }
        check(closed == 1 && idleFrames == 468, "warm input: one final tail then no repeated PCM for 20 seconds of silence")
        check(gate.admit(whisper) == .resume(whisper) && gate.admit(voice) == .append(voice),
              "warm input: first restart preserves a quiet word without a silent preroll delay")
        for _ in 0..<5 { _ = gate.admit(zero) }
        check(gate.admit(whisper) == .append(whisper) && !gate.isIdle, "warm input: a short interword gap preserves the final quiet syllable")
        var startup = OutgoingSpeechGate()
        for _ in 0..<11 { _ = startup.admit(zero) }
        check(startup.admit(zero) == .enterIdle(zero),
              "warm input: an initially silent device enters idle without waiting for a spoken-word tail")

        var preceding = Data()
        for _ in 0..<125 {
            let noise = room()
            if gate.admit(noise) == .idle { preceding = Data((preceding + noise).suffix(OutgoingSpeechGate.lookbackBytes)) }
        }
        check(gate.isIdle && preceding.count == OutgoingSpeechGate.lookbackBytes,
              "warm input: prolonged calibrated nonzero room sound enters idle")
        check(gate.admit(voice) == .resume(preceding + voice) && gate.admit(whisper) == .append(whisper),
              "warm input: second restart sends the last 120 ms and new speech in order exactly once")

        var lowFloor = OutgoingSpeechGate()
        var lowValue = 0.0
        var lowSeed: UInt32 = 3
        var samples = [Int16]()
        for _ in 0..<960 {
            lowSeed = lowSeed &* 1_664_525 &+ 1_013_904_223
            lowValue = lowValue * 0.994 + (Double(lowSeed)/Double(UInt32.max) - 0.5) * 7
            samples.append(Int16(lowValue.rounded()).littleEndian)
        }
        let lowNoise = samples.withUnsafeBytes { Data($0) }
        for _ in 0..<125 { _ = lowFloor.admit(lowNoise) }
        check(lowFloor.isIdle && lowFloor.admit(whisper) == .resume(lowNoise + lowNoise + lowNoise + whisper),
              "warm input: calibrated low-frequency room tone idles and a quiet periodic vowel wakes it intact")

    }

}
