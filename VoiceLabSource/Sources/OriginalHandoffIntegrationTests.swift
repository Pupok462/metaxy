import AVFoundation
import CoreMedia
import Foundation

@MainActor enum OriginalHandoffIntegrationTests {
    /// Exercise the microphone's actual sample classifier, resamplers, cloud
    /// packetizer and local playout queue. Only the clocks and I/O are simulated.
    static func run() async {
        let check = SelfTests.assert
        let rate = 24_000
        let block = 480
        let gate = FastTalkCaptureGate()
        let playout = FastOriginalPlayout()
        let wire = AsyncStream<CapturedPCM>.makeStream()
        let session = AVCaptureSession()
        defer { withExtendedLifetime(session) {} }
        let capture = MicDelegate(wire.continuation, gate: nil, session: session,
                                  fastGate: gate, onLocalOriginal: { playout.capture($0, epoch: $1) },
                                  packetBytes: block * 2)
        func time(_ sample: Int) -> CMTime {
            CMTime(value: Int64(sample), timescale: Int32(rate))
        }
        var position = 0
        func feed(_ samples: [Float]) {
            capture.pushFastSamples(samples, rate: Double(rate), capturedAt: time(position), gate: gate)
            position += samples.count
            // Advance the independent analyzer between simulated device ticks.
            // Production capture never waits for this test-only barrier.
            playout.finishVADForTesting()
        }
        func signal(_ range: Range<Int>, base: Float) -> [Float] {
            range.map { base + Float($0 % 97) / 1024 }
        }
        var rendered = Data()
        func renderOneBlock() {
            if let pcm = playout.pop(maxBytes: block * 2) { rendered.append(pcm) }
        }

        // The user releases mid-buffer, then starts a distinct sentence
        // immediately. Include one non-packet-aligned device callback at the end.
        let epoch = gate.transition(to: .pending, at: time(0))
        gate.transition(to: .translation, at: time(0))
        let release = 2 * block + block / 2
        let first = signal(0..<release, base: 0.2)
        let second = signal(release..<(20 * block), base: -0.6)
        let entire = first + second
        for _ in 0..<2 { feed(Array(entire[position..<(position + block)])) }
        gate.transition(to: .draining, at: time(release))
        for _ in 2..<14 { feed(Array(entire[position..<(position + block)])) }
        feed(Array(entire[position..<(position + 120)]))
        let drainEnd = position
        check(playout.bufferedSeconds > 0 && playout.pop(maxBytes: block * 2) == nil,
              "handoff: next sentence is captured during interpretation and held until translation finishes")

        let translated = AudioCodec.encode(signal(0..<(2 * block), base: 0.65))
        rendered.append(translated)
        gate.transition(to: .original, at: time(position))
        playout.release(through: epoch)
        while position < entire.count {
            let end = min(position + block, entire.count)
            feed(Array(entire[position..<end]))
            renderOneBlock()
        }
        check(playout.bufferedSeconds > 0,
              "handoff: continuous original speech keeps its order behind the translated tail")
        for _ in 0..<80 {
            feed(Array(repeating: 0, count: block))
            renderOneBlock()
        }
        let expected = translated + AudioCodec.encode(second)
        check(rendered.starts(with: expected) && rendered.dropFirst(expected.count).allSatisfy { $0 == 0 },
              "handoff: remote hears the translated tail then every original sample exactly once")
        check(playout.snapshotPauseReduction() > 0 && playout.bufferedSeconds <= 0.224,
              "handoff: a natural pause removes eligible delay and retains the protected quiet tail")

        // VAD preserves a quiet tail; it cannot promise zero delay at 1x while
        // capture keeps adding samples. Let the playback clock consume that tail
        // before the next callback. Continuous recovery is covered by tempo tests.
        while let tail = playout.pop(maxBytes: block * 2) {
            check(tail.allSatisfy { $0 == 0 }, "handoff: the remaining protected tail is silence")
        }

        let live = signal(0..<block, base: 0.45)
        feed(live)
        check(playout.pop(maxBytes: block * 2) == AudioCodec.encode(live) && playout.bufferedSeconds == 0,
              "handoff: first syllable after the pause is back at live cadence")

        // The previous wire packetizer has a 120-sample zero remainder.
        // A new epoch must start with its own first sample.
        let next = gate.transition(to: .pending, at: time(position))
        gate.transition(to: .translation, at: time(position))
        let nextVoice = signal(0..<block, base: 0.12)
        feed(nextVoice)
        wire.continuation.finish()
        var wireByEpoch: [UInt64: Data] = [:]
        for await packet in wire.stream {
            guard let stamp = packet.routeEpoch else {
                check(false, "handoff: every wire packet has a route epoch")
                return
            }
            wireByEpoch[stamp, default: Data()].append(packet.data)
        }
        let completeWireSamples = (drainEnd / block) * block
        let expectedWire = AudioCodec.encode(first) + Data(repeating: 0, count: (completeWireSamples - release) * 2)
        check(wireByEpoch.count == 2 && wireByEpoch[epoch] == expectedWire,
              "handoff: provider gets only the first sentence and end-of-turn silence")
        check(wireByEpoch[next] == AudioCodec.encode(nextVoice),
              "handoff: new translation starts without zeros or replay from the preceding turn")
        playout.close()
        await verifyRepeatedHolds()
        verifyLiveFreshness()
        await verifyWakeCoalescing()
        await verifyFlowReturn()
    }

    private static func verifyRepeatedHolds() async {
        let check = SelfTests.assert
        func time(_ sample: Int) -> CMTime { CMTime(value: Int64(sample), timescale: 24_000) }
        let gate = FastTalkCaptureGate()
        let flow = Flow(rendersAudio: false, engine: .live)
        let capture = FakeCapture()
        flow.collectsAudio = true
        flow.capture = capture
        flow.fastGate = gate
        flow.direction = .outgoing
        let packets = AsyncStream<CapturedPCM>.makeStream()
        let local = flow.originalPlayout
        let session = AVCaptureSession()
        defer { withExtendedLifetime(session) {} }
        let delegate = MicDelegate(packets.continuation, gate: nil, session: session,
                                   fastGate: gate, onLocalOriginal: { local.capture($0, epoch: $1) }, packetBytes: 8)
        defer { packets.continuation.finish(); flow.close() }
        let first = gate.transition(to: .pending, at: time(0))
        gate.sealPending(at: time(4))
        check(gate.enqueueHold(at: time(8)) && gate.sealQueuedHold(at: time(12)) &&
              gate.enqueueHold(at: time(16)), "repeat hold: keyboard edges accepted while first provider is pending")
        let samples = (1...20).map { Float($0) / 32 }
        func encoded(_ range: Range<Int>) -> Data { AudioCodec.encode(Array(samples[range])) }
        delegate.pushFastSamples(samples, rate: 24_000, capturedAt: time(0), gate: gate)
        check(local.take(maxBytes: 64) == nil, "repeat hold: neither raw translated turn nor intervening voice plays early")
        let generation = flow.monitorWireGeneration
        check(flow.advanceQueuedTurn(engine: .live) && flow.monitorWireGeneration > generation &&
              gate.turnSealed && gate.capturingQueuedTurn && gate.currentEpoch == first + 1,
              "repeat hold: sealed second turn becomes active while the third key remains held")
        check(local.pop(maxBytes: 64) == encoded(4..<8) && local.pop(maxBytes: 64) == nil,
              "repeat hold: only the original between the first and second phrases is released")
        check(flow.advanceQueuedTurn(engine: .live) && !gate.turnSealed && !gate.hasQueuedTurns &&
              local.pop(maxBytes: 64) == encoded(12..<16) && local.pop(maxBytes: 64) == nil,
              "repeat hold: promote the still-held third phrase with the original in playback order")
        gate.sealPending(at: time(24))
        check(gate.enqueueHold(at: time(28)), "repeat hold: accept another turn after promotion")
        // Check the exact retained PCM independently of network and of any callback cadence.
        let splitGate = FastTalkCaptureGate()
        _ = splitGate.transition(to: .pending, at: time(0))
        splitGate.sealPending(at: time(4))
        _ = splitGate.enqueueHold(at: time(8))
        _ = splitGate.sealQueuedHold(at: time(12))
        _ = splitGate.enqueueHold(at: time(16))
        _ = splitGate.split(capturedAt: time(0), sampleCount: 20, sampleRate: 24_000, samples: samples)
        check(splitGate.promoteQueuedHold()?.prefix == encoded(8..<12) &&
              splitGate.promoteQueuedHold()?.prefix == encoded(16..<20),
              "repeat hold: provider receives exact independent prefixes without adjacent original")
        let reservedEpoch = gate.currentEpoch + 1
        let cut = gate.interruptWithOriginal(at: time(30))
        local.cut(to: cut)
        check(cut > reservedEpoch && !gate.sealQueuedHold(at: time(31)) && gate.promoteQueuedHold() == nil,
              "manual interrupt: old key-up cannot revive active or queued translation")
        delegate.pushFastSamples(samples, rate: 24_000, capturedAt: time(24), gate: gate)
        check(local.pop(maxBytes: 64) == encoded(6..<20) && local.pop(maxBytes: 64) == nil && capture.stopCount == 0,
              "manual interrupt: only fresh original after the hard cut reaches output on the existing graph")
        check(QuickOutgoingPolicy.resumesAfterInterrupt(mode: .translation, finishing: false, manualTurn: false) &&
              !QuickOutgoingPolicy.resumesAfterInterrupt(mode: .translation, finishing: false, manualTurn: true) &&
              !QuickOutgoingPolicy.resumesAfterInterrupt(mode: .translation, finishing: true, manualTurn: false) &&
              !QuickOutgoingPolicy.resumesAfterInterrupt(mode: .original, finishing: false, manualTurn: false),
              "interrupt key-up: only a previously latched translation resumes")
    }

    private static func verifyLiveFreshness() {
        let local = FastOriginalPlayout()
        defer { local.close() }
        let quiet = AudioCodec.encode(Array(repeating: Float(0.003), count: 480))
        let voice = AudioCodec.encode(Array(repeating: Float(0.28), count: 480))
        let word = AudioCodec.encode(Array(repeating: Float(-0.4), count: 480))
        func feedStall(_ pcm: Data, epoch: UInt64) {
            for _ in 0..<3_000 { local.capture(pcm, epoch: epoch) }
        }
        func drain() -> Data {
            var pcm = Data()
            while let part = local.pop(maxBytes: 960) { pcm.append(part) }
            return pcm
        }
        feedStall(quiet, epoch: 0)
        local.capture(word, epoch: 0)
        let live = drain()
        SelfTests.assert(!local.overflowed && live.count == FastOriginalPlayout.liveWindowBytes && live.suffix(word.count) == word,
                         "direct mic: after 60 seconds of stalled output, resume with the newest 100 ms and fresh speech")
        for _ in 0..<100 { local.capture(voice, epoch: 1) }
        SelfTests.assert(local.pop(maxBytes: 960) == nil, "handoff: younger epoch waits behind translation")
        local.release(through: 2)
        local.capture(word, epoch: 1)
        let tail = drain()
        SelfTests.assert(tail == (0..<100).reduce(into: Data()) { data, _ in data.append(voice) } + word,
                         "handoff: held speech and current onset survive the live-window limit")
        feedStall(voice, epoch: 1)
        local.capture(word, epoch: 1)
        let resumed = drain()
        SelfTests.assert(!local.overflowed && resumed.count == live.count && resumed.suffix(word.count) == word,
                         "direct mic: after catch-up, the original route returns to its bounded live window")
    }

    private static func verifyWakeCoalescing() async {
        let local = FastOriginalPlayout()
        // Put a quiet onset into the queue before the renderer is attached.
        let quiet = AudioCodec.encode(Array(repeating: Float(0.0003), count: 480))
        let voice = AudioCodec.encode(Array(repeating: Float(0.24), count: 480))
        local.capture(quiet, epoch: 0)
        let wake = DispatchSource.makeUserDataAddSource(queue: .main)
        var deliveries = 0
        var heard = Data()
        wake.setEventHandler {
            deliveries += 1
            while let packet = local.pop(maxBytes: 960) { heard.append(packet) }
        }
        wake.activate()
        defer { wake.cancel(); local.close() }
        local.observeReady(wake)
        // The consumer cannot run until this main-actor turn yields.
        for _ in 0..<4 { local.capture(voice, epoch: 0) }
        local.capture(quiet, epoch: 1)
        let clock = ContinuousClock()
        func waitForDelivery(_ count: Int) async {
            let deadline = clock.now.advanced(by: .seconds(1))
            while deliveries < count && clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        await waitForDelivery(1)
        var expected = quiet
        for _ in 0..<4 { expected.append(voice) }
        SelfTests.assert(deliveries == 1 && heard == expected,
                         "direct mic: one callback wake renders an entire burst, including a quiet onset")
        local.release(through: 1)
        await waitForDelivery(2)
        SelfTests.assert(deliveries == 2 && heard == expected + quiet,
                         "direct mic: release wakes held audio even when microphone callbacks stop")
    }

    private static func verifyFlowReturn() async {
        let check = SelfTests.assert
        let flow = Flow(rendersAudio: false, engine: .live)
        let gate = FastTalkCaptureGate()
        let capture = FakeCapture()
        flow.collectsAudio = true
        flow.capture = capture
        flow.fastGate = gate
        flow.direction = .outgoing
        let packets = AsyncStream<CapturedPCM>.makeStream()
        let local = flow.originalPlayout
        let session = AVCaptureSession()
        defer { withExtendedLifetime(session) {} }
        let delegate = MicDelegate(packets.continuation, gate: nil, session: session,
                                   fastGate: gate, onLocalOriginal: { local.capture($0, epoch: $1) },
                                   packetBytes: 960)
        var heard = Data()
        flow.onSimulatedOriginal = { heard.append($0) }
        flow.startLocal(packets.stream, passthrough: true)
        defer { flow.close(); packets.continuation.finish() }
        func feed(_ samples: [Float]) {
            delegate.pushFastSamples(samples, rate: 24_000,
                                     capturedAt: CMClockGetTime(CMClockGetHostTimeClock()), gate: gate)
        }
        func waitFor(_ condition: () -> Bool) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            while !condition() && clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return condition()
        }

        let seed = Array(repeating: Float(0.3), count: 480)
        feed(seed)
        check(await waitFor { flow.phase == .live && heard == AudioCodec.encode(seed) },
              "handoff flow: captured original starts the renderer independently of cloud input")
        check(flow.beginFastPending(held: true), "held failure: admit input while connecting")
        let privateWord = Array(repeating: Float(-0.62), count: 480)
        feed(privateWord)
        check(await waitFor { flow.fastBuffer.bufferedBytes == 960 }, "held failure: first word is pending")
        flow.checkFastPendingDeadline(now: ProcessInfo.processInfo.systemUptime + FastTalkBuffer.connectionDeadline + 1)
        feed(privateWord)
        check(flow.fastCloudFailure != nil && flow.fastRoute == .pending && !flow.isClosed && capture.stopCount == 0 &&
              !flow.fastBuffer.isArmed && heard == AudioCodec.encode(seed),
              "held failure: provider timeout keeps graph alive and held microphone private")
        check(flow.finishFailedFastTurn() && flow.fastRoute == .original && capture.stopCount == 0,
              "held failure: key-up restores the existing graph")
        feed(seed)
        check(await waitFor { heard == AudioCodec.encode(seed + seed) },
              "held failure: only fresh post-release samples reach local playout")
        for alreadyReleased in [false,true] {
            check(flow.beginFastPending(held:true), "render fault: start held turn")
            gate.transition(to:.translation)
            if alreadyReleased { check(flow.beginFastDrain(), "render fault: release while playback is queued") }
            flow.providerRenderFailed(CallError("Synthetic translated playback failure"))
            if !alreadyReleased {
                check(flow.fastCloudFailure != nil && flow.fastRoute != .original,
                      "render fault: keep microphone private until key-up")
                check(flow.finishFailedFastTurn(), "render fault: key-up restores local route")
            }
            check(!flow.isClosed && capture.stopCount == 0 && flow.fastRoute == .original,
                  "render fault: same physical capture returns to the virtual microphone")
            let before = heard
            feed(seed)
            check(await waitFor { heard == before + AudioCodec.encode(seed) },
                  "render fault: speech after release actually reaches local output")
        }
        heard = AudioCodec.encode(seed)
        check(flow.beginFastPending(), "handoff flow: translation tap keeps the existing capture")
        // A local fixture supplies the handshake and one normalized provider event.
        gate.transition(to: .translation)
        let previousTail=AudioCodec.encode(Array(repeating:Float(0.37),count:240))
        do {
            try flow.consumeTranslation(["type":"session.output_audio.delta","delta":previousTail.base64EncodedString()])
        } catch {
            check(false,"handoff flow: prior translated paragraph is accepted")
            return
        }
        check(flow.beginFastDrain(), "handoff flow: release enters production drain")
        let agedPreviousTail=ProcessInfo.processInfo.systemUptime + 1.5
        check(!flow.fastDrainDisposition(now:agedPreviousTail).ready,
              "handoff flow: previous paragraph cannot finish while the final input has not crossed the sender")
        let nextSentence = (0..<1_440).map { -Float(($0 % 251) + 1_000) / 4_096 }
        feed(nextSentence)
        check(await waitFor { flow.stats.telemetry.quietSeconds >= 0.059 },
              "handoff flow: live sender pump gets only flush silence during the translated tail")
        check(heard == AudioCodec.encode(seed) && flow.stats.telemetry.voiceSeconds == 0,
              "handoff flow: hold post-release speech locally until provider voice drains")
        let tail = AudioCodec.encode(Array(repeating: Float(0.6), count: 480))
        do {
            try flow.consumeTranslation(["type": "session.output_audio.delta", "delta": tail.base64EncodedString()])
        } catch {
            check(false, "handoff flow: simulated provider audio is accepted")
            return
        }
        let afterTail = ProcessInfo.processInfo.systemUptime + FastTalkDrainPolicy.outputQuietDelay + 0.1
        check(flow.collectedAudio == previousTail + tail && flow.fastDrainDisposition(now: afterTail).ready,
              "handoff flow: received provider voice makes the finished tail eligible to release")
        var completedNormally = false
        flow.onFastDrainReady = { [weak flow] expired in
            completedNormally = !expired && flow?.returnFastOriginal() == true
        }
        check(await waitFor { completedNormally },
              "handoff flow: playout clock releases the finished tail without UI polling")
        flow.onFastDrainReady = nil
        let live = Array(repeating: Float(0.14), count: 480)
        feed(live)
        let expected = AudioCodec.encode(seed + nextSentence + live)
        check(await waitFor { heard == expected } && capture.stopCount == 0 && local.bufferedSeconds == 0,
              "handoff flow: actual render pump delivers all queued speech then live speech using the same capture")

        check(flow.beginFastPending(), "close failure: start a fresh turn")
        gate.transition(to: .translation)
        check(flow.beginFastDrain(), "close failure: seal the input")
        let generation = flow.monitorWireGeneration
        let sendError = URLError(.networkConnectionLost)
        check(flow.handleFastCloseError(sendError, generation: generation - 1) && flow.fastRoute == .draining,
              "close failure: stale socket cannot end a newer turn")
        check(flow.handleFastCloseError(sendError, generation: generation) && flow.fastRoute == .original &&
              flow.stats.diagnosticFailure == .cloudSend && capture.stopCount == 0,
              "close failure: current socket releases sealed turn without stopping capture")
        feed(live)
        check(await waitFor { heard == expected + AudioCodec.encode(live) },
              "close failure: fresh microphone frames still reach original output")

        check(flow.beginFastPending(), "empty pending: begin a turn without a connected model")
        gate.sealPending()
        var endedEmptyPending = false
        flow.onFastDrainReady = { [weak flow] expired in
            endedEmptyPending = !expired && flow?.returnFastOriginal() == true
        }
        packets.continuation.yield(CapturedPCM(data: Data(repeating: 0, count: 960),
            routeEpoch: gate.currentEpoch, containsPostReleaseClock: true))
        check(await waitFor { endedEmptyPending } && flow.fastRoute == .original,
              "empty pending: finish after the capture boundary without a network handshake")
        flow.onFastDrainReady = nil

        // An empty tap has no translated tail. A late callback from before
        // release must still get its chance to produce even very quiet PCM.
        for lateVoice in [false, true] {
            check(flow.beginFastPending(), "empty hold: open a new capture epoch")
            gate.transition(to: .translation)
            check(flow.beginFastDrain(), "empty hold: key-up seals the turn")
            let now = ProcessInfo.processInfo.systemUptime
            check(!flow.fastDrainDisposition(now: now).ready, "empty hold: wait for post-release input barrier")
            if lateVoice {
                // Drain classification happens after key-up although capture
                // started before it; provide a single admitted nonzero sample.
                var late = Data(repeating: 0, count: 960)
                late[0] = 1
                packets.continuation.yield(CapturedPCM(data: late, routeEpoch: gate.currentEpoch))
            }
            let quietBefore = flow.stats.telemetry.quietSeconds
            packets.continuation.yield(CapturedPCM(data: Data(repeating: 0, count: 960),
                routeEpoch: gate.currentEpoch, containsPostReleaseClock: true))
            check(await waitFor { flow.stats.telemetry.quietSeconds > quietBefore + (lateVoice ? 0.03 : 0.01) },
                  "empty hold: process all in-flight capture through release")
            check(flow.fastDrainDisposition(now: ProcessInfo.processInfo.systemUptime).ready == !lateVoice,
                  "empty hold: only an all-zero sealed turn may finish immediately")
            check(flow.returnFastOriginal(), "empty hold: finish test turn")
        }

        // The immediate override deliberately discards queued original speech.
        // A microphone callback classified before the interruption may arrive later.
        let stale = AudioCodec.encode(Array(repeating: Float(-0.7), count: 480))
        let fresh = Array(repeating: Float(0.5), count: 480)
        // Speak a second RU word while delayed EN from the first release is
        // still queued. The press immediately opens capture. Provider output
        // is scheduled after that EN and before any newly released original.
        check(flow.beginFastPending(), "second word: first translated turn opens")
        gate.transition(to:.translation)
        check(flow.beginFastDrain(), "second word: first turn releases")
        let priorEnglish=Array(repeating:Float(-0.31),count:9_600)
        feed(priorEnglish)
        check(flow.returnFastOriginal() && flow.originalBacklogBusy && flow.catchingUpOriginal,
              "second word: delayed English still occupies the local queue")
        check(flow.beginFastPending() && flow.fastRoute == .pending,
              "second word: next tap admits Russian immediately during English catch-up")
        let ru=Array(repeating:Float(0.77),count:480)
        feed(ru)
        check(await waitFor { flow.fastBuffer.bufferedBytes == 960 },
              "second word: pending provider pump sees the new Russian input immediately")
        gate.transition(to:.translation)
        check(flow.beginFastDrain(), "second word: the new translated word can be released")
        let laterEnglish=Array(repeating:Float(-0.58),count:960)
        feed(laterEnglish)
        let secondWord=AudioCodec.encode(Array(repeating:Float(0.4),count:480))
        do {
            try flow.consumeTranslation(["type":"session.output_audio.delta","delta":secondWord.base64EncodedString()])
        } catch {
            check(false,"second word: provider audio must be accepted")
            return
        }
        var expectedAfterCut=expected + AudioCodec.encode(live)
        expectedAfterCut.append(AudioCodec.encode(priorEnglish))
        check(heard == expectedAfterCut && local.bufferedSeconds > 0 && flow.collectedAudio.suffix(secondWord.count) == secondWord,
              "second word: earlier English scheduled exactly once before translation; later English still held")
        check(flow.returnFastOriginal(), "second word: completion releases new original")
        expectedAfterCut.append(AudioCodec.encode(laterEnglish))
        check(await waitFor { heard == expectedAfterCut },
              "second word: new original follows translation with the same live capture")
        for stage in [FastTalkRoute.translation, .draining, .original] {
            check(flow.beginFastPending(), "interrupt: new turn starts for \(stage)")
            gate.transition(to: .translation)
            let staleEpoch = gate.currentEpoch
            if stage != .translation {
                check(flow.beginFastDrain(), "interrupt: drain starts for \(stage)")
                feed(Array(repeating: Float(-0.5), count: 7_200))
                if stage == .original {
                    check(flow.returnFastOriginal() && flow.originalBacklogBusy && flow.catchingUpOriginal,
                          "interrupt: released original is waiting for an output slot")
                }
            }
            check(flow.interruptWithOriginal() && flow.fastRoute == .original && local.bufferedSeconds == 0 && !flow.catchingUpOriginal,
                  "interrupt: hard cut immediately clears the queue from \(stage)")
            local.capture(stale, epoch: staleEpoch)
            packets.continuation.yield(CapturedPCM(data: stale, routeEpoch: staleEpoch))
            let oldTime = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()),
                                         CMTime(value: 1, timescale: 1))
            delegate.pushFastSamples(Array(repeating: -0.7, count: 480), rate: 24_000,
                                     capturedAt: oldTime, gate: gate)
            feed(fresh)
            expectedAfterCut.append(AudioCodec.encode(fresh))
            check(await waitFor { heard == expectedAfterCut } && local.bufferedSeconds == 0,
                  "interrupt: only fresh microphone speech follows hard cut from \(stage)")
        }
        check(flow.beginFastPending(held:true), "unified T: begin a temporary turn immediately")
        let latchEpoch = gate.currentEpoch
        check(flow.isHeldFastTurn && flow.latchFastTranslation() && !flow.isHeldFastTurn &&
              gate.currentEpoch == latchEpoch && !gate.turnSealed && flow.fastRoute == .pending,
              "unified T: short release latches without replacing the capture epoch or closing the microphone")
        flow.checkFastPendingDeadline(now: ProcessInfo.processInfo.systemUptime + FastTalkBuffer.connectionDeadline + 1)
        check(flow.isClosed && flow.phase == .failed && flow.recoveryReason == .transientNetwork &&
              flow.fastCloudFailure == nil && heard == expectedAfterCut,
              "persistent translation: timed-out turn enters bounded recovery without exposing original")
        check(DiagnosticFailure.providerRejected.translationRecovery(error: nil) == .none,
              "persistent translation: explicit provider rejection does not retry")

    }
}
