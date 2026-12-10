import SwiftUI

@MainActor enum OrbLanguageTests {
    static func run() {
        let check = SelfTests.assert
        let name = "test.voicelab.language-sector." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let key = "studio.orb.controlOrder"
        defaults.set(RadialMenuLayout.legacyControls.map(\.rawValue), forKey: key)
        let stock = OrbSurface(expanded: true, defaults: defaults)
        check(stock.controlOrder == RadialMenuLayout.controls && Set(stock.controlOrder).count == 5,
              "session launch: restores stock five-sector wheel")
        let custom: [OrbControl] = [.settings, .ownVoice, .captions, .language, .dictation]
        defaults.set(["settings", "speech", "languages", "models", "source", "transport"], forKey: key)
        check(OrbSurface(defaults: defaults).controlOrder == custom,
              "wheel migration: removes old sectors and appends missing current actions")
        defaults.set(RadialMenuLayout.previousControls.map(\.rawValue), forKey: key)
        check(OrbSurface(defaults: defaults).controlOrder == RadialMenuLayout.controls,
              "wheel migration: previous stock layout adopts five current actions")
        defaults.set(["dictation", "unknown", "captions", "dictation", "source"], forKey: key)
        let migrated: [OrbControl] = [.dictation, .captions, .ownVoice, .language, .settings]
        check(OrbSurface(defaults: defaults).controlOrder == migrated && defaults.stringArray(forKey: key) == migrated.map(\.rawValue),
              "wheel migration: drops unknown and duplicate IDs, persists custom surviving order")
        check(RadialMenuLayout.migratedOrder(["unknown", "transport"]) == RadialMenuLayout.controls,
              "wheel migration: no surviving controls restores default order")
        for (index, control) in RadialMenuLayout.controls.enumerated() {
            stock.trackPointer(inMenu: false, sector: control, now: Double(index))
            check(stock.preview == nil && stock.pendingHoverPreview == nil, "wheel action: hovering \(control.rawValue) opens no card")
            stock.pin(control)
            check(stock.pinned == nil && stock.drawer == nil, "wheel action: \(control.rawValue) cannot pin a panel")
        }
        defaults.removeObject(forKey: key)
        stock.trackPointer(inMenu: false, sector: .transport, now: 1)
        check(stock.preview == .transport && stock.pinned == nil && !stock.sessionSetup,
              "session launch: hover opens inert session menu")
        stock.openLanguageChoice(.mine)
        check(stock.languageChoice == nil, "session launch: hover cannot edit")
        stock.pin(.transport)
        check(!stock.sessionSetup && stock.languageChoice == nil, "session launch: first click opens session controls")
        stock.beginSessionSetup()
        check(stock.radial && stock.sessionSetup && stock.pinned == .transport &&
              stock.languageChoice == nil && stock.otherPreviewSizes[.transport]?.height == 211,
              "session launch: start shows the language pair, retaining all five sectors")
        stock.openLanguageChoice(.mine)
        check(stock.editingLanguages && stock.languageChoice == .mine &&
              stock.otherPreviewSizes[.transport]?.height == 266,
              "session launch: nested picker stays inside session sector")
        stock.beginSessionSetup()
        check(stock.languageChoice == .mine, "session launch: repeated shortcut preserves the open picker")
        stock.closeLanguageChoice()
        check(stock.sessionSetup && !stock.editingLanguages, "session launch: Back returns to pair")
        stock.closeSessionSetup()
        check(stock.pinned == .transport && !stock.sessionSetup,
              "session launch: Back returns to session actions")
        stock.beginSessionSetup()
        stock.showSessionConsent()
        check(stock.drawer == .consent && !stock.sessionSetup,
              "session launch: mandatory consent remains a separate gate")
        stock.back()
        check(stock.radial && stock.sessionSetup && stock.pinned == .transport,
              "session launch: consent Back restores language configuration")
        stock.openLanguageChoice(.peer)
        stock.pin(.speech)
        check(!stock.sessionSetup && stock.languageChoice == nil && stock.pinned == .speech,
              "session launch: another sector clears picker")
        stock.beginSessionSetup()
        stock.openLanguageChoice(.mine)
        stock.toggleControls()
        check(!stock.radial && !stock.sessionSetup && stock.languageChoice == nil && stock.pinned == nil,
              "session launch: collapse clears selection")
        stock.beginSessionSetup()
        stock.openLanguageChoice(.peer)
        stock.activeSession = true
        check(!stock.sessionSetup && !stock.editingLanguages && stock.pinned == .transport,
              "session launch: live transition restores pause and recording controls")
        stock.beginSessionSetup()
        check(!stock.sessionSetup, "session launch: active session cannot open language setup")

        stock.toggleLanguagePicker()
        check(stock.radial && stock.pinned == .language && !stock.sessionSetup &&
              stock.callLanguageDirection == .peer,
              "globe picker: opens peer list during active session")
        stock.callLanguageDirection = .mine
        stock.toggleLanguagePicker()
        check(stock.pinned == nil && stock.preview == nil, "globe picker: second tap closes list")
        stock.toggleLanguagePicker()
        check(stock.callLanguageDirection == .peer, "globe picker: reopening starts with translation target")
        stock.drawer = .settings
        check(stock.pinned == nil, "globe picker: settings replaces list")
        stock.toggleLanguagePicker()
        stock.expanded = false
        check(stock.pinned == nil && stock.preview == nil, "globe picker: collapse closes list")

        let vm = Interpreter(defaults: defaults, languageStreamDriver: .init(closeIncoming: {}, closeOutgoing: {}, openOutgoing: {}, openIncoming: {}))
        let originalSource = vm.sourceSelection
        check(MeetingLanguageDirection.mine.select("vi", in: vm) &&
              MeetingLanguageDirection.peer.select("ja", in: vm) &&
              vm.target == "vi" && vm.outTarget == "ja" && vm.sourceSelection == originalSource,
              "session launch: changes both directions independently without touching source")
        check(defaults.string(forKey: "target") == "vi" && defaults.string(forKey: "outTarget") == "ja",
              "session launch: language choices persist")
        vm.active = true
        check(MeetingLanguageDirection.mine.select("en", in: vm) &&
              MeetingLanguageDirection.peer.select("ru", in: vm) && vm.target == "en" && vm.outTarget == "ru",
              "session languages: active session accepts controlled language changes")
        vm.active = false
        check(!MeetingLanguageDirection.mine.select("invalid", in: vm), "session launch: rejects invalid language code")
        let pairBeforeSwap = vm.languagePair
        check(vm.selectLanguagePair(pairBeforeSwap.reversed) && vm.languagePair == pairBeforeSwap.reversed,
              "language cards: swap uses the shared pair selection and persistence")
        vm.notebookSpeaking = true
        check(!MeetingLanguageDirection.mine.select("vi", in: vm) &&
              !vm.selectLanguagePair(pairBeforeSwap) && vm.languagePair == pairBeforeSwap.reversed,
              "language cards: selection and swap respect the same busy-state lock")
        vm.notebookSpeaking = false

        for screen in [CGRect(x: 0, y: 0, width: 1280, height: 800), CGRect(x: -800, y: 80, width: 800, height: 560)] {
            let orb = OrbSurface(expanded: true, defaults: defaults)
            orb.beginSessionSetup()
            for captions in [false, true] {
                orb.setCaptions(captions)
                for x in [screen.minX + 20, screen.minX + 45, screen.midX, screen.maxX - 45, screen.maxX - 20] {
                    for y in [screen.minY + 20, screen.midY, screen.maxY - 20] {
                        let place = orb.arrange(at: CGPoint(x: x, y: y), in: screen)
                        let points = Array(place.symbols.values)
                        check(place.radius == RadialMenuLayout.radius && points.count == 5 &&
                              place.symbols.allSatisfy { id, point in
                                  place.control(at: point) == id && screen.contains(CGRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20))
                              } && points.enumerated().allSatisfy { i, p in
                                  points.dropFirst(i + 1).allSatisfy { hypot(p.x - $0.x, p.y - $0.y) >= 20 }
                              }, "session launch: five visible separated hit targets at \(x), \(y), captions \(captions)")
                        let panel = place.otherPreviews[.transport]!
                        check(screen.contains(panel) && !panel.intersects(place.disk) &&
                              (!captions || !panel.intersects(place.capsule)),
                              "session launch: panel fits beside wheel and captions")
                        orb.openLanguageChoice(.peer)
                        let list = orb.arrange(at: CGPoint(x: x, y: y), in: screen)
                        let listPanel = list.otherPreviews[.transport]!
                        check(list.symbols == place.symbols && list.ringFrame == place.ringFrame &&
                              screen.contains(listPanel) && !listPanel.intersects(list.disk) &&
                              (!captions || !listPanel.intersects(list.capsule)),
                              "session launch: list opens without moving the wheel or covering captions")
                        orb.closeLanguageChoice()
                        let languagePanel = list.otherPreviews[.language]!
                        check(screen.contains(languagePanel) && !languagePanel.intersects(list.disk) &&
                              (!captions || !languagePanel.intersects(list.capsule)),
                              "globe picker: pair and list fit beside wheel and captions")
                    }
                }
                for edge in [OrbEdge.left, .right] {
                    orb.edgePose = OrbEdgePose(side: edge)
                    for y in [screen.minY, screen.midY, screen.maxY] {
                        let place = orb.arrange(at: CGPoint(x: edge.wall(in: screen), y: y), in: screen)
                        check(place.disk.width == RadialMenuLayout.radius && place.symbols.count == 5 &&
                              place.symbols.allSatisfy { id, point in place.control(at: point) == id && screen.contains(CGRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20)) },
                              "session launch: wall-attached half-wheel preserves five click targets")
                        let panel = place.otherPreviews[.transport]!
                        check(screen.contains(panel) && !panel.intersects(place.disk),
                              "session launch: attached panel remains within display")
                        let languagePanel = place.otherPreviews[.language]!
                        check(screen.contains(languagePanel) && !languagePanel.intersects(place.disk),
                              "globe picker: wall-attached list remains within display")
                    }
                }
                orb.edgePose = nil
            }
        }
    }
}
