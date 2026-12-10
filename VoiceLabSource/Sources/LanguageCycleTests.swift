import Foundation

@MainActor enum LanguageCycleTests {
    static func run() {
        let check = SelfTests.assert
        let suite = "test.voicelab.language-cycle." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pair = MeetingLanguagePair(mine: "ru", peer: "en")
        check(FavoriteLanguagePairs.load(from: defaults, current: pair) == [pair, pair.reversed], "language cycle: default is current and reverse pair")
        check(FavoriteLanguagePairs.normalized([pair, pair, .init(mine: "invalid", peer: "en")], current: pair) == [pair], "language cycle: drops duplicate and unsupported favorites")
        check(FavoriteLanguagePairs.next(after: pair.reversed, in: [pair, pair.reversed]) == pair, "language cycle: wraps favorites")
        var steps: [String] = []
        let driver = LanguageStreamDriver(closeIncoming: { steps.append("close-in") }, closeOutgoing: { steps.append("close-out") },
            openOutgoing: { steps.append("open-out:" + (defaults.string(forKey: "target") ?? "?")) },
            openIncoming: { steps.append("open-in:" + (defaults.string(forKey: "outTarget") ?? "?")) })
        let vm = Interpreter(defaults: defaults, languageStreamDriver: driver)
        vm.active = true
        vm.subtitlesEnabled = true
        vm.outgoingMode = .translation
        vm.recordConsent = true
        let source = vm.sourceSelection
        check(vm.cycleFavoriteLanguagePair(), "language cycle: active session accepts next favorite")
        check(steps == ["close-in", "close-out", "open-out:en", "open-in:ru"], "language cycle: both old streams close before opening either with new saved pair")
        check(vm.active && vm.recordConsent && vm.sourceSelection == source && vm.outgoingMode == .translation && vm.subtitlesEnabled,
              "language cycle: session, recording consent, source and direction choices survive")
        check(vm.languagePair == pair.reversed && FavoriteLanguagePairs.load(from: defaults, current: vm.languagePair) == [pair, pair.reversed],
              "language cycle: persists pair and stable favorites")
        steps.removeAll()
        check(vm.selectLanguagePair(pair.reversed) && steps.isEmpty, "language cycle: selecting current pair creates no new stream")
        check(!vm.selectLanguagePair(.init(mine: "invalid", peer: "en")) && steps.isEmpty, "language cycle: invalid pair cannot restart streams")
        vm.notebookSpeaking = true
        check(!vm.cycleFavoriteLanguagePair() && vm.languagePair == pair.reversed && steps.isEmpty, "language cycle: own speech capture defers language change")
        vm.notebookSpeaking = false
        vm.outgoingMode = .original
        check(vm.cycleFavoriteLanguagePair() && steps == ["close-in", "open-in:en"], "language cycle: local original outgoing route is not restarted")
        steps.removeAll()
        vm.subtitlesEnabled = false
        check(vm.cycleFavoriteLanguagePair() && steps.isEmpty, "language cycle: directions without cloud do not open paid streams")
        vm.active = false
        check(MeetingLanguageDirection.peer.select("ja", in: vm) && steps.isEmpty && vm.favoriteLanguagePairs.last?.peer == "ja",
              "language cycle: settings add supported pairs to saved favorites offline")
        check(!vm.callTranslationHeld && !vm.commandHoldActive && vm.beginCommandTranslationHold() == nil && !vm.callTranslationHeld,
              "command hold: inactive session never claims a microphone hold")
        vm.endCommandTranslationHold()
        check(!vm.callTranslationHeld, "command hold: unmatched release is harmless")

        let controls = RadialMenuLayout.controls
        let hints = OrbSurface(expanded: true, defaults: defaults)
        hints.trackPointer(inMenu: false, sector: .ownVoice, now: 1)
        check(hints.hint == nil && hints.preview == nil, "wheel hint: initial crossing does not flash a label or open a panel")
        hints.trackPointer(inMenu: false, sector: .captions, now: 1.10)
        hints.trackPointer(inMenu: false, sector: .captions, now: 1.24)
        check(hints.hint == nil, "wheel hint: dwell follows the latest sector")
        hints.trackPointer(inMenu: false, sector: .captions, now: 1.26)
        check(hints.hint == .captions && hints.preview == nil && hints.pinned == nil,
              "wheel hint: stationary pointer reveals only an inert caption")
        hints.trackPointer(inMenu: true, sector: nil, now: 1.27)
        check(hints.hint == nil, "wheel hint: leaving the sector dismisses even over transparent label bounds")
        hints.trackPointer(inMenu: false, sector: .language, now: 2, debounce: false)
        hints.toggleLanguagePicker()
        hints.trackPointer(inMenu: false, sector: .settings, now: 3, debounce: false)
        check(hints.hint == nil && hints.preview == .language && hints.pinned == .language,
              "wheel hint: actual picker replaces the label and survives neighboring hover")
        hints.dismissPanels()
        hints.trackPointer(inMenu: false, sector: .dictation, now: 4, debounce: false)
        hints.dragging = true
        check(hints.hint == nil, "wheel hint: drag clears the caption immediately")
        hints.dragging = false
        hints.trackPointer(inMenu: false, sector: .settings, now: 5)
        hints.expanded = false
        hints.trackPointer(inMenu: false, sector: .settings, now: 6)
        check(hints.hint == nil, "wheel hint: collapse cancels pending caption")
        let offHints = WheelAction.allCases.map { $0.hint(ownVoiceOn: false, captionsOn: false, dictating: false) }
        let onHints = WheelAction.allCases.map { $0.hint(ownVoiceOn: true, captionsOn: true, dictating: true) }
        check(offHints == ["Включить перевод моего голоса", "Показать субтитры", "Выбрать языки", "Начать диктовку", "Открыть настройки"] &&
              onHints == ["Выключить перевод моего голоса", "Скрыть субтитры", "Выбрать языки", "Остановить диктовку", "Открыть настройки"],
              "wheel hint: toggles describe the next action")
        for language in AppLanguage.allCases {
            check((offHints + onHints).allSatisfy { language == .russian || L10n.text($0, language: language) != $0 },
                  "wheel hint: every action is localized in " + language.rawValue)
        }
        let screen = CGRect(x: 0, y: 0, width: 1280, height: 800)
        hints.expanded = true
        for edge in [nil, OrbEdge.left, OrbEdge.right] {
            for y in [screen.minY, screen.midY, screen.maxY] {
                hints.edgePose = edge.map { OrbEdgePose(side: $0) }
                let x = edge.map { $0.wall(in: screen) } ?? screen.midX
                let placement = hints.arrange(at: CGPoint(x: x, y: y), in: screen)
                let side = StickyOrbGeometry.side(of: placement.hint, around: placement.ringFrame)
                check(screen.contains(placement.hint) && !placement.hint.intersects(placement.disk) &&
                      side == StickyOrbGeometry.side(of: placement.otherPreviews[.language]!, around: placement.ringFrame),
                      "wheel hint: label and panel share a safe attachment at \(String(describing: edge)) y=\(y)")
                for text in offHints + onHints {
                    let frame = OrbWheelHint.frame(text: text, reserved: placement.hint, ring: placement.ringFrame)
                    check(placement.hint.contains(frame) && !frame.intersects(placement.disk),
                          "wheel hint: native text capsule stays inside reserved geometry")
                }
            }
        }
        check(controls.compactMap(WheelAction.init) == WheelAction.allCases, "wheel: five sectors map one-to-one to their actions")
        check(controls.compactMap(WheelAction.init).map(\.title) == ["Мой голос", "Субтитры", "Язык", "Диктовка", "Настройки"], "wheel: approved five labels")
        check(WheelAction(.source) == nil && WheelAction(.models) == nil && WheelAction(.transport) == nil && WheelAction(.speech) == nil, "wheel: removed controls cannot dispatch current actions")
        let beforeLanguageTap = vm.languagePair
        var languagePickerOpened = 0
        WheelAction.language.perform(on: vm, languages: { languagePickerOpened += 1 }, settings: {})
        check(languagePickerOpened == 1 && vm.languagePair == beforeLanguageTap && steps.isEmpty,
              "wheel action: language tap opens picker without changing pair or streams")
        let languageHUD = SystemHUD()
        let languageBridge = SystemHUDSessionBridge(vm: vm, hud: languageHUD)
        languageBridge.consume(.languageChanged(myLanguage: "ru", peerLanguage: "de"))
        check(languageHUD.store.entries.isEmpty && languageHUD.visibleWindows.isEmpty,
              "language picker: language change produces no redundant top HUD")
        vm.outgoingMode = .original
        WheelAction.ownVoice.perform(on: vm, settings: {})
        check(vm.outgoingMode == .translation, "wheel action: own voice enables continuous translation")
        WheelAction.ownVoice.perform(on: vm, settings: {})
        check(vm.outgoingMode == .original, "wheel action: second own voice tap disables translation")
        WheelAction.captions.perform(on: vm, settings: {})
        check(vm.subtitlesEnabled && !vm.listeningMode.playsAudio, "wheel action: captions enables text without translated voice")
        _ = vm.toggleIncomingMode(.voice)
        WheelAction.captions.perform(on: vm, settings: {})
        check(!vm.subtitlesEnabled && vm.listeningMode.playsAudio, "wheel action: hiding captions preserves peer voice setting")
        var settingsOpened = 0
        WheelAction.settings.perform(on: vm, settings: { settingsOpened += 1 })
        check(settingsOpened == 1, "wheel action: settings dispatches window callback once")
    }
}
