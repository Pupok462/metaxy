import Foundation

// Real cloud protocol test with neutral synthetic audio and a fake capture
// identity. No physical device, no meeting, no microphone, no recording.
@MainActor enum LiveSwitchSmoke {
    static func run(key:String,progress:@escaping(String)->Void) async throws -> String{
        guard let url=Bundle.main.url(forResource:"SwitchSmoke",withExtension:"wav") else{throw CallError("Нет синтетического тестового WAV.")}
        let wav=try Data(contentsOf:url)
        guard wav.count>44,wav.count<48_000*20, String(data:wav.prefix(4),encoding:.ascii)=="RIFF" else{throw CallError("Неверный тестовый WAV.")}
        let pcm=Data(wav.dropFirst(44))
        let flow=Flow(rendersAudio:false,engine:.liveTechnical);flow.collectsAudio=true
        let fake=FakeCapture();flow.capture=fake
        var flowError=""
        flow.onFailure={flowError=$0}
        let pair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(32))
        flow.continuation=pair.continuation
        let next=Flow(rendersAudio:false,engine:.translate)
        var silenceTask:Task<Void,Never>?
        defer{silenceTask?.cancel();pair.continuation.finish();next.close();flow.close()}
        func feed(_ data:Data,into active:Flow?=nil,using continuation:AsyncStream<CapturedPCM>.Continuation?=nil)async throws{
            let active=active ?? flow
            let continuation=continuation ?? pair.continuation
            let clock=ContinuousClock(),begin=clock.now
            var offset=0
            while offset<data.count{
                try Task.checkCancellation()
                guard !active.isClosed else{throw CallError("Контрольный поток остановился.")}
                let end=min(offset+1920,data.count)
                var chunk=Data(data[offset..<end])
                if chunk.count<1920{chunk.append(Data(repeating:0,count:1920-chunk.count))}
                guard case .enqueued=continuation.yield(CapturedPCM(data:chunk)) else{throw CallError("Контрольная очередь не приняла PCM.")}
                offset=end
                try await clock.sleep(until:begin.advanced(by:.milliseconds(Int(Double(offset)*1000/48000))))
            }
        }
        progress("1/3 · Подключаем Technical; синтетический PCM.")
        try await flow.connect(key:key,language:"en",source:"ru")
        flow.start(pair.stream)
        try await feed(pcm)
        try await feed(Data(repeating:0,count:48000*7))
        let first=flow.snapshot()
        guard first.received>0,!first.text.isEmpty else{throw CallError("Technical не вернул голос и текст в тестовом окне.")}
        let originalID=ObjectIdentifier(fake)
        let invalid=Flow(rendersAudio:false,engine:.translate)
        guard !flow.usePreparedConnection(invalid),flow.engine == .liveTechnical,fake.stopCount==0 else{throw CallError("Отвергнутый кандидат изменил рабочий поток.")}
        progress("2/3 · Одновременно открываем GPT Realtime Translate; старый поток активен.")
        silenceTask=Task{
            while !Task.isCancelled{
                _=pair.continuation.yield(CapturedPCM(data:Data(repeating:0,count:1920)))
                try? await Task.sleep(for:.milliseconds(40))
            }
        }
        try await next.connect(key:key,language:"en",source:"ru")
        try Task.checkCancellation()
        let deadline=ProcessInfo.processInfo.systemUptime+5
        while !flow.switchBoundaryReady && ProcessInfo.processInfo.systemUptime<deadline{try await Task.sleep(for:.milliseconds(80))}
        try await next.probePreparedConnection()
        guard flow.usePreparedConnection(next),flow.engine == .translate,fake.stopCount==0,
              flow.capture.map({ObjectIdentifier($0)})==originalID else{throw CallError("Не пройдена проверка передачи соединения без пересоздания захвата.")}
        silenceTask?.cancel();_ = await silenceTask?.result;silenceTask=nil
        progress("3/3 · Новый поток получает ту же синтетическую речь через постоянный захват.")
        try await feed(pcm)
        try await feed(Data(repeating:0,count:48000*14))
        let second=flow.snapshot()
        let status="sent "+String(format:"%.2f",second.sent)+"s, PCM "+String(format:"%.2f",second.received)+"s, text "+String(second.text.count)+" chars, stops "+String(fake.stopCount)+", phase "+String(describing:flow.phase)
        guard second.received>0,!second.text.isEmpty,fake.stopCount==0 else{
            let root=VoiceBenchmark.root.appendingPathComponent("hot-switch-failure-"+UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            var report:[String:Any]=["result":"FAIL","old_sent":first.sent,"old_received":first.received,"old_text_chars":first.text.count,"new_sent":second.sent,"new_received":second.received,"new_text_chars":second.text.count,"capture_stop_count":fake.stopCount,"phase":String(describing:flow.phase),"flow_error":flowError]
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("switch-result.json"),options:.atomic)
            flow.close()
            // Fresh-socket control distinguishes hot-switch defects from provider
            // output format or test-fixture issues. Still synthetic, no hardware.
            progress("Новая модель не дала полного вывода; проверяем её отдельным свежим соединением.")
            let fresh=Flow(rendersAudio:false,engine:.translate);fresh.collectsAudio=true
            let freshPair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(32))
            fresh.continuation=freshPair.continuation
            defer{freshPair.continuation.finish();fresh.close()}
            do{
                try await fresh.connect(key:key,language:"en",source:"ru")
                fresh.start(freshPair.stream)
                try await feed(pcm,into:fresh,using:freshPair.continuation)
                try await feed(Data(repeating:0,count:48000*12),into:fresh,using:freshPair.continuation)
                let f=fresh.snapshot();report["fresh_sent"]=f.sent;report["fresh_received"]=f.received;report["fresh_text_chars"]=f.text.count
            }catch{report["fresh_error"]="Свежая сессия не прошла."}
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("switch-result.json"),options:.atomic)
            throw CallError("Новая модель не подтвердила вывод: "+status)
        }
        flow.close()
        guard fake.stopCount==1 else{throw CallError("Захват должен закрыться ровно один раз.")}
        let result:[String:Any]=["result":"PASS","capture_identity_preserved":true,"rejected_unconnected_candidate_preserved_original":true,
            "capture_stop_count_at_switch":0,"capture_stop_count_after_close":1,"technical_audio_seconds":first.received,"translate_audio_seconds":second.received,
            "technical_text_received":!first.text.isEmpty,"translate_text_received":!second.text.isEmpty,
            "note":"Real API synthetic PCM test, fake capture, no physical playback or live-call proof."]
        let root=VoiceBenchmark.root.appendingPathComponent("hot-switch-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let path=root.appendingPathComponent("switch-result.json")
        try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:path,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
        return "PASS: Technical → GPT Realtime Translate. Оба вернули аудио и текст. Захват не пересоздан, неподготовленный кандидат отклонён. Проверка синтетическая; реальный звук не воспроизводился."
    }
}
