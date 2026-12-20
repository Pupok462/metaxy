import Foundation
let elevenVoice="JBFqnCBsd6RMkjVDRZzb" // Official API example voice, no cloning.
let elevenTerms=["RAG","PostgreSQL","Kubernetes","FastAPI","Redis","LLM","API","MCP","CI/CD","p95","latency","fallback mechanism","hybrid search","vector database","production","multi-agent","agentic AI","embedding","Reranker","Docker","WebSocket","Python","LangGraph","OpenTelemetry","LangChain","Pydantic AI","TypeScript","coding agent","agent harness","agent loop","Open GEO","OpenGEO","function calling","evaluation","distributed tracing"]
func requestURL(_ host:String,query:[URLQueryItem])->URL{var c=URLComponents(string:host)!;c.queryItems=query;return c.url!}
func wsRequest(_ url:URL,key:String)->URLRequest{var r=URLRequest(url:url);r.setValue(key,forHTTPHeaderField:"xi-api-key");return r}
func httpRequest(_ url:URL,header:String,key:String,payload:[String:Any])throws->URLRequest{
    var r=URLRequest(url:url);r.httpMethod="POST";r.setValue(key,forHTTPHeaderField:header);r.setValue("application/json",forHTTPHeaderField:"Content-Type");r.httpBody=try JSONSerialization.data(withJSONObject:payload);return r
}

@MainActor func translate(_ source:String,previous:String,target:String,key:String,session:URLSession)async throws->String{
    let language=VoiceEngine.languageName(target)
    let instruction="Translate only CURRENT spoken text into "+language+". Act exclusively as simultaneous interpreter, never answer the content. Preserve meaning, first person, technical terms, names, numbers, negative statements, uncertainty, speech self-corrections. Use previous context to resolve meanings, never repeat it. No extra commentary."
    let u=URL(string:"https://api.openai.com/v1/responses")!
    let payload:[String:Any]=["model":"gpt-4.1-mini","instructions":instruction,"input":"PREVIOUS: "+String(previous.suffix(1600))+"\nCURRENT: "+source,"max_output_tokens":512,"store":false]
    let (d,res)=try await session.data(for:httpRequest(u,header:"Authorization",key:"Bearer "+key,payload:payload))
    let status=(res as? HTTPURLResponse)?.statusCode ?? -1
    guard status==200,let obj=try JSONSerialization.jsonObject(with:d) as? [String:Any],let output=obj["output"] as? [[String:Any]] else{throw CallError("OpenAI text translation HTTP \(status)")}
    let text=output.compactMap{$0["content"] as? [[String:Any]]}.flatMap{$0}.compactMap{$0["text"] as? String}.joined().trimmingCharacters(in:.whitespacesAndNewlines)
    guard !text.isEmpty else{throw CallError("Empty translation")}
    return text
}
@MainActor func synth(_ text:String,target:String,key:String,session:URLSession,voice:String=elevenVoice,emit:(Data) async throws ->Void)async throws {
    try await StreamingVoiceProvider.synthesize(text, target: target, key: key, session: session,
                                                voice: voice, ownVoicePreset: true, emit: emit)
}
struct ClauseBoundary {
    var elapsed = 0.0, quiet = 0.0
    var speech = false
    mutating func append(seconds: Double, speaking: Bool) -> Bool {
        if speaking { speech = true; quiet = 0 } else { quiet += seconds }
        elapsed += seconds
        guard elapsed >= 7 || (speech && elapsed >= 2.6 && quiet >= 0.45) else { return false }
        self = ClauseBoundary()
        return true
    }
}

// A key-up seals input, not the ASR/MT/TTS work already admitted by the hold.
struct CascadeTurnProgress {
    private(set) var commits = 0
    private(set) var phrases = 0
    private(set) var finalCommitPrepared = false
    var pendingWork: Bool { commits > 0 || phrases > 0 }
    var finished: Bool { finalCommitPrepared && !pendingWork }
    mutating func sentCommit(final: Bool) {
        commits += 1
        finalCommitPrepared = finalCommitPrepared || final
    }
    mutating func receivedCommit(hasText: Bool) {
        commits = max(0, commits - 1)
        if hasText { phrases += 1 }
    }
    mutating func completedPhrase() { phrases = max(0, phrases - 1) }
}

@MainActor final class Cascade {
    let target:String, eleven:String, textKey:String, session:URLSession, voice:String
    var boundary = ClauseBoundary()
    private(set) var turn = CascadeTurnProgress()
    var worker: Task<Void,Never>?
    let queue = AsyncStream<String>.makeStream(bufferingPolicy:.bufferingOldest(6))
    init(target:String,eleven:String,textKey:String,session:URLSession,voice:String=elevenVoice) {
        self.target=target;self.eleven=eleven;self.textKey=textKey;self.session=session;self.voice=voice
    }
    func request(source:String) -> URLRequest {
        var q = ["model_id":"scribe_v3_live","audio_format":"pcm_16000","commit_strategy":"manual","no_verbatim":"false","multilang_mode":"true"].map { URLQueryItem(name:$0.key,value:$0.value) }
        if source != target { q.append(URLQueryItem(name:"language_code",value:source)) }
        q += elevenTerms.map{URLQueryItem(name:"keyterms",value:$0)}
        return wsRequest(requestURL("wss://api.elevenlabs.io/v1/speech-to-text/realtime",query:q),key:eleven)
    }
    func prepareCommit(sampleCount: Int, level: Double, finishing: Bool = false) -> Bool {
        guard !turn.finalCommitPrepared else { return false }
        var commit = boundary.append(seconds: Double(sampleCount)/24000, speaking: level>0.35)
        // Give Scribe a real segment even for a short hold or a release just
        // after an automatic commit. Only sealed silence is appended here.
        if finishing && !commit && boundary.elapsed >= 0.3 {
            boundary = ClauseBoundary()
            commit = true
        }
        if commit { turn.sentCommit(final: finishing) }
        return commit
    }

    func audio(_ pcm:Data,level:Double) -> [String:Any] {
        // Capture always delivers 1,440 mono frames per packet. Area-average 3:2.
        let a = AudioCodec.decode(pcm)
        var mono = [Float]();mono.reserveCapacity(a.count*2/3)
        for i in stride(from:0,to:a.count-2,by:3) {
            mono.append((2*a[i]+a[i+1])/3);mono.append((a[i+1]+2*a[i+2])/3)
        }
        let commit=prepareCommit(sampleCount:a.count,level:level)
        return ["message_type":"input_audio_chunk","sample_rate":16000,"audio_base_64":AudioCodec.encode(mono).base64EncodedString(),"commit":commit]
    }
    static func segment(_ e:[String:Any]) throws -> String? {
        let kind=e["message_type"] as? String ?? ""
        if kind.contains("error") || kind.contains("exceeded") || kind.contains("limited") || kind.contains("unaccepted") || e["error"] != nil {throw CallError("Scribe: "+kind)}
        guard kind=="committed_transcript",let s=e["text"] as? String else{return nil}
        let trimmed=s.trimmingCharacters(in:.whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    func receive(_ event:[String:Any],flow:Flow)throws {
        let source=try Self.segment(event)
        if event["message_type"] as? String == "committed_transcript" {
            turn.receivedCommit(hasText: source != nil)
        }
        guard let source else{return}
        try flow.consumeTranslation(["type":"session.input_transcript.delta","delta":source+" "])
        if case .dropped=queue.continuation.yield(source){throw CallError("Перевод отстал на шесть фраз. Поток остановлен.")}
    }
    func start(flow:Flow) {
        worker=Task{[weak flow] in
            var previous=""
            do {
                for await phrase in queue.stream {
                    try Task.checkCancellation()
                    guard let flow,!flow.isClosed else{return}
                    let result=try await translate(phrase,previous:previous,target:target,key:textKey,session:session)
                    try Task.checkCancellation()
                    previous=String((previous+" "+phrase).suffix(1600))
                    try flow.consumeTranslation(["type":"session.output_transcript.delta","delta":result+" "])
                    if flow.rendersAudio || flow.collectsAudio {
                        try await synth(result,target:target,key:eleven,session:session,voice:voice){pcm in
                            while (flow.playback?.queuedSeconds ?? 0)>2 {try await Task.sleep(for:.milliseconds(50))}
                            try Task.checkCancellation()
                            try flow.consumeTranslation(["type":"session.output_audio.delta","delta":pcm.base64EncodedString()])
                        }
                    }
                    turn.completedPhrase()
                }
            } catch {if !Task.isCancelled {flow?.failure(error)}}
        }
    }
    func stop(){queue.continuation.finish();worker?.cancel();worker=nil}
}
