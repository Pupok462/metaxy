import AppKit
import CoreAudio
import ApplicationServices

/// Devices observed on active input streams of the selected app and its helpers.
/// An empty HAL result is inconclusive, even if the system default is BlackHole.
enum CallInputRoute: String {
    case unknown, virtualOnly, otherInput, mixed

    static func classify(_ groups: [[AudioObjectID]], expected: AudioObjectID?) -> Self {
        guard let expected, !groups.isEmpty else { return .unknown }
        let observed = Set(groups.joined())
        if observed.contains(where: { $0 != expected }) {
            return observed.contains(expected) ? .mixed : .otherInput
        }
        return observed.contains(expected) && !groups.contains(where: { $0.isEmpty }) ? .virtualOnly : .unknown
    }

    static func observe(_ source: Source, expected: AudioObjectID?,
                        snapshot: (Source) -> [SharedLoopbackSafety.Reader]? = { CallInputSnapshot.observe($0) }) -> Self {
        guard let readers = snapshot(source),
              !readers.contains(where: { $0.owner == .unknown }) else { return .unknown }
        return classify(readers.filter { $0.owner == .selected }.map(\.devices), expected: expected)
    }

    func label(device: String) -> String {
        switch self {
        case .otherInput: return "Другой вход · выбери " + device
        case .mixed: return "Несколько входов · проверь " + device
        case .unknown: return "Вход звонка не подтверждён"
        case .virtualOnly: return "Вход звонка · " + device
        }
    }

    func message(device: String, app: String? = nil) -> String {
        if app == "com.openai.codex" || app == "com.openai.chat" {
            let setting = "ChatGPT → Настройки → Голос → Микрофон: " + device
            switch self {
            case .unknown: return "Вход звонка пока не подтверждён. " + setting
            case .otherInput, .mixed: return "Обнаружен другой микрофон. " + setting
            case .virtualOnly: break
            }
        }
        switch self {
        case .virtualOnly: return "Вход приложения звонка · " + device
        case .otherInput: return "Приложение использует другой вход. Выбери " + device + " в самом звонке."
        case .mixed: return "У приложения несколько входов. Проверь, что в звонке выбран " + device + "."
        case .unknown: return "Вход звонка пока не подтверждён. Проверь выбор " + device + " в звонке."
        }
    }
}

/// A virtual microphone is a system-wide bus, not a private per-application
/// connection. Block observed unrelated or unidentified active readers. No
/// observed reader stays unverified; only initial single-call setup may use
/// that state after the shared-bus disclosure.
enum SharedLoopbackSafety {
    static let consentScope = "voiceLab.sharedVirtualMicrophone.v1"
    enum State: Equatable { case exclusiveSelected, unverified, occupied }
    enum Owner: Equatable { case selected, other, unknown }
    struct Reader {
        let owner: Owner
        let devices: [AudioObjectID]
    }
    static func classify(_ readers: [Reader], expected: AudioObjectID?) -> State {
        guard let expected else { return .unverified }
        let consumers = readers.filter { $0.devices.contains(expected) }
        if consumers.contains(where: { $0.owner != .selected }) { return .occupied }
        // A device-less active input might be a second reader. Likewise a
        // mixed selected physical/virtual input is not a confirmed route.
        if readers.contains(where: { $0.devices.isEmpty }) ||
            readers.contains(where: { $0.owner == .selected && $0.devices.contains(where: { $0 != expected }) }) {
            return .unverified
        }
        return consumers.isEmpty ? .unverified : .exclusiveSelected
    }
    static func observe(source: Source, expected: AudioObjectID?,
                        snapshot: (Source) -> [Reader]? = { CallInputSnapshot.observe($0) }) -> State {
        guard let expected else { return .unverified }
        guard let readers = snapshot(source) else { return .unverified }
        return classify(readers, expected: expected)
    }
}

/// Failure is uncertainty, never proof that an input process is inactive.
/// Kept local to call admission; other HAL callers retain their existing API.
enum CallInputSnapshot {
    static func read(processes: [AudioObjectID]?,
                     running: (AudioObjectID) -> UInt32?,
                     devices: (AudioObjectID) -> [AudioObjectID]?,
                     owner: (AudioObjectID) -> SharedLoopbackSafety.Owner?) -> [SharedLoopbackSafety.Reader]? {
        guard let processes else { return nil }
        var readers: [SharedLoopbackSafety.Reader] = []
        for object in processes {
            // Only our positively identified PID is excluded before querying
            // activity; unsupported self properties cannot taint admission.
            guard let identity = owner(object) else { continue }
            guard let active = running(object), active <= 1 else { return nil }
            if active == 0 { continue }
            guard let inputs = devices(object) else { return nil }
            readers.append(.init(owner: identity, devices: inputs))
        }
        return readers
    }

    static func ids(byteCount: UInt32?,
                    read: (inout UInt32, UnsafeMutableRawPointer) -> Bool) -> [AudioObjectID]? {
        guard let bytes = byteCount, bytes % UInt32(MemoryLayout<AudioObjectID>.size) == 0,
              bytes <= 65_536 * UInt32(MemoryLayout<AudioObjectID>.size) else { return nil }
        if bytes == 0 { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioObjectID>.size)
        var actual = bytes
        let success = values.withUnsafeMutableBufferPointer { buffer in
            read(&actual, UnsafeMutableRawPointer(buffer.baseAddress!))
        }
        guard success, actual == bytes, !values.contains(0), Set(values).count == values.count else { return nil }
        return values
    }

    private static func ids(_ selector: AudioObjectPropertySelector,
                            on object: AudioObjectID = AudioObjectID(kAudioObjectSystemObject),
                            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = HAL.address(selector, scope), bytes: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &bytes)
        return ids(byteCount: status == noErr ? bytes : nil) { actual, data in
            AudioObjectGetPropertyData(object, &address, 0, nil, &actual, data) == noErr
        }
    }

    static func scalar<Value>(_ initial: Value,
                              read: (inout UInt32, UnsafeMutableRawPointer) -> Bool) -> Value? {
        var value = initial, bytes = UInt32(MemoryLayout<Value>.size)
        let success = withUnsafeMutablePointer(to: &value) { read(&bytes, UnsafeMutableRawPointer($0)) }
        return success && bytes == UInt32(MemoryLayout<Value>.size) ? value : nil
    }

    private static func number<Value>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                      _ initial: Value) -> Value? {
        var address = HAL.address(selector)
        return scalar(initial) { bytes, data in
            AudioObjectGetPropertyData(object, &address, 0, nil, &bytes, data) == noErr
        }
    }

    static func observe(_ source: Source) -> [SharedLoopbackSafety.Reader]? {
        guard source.presence() == .present else { return nil }
        let own = ProcessInfo.processInfo.processIdentifier
        let allowHelpers = source.hasUniqueBundleOwner
        return read(processes: ids(kAudioHardwarePropertyProcessObjectList), running: { number($0, kAudioProcessPropertyIsRunningInput, UInt32(0)) },
                    devices: { ids(kAudioProcessPropertyDevices, on: $0, scope: kAudioObjectPropertyScopeInput) }) { object in
            guard let pid = number(object, kAudioProcessPropertyPID, pid_t(0)), pid != 0 else { return .unknown }
            guard pid != own else { return nil }
            let registered = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            let reported = HAL.string(object, kAudioProcessPropertyBundleID) ?? ""
            let bundle = registered.isEmpty ? reported : registered
            if source.ownsProcess(pid: pid, bundleID: bundle, allowHelpers: allowHelpers) { return .selected }
            if bundle.isEmpty || (!allowHelpers && pid != source.id && bundle.hasPrefix(source.bundle + ".")) { return .unknown }
            return .other
        }
    }
}

/// Translation authorization and local audio recording authorization have
/// different lifetimes. A previous translation grant never authorizes a later
/// recording, and stopping a recording clears its capture grants.
struct SessionSourceConsent {
    private(set) var translated: [Source] = []
    private(set) var recorded: [Source] = []

    func needsConfirmation(for source: Source, recording: Bool) -> Bool {
        !translated.contains(source) || (recording && !recorded.contains(source))
    }
    mutating func allowTranslation(_ source: Source) {
        if !translated.contains(source) { translated.append(source) }
    }
    mutating func allowRecording(_ source: Source) {
        if !recorded.contains(source) { recorded.append(source) }
    }
    mutating func beginRecording(_ source: Source) {
        recorded = [source]
    }
    mutating func endRecording() { recorded.removeAll() }
    mutating func reset() { translated.removeAll(); recorded.removeAll() }
}

/// A manually connected session also follows the call once it has been witnessed.
/// An arbitrary manual audio session is not a meeting until activity is observed.
enum MeetingActivity: Equatable { case active, inactive, unknown }

struct MeetingEndTracker {
    var startedAutomatically = false
    private var witnessedMeeting: Bool
    private var missingSince: TimeInterval?
    private var lastSample: TimeInterval?

    init(startedAutomatically: Bool = false) {
        self.startedAutomatically = startedAutomatically
        witnessedMeeting = startedAutomatically
    }
    mutating func resetActivity() { missingSince = nil; lastSample = nil }
    mutating func observe(hasActivity: Bool, now: TimeInterval) -> Bool {
        observe(activity: hasActivity ? .active : .inactive, now: now)
    }
    mutating func observe(activity: MeetingActivity, now: TimeInterval) -> Bool {
        let gap = lastSample.map { now - $0 } ?? 0
        lastSample = now
        if activity == .active { witnessedMeeting = true }
        guard witnessedMeeting else { return false }
        if gap > 6 || gap < 0 { missingSince = nil }
        // Unknown observations break the proof of continuous inactivity.
        guard activity == .inactive else { missingSince = nil; return false }
        if missingSince == nil { missingSince = now }
        return now - (missingSince ?? now) >= 45
    }
}

struct MeetingSignal {
    let source: Source
    var input: Bool
    var output: Bool
    var observed = true
    var participation: MeetingActivity = .unknown
    var duplex: Bool { observed && input && output }
    var isMeeting: Bool { participation == .active || (participation == .unknown && duplex) }
    var hasCallActivity: Bool { activity == .active }
    var activity: MeetingActivity {
        // A witnessed leave screen outranks unrelated browser playback. A call
        // control/window protects a muted call; sound alone is not participation.
        if participation != .unknown { return participation }
        if input { return .active }
        return observed ? .inactive : .unknown
    }
}

/// Read-only call controls. Never prompts for Accessibility or drives another app.
/// Missing permissions/partial trees remain unknown, not proof of leaving a call.
enum MeetingInterface {
    static func evidence(role: String, labels: [String], bundle: String = "") -> MeetingActivity {
        let labels = labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if role == kAXButtonRole {
            let leave = ["leave call", "leave meeting", "leave the call", "leave the meeting", "end call", "end meeting", "hang up", "leave huddle",
                         "выйти из звонка", "выйти из встречи", "покинуть встречу", "покинуть конференцию",
                         "покинуть звонок", "покинуть вызов", "выйти из вызова", "выйти из конференции",
                         "завершить звонок", "завершить вызов", "завершить встречу", "завершить конференцию",
                         "end voice", "завершить голосовой режим"]
            var allowed = leave
            if ["us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams"].contains(bundle) {
                allowed += ["leave", "выйти", "покинуть"]
            }
            if bundle == "us.zoom.xos" { allowed += ["end", "завершить"] }
            if bundle == "com.hnc.Discord" { allowed += ["disconnect", "отключиться"] }
            if labels.contains(where: { label in allowed.contains(where: { label == $0 || label.hasPrefix($0 + " (") }) }) { return .active }
        }
        if role == kAXStaticTextRole || role == kAXHeadingRole {
            let ended = ["you left the meeting", "you've left the meeting", "you left the call", "you've left the call",
                         "the meeting has ended", "this meeting has ended", "вы покинули встречу", "вы вышли из встречи",
                         "вы покинули конференцию", "встреча завершена", "конференция завершена", "звонок завершён"]
            if labels.contains(where: { label in ended.contains(where: { label == $0 || label == $0 + "." }) }) { return .inactive }
        }
        return .unknown
    }

    struct Scan {
        private var active = false
        private var ended = false
        private var zoomHomeStart = false
        private var zoomHomeJoin = false

        mutating func note(role: String, labels: [String], bundle: String) {
            let signal = MeetingInterface.evidence(role: role, labels: labels, bundle: bundle)
            active = active || signal == .active
            ended = ended || signal == .inactive
            guard bundle == "us.zoom.xos", role == kAXButtonRole else { return }
            let normalized = labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            zoomHomeStart = zoomHomeStart || normalized.contains { ["new meeting", "start a new meeting", "начать новую конференцию"].contains($0) }
            zoomHomeJoin = zoomHomeJoin || normalized.contains { ["join", "join a meeting", "подключиться к конференции"].contains($0) }
        }

        func result(complete: Bool) -> MeetingActivity {
            if active { return .active }
            // Zoom can keep its audio engine alive on Home after leaving. Both
            // Home actions and a complete scan of all windows prove departure;
            // any call control, even in another window, still protects the call.
            return complete && (ended || (zoomHomeStart && zoomHomeJoin)) ? .inactive : .unknown
        }
    }

    static func observe(_ source: Source) -> MeetingActivity {
        guard AXIsProcessTrusted() else { return .unknown }
        let app = AXUIElementCreateApplication(source.id)
        AXUIElementSetMessagingTimeout(app, 0.05)
        func attribute(_ element: AXUIElement, _ name: String) -> Any? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        var queue = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var index = 0
        var scan = Scan()
        var complete = true
        let deadline = ProcessInfo.processInfo.systemUptime + 0.2
        while index < queue.count, index < 1200, ProcessInfo.processInfo.systemUptime < deadline {
            let element = queue[index]; index += 1
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            if role == kAXButtonRole || role == kAXStaticTextRole || role == kAXHeadingRole {
                let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute]
                    .compactMap { attribute(element, $0) as? String }
                scan.note(role: role, labels: labels, bundle: source.bundle)
                if scan.result(complete: false) == .active { return .active }
            }
            let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            let remaining = max(0, 1200 - queue.count)
            if children.count > remaining { complete = false }
            queue.append(contentsOf: children.prefix(remaining))
        }
        // Do not let a stale ended tab override an active call hidden deeper in
        // an incomplete accessibility tree (or in another window).
        return scan.result(complete: complete && index == queue.count)
    }
}

/// Reads activity flags from CoreAudio process objects. No audio device is opened.
enum MeetingDetector {
    static let supported: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams", "com.skype.skype",
        "com.hnc.Discord", "com.tinyspeck.slackmacgap", "ru.keepcoder.Telegram",
        "org.telegram.desktop", "com.openai.codex", "com.openai.chat",
        "com.google.Chrome", "com.apple.Safari", "com.microsoft.edgemac",
        "com.brave.Browser", "org.mozilla.firefox"
    ]

    static func observe(_ sources: [Source]) -> [MeetingSignal] {
        let candidates = sources.filter { supported.contains($0.bundle) }
        guard !candidates.isEmpty else { return [] }
        var activity = observeAudio(candidates, processes: audioProcesses())
        for index in activity.indices { activity[index].participation = MeetingInterface.observe(activity[index].source) }
        return activity
    }

    static func observeAudio(_ candidates: [Source], processes: [AudioObjectID]?) -> [MeetingSignal] {
        // A successful empty process list means the app released its audio.
        // A failed HAL read is different: it cannot prove the meeting ended.
        guard let processes else {
            return candidates.map { MeetingSignal(source: $0, input: false, output: false, observed: false) }
        }
        var activity = candidates.map { MeetingSignal(source: $0, input: false, output: false) }
        var uncertain = Set<Int>()
        for object in processes {
            guard let pid = HAL.number(object, kAudioProcessPropertyPID, pid_t(0)) else {
                uncertain.formUnion(candidates.indices)
                continue
            }
            guard pid != ProcessInfo.processInfo.processIdentifier else { continue }
            let bundle = HAL.string(object, kAudioProcessPropertyBundleID) ?? ""
            // Multiple running instances may share a bundle ID. Only attach a
            // helper to its unique candidate; never combine ambiguous owners.
            let matches = candidates.indices.filter { bundle == candidates[$0].bundle || (bundle.hasPrefix(candidates[$0].bundle + ".") && !Source.isRegularApp(pid)) }
            guard let index = candidates.firstIndex(where: { $0.id == pid }) ?? (matches.count == 1 ? matches.first : nil) else {
                if matches.count > 1 { uncertain.formUnion(matches) }
                continue
            }
            let input = HAL.number(object, kAudioProcessPropertyIsRunningInput, UInt32(0))
            let output = HAL.number(object, kAudioProcessPropertyIsRunningOutput, UInt32(0))
            if input == 1 { activity[index].input = true }
            if output == 1 { activity[index].output = true }
            if input != nil && output != nil { activity[index].observed = true }
            else { uncertain.insert(index) }
        }
        for index in uncertain { activity[index].observed = false }
        return activity
    }

    private static func audioProcesses() -> [AudioObjectID]? {
        let object = AudioObjectID(kAudioObjectSystemObject)
        var address = HAL.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return nil }
        if size == 0 { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
}

/// Only one unambiguous call can arm, witnessed by audio or call controls. A manual stop is latched
/// until the app leaves the call, so a running client cannot restart capture.
struct MeetingTracker {
    private var candidate: Source?
    private var firstSeen: TimeInterval = 0
    private var lastSample: TimeInterval?
    private var samples = 0
    private var suppressed: Source?
    private var suppressedQuietSince: TimeInterval?

    mutating func suppress(_ source: Source?) {
        suppressed = source
        suppressedQuietSince = nil
        candidate = nil
        samples = 0
    }

    mutating func update(_ signals: [MeetingSignal], now: TimeInterval) -> Source? {
        let gap = lastSample.map { now - $0 } ?? 0
        lastSample = now
        if let blocked = suppressed {
            if signals.first(where: { $0.source == blocked })?.activity != .inactive {
                suppressedQuietSince = nil
            } else {
                if suppressedQuietSince == nil || gap > 6 { suppressedQuietSince = now }
                if now - (suppressedQuietSince ?? now) >= 20 { suppressed = nil }
            }
        }
        let meetings = signals.filter(\.isMeeting)
        guard meetings.count == 1, let next = meetings.first?.source, next != suppressed else {
            candidate = nil
            samples = 0
            return nil
        }
        if candidate != next || gap > 6 || gap < 0 {
            candidate = next
            firstSeen = now
            samples = 0
        }
        samples += 1
        return samples >= 3 && now - firstSeen >= 4 ? next : nil
    }
}

struct MeetingPermit: Equatable {
    let source: Source
    let providers: Set<String>
    var reviewPolicy: NotebookReviewPolicy = .disabled
    var usesSharedLoopback = false

    var grantScope: Set<String> {
        providers.union(reviewPolicy.grantScope).union(usesSharedLoopback ? [SharedLoopbackSafety.consentScope] : [])
    }

    func matches(_ chosen: Source?, _ available: Set<String>, reviewPolicy currentReviewPolicy: NotebookReviewPolicy = .disabled,
                 usesSharedLoopback currentSharedLoopback: Bool = false,
                 grants: [String: [String]]) -> Bool {
        chosen == source && available == providers && currentReviewPolicy == reviewPolicy && currentSharedLoopback == usesSharedLoopback &&
            grants[source.bundle].map { Set($0) == grantScope } == true
    }
}
