import Foundation

// Only a deterministic, conservative gate on recognized questions/requests.
// It does not assert semantic equivalence; it can reject a real translation
// if provider punctuation is wrong, so only the controlled inbound cascade
// activates this protection. Ordinary declarative clauses remain streamed.
enum TranslationSpeechActGuard {
    enum Kind { case question, request, ordinary }
    static func kind(_ source:String)->Kind {
        let text=source.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if text.contains("?") || text.contains("？") || text.contains("؟"){return .question}
        let question = #"^(?:(?:what|why|how|where|when|who|which|can you|could you|would you|do you|did you|does it|is it|are you|will you|have you|has it|что|почему|как|где|когда|кто|какой|какая|какие|сколько|можешь ли|можете ли|не мог(?:ли)? бы)\b)"#
        if text.range(of:question,options:.regularExpression) != nil{return .question}
        let request = #"^(?:(?:please|tell me|explain|describe|list|name|calculate|show me|write|repeat|give me|расскажи(?:те)?|объясни(?:те)?|назови(?:те)?|перечисли(?:те)?|посчитай(?:те)?|покажи(?:те)?|напиши(?:те)?|повтори(?:те)?|пожалуйста)\b)"#
        return text.range(of:request,options:.regularExpression) != nil ? .request : .ordinary
    }
    static func accepted(source:String,translation:String)->Bool{
        let sourceKind=kind(source)
        if sourceKind == .ordinary{return true}
        let target=translation.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !target.isEmpty else{return false}
        let answer = #"^(?:(?:as an ai|as a language model|sure|certainly|absolutely|of course|yes|no[,.:!]|i can|i will|конечно|безусловно|да[,.:!]|нет[,.:!]|я могу|я не могу|с удовольствием|как (?:ии|искусственный интеллект))\b)"#
        let lower=target.lowercased()
        if lower.range(of:answer,options:.regularExpression) != nil{return false}
        if sourceKind == .question {
            guard target.contains("?") || target.contains("？") || target.contains("؟") else{return false}
            // If the source is a single terminal question, don't allow a
            // second statement after its translated question. Preserves
            // closing quotation punctuation but not an appended answer.
            let questionMarks=CharacterSet(charactersIn:"?？؟")
            let closing=CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"\"'»”’)]"))
            if let lastSource=source.trimmingCharacters(in:closing).unicodeScalars.last,questionMarks.contains(lastSource){
                guard let lastTarget=target.trimmingCharacters(in:closing).unicodeScalars.last,questionMarks.contains(lastTarget) else{return false}
            }
        }
        return true
    }
}
