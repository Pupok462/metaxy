import Foundation
import SwiftUI
import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import UniformTypeIdentifiers

// The microphone writes on its serial frame queue even while the WebSocket sender
// is suspended. Only the render task consumes these local samples.
final class FastOriginalPlayout: @unchecked Sendable {
    private struct Segment {
        var epoch: UInt64
        var fifo = OriginalCatchUpFIFO()
    }
    private let lock = NSLock()
    private var segments: [Segment] = []
    private var releasedEpoch: UInt64 = 0
    private var minimumEpoch: UInt64 = 0
    private var stopped = false
    private var overflow = false
    static let liveWindowBytes = 4_800 // 100 ms at 24 kHz, mono PCM16
    private var orderedUntilEmpty = false
    private var peakSeconds = 0.0
    private var shortenedFrames = 0
    private var wake: DispatchSourceUserDataAdd?

    private lazy var pauseAnalyzer = OriginalPauseAnalyzer { [weak self] epoch, range in
        guard let self else { return }
        self.lock.withLock {
            guard !self.stopped, let index = self.segments.firstIndex(where: { $0.epoch == epoch }) else { return }
            self.segments[index].fifo.confirmPause(range)
        }
    }

    // Dispatch coalesces callback bursts into one pending delivery. PCM stays
    // in the FIFO and the device callback never waits on the main actor.
    func observeReady(_ source: DispatchSourceUserDataAdd) {
        lock.withLock {
            guard !stopped else { return }
            wake = source
            if overflow || (segments.first.map { $0.epoch <= releasedEpoch && $0.fifo.bufferedBytes > 0 } ?? false) {
                source.add(data: 1)
            }
        }
    }

    private var currentSeconds: Double { segments.reduce(0) { $0 + $1.fifo.bufferedSeconds } }
    func snapshotDepth() -> (current: Double, peak: Double) {
        lock.withLock { (currentSeconds, peakSeconds) }
    }
    var overflowed: Bool { lock.withLock { overflow } }
    var bufferedSeconds: Double {
        lock.withLock { currentSeconds }
    }
    func capture(_ pcm: Data, epoch: UInt64) {
        guard !pcm.isEmpty else { return }
        lock.withLock {
            guard !stopped, !overflow, epoch >= minimumEpoch else { return }
            if segments.last?.epoch != epoch {
                if let last=segments.indices.last, segments[last].fifo.bufferedBytes == 0 {
                    segments[last] = Segment(epoch: epoch)
                } else {
                    segments.append(Segment(epoch: epoch))
                }
            }
            if epoch > releasedEpoch { orderedUntilEmpty = true }
            let last = segments.count - 1
            let startFrame = segments[last].fifo.endFrame
            let accepted = orderedUntilEmpty
                ? segments[last].fifo.append(pcm)
                : segments[last].fifo.appendLive(pcm, limit: Self.liveWindowBytes)
            if accepted && currentSeconds <= 24 {
                if orderedUntilEmpty { pauseAnalyzer.submit(pcm, epoch: epoch, startFrame: startFrame) }
                peakSeconds = max(peakSeconds, currentSeconds)
                if epoch <= releasedEpoch { wake?.add(data: 1) }
            } else {
                overflow = true
                wake?.add(data: 1)
            }
        }
    }
    func release(through epoch: UInt64) {
        lock.withLock {
            releasedEpoch = max(releasedEpoch, epoch)
            // A callback crossing the release edge can arrive after the gate
            // changes. Protect it until we have actually scheduled the tail.
            orderedUntilEmpty = true
            wake?.add(data: 1)
        }
    }
    func cut(to epoch: UInt64) {
        lock.withLock {
            // New-edge frames can arrive between the gate flip and acquiring
            // this lock. Keep them, and reject late callbacks of the old epoch.
            minimumEpoch = epoch
            releasedEpoch = epoch
            segments.removeAll { $0.epoch < epoch }
            for index in segments.indices { segments[index].fifo.disableCompaction() }
            orderedUntilEmpty = false
            overflow = false
            wake?.add(data: 1)
        }
    }
    var hasDelayedOriginal: Bool {
        lock.withLock { orderedUntilEmpty && segments.contains { $0.fifo.bufferedBytes > 0 } }
    }

    func pop(maxBytes: Int) -> Data? { take(maxBytes: maxBytes)?.pcm }

    func take(maxBytes: Int) -> (pcm: Data, ordered: Bool)? {
        lock.withLock {
            while segments.count > 1 && segments[0].fifo.bufferedBytes == 0 { segments.removeFirst() }
            let ordered = orderedUntilEmpty
            guard !segments.isEmpty, segments[0].epoch <= releasedEpoch else { return nil }
            let skippedBefore = segments[0].fifo.skippedFrames
            let pcm = segments[0].fifo.pop(maxBytes: maxBytes)
            shortenedFrames += segments[0].fifo.skippedFrames - skippedBefore
            if segments.count > 1, segments[0].fifo.bufferedBytes == 0 { segments.removeFirst() }
            if pcm != nil, segments.count == 1, segments[0].fifo.bufferedBytes == 0 {
                orderedUntilEmpty = false
            }
            return pcm.map { ($0, ordered) }
        }
    }
    func finishVADForTesting() { pauseAnalyzer.finishAnalysisForTesting() }
    func snapshotPauseReduction() -> Double { lock.withLock { Double(shortenedFrames) / 24_000 } }

    @discardableResult
    func close() -> (current: Double, peak: Double) {
        lock.withLock {
            let snapshot = (currentSeconds, peakSeconds)
            stopped = true
            pauseAnalyzer.close()
            let vad = pauseAnalyzer.snapshot()
            if vad.analyzedFrames > 0 || vad.failed {
                NSLog("Metaxy original VAD: frames=%d failed=%d rejected=%d shortened_ms=%.0f",
                      vad.analyzedFrames, vad.failed ? 1 : 0, vad.rejectedPackets, Double(shortenedFrames) / 24)
            }
            wake = nil
            segments.removeAll()
            return snapshot
        }
    }
}

@MainActor
final class Flow {
    private(set) var phase:Phase = .connecting
    private(set) var stats=FlowStats()
    var status="Подключаемся…"; private var cascade:Cascade?; private var streamingCascade:StreamingCascade?
    var sourceCaptionsOnly = false
    private var captions: OpenAICaptions?
    var translationDraft: String { captions?.draftTranslation ?? "" }
    private var session:URLSession?
    private var socket:URLSessionWebSocketTask?
    private var expansionAdapter:(any ExpansionAdapter)?
    private var sender:Task<Void,Never>?,receiver:Task<Void,Never>?
    private var pingLoop:Task<Void,Never>?
    private var heartbeat = WebSocketHeartbeat()
    private var closed=false
    private var watchdog=OutputWatchdog()
    private var captureAges=LatencyWindow(),sendTimes=LatencyWindow()
    private var expectsTranslation=false
    var allowOriginalFallback=false
    var guardSpeechActs=false
    private(set) var localFallbackActive=false
    var onLocalFallback:((String)->Void)?
    private(set) var handshakeTimedOut=false
    var connectionHTTPStatus: Int? { (socket?.response as? HTTPURLResponse)?.statusCode }
    private(set) var recoveryReason:RecoveryReason = .none
    var captureGate:MicCaptureGate?
    var fastGate:FastTalkCaptureGate? {
        didSet {
            if fastGate?.currentRoute == .translation { fastTurnHasSamples = false }
        }
    }
    let originalPlayout = FastOriginalPlayout()
    private var originalRenderWake: DispatchSourceUserDataAdd?
    private var originalRenderBackup: DispatchSourceTimer?
    var onSimulatedOriginal: ((Data)->Void)?
    var onFastDrainReady: ((Bool)->Void)?
    private var fastTurnHeld = false
    var isHeldFastTurn: Bool { fastTurnHeld }
    private(set) var fastCloudFailure: String?
    var onFastCloudFailure: ((String)->Void)?
    var onFastReturnAfterFailure: ((String, Bool)->Void)?
    var originalBacklogBusy: Bool { originalPlayout.bufferedSeconds > 0.12 }
    var catchingUpOriginal: Bool {
        fastRoute == .original && (originalPlayout.hasDelayedOriginal || originalBacklogBusy || playback?.hasHandoffAudio == true)
    }
    private(set) var fastBuffer=FastTalkBuffer()
    private var fastTapAt:Double?
    private var fastDrainAt:Double?
    private var fastLastVoiceAt:Double?
    private var fastTranslateClosing = false
    private var fastTranslateClosed = false
    private var fastReleaseSentAt:Double?
    // nil means that this flow did not observe the start of a quick turn.
    private var fastTurnHasSamples: Bool?
    private var sawReleaseClock = false
    private var sealedEmptyTurn: Bool {
        sawReleaseClock && fastTurnHasSamples == false && fastLastVoiceAt == nil && firstText == nil && !pendingVoice
    }
    var fastRoute:FastTalkRoute?{fastGate?.currentRoute}
    var fastDraining:Bool{fastRoute == .draining}
    var monitorWireGeneration: Int { wireGeneration }
    var microphoneWaitingForSpeech: Bool { liveMicControl.muted && !fastDraining }

    private(set) var rendersAudio:Bool
    private(set) var engine:VoiceEngine
    var recording:SessionRecording?
    var direction:Direction = .incoming
    private(set) var flowID=UUID().uuidString
    private var outgoingSpeechGate = OutgoingSpeechGate()
    private var liveMicControl = LiveMicControl()
    private var wireGeneration=0 {
        didSet {
            heartbeat.stop()
            liveMicControl.close()
            liveMicControl = LiveMicControl()
            outgoingSpeechGate = OutgoingSpeechGate()
        }
    }
    private var wireLedger=ProviderEventLedger()
    private var inputOrdinal=0
    private var outputOrdinal=0
    private var wireSendStartedAt: Double?
    private var frameBuffer=TranslationFrameBuffer()
    private var translationTarget="en"
    private var switchReadiness = SwitchReadiness()
    private var candidateProbeAt: Double?
    private(set) var candidateProbeResult:CandidateProbe?
    private var preparedAcceptedAt:Double?
    var preparedAge:Double{preparedAcceptedAt.map{max(0,ProcessInfo.processInfo.systemUptime-$0)} ?? 0}
    var switchBoundaryReady: Bool {
        switchReadiness.drained(at: ProcessInfo.processInfo.systemUptime,
                                needsVoice: rendersAudio || collectsAudio, pendingAudio: pendingVoice)
    }
    func switchBoundary(waited:Double)->SwitchBoundary? {
        switchReadiness.boundary(at:ProcessInfo.processInfo.systemUptime,waited:waited,
                                 needsVoice:rendersAudio || collectsAudio,pendingAudio:pendingVoice)
    }
    var pendingVoice:Bool{(playback?.hasPendingVoice ?? false) || ((rendersAudio || collectsAudio) && (expansionAdapter?.pendingVoice ?? false))}
    private var lastProviderAudioAt:Double?
    private var firstInputVoice:Double?
    private var firstVoice:Double?
    private var firstText:Double?
    var spokenBeforeInput=false
    private(set) var compactionDisabled=false
    var collectsAudio=false
    private(set) var collectedAudio=Data()
    var inputEnabled=true
    func inputPacket(_ packet:Data)->Data{inputEnabled ? packet : Data(repeating:0,count:packet.count)}
    private let automaticLiveInputPause: Bool
    init(rendersAudio:Bool = true, engine:VoiceEngine = .translate, direction:Direction = .incoming, automaticLiveInputPause: Bool = true) {
        self.rendersAudio = rendersAudio
        self.engine = engine
        self.direction = direction
        self.automaticLiveInputPause = automaticLiveInputPause
    }
    var capture:Capture?
    var playback:AudioPlayback?
    var startedAt=Date()
    var mutedOriginal=false
    var device:Device?
    var onFailure:((String)->Void)?
    var onText:((Bool,String)->Void)?
    var onCaptionDraft: ((Bool, String) -> Void)?
    var continuation:AsyncStream<CapturedPCM>.Continuation?

    func connect(key:String,language:String,source:String="en",eleven:String="",textKey:String="",workspace:String="",voice:String=elevenVoice) async throws {
        translationTarget=language
        preparedAcceptedAt=nil;candidateProbeAt=nil;candidateProbeResult=nil
        let connectStarted=ProcessInfo.processInfo.systemUptime
        let cfg=URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest=20;cfg.urlCache=nil;cfg.httpShouldSetCookies=false
        let session=URLSession(configuration:cfg)
        self.session=session
        if engine == .openAICaptions {
            guard direction == .incoming, !rendersAudio else { throw CallError("Поток субтитров доступен только для входящего текста.") }
            captions = OpenAICaptions(key: textKey.isEmpty ? key : textKey, target: language, session: session)
        }
        if let provider=engine.expansion {
            let adapter=try provider.make()
            expansionAdapter=adapter
            do {
                let ws=try await withTaskCancellationHandler {
                    try await adapter.connect(in:session,key:key,target:language,source:source,auxiliaryKey:eleven)
                } onCancel: {session.invalidateAndCancel()}
                guard !closed,!Task.isCancelled else{ws.cancel(with:.goingAway,reason:nil);throw CancellationError()}
                socket=ws
                stats.connectionSeconds=ProcessInfo.processInfo.systemUptime-connectStarted
                preparedAcceptedAt=ProcessInfo.processInfo.systemUptime
                return
            } catch {
                adapter.stop();expansionAdapter=nil
                session.invalidateAndCancel()
                throw ExpansionSafety.localized(provider,error:error)
            }
        }
        var req=URLRequest(url:engine.endpoint)
        req.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
        req.setValue("live-call-translator-macos",forHTTPHeaderField:"OpenAI-Safety-Identifier")
        if let external=engine.external {
            req=try external.request(key:key,workspace:workspace)
        }else if engine.isCascade {
            guard !eleven.isEmpty,!textKey.isEmpty else{throw CallError("Введите ключ ElevenLabs и отдельный ключ OpenAI для текста.")}
            if engine.isStreamingCascade {
                let pipeline=StreamingCascade(target:language,eleven:eleven,textKey:textKey,session:session,voiceMode:engine == .streamingCascadeWS ? .dialogueWS : .http)
                streamingCascade=pipeline;req=pipeline.request(source:source)
            }else{
                let pipeline=Cascade(target:language,eleven:eleven,textKey:textKey,session:session,voice:voice)
                cascade=pipeline;req=pipeline.request(source:source)
            }
        }
        let ws=session.webSocketTask(with:req)
        socket=ws;ws.resume()
        handshakeTimedOut=false
        let deadline=Task{[weak self] in
            try? await Task.sleep(for:.seconds(20))
            guard !Task.isCancelled, let self, !self.closed, self.socket === ws else { return }
            self.handshakeTimedOut=true;ws.cancel(with:.goingAway,reason:nil)
        }
        defer{deadline.cancel()}
        if let external=engine.external {
            if external.waitsForCreated{
                while !closed {
                    let e=try Wire.decode(try await ws.receive())
                    if external.serverError(e){throw CallError(external.provider+" отклонил подключение.")}
                    if e["type"] as? String=="session.created"{break}
                }
            }
            try await ws.send(.string(try Wire.encode(external.setup(source:source,target:language))))
            while !closed {
                let e=try Wire.decode(try await ws.receive())
                if external.serverError(e){throw CallError(external.provider+" отклонил подключение. Проверьте ключ, модель или регион.")}
                if external.ready(e){try Task.checkCancellation();stats.connectionSeconds=ProcessInfo.processInfo.systemUptime-connectStarted;preparedAcceptedAt=ProcessInfo.processInfo.systemUptime;return}
            }
            throw CancellationError()
        }
        if engine.isCascade {
            while !closed {
                let e=try Wire.decode(try await ws.receive())
                if engine.isStreamingCascade { _=try StreamingCascade.segment(e) } else { _=try Cascade.segment(e) }
                if e["message_type"] as? String=="session_started"{try Task.checkCancellation();stats.connectionSeconds=ProcessInfo.processInfo.systemUptime-connectStarted;preparedAcceptedAt=ProcessInfo.processInfo.systemUptime;return}
            }
            throw CancellationError()
        }
        do {
            if engine == .translate {try await event("session.created",socket:ws)}
            let setup = engine.startup(language: language, source: source, direction: direction)
            try await ws.send(.string(try Wire.encode(setup)))
            try await event(engine.acceptedEvent,socket:ws)
        } catch {
            guard !closed, !Task.isCancelled, socket === ws else { throw CancellationError() }
            throw ProviderSessionFailure.transportFailure(error,closeCode:ws.closeCode.rawValue,diagnostic:.cloudReceive)
        }
        try Task.checkCancellation()
        guard !closed else{throw CancellationError()}
        stats.connectionSeconds=ProcessInfo.processInfo.systemUptime-connectStarted
        preparedAcceptedAt=ProcessInfo.processInfo.systemUptime
    }
    private func event(_ name:String,socket:URLSessionWebSocketTask) async throws {
        while !closed && !Task.isCancelled {
            let e=try Wire.decode(try await socket.receive())
            guard !closed, !Task.isCancelled, self.socket === socket else { throw CancellationError() }
            let kind=e["type"] as? String
            if kind=="error"{
                if engine.isLive && Wire.isNonFatalCompactionWarning(e){compactionDisabled=true;continue}
                throw ProviderSessionFailure.event(e, engine: engine) ?? ProviderSessionFailure(message: Wire.error(e), recovery: .none, diagnostic: .providerRejected)
            }
            if kind == "session.closed", let failure = ProviderSessionFailure.event(e, engine: engine) { throw failure }
            if kind==name{return}
        }
        throw CancellationError()
    }

    // Already admitted mic packets have one consumer. On cloud-side failure
    // retain it, the microphone and the BlackHole graph. Do not create a
    // second AsyncStream iterator or resend queued cloud audio.
    @discardableResult
    private func activateLocalFallback(_ reason:String, stage: DiagnosticFailure = .cloudReceive, error: Error? = nil)->Bool {
        noteFailure(stage, error: error)
        if localFallbackActive{return true}
        if recoverFastCloudFailure(reason, transportError: error) { return true }
        guard OriginalFallbackPolicy.allowed(active:!closed,cloud:expectsTranslation,outgoing:direction == .outgoing,manual:captureGate != nil,enabled:allowOriginalFallback),
              inputEnabled,capture != nil,let playback,playback.switchToPassthrough() else{return false}
        localFallbackActive=true;expectsTranslation=false;watchdog=OutputWatchdog()
        phase = .live;status="Мой голос · аварийный режим"
        cascade?.stop();cascade=nil;streamingCascade?.stop();streamingCascade=nil;expansionAdapter?.stop();expansionAdapter=nil
        receiver?.cancel();receiver=nil;pingLoop?.cancel();pingLoop=nil;heartbeat.stop()
        socket?.cancel(with:.goingAway,reason:nil);socket=nil
        session?.invalidateAndCancel();session=nil
        recording?.event("outgoing_original_fallback",direction:direction,flow:flowID,fields:["reused_capture":true])
        onLocalFallback?(reason)
        return true
    }
    @discardableResult
    func recoverFastCloudFailure(_ reason: String, transportError: Error? = nil) -> Bool {
        guard fastRoute == .pending || fastRoute == .translation || fastRoute == .draining else { return false }
        if fastGate?.turnSealed == true {
            if fastGate?.hasQueuedTurns == true, let advance=onFastDrainReady {
                recording?.event("queued_after_provider_failure",direction:direction,flow:flowID)
                advance(true)
                return true
            }
            return restoreAfterSealedTurnFailure(reason)
        }
        // A held turn has a physical key-up edge. A latched translation
        // has no such edge and must use the normal outgoing reconnect path.
        if !fastTurnHeld {
            let recovery = stats.diagnosticFailure?.translationRecovery(error: transportError) ?? .none
            fail(reason + " После подключения повтори последнюю фразу.", recovery: recovery)
            return true
        }
        guard fastTapAt != nil else { return false }
        guard fastCloudFailure == nil else { return true }
        fastCloudFailure = reason
        detachFastTranslation()
        fastBuffer.reset()
        frameBuffer.reset()
        status = reason + " Завершите фразу, чтобы вернуть свой голос."
        recording?.event("fast_held_provider_failure",direction:direction,flow:flowID)
        onFastCloudFailure?(reason)
        return true
    }

    func handleFastCloseError(_ error: Error, generation: Int) -> Bool {
        guard generation == wireGeneration, !fastTranslateClosed else { return true }
        return activateLocalFallback("Не удалось завершить перевод фразы.", stage: .cloudSend, error: error)
    }

    @discardableResult
    func finishFailedFastTurn() -> Bool {
        guard let reason = fastCloudFailure, returnFastOriginal(preserveScheduled:true) else { return false }
        onFastReturnAfterFailure?(reason, true)
        return true
    }

    @discardableResult
    private func restoreAfterSealedTurnFailure(_ reason: String) -> Bool {
        guard fastGate?.turnSealed == true, returnFastOriginal(preserveScheduled:true) else { return false }
        recording?.event("fast_return_provider_failure",direction:direction,flow:flowID)
        onFastReturnAfterFailure?(reason, false)
        return true
    }

    private func startOriginalRenderer() {
        guard originalRenderWake == nil, !fastSimulation || onSimulatedOriginal != nil else { return }
        let wake = DispatchSource.makeUserDataAddSource(queue: .main)
        wake.setEventHandler { [weak self] in self?.serviceOriginalRenderer() }
        originalRenderWake = wake
        wake.activate()
        originalPlayout.observeReady(wake)
        // A sealed turn can reach its deadline without further device callbacks.
        let backup = DispatchSource.makeTimerSource(queue: .main)
        backup.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        backup.setEventHandler { [weak self] in self?.serviceOriginalRenderer() }
        originalRenderBackup = backup
        backup.activate()
    }

    private func serviceOriginalRenderer() {
        guard !closed else { return }
        if fastGate?.queuedOverflowed == true {
            fail("Очередь реплик заполнена. Перевод остановлен. Повтори последнюю фразу.",diagnostic:.fastPendingBufferFull)
            return
        }
        if fastGate?.takeProviderOverflow() == true {
            captureOverflow()
            if closed { return }
        }
        if originalPlayout.overflowed {
            originalPlayoutOverflow()
            return
        }
        if fastDraining, let finish = onFastDrainReady {
            let state = fastDrainDisposition(now: ProcessInfo.processInfo.systemUptime)
            if state.ready || state.expired { finish(state.expired && !state.ready) }
        }
        do { try renderAvailableOriginal() }
        catch { originalRenderFailed(error) }
    }

    private func renderAvailableOriginal() throws {
        guard playback != nil || (fastSimulation && onSimulatedOriginal != nil) else { return }
        // Schedule small buffers immediately. Device completion can lag actual
        // playback. Leave one 20 ms slot under the player's 300 ms limit.
        let ceiling = 6_720
        var budget = ceiling - Int(((playback?.queuedSeconds ?? 0) * 24_000).rounded())
        while budget > 0, let part = originalPlayout.take(maxBytes: min(480, budget) * 2) {
            try forwardFreshOriginal(CapturedPCM(data: part.pcm), age: 0, ordered: part.ordered)
            budget -= part.pcm.count / 2
            if fastRoute == .original {
                phase = .live
            }
        }
    }

    private func forwardFreshOriginal(_ packet:CapturedPCM,age:Double,ordered:Bool=false)throws {
        // Do not repeat speech that was waiting for the network; forward
        // only fresh future packets. Local route errors remain explicit.
        guard !CaptureQueuePolicy.stale(age:age,cloud:false) else{return}
        if fastSimulation {
            onSimulatedOriginal?(packet.data)
            stats.lastFrame=Date();stats.inputLevel=packet.analysis.level
            return
        }
        guard let playback else{throw CallError("Локальный аудиовыход недоступен.")}
        stats.lastFrame=Date()
        stats.inputLevel=packet.analysis.level
        stats.telemetry.noteInput(analysis:packet.analysis,enqueuedAt:packet.enqueuedAt)
        let fifo = fastRoute == .original ? originalPlayout.bufferedSeconds : nil
        try playback.play(packet.data, provenance: RenderProvenance(flowID:flowID,wireGeneration:wireGeneration,kind:.local),
                          originalFIFOSeconds: fifo, orderedOriginal: ordered)
        stats.queue=playback.queuedSeconds
        recording?.event("local_passthrough",direction:direction,flow:flowID,fields:[:])
    }

    func start(_ packets:AsyncStream<CapturedPCM>){
        guard let ws=socket,!closed else{return}
        expectsTranslation=true;watchdog=OutputWatchdog()
        lastProviderAudioAt=ProcessInfo.processInfo.systemUptime
        phase = .waiting;status="Подключён · ждём аудио";startedAt=Date()
        recording?.event("flow_started",direction:direction,flow:flowID,fields:["model":engine.model,"renders_audio":rendersAudio])
        bindRenderCallbacks()
        cascade?.start(flow:self);streamingCascade?.start(flow:self);expansionAdapter?.start(flow:self)
        startPingMeasurements(ws)
        if fastGate != nil { startOriginalRenderer() }
        startPump(packets)
        startReceiver(ws)
    }
    private func sendLiveMicrophone(_ frame: Data, capturedAt: Double, on ws: URLSessionWebSocketTask) async throws -> Int {
        let generation = wireGeneration
        let control = liveMicControl
        let command: LiveMicControl.Send = { message in
            try await ws.send(.string(try Wire.encode(message)))
        }
        let payload: Data
        var enterIdle = false
        if fastDraining || !control.enabled {
            if control.muted { try await control.setMuted(false, send: command) }
            payload = frame
        } else {
            switch outgoingSpeechGate.admit(frame) {
            case .append(let data): payload = data
            case .enterIdle(let tail): payload = tail; enterIdle = true
            case .idle: return 0
            case .resume(let head):
                let before = ProcessInfo.processInfo.systemUptime
                try await control.setMuted(false, send: command)
                guard socket === ws, !closed else { throw CancellationError() }
                payload = head
                recording?.event("live_input_resumed", direction: direction, flow: flowID,
                                 fields: ["unmute_ms": (ProcessInfo.processInfo.systemUptime - before) * 1000, "buffered_pcm_ms": Double(head.count) / 48])
                if firstVoice == nil && firstText == nil { firstInputVoice = capturedAt }
            }
        }
        guard socket === ws, !closed, !Task.isCancelled else { throw CancellationError() }
        if !payload.isEmpty {
            let message = try await Wire.prepareAudio(payload, engine: engine)
            guard socket === ws, generation == wireGeneration, !closed, !Task.isCancelled,
                  !localFallbackActive else { throw CancellationError() }
            try await ws.send(message)
        }
        if enterIdle, socket === ws, !closed {
            try await control.setMuted(true, send: command)
            guard socket === ws, !closed else { throw CancellationError() }
            recording?.event(control.muted ? "live_input_muted" : "live_input_continuous", direction: direction, flow: flowID)
        }
        return payload.count
    }

    private func startPump(_ packets:AsyncStream<CapturedPCM>){
        sender=Task{[weak self] in
            do {
                for await packet in packets {
                    guard let self,!self.closed,!Task.isCancelled else{return}
                    let now=ProcessInfo.processInfo.systemUptime
                    let age=CaptureQueuePolicy.age(packet,now:now)
                    self.stats.captureQueueAge=age;self.stats.captureQueuePeak=max(self.stats.captureQueuePeak,age);self.captureAges.observe(age)
                    if let gate=self.fastGate{
                        guard packet.routeEpoch == gate.currentEpoch else{continue}
                        if self.fastCloudFailure != nil {
                            self.stats.lastFrame = Date()
                            continue
                        }
                        let route = gate.currentRoute
                        if self.fastTurnHasSamples == false, route == .pending || route == .translation || route == .draining,
                           packet.analysis.peak > 0 {
                            self.fastTurnHasSamples = true
                        }
                        if packet.containsPostReleaseClock && gate.turnSealed {
                            self.sawReleaseClock = true
                            // The capture stream is serial. After this boundary an empty
                            // turn has no earlier microphone PCM left to translate.
                            if route == .pending && self.sealedEmptyTurn, let finish = self.onFastDrainReady {
                                finish(false)
                                continue
                            }
                        }
                        switch route{
                        case .closed:continue
                        case .original:
                            // The microphone remains live locally; absolutely
                            // no PCM is appended to the prepared cloud socket.
                            // Production capture uses the independent local render queue.
                            if self.fastSimulation && self.onSimulatedOriginal == nil {
                                try self.forwardFreshOriginal(packet,age:age)
                                self.phase = .live
                            }
                            continue
                        case .pending:
                            self.stats.lastFrame=Date();self.stats.inputLevel=packet.analysis.level
                            if self.firstInputVoice == nil && self.stats.inputLevel>0.23{self.firstInputVoice=packet.enqueuedAt}
                            if gate.turnSealed && packet.analysis.peak == 0 { continue }
                            guard self.fastBuffer.append(data:packet.data,epoch:gate.currentEpoch) else{
                                let reason="Буфер фразы заполнен до подключения перевода. Повтори фразу."
                                self.noteFailure(.fastPendingBufferFull)
                                if self.recoverFastCloudFailure(reason) { continue }
                                self.fail(reason,diagnostic:.fastPendingBufferFull)
                                return
                            }
                            continue
                        case .draining where self.fastTranslateClosing:
                            self.stats.lastFrame = Date()
                            continue
                        case .translation,.draining:break // admitted speech, then silence to flush
                        }
                    }
                    if self.localFallbackActive{
                        try self.forwardFreshOriginal(packet,age:age)
                        continue
                    }
                    if CaptureQueuePolicy.stale(age:age,cloud:true,outgoingLiveSpeech:self.direction == .outgoing && self.engine.isLive){
                        self.captureOverflow()
                        if self.closed { return }
                        continue
                    }
                    self.stats.lastFrame=Date()
                    let data=packet.data
                    let payload=self.inputPacket(data)
                    // Preserve intentional mute: never carry original PCM metrics
                    // into telemetry for a silenced cloud packet.
                    let analysis = self.inputEnabled ? packet.analysis : .silence(samples: packet.analysis.samples)
                    self.stats.inputLevel=analysis.level
                    self.stats.telemetry.noteInput(analysis:analysis,enqueuedAt:packet.enqueuedAt)
                    self.switchReadiness.capture(at:now,level:self.stats.inputLevel)
                    if self.stats.inputLevel>0.23{
                        if self.firstInputVoice == nil{self.firstInputVoice=packet.enqueuedAt}
                    }
                    let before=ProcessInfo.processInfo.systemUptime
                    self.watchdog.noteInput(level:self.stats.inputLevel,seconds:Double(payload.count)/48_000,now:before)
                    // Capture and renderer remain alive; socket ownership is
                    // changed atomically on MainActor after the new handshake.
                    self.frameBuffer.append(payload)
                    if self.engine == .translate || self.engine == .cascade, self.fastDraining, packet.containsPostReleaseClock {
                        self.frameBuffer.padFinalFrame(to: self.engine.capturePacketBytes)
                    }
                    if self.fastSimulation, self.socket == nil, self.fastDraining, packet.containsPostReleaseClock,
                       self.fastReleaseSentAt == nil { self.fastReleaseSentAt = now }
                    let generation = self.wireGeneration
                    while generation == self.wireGeneration, let targetSocket = self.socket, !self.closed, !self.localFallbackActive, self.expectsTranslation,
                          let frame = self.frameBuffer.take(size: self.engine.capturePacketBytes) {
                        let sendStarted=ProcessInfo.processInfo.systemUptime
                        self.wireSendStartedAt=sendStarted
                        defer { self.wireSendStartedAt=nil }
                        var bytesSent = frame.count
                        do{
                            if self.automaticLiveInputPause && self.engine.isLive && self.direction == .outgoing {
                                bytesSent = try await self.sendLiveMicrophone(frame, capturedAt: packet.enqueuedAt, on: targetSocket)
                                if bytesSent == 0 { continue }
                            }else{
                                // Keep stateful commit decisions on the flow actor,
                                // but resampling/base64/JSON run off the UI actor.
                                let prepared: URLSessionWebSocketTask.Message
                                if let adapter = self.expansionAdapter {
                                    prepared = try await Wire.prepareExpansionAudio(frame, adapter: adapter)
                                } else if let streaming = self.streamingCascade {
                                    streaming.noteAudioPrepared()
                                    prepared = try await Wire.prepareScribeAudio(frame, sampleRate: 24000, commit: false)
                                } else if let cascade = self.cascade {
                                    let finalFrame = self.fastDraining && packet.containsPostReleaseClock && self.frameBuffer.count < self.engine.capturePacketBytes
                                    let commit = cascade.prepareCommit(sampleCount: frame.count / 2, level: self.stats.inputLevel, finishing: finalFrame)
                                    prepared = try await Wire.prepareScribeAudio(frame, sampleRate: 16000, commit: commit)
                                } else {
                                    prepared = try await Wire.prepareAudio(frame, engine: self.engine)
                                }
                                guard !self.closed, !Task.isCancelled else { return }
                                guard generation == self.wireGeneration, self.socket === targetSocket,
                                      !self.localFallbackActive, self.expectsTranslation else { continue }
                                try await targetSocket.send(prepared)
                                guard !self.closed, !Task.isCancelled else { return }
                                if generation == self.wireGeneration, self.socket === targetSocket,
                                   !self.localFallbackActive, self.captions?.shouldCommit(frame, level: self.stats.inputLevel) == true {
                                    try await targetSocket.send(.string(try Wire.encode(["type": "input_audio_buffer.commit"])))
                                }
                            }
                        }catch{
                            guard !self.closed,!Task.isCancelled else{return}
                            if generation != self.wireGeneration || self.socket !== targetSocket { continue }
                            let failure = ProviderSessionFailure.transportFailure(error,closeCode:targetSocket.closeCode.rawValue,diagnostic:.cloudSend)
                            if self.activateLocalFallback("Не удалось отправить звук в облако.", stage:.cloudSend, error:failure){break}
                            throw failure
                        }
                        guard !self.closed,!Task.isCancelled else{return}
                        if self.localFallbackActive { break }
                        if generation != self.wireGeneration || self.socket !== targetSocket { continue }
                        // At least one sample from a callback after the physical
                        // key-up must have crossed the network, including all
                        // earlier queued input, before a previous phrase can
                        // count as the final output of this turn.
                        if self.fastDraining,packet.containsPostReleaseClock,self.fastReleaseSentAt == nil,
                           self.frameBuffer.count < payload.count {
                            self.fastReleaseSentAt=ProcessInfo.processInfo.systemUptime
                        }
                        let sendTime=ProcessInfo.processInfo.systemUptime-sendStarted
                        self.stats.sendPeak=max(self.stats.sendPeak,sendTime);self.sendTimes.observe(sendTime)
                        self.stats.sent += Double(bytesSent)/48_000
                        self.inputOrdinal+=1
                        self.recording?.event("input_sent",direction:self.direction,flow:self.flowID,
                            fields:["input_level":self.stats.inputLevel,"send_ms":sendTime*1000,"capture_queue_ms":age*1000,"wire_generation":self.wireGeneration,"input_ordinal":self.inputOrdinal])
                        if self.fastDraining, self.cascade?.turn.finalCommitPrepared == true {
                            // The final commit and every pre-release sample have
                            // crossed the socket. Keep receiving until TTS ends.
                            self.fastTranslateClosing = true
                        }
                        if self.engine == .translate, self.fastDraining, self.fastReleaseSentAt != nil {
                            // All pre-release PCM has reached this socket. Closing the
                            // translation session flushes its final output in wire order.
                            self.fastTranslateClosing = true
                            do { try await targetSocket.send(.string(try Wire.encode(["type": "session.close"]))) }
                            catch {
                                guard !self.closed, !Task.isCancelled else { return }
                                if !self.handleFastCloseError(error, generation: generation) {
                                    throw error
                                }
                            }
                            break
                        }
                    }
                    if self.phase == .waiting {self.phase = .live;self.status=self.compactionDisabled ? "Активен · сжатие истории недоступно" : "Активен"}
                }
                if let self,!self.closed,!Task.isCancelled{self.fail("Захват аудио завершился.",diagnostic:.captureEnded)}
            } catch {
                if let self,!self.closed,!Task.isCancelled {self.fail("Не удалось отправить звук: "+(self.engine.expansion.map{ExpansionSafety.localized($0,error:error).localizedDescription} ?? error.localizedDescription),recovery:RecoveryReason.classify(error),diagnostic:(error as? ProviderSessionFailure)?.diagnostic ?? .other,error:error)}
            }
        }
    }
    private func startReceiver(_ ws:URLSessionWebSocketTask){
        let generation=wireGeneration
        receiver=Task{[weak self] in
            do {
                while !Task.isCancelled{
                    let raw=try await ws.receive()
                    guard let self,!Task.isCancelled,self.ownsSocket(ws,generation:generation) else{return}
                    if let connection = self.heartbeat.connection {
                        self.heartbeat.received(connection:connection, now:ProcessInfo.processInfo.systemUptime)
                    }
                    if let adapter=self.expansionAdapter {
                        try await adapter.consume(raw,flow:self)
                        continue
                    }
                    let prepared = try await Wire.prepareEvent(raw)
                    guard !self.closed, !Task.isCancelled, generation == self.wireGeneration,
                          self.socket === ws, !self.localFallbackActive else { return }
                    let e = prepared.fields
                    let observed=self.wireLedger.observe(event:e,message:raw)
                    if observed.isExactReplay || observed.collision {
                        var fields:[String:Any]=["wire_generation":generation,"ws_rx_ordinal":observed.ordinal,"exact_replay":observed.isExactReplay,"id_conflict":observed.collision]
                        if let prior=observed.priorOrdinal{fields["prior_ordinal"]=prior}
                        self.recording?.event("provider_event_identity",direction:self.direction,flow:self.flowID,fields:fields)
                    }
                    // Suppress only byte-identical raw events carrying the
                    // same explicit event identifier within one socket. Real
                    // repeated words, different IDs and ID-less PCM pass.
                    if observed.isExactReplay{continue}
                    if self.engine.isLive && Wire.isNonFatalCompactionWarning(e) {
                        self.compactionDisabled=true
                        self.status="Активен · сжатие истории недоступно"
                        continue
                    }
                    if self.handleProviderTermination(e) { return }
                    if self.liveMicControl.receive(e) { continue }
                    if let captions = self.captions {
                        try captions.receive(e, flow: self)
                        continue
                    }
                    if let provider=self.engine.external{
                        for (index,event) in try provider.normalized(e,target:self.translationTarget).enumerated(){try self.consumeTranslation(event,rawOrdinal:observed.ordinal,childOrdinal:index)}
                        continue
                    }
                    if let pipeline=self.streamingCascade {try pipeline.receive(e,flow:self);continue}
                    if let cascade=self.cascade {try cascade.receive(e,flow:self);continue}
                    switch e["type"] as? String ?? "" {
                    case "session.output_audio.delta", "session.output_transcript.delta", "session.input_transcript.delta":
                        do { try self.consumeTranslation(e,rawOrdinal:observed.ordinal,childOrdinal:0,preparedAudio:prepared.audio) }
                        catch { self.providerRenderFailed(error); return }
                    case "session.delegation.created", "session.delegation.requested":
                        if !self.activateLocalFallback("Голосовая модель вышла из режима переводчика.", stage:.unexpectedDelegation){self.fail("Голосовая модель вышла из режима переводчика. Поток остановлен; вызовов инструментов нет.")};return
                    default:break
                    }
                }
            } catch {
                if let self,!Task.isCancelled,self.ownsSocket(ws,generation:generation) {
                    let failure = ProviderSessionFailure.transportFailure(error,closeCode:ws.closeCode.rawValue,diagnostic:.cloudReceive,
                        message: "Соединение с API потеряно: " + (self.engine.expansion.map{ExpansionSafety.localized($0,error:error).localizedDescription} ?? error.localizedDescription))
                    if !self.activateLocalFallback(failure.message, stage:failure.diagnostic, error:failure) {
                        self.fail(failure.message, recovery:failure.recovery, diagnostic:failure.diagnostic,error:failure)
                    }
                }
            }
        }
    }
    func ownsExpansion(_ adapter:any ExpansionAdapter)->Bool{!closed && !localFallbackActive && expansionAdapter === adapter}
    func expansionFailure(_ adapter:any ExpansionAdapter,error:Error){
        guard ownsExpansion(adapter),let provider=engine.expansion else{return}
        let message=ExpansionSafety.localized(provider,error:error).localizedDescription
        if !activateLocalFallback(message){fail(message,recovery:RecoveryReason.classify(error))}
    }
    var canSwitchLive:Bool{!closed && expectsTranslation && !localFallbackActive && capture != nil && socket != nil}
    private var preparedSocketLive: Bool {
        guard !closed, session != nil, let socket else { return false }
        return PreparedSocketHealth.usable(state: socket.state, closeCode: socket.closeCode)
    }

    // A candidate has acknowledged the application protocol but its receiver
    // is deliberately not running until ownership transfers. In that state
    // some transports do not deliver pong callbacks within a short timeout.
    // Never equate a missing pong with a confirmed socket close.
    func probePreparedConnection() async throws {
        // Keep the last successful probe usable while a refresh is in flight.
        // The hotkey can claim that socket without waiting for a redundant ping.
        candidateProbeResult=nil
        guard preparedAcceptedAt != nil,preparedSocketLive,let socket else{
            candidateProbeAt=nil
            candidateProbeResult = .closed
            throw CallError("Новая модель закрыла WebSocket до переключения.")
        }
        let pong=AsyncStream<Bool>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let timeout=Task{
            try? await Task.sleep(for:.milliseconds(650))
            if !Task.isCancelled{pong.continuation.finish()}
        }
        defer{timeout.cancel();pong.continuation.finish()}
        socket.sendPing{error in
            pong.continuation.yield(error == nil);pong.continuation.finish()
        }
        var iterator=pong.stream.makeAsyncIterator()
        let answered=await iterator.next()
        try Task.checkCancellation()
        guard self.socket === socket,preparedSocketLive else{
            candidateProbeAt=nil
            candidateProbeResult = .closed
            throw CallError("WebSocket новой модели закрыт.")
        }
        candidateProbeResult = answered == true ? .pong : answered == false ? .callbackError : .timeout
        guard candidateProbeResult?.acceptsLiveTransport == true else{
            candidateProbeAt=nil
            throw CallError("Ошибка контрольного ping новой модели.")
        }
        candidateProbeAt=ProcessInfo.processInfo.systemUptime
    }
    // If a prepared connection really failed (or became stale), a single new
    // protocol handshake immediately before cutover has the same readiness
    // proof as normal startup. No queued speech or user audio is duplicated.
    func resetPreparedTransport(){
        guard !closed,!expectsTranslation,capture==nil else{return}
        socket?.cancel(with:.goingAway,reason:nil);socket=nil
        session?.invalidateAndCancel();session=nil
        cascade?.stop();cascade=nil;streamingCascade?.stop();streamingCascade=nil;expansionAdapter?.stop();expansionAdapter=nil
        preparedAcceptedAt=nil;candidateProbeAt=nil;candidateProbeResult=nil
        stats=FlowStats()
    }
    func acceptFreshPreparedConnection()throws{
        guard preparedSocketLive,preparedAcceptedAt != nil,preparedAge<PreparedSocketHealth.freshHandshakeSeconds else{
            throw CallError("Повторное подключение новой модели не готово.")
        }
        candidateProbeAt=ProcessInfo.processInfo.systemUptime
    }
    var expiredIdleAudio: Bool { PreparedSocketHealth.hasUnreadBacklog(continuousOutput: engine.isLive, age: preparedAge) }
    var candidateReady: Bool {
        guard preparedSocketLive, let candidateProbeAt else { return false }
        return ProcessInfo.processInfo.systemUptime - candidateProbeAt <= 3
    }

    // Reuse capture and playback. A blank candidate never sees original
    // audio; an epoch change excludes queued samples from before the tap.
    private var fastSimulation:Bool{!rendersAudio && collectsAudio && capture is FakeCapture && playback==nil}
    private func fastSwitchPlayback(to policy:PlaybackPolicy,preserveScheduled:Bool=false)->Bool{
        fastSimulation || playback?.switchQuickRoute(to:policy,preserveScheduled:preserveScheduled)==true
    }
    func beginFastPending(engine selected: VoiceEngine? = nil, held: Bool = false)->Bool{
        guard !closed,fastRoute == .original,phase == .live,let gate=fastGate else{return false}
        // A second turn must preserve the last samples already scheduled from the
        // local voice. The previous route switch reset the player on every press.
        let policy: PlaybackPolicy = (selected ?? engine) == .translate ? .fast : .accuracy
        guard fastSimulation || playback?.prepareModelSwitch(to:policy,preserveQueued:true) == true else{return false}
        startPendingTurn(epoch:gate.transition(to:.pending),held:held,prefix:Data())
        return true
    }

    func advanceQueuedTurn(engine selected: VoiceEngine) -> Bool {
        guard !closed, let gate=fastGate, gate.hasQueuedTurns else { return false }
        let policy: PlaybackPolicy = selected == .translate ? .fast : .accuracy
        guard fastSimulation || playback?.prepareModelSwitch(to:policy,preserveQueued:true) == true else { return false }
        let finishedEpoch = gate.currentEpoch
        guard let turn = gate.promoteQueuedHold() else { return false }
        detachFastTranslation()
        fastCloudFailure=nil; fastTranslateClosing=false; fastTranslateClosed=false
        fastReleaseSentAt=nil
        originalPlayout.release(through:finishedEpoch)
        startPendingTurn(epoch:turn.epoch,held:turn.held,prefix:turn.prefix)
        return true
    }

    /// Promote an open temporary turn without moving its sample boundary.
    func latchFastTranslation() -> Bool {
        guard !closed, let gate = fastGate else { return false }
        if gate.latchQueuedHold() { return true }
        guard (fastRoute == .pending || fastRoute == .translation), !gate.turnSealed,
              fastCloudFailure == nil else { return false }
        fastTurnHeld = false
        return true
    }

    private func startPendingTurn(epoch:UInt64, held:Bool, prefix:Data) {
        fastTurnHeld = held
        fastTurnHasSamples = prefix.contains { $0 != 0 }
        sawReleaseClock = false
        stats.diagnosticFailure=nil;stats.failureRoute=nil;stats.transportErrorCode=nil
        fastTapAt=ProcessInfo.processInfo.systemUptime;fastDrainAt=nil;fastLastVoiceAt=nil
        fastBuffer.begin(epoch:epoch);frameBuffer.reset()
        if !prefix.isEmpty { frameBuffer.append(prefix) }
        firstInputVoice=nil;firstVoice=nil;firstText=nil;spokenBeforeInput=false
        stats.firstVoiceLatency=nil;stats.firstTextLatency=nil;stats.firstRenderLatency=nil
        status="Запоминаю фразу · подключаю перевод"
        recording?.event("fast_talk_tap",direction:direction,flow:flowID,fields:["epoch":epoch])
    }
    func adoptFastPrepared(_ next:Flow)->Bool{
        guard !closed,fastCloudFailure == nil,fastRoute == .pending,let gate=fastGate,
              !next.expiredIdleAudio,next.candidateReady,let ws=next.socket,capture != nil,(playback != nil || fastSimulation) else{return false}
        let elapsed=ProcessInfo.processInfo.systemUptime-(fastTapAt ?? ProcessInfo.processInfo.systemUptime)
        let buffered=fastBuffer.take(epoch:gate.currentEpoch)
        wireGeneration+=1;wireLedger=ProviderEventLedger();inputOrdinal=0;outputOrdinal=0
        engine=next.engine;translationTarget=next.translationTarget;socket=ws;session=next.session
        cascade=next.cascade;streamingCascade=next.streamingCascade;expansionAdapter=next.expansionAdapter
        let connected=next.stats.connectionSeconds
        next.socket=nil;next.session=nil;next.cascade=nil;next.streamingCascade=nil;next.expansionAdapter=nil;next.close()
        for data in buffered{frameBuffer.append(data)}
        expectsTranslation=true;localFallbackActive=false;inputEnabled=true;allowOriginalFallback=false
        watchdog=OutputWatchdog();switchReadiness=SwitchReadiness();lastProviderAudioAt=ProcessInfo.processInfo.systemUptime
        compactionDisabled=next.compactionDisabled;stats.connectionSeconds=connected
        gate.transition(to:.translation)
        phase = .live;status="Перевод активен · говори"
        recording?.event("fast_talk_ready",direction:direction,flow:flowID,fields:["tap_to_route_ms":elapsed*1000,"buffered_pcm_ms":Double(buffered.reduce(0,{$0+$1.count}))/48])
        cascade?.start(flow:self);streamingCascade?.start(flow:self);expansionAdapter?.start(flow:self)
        startReceiver(ws);startPingMeasurements(ws)
        if gate.turnSealed { _ = beginFastDrain() }
        return true
    }
    func beginFastDrain()->Bool{
        guard !closed,fastRoute == .translation,let gate=fastGate,phase == .live || phase == .waiting else{return false}
        gate.transition(to:.draining);fastDrainAt=ProcessInfo.processInfo.systemUptime;fastReleaseSentAt=nil
        status="Можно говорить · оригинал прозвучит после перевода"
        recording?.event("fast_talk_release",direction:direction,flow:flowID,fields:[:])
        return true
    }
    func checkFastPendingDeadline(now:Double){
        let timeout = FastTalkBuffer.connectionDeadline
        if fastCloudFailure == nil,fastRoute == .pending,let start=fastTapAt,now-start>=timeout{
            let reason = "Истекло время подключения быстрого перевода."
            noteFailure(.fastConnectionTimeout)
            if !recoverFastCloudFailure(reason) { fail(reason,diagnostic:.fastConnectionTimeout) }
        }
    }
    func fastDrainDisposition(now:Double)->(ready:Bool,expired:Bool){
        guard fastRoute == .draining,let start=fastDrainAt else{return(false,false)}
        let elapsed=now-start
        if sealedEmptyTurn { return (true, false) }
        if let cascade {
            return (fastReleaseSentAt != nil && cascade.turn.finished && !pendingVoice,
                    elapsed >= 60 && !pendingVoice)
        }
        if engine == .translate {
            let quiet = now - (fastLastVoiceAt ?? start)
            return (fastTranslateClosed && !pendingVoice,
                    !fastTranslateClosed && FastTalkDrainPolicy.expired(elapsed:elapsed, quiet:quiet))
        }
        // The single sender observes every admitted packet in epoch order,
        // including a late callback straddling release. Only a completed
        // post-release write proves that all earlier PCM crossed the wire.
        let quiet=now-(fastLastVoiceAt ?? start)
        let quietAfterSend=fastReleaseSentAt.map { min(quiet,now-$0) }
        let ready=quietAfterSend.map {
            FastTalkDrainPolicy.canFinish(elapsed:elapsed,quiet:$0,pendingVoice:pendingVoice,receivedAudio:fastLastVoiceAt != nil)
        } ?? false
        return (ready,FastTalkDrainPolicy.expired(elapsed:elapsed,quiet:quietAfterSend ?? quiet))
    }
    // Called after drain (or explicit third tap). Epoch and wire generation
    // invalidate delayed capture/receive callbacks before the original reopens.
    func returnFastOriginal(preserveScheduled:Bool=false)->Bool{
        guard !closed,let gate=fastGate,gate.currentRoute != .original, !gate.hasQueuedTurns,
              fastSwitchPlayback(to:.passthrough,preserveScheduled:preserveScheduled) else{return false}
        let originalEpoch=gate.transition(to:.original)
        originalPlayout.release(through:originalEpoch)
        finishFastOriginalCutover()
        return true
    }
    func interruptWithOriginal() -> Bool {
        guard !closed, let gate=fastGate, gate.currentRoute != .closed,
              phase == .live || phase == .waiting else { return false }
        originalPlayout.cut(to:gate.interruptWithOriginal())
        guard fastSimulation || playback?.interruptWithOriginal() == true else { return false }
        finishFastOriginalCutover()
        recording?.event("outgoing_original_interrupt",direction:direction,flow:flowID)
        return true
    }
    private func detachFastTranslation() {
        wireGeneration+=1;wireLedger=ProviderEventLedger()
        expectsTranslation=false;localFallbackActive=false;inputEnabled=true
        receiver?.cancel();receiver=nil;pingLoop?.cancel();pingLoop=nil;heartbeat.stop()
        cascade?.stop();cascade=nil;streamingCascade?.stop();streamingCascade=nil;expansionAdapter?.stop();expansionAdapter=nil
        socket?.cancel(with:.goingAway,reason:nil);socket=nil;session?.invalidateAndCancel();session=nil
    }
    private func finishFastOriginalCutover() {
        detachFastTranslation()
        fastCloudFailure=nil;fastTurnHeld=false
        fastTranslateClosing=false;fastTranslateClosed=false
        fastTurnHasSamples=nil; sawReleaseClock=false
        fastBuffer.reset();frameBuffer.reset();fastTapAt=nil;fastDrainAt=nil;fastLastVoiceAt=nil;fastReleaseSentAt=nil
        stats.lastFrame = Date()
        phase = .live;status="Мой голос · локально"
        recording?.event("fast_talk_original",direction:direction,flow:flowID,fields:[:])
    }
    func usePreparedConnection(_ next:Flow,boundary:SwitchBoundary = .drained)->Bool{
        guard canSwitchLive, next.candidateReady, let nextSocket=next.socket else{return false}
        if boundary == .drained && !switchBoundaryReady{return false}
        if let playback,!playback.prepareModelSwitch(to:next.engine == .translate ? .fast:.accuracy,preserveQueued:boundary.preservesQueue){return false}
        recording?.event("flow_ended",direction:direction,flow:flowID,fields:["phase":"model_switch","boundary":boundary.rawValue])
        wireGeneration+=1
        wireLedger=ProviderEventLedger();inputOrdinal=0;outputOrdinal=0
        receiver?.cancel();receiver=nil;pingLoop?.cancel();pingLoop=nil;heartbeat.stop()
        cascade?.stop();streamingCascade?.stop();expansionAdapter?.stop()
        socket?.cancel(with:.goingAway,reason:nil);session?.invalidateAndCancel()
        engine=next.engine;translationTarget=next.translationTarget
        socket=nextSocket;session=next.session;cascade=next.cascade;streamingCascade=next.streamingCascade;expansionAdapter=next.expansionAdapter
        next.socket=nil;next.session=nil;next.cascade=nil;next.streamingCascade=nil;next.expansionAdapter=nil;next.close()
        flowID=UUID().uuidString
        let connected=next.stats.connectionSeconds
        stats=FlowStats();stats.connectionSeconds=connected
        firstInputVoice=nil;firstVoice=nil;firstText=nil;spokenBeforeInput=false
        // Unsent raw capture remainder belongs to the new stream now; it
        // can be reframed without dropping a partial spoken packet.
        watchdog=OutputWatchdog();captureAges=LatencyWindow();sendTimes=LatencyWindow()
        lastProviderAudioAt=ProcessInfo.processInfo.systemUptime
        switchReadiness=SwitchReadiness();compactionDisabled=next.compactionDisabled
        phase = .waiting;status="Новая модель · готова к речи";startedAt=Date()
        recording?.event("flow_started",direction:direction,flow:flowID,fields:["model":engine.model,"variant":engine.benchmarkID,"hot_switch":true])
        cascade?.start(flow:self);streamingCascade?.start(flow:self);expansionAdapter?.start(flow:self)
        startReceiver(nextSocket);startPingMeasurements(nextSocket)
        return true
    }
    private func ownsSocket(_ ws: URLSessionWebSocketTask, generation: Int) -> Bool {
        !closed && !localFallbackActive && socket === ws && wireGeneration == generation
    }
    var recoveryHealth: WebSocketHealthSample? {
        guard !closed, !localFallbackActive, expectsTranslation else { return nil }
        return heartbeat.health
    }
    // Also used by offline tests: this is the same termination path as receive().
    @discardableResult func handleProviderTermination(_ event: [String: Any]) -> Bool {
        guard !closed else { return true }
        if event["type"] as? String == "session.closed", fastTranslateClosing && fastDraining {
            fastTranslateClosed = true
            heartbeat.stop(); pingLoop?.cancel(); pingLoop = nil
            return true
        }
        guard let failure = ProviderSessionFailure.event(event, engine:engine) else { return false }
        if !activateLocalFallback(failure.message, stage:failure.diagnostic, error:failure) {
            fail(failure.message, recovery:failure.recovery, diagnostic:failure.diagnostic,error:failure)
        }
        return true
    }
    // Pings measure RTT and detect silent half-open connections. Incoming
    // traffic is equally strong liveness evidence when pong completion is late.
    private func startPingMeasurements(_ ws: URLSessionWebSocketTask) {
        pingLoop?.cancel()
        let generation = wireGeneration
        let connection = heartbeat.begin(now:ProcessInfo.processInfo.systemUptime)
        pingLoop = Task { [weak self, weak ws] in
            while !Task.isCancelled {
                guard let self, let ws, self.ownsSocket(ws,generation:generation) else { return }
                self.measurePing(ws, generation:generation, connection:connection)
                do { try await Task.sleep(for:.seconds(5)) } catch { return }
            }
        }
    }
    static let deadSocketSeconds = WebSocketHeartbeat.deadSeconds
    private func measurePing(_ ws: URLSessionWebSocketTask, generation: Int, connection: UUID) {
        switch heartbeat.poll(connection:connection, now:ProcessInfo.processInfo.systemUptime) {
        case .idle: return
        case .dead:
            fail("Нет ответа от API \(Int(Self.deadSocketSeconds)) с.",recovery:.transientNetwork,diagnostic:.cloudReceive)
        case .slow(let seconds):
            stats.telemetry.notePingFailure()
            recording?.event("network_ping_timeout",direction:direction,flow:flowID,fields:["timeout_ms":seconds*1000])
        case .ping(let id):
            ws.sendPing { [weak self, weak ws] error in
                Task { @MainActor [weak self, weak ws] in
                    guard let self, let ws, self.ownsSocket(ws,generation:generation) else { return }
                    switch self.heartbeat.completed(connection:connection, ping:id, succeeded:error == nil, now:ProcessInfo.processInfo.systemUptime) {
                    case .ignored: break
                    case .failed:
                        self.stats.telemetry.notePingFailure()
                        self.recording?.event("network_ping_error",direction:self.direction,flow:self.flowID)
                    case .pong(let seconds, let late):
                        if !late { self.stats.telemetry.noteRTT(seconds) }
                        self.recording?.event("network_ping",direction:self.direction,flow:self.flowID,fields:["rtt_ms":seconds*1000,"late":late])
                    }
                }
            }
        }
    }
    // Prepare the new player before altering the process tap. If either step
    // fails, the old presentation remains usable.
    func applyIncomingPresentation(_ mode:ListeningMode, speaker:Device?, volume:Float,
                                   setMute:(Bool) throws -> Void) throws {
        var next = playback
        if mode.playsAudio && next == nil {
            guard let speaker, speaker.speaker else { throw CallError("Выбери доступный аудиовыход.") }
            let player = AudioPlayback(outputDevice:speaker.id,policy:engine == .translate ? .fast : .accuracy)
            player.volume = volume
            do { try player.prepare() } catch { player.stop(); throw error }
            next = player
        }
        do {
            if mode.mutesOriginal != mutedOriginal { try setMute(mode.mutesOriginal) }
        } catch {
            if next !== playback { next?.stop() }
            throw error
        }
        if !mode.playsAudio { playback?.stop(); next = nil }
        playback = next
        device = mode.playsAudio ? speaker : nil
        mutedOriginal = mode.mutesOriginal
        rendersAudio = mode.playsAudio
        watchdog = OutputWatchdog()
        bindRenderCallbacks()
    }

    private func bindRenderCallbacks(){
        playback?.recordingCompletion = { [weak self] provenance, samples in
            guard let self, let writer = self.recording else { return nil }
            let pcm = AudioCodec.encode(samples)
            return { [weak self, weak writer] completedAt in
                guard let self, let writer, self.recording === writer else { return }
                writer.event("translation_played", direction: self.direction, flow: provenance.flowID,
                             fields: ["output_ordinal": provenance.outputOrdinal ?? 0, "playback_callback_uptime_s": completedAt],
                             track: self.direction.translated, pcm: pcm)
            }
        }
        playback?.onPlayed = { [weak self] _, _ in
            guard let self, self.originalPlayout.bufferedSeconds > 0 else { return }
            self.originalRenderWake?.add(data: 1)
        }
        playback?.onPlaybackAudit = {[weak self] provenance,delay,duration,bufferID in
            guard let self else{return}
            var fields:[String:Any]=["playback_completion_ms":delay,"duration_ms":duration,"render_kind":provenance.kind.rawValue,"wire_generation":provenance.wireGeneration,"buffer_id":bufferID]
            if let ordinal=provenance.outputOrdinal{fields["output_ordinal"]=ordinal}
            self.recording?.event("playback_completion",direction:self.direction,flow:provenance.flowID,fields:fields)
        }
        playback?.onRenderedVoice = {[weak self] level, provenance in
            guard let self,!self.closed else{return}
            self.stats.lastOutput=Date();self.stats.outputLevel=level;self.stats.renderedVoice=true
            if self.expectsTranslation && !self.localFallbackActive, provenance?.kind == .provider,
               provenance?.wireGeneration == self.wireGeneration, self.stats.firstRenderLatency==nil,let onset=self.firstInputVoice{
                self.stats.firstRenderLatency=max(0,ProcessInfo.processInfo.systemUptime-onset)
                self.recording?.event("first_render",direction:self.direction,flow:self.flowID,fields:["first_render_ms":(self.stats.firstRenderLatency ?? 0)*1000])
            }
        }
    }
    // Switch only between empty render queues. An armed tap and its cloud
    // session can keep carrying the conversation while the output changes.
    func rebindIncoming(to destination: Device, volume: Float, waitingForMic: Bool) -> Bool {
        guard !closed, direction == .incoming, destination.speaker, let oldPlayer = playback,
              RouteSelection.canRebindIncoming(phase: phase, queuedSeconds: oldPlayer.queuedSeconds, waitingForMic: waitingForMic) else { return false }
        let replacement = AudioPlayback(outputDevice: destination.id, policy: engine == .translate ? .fast : .accuracy)
        replacement.volume = volume
        do { try replacement.prepare() }
        catch { replacement.stop(); return false }
        oldPlayer.stop()
        device = destination
        playback = replacement
        bindRenderCallbacks()
        return true
    }

    // Local passthrough/drain has no network socket or API billing. A muted
    // incoming tap is drained here only to keep the intentional mute alive.
    func startLocal(_ packets:AsyncStream<CapturedPCM>,passthrough:Bool){
        guard !closed else{return}
        phase = .waiting;status=passthrough ? "Мой голос · локально" : "Входящий звук заглушён";startedAt=Date()
        bindRenderCallbacks()
        if fastGate != nil && passthrough {startOriginalRenderer();startPump(packets);return}
        sender=Task{[weak self] in
            do {
                for await packet in packets{
                    guard let self,!self.closed,!Task.isCancelled else{return}
                    let age=CaptureQueuePolicy.age(packet,now:ProcessInfo.processInfo.systemUptime)
                    self.stats.captureQueueAge=age;self.stats.captureQueuePeak=max(self.stats.captureQueuePeak,age);self.captureAges.observe(age)
                    if CaptureQueuePolicy.stale(age:age,cloud:false){self.captureOverflow();return}
                    let data=packet.data
                    self.stats.lastFrame=Date();self.stats.inputLevel=packet.analysis.level
                    self.stats.telemetry.noteInput(analysis:packet.analysis,enqueuedAt:packet.enqueuedAt)
                    if passthrough{
                        guard let playback=self.playback else{throw CallError("Локальный аудиовыход недоступен.")}
                        try playback.play(data,provenance:RenderProvenance(flowID:self.flowID,wireGeneration:self.wireGeneration,kind:.local));self.stats.queue=playback.queuedSeconds
                        self.recording?.event("local_passthrough",direction:self.direction,flow:self.flowID,fields:[:])
                    }
                    self.phase = .live
                }
                if let self,!self.closed,!Task.isCancelled{self.fail("Локальный захват аудио завершился.",diagnostic:.captureEnded)}
            }catch{if let self,!self.closed,!Task.isCancelled{self.originalRenderFailed(error)}}
        }
    }
    // In text-only mode audio from the translation API is deliberately discarded,
    // not played at zero volume. No playback device needs to be opened.
    func consumeTranslation(_ event:[String:Any],rawOrdinal:Int?=nil,childOrdinal:Int?=nil,preparedAudio:PreparedOutputPCM?=nil) throws {
        func withWire(_ base:[String:Any])->[String:Any]{
            var fields=base;fields["wire_generation"]=wireGeneration
            if let rawOrdinal{fields["ws_rx_ordinal"]=rawOrdinal}
            if let childOrdinal{fields["normalized_child"]=childOrdinal}
            return fields
        }
        guard !closed, !localFallbackActive, fastCloudFailure == nil else{return}
        switch event["type"] as? String ?? "" {
        case "session.output_audio.delta":
            guard let pcm = preparedAudio ?? PreparedOutputPCM(event) else { return }
            let bytes = pcm.bytes
            outputOrdinal+=1
            stats.received += Double(bytes.count)/48_000
            lastProviderAudioAt=ProcessInfo.processInfo.systemUptime
            if collectsAudio && collectedAudio.count<48_000*90{collectedAudio.append(bytes)}
            let decoded=pcm.samples
            // The tap starts streaming new input immediately. At the first
            // audible reply, put any remaining *earlier released* original on
            // the very same native FIFO before the translated buffer. The
            // current turn's post-release microphone audio stays sealed.
            if fastGate != nil, (fastRoute == .translation || fastRoute == .draining),
               pcm.analysis.peak > 0 {
                while let earlier = originalPlayout.take(maxBytes:24_000) {
                    try forwardFreshOriginal(CapturedPCM(data:earlier.pcm),age:0,ordered:earlier.ordered)
                }
            }
            let level=pcm.analysis.level
            var fields=withWire(["voice_level":level,"queue_ms":(playback?.queuedSeconds ?? 0)*1000,"output_ordinal":outputOrdinal])
            if let elapsed=event["elapsed_ms"] as? NSNumber{fields["server_elapsed_ms"]=elapsed}
            if let start=event["start_ms"] as? NSNumber{fields["server_start_ms"]=start}
            recording?.event("output_received",direction:direction,flow:flowID,fields:fields)
            // A non-silent PCM response proves provider progress, not audible
            // playback. The selected device's queue and callbacks remain
            // independently monitored.
            if level>0.18 {
                stats.providerVoicedSeconds += Double(bytes.count)/48_000
                if fastGate != nil {fastLastVoiceAt=ProcessInfo.processInfo.systemUptime}
                if rendersAudio || collectsAudio {
                    switchReadiness.audio(at:ProcessInfo.processInfo.systemUptime)
                    watchdog.output()
                    if phase == .live && status.hasPrefix("Ждём голосовой перевод"){status=compactionDisabled ? "Активен · сжатие истории недоступно" : "Активен"}
                }
                if firstVoice==nil {
                    firstVoice=ProcessInfo.processInfo.systemUptime
                    if let start=firstInputVoice{stats.firstVoiceLatency=max(0,firstVoice!-start)}
                    else{spokenBeforeInput=true}
                }
            }
            if rendersAudio {
                guard let player=playback else{throw CallError("Аудиовыход не готов.")}
                try player.play(decoded,provenance:RenderProvenance(flowID:flowID,wireGeneration:wireGeneration,kind:.provider,outputOrdinal:outputOrdinal))
                // API PCM receipt is not proof of headset playback.
                stats.dropped=player.droppedBuffers;stats.queue=player.queuedSeconds;stats.compactedSilence=player.compactedSilenceSeconds
            }
        case "session.output_transcript.delta":
            if let delta=event["delta"] as? String,!delta.isEmpty {
                if !delta.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    switchReadiness.text(at:ProcessInfo.processInfo.systemUptime)
                }
                stats.text=String((stats.text+delta).suffix(12_000));onText?(true,delta)
                var fields=withWire(["text":delta])
                for key in ["elapsed_ms","start_ms","end_ms"]{if let n=event[key] as? NSNumber{fields[key]=n}}
                recording?.event("translation_text",direction:direction,flow:flowID,fields:fields)
                if firstText==nil {
                    firstText=ProcessInfo.processInfo.systemUptime
                    if let start=firstInputVoice{stats.firstTextLatency=max(0,firstText!-start)}
                }
                if !rendersAudio {
                    stats.lastOutput=Date();watchdog.output()
                    if phase == .live && status.hasPrefix("Ждём текст перевода"){status=compactionDisabled ? "Активен · сжатие истории недоступно" : "Активен"}
                }
            }
        case "session.input_transcript.delta":
            if let delta=event["delta"] as? String{
                stats.originalText=String((stats.originalText+delta).suffix(12_000));onText?(false,delta)
                var fields=withWire(["text":delta])
                for key in ["elapsed_ms","start_ms","end_ms"]{if let n=event[key] as? NSNumber{fields[key]=n}}
                recording?.event("source_text",direction:direction,flow:flowID,fields:fields)
            }
        default:break
        }
    }
    static func level(_ data:Data)->Double {PCMAnalysis(data).level}
    static func level(_ samples:[Float])->Double {
        guard !samples.isEmpty else{return 0}
        let rms=sqrt(Double(samples.reduce(Float(0)){$0+$1*$1})/Double(samples.count))
        return min(1,max(0,(20*log10(max(rms,0.00001))+55)/55))
    }
    func noteCascadeEvent(_ event:String,fields:[String:Any]){
        if engine == .streamingCascadeWS {
            switchReadiness.cascade(event,fields:fields,needsVoice:rendersAudio || collectsAudio)
        }
        stats.cascadeTelemetry.note(event:event,fields:fields)
        recording?.event(event,direction:direction,flow:flowID,fields:fields)
    }
    private func noteFailure(_ stage: DiagnosticFailure, error: Error? = nil) {
        stats.diagnosticFailure = stage
        stats.failureRoute = fastRoute
        let transport = ((error as? ProviderSessionFailure)?.underlyingError ?? error) as NSError?
        stats.transportErrorCode = transport?.domain == NSURLErrorDomain ? transport?.code : nil
    }
    func originalPlayoutOverflow() {
        fail("Очередь живого голоса переполнилась. Проверьте виртуальный микрофон и повторите фразу.", recovery: .captureBacklog, diagnostic: .originalFIFOOverflow)
    }
    func providerRenderFailed(_ error: Error) {
        let reason = error.localizedDescription
        if direction == .outgoing, isHeldFastTurn || fastGate?.turnSealed == true {
            noteFailure(.providerRender,error:error)
            if recoverFastCloudFailure(reason,transportError:error) { return }
        }
        fail(reason,recovery:RecoveryReason.classify(error),diagnostic:.providerRender)
    }
    func originalRenderFailed(_ error: Error) {
        fail(error.localizedDescription, recovery: RecoveryReason.classify(error), diagnostic: .originalRender)
    }
    func captureOverflow(){
        let reason="Очередь захвата перевода отстала."
        noteFailure(.captureBacklog)
        if !recoverFastCloudFailure(reason){fail(reason+" Повторите фразу.",recovery:.captureBacklog,diagnostic:.captureBacklog)}
    }
    func failure(_ text:String, diagnostic: DiagnosticFailure = .other) {fail(text, diagnostic: diagnostic)}
    func failure(_ error:Error, diagnostic: DiagnosticFailure = .other){fail(error.localizedDescription,recovery:handshakeTimedOut ? .transientNetwork:RecoveryReason.classify(error),diagnostic:(error as? ProviderSessionFailure)?.diagnostic ?? diagnostic,error:error)}
    private func fail(_ text:String,recovery:RecoveryReason = .none, diagnostic: DiagnosticFailure = .other,error:Error? = nil){
        guard !closed else{return}
        if diagnostic != .other || stats.diagnosticFailure == nil { noteFailure(diagnostic,error:error) }
        recoveryReason=recovery
        phase = .failed;status=text
        // Release the process tap before notifying UI or terminating WS.
        closeResources()
        onFailure?(text)
    }
    func close(_ reason:String="Остановлен",phase:Phase = .idle){
        guard !closed else{return}
        self.phase=phase;status=reason
        closeResources()
    }
    private func closeResources(){
        liveMicControl.close()
        if let wireSendStartedAt {
            stats.pendingSendSeconds=max(0,ProcessInfo.processInfo.systemUptime-wireSendStartedAt)
        }
        captions?.stop();captions=nil
        closed=true;cascade?.stop();cascade=nil;streamingCascade?.stop();streamingCascade=nil;expansionAdapter?.stop();expansionAdapter=nil
        recording?.event("flow_ended",direction:direction,flow:flowID,fields:["phase":String(describing:phase)])
        recording=nil;onText=nil;onCaptionDraft=nil;onLocalFallback=nil
        originalRenderWake?.cancel();originalRenderWake=nil
        originalRenderBackup?.cancel();originalRenderBackup=nil
        stats.originalFIFO=originalPlayout.close()
        onFastCloudFailure=nil;onFastReturnAfterFailure=nil;onFastDrainReady=nil
        fastGate?.transition(to:.closed);fastBuffer.reset();fastGate=nil
        captureGate?.setOpen(false);captureGate=nil;capture?.stop();capture=nil
        if let playback {
            stats.queue=playback.queuedSeconds;stats.compactedSilence=playback.compactedSilenceSeconds
            stats.playbackDrains=playback.continuity.drains;stats.playbackShortRefills=playback.continuity.shortRefills;stats.playbackMaxShortGap=playback.continuity.maxShortGap
            playback.stop()
        }
        playback=nil
        continuation?.finish();continuation=nil
        sender?.cancel();sender=nil;receiver?.cancel();receiver=nil;pingLoop?.cancel();pingLoop=nil;heartbeat.stop()
        socket?.cancel(with:.goingAway,reason:nil);socket=nil
        session?.invalidateAndCancel();session=nil
    }
    var isClosed:Bool {closed}
    func captionTranslationFailed(_ error: Error) {
        fail("OpenAI не перевёл текст субтитров: " + error.localizedDescription, recovery: RecoveryReason.classify(error))
    }
    private func captionDisplayText(translated: Bool) -> String {
        let final = translated ? stats.text : stats.originalText
        guard let captions else { return final }
        let draft = translated ? captions.draftTranslation : captions.draftSource
        if draft.isEmpty { return final }
        return String((final + (final.isEmpty ? "" : "\n") + draft).suffix(12_000))
    }
    func publishCaptionDraft(translated: Bool) {
        onCaptionDraft?(translated, captionDisplayText(translated: translated))
    }
    func noteCaptionProgress() {
        publishCaptionDraft(translated: true)
        stats.lastOutput = Date()
        watchdog.output()
        if firstText == nil {
            firstText = ProcessInfo.processInfo.systemUptime
            if let start = firstInputVoice { stats.firstTextLatency = max(0, firstText! - start) }
        }
    }
    func snapshot()->FlowStats {
        var v=stats
        if !closed { v.originalFIFO=originalPlayout.snapshotDepth() }
        if !closed, let wireSendStartedAt {
            v.pendingSendSeconds=max(0,ProcessInfo.processInfo.systemUptime-wireSendStartedAt)
        }
        if captions != nil {
            v.originalText = captionDisplayText(translated: false)
            v.text = captionDisplayText(translated: true)
        }
        v.captureQueueP95=captureAges.p95;v.sendP95=sendTimes.p95
        v.providerAudioGap=lastProviderAudioAt.map{max(0,ProcessInfo.processInfo.systemUptime-$0)} ?? 0
        if let playback{v.queue=playback.queuedSeconds;v.compactedSilence=playback.compactedSilenceSeconds;v.playbackDrains=playback.continuity.drains;v.playbackShortRefills=playback.continuity.shortRefills;v.playbackMaxShortGap=playback.continuity.maxShortGap}
        if let t=v.lastFrame,Date().timeIntervalSince(t)>0.8{v.inputLevel=0}
        if let t=v.lastOutput,Date().timeIntervalSince(t)>0.8{v.outputLevel=0}
        return v
    }
    func checkHealth(now:Date){
        guard !closed,phase == .live || phase == .waiting else{return}
        if playback?.isPlaybackStalled == true{fail("Очередь аудиовыхода зависла. Пробуем переподключить выбранный выход.",recovery:.audioConfiguration,diagnostic:.playbackStalled);return}
        let routeAlive=device.map{HAL.alive($0.id) && playback?.verifyRoute()==true} ?? true
        if !routeAlive,playback?.lastVerificationInterruption==true{
            fail("Конфигурация аудиовыхода изменилась.",recovery:.audioConfiguration,diagnostic:.audioConfiguration);return
        }
        // A blocked send also stops the serial consumer updating lastFrame.
        // Recover the transport before misdiagnosing a disconnected microphone.
        if routeAlive, direction == .outgoing, expectsTranslation, let send = wireSendStartedAt,
           ProcessInfo.processInfo.systemUptime - send >= 4 {
            let reason = "Соединение задержало отправку голоса."
            if !activateLocalFallback(reason, stage: .cloudSend, error: URLError(.timedOut)) {
                fail(reason, recovery: .transientNetwork, diagnostic: .cloudSend)
            }
            return
        }
        let elapsed=now.timeIntervalSince(stats.lastFrame ?? startedAt)
        if let issue=HealthPolicy.issue(phase:phase,elapsed:elapsed,routeAlive:routeAlive,mutedOriginal:false,untranslatedSpeech:0){fail(issue,diagnostic:routeAlive ? .missingFrames : .routeUnavailable);return}
        let uptime=ProcessInfo.processInfo.systemUptime
        let continuousVoice = (engine.isLive || engine == .translate) && rendersAudio
        let audioGap = lastProviderAudioAt.map { max(0, uptime - $0) } ?? 0
        let textGap = switchReadiness.lastTextAt.map { max(0, uptime - $0) }
        if expectsTranslation && !fastDraining && !liveMicControl.muted && ProviderProgressPolicy.mayRetry(
            expired:watchdog.expired(now:uptime), continuousPCM:continuousVoice, wireGap:audioGap,
            pendingVoice:pendingVoice, translatedTextGap:textGap) {
            if !activateLocalFallback("Модель перестала присылать аудиопакеты.", stage:.providerStalled){fail("Модель перестала присылать аудиопакеты при активном захвате.",recovery:.providerStall)}
            return
        }
        // Energy estimates cannot distinguish speech from echo/room noise.
        // A model lag is advisory while wire progress remains healthy.
        if expectsTranslation && !fastDraining && !liveMicControl.muted && watchdog.delayed(now:uptime){
            status=(rendersAudio || collectsAudio ? "Ждём голосовой перевод" : "Ждём текст перевода")+" · соединение активно"
        }

    }
}
