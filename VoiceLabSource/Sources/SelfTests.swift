import Foundation
import CoreAudio
import CoreMedia
import CoreGraphics
import Synchronization
@MainActor final class FakeCapture:Capture {
    private(set) var stopCount=0
    func stop(){stopCount+=1}
}
enum SelfTests {
    static func assert(_ value:Bool,_ label:String){guard value else{FileHandle.standardError.write(Data("FAIL: \(label)\n".utf8));exit(1)};print("PASS: \(label)")}
    @MainActor static func run(){
        FirstLaunchTests.run()
        ElevenVoiceTests.run()
        SourceBornMotionTests.run()
        HiddenOrbSourceMotionTests.run()
        VirtualMicrophoneTests.run()
        CallAudioRoutingTests.run()
        WebSocketRecoveryTests.run()
        LanguageCycleTests.run()
        TranslationReloadTests.run()
        CommandHoldGestureTests.run()
        HiddenOrbTests.run()
        let monologueBytes = (try? FastTalkSmoke.monologuePCM().count) ?? 0
        assert(monologueBytes > 70 * 48_000, "bundled Russian monologue contains over seventy seconds of PCM")
        let brandRect = CGRect(x: 0, y: 0, width: 120, height: 100)
        let brand = OrbitMark.geometry(in: brandRect)
        let brandBounds = brand.boundingBoxOfPath
        assert(brandRect.contains(brandBounds), "Orbit: contours fit their canvas")
        assert(abs(brandBounds.midX - 60) < 1 && abs(brandBounds.midY - 50) < 1,
               "Orbit: opposite voices are optically centered")
        assert(!brand.contains(CGPoint(x: 60, y: 50)), "Orbit: shared center stays open")
        assert(OrbitMark.contour(0).contains(CGPoint(x: 30, y: 25)) &&
               OrbitMark.contour(1).contains(CGPoint(x: 90, y: 95)), "Orbit: both opposing contours have ink")
        for width in [12.5, 16.0, 26.0] {
            let rect = CGRect(x: 0, y: 0, width: width, height: width / OrbitMark.aspectRatio)
            assert(rect.contains(OrbitMark.geometry(in: rect).boundingBoxOfPath), "Orbit: symbol fits edge and hub at \(width)pt")
        }
        OpenAICaptionTests.run()
        StreamingCascadeTests.run()
        StreamingProviderTests.run()
        StreamingDialogueVoiceTests.run()
        StreamingDialogueQueueTests.run()
        FlowTelemetryTests.run()
        PinchExpansionTests.run()
        DeepLExpansionTests.run()
        SonioxExpansionTests.run()
        assert(VoiceEngine.liveChoices == [.live,.liveTechnical,.translate,.cascade,.streamingCascadeWS,.pinch,.qwen,.soniox,.deepl,.byteplus,.elevenNative],"profile chooser exposes the optional fast translation model")
        assert(VoiceProfile.visibleChoices.map{$0.incoming} == VoiceEngine.liveChoices,"profile whitelist matches chooser engine list")
        CopilotPolicyTests.run()
        MeetingDetectionTests.run()
        ActivityStateTests.run()
        ActivityOrbTests.run()
        LocalVoiceActivityTests.run()
        SystemHUDTests.run()
        TranscriptHQTests.run()
        MeetingProcessingControlsTests.run()
        VolumeHUDTests.run()
        IncomingCaptureTests.run()
        FastTalkPolicyTests.run()
        OriginalCatchUpFIFOTests.run()
        OriginalPauseVADTests.run()
        BackendHardeningTests.run()
        OrbJellyTests.run()
        OrbJellyTests.nativeFileDrop()
        LiveMonologueTransportTests.run()
        TranslationTempoTests.run()
        OutgoingMonitorTests.run()
        ShortcutConfigurationTests.run()
        ConnectionExperienceTests.run()
        assert(QuickIncomingMode.captions.destination(mode:.originalAndSubtitles,subtitles:false) == (.originalAndSubtitles,true), "caption tile enables original with text")
        assert(QuickIncomingMode.captions.destination(mode:.originalAndSubtitles,subtitles:true) == (.originalAndSubtitles,false), "second caption press returns original without cloud")
        assert(QuickIncomingMode.voice.destination(mode:.originalAndSubtitles,subtitles:false) == (.translationOnly,true), "call controls: enabling voice enables captions in the same transition")
        assert(QuickIncomingMode.captions.destination(mode:.translationOnly,subtitles:true) == (.translationOnly,false), "call controls: captions can be disabled independently of voice")
        assert(CallTranslationPressPolicy.release(.start,duration:0.10,completed:true) == .latch, "call controls: tap latches the open translation")
        assert(CallTranslationPressPolicy.release(.start,duration:0.40,completed:true) == .finish, "call controls: hold seals the open translation on release")
        assert(CallTranslationPressPolicy.release(.start,duration:0.05,completed:false) == .finish, "call controls: cancelled press cannot latch")
        assert(CallTranslationPressPolicy.release(.stop,duration:0.10,completed:true) == .toggle && CallTranslationPressPolicy.release(.stop,duration:0.40,completed:true) == .toggle, "call controls: either tap or hold release stops continuous translation")
        assert(CallTranslationPressPolicy.release(.stop,duration:0.10,completed:false) == .none, "call controls: cancellation preserves a preexisting continuous translation")
        assert(QuickIncomingMode.voice.destination(mode:.originalAndSubtitles,subtitles:true) == (.translationOnly,true), "voice press switches from captions to voice and text")
        assert(QuickIncomingMode.voice.destination(mode:.translationOnly,subtitles:false) == (.originalAndSubtitles,false), "voice press disables translated audio with hidden subtitles")
        assert(QuickIncomingMode.voice.destination(mode:.translationOnly,subtitles:true) == (.originalAndSubtitles,true), "voice tile preserves visible captions")
        assert(QuickIncomingMode.captions.destination(mode:.translationOnly,subtitles:true) == (.translationOnly,false), "caption tile preserves translated audio")
        let liveInput = Flow(rendersAudio:false,engine:.liveTechnical)
        var muteChanges:[Bool] = []
        do {
            for mode in [ListeningMode.muted,.originalAndSubtitles,.muted,.originalAndSubtitles] {
                try liveInput.applyIncomingPresentation(mode,speaker:nil,volume:1,setMute:{ muteChanges.append($0) })
            }
            assert(muteChanges == [true,false,true,false] && !liveInput.rendersAudio && !liveInput.isClosed,
                   "incoming: rapid mute changes preserve the flow and select the latest presentation")
        } catch { assert(false,"incoming: existing capture can change presentation") }
        do {
            try liveInput.applyIncomingPresentation(.muted,speaker:nil,volume:1,setMute:{ _ in throw CallError("device busy") })
            assert(false,"incoming: capture must report mute failure")
        } catch { assert(!liveInput.mutedOriginal && !liveInput.isClosed,"incoming: failed change preserves previous mode and flow") }
        let incomingControl = Interpreter()
        assert(!incomingControl.toggleIncomingMode(.captions,fromShortcut:true), "incoming shortcut cannot start a session")
        incomingControl.active=true; incomingControl.listeningMode = .muted; incomingControl.outgoingMode = .translation
        assert(!incomingControl.toggleIncomingMode(.voice,fromShortcut:true) && incomingControl.outgoingMode == .translation, "incoming shortcut preserves intentional silence and outgoing microphone")
        assert(VoiceEngine.pinch.providerNames==["Pinch"] && VoiceEngine.soniox.providerNames==["Soniox"],"provider permission is correctly isolated")
        assert(VoiceProfile.pinch.incoming == .pinch && VoiceProfile.deepl.outgoing == .deepl,"new profiles explicitly map to directions")
        assert(VoiceEngine.deepl.capturePacketBytes==4800 && VoiceEngine.pinch.capturePacketBytes==1920,"new provider cadence uses correct PCM packet size")
        assert((try? ProviderSmoke.rawPCM("en").count) ?? 0>48000 && ((try? ProviderSmoke.rawPCM("ru").count) ?? 0)>48000,"bundled bilingual synthetic clips")
        let hints=TechnicalGlossary.asrHints()
        assert(hints.count<=65 && hints.reduce(0,{$0+$1.count})<=850 && hints.allSatisfy{$0.count<=50},"technical ASR hints within provider bounds")
        assert(Set(hints.map{$0.lowercased()}).count==hints.count,"technical ASR hints unique")
        let tech=TechnicalGlossary.hints(source:"The coding agent harness uses LangGraph and Pydantic AI.")
        assert(tech.contains("LangGraph") && tech.contains("Pydantic AI") && tech.contains("harness"),"match domain-specific identifiers and harness")
        assert(!TechnicalGlossary.hints(source:"Drag this chair across the room.").contains("RAG"),"no RAG match inside ordinary word")
        assert(!TechnicalGlossary.hints(source:"The climbing harness broke.").contains("agent harness"),"no forced software sense in ordinary harness")
        assert(TechnicalGlossary.hints(source:"This works with C++ and C#.").contains("C++"),"punctuation-sensitive technical names")
        assert(VoiceEngine.liveTechnical.isLive && VoiceEngine.liveTechnical.benchmarkID != VoiceEngine.live.benchmarkID && VoiceEngine.liveTechnical.capturePacketBytes==1920,"technical prompt is independent direct profile")
        assert(VoiceProfile.technical.incoming == .liveTechnical && VoiceProfile.technical.outgoing == .liveTechnical,"technical profile in both directions")
        assert(VoiceProfile.controlledIncoming.incoming == .streamingCascadeWS && VoiceProfile.controlledIncoming.outgoing == .liveTechnical,"controlled incoming uses separate ASR/MT/TTS without changing outgoing model")
        assert(ProviderSmoke.translatedArchitectureQuestion("Could you explain why you chose this architecture?"), "quality: complete fixture retains topic and question")
        assert(ProviderSmoke.translatedArchitectureQuestion("Can you explain why you chose this architecture"), "quality: a complete spoken fixture can omit terminal punctuation")
        assert(!ProviderSmoke.translatedArchitectureQuestion("Can you explain why you chose this architecture. I chose it for speed."), "quality: punctuation tolerance still rejects an appended answer")
        assert(!ProviderSmoke.translatedArchitectureQuestion("Could you explain why you chose"), "quality: clipped fixture cannot pass on first voice alone")
        assert(!ProviderSmoke.translatedArchitectureQuestion("I chose this architecture for a reason."), "quality: answering the fixture cannot pass")
        assert(TranslationSpeechActGuard.accepted(source:"Which database do you use?",translation:"Какую базу данных вы используете?"),"faithful question is allowed before TTS")
        assert(!TranslationSpeechActGuard.accepted(source:"Which database do you use?",translation:"Мы используем PostgreSQL."),"question answered as statement is blocked before TTS")
        assert(!TranslationSpeechActGuard.accepted(source:"Which database do you use?",translation:"Какую базу данных вы используете? Мы используем PostgreSQL."),"question followed by extra answer is blocked")
        assert(!TranslationSpeechActGuard.accepted(source:"Explain the architecture.",translation:"Конечно, я могу объяснить."),"request acknowledgement is blocked before TTS")
        assert(TranslationSpeechActGuard.accepted(source:"Explain the architecture.",translation:"Объясните архитектуру."),"faithful request is allowed")
        assert(TranslationSpeechActGuard.accepted(source:"The database is PostgreSQL.",translation:"База данных — PostgreSQL."),"ordinary declarative text remains streamable")

        var stage = CascadeStageTelemetry()
        for i in 1...100{stage.note(event:"cascade_mt_completed",fields:["mt_total_ms":Double(i),"source_text":"SENSITIVE_TEST"])}
        stage.note(event:"cascade_stage_failure",fields:["stage":"mt","unexpected_ms":999.0])
        assert(stage.p95("mt_total_ms")==95 && stage.counts["mt_total_ms"]==100,"aggregate cascade timings without recording")
        assert(stage.failures==1 && stage.p95("unexpected_ms")==nil && !stage.report.contains("SENSITIVE_TEST"),"cascade aggregate numeric allowlist excludes content")
        var clause=ClauseBoundary()
        for _ in 0..<36 {_=clause.append(seconds:0.06,speaking:true)}
        for _ in 0..<7 {assert(!clause.append(seconds:0.06,speaking:false),"hold incomplete pause")}
        assert(clause.append(seconds:0.06,speaking:false),"commit phrase after pause")
        assert((try? Cascade.segment(["message_type":"partial_transcript","text":"partial"])) == nil,"partial transcript excluded")
        assert((try? Cascade.segment(["message_type":"committed_transcript","text":" again "])) == "again","route committed segment")
        do {_=try Cascade.segment(["message_type":"auth_error"]);assert(false,"reject auth error")}catch{}

        assert(PlaybackPolicy.accuracy.prebufferFrames==3840 && !PlaybackPolicy.accuracy.mayDropQueue,"accuracy uses adaptive reserve with 160 ms floor and no voiced queue drops")
        assert(!PlaybackPolicy.accuracy.overflow(pending:72_000,incoming:2400) && PlaybackPolicy.accuracy.overflow(pending:288_000,incoming:1),"accuracy bounds lag explicitly rather than discarding speech")
        assert(PlaybackPolicy.fast.prebufferFrames==0 && !PlaybackPolicy.fast.mayDropQueue,"fast mode remains low-delay without discarding voiced queues")
        let s:[Float]=[-1,-0.2,0,0.2,1]
        let d=AudioCodec.encode(s),dec=AudioCodec.decode(d)
        assert(d.count==10 && zip(s,dec).allSatisfy{abs($0-$1)<0.001},"PCM roundtrip")
        assert(AudioCodec.packetBytes==2880,"60ms PCM packets")
        for rate in [8000.0,16000,24000,44100,48000,96000]{
            var res=StreamResampler(),count=0
            let n=Int(rate/100)
            for _ in 0..<100{count += res.push([Float](repeating:0.25,count:n),rate:rate).count}
            assert(abs(count-24000)<=4,"stream resampler at \(Int(rate)) Hz (\(count))")
        }
        func resampledTone(_ hz:Double)->Double{
            var filter=StreamResampler()
            let signal=(0..<4800).map{Float(sin(Double($0)*2*Double.pi*hz/48000))}
            let out=filter.push(signal,rate:48000).dropFirst(100)
            return sqrt(out.reduce(0.0){$0+Double($1)*Double($1)}/Double(max(1,out.count)))
        }
        assert(resampledTone(1000)>0.65 && resampledTone(18000)<0.05,"capture decimation preserves speech passband and rejects ultrasonic alias")
        let loop=Device(id:1,uid:"virtual",name:"BlackHole 2ch",input:2,output:2,transport:kAudioDeviceTransportTypeVirtual)
        let headphones=Device(id:2,uid:"physical",name:"Headphones",input:0,output:2,transport:kAudioDeviceTransportTypeBluetooth)
        assert(loop.loopback && !loop.speaker && !loop.microphone,"virtual route isolated")
        assert(headphones.speaker && !headphones.loopback,"physical output accepted")
        let speakers=Device(id:3,uid:"builtin",name:"Built-in",input:0,output:2,transport:kAudioDeviceTransportTypeBuiltIn)
        assert(RouteSelection.choose([speakers,headphones],selected:"builtin",automatic:true,defaultID:2)=="physical","auto route follows newly connected system headphones")
        assert(RouteSelection.choose([speakers,headphones],selected:"physical",automatic:true,defaultID:1)=="physical","virtual system default cannot steal physical output")
        assert(RouteSelection.choose([speakers],selected:"physical",automatic:false,defaultID:3)=="physical","fixed disconnected headset cannot silently fall back to speaker")
        assert(RouteSelection.choose([speakers,headphones],selected:"physical",automatic:false,defaultID:3)=="physical","fixed headset restored by UID")
        var usbHeadset = Device(id: 5, uid: "usb", name: "USB Audio", input: 1, output: 2, transport: kAudioDeviceTransportTypeUSB)
        usbHeadset.headphoneTerminal = true
        let bluetoothSpeaker = Device(id: 6, uid: "portable", name: "Living Room", input: 0, output: 2, transport: kAudioDeviceTransportTypeBluetooth)
        let routes = [loop, speakers, headphones, usbHeadset, bluetoothSpeaker]
        assert(RouteSelection.output(routes, selected: speakers.uid, automatic: true, defaultID: usbHeadset.id) == usbHeadset.uid, "system-selected headset wins among two headsets")
        assert(RouteSelection.output(routes, selected: headphones.uid, automatic: true, defaultID: speakers.id) == speakers.uid, "automatic output follows system speakers even while a headset is connected")
        assert(RouteSelection.output([loop, speakers], selected: headphones.uid, automatic: true, defaultID: loop.id) == speakers.uid, "unplugged headset falls back to physical speakers even when default is virtual")
        assert(RouteSelection.output([bluetoothSpeaker, speakers], selected: bluetoothSpeaker.uid, automatic: true, defaultID: speakers.id) == speakers.uid, "Bluetooth speakers are not classified as headphones by transport alone")
        assert(RouteSelection.output([bluetoothSpeaker, speakers, loop], selected: headphones.uid, automatic: true, defaultID: loop.id) == speakers.uid, "prefer built-in speakers after unplug with only a virtual system default")
        usbHeadset.outputJackConnected = false
        assert(RouteSelection.output([usbHeadset, speakers], selected: usbHeadset.uid, automatic: true, defaultID: usbHeadset.id) == speakers.uid, "disconnected headphone jack is excluded")
        assert(RouteSelection.output([loop], selected: loop.uid, automatic: true, defaultID: loop.id).isEmpty, "virtual-only output cannot become the listening device")
        assert(RouteSelection.output([speakers], selected: headphones.uid, automatic: false, defaultID: speakers.id) == headphones.uid, "fixed missing headphones stay fixed")
        assert(RouteSelection.canRebindIncoming(phase: .live, queuedSeconds: 0, waitingForMic: false), "drained active incoming output can switch in the same cloud session")
        assert(!RouteSelection.canRebindIncoming(phase: .live, queuedSeconds: 0.1, waitingForMic: false), "never migrate or replay a partially rendered phrase")
        assert(!RouteSelection.canRebindIncoming(phase: .connecting, queuedSeconds: 0, waitingForMic: false), "a pending connection cannot resurrect an old render device")
        assert(!RouteSelection.canRebindIncoming(phase: .waiting, queuedSeconds: 0, waitingForMic: true), "headset format transition waits for microphone")
        let zoom=Source(id:42,name:"Zoom",bundle:"us.zoom.xos"),chrome=Source(id:43,name:"Chrome",bundle:"com.google.Chrome"),other=Source(id:44,name:"Notes",bundle:"com.apple.Notes")
        assert(Source.preferred([zoom,chrome],saved:chrome.bundle,front:zoom.bundle)==zoom,"auto source prefers foreground known call app")
        assert(Source.preferred([zoom,chrome],saved:chrome.bundle,front:other.bundle)==chrome,"auto source retains previously selected call app")
        let braski = Source(id: 45, name: "ChatGPT", bundle: "com.openai.codex")
        assert(Source.preferred([zoom,braski],saved:zoom.bundle,front:braski.bundle)==braski,"foreground ChatGPT voice session can be selected automatically")
        assert(Source.preferred([braski],saved:nil,front:other.bundle)==nil,"background ChatGPT alone does not imply a call")
        assert(Source.preferred([other],saved:nil,front:other.bundle)==nil,"never auto-capture unrelated application")
        let installedZoom=InstalledCallSource(bundle:zoom.bundle,name:zoom.name,url:URL(fileURLWithPath:"/Applications/zoom.us.app"))
        let installedChrome=InstalledCallSource(bundle:chrome.bundle,name:chrome.name,url:URL(fileURLWithPath:"/Applications/Chrome.app"))
        let catalog=SourceChoice.catalog(running:[chrome,other],installed:[installedZoom,installedChrome],selected:.running(chrome.id))
        assert(catalog.map(\.id) == [.running(chrome.id),.installed(zoom.bundle),.running(other.id)],"source catalog retains unopened Zoom and does not duplicate running Chrome")
        let opened=SourceChoice.catalog(running:[zoom,chrome,other],installed:[installedZoom,installedChrome],selected:.running(zoom.id))
        assert(opened.first?.id == .running(zoom.id) && opened.count == 3 && !opened.contains(where:{$0.isInstalledOnly}),"source catalog swaps an installed entry for its real process upon launch")
        assert(Source.preferred([other],saved:zoom.bundle,front:other.bundle)==nil,"closed Zoom is never passed to automatic capture")
        assert(PlaybackPolicy.passthrough.prebufferFrames==0 && PlaybackPolicy.passthrough.maximumFrames==7200,"original mic uses bounded 300 ms local playback")
        var compactor=SilenceQueueCompactor()
        let zero=[Float](repeating:0,count:1440)
        assert(compactor.framesToKeep(zero,queued:48_000)==1440,"first silence preserves natural pause under load")
        assert(compactor.framesToKeep(zero,queued:48_000)==1440 && compactor.framesToKeep(zero,queued:48_000)==1440,"preserve 180 ms consecutive gap")
        assert(compactor.framesToKeep(zero,queued:48_000)==0 && compactor.trimmedFrames==1440,"excess queued digital silence removed without removing speech")
        let quietOne=[Float](repeating:0,count:1439)+[Float(1.0/32768.0)]
        assert(compactor.framesToKeep(quietOne,queued:48_000)==1440,"preserve even a single nonzero PCM sample")
        assert(compactor.framesToKeep(zero,queued:48_000)==1440,"preserve a new gap after nonzero audio")
        _=compactor.framesToKeep(zero,queued:48_000);_=compactor.framesToKeep(zero,queued:48_000)
        assert(compactor.framesToKeep(zero,queued:9000)==600,"zero PCM keeps capacity for 400 ms jitter reserve only")
        assert(compactor.framesToKeep(zero,queued:0)==1440,"no compaction when queue is below target")
        var lead=SilenceQueueCompactor()
        assert(lead.leadingFramesToSkip(zero)==zero.count && !lead.hasNonzeroInput,"leading all-zero PCM is never scheduled")
        let blended=[Float](repeating:0,count:100)+[0.01,0,-0.01]
        assert(lead.leadingFramesToSkip(blended)==100 && lead.hasNonzeroInput,"first nonzero PCM starts after exact-zero prefix only")
        assert(lead.leadingFramesToSkip(zero)==0,"internal silence is not a second lead-in")
        var jitter=PlaybackJitterBuffer()
        jitter.observe(frames:960,at:10)
        assert(jitter.targetFrames==3840 && jitter.startupDeadline<=0.181,"initial speech continuity reserve 160ms")
        jitter.observe(frames:960,at:10.14)
        assert(jitter.targetFrames>3840 && jitter.targetFrames<=7680,"late packet increases adaptive reserve")
        jitter.observe(frames:960,at:10.6)
        assert(jitter.targetFrames<=7680 && jitter.startupDeadline<=0.341,"adaptive reserve bounded to 320ms and 340ms timer")
        jitter.observe(frames:960,at:12)
        assert(jitter.targetFrames==3840,"after real pause reset stale jitter estimate")
        assert(VoiceEngine.live.capturePacketBytes==1920 && VoiceEngine.translate.capturePacketBytes==9600 && VoiceEngine.cascade.capturePacketBytes==2880,"model-specific continuous PCM frame durations")
        assert(CaptureQueuePolicy.packetBytes(engine:.live,cloud:false)==960,"original local passthrough 20ms cadence")
        assert(CaptureQueuePolicy.slots(packetBytes:1920,cloud:true)==32 && CaptureQueuePolicy.slots(packetBytes:9600,cloud:true)==7,"capture backlog limited by time not number of packets")
        let enqueued=CapturedPCM(data:Data(repeating:0,count:1920),enqueuedAt:10)
        assert(abs(CaptureQueuePolicy.age(enqueued,now:10.08)-0.08)<0.0001,"measure real time queued after packet enqueue")
        assert(CaptureQueuePolicy.stale(age:1.26,cloud:true) && !CaptureQueuePolicy.stale(age:0.2,cloud:true) && CaptureQueuePolicy.stale(age:0.46,cloud:false),"stale capture never replayed late")
        assert(VoiceProfile.accuracy.incoming == .live && VoiceProfile.accuracy.outgoing == .live && VoiceProfile.balanced.incoming == .translate && VoiceProfile.balanced.outgoing == .live && VoiceProfile.simultaneous.outgoing == .translate,"quality/speed profile models preserve exact winner and offer explicit speed tradeoff")
        var timings=LatencyWindow()
        for j in 1...100{timings.observe(Double(j)/1000)}
        assert(abs(timings.p95-0.095)<0.0001,"p95 timing window reports quantile without sampling audio content")
        var providerRetry=RetryBudget()
        assert(providerRetry.take(.providerStall)==2 && providerRetry.take(.providerStall)==nil,"no runaway restart when provider repeatedly fails to speak")
        var captureRetry=RetryBudget()
        assert(captureRetry.take(.captureBacklog)==1.2 && captureRetry.take(.captureBacklog)==3 && captureRetry.take(.captureBacklog)==nil,"typed queue-overflow recovery bounded")
        let builtinMic=Device(id:4,uid:"builtin-mic",name:"Built-in mic",input:1,output:0,transport:kAudioDeviceTransportTypeBuiltIn)
        let btMic=Device(id:5,uid:"bt",name:"BT mic",input:1,output:2,transport:kAudioDeviceTransportTypeBluetooth)
        assert(!RouteStartupPolicy.waitForMic(duplex:true,connecting:true,mic:builtinMic,speaker:headphones),"independent MacBook mic and headphones do not defer live output rebind")
        assert(RouteStartupPolicy.waitForMic(duplex:true,connecting:true,mic:btMic,speaker:headphones),"Bluetooth input defers physical speaker binding only")
        assert(!RouteStartupPolicy.waitForMic(duplex:true,connecting:false,mic:btMic,speaker:headphones),"active Bluetooth input never delays an already settled route")
        let overflowEvents=Atomic(0)
        let queuePair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let packetizer=Packetizer(queuePair.continuation,packetBytes:1920,onOverflow:{_ = overflowEvents.wrappingAdd(1,ordering:.relaxed)})
        packetizer.push(Data(repeating:7,count:1920*3))
        packetizer.overflow()
        assert(overflowEvents.load(ordering:.relaxed)==1,"capture queue overflow signals immediately once without draining")
        let endingEvents=Atomic(0)
        let endingPair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let ending=Packetizer(endingPair.continuation,packetBytes:1920,onOverflow:{_ = endingEvents.wrappingAdd(1,ordering:.relaxed)})
        endingPair.continuation.finish();ending.push(Data(repeating:0,count:1920))
        assert(endingEvents.load(ordering:.relaxed)==0,"normal capture stop is not a queue-overflow or retry")
        var progress=PlaybackProgress()
        let first=progress.schedule(frames:2400,now:50,startupDelay:0.9)
        assert(!progress.stalled(at:52.99) && progress.stalled(at:53.01),"headset stall policy includes accurate startup buffer and actual packet length")
        _=progress.schedule(frames:2400,now:53.1,startupDelay:0.9)
        assert(progress.stalled(at:53.11),"more API PCM cannot hide missing playback completions")
        progress.complete(first,now:53.2)
        assert(!progress.stalled(at:53.3) && progress.pendingFrames==2400,"render completion advances queued playback deadline")
        progress.discard(keepDeadline:true)
        let replacement=progress.schedule(frames:1440,now:55,startupDelay:0)
        progress.complete(first,now:55.1)
        assert(progress.pendingFrames==1440 && progress.stalled(at:55.4),"discarded queue retains deadline; stale callback cannot validate replacement")
        progress.complete(replacement,now:55.5)
        assert(!progress.stalled(at:90) && progress.pendingFrames==0,"queue completion clears stall state")
        assert(ListeningMode.muted.mutesOriginal && !ListeningMode.muted.playsAudio && !ListeningMode.muted.needsCloud(subtitles:false),"incoming mute without captions needs no provider")
        assert(ListeningMode.muted.needsCloud(subtitles:true) && !ListeningMode.muted.playsAudio,"quiet incoming with captions translates text only")
        assert(!ListeningMode.originalAndSubtitles.needsCloud(subtitles:false) && !ListeningMode.originalAndSubtitles.needsCapture,"original alone releases tap and cloud entirely")
        assert(ListeningMode.originalAndSubtitles.needsCloud(subtitles:true),"original audio + translated captions independent")
        assert(!OutgoingMode.original.needsCloud && OutgoingMode.original.needsMicrophone && !OutgoingMode.muted.needsMicrophone,"outgoing originals local; mute needs no capture")
        let pause=PausePolicy.modes(incoming:.translationOnly,outgoing:.translation,manual:false,talking:false)
        assert(pause.0 == .originalAndSubtitles && pause.1 == .original,"pause restores ordinary conversation")
        let mutedPause=PausePolicy.modes(incoming:.muted,outgoing:.muted,manual:false,talking:false)
        assert(mutedPause.0 == .muted && mutedPause.1 == .muted,"pause cannot unmute explicitly muted directions")
        let gatedPause=PausePolicy.modes(incoming:.mixed,outgoing:.translation,manual:true,talking:false)
        assert(gatedPause.1 == .muted,"pause cannot open closed push-to-talk microphone")
        var history=TranscriptHistory()
        history.append("Hello ",direction:.incoming,translated:false)
        history.append("Привет ",direction:.incoming,translated:true)
        history.append("всем",direction:.incoming,translated:true)
        history.append("Да",direction:.outgoing,translated:false)
        history.append("Yes",direction:.outgoing,translated:true)
        assert(history.hasText && history.incomingTranslated=="Привет всем" && history.document.contains("Yes"),"session transcript accumulates independently of flow restarts")
        assert(!TranscriptHistory().hasText,"no transcript available before speech")
        let consentSuite="VoiceLab.SelfTests.Consent.\(UUID().uuidString)"
        let consentDefaults=UserDefaults(suiteName:consentSuite)!
        defer{consentDefaults.removePersistentDomain(forName:consentSuite)}
        let vm=Interpreter(defaults:consentDefaults)
        vm.microphoneAuthorization = { .authorized }
        vm.sources=[zoom,chrome];vm.sourceID=zoom.id
        let mic=Device(id:4,uid:"mic",name:"Microphone",input:1,output:0,transport:kAudioDeviceTransportTypeBuiltIn)
        vm.devices=[headphones,mic,loop];vm.speakerUID=headphones.uid;vm.micUID=mic.uid;vm.virtualUID=loop.uid
        vm.key="synthetic-test-only"
        assert(vm.readyBeforeConsent && !vm.canStart,"first click opens local consent instead of starting audio")
        vm.consent=true
        assert(vm.canStart,"configured virtual route and explicit consent enable start")
        vm.sourceID=chrome.id
        assert(!vm.consent && !vm.canStart,"switch source revokes previous session consent")
        vm.outgoingMode = .translation
        vm.consent=true;vm.outEngine = .cascade
        assert(!vm.consent && !vm.credentialsReady && !vm.canStart,"changing cloud provider revokes consent and needs its own credentials")
        vm.listeningMode = .originalAndSubtitles;vm.subtitlesEnabled=false;vm.outgoingMode = .original;vm.key=""
        assert(vm.credentialsReady && vm.readyBeforeConsent,"local originals require no API keys")
        assert(StudioPreset.both.incoming == .translationOnly && StudioPreset.both.outgoing == .translation && StudioPreset.both.subtitles,"one-click duplex preset")
        assert(StudioPreset.captionsAndMyTranslation.incoming == .originalAndSubtitles && StudioPreset.captionsAndMyTranslation.outgoing == .translation && StudioPreset.captionsAndMyTranslation.subtitles,"one-click original plus captions and outgoing translation")
        assert(StudioPreset.listenOnly.incoming.playsAudio && StudioPreset.listenOnly.outgoing == .original && !StudioPreset.listenOnly.subtitles,"incoming-only translation preset preserves ordinary mic")
        assert(StudioPreset.ordinary.incoming.needsCloud(subtitles:StudioPreset.ordinary.subtitles)==false && !StudioPreset.ordinary.outgoing.needsCloud,"ordinary conversation uses zero cloud translation")
        let openManualPause=PausePolicy.modes(incoming:.translationOnly,outgoing:.translation,manual:true,talking:true)
        assert(openManualPause.1 == .muted,"pausing an open manual gate never creates always-on microphone")
        var watchdog=OutputWatchdog()
        for i in 0..<16{watchdog.noteVoice(seconds:0.06,now:10+Double(i)*0.06)}
        assert(!watchdog.expired(now:15) && !watchdog.expired(now:23),"short question followed by silence never shuts down a healthy transport")
        assert(watchdog.delayed(now:18),"slow response exposes advisory only")
        watchdog.output()
        assert(!watchdog.expired(now:100),"confirmed output resets watchdog")
        for i in 0..<3{watchdog.noteVoice(seconds:0.06,now:110+Double(i)*5)}
        assert(!watchdog.expired(now:150),"isolated clicks separated by silence do not qualify as speech")
        watchdog.output()
        for i in 0..<315{watchdog.noteVoice(seconds:0.06,now:200+Double(i)*0.06)}
        assert(watchdog.expired(now:218.9),"continuous high energy triggers delayed-output evidence")
        assert(!ProviderProgressPolicy.mayRetry(expired:true,continuousPCM:true,wireGap:0.1),"continuous silent PCM prevents false provider-stall reconnect")
        assert(ProviderProgressPolicy.mayRetry(expired:true,continuousPCM:true,wireGap:8),"strong sustained input plus missing direct PCM permits bounded retry")
        assert(!ProviderProgressPolicy.mayRetry(expired:true,continuousPCM:false,wireGap:20),"sparse cascade or text output cannot be called disconnected from energy alone")
        assert(!ProviderProgressPolicy.mayRetry(expired:false,continuousPCM:true,wireGap:20),"quiet input never triggers provider-stall retry")
        assert(OriginalFallbackPolicy.allowed(active:true,cloud:true,outgoing:true,manual:false,enabled:true),"continuous open outgoing cloud mic may fail open to local original")
        assert(!OriginalFallbackPolicy.allowed(active:true,cloud:true,outgoing:true,manual:true,enabled:true),"PTT never opens automatically on failure")
        assert(!OriginalFallbackPolicy.allowed(active:true,cloud:false,outgoing:true,manual:false,enabled:true),"muted/original local route never triggers another fallback")
        assert(!OriginalFallbackPolicy.allowed(active:true,cloud:true,outgoing:false,manual:false,enabled:true),"incoming failure never sends original mic")
        assert(!OriginalFallbackPolicy.allowed(active:false,cloud:true,outgoing:true,manual:false,enabled:true) && !OriginalFallbackPolicy.allowed(active:true,cloud:true,outgoing:true,manual:false,enabled:false),"fallback disabled when stopped or user disabled it")

        watchdog.output()
        for i in 0..<500{watchdog.noteInput(level:0.23,seconds:0.06,now:300+Double(i)*0.06)}
        assert(!watchdog.expired(now:330) && watchdog.voicedSeconds==0,"low-level silence and background noise never trigger a provider-silence shutdown")
        for i in 0..<280{watchdog.noteInput(level:0.7,seconds:0.06,now:400+Double(i)*0.06)}
        watchdog.output()
        assert(!watchdog.expired(now:420),"non-silent provider PCM resets provider health without relying on rendering callbacks")
        for i in 0..<280{watchdog.noteInput(level:0.7,seconds:0.06,now:500+Double(i)*0.06)}
        assert(!watchdog.expired(now:530),"speech followed by quiet cannot be misdiagnosed as a hung driver")
        var retry=RetryBudget()
        assert(retry.take(.none)==nil && retry.used==0,"bad key/other non-transient failures consume no automatic retry")
        assert(retry.take(.transientNetwork)==2 && retry.take(.transientNetwork)==5 && retry.take(.transientNetwork)==nil,"network retries strictly bounded to two")
        var btRetry=RetryBudget()
        assert(btRetry.take(.audioConfiguration)==1.2 && btRetry.take(.audioConfiguration)==3 && btRetry.take(.audioConfiguration)==nil,"Bluetooth audio configuration recovery bounded and delayed")
        assert(RecoveryReason.classify(URLError(.networkConnectionLost)) == .transientNetwork,"typed network failure recoverable")
        assert(RecoveryReason.classify(URLError(.cancelled)) == .none && RecoveryReason.classify(CallError("401 auth")) == .none,"no auto-retry on cancellation or authorization")
        assert(RecoveryReason.classify(AudioConfigurationInterrupted()) == .audioConfiguration,"audio graph interruption typed")
        assert(SubtitleText.outgoing(mode:.translation,duplex:true,phase:.live,fallback:false,text:"Hello, world",status:"")=="Hello, world","outgoing subtitle displays model text")
        assert(!SubtitleText.outgoing(mode:.original,duplex:true,phase:.live,fallback:true,text:"stale",status:"").contains("stale"),"fallback subtitle never presents old translation as current voice")
        assert(SubtitleText.outgoing(mode:.muted,duplex:true,phase:.suspended,fallback:false,text:"stale",status:"")=="Микрофон выключен","muted output subtitle does not expose stale translation")
        assert(SubtitleText.outgoing(mode:.translation,duplex:true,phase:.failed,fallback:false,text:"stale",status:"Сбой")=="Сбой","failed output subtitle reports error rather than old text")
        assert(VoiceEngine.gemini.external == .gemini && VoiceEngine.qwen.external == .qwen && VoiceEngine.palabraDelta2.external == .palabraDelta2,"external models are selectable modules")
        assert(!ExternalTranslation.validWorkspace("bad.host/secret") && ExternalTranslation.validWorkspace("ws-example-123"),"Qwen host accepts only a workspace DNS label")
        assert(ExternalTranslation.to16k(Data(repeating:0,count:4800)).count==3200,"24k to 16k conversion maintains 100ms frame duration")
        var frameBuffer=TranslationFrameBuffer()
        frameBuffer.append(Data(repeating:1,count:1920))
        assert(frameBuffer.take(size:4800)==nil,"40ms capture retains partial 100ms provider frame")
        frameBuffer.append(Data(repeating:2,count:3840))
        assert(frameBuffer.take(size:4800)?.count==4800 && frameBuffer.count==960,"reframe stream without losing remainder")
        frameBuffer.reset()
        assert(frameBuffer.count==0,"reset clears unsent partial frame")
        let samples = Data(0..<24)
        frameBuffer.append(samples)
        let inFlight = frameBuffer.take(size: 8)
        // Transport suspends here. The new model requests a different frame size.
        let firstNew = frameBuffer.take(size: 6)
        let secondNew = frameBuffer.take(size: 6)
        assert(inFlight == samples.subdata(in:0..<8) && firstNew == samples.subdata(in:8..<14) &&
               secondNew == samples.subdata(in:14..<20), "switch during send retains ordered unsent bytes and never replays in-flight audio")
        assert(frameBuffer.take(size:6)==nil && frameBuffer.count==4, "handoff retains tail until fresh capture completes it")
        frameBuffer.append(Data([24,25]))
        assert(frameBuffer.take(size:6)==Data(20..<26) && frameBuffer.count==0, "new capture follows buffered tail exactly once")
        let proof = ProviderValidation.Proof(engine:.pinch,key:"fixture-A")
        assert(proof.matches(key:"fixture-A"), "validation accepts the tested credential")
        assert(!proof.matches(key:"fixture-B") && !proof.matches(key:""), "stale success or failure cannot authorize or invalidate a replacement credential")
        let qwenProof = ProviderValidation.Proof(engine:.qwen,key:"fixture-A",workspace:"ws-test")
        assert(qwenProof.matches(key:"fixture-A",workspace:"ws-test"), "Qwen proof matches the exact tested workspace and credential")
        assert(!qwenProof.matches(key:"fixture-A",workspace:"ws-other") &&
               !qwenProof.matches(key:"fixture-B",workspace:"ws-test") &&
               !qwenProof.matches(key:"fixture-A"), "Qwen credential or workspace changes invalidate the proof")
        assert(proof.fingerprint == "f5f67ed3ec68619c7b42e3035e784069da1ca7b7bb1ca091e10e724ce736b1d6" && proof.matches(key:"fixture-A", workspace:"ws-other"), "existing Pinch proof remains byte-compatible")
        let qwenSession = Interpreter()
        qwenSession.qwenKey = "fixture-A"
        assert(qwenSession.preflightStatus(for:.qwen) == "Нужен Workspace ID", "Qwen status identifies the missing workspace")
        qwenSession.qwenWorkspace = "ws-test"
        assert(qwenSession.hasCredential(.qwen) && !qwenSession.credentialReady(.qwen) &&
               qwenSession.restorableEngine("qwen") == nil, "stored Qwen selection and untested credentials cannot enable a call")
        assert(qwenSession.preflightStatus(for:.qwen) == "Нужен тест" &&
               qwenSession.restorableEngine("liveTechnical") == .liveTechnical, "Qwen offers duplex preflight while legacy defaults still restore")
        var switchGate = SwitchReadiness()
        switchGate.capture(at: 0, level: 0)
        assert(switchGate.drained(at: 2, needsVoice: true, pendingAudio: false), "idle input can switch before anyone speaks")
        switchGate.capture(at: 3, level: 0.7)
        assert(!switchGate.drained(at: 7, needsVoice: true, pendingAudio: false), "delayed provider response survives an input pause")
        switchGate.text(at: 8)
        assert(!switchGate.drained(at: 11, needsVoice: true, pendingAudio: false), "text alone cannot discharge an audio turn")
        assert(switchGate.drained(at: 11, needsVoice: false, pendingAudio: false), "captions-only turn drains on translated text")
        switchGate.audio(at: 12)
        assert(!switchGate.drained(at: 13, needsVoice: true, pendingAudio: false), "gap between audio deltas cannot immediately cut the old stream")
        switchGate.capture(at: 13, level: 0.6)
        assert(!switchGate.drained(at: 16, needsVoice: true, pendingAudio: false), "new speech while probing invalidates prior output evidence")
        switchGate.audio(at: 17)
        switchGate.text(at: 18)
        assert(!switchGate.drained(at: 19, needsVoice: true, pendingAudio: false), "late text extends the quiet period")
        assert(switchGate.drained(at: 20, needsVoice: true, pendingAudio: false), "finished output permits a switch")
        assert(!switchGate.drained(at: 20, needsVoice: true, pendingAudio: true), "any protected PCM keeps old playback")
        for ordinal in 1...2 {
            switchGate.cascade("cascade_asr_commit", fields: ["segment": ordinal], needsVoice: true)
        }
        let merged = ["segment": 1, "segment_last": 2]
        switchGate.cascade("cascade_mt_completed", fields: merged, needsVoice: true)
        assert(!switchGate.drained(at: 21, needsVoice: true, pendingAudio: false), "WS cascade waits past MT until all merged fragments finish TTS")
        switchGate.cascade("cascade_tts_completed", fields: merged, needsVoice: true)
        assert(switchGate.drained(at: 21, needsVoice: true, pendingAudio: false), "drained WS cascade permits switch")
        // A real duplex call may never have a shared silence interval.
        var incomingGate=SwitchReadiness(), outgoingGate=SwitchReadiness()
        incomingGate.capture(at:0,level:0.6);incomingGate.audio(at:0.5)
        outgoingGate.capture(at:2.8,level:0.65)
        assert(incomingGate.boundary(at:3,waited:3,needsVoice:true,pendingAudio:false) == .drained && outgoingGate.boundary(at:3,waited:3,needsVoice:true,pendingAudio:false) == nil,"one direction may switch while the other speaks")
        outgoingGate.capture(at:4,level:0.3)
        assert(outgoingGate.boundary(at:5,waited:3,needsVoice:true,pendingAudio:true) == .phrasePause,"individual pause permits preserved-queue switch despite noise after last response")
        outgoingGate.capture(at:7,level:0.7)
        assert(outgoingGate.boundary(at:7,waited:7,needsVoice:true,pendingAudio:true) == .deadline,"continuous speech has bounded switch even with queued PCM")
        assert(SwitchBoundary.deadline.preservesQueue && SwitchBoundary.phrasePause.preservesQueue && !SwitchBoundary.drained.preservesQueue,"only strict drain may reset the audio queue")
        assert(!AudioPlayback.canAdoptModelSwitchPolicy(from:.accuracy,to:.fast,pendingFrames:120000) && AudioPlayback.canAdoptModelSwitchPolicy(from:.accuracy,to:.fast,pendingFrames:24000),"fast policy waits for previous accuracy queue to drain")
        assert(AudioPlayback.protectsScheduledPCM(meanSquare: 1e-12) && !AudioPlayback.protectsScheduledPCM(meanSquare: 0), "low-amplitude audio protected until played, digital zero may be removed")
        assert(PreparedSocketHealth.usable(state: .running, closeCode: .invalid) && !PreparedSocketHealth.usable(state: .completed, closeCode: .invalid) && !PreparedSocketHealth.usable(state: .running, closeCode: .goingAway), "completed or closing candidate is rejected after handshake")
        assert(CandidateProbe.pong.acceptsLiveTransport && CandidateProbe.timeout.acceptsLiveTransport,"pong timeout is advisory on a handshaken live socket")
        assert(!CandidateProbe.callbackError.acceptsLiveTransport && !CandidateProbe.closed.acceptsLiveTransport && !CandidateProbe.staleHandshake.acceptsLiveTransport,"confirmed socket error or stale handshake requires reconnect")
        // Replay suppression requires explicit event identity AND exact bytes.
        let rawA=Data("{a}".utf8),rawB=Data("{b}".utf8)
        let evA:[String:Any]=["type":"session.output_audio.delta","event_id":"a"]
        let evB:[String:Any]=["type":"session.output_audio.delta","event_id":"b"]
        let noID:[String:Any]=["type":"session.output_audio.delta"]
        var ledger=ProviderEventLedger(capacity:2)
        let firstEvent=ledger.observe(event:evA,rawBytes:rawA)
        let replay=ledger.observe(event:evA,rawBytes:rawA)
        assert(firstEvent.ordinal==1 && !firstEvent.isExactReplay && replay.ordinal==2 && replay.isExactReplay && replay.priorOrdinal==1,"same explicit event ID and bytes replay only once")
        let collision=ledger.observe(event:evA,rawBytes:rawB)
        assert(collision.collision && !collision.isExactReplay,"event ID collision with different bytes never discards speech")
        assert(!ledger.observe(event:evB,rawBytes:rawA).isExactReplay,"identical content with a different ID remains audible")
        assert(!ledger.observe(event:noID,rawBytes:rawA).isExactReplay && !ledger.observe(event:noID,rawBytes:rawA).isExactReplay,"ID-less provider audio is never deduplicated by content")
        assert(!ledger.observe(event:evA,rawBytes:rawA).isExactReplay,"bounded cache evicts older identity rather than retaining continuous conversation")
        ledger=ProviderEventLedger()
        assert(!ledger.observe(event:evA,rawBytes:rawA).isExactReplay,"new socket generation cannot suppress old provider ID")
        var completionLedger=PlaybackProgress()
        let completeID=completionLedger.schedule(frames:2400,now:1,startupDelay:0)
        assert(completionLedger.complete(completeID,now:2) && !completionLedger.complete(completeID,now:3) && completionLedger.pendingFrames==0,"duplicate render callback cannot count a scheduled buffer twice")
        let providerPCM=RenderProvenance(flowID:"old-flow",wireGeneration:0,kind:.provider,outputOrdinal:1)
        let localPCM=RenderProvenance(flowID:"new-flow",wireGeneration:1,kind:.local)
        assert(providerPCM.kind != localPCM.kind && providerPCM.flowID != localPCM.flowID && localPCM.outputOrdinal==nil,"local passthrough and model output carry distinct immutable provenance")
        let itemFailure: [String:Any] = ["type":"conversation.item.input_audio_transcription.failed","item_id":"synthetic","content_index":0,"error":["code":"test-asr","message":"synthetic failure"]]
        let fatalEvent: [String:Any] = ["type":"error","error":["code":"synthetic-auth"]]
        assert(!ExternalTranslation.qwen.serverError(itemFailure) && (try? ExternalTranslation.qwen.normalized(itemFailure,target:"en").isEmpty) == true, "Qwen item ASR failure leaves translation stream active")
        assert(ExternalTranslation.qwen.serverError(fatalEvent) && (try? ExternalTranslation.qwen.normalized(fatalEvent,target:"en")) == nil, "Qwen session errors still terminate the flow")
        assert(!LiveModelSwitchPolicy.canCommit(quietSeconds:3,pendingVoice:true,ready:true,active:true),"never switch while voiced audio is scheduled")
        assert(!LiveModelSwitchPolicy.canCommit(quietSeconds:1,pendingVoice:false,ready:true,active:true),"wait for phrase boundary")
        assert(!LiveModelSwitchPolicy.canCommit(quietSeconds:3,pendingVoice:false,ready:false,active:true),"failed handshake retains old model")
        assert(LiveModelSwitchPolicy.canCommit(quietSeconds:3,pendingVoice:false,ready:true,active:true),"ready silent boundary permits switch")
        let normalized=try! ExternalTranslation.qwen.normalized(["type":"response.audio_transcript.delta","delta":"test"],target:"en")
        assert(normalized.first?["type"] as? String=="session.output_transcript.delta","Qwen transcript maps to common event contract")
        assert(VoiceProfile.gemini.incoming == .gemini && VoiceProfile.qwen.outgoing == .qwen,"external profiles select both directions")
        let gate=MicCaptureGate(initiallyOpen:false)
        let t1=CMTime(value:1000,timescale:1000),t2=CMTime(value:2000,timescale:1000),t3=CMTime(value:3000,timescale:1000)
        let admission=CaptureStartupAdmission()
        assert(!admission.allows(t1) && !admission.allows(.invalid),"startup gate does not enqueue before audio graph readiness")
        admission.activate(at:t2)
        assert(!admission.allows(t1) && admission.allows(t2) && admission.allows(t3),"startup gate rejects delayed pre-ready mic callbacks")
        admission.activate(at:t3)
        assert(admission.allows(t2),"repeat activation does not move microphone admission edge")
        assert(admission.allows(.invalid),"no-clock devices can start after readiness")
        var continuity=PlaybackContinuity();continuity.drained(at:10);continuity.refill(at:10.2)
        assert(continuity.drains==1 && continuity.shortRefills==1 && abs(continuity.maxShortGap-0.2)<0.001,"short refill recorded separately from voice drop")
        continuity.drained(at:15);continuity.refill(at:16)
        assert(continuity.drains==2 && continuity.shortRefills==1,"normal between-sentence pause is not short refill")
        assert(gate.filter([0.91,-0.43],capturedAt:t1).samples == [0,0],"closed microphone removed before packetization")
        gate.setOpen(true,at:t2)
        assert(gate.filter([0.91,-0.43],capturedAt:t1).samples == [0,0],"delayed old capture while closed cannot leak on reopen")
        let nowOpen=gate.filter([0.51,-0.24],capturedAt:t3)
        assert(nowOpen.samples == [0.51,-0.24] && gate.isOpen,"open gate permits only current capture")
        gate.setOpen(false,at:t3)
        assert(gate.filter([0.5],capturedAt:t3).samples == [0] && gate.filter([0.5],capturedAt:t3).generation != nowOpen.generation,"close edge changes packet generation and zeros capture")
        gate.setOpen(true,at:t3)
        assert(gate.filter([0.5],capturedAt:.invalid).samples == [0],"unknown capture timestamp fails closed")
        let quietVoice=RenderEvidence(meanSquare:0.063*0.063,gain:0.05,sameMuteGeneration:true)
        assert(quietVoice.isVoice && quietVoice.level<0.18,"quiet 5-percent selected output still confirms actual voiced render")
        assert(!RenderEvidence(meanSquare:0,gain:1,sameMuteGeneration:true).isVoice && !RenderEvidence(meanSquare:0.1,gain:0,sameMuteGeneration:true).isVoice && !RenderEvidence(meanSquare:0.1,gain:1,sameMuteGeneration:false).isVoice,"silence, mute, and stale callback cannot confirm voiced render")
        var timeline=TranscriptHistory()
        timeline.append("One ",direction:.outgoing,translated:true,seconds:1)
        timeline.append("two.",direction:.outgoing,translated:true,seconds:2)
        timeline.append("Привет.",direction:.incoming,translated:true,seconds:6)
        assert(timeline.turns.count==2 && timeline.document.contains("[00:00:01] Я: One two.") && timeline.document.contains("[00:00:06] Собеседник: Привет."),"timestamped chronological text merges related deltas")
        vm.key="SENSITIVE_SYNTHETIC_KEY";vm.inStats.text="PRIVATE_SYNTHETIC_TRANSCRIPT"
        let report=vm.diagnosticReport
        let reportVersion=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "версия неизвестна"
        assert(report.contains("Metaxy "+reportVersion) && !report.contains(vm.key) && !report.contains(vm.inStats.text),"diagnostic report excludes credentials and transcript")
        vm.devices=[headphones,mic];vm.duplex=false;vm.listeningMode = .translationOnly;vm.subtitlesEnabled=true;vm.outgoingMode = .original;vm.key="synthetic-test-only"
        assert(vm.readyBeforeConsent && !vm.canStart,"incoming-only session possible when BlackHole absent")
        let ring=TapRing(capacity:16)
        let values:[Float]=[1,2,3,4,5,6]
        values.withUnsafeBufferPointer{ptr in
            var b=AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:1,mDataByteSize:24,mData:UnsafeMutableRawPointer(mutating:ptr.baseAddress)))
            let asbd=AudioStreamBasicDescription(mSampleRate:48000,mFormatID:kAudioFormatLinearPCM,mFormatFlags:kAudioFormatFlagIsFloat,mBytesPerPacket:4,mFramesPerPacket:1,mBytesPerFrame:4,mChannelsPerFrame:1,mBitsPerChannel:32,mReserved:0)
            withUnsafePointer(to:&b){ring.write($0,format:asbd)}
        }
        assert(ring.drain(3)==[1,2,3] && ring.drain(20)==[4,5,6] && ring.drain(1).isEmpty,"bounded tap ring order")
        assert(Data(base64Encoded:Wire.append(d)["audio"] as! String)==d,"WebSocket PCM encoding")
        let json=try! Wire.encode(Wire.configure(language:"ru"))
        assert(json.contains("session.update")&&json.contains("ru"),"translation configuration")
        let e=try! Wire.decode(.string("{\"type\":\"session.output_audio.delta\",\"delta\":\"AA==\"}"))
        assert(e["delta"] as? String=="AA==","output event parsing")
        let uncertain=Device(id:3,uid:"steam",name:"Steam Streaming Speakers",input:2,output:2,transport:0)
        assert(!uncertain.microphone && !uncertain.speaker,"unknown-transport virtual devices rejected")
        var chunks=StreamResampler(),total=0,remain=44100
        for n in stride(from:137,to:137+2000,by:17) {
            let take=min(remain,n);if take<=0{break};total += chunks.push([Float](repeating:0.3,count:take),rate:44100).count;remain-=take
        }
        if remain>0{total += chunks.push([Float](repeating:0.3,count:remain),rate:44100).count}
        assert(abs(total-24000)<=2,"irregular callback sizes maintain clock")
        let bounded=TapRing(capacity:4)
        values.withUnsafeBufferPointer{ptr in
            var b=AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:1,mDataByteSize:24,mData:UnsafeMutableRawPointer(mutating:ptr.baseAddress)))
            let asbd=AudioStreamBasicDescription(mSampleRate:48000,mFormatID:kAudioFormatLinearPCM,mFormatFlags:kAudioFormatFlagIsFloat,mBytesPerPacket:4,mFramesPerPacket:1,mBytesPerFrame:4,mChannelsPerFrame:1,mBitsPerChannel:32,mReserved:0)
            withUnsafePointer(to:&b){bounded.write($0,format:asbd)}
        }
        assert(bounded.overflowed.load(ordering:.acquiring) && bounded.drain(10).isEmpty,"ring flags overflow without overwriting speech")
        assert(HealthPolicy.issue(phase:.live,elapsed:0.1,routeAlive:true,mutedOriginal:true,untranslatedSpeech:0)==nil,"silence with live frames stays connected")
        assert(HealthPolicy.issue(phase:.waiting,elapsed:9,routeAlive:true,mutedOriginal:true,untranslatedSpeech:0) != nil,"no capture frames triggers fail-open")
        assert(HealthPolicy.issue(phase:.live,elapsed:0,routeAlive:false,mutedOriginal:true,untranslatedSpeech:0) != nil,"lost headphone route triggers fail-open")
        assert(HealthPolicy.issue(phase:.live,elapsed:0,routeAlive:true,mutedOriginal:true,untranslatedSpeech:11) != nil,"speech without audible translation triggers fail-open")
        assert(ListeningMode.originalAndSubtitles.playsAudio == false && ListeningMode.originalAndSubtitles.mutesOriginal == false,"subtitle mode preserves original and never renders translation")
        assert(ListeningMode.translationOnly.playsAudio && ListeningMode.translationOnly.mutesOriginal,"voice-only mode still mutes original")
        assert(ListeningMode.mixed.playsAudio && !ListeningMode.mixed.mutesOriginal,"mixed mode retained")
        let textFlow=Flow(rendersAudio:false)
        try! textFlow.consumeTranslation(["type":"session.output_audio.delta","delta":Data(repeating:0,count:2880).base64EncodedString()])
        try! textFlow.consumeTranslation(["type":"session.output_transcript.delta","delta":"Привет, "])
        try! textFlow.consumeTranslation(["type":"session.output_transcript.delta","delta":"Владимир!"])
        assert(textFlow.playback == nil && textFlow.stats.received == 0.06 && textFlow.stats.text == "Привет, Владимир!","subtitle flow discards PCM without an audio device and accumulates live text")
        textFlow.inputEnabled=false
        assert(textFlow.inputPacket(d)==Data(repeating:0,count:d.count),"closed mic gate sends silence, not captured speech")
        textFlow.inputEnabled=true
        assert(textFlow.inputPacket(d)==d,"open mic gate forwards speech")
        textFlow.close()
        assert(SubtitleText.tail("   Привет!  ") == "Привет!","subtitle text trims surrounding whitespace")
        assert(SubtitleText.tail("old one two three four",limit:18) == "one two three four","caption tail preserves whole word at the cutoff")
        let long=String(repeating:"Слово ",count:100)+"Последняя фраза."
        let tail=SubtitleText.tail(long,limit:70)
        assert(tail.count<=70 && tail.hasSuffix("Последняя фраза."),"overlay prioritizes latest speech")
        assert(SubtitleText.tail(String(repeating:"你",count:250),limit:30).count==30,"overlay handles languages without spaces")
        let expressive=VoiceEngine.liveExpressive
        let expressiveSession=expressive.startup(language:"en")["session"] as! [String:Any]
        assert(expressive.isLive && expressive.model=="gpt-live-1.1" && expressive.benchmarkID != VoiceEngine.live.benchmarkID,"expressive variant uses the same live model with separate benchmark identity")
        let expressivePrompt=expressiveSession["instructions"] as? String ?? ""
        assert(expressivePrompt.contains("self-corrections") && expressivePrompt.contains("Do not add fillers") && expressivePrompt.contains("RAG"),"expressive prompt preserves real disfluencies without adding them and includes technical context")
        assert((expressiveSession["delegation"] as? [String:String])?["type"]=="client","expressive variant has no backend tools")
        let live=VoiceEngine.live
        assert(live.endpoint.absoluteString=="wss://api.openai.com/v1/live/sessions" && live.acceptedEvent=="session.started","GPT-Live endpoint and startup event")
        let startup=live.startup(language:"en"),session=startup["session"] as! [String:Any]
        assert(startup["type"] as? String=="session.start" && session["model"] as? String=="gpt-live-1.1","GPT-Live model handshake")
        for engine in [VoiceEngine.live,.liveExpressive,.liveTechnical] {
            for direction in [Direction.incoming,.outgoing] {
                let flow=Flow(rendersAudio:false,engine:engine,direction:direction)
                let configured=flow.engine.startup(language:"en",direction:flow.direction)["session"] as! [String:Any]
                let audio=configured["audio"] as! [String:Any]
                let output=audio["output"] as! [String:String]
                assert(output["voice"] == (direction == .outgoing ? "cedar" : "marin"),"\(engine.rawValue) uses the correct voice for \(direction.rawValue), including prepared flows")
                flow.close()
            }
        }
        assert((session["delegation"] as? [String:String])?["type"]=="client" && !((session["instructions"] as? String) ?? "").isEmpty,"interpreter-only prompt and no backend tools")
        assert(live.append(d)["type"] as? String=="session.input_audio.append" && VoiceEngine.translate.append(d)["type"] as? String=="session.input_audio_buffer.append","engine-specific audio events")
        assert(Wire.isNonFatalCompactionWarning(["type":"error","error":["code":"missing_scope","message":"History compaction is disabled. The session will continue."]]),"known nonfatal GPT-Live history warning")
        assert(!Wire.isNonFatalCompactionWarning(["type":"error","error":["code":"missing_scope","message":"Request denied."]]),"other authorization errors remain fatal")
        let liveFlow=Flow(rendersAudio:false,engine:.live)
        try! liveFlow.consumeTranslation(["type":"session.input_transcript.delta","delta":"Оригинал"])
        try! liveFlow.consumeTranslation(["type":"session.output_transcript.delta","delta":"Original"])
        assert(liveFlow.stats.originalText=="Оригинал" && liveFlow.stats.text=="Original","independent source and translated transcripts")
        liveFlow.close()
        let wav=VoiceBenchmark.wav(d)
        assert(wav.count==44+d.count && String(data:wav.prefix(4),encoding:.utf8)=="RIFF" && wav.suffix(d.count)==d,"benchmark WAV preserves PCM")
        var review=LocalRecordingReview()
        review.note(["type":"source_text","direction":"incoming","flow":"a","t_ms":1000.0,"text":"What is the status?"])
        review.note(["type":"translation_text","direction":"incoming","flow":"a","t_ms":3000.0,"text":"Конечно, я могу объяснить."])
        review.note(["type":"source_text","direction":"outgoing","flow":"b","t_ms":4000.0,"text":"Какой статус?"])
        review.note(["type":"translation_text","direction":"outgoing","flow":"b","t_ms":5000.0,"text":"What is the status?"])
        review.note(["type":"outgoing_original_fallback","direction":"outgoing","flow":"b","t_ms":6000.0])
        let localReport=review.summary()
        let flags=localReport["speech_act_review_candidates"] as? [[String:Any]] ?? []
        assert(flags.count==1 && flags.first?["direction"] as? String=="incoming","local review flags suspected answer and not faithful question")
        let interruptions=localReport["interruption_events"] as? [[String:Any]] ?? []
        assert(interruptions.count==1,"local review retains fallback timestamp")
        let reportText=String(decoding:try! JSONSerialization.data(withJSONObject:localReport),as:UTF8.self)
        assert(!reportText.contains("What is the status") && !reportText.contains("Конечно"),"local report includes no conversation text")
        let recordRoot=FileManager.default.temporaryDirectory.appendingPathComponent("voicelab-selftest-"+UUID().uuidString)
        do {
            let record=try SessionRecording(directory:recordRoot,metadata:["source":"synthetic_unit_test"])
            record.event("input_sent",direction:.outgoing,flow:"unit",track:.outgoingOriginal,pcm:d)
            record.event("output_received",direction:.outgoing,flow:"unit",fields:["queue_ms":20.0],track:.outgoingTranslation,pcm:d)
            record.finish()
            let wav=try Data(contentsOf:record.directory.appendingPathComponent("outgoing-original.wav"))
            let manifest=try JSONSerialization.jsonObject(with:Data(contentsOf:record.directory.appendingPathComponent("manifest.json"))) as! [String:Any]
            assert(wav.count==44+d.count && wav.suffix(d.count)==d && manifest["complete"] as? Bool==true && manifest["source"] as? String=="synthetic_unit_test","opt-in recording WAV and completed manifest (synthetic test only)")
            let four = try SessionRecording(directory: recordRoot, metadata: ["source":"synthetic_unit_test"])
            let inputs = OriginalRecordingInputs()
            let rawIncoming = inputs.channel(.incoming, writer: four)
            let rawMic = inputs.channel(.outgoing, writer: four)
            let remoteBytes = Data([0,1,0,2]), micBytes = Data([1,2,3,4])
            rawIncoming.yield(CapturedPCM(data: remoteBytes)); rawMic.yield(CapturedPCM(data: micBytes))
            let caption = Flow(rendersAudio: false, engine: .liveTechnical)
            caption.recording = four
            try caption.consumeTranslation(["type":"session.output_audio.delta", "delta": micBytes.base64EncodedString()])
            inputs.stop();caption.close()
            four.finish()
            let recordedInput = try Data(contentsOf: four.directory.appendingPathComponent("incoming-original.wav"))
            let recordedMic = try Data(contentsOf: four.directory.appendingPathComponent("outgoing-original.wav"))
            assert(recordedInput.dropFirst(44) == remoteBytes && recordedMic.dropFirst(44) == micBytes,
                   "recording: passive original tracks preserve microphone and remote bytes independently of translation")
            assert(![Track.incomingTranslation, Track.outgoingTranslation].contains { FileManager.default.fileExists(atPath: four.directory.appendingPathComponent($0.rawValue + ".wav").path) },
                   "recording: captions-only provider audio and unused directions create no translation WAV")
            let interrupted = try SessionRecording(directory: recordRoot, metadata: ["source":"synthetic_unit_test"])
            assert(!interrupted.finish(captureFailed: true), "recording: incomplete capture cannot be reported as saved in full")
            let info = try JSONSerialization.jsonObject(with: Data(contentsOf: interrupted.directory.appendingPathComponent("manifest.json"))) as! [String: Any]
            assert(info["recording_failed"] as? Bool == true && info["complete"] as? Bool == false,
                   "recording: interrupted track setup is durable in manifest")
            let recordingControl = Interpreter()
            recordingControl.toggleSessionRecording()
            assert(recordingControl.recordConsent && !recordingControl.isRecording, "recording: idle control arms without opening devices")
            recordingControl.toggleSessionRecording()
            assert(!recordingControl.recordConsent && !recordingControl.isRecording, "recording: second idle press cancels arming")
            try? FileManager.default.removeItem(at:recordRoot)
        }catch{fatalError("recording self-test: \(error)")}
        let backlogFlow=Flow(),backlogCapture=FakeCapture()
        backlogFlow.capture=backlogCapture
        var backlogNotifiedAfterCleanup=false
        backlogFlow.onFailure={_ in backlogNotifiedAfterCleanup=backlogCapture.stopCount==1}
        backlogFlow.captureOverflow();backlogFlow.captureOverflow();backlogFlow.close()
        assert(backlogFlow.recoveryReason == .captureBacklog && backlogFlow.isClosed && backlogCapture.stopCount==1 && backlogNotifiedAfterCleanup,"typed stale-capture overflow restores original before retry; closes once")
        let fifoFlow=Flow()
        fifoFlow.originalPlayout.capture(Data(repeating:1,count:9600),epoch:1)
        fifoFlow.originalPlayout.release(through:1)
        _=fifoFlow.originalPlayout.pop(maxBytes:4800)
        fifoFlow.originalPlayoutOverflow()
        vm.outStats=fifoFlow.snapshot()
        assert(vm.outStats.originalFIFO.current==0.1 && vm.outStats.originalFIFO.peak==0.2 && fifoFlow.recoveryReason == .captureBacklog && vm.diagnosticReport.contains("originalFIFOOverflow"),"original FIFO depth and peak survive failure cleanup with bounded retry")
        let missingFlow=Flow()
        let missingPackets=AsyncStream<CapturedPCM>.makeStream()
        missingFlow.startLocal(missingPackets.stream,passthrough:false)
        missingFlow.checkHealth(now:Date().addingTimeInterval(15))
        assert(missingFlow.snapshot().diagnosticFailure == .missingFrames,"local frame watchdog reports typed cause")
        missingPackets.continuation.finish()
        for _ in 0..<20{
            let flow=Flow(),fake=FakeCapture()
            flow.capture=fake
            var notifiedAfterCleanup=false
            flow.onFailure={_ in notifiedAfterCleanup=fake.stopCount==1}
            flow.failure("simulated websocket failure")
            flow.close()
            guard notifiedAfterCleanup,fake.stopCount==1,flow.isClosed else{fatalError("fail-open lifecycle")}
        }
        assert(true,"20 simulated failure/stop lifecycles restore capture exactly once before notification")
        print("All offline unit tests passed. No microphone, screen capture, network, or API secrets used.")
    }
}
