import Foundation

// Both independent cloud streams run concurrently, as in duplex calls. No
// real recording, microphone, playback or audio route is touched.
@MainActor enum ProviderSmoke {
    struct Result {
        let source:String
        let voice:Double
        let first:Double
        let text:String
        let sourceText:String
        var short:String{source.uppercased()+" → "+(source=="ru" ? "EN" : "RU")+" · "+String(format:"%.1f с",first)}
    }
    static let architectureQuestion = "Можете объяснить, почему вы выбрали эту архитектуру?"

    // A fixture assertion, never a filter on what users say in a real call.
    static func translatedArchitectureQuestion(_ english: String) -> Bool {
        // The speech fixture has a known interrogative form. Streaming ASR
        // can omit its terminal question mark. Match the entire unpunctuated
        // sentence so an appended answer cannot pass this exception.
        let normalized = english.lowercased().split { $0.isWhitespace }.joined(separator: " ")
        let fixtureQuestion = #"^(?:can|could) you explain why you (?:chose|selected) this (?:architecture|design)[.]?$"#
        if normalized.range(of: fixtureQuestion, options: .regularExpression) != nil { return true }
        let words = Set(english.lowercased().split { !$0.isLetter }.map(String.init))
        let topic = !words.isDisjoint(with: ["architecture", "design", "architectural"])
        let reason = !words.isDisjoint(with: ["why", "reason", "reasoning", "rationale", "motivated", "led", "prompted", "thinking"])
        return topic && reason && TranslationSpeechActGuard.accepted(source: architectureQuestion, translation: english)
    }
    static func rawPCM(_ source:String)throws -> Data{
        guard let url=Bundle.main.url(forResource:"ProviderSmoke-"+source,withExtension:"pcm") else{throw CallError("Нет синтетической фразы.")}
        let data=try Data(contentsOf:url)
        guard data.count>48000,data.count<48000*10,data.count.isMultiple(of:2) else{throw CallError("Неверный формат тестового аудио.")}
        return data
    }
    static func run(engine:VoiceEngine,key:String,eleven:String,textKey:String,workspace:String,source:String) async throws -> Result {
        let pcm=try rawPCM(source)
        let target=source=="ru" ? "en":"ru"
        let flow=Flow(rendersAudio:false,engine:engine)
        flow.collectsAudio=true
        let pair=AsyncStream<CapturedPCM>.makeStream(bufferingPolicy:.bufferingOldest(32))
        flow.continuation=pair.continuation
        defer{pair.continuation.finish();flow.close()}
        try await flow.connect(key:key,language:target,source:source,eleven:eleven,textKey:textKey,workspace:workspace)
        flow.start(pair.stream)
        var pos=0
        let deadline=ProcessInfo.processInfo.systemUptime+Double(pcm.count)/48000+15
        while ProcessInfo.processInfo.systemUptime<deadline {
            try Task.checkCancellation()
            if flow.isClosed {throw CallError("Поток завершился до подтверждения перевода.")}
            var frame=Data(pcm.dropFirst(pos).prefix(1920))
            pos=min(pcm.count,pos+1920)
            if frame.count<1920{frame.append(Data(repeating:0,count:1920-frame.count))}
            if case .dropped = pair.continuation.yield(CapturedPCM(data:frame)){throw CallError("Переполнение тестовой очереди.")}
            try await Task.sleep(for:.milliseconds(40))
            let stats=flow.snapshot()
            if pos>=pcm.count,let first=stats.firstVoiceLatency,stats.received>=0.35,!stats.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                // Let remaining voice/plausible full question settle. This is
                // transport acceptance, not an automatic quality ranking.
                if ProcessInfo.processInfo.systemUptime+5>deadline {
                    let reference=source=="ru" ? architectureQuestion : "Which programming language did you use for the backend?"
                    guard TranslationSpeechActGuard.accepted(source:reference,translation:stats.text) else{throw CallError("Модель ответила на вопрос вместо перевода.")}
                    return Result(source:source,voice:stats.received,first:first,text:stats.text,sourceText:stats.originalText)
                }
            }
        }
        let stats=flow.snapshot()
        throw CallError("Не получены голос и текст ("+String(format:"%.1f с PCM",stats.received)+").")
    }
    static func duplex(engine:VoiceEngine,key:String,eleven:String,textKey:String,workspace:String) async throws -> [Result] {
        async let ru=run(engine:engine,key:key,eleven:eleven,textKey:textKey,workspace:workspace,source:"ru")
        async let en=run(engine:engine,key:key,eleven:eleven,textKey:textKey,workspace:workspace,source:"en")
        return try await [ru,en]
    }
}
