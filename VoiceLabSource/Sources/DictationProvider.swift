import Foundation
import AppKit
import ApplicationServices

/// A successful start means
/// actual capture has begun; stop must finish capture even when text delivery
/// fails. Providers own microphone permissions and insertion into the target.
@MainActor protocol DictationProvider: AnyObject {
    var onFailure: ((String) -> Void)? { get set }
    func start() async throws
    func stop() async throws
}

enum DictationState: Equatable {
    case unavailable, idle, starting, active, stopping, failed(String)
    var isActive: Bool { self == .active }
    var isBusy: Bool { self == .starting || self == .stopping }
}

@MainActor final class DictationSession {
    private let provider: (any DictationProvider)?
    private(set) var state: DictationState { willSet { onChange?() } }
    var onChange: (() -> Void)?
    var onFailure: ((String) -> Void)?

    init(provider: (any DictationProvider)? = nil) {
        self.provider = provider
        state = provider == nil ? .unavailable : .idle
        provider?.onFailure = { [weak self] message in
            self?.state = .failed(message); self?.onFailure?(message)
        }
    }

    /// Returns feedback rather than inventing an active state without an engine.
    @discardableResult func toggle() async -> String? {
        guard let provider else { return "Выбери подключение для диктовки в «Модели и подключения»." }
        guard !state.isBusy else { return nil }
        if state.isActive {
            state = .stopping
            do { try await provider.stop(); state = .idle; return nil }
            catch { let message = error.localizedDescription; state = .failed(message); return message }
        }
        state = .starting
        do {
            try await provider.start()
            // Capture can fail asynchronously while start is suspended. Its
            // failure must survive a late successful return from the provider.
            if state == .starting { state = .active }
            return nil
        }
        catch { let message = error.localizedDescription; state = .failed(message); return message }
    }
}

/// Insert only into the same focused, editable field captured at start. If the
/// user changed focus or Accessibility is unavailable, leave a clipboard result.
@MainActor final class DictationTextTarget {
    private let element: AXUIElement?
    init() {
        var focused: CFTypeRef?
        if AXIsProcessTrusted(), AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let field = unsafeBitCast(focused, to: AXUIElement.self)
            var subrole: CFTypeRef?
            AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
            element = (subrole as? String) == kAXSecureTextFieldSubrole ? nil : field
        } else { element = nil }
    }
    func deliver(_ text: String) -> Bool {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        guard let element else { return false }
        var focused: CFTypeRef?, settable = DarwinBoolean(false)
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFEqual(element, focused),
              AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }
}

@MainActor final class ConfiguredDictationProvider: DictationProvider {
    var onFailure: ((String) -> Void)?
    private let configuration: () throws -> STTConfiguration
    private let microphone: () -> Device?
    private let feedback: (String, String) -> Void
    private let capture = CameraMic()
    private var writer: WAVTrack?
    private var consumer: Task<Void, Never>?
    private var audio: URL?
    private var runtime: STTRuntime?
    private var target: DictationTextTarget?
    private var captureError: String?

    init(configuration: @escaping () throws -> STTConfiguration, microphone: @escaping () -> Device?,
         feedback: @escaping (String, String) -> Void) {
        self.configuration = configuration; self.microphone = microphone; self.feedback = feedback
    }
    func start() async throws {
        guard consumer == nil else { throw CallError("Диктовка уже записывает звук.") }
        let config = try configuration()
        let engine = try STTRuntime(configuration: config, credential: config.keychainReference.map { KeyStore.loadProvider($0) } ?? "")
        guard let device = microphone() else { throw CallError("Выбери физический микрофон в настройках.") }
        target = DictationTextTarget()
        if config.adapter == .appleSpeech {
            feedback("Готовим диктовку", "Проверяем модель Apple для выбранного языка")
            try await AppleSpeechSTT.prepareLocale(config.locale)
        }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LiveCallTranslator/Dictation")
        try SessionRecording.prepareRoot(folder)
        let file = folder.appendingPathComponent(UUID().uuidString + ".wav")
        let writer = try WAVTrack(url: file)
        self.writer = writer; audio = file; runtime = engine; captureError = nil
        let pair = AsyncStream<CapturedPCM>.makeStream(bufferingPolicy: .bufferingOldest(256))
        consumer = Task { [weak self] in
            for await packet in pair.stream {
                do { try writer.append(packet.data) }
                catch { self?.captureFailed(error.localizedDescription); break }
            }
            do { try writer.close() }
            catch { self?.captureFailed(error.localizedDescription) }
        }
        do {
            try await capture.start(device: device, continuation: pair.continuation,
                onOverflow: { [weak self] in Task { @MainActor in self?.captureFailed("Не удалось сохранить диктовку без потери звука.") } },
                onError: { [weak self] message in Task { @MainActor in self?.captureFailed(message) } })
            if let captureError { throw CallError(captureError) }
            feedback("Диктовка включена", "Нажми ещё раз, чтобы получить текст")
        } catch {
            capture.stop(); pair.continuation.finish(); await consumer?.value; consumer = nil; self.writer = nil
            throw error
        }
    }
    private func captureFailed(_ message: String) {
        guard captureError == nil else { return }
        captureError = message; capture.stop()
        onFailure?(message)
        // Clear the completed consumer before allowing another start; failed
        // audio remains recoverable in the private Dictation folder.
        Task { [weak self] in
            guard let self else { return }
            await consumer?.value; consumer = nil; writer = nil
        }
    }
    func stop() async throws {
        capture.stop(); await consumer?.value; consumer = nil; writer = nil
        if let captureError { throw CallError(captureError) }
        guard let audio, let runtime else { throw CallError("Нет записи для распознавания.") }
        feedback("Распознаём диктовку", "Запись завершена")
        let result = try await runtime.transcribe(audio)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { feedback("Речь не найдена", "Можно попробовать ещё раз") }
        else {
            let inserted = target?.deliver(text) ?? false
            feedback(inserted ? "Текст вставлен" : "Текст скопирован", inserted ? "Копия также в буфере обмена" : "Вставь его в нужное поле: ⌘V")
        }
        // Delete only this successful operation's disposable microphone file.
        try? FileManager.default.removeItem(at: audio)
        self.audio = nil; self.runtime = nil; target = nil
    }
}
