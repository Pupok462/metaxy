import Foundation
import AVFoundation
import Speech

struct STTSegment: Codable, Sendable {
    var start: Double
    var end: Double
    var text: String
    var words: [STTWord]? = nil
}

struct STTWord: Codable, Sendable {
    var text: String
    var start: Double
    var end: Double
}

struct STTResult: Codable, Sendable {
    var segments: [STTSegment]
    var engine: String
    var language: String
    var text: String { segments.map(\.text).joined(separator: " ") }
}

/// Both dictation and recording processing use this on-device implementation.
/// No SFSpeechRecognizer/network fallback and no invented language detection.
enum AppleSpeechSTT {
    static func prepareLocale(_ identifier: String) async throws {
        guard #available(macOS 26, *) else { throw NSError(domain: "AppleSpeech", code: 1, userInfo: [NSLocalizedDescriptionKey: "Нативное распознавание требует macOS 26 или новее."]) }
        let locale = Locale(identifier: identifier == "auto" ? Locale.current.identifier : identifier)
        if let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            try await prepare([DictationTranscriber(locale: supported, preset: .timeIndexedLongDictation)], install: true)
        } else if SpeechTranscriber.isAvailable, let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            try await prepare([SpeechTranscriber(locale: supported, preset: .timeIndexedTranscriptionWithAlternatives)], install: true)
        } else {
            throw NSError(domain: "AppleSpeech", code: 2, userInfo: [NSLocalizedDescriptionKey: "Apple не поддерживает язык \(identifier) на этом Mac."])
        }
    }
    static func transcribe(_ file: URL, locale identifier: String, installAssets: Bool = false) async throws -> STTResult {
        guard #available(macOS 26, *) else { throw NSError(domain: "AppleSpeech", code: 1, userInfo: [NSLocalizedDescriptionKey: "Нативное распознавание требует macOS 26 или новее."]) }
        return try await transcribeNative(file, locale: identifier, installAssets: installAssets)
    }

    @available(macOS 26, *)
    private static func transcribeNative(_ file: URL, locale identifier: String, installAssets: Bool) async throws -> STTResult {
        let locale = Locale(identifier: identifier == "auto" ? Locale.current.identifier : identifier)
        // System dictation models are already installed on many Macs and support
        // Russian, unlike the current SpeechTranscriber language inventory.
        if let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            let transcriber = DictationTranscriber(locale: supported, preset: .timeIndexedLongDictation)
            try await prepare([transcriber], install: installAssets)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let results = Task {
                var segments: [STTSegment] = []
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { segments.append(segment(text, attributed: result.text, range: result.range)) }
                }
                return STTResult(segments: segments, engine: "apple.dictation", language: supported.identifier)
            }
            return try await finish(file, analyzer: analyzer, results: results)
        }
        if SpeechTranscriber.isAvailable, let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            let transcriber = SpeechTranscriber(locale: supported, preset: .timeIndexedTranscriptionWithAlternatives)
            try await prepare([transcriber], install: installAssets)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let results = Task {
                var segments: [STTSegment] = []
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { segments.append(segment(text, attributed: result.text, range: result.range)) }
                }
                return STTResult(segments: segments, engine: "apple.speech", language: supported.identifier)
            }
            return try await finish(file, analyzer: analyzer, results: results)
        }
        throw NSError(domain: "AppleSpeech", code: 2, userInfo: [NSLocalizedDescriptionKey: "Apple не поддерживает язык \(identifier) на этом Mac. Выбери другой язык или движок в «Модели и подключения»."])
    }

    @available(macOS 26, *)
    private static func segment(_ text: String, attributed: AttributedString, range: CMTimeRange) -> STTSegment {
        let words = attributed.runs.compactMap { run -> STTWord? in
            guard let time = run.audioTimeRange else { return nil }
            let word = String(attributed[run.range].characters)
            guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return STTWord(text: word, start: time.start.seconds, end: CMTimeRangeGetEnd(time).seconds)
        }
        return STTSegment(start: range.start.seconds, end: CMTimeRangeGetEnd(range).seconds,
                          text: text, words: words.isEmpty ? nil : words)
    }

    @available(macOS 26, *)
    private static func prepare(_ modules: [any SpeechModule], install: Bool) async throws {
        guard await AssetInventory.status(forModules: modules) != .installed else { return }
        guard install else { throw NSError(domain: "AppleSpeech", code: 3, userInfo: [NSLocalizedDescriptionKey: "Модель Apple для этого языка ещё не установлена. Скачай её в настройках распознавания."]) }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) { try await request.downloadAndInstall() }
    }

    @available(macOS 26, *)
    private static func finish(_ file: URL, analyzer: SpeechAnalyzer, results: Task<STTResult, Error>) async throws -> STTResult {
        try await withTaskCancellationHandler {
            do {
                let audio = try AVAudioFile(forReading: file)
                if let end = try await analyzer.analyzeSequence(from: audio) { try await analyzer.finalizeAndFinish(through: end) }
                else { try await analyzer.finalizeAndFinishThroughEndOfInput() }
                return try await results.value
            } catch {
                await analyzer.cancelAndFinishNow(); results.cancel()
                throw error
            }
        } onCancel: {
            results.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
