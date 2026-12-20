import SwiftUI
import Foundation

private final class CoachingResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.path == "/v1/responses", request.httpMethod == "POST" else {
            client?.urlProtocol(self,didFailWithError:CallError("Unexpected test endpoint")); return
        }
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil)!
        let data = Data(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"Учебный отчёт"}]}]}"#.utf8)
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor enum NotebookTests {
    static func run() async {
        await DictationProviderTests.run()
        let check = SelfTests.assert
        let brandScreen = CGRect(x: 0, y: 0, width: 1280, height: 800)
        for side in [OrbEdge.left, .right] {
            for y in [brandScreen.minY, 10, brandScreen.midY, 790, brandScreen.maxY] {
                for radial in [false, true] {
                    for peek in [false, true] {
                        let pose = OrbEdgePose(side: side)
                        let hub = CGPoint(x: side.wall(in: brandScreen), y: y)
                        let ink = OrbHubInkLayout.make(hub: hub, pose: pose, radial: radial, peek: peek, screen: brandScreen)
                        let region = OrbHubInkLayout.glassRegion(hub: hub, pose: pose, radial: radial, peek: peek)
                        check(ink.width >= 8 && ink.width <= 26 && OrbHubInkLayout.inkEnvelope(center: ink.center, width: ink.width).allSatisfy {
                            brandScreen.contains($0) && region.contains($0)
                        }, "Orbit: pulse and recording ink stay on glass \(side.rawValue) y=\(y) radial=\(radial) peek=\(peek)")
                    }
                }
            }
        }
        // Stable glass backing: translated contours must have the same bounds
        // and hit geometry at every expansion/retraction sample.
        let canvasOffset = CGPoint(x: 430, y: 280)
        for target in [CGRect(x: -330, y: -90, width: 248, height: 180), CGRect(x: 90, y: -110, width: 286, height: 220)] {
            for step in 0...24 {
                let sheet = StickyPreviewMotion.frame(target: target, radius: 76, progress: CGFloat(step) / 24)
                let orb = CGRect(x: -76, y: -76, width: 152, height: 152)
                let bounds = orb.union(sheet).union(.zero)
                // Match the original production path normalization, including
                // the zero-size child target. Union operates in local positive
                // coordinates before the final projection onto the canvas.
                let tx = canvasOffset.x + bounds.minX, ty = canvasOffset.y + bounds.minY
                let original = StickyGlassSilhouette(orb: orb.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                    menu: sheet.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                    submenu: CGRect.zero.offsetBy(dx: -bounds.minX, dy: -bounds.minY))
                let a = original.path(in: CGRect(origin: .zero, size: bounds.size))
                let b = original.translated(dx: tx, dy: ty).path(in: CGRect(x: 0, y: 0, width: 1000, height: 700))
                let expected = a.boundingRect.offsetBy(dx: tx, dy: ty)
                let actual = b.boundingRect
                check(abs(actual.minX - expected.minX) < 0.05 && abs(actual.minY - expected.minY) < 0.05 &&
                      abs(actual.width - expected.width) < 0.05 && abs(actual.height - expected.height) < 0.05 &&
                      a.contains(CGPoint(x: -bounds.minX, y: -bounds.minY)) && b.contains(canvasOffset) &&
                      b.contains(CGPoint(x: sheet.midX + canvasOffset.x, y: sheet.midY + canvasOffset.y)) == a.contains(CGPoint(x: sheet.midX - bounds.minX, y: sheet.midY - bounds.minY)),
                      "glass anti-flicker: a fixed compositor canvas preserves the silhouette through frame \(step)")
            }
        }
        check(OrbGlassLook.resolve(nil) == .regular && OrbGlassLook.resolve("regular") == .regular &&
              OrbGlassLook.resolve("clear") == .clear && OrbGlassLook.resolve("painted") == .painted &&
              OrbGlassLook.resolve("legacy-unknown") == .regular,
              "unified design: Claude's approved frosted system glass is the default")
        let mergedWheel = OrbSurface(expanded: true)
        check(mergedWheel.radial && mergedWheel.wheelOpen, "unified design: bare wheel supports hover previews")
        for drawer: OrbDrawer in [.models, .source, .settings] {
            mergedWheel.drawer = drawer
            check(mergedWheel.wheelOpen && !mergedWheel.radial,
                  "unified design: open \(drawer) page keeps the wheel visible")
        }
        mergedWheel.drawer = .consent
        check(!mergedWheel.radial && !mergedWheel.wheelOpen, "unified design: consent retains the dedicated launch layout")
        mergedWheel.drawer = nil
        mergedWheel.toggleControls()
        check(!mergedWheel.radial && !mergedWheel.wheelOpen, "unified design: only collapse closes the wheel")
        for policy in NotebookReviewPolicy.allCases {
            check(policy.settingAutomatic(true) == .automatic &&
                  policy.settingAutomatic(false) == (policy == .automatic ? .local : policy),
                  "unified review: both switches use the same opt-in and preserve local settings for \(policy.rawValue)")
        }
        check(CaptionTail.lastLines("Код 29",width:250) == "Код 29","captions: short value stays intact")
        check(Interpreter.monitorOutputGain(0.8,ducked:true) == Float(0.2) &&
              Interpreter.monitorOutputGain(0,ducked:true) == 0 && Interpreter.monitorOutputGain(0.8,ducked:false) == Float(0.8),
              "monitor: duck scales only the local copy and preserves silence")
        let speechSuite = "test.voicelab.speech." + UUID().uuidString
        let speechPrefs = UserDefaults(suiteName: speechSuite)!
        defer { speechPrefs.removePersistentDomain(forName: speechSuite) }
        speechPrefs.set(0.67, forKey: "studio.monitor.gain")
        let speechSession = Interpreter(defaults: speechPrefs)
        func speechPanelIsOff() -> Bool {
            !speechSession.listeningMode.playsAudio && !speechSession.subtitlesEnabled && speechSession.outgoingMode != .translation &&
            !speechSession.notebookSpeaking && !speechSession.notebookInterrupting && !speechSession.monitorDucked
        }
        check(speechPanelIsOff(), "speech panel: a fresh call starts without active translation or capture")
        speechSession.listeningMode = .mixed
        speechSession.subtitlesEnabled = true
        speechSession.outgoingMode = .translation
        speechSession.notebookSpeaking = true
        speechSession.setMonitorDucked(true)
        check(speechSession.ownTranslationVolume == 0.67, "self-monitor restores the previous local gain")
        speechSession.toggleOwnMonitor()
        check(Interpreter(defaults: speechPrefs).ownTranslationVolume == 0, "self-monitor preserves an explicit mute on relaunch")
        speechSession.toggleOwnMonitor()
        check(speechSession.ownTranslationVolume == 0.67, "self-monitor unmute restores the selected level")
        speechSession.stop()
        check(speechPanelIsOff() && speechSession.outgoingMode == .original && speechSession.ownTranslationVolume == 0.67, "ending a call clears capture and preserves the local listening level")
        speechSession.outgoingMode = .muted
        speechSession.stop()
        check(speechPanelIsOff() && speechSession.outgoingMode == .muted, "speech panel: resetting cannot reopen a muted microphone")
        let layoutSuite = "test.voicelab.orbOrder." + UUID().uuidString
        if let prefs = UserDefaults(suiteName: layoutSuite) {
            defer { prefs.removePersistentDomain(forName: layoutSuite) }
            let orb = OrbSurface(defaults: prefs)
            orb.beginLayoutEdit()
            orb.trackPointer(inMenu: false, sector: .settings, now: 1)
            orb.moveInDraft(.settings, to: 0)
            let moved: [OrbControl] = [.settings, .ownVoice, .captions, .language, .dictation]
            check(orb.radial && orb.preview == nil && orb.draftOrder == moved &&
                  OrbSurface(defaults: prefs).controlOrder == RadialMenuLayout.controls,
                  "orb editor: rearranging is a preview until confirmed")
            orb.cancelLayoutEdit()
            check(!orb.editingOrder && orb.controlOrder == RadialMenuLayout.controls, "orb editor: cancel restores original order")
            orb.beginLayoutEdit()
            orb.moveInDraft(.settings, to: 0)
            let screen = CGRect(x: -800, y: 0, width: 800, height: 560)
            let anchor = CGPoint(x: -20, y: 540)
            orb.setCaptions(true)
            let before = orb.arrange(at: anchor, in: screen)
            check(screen.contains(before.layoutEditor) && !before.layoutEditor.intersects(before.capsule) &&
                  !before.layoutEditor.intersects(before.disk), "orb editor: controls fit next to captions at screen corner")
            orb.confirmLayoutEdit()
            let after = OrbSurface(defaults: prefs).arrange(at: anchor, in: screen)
            check(OrbSurface(defaults: prefs).controlOrder == moved && after.symbols[.settings] == before.symbols[.ownVoice] &&
                  after.symbols.allSatisfy { after.control(at: $0.value) == $0.key },
                  "orb editor: saved visual order and click targets survive restart")
            orb.beginLayoutEdit()
            orb.moveInDraft(.language, to: 0)
            orb.showSettings()
            check(!orb.editingOrder && orb.controlOrder == moved, "orb editor: opening another drawer discards unfinished edit")
        }
        var live = LiveCaptionPhrases()
        let now = Date()
        live.append("Перв", direction: .incoming, at: now)
        let firstID = live.recent(includeOutgoing: false).first?.id
        live.append("ая. Вторая", direction: .incoming, at: now)
        let pair = live.recent(includeOutgoing: false)
        check(pair.map(\.text) == ["Первая.", "Вторая"] && pair.first?.id == firstID, "captions: streamed word keeps its row and the next sentence pushes it up")
        live.preview("Черновик", at: now)
        let draftID = live.recent(includeOutgoing: false).last?.id
        live.preview("Уточнение", at: now)
        live.append("\nУточнение", direction: .incoming, at: now)
        check(live.recent(includeOutgoing: false).last?.id == draftID && live.recent(includeOutgoing: false).count == 3, "captions: corrected draft and final share one row")
        live.append("Мой ответ", direction: .outgoing, at: now.addingTimeInterval(1))
        check(live.recent(includeOutgoing:true).last?.id.direction == .outgoing && live.recent(includeOutgoing:false).count == 3, "captions: two directions have independent phrase identities")
        check(LiveCaptionPhrases.visible(pair, at:now.addingTimeInterval(8)).map(\.text) == ["Вторая"] && LiveCaptionPhrases.visible(pair, at:now.addingTimeInterval(10)).isEmpty, "captions: older text dissolves first and an idle stack clears")
        let longSpeech = "Давай подробно обсудим следующую версию приложения, чтобы договориться о сроках, проверить качество перевода во время длинного разговора и заранее подготовить все материалы для нашей следующей встречи. После этого мы сможем сравнить результаты и выбрать удобное время для повторной проверки."
        for chunkSize in [1, 7, 37] {
            var feed = CaptionPhraseFeed(.incoming)
            var observed: [Int: String] = [:]
            let characters = Array(longSpeech)
            for offset in stride(from: 0, to: characters.count, by: chunkSize) {
                feed.append(String(characters[offset..<min(offset + chunkSize, characters.count)]), at: now)
                for phrase in feed.phrases { observed[phrase.id.number] = phrase.text }
            }
            let parts = observed.keys.sorted().compactMap { observed[$0] }
            check(parts.count > 3 && parts.joined(separator: " ") == longSpeech,
                  "captions: long speech preserves every word across streamed chunks of \(chunkSize) characters")
            let fonts = [NSFont.systemFont(ofSize: 15, weight: .semibold), NSFont.systemFont(ofSize: 13, weight: .medium)]
            check(parts.allSatisfy { text in fonts.enumerated().allSatisfy { index, font in
                let height = (text as NSString).boundingRect(with: NSSize(width: index == 0 ? 300 : 284, height: 1000),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
                return height <= ceil(font.ascender - font.descender + font.leading) * 2 + 1
            } }, "captions: long speech chunks fit two lines in both tile sizes at the narrowest orb width")
        }
        let initialSlots = CaptionStackLayout.slots(Array(pair.prefix(1)))
        let nextSlots = CaptionStackLayout.slots(pair)
        check(initialSlots.last?.id == nextSlots.last?.id && nextSlots.last?.phrase.id != initialSlots.last?.phrase.id,
              "captions: new speech replaces ink in the stable current glass slot")
        check(nextSlots.first?.depth == 1 && nextSlots.first?.phrase.id == initialSlots.last?.phrase.id,
              "captions: completed phrase occupies its history slot without resizing the current row")
        var updatedPair = pair
        updatedPair[updatedPair.count - 1].text += " реплика"
        check(CaptionStackLayout.slots(updatedPair).map(\.id) == nextSlots.map(\.id),
              "captions: word deltas preserve all visible slot identities")
        check(CaptionStackLayout.slots(Array(pair.suffix(1))).last?.id == initialSlots.last?.id,
              "captions: expiring history leaves the current glass and ink anchored")
        check(CaptionStackLayout.slots([]).isEmpty, "captions: empty feed has no stale text slots")
        let captionPanel = CGRect(x: 100, y: 100, width: 380, height: CaptionStackLayout.headerHeight)
        let currentTile = CaptionStackLayout.currentTile(in: captionPanel, history: false, extendsUp: false)
        let historyPanel = captionPanel
        check(captionPanel.contains(currentTile) &&
              currentTile == CaptionStackLayout.currentTile(in: historyPanel, history: true, extendsUp: false) &&
              currentTile.height == CaptionStackLayout.currentHeight,
              "captions: reading history in place preserves native phrase size and identical link location")
        let display = CGRect(x: -1400, y: -140, width: 1400, height: 900)
        let dock = CGRect(x: -840, y: 180, width: 360, height: CaptionStackLayout.headerHeight)
        var docking = CaptionDocking()
        docking.move(by: CGPoint(x: -30, y: 0), dock: dock, screen: display)
        check(docking.strength(dock: dock) == 0.5 && docking.drop(dock: dock, overHub: false),
              "caption drag: a short pull thins the bridge and springs back")
        docking.settle(nil)
        docking.move(by: CGPoint(x: -110, y: 25), dock: dock, screen: display)
        check(docking.strength(dock: dock) == 0 && !docking.drop(dock: dock, overHub: false),
              "caption drag: stretching past the threshold detaches without a click")
        let newDock = dock.offsetBy(dx: 90, dy: 100)
        check(docking.header(dock: newDock, in: display) == dock.offsetBy(dx: -110, dy: 25),
              "caption drag: moving the orb leaves the detached stack at the drop point")
        let restoredCaptions = CaptionDocking(floating: docking.floating)
        check(restoredCaptions.header(dock: newDock, in: display) == docking.floating,
              "caption drag: restoring a detached position keeps the screen coordinates")
        docking.move(by: CGPoint(x: 4000, y: -4000), dock: dock, screen: display)
        let cornerHeader = docking.header(dock: dock, in: display)
        check(display.contains(cornerHeader) && cornerHeader.height == CaptionStackLayout.headerHeight,
              "caption drag: the full stack and history stay on screen at a corner")
        docking.move(by: CGPoint(x: 100, y: -25), dock: dock, screen: display)
        check(docking.strength(dock: dock) > 0 && docking.drop(dock: dock, overHub: false),
              "caption drag: returning within the smaller capture radius reconnects to the orb")
        docking.settle(nil)
        check(docking.floating == nil && docking.header(dock: newDock, in: display) == newDock,
              "caption drag: after reattaching the stack follows the orb again")
        let contact = CaptionDocking.Contact(hub: CGPoint(x: -700, y: 430), radius: 20, visibleCount: 1)
        let opposite = CGRect(x: contact.hub.x - 34 - 360, y: contact.hub.y - CaptionStackLayout.latestCenterFromBottom,
                              width: 360, height: CaptionStackLayout.headerHeight)
        var edgeCapture = CaptionDocking(floating: opposite)
        edgeCapture.move(by: .zero, dock: dock, screen: display)
        check(edgeCapture.strength(dock: dock) == 0 && edgeCapture.strength(dock: dock, contact: contact) > 0 &&
              edgeCapture.drop(dock: dock, overHub: false, contact: contact),
              "caption drag: a visible tile edge captures from the opposite side without the cursor crossing the orb")
        var farCapture = CaptionDocking(floating: opposite.offsetBy(dx: -100, dy: 0))
        farCapture.move(by: .zero, dock: dock, screen: display)
        check(farCapture.strength(dock: dock, contact: contact) == 0 &&
              !farCapture.drop(dock: dock, overHub: false, contact: contact),
              "caption drag: a distant floating tile remains independent")
        let allSidesScreen = CGRect(x: -1200, y: -800, width: 2400, height: 1600)
        let allSidesDock = CGRect(x: 80, y: -CaptionStackLayout.latestCenterFromBottom, width: 360, height: CaptionStackLayout.headerHeight)
        for step in 0..<24 {
            let angle = CGFloat(step) * .pi / 12
            let n = CGPoint(x: cos(angle), y: sin(angle))
            let row = CaptionStackLayout.currentTile(in: CGRect(origin: .zero, size: allSidesDock.size), history: false, extendsUp: false)
            let core = row.insetBy(dx: CaptionStackLayout.cornerRadius, dy: CaptionStackLayout.cornerRadius)
            let anchor = CGPoint(x: abs(n.x) < 0.001 ? 0.5 : (n.x > 0 ? 0 : 1),
                                 y: abs(n.y) < 0.001 ? 0.5 : (n.y > 0 ? 0 : 1))
            let target = allSidesDock.offsetBy(dx: n.x * 48 - core.minX - anchor.x * core.width - allSidesDock.minX,
                                              dy: n.y * 48 - core.minY - anchor.y * core.height - allSidesDock.minY)
            let compactContact = CaptionDocking.Contact(hub: .zero, radius: 20, visibleCount: 1)
            var attached = CaptionDocking(floating: target)
            attached.move(by: .zero, dock: allSidesDock, screen: allSidesScreen)
            check(attached.drop(dock: allSidesDock, overHub: false, contact: compactContact),
                  "caption arbitrary contact: captures at \(step * 15) degrees")
            attached.settle(nil)
            let joined = attached.attachedDock(default: allSidesDock, contact: compactContact, screen: allSidesScreen)
            check(attached.attachment != nil && abs(compactContact.gap(to: joined) - 7) < 0.01 &&
                  hypot(joined.minX - target.minX, joined.minY - target.minY) < 10,
                  "caption arbitrary contact: retains the dropped contact at \(step * 15) degrees")
            let shifted = CaptionDocking.Contact(hub: CGPoint(x: 145, y: -87), radius: 20, visibleCount: 1)
            let moved = attached.attachedDock(default: allSidesDock, contact: shifted, screen: allSidesScreen)
            check(abs(moved.minX - joined.minX - 145) < 0.01 && abs(moved.minY - joined.minY + 87) < 0.01,
                  "caption arbitrary contact: follows orb movement at \(step * 15) degrees")
            let expandedContact = CaptionDocking.Contact(hub: .zero, radius: 76, visibleCount: 1)
            let expanded = attached.attachedDock(default: allSidesDock, contact: expandedContact, screen: allSidesScreen)
            check(abs(expandedContact.gap(to: expanded) - 7) < 0.01 &&
                  abs(expanded.minX - joined.minX - n.x * 56) < 0.01 && abs(expanded.minY - joined.minY - n.y * 56) < 0.01,
                  "caption arbitrary contact: preserves rim contact when the wheel expands at \(step * 15) degrees")
            for count in [3, 2, 1, 0] {
                let changing = CaptionDocking.Contact(hub: .zero, radius: 76, visibleCount: count)
                let frame = attached.attachedDock(default: allSidesDock, contact: changing, screen: allSidesScreen)
                check(abs(changing.gap(to: frame) - 7) < 0.01 && allSidesScreen.contains(frame),
                      "caption arbitrary contact: \(count) rows remain clear and attached at \(step * 15) degrees")
            }
            let encoded = attached.attachment.flatMap { try? JSONEncoder().encode($0) }
            let decoded = encoded.flatMap { try? JSONDecoder().decode(CaptionDocking.Attachment.self, from: $0) }
            let restored = CaptionDocking(attachment: decoded)
            check(restored.attachedDock(default: allSidesDock, contact: compactContact, screen: allSidesScreen) == joined,
                  "caption arbitrary contact: relaunch restores the contact at \(step * 15) degrees")
            for edgeHub in [CGPoint(x: -1170, y: 0), CGPoint(x: 1170, y: 0), CGPoint(x: 0, y: -770), CGPoint(x: 0, y: 770)] {
                let edge = CaptionDocking.Contact(hub: edgeHub, radius: 20, visibleCount: 3)
                let fallback = allSidesDock.offsetBy(dx: edgeHub.x, dy: edgeHub.y)
                let frame = attached.attachedDock(default: fallback, contact: edge, screen: allSidesScreen)
                check(allSidesScreen.contains(frame) && edge.gap(to: frame) >= 6.99 && edge.gap(to: frame) <= CaptionDocking.captureDistance,
                      "caption arbitrary contact: stays visible and connected at display edge \(edgeHub), angle \(step * 15)")
            }
            attached.move(by: CGPoint(x: 0, y: -600), dock: joined, screen: allSidesScreen)
            check(!attached.drop(dock: joined, overHub: false, contact: compactContact) && attached.attachment == nil,
                  "caption arbitrary contact: dragging away clears the contact at \(step * 15) degrees")
        }
        let invalidAttachment = CaptionDocking.Attachment(normal: CGPoint(x: 5, y: 0), anchor: .zero, depth: 0)
        check(CaptionDocking(attachment: invalidAttachment).attachment == nil,
              "caption arbitrary contact: malformed saved geometry falls back to the default dock")
        let threeRows = CaptionDocking.Contact(hub: .zero, radius: 20, visibleCount: 3)
        let topRow = CaptionStackLayout.nearestTile(in: CGRect(origin: .zero, size: allSidesDock.size),
            to: CGPoint(x: 180, y: 1000), visibleCount: 3)!.rect
        let below = CGRect(x: -180, y: -34 - topRow.maxY, width: 360, height: CaptionStackLayout.headerHeight)
        var olderContact = CaptionDocking(floating: below)
        olderContact.move(by: .zero, dock: allSidesDock, screen: allSidesScreen)
        check(olderContact.drop(dock: allSidesDock, overHub: false, contact: threeRows) && olderContact.attachment?.depth == 2,
              "caption arbitrary contact: a stack below the orb attaches through its closest older row")
        olderContact.settle(nil)
        for count in [3, 2, 1, 0, 3] {
            let changing = CaptionDocking.Contact(hub: .zero, radius: 20, visibleCount: count)
            let frame = olderContact.attachedDock(default: allSidesDock, contact: changing, screen: allSidesScreen)
            let nearest = CaptionStackLayout.nearestTile(in: frame, to: .zero, visibleCount: count)!
            check(nearest.depth == max(0, count - 1) && abs(changing.gap(to: frame) - 7) < 0.01 && nearest.rect.maxY < 0,
                  "caption arbitrary contact: an older-row attachment stays below the orb as the count changes to \(count)")
        }
        let following = OrbSurface()
        following.setCaptions(true)
        following.captionDocking = olderContact
        let firstPlacement = following.arrange(at: .zero, in: allSidesScreen, visibleCaptions: 3)
        let nextPlacement = following.arrange(at: CGPoint(x: 120, y: -90), in: allSidesScreen, visibleCaptions: 3)
        check(abs(nextPlacement.captionDock.minX - firstPlacement.captionDock.minX - 120) < 0.01 &&
              abs(nextPlacement.captionDock.minY - firstPlacement.captionDock.minY + 90) < 0.01,
              "caption arbitrary contact: production orb layout carries the selected contact when the group moves")
        let hub = CGPoint(x: currentTile.minX - 34, y: currentTile.midY)
        let orbShape = StickyOrbGeometry.orbFrame(at: hub)
        let joinedCaption = StickyGlassSilhouette(orb: orbShape, menu: .zero, submenu: .zero,
                                                   caption: currentTile).path(in: orbShape.union(currentTile))
        check(joinedCaption.contains(hub) && joinedCaption.contains(CGPoint(x: currentTile.midX, y: currentTile.midY)) &&
              joinedCaption.contains(CGPoint(x: (orbShape.maxX + currentTile.minX) / 2, y: hub.y)) &&
              !joinedCaption.contains(CGPoint(x: currentTile.midX, y: currentTile.maxY + CaptionStackLayout.spacing + 8)),
              "captions: latest glass tile and orb share a contour without covering previous tiles")
        let above = CGPoint(x: captionPanel.midX, y: captionPanel.maxY + 30)
        check([3, 2, 1, 0].map { CaptionStackLayout.nearestTile(in: captionPanel, to: above, visibleCount: $0)?.depth } == [2, 1, 0, 0],
              "captions: an orb above the stack attaches to the nearest occupied row as older phrases expire")
        check(CaptionStackLayout.nearestTile(in: captionPanel, to: hub, visibleCount: 3)?.depth == 0 &&
              CaptionStackLayout.nearestTile(in: captionPanel, to: hub, visibleCount: 3, strength: 0) == nil &&
              CaptionStackLayout.nearestTile(in: captionPanel, to: above, visibleCount: 1, maximumDistance: 25) == nil,
              "captions: side attachment selects the current row; detached or out-of-range stacks have no bridge")
        let captionScreen = CGRect(x: 0, y: 0, width: 1280, height: 800)
        for side in [nil, OrbEdge.left, OrbEdge.right] as [OrbEdge?] {
            let specimen = OrbSurface()
            specimen.setCaptions(true)
            specimen.edgePose = side.map { OrbEdgePose(side: $0) }
            let point = CGPoint(x: side?.wall(in: captionScreen) ?? captionScreen.midX, y: captionScreen.midY)
            specimen.extendsRight = point.x < captionScreen.midX
            let placed = specimen.arrange(at: point, in: captionScreen)
            let header = specimen.captionDocking.header(dock: placed.captionDock, in: captionScreen)
            let nearest = CaptionStackLayout.nearestTile(in: header, to: placed.hub, visibleCount: 3,
                strength: specimen.captionDocking.strength(dock: placed.captionDock))!
            let orb = StickyOrbGeometry.orbFrame(at: placed.hub)
            let shape = StickyGlassSilhouette(orb: orb, menu: .zero, submenu: .zero,
                edgePose: specimen.edgePose, caption: nearest.rect).path(in: orb.union(nearest.rect))
            let onRight = nearest.rect.midX > placed.hub.x
            let rim = placed.hub.x + (onRight ? 1 : -1) * (side == nil ? StickyOrbGeometry.orbRadius : OrbEdgePose.depth(peek: 0))
            let facing = onRight ? nearest.rect.minX : nearest.rect.maxX
            let bridge = CGPoint(x: (rim + facing) / 2, y: placed.hub.y)
            let otherRow = CGPoint(x: nearest.rect.midX, y: nearest.rect.maxY + CaptionStackLayout.spacing + CaptionStackLayout.previousHeight / 2)
            check(nearest.depth == 0 && captionScreen.contains(header) && abs(nearest.rect.midY - placed.hub.y) < 0.01 &&
                  shape.contains(bridge) && !shape.contains(otherRow),
                  "captions: actual compact layout shares a continuous bridge with exactly one row at \(String(describing: side))")
            let detached = CaptionDocking(floating: header.offsetBy(dx: 20, dy: 70))
            check(CaptionStackLayout.nearestTile(in: detached.header(dock: placed.captionDock, in: captionScreen), to: placed.hub,
                visibleCount: 3, strength: detached.strength(dock: placed.captionDock)) == nil,
                "captions: a moved floating stack renders independently of the orb")
        }
        for screen in [captionScreen, CGRect(x: -1400, y: -140, width: 1400, height: 900)] {
            for side in [nil, OrbEdge.left, OrbEdge.right] as [OrbEdge?] {
                for y in [screen.minY + 76, screen.midY, screen.maxY - 76] {
                    let specimen = OrbSurface(expanded: true)
                    specimen.setCaptions(true)
                    specimen.edgePose = side.map { OrbEdgePose(side: $0) }
                    let point = CGPoint(x: side?.wall(in: screen) ?? screen.midX, y: y)
                    let placed = specimen.arrange(at: point, in: screen)
                    let hub = placed.visibleHub(radial: true)
                    for count in [0, 1, 3] {
                        let contact = CaptionDocking.Contact(hub: hub, radius: placed.radius, visibleCount: count)
                        let tile = CaptionStackLayout.nearestTile(in: placed.captionDock, to: hub, visibleCount: count)!
                        check(screen.contains(placed.captionDock) && !tile.rect.intersects(placed.disk) &&
                              contact.gap(to: placed.captionDock) <= CaptionDocking.captureDistance,
                              "captions: expanded wheel keeps \(count) visible rows joined at \(point), edge \(String(describing: side))")
                    }
                }
            }
        }
        // A fixed-height stack at the top corner moves its current row down.
        // The default dock must repair contact just like a saved attachment.
        for screen in [CGRect(x: 0, y: 62, width: 1512, height: 888),
                       CGRect(x: -1512, y: -200, width: 1512, height: 888)] {
            for x in [screen.minX, screen.maxX] {
                for y in [screen.minY, screen.maxY] {
                    let hub = CGPoint(x: x, y: y)
                    let dock = CGRect(x: x < screen.midX ? x + 83 : x - 420,
                        y: y - CaptionStackLayout.latestCenterFromBottom,
                        width: 337, height: CaptionStackLayout.headerHeight)
                    for count in [0, 1, 2, 3] {
                        let contact = CaptionDocking.Contact(hub: hub, radius: 76, visibleCount: count)
                        let header = CaptionDocking().attachedDock(default: dock, contact: contact, screen: screen)
                        let tile = CaptionStackLayout.nearestTile(in: header, to: hub, visibleCount: count)!
                        let neck = StickyGlassSilhouette.bridge(
                            from: CGRect(x: x - 76, y: y - 76, width: 152, height: 152), radius: 76,
                            to: tile.rect, radius: CaptionStackLayout.cornerRadius,
                            startWidth: 24, endWidth: 17, maximumDistance: CaptionDocking.breakDistance)
                        check(screen.insetBy(dx: 3, dy: 3).contains(header) &&
                              contact.gap(to: header) >= 6.99 && contact.gap(to: header) <= CaptionDocking.captureDistance && neck != nil,
                              "captions: default corner dock keeps \(count) visible rows on screen with a real short glass neck at \(hub)")
                        let occupied = CaptionDocking.occupiedFrame(in: header, visibleCount: count, history: false)
                        let current = CaptionStackLayout.currentTile(in: header, history: false, extendsUp: false)
                        let rows = (0..<max(1, count)).map { depth in
                            depth == 0 ? current : CGRect(x: current.minX,
                                y: current.maxY + CaptionStackLayout.spacing + CGFloat(depth - 1) *
                                    (CaptionStackLayout.previousHeight + CaptionStackLayout.spacing),
                                width: current.width, height: CaptionStackLayout.previousHeight)
                        }
                        let footer = CGRect(x: current.minX,
                            y: current.minY - CaptionStackLayout.spacing - CaptionStackLayout.footerHeight,
                            width: current.width, height: CaptionStackLayout.footerHeight)
                        check(rows.allSatisfy { occupied.contains($0) } && occupied.contains(footer) &&
                              abs(occupied.maxY - rows.last!.maxY) < 0.001 &&
                              CaptionDocking.occupiedFrame(in: header, visibleCount: count, history: true) == header,
                              "captions: occupancy covers every real row and footer, preserves full history, and excludes empty slots for \(count) rows")
                        let specimen = OrbSurface(expanded: true)
                        specimen.setCaptions(true)
                        specimen.edgePose = OrbEdgePose(side: x < screen.midX ? .left : .right)
                        let geometry = specimen.arrange(at: hub, in: screen, visibleCaptions: count)
                        let actualTile = CaptionStackLayout.nearestTile(in: geometry.captionDock,
                            to: geometry.ringCenter, visibleCount: count)!
                        let actualNeck = StickyGlassSilhouette.bridge(from: geometry.ringFrame, radius: geometry.radius,
                            to: actualTile.rect, radius: CaptionStackLayout.cornerRadius,
                            startWidth: 24, endWidth: 17, maximumDistance: CaptionDocking.breakDistance)
                        check(screen.contains(geometry.captionDock) && actualNeck != nil &&
                              geometry.symbols.allSatisfy { geometry.control(at: $0.value) == $0.key && !geometry.capsule.contains($0.value) } &&
                              CaptionDocking.Contact(hub: geometry.ringCenter, radius: geometry.radius,
                                  visibleCount: count).gap(to: geometry.captionDock) >= 6.99 &&
                              geometry.otherPreviews.values.allSatisfy { screen.contains($0) && !$0.intersects(geometry.disk) && !$0.intersects(geometry.capsule) },
                              "captions: production corner arrangement keeps a real neck, free wheel sectors, and separate sticky previews with \(count) rows at \(hub)")
                    }
                    let history = OrbSurface(expanded: true)
                    history.setCaptions(true); history.history = true
                    history.edgePose = OrbEdgePose(side: x < screen.midX ? .left : .right)
                    let layout = history.arrange(at: hub, in: screen)
                    let current = CaptionStackLayout.currentTile(in: layout.captionDock, history: false, extendsUp: false)
                    let historyBody = CGRect(x: current.minX, y: current.minY,
                        width: current.width, height: CaptionStackLayout.stackHeight)
                    check(layout.capsule == layout.captionDock &&
                          layout.symbols.values.allSatisfy { !layout.capsule.contains($0) } &&
                          CaptionStackLayout.distance(from: layout.ringCenter, to: historyBody) >= layout.radius,
                          "captions: full history body keeps its complete reservation and clears corner wheel at \(hub)")
                }
                let hub = CGPoint(x: x, y: screen.midY)
                let dock = CGRect(x: x < screen.midX ? x + 83 : x - 420,
                    y: hub.y - CaptionStackLayout.latestCenterFromBottom,
                    width: 337, height: CaptionStackLayout.headerHeight)
                for count in [0, 1, 2, 3] {
                    let placed = CaptionDocking().attachedDock(default: dock,
                        contact: .init(hub: hub, radius: 76, visibleCount: count), screen: screen)
                    check(placed == dock, "captions: default mid-edge dock stays unchanged with \(count) visible rows at \(hub)")
                }
            }
        }
        let runningBrowser = Source(id: 41, name: "Chrome", bundle: "com.google.Chrome")
        let installedZoom = InstalledCallSource(bundle: "us.zoom.xos", name: "Zoom", url: URL(fileURLWithPath: "/Applications/zoom.us.app"))
        let installedBrowser = InstalledCallSource(bundle: runningBrowser.bundle, name: runningBrowser.name, url: URL(fileURLWithPath: "/Applications/Chrome.app"))
        let candidates = CallSourcePicker.options(running: [runningBrowser], installed: [installedZoom, installedBrowser],
                                                   active: false, selected: .running(runningBrowser.id))
        check(candidates.map(\.id) == [.running(runningBrowser.id), .installed(installedZoom.bundle)] &&
              CallSourcePicker.options(running: [runningBrowser], installed: [installedZoom, installedBrowser],
                                       active: true, selected: nil).map(\.id) == [.running(runningBrowser.id)],
              "source picker: idle launch restores installed Zoom, while live handoff exposes only actual processes")
        var slow = CaptionPhraseFeed(.incoming)
        slow.append("Версия 3.", at: now); slow.append("14", at: now)
        slow.append("Новая реплика", at: now.addingTimeInterval(4))
        check(slow.phrases.map(\.text) == ["Версия 3.14","Новая реплика"], "captions: decimals stay intact and a speech pause starts a phrase")
        let narrow = CaptionTail.lastLines("Обсудим сегодня. Код 29",width:54)
        check(narrow.hasSuffix("29") && narrow.components(separatedBy:"\n").count <= 2,"captions: narrow column preserves the newest number within two lines")
        let roundZones: [OrbControl:CGRect] = [.source:CGRect(x:0,y:0,width:32,height:32),.models:CGRect(x:42,y:0,width:32,height:32)]
        check(OrbControl.underPointer(CGPoint(x:16,y:16),in:roundZones) == .source,"hover: ring follows the circular source button")
        check(OrbControl.underPointer(CGPoint(x:58,y:16),in:roundZones) == .models,"hover: moving to the next button changes the caption")
        check(OrbControl.underPointer(CGPoint(x:1,y:1),in:roundZones) == nil && OrbControl.underPointer(CGPoint(x:38,y:16),in:roundZones) == nil,"hover: corners and transparent gaps stay clear")
        let surface = OrbSurface()
        let idle = surface.size
        surface.showsCallRoute = true
        check(surface.size.width > 240 && !surface.expanded,"orb: active route warning is visible even with captions and menu closed")
        surface.showsCallRoute = false
        check(CallInputRoute.otherInput.label(device:"BlackHole 2ch").contains("BlackHole 2ch") &&
              CallInputRoute.unknown.label(device:"BlackHole 2ch") != CallInputRoute.virtualOnly.label(device:"BlackHole 2ch"),
              "orb: wrong, unobserved and verified call inputs remain distinguishable")
        let creditDiagnostic = "credit_balance_exhausted: You have no credits remaining sk-proj-secret123"
        for target in [ActivityState.Target.incomingTranslation, .ownTranslation] {
            check(ActivityRepairMenu.displayValue(creditDiagnostic, target: target) == "Нет кредитов API",
                  "repair menu: translation row uses a short credit status: " + target.rawValue)
            let accessible = ActivityRepairMenu.accessibleValue(creditDiagnostic, target: target)
            check(accessible.hasPrefix("Нет кредитов API. credit_balance_exhausted:") && accessible.contains("[redacted]") && !accessible.contains("sk-proj-"),
                  "repair menu: accessible credit status keeps redacted diagnostics after plain text: " + target.rawValue)
        }
        let fullRoute = CallInputRoute.otherInput.label(device: "BlackHole 2ch")
        check(ActivityRepairMenu.accessibleValue(fullRoute, target: .callMicrophone) == fullRoute,
              "repair menu: complete microphone hint remains accessible")
        check(ActivityRepairMenu.displayValue("not_credit_balance_exhausted: failed", target: .ownTranslation) == "not_credit_balance_exhausted: failed",
              "repair menu: unknown provider code is not reported as an empty balance")
        check(ActivityRepairMenu.displayValue(creditDiagnostic, target: .callMicrophone).hasPrefix("credit_balance_exhausted:"),
              "repair menu: credit copy is limited to translation statuses")
        surface.setCaptions(true)
        check(surface.size.width > idle.width && !surface.expanded,"orb: captions expand the same compact surface without opening actions")
        let anchor = CGPoint(x:550,y:400)
        let plainScreen = CGRect(x:0,y:0,width:1280,height:850)
        for up in [false,true] {
            surface.extendsUp = up
            let layout = surface.arrange(at:anchor,in:plainScreen)
            check(layout.hub == anchor && !layout.capsule.contains(anchor),"orb: caption morph keeps the waveform at the pointer")
        }
        surface.extendsUp = false
        let strip = surface.size
        surface.history = true
        let history = surface.size
        check(history == strip,"orb: history replaces live captions without resizing their capsule")
        surface.toggleControls(); surface.drawer = .models
        let models = surface.size
        check(models.width == ModelMenuLayout.width && models.height <= 200, "orb: five voice models fit a compact menu")
        surface.drawer = .source
        let sourceWidth = surface.size.width
        surface.fitSources(count:1,manual:false)
        check(surface.size.width == sourceWidth && surface.size.height < models.height && surface.history,"orb: short source list fits its contents and preserves caption history")
        surface.fitSources(count:40,manual:false)
        check(surface.size.width == sourceWidth && surface.bodyHeight == CallSourcePicker.row * CGFloat(CallSourcePicker.visibleRows) + 5,"orb: long source lists scroll within the source drawer height limit")
        surface.showSettings(); surface.back()
        check(surface.drawer == .source,"orb: settings opened from a child returns to that child")
        surface.toggleControls()
        check(surface.drawer == nil && surface.size == history,"orb: close selector returns to previous caption state")
        surface.setCaptions(false)
        check(surface.size == idle && !surface.history,"orb: disabling captions releases history and returns to orb")
        let bounds=CGRect(x:-1200,y:0,width:1200,height:750)
        surface.extendsRight=true; surface.extendsUp=true
        surface.showSettings()
        let cornerAnchor = CGPoint(x:bounds.minX,y:bounds.minY)
        let edge = surface.arrange(at:cornerAnchor,in:bounds)
        check(edge.hub == CGPoint(x:bounds.minX+StickyOrbGeometry.orbRadius,y:bounds.minY+StickyOrbGeometry.orbRadius) && bounds.contains(edge.capsule) && edge.capsule.size == surface.size,
              "orb: settings fit at the corner of a secondary display")
        // The model page hangs off the open wheel (owner, 01.12: every sector
        // opens next to the wheel) without covering it. Opening the nested
        // menu must not move the parent or push either beyond a display.
        for screen in [plainScreen, CGRect(x:-800,y:80,width:800,height:560)] {
            let xs = [screen.minX+StickyOrbGeometry.orbRadius,screen.minX+35,screen.midX,screen.maxX-35,screen.maxX-StickyOrbGeometry.orbRadius]
            let ys = [screen.minY+StickyOrbGeometry.orbRadius,screen.minY+35,screen.midY,screen.maxY-35,screen.maxY-StickyOrbGeometry.orbRadius]
            let menu = OrbSurface(expanded:true)
            menu.drawer = .models
            for x in xs { for y in ys {
                let hub = CGPoint(x:x,y:y)
                menu.modelSubmenu = nil
                let parent = menu.arrange(at:hub,in:screen)
                menu.modelSubmenu = .captions
                let both = menu.arrange(at:hub,in:screen)
                let orb = both.ringFrame, center = both.ringCenter
                let panel = both.capsule, child = both.captionSources
                let dx = max(panel.minX-center.x,center.x-panel.maxX,0)
                let dy = max(panel.minY-center.y,center.y-panel.maxY,0)
                let childDX = max(panel.minX-child.maxX,child.minX-panel.maxX,0)
                let childDY = max(panel.minY-child.maxY,child.minY-panel.maxY,0)
                check(parent.stickyModels && both.stickyModels && both.hub == parent.hub && parent.capsule == panel &&
                      panel.size == menu.size && child.size == CGSize(width:ModelMenuLayout.sourceWidth,height:ModelMenuLayout.sourcesHeight) &&
                      screen.contains(panel) && screen.contains(child) &&
                      !panel.intersects(orb) && !child.intersects(orb) && !panel.intersects(child) &&
                      hypot(dx,dy) <= both.radius+StickyOrbGeometry.gap+2 &&
                      hypot(childDX,childDY) <= StickyOrbGeometry.submenuGap+5,
                      "sticky menu: short connections and full menu bounds at \(hub)")
                menu.modelSubmenu = .connectionHint
                let hint = menu.arrange(at: hub, in: screen)
                check(hint.capsule == panel && hint.captionSources.size == ModelSubmenu.connectionHint.size &&
                      screen.contains(hint.captionSources) && !panel.intersects(hint.captionSources) &&
                      !orb.intersects(hint.captionSources), "model header hint fits beside the stationary menu at \(hub)")
                menu.modelSubmenu = .provider(.key(.deepl))
                let editor = menu.arrange(at: hub, in: screen)
                check(menu.editingProvider && editor.capsule == panel && screen.contains(editor.captionSources) &&
                      !editor.captionSources.intersects(panel) && editor.captionSources.size == ModelProviderPage.key(.deepl).size,
                      "model key editor fits without moving the menu at \(hub)")
                menu.modelSubmenu = .provider(.key(.openAI))
                let tallEditor = menu.arrange(at: hub, in: screen)
                check(menu.editingProvider && tallEditor.capsule == panel && screen.contains(tallEditor.captionSources) &&
                      !tallEditor.captionSources.intersects(panel) && !tallEditor.captionSources.intersects(orb) &&
                      tallEditor.captionSources.size == ModelProviderPage.key(.openAI).size,
                      "tall model key editor fits without moving menu or covering orb at \(hub)")
            }}
        }
        let credentials = Interpreter()
        credentials.deeplKey = "original-fixture"
        do {
            try await credentials.connectModelCredential(.deepl, candidate: "rejected-fixture", workspace: "", target: .deepl, probe: { _, _ in
                throw CallError("Rejected")
            })
            check(false, "invalid candidate must fail before writing")
        } catch {
            check(credentials.deeplKey == "original-fixture" && !credentials.validatingModelCredential, "rejected candidate preserves installed key")
        }
        check(StudioCredential.used(by: .streamingCascadeWS) == [.eleven, .responses] &&
              StudioCredential.used(by: .translate) == [.openAI], "right-click actions address the model's actual credentials")
        for target in [CGRect(x:86,y:-24,width:258,height:48), CGRect(x:-344,y:-24,width:258,height:48),
                       CGRect(x:-129,y:86,width:258,height:48), CGRect(x:55,y:-111,width:258,height:48)] {
            let radius: CGFloat = RadialMenuLayout.radius
            // Surface timing is normalized to surfaceReady; sample before extension starts.
            let bead = StickyPreviewMotion.frame(target: target, radius: radius, progress: 0.12)
            let sheet = StickyPreviewMotion.frame(target: target, radius: radius, progress: 0.58)
            let done = StickyPreviewMotion.frame(target: target, radius: radius, progress: 1)
            check(abs(bead.width - bead.height) < 0.01 && bead.width > 8 && bead.width < 24 &&
                  abs(hypot(bead.midX, bead.midY) - radius) < 5 &&
                  sheet.width > bead.width && sheet.width < target.width && done == target,
                  "sticky preview grows from a bead on the facing rim into the final panel")
        }
        // Sweep all preview sizes in both directions, including large height
        // changes. The viewport morphs, but outgoing and incoming ink retain
        // their exact native layouts at every intermediate frame.
        let previewSizes = [CGSize(width: CallSourcePicker.width, height: CallSourcePicker.heading),
                            CGSize(width: ModelMenuLayout.width, height: 190),
                            CGSize(width: 246, height: 260), CGSize(width: 286, height: 140),
                            CGSize(width: 246, height: 145), CGSize(width: 326, height: 170), CGSize(width: 326, height: 266)]
        for from in previewSizes { for to in previewSizes where from != to {
            let frames = (0...30).map { step -> CGRect in
                let t = CGFloat(step) / 30
                let size = CGSize(width: from.width + (to.width - from.width) * t,
                                  height: from.height + (to.height - from.height) * t)
                return CGRect(x: 86, y: -size.height / 2, width: size.width, height: size.height)
            }
            check(frames.allSatisfy { viewport in
                [from, to].allSatisfy { size in
                    let ink = StickyPreviewMotion.contentFrame(size: size, in: viewport)
                    return ink.size == size && abs(ink.midX - viewport.midX) < 0.01 && abs(ink.midY - viewport.midY) < 0.01
                }
            } && !StickyPreviewMotion.settled(frames[0], for: to) && StickyPreviewMotion.settled(frames[30], for: to),
              "preview swap: native text sizes are unchanged and hit testing waits for the destination")
        }}
        // Every edge/corner is exercised with both a full ring and captions,
        // on small and negative-origin displays as well as a desktop.
        let referenceRing = OrbSurface(expanded: true).arrange(at: anchor, in: plainScreen)
        func hasReferenceWheel(_ layout: OrbPlacement) -> Bool {
            let delta = CGAffineTransform(translationX: referenceRing.ringCenter.x - layout.ringCenter.x,
                                          y: referenceRing.ringCenter.y - layout.ringCenter.y)
            return layout.disk.size == CGSize(width: 152, height: 152) &&
                layout.radius == 76 && layout.control(at: layout.ringCenter) == nil &&
                RadialMenuLayout.controls.allSatisfy { id in
                    guard let symbol = layout.symbols[id]?.applying(delta), let expected = referenceRing.symbols[id]
                    else { return false }
                    return hypot(symbol.x - expected.x, symbol.y - expected.y) < 0.001
                }
        }
        for screen in [CGRect(x:0,y:0,width:1280,height:720),CGRect(x:-800,y:80,width:800,height:560)] {
            let xs = [screen.minX,screen.minX+22,screen.minX+60,screen.midX,screen.maxX-60,screen.maxX-22,screen.maxX]
            let ys = [screen.minY,screen.minY+22,screen.minY+60,screen.midY,screen.maxY-60,screen.maxY-22,screen.maxY]
            for x in xs { for y in ys {
                for active in [false,true] { for captions in [false,true] {
                    let ring = OrbSurface(expanded:true)
                    ring.activeSession=active;ring.setCaptions(captions)
                    ring.extendsRight=x<screen.midX;ring.extendsUp=y<screen.midY
                    let geometry = ring.arrange(at:CGPoint(x:x,y:y),in:screen)
                    let preview = geometry.modelPreview
                    let previewDX = max(preview.minX-geometry.ringCenter.x,geometry.ringCenter.x-preview.maxX,0)
                    let previewDY = max(preview.minY-geometry.ringCenter.y,geometry.ringCenter.y-preview.maxY,0)
                    // A caption attached beside a clipped corner ring can
                    // occupy its only adjacent face. Previews must then clear
                    // that caption instead of sharing the same 12-point gap.
                    let previewGap = hypot(previewDX,previewDY)-geometry.radius
                    check(screen.contains(preview) && !preview.intersects(geometry.disk) &&
                          (!captions || !preview.intersects(geometry.capsule)) &&
                          previewGap >= StickyOrbGeometry.gap - 0.01 &&
                          (captions || abs(previewGap-StickyOrbGeometry.gap) < 0.01),
                          "sticky preview: attached to ring without covering controls or captions at \(geometry.ringCenter)")
                    check(geometry.otherPreviews.keys.count == ring.otherPreviewSizes.count && geometry.otherPreviews.allSatisfy { control, rect in
                        guard let desired = ring.otherPreviewSizes[control] else { return false }
                        let dx = max(rect.minX-geometry.ringCenter.x,geometry.ringCenter.x-rect.maxX,0)
                        let dy = max(rect.minY-geometry.ringCenter.y,geometry.ringCenter.y-rect.maxY,0)
                        let gap = hypot(dx,dy)-geometry.radius
                        return screen.contains(rect) && !rect.isEmpty && !rect.intersects(geometry.disk) &&
                            (!captions || !rect.intersects(geometry.capsule)) &&
                            rect.width <= desired.width && rect.height <= desired.height &&
                            gap >= StickyOrbGeometry.gap - 0.01 &&
                            (captions || abs(gap-StickyOrbGeometry.gap) < 0.01)
                    }, "sticky previews: speech, transport, and settings share the ring attachment at \(geometry.ringCenter)")
                    let points = Array(geometry.symbols.values)
                    let fits = points.allSatisfy { point in
                        screen.contains(CGRect(x:point.x-10,y:point.y-10,width:20,height:20)) &&
                        (geometry.capsule.isEmpty || !geometry.capsule.contains(point)) && !geometry.actions.insetBy(dx:-16.5,dy:-16.5).contains(point)
                    }
                    let separated = points.enumerated().allSatisfy { i,p in
                        points.dropFirst(i+1).allSatisfy { q in hypot(p.x-q.x,p.y-q.y) >= (screen.contains(geometry.ringFrame) ? 34 : 25) }
                    }
                    let interior = screen.insetBy(dx: 128, dy: 128).contains(geometry.hub)
                    let validShape = interior ? hasReferenceWheel(geometry) : geometry.radius == referenceRing.radius
                    // The legacy actions rectangle is not a visible panel;
                    // caption docking no longer reserves its empty space.
                    check(validShape && geometry.hub == RadialMenuLayout.clampHub(CGPoint(x:x,y:y),to:screen) && geometry.symbols.allSatisfy { geometry.control(at:$0.value) == $0.key } && points.count == RadialMenuLayout.controls.count && fits && separated && screen.contains(geometry.actions) && screen.contains(geometry.disk) && !geometry.actions.intersects(geometry.disk),"radial: all controls fit and remain separate at \(x),\(y), captions \(captions), live \(active)")
                }}
            }}
        }
        // Opening, closing and rapid reversals must animate within the exact
        // same screen-space envelope, not move the NSPanel or regenerate paths.
        for screen in [plainScreen,bounds] {
            for center in [CGPoint(x:screen.midX,y:screen.midY),
                           CGPoint(x:screen.maxX-22,y:screen.maxY-22),
                           CGPoint(x:screen.minX,y:screen.minY)] {
                let specimen = OrbSurface()
                for mode in 0...4 {
                    specimen.setCaptions(mode >= 3)
                    specimen.history = mode == 4
                    specimen.wide = mode == 1
                    specimen.showsCallRoute = mode == 2
                    let closed = specimen.arrange(at:center,in:screen)
                    for _ in 0..<3 {
                        specimen.toggleControls()
                        let opened = specimen.arrange(at:center,in:screen)
                        check(closed.hub == opened.hub && closed.disk == opened.disk &&
                              closed.radius == opened.radius && closed.symbols == opened.symbols &&
                              closed.modelPreview == opened.modelPreview && closed.otherPreviews == opened.otherPreviews &&
                              closed.sectors == opened.sectors && closed.faces == opened.faces &&
                              closed.bounds.intersection(screen) == opened.bounds.intersection(screen),
                              "orb motion: opening preserves physical hub, ring paths and host bounds at \(center), mode \(mode)")
                        specimen.toggleControls()
                        check(specimen.arrange(at:center,in:screen) == closed,
                              "orb motion: reversal restores exact compact placement")
                    }
                }
            }
        }
        let edgeScreen = CGRect(x:-1480,y:-100,width:1480,height:960)
        for side in [OrbEdge.left, .right] {
            func pose(_ distance: CGFloat, attached: Bool = false, release: Bool = false) -> OrbEdgePose? {
                OrbEdgePose.dragged(to:CGPoint(x:side.wall(in:edgeScreen) + side.inward * distance,y:420),
                                    in:edgeScreen,attached:attached ? side : nil,finished:release)
            }
            check(pose(21,release:true) == nil && pose(20,release:true) == OrbEdgePose(side:side),
                  "edge: releasing at contact docks the compact grip on the " + side.rawValue)
            check(pose(14)?.spread == 0.5 && pose(7,release:true) == OrbEdgePose(side:side),
                  "edge: pressure morphs the orb and a deliberate push docks it")
            check(pose(30,attached:true)?.pull == 30 && pose(30,attached:true,release:true) == OrbEdgePose(side:side) &&
                  pose(43,attached:true) == nil, "edge: short pull returns, long pull detaches")
            func wheel(_ distance: CGFloat, attached: Bool = false) -> OrbEdgePose? {
                OrbEdgePose.wheel(at:CGPoint(x:side.wall(in:edgeScreen) + side.inward * distance,y:420),
                                  in:edgeScreen,attached:attached ? side : nil)
            }
            check(wheel(20)?.wheelInset == 20 && wheel(0) == OrbEdgePose(side:side) && wheel(21) == nil && wheel(59) == nil,
                  "edge: the wheel folds freely until the grip reaches the wall on the " + side.rawValue)
            check(wheel(41,attached:true)?.wheelInset == 41 && wheel(42,attached:true) == nil,
                  "edge: the half wheel releases after a deliberate inward pull on the " + side.rawValue)
            let movingRing = OrbSurface(expanded: true)
            var previous: OrbPlacement?
            for (distance, pulling) in (0...145).reversed().map({ ($0, false) }) + (1...65).map({ ($0, true) }) {
                let cursor = CGPoint(x: side.wall(in: edgeScreen) + side.inward * CGFloat(distance), y: edgeScreen.midY)
                movingRing.edgePose = wheel(CGFloat(distance), attached: pulling)
                let frame = movingRing.arrange(at: cursor, in: edgeScreen)
                let tracksGrip = hypot(frame.ringCenter.x - cursor.x, frame.ringCenter.y - cursor.y) < 0.001 && frame.radius == referenceRing.radius
                let followsContinuously = frame.symbols.allSatisfy { key, p in
                    guard frame.control(at: p) == key else { return false }
                    guard let last = previous?.symbols[key] else { return true }
                    return hypot(last.x - p.x, last.y - p.y) < 8
                }
                check(tracksGrip && followsContinuously, "edge: open sectors follow the grip at distance " + String(distance))
                previous = frame
            }
            let edgeHub = CGPoint(x: side.wall(in: edgeScreen), y: 420)
            let dockPose = OrbEdgePose(side: side)
            func point(_ distance: CGFloat, _ vertical: CGFloat = 0) -> CGPoint {
                CGPoint(x: edgeHub.x + side.inward * distance, y: edgeHub.y + vertical)
            }
            let idleHit = OrbHubHitRegion.clickPath(at: edgeHub, pose: dockPose, radial: false, peek: false)
            let revealedHit = OrbHubHitRegion.clickPath(at: edgeHub, pose: dockPose, radial: false, peek: true)
            check(idleHit.contains(point(10)) && !idleHit.contains(point(22)) &&
                  revealedHit.contains(point(22)) && !revealedHit.contains(point(33)) &&
                  OrbHubHitRegion.hoverContains(point(33), hub: edgeHub, pose: dockPose, radial: false) &&
                  !revealedHit.contains(point(22, 53)),
                  "edge: hover may reveal glass, but transparent halo and tapered tips pass clicks through")
            let idleColumns = EdgeInputMask.columns(path: idleHit, clipping: edgeScreen)
            let peekColumns = EdgeInputMask.columns(path: revealedHit, clipping: edgeScreen)
            func covered(_ p: CGPoint, by columns: [CGRect]) -> Bool {
                columns.contains { $0.contains(p) }
            }
            func conservative(_ columns: [CGRect], for contour: Path) -> Bool {
                columns.allSatisfy { column in
                    column.width <= 1.001 && edgeScreen.contains(column) &&
                    [0.001, 0.5, 0.999].allSatisfy { x in
                        [0.001, 0.5, 0.999].allSatisfy { y in
                            contour.contains(CGPoint(x: column.minX + column.width * x,
                                                      y: column.minY + column.height * y))
                        }
                    }
                }
            }
            check(covered(point(10), by: idleColumns) && !covered(point(22), by: idleColumns) &&
                  covered(point(22), by: peekColumns) && !covered(point(33), by: peekColumns) &&
                  !covered(point(22, 53), by: peekColumns) &&
                  conservative(idleColumns, for: idleHit) && conservative(peekColumns, for: revealedHit),
                  "edge: native click strips stay inside the painted contour and exclude the hover halo")
            let docked = OrbSurface()
            docked.edgePose = OrbEdgePose(side:side)
            for limit in [edgeScreen.minY, edgeScreen.maxY] {
                let inward: CGFloat = limit == edgeScreen.minY ? 1 : -1
                var last: OrbPlacement?
                for offset in (0...Int(RadialMenuLayout.radius + 4)).reversed() {
                    let pointer = CGPoint(x:side.wall(in:edgeScreen), y:limit + inward * CGFloat(offset))
                    let frame = docked.arrange(at:pointer, in:edgeScreen)
                    let stable = frame.symbols.allSatisfy { id, glyph in
                        guard frame.control(at:glyph) == id else { return false }
                        guard let old = last?.symbols[id] else { return true }
                        return hypot(glyph.x - old.x, glyph.y - old.y) < 6
                    }
                    check(stable && (offset > 10 || frame.ringCenter.y == limit),
                          "corner: all five sectors track the side into the corner at offset " + String(offset))
                    // The transport glyph is no longer in the current wheel.
                    // Keep its compatibility geometry probe explicit so its
                    // 324 corner cases cannot silently disappear on migration.
                    let legacy = RadialMenuLayout.place(at: pointer, screen: edgeScreen, captions: nil,
                                                        order: RadialMenuLayout.previousControls, edge: side)
                    let transport = legacy.symbols[.transport]!
                    let size = RadialMenuLayout.glyphFontSize(.transport, at: transport, in: edgeScreen)
                    let halfWidth = size / 17 * 14.5 + 1.5
                    check(size > 10 && size <= 17 &&
                          edgeScreen.minX <= transport.x - halfWidth + 0.001 &&
                          edgeScreen.maxX >= transport.x + halfWidth - 0.001,
                          "corner: wide transport icon fits including hover and shadow")
                    last = frame
                }
            }
            for y in [edgeScreen.minY, edgeScreen.midY, edgeScreen.maxY] {
                let point = CGPoint(x:side.wall(in:edgeScreen),y:y)
                let closed = docked.arrange(at:point,in:edgeScreen)
                docked.toggleControls()
                let opened = docked.arrange(at:point,in:edgeScreen)
                check(opened.visibleHub(radial: true) == closed.visibleHub(radial: false) &&
                      opened.ringCenter == point &&
                      opened.radius == referenceRing.radius &&
                      opened.disk.size == CGSize(width: opened.radius, height: y == edgeScreen.midY ? 2 * opened.radius : opened.radius) &&
                      edgeScreen.contains(opened.disk) && !opened.modelPreview.intersects(opened.disk) &&
                      RadialMenuLayout.controls.allSatisfy { id in
                          guard let glyph = opened.symbols[id] else { return false }
                          let ink = CGRect(x: glyph.x - 10, y: glyph.y - 10, width: 20, height: 20)
                          return edgeScreen.contains(ink) && opened.control(at: glyph) == id
                      }, "edge: attached wheel opens on the grip with five visible, selectable sectors at " + String(describing:point))
                docked.toggleControls()
            }
        }
        let middle = OrbSurface(expanded:true); middle.activeSession=true
        let middleGeometry = middle.arrange(at:CGPoint(x:640,y:400),in:CGRect(x:0,y:0,width:1280,height:800))
        middle.setCaptions(true)
        let withCaptions = middle.arrange(at:CGPoint(x:640,y:400),in:CGRect(x:0,y:0,width:1280,height:800))
        check(withCaptions.symbols == middleGeometry.symbols && withCaptions.sectors == middleGeometry.sectors &&
              withCaptions.disk == middleGeometry.disk && !withCaptions.capsule.intersects(withCaptions.disk),
              "radial: showing captions keeps the speech controls under the pointer")
        let radii=middleGeometry.symbols.values.map { hypot($0.x-middleGeometry.hub.x,$0.y-middleGeometry.hub.y) }
        check((radii.max() ?? 0)-(radii.min() ?? 0)<0.01,"radial: centered controls share one circumference")
        let centroid=middleGeometry.symbols.values.reduce(CGPoint.zero) { CGPoint(x:$0.x+$1.x,y:$0.y+$1.y) }
        check(hypot(centroid.x/CGFloat(radii.count)-middleGeometry.hub.x,centroid.y/CGFloat(radii.count)-middleGeometry.hub.y)<0.01,"radial: centered controls cover the full circle evenly")
        let corner=OrbSurface(expanded:true);corner.activeSession=true;corner.extendsUp=true;corner.extendsRight=true
        let cornerGeometry=corner.arrange(at:CGPoint(x:22,y:22),in:CGRect(x:0,y:0,width:1280,height:800))
        check(cornerGeometry.symbols.values.allSatisfy { hypot($0.x-cornerGeometry.hub.x,$0.y-cornerGeometry.hub.y)<=138 },"radial: active corner arc remains compact")
        check(radii.allSatisfy { abs($0 - (RadialMenuLayout.coreRadius + referenceRing.radius) / 2) < 1 },
              "radial: centered glyphs sit midway across the selectable annulus")
        for (id, center) in middleGeometry.symbols {
            let dx = center.x - middleGeometry.hub.x, dy = center.y - middleGeometry.hub.y
            let radius = hypot(dx, dy)
            let outsideIcon = CGPoint(x: center.x + dx/radius*16, y: center.y + dy/radius*16)
            check(middleGeometry.control(at:center) == id && middleGeometry.control(at:outsideIcon) == id,
                  "soft ring: sector selects the action outside the icon")
        }
        check(middleGeometry.control(at:middleGeometry.hub) == nil &&
              middleGeometry.control(at:CGPoint(x:middleGeometry.actions.midX,y:middleGeometry.actions.midY)) == nil,
              "soft ring: center and card retain independent controls")
        let soft = OrbSurface()
        soft.trackPointer(inMenu:false,sector:nil,now:1)
        soft.trackPointer(inMenu:false,sector:nil,now:2)
        check(!soft.expanded, "disk: hovering over the collapsed orb leaves it closed")
        soft.toggleControls()
        soft.hovered = .speech
        soft.trackPointer(inMenu:false,sector:.speech,now:3)
        check(soft.preview == .speech, "disk: preview changes on the first pointer event")
        soft.hovered = .source
        soft.trackPointer(inMenu:false,sector:.source,now:3.008)
        check(soft.hovered == .source && soft.preview == .speech && soft.pendingHoverPreview == .source,
              "disk: fast crossing highlights immediately without rebuilding transient heavy preview")
        soft.hovered = .models
        soft.trackPointer(inMenu:false,sector:.models,now:3.016)
        check(soft.hovered == .models && soft.preview == .speech && soft.pendingHoverPreview == .models,
              "disk: latest fast sector replaces pending preview intent")
        soft.trackPointer(inMenu:false,sector:.models,now:3.11)
        check(soft.preview == .models && soft.pendingHoverPreview == nil,
              "disk: stationary hover commits only the latest preview at dwell deadline")
        soft.hovered = .speech
        soft.trackPointer(inMenu:false,sector:.speech,now:3.3)
        check(soft.preview == .speech && soft.pinned == nil, "disk: ordinary hover reveals an inert speech preview immediately")
        soft.trackPointer(inMenu:true,sector:nil,now:3.4)
        check(soft.preview == .speech && soft.radial, "disk: preview survives pointer travel into the card")
        soft.trackPointer(inMenu:false,sector:nil,now:4)
        soft.trackPointer(inMenu:false,sector:nil,now:4.5)
        check(soft.expanded && soft.preview == nil, "disk: leaving dismisses the preview while the disk stays open")
        let fastHover = OrbSurface(expanded:true)
        fastHover.hovered = .speech
        fastHover.trackPointer(inMenu:false,sector:.speech,now:1)
        fastHover.hovered = .models
        fastHover.trackPointer(inMenu:false,sector:.models,now:1.02)
        fastHover.trackPointer(inMenu:true,sector:nil,now:1.04)
        check(fastHover.preview == .speech && fastHover.pendingHoverPreview == nil,
              "disk: entering visible card cancels pending intent and preserves click target")
        fastHover.hovered = .source
        fastHover.trackPointer(inMenu:false,sector:.source,now:1.06)
        fastHover.hovered = .transport
        fastHover.trackPointer(inMenu:false,sector:.transport,now:1.08)
        fastHover.pin(.transport)
        check(fastHover.preview == .transport && fastHover.pinned == .transport && fastHover.pendingHoverPreview == nil,
              "disk: explicit click pins requested preview immediately, bypassing hover dwell")
        fastHover.toggleControls()
        check(fastHover.pendingHoverPreview == nil && fastHover.preview == nil,
              "disk: collapse cancels pending hover intent")
        for radius: CGFloat in [RadialMenuLayout.coreRadius + 1, 37, 49, RadialMenuLayout.radius - 1] {
            let complete = (0..<360).allSatisfy { degree in
                let a = (Double(degree) + 0.25) * .pi / 180
                let point = CGPoint(x:middleGeometry.hub.x+radius*cos(a),y:middleGeometry.hub.y+radius*sin(a))
                return middleGeometry.sectors.values.filter { $0.contains(point) }.count == 1
            }
            check(complete, "disk: sectors tile the full circumference exactly once at radius \(radius)")
        }
        middle.preview = .speech
        check(middle.pinned == nil && middle.drawer == nil, "soft ring: preview does not open or activate a control")
        middle.pin(.speech)
        middle.trackPointer(inMenu:false,sector:.models,now:8)
        check(middle.preview == .speech && middle.hovered == .speech && middle.pinned == .speech, "soft ring: pinned speech controls survive pointer movement")
        middle.toggleControls()
        check(middle.preview == nil && middle.pinned == nil, "soft ring: collapse clears preview and pin")
        let routePanel = OrbSurface(expanded: true)
        routePanel.showSettings()
        for route in DeviceRoute.allCases {
            routePanel.deviceRoute = route
            for point in [CGPoint(x: 32, y: 36), CGPoint(x: 1240, y: 760)] {
                let screen = CGRect(x: 0, y: 0, width: 1280, height: 800)
                let placed = routePanel.arrange(at: point, in: screen)
                check(screen.contains(placed.captionSources) && !placed.capsule.intersects(placed.captionSources)
                      && placed.bounds.contains(placed.captionSources), "device picker stays attached and visible near the edge")
            }
        }
        routePanel.back()
        check(routePanel.deviceRoute == nil, "device picker closes with its parent")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        let archive = folder.appendingPathComponent("reviews.json")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoachingResponse.self]
        let session = URLSession(configuration:configuration)
        defer { session.invalidateAndCancel() }
        let review = NotebookReview(archive:archive,session:session)
        var reviewTranscript = TranscriptHistory()
        let emptyReviewID = review.finish(reviewTranscript,usage:["Старт"],key:"",policy:.local)
        check(emptyReviewID == nil && review.entries.isEmpty,"notebook: empty calls do not replace history or present stale reports")
        reviewTranscript.append("Номер семь",direction:.outgoing,translated:false,seconds:2)
        reviewTranscript.append("Number seven",direction:.outgoing,translated:true,seconds:2)
        let reviewSuite = "test.voicelab.review-policy." + UUID().uuidString
        let reviewDefaults = UserDefaults(suiteName: reviewSuite)!
        defer { reviewDefaults.removePersistentDomain(forName: reviewSuite) }
        reviewDefaults.set(true, forKey: "studio.review.afterCall")
        check(NotebookReviewPolicy.stored(in: reviewDefaults) == .disabled,
              "notebook privacy: legacy implicit auto review cannot authorize retention or OpenAI")
        reviewDefaults.set(NotebookReviewPolicy.automatic.rawValue, forKey: NotebookReviewPolicy.storageKey)
        check(NotebookReviewPolicy.stored(in: reviewDefaults) == .automatic,
              "notebook privacy: explicit v2 review choice persists")
        let disabledReviewID = review.finish(reviewTranscript,usage:["00:02 A4","00:08 A5"],key:"synthetic-test-key",policy:.disabled)
        check(disabledReviewID == nil && review.entries.isEmpty && review.working.isEmpty && !FileManager.default.fileExists(atPath: archive.path),
              "notebook privacy: opt-out retains no call text even with a valid key")
        let missingKeyReviewID = review.finish(reviewTranscript,usage:["00:02 A4","00:08 A5"],key:"",policy:.automatic)
        guard let entry = review.entries.first else { check(false,"notebook: saved meeting"); return }
        check(entry.input.contains("Номер семь") && entry.input.contains("00:02 мой перевод: Number seven") && entry.input.contains("00:08 A5"),
              "notebook: original speech, timestamped generated translation and actual tool usage are separate evidence")
        check(missingKeyReviewID == entry.id && !entry.error.isEmpty && review.working.isEmpty,"notebook: missing key opens the correct retryable review")
        await review.waitForWrites()
        let restored = NotebookReview(archive:archive,session:session)
        check(restored.entries.first?.id == entry.id,"notebook: pending coaching survives relaunch")
        restored.analyze(entry.id,key:"synthetic-test-key",authorized:false)
        check(restored.working.isEmpty && restored.entries.first?.result.isEmpty == true,
              "notebook privacy: manual transmission without participant confirmation is rejected")
        restored.analyze(entry.id,key:"synthetic-test-key",authorized:true)
        restored.analyze(entry.id,key:"synthetic-test-key",authorized:true)
        for _ in 0..<220 where !restored.working.isEmpty { try? await Task.sleep(for:.milliseconds(10)) }
        await restored.waitForWrites()
        let after = NotebookReview(archive:archive)
        check(after.entries.first?.result == "Учебный отчёт" && after.entries.first?.input.isEmpty == true,
              "notebook: completed coaching survives relaunch with working transcript removed")
        let automaticReviewID = restored.finish(reviewTranscript, usage: ["Старт", "Завершение"], key: "synthetic-test-key", policy: .automatic)
        let pages = PreferencesNavigation()
        pages.start(.models)
        let reviewNavigation = StudioInterfaceState()
        let attachedSurface = OrbSurface()
        AttachedSettings.open(.coaching, reviewID: automaticReviewID, navigation: reviewNavigation,
                              pages: pages, surface: attachedSurface)
        // Production opening applies the request before embedded ContentView
        // receives onAppear/onChange; neither callback may reset its exact ID.
        let applyReviewRequest = {
            pages.applyRequest(section: reviewNavigation.section, request: reviewNavigation.request, reviewID: reviewNavigation.reviewID)
        }
        check(attachedSurface.drawer == .settings && attachedSurface.wheelOpen &&
              !applyReviewRequest() && !applyReviewRequest(),
              "notebook: attached settings opening preserves exact request across embedded appearance and change callbacks")
        check(automaticReviewID != nil && automaticReviewID != entry.id &&
              pages.page == .coaching && pages.reviewFocusID == automaticReviewID &&
              restored.working.contains(automaticReviewID!) && restored.entries.first?.id == automaticReviewID,
              "notebook: completed call automatically starts analysis and opens its exact report before the provider responds")
        for _ in 0..<220 where !restored.working.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        await restored.waitForWrites()
        check(restored.entries.first?.result == "Учебный отчёт" && restored.entries.first?.input.isEmpty == true &&
              restored.entries.first?.id == pages.reviewFocusID && restored.working.isEmpty,
              "notebook: automatic completion produces a copy-ready result for the selected call")
        pages.back()
        check(pages.page == .home, "notebook: automatic report has a normal back destination")
        check(!applyReviewRequest() && pages.page == .home,
              "notebook: repeated drawer appearance does not reopen an already consumed report")
        reviewNavigation.open(.coaching)
        check(applyReviewRequest() && pages.page == .coaching && pages.reviewFocusID == nil,
              "notebook: a fresh review-history request clears the previous exact report")
        reviewNavigation.open(.coaching, reviewID: entry.id)
        check(applyReviewRequest() && pages.reviewFocusID == entry.id,
              "notebook: an existing settings drawer follows a new exact report request")
        reviewNavigation.open(.models, reviewID: entry.id)
        check(applyReviewRequest() && pages.page == .models && pages.reviewFocusID == nil && reviewNavigation.reviewID == nil,
              "notebook: unrelated settings routes discard stale report identity")
        AttachedSettings.open(.home, navigation: reviewNavigation, pages: pages, surface: attachedSurface)
        pages.open(.models); pages.open(.directions); pages.back()
        check(pages.page == .models && pages.canGoBack && !applyReviewRequest(),
              "notebook: attached settings keeps nested model navigation across appearance callbacks")
        pages.back()
        check(pages.page == .home && !pages.canGoBack, "notebook: attached settings nested Back returns to original home")
        AttachedSettings.open(.keys, navigation: reviewNavigation, pages: pages, surface: attachedSurface)
        check(pages.page == .modelConnections && attachedSurface.modelSubmenu == nil,
              "notebook: provider deep-link opens the connection center without legacy popout")
        AttachedSettings.open(.home, navigation: reviewNavigation, pages: pages, surface: attachedSurface)
        let settingsBounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
        for (name, center, edge): (String, CGPoint, OrbEdge?) in [
            ("free", CGPoint(x: 640, y: 400), nil), ("left", CGPoint(x: 0, y: 400), .left),
            ("right", CGPoint(x: 1280, y: 400), .right), ("corner", CGPoint(x: 1280, y: 800), .right),
            ("bottom", CGPoint(x: 640, y: 0), nil), ("top", CGPoint(x: 640, y: 800), nil)
        ] {
            attachedSurface.edgePose = edge.map { OrbEdgePose(side: $0) }
            var settingsAnchor: CGPoint?
            for page: PreferencesPage in [.home, .models, .coaching] {
                attachedSurface.prepareSettingsPage(page)
                for height: CGFloat in [36, 176, 315, 80] {
                    attachedSurface.fitSettingsPage(page, height: height)
                    let layout = attachedSurface.arrange(at: center, in: settingsBounds)
                    let anchor = CGPoint(x: layout.capsule.minX, y: layout.capsule.maxY)
                    if settingsAnchor == nil { settingsAnchor = anchor }
                    check(layout.stickyAuxiliary && settingsBounds.contains(layout.capsule) &&
                          !layout.capsule.intersects(layout.ringFrame) && layout.bounds.contains(layout.capsule) &&
                          layout.capsule.height == attachedSurface.headerHeight + height &&
                          anchor == settingsAnchor,
                          "notebook: settings \(page.title) height \(height) preserves top and Back column at \(name)")
                }
            }
        }

        // Older versions sometimes omitted empty text fields. Loading must
        // not write to disk; later saves retain the established array schema.
        let legacyArchive = folder.appendingPathComponent("legacy-fixture.json")
        let legacyID = UUID(), legacyDate = Date(timeIntervalSinceReferenceDate: 12_345)
        let legacyRows: [[String: Any]] = [
            ["id": legacyID.uuidString, "date": legacyDate.timeIntervalSinceReferenceDate, "result": "Старый отчёт"]
        ]
        let legacyBytes = try! JSONSerialization.data(withJSONObject: legacyRows)
        try! legacyBytes.write(to: legacyArchive)
        let legacyReview = NotebookReview(archive: legacyArchive, session: session)
        check(legacyReview.entries.first?.id == legacyID && legacyReview.entries.first?.date == legacyDate &&
              legacyReview.entries.first?.input == "" && legacyReview.entries.first?.result == "Старый отчёт" &&
              legacyReview.entries.first?.error == "" && legacyReview.saveError.isEmpty &&
              (try? Data(contentsOf:legacyArchive)) == legacyBytes,
              "notebook migration: omitted legacy text fields decode without modifying original bytes")

        let mixedArchive = folder.appendingPathComponent("mixed-fixture.json")
        let secondID = UUID()
        let mixedRows: [[String: Any]] = [
            ["id": legacyID.uuidString, "date": 12_345, "result": "Старый отчёт"],
            ["id": "broken-ID", "date": 0],
            ["id": secondID.uuidString, "date": 12_346, "input": "Вторая реплика"]
        ]
        let mixedBytes = try! JSONSerialization.data(withJSONObject: mixedRows)
        try! mixedBytes.write(to:mixedArchive)
        let mixedReview = NotebookReview(archive:mixedArchive, session:session)
        check(mixedReview.entries.map(\.id) == [legacyID, secondID] && !mixedReview.saveError.isEmpty &&
              (try? Data(contentsOf:mixedArchive)) == mixedBytes,
              "notebook migration: malformed array entry does not hide valid neighbours or alter archive on read")
        mixedReview.finish(reviewTranscript,usage:[],key:"",policy:.local)
        await mixedReview.waitForWrites()
        let mixedRestored = NotebookReview(archive:mixedArchive)
        check((try? Data(contentsOf:mixedArchive)) == mixedBytes &&
              mixedRestored.entries.count == 3 && mixedRestored.entries.suffix(2).map(\.id) == [legacyID, secondID],
              "notebook migration: new session save leaves partially corrupt legacy bytes untouched")

        let corruptArchive = folder.appendingPathComponent("corrupt-fixture.json")
        let corruptBytes = Data("unreadable archive fixture".utf8)
        try! corruptBytes.write(to: corruptArchive)
        let recoveredArchive = NotebookReview(archive: corruptArchive, session: session)
        recoveredArchive.finish(reviewTranscript,usage:[],key:"synthetic-test-key",policy:.local)
        check(recoveredArchive.working.isEmpty && !recoveredArchive.entries.isEmpty,
              "notebook privacy: local-only review does not start a network request")
        await recoveredArchive.waitForWrites()
        check((try? Data(contentsOf: corruptArchive)) == corruptBytes &&
              NotebookReview(archive: corruptArchive).entries.count == 1,
              "notebook: unreadable legacy archive stays readonly beside new per-session review")
        let localID = recoveredArchive.entries[0].id
        recoveredArchive.analyze(localID,key:"synthetic-test-key",authorized:true)
        recoveredArchive.delete(localID)
        await recoveredArchive.waitForWrites()
        check(NotebookReview(archive: corruptArchive).entries.isEmpty && recoveredArchive.working.isEmpty,
              "notebook: deleting an in-flight review cannot resurrect the entry")
        recoveredArchive.deleteAll()
        await recoveredArchive.waitForWrites()
        check((try? Data(contentsOf: corruptArchive)) == corruptBytes,
              "notebook: deleting new session reviews leaves readonly legacy bytes intact")
        legacyReview.delete(legacyID); legacyReview.deleteAll()
        await legacyReview.waitForWrites()
        check(legacyReview.entries.first?.id == legacyID && (try? Data(contentsOf: legacyArchive)) == legacyBytes,
              "notebook: legacy delete controls cannot mutate old archive")
        for _ in 0..<21 { recoveredArchive.finish(reviewTranscript,usage:[],key:"",policy:.local) }
        await recoveredArchive.waitForWrites()
        check(recoveredArchive.entries.count == 20 && NotebookReview(archive: corruptArchive).entries.count == 20,
              "notebook: local evidence retention is capped at 20 calls")
        // The off-main serializer must preserve exact protocol content and
        // ordered frame payloads for the single flow sender.
        let firstFrame = AudioCodec.encode(Array(repeating: Float(0.2), count: 960))
        let secondFrame = AudioCodec.encode(Array(repeating: Float(-0.25), count: 960))
        do {
            for engine in [VoiceEngine.live, .liveTechnical, .translate, .openAICaptions, .qwen] {
                let first = try Wire.decode(await Wire.prepareAudio(firstFrame, engine: engine))
                let second = try Wire.decode(await Wire.prepareAudio(secondFrame, engine: engine))
                let expectedFirst = engine.external?.append(firstFrame) ?? engine.append(firstFrame)
                let expectedSecond = engine.external?.append(secondFrame) ?? engine.append(secondFrame)
                check(NSDictionary(dictionary:first).isEqual(to: expectedFirst) &&
                      NSDictionary(dictionary:second).isEqual(to: expectedSecond),
                      "wire: off-main packet preparation preserves " + engine.rawValue + " framing")
            }
            let scribe = try Wire.decode(await Wire.prepareScribeAudio(firstFrame, sampleRate: 16000, commit:true))
            check(scribe["commit"] as? Bool == true &&
                  scribe["audio_base_64"] as? String == ExternalTranslation.to16k(firstFrame).base64EncodedString(),
                  "wire: off-main cascade preprocessing preserves resampling and commit order")
            let raw = URLSessionWebSocketTask.Message.string(try Wire.encode(
                ["type":"session.output_audio.delta", "delta":firstFrame.base64EncodedString()]))
            let prepared = try await Wire.prepareEvent(raw)
            check(prepared.audio?.bytes == firstFrame && prepared.audio?.samples == AudioCodec.decode(firstFrame),
                  "wire: off-main incoming PCM decoding preserves audio bytes and samples")
        } catch { check(false, "wire: off-main protocol preparation succeeds: " + error.localizedDescription) }
        let flow = Flow(rendersAudio:false,engine:.openAICaptions)
        flow.sourceCaptionsOnly = true
        let captioner = OpenAICaptions(key:"test",target:"ru",session:session)
        var draft = ""
        flow.onCaptionDraft = { _,_ in draft = captioner.draftSource }
        try? captioner.receive(["type":"conversation.item.input_audio_transcription.delta","item_id":"a","delta":"Семь"],flow:flow)
        check(draft == "Семь","notebook: A3 delivers draft words while held")
        try? captioner.receive(["type":"input_audio_buffer.committed","item_id":"a"],flow:flow)
        try? captioner.receive(["type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"Семь"],flow:flow)
        check(flow.stats.originalText == "Семь" && flow.stats.text.isEmpty,"notebook: own captions do not generate translated speech")
        flow.close()
    }
}
