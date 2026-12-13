import Foundation
import AppKit
import Carbon.HIToolbox
import SwiftUI

enum ShortcutAction: String, CaseIterable, Identifiable, Hashable {
    case transport, outgoing, holdTranslation, interruptOriginal, incoming, captions, ownCaptions, ownMonitor, ownVolumeUp, ownVolumeDown, reloadTranslation, dictation
    var id: String { rawValue }
    var title: String {
        switch self {
        case .dictation: return "Диктовка"
        case .reloadTranslation: return "Переподключить перевод"
        case .ownVolumeUp: return "Мой перевод громче"
        case .ownVolumeDown: return "Мой перевод тише"
        case .ownMonitor: return "Слышать свой перевод"
        case .ownCaptions: return "Моя речь в субтитрах"
        case .transport: return "Начать / пауза"
        case .holdTranslation: return "Дополнительное удержание"
        case .outgoing: return "Перевод моего голоса"
        case .interruptOriginal: return "Перебить своим голосом"
        case .incoming: return "Перевод голоса собеседника"
        case .captions: return "Субтитры вкл. / выкл."
        }
    }
    var detail: String {
        switch self {
        case .dictation: return "Продиктовать текст в выбранное поле"
        case .reloadTranslation: return "Заново подключить потоки с текущими настройками, сохранив сеанс и запись"
        case .ownVolumeUp, .ownVolumeDown: return "Менять громкость своего перевода шагом 5%"
        case .ownMonitor: return "Нажми для тишины или возврата громкости. Удерживай для временного приглушения"
        case .ownCaptions: return "Распознавать свой микрофон во время удержания"
        case .transport: return "Управление всем сеансом"
        case .holdTranslation: return "Переводить, пока зажаты клавиши"
        case .outgoing: return "Одна кнопка: нажми для включения, нажми снова для выключения. Удерживай для перевода до отпускания."
        case .interruptOriginal: return "Ручной перевод: нажать для сброса. Постоянный: держать для прямой речи, отпустить для возврата"
        case .incoming: return "Одна кнопка: нажми для включения, нажми снова для выключения. Удерживай для перевода до отпускания."
        case .captions: return "Текст перевода"
        }
    }
    var defaultChord: ShortcutChord? {
        switch self {
        case .dictation: return ShortcutChord(keyCode: UInt16(kVK_ANSI_D), modifiers: UInt32(controlKey | optionKey))
        case .reloadTranslation: return ShortcutChord(keyCode: UInt16(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey | shiftKey))
        case .ownVolumeUp: return ShortcutChord(keyCode: UInt16(kVK_UpArrow), modifiers: UInt32(controlKey | optionKey))
        case .ownVolumeDown: return ShortcutChord(keyCode: UInt16(kVK_DownArrow), modifiers: UInt32(controlKey | optionKey))
        case .ownMonitor: return ShortcutChord(keyCode: UInt16(kVK_ANSI_M), modifiers: UInt32(controlKey | optionKey))
        case .ownCaptions: return ShortcutChord(keyCode: UInt16(kVK_ANSI_B), modifiers: UInt32(controlKey | optionKey))
        case .transport: return ShortcutChord(keyCode: UInt16(kVK_ANSI_V), modifiers: UInt32(controlKey | optionKey))
        case .interruptOriginal: return ShortcutChord(keyCode: UInt16(kVK_ANSI_X), modifiers: UInt32(controlKey | optionKey))
        case .outgoing: return ShortcutChord(keyCode: UInt16(kVK_ANSI_Period), modifiers: UInt32(cmdKey))
        case .holdTranslation: return ShortcutChord(keyCode: UInt16(kVK_ANSI_G), modifiers: UInt32(controlKey | optionKey))
        case .incoming: return ShortcutChord(keyCode: UInt16(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey))
        case .captions: return ShortcutChord(keyCode: UInt16(kVK_ANSI_C), modifiers: UInt32(controlKey | optionKey))
        }
    }
}

struct ShortcutChord: Codable, Hashable {
    let keyCode: UInt16
    let modifiers: UInt32
    static let allowedModifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
    static let requiredModifiers = UInt32(controlKey | optionKey | cmdKey)

    var valid: Bool {
        modifiers & Self.allowedModifiers == modifiers &&
        modifiers & Self.requiredModifiers != 0 &&
        Self.keyNames[keyCode] != nil
    }

    var label: String {
        localizedLabel(language: L10n.language)
    }

    func localizedLabel(language: AppLanguage) -> String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + L10n.text(Self.keyNames[keyCode] ?? "?", language: language)
    }

    /// Separate physical keys keep the learning row readable at card width.
    var keycaps: [String] {
        var keys: [String] = []
        if modifiers & UInt32(controlKey) != 0 { keys.append("⌃") }
        if modifiers & UInt32(optionKey) != 0 { keys.append("⌥") }
        if modifiers & UInt32(shiftKey) != 0 { keys.append("⇧") }
        if modifiers & UInt32(cmdKey) != 0 { keys.append("⌘") }
        keys.append(Self.keyNames[keyCode] ?? "?")
        return keys
    }

    static func capture(_ event: NSEvent) -> ShortcutChord {
        var modifiers: UInt32 = 0
        if event.modifierFlags.contains(.control) { modifiers |= UInt32(controlKey) }
        if event.modifierFlags.contains(.option) { modifiers |= UInt32(optionKey) }
        if event.modifierFlags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        if event.modifierFlags.contains(.command) { modifiers |= UInt32(cmdKey) }
        return ShortcutChord(keyCode: event.keyCode, modifiers: modifiers)
    }

    // Physical ANSI names are independent of the currently selected language.
    // Modifier-only keys and Escape (reserved for cancelling capture) are excluded.
    private static let keyNames: [UInt16: String] = {
        let pairs: [(Int, String)] = [
            (kVK_ANSI_A, "A"), (kVK_ANSI_B, "B"), (kVK_ANSI_C, "C"),
            (kVK_ANSI_D, "D"), (kVK_ANSI_E, "E"), (kVK_ANSI_F, "F"),
            (kVK_ANSI_G, "G"), (kVK_ANSI_H, "H"), (kVK_ANSI_I, "I"),
            (kVK_ANSI_J, "J"), (kVK_ANSI_K, "K"), (kVK_ANSI_L, "L"),
            (kVK_ANSI_M, "M"), (kVK_ANSI_N, "N"), (kVK_ANSI_O, "O"),
            (kVK_ANSI_P, "P"), (kVK_ANSI_Q, "Q"), (kVK_ANSI_R, "R"),
            (kVK_ANSI_S, "S"), (kVK_ANSI_T, "T"), (kVK_ANSI_U, "U"),
            (kVK_ANSI_V, "V"), (kVK_ANSI_W, "W"), (kVK_ANSI_X, "X"),
            (kVK_ANSI_Y, "Y"), (kVK_ANSI_Z, "Z"),
            (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"),
            (kVK_ANSI_3, "3"), (kVK_ANSI_4, "4"), (kVK_ANSI_5, "5"),
            (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"), (kVK_ANSI_8, "8"), (kVK_ANSI_9, "9"),
            (kVK_ANSI_Minus, "-"), (kVK_ANSI_Equal, "="),
            (kVK_ANSI_LeftBracket, "["), (kVK_ANSI_RightBracket, "]"),
            (kVK_ANSI_Backslash, "\\"), (kVK_ANSI_Semicolon, ";"),
            (kVK_ANSI_Quote, "'"), (kVK_ANSI_Comma, ","), (kVK_ANSI_Period, "Точка"),
            (kVK_ANSI_Slash, "/"), (kVK_ANSI_Grave, "`"), (kVK_ISO_Section, "§"),
            (kVK_Space, "Пробел"), (kVK_Tab, "⇥"), (kVK_Return, "↩"),
            (kVK_Delete, "⌫"), (kVK_ForwardDelete, "⌦"),
            (kVK_LeftArrow, "←"), (kVK_RightArrow, "→"),
            (kVK_UpArrow, "↑"), (kVK_DownArrow, "↓"),
            (kVK_Home, "Home"), (kVK_End, "End"),
            (kVK_PageUp, "PgUp"), (kVK_PageDown, "PgDn"),
            (kVK_F1, "F1"), (kVK_F2, "F2"), (kVK_F3, "F3"),
            (kVK_F4, "F4"), (kVK_F5, "F5"), (kVK_F6, "F6"),
            (kVK_F7, "F7"), (kVK_F8, "F8"), (kVK_F9, "F9"),
            (kVK_F10, "F10"), (kVK_F11, "F11"), (kVK_F12, "F12"),
            (kVK_F13, "F13"), (kVK_F14, "F14"), (kVK_F15, "F15"),
            (kVK_F16, "F16"), (kVK_F17, "F17"), (kVK_F18, "F18"),
            (kVK_F19, "F19"), (kVK_F20, "F20"),
            (kVK_ANSI_Keypad0, "0 (num)"), (kVK_ANSI_Keypad1, "1 (num)"),
            (kVK_ANSI_Keypad2, "2 (num)"), (kVK_ANSI_Keypad3, "3 (num)"),
            (kVK_ANSI_Keypad4, "4 (num)"), (kVK_ANSI_Keypad5, "5 (num)"),
            (kVK_ANSI_Keypad6, "6 (num)"), (kVK_ANSI_Keypad7, "7 (num)"),
            (kVK_ANSI_Keypad8, "8 (num)"), (kVK_ANSI_Keypad9, "9 (num)"),
            (kVK_ANSI_KeypadDecimal, ". (num)"), (kVK_ANSI_KeypadDivide, "/ (num)"),
            (kVK_ANSI_KeypadMultiply, "* (num)"), (kVK_ANSI_KeypadMinus, "- (num)"),
            (kVK_ANSI_KeypadPlus, "+ (num)"), (kVK_ANSI_KeypadEnter, "↩ (num)"),
            (kVK_ANSI_KeypadEquals, "= (num)")
        ]
        var result: [UInt16: String] = [:]
        for (key, name) in pairs { result[UInt16(key)] = name }
        return result
    }()
}

@MainActor protocol ShortcutRegistrationBackend: AnyObject {
    func install(receive: @escaping (UInt32, Bool) -> Void) -> Bool
    func register(_ chord: ShortcutChord, id: UInt32) -> Bool
    func unregister(_ id: UInt32) -> Bool
    func stop()
}

@MainActor private final class CarbonShortcutBackend: ShortcutRegistrationBackend {
    private static let signature: OSType = 0x564C5343
    private var handler: EventHandlerRef?
    private var references: [UInt32: EventHotKeyRef] = [:]
    private var receive: ((UInt32, Bool) -> Void)?

    func install(receive: @escaping (UInt32, Bool) -> Void) -> Bool {
        guard handler == nil else { return true }
        let types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &key)
            // This callback runs outside Swift's actor annotation. Dispatch
            // only the registration identifier, never keyboard input.
            guard status == noErr, key.signature == 0x564C5343 else { return OSStatus(eventNotHandledErr) }
            let backend = Unmanaged<CarbonShortcutBackend>.fromOpaque(context).takeUnretainedValue()
            let id = key.id
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            DispatchQueue.main.async { backend.receive?(id, pressed) }
            return noErr
        }, types.count, types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr, handler != nil else {
            handler = nil
            return false
        }
        self.receive = receive
        return true
    }

    func register(_ chord: ShortcutChord, id: UInt32) -> Bool {
        guard handler != nil, references[id] == nil else { return false }
        var reference: EventHotKeyRef?
        // Exclusive global registration: the OS can reject reserved or busy chords.
        let result = RegisterEventHotKey(UInt32(chord.keyCode), chord.modifiers,
                                        EventHotKeyID(signature: Self.signature, id: id),
                                        GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &reference)
        guard result == noErr, let reference else { return false }
        references[id] = reference
        return true
    }

    func unregister(_ id: UInt32) -> Bool {
        guard let reference = references[id] else { return true }
        guard UnregisterEventHotKey(reference) == noErr else { return false }
        references.removeValue(forKey: id)
        return true
    }

    func stop() {
        receive = nil
        for id in Array(references.keys) { _ = unregister(id) }
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}

@MainActor final class ShortcutConfiguration: ObservableObject {
    static let legacyStorageKey = "studio.shortcuts.v1"
    static let previousStorageKey = "studio.shortcuts.v2"
    static let v3StorageKey = "studio.shortcuts.v3"
    static let v4StorageKey = "studio.shortcuts.v4"
    static let v5StorageKey = "studio.shortcuts.v5"
    static let v6StorageKey = "studio.shortcuts.v6"
    static let v7StorageKey = "studio.shortcuts.v7"
    static let v8StorageKey = "studio.shortcuts.v8"
    static let storageKey = "studio.shortcuts.v9"
    static var defaultBindings: [ShortcutAction: ShortcutChord] {
        var bindings: [ShortcutAction: ShortcutChord] = [:]
        for action in ShortcutAction.allCases where action != .holdTranslation { bindings[action] = action.defaultChord }
        return bindings
    }

    @Published private(set) var bindings: [ShortcutAction: ShortcutChord]
    @Published private(set) var available: Set<ShortcutAction> = []
    @Published private(set) var status = ""
    @Published private(set) var capturing: ShortcutAction?

    /// Learning may capture keys while live audio commands remain suspended.
    var executionAllowed: () -> Bool

    private let defaults: UserDefaults
    private let clock: () -> TimeInterval
    private var monitorPressedAt: TimeInterval?
    private var onMonitorHold: ((Bool)->Void)?
    private let backend: ShortcutRegistrationBackend
    private(set) var installed = false
    private var callback: ((ShortcutAction) -> Void)?
    private var ids: [ShortcutAction: UInt32] = [:]
    private var down = Set<UInt32>()
    private var heldIDs: Set<UInt32> = []
    private var onHoldRelease: ((ShortcutAction, Bool) -> Void)?
    private var interruptionObservers: [NSObjectProtocol] = []
    private var nextID: UInt32 = 1
    private let voiceOverEnabled: () -> Bool
    private let observesSystemVoiceOver: Bool
    private var voiceOverObservation: NSKeyValueObservation?

    init(defaults: UserDefaults = .standard, executionAllowed: @escaping () -> Bool = { true }) {
        self.executionAllowed = executionAllowed
        self.defaults = defaults
        self.clock = { ProcessInfo.processInfo.systemUptime }
        self.backend = CarbonShortcutBackend()
        self.voiceOverEnabled = { NSWorkspace.shared.isVoiceOverEnabled }
        self.observesSystemVoiceOver = true
        self.bindings = Self.load(defaults)
    }

    init(defaults: UserDefaults, backend: ShortcutRegistrationBackend, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, voiceOverEnabled: @escaping () -> Bool = { false }, executionAllowed: @escaping () -> Bool = { true }) {
        self.executionAllowed = executionAllowed
        self.clock = clock
        self.defaults = defaults
        self.backend = backend
        self.voiceOverEnabled = voiceOverEnabled
        self.observesSystemVoiceOver = false
        self.bindings = Self.load(defaults)
    }

    private static func load(_ defaults: UserDefaults) -> [ShortcutAction: ShortcutChord] {
        let current = defaults.data(forKey: storageKey)
        let v8 = defaults.data(forKey: v8StorageKey)
        let v7 = defaults.data(forKey: v7StorageKey)
        let v6 = defaults.data(forKey: v6StorageKey)
        let v5 = defaults.data(forKey:v5StorageKey)
        let v4 = defaults.data(forKey:v4StorageKey)
        let v3 = defaults.data(forKey:v3StorageKey)
        let previous = defaults.data(forKey: previousStorageKey)
        let latest = current ?? v8 ?? v7 ?? v6
        guard let data = latest ?? v5 ?? v4 ?? v3 ?? previous ?? defaults.data(forKey: legacyStorageKey),
              let stored = try? JSONDecoder().decode([String: ShortcutChord].self, from: data)
        else { return defaultBindings }
        // Omission from a saved configuration is an explicit unbinding.
        var result: [ShortcutAction: ShortcutChord] = [:]
        var used = Set<ShortcutChord>()
        for action in ShortcutAction.allCases {
            guard let chord = stored[action.rawValue], chord.valid else { continue }
            // Remove the redundant default G on upgrade. Explicit custom
            // legacy bindings can still be used as an optional second key.
            if action == .holdTranslation && latest == nil && chord == action.defaultChord { continue }
            guard used.insert(chord).inserted else { continue }
            result[action] = chord
        }
        // T now handles both gestures. Older profiles gain the newer
        // interrupt/caption/monitor bindings without changing custom chords.
        if latest == nil, v5 == nil, v4 == nil, v3 == nil, let chord = ShortcutAction.interruptOriginal.defaultChord, used.insert(chord).inserted {
            result[.interruptOriginal] = chord
        }
        if latest == nil, v5 == nil, v4 == nil, let chord = ShortcutAction.ownCaptions.defaultChord, used.insert(chord).inserted { result[.ownCaptions] = chord }
        if latest == nil, v5 == nil, let chord = ShortcutAction.ownMonitor.defaultChord, used.insert(chord).inserted { result[.ownMonitor] = chord }
        if current == nil, v8 == nil, v7 == nil, let period = ShortcutAction.outgoing.defaultChord {
            let oldToggle = ShortcutChord(keyCode: UInt16(kVK_ANSI_T), modifiers: UInt32(controlKey | optionKey))
            if result[.outgoing] == oldToggle {
                if result[.holdTranslation] == period { result.removeValue(forKey: .holdTranslation) }
                if !result.values.contains(period) { result[.outgoing] = period }
            }
        }
        if current == nil, v8 == nil {
            for action in [ShortcutAction.ownVolumeUp, .ownVolumeDown] {
                if result[action] == nil, let chord = action.defaultChord, !result.values.contains(chord) {
                    result[action] = chord
                }
            }
        }
        if current == nil, let chord = ShortcutAction.reloadTranslation.defaultChord, !result.values.contains(chord) {
            result[.reloadTranslation] = chord
        }
        return result
    }

    private func persist() {
        let raw = Dictionary(uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(raw) { defaults.set(data, forKey: Self.storageKey) }
    }

    private func newID() -> UInt32 {
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        return id
    }

    func display(_ action: ShortcutAction) -> String? { bindings[action]?.label }
    func isAvailable(_ action: ShortcutAction) -> Bool { available.contains(action) }

    func install(onMonitorHold: ((Bool)->Void)? = nil, onHoldRelease: ((ShortcutAction, Bool) -> Void)? = nil, handler: @escaping (ShortcutAction) -> Void) {
        self.onMonitorHold = onMonitorHold
        self.onHoldRelease = onHoldRelease
        guard !installed else { callback = handler; return }
        callback = handler
        guard backend.install(receive: { [weak self] id, pressed in self?.receive(id, pressed: pressed) }) else {
            status = "Не удалось включить горячие клавиши. Кнопки остаются доступны."
            return
        }
        installed = true
        if onHoldRelease != nil || onMonitorHold != nil {
            let center = NSWorkspace.shared.notificationCenter
            for notification in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
                interruptionObservers.append(center.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.interruptKeyboardInput() }
                })
            }
        }
        for action in ShortcutAction.allCases {
            guard let chord = bindings[action], !voiceOverConflicts(action, chord: chord) else { continue }
            let id = newID()
            if backend.register(chord, id: id) {
                ids[action] = id
            }
        }
        updateAvailability()
        if observesSystemVoiceOver {
            voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshVoiceOverAvailability() }
            }
        }
    }

    private func voiceOverConflicts(_ action: ShortcutAction, chord: ShortcutChord) -> Bool {
        [.ownVolumeUp, .ownVolumeDown].contains(action) && voiceOverEnabled()
            && [UInt16(kVK_UpArrow), UInt16(kVK_DownArrow)].contains(chord.keyCode)
            && chord.modifiers & UInt32(controlKey | optionKey) == UInt32(controlKey | optionKey)
    }

    private func updateAvailability() {
        available = Set(ids.keys.filter { action in
            bindings[action].map { !voiceOverConflicts(action, chord: $0) } ?? false
        })
        let unavailable = ShortcutAction.allCases.filter { bindings[$0] != nil && !isAvailable($0) }
        status = unavailable.isEmpty ? "" : "Заняты или недоступны: " + unavailable.map(\.title).joined(separator: ", ") + ". Назначь другие."
        if bindings.contains(where: { voiceOverConflicts($0.key, chord: $0.value) }) {
            status += " ⌃⌥ со стрелками используются VoiceOver."
        }
    }

    /// KVO follows the public system state without changing any macOS setting.
    func refreshVoiceOverAvailability() {
        guard installed else { return }
        for action in [ShortcutAction.ownVolumeUp, .ownVolumeDown] {
            guard let chord = bindings[action] else { continue }
            if voiceOverConflicts(action, chord: chord) {
                if let id = ids[action], backend.unregister(id) {
                    down.remove(id); ids.removeValue(forKey: action)
                }
            } else if ids[action] == nil {
                let id = newID()
                if backend.register(chord, id: id) { ids[action] = id }
            }
        }
        updateAvailability()
    }

    private func releaseMonitor(completed: Bool) {
        guard let start = monitorPressedAt else { return }
        monitorPressedAt = nil
        onMonitorHold?(false)
        if completed && clock() - start < 0.24 { callback?(.ownMonitor) }
    }

    private func releaseHeldShortcut(_ id: UInt32, completed: Bool = false) {
        if id == ids[.ownMonitor] { releaseMonitor(completed:completed) }
        guard heldIDs.remove(id) != nil, let action = ids.first(where:{ $0.value == id })?.key else { return }
        onHoldRelease?(action, completed)
    }

    private func releaseAllHeld() {
        releaseMonitor(completed:false)
        // Finish the translation gesture before unwinding a concurrent interruption.
        for action in [ShortcutAction.outgoing, .incoming, .holdTranslation] {
            if let id = ids[action] { releaseHeldShortcut(id) }
        }
        for id in Array(heldIDs) { releaseHeldShortcut(id) }
    }

    func interruptKeyboardInput() {
        releaseAllHeld()
        down.removeAll()
    }

    func stop() {
        voiceOverObservation = nil
        interruptKeyboardInput()
        onMonitorHold = nil
        onHoldRelease = nil
        for observer in interruptionObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        interruptionObservers.removeAll()
        callback = nil
        capturing = nil
        installed = false
        ids.removeAll()
        down.removeAll()
        available = []
        backend.stop()
    }

    /// The new chord is registered first. A collision never removes the prior
    /// binding. Persist only after the registration transaction succeeds.
    @discardableResult func rebind(_ action: ShortcutAction, to chord: ShortcutChord?) -> Bool {
        if let chord {
            guard !voiceOverConflicts(action, chord: chord) else {
                status = "Это сочетание используется VoiceOver. Прежнее сохранено."
                return false
            }
            guard chord.valid else {
                status = "Нужна клавиша с ⌃, ⌥ или ⌘. Escape — отмена."
                return false
            }
            guard !bindings.contains(where: { $0.key != action && $0.value == chord }) else {
                status = "Это сочетание уже назначено другому действию Metaxy."
                return false
            }
        }
        if chord == bindings[action], chord == nil || (installed && ids[action] != nil) {
            status = "Сочетание уже назначено."
            return true
        }
        guard installed else {
            status = "Системная регистрация горячих клавиш недоступна. Настройка не изменена."
            return false
        }
        let oldID = ids[action]
        var candidateID: UInt32?
        if let chord {
            let id = newID()
            guard backend.register(chord, id: id) else {
                status = "Сочетание занято macOS или другим приложением. Прежнее сохранено."
                return false
            }
            candidateID = id
        }
        if let oldID, !backend.unregister(oldID) {
            if let candidateID { _ = backend.unregister(candidateID) }
            status = "Не удалось снять прежнее сочетание. Настройка не изменена."
            return false
        }
        if let oldID {
            releaseHeldShortcut(oldID)
            down.remove(oldID)
        }
        ids[action] = candidateID
        bindings[action] = chord
        updateAvailability()
        persist()
        status = chord.map { action.title + ": " + $0.label } ?? (action.title + ": отключено")
        return true
    }

    @discardableResult func reset(_ action: ShortcutAction) -> Bool {
        rebind(action, to: Self.defaultBindings[action])
    }

    func beginCapture(_ action: ShortcutAction) {
        releaseAllHeld()
        capturing = action
        status = "Нажми новое сочетание. Escape — отмена."
    }

    func cancelCapture() {
        guard capturing != nil else { return }
        capturing = nil
        status = "Назначение отменено."
    }

    /// A successful editor action ends only its own capture, preserving feedback.
    fileprivate func finishCapture(_ action: ShortcutAction) {
        if capturing == action { capturing = nil }
    }

    func capture(_ chord: ShortcutChord) {
        guard let action = capturing else { return }
        if rebind(action, to: chord) { capturing = nil }
    }

    private func receive(_ id: UInt32, pressed: Bool) {
        guard installed, let action = ids.first(where: { $0.value == id })?.key,
              bindings[action].map({ !voiceOverConflicts(action, chord: $0) }) == true else { return }
        if !pressed {
            guard down.remove(id) != nil else { return }
            // Always unwind an old hold, even if learning has since started.
            // A suspended tap must not latch translation or toggle monitoring.
            releaseHeldShortcut(id, completed: executionAllowed())
            return
        }
        guard capturing != nil || executionAllowed() else { return }
        guard down.insert(id).inserted else { return }
        if capturing != nil {
            // A globally registered Metaxy chord can be intercepted before
            // our focused capture field sees it. Detect duplicates safely,
            // and never execute a live audio action during shortcut capture.
            if let chord = bindings[action] { capture(chord) }
        } else {
            // Monitoring affects only the local copy and can overlap any speech gesture.
            if action == .ownMonitor {
                monitorPressedAt = clock()
                onMonitorHold?(true)
                return
            }
            if [.outgoing,.incoming,.holdTranslation,.ownCaptions,.interruptOriginal].contains(action) {
                // Interrupt has its own edge pair and can cut any outgoing turn.
                if action == .ownCaptions && !heldIDs.isEmpty { return }
                guard action == .interruptOriginal || heldIDs.allSatisfy({ held in
                    held == ids[.interruptOriginal] ||
                    (action == .incoming && held == ids[.outgoing]) ||
                    (action == .outgoing && held == ids[.incoming])
                }) else { return }
                heldIDs.insert(id)
            }
            callback?(action)
        }
    }
}

/// Focused key capture only; no monitors, accessibility taps or logs.
private struct ShortcutCaptureField: NSViewRepresentable {
    let onChord: (ShortcutChord) -> Void
    let onCancel: () -> Void
    var cancelOnResign = true
    final class KeyView: NSView {
        var onChord: ((ShortcutChord) -> Void)?
        var onCancel: (() -> Void)?
        var cancelOnResign = true
        private let label = NSTextField(labelWithString: L10n.text("Нажми сочетание"))
        private var pending: ShortcutChord?
        private var windowObserver: NSObjectProtocol?
        override var acceptsFirstResponder: Bool { true }
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            label.alignment = .center
            label.font = NSFont.systemFont(ofSize: 13, weight: .regular)
            label.textColor = NSColor(StudioGlassPalette.icon)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: centerXAnchor),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
                label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 4),
                label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4)
            ])
            // A custom NSView is ignored by AX unless it explicitly exposes
            // itself; the decorative label must not replace the input field.
            setAccessibilityElement(true)
            setAccessibilityRole(.textField)
            setAccessibilityLabel(L10n.text("Нажми сочетание клавиш"))
            label.setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
            windowObserver = nil
            pending = nil
            if let window {
                windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                    object: window, queue: .main) { [weak self] notification in
                    MainActor.assumeIsolated {
                        guard let self, self.window === notification.object as? NSWindow else { return }
                        self.pending = nil
                        // Embedded editors may transfer key focus while the
                        // surrounding card settles. Their owner dismisses
                        // them; that handoff must not cancel active capture.
                        if self.cancelOnResign { self.onCancel?() }
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
            }
        }
        deinit {
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        }
        override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
        override func keyDown(with event: NSEvent) {
            guard !event.isARepeat else { return }
            if event.keyCode == UInt16(kVK_Escape) { pending = nil; onCancel?() }
            else { pending = ShortcutChord.capture(event) }
        }
        override func keyUp(with event: NSEvent) {
            guard let chord = pending, chord.keyCode == event.keyCode else { return }
            pending = nil
            // Register only after the captured key is released, so this
            // physical press cannot trigger the newly bound action.
            onChord?(chord)
        }
        // Command chords may arrive as key equivalents rather than keyDown.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, event.type == .keyDown else { return false }
            keyDown(with: event)
            return true
        }
        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            pending = nil
            if result, cancelOnResign { DispatchQueue.main.async { [weak self] in self?.onCancel?() } }
            return result
        }
    }
    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.onChord = onChord
        view.onCancel = onCancel
        view.cancelOnResign = cancelOnResign
        return view
    }
    func updateNSView(_ nsView: KeyView, context: Context) {
        nsView.onChord = onChord
        nsView.onCancel = onCancel
        nsView.cancelOnResign = cancelOnResign
    }
}

private struct ShortcutKeycap: View {
    let chord: String
    let unavailable: Bool

    var body: some View {
        Text(chord)
            .font(.system(size: 12, weight: .regular, design: .monospaced))
            .foregroundStyle(unavailable ? StudioGlassPalette.warning : Color.primary)
            .padding(.horizontal, 7).frame(minWidth: 51, minHeight: 22)
            .background(.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.22), lineWidth: 0.65) }
            .accessibilityHidden(true)
    }
}

private final class ShortcutRowInteraction: ObservableObject {
    @Published var hovered: ShortcutAction?
}

/// Starts the shared inline editor; its containing card owns navigation.
@MainActor struct ShortcutBindingButton: View {
    @ObservedObject var configuration: ShortcutConfiguration
    let action: ShortcutAction

    private var unavailable: Bool {
        configuration.display(action) != nil && configuration.installed && !configuration.isAvailable(action)
    }

    var body: some View {
        Button { configuration.beginCapture(action) } label: {
            if let chord = configuration.display(action) {
                ShortcutKeycap(chord: chord, unavailable: unavailable)
            } else {
                Text(L10n.text("Назначить"))
                    .font(SettingsPanelStyle.fieldFont)
                    .foregroundStyle(StudioGlassPalette.icon)
                    .padding(.horizontal, 7).frame(minHeight: 26)
                    .background(.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.28), lineWidth: 0.7) }
            }
        }.buttonStyle(.plain)
            .help(L10n.text(action.detail))
            .accessibilityLabel(L10n.format("Изменить: {0}", L10n.text(action.title)))
            .accessibilityValue((configuration.display(action) ?? L10n.text("Не назначено")) + (unavailable ? L10n.text(", недоступно") : ""))
            .accessibilityHint(L10n.text("Нажми, чтобы изменить сочетание"))
    }
}

/// A full-width native settings row for learning, with individually spaced keys.
@MainActor struct ShortcutBindingRow: View {
    @ObservedObject var configuration: ShortcutConfiguration
    let action: ShortcutAction

    private var unavailable: Bool {
        configuration.display(action) != nil && configuration.installed && !configuration.isAvailable(action)
    }

    var body: some View {
        Button { configuration.beginCapture(action) } label: {
            HStack(spacing: 7) {
                Image(systemName: "keyboard")
                    .font(.system(size: 16)).foregroundStyle(StudioGlassPalette.icon)
                    .frame(width: 20)
                Text(L10n.text("Сочетание клавиш"))
                    .font(SettingsPanelStyle.fieldFont)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let chord = configuration.bindings[action] {
                    HStack(spacing: 3) {
                        ForEach(Array(chord.keycaps.enumerated()), id: \.offset) { _, key in
                            Text(L10n.text(key))
                                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                                .foregroundStyle(unavailable ? StudioGlassPalette.warning : Color.primary)
                                .padding(.horizontal, 4).frame(minWidth: 19, minHeight: 23)
                                .background(.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 5))
                                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.22), lineWidth: 0.65) }
                        }
                    }.fixedSize().accessibilityHidden(true)
                } else {
                    Text(L10n.text("Назначить")).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: SettingsPanelStyle.controlRow, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(L10n.format("Изменить: {0}", L10n.text(action.title)))
            .accessibilityValue((configuration.display(action) ?? L10n.text("Не назначено")) + (unavailable ? L10n.text(", недоступно") : ""))
            .accessibilityHint(L10n.text("Нажми, чтобы изменить сочетание"))
    }
}

/// Shared capture content. Settings and the first-launch card supply the glass,
/// title/navigation and visibility; this view never creates another window.
@MainActor struct ShortcutCaptureEditor: View {
    @ObservedObject var configuration: ShortcutConfiguration
    let action: ShortcutAction
    let onBack: () -> Void

    private func cancel() {
        if configuration.capturing == action { configuration.cancelCapture() }
        onBack()
    }

    private func complete(_ operation: () -> Bool) {
        guard configuration.capturing == action else { return }
        if operation() { configuration.finishCapture(action) }
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "keyboard").font(.system(size: 28, weight: .regular))
                .foregroundStyle(StudioGlassPalette.icon).accessibilityHidden(true)
            Text(L10n.text(action.title)).font(SettingsPanelStyle.titleFont)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            ShortcutCaptureField(onChord: { chord in
                guard configuration.capturing == action else { return }
                configuration.capture(chord)
            }, onCancel: cancel, cancelOnResign: false)
                .frame(maxWidth: .infinity).frame(height: 36)
                .background(StudioGlassPalette.icon.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(StudioGlassPalette.icon.opacity(0.65), lineWidth: 0.8).allowsHitTesting(false) }
            Text(L10n.text(configuration.status)).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).lineLimit(3)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .top)
                .accessibilityAddTraits(.updatesFrequently)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Button(L10n.text("Отмена"), action: cancel)
                Spacer(minLength: 0)
                Button(L10n.text("По умолчанию")) { complete { configuration.reset(action) } }
                Button(L10n.text("Убрать")) { complete { configuration.rebind(action, to: nil) } }
                    .disabled(configuration.display(action) == nil)
            }.buttonStyle(.plain).controlSize(.small)
        }.padding(.horizontal, 7).padding(.vertical, 10).frame(height: 232)
    }
}

@MainActor struct ShortcutSettingsView: View {
    @ObservedObject var configuration: ShortcutConfiguration
    var compact = false
    @StateObject private var rows = ShortcutRowInteraction()
    @State private var ownedCapture: ShortcutAction?

    private var compactOrder: [ShortcutAction] {
        let first: [ShortcutAction] = [.transport, .captions, .incoming, .outgoing, .interruptOriginal, .dictation]
        return first + ShortcutAction.allCases.filter { !first.contains($0) }
    }

    private func compactRow(_ action: ShortcutAction) -> some View {
        HStack {
            Text(L10n.text(action.title)).font(SettingsPanelStyle.bodyFont).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
            Spacer(minLength: 4)
            ShortcutBindingButton(configuration: configuration, action: action).fixedSize()
        }.modifier(OrbPickerRow(height: SettingsPanelStyle.controlRow, hovered: rows.hovered == action))
            .onHover { inside in
                if inside { rows.hovered = action } else if rows.hovered == action { rows.hovered = nil }
            }
    }

    var body: some View {
        Group {
            if let action = configuration.capturing {
                ShortcutCaptureEditor(configuration: configuration, action: action, onBack: {})
            } else if compact {
                VStack(alignment: .leading, spacing: 4) {
                    Divider().opacity(0.55).padding(.horizontal, 7)
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(compactOrder) { action in
                                compactRow(action)
                                if action != compactOrder.last { Divider().opacity(0.65).padding(.horizontal, 7) }
                            }
                        }
                    }.frame(height: 7 * SettingsPanelStyle.controlRow + 6)
                    if !configuration.status.isEmpty {
                        Text(L10n.text(configuration.status)).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 7)
                    }
                }.padding(.vertical, 3)
            } else { actions }
        }
        .onAppear { ownedCapture = configuration.capturing }
        .onChange(of: configuration.capturing) { _, action in ownedCapture = action }
        .onDisappear {
            // Settings owns this lifecycle. The shared editor can be replaced
            // or measured by learning without cancelling another card's input.
            if let ownedCapture, configuration.capturing == ownedCapture {
                configuration.cancelCapture()
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Выбери действие, затем нажми новое сочетание. Работают поверх звонка."))
                .font(.caption).foregroundStyle(.secondary)
            ForEach(ShortcutAction.allCases) { action in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.text(action.title)).font(.callout.weight(.medium))
                        Text(L10n.text(action.detail)).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    ShortcutBindingButton(configuration: configuration, action: action)
                }
                if action != ShortcutAction.allCases.last { Divider() }
            }
            if !configuration.status.isEmpty {
                Text(L10n.text(configuration.status)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 5)
    }
}
