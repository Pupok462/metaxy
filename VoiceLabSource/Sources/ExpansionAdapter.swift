import Foundation

// One adapter instance per direction and connection. The physical route and
// capture loop are owned by Flow; providers may only supply transport events.
@MainActor protocol ExpansionAdapter: AnyObject {
    func connect(in session: URLSession, key: String, target: String, source: String, auxiliaryKey: String) async throws -> URLSessionWebSocketTask
    nonisolated func append(_ pcm: Data) throws -> URLSessionWebSocketTask.Message
    func consume(_ message: URLSessionWebSocketTask.Message, flow: Flow) async throws
    var pendingVoice: Bool { get }
    func start(flow: Flow)
    func stop()
}
extension ExpansionAdapter {
    var pendingVoice: Bool { false }
    func start(flow: Flow) {}
    func stop() {}
}

enum ExpansionProvider: String, CaseIterable {
    case soniox, pinch, byteplus, deepl, elevenNative
    var provider: String {
        switch self {
        case .soniox: return "Soniox"
        case .pinch: return "Pinch"
        case .byteplus: return "BytePlus"
        case .deepl: return "DeepL"
        case .elevenNative: return "ElevenLabs"
        }
    }
    var model: String {
        switch self {
        case .soniox: return "Soniox STT v6 + TTS v2"
        case .pinch: return "Pinch Relay 2"
        case .byteplus: return "BytePlus Seed LiveInterpret 2.0"
        case .deepl: return "DeepL Voice"
        case .elevenNative: return "ElevenLabs Realtime Translation"
        }
    }
    var credential: String { self == .elevenNative ? "eleven" : rawValue }
    var packetBytes: Int { self == .deepl ? 4800 : 1920 }
    var note: String {
        switch self {
        case .soniox: return "Потоковый перевод текста + собственный TTS · платный API"
        case .pinch: return "Прямой перевод · стартовые кредиты"
        case .byteplus: return "Прямой перевод · отдельный доступ BytePlus"
        case .deepl: return "Прямой перевод · платный Voice API"
        case .elevenNative: return "Прямой перевод · Enterprise"
        }
    }
    @MainActor func make() throws -> any ExpansionAdapter {
        switch self {
        case .soniox: return SonioxExpansion()
        case .pinch: return PinchExpansion()
        case .byteplus:
            #if VOICELAB_BYTEPLUS
            return try BytePlusExpansionFactory.make()
            #else
            throw CallError("BytePlus: точная protobuf-схема ещё не подтверждена.")
            #endif
        case .deepl: return DeepLExpansion()
        case .elevenNative: return ElevenNativeExpansion()
        }
    }
}

// Signed/presigned URLs and provider error payloads can contain credentials;
// keep UI errors fixed and discard raw provider bodies.
enum ExpansionSafety {
    static func localized(_ provider: ExpansionProvider, error: Error) -> CallError {
        if let error = error as? CallError { return error }
        let code = (error as NSError).code
        return CallError(provider.provider + ": соединение не подтверждено (код \(code)). Проверьте доступ, лимит и сеть.")
    }
}
