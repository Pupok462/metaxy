import SwiftUI

enum ActivityOrbTests {
    @MainActor static func run() {
        panelExclusion()
        voiceMark()
        func visual(_ input: ActivityState.Input, level: Double = 0.8, reduced: Bool = false,
                    contrast: Bool = false, time: Double = 0.4) -> ActivityOrbVisual {
            ActivityOrbVisual(state: ActivityState(input), level: level, reduced: reduced, contrast: contrast, time: time)
        }
        let speaking = visual(.init(active: true, speaking: true))
        let quiet = visual(.init(active: true, speaking: true), level: 0)
        let interrupt = visual(.init(active: true, speaking: true, interrupting: true, ownVoiceOn: true))
        SelfTests.assert(speaking.scale == quiet.scale,
                         "activity orb: speech leaves the outer glass stationary")
        SelfTests.assert(interrupt.amplitude == 0 && interrupt.scale.width < 1 && interrupt.scale.height > 1,
                         "activity orb: interrupt squeezes instead of speaking pulse")
        SelfTests.assert(interrupt.state.ownVoiceOn && interrupt.drops.isEmpty && interrupt.accessibilityValue.contains("на паузе"),
                         "activity orb: interrupt preserves enabled translation, suppresses its drop and announces pause")
        let warningInput = ActivityState.Input(active: true, speaking: true, captionsOn: true, peerVoiceOn: true,
            ownVoiceOn: true, recording: true, monitorUnavailable: true)
        let warning = visual(warningInput)
        let error = visual(.init(active: true, captionsOn: true, incomingFailure: "Ошибка соединения"))
        SelfTests.assert(warning.tone == .warning && warning.symbol == "exclamationmark.triangle.fill" && warning.drops.isEmpty,
                         "activity orb: yellow attention keeps feature status without floating drops")
        SelfTests.assert(error.tone == .error && error.symbol == "exclamationmark.octagon.fill" && error.scale.width < 1,
                         "activity orb: error uses red octagon and a squeezed contour")
        SelfTests.assert(warning.accessibilityValue.contains("запись") && warning.accessibilityValue.contains("устройство вывода"),
                         "activity orb: VoiceOver includes recording and repair reason")
        let reduced = visual(warningInput, reduced: true)
        SelfTests.assert(reduced.bob == 0 && reduced.amplitude == 0 && reduced.scale == CGSize(width: 1, height: 1),
                         "activity orb: Reduce Motion freezes bob and pulse")
        SelfTests.assert(visual(.init(active: true, speaking: true), level: .nan).amplitude == 0,
                         "activity orb: nonfinite telemetry cannot poison geometry")
        var held = speaking; held.held = true
        SelfTests.assert(held.symbol(for: .ownVoice) == "command" && speaking.symbol(for: .ownVoice) == "waveform",
                         "activity orb: held and latched voice use distinct marks")
        var dictation = quiet; dictation.dictating = true
        SelfTests.assert(dictation.drops.isEmpty && dictation.symbol(for: .dictation) == "mic.fill"
            && dictation.accessibilityValue.contains("Диктовка включена"), "activity orb: active dictation stays accessible without a floating microphone")
        SelfTests.assert(!quiet.drops.contains(.dictation) && !quiet.accessibilityValue.contains("Диктовка"),
            "activity orb: unavailable or stopped dictation has no active mark")
        var allFeatures = warning; allFeatures.dictating = true
        SelfTests.assert(allFeatures.drops.isEmpty && allFeatures.tone == .warning,
            "activity orb: all enabled features and attention leave no floating circles")
        let ownSilent = visual(.init(active: true, ownVoiceOn: true), level: 0)
        let connected = visual(.init(active: true), level: 0)
        let untranslatedSpeech = [0.0, 0.01, 0.04, 0.8, 1.0].flatMap { level in
            [false, true].map { speaking in
                visual(.init(active: true, speaking: speaking), level: level)
            }
        }
        SelfTests.assert(untranslatedSpeech.allSatisfy {
            $0.markOpacity == connected.markOpacity && $0.voiceInk == connected.voiceInk && !$0.voiceSpeaking
        }, "activity orb: microphone speech cannot blink or activate a disabled own translation")
        SelfTests.assert(ownSilent.ownVoiceActive && ownSilent.markOpacity > connected.markOpacity,
            "activity orb: my translation remains visible in the hub during silence")
        for input in [ActivityState.Input(active: true, paused: true, ownVoiceOn: true),
                      .init(active: true, interrupting: true, ownVoiceOn: true),
                      .init(active: true, ownVoiceOn: true, outgoingFailure: "failed"),
                      .init(active: true, ownVoiceOn: true, outboundHandoffBlocked: true),
                      .init(ownVoiceOn: true)] {
            SelfTests.assert(!visual(input).ownVoiceActive,
                "activity orb: paused, interrupted, blocked, failed and stopped own voice cannot look ready")
        }
        SelfTests.assert(visual(.init(active: true, ownVoiceOn: true, incomingFailure: "failed")).ownVoiceActive,
            "activity orb: incoming failure does not erase a working own translation")
        let ownReduced = visual(.init(active: true, ownVoiceOn: true), level: 0, reduced: true)
        SelfTests.assert(ownReduced.ownVoiceActive && ownReduced.markOpacity == ownSilent.markOpacity,
            "activity orb: Reduce Motion preserves the steady own-voice indicator")
        SelfTests.assert(visual(warningInput, time: 0).bob == visual(warningInput, time: 9).bob,
            "activity orb: attention never runs a decorative floating loop")
        let screen = CGRect(x: -1440, y: 35, width: 1440, height: 865)
        for expanded in [false, true] {
            for (name, point) in [("free", CGPoint(x: -720, y: 450)), ("left", CGPoint(x: -1440, y: 450)),
                                  ("right", CGPoint(x: 0, y: 450)), ("corner", CGPoint(x: 0, y: 900))] {
                for menu in [false, true] {
                    let result = ActivityOrbGeometry.layout(hub: point, radius: expanded ? 76 : 20,
                        screen: screen, visual: allFeatures, menu: menu)
                    SelfTests.assert((menu ? screen.contains(result.attention) : result.attention.isNull) && result.drops.allSatisfy(screen.contains),
                        "activity orb: \(name) \(expanded ? "expanded" : "compact") keeps features on display without an attention bubble")
                    SelfTests.assert((result.attention.isNull || result.envelope.contains(result.attention)) && result.drops.allSatisfy(result.envelope.contains),
                        "activity orb: \(name) envelope includes interactive ornaments")
                }
            }
        }
        SelfTests.assert(ActivityOrbGeometry.layout(hub: .zero, radius: 20, screen: screen, visual: error, menu: false).attention.isNull,
            "activity orb: red errors have no floating attention bubble either")
        let clear = ActivityOrbGeometry.layout(hub: .zero, radius: 20, screen: screen,
                                               visual: visual(.init()), menu: true)
        SelfTests.assert(clear.attention.isNull && clear.envelope.isNull, "activity orb: resolved attention removes menu geometry")
        let orb = CGRect(x: 20, y: 60, width: 40, height: 40)
        let bubble = CGRect(x: 80, y: 67, width: 26, height: 26)
        let caption = CGRect(x: 420, y: 50, width: 220, height: 60)
        let shape = StickyGlassSilhouette(orb: orb, menu: .zero, submenu: .zero, caption: caption,
                                         attention: bubble, featureDrops: [CGRect(x: 40, y: 120, width: 14, height: 14)])
        let path = shape.path(in: CGRect(x: 0, y: 0, width: 700, height: 200))
        SelfTests.assert(path.contains(CGPoint(x: 70, y: 80)) && !path.contains(CGPoint(x: 240, y: 80)) &&
                         path.contains(CGPoint(x: caption.midX, y: caption.midY)),
                         "activity orb: only distant captions detach; attention stays connected")
        let nearCaption = CGRect(x: 85, y: 50, width: 220, height: 60)
        let attached = StickyGlassSilhouette(orb: orb, menu: .zero, submenu: .zero, caption: nearCaption)
        var thinning = attached
        thinning.captionStrength = 0.25
        var detached = attached
        detached.captionStrength = 0
        func neckWidth(_ shape: StickyGlassSilhouette) -> Int {
            let path = shape.path(in: .zero)
            return (-40...40).filter { path.contains(CGPoint(x: 72, y: 80 + CGFloat($0) / 4)) }.count
        }
        SelfTests.assert(neckWidth(attached) > neckWidth(thinning) && neckWidth(thinning) > 0 && neckWidth(detached) == 0,
                         "captions: a nearby neck thins continuously and disappears completely on release")
        SelfTests.assert([0.55, 0.65, 0.75, 0.85].allSatisfy { path.contains(CGPoint(x: 40 + 7*$0, y: 80 + 47*$0)) }, "activity orb: feature drop has a continuous stem")
        let heldShape = StickyGlassSilhouette(orb: orb, menu: .zero, submenu: .zero,
            featureDrops: [CGRect(x: 110, y: 73, width: 24, height: 14)])
        SelfTests.assert([65.0, 80, 100].allSatisfy { heldShape.path(in: .zero).contains(CGPoint(x: $0, y: 80)) },
                         "activity orb: stretched command drop retains continuous stem")
        let wheel = CGRect(x: 24, y: 24, width: 152, height: 152)
        let diagonal = CGRect(x: 100 + cos(0.78)*93-7, y: 100 + sin(0.78)*93-7, width: 14, height: 14)
        let diagonalShape = StickyGlassSilhouette(orb: wheel, menu: .zero, submenu: .zero, featureDrops: [diagonal])
        SelfTests.assert(wheel.contains(diagonal) && [79.0, 82, 85].allSatisfy {
            diagonalShape.path(in: .zero).contains(CGPoint(x: 100 + cos(0.78)*$0, y: 100 + sin(0.78)*$0))
        }, "activity orb: a diagonal bead inside the wheel bounding box still has a neck")
        SelfTests.assert(!shape.rootPath(in: .zero).contains(CGPoint(x: 93, y: 80)),
                         "activity orb: root contour excludes attached attention geometry")
    }

    private static func voiceMark() {
        func visual(_ input: ActivityState.Input, level: Double = 0, reduced: Bool = false) -> ActivityOrbVisual {
            .init(state: ActivityState(input), level: level, reduced: reduced, contrast: false, time: 0)
        }
        let silent = visual(.init(active: true, ownVoiceOn: true))
        let low = visual(.init(active: true, speaking: true, ownVoiceOn: true), level: 0.04)
        let high = visual(.init(active: true, speaking: true, ownVoiceOn: true), level: 1)
        SelfTests.assert(silent.ownVoiceActive && !silent.voiceSpeaking && low.voiceSpeaking && high.voiceSpeaking,
            "Metaxy: silent enabled translation stays static; speech gates the same gesture at any volume")
        SelfTests.assert(high.voiceInk == silent.voiceInk && high.voiceInk != visual(.init(active: true)).voiceInk,
            "Metaxy: blue activation survives silence")
        for input in [ActivityState.Input(active: true, speaking: true, peerVoiceOn: true),
                      .init(active: true, speaking: true, ownVoiceOn: true, outgoingFailure: "failed"),
                      .init(active: true, speaking: true, ownVoiceOn: true, outboundHandoffBlocked: true),
                      .init(active: true, paused: true, speaking: true, ownVoiceOn: true),
                      .init(active: true, speaking: true, interrupting: true, ownVoiceOn: true),
                      .init(speaking: true, ownVoiceOn: true)] {
            SelfTests.assert(!visual(input, level: 1).voiceSpeaking,
                "Metaxy: peer-only, failed, blocked, paused, interrupted and stopped modes cannot animate own speech")
        }
        let reduced = visual(.init(active: true, speaking: true, ownVoiceOn: true), level: 1, reduced: true)
        SelfTests.assert(!reduced.voiceSpeaking && reduced.voiceInk == silent.voiceInk,
            "Metaxy: Reduce Motion preserves blue without geometry animation")
        SelfTests.assert(visual(.init(active: true, ownVoiceOn: true, incomingFailure: "failed")).voiceInk == silent.voiceInk,
            "Metaxy: peer failure leaves working own translation blue")
        for level in [Double.nan, .infinity, -.infinity, -2, 0] {
            SelfTests.assert(!visual(.init(active: true, speaking: true, ownVoiceOn: true), level: level).voiceSpeaking,
                "Metaxy: invalid telemetry or peer-only audio never starts the gesture")
        }
        var motion = OrbitVoiceMotion()
        SelfTests.assert(motion.amount(at: 10, lobe: 0) == 0, "Metaxy: no phrase means no idle motion")
        motion.begin(at: 10)
        for t in [0.2, 0.6, 1.1, 2.0, 3.2, 5.2] {
            SelfTests.assert(abs(motion.amount(at: 10+t, lobe: 0) - motion.amount(at: 10+t+0.38, lobe: 1)) < 0.000001,
                "Metaxy: answering voice follows the exact gesture after 380 ms")
        }
        SelfTests.assert(motion.amount(at: 10.3, lobe: 0) > 0 && motion.amount(at: 10.3, lobe: 1) == 0,
            "Metaxy: first contour leads, rather than a simultaneous pulse")
        motion.end(at: 13.2)
        SelfTests.assert(motion.amount(at: 13.91, lobe: 0) == 0 && motion.amount(at: 13.91, lobe: 1) == 0,
            "Metaxy: both contours settle completely at phrase end")
        let rect = CGRect(x: 0, y: 0, width: 120, height: 120)
        SelfTests.assert(OrbitVoiceMark(first: 0, second: 0).path(in: rect).cgPath == OrbitMark.geometry(in: rect),
            "Metaxy: static logo and animated rest use exactly one geometry")
        var fits = true, separated = true, bounded = true
        for i in 0...20 {
            for j in 0...20 {
                let a = Double(i)/20, b = Double(j)/20
                let left = OrbitMark.contour(0, amount: a), right = OrbitMark.contour(1, amount: b)
                for x in stride(from: 1, through: 119, by: 2) {
                    for y in stride(from: 1, through: 119, by: 2) {
                        let p = CGPoint(x: x, y: y)
                        if left.contains(p) && right.contains(p) { separated = false }
                    }
                }
                for width in [12.5, 16, 26] {
                    let box = CGRect(x: 7, y: 11, width: width, height: width)
                    let path = OrbitMark.geometry(in: box, first: a, second: b)
                    fits = fits && box.contains(path.boundingBoxOfPath)
                }
            }
            let t = 10+Double(i)*0.25
            bounded = bounded && (0...1).contains(motion.amount(at: t, lobe: 0)) && (0...1).contains(motion.amount(at: t, lobe: 1))
        }
        SelfTests.assert(fits && separated && bounded, "Metaxy: 441 independent poses fit all hubs, keep voices separate and stay bounded")
        SelfTests.assert(OrbitMark.geometry(in: rect, first: .nan, second: -.infinity) == OrbitMark.geometry(in: rect),
            "Metaxy: invalid animation values resolve to the static mark")
    }

    @MainActor static func panelExclusion() {
        let name = "test.voicelab.panel-exclusion." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        for hidden in [false, true] {
            defaults.set(hidden, forKey: OrbSurface.hiddenPreferenceKey)
            let surface = OrbSurface(expanded: true, defaults: defaults)
            let navigation = StudioInterfaceState()
            let pages = PreferencesNavigation()
            for reason in ActivityState.Reason.allCases {
                let attention: ActivityState.Attention = [.incomingFailed, .outgoingFailed, .sharedLoopbackBlocked].contains(reason)
                    ? .error(reason: reason, message: reason.message) : .needsAction(reason: reason, target: reason.target)
                AttachedSettings.openProblem(attention, navigation: navigation, pages: pages, surface: surface)
                let expected: PreferencesPage = reason.target == .incomingSource ? .meetingApplication
                    : (reason.target == .incomingTranslation || reason.target == .ownTranslation ? .directions : .devices)
                SelfTests.assert(pages.page == expected && pages.problem == attention && navigation.activityRepairTarget == nil && surface.drawer == .settings,
                    "problem notification: direct controls and complete problem for \(reason), hidden \(hidden)")
                SelfTests.assert(surface.hidden == hidden, "problem notification: preserves hidden preference")
                pages.back()
                SelfTests.assert(pages.problem == nil, "problem notification: leaving controls clears problem context")
            }
            surface.setCaptions(true)
            surface.history = true
            surface.activeSession = true
            for section: StudioSection in [.models, .routes, .source, .keys, .coaching] {
                navigation.openActivityRepair(target: .ownTranslation, surface: surface)
                let reviewID = UUID()
                AttachedSettings.open(section, reviewID: reviewID, navigation: navigation, pages: pages, surface: surface)
                SelfTests.assert(navigation.activityRepairTarget == nil && surface.drawer == .settings && pages.page == section.preferencesPage,
                    "panel exclusion: repair opens only requested attached settings, hidden \(hidden), section \(section)")
                SelfTests.assert(pages.reviewFocusID == (section == .coaching ? reviewID : nil),
                    "panel exclusion: exact review identity survives settings transition")
                surface.deviceRoute = .microphone
                surface.modelSubmenu = .captions
                navigation.openActivityRepair(target: .callMicrophone, surface: surface)
                SelfTests.assert(navigation.activityRepairTarget == .callMicrophone && surface.drawer == nil && surface.deviceRoute == nil && surface.modelSubmenu == nil,
                    "panel exclusion: repair replaces settings and nested popouts, hidden \(hidden)")
                SelfTests.assert(surface.hidden == hidden && surface.expanded && surface.captions && surface.history && surface.activeSession,
                    "panel exclusion: transition preserves orb visibility, wheel, captions and active session")
            }
            surface.drawer = .source
            surface.showSettings()
            navigation.openActivityRepair(target: .incomingSource, surface: surface)
            AttachedSettings.open(.home, navigation: navigation, pages: pages, surface: surface)
            surface.back()
            SelfTests.assert(surface.drawer == nil, "panel exclusion: old settings parent cannot reappear after repair")
            surface.activeSession = false
            surface.beginSessionSetup()
            surface.openLanguageChoice(.mine)
            navigation.openActivityRepair(target: .ownMonitorOutput, surface: surface)
            SelfTests.assert(!surface.sessionSetup && surface.languageChoice == nil && surface.pinned == nil && surface.preview == nil && surface.hovered == nil,
                "panel exclusion: repair closes launch and language popout")
            surface.beginLayoutEdit()
            navigation.openActivityRepair(target: .incomingTranslation, surface: surface)
            SelfTests.assert(!surface.editingOrder, "panel exclusion: repair closes layout editor")
            surface.dismissRing()
            navigation.openActivityRepair(target: .ownTranslation, surface: surface)
            SelfTests.assert(!surface.expanded && surface.hidden == hidden && surface.captions && surface.history,
                "panel exclusion: repair does not expand a collapsed wheel or change captions")
        }
    }
}
