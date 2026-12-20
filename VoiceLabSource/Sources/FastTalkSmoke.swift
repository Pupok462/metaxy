import Foundation

/// The same Flow pump, candidate handshake and route epoch used in production.
/// Only fixed synthetic bundled audio is transmitted. No real audio devices.
@MainActor enum FastTalkSmoke {
    // Locally synthesized Russian status report, read at native 24 kHz.
    static func monologuePCM() throws -> Data {
        guard let url = Bundle.main.url(forResource: "Monologue-ru", withExtension: "pcm") else {
            throw CallError("Не найден тестовый монолог.")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard (48_000 * 60...48_000 * 100).contains(data.count), data.count.isMultiple(of: 2) else {
            throw CallError("Неверный формат тестового монолога.")
        }
        return data
    }

    static func run(key:String,engine:VoiceEngine,monologue:Bool=false,eleven:String="",textKey:String="",voice:String=elevenVoice,progress:@escaping(String)->Void) async throws -> String {
        guard engine.supportsWarmMicrophone else{throw CallError("Для теста нужна модель с быстрым переключением микрофона.")}
        let pcm=try monologue ? monologuePCM() : ProviderSmoke.rawPCM("ru")
        let flow=Flow(rendersAudio:false,engine:engine);flow.collectsAudio=true;flow.capture=FakeCapture();flow.direction = .outgoing
        let gate=FastTalkCaptureGate(initial:.original);flow.fastGate=gate
        let candidate=Flow(rendersAudio:false,engine:engine)
        let root = VoiceBenchmark.root.appendingPathComponent("fast-talk-" + UUID().uuidString, isDirectory: true)
        let journal = CallMonitor(directory: root.appendingPathComponent("Monitor", isDirectory: true))
        journal.start()
        defer { journal.end(waitForWrites: true) }
        func mark(_ event: CallMonitor.Event, held: Bool) {
            journal.logFlow(event, flow: flow, stats: flow.snapshot(), held: held, subtitles: false,
                            context: .init(direction: .outgoing, engine: engine, phase: flow.phase, fastRoute: flow.fastRoute))
        }
        var complete = false
        defer { if !complete { mark(.fault, held: false) } }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "Real-time synthetic call test")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let slots = CaptureQueuePolicy.slots(packetBytes: 960, cloud: true, outgoingLiveSpeech: true)
        let pair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(slots))
        flow.continuation=pair.continuation
        defer{pair.continuation.finish();flow.close();candidate.close()}
        flow.startLocal(pair.stream,passthrough:true)
        func put(_ data:Data,epoch:UInt64,postRelease:Bool=false)throws{
            guard !flow.isClosed else { throw CallError(flow.status) }
            let packet = CapturedPCM(data:data, routeEpoch:epoch, containsPostReleaseClock:postRelease)
            switch pair.continuation.yield(packet) {
            case .enqueued: break
            case .dropped:
                let stats = flow.snapshot()
                throw CallError(String(format: "Задержка отправки превысила резерв. Отправлено %.1f с, текущая отправка %.2f с, очередь до %.2f с.", stats.sent, stats.pendingSendSeconds, stats.captureQueuePeak))
            case .terminated: throw CallError(flow.status)
            @unknown default: throw CallError("Тестовый поток захвата недоступен.")
            }
        }
        // Stock pre-tap audio is never cloud input; count must remain zero.
        try put(Data(pcm.prefix(960)),epoch:gate.currentEpoch)
        try await Task.sleep(for:.milliseconds(45))
        guard flow.phase == .live,flow.snapshot().sent==0 else{throw CallError("Оригинал не изолирован от облака.")}
        progress("1/3 · Подключаем " + engine.model + " без PCM.")
        let began=ProcessInfo.processInfo.systemUptime
        try await candidate.connect(key:key,language:"en",source:"ru",eleven:eleven,textKey:textKey,voice:voice)
        try candidate.acceptFreshPreparedConnection()
        let handshake=ProcessInfo.processInfo.systemUptime-began
        guard flow.snapshot().sent==0 else{throw CallError("До тапа отправлялся звук.")}
        progress("2/3 · Тап: перенос готового соединения, без переоткрытия захвата.")
        mark(.warmReady, held: false)
        mark(.holdDown, held: true)
        let tap=ProcessInfo.processInfo.systemUptime
        guard flow.beginFastPending(held:true),flow.adoptFastPrepared(candidate) else{throw CallError("Не удалось активировать готовый маршрут.")}
        let activation=ProcessInfo.processInfo.systemUptime-tap
        let epoch=gate.currentEpoch
        let zero=Data(repeating:0,count:960)
        var pos=0
        let clock = ContinuousClock()
        var deadline = clock.now
        while pos<pcm.count{
            try Task.checkCancellation()
            let end=min(pos+960,pcm.count)
            var chunk=Data(pcm[pos..<end]);pos=end
            if chunk.count<960 {chunk.append(Data(repeating:0,count:960-chunk.count))}
            try put(chunk,epoch:epoch)
            if monologue && pos % (48_000 * 10) == 0 {
                flow.checkHealth(now: Date())
                progress("Монолог · " + String(pos / 48_000) + " с из " + String(pcm.count / 48_000))
            }
            // A late timer should not emit a burst of historical synthetic frames.
            deadline = max(deadline.advanced(by: .milliseconds(20)), clock.now.advanced(by: .milliseconds(1)))
            try await clock.sleep(until: deadline)
        }
        mark(.holdUp, held: true)
        guard flow.beginFastDrain() else{throw CallError("Не удалось завершить фразу.")}
        progress("3/3 · Второй тап: завершаем фразу, ждём звук перевода.")
        let drainStart=ProcessInfo.processInfo.systemUptime
        var drained=false
        // A live final paragraph may still be arriving after ten seconds.
        // Distinguish active output from the transport's ten-second stall.
        let tailBudget=engine == .cascade ? 65.0 : monologue ? 40.0 : 20.0
        while ProcessInfo.processInfo.systemUptime-drainStart<tailBudget{
            try Task.checkCancellation()
            try put(zero,epoch:gate.currentEpoch,postRelease:true)
            try await Task.sleep(for:.milliseconds(20))
            let result=flow.fastDrainDisposition(now:ProcessInfo.processInfo.systemUptime)
            if result.ready{drained=true;break}
            if result.expired{break}
        }
        let stats=flow.snapshot(),tail=ProcessInfo.processInfo.systemUptime-drainStart
        guard stats.received>=0.35,!stats.text.isEmpty,let first=stats.firstVoiceLatency else{throw CallError("API не вернул полный голос и текст.")}
        mark(.sample, held: false)
        guard flow.returnFastOriginal(),flow.fastRoute == .original,
              let capture=flow.capture as? FakeCapture,capture.stopCount==0 else{throw CallError("Захват пересоздался на обратном переключении.")}
        let anchors = ["january", "thursday", "september"]
        let missed = anchors.filter { !stats.text.lowercased().contains($0) }
        let meaningsConfirmed = monologue ? missed.isEmpty : ProviderSmoke.translatedArchitectureQuestion(stats.text)
        let passed = drained && meaningsConfirmed && stats.dropped == 0
        if passed { mark(.modeChange, held: false) }
        complete = passed
        let report:[String:Any]=["result":passed ? "PASS":"PARTIAL","monologue":monologue,"source_fixture_translation":stats.text,"meaning_confirmed":meaningsConfirmed,"missed_anchors":monologue ? missed : [],"dropped":stats.dropped,"model":engine.benchmarkID,"handshake_s":handshake,"tap_to_ready_ms":activation*1000,"first_pcm_s":first,"drain_s":tail,"sent_s":stats.sent,"received_s":stats.received,"capture_stops":capture.stopCount,"note":"Synthetic PCM; real API, fake capture, no physical playback."]
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("fast-talk-result.json"),options:.atomic)
        if monologue {
            let anchorsResult = missed.isEmpty ? "3/3 контрольных слов" : "отсутствуют " + missed.joined(separator: ", ")
            let label = passed ? "PASS" : "PARTIAL"
            return label + " · речь " + String(pcm.count / 48_000) + " с · " + anchorsResult
                + String(format: " · первый звук %.2f с · сбросов %d", first, stats.dropped)
        }
        let prefix: String
        if !meaningsConfirmed { prefix = "PARTIAL · полный вопрос об архитектуре не подтверждён" }
        else if !drained { prefix = "PARTIAL · ожидание конца перевода истекло" }
        else if stats.dropped > 0 { prefix = "PARTIAL · есть сбросы аудио" }
        else { prefix = "PASS" }
        return prefix+" · подключение "+String(format:"%.2f с",handshake)+" · тап "+String(format:"%.1f мс",activation*1000)+" · первый PCM "+String(format:"%.2f с",first)+" · захват не пересоздан. Синтетика, без физического вывода."
    }
}
