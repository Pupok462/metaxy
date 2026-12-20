import Foundation
import CoreAudio

enum ListeningMode: String, CaseIterable, Identifiable {
    case translationOnly, originalAndSubtitles, mixed, muted
    var id: String { rawValue }
    var title: String {
        switch self {
        case .translationOnly: return "Только перевод"
        case .originalAndSubtitles: return "Оригинал + субтитры"
        case .mixed: return "Оригинал + озвучка"
        case .muted: return "Тишина"
        }
    }
    var playsAudio: Bool { self == .translationOnly || self == .mixed }
    var mutesOriginal: Bool { self == .translationOnly || self == .muted }
    func needsCloud(subtitles:Bool)->Bool{playsAudio || subtitles}
    var needsCapture:Bool{self != .originalAndSubtitles}
    var help: String {
        switch self {
        case .translationOnly: return "Слышен только голосовой перевод; оригинал восстанавливается при остановке."
        case .originalAndSubtitles: return "Слышен настоящий голос. Озвучка выключена; субтитры независимы."
        case .mixed: return "Слышны оригинальный голос и его перевод."
        case .muted: return "Оригинальный голос и озвучка выключены; субтитры независимы."
        }
    }
}

enum OutgoingMode:String,CaseIterable,Identifiable {
    case translation, original, muted
    var id:String{rawValue}
    var title:String{switch self{case .translation:return "Перевод";case .original:return "Мой голос";case .muted:return "Тишина"}}
    var needsCloud:Bool{self == .translation}
    var needsMicrophone:Bool{self != .muted}
}

enum StudioPreset:String,CaseIterable,Identifiable {
    case languageCopilot,both,captionsAndMyTranslation,listenOnly,captionsOnly,ordinary
    var id:String{rawValue}
    var title:String{
        switch self {
        case .languageCopilot:return "Языковой помощник"
        case .both:return "Перевод в обе стороны"
        case .captionsAndMyTranslation:return "Субтитры + мой перевод"
        case .listenOnly:return "Слышу перевод, говорю сам"
        case .captionsOnly:return "Только субтитры"
        case .ordinary:return "Обычный разговор"
        }
    }
    var incoming:ListeningMode{self == .both || self == .listenOnly ? .translationOnly : .originalAndSubtitles}
    var outgoing:OutgoingMode{self == .both || self == .captionsAndMyTranslation ? .translation : .original}
    var subtitles:Bool{self == .both || self == .captionsAndMyTranslation || self == .captionsOnly || self == .languageCopilot}
}
enum VoiceProfile:String,CaseIterable,Identifiable {
    case ownVoice, accuracy, balanced, simultaneous, streaming, technical, streamingWS, controlledIncoming, gemini, qwen, palabra, palabraDelta2, soniox, pinch, byteplus, deepl, elevenNative
    var id:String{rawValue}
    static var visibleChoices:[VoiceProfile]{[.accuracy,.technical,.simultaneous,.ownVoice,.streamingWS,.pinch,.qwen,.soniox,.deepl,.byteplus,.elevenNative]}
    var title:String{switch self{case .ownVoice:return "ElevenLabs · свой голос";case .accuracy:return "Точность · GPT-Live";case .balanced:return "Баланс · быстрый вход";case .simultaneous:return "Быстрый · Realtime Translate";case .streaming:return "Потоковый каскад HTTP · 9/10";case .streamingWS:return "Потоковый каскад WS · 9/10";case .technical:return "Технический GPT-Live · рекомендуется";case .controlledIncoming:return "Контроль вопросов · входящий каскад";case .gemini:return "Gemini 3.5 Live Translate";case .qwen:return "Qwen 3.8 LiveTranslate";case .palabra:return "Palabra S2S";case .palabraDelta2:return "Palabra Delta2";case .soniox,.pinch,.byteplus,.deepl,.elevenNative:return ExpansionProvider(rawValue:rawValue)!.model}}
    var detail:String{switch self{
    case .ownVoice:return "Scribe → GPT → ElevenLabs. Исходящий перевод своим голосом; Voice ID задаётся в настройках модели."
    case .soniox,.pinch,.byteplus,.deepl,.elevenNative:return ExpansionProvider(rawValue:rawValue)!.note+"; требуется проверка голоса и текста."
    case .accuracy:return "GPT-Live точный в обе стороны; 49/50 фактов, медиана первого PCM 5,87 с на четырёх тестах."
    case .balanced:return "Входящий Realtime Translate (43/50), исходящий точный GPT-Live (49/50). Раздельные результаты моделей, не оценка гибрида."
    case .simultaneous:return "В тесте live1 первый голос пришёл через 2,11 с. Верно переданы 13 из 14 проверенных деталей. Модель один раз перевела RAG как vote."
    case .gemini:return "Специализированный голосовой перевод Google. Требуется Gemini API key."
    case .qwen:return "Qwen 3.8 LiveTranslate, аудио и текст. Требуется ключ Alibaba и Workspace ID Singapore."
    case .palabra:return "Palabra потоковый перевод. Требуется API key."
    case .palabraDelta2:return "Palabra Delta2, отдельная модель перевода. Требуется API key."
    case .controlledIncoming:return "Входящий Scribe → GPT → Eleven WS: проверка распознанных вопросов и команд до озвучки. Исходящий точный Technical GPT-Live. Медленнее; проверка эвристическая, не гарантия отсутствия ошибок."
    case .technical:return "GPT-Live с техническим словарём: 10/10 по тексту, первый звук 4,13 с (медиана). На 10 синтетических технических репликах; 2 акустических расхождения требуют прослушивания."
    case .streamingWS:return "Scribe v3 Live → потоковый GPT → Eleven v4 Turbo (WebSocket). 9/10 по смыслу, первый звук 6,53 с, хвост 3,04 с (медианы). Синтетический тест; при сбое нет автоматического повтора или перехода на HTTP."
    case .streaming:return "Scribe v3 Live → потоковый GPT → Eleven v4 Turbo (HTTP streaming). 9/10 по смыслу, первый звук 6,14 с, хвост 4,14 с (медианы). Синтетический тест; отдельные очереди."
    }}
    var incoming:VoiceEngine{if self == .ownVoice{return .cascade};if let external=VoiceEngine(rawValue:rawValue),(external.external != nil || external.expansion != nil){return external};return (self == .streamingWS || self == .controlledIncoming) ? .streamingCascadeWS : self == .technical ? .liveTechnical : self == .streaming ? .streamingCascade : self == .accuracy ? .live : .translate}
    var outgoing:VoiceEngine{if self == .ownVoice{return .cascade};if let external=VoiceEngine(rawValue:rawValue),(external.external != nil || external.expansion != nil){return external};return self == .streamingWS ? .streamingCascadeWS : (self == .technical || self == .controlledIncoming) ? .liveTechnical : self == .streaming ? .streamingCascade : self == .simultaneous ? .translate : .live}
}
enum CaptureQueuePolicy{
    static let maxCloudAge=1.25
    static let maxLocalAge=0.45
    // Headroom only, never a prebuffer. A normal outgoing packet goes on
    // the wire immediately. At 24 kHz PCM16 four seconds cost 192 KB.
    static let maxLiveSpeechAge=4.0
    private static func limit(cloud: Bool, outgoingLiveSpeech: Bool) -> Double {
        guard cloud else { return maxLocalAge }
        return outgoingLiveSpeech ? maxLiveSpeechAge : maxCloudAge
    }
    static func packetBytes(engine:VoiceEngine,cloud:Bool)->Int{cloud ? engine.capturePacketBytes : 960}
    static func slots(packetBytes:Int,cloud:Bool,outgoingLiveSpeech:Bool=false)->Int{
        let duration=Double(max(2,packetBytes))/48_000
        // Bound elapsed audio, not number of packets, across every model.
        return max(2,Int(ceil(limit(cloud:cloud, outgoingLiveSpeech:outgoingLiveSpeech)/duration)))
    }
    static func age(_ packet:CapturedPCM,now:Double)->Double{max(0,now-packet.enqueuedAt)}
    static func stale(age:Double,cloud:Bool,outgoingLiveSpeech:Bool=false)->Bool {
        age > limit(cloud:cloud, outgoingLiveSpeech:outgoingLiveSpeech)
    }
}
enum RouteStartupPolicy{
    static func waitForMic(duplex:Bool,connecting:Bool,mic:Device?,speaker:Device?)->Bool{
        guard duplex,connecting,let mic else{return false}
        // Independent built-in/USB capture and headphones need not wait.
        // Bluetooth input or shared audio device may renegotiate output format.
        return mic.transport==kAudioDeviceTransportTypeBluetooth || mic.transport==kAudioDeviceTransportTypeBluetoothLE || mic.uid==speaker?.uid
    }
}
enum RecoveryReason:Equatable{case none, transientNetwork, audioConfiguration, captureBacklog, providerStall
    static func classify(_ error:Error)->RecoveryReason{
        if let failure = error as? ProviderSessionFailure { return failure.recovery }
        if error is AudioConfigurationInterrupted{return .audioConfiguration}
        // Never guess from provider error messages: auth/quota/consent errors must not retry.
        let e=error as NSError
        if e.domain == NSPOSIXErrorDomain {
            let disconnected = [ECONNRESET, EPIPE, ETIMEDOUT, ENOTCONN].contains { Int($0) == e.code }
            return disconnected ? .transientNetwork : .none
        }
        guard e.domain==NSURLErrorDomain else{return .none}
        let retryable:Set<Int>=[URLError.timedOut.rawValue,URLError.networkConnectionLost.rawValue,URLError.notConnectedToInternet.rawValue,URLError.cannotConnectToHost.rawValue,URLError.cannotFindHost.rawValue,URLError.dnsLookupFailed.rawValue]
        return retryable.contains(e.code) ? .transientNetwork : .none
    }
}
struct RetryBudget {
    private(set) var used=0
    private var usedProviderRetry=false
    static let healthySeconds = 60.0
    static let evidenceFreshSeconds = 10.0
    private var healthyConnection: UUID?
    private var healthySince: Double?
    private var lastObservation: Double?
    // Require a continuously observed, live connection. Sleep, stale evidence,
    // a replacement socket or another failure starts the window from zero.
    @discardableResult mutating func observeHealth(_ sample: WebSocketHealthSample?, now: Double) -> Bool {
        guard used > 0, let sample, now >= sample.evidenceAt,
              now - sample.evidenceAt <= Self.evidenceFreshSeconds else {
            healthySince = nil; healthyConnection = nil; lastObservation = nil
            return false
        }
        let continuous = lastObservation.map { now >= $0 && now - $0 <= Self.evidenceFreshSeconds } ?? false
        if healthyConnection != sample.connection || !continuous {
            healthySince = now; healthyConnection = sample.connection
        }
        lastObservation = now
        guard let healthySince, now - healthySince >= Self.healthySeconds else { return false }
        self = RetryBudget()
        return true
    }
    mutating func take(_ reason:RecoveryReason)->Double?{
        guard reason != .none,used<2 else{return nil}
        if reason == .providerStall {guard !usedProviderRetry else{return nil};usedProviderRetry=true}
        healthySince = nil; healthyConnection = nil; lastObservation = nil
        used += 1
        return reason == .audioConfiguration || reason == .captureBacklog ? (used==1 ? 1.2:3.0) : (used==1 ? 2.0:5.0)
    }
}
// Keep provider silence separate from device rendering. The speech detector
// is deliberately conservative: it is a health guard, not a VAD or audio gate.
struct OutputWatchdog {
    static let strongInputLevel = 0.39 // about -34 dBFS; quiet noise is not speech evidence
    private(set) var voicedSeconds=0.0
    private var firstVoiceAt:Double?
    private var lastVoiceAt:Double?
    mutating func noteInput(level:Double,seconds:Double,now:Double){
        guard level>=Self.strongInputLevel else{return}
        noteVoice(seconds:seconds,now:now)
    }
    mutating func noteVoice(seconds:Double,now:Double){
        // Don't accumulate unrelated isolated clicks across long silence.
        if let lastVoiceAt,now-lastVoiceAt>3.0{output()}
        if firstVoiceAt==nil{firstVoiceAt=now}
        lastVoiceAt=now;voicedSeconds+=max(0,seconds)
    }
    mutating func output(){voicedSeconds=0;firstVoiceAt=nil;lastVoiceAt=nil}
    func delayed(now:Double)->Bool{
        guard voicedSeconds>=0.6,let firstVoiceAt else{return false}
        return now-firstVoiceAt>=7
    }
    func expired(now:Double)->Bool{
        // Long strong speech with no translated voice is actionable, not a
        // brief phrase or 12 seconds of silence. Driver stalls have their
        // own independent PlaybackProgress deadline.
        guard voicedSeconds>=10,let firstVoiceAt,let lastVoiceAt,
              now-lastVoiceAt<=3 else{return false}
        return now-firstVoiceAt>=18
    }
}
// Continuous direct translation returns PCM even when silent. An energy
// watchdog must not tear down a healthy stream for room noise/echo or
// a model's linguistic pause. Only missing wire progress can re-open it.
enum OriginalFallbackPolicy {
    static func allowed(active:Bool, cloud:Bool, outgoing:Bool, manual:Bool, enabled:Bool)->Bool {
        active && cloud && outgoing && !manual && enabled
    }
}
enum ProviderProgressPolicy {
    static func mayRetry(expired:Bool, continuousPCM:Bool, wireGap:Double,
                         pendingVoice:Bool=false, translatedTextGap:Double?=nil)->Bool {
        guard expired, continuousPCM, !pendingVoice, wireGap >= 8 else { return false }
        // Target text is evidence of a live translation while voice synthesis
        // catches up. It cannot mask a voice stream that has failed indefinitely.
        if wireGap < 30, let translatedTextGap, translatedTextGap < 3 { return false }
        return true
    }
}

enum RouteSelection {
    static func choose(_ candidates:[Device], selected:String, automatic:Bool, defaultID:AudioDeviceID)->String{
        guard automatic else { return selected }
        return candidates.first(where: { $0.id == defaultID })?.uid
            ?? candidates.first(where: { $0.uid == selected })?.uid
            ?? candidates.first?.uid ?? ""
    }

    static func output(_ devices: [Device], selected: String, automatic: Bool, defaultID: AudioDeviceID) -> String {
        guard automatic else { return selected }
        let available = devices.filter { $0.speaker && !($0.headphones && $0.outputJackConnected == false) }
        return available.first(where: { $0.id == defaultID })?.uid
            ?? available.first(where: { $0.uid == selected })?.uid
            ?? available.first(where: { $0.transport == kAudioDeviceTransportTypeBuiltIn })?.uid
            ?? available.first?.uid ?? ""
    }

    static func canRebindIncoming(phase: Phase, queuedSeconds: Double, waitingForMic: Bool) -> Bool {
        (phase == .waiting || phase == .live) && queuedSeconds == 0 && !waitingForMic
    }

    /// Device changes are explicit and wait for a safe phrase boundary.
    static func liveMicrophoneChangeBlocked(switching: Bool, capturingOwnCaptions: Bool,
                                            interrupting: Bool, heldOrDraining: Bool,
                                            manualMicOpen: Bool, connecting: Bool,
                                            delayedOriginal: Bool, translating: Bool,
                                            drainedTranslation: Bool) -> Bool {
        switching || capturingOwnCaptions || interrupting || heldOrDraining ||
            manualMicOpen || connecting || delayedOriginal || (translating && !drainedTranslation)
    }
}

enum PausePolicy{
    static func modes(incoming:ListeningMode,outgoing:OutgoingMode,manual:Bool,talking:Bool,copilot:Bool=false)->(ListeningMode,OutgoingMode){
        let keepMicMuted=outgoing == .muted || ((manual || copilot) && outgoing == .translation)
        return (incoming == .muted ? .muted : .originalAndSubtitles, keepMicMuted ? .muted : .original)
    }
}

struct TranscriptHistory{
    private(set) var incomingOriginal="",incomingTranslated="",outgoingOriginal="",outgoingTranslated=""
    private(set) var truncated=false
    struct Turn{var direction:Direction;var start:Double;var end:Double;var text:String}
    private(set) var turns:[Turn]=[]
    private var timelineCharacters=0
    private let limit=240_000
    // String.count is O(n); keep running lengths so each delta costs O(delta),
    // not O(whole transcript), on the main actor.
    private var lastTurnCharacters=0
    private var incomingOriginalLength=0,incomingTranslatedLength=0,outgoingOriginalLength=0,outgoingTranslatedLength=0
    private static func add(_ text:String,count:Int,limit:Int,to stream:inout String,length:inout Int,truncated:inout Bool){
        stream+=text;length+=count
        if length>limit{
            // Trim in chunks (to 90 %) so a long call does not re-slice on every delta.
            stream=String(stream.suffix(limit*9/10));length=limit*9/10;truncated=true
        }
    }
    mutating func append(_ text:String,direction:Direction,translated:Bool,seconds:Double=0){
        let count=text.count
        if translated{
            if let last=turns.last,last.direction==direction,seconds-last.end<=2.5, lastTurnCharacters<3500{
                turns[turns.count-1].text+=text;turns[turns.count-1].end=seconds;lastTurnCharacters+=count
            }else{turns.append(Turn(direction:direction,start:seconds,end:seconds,text:text));lastTurnCharacters=count}
            timelineCharacters+=count
            while turns.count>1200 || timelineCharacters>limit{
                guard !turns.isEmpty else{break};timelineCharacters-=turns.removeFirst().text.count;truncated=true
            }
        }
        switch (direction,translated){
        case (.incoming,false):Self.add(text,count:count,limit:limit,to:&incomingOriginal,length:&incomingOriginalLength,truncated:&truncated)
        case (.incoming,true):Self.add(text,count:count,limit:limit,to:&incomingTranslated,length:&incomingTranslatedLength,truncated:&truncated)
        case (.outgoing,false):Self.add(text,count:count,limit:limit,to:&outgoingOriginal,length:&outgoingOriginalLength,truncated:&truncated)
        case (.outgoing,true):Self.add(text,count:count,limit:limit,to:&outgoingTranslated,length:&outgoingTranslatedLength,truncated:&truncated)
        }
    }
    var hasText:Bool{![incomingOriginal,incomingTranslated,outgoingOriginal,outgoingTranslated].allSatisfy{$0.isEmpty}}
    var document:String{
        let sections=[("Собеседник · оригинал",incomingOriginal),("Собеседник · перевод",incomingTranslated),("Я · оригинал",outgoingOriginal),("Я · перевод",outgoingTranslated)]
        let chronology=turns.map{turn in
            let sec=max(0,Int(turn.start)),clock=String(format:"%02d:%02d:%02d",sec/3600,(sec/60)%60,sec%60)
            return "["+clock+"] "+(turn.direction == .incoming ? "Собеседник: " : "Я: ")+turn.text.trimmingCharacters(in:.whitespacesAndNewlines)
        }.joined(separator:"\n")
        return "Metaxy — текст сеанса\n"+(truncated ? "Часть раннего текста превышала буфер и отброшена.\n" : "") +
        "Текст получен от выбранных моделей, возможны ошибки. Режимы без перевода и оригинальная речь без транскрипции не включены.\n\n" +
        ("=== Хронология перевода ===\n"+(chronology.isEmpty ? "(нет переведённого текста)" : chronology)+"\n\n") +
        sections.map{"=== "+$0.0+" ===\n"+($0.1.isEmpty ? "(нет доступного текста)" : $0.1)}.joined(separator:"\n\n")+"\n"
    }
}

enum SubtitleText {
    static func outgoing(mode:OutgoingMode,duplex:Bool,phase:Phase,fallback:Bool,text:String,status:String)->String {
        guard duplex else{return "Виртуальный микрофон выключен"}
        if phase == .failed{return status.isEmpty ? "Исходящий поток недоступен" : status}
        if fallback{return "Собеседнику передаётся твой оригинальный голос. Перевод на паузе."}
        switch mode {
        case .muted:return "Микрофон выключен"
        case .original:return "Передаётся твой голос без перевода. Текст недоступен."
        case .translation:
            if phase == .connecting{return "Подключаем перевод твоего голоса…"}
            if phase == .suspended || phase == .idle{return "Перевод выключен"}
            return text.isEmpty ? "Говори — здесь появится перевод твоей речи" : tail(text,limit:240)
        }
    }
    static func tail(_ text: String, limit: Int = 220) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard limit > 0, trimmed.count > limit else { return limit > 0 ? trimmed : "" }
        let tail = trimmed.suffix(limit)
        if trimmed[trimmed.index(before: tail.startIndex)].isWhitespace {
            return String(tail).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Avoid starting halfway through a word, without dropping languages without spaces.
        if let boundary = tail.firstIndex(where: { $0.isWhitespace }), tail.distance(from: tail.startIndex, to: boundary) < min(35, limit / 3) {
            return String(tail[boundary...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(tail)
    }
}

struct LatencyWindow {
    private var values:[Double]=[]
    private var cursor=0
    private let capacity=256
    mutating func observe(_ value:Double){
        guard value.isFinite,value>=0 else{return}
        if values.count<capacity{values.append(value)}
        else{values[cursor]=value;cursor=(cursor+1)%capacity}
    }
    var p95:Double{
        guard !values.isEmpty else{return 0}
        let sorted=values.sorted()
        return sorted[min(sorted.count-1,Int(ceil(Double(sorted.count)*0.95))-1)]
    }
}
// Aggregate stage timing without audio/text recording. Numeric allowlist only.
struct CascadeStageTelemetry {
    static let keys=["asr_partial_to_commit_ms","asr_last_revision_to_commit_ms","fragment_hold_ms","mt_queue_ms","mt_first_clause_ms","mt_total_ms","tts_queue_ms","tts_first_audio_ms","tts_total_ms"]
    private var windows:[String:LatencyWindow]=[:]
    private(set) var counts:[String:Int]=[:]
    private(set) var failures=0
    mutating func note(event:String,fields:[String:Any]){
        if event=="cascade_stage_failure"{failures+=1}
        for key in Self.keys {
            guard let value=fields[key] as? Double,value.isFinite,value>=0 else{continue}
            windows[key,default:LatencyWindow()].observe(value)
            counts[key,default:0]+=1
        }
    }
    func p95(_ key:String)->Double?{windows[key]?.p95}
    var report:String{
        let values=Self.keys.compactMap{k in p95(k).map{String(format:"%@ p95 %.0f мс (n=%d)",k,$0,counts[k] ?? 0)}}
        return values.isEmpty && failures==0 ? "" : "каскад: "+values.joined(separator:"; ")+"; сбои этапов \(failures)"
    }
}
enum DiagnosticFailure: String {
    case originalFIFOOverflow, originalRender, captureBacklog, captureEnded, captureDevice
    case missingFrames, routeUnavailable, audioConfiguration, playbackStalled, localStartup, other
    case fastPendingBufferFull, fastConnectionTimeout
    case cloudSend, cloudReceive, providerRejected, providerClosed, unexpectedDelegation, providerStalled, providerRender

    func translationRecovery(error: Error?) -> RecoveryReason {
        if let failure = error as? ProviderSessionFailure { return failure.recovery }
        switch self {
        case .cloudReceive, .cloudSend:
            if let error {
                return RecoveryReason.classify(error)
            }
            return .transientNetwork
        case .fastConnectionTimeout, .providerClosed: return .transientNetwork
        case .providerStalled: return .providerStall
        case .captureBacklog, .fastPendingBufferFull: return .captureBacklog
        default: return .none
        }
    }
}
struct FlowStats {
    var originalFIFO = (current: 0.0, peak: 0.0)
    var diagnosticFailure: DiagnosticFailure?
    var failureRoute: FastTalkRoute?
    var transportErrorCode: Int?
    var sent:Double=0, received:Double=0
    var providerVoicedSeconds = 0.0, pendingSendSeconds = 0.0
    var inputLevel:Double=0, outputLevel:Double=0
    var lastFrame:Date?=nil, lastOutput:Date?=nil
    var renderedVoice:Bool=false
    var dropped:Int=0
    var queue:Double=0
    var text=""
    var originalText=""
    var firstVoiceLatency:Double?=nil
    var firstRenderLatency:Double?=nil
    var compactedSilence:Double=0
    var captureQueueAge:Double=0,captureQueuePeak:Double=0,sendPeak:Double=0,captureQueueP95:Double=0,sendP95:Double=0
    var firstTextLatency:Double?=nil
    var telemetry=FlowTelemetry()
    var cascadeTelemetry=CascadeStageTelemetry()
    var connectionSeconds:Double?=nil
    var playbackDrains=0, playbackShortRefills=0
    var playbackMaxShortGap:Double=0
    var providerAudioGap:Double=0
}
enum Phase:Equatable {
    case idle, connecting, waiting, live, failed, suspended
}
enum HealthPolicy {
    static func issue(phase:Phase,elapsed:Double,routeAlive:Bool,mutedOriginal:Bool,untranslatedSpeech:Double)->String?{
        guard phase == .live || phase == .waiting else{return nil}
        if !routeAlive{return "Аудиоустройство отключено."}
        if elapsed > (phase == .waiting ? 8 : 5){return "Не поступают аудиофреймы. Проверьте звонок или микрофон."}
        if mutedOriginal && untranslatedSpeech>10{return "Входящая речь есть, но слышимый перевод не возвращается."}
        return nil
    }
}
