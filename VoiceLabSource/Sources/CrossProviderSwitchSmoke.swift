import Foundation

/// Synthetic duplex transport regression. Does not open physical devices.
/// The same per-direction capture identity stays attached to a Flow for
/// Technical → Realtime → Pinch → Technical. Output must be observed in
/// every stage; this is not a semantic or mouth-to-ear latency benchmark.
@MainActor enum CrossProviderSwitchSmoke {
    struct Stage: Codable {
        var direction: String
        var model: String
        var receivedSeconds: Double
        var textCharacters: Int
        var sentSeconds: Double
        var boundary: String
        var captureStops: Int
    }
    struct Summary: Codable {
        var result: String
        var stages: [Stage]
        var note: String = "Synthetic stock speech, independent directions, no physical capture or output."
    }

    static func run(openAI: String, pinch: String, progress: @escaping (String) -> Void) async throws -> String {
        guard !openAI.isEmpty, !pinch.isEmpty else { throw CallError("Нужны ключи OpenAI и Pinch.") }
        guard ProviderValidation.stored(engine:.pinch,key:pinch) else { throw CallError("Сначала проверьте Pinch в обе стороны.") }
        let dir=VoiceBenchmark.root.appendingPathComponent("cross-provider-switch-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        // Progress contains only model IDs/stock direction, no credentials,
        // raw provider errors, or live-call material.
        async let ru=direction(source:"ru",openAI:openAI,pinch:pinch,progress:progress)
        async let en=direction(source:"en",openAI:openAI,pinch:pinch,progress:progress)
        do {
            let stages=try await ru + en
            guard stages.count == 8 else { throw CallError("Не все этапы проверки завершены.") }
            let report=Summary(result:"PASS",stages:stages)
            let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
            let path=dir.appendingPathComponent("switch-result.json")
            try encoder.encode(report).write(to:path,options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
            return "PASS: 8 этапов RU↔EN · Technical → Realtime → Pinch → Technical · один захват на направление. "+path.path
        } catch {
            let report=Summary(result:"FAIL",stages:[])
            let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
            try? encoder.encode(report).write(to:dir.appendingPathComponent("switch-result.json"),options:.atomic)
            // Do not echo potentially sensitive vendor diagnostics.
            throw CallError("Синтетический двусторонний тест не завершился; проверьте этап в журнале. "+dir.path)
        }
    }

    private static func direction(source:String,openAI:String,pinch:String,progress:@escaping(String)->Void) async throws -> [Stage] {
        let target=source == "ru" ? "en" : "ru"
        let pcm=try ProviderSmoke.rawPCM(source)
        let flow=Flow(rendersAudio:false,engine:.liveTechnical);flow.collectsAudio=true
        let capture=FakeCapture();flow.capture=capture
        let id=ObjectIdentifier(capture)
        let pair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(32))
        flow.continuation=pair.continuation
        var silence:Task<Void,Never>?
        defer{silence?.cancel();pair.continuation.finish();flow.close()}
        let zero=Data(repeating:0,count:1920)
        func feed(_ data:Data) async throws {
            let clock=ContinuousClock(), start=clock.now
            var p=0
            while p<data.count {
                try Task.checkCancellation()
                guard !flow.isClosed else{throw CallError("Поток закрылся.")}
                let n=min(p+1920,data.count)
                var frame=Data(data[p..<n]);p=n
                if frame.count<1920{frame.append(Data(repeating:0,count:1920-frame.count))}
                guard case .enqueued=pair.continuation.yield(CapturedPCM(data:frame)) else{throw CallError("Очередь переполнена.")}
                try await clock.sleep(until:start.advanced(by:.milliseconds(Int(Double(p)*1000/48000))))
            }
        }
        let plans:[VoiceEngine]=[.liveTechnical,.translate,.pinch,.liveTechnical]
        var result=[Stage]()
        try await flow.connect(key:openAI,language:target,source:source)
        flow.start(pair.stream)
        for (i,engine) in plans.enumerated() {
            try Task.checkCancellation()
            var boundary="initial"
            if i>0 {
                progress(source.uppercased()+" → "+target.uppercased()+" · готовим "+engine.title)
                let next=Flow(rendersAudio:false,engine:engine)
                defer{next.close()}
                silence=Task{
                    while !Task.isCancelled && !flow.isClosed {
                        _=pair.continuation.yield(CapturedPCM(data:zero))
                        try? await Task.sleep(for:.milliseconds(40))
                    }
                }
                let key=engine == .pinch ? pinch : openAI
                try await next.connect(key:key,language:target,source:source)
                let start=ProcessInfo.processInfo.systemUptime
                var chosen:SwitchBoundary?
                repeat {
                    chosen=flow.switchBoundary(waited:ProcessInfo.processInfo.systemUptime-start)
                    if chosen == nil{try await Task.sleep(for:.milliseconds(80))}
                } while chosen == nil && ProcessInfo.processInfo.systemUptime-start<12
                guard let chosen else{throw CallError("Не удалось выбрать границу.")}
                do{try await next.probePreparedConnection()}
                catch{
                    next.resetPreparedTransport()
                    try await next.connect(key:key,language:target,source:source)
                    try next.acceptFreshPreparedConnection()
                }
                guard flow.usePreparedConnection(next,boundary:chosen),flow.engine==engine,
                      flow.capture.map({ObjectIdentifier($0)})==id,capture.stopCount==0
                else{throw CallError("Не сохранён захват.")}
                boundary=chosen.rawValue
                silence?.cancel();_ = await silence?.result;silence=nil
            }
            progress(source.uppercased()+" → "+target.uppercased()+" · этап "+String(i+1)+": "+engine.title)
            try await feed(pcm)
            // Allow full translated speech and event stream to settle. This
            // deliberately conservative timeout is not a latency score.
            try await feed(Data(repeating:0,count:48000*12))
            let snapshot=flow.snapshot()
            guard snapshot.received>=0.35,!snapshot.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  !flow.isClosed,capture.stopCount==0 else{
                progress(source.uppercased()+" · FAIL: "+engine.title+" (PCM "+String(format:"%.2f",snapshot.received)+" c; текст "+String(snapshot.text.count)+" символов)")
                throw CallError("Нет полного результата этапа.")
            }
            result.append(Stage(direction:source+"→"+target,model:engine.benchmarkID,receivedSeconds:snapshot.received,
                                textCharacters:snapshot.text.count,sentSeconds:snapshot.sent,boundary:boundary,captureStops:capture.stopCount))
        }
        flow.close()
        guard capture.stopCount==1 else{throw CallError("Захват закрыт не ровно один раз.")}
        return result
    }
}
