import Foundation

// Documented Enterprise-only realtime translation endpoint. Never substitute
// the legacy cascade or claim access simply because an Eleven key exists.
@MainActor final class ElevenNativeExpansion: ExpansionAdapter {
    func connect(in session: URLSession,key:String,target:String,source:String,auxiliaryKey:String) async throws -> URLSessionWebSocketTask {
        guard !key.isEmpty else { throw CallError("ElevenLabs: требуется ключ Enterprise.") }
        var url=URLComponents(string:"wss://api.elevenlabs.io/v1/translation/realtime")!
        url.queryItems = [
            .init(name:"source_language",value:source), .init(name:"target_language",value:target),
            .init(name:"voice_id",value:"21m00Tcm4TlvDq8ikWAM"),
            .init(name:"input_format",value:"pcm_16000"), .init(name:"output_format",value:"pcm_24000"),
            .init(name:"tts_model_id",value:"eleven_v4_turbo"), .init(name:"eagerness",value:"high"),
            .init(name:"enable_logging",value:"false")
        ]
        var request=URLRequest(url:url.url!)
        request.setValue(key,forHTTPHeaderField:"xi-api-key")
        let socket=session.webSocketTask(with:request)
        socket.resume()
        let deadline=Task { try? await Task.sleep(for:.seconds(12)); if !Task.isCancelled {socket.cancel(with:.goingAway,reason:nil)} }
        defer {deadline.cancel()}
        do {
            var created=false
            while !Task.isCancelled {
                let e=try Wire.decode(try await socket.receive())
                try Self.validate(e)
                if e["message_type"] as? String=="session_started" {created=true}
                if created,e["message_type"] as? String=="status",e["status"] as? String=="started" {return socket}
            }
            throw CancellationError()
        } catch {
            socket.cancel(with:.goingAway,reason:nil)
            if let e=error as? CallError {throw e}
            throw CallError("ElevenLabs Native: доступ к Enterprise API не подтверждён.")
        }
    }
    nonisolated func append(_ pcm:Data)throws -> URLSessionWebSocketTask.Message {
        .string(try Wire.encode(["message_type":"input_audio_chunk","audio_base_64":ExternalTranslation.to16k(pcm).base64EncodedString()]))
    }
    static func validate(_ e:[String:Any]) throws {
        let type=e["message_type"] as? String ?? ""
        if ["error","auth_error","rate_limited","queue_overflow","input_error","transcriber_error","translation_error","audio_output_error","quota_exceeded","payment_issue","unaccepted_terms"].contains(type) {
            throw CallError("ElevenLabs Native: API вернул ошибку ("+type+").")
        }
    }
    static func normalized(_ e:[String:Any])throws -> [[String:Any]] {
        try validate(e)
        switch e["message_type"] as? String {
        case "final_transcript":
            if let text=e["text"] as? String,!text.isEmpty{return [["type":"session.input_transcript.delta","delta":text+" "]]}
        case "translation":
            if let text=e["text"] as? String,!text.isEmpty{return [["type":"session.output_transcript.delta","delta":text+" "]]}
        case "audio":
            guard let text=e["data"] as? String,let data=Data(base64Encoded:text),!data.isEmpty,data.count.isMultiple(of:2),
                  (e["sample_rate"] as? Int)==24000 else{throw CallError("ElevenLabs Native: неожиданный формат аудио.")}
            return [["type":"session.output_audio.delta","delta":text]]
        case "status":
            if e["status"] as? String=="stopped"{throw CallError("ElevenLabs Native: сеанс завершён.")}
        default:break
        }
        return []
    }
    func consume(_ message:URLSessionWebSocketTask.Message,flow:Flow) async throws {
        for event in try Self.normalized(Wire.decode(message)){try flow.consumeTranslation(event)}
    }
}
