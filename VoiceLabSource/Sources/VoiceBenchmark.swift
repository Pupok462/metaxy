import Foundation
import AVFoundation

// The test synthesizes a fixed phrase locally and never captures a call or microphone.
final class SpeechCollector: @unchecked Sendable {
    private let lock=NSLock()
    private var continuation:CheckedContinuation<Data,Error>?
    private var bytes=Data()
    init(_ c:CheckedContinuation<Data,Error>){continuation=c}
    func write(_ buffer:AVAudioBuffer){
        guard let pcm=buffer as? AVAudioPCMBuffer else{return}
        if pcm.frameLength==0 {finish();return}
        guard let data=AudioCodec.fromPCM(pcm) else{return}
        lock.lock();if continuation != nil{bytes.append(data)};lock.unlock()
    }
    func finish(_ error:Error?=nil){
        lock.lock();let c=continuation;continuation=nil;let result=bytes;lock.unlock()
        guard let c else{return}
        if let error{c.resume(throwing:error)}
        else if result.count<48_000{c.resume(throwing:CallError("Системный синтезатор не создал тестовую речь."))}
        else{c.resume(returning:result)}
    }
}
@MainActor
enum VoiceBenchmark {
    static var root:URL{FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LiveCallTranslator/VoiceLab",isDirectory:true)}
    static let phrase="Мы развернули RAG сервис на Кубернетес. Задержка на девяносто пятом перцентиле — одна целая семь десятых секунды. Бюджет — три тысячи пятьсот долларов. Как вы оцениваете этот подход?"
    static func synthesize() async throws -> Data{
        let synth=AVSpeechSynthesizer(),utterance=AVSpeechUtterance(string:phrase)
        utterance.voice=AVSpeechSynthesisVoice(language:"ru-RU")
        utterance.rate=0.48
        let data=try await withCheckedThrowingContinuation{(c:CheckedContinuation<Data,Error>) in
            let collector=SpeechCollector(c)
            synth.write(utterance,toBufferCallback:{collector.write($0)})
            Task{try? await Task.sleep(for:.seconds(25));collector.finish(CallError("Таймаут локального синтезатора."))}
        }
        _=synth
        return data
    }
    static func wav(_ pcm:Data)->Data{
        let n=UInt32(pcm.count)
        var data=Data("RIFF".utf8)
        func u32(_ v:UInt32){var x=v.littleEndian;withUnsafeBytes(of:&x){data.append(contentsOf:$0)}}
        func u16(_ v:UInt16){var x=v.littleEndian;withUnsafeBytes(of:&x){data.append(contentsOf:$0)}}
        u32(36+n);data.append(Data("WAVEfmt ".utf8));u32(16);u16(1);u16(1);u32(24000);u32(48000);u16(2);u16(16);data.append(Data("data".utf8));u32(n);data.append(pcm);return data
    }
    static func run(key:String,progress:@escaping (String)->Void) async throws -> String{
        let pcm=try await synthesize()
        try Task.checkCancellation()
        guard pcm.count<48_000*40 else{throw CallError("Слишком длинный тест; отменён для ограничения расходов.")}
        let d=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:d,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try wav(pcm).write(to:d.appendingPathComponent("synthetic-russian.wav"),options:.atomic)
        var lines:[String]=[],results:[[String:Any]]=[]
        for engine in [VoiceEngine.liveTechnical,.translate,.live] {
            try Task.checkCancellation()
            progress("Тестируем "+engine.model+" на одинаковой русской фразе…")
            let flow=Flow(rendersAudio:false,engine:engine);flow.collectsAudio=true
            do{
                try await flow.connect(key:key,language:"en")
                let pair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingNewest(50))
                flow.continuation=pair.continuation
                flow.start(pair.stream)
                var padded=Data(repeating:0,count:48_000/2);padded.append(pcm);let tail=48_000*5
                padded.append(Data(repeating:0,count:tail))
                var offset=0
                let clock=ContinuousClock(),start=clock.now
                while offset<padded.count {
                    try Task.checkCancellation()
                    if flow.isClosed{throw CallError(flow.status)}
                    let end=min(offset+engine.capturePacketBytes,padded.count)
                    let chunk=Data(padded[offset..<end])
                    offset=end
                    try await clock.sleep(until:start.advanced(by:.milliseconds(Int(Double(offset)/48.0))))
                    pair.continuation.yield(CapturedPCM(data:chunk))
                }
                try await Task.sleep(for:.milliseconds(500))
                let stats=flow.snapshot()
                var row:[String:Any]=["model":engine.model,"variant":engine.benchmarkID,"sent_seconds":stats.sent,"received_pcm_seconds":stats.received,"translation":stats.text,"original_transcript":stats.originalText,"unsolicited_audio":flow.spokenBeforeInput,"history_compaction_disabled":flow.compactionDisabled]
                if let lat=stats.firstVoiceLatency{row["first_voiced_output_seconds"]=lat}
                if let lat=stats.firstTextLatency{row["first_text_seconds"]=lat}
                results.append(row)
                if !flow.collectedAudio.isEmpty{try wav(flow.collectedAudio).write(to:d.appendingPathComponent(engine.benchmarkID+".wav"),options:.atomic)}
                let lag=stats.firstVoiceLatency.map{String(format:"%.2f с",$0)} ?? "не получен"
                lines.append("\(engine.benchmarkID): первый голос \(lag); "+(stats.text.isEmpty ? "нет текста" : stats.text))
            }catch{
                results.append(["model":engine.model,"error":error.localizedDescription])
                lines.append(engine.model+": "+error.localizedDescription)
            }
            flow.close()
            if Task.isCancelled{break}
        }
        let m:[String:Any]=["dataset":"synthetic_local_tts","source_text":phrase,"note":"First voiced API output after first voiced packet enqueue; not semantic or headphone latency. Updated model-specific frames; do not directly compare to old packet timing. A synthetic test cannot validate real-call translation quality.","results":results]
        try JSONSerialization.data(withJSONObject:m,options:[.prettyPrinted,.sortedKeys]).write(to:d.appendingPathComponent("results.json"),options:.atomic)
        return lines.joined(separator:"\n")
    }
}
