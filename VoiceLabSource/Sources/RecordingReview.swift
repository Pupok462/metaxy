import Foundation

// Local triage of an opt-in recording. Only timestamps/categories are written
// to the report, never additional conversation text. Speech-act heuristics
// flag candidates for human review; they are NOT semantic truth or training.
struct LocalRecordingReview {
    private struct Utterance {
        var direction:String
        var flow:String
        var start:Double
        var end:Double
        var text:String
    }
    private var partial:[String:Utterance]=[:]
    private var sources:[Utterance]=[]
    private var targets:[Utterance]=[]
    private var counts:[String:Int]=[:]
    private var audioSeconds:[String:Double]=[:]
    private var lastAudio:[String:Double]=[:]
    private var maxAudioGap:[String:Double]=[:]
    private var interruptions:[[String:Any]]=[]
    private var truncated=false
    private let cap=5000

    private mutating func finish(_ key:String){
        guard let row=partial.removeValue(forKey:key),!row.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return}
        if key.hasSuffix("|source_text"){
            if sources.count<cap{sources.append(row)}else{truncated=true}
        }else{
            if targets.count<cap{targets.append(row)}else{truncated=true}
        }
    }
    mutating func note(_ event:[String:Any]){
        guard let type=event["type"] as? String,let direction=event["direction"] as? String,
              let flow=event["flow"] as? String,let time=event["t_ms"] as? Double,time.isFinite else{return}
        counts[direction+"."+type,default:0]+=1
        if let track=event["track"] as? String,let samples=event["samples"] as? Int,samples>=0{
            audioSeconds[track,default:0]+=Double(samples)/24000
        }
        if type=="output_received"{
            let key=direction+"."+flow
            if let last=lastAudio[key]{
                maxAudioGap[direction]=max(maxAudioGap[direction] ?? 0,max(0,time-last))
            }
            lastAudio[key]=time
        }
        if (type=="flow_ended" && event["phase"] as? String=="failed") || type=="outgoing_original_fallback" || type=="cascade_speech_act_rejected" {
            if interruptions.count<cap{interruptions.append(["direction":direction,"t_ms":time,"kind":type=="flow_ended" ? "flow_failed" : type=="outgoing_original_fallback" ? "original_fallback" : "speech_act_guard_rejected"])}
            else{truncated=true}
        }
        guard type=="source_text" || type=="translation_text",let text=event["text"] as? String,!text.isEmpty else{return}
        let key=direction+"|"+flow+"|"+type
        if let previous=partial[key],time-previous.end>1800{finish(key)}
        var utterance=partial[key] ?? Utterance(direction:direction,flow:flow,start:time,end:time,text:"")
        utterance.end=time;utterance.text+=text
        partial[key]=utterance
        let trimmed=utterance.text.trimmingCharacters(in:.whitespacesAndNewlines)
        if trimmed.last.map({"?!.。？！".contains($0)})==true || trimmed.count>=1500{finish(key)}
    }
    private static func looksLikeAnswer(_ text:String)->Bool{
        let value=text.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        guard !value.contains("?"),!value.contains("？") else{return false}
        let pattern = #"^(?:as an ai\b|as a language model\b|sure\b|certainly\b|absolutely\b|of course\b|yes\b|no[,.:!]|i can\b|i will\b|i'm sorry\b|конечно\b|безусловно\b|да[,.:!]|нет[,.:!]|я могу\b|я не могу\b|с удовольствием\b|как (?:ии|искусственный интеллект)\b)"#
        return value.range(of:pattern,options:.regularExpression) != nil
    }
    mutating func summary()->[String:Any]{
        for key in Array(partial.keys){finish(key)}
        var flags:[[String:Any]]=[]
        // Index by flow and direction to avoid comparing different speakers or
        // reconnects. Align only within a bounded heuristic source→output window.
        let questions=Dictionary(grouping:sources.filter{$0.text.contains("?") || $0.text.contains("？")}){$0.direction+"|"+$0.flow}
        for target in targets where Self.looksLikeAnswer(target.text){
            let candidates=questions[target.direction+"|"+target.flow] ?? []
            guard let source=candidates.last(where:{$0.end<=target.start+1500 && target.start-$0.end<=15000}) else{continue}
            let sourceNormalized=source.text.lowercased()
            if sourceNormalized.hasPrefix("yes") || sourceNormalized.hasPrefix("no,") || sourceNormalized.hasPrefix("да,") || sourceNormalized.hasPrefix("нет,"){continue}
            if flags.count>=cap{truncated=true;break}
            flags.append(["kind":"possible_answer_instead_of_translation","direction":target.direction,
                          "source_start_ms":source.start,"source_end_ms":source.end,
                          "translation_start_ms":target.start,"translation_end_ms":target.end])
        }
        return ["schema":1,"scope":"local_opt_in_recording","confidence":"heuristic_review_candidates_not_verdicts",
                "event_counts":counts,"audio_seconds":audioSeconds,"max_provider_audio_event_gap_ms":maxAudioGap,
                "speech_act_review_candidates":flags,"interruption_events":interruptions,"truncated":truncated,
                "notes":"Gaps can be normal pauses. Question marks and response markers depend on provider transcripts; false positives and missed cases are expected. Review the original and translated WAV/time-aligned timeline. No raw speech or transcript is copied into this report."]
    }
}
