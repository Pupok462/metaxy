import Foundation
import AVFoundation
import CryptoKit

/// Imports into the same library as captured calls, without modifying the source.
enum MeetingRecordingImport {
    static let extensions = Set(["wav", "m4a", "mp3", "aif", "aiff", "caf", "mp4", "aac", "flac", "ogg", "opus", "webm", "mov", "mkv", "wma", "m4b", "3gp", "mpeg", "mpg", "avi", "m4v", "wave"])
    static func closed(_ folder: URL) throws -> ClosedCallRecording {
        let manifest = try TranscriptHQDocument.json(folder.appendingPathComponent("manifest.json")).0
        guard manifest["schema_version"] as? Int == 1, manifest["complete"] as? Bool == true,
              manifest["recording_failed"] as? Bool == false,
              let id = (manifest["session_id"] as? String).flatMap(UUID.init(uuidString:)),
              let duration = manifest["duration_ms"] as? Double, duration > 0 else {
            throw CallError("Выбери завершённую запись. Незакрытую или повреждённую запись обрабатывать нельзя.")
        }
        return ClosedCallRecording(sessionID: id, directory: folder, duration: duration / 1000, complete: true)
    }
    static func hash(_ file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file); defer { try? input.close() }
        var digest = SHA256()
        while let data = try input.read(upToCount: 1_048_576), !data.isEmpty { digest.update(data: data) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func captureHashes(_ folder: URL) throws -> [String: String] {
        let manifest = try TranscriptHQDocument.json(folder.appendingPathComponent("manifest.json")).0
        let tracks = manifest["tracks"] as? [[String: Any]] ?? []
        var names = tracks.compactMap { $0["file"] as? String }
        if let original = manifest["original_import"] as? [String: Any], let name = original["file"] as? String { names.append(name) }
        names.append("manifest.json")
        var result: [String: String] = [:]
        for name in names {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                  try folder.appendingPathComponent(name).resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CallError("Некорректный путь к дорожке записи.")
            }
            result[name] = try hash(folder.appendingPathComponent(name))
        }
        return result
    }
    private static func convert(executable: URL, arguments: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
    static func prepare(_ selection: URL, root: URL = SessionRecording.root,
                        externalFFmpeg: URL? = BundledRuntime.externalFFmpeg) throws -> ClosedCallRecording {
        let fm = FileManager.default
        let info = try selection.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
        guard info.isSymbolicLink != true else { throw CallError("Выбери сам файл или папку, а не символическую ссылку.") }
        try SessionRecording.prepareRoot(root)
        if info.isDirectory == true {
            if fm.fileExists(atPath: selection.appendingPathComponent("manifest.json").path) {
                let recording = try closed(selection)
                if selection.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path { return recording }
                // Refuse links before copying a foreign tree into the central library.
                guard let files = fm.enumerator(at: selection, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { throw CallError("Папка недоступна.") }
                for case let file as URL in files {
                    if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { throw CallError("Папка содержит символические ссылки. Выбери аудиофайл отдельно.") }
                }
                let target = root.appendingPathComponent("Импорт-" + recording.sessionID.uuidString, isDirectory: true)
                if fm.fileExists(atPath: target.path) {
                    let existing = try closed(target)
                    guard try captureHashes(selection) == captureHashes(target) else { throw CallError("В библиотеке уже есть другая версия этой записи.") }
                    return existing
                }
                let staging = root.appendingPathComponent(".import-" + UUID().uuidString)
                do {
                    let before = try captureHashes(selection)
                    try fm.copyItem(at: selection, to: staging)
                    guard try captureHashes(staging) == before else { throw CallError("Запись изменилась во время импорта. Повтори после окончания записи.") }
                    try fm.moveItem(at: staging, to: target)
                    return try closed(target)
                } catch { try? fm.removeItem(at: staging); throw error }
            }
            let audio = try fm.contentsOfDirectory(at: selection, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]).filter {
                extensions.contains($0.pathExtension.lowercased())
            }
            guard audio.count == 1 else { throw CallError("В папке нужен manifest.json приложения или один аудиофайл. Для нескольких независимых записей выбирай файлы по одному.") }
            return try prepare(audio[0], root: root, externalFFmpeg: externalFFmpeg)
        }
        guard info.isRegularFile == true else { throw CallError("Выбери аудиозапись или папку встречи.") }
        let checksum = try hash(selection)
        let hex = String(checksum.prefix(32))
        let identifier = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
        let id = UUID(uuidString: identifier)!
        let target = root.appendingPathComponent("Импорт-" + id.uuidString, isDirectory: true)
        if fm.fileExists(atPath: target.path) {
            let existing = try closed(target)
            let manifest = try TranscriptHQDocument.json(target.appendingPathComponent("manifest.json")).0
            guard let original = manifest["original_import"] as? [String: Any], let name = original["file"] as? String,
                  !name.contains("/"), try hash(target.appendingPathComponent(name)) == checksum else {
                throw CallError("Сохранённая копия исходника повреждена. Выбери другую папку для восстановления.")
            }
            return existing
        }
        let staging = root.appendingPathComponent(".import-" + UUID().uuidString)
        try SessionRecording.prepareRoot(staging)
        do {
            let original = staging.appendingPathComponent("Исходник." + selection.pathExtension.lowercased())
            try fm.copyItem(at: selection, to: original)
            guard try hash(original) == checksum else { throw CallError("Исходный файл изменился во время импорта. Повтори после окончания записи.") }
            let wav = staging.appendingPathComponent("incoming-original.wav")
            let ffmpegArguments = ["-nostdin", "-y", "-v", "error", "-i", original.path, "-map", "0:a:0",
                                   "-vn", "-ar", "24000", "-ac", "1", "-c:a", "pcm_s16le", wav.path]
            let bundledFFmpeg = BundledRuntime.root?.appendingPathComponent("ffmpeg")
            let converted: Bool
            if let bundledFFmpeg, fm.isExecutableFile(atPath: bundledFFmpeg.path) {
                converted = try convert(executable: bundledFFmpeg, arguments: ffmpegArguments)
            } else if let externalFFmpeg, (try? convert(executable: externalFFmpeg, arguments: ffmpegArguments)) == true {
                converted = true
            } else {
                if fm.fileExists(atPath: wav.path) { try fm.removeItem(at: wav) }
                converted = try convert(executable: URL(fileURLWithPath: "/usr/bin/afconvert"),
                                        arguments: ["-f", "WAVE", "-d", "LEI16@24000", "-c", "1", original.path, wav.path])
            }
            guard converted else { throw CallError("Не удалось прочитать аудиодорожку файла. Проверь, что файл содержит звук и не повреждён.") }
            let audio = try AVAudioFile(forReading: wav)
            let count = audio.length, duration = Double(count) * 1000 / 24000
            guard count > 0 else { throw CallError("Аудиозапись пустая.") }
            let manifest: [String: Any] = ["schema_version": 1, "session_id": id.uuidString,
                "source": "manual_import", "complete": true, "recording_failed": false,
                "created_at": ISO8601DateFormatter().string(from: Date()), "duration_ms": duration,
                "original_import": ["file": original.lastPathComponent, "sha256": checksum, "name": selection.lastPathComponent],
                "tracks": [["id": "incoming-original", "file": wav.lastPathComponent, "role": "peer_original",
                    "mixed": true, "sample_rate": 24000, "channels": 1, "sample_format": "pcm_s16le", "sample_count": count,
                    "clock_source": "imported_audio_samples", "clock_map": [["sample_start": 0, "sample_end": count, "session_start_ms": 0, "session_end_ms": duration]]]]]
            try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]).write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
            try fm.moveItem(at: staging, to: target)
            return try closed(target)
        } catch {
            // This unique staging directory contains only copies created above.
            try? fm.removeItem(at: staging)
            throw error
        }
    }
}
