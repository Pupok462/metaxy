import Foundation

// Native translation-only APIs; all capture/playback inside VoiceLab stays
// 24 kHz mono PCM16. No user speech is sent during setup.
enum ExternalTranslation: String, CaseIterable {
    case gemini, qwen, palabra, palabraDelta2
    var provider:String{switch self{case .gemini:return "Google";case .qwen:return "Alibaba Cloud";case .palabra,.palabraDelta2:return "Palabra"}}
    var credential:String{self == .palabraDelta2 ? "palabra" : rawValue}
    var model:String{switch self{case .gemini:return "gemini-3.5-live-translate-preview";case .qwen:return "qwen3.8-livetranslate-flash-realtime";case .palabra:return "Palabra S2S";case .palabraDelta2:return "Palabra Delta2"}}
    var inputRate:Int{self == .palabra || self == .palabraDelta2 ? 24000:16000}
    var packetBytes:Int{self == .palabra || self == .palabraDelta2 ? 15360:4800}
    var waitsForCreated:Bool{self == .qwen}
    func endpoint(workspace:String)->URL? {
        switch self{
        case .gemini:return URL(string:"wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        case .qwen:
            guard Self.validWorkspace(workspace) else{return nil}
            return URL(string:"wss://"+workspace+".ap-southeast-1.maas.aliyuncs.com/api-ws/v1/realtime?model="+model)
        case .palabra,.palabraDelta2:return URL(string:"wss://streaming.palabra.ai/streaming-api/"+UUID().uuidString.replacingOccurrences(of:"-",with:"")+"/v1/speech-to-speech/stream")
        }
    }
    static func validWorkspace(_ s:String)->Bool{
        !s.isEmpty && s.count<=63 && s.range(of:#"^[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?$"#,options:.regularExpression) != nil
    }
    func request(key:String,workspace:String)throws->URLRequest{
        guard !key.isEmpty, let url=endpoint(workspace:workspace) else{throw CallError("Не указан API-ключ или Workspace ID провайдера.")}
        var req=URLRequest(url:url)
        if self == .gemini {
            // Google supports header authentication, avoiding secrets in URLs.
            req.setValue(key,forHTTPHeaderField:"x-goog-api-key")
        }else{req.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")}
        return req
    }
    func setup(source:String,target:String)->[String:Any]{
        switch self{
        case .gemini:return ["setup":["model":"models/"+model,"inputAudioTranscription":[String:Any](),"outputAudioTranscription":[String:Any](),"generationConfig":["responseModalities":["AUDIO"],"translationConfig":["targetLanguageCode":target,"echoTargetLanguage":true]]]]
        case .qwen:return ["type":"session.update","session":["input_modalities":["audio"],"output_modalities":["text","audio"],"enable_voice_clone":false,"audio":["output":["voice":"Tina"]],"translation":["language":target]]]
        case .palabra,.palabraDelta2:
            var translation:[String:Any]=["target_language":target,"speech_generation":["voice_cloning":false,"voice_id":"default_low"]]
            var pipeline:[String:Any]=["preprocessing":[String:Any](),"transcription":["source_language":source],"allowed_message_types":["translated_transcription","partial_transcription","partial_translated_transcription","validated_transcription"]]
            if self == .palabraDelta2{translation["translation_model"]="delta2";pipeline["translation_queue_configs"]=["global":["min_tempo":0.9,"base_tempo":1.1,"max_tempo":1.3]]}
            pipeline["translations"]=[translation]
            return ["message_type":"set_task","data":["input_stream":["content_type":"audio","source":["type":"ws","format":"pcm_s16le","sample_rate":24000,"channels":1]],"output_stream":["content_type":"audio","target":["type":"ws","format":"pcm_s16le","sample_rate":24000,"channels":1]],"pipeline":pipeline]]
        }
    }
    // Exact 3→2 ratio; each supported 40/100 ms frame is divisible by 3.
    static func to16k(_ pcm:Data)->Data {
        let x=AudioCodec.decode(pcm);var out=[Float]();out.reserveCapacity(x.count*2/3)
        var i=0
        while i+2<x.count{out.append((2*x[i]+x[i+1])/3);out.append((x[i+1]+2*x[i+2])/3);i+=3}
        return AudioCodec.encode(out)
    }
    func append(_ pcm:Data)->[String:Any]{
        let data=(inputRate==16000 ? Self.to16k(pcm):pcm).base64EncodedString()
        switch self{case .gemini:return ["realtimeInput":["audio":["mimeType":"audio/pcm;rate=16000","data":data]]]
        case .qwen:return ["type":"input_audio_buffer.append","audio":data]
        case .palabra,.palabraDelta2:return ["message_type":"input_audio_data","data":["data":data]]}
    }
    func payload(_ e:[String:Any])->[String:Any]{
        if let d=e["data"] as? [String:Any]{return d}
        if let s=e["data"] as? String,let bytes=s.data(using:.utf8),let d=(try? JSONSerialization.jsonObject(with:bytes)) as? [String:Any]{return d}
        return [:]
    }
    func ready(_ e:[String:Any])->Bool{
        switch self{case .gemini:return e["setupComplete"] != nil
        case .qwen:return e["type"] as? String=="session.updated"
        case .palabra,.palabraDelta2:let d=payload(e);return e["message_type"] as? String=="task_status" && d["command"] as? String=="set_task" && d["task_status"] as? String=="running"}
    }
    func serverError(_ e:[String:Any])->Bool{
        // Qwen reports an item-scoped source ASR failure separately from
        // terminal API errors. Other speech/translation may continue; do not
        // discard the active stream because one source transcript failed.
        if self == .qwen && e["type"] as? String=="conversation.item.input_audio_transcription.failed"{return false}
        // Never expose provider error text that might echo credentials/request.
        return e["error"] != nil || e["type"] as? String=="error" || e["message_type"] as? String=="error"
    }
    func normalized(_ e:[String:Any],target:String)throws->[[String:Any]]{
        if serverError(e){throw CallError(provider+" отказал в API-запросе. Проверьте доступ, регион и лимиты.")}
        var out=[[String:Any]]()
        func audio(_ v:Any?){if let s=v as? String,!s.isEmpty,let b=Data(base64Encoded:s),!b.isEmpty,b.count.isMultiple(of:2){out.append(["type":"session.output_audio.delta","delta":s])}}
        func text(_ v:Any?,translated:Bool,space:Bool=false){if let s=v as? String,!s.isEmpty{out.append(["type":translated ? "session.output_transcript.delta":"session.input_transcript.delta","delta":space ? s+" ":s])}}
        switch self{
        case .gemini:
            if e["goAway"] != nil{throw CallError("Google завершает сеанс перевода.")}
            guard let c=e["serverContent"] as? [String:Any] else{return []}
            text((c["inputTranscription"] as? [String:Any])?["text"],translated:false)
            text((c["outputTranscription"] as? [String:Any])?["text"],translated:true)
            if let m=c["modelTurn"] as? [String:Any],let parts=m["parts"] as? [[String:Any]]{for part in parts{
                if let d=part["inlineData"] as? [String:Any]{audio(d["data"])}
            }}
        case .qwen:
            let k=e["type"] as? String
            if k=="response.audio.delta"{audio(e["delta"])}
            if k=="response.audio_transcript.delta"{text(e["delta"],translated:true)}
            if k=="conversation.item.input_audio_transcription.delta"{text(e["delta"],translated:false)}
            if k=="session.finished"{throw CallError("Qwen завершил сеанс.")}
        case .palabra,.palabraDelta2:
            let k=e["message_type"] as? String,d=payload(e)
            if k=="output_audio_data"{audio(d["data"])}
            if k=="translated_transcription"{text((d["transcription"] as? [String:Any])?["text"],translated:true,space:true)}
            if k=="validated_transcription",let tr=d["transcription"] as? [String:Any],(tr["language"] as? String) != target{text(tr["text"],translated:false,space:true)}
            if k=="end_of_stream"{throw CallError("Palabra завершил сеанс.")}
        }
        return out
    }
}

// Capture remains 40ms PCM for the entire direction; this codec-only
// buffer packs provider-specific durations, never replays the previous model.
struct TranslationFrameBuffer {
    private var pending=Data()
    mutating func append(_ data: Data) { pending.append(data) }

    // A timestamped post-release capture frame proves that all earlier speech
    // is present. Finish a partial 200 ms frame immediately with digital silence.
    mutating func padFinalFrame(to size: Int) {
        guard size > 0 else { return }
        let remainder = pending.count % size
        if remainder > 0 { pending.append(Data(repeating: 0, count: size - remainder)) }
    }

    // Only remove a frame when the sender is ready to put it on the wire.
    // A cutover during that send can reframe all remaining bytes in order.
    mutating func take(size: Int) -> Data? {
        guard size > 0, size.isMultiple(of: 2), pending.count >= size else { return nil }
        let frame = Data(pending.prefix(size))
        if pending.count == size {
            pending = Data()
        } else {
            pending.removeFirst(size)
            // Rebase long-running non-aligned input instead of retaining a
            // slice whose start index grows for the lifetime of the call.
            if pending.startIndex >= 48_000 { pending = Data(pending) }
        }
        return frame
    }

    // A prefix may still be retained by a suspended sender. Clearing a shared,
    // nonzero-based Foundation Data slice while keeping capacity can trap.
    mutating func reset(){pending = Data()}
    var count:Int{pending.count}
}

enum LiveModelSwitchPolicy{
    static func canCommit(quietSeconds:Double,pendingVoice:Bool,ready:Bool,active:Bool)->Bool{
        active && ready && quietSeconds>=2.0 && !pendingVoice
    }
}
