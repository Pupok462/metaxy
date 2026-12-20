import Foundation

// A voice reference is local configuration, never an API credential or a
// bundled personal identifier. Incoming speech retains the standard voice.
struct ElevenVoiceSettings: Equatable {
    static let idKey = "studio.eleven.outgoingVoiceID"
    static let nameKey = "studio.eleven.outgoingVoiceName"
    let id: String
    let name: String

    init(defaults: UserDefaults) {
        let saved = defaults.string(forKey: Self.idKey) ?? ""
        id = Self.validID(saved) ? saved : ""
        name = defaults.string(forKey: Self.nameKey) ?? ""
    }

    init(id: String, name: String) throws {
        let clean = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.isEmpty || Self.validID(clean) else { throw CallError("Проверь Voice ID: допустимы латинские буквы, цифры, дефис и подчёркивание.") }
        self.id = clean
        self.name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func voice(for direction: Direction) -> String {
        direction == .outgoing && !id.isEmpty ? id : elevenVoice
    }

    func save(in defaults: UserDefaults) {
        defaults.set(id, forKey: Self.idKey)
        defaults.set(name, forKey: Self.nameKey)
    }

    static func request(text: String, target: String, key: String, voice: String, ownVoicePreset: Bool) throws -> URLRequest {
        guard validID(voice) else { throw CallError("Некорректный Voice ID ElevenLabs.") }
        let url = requestURL("https://api.elevenlabs.io/v1/text-to-speech/\(voice)/stream",
                             query: [URLQueryItem(name: "output_format", value: "pcm_24000")])
        var payload: [String: Any] = ["text": text, "model_id": "eleven_v4_turbo", "language_code": target]
        if ownVoicePreset { payload["voice_settings"] = ["stability": 0.5, "similarity_boost": 0.75] }
        return try httpRequest(url, header: "xi-api-key", key: key, payload: payload)
    }
}
