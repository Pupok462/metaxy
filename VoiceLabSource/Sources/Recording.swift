import Foundation
import Darwin

enum Track: String, CaseIterable {
    case incomingOriginal="incoming-original", incomingTranslation="incoming-translation"
    case outgoingOriginal="outgoing-original", outgoingTranslation="outgoing-translation"
}
enum Direction:String {case incoming,outgoing
    var original:Track { self == .incoming ? .incomingOriginal : .outgoingOriginal }
    var translated:Track { self == .incoming ? .incomingTranslation : .outgoingTranslation }
}

// 24 kHz, mono, signed little-endian PCM. The header is periodically repaired,
// so an interrupted session remains recoverable from the actual audio bytes.
final class WAVTrack {
    private let file:FileHandle
    private(set) var bytes:UInt64=0
    private var lastHeader:UInt64=0
    init(url:URL)throws{
        guard FileManager.default.createFile(atPath:url.path,contents:Self.header(0),attributes:[.posixPermissions:0o600]) else{throw CallError("Не удалось создать WAV.")}
        file=try FileHandle(forWritingTo:url);try file.seekToEnd()
    }
    static func header(_ size:UInt32)->Data {
        var d=Data()
        func txt(_ s:String){d.append(Data(s.utf8))}
        func u32(_ n:UInt32){var x=n.littleEndian;withUnsafeBytes(of:&x){d.append(contentsOf:$0)}}
        func u16(_ n:UInt16){var x=n.littleEndian;withUnsafeBytes(of:&x){d.append(contentsOf:$0)}}
        txt("RIFF");u32(36+size);txt("WAVE");txt("fmt ");u32(16);u16(1);u16(1);u32(24000);u32(48000);u16(2);u16(16);txt("data");u32(size)
        return d
    }
    func append(_ data:Data)throws{
        guard data.count%2==0, bytes+UInt64(data.count)<UInt64(UInt32.max-36) else{throw CallError("Некорректные данные WAV.")}
        try file.write(contentsOf:data);bytes+=UInt64(data.count)
        if bytes-lastHeader>=96_000 {try checkpoint()}
    }
    func checkpoint()throws {
        try file.seek(toOffset:0);try file.write(contentsOf:Self.header(UInt32(bytes)));try file.seek(toOffset:44+bytes);lastHeader=bytes
    }
    func close()throws {try checkpoint();try file.synchronize();try file.close()}
}

struct ClosedCallRecording: Equatable {
    var sessionID: UUID
    var directory: URL
    var duration: TimeInterval
    var complete: Bool
}

final class SessionRecording:@unchecked Sendable {
    static var root:URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LiveCallTranslator/Recordings",isDirectory:true) }
    /// Call recordings hold other participants' voices and transcripts.
    /// Keep them private to this user and out of Time Machine/iCloud backups.
    static func prepareRoot(_ root:URL=SessionRecording.root)throws {
        let fm=FileManager.default
        try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:root.path)
        var url=root;var values=URLResourceValues();values.isExcludedFromBackup=true
        try? url.setResourceValues(values)
    }
    /// Moves session folders older than the retention window to the Trash
    /// (recoverable), never hard-deletes. Only folders that carry a manifest
    /// written by this recorder are touched.
    @discardableResult
    static func pruneExpired(in root:URL=SessionRecording.root, now:Date=Date(), maxAgeDays:Int?=nil,
                             defaults:UserDefaults = .standard,
                             remove:(URL)throws->Void={ try FileManager.default.trashItem(at:$0,resultingItemURL:nil) })->[URL] {
        let fm=FileManager.default
        let maxAgeDays = maxAgeDays ?? RecordingRetention.stored(in: defaults).rawValue
        guard maxAgeDays>0,let items=try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.creationDateKey,.isDirectoryKey],options:[.skipsHiddenFiles]) else{return []}
        let cutoff=now.addingTimeInterval(-Double(maxAgeDays)*86_400)
        var removed:[URL]=[]
        for item in items {
            guard let v=try? item.resourceValues(forKeys:[.creationDateKey,.isDirectoryKey]),v.isDirectory==true,
                  let created=v.creationDate,created<cutoff,
                  let data = try? Data(contentsOf: item.appendingPathComponent("manifest.json")),
                  let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  manifest["complete"] as? Bool == true else{continue}
            // Share the processor's advisory lock so an old meeting being
            // processed cannot move out from underneath the running job.
            let lock = open(item.appendingPathComponent(".voicelab.lock").path, O_RDWR | O_CREAT, 0o600)
            guard lock >= 0 else { continue }
            defer { flock(lock, LOCK_UN); close(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { continue }
            if (try? remove(item)) != nil {removed.append(item)}
        }
        return removed
    }
    /// Non-finite numbers make JSONSerialization raise an uncatchable
    /// Objective-C exception; telemetry must never crash the session.
    static func jsonSafe(_ value:Any)->Any {
        switch value {
        case let d as Double: return d.isFinite ? d : NSNull()
        case let f as Float: return f.isFinite ? f : NSNull()
        case let dict as [String:Any]: return dict.mapValues(jsonSafe)
        case let array as [Any]: return array.map(jsonSafe)
        default: return value
        }
    }
    let directory:URL
    let sessionID: UUID
    let started: Double
    private var clockMaps: [Track: [[String: Any]]] = [:]
    private var clockSources: [Track: String] = [:]
    private let created=ISO8601DateFormatter().string(from:Date())
    private let queue=DispatchQueue(label:"translator.recording",qos:.utility)
    private let slots=DispatchSemaphore(value:256)
    private var tracks:[Track:WAVTrack]=[:]
    private let timeline:FileHandle
    private var liveText: FileHandle?
    private var textSequence = 0
    private var closed=false
    private var failed=false
    private var failureReason: String?
    private let overloadLock=NSLock()
    private var overloadReported=false
    private var metadata:[String:Any]
    private var metrics:[String:[Double]]=[:]
    private var review=LocalRecordingReview()
    var onError:(@Sendable(String)->Void)?
    init(directory root:URL=SessionRecording.root, metadata:[String:Any], started: Double = ProcessInfo.processInfo.systemUptime)throws {
        self.started = started
        self.sessionID = (metadata["session_id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let fm=FileManager.default
        try Self.prepareRoot(root)
        let directory=root.appendingPathComponent(ISO8601DateFormatter().string(from:Date()).replacingOccurrences(of:":",with:"-")+"-"+UUID().uuidString.prefix(8),isDirectory:true)
        self.directory=directory
        try fm.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        self.metadata=metadata
        let url=directory.appendingPathComponent("timeline.jsonl")
        do {
            guard fm.createFile(atPath:url.path,contents:nil,attributes:[.posixPermissions:0o600]) else{throw CallError("Не удалось создать журнал записи.")}
            timeline=try FileHandle(forWritingTo:url)
        } catch { try? fm.removeItem(at:directory); throw error }
        do {
            try manifest(complete:false)
        }catch{try? timeline.close();for track in tracks.values{try? track.close()};try? fm.removeItem(at:directory);throw error}
        // Expired sessions go to the Trash off the audio and main paths.
        DispatchQueue.global(qos:.background).async{ Self.pruneExpired(in:root) }
    }
    func nowMS()->Double{(ProcessInfo.processInfo.systemUptime-started)*1000}
    private func manifest(complete:Bool)throws {
        var m=metadata;m["created_at"]=created;m["complete"]=complete;m["recording_failed"]=failed;m["sample_rate"]=24000;m["channels"]=1;m["source"]=metadata["source"] ?? "real_live_session";m["version"]=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "development"
        m["schema_version"] = 1; m["session_id"] = sessionID.uuidString
        if let failureReason { m["recording_error"] = failureReason }
        m["artifacts"] = ["timeline": "timeline.jsonl", "live_text": "live-text.jsonl",
                          "metrics": "metrics.json", "capture_review": "review.json",
                          "transcript": "transcript.json", "workflow": "processors"]
        m["duration_ms"] = max(nowMS(), clockMaps.values.flatMap { $0 }.compactMap { $0["session_end_ms"] as? Double }.max() ?? 0)
        m["tracks"] = tracks.keys.sorted { $0.rawValue < $1.rawValue }.map { track -> [String: Any] in
            var info: [String: Any] = ["id": track.rawValue, "file": track.rawValue + ".wav", "role": Self.role(track),
             "sample_rate": 24000, "channels": 1, "sample_format": "pcm_s16le", "sample_count": tracks[track]!.bytes / 2,
             "clock_map": clockMaps[track] ?? [], "clock_source": clockSources[track] ?? "unknown"]
            if track == .incomingTranslation || track == .outgoingTranslation {
                info["clock_status"] = "unknown"; info["clock_map"] = []
                info["clock_source"] = "playback_callback_nominal"
                info["clock_reason"] = "playback_rate_or_callback_alignment_unproven"
            }
            return info
        }
        m["track_seconds"]=Dictionary(uniqueKeysWithValues:tracks.map{($0.key.rawValue,Double($0.value.bytes)/48000)})
        let data=try JSONSerialization.data(withJSONObject:Self.jsonSafe(m),options:[.prettyPrinted,.sortedKeys])
        let url=directory.appendingPathComponent("manifest.json")
        try data.write(to:url,options:.atomic);try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    private func log(_ event:[String:Any])throws {
        let safe=Self.jsonSafe(event)
        guard JSONSerialization.isValidJSONObject(safe) else{throw CallError("Некорректное событие записи.")}
        var data=try JSONSerialization.data(withJSONObject:safe,options:[.sortedKeys]);data.append(10);try timeline.write(contentsOf:data)
        if let type = event["type"] as? String, ["source_text", "translation_text"].contains(type),
           let text = event["text"] as? String, !text.isEmpty {
            if liveText == nil {
                let url = directory.appendingPathComponent("live-text.jsonl")
                guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CallError("Не удалось сохранить текст встречи.") }
                liveText = try FileHandle(forWritingTo: url)
            }
            textSequence += 1
            var row = event
            row["schema_version"] = 1; row["session_id"] = sessionID.uuidString
            row["id"] = "live-\(textSequence)"; row["kind"] = type == "translation_text" ? "translation" : "source"
            row["received_at_ms"] = event["t_ms"]
            row["timing_status"] = "receipt_only"; row["audio_alignment"] = "unknown"
            var bytes = try JSONSerialization.data(withJSONObject: Self.jsonSafe(row), options: [.sortedKeys])
            bytes.append(10); try liveText?.write(contentsOf: bytes)
        }
        review.note(event)
        for key in ["queue_ms","server_lag_ms","send_ms","capture_queue_ms","first_render_ms","playback_completion_ms","trimmed_silence_ms","rtt_ms"] + CascadeStageTelemetry.keys {
            if let n=event[key] as? Double,n.isFinite,let dir=event["direction"] as? String{metrics[dir+"."+key,default:[]].append(n)}
        }
    }
    private func report(_ message:String){
        guard !failed else{return}
        failed=true;failureReason=message
        try? log(["type":"recording_failed", "t_ms":nowMS(), "error":message])
        try? manifest(complete:false);onError?(message)
    }
    /// A capture error has already reached the session. Persist it without
    /// notifying onError again, which would re-enter the session pause path.
    func noteCaptureFailure(_ message: String) {
        queue.async { [self] in
            guard !closed, failureReason == nil else { return }
            failed = true; failureReason = message
            try? log(["type": "recording_failed", "t_ms": nowMS(), "error": message])
            try? manifest(complete: false)
        }
    }
    static func role(_ track: Track) -> String {
        switch track {
        case .outgoingOriginal: return "self_original"
        case .incomingOriginal: return "peer_original"
        case .outgoingTranslation: return "self_translation"
        case .incomingTranslation: return "peer_translation"
        }
    }
    func event(_ type:String,direction:Direction,flow:String,fields:[String:Any]=[:],track:Track?=nil,pcm:Data?=nil,
               pcmStartUptime: Double? = nil, clockSource: String = "unknown") {
        var e=fields;e["type"]=type;e["direction"]=direction.rawValue;e["flow"]=flow;e["t_ms"]=nowMS()
        // The live audio path never waits for disk. Stop and flag recording on overload.
        guard slots.wait(timeout:.now()) == .success else{
            overloadLock.lock();let first = !overloadReported;overloadReported=true;overloadLock.unlock()
            if first{queue.async{[weak self] in self?.report("Запись прервана: хранилище не успевает записывать аудио.")}}
            return
        }
        queue.async{[self,e] in
            defer{slots.signal()}
            guard !closed,!failed else{return}
            do{
                var row=e
                if let track,let pcm,!pcm.isEmpty {
                    let writer: WAVTrack
                    if let existing = tracks[track] { writer = existing }
                    else {
                        writer = try WAVTrack(url: directory.appendingPathComponent(track.rawValue + ".wav"))
                        tracks[track] = writer
                    }
                    row["track"]=track.rawValue;row["offset_samples"]=writer.bytes/2;row["samples"]=pcm.count/2
                    if track == .incomingTranslation || track == .outgoingTranslation {
                        try writer.append(pcm)
                        try log(row)
                        return
                    }
                    let count = pcm.count / 2, offset = Int(writer.bytes / 2)
                    let previousEnd = clockMaps[track]?.last?["session_end_ms"] as? Double ?? 0
                    let synthetic = (metadata["source"] as? String)?.hasPrefix("synthetic") == true
                    guard let sourceTime = pcmStartUptime ?? (synthetic ? started + previousEnd / 1000 : nil), sourceTime.isFinite else {
                        throw CallError("Нет временной метки аудио: " + track.rawValue)
                    }
                    let capturedBegin = (sourceTime - started) * 1000
                    row["capture_start_ms"] = capturedBegin
                    guard capturedBegin >= -1, capturedBegin >= previousEnd - 1 else { throw CallError("Перекрытие часов аудио: " + track.rawValue) }
                    let begin = max(0, capturedBegin)
                    if begin < previousEnd, let last = clockMaps[track]?.indices.last {
                        // Hardware timestamps and nominal PCM duration differ slightly.
                        // Bound that rounding at the previous packet's tail, rather than
                        // shifting every new timestamp forward and accumulating drift.
                        // All samples and real gaps remain intact; larger overlaps fail.
                        guard let previousStart = clockMaps[track]?[last]["session_start_ms"] as? Double,
                              begin > previousStart else { throw CallError("Перекрытие часов аудио: " + track.rawValue) }
                        clockMaps[track]?[last]["session_end_ms"] = begin
                        row["previous_clock_tail_adjustment_ms"] = previousEnd - begin
                    }
                    let end = begin + Double(count) / 24
                    try writer.append(pcm)
                    clockMaps[track, default: []].append(["sample_start": offset, "sample_end": offset + count,
                        "session_start_ms": begin, "session_end_ms": end])
                    clockSources[track] = pcmStartUptime == nil ? "synthetic_pcm_clock" : clockSource
                }
                try log(row)
            }catch{report("Ошибка сохранения записи: "+error.localizedDescription)}
        }
    }
    /// The caller owns this exact recording; never enumerate or remove siblings.
    func discard(trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        _ = finish()
        try trash(directory)
    }
    @discardableResult func finish(captureFailed: Bool = false)->Bool{
        queue.sync {
            guard !closed else{return !failed}
            closed=true
            if captureFailed { failed = true }
            for track in tracks.values {do{try track.close()}catch{failed=true}}
            try? timeline.synchronize();try? timeline.close()
            do { try liveText?.synchronize(); try liveText?.close() } catch { failed = true }
            var summary:[String:Any]=[:]
            for (key,items) in metrics where !items.isEmpty {
                let x=items.sorted()
                func quantile(_ q:Double)->Double{x[min(x.count-1,Int(Double(x.count-1)*q))]}
                summary[key]=["n":x.count,"p50":quantile(0.5),"p95":quantile(0.95),"max":x.last!]
            }
            summary["notes"]="Server timing is stream alignment, not semantic phrase-to-phrase latency. Completion is a local render callback, not an acoustic measurement."
            do {
                let url=directory.appendingPathComponent("metrics.json")
                try JSONSerialization.data(withJSONObject:Self.jsonSafe(summary),options:[.prettyPrinted,.sortedKeys]).write(to:url,options:.atomic)
                try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
                let reviewURL=directory.appendingPathComponent("review.json")
                do {
                    let summary=review.summary()
                    try JSONSerialization.data(withJSONObject:Self.jsonSafe(summary),options:[.prettyPrinted,.sortedKeys]).write(to:reviewURL,options:.atomic)
                    try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:reviewURL.path)
                } catch { /* Review failure never marks the recording failed. */ }
                try manifest(complete:!failed)
            }catch{failed=true;onError?("Не удалось завершить запись. WAV сохранены частично.")}
            return !failed
        }
    }
}
