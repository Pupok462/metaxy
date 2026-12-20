import AppKit
import Combine
import SwiftUI

enum StudioSection: String, Hashable {
    case home, readiness, source, routes, keys, consent, diagnostics, shortcuts, records, coaching, models, appLanguage, voiceFile, videoFile
}

@MainActor
final class StudioInterfaceState: ObservableObject {
    @Published var modeFeedback: String?
    @Published var readinessOpen = false
    @Published var shortcutsOpen = false
    @Published var activityRepairTarget: ActivityState.Target?
    func openActivityRepair(target: ActivityState.Target) { activityRepairTarget = target }
    func openActivityRepair(target: ActivityState.Target, surface: OrbSurface) {
        surface.dismissPanels()
        openActivityRepair(target: target)
    }
    @Published private(set) var request: UUID?
    private(set) var section: StudioSection = .home
    private(set) var reviewID: UUID?

    func open(_ section: StudioSection, reviewID: UUID? = nil) {
        activityRepairTarget = nil
        if section == .readiness { readinessOpen = true }
        if section == .shortcuts { shortcutsOpen = true }
        self.section = section
        self.reviewID = section == .coaching ? reviewID : nil
        request = UUID()
    }
}

@MainActor
enum StudioPresentation {
    static func incomingTitle(_ mode: ListeningMode) -> String {
        switch mode {
        case .translationOnly: return "Перевод"
        case .originalAndSubtitles: return "Оригинал"
        case .mixed: return "Вместе"
        case .muted: return "Тишина"
        }
    }

    static func outgoingTitle(_ mode: OutgoingMode) -> String {
        switch mode {
        case .translation: return "Перевод"
        case .original: return "Мой голос"
        case .muted: return "Тишина"
        }
    }

    static func checks(_ vm: Interpreter) -> [CallReadiness.Check] { vm.callReadiness }

    static func startRequirement(_ vm: Interpreter) -> String? {
        if vm.keysLoading { return "Загружаем ключи из Связки ключей…" }
        if vm.testingMic { return "Идёт проверка микрофона." }
        if vm.testingOutput { return "Идёт проверка выхода." }
        if vm.diagnosticActivityInProgress { return "Идёт проверка подключения." }
        return checks(vm).first(where: { $0.required && !$0.ready })?.detail
    }

    static func consentText(_ vm: Interpreter) -> String {
        let providers=vm.eligibleTranslationProviders.sorted().joined(separator:", ")
        return L10n.text("Metaxy сам подключается к звонкам, записывает все дорожки и делает разбор. ") + L10n.text("Участники согласны на захват звука и обработку речи: ")+(providers.isEmpty ? L10n.text("выбранные провайдеры") : providers)+(vm.comparisonEnabled ? L10n.text(" (включая смену моделей)") : "")+(vm.copilotEnabled ? L10n.text(" · исходящая речь отправляется только при включении перевода") : "") + (vm.recordingEnabled ? L10n.text(". Включена запись звонка на этом Mac.") : L10n.text(". Запись на Mac выключена.")) + L10n.text(vm.reviewPolicy == .disabled && !vm.automaticConsentAccepted ? NotebookReviewPolicy.local.consentDescription : vm.reviewConsentDescription) + L10n.text(vm.sharedLoopbackConsentDescription)
    }

    static func incomingSignal(_ vm: Interpreter, now: Date = Date()) -> String {
        guard vm.active else { return incomingTitle(vm.listeningMode) + " · " + vm.target.uppercased() }
        if vm.inPhase == .failed { return "Сбой входящего звука" }
        if vm.translationPaused { return "Перевод на паузе" }
        if vm.inPhase == .connecting { return "Подключаем вход" }
        if !vm.listeningMode.playsAudio {
            if vm.subtitlesEnabled { return "Субтитры · без озвучки" }
            return vm.listeningMode.mutesOriginal ? "Вход заглушён" : "Оригинал звонка"
        }
        let stats = vm.inStats
        if stats.renderedVoice, let date = stats.lastOutput, now.timeIntervalSince(date) < 1 {
            return "Озвучка на выходе"
        }
        if stats.queue > 0 { return "Озвучка в очереди" }
        if stats.inputLevel > 0.23 { return "Есть входной звук" }
        if stats.received > 0 && !stats.renderedVoice { return "Аудио API получено" }
        guard let frame = stats.lastFrame, now.timeIntervalSince(frame) < 1.2 else { return "Ждём входной звук" }
        return "На входе тихо"
    }

    static func status(_ vm: Interpreter) -> (title: String, color: Color) {
        guard vm.active else { return ("Остановлен", .secondary) }
        if vm.inPhase == .failed || (vm.duplex && vm.outPhase == .failed) { return ("Ошибка звука", StudioGlassPalette.critical) }
        if vm.inPhase == .connecting || (vm.duplex && vm.outPhase == .connecting) { return ("Подключение", StudioGlassPalette.warning) }
        if vm.translationPaused { return ("На паузе", StudioGlassPalette.warning) }
        return vm.duplex ? (vm.quickOutgoingStatus, StudioGlassPalette.selected) : ("Сеанс включён", StudioGlassPalette.selected)
    }
}

/// Shared by the normal orb window and its compact edge input strips.
/// Precise trackpads accumulate intentional movement; momentum never changes volume.
struct OrbVolumeScroll {
    private var remainder: CGFloat = 0
    private var previousTime: TimeInterval = 0
    mutating func steps(delta: CGFloat, precise: Bool, momentum: Bool, began: Bool = false,
                        at time: TimeInterval, point: CGPoint, path: Path, visible: Bool, dragging: Bool = false) -> Int {
        guard visible, !dragging, path.contains(point), delta.isFinite, !momentum else {
            remainder = 0; return 0
        }
        if began || time - previousTime > 0.3 || remainder * delta < 0 { remainder = 0 }
        previousTime = time
        guard delta != 0 else { return 0 }
        guard precise else { remainder = 0; return delta > 0 ? 1 : -1 }
        remainder += delta
        let count = Int(min(20, max(-20, remainder / 12)))
        remainder -= CGFloat(count) * 12
        return count
    }
    mutating func handle(_ event: NSEvent, point: CGPoint, path: Path, visible: Bool, dragging: Bool = false) -> Int {
        steps(delta: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas,
              momentum: !event.momentumPhase.isEmpty, began: event.phase.contains(.began),
              at: event.timestamp, point: point, path: path, visible: visible, dragging: dragging)
    }
}

final class PassivePanel: NSPanel {
    var acceptsTextEntry = false
    var onPointerMove: (() -> Void)?
    var onScroll: ((NSEvent) -> Bool)?
    var onOrbMenu: ((NSEvent) -> Bool)?
    var onEscape: (() -> Void)?
    var canDismiss: () -> Bool = { true }
    override func performClose(_ sender: Any?) { if canDismiss() { super.performClose(sender) } }
    override func performMiniaturize(_ sender: Any?) { if canDismiss() { super.performMiniaturize(sender) } }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, onScroll?(event) == true { return }
        if event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            if onOrbMenu?(event) == true { return }
        }
        if event.type == .mouseMoved { onPointerMove?() }
        if event.type == .keyDown && event.keyCode == 53 {
            if let editor = firstResponder as? NSTextView, editor.hasMarkedText() { super.sendEvent(event); return }
            onEscape?()
        } else { super.sendEvent(event) }
    }
    override var canBecomeKey: Bool { acceptsTextEntry }
    override var canBecomeMain: Bool { false }

    // Glass must keep the appearance of the editable settings surface while
    // Orbiz/captions remain non-key overlays. SwiftUI's appearsActive and
    // materialActiveAppearance do not reach Liquid Glass's window backdrop.
    // AppKit currently exposes this appearance query only as an ObjC selector;
    // isolate that compatibility hook here, without changing real key status.
    @objc(_hasActiveAppearance) var orbGlassHasActiveAppearance: Bool { true }
}

private final class FirstClickHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class StudioRecordingConfirmation: ObservableObject {
    @Published var pending: Source?
}

@MainActor
struct StudioRemote: View {
    @ObservedObject var vm: Interpreter
    @ObservedObject var navigation: StudioInterfaceState
    @ObservedObject var shortcuts: ShortcutConfiguration
    @ObservedObject var surface: OrbSurface
    let toggleExpansion: () -> Void
    let transport: () -> Void
    let settings: (StudioSection) -> Void
    let endSession: () -> Void
    var interceptSettingsNavigation: ((StudioSection) -> Bool)?
    var confirmSessionStart: () -> Void = {}
    var hitZones: ([CGRect]) -> Void = { _ in }
    var hiddenHitRegions: ([HiddenOrbHitRegion]) -> Void = { _ in }
    var roundZones: ([OrbControl:CGRect]) -> Void = { _ in }
    var moveOrb: ((CGPoint,Bool) -> Void)?
    var moveCaptions: ((CGPoint,Bool) -> Void)?
    @ObservedObject var pages = PreferencesNavigation()
    @WidgetReduceTransparency private var opaqueMaterial: Bool
    // Only isolated snapshots/native fixtures supply this. Production reads live data.
    var captionPreview: [CaptionPhrase]? = nil
    var hiddenPresentation: HiddenOrbPanelKind? = nil
    var hiddenFrame: CGRect? = nil
    var activityPreview: ActivityState? = nil
    var activityTime: TimeInterval? = nil
    var heldPreview: Bool? = nil
    var reduceMotionPreview: Bool? = nil
    var increaseContrastPreview: Bool? = nil
    @Environment(\.colorSchemeContrast) private var contrast
    private var activity: ActivityState { activityPreview ?? vm.activityState }
    private func activityVisual(at date: Date) -> ActivityOrbVisual {
        ActivityOrbVisual(state: activity, level: max(vm.inStats.inputLevel, vm.outStats.inputLevel),
                          reduced: reduced, contrast: increaseContrastPreview ?? (contrast == .increased),
                          time: activityTime ?? date.timeIntervalSinceReferenceDate, held: heldPreview ?? vm.callTranslationHeld, dictating: vm.dictation.state.isActive)
    }
    private func activityLayout(_ placement: OrbPlacement, visual: ActivityOrbVisual) -> ActivityOrbGeometry.Layout {
        ActivityOrbGeometry.layout(hub: placement.visibleHub(radial: surface.wheelOpen),
            radius: surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius,
            screen: placement.captionScreen, visual: visual,
            menu: navigation.activityRepairTarget != nil,
            avoiding: surface.captions && !placement.captionDock.isNull ? [surface.captionDocking.header(dock: placement.captionDock, in: placement.captionScreen)] : [])
    }
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    private var reduced: Bool { reduceMotionPreview ?? systemReduced }
    @AppStorage("studio.captions.showOriginals") private var originals = true
    @AppStorage(AppLanguage.storageKey) private var appLanguage = AppLanguage.stored().rawValue
    @StateObject private var recordingConfirmation = StudioRecordingConfirmation()
    @State private var captionHistorySnapshot: [TranscriptHistory.Turn] = []
    private var side: HorizontalAlignment { surface.extendsRight ? .leading : .trailing }
    private var anchor: Alignment { Alignment(horizontal:side,vertical:surface.extendsUp ? .bottom : .top) }
    private var transition: AnyTransition { reduced ? .opacity : .opacity.combined(with:.scale(scale:0.86,anchor:surface.extendsRight ? .leading : .trailing)) }
    private var motion: Animation? { reduced ? nil : .spring(response:0.34,dampingFraction:0.87) }

    private func orbit(markWidth: CGFloat) -> some View {
        Group {
            if surface.firstLaunchTarget == .orb || surface.firstLaunchTarget == .dock {
                OrbizHubSymbol(width:markWidth)
            } else {
                NotebookOrbit(level: vm.orbVoiceLevel, live: activity.active,
                      paused: activity.paused, outgoing: activity.speaking,
                      recording: activity.recording, markWidth: markWidth, activity: activity, held: heldPreview ?? vm.callTranslationHeld, dictating: vm.dictation.state.isActive, microphoneFeedback: vm.orbMicrophoneFeedback, reduceMotionPreview: reduceMotionPreview)
            }
        }
            // The shared lens / wheel face owns all hover shading. A second
            // 40-point circular overlay here leaked beyond the folded glass
            // and doubled the core's border when the wheel was expanded.
            .frame(width: 40, height: 40)
    }
    private var virtualDevice: String { vm.virtuals.first { $0.uid == vm.virtualUID }?.name ?? L10n.text("Виртуальный микрофон") }
    private var routeLabel: String {
        vm.silentIncomingHint ?? vm.callInputRoute.label(device:virtualDevice)
    }
    private var routeColor: Color { vm.silentIncomingHint == nil && vm.callInputRoute == .virtualOnly ? StudioGlassPalette.selected : StudioGlassPalette.warning }
    private var routeDetail: String { vm.callInputRoute.message(device:virtualDevice,app:vm.source?.bundle) }
    private var incomingLine: String {
        if !vm.active { return "Субтитры появятся во время звонка" }
        if vm.inPhase == .failed { return vm.inStatus }
        if let hint = vm.silentIncomingHint { return hint }
        return "Ожидаю речь…"
    }
    private func visibleCaptionEntries(at date: Date) -> [CaptionPhrase] {
        guard !vm.notebookSpeaking, captionPreview != nil ||
                (vm.active && !vm.translationPaused && vm.inPhase != .failed && vm.silentIncomingHint == nil) else { return [] }
        let phrases = captionPreview ?? vm.liveCaptions.recent(includeOutgoing: vm.duplex && vm.outgoingMode == .translation && !vm.outgoingFallbackActive)
        return LiveCaptionPhrases.visible(phrases, at: date)
    }

    private func linkedCaption(_ placement: OrbPlacement, entries: [CaptionPhrase]) -> CaptionStackLayout.Attachment? {
        guard surface.captions, !placement.captionDock.isNull else { return nil }
        let header = surface.captionDocking.header(dock: placement.captionDock, in: placement.captionScreen)
        let hub = placement.visibleHub(radial: surface.wheelOpen)
        return CaptionStackLayout.surface(in:header,to:hub,visibleCount:entries.count,history:surface.history)
    }
    private func presentation(_ control: OrbControl) -> (title: String, icon: String, color: Color) {
        switch control {
        case .ownVoice: return (WheelAction.ownVoice.title, "person.wave.2", vm.outgoingMode == .translation ? StudioGlassPalette.selected : StudioGlassPalette.icon)
        case .captions: return (WheelAction.captions.title, "captions.bubble", vm.subtitlesEnabled ? StudioGlassPalette.selected : StudioGlassPalette.icon)
        case .language: return (WheelAction.language.title, "translate", StudioGlassPalette.icon)
        case .dictation: return (WheelAction.dictation.title, "mic", vm.dictation.state.isActive ? StudioGlassPalette.selected : StudioGlassPalette.mutedSignal)
        case .speech: return ("Звонок", "captions.bubble", StudioGlassPalette.icon)
        case .source: return ("Источник звонка", "rectangle.on.rectangle", StudioGlassPalette.icon)
        case .models: return ("Модели перевода", "cpu", StudioGlassPalette.mutedSignal)
        case .settings: return ("Настройки", "gearshape", StudioGlassPalette.icon)
        case .transport: return ("Сеанс и запись", vm.isRecording ? "record.circle.fill" : "playpause.fill", StudioGlassPalette.icon)
        default: return ("Metaxy", "waveform", .white)
        }
    }

    private func controlActive(_ control: OrbControl) -> Bool {
        switch control {
        case .ownVoice: return vm.outgoingMode == .translation
        case .captions: return vm.subtitlesEnabled
        case .dictation: return vm.dictation.state.isActive
        default: return false
        }
    }

    private func controlHint(_ control: OrbControl) -> String {
        WheelAction(control)?.hint(ownVoiceOn: vm.outgoingMode == .translation,
            captionsOn: vm.subtitlesEnabled, dictating: vm.dictation.state.isActive) ?? presentation(control).title
    }

    /// The sector whose page is open next to the wheel, for its highlight.
    private var drawerControl: OrbControl? {
        switch surface.drawer {
        case .models: return .models
        case .source: return .source
        case .settings: return .settings
        default: return nil
        }
    }

    private func openControl(_ control: OrbControl) {
        guard surface.allowsFirstLaunch(.control(control)) else { return }
        if surface.firstLaunchActive, let binding=surface.firstLaunchTarget?.shortcut {
            shortcuts.beginCapture(binding)
            return
        }
        if let action = WheelAction(control) {
            if control == .settings && surface.drawer == .settings {
                if !surface.firstLaunchActive { surface.back() }; return
            }
            if control != .language { surface.dismissPanels() }
            action.perform(on: vm, languages: surface.toggleLanguagePicker) { settings(.home) }
            return
        }
        // The wheel stays open with a page: its own sector closes it, another
        // sector replaces it (same as the pinned sectors).
        if let open = drawerControl {
            surface.drawer = nil
            if open == control { return }
        }
        switch control {
        case .speech, .transport: surface.pin(control)
        case .source:
            vm.refreshPickerSources()
            if !vm.active { vm.refreshSourceCatalog() }
            surface.drawer = .source
        case .models: surface.drawer = .models
        case .settings: settings(.home)
        default: break
        }
    }

    @ViewBuilder private var headerContents: some View {
        if let drawer = surface.drawer {
            let settings = drawer == .settings
            let home = settings && pages.page == .home && surface.modelSubmenu == nil
            HStack(spacing: settings ? 6 : 9) {
                if !home {
                    Button {
                        if settings && surface.deviceRoute != nil { surface.deviceRoute = nil }
                        else if settings && surface.modelSubmenu != nil { surface.modelSubmenu = nil }
                        else if settings && pages.canGoBack { pages.back() }
                        else { surface.back() }
                    } label: {
                        Image(systemName: "chevron.backward")
                            .frame(width: 26, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(StudioGlassPressStyle())
                    .orbHover(.back, current: surface.hovered, tint: StudioGlassPalette.icon)
                    .help(L10n.text("Назад")).accessibilityLabel(L10n.text("Назад"))
                    .disabled(surface.firstLaunchActive)
                }
                if !settings {
                    Image(systemName: drawer.icon)
                        .foregroundStyle(drawer == .models ? StudioGlassPalette.mutedSignal : StudioGlassPalette.icon)
                        .frame(width: 27, height: 27)
                }
                Text(settings ? ((surface.modelSubmenu?.settingsChoiceTitle).map { L10n.text($0) } ?? pages.page.localizedTitle) : L10n.text(drawer.title))
                    .font(settings ? SettingsPanelStyle.titleFont : OrbPanelStyle.titleFont)
                    .accessibilityAddTraits(.isHeader)
                    .lineLimit(1).layoutPriority(1)
                Spacer(minLength: 3)
                if home {
                    Button { surface.back() } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary).frame(width: 26, height: 26).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: true)
                        .accessibilityLabel(L10n.text("Закрыть настройки"))
                        .accessibilityIdentifier("orb.settings.close")
                        .help(L10n.text("Закрыть настройки"))
                        .disabled(surface.firstLaunchActive)
                }
                if settings, let task = ModelTask.displayed(on: pages.page) {
                    AddModelConnectionButton(task: task, pages: pages, showHint: { surface.setPanelHint($0, anchor: $1) })
                        .disabled(surface.firstLaunchActive)
                }
                if settings && pages.page == .diagnosticReadiness {
                    CallReadinessRefreshButton(vm: vm, showHint: { surface.setPanelHint($0, anchor: $1) })
                }
            }
            .padding(.leading, home ? 13 : 4).padding(.trailing, 6)
            .padding(.top, settings ? SettingsPanelStyle.headerTopInset : 0)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if settings && pages.page != .records && pages.page != .recordingRetention && pages.page != .diagnosticReadiness {
                    Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5).padding(.horizontal, 8)
                        .allowsHitTesting(false)
                }
            }
            .transition(transition)
        } else if surface.showsCallRoute && !surface.radial {
            VStack(alignment:.leading,spacing:2) {
                Text(L10n.text(vm.quickOutgoingStatus)).font(.system(size:11,weight:.semibold))
                HStack(spacing:6) {
                    Text(L10n.text(routeLabel)).foregroundStyle(routeColor)
                    if !vm.listeningMode.playsAudio && !vm.subtitlesEnabled {
                        Text(L10n.text("Субтитры выкл.")).foregroundStyle(.secondary)
                    }
                }.font(.caption2.bold())
            }.lineLimit(1).minimumScaleFactor(0.85).frame(maxWidth:.infinity,alignment:.leading)
             .padding(.horizontal,8).help(L10n.text(routeDetail))
        } else if surface.wide && !surface.radial {
            NotebookSignal(level:max(vm.inStats.inputLevel,vm.outStats.inputLevel),outgoing:vm.outStats.inputLevel > vm.inStats.inputLevel)
                .frame(height:36).padding(.horizontal,3).allowsHitTesting(false).transition(transition)
        }
    }
    private func captionHeader(entries: [CaptionPhrase], attachment: CaptionStackLayout.Attachment?) -> some View {
        VStack(alignment:.leading,spacing:CaptionStackLayout.spacing) {
            Group {
                if surface.history {
                    CaptionHistoryStack(turns: captionHistorySnapshot.isEmpty ? vm.captionHistory : captionHistorySnapshot,
                        incomingLanguage: vm.target, outgoingLanguage: vm.outTarget, attached: attachment != nil)
                } else if vm.notebookSpeaking {
                    CaptionGlassTile(current: true, attached: attachment?.depth == 0) {
                        VStack(alignment: .leading, spacing: 3) {
                            CaptionSpeaker(direction: .outgoing, language: vm.outTarget)
                            CaptionTail(message: vm.notebookSpeechText)
                        }
                    }
                    .frame(height: CaptionStackLayout.stackHeight, alignment: .bottom)
                } else {
                    // Both glass and ink use the same timeline sample.
                    LiveCaptionStack(phrases: entries,
                        incomingLanguage: vm.target, outgoingLanguage: vm.outTarget,
                        originalText: originals ? SubtitleText.tail(vm.inStats.originalText,limit:70) : nil,
                        emptyText: captionPreview != nil || hiddenPresentation == .captions ? "Ожидаю речь…" : (vm.translationPaused ? "Перевод на паузе" : incomingLine),
                        visibleEntries: entries, linkedDepth: attachment?.depth)
                }
            }
            .overlayPreferenceValue(NotebookHitZones.self) { zones in
                if !surface.history, let moveCaptions {
                    GeometryReader { proxy in
                        let origin = proxy.frame(in: .named("notebook-window")).origin
                        OrbInteraction(status: "", activate: { openCaptionHistory(entries: entries) }, move: moveCaptions,
                            label: "Окно субтитров",
                            hint: "Нажми, чтобы перечитать · потяни для перемещения",
                            clickPath: { _ in
                                var path = Path()
                                for zone in zones {
                                    let box = CGRect(x: zone.minX - origin.x, y: zone.minY - origin.y,
                                                     width: zone.width, height: zone.height)
                                    path.addRoundedRect(in: box, cornerSize: CGSize(width: min(14,box.height/2), height: min(14,box.height/2)))
                                }
                                return path
                            })
                            .accessibilityHidden(true)
                    }
                }
            }
            .accessibilityHint(L10n.text("Нажми, чтобы перечитать · потяни для перемещения"))
            .accessibilityAction(named: Text(L10n.text("История субтитров"))) { openCaptionHistory(entries: entries) }
            HStack(spacing: 6) {
                if surface.history {
                    Text(L10n.text("История · прокрути"))
                        .font(.system(size:10)).foregroundStyle(.white.opacity(0.76)).shadow(color:.black,radius:2)
                    Spacer(minLength: 0)
                    Button { surface.history = false; captionHistorySnapshot = [] } label: {
                        Label(L10n.text("К эфиру"), systemImage: "chevron.down")
                            .font(.system(size:10,weight:.semibold)).foregroundStyle(.white)
                            .shadow(color:.black,radius:2).padding(.horizontal,4)
                    }
                    .buttonStyle(.plain).notebookHitZone()
                    .accessibilityIdentifier("captions.history.live")
                }
                if hiddenPresentation != .captions && surface.showsCallRoute && vm.callInputRoute != .virtualOnly && vm.silentIncomingHint == nil {
                    Text(L10n.text(routeLabel)).font(.caption2.bold()).foregroundStyle(routeColor).lineLimit(1).shadow(color:.black,radius:2)
                }
                if !surface.history { Spacer(minLength: 0) }
            }
            .frame(height: CaptionStackLayout.footerHeight)
        }
        .padding(.horizontal, CaptionStackLayout.horizontalPadding)
        .frame(maxWidth:.infinity,alignment:.leading)
        .frame(height: CaptionStackLayout.headerHeight)
    }
    private func openCaptionHistory(entries: [CaptionPhrase]) {
        let turns = vm.captionHistory.isEmpty ? entries.map {
            TranscriptHistory.Turn(direction: $0.id.direction, start: 0, end: 0, text: $0.text)
        } : vm.captionHistory
        guard !turns.isEmpty else { return }
        captionHistorySnapshot = turns
        surface.history = true
    }
    @ViewBuilder private var capsule: some View {
        if !surface.radial && surface.drawer == nil && !surface.captions && surface.headerWidth > 44 {
            panelContents.modifier(OrbFloatingInk()).notebookHitZone().padding(2)
        }
    }
    private func openProvider(_ page: ModelProviderPage) {
        if surface.radial && surface.pinned != .models { surface.pin(.models) }
        surface.modelSubmenu = .provider(page)
    }

    private var providerButton: some View {
        AddProviderButton(action: { openProvider(.providers) }, onHint: { inside in
            if inside && surface.modelSubmenu == nil { surface.modelSubmenu = .connectionHint }
            if !inside && surface.modelSubmenu == .connectionHint { surface.modelSubmenu = nil }
        })
    }

    private func modelContent(preview: Bool) -> some View {
        ZStack {
            if preview {
                Button { openControl(.models) } label: {
                    Color.clear.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(L10n.text("Открыть модели перевода"))
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 1) {
                    Text(L10n.text(presentation(.models).title)).allowsHitTesting(false)
                    Spacer()
                    providerButton
                }
                .font(OrbPanelStyle.titleFont)
                .padding(.leading, 14).padding(.trailing, 5).frame(height: ModelMenuLayout.heading)
                drawerContents(.models, preview: preview).padding(.horizontal, 6).padding(.bottom, 5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private func stickyScene(_ placement: OrbPlacement, frame: CGRect, captionAttachment: CaptionStackLayout.Attachment?, visual: ActivityOrbVisual, activityLayout: ActivityOrbGeometry.Layout) -> some View {
        // AppKit's screen Y is up; the SwiftUI surface is Y-down. Store the
        // animated rects relative to the hub, so growing the window cannot
        // displace the animation or its attachment point.
        let hub = placement.visibleHub(radial: surface.wheelOpen || (surface.drawer == .models && !placement.stickyModels))
        func relative(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX - hub.x, y: hub.y - rect.maxY,
                   width: rect.width, height: rect.height)
        }
        let selected = surface.pinned ?? surface.preview
        let opened = surface.drawer == .models && placement.stickyModels
        let awaitingModelLayout = surface.drawer == .models && !placement.stickyModels
        let modelPreview = surface.radial && selected == .models && !placement.modelPreview.isNull
        let showingModelPreview = (modelPreview || awaitingModelLayout) && !placement.modelPreview.isNull
        let devicePicker = surface.drawer == .settings && pages.page == .devices ? surface.deviceRoute : nil
        let settingsModels = surface.drawer == .settings && (pages.page == .models || pages.page == .speechModel)
        let nested = (((opened || modelPreview || settingsModels) && surface.modelSubmenu != nil) || devicePicker != nil) && !placement.captionSources.isNull
        let sourceOpen = surface.drawer == .source
        let sourcePreview = surface.radial && selected == .source
        let sourceVisible = (sourceOpen || sourcePreview) && !placement.sourcePicker.isNull
        let extraPreview = surface.radial ? selected.flatMap { placement.otherPreviews[$0] } : nil
        let showingExtra = extraPreview.map { !$0.isNull } == true
        let attachedDrawer = surface.drawer == .settings || surface.drawer == .consent
        let auxiliaryOpen = attachedDrawer && placement.stickyAuxiliary
        let hintText = surface.hint.map { L10n.text(controlHint($0)) } ?? ""
        let hintFrame = OrbWheelHint.frame(text: hintText, reserved: placement.hint, ring: placement.ringFrame)
        let showingHint = surface.radial && surface.pinned == nil && selected == nil && surface.hint != nil
            && !surface.editingOrder && !surface.dragging && navigation.activityRepairTarget == nil && !hintFrame.isNull

        let target: CGRect
        let editing = surface.editingOrder && !placement.layoutEditor.isNull
        if editing { target = placement.layoutEditor }
        else if sourceVisible { target = placement.sourcePicker }
        else if opened || auxiliaryOpen { target = placement.capsule }
        else if showingModelPreview { target = placement.modelPreview }
        else if showingExtra, let extraPreview { target = extraPreview }
        else if attachedDrawer, !placement.capsule.isEmpty { target = placement.capsule }
        else if showingHint { target = hintFrame }
        else { target = .null }
        let menu = target.isNull ? .zero : relative(target)
        let sub = nested ? relative(placement.captionSources) : .zero
        let menuSize = CGSize(width: ModelMenuLayout.width,
                              height: ModelMenuLayout.heading + surface.modelListHeight)
        let sourceSize = CGSize(width: ModelMenuLayout.sourceWidth, height: ModelMenuLayout.sourcesHeight)
        let diameter = surface.wheelOpen || awaitingModelLayout ? placement.radius * 2 : StickyOrbGeometry.orbDiameter
        let emergence: CGFloat = target.isNull ? 0 : 1
        let animate = !reduced && !surface.dragging
        let menuIdentity: AnyHashable? = target.isNull ? nil
            : editing ? "layout-editor"
            : sourceVisible ? "source"
            : auxiliaryOpen || attachedDrawer ? (surface.drawer == .consent ? "consent" : "settings-drawer")
            : showingExtra && selected == .transport && surface.sessionSetup
                ? AnyHashable("session-launch-" + (surface.languageChoice?.rawValue ?? "pair"))
            : showingExtra ? selected.map { AnyHashable($0.rawValue) }
            : showingHint ? surface.hint.map { AnyHashable("hint-" + $0.rawValue) }
            : "models"
        let sourcesIdentity: AnyHashable? = !nested ? nil
            : devicePicker.map { AnyHashable("device-\($0.rawValue)") }
            ?? surface.modelSubmenu.map { submenu in
                switch submenu {
                case .captions: return AnyHashable("caption-sources")
                case .speech: return AnyHashable("speech-model")
                case .connectionHint: return AnyHashable("connection-hint")
                case .provider(let page): return AnyHashable(String(describing: page))
                }
            }
        // Every sector panel uses one shape and one tone (DESIGN.md, «Панели
        // секторов»). Per-section radii and darker settings made neighbours
        // read as different materials on the same glass.
        let corner: CGFloat = showingHint ? OrbWheelHint.maximumSize.height / 2 : OrbPanelStyle.corner
        let tint: CGFloat = 0
        let sceneTarget = StickySceneTarget(menu: menu, sources: sub, menuIdentity: menuIdentity,
                                           sourcesIdentity: sourcesIdentity, diameter: diameter, corner: corner, tint: tint)
        return StickyOrbScene(hub: local(placement.hub, in: frame), canvasSize: frame.size,
                              menuRect: menu, sourceRect: sub, orbDiameter: diameter,
                              emergence: emergence, sourceEmergence: nested ? 1 : 0,
                              menuSize: target.isNull ? menuSize : target.size,
                              sourceSize: nested ? placement.captionSources.size : sourceSize,
                              menuIdentity: menuIdentity, sourcesIdentity: sourcesIdentity,
                              menuContent: Group {
                                  if showingHint {
                                      OrbWheelHintLabel(text: hintText)
                                  } else if editing {
                                      OrbLayoutEditBar(cancel: surface.cancelLayoutEdit, confirm: surface.confirmLayoutEdit)
                                  } else if sourceVisible {
                                      sourcePicker(expanded: sourceOpen && surface.sourceListOpen)
                                  } else if attachedDrawer {
                                      panelContents
                                  } else if showingExtra, let selected {
                                      extraPreviewContent(selected, size: target.size)
                                  } else {
                                      modelContent(preview: showingModelPreview)
                                  }
                              },
                              sourcesContent: nestedContents(devicePicker: devicePicker, settingsModels: settingsModels),
                              // Equal-height settings pages share the glass identity,
                              // but their departing header must be the latest page.
                              menuContentRevision: surface.drawer == .settings
                                  ? AnyHashable("\(pages.page)|\(surface.modelSubmenu?.settingsChoiceTitle ?? "")") : nil,
                              menuContentAlignment: surface.drawer == .settings ? .topLeading : .center,
                              menuRadius: corner,
                              menuInteractive: !showingHint, menuNeckWidth: showingHint ? 3.2 : nil,
                              settingsTint: tint, animated: animate,
                              edgePose:surface.wheelOpen ? nil : surface.edgePose,
                              edgePeek:surface.expanded || (surface.hovered == .voice && !surface.dragging) ? 1 : 0,
                              jelly: surface.jelly,
                              captionRect: captionAttachment.map { relative($0.rect) } ?? .zero,
                              captionStrength: surface.captionDocking.strength(dock: placement.captionDock,
                                  contact: CaptionDocking.Contact(hub: hub,
                                      radius: surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius,
                                      visibleCount: (captionAttachment?.depth ?? 0) + 1)), activity: visual,
                              activityMenu: navigation.activityRepairTarget != nil,
                              attentionRect: activityLayout.attention.isNull ? .zero : relative(activityLayout.attention),
                              featureDrops: activityLayout.drops.map(relative), rigidRoot: surface.wheelOpen,
                              coachMotion:surface.firstLaunchMotion,captionMotion:surface.captionMotion,attachmentMotion:surface.panelHintMotion,coachWorldHub:placement.hub,captionWorldHub:hub,
                              attachments:surface.attachedHint(in:placement).map { [$0.attachment] } ?? [])
            .frame(width: frame.width, height: frame.height)
            .animation(animate ? StickyPreviewMotion.geometry : nil, value: sceneTarget)
            .animation(animate ? StickyPreviewMotion.geometry : nil, value: navigation.activityRepairTarget != nil)
            .offset(x: hub.x - placement.hub.x, y: placement.hub.y - hub.y)
            .animation(animate ? StickyPreviewMotion.geometry : nil, value: surface.wheelOpen)
    }

    @ViewBuilder private func nestedContents(devicePicker: DeviceRoute?, settingsModels: Bool) -> some View {
        if let devicePicker {
            DeviceRoutePanel(vm: vm, route: devicePicker, close: { surface.deviceRoute = nil }, reportHeight: { height in
                guard surface.deviceRoute == devicePicker, abs(height - surface.devicePanelHeight) > 1 else { return }
                surface.devicePanelHeight = height
            }, shortcuts: shortcuts).id(devicePicker)
        } else if case .speech = surface.modelSubmenu {
            ModelChooser(vm: vm, orbPicker: true, settingsList: true,
                         onPick: { surface.modelSubmenu = nil }, reportHeight: { measured in
                             if case .speech(let old) = surface.modelSubmenu, abs(measured - old) > 1 {
                                 surface.modelSubmenu = .speech(height: measured)
                             }
                         }, showProvider: { page in
                             pages.open(.speechModel)
                             openProvider(page)
                         }).padding(5)
        } else if case .provider(let page) = surface.modelSubmenu {
            ModelProviderPanel(vm: vm, page: page, navigate: { next in
                surface.modelSubmenu = next.map(ModelSubmenu.provider)
            }).id(page)
        } else if surface.modelSubmenu == .connectionHint {
            ConnectionHint()
        } else {
            CaptionSourceChoices(vm: vm, dismiss: { surface.modelSubmenu = nil }, standaloneGlass: false, fillsSettingsPage: settingsModels)
        }
    }

    private var panelContents: some View {
        VStack(spacing:0) {
            if surface.extendsUp && surface.drawer != .models && surface.drawer != .settings { attachment }
            // A direct, bounded header keeps the close button's AX frame
            // independent of the glass viewport and the scrolling body.
            headerContents
                .padding(.horizontal,6)
                .frame(height: max(0, surface.headerHeight - 4))
                .accessibilityElement(children: .contain)
            if !surface.extendsUp || surface.drawer == .models || surface.drawer == .settings { attachment }
        }.frame(width:max(40,(surface.placement?.capsule.width ?? surface.headerWidth)-4))

    }
    private func sectorControl(_ id: OrbControl, symbol: CGPoint, path: Path, face: Path, hub: CGPoint) -> some View {
        let item = presentation(id)
        let distance = max(1,hypot(symbol.x-hub.x,symbol.y-hub.y))
        let direction = CGVector(dx:(symbol.x-hub.x)/distance,dy:(hub.y-symbol.y)/distance)
        return Button { openControl(id) } label: {
            OrbSectorHighlight(hover: surface.hoverSelection, control: id) { selected in
                OrbSectorInk(path: path, face: face, selected: selected, guided: surface.firstLaunchTarget?.control == id).equatable()
            }
        }.buttonStyle(OrbLensPress(direction:direction)).disabled(!surface.allowsFirstLaunch(.control(id))).accessibilityLabel(L10n.text(item.title))
            .accessibilityValue(L10n.text([OrbControl.ownVoice, .captions, .dictation].contains(id)
                ? (controlActive(id) ? "Включено" : "Выключено") : ""))
            .accessibilityHint(L10n.text(id == .dictation && vm.dictation.state == .unavailable
                ? "Движок диктовки ещё не настроен" : controlHint(id)))
    }

    private func orbReflection(diameter:CGFloat) -> some View {
        ZStack {
            Ellipse().fill(.white.opacity(0.21))
                .frame(width:diameter*0.62,height:diameter*0.10).blur(radius:diameter*0.054)
                .rotationEffect(.degrees(-26)).offset(x:-diameter*0.19,y:-diameter*0.34)
            Circle().trim(from:0.055,to:0.22)
                .stroke(.white.opacity(0.23),style:StrokeStyle(lineWidth:diameter*0.030,lineCap:.round))
                .padding(diameter*0.04).blur(radius:diameter*0.018)
        }.frame(width:diameter,height:diameter).clipShape(Circle())
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func orbDisk(_ placement: OrbPlacement) -> some View {
        let open = surface.wheelOpen
        let diameter = max(40,2*placement.radius)
        let reveal: Animation? = reduced || surface.dragging ? nil : .smooth(duration:0.28,extraBounce:0)
        let center = placement.ringCenter
        return ZStack {
            if surface.editingOrder {
                OrbLayoutEditor(surface: surface, placement: placement, presentation: presentation)
            } else {
                ForEach(surface.controlOrder, id: \.self) { id in
                    if let point = placement.symbols[id], let path = placement.sectors[id],
                       let face = placement.faces[id] {
                        let box = path.boundingRect
                        sectorControl(id, symbol: point, path: path, face: face, hub: center)
                            .position(x: diameter/2 + box.midX - center.x, y: diameter/2 + center.y - box.midY)
                    }
                }
            }
            OrbWheelFace(shape: Circle(), selected: surface.hovered == .voice)
                .frame(width: 2 * RadialMenuLayout.coreRadius - 2, height: 2 * RadialMenuLayout.coreRadius - 2)
            if opaqueMaterial { orbReflection(diameter: diameter) }
            if !surface.editingOrder {
                ForEach(surface.controlOrder, id: \.self) { id in
                    if let point = placement.symbols[id] {
                        OrbSectorHighlight(hover: surface.hoverSelection, control: id) { selected in
                            OrbWheelGlyph(control: id, fallback: presentation(id).icon,
                                size: RadialMenuLayout.glyphFontSize(id, at: point, in: placement.captionScreen),
                                active: controlActive(id), hovered: open && surface.hoverSelection.pointer == id && !surface.dragging && !reduced)
                            .foregroundStyle(surface.firstLaunchTarget?.control == id ? MetaxyIdentity.activeInk : .white.opacity(selected ? 1 : 0.92))
                            .shadow(color: .black.opacity(0.65), radius: 1.4, y: 1)
                            .scaleEffect(selected && !reduced ? 1.10 : 1)
                        }
                        .position(x: diameter/2 + point.x - center.x, y: diameter/2 + center.y - point.y)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            }
        }
        .frame(width: diameter, height: diameter)
        .scaleEffect(open ? 1 : StickyOrbGeometry.orbDiameter/diameter)
        .opacity(open ? 1 : 0)
        .animation(reveal, value: open)
        .allowsHitTesting(open && !surface.dragging)
        .accessibilityHidden(!open)
    }

    private var sessionControls: some View {
        VStack(spacing:2) {
            Button(action:transport) {
                Label(L10n.text(vm.active ? (vm.translationPaused ? "Продолжить перевод" : "Пауза перевода") : "Начать сеанс"),
                      systemImage: vm.active && !vm.translationPaused ? "pause.fill" : "play.fill")
            }
            Button {
                if vm.active && !vm.isRecording { recordingConfirmation.pending = vm.source }
                else { vm.toggleSessionRecording() }
            } label: {
                Label(L10n.text(vm.isRecording ? "Остановить запись" : vm.active ? "Начать запись" : vm.recordConsent ? "Отменить запись" : "Записать следующий звонок"), systemImage:"record.circle")
            }
            .confirmationDialog(L10n.text("Начать запись звонка?"), isPresented: Binding(
                get: { recordingConfirmation.pending != nil },
                set: { if !$0 { recordingConfirmation.pending = nil } }),
                presenting: recordingConfirmation.pending) { source in
                    Button(L10n.text("Начать запись")) {
                        guard vm.active && !vm.isRecording && vm.source == source else { return }
                        vm.toggleSessionRecording(confirmedSource: source)
                        recordingConfirmation.pending = nil
                    }
                    Button(L10n.text("Отмена"), role: .cancel) {}
                } message: { source in
                    Text(L10n.format("Подтверди согласие участников звонка в {0} на локальную аудиозапись.", source.name))
                }
            Button { settings(.records) } label: { Label(L10n.text("Записи и разбор"), systemImage: "clock.arrow.circlepath") }
            if vm.active { Button(action:endSession) { Label(L10n.text("Завершить сеанс"),systemImage:"stop.fill") } }
        }.buttonStyle(SoftMenuRow())
    }

    @ViewBuilder private func cardContents(_ id: OrbControl) -> some View {
        switch id {
        case .speech:
            NotebookActions(vm:vm,shortcuts:shortcuts,onCaptionSelection:{},navigation:navigation)
        case .transport:
            sessionControls
        default: EmptyView()
        }
    }

    private func radialCard(_ id: OrbControl, pinned: Bool) -> some View {
        let item = presentation(id)
        return VStack(alignment:.leading,spacing:7) {
            HStack {
                // Standard header: the sector's own name, no glyph. The ring
                // already shows the glyph right next to the panel.
                VStack(alignment:.leading,spacing:2) {
                    Text(L10n.text(item.title)).font(OrbPanelStyle.titleFont)
                    if id == .speech {
                        Text(L10n.text(navigation.modeFeedback ?? vm.callPanelStatus)).font(OrbPanelStyle.detailFont).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.tail)
                            .frame(height:15,alignment:.leading)
                            .help(L10n.text(navigation.modeFeedback ?? vm.callPanelStatus))
                    }
                }
                Spacer()
                if pinned {
                    // Same glyph and 26 pt target as «Закрыть настройки».
                    Button { surface.pin(id) } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary).frame(width: 26, height: 26).contentShape(Rectangle())
                    }
                        .buttonStyle(.plain).help(L10n.text("Закрыть раздел")).accessibilityLabel(L10n.text("Закрыть раздел"))
                }
            }.frame(height: id == .speech ? 40 : nil)
            cardContents(id)
        }
        .font(.system(size:13)).padding(OrbPanelStyle.inset).frame(maxWidth:.infinity,alignment:.leading)
        .allowsHitTesting(pinned).accessibilityHidden(!pinned)
        .overlay {
            if !pinned {
                Button { openControl(id) } label: {
                    Color.clear.contentShape(RoundedRectangle(cornerRadius:18))
                }.buttonStyle(.plain).accessibilityLabel(L10n.format("Открыть: {0}", L10n.text(item.title)))
            }
        }
        .notebookHitZone()
    }

    private var sessionSetupCard: some View {
        let choice = surface.languageChoice
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if choice != nil { surface.closeLanguageChoice() }
                    else { surface.closeSessionSetup() }
                } label: {
                    Image(systemName: "chevron.left").frame(width: 26, height: 28)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(L10n.text(choice != nil ? "Назад к языкам" : "Назад к сеансу"))
                Text(L10n.text(choice?.title ?? "Начать сеанс")).font(OrbPanelStyle.titleFont)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Button { surface.pin(.transport) } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                        .frame(width: 26, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(L10n.text("Закрыть запуск сеанса"))
            }.padding(.horizontal, 10).frame(height: 35)
            Divider().padding(.horizontal, 12)
            ScrollView {
                if let choice {
                    MeetingLanguageChoices(languages: MeetingLanguageDirection.catalog,
                                           selection: choice.value(in: vm)) { code in
                        if choice.select(code, in: vm) { surface.closeLanguageChoice() }
                    }.disabled(vm.active).padding(.top, 5).id(choice)
                } else {
                    VStack(spacing: 4) {
                        MeetingLanguageRows(vm: vm, showIcons: false, open: surface.openLanguageChoice)
                        Divider().padding(.horizontal, 12)
                        VoiceSettingSwitch(title: "Авторазбор после звонка", icon: "waveform.and.magnifyingglass",
                                           value: Binding(get: { vm.reviewPolicy.sendsToOpenAI },
                                                          set: { vm.setAutomaticReview($0) }))
                            .help(L10n.text("После завершения звонка OpenAI подготовит сводку; требуется согласие участников."))
                            .disabled(vm.active)
                            .padding(.horizontal, 6)
                        Divider().padding(.horizontal, 12)
                        Button(action: confirmSessionStart) {
                            Label(L10n.text("Начать сеанс"), systemImage: "play.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                                .padding(.horizontal, 11)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.23), lineWidth: 0.7) }
                        }.buttonStyle(StudioGlassPressStyle())
                            .disabled(vm.active || vm.diagnosticActivityInProgress || vm.openingSource != nil)
                            .accessibilityLabel(L10n.text("Начать сеанс"))
                            .padding(.horizontal, 12).padding(.top, 3)
                    }
                }
            }.scrollIndicators(.hidden)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .notebookHitZone()
    }

    @ViewBuilder private func extraPreviewContent(_ control: OrbControl, size: CGSize) -> some View {
        if control == .transport && surface.sessionSetup && !vm.active {
            sessionSetupCard
        } else if control == .language {
            CallLanguagePicker(vm: vm, direction: $surface.callLanguageDirection,
                               close: surface.toggleLanguagePicker, allowsClose: !surface.firstLaunchActive)
                .disabled(!surface.allowsFirstLaunch(.control(.language)))
        } else if control == .settings {
            VStack(alignment: .leading, spacing: 2) {
                Button { settings(.home) } label: { Text(L10n.text("Настройки")).font(OrbPanelStyle.titleFont) }
                    .buttonStyle(.plain).padding(.horizontal, 8)
                SettingsIndex(vm: vm, preview: true, open: settings).environment(\.firstLaunchTarget,surface.firstLaunchTarget)
            }.padding(8).notebookHitZone()
        } else if control == .speech && size.height >= surface.speechPreviewHeight - 1 {
            radialCard(control, pinned: surface.pinned == control)
                .fixedSize(horizontal:false,vertical:true)
        } else {
            ScrollView {
                radialCard(control, pinned: surface.pinned == control)
                    .fixedSize(horizontal: false, vertical: true)

            }.scrollIndicators(.hidden)
        }
    }

    private func local(_ point:CGPoint,in frame:CGRect)->CGPoint {
        CGPoint(x:point.x-frame.minX,y:frame.maxY-point.y)
    }

    private func sourcePicker(expanded: Bool) -> some View {
        CallSourcePicker(vm: vm, expanded: expanded, toggle: {
            if surface.drawer == .source { surface.sourceListOpen.toggle() }
            else { openControl(.source) }
        }, select: { choice, confirmed, confirmedRecording in
            if vm.selectOrbSource(choice, confirmed: confirmed, confirmedRecording: confirmedRecording) {
                // Keep an asynchronous launch visible until the process is
                // available. Failed launches retain the list and error state.
                if case .installed = choice { return }
                surface.sourceListOpen = false
            }
        })
    }
    private func drawerContents(_ drawer: OrbDrawer, preview: Bool = false) -> some View {
        VStack(alignment:.leading,spacing:6) {
            switch drawer {
            case .settings:
                ContentView(vm:vm,navigation:navigation,shortcuts:shortcuts,
                            showMiniPanel:{ if !preview { surface.beginSessionSetup() } },embedded:true,
                            pages:pages, activeDeviceRoute: surface.deviceRoute, reportBodyHeight: { page, measured in
                                if page == pages.page { surface.fitSettingsPage(page, height: measured) }
                            }, openDeviceRoute: { route in
                                surface.deviceRoute = surface.deviceRoute == route ? nil : route
                            }, attachedProvider: openProvider, modelPopout: surface.modelSubmenu,
                            openModelPopout: { surface.modelSubmenu = $0 },
                            interceptNavigation: interceptSettingsNavigation)
                    .environment(\.firstLaunchTarget,surface.firstLaunchTarget)
                    .environment(\.firstLaunchNavigation, { _ = interceptSettingsNavigation?($0) })
                    .disabled(surface.firstLaunchActive && surface.firstLaunchTarget?.permitsSettingsNavigation != true)
            case .consent:
                HStack(spacing:12) {
                    Toggle(L10n.format("Субтитры · {0}", vm.target.uppercased()),isOn:Binding(
                        get:{vm.subtitlesEnabled},set:{vm.selectSubtitles($0)}))
                    Toggle(L10n.format("Озвучка · {0}", vm.target.uppercased()),isOn:Binding(
                        get:{vm.listeningMode.playsAudio},set:{ _ in _ = vm.toggleIncomingMode(.voice) }))
                }.toggleStyle(.checkbox).font(.caption)
                GeometryReader { geometry in
                    ScrollView {
                        Text(StudioPresentation.consentText(vm)).font(.callout)
                            .frame(width: geometry.size.width, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength:2)
                Button {
                    vm.acceptAutomaticCallConsent()
                    surface.back()
                    confirmSessionStart()
                } label: {
                    Label(L10n.text("Подтвердить и начать"),systemImage:"play.fill").font(.system(size:13,weight:.semibold))
                        .frame(maxWidth:.infinity,minHeight:32)
                        .foregroundStyle(StudioGlassPalette.selected)
                        .background(StudioGlassPalette.selected.opacity(0.17),in:Capsule())
                }.buttonStyle(StudioGlassPressStyle())
            case .models:
                ModelChooser(vm: vm, orbPicker: true, onPick: { if surface.drawer == .models { surface.back() } },
                             sourcesOpen: !preview && surface.modelSubmenu == .captions,
                             showSources: {
                                 if surface.radial { openControl(.models) }
                                 surface.modelSubmenu = surface.modelSubmenu == .captions ? nil : .captions
                             },
                             showProvider: openProvider)
            case .source:
                EmptyView() // The source picker supplies its own glass and header.
            }
        }
    }
    private func chooser(_ drawer: OrbDrawer) -> some View {
        drawerContents(drawer)
            .padding(.horizontal, drawer == .settings ? 5 : 12).padding(.vertical, drawer == .settings ? 2 : 6)
            .frame(height:min(surface.bodyHeight,max(0,(surface.placement?.capsule.height ?? surface.size.height)-surface.headerHeight)),alignment:.topLeading)
    }
    @ViewBuilder private var attachment: some View {
        if let drawer=surface.drawer { chooser(drawer).transition(transition) }

    }
    @ViewBuilder private func hubControls(at hub: CGPoint, placement: OrbPlacement) -> some View {
        let pose = surface.edgePose
        let peek = surface.hovered == .voice && !surface.dragging || surface.expanded
        let worldHub = placement.visibleHub(radial: surface.wheelOpen)
        let gripOffset = surface.wheelOpen ? 0 : (pose?.side.inward ?? 0) * (pose?.pull ?? 0)
        OrbJellyMark(jelly: surface.jelly, hub: hub, worldHub: worldHub, pose: pose, radial: surface.wheelOpen, peek: peek,
                     screen: placement.captionScreen, size: surface.wheelOpen ? 40 : StickyOrbGeometry.orbDiameter,
                     recording: activity.recording) { width in
            if surface.editingOrder {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: min(17, width * 0.72), weight: .medium)).foregroundStyle(StudioGlassPalette.icon)
            } else {
                // A single mark follows the glass continuously into the edge.
                // Keep its aspect ratio and enough clearance even at corners.
                orbit(markWidth: width)
            }
        }
            .animation(motion,value:surface.editingOrder)
            .allowsHitTesting(false).accessibilityHidden(true)
        if !surface.editingOrder {
            OrbInteraction(status:activityVisual(at: Date()).accessibilityValue,
                           activate:toggleExpansion,collapsing:surface.expanded,docked:surface.edgePose != nil,move:moveOrb,
                           clickPath: { bounds in
                               let center = CGPoint(x: bounds.midX - gripOffset,
                                                    y: bounds.midY)
                               return OrbHubHitRegion.clickPath(at: center, pose: pose, radial: surface.wheelOpen, peek: peek,
                                                                jelly: surface.jelly.pose(peek: peek), flipped: true)
                           })
                .frame(width:surface.wheelOpen ? 48 : (pose != nil ? OrbEdgePose.grip.width : 56),
                       height:surface.wheelOpen ? 48 : (pose != nil ? OrbEdgePose.grip.height : 56))
                .position(x:hub.x + gripOffset,y:hub.y)
        }
    }

    @ViewBuilder private func captionLayer(_ placement: OrbPlacement, frame: CGRect,
                                          entries: [CaptionPhrase], attachment: CaptionStackLayout.Attachment?) -> some View {
        if hiddenPresentation == nil {
            let managedGlass = !surface.history && !vm.notebookSpeaking
            ZStack(alignment: .topLeading) {
                if managedGlass {
                    // Native glass needs the same stable canvas as the joined lens.
                    // Inside the animated ink mask, detached rows lose their material.
                    let pose = surface.captionMotion.pose
                    let current = CaptionStackLayout.currentTile(in: pose.content, history: false, extendsUp: false)
                    let delta = CGPoint(x: pose.viewport.midX - pose.target.midX,
                                        y: pose.viewport.midY - pose.target.midY)
                    ForEach(0..<max(1, entries.count), id: \.self) { depth in
                        if depth != (attachment?.depth ?? 0) {
                            let tile = depth == 0 ? current : CGRect(x: current.minX,
                                y: current.maxY + CaptionStackLayout.spacing + CGFloat(depth - 1) *
                                    (CaptionStackLayout.previousHeight + CaptionStackLayout.spacing),
                                width: current.width, height: CaptionStackLayout.previousHeight)
                            let box = CGRect(x: tile.minX + delta.x - frame.minX,
                                             y: frame.maxY - tile.maxY - delta.y,
                                             width: tile.width, height: tile.height)
                            OrbLens(shape: Path(roundedRect: box, cornerRadius: CaptionStackLayout.cornerRadius),
                                    gradientFrame: box, canvasSize: frame.size)
                                .frame(width: frame.width, height: frame.height)
                                .opacity(pose.ink)
                        }
                    }
                    .animation(reduced ? nil : .easeOut(duration: 0.24), value: entries.map(\.id))
                }
                SourceBornInk(motion:surface.captionMotion,canvas:frame,interactive:surface.captions,
                              content:captionHeader(entries:entries,attachment:attachment ?? .init(depth:0,rect:.zero))
                                .environment(\.sourceBornManagedGlass, managedGlass),
                              revision:AnyHashable("\(surface.history)|\(vm.notebookSpeaking)|\(entries)|\(incomingLine)"))
            }
        } else if surface.captions, hiddenPresentation == .captions || !placement.captionDock.isNull {
            let header = hiddenPresentation == .captions
                ? surface.captionDocking.standaloneHeader(dock: placement.captionDock, in: placement.captionScreen)
                : surface.captionDocking.header(dock: placement.captionDock, in: placement.captionScreen)
            captionHeader(entries: entries, attachment: attachment)
                .frame(width: header.width, height: header.height)
                .position(local(CGPoint(x: header.midX, y: header.midY), in: frame))
        }
    }

    private var repairMenu: some View {
        ActivityRepairMenu(attention: activity.attention, language: vm.outTarget.uppercased()+" ⇄ "+vm.target.uppercased(),
            values: [.callMicrophone: vm.callInputRoute.label(device: virtualDevice),
                     .ownMonitorOutput: vm.monitorDevice?.name ?? "не подключены",
                     .incomingSource: vm.source?.name ?? "Не выбран", .incomingTranslation: vm.inStatus,
                     .ownTranslation: vm.outStatus], action: { target in
                switch target {
                case .callMicrophone, .ownMonitorOutput: settings(.routes)
                case .incomingSource: settings(.source)
                case .incomingTranslation, .ownTranslation: settings(.models)
                }
            }, close: { navigation.activityRepairTarget = nil })
    }

    @ViewBuilder private func activityInk(_ placement: OrbPlacement, frame: CGRect,
                                                 visual: ActivityOrbVisual, layout: ActivityOrbGeometry.Layout) -> some View {
        if !layout.attention.isNull {
            if navigation.activityRepairTarget != nil {
                repairMenu
                    .frame(width: layout.attention.width, height: layout.attention.height)
                    .notebookHitZone()
                    .position(local(CGPoint(x: layout.attention.midX, y: layout.attention.midY), in: frame))
            }
        }
    }

    private func hiddenGlass<Content: View>(_ content: Content, box: CGRect, frame: CGRect, corner: CGFloat = OrbPanelStyle.corner) -> some View {
        let face = RoundedRectangle(cornerRadius: corner)
        return content.frame(width: box.width, height: box.height)
            .background { OrbLens(shape: face) }.clipShape(face).hiddenOrbHitFace(corner: corner)
            .position(local(CGPoint(x: box.midX, y: box.midY), in: frame))
    }

    @ViewBuilder private func hiddenControls(_ placement: OrbPlacement, frame: CGRect, ornaments: ActivityOrbGeometry.Layout) -> some View {
        let repair=navigation.activityRepairTarget != nil && surface.drawer == nil
        let drawer=surface.drawer != nil
        let launch=surface.sessionSetup && placement.otherPreviews[.transport]?.isNull == false
        let parent=repair ? ornaments.attention : drawer ? placement.capsule
            : launch ? (placement.otherPreviews[.transport] ?? .zero) : .zero
        let parentIdentity: AnyHashable? = repair ? "hidden-repair" : drawer
            ? (surface.drawer == .consent ? "hidden-consent" : "hidden-settings")
            : launch ? "hidden-session-launch" : nil
        let device=drawer && surface.drawer == .settings && pages.page == .devices ? surface.deviceRoute : nil
        let models=drawer && surface.drawer == .settings && (pages.page == .models || pages.page == .speechModel)
        let nested=drawer && (device != nil || (models && surface.modelSubmenu != nil)) && !placement.captionSources.isNull
        let child=nested ? placement.captionSources : .zero
        let childIdentity: AnyHashable? = !nested ? nil : device.map { AnyHashable("device-\($0.rawValue)") }
            ?? surface.modelSubmenu.map { submenu in
                switch submenu {
                case .captions: return AnyHashable("caption-sources")
                case .speech: return AnyHashable("speech-model")
                case .connectionHint: return AnyHashable("connection-hint")
                case .provider(let page): return AnyHashable(String(describing:page))
                }
            }
        let corner: CGFloat=repair ? 13 : OrbPanelStyle.corner
        let animate = !reduced && !surface.dragging
        let target=StickySceneTarget(menu:parent,sources:child,menuIdentity:parentIdentity,
            sourcesIdentity:childIdentity,diameter:0,corner:corner,tint:0)
        HiddenOrbControlScene(canvas:frame,parent:parent,child:child,emergence:nested ? 1 : 0,
            parentRadius:corner,parentSize:parent.size,childSize:nested ? child.size : CGSize(width:1,height:1),
            parentIdentity:parentIdentity,childIdentity:childIdentity,
            parentRevision:drawer ? AnyHashable("\(pages.page)|\(surface.modelSubmenu?.settingsChoiceTitle ?? "")") : nil,
            parentContent:AnyView(Group {
                if repair { repairMenu }
                else if drawer { panelContents }
                else if launch { sessionSetupCard }
            }),childContent:AnyView(nestedContents(devicePicker:device,settingsModels:models)),animated:animate,
            attachments:surface.attachedHint(in:placement).map { [$0.attachment] } ?? [],attachmentMotion:surface.panelHintMotion)
            .animation(animate ? StickyPreviewMotion.geometry : nil,value:target)
    }

    private func sceneContents(_ placement: OrbPlacement, frame: CGRect, size: CGSize, date: Date) -> some View {
            let hub = local(placement.visibleHub(radial: surface.wheelOpen), in: frame)
            let entries = surface.captions || surface.captionMotion.pose.retained ? visibleCaptionEntries(at: date) : []
            let attachment = linkedCaption(placement, entries: entries)
            let visual = activityVisual(at: date)
            let ornaments = activityLayout(placement, visual: visual)
            return ZStack(alignment:.topLeading) {
                if hiddenPresentation == .captions {
                    captionLayer(placement, frame: frame, entries: entries, attachment: nil)
                } else if hiddenPresentation == .controls {
                    hiddenControls(placement, frame: frame, ornaments: ornaments)
                } else {
                stickyScene(placement, frame: frame, captionAttachment: attachment, visual: visual, activityLayout: ornaments)
                OrbGlassGroup { capsule }
                    .animation(surface.dragging ? nil : motion,value:surface.drawer)
                    .animation(surface.dragging ? nil : motion,value:surface.expanded)
                    .frame(width:placement.capsule.width,height:placement.capsule.height)
                    .position(local(CGPoint(x:placement.capsule.midX,y:placement.capsule.midY),in:frame))
                captionLayer(placement, frame: frame, entries: entries, attachment: attachment)
                orbDisk(placement)
                    .position(hub)
                    .animation(reduced || surface.dragging ? nil : StickyPreviewMotion.geometry, value: surface.wheelOpen)
                activityInk(placement, frame: frame, visual: visual, layout: ornaments)
                hubControls(at: hub, placement: placement)
                    .animation(reduced || surface.dragging ? nil : StickyPreviewMotion.geometry, value: surface.wheelOpen)
                }
                if hiddenPresentation != .captions, let hint = surface.attachedHint(in:placement) {
                    OrbAttachedHintInk(motion:surface.panelHintMotion,text:hint.text,canvas:frame)
                }
                FirstLaunchCoachInk(motion:surface.firstLaunchMotion,canvas:frame)
            }.frame(width:size.width,height:size.height,alignment:.topLeading)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L10n.text("Состояние звонка"))
    }

    var body: some View {
        GeometryReader { geometry in
            let placement = surface.placement ?? surface.arrange(at:CGPoint(x:geometry.size.width-22,y:geometry.size.height-22),in:CGRect(origin:.zero,size:geometry.size))
            let frame = hiddenFrame ?? (surface.panelFrame.isEmpty ? CGRect(origin:.zero,size:geometry.size) : surface.panelFrame)
            TimelineView(.animation(minimumInterval:0.3,paused:!surface.captions)) { clock in
                sceneContents(placement, frame:frame, size:geometry.size, date:clock.date)
            }
        }.id(appLanguage).environment(\.locale, L10n.language.locale)
            .coordinateSpace(name:"notebook-window").onPreferenceChange(NotebookHitZones.self,perform:hitZones)
            .onPreferenceChange(HiddenOrbHitRegions.self,perform:hiddenHitRegions)
            .onPreferenceChange(OrbHoverZones.self,perform:roundZones)
            .preferredColorScheme(.dark)
            .studioMonochrome()
            // Size models from their data before a sector is hovered. Avoid
            // an initial oversize shell and a second measurement-driven morph.
            .onChange(of: ModelChooser.fittedHeight(vm), initial: true) { _, height in
                if surface.modelListHeight != height { surface.modelListHeight = height }
            }
            .onChange(of: vm.openingSource) { previous, current in
                if let previous, current == nil && vm.source?.bundle == previous &&
                    vm.sourceLaunchError == nil && surface.drawer == .source {
                    surface.sourceListOpen = false
                }
            }
            .onChange(of: activity.attention) { _, attention in
                if attention == .none { navigation.activityRepairTarget = nil }
                else if navigation.activityRepairTarget != nil { navigation.activityRepairTarget = attention.target }
            }
            .onChange(of: vm.active) { _, active in
                if !active { recordingConfirmation.pending = nil }
                else { surface.closeSessionSetup() }
            }
            .onChange(of: vm.source) { _, source in
                if let pending = recordingConfirmation.pending, source != pending {
                    recordingConfirmation.pending = nil
                }
            }
            .onChange(of: surface.pinned) { _, pinned in
                if pinned != .transport { recordingConfirmation.pending = nil }
            }
    }

}

/// The original attached drawer, shared by the app and isolated native probes.
@MainActor enum AttachedSettings {
    static func openProblem(_ attention: ActivityState.Attention,
                            navigation: StudioInterfaceState, pages: PreferencesNavigation, surface: OrbSurface) {
        guard let target = attention.target else { return }
        let section: StudioSection
        switch target {
        case .callMicrophone, .ownMonitorOutput: section = .routes
        case .incomingSource: section = .source
        case .incomingTranslation, .ownTranslation: section = .models
        }
        open(section, navigation: navigation, pages: pages, surface: surface)
        if target == .incomingTranslation || target == .ownTranslation {
            pages.open(.directions)
            surface.prepareSettingsPage(pages.page)
        }
        if let route = target == .callMicrophone ? DeviceRoute.call : target == .ownMonitorOutput ? .listening : nil {
            surface.deviceRoute = route
        }
        pages.problem = attention
    }

    static func open(_ section: StudioSection, reviewID: UUID? = nil,
                     navigation: StudioInterfaceState, pages: PreferencesNavigation, surface: OrbSurface) {
        surface.deviceRoute = nil
        navigation.open(section, reviewID: reviewID)
        pages.applyRequest(section: navigation.section, request: navigation.request, reviewID: navigation.reviewID)
        surface.prepareSettingsPage(pages.page)
        surface.showSettings()
        if section == .keys { surface.modelSubmenu = nil }
    }
}

@MainActor
final class StudioApplication: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let vm: Interpreter
    private let defaults: UserDefaults
    private let presentationFixture: Bool
    private let widgetPages = PreferencesNavigation()
    private var keyboardControls = false
    private let navigation = StudioInterfaceState()
    private var remote: PassivePanel?
    private let surface: OrbSurface
    private var shrinkTask: Task<Void,Never>?
    private var ringOpeningPointer: CGPoint?
    private var orbCenter: CGPoint?
    private var layoutInputs: OrbLayoutInputs?
    private var statusItem: NSStatusItem?
    private var menuLanguage = AppLanguage.stored()
    private let shortcuts: ShortcutConfiguration
    private let commandHold = CommandHoldMonitor()
    private var observers = Set<AnyCancellable>()
    private var hudBridge: SystemHUDSessionBridge?
    private var layoutScheduled = false
    private var expanded: Bool { surface.expanded }
    private var roundControlZones: [OrbControl:CGRect] = [:]
    private var interactiveZones: [CGRect] = []
    private var pointerObserver: Timer?
    private var dragBoardVersion = NSPasteboard(name: .drag).changeCount
    private var mediaDragStart: TimeInterval?
    private var nativeMediaDrag = false
    private var trackingMousePress = false
    private var dropReleaseDeadline: TimeInterval?
    private var fileDragActive: Bool { nativeMediaDrag || mediaDragStart != nil || dropReleaseDeadline != nil }
    private var pointerMoveMonitor: Any?
    private let compactEdgeInput = CompactEdgeInputSurface()
    private var volumeScroll = OrbVolumeScroll()
    private var lastSignal = Date.distantPast
    private var lastOrbActivity = ActivityState()
    private var lastOrbRepairMenu = false
    private var lastOrbHeld = false
    private var lastOrbDictating = false
    private var holdFeedback: String?
    private let compactSize = OrbPanelLayout.compact
    private var captionSnap: Task<Void, Never>?
    private let captionPositionKey = "studio.captions.floatingHeader"
    private let captionAttachmentKey = "studio.captions.orbAttachment"
    private var dragOrigin: CGPoint?
    private var lastDrag: CGPoint?
    private var dockTravel: Task<Void,Never>?
    private var dockSpring: OrbJellySpring?
    private var dockCompletion: (() -> Void)?
    private var applyingDockTravel = false
    private var edgeSettle: Task<Void, Never>?
    private var draggingFromEdge: OrbEdge?
    private let edgeKey = "studio.panel.attachedEdge"
    private let placementKey = "studio.panel.topRight"

    private lazy var firstLaunch = FirstLaunchFlow(defaults:defaults,adapter:.init(
        center:{ [weak self] in self?.orbCenter ?? .zero },
        activate:{ [weak self] center in self?.revealFirstLaunchOrb(at:center) },
        snapshot:{ [weak self] step in self?.firstLaunchSnapshot(step) ?? FirstLaunchSnapshot(screen:.zero) },
        prepare:{ [weak self] step in self?.prepareFirstLaunchStep(step) },
        dock:{ [weak self] edge, completion in self?.firstLaunchDock(edge, completion:completion) },
        window:{ [weak self] in self?.remote },
        present:{ [weak self] coach in
            guard let self, self.surface.firstLaunchCoach != coach ||
                (coach != nil && (!self.surface.firstLaunchMotion.retained ||
                    self.surface.firstLaunchMotion.requestedDragging != self.surface.dragging)) else { return }
            if self.surface.firstLaunchCoach != coach { self.surface.firstLaunchCoach=coach }
            let bounds = (self.orbCenter.flatMap(self.screenForHub) ?? self.remote?.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            self.surface.firstLaunchMotion.retarget(coach,screen:bounds,dragging:self.surface.dragging,root:self.firstLaunchRootContact())
            self.layoutRemote(force:true)
        },
        highlight:{ [weak self] step in
            guard let self, self.surface.firstLaunchTarget != step else { return }
            self.surface.firstLaunchTarget=step
        },pulse:{ [weak self] in self?.surface.firstLaunchMotion.press() },
        withdraw:{ [weak self] completion in
            guard let self else { completion(); return }
            self.surface.firstLaunchMotion.withdraw(completion)
        },conceal:{ [weak self] next in
            guard let self else { return false }
            self.surface.firstLaunchCoach=nil
            // Moving between pages of the same drawer must not close the
            // drawer that has just opened underneath the previous card.
            let keepSettings = [.modelCenter,.modelConnections,.models].contains(next) && self.surface.drawer == .settings
            let sameWheel = [.settings,.languages,.voice,.captions,.dictation].contains(next) && self.surface.drawer == nil && self.surface.preview == nil
            if keepSettings || sameWheel { return false }
            self.surface.drawer=nil; self.surface.pinned=nil; self.surface.preview=nil
            self.layoutRemote(force:true)
            return true
        },chooseMode:{ [weak self] mode in self?.vm.configureFirstLaunchMode(mode) },
        binding:{ [weak self] action in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(ShortcutBindingRow(configuration:self.shortcuts,action:action))
        },capturing:{ [weak self] in self?.shortcuts.capturing },
        bindingEditor:{ [weak self] action in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(ShortcutCaptureEditor(configuration:self.shortcuts,action:action,onBack:{ [weak self] in
                self?.shortcuts.cancelCapture()
            }))
        },cancelCapture:{ [weak self] in
            guard let self, self.shortcuts.capturing != nil else { return false }
            self.shortcuts.cancelCapture(); return true
        },setupActive:{ [weak self] active in
            self?.vm.firstLaunchSetupActive=active
            self?.surface.firstLaunchActive=active
        },
        cancelDock:{ [weak self] in self?.cancelFirstLaunchDock() },
        reduceMotion:{ [weak self] in
            self?.surface.firstLaunchMotion.reducedMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }))

    private func firstLaunchRootContact() -> CGRect? {
        guard let placement=surface.placement else { return nil }
        let hub=placement.visibleHub(radial:surface.wheelOpen)
        guard !surface.wheelOpen, let edge=surface.edgePose else {
            let radius=surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius
            return CGRect(x:hub.x-radius,y:hub.y-radius,width:radius*2,height:radius*2)
        }
        let peek=surface.expanded || (surface.hovered == .voice && !surface.dragging)
        let soft=surface.jelly.pose(peek:peek)
        let rest=OrbEdgePose.depth(peek:soft.peek)/2
        let radius=rest+(StickyOrbGeometry.orbRadius-rest)*(1-edge.adhesion)
        let inset=edge.glyphInset(peek:soft.peek)
        return CGRect(x:hub.x+edge.side.inward*inset-radius,
                      y:hub.y+edge.lean(soft.offset)*inset/edge.reach(peek:soft.peek)-radius,
                      width:radius*2,height:radius*2)
    }

    private var hiddenControlsRequested = false
    private var hiddenOpeningSource: CGRect?
    private var fixtureCaptionPreview: [CaptionPhrase]?
    private lazy var hiddenPanels: HiddenOrbPresentation = HiddenOrbPresentation { [weak self] kind, frame in
        guard let self else { return AnyView(EmptyView()) }
        return AnyView(StudioRemote(vm: self.vm, navigation: self.navigation, shortcuts: self.shortcuts, surface: self.surface,
            toggleExpansion: {}, transport: { [weak self] in self?.transport() },
            settings: { [weak self] section in self?.openSettings(section) }, endSession: { [weak self] in self?.endSession() },
            interceptSettingsNavigation: { [weak self] in self?.interceptFirstLaunchSettings($0) ?? false },
            confirmSessionStart: { [weak self] in self?.confirmManualSessionStart() },
            hitZones: { [weak self] zones in
                // Only captions use legacy tile/glyph rectangles. Controls
                // publish their outer painted faces, never inner setup zones.
                guard kind == .captions else { return }
                self?.hiddenPanels.setHitRegions(zones.map { HiddenOrbHitRegion(rect: $0, corner: CaptionStackLayout.cornerRadius) }, for: kind)
            },
            hiddenHitRegions: { [weak self] regions in
                guard kind == .controls else { return }
                self?.hiddenPanels.setHitRegions(regions, for: kind)
            },
            moveCaptions: { [weak self] delta, finished in self?.moveHiddenCaptions(by: delta, finished: finished) },
            pages: self.widgetPages, captionPreview: self.presentationFixture ? self.fixtureCaptionPreview : nil,
            hiddenPresentation: kind, hiddenFrame: frame))
    }

    init(vm: Interpreter? = nil, defaults: UserDefaults = .standard, presentationFixture: Bool = false,
         shortcutBackend: ShortcutRegistrationBackend? = nil) {
        self.vm = vm ?? Interpreter(defaults: defaults); self.defaults = defaults; self.presentationFixture = presentationFixture
        surface = OrbSurface(defaults: defaults)
        if let shortcutBackend {
            precondition(presentationFixture, "An isolated shortcut backend belongs only to presentation fixtures")
            shortcuts = ShortcutConfiguration(defaults: defaults, backend: shortcutBackend)
        } else {
            shortcuts = ShortcutConfiguration(defaults: defaults)
        }
        super.init()
        shortcuts.executionAllowed = { [weak self] in self?.vm.firstLaunchSetupActive == false }
        // Exercise real capture/persistence without reserving the working app's
        // system shortcuts or invoking any audio action in a separate preview.
        if shortcutBackend != nil { shortcuts.install { _ in } }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Resolve migration before initialization can save ordinary preferences.
        _ = firstLaunch.progress
        restoreCaptionPosition()
        installMenus()
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.menuLanguage != AppLanguage.stored() else { return }
                self.menuLanguage = AppLanguage.stored()
                self.installMainMenu()
                SystemHUD.shared.refreshLanguage()
                self.hiddenPanels.refreshLanguage()
                self.firstLaunch.requestUpdate()
                self.statusItem?.button?.toolTip = L10n.text(self.vm.active ? "Metaxy · сеанс включён" : "Metaxy · сеанс остановлен")
            }.store(in: &observers)
        vm.initialize()
        commandHold.install(enabled: { [weak self] in self?.shortcuts.capturing == nil && self?.vm.active == true && self?.vm.firstLaunchSetupActive == false }, tap: { [weak self] in
            guard let self, !self.vm.firstLaunchSetupActive, self.vm.callTranslationGestureAvailable else { return }
            WheelAction.ownVoice.perform(on: self.vm, settings: {})
        }, begin: { [weak self] in
            guard let self else { return }
            guard !self.vm.firstLaunchSetupActive else { return }
            if let feedback = self.vm.beginCommandTranslationHold() { self.navigation.modeFeedback = feedback }
        }, end: { [weak self] in self?.vm.endCommandTranslationHold() })
        installHUD()
        installPresentationObservers()

        shortcuts.install(onMonitorHold:{ [weak self] pressed in self?.vm.setMonitorDucked(pressed) },onHoldRelease: { [weak self] action, completed in
            guard let self else { return }
            switch action {
            case .outgoing:
                if let feedback = self.vm.endCallTranslationPress(completed:completed,keyboard:true) {
                    self.navigation.modeFeedback = feedback
                }
            case .incoming:
                self.navigation.modeFeedback = self.vm.endIncomingTranslationPress(completed:completed,keyboard:true)
            case .ownCaptions: self.vm.endNotebookSpeech(keyboard:true)
            case .interruptOriginal: self.vm.endNotebookInterrupt(keyboard:true)
            default: self.vm.endHeldTranslation()
            }
            if let message = self.holdFeedback, self.navigation.modeFeedback == message {
                self.navigation.modeFeedback = nil
            }
            self.holdFeedback = nil
        }) { [weak self] action in self?.handleShortcut(action) }
        surface.$sessionSetup.combineLatest(surface.$drawer)
            .sink { [weak self] setup, drawer in
                self?.vm.manualLaunchSetupOpen = setup || drawer == .consent
            }.store(in: &observers)
        vm.$sources.combineLatest(vm.$installedSources, vm.$active, vm.$autoSource)
            .sink { [weak self] running, installed, active, automatic in
                let count = CallSourcePicker.options(running: running, installed: installed, active: active, selected: nil).count
                self?.surface.fitSources(count: count, manual: !automatic)
        }.store(in: &observers)
        let workspace=NSWorkspace.shared.notificationCenter
        workspace.publisher(for:NSWorkspace.didLaunchApplicationNotification)
            .merge(with:workspace.publisher(for:NSWorkspace.didTerminateApplicationNotification))
            .receive(on:RunLoop.main)
            .sink { [weak self] _ in
                guard let vm=self?.vm,vm.openingSource == nil else{return}
                if vm.active { vm.refreshPickerSources() } else { vm.refresh(quiet:true) }
            }.store(in:&observers)
        Timer.publish(every:0.22,tolerance:0.06,on:.main,in:.common).autoconnect()
            .sink { [weak self] now in self?.updatePill(now) }.store(in:&observers)
        Timer.publish(every: 2, tolerance: 0.35, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                guard let self, self.firstLaunch.progress.completed else { return }
                self.vm.pollAutoMeeting()
            }
            .store(in: &observers)
        Timer.publish(every: 8, tolerance: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                guard let vm = self?.vm, vm.canManageCredentials else { return }
                vm.refresh(quiet: true)
            }.store(in: &observers)
        NotificationCenter.default.addObserver(self, selector: #selector(ensureVisible),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if firstLaunch.progress.completed { showRemote() }
        else { firstLaunch.start() }
    }

    private func restoreCaptionPosition() {
        if let data = defaults.data(forKey: captionAttachmentKey),
           let attachment = try? JSONDecoder().decode(CaptionDocking.Attachment.self, from: data), attachment.isValid {
            surface.captionDocking = CaptionDocking(attachment: attachment)
        }
        if let raw = defaults.string(forKey: captionPositionKey) {
            let frame = NSRectFromString(raw)
            if frame.width > 0, frame.height > 0, frame.midX.isFinite, frame.midY.isFinite {
                surface.captionDocking = CaptionDocking(floating: frame)
            }
        }
    }

    private func installHUD() {
        hudBridge = SystemHUDSessionBridge(vm: vm)
        SystemHUD.shared.onFixReadiness = { [weak self] target in
            self?.openSettings(.readiness)
            self?.widgetPages.readinessFocus = target
        }
        SystemHUD.shared.onFixAttention = { [weak self] attention in self?.openActivityRepair(attention) }
        SystemHUD.shared.onOpenTranscript = { [weak self] id in
            guard let self else { return }
            if self.vm.transcriptHQ.jobs[id] != nil { self.vm.transcriptHQ.open(id) }
            else { self.openSettings(.records) }
        }
        SystemHUD.shared.onOpenRecordingIssue = { [weak self] in self?.openSettings(.records) }
    }

    private func installPresentationObservers() {
        shortcuts.$capturing.removeDuplicates().receive(on:RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.layoutRemote()
            self.firstLaunch.requestUpdate()
        }.store(in:&observers)
        vm.$active.combineLatest(vm.$subtitlesEnabled, vm.$translationPaused,vm.$notebookSpeaking)
            .combineLatest(vm.$firstLaunchSetupActive)
            .removeDuplicates(by: { $0.0 == $1.0 && $0.1 == $1.1 })
            .sink { [weak self] state, setup in
                guard let self else { return }
                let (active, subtitles, paused, ownSpeech) = state
                // Selecting a future call mode must not lay idle captions
                // over the guide. Restore their normal presentation on Done.
                let enabled = !setup && !paused && (subtitles || ownSpeech)
                if self.surface.captions != enabled { self.surface.setCaptions(enabled) }
                self.statusItem?.button?.toolTip = L10n.text(active ? "Metaxy · сеанс включён" : "Metaxy · сеанс остановлен")
            }.store(in: &observers)
        vm.$active.removeDuplicates().sink { [weak self] active in
            self?.surface.activeSession = active
            self?.navigation.modeFeedback = nil
        }.store(in:&observers)
        vm.$postCallReviewID.compactMap { $0 }.removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] id in
                self?.handlePostCallReview(id)
            }.store(in: &observers)
        FileDropController.shared.onAccepted = { [weak self] in
            guard let self else { return }
            switch self.widgetPages.page {
            case .videoFile, .videoProcessing, .voiceFile: break
            default: return
            }
            if self.surface.hidden {
                self.hiddenControlsRequested = false
                self.layoutHiddenPanels()
            } else {
                self.surface.finishFileSelection(wasExpanded: self.fileWasExpanded)
                self.layoutRemote(force: true)
            }
            self.fileWasExpanded = false
        }
        widgetPages.$page.removeDuplicates().sink { [weak self] page in
            guard let self else { return }
            surface.deviceRoute = nil
            if page != .models && page != .speechModel { surface.modelSubmenu = nil }
            surface.prepareSettingsPage(page)
        }.store(in: &observers)
        surface.objectWillChange.sink { [weak self] in
            guard let self, !self.layoutScheduled else { return }
            self.layoutScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.layoutScheduled = false
                self.layoutRemote()
            }
        }.store(in:&observers)
        vm.objectWillChange.merge(with: navigation.objectWillChange).sink { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.layoutRemote()
                let next = self.vm.activityState
                let menu = self.navigation.activityRepairTarget != nil
                guard next != self.lastOrbActivity || menu != self.lastOrbRepairMenu || self.vm.callTranslationHeld != self.lastOrbHeld || self.vm.dictation.state.isActive != self.lastOrbDictating else { return }
                self.lastOrbActivity = next; self.lastOrbRepairMenu = menu; self.lastOrbHeld = self.vm.callTranslationHeld
                self.lastOrbDictating = self.vm.dictation.state.isActive
                self.layoutRemote(force: true)
            }
        }.store(in: &observers)
        vm.$meetingPromptBundle.removeDuplicates()
            .sink { [weak self] bundle in
                guard let self, let bundle, !bundle.isEmpty else { return }
                self.handleMeetingPrompt(bundle)
            }.store(in: &observers)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !firstLaunch.progress.completed { firstLaunch.start() }
        else { showSettings() }
        return true
    }

    private var quitting = false

    private func deactivateForTermination() {
        firstLaunch.close(); surface.captionMotion.finish(); surface.panelHintMotion.finish()
        captionSnap?.cancel()
        compactEdgeInput.finishAndHide()
        pointerObserver?.invalidate()
        if let pointerMoveMonitor { NSEvent.removeMonitor(pointerMoveMonitor) }
        pointerMoveMonitor = nil
        observers.removeAll()
        hudBridge = nil; SystemHUD.shared.close()
        remote?.orderOut(nil)
        hiddenPanels.close()
        commandHold.stop()
        shortcuts.stop()
        if vm.testingMic { vm.cancelMicrophoneTest() }
        if vm.active || vm.checking { vm.stop(cause:.appQuit) } else { vm.persistPreferences() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        deactivateForTermination()
        Task { @MainActor in
            await vm.waitForShutdownWrites()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !quitting {
            deactivateForTermination()
            vm.flushShutdownWritesSynchronously()
        }
    }

    private func handleShortcut(_ action:ShortcutAction){
        guard !vm.firstLaunchSetupActive, !firstLaunch.birthVisible else { return }
        commandHold.interruptKeyboardInput()
        switch action {
        case .transport:transport()
        case .reloadTranslation:reloadTranslation()
        case .outgoing:
            navigation.modeFeedback = vm.beginCallTranslationPress(keyboard:true)
        case .dictation:vm.toggleDictation()
        case .ownMonitor:vm.toggleOwnMonitor()
        case .ownVolumeUp: OwnVolumeAction.step(1, vm: vm)
        case .ownVolumeDown: OwnVolumeAction.step(-1, vm: vm)
        case .interruptOriginal:vm.beginNotebookInterrupt(keyboard:true)
        case .ownCaptions:vm.beginNotebookSpeech(keyboard:true)
        case .holdTranslation:
            vm.beginLocalVoiceFeedback(.legacyHold)
            holdFeedback = vm.beginHeldTranslation()
            navigation.modeFeedback = holdFeedback
        case .incoming: navigation.modeFeedback = vm.beginIncomingTranslationPress(keyboard:true)
        case .captions:if vm.active{toggleCaptions()}
        }
    }
    private func menuShortcut(_ action:ShortcutAction)->String{
        if shortcuts.isAvailable(action),let display=shortcuts.display(action){return "   "+display}
        return ""
    }
    @objc private func toggleIncomingVoice(){
        guard !vm.firstLaunchSetupActive else { return }
        navigation.modeFeedback = vm.toggleIncomingMode(.voice, fromShortcut:true) ? nil : vm.notice
    }
    @objc private func openShortcutSettings(){openSettings(.shortcuts)}

    @objc private func reloadTranslation() {
        guard !vm.firstLaunchSetupActive else { return }
        vm.reloadTranslation()
        navigation.modeFeedback = vm.notice
    }

    @objc private func interruptWithOriginal() {
        guard !vm.firstLaunchSetupActive else { return }
        if vm.originalCutAction == .skipOriginal && !vm.notebookInterrupting { vm.interruptWithOriginal() }
        else { vm.toggleNotebookInterrupt() }
        navigation.modeFeedback=nil
    }

    @objc private func toggleOutgoingTranslation() {
        guard !vm.firstLaunchSetupActive else { return }
        vm.toggleNotebookTranslation()
        navigation.modeFeedback = nil
    }

    private func menuItem(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: L10n.text(title), action: action, keyEquivalent: key)
        item.target = target
        return item
    }

    private func installMainMenu() {
        let bar = NSMenu()
        let appMenu = NSMenu()
        let appEntry = NSMenuItem()
        bar.addItem(appEntry)
        appEntry.submenu = appMenu
        appMenu.addItem(menuItem("Настройки Metaxy…", #selector(showSettings), key: ",", target: self))
        appMenu.addItem(menuItem("Знакомство с Metaxy…", #selector(showFirstLaunch), target:self))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem("Завершить Metaxy", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
        let editEntry = NSMenuItem()
        bar.addItem(editEntry)
        let edit = NSMenu(title: L10n.text("Правка"))
        editEntry.submenu = edit
        for (title, selector, key) in [("Отменить правку", "undo:", "z"), ("Вырезать", "cut:", "x"), ("Скопировать", "copy:", "c"), ("Вставить", "paste:", "v"), ("Выделить всё", "selectAll:", "a")] {
            edit.addItem(menuItem(title, NSSelectorFromString(selector), key: key))
        }
        let windowEntry = NSMenuItem()
        bar.addItem(windowEntry)
        let windows = NSMenu(title: L10n.text("Окно"))
        windowEntry.submenu = windows
        windows.addItem(menuItem("Закрыть окно", #selector(NSWindow.performClose(_:)), key: "w"))
        windows.addItem(menuItem("Свернуть", #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }

    private func installMenus() {
        installMainMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = OrbitMark.menuBarImage(description: L10n.text("Переводчик Metaxy"))
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if vm.firstLaunchSetupActive {
            menu.addItem(menuItem("Продолжить знакомство", #selector(showFirstLaunch), target:self))
            menu.addItem(.separator())
            menu.addItem(menuItem("Завершить Metaxy", #selector(NSApplication.terminate(_:)), key:"q", target:NSApp))
            return
        }
        let transportTitle = vm.active ? (vm.translationPaused ? "Продолжить перевод" : "Пауза перевода") : "Начать сеанс…"
        let transportItem = menuItem(transportTitle + menuShortcut(.transport), #selector(transport), target: self)
        transportItem.isEnabled = vm.active || !vm.diagnosticActivityInProgress
        menu.addItem(transportItem)
        let reload = menuItem("Переподключить перевод" + menuShortcut(.reloadTranslation), #selector(reloadTranslation), target: self)
        reload.isEnabled = vm.canReloadTranslation
        reload.toolTip = L10n.text("Заново подключить потоки с текущими настройками, сохранив сеанс и запись")
        menu.addItem(reload)
        let outgoingTitle=vm.outgoingMode == .translation ? "Мой живой голос" : "Перевести мой голос"
        let outgoingItem=menuItem(outgoingTitle+menuShortcut(.outgoing),#selector(toggleOutgoingTranslation),target:self)
        outgoingItem.isEnabled=vm.canToggleOutgoingTranslation && !vm.finishingTranslatedTurn
        menu.addItem(outgoingItem)
        let cutTitle = vm.notebookInterrupting ? "Вернуть перевод" : vm.originalCutAction == .skipOriginal ? "Пропустить очередь моего голоса" : "Перебить своим голосом"
        let interrupt = menuItem(cutTitle, #selector(interruptWithOriginal), target: self)
        interrupt.isEnabled = vm.canInterruptWithOriginal || vm.notebookInterrupting
        menu.addItem(interrupt)
        let incomingItem=menuItem("Переключить входящий голос"+menuShortcut(.incoming),#selector(toggleIncomingVoice),target:self)
        incomingItem.isEnabled=vm.active && !vm.translationPaused && vm.listeningMode != .muted && !vm.switchingModels
        menu.addItem(incomingItem)
        menu.addItem(menuItem("Горячие клавиши…",#selector(openShortcutSettings),target:self))
        if vm.active {
            menu.addItem(menuItem(vm.duplex ? "Завершить сеанс и отключить виртуальный микрофон" : "Завершить сеанс", #selector(endSession), target: self))
        }
        let hidden = menuItem("Шар скрыт", #selector(toggleRemote), target: self)
        hidden.state = surface.hidden ? .on : .off
        menu.addItem(hidden)
        let presetItem = NSMenuItem(title: L10n.text("Быстрый режим"), action: nil, keyEquivalent: "")
        let presetMenu = NSMenu()
        presetMenu.autoenablesItems = false
        for preset in StudioPreset.allCases {
            let item = menuItem(preset.title, #selector(applyMenuPreset(_:)), target: self)
            item.representedObject = preset.rawValue
            item.state = vm.currentPreset == preset ? .on : .off
            item.isEnabled = !vm.translationPaused && !vm.diagnosticActivityInProgress
            presetMenu.addItem(item)
        }
        presetItem.submenu = presetMenu
        menu.addItem(presetItem)
        let subtitles = menuItem("Субтитры во время сеанса"+menuShortcut(.captions), #selector(toggleCaptions), target: self)
        subtitles.state = QuickIncomingMode.captions.isSelected(mode:vm.listeningMode, subtitles:vm.subtitlesEnabled) ? .on : .off
        subtitles.isEnabled = vm.active && !vm.translationPaused && !vm.switchingModels && vm.listeningMode != .muted
        menu.addItem(subtitles)
        let transparency = menuItem("Учитывать системную прозрачность виджета", #selector(toggleWidgetTransparency), target: self)
        transparency.state = followsSystemTransparency ? .on : .off
        menu.addItem(transparency)
        menu.addItem(menuItem("Управление с клавиатуры", #selector(openKeyboardControls), target:self))
        menu.addItem(menuItem("Настройки…", #selector(showStatusSettings), key: ",", target: self))
        menu.addItem(menuItem("Знакомство с Metaxy…", #selector(showFirstLaunch), target:self))
        menu.addItem(.separator())
        menu.addItem(menuItem("Завершить Metaxy", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
    }

    private var followsSystemTransparency: Bool {
        defaults.object(forKey: WidgetReduceTransparency.preferenceKey) as? Bool ?? true
    }

    @objc private func toggleWidgetTransparency() {
        guard !vm.firstLaunchSetupActive else { return }
        defaults.set(!followsSystemTransparency, forKey: WidgetReduceTransparency.preferenceKey)
    }

    @objc private func applyMenuPreset(_ sender: NSMenuItem) {
        guard !vm.firstLaunchSetupActive else { return }
        guard let raw = sender.representedObject as? String, let preset = StudioPreset(rawValue: raw) else { return }
        vm.applyPreset(preset)
        navigation.modeFeedback = vm.currentPreset == preset ? nil : vm.notice
        if vm.currentPreset != preset {
            showRemote()
            if !surface.hidden && !expanded { toggleExpansion() }
        }
    }

    @objc private func transport() {
        guard !vm.firstLaunchSetupActive, !firstLaunch.birthVisible else { return }
        if vm.active { vm.togglePauseTranslation(); return }
        showRemote()
        if surface.hidden { hiddenControlsRequested = true }
        surface.beginSessionSetup()
        layoutRemote(force: true)
    }

    private func confirmManualSessionStart() {
        guard !vm.firstLaunchSetupActive else { return }
        guard surface.sessionSetup, !vm.active, vm.openingSource == nil,
              !vm.diagnosticActivityInProgress else { return }
        vm.refresh()
        if vm.canStart { vm.start(); return }
        if !vm.readyBeforeConsent, !vm.keysLoading {
            vm.reportStartIssue(vm.firstStartBlocker?.id ?? .application)
            openSettings(.readiness)
            widgetPages.readinessFocus = vm.startIssue?.target
            return
        }
        if vm.readyBeforeConsent && !vm.callConsentGranted {
            surface.showSessionConsent()
        }
    }

    @objc private func endSession() { guard !vm.firstLaunchSetupActive else { return }; if vm.active { vm.stop() } }

    @objc private func toggleCaptions() { guard !vm.firstLaunchSetupActive else { return }; navigation.modeFeedback = vm.toggleIncomingMode(.captions, fromShortcut:true) ? nil : vm.notice }

    @objc private func toggleRemote() {
        setOrbHidden(!surface.hidden, feedback: true)
    }

    private func setOrbHidden(_ hidden: Bool, feedback: Bool = false) {
        guard !vm.firstLaunchSetupActive else { return }
        surface.setHidden(hidden)
        hiddenControlsRequested = false
        navigation.activityRepairTarget = nil
        if hidden { hideRemote(); layoutRemote(force: true) }
        else { hiddenPanels.hideAll(); showRemote() }
        if feedback {
            SystemHUD.shared.show(.init(kind: .confirmation, title: hidden ? "Шар скрыт" : "Шар показан",
                subtitle: hidden ? "Звук и субтитры работают как обычно" : "", symbol: hidden ? "circle.dotted" : "circle.fill"))
        }
    }

    @objc private func openKeyboardControls() {
        guard !vm.firstLaunchSetupActive else { return }
        if surface.hidden { openSettings(.shortcuts); return }
        showRemote()
        keyboardControls = true
        surface.expanded = true
        layoutRemote(force:true)
        remote?.makeKeyAndOrderFront(nil)
        remote?.selectNextKeyView(nil)
    }

    private func closeOneLevel() {
        if shortcuts.capturing != nil { shortcuts.cancelCapture() }
        else if vm.firstLaunchSetupActive { firstLaunch.pause() }
        else if surface.editingOrder { surface.cancelLayoutEdit() }
        else if surface.deviceRoute != nil { surface.deviceRoute = nil }
        else if surface.modelSubmenu != nil { surface.modelSubmenu = nil }
        else if surface.drawer == .settings && widgetPages.canGoBack { widgetPages.back() }
        else if surface.drawer != nil { surface.back() }
        else if surface.editingLanguages { surface.closeLanguageChoice() }
        else if surface.sessionSetup { surface.closeSessionSetup() }
        else if let pinned = surface.pinned { surface.pin(pinned) }
        else if surface.history { surface.history = false }
        else if surface.expanded { surface.dismissRing() }
        else { keyboardControls = false; layoutRemote(force:true) }
    }

    @objc private func showSettings() {
        if firstLaunch.birthVisible { firstLaunch.birth?.makeKeyAndOrderFront(nil); return }
        guard !vm.firstLaunchSetupActive else { return }
        hiddenOpeningSource=nil
        openSettings(.home)
    }

    @objc private func showStatusSettings() {
        if firstLaunch.birthVisible { firstLaunch.birth?.makeKeyAndOrderFront(nil); return }
        guard !vm.firstLaunchSetupActive else { return }
        let fromVisibleMenu = NSApp.currentEvent.map { [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].contains($0.type) } ?? false
        if surface.hidden, fromVisibleMenu, let button=statusItem?.button, let window=button.window, window.isVisible {
            hiddenOpeningSource=window.convertToScreen(button.convert(button.bounds,to:nil))
        } else {
            hiddenOpeningSource=nil
        }
        openSettings(.home)
    }

    @objc private func showFirstLaunch() {
        guard !vm.active, !vm.checking, vm.openingSource == nil, !vm.dictation.state.isBusy, !vm.dictation.state.isActive else { return }
        if firstLaunch.birthVisible { firstLaunch.birth?.makeKeyAndOrderFront(nil); return }
        firstLaunch.close()
        firstLaunch.start(replay:firstLaunch.progress.completed)
    }

    private func revealFirstLaunchOrb(at center: CGPoint) {
        surface.setHidden(false); surface.edgePose=nil; surface.expanded=false; surface.drawer=nil
        orbCenter=center
        defaults.set(NSStringFromPoint(CGPoint(x:center.x+22,y:center.y+22)),forKey:placementKey)
        defaults.removeObject(forKey:edgeKey)
        showRemote(); layoutRemote(force:true)
    }

    private func prepareFirstLaunchStep(_ step: FirstLaunchStep) {
        surface.setHidden(false)
        showRemote()
        switch step {
        case .orb: surface.drawer=nil; surface.expanded=false
        case .settings, .languages, .voice, .captions, .dictation:
            surface.drawer=nil; surface.pinned=nil; surface.preview=nil; surface.expanded=true
        case .modelCenter: openSettings(.home, guided:true)
        case .modelConnections: openSettings(.models, guided:true)
        case .models: openSettings(.keys, guided:true)
        case .dock:
            surface.drawer=nil; surface.expanded=false; surface.pinned=nil; surface.preview=nil
        }
        layoutRemote(force:true)
    }

    private func firstLaunchSnapshot(_ step: FirstLaunchStep) -> FirstLaunchSnapshot {
        let center=surface.placement?.visibleHub(radial:surface.wheelOpen) ?? orbCenter ?? .zero
        let screen=(screenForHub(center) ?? NSScreen.main)?.visibleFrame ?? .zero
        var target: CGRect?
        if remote?.isVisible == true, !surface.hidden, let placement=surface.placement {
            switch step {
            case .orb, .dock:
                target=surface.wheelOpen ? placement.ringFrame : CGRect(x:center.x-22,y:center.y-22,width:44,height:44)
            case .settings: if surface.wheelOpen { target=placement.faces[.settings]?.boundingRect }
            case .modelCenter:
                if surface.drawer == .settings && widgetPages.page == .home { target=FirstLaunchAnchorView.frame("settings.models",in:remote) }
            case .modelConnections:
                if surface.drawer == .settings && widgetPages.page == .models { target=FirstLaunchAnchorView.frame("models.connections",in:remote) }
            case .models: if surface.drawer == .settings && widgetPages.page == .modelConnections { target=placement.capsule }
            case .languages:
                if surface.callLanguagePickerOpen { target=placement.otherPreviews[.language] }
                else if surface.wheelOpen { target=placement.faces[.language]?.boundingRect }
            case .voice, .captions, .dictation:
                if surface.wheelOpen, let control=step.control { target=placement.faces[control]?.boundingRect }
            }
        }
        if target?.isEmpty == true || target?.isNull == true { target=nil }
        var avoiding=surface.wheelOpen ? [surface.placement?.ringFrame].compactMap { $0 } : []
        if step.permitsSettingsNavigation, let capsule=surface.placement?.capsule { avoiding.append(capsule) }
        return FirstLaunchSnapshot(screen:screen,target:target,avoiding:avoiding,expanded:surface.wheelOpen,
            settings:surface.drawer == .settings,devices:surface.drawer == .settings && widgetPages.page == .modelConnections,
            languages:surface.callLanguagePickerOpen,docked:surface.edgePose != nil,dragging:surface.dragging,
            configuration:vm.firstLaunchConfiguration)
    }

    private func cancelFirstLaunchDock() {
        guard dockTravel != nil else { return }
        dockTravel?.cancel(); dockTravel=nil; dockSpring=nil; dockCompletion=nil
        if applyingDockTravel { return }
        if dragOrigin != nil { dragOrigin=nil; lastDrag=nil; draggingFromEdge=nil; surface.dragging=false }
    }

    private func firstLaunchDock(_ edge: OrbEdge?, completion: @escaping () -> Void) {
        guard let center=orbCenter, let area=(screenForHub(center) ?? NSScreen.main)?.visibleFrame else { completion(); return }
        let destination=edge?.wall(in:area) ?? area.midX
        dockCompletion=completion
        if dockSpring != nil { dockSpring?.target=destination; return }
        var origin=surface.placement?.visibleHub(radial:false) ?? center
        if let pose=surface.edgePose { origin.x += pose.side.inward * pose.pull }
        dockSpring=OrbJellySpring(value:origin.x,target:destination,stiffness:80,damping:18)
        dockTravel=Task { [weak self] in
            guard let self else { return }
            var previous=ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled, var spring=self.dockSpring {
                let now=ProcessInfo.processInfo.systemUptime
                let reduced=self.surface.firstLaunchMotion.reducedMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                if reduced { spring.value=spring.target; spring.velocity=0 }
                else { spring.step(CGFloat(min(0.032,now-previous))) }
                previous=now; self.dockSpring=spring
                let finished=spring.settled(0.15)
                self.applyingDockTravel=true
                self.moveOrb(by:CGPoint(x:(finished ? spring.target : spring.value)-origin.x,y:0),finished:finished)
                self.applyingDockTravel=false
                if finished {
                    let done=self.dockCompletion
                    self.dockSpring=nil; self.dockTravel=nil; self.dockCompletion=nil
                    done?(); return
                }
                try? await Task.sleep(for:.milliseconds(8))
            }
        }
    }

    private func interceptFirstLaunchSettings(_ section: StudioSection) -> Bool {
        guard vm.firstLaunchSetupActive else { return false }
        firstLaunch.followSettings(section)
        return true
    }

    private var fileWasExpanded = false

    private func openSettings(_ section: StudioSection, reviewID: UUID? = nil, explicit: Bool = true, guided: Bool = false) {
        if !guided, interceptFirstLaunchSettings(section) { return }
        guard !surface.hidden || explicit else { return }
        if surface.hidden {
            hiddenControlsRequested = true
            navigation.activityRepairTarget = nil
        } else { showRemote() }
        AttachedSettings.open(section, reviewID: reviewID, navigation: navigation, pages: widgetPages, surface: surface)
        if !presentationFixture && !vm.active && !vm.testingMic && !vm.testingOutput && !vm.checking { vm.refresh(quiet:true) }
        layoutRemote(force: true)
    }

    private func handlePostCallReview(_ id: UUID) {
        guard !quitting, !vm.active else { return }
        openSettings(.coaching, reviewID: id, explicit: false)
    }

    private func openActivityRepair(_ attention: ActivityState.Attention) {
        guard !vm.firstLaunchSetupActive else { return }
        if surface.hidden { hiddenControlsRequested = true } else { showRemote() }
        AttachedSettings.openProblem(attention, navigation: navigation, pages: widgetPages, surface: surface)
        layoutRemote(force: true)
    }

    private func handleMeetingPrompt(_ bundle: String) {
        guard firstLaunch.progress.completed else { return }
        guard !bundle.isEmpty else { return }
        showRemote()
        if !surface.hidden && !expanded { toggleExpansion() }
    }

    private func hideRemote() {
        endMediaDrag()
        shrinkTask?.cancel(); edgeSettle?.cancel(); captionSnap?.cancel()
        compactEdgeInput.finishAndHide()
        keyboardControls = false
        remote?.makeFirstResponder(nil)
        remote?.ignoresMouseEvents = true
        remote?.orderOut(nil)
    }

    private func setup(_ panel: PassivePanel) {
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.delegate = self
    }

    private func showRemote() {
        prepareOrbPosition()
        guard !surface.hidden else { hideRemote(); layoutHiddenPanels(); return }
        hiddenPanels.hideAll()
        if remote == nil {
            let panel = PassivePanel(contentRect: NSRect(origin: .zero, size: compactSize),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            setup(panel)
            panel.title = L10n.text("Metaxy · Мини-панель")
            panel.onOrbMenu = { [weak self] in self?.showOrbMenu($0) ?? false }
            panel.onEscape = { [weak self] in self?.closeOneLevel() }
            panel.canDismiss = { [weak self] in self?.vm.firstLaunchSetupActive == false }
            panel.acceptsMouseMovedEvents = true
            panel.onPointerMove = { [weak self] in self?.updatePointerPassThrough() }
            panel.onScroll = { [weak self] in self?.scrollOwnVolume($0) ?? false }
            surface.onHoverDeadline = { [weak self] in self?.updatePointerPassThrough() }
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            remote = panel
            compactEdgeInput.onActivate = { [weak self] in self?.toggleExpansion() }
            compactEdgeInput.onMove = { [weak self] delta, finished in self?.moveOrb(by: delta, finished: finished) }
            compactEdgeInput.onContextMenu = { [weak self] event, view in
                _ = self?.showOrbMenu(event, in: view)
            }
            compactEdgeInput.onPointerMove = { [weak self] in self?.updatePointerPassThrough() }
            compactEdgeInput.onScroll = { [weak self] in _ = self?.scrollOwnVolume($0) }
            compactEdgeInput.onCaptureEnded = { [weak self] in
                guard let self else { return }
                self.layoutRemote(force: true)
                self.updatePointerPassThrough()
            }
            let host = OrbGroupDragHost(rootView: StudioRemote(vm:vm,navigation:navigation,shortcuts:shortcuts,surface:surface,
                toggleExpansion:{ [weak self] in self?.toggleExpansion() },transport:{ [weak self] in self?.transport() },
                settings:{ [weak self] section in self?.openSettings(section) },endSession:{ [weak self] in self?.endSession() },
                interceptSettingsNavigation: { [weak self] in self?.interceptFirstLaunchSettings($0) ?? false },
                confirmSessionStart: { [weak self] in self?.confirmManualSessionStart() },
                hitZones:{ [weak self] zones in
                    self?.interactiveZones=zones
                    DispatchQueue.main.async { [weak self] in self?.updatePointerPassThrough() }
                }, roundZones:{ [weak self] zones in self?.roundControlZones=zones }, moveOrb:{ [weak self] center,finished in self?.moveOrb(by:center,finished:finished) },
                moveCaptions: { [weak self] delta, finished in self?.moveCaptions(by: delta, finished: finished) }, pages:widgetPages))
            host.sizingOptions=[]
            host.canStartGroupDrag = { [weak self] screen in
                guard let self, let panel = self.remote, let placement = self.surface.placement,
                      !self.surface.editingOrder, !self.vm.firstLaunchSetupActive else { return false }
                // Captions own their drag, including while still attached.
                // Other free panel space continues to move the whole group.
                if self.surface.captions, !placement.captionDock.isNull {
                    let header = self.surface.captionDocking.header(dock: placement.captionDock, in: placement.captionScreen)
                    let occupied = CaptionDocking.occupiedFrame(in: header,
                        visibleCount: self.visibleCaptionCount(), history: self.surface.history)
                    if occupied.contains(screen) { return false }
                }
                // Sector icons can be grabbed just like panel buttons. The
                // centre retains its own native drag and click handling.
                if self.surface.wheelOpen, placement.control(at: screen) != nil { return true }
                if placement.ringFrame.contains(screen) { return false }
                let point = CGPoint(x: screen.x - panel.frame.minX, y: panel.frame.maxY - screen.y)
                return self.interactiveZones.contains { $0.contains(point) }
            }
            host.moveGroup = { [weak self] delta, finished in self?.moveOrb(by: delta, finished: finished) }
            host.fileDragActive = { [weak self] in self?.fileDragActive == true }
            host.acceptsDropAt = { [weak self] point in
                self?.mediaTarget(at: point)?.accepts == true
            }
            host.dropFiles = { [weak self] files in
                guard let self else { return false }
                guard FileDropController.shared.prepare(files, hq: self.vm.transcriptHQ) else { return false }
                self.fileWasExpanded = self.surface.expanded
                self.endMediaDrag()
                // The mode choice is a settings page on the same glass as every other panel.
                let file = FileDropController.shared.file
                let delay = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.0 : 0.18
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.surface.hidden, FileDropController.shared.file == file else { return }
                    self.openSettings(FileDropController.shared.kind == .video ? .videoFile : .voiceFile)
                }
                return true
            }
            host.dropHover = { [weak self] location, accepted in self?.fileDragHover(location, accepted: accepted) }
            compactEdgeInput.dropTarget = host
            panel.contentView=host
            surface.jelly.attach(to: host)
            surface.firstLaunchMotion.attach(to:host)
            surface.captionMotion.attach(to:host)
            surface.panelHintMotion.reduceMotion = { [weak self] in
                self?.surface.firstLaunchMotion.reducedMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            }
            surface.panelHintMotion.onRest = { [weak self] in
                guard let self else { return }
                self.surface.settlePanelHint()
                self.layoutRemote(force:true)
            }
            surface.captionMotion.reduceMotion = { [weak self] in
                self?.surface.firstLaunchMotion.reducedMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            }
            surface.captionMotion.onRest = { [weak self] in
                guard let self else { return }
                if !self.surface.captions { self.surface.history=false; self.surface.captionDocking.settle(nil) }
                self.layoutRemote(force:true)
            }
            surface.firstLaunchMotion.onEnvelopeChange = { [weak self] in self?.layoutRemote(force:true) }
            var lastAttachmentOffset = CGVector.zero
            surface.jelly.onFrame = { [weak self] finished in
                guard let self else { return }
                let offset = self.surface.jelly.pose.attachmentOffset
                if finished || offset != lastAttachmentOffset {
                    lastAttachmentOffset = offset
                    self.layoutRemote(force: true)
                } else { self.synchronizeCompactEdgeInput() }
            }
            layoutRemote(force:true)
            // The panel stops receiving local moves while it passes through
            // the cursor. Observe those moves directly, rather than waiting
            // for the next polling tick before arming the very first click.
            // Mouse-only NSEvent monitors do not require keyboard event access.
            pointerMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePointerPassThrough() }
            }
            // Polling is a fallback and also releases a hover after its grace
            // interval when the pointer stops moving outside any control.
            let interval: TimeInterval = pointerMoveMonitor == nil ? 1/45 : 1/20
            let timer = Timer(timeInterval:interval,repeats:true) { [weak self] _ in MainActor.assumeIsolated { self?.updatePointerPassThrough() } }
            pointerObserver=timer; RunLoop.main.add(timer,forMode:.common)
        }
        remote?.orderFrontRegardless()
        updatePointerPassThrough()
    }

    private func prepareOrbPosition() {
        guard orbCenter == nil else { return }
        let saved = defaults.string(forKey:placementKey).map(NSPointFromString)
            .map { CGPoint(x:$0.x-22,y:$0.y-22) }
        let screen = saved.flatMap { screenForHub($0) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? .zero
        orbCenter = RadialMenuLayout.clampHub(saved ?? CGPoint(x:area.maxX-40,y:area.maxY-36),to:area)
        if let raw = defaults.string(forKey:edgeKey), let edge = OrbEdge(rawValue:raw), let center = orbCenter {
            surface.edgePose = OrbEdgePose(side:edge)
            orbCenter = RadialMenuLayout.clamp(CGPoint(x:edge.wall(in:area), y:saved?.y ?? center.y), to:area)
        }
        orient(in:area)
    }

    private func orient(in bounds:CGRect) {
        guard let center=orbCenter else { return }
        let right = bounds.maxX-center.x >= center.x-bounds.minX
        let up = bounds.maxY-center.y > center.y-bounds.minY
        if surface.extendsRight != right { surface.extendsRight=right }
        if surface.extendsUp != up { surface.extendsUp=up }
    }

    private func showOrbMenu(_ event: NSEvent) -> Bool {
        guard let host = remote?.contentView else { return false }
        return showOrbMenu(event, in: host)
    }

    private func showOrbMenu(_ event: NSEvent, in host: NSView) -> Bool {
        guard let eventWindow = event.window, let placement = surface.placement else { return false }
        let point = eventWindow.convertPoint(toScreen: event.locationInWindow)
        let peek = surface.expanded || (surface.hovered == .voice && !surface.dragging)
        let inHub = OrbHubHitRegion.clickPath(at: placement.visibleHub(radial: surface.wheelOpen), pose: surface.edgePose,
                                              radial: surface.wheelOpen, peek: peek, jelly: surface.jelly.pose(peek: peek)).contains(point)
        guard inHub || (surface.wheelOpen && placement.control(at: point) != nil) else { return false }
        guard surface.allowsFirstLaunch(.contextMenu) else { return true }
        let menu = NSMenu()
        if surface.editingOrder {
            menu.addItem(menuItem("Сохранить раскладку", #selector(confirmOrbLayout), target: self))
            menu.addItem(menuItem("Отменить изменения", #selector(cancelOrbLayout), target: self))
        } else {
            let edit = menuItem("Изменить раскладку круга", #selector(editOrbLayout), target: self)
            edit.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
            menu.addItem(edit)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: host)
        return true
    }

    @objc private func editOrbLayout() { guard !vm.firstLaunchSetupActive else { return }; surface.beginLayoutEdit() }
    @objc private func confirmOrbLayout() { guard !vm.firstLaunchSetupActive else { return }; surface.confirmLayoutEdit() }
    @objc private func cancelOrbLayout() { guard !vm.firstLaunchSetupActive else { return }; surface.cancelLayoutEdit() }

    private func toggleExpansion() {
        if vm.firstLaunchSetupActive {
            if !firstLaunch.transitioning, !firstLaunch.paused, firstLaunch.progress.step == .orb { firstLaunch.advance() }
            return
        }
        surface.toggleControls()
        // A wheel moving inward can place a sector under the original click.
        // Reveal its preview only after the user actually moves the pointer.
        ringOpeningPointer = surface.wheelOpen ? NSEvent.mouseLocation : nil
    }

    @discardableResult private func scrollOwnVolume(_ event: NSEvent) -> Bool {
        guard surface.allowsFirstLaunch(.scroll) else { return true }
        guard let remote, let placement = surface.placement else { return false }
        let peek = surface.expanded || (surface.hovered == .voice && !surface.dragging)
        let path = OrbHubHitRegion.clickPath(at: placement.visibleHub(radial: surface.wheelOpen),
            pose: surface.edgePose, radial: surface.wheelOpen, peek: peek, jelly: surface.jelly.pose(peek: peek))
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        let steps = volumeScroll.handle(event, point: point, path: path, visible: remote.isVisible, dragging: surface.dragging)
        if steps != 0 { OwnVolumeAction.step(steps, vm: vm) }
        return remote.isVisible && !surface.dragging && path.contains(point)
    }

    private func mediaTarget(at point: CGPoint) -> OrbFileTarget? {
        guard !surface.hidden, !surface.dragging, !surface.editingOrder, !vm.firstLaunchSetupActive,
              !FileDropController.shared.importing, let placement = surface.placement else { return nil }
        return OrbFileTarget(pointer: point, placement: placement, radial: surface.wheelOpen,
                             edge: surface.edgePose?.side, motion: surface.jelly.fileMotion, peek: surface.jelly.pose.peek)
    }

    private func endMediaDrag() {
        dropReleaseDeadline = nil
        nativeMediaDrag = false
        mediaDragStart = nil
        if surface.jelly.fileMotion.target != nil {
            surface.jelly.fileTarget(nil)
            surface.jelly.hover(pointer: nil, edge: surface.edgePose?.side, peek: surface.expanded)
        }
    }

    private func fileDragHover(_ location: CGPoint?, accepted: Bool) {
        nativeMediaDrag = location != nil && accepted
        if let location, accepted, let target = mediaTarget(at: location) {
            surface.jelly.fileTarget(target)
            surface.jelly.hover(pointer: nil, edge: surface.edgePose?.side, peek: true)
        }
        let rejected = !accepted && location.map { mediaTarget(at: $0)?.accepts == true } == true
        if rejected && surface.panelHintText != "Этот файл не подходит" {
            surface.setDropHint("Этот файл не подходит")
            layoutRemote()
        } else if !rejected && surface.hintOnOrb && surface.panelHintText != nil {
            surface.setDropHint(nil)
            layoutRemote()
        }
    }

    // Finder may publish file URLs before draggingEntered. Only inspect a new
    // drag pasteboard generation, never a previous drag left behind on click.
    private func trackMediaDrag() -> Bool {
        let down = NSEvent.pressedMouseButtons & 1 != 0
        guard down else {
            // Mouse-up can precede AppKit's performDragOperation. Keep the
            // destination armed until delivery, with a bounded cancellation fallback.
            if fileDragActive {
                let now = ProcessInfo.processInfo.systemUptime
                if dropReleaseDeadline == nil { dropReleaseDeadline = now + 0.12 }
                if now < (dropReleaseDeadline ?? now), mediaTarget(at: NSEvent.mouseLocation)?.accepts == true {
                    return true
                }
            }
            if trackingMousePress || fileDragActive || surface.jelly.fileMotion.target != nil {
                trackingMousePress = false
                dragBoardVersion = NSPasteboard(name: .drag).changeCount
                endMediaDrag()
            }
            return false
        }
        if dropReleaseDeadline != nil { endMediaDrag() }
        trackingMousePress = true
        guard remote?.isVisible == true, !surface.hidden, !surface.dragging else { return false }
        let board = NSPasteboard(name: .drag)
        let now = ProcessInfo.processInfo.systemUptime
        if board.changeCount != dragBoardVersion {
            dragBoardVersion = board.changeCount
            let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            mediaDragStart = urls?.contains(where: FileDropController.accepts) == true ? now : nil
        }
        let mouse = NSEvent.mouseLocation
        guard let target = mediaTarget(at: mouse), let remote else { endMediaDrag(); return false }
        let nearby = surface.placement?.ringFrame.insetBy(dx: -44, dy: -44).contains(mouse) == true
        let discover = nearby && board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        if discover || fileDragActive {
            let passThrough = !target.accepts
            if remote.ignoresMouseEvents != passThrough { remote.ignoresMouseEvents = passThrough }
        }
        guard nativeMediaDrag || mediaDragStart.map({ target.accepts || now - $0 >= 0.16 }) == true else {
            if surface.jelly.fileMotion.target != nil { endMediaDrag() }
            return false
        }
        surface.jelly.hover(pointer: nil, edge: surface.edgePose?.side, peek: true)
        surface.jelly.fileTarget(target)
        return true
    }

    private func updatePointerPassThrough() {
        compactEdgeInput.recoverLostRelease()
        if trackMediaDrag() { return }
        guard !surface.hidden, let remote,remote.isVisible,NSEvent.pressedMouseButtons == 0 else { return }
        let mouse=NSEvent.mouseLocation
        let point=CGPoint(x:mouse.x-remote.frame.minX,y:remote.frame.maxY-mouse.y)
        let placement = surface.placement
        if let origin = ringOpeningPointer, !surface.wheelOpen || hypot(origin.x - mouse.x, origin.y - mouse.y) > 2 {
            ringOpeningPointer = nil
        }
        // Sectors stay clickable while a page is open next to the wheel;
        // only hover previews are limited to the bare wheel.
        let ringSector = surface.wheelOpen && !surface.dragging ? placement?.control(at:mouse) : nil
        let sector = surface.radial ? ringSector : nil
        let gripHovered = placement.map {
            OrbHubHitRegion.hoverContains(mouse, hub: $0.visibleHub(radial: surface.wheelOpen), pose: surface.edgePose, radial: surface.wheelOpen)
        } == true
        let hovered = surface.pinned ?? sector ?? (gripHovered ? .voice : OrbControl.underPointer(point,in:roundControlZones))
        if surface.hovered != hovered { surface.hovered = hovered }
        let selection = surface.pinned ?? surface.preview
        let inMenu = selection != nil && placement.map { geometry in
            let activeFrame = selection == .source ? geometry.sourcePicker
                : selection == .models ? geometry.modelPreview : selection.flatMap { geometry.otherPreviews[$0] } ?? geometry.actions
            return activeFrame.insetBy(dx: -StickyOrbGeometry.gap - 2, dy: -StickyOrbGeometry.gap - 2).contains(mouse)
        } == true
        surface.trackPointer(inMenu:inMenu,sector:ringOpeningPointer == nil ? ringSector : nil,now:ProcessInfo.processInfo.systemUptime)
        let soft = placement.map { $0.visibleHub(radial: surface.wheelOpen) }
        surface.jelly.hover(pointer: gripHovered && !surface.wheelOpen && !surface.dragging
                                ? soft.map { CGPoint(x: mouse.x - $0.x, y: mouse.y - $0.y) } : nil,
                            edge: surface.edgePose?.side,
                            peek: surface.expanded || (surface.hovered == .voice && !surface.dragging))
        // An isolated dock never flips the large drawable window's hit
        // state based on a last-observed mouse location. Native strip windows
        // are always present at its real contour, even for the first click.
        if synchronizeCompactEdgeInput() { return }
        let peek = surface.expanded || (gripHovered && !surface.dragging)
        let gripClickable = gripHovered && placement.map {
            OrbHubHitRegion.clickPath(at: $0.visibleHub(radial: surface.wheelOpen), pose: surface.edgePose, radial: surface.wheelOpen, peek: peek,
                                      jelly: surface.jelly.pose(peek: peek)).contains(mouse)
        } == true
        let pass = ringSector == nil && !gripClickable && !interactiveZones.contains { rect in
            let radius=min(19,rect.height/2)
            return CGPath(roundedRect:rect,cornerWidth:radius,cornerHeight:radius,transform:nil).contains(point)
        }
        if remote.ignoresMouseEvents != pass { remote.ignoresMouseEvents=pass }
    }

    @discardableResult private func synchronizeCompactEdgeInput() -> Bool {
        guard let remote else { return false }
        if compactEdgeInput.isCapturing {
            remote.ignoresMouseEvents = true
            compactEdgeInput.retainCaptureOnly()
            return true
        }
        guard surface.jelly.fileMotion.target == nil, !surface.firstLaunchMotion.retained, !surface.hidden, remote.isVisible, vm.activityState.attention == .none, surface.usesCompactEdgeMask, !keyboardControls,
              !remote.acceptsTextEntry, let placement = surface.placement, let pose = surface.edgePose else {
            compactEdgeInput.hide()
            return false
        }
        let hub = placement.visibleHub(radial: false)
        let peek = surface.hovered == .voice
        let soft = surface.jelly.pose(peek: peek)
        let path = OrbHubHitRegion.clickPath(at: hub, pose: pose, radial: false, peek: peek, jelly: soft)
        let slope = soft.offset.dy / pose.reach(peek: soft.peek)
        if !remote.ignoresMouseEvents { remote.ignoresMouseEvents = true }
        compactEdgeInput.show(path: path, clipping: remote.frame.intersection(placement.captionScreen), level: remote.level,
                              moving: surface.jelly.moving, axis: { hub.y + slope * pose.side.distance($0, in: CGRect(x: hub.x, y: 0, width: 0, height: 0)) })
        return true
    }

    private func updatePill(_ now:Date) {
        if surface.captionDocking.attachment != nil { layoutRemote() }
        let live=vm.active && !vm.translationPaused
        if live && (vm.notebookSpeaking || vm.notebookInterrupting || max(vm.inStats.inputLevel,vm.outStats.inputLevel)>0.16) { lastSignal=now }
        let showsRoute = live && vm.duplex
        if surface.showsCallRoute != showsRoute { surface.showsCallRoute = showsRoute }
        let wide=live && now.timeIntervalSince(lastSignal)<1.15
        if surface.wide != wide { surface.wide=wide }
    }

    private func layoutRemote(force:Bool=false) {
        defer { firstLaunch.requestUpdate() }
        if surface.hidden { hideRemote(); layoutHiddenPanels(); return }
        hiddenPanels.hideAll()
        guard let remote,let orbCenter else { return }
        if !surface.expanded { keyboardControls = false }
        let editing = shortcuts.capturing != nil || surface.drawer == .settings || surface.editingOrder || surface.editingProvider || surface.editingLanguages || surface.callLanguagePickerOpen || keyboardControls
        if remote.acceptsTextEntry != editing {
            remote.acceptsTextEntry=editing
            if editing { remote.makeKeyAndOrderFront(nil) }
            else {
                remote.makeFirstResponder(nil)
                if remote.isKeyWindow { remote.resignKey() }
                if !vm.active { vm.persistPreferences() }
            }
        }
        let screen=screenForHub(orbCenter) ?? remote.screen ?? NSScreen.main
        guard let bounds=screen?.visibleFrame else { return }
        let inputs = OrbLayoutInputs(center:orbCenter, bounds:bounds, size:surface.size, compactSize:surface.compactSize, header:surface.headerHeight,
                                     right:surface.extendsRight, up:surface.extendsUp, radial:surface.radial, wheelOpen:surface.wheelOpen, drawer:surface.drawer, history:surface.history, controlOrder:surface.controlOrder, editingOrder:surface.editingOrder, devicePanelHeight:surface.devicePanelHeight, deviceRoute:surface.deviceRoute, modelSubmenu:surface.modelSubmenu, modelListHeight:surface.modelListHeight, otherPreviewSizes:surface.otherPreviewSizes,
                                     captionAttachment:surface.captionDocking.attachment, visibleCaptions:visibleCaptionCount(),panelHintText:surface.panelHintText)
        guard force || layoutInputs != inputs else { return }
        layoutInputs = inputs
        let placement=surface.arrange(at:orbCenter,in:bounds,visibleCaptions:inputs.visibleCaptions)
            .trailingPanels(by: surface.jelly.pose.attachmentOffset, radial: surface.wheelOpen, in: bounds)
        if surface.placement != placement { surface.placement=placement }
        if let view=remote.contentView { surface.panelHintMotion.attach(to:view) }
        synchronizePanelHintMotion(placement)
        synchronizeCaptionMotion(placement, directly:surface.dragging || surface.captionDocking.draggedHeader != nil)
        let target=captionEnvelope(placement).intersection(bounds)
        shrinkTask?.cancel()
        // One stationary compositor canvas for the entire drag, including
        // edge folding and the attachment spring. Resizing/moving the native
        // backdrop while SwiftUI moves its mask makes glass and ink present
        // different frames, especially when the display clips the right edge.
        if surface.dragging || surface.jelly.carryingPanels || surface.firstLaunchMotion.retained || firstLaunch.transitioning ||
            surface.captionMotion.pose.retained || surface.panelHintMotion.pose.retained {
            // A stationary transparent canvas keeps the glass, ink and neck in
            // one screen coordinate system during guided reconfiguration.
            setRemoteFrame(bounds); return
        }
        // Keep departing glass and the ring inside the transparent host during
        // the spring; coordinates are relative to the same physical hub.
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || (force && !surface.dragging) {
            setRemoteFrame(target); return
        }
        let envelope=remote.frame.union(target).intersection(bounds)
        setRemoteFrame(envelope)
        if !surface.dragging && !surface.wheelOpen {
            shrinkTask=Task { [weak self] in
                try? await Task.sleep(for:.milliseconds(400))
                guard !Task.isCancelled else { return }
                self?.setRemoteFrame(target)
            }
        }
    }

    private func layoutHiddenPanels() {
        guard surface.hidden else { hiddenPanels.hideAll(); return }
        prepareOrbPosition()
        guard let orbCenter, let bounds = (screenForHub(orbCenter) ?? NSScreen.main)?.visibleFrame else { return }
        orient(in: bounds)
        let placement = surface.arrange(at: orbCenter, in: bounds, visibleCaptions: visibleCaptionCount())
        if surface.placement != placement { surface.placement = placement }
        synchronizePanelHintMotion(placement)
        hiddenPanels.onCloseControls = { [weak self] in
            guard let self else { return }
            self.hiddenControlsRequested=false
            self.layoutHiddenPanels()
        }
        hiddenPanels.onControlsHidden = { [weak self] in
            guard let self, !self.hiddenControlsRequested else { return }
            self.navigation.activityRepairTarget=nil
            self.surface.drawer=nil
            self.surface.closeSessionSetup()
        }
        if surface.captions && (vm.active || vm.notebookSpeaking) {
            let header = surface.captionDocking.standaloneHeader(dock: placement.captionDock, in: bounds)
            hiddenPanels.show(.captions, frame: header)
        } else { hiddenPanels.hide(.captions) }

        guard hiddenControlsRequested else { hiddenPanels.hide(.controls); return }
        var frame = CGRect.null
        if navigation.activityRepairTarget != nil, surface.drawer == nil {
            let visual = ActivityOrbVisual(state: vm.activityState, level: 0, reduced: true, contrast: false, time: 0)
            frame = ActivityOrbGeometry.layout(hub: placement.visibleHub(radial: surface.wheelOpen),
                radius: surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius,
                screen: bounds, visual: visual, menu: true,
                avoiding: surface.captions && !placement.captionDock.isNull ? [surface.captionDocking.header(dock: placement.captionDock, in: bounds)] : []).attention
        } else if surface.drawer != nil {
            frame = placement.capsule
            let device = surface.drawer == .settings && widgetPages.page == .devices ? surface.deviceRoute : nil
            let models = surface.drawer == .settings && (widgetPages.page == .models || widgetPages.page == .speechModel)
            if (device != nil || (models && surface.modelSubmenu != nil)), !placement.captionSources.isNull {
                frame = frame.union(placement.captionSources)
            }
        } else if surface.sessionSetup, let launch = placement.otherPreviews[.transport] { frame = launch }
        if frame.isNull || frame.isEmpty {
            hiddenControlsRequested = false
            hiddenPanels.hide(.controls)
        } else {
            if let hint = surface.attachedHint(in:placement) { frame = frame.union(hint.attachment.bounds) }
            hiddenPanels.show(.controls,frame:frame.intersection(bounds),source:hiddenOpeningSource)
            hiddenPanels.attachMotion(surface.panelHintMotion,to:.controls)
            hiddenOpeningSource=nil
        }
    }

    private func moveHiddenCaptions(by delta: CGPoint, finished: Bool) {
        guard !vm.firstLaunchSetupActive else { return }
        guard surface.hidden, surface.captions, let placement = surface.placement else { return }
        let dock = surface.captionDocking.standaloneHeader(dock: placement.captionDock, in: placement.captionScreen)
        var state = surface.captionDocking
        state.move(by: delta, dock: dock, screen: placement.captionScreen)
        if finished { state.dropDetached() }
        surface.captionDocking = state
        if finished { persistCaptionPosition() }
        layoutHiddenPanels()
    }
    private func captionEnvelope(_ placement: OrbPlacement) -> CGRect {
        let visual = ActivityOrbVisual(state: vm.activityState, level: 0, reduced: true, contrast: false, time: 0, held: vm.callTranslationHeld, dictating: vm.dictation.state.isActive)
        let ornaments = ActivityOrbGeometry.layout(hub: placement.visibleHub(radial: surface.wheelOpen),
            radius: surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius, screen: placement.captionScreen,
            visual: visual, menu: navigation.activityRepairTarget != nil,
            avoiding: surface.captions && !placement.captionDock.isNull ? [surface.captionDocking.header(dock: placement.captionDock, in: placement.captionScreen)] : [])
        var result = placement.bounds.union(ornaments.envelope)
        let hub = placement.visibleHub(radial: surface.wheelOpen)
        let reach = (surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius) + 50
        result = result.union(CGRect(x: hub.x - reach, y: hub.y - reach, width: 2 * reach, height: 2 * reach))
        if let hint = surface.attachedHint(in:placement) { result = result.union(hint.attachment.bounds).insetBy(dx:-1,dy:-1) }
        if surface.firstLaunchMotion.retained { result=result.union(surface.firstLaunchMotion.envelope).insetBy(dx:-2,dy:-2) }
        if surface.captionMotion.pose.retained { result=result.union(surface.captionMotion.pose.content).union(surface.captionMotion.pose.source) }
        guard surface.captions, !placement.captionDock.isNull else { return result }
        let header = surface.captionDocking.header(dock: placement.captionDock, in: placement.captionScreen)
        result = result.union(header)
        return result
    }

    private func visibleCaptionCount() -> Int {
        if surface.history, let layoutInputs { return layoutInputs.visibleCaptions }
        guard !vm.notebookSpeaking, fixtureCaptionPreview != nil ||
            (vm.active && !vm.translationPaused && vm.inPhase != .failed && vm.silentIncomingHint == nil) else { return 0 }
        let phrases = fixtureCaptionPreview ?? vm.liveCaptions.recent(includeOutgoing: vm.duplex && vm.outgoingMode == .translation && !vm.outgoingFallbackActive)
        return LiveCaptionPhrases.visible(phrases, at: Date()).count
    }

    private func persistCaptionPosition() {
        defaults.set(surface.captionDocking.floating.map(NSStringFromRect), forKey: captionPositionKey)
        defaults.set(surface.captionDocking.attachment.flatMap { try? JSONEncoder().encode($0) }, forKey: captionAttachmentKey)
    }

    private func synchronizePanelHintMotion(_ placement: OrbPlacement) {
        guard surface.panelHintText != nil, let hint=surface.attachedHint(in:placement) else {
            if surface.panelHintMotion.visible { surface.panelHintMotion.setVisible(false) }
            return
        }
        surface.panelHintMotion.configure(source:hint.attachment.parent,target:hint.attachment.child,
            content:hint.attachment.child,sourceRadius:hint.attachment.parentRadius,followDirectly:surface.dragging)
    }

    private func synchronizeCaptionMotion(_ placement: OrbPlacement, directly: Bool) {
        guard surface.captions, !placement.captionDock.isNull, let source=firstLaunchRootContact() else { return }
        let header=surface.captionDocking.header(dock:placement.captionDock,in:placement.captionScreen)
        let tile=CaptionStackLayout.surface(in:header,to:CGPoint(x:source.midX,y:source.midY),
            visibleCount:visibleCaptionCount(),history:surface.history)?.rect
            ?? CaptionStackLayout.currentTile(in:header,history:surface.history,extendsUp:surface.extendsUp)
        surface.captionMotion.configure(source:source,target:tile,content:header,sourceRadius:source.width/2,followDirectly:directly)
    }

    private func moveCaptions(by delta: CGPoint, finished: Bool) {
        guard !vm.firstLaunchSetupActive else { return }
        guard surface.captions, let placement = surface.placement, !placement.captionDock.isNull else { return }
        captionSnap?.cancel()
        shrinkTask?.cancel()
        let dock = placement.captionDock
        var state = surface.captionDocking
        state.move(by: delta, dock: dock, screen: placement.captionScreen)
        let source = state.draggedHeader
        let hub = placement.visibleHub(radial: surface.wheelOpen)
        let pointer = NSEvent.mouseLocation
        let nearHub = hypot(pointer.x - hub.x, pointer.y - hub.y) <= (surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius) + 6
        let contact = CaptionDocking.Contact(hub: hub,
            radius: surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius, visibleCount: surface.history ? 3 : visibleCaptionCount())
        let snapping = finished && state.drop(dock: dock, overHub: nearHub, contact: contact)
        surface.captionDocking = state
        // Pointer tracking and magnetic return already provide their own motion.
        // Move native-size ink with the same header, without a second spring.
        synchronizeCaptionMotion(placement, directly:true)
        setRemoteFrame(captionEnvelope(placement).intersection(placement.captionScreen))
        guard finished else { return }
        persistCaptionPosition()
        guard snapping, let source else { return }
        layoutRemote(force: true)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            surface.captionDocking.settle(nil)
            if let current = surface.placement {
                synchronizeCaptionMotion(current, directly:true)
                setRemoteFrame(captionEnvelope(current).intersection(current.captionScreen))
            }
            return
        }
        captionSnap = Task { @MainActor [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled, let self, self.surface.captions, let current = self.surface.placement,
                  !current.captionDock.isNull {
                let t = min(1, (ProcessInfo.processInfo.systemUptime - start) / 0.18)
                let destination = current.captionDock
                let k = 1 - pow(1 - t, 3)
                let frame = CGRect(x: source.minX + (destination.minX - source.minX) * k,
                                   y: source.minY + (destination.minY - source.minY) * k,
                                   width: source.width + (destination.width - source.width) * k, height: destination.height)
                self.surface.captionDocking.settle(t < 1 ? frame : nil)
                self.synchronizeCaptionMotion(current, directly:true)
                self.setRemoteFrame(self.captionEnvelope(current).intersection(current.captionScreen))
                if t >= 1 { return }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func setRemoteFrame(_ frame:CGRect) {
        guard let remote,!frame.isEmpty else { return }
        if surface.panelFrame != frame || remote.frame != frame {
            // The previous display:true painted the old SwiftUI frame into the
            // resized transparent window before its new coordinates settled.
            // Batch both changes; AppKit performs the next display pass.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if remote.frame != frame { remote.setFrame(frame, display: false, animate: false) }
            if surface.panelFrame != frame { surface.panelFrame = frame }
            // Enter/leave the drag canvas in the same display transaction as
            // the new SwiftUI coordinates, without an old backing-store frame.
            remote.contentView?.layoutSubtreeIfNeeded()
            remote.contentView?.needsDisplay = true
            remote.contentView?.displayIfNeeded()
            CATransaction.commit()
        }
        let wasMasked = compactEdgeInput.isActive
        if !synchronizeCompactEdgeInput(), wasMasked { updatePointerPassThrough() }
    }

    private func screenForHub(_ center: CGPoint) -> NSScreen? {
        if let previous = remote?.screen {
            let rect = previous.visibleFrame
            if RadialMenuLayout.clamp(center,to:rect) == center { return previous }
        }
        return NSScreen.screens.first { RadialMenuLayout.clamp(center,to:$0.visibleFrame) == center }
            ?? NSScreen.screens.first { $0.frame.contains(center) }
    }

    private func moveOrb(by translation: CGPoint, finished: Bool) {
        guard applyingDockTravel || surface.allowsFirstLaunch(.drag) else { return }
        if !applyingDockTravel, dockTravel != nil {
            let done=dockCompletion
            cancelFirstLaunchDock(); done?()
        }
        guard let current = orbCenter else { return }
        if dragOrigin == nil {
            edgeSettle?.cancel()
            var origin = surface.placement?.visibleHub(radial: surface.wheelOpen) ?? current
            if !surface.wheelOpen, let pose = surface.edgePose { origin.x += pose.side.inward * pose.pull }
            dragOrigin = origin
            draggingFromEdge = surface.edgePose.flatMap { $0.spread == 1 ? $0.side : nil }
        }
        guard let origin = dragOrigin else { return }
        let hubBefore = surface.placement?.visibleHub(radial: surface.wheelOpen) ?? current
        let poseBefore = surface.edgePose
        let requested = CGPoint(x:origin.x + translation.x, y:origin.y + translation.y)
        let screen = (draggingFromEdge == nil ? screenForHub(requested) : screenForHub(origin)) ?? remote?.screen ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let pose = surface.expanded
            ? OrbEdgePose.wheel(at:requested,in:area,attached:draggingFromEdge)
            : OrbEdgePose.dragged(to:requested,in:area,attached:draggingFromEdge,finished:false)
        if let edge = draggingFromEdge, edge.distance(requested.x,in:area) >= OrbEdgePose.detachDistance {
            draggingFromEdge = nil
        }
        if let pose, pose.side.distance(requested.x, in: area) <= 0 { draggingFromEdge = pose.side }
        // Open drawers and previews travel with the same group as the hub.
        let center = pose?.anchor(at:requested.y,in:area) ?? RadialMenuLayout.clampHub(requested,to:area)
        if surface.edgePose != pose { surface.edgePose = pose }
        // Keep the input ordinate while the wall margin is changing. Arrange
        // applies the margin once, to the current visible frame.
        orbCenter = pose == nil ? center : CGPoint(x: center.x, y: RadialMenuLayout.clamp(requested,to:area).y)
        let settling = finished && pose.map { $0.adhesion < 1 } == true
        surface.dragging = !finished || settling
        orient(in:area)
        layoutRemote(force:true)
        if let hubAfter = surface.placement?.visibleHub(radial: surface.wheelOpen) {
            // Crossing the contact moves the hub's origin, not the drop.
            if (poseBefore == nil) == (pose == nil) {
                let delta = CGVector(dx: hubAfter.x - hubBefore.x, dy: hubAfter.y - hubBefore.y)
                surface.jelly.carry(delta)
                surface.firstLaunchMotion.carry(delta)
            } else {
                let delta = CGVector(dx: requested.x - (lastDrag?.x ?? requested.x), dy: requested.y - (lastDrag?.y ?? requested.y))
                surface.jelly.carry(delta)
                surface.firstLaunchMotion.carry(delta)
            }
        }
        lastDrag = finished ? nil : requested
        if finished {
            dragOrigin = nil
            draggingFromEdge = nil
            // Save just inside the owning screen, including at a shared seam.
            let saved = CGPoint(x:center.x + (pose?.side.inward ?? 0), y:orbCenter?.y ?? center.y)
            defaults.set(NSStringFromPoint(CGPoint(x:saved.x+22,y:saved.y+22)),forKey:placementKey)
            defaults.set(pose?.side.rawValue,forKey:edgeKey)
            if settling, let pose {
                let start = ProcessInfo.processInfo.systemUptime
                let duration: Double = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.19
                edgeSettle = Task { [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled {
                        let t = duration == 0 ? 1 : min(1, (ProcessInfo.processInfo.systemUptime - start) / duration)
                        let remaining = (1 - t) * (1 - t) * (1 + 2 * t)
                        self.surface.edgePose = OrbEdgePose(side: pose.side, spread: 1 - (1 - pose.spread) * remaining,
                                                            pull: pose.pull * remaining)
                        self.surface.dragging = t < 1
                        self.layoutRemote(force:true)
                        if t >= 1 { self.surface.jelly.kick(peek: 5.5); break }
                        try? await Task.sleep(for: .milliseconds(8))
                    }
                }
            }
        }
    }

    @objc private func ensureVisible() {
        guard let center=orbCenter,let screen=screenForHub(center) ?? NSScreen.main else { return }
        let area=screen.visibleFrame
        if let pose = surface.edgePose {
            orbCenter = RadialMenuLayout.clamp(CGPoint(x:pose.side.wall(in:area), y:center.y), to:area)
        } else {
            orbCenter = RadialMenuLayout.clampHub(center,to:area)
        }
        orient(in:area); layoutRemote(force:true)
    }




}

// The isolated native acceptance entry uses these exact production handlers and
// observers. It never calls applicationDidFinishLaunching/Interpreter.initialize.
@MainActor extension StudioApplication {
    func firstLaunchFixture() -> FirstLaunchUISmoke.Controls {
        precondition(presentationFixture)
        restoreCaptionPosition()
        installPresentationObservers()
        return .init(flow:firstLaunch,surface:surface,pages:widgetPages,
            start:{ [self] in firstLaunch.start() },remote:{ [self] in remote },
            settings:{ [self] section in openSettings(section) },
            attemptSettingsMenu:{ [self] in showSettings(); showStatusSettings() },
            move:{ [self] delta,finished in moveOrb(by:delta,finished:finished) },
            attemptUnrelated:{ [self] in
                for action in ShortcutAction.allCases { handleShortcut(action) }
                transport(); toggleCaptions(); toggleIncomingVoice(); toggleOutgoingTranslation()
                reloadTranslation(); interruptWithOriginal(); setOrbHidden(true)
                openSettings(.records); openKeyboardControls(); editOrbLayout()
            },
            cleanup:{ [self] in
                firstLaunch.close(); shortcuts.stop(); surface.captionMotion.finish(); surface.panelHintMotion.finish(); observers.removeAll(); shrinkTask?.cancel(); edgeSettle?.cancel()
                pointerObserver?.invalidate()
                if let pointerMoveMonitor { NSEvent.removeMonitor(pointerMoveMonitor) }
                pointerMoveMonitor=nil; compactEdgeInput.finishAndHide(); remote?.orderOut(nil); remote?.close()
            })
    }
    func hiddenOrbFixture(captions: [CaptionPhrase] = []) -> HiddenOrbUISmoke.Controls {
        precondition(presentationFixture)
        fixtureCaptionPreview = captions
        restoreCaptionPosition()
        installPresentationObservers()
        installHUD()
        return .init(surface: surface, navigation: navigation, pages: widgetPages, panels: hiddenPanels,
            show: { [self] in showRemote() }, setHidden: { [self] in setOrbHidden($0) },
            detector: { [self] in handleMeetingPrompt($0) }, postReview: { [self] in handlePostCallReview($0) },
            settings: { [self] in openSettings($0, reviewID: $1) }, keyboard: { [self] in openKeyboardControls() },
            transport: { [self] in transport() }, resize: { [self] in ensureVisible() },
            layout: { [self] in layoutRemote(force: true) },
            move: { [self] in moveOrb(by: $0, finished: $1) },
            remote: { [self] in remote }, edgeActive: { [self] in compactEdgeInput.isActive },
            event: { [self] in hudBridge?.consume($0) },
            menu: { [self] in let menu = NSMenu(); menuNeedsUpdate(menu); return menu },
            cleanup: { [self] in
                surface.captionMotion.finish(); surface.panelHintMotion.finish(); observers.removeAll(); hudBridge = nil; SystemHUD.shared.close()
                shrinkTask?.cancel(); captionSnap?.cancel(); edgeSettle?.cancel()
                pointerObserver?.invalidate()
                if let pointerMoveMonitor { NSEvent.removeMonitor(pointerMoveMonitor) }
                pointerMoveMonitor = nil
                compactEdgeInput.finishAndHide(); hiddenPanels.close(); remote?.orderOut(nil); remote?.close()
            })
    }
}

@MainActor
enum StudioSnapshots {
    static let renderMode = "Native material on a synthetic neutral backdrop; offscreen layout QA only. Capture live windows for Liquid Glass documentation."
    static func hoverFixture(vm: Interpreter, navigation: StudioInterfaceState,
                             shortcuts: ShortcutConfiguration, surface: OrbSurface) -> some View {
        StudioRemote(vm: vm, navigation: navigation, shortcuts: shortcuts, surface: surface,
                     toggleExpansion: {}, transport: {}, settings: { _ in }, endSession: {})
    }

    static func write(to directory: URL) throws {
        guard NativeUISmoke.hasWindowServer else { throw CallError(NativeUISmoke.unavailable) }
        _ = NSApplication.shared
        let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let suite = "local.voicelab.snapshot." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CallError("Не удалось создать настройки для снимков.") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(fixtureDirectory.appendingPathComponent("processors.json").path, forKey: "VOICE_LAB_PROCESSOR_CONFIG")
        let emptyReview = NotebookReview(archive: fixtureDirectory.appendingPathComponent("empty.json"))
        let reviewFile = fixtureDirectory.appendingPathComponent("sample.json")
        let entry = NotebookReview.Entry(id: UUID(), date: Date(timeIntervalSince1970: 1_790_000_000),
            input: "", result: "Твоя фраза: Can we clarify the timeline?\nЧто потренировать: Уточни дату следующего шага.")
        let previousEntry = NotebookReview.Entry(id: UUID(), date: entry.date.addingTimeInterval(-3600), input: "Can we move the call?")
        try JSONEncoder().encode([entry, previousEntry]).write(to: reviewFile)
        let exampleReview = NotebookReview(archive: reviewFile)
        let sampleApps = [Source(id: 42, name: "Zoom", bundle: "us.zoom.xos"),
                          Source(id: 48, name: "Google Meet", bundle: "com.google.Chrome")]
        var snapshotRouting = CallRoutingDependencies()
        snapshotRouting.listSources = { sampleApps }
        let vm = Interpreter(notebookReview: emptyReview, routing: snapshotRouting, defaults: defaults)
        let navigation = StudioInterfaceState()
        let shortcuts=ShortcutConfiguration(defaults: defaults)
        vm.sources = sampleApps
        vm.sourceID = 42
        vm.devices = [
            Device(id: 42, uid: "example-output", name: "Наушники", input: 0, output: 2, transport: 0),
            Device(id: 45, uid: "example-airpods", name: "AirPods", input: 1, output: 2, transport: 0),
            Device(id: 43, uid: "example-mic", name: "Микрофон Mac", input: 1, output: 0, transport: 0),
            Device(id: 44, uid: "example-loop", name: "BlackHole 2ch", input: 2, output: 2, transport: 0)
        ]
        vm.speakerUID = "example-output"
        vm.micUID = "example-mic"
        vm.virtualUID = "example-loop"
        vm.listeningMode = .translationOnly
        vm.outgoingMode = .translation
        vm.duplex = true
        vm.notice=""
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data((Self.renderMode + "\n").utf8).write(to: directory.appendingPathComponent("snapshot-mode.txt"), options: .atomic)
        try render(ContentView(vm: vm, navigation: navigation, shortcuts: shortcuts, showMiniPanel: {}, pages:PreferencesNavigation()).background(Color(white: 0.96)), size: NSSize(width: 740, height: 790),
                   to: directory.appendingPathComponent("settings.png"), dark: false)
        navigation.open(.readiness)
        try render(ContentView(vm: vm, navigation: navigation, shortcuts: shortcuts, showMiniPanel: {}, pages:PreferencesNavigation()).background(Color(white: 0.96)),
                   size: NSSize(width: 740, height: 790), to: directory.appendingPathComponent("readiness.png"), dark: false)
        try render(MicrophoneTestControl(running: true, level: 0.64, status: "Говорите в выбранный микрофон.", canStart: false, action: {})
                       .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).background(Color(white: 0.96)),
                   size: NSSize(width: 430, height: 82), to: directory.appendingPathComponent("microphone-local.png"), dark: false)
        vm.key="synthetic-preview-only"
        func drawerSnapshot(_ drawer: OrbDrawer, _ name: String) throws {
            let surface = OrbSurface(expanded:true, defaults: defaults)
            surface.drawer = drawer
            surface.fitSources(count:vm.sources.count,manual:!vm.autoSource)
            // Native windows publish the clamped placement before rendering.
            // Give narrow snapshot canvases the same width proposal so text wraps.
            surface.placement = surface.arrange(at: CGPoint(x: surface.size.width - 22, y: surface.size.height - 22),
                                                in: CGRect(origin: .zero, size: surface.size))
            try render(StudioRemote(vm:vm,navigation:navigation,shortcuts:shortcuts,surface:surface,toggleExpansion:{},transport:{},settings:{ _ in },endSession:{}),
                       size:surface.size,to:directory.appendingPathComponent(name),dark:true)
        }
        try drawerSnapshot(.consent,"start-consent.png")
        try drawerSnapshot(.settings,"settings-drawer.png")
        vm.key="fixture-only"
        vm.geminiKey="fixture-only"
        vm.elevenKey="fixture-only"
        vm.textKey="fixture-only"
        try drawerSnapshot(.models,"model-drawer.png")
        try render(ModelChooser(vm: vm).background(Color(nsColor:.windowBackgroundColor)),
                   size: NSSize(width: 370, height: 450), to: directory.appendingPathComponent("model-chooser.png"), dark: true)
        vm.key=""
        vm.geminiKey=""
        vm.elevenKey=""
        vm.textKey=""
        vm.active = true
        vm.inPhase = .live
        vm.outPhase = .live
        vm.inStats.text = "Давайте обсудим план на следующую неделю."
        vm.inStats.originalText = "Let’s discuss the plan for next week."
        func radialSnapshot(_ specimen:OrbSurface,_ name:String,at center:CGPoint, section: StudioSection = .home,
                            pageOverride: PreferencesPage? = nil, previewReview: NotebookReview? = nil, callRoute: CallInputRoute = .unknown,
                            interpreter: Interpreter? = nil, showHistory: Bool = false, captionPreview: [CaptionPhrase]? = nil) throws {
            let vm = interpreter ?? vm
            let snapshotNavigation = StudioInterfaceState()
            snapshotNavigation.open(section)
            let pages = PreferencesNavigation()
            pages.previewReviewHistory = showHistory
            pages.previewReview = previewReview ?? emptyReview
            pages.previewMicPermission = .authorized
            pages.previewCallInput = callRoute
            pages.applyRequest(section: snapshotNavigation.section, request: snapshotNavigation.request,
                               reviewID: snapshotNavigation.reviewID)
            if let page = pageOverride ?? section.preferencesPage { pages.open(page) }
            if specimen.drawer == .settings {
                let settings = ContentView(vm: vm, navigation: snapshotNavigation, shortcuts: shortcuts,
                                           showMiniPanel: {}, embedded: true, pages: pages)
                let body = NSHostingView(rootView: settings.destination.frame(width: specimen.headerWidth - 14))
                specimen.settingsBodyHeight = min(315, ceil(body.fittingSize.height) + 9)
            }
            let screen=CGRect(x:0,y:0,width:1280,height:800)
            specimen.extendsRight=center.x < screen.midX
            specimen.extendsUp=center.y < screen.midY
            let placement=specimen.arrange(at:center,in:screen)
            specimen.placement=placement
            specimen.panelFrame=placement.bounds.intersection(screen)
            try render(StudioRemote(vm:vm,navigation:snapshotNavigation,shortcuts:shortcuts,surface:specimen,toggleExpansion:{},transport:{},settings:{ _ in },endSession:{},pages:pages,captionPreview:captionPreview),size:specimen.panelFrame.size,to:directory.appendingPathComponent(name),dark:true)
        }
        vm.active = false
        let edgeSpecimen = OrbSurface(defaults: defaults)
        let edgePoint = CGPoint(x:1280,y:400)
        edgeSpecimen.edgePose = OrbEdgePose(side:.right)
        try radialSnapshot(edgeSpecimen, "edge-docked.png", at:edgePoint)
        edgeSpecimen.hovered = .voice
        try radialSnapshot(edgeSpecimen, "edge-hover.png", at:edgePoint)
        edgeSpecimen.edgePose = OrbEdgePose(side:.right,pull:36)
        try radialSnapshot(edgeSpecimen, "edge-pull.png", at:edgePoint)
        edgeSpecimen.edgePose = OrbEdgePose(side:.right)
        edgeSpecimen.toggleControls()
        try radialSnapshot(edgeSpecimen, "edge-controls.png", at:edgePoint)
        edgeSpecimen.edgePose = OrbEdgePose(side:.left)
        try radialSnapshot(edgeSpecimen, "edge-controls-left.png", at:CGPoint(x:0,y:edgePoint.y))
        edgeSpecimen.edgePose = OrbEdgePose(side:.right)
        edgeSpecimen.preview = .source
        try radialSnapshot(edgeSpecimen, "edge-source-preview.png", at:edgePoint)
        for (section, name) in [(StudioSection.diagnostics, "diagnostics"), (.shortcuts, "shortcuts"), (.models, "models")] {
            let panel = OrbSurface(expanded: true, defaults: defaults)
            panel.showSettings()
            panel.settingsCompact = false
            vm.active = false
            try radialSnapshot(panel, "settings-" + name + ".png", at: CGPoint(x: 1240, y: 550), section: section)
            if section == .shortcuts {
                shortcuts.beginCapture(.holdTranslation)
                try radialSnapshot(panel, "settings-shortcut-capture.png", at: CGPoint(x: 1240, y: 550), section: section)
                if let conflicting = shortcuts.bindings[.transport] {
                    shortcuts.beginCapture(.holdTranslation)
                    shortcuts.capture(conflicting)
                    try radialSnapshot(panel, "settings-shortcut-conflict.png", at: CGPoint(x: 1240, y: 550), section: section)
                }
                shortcuts.cancelCapture()
            }
        }
        edgeSpecimen.preview = nil
        edgeSpecimen.showSettings()
        try radialSnapshot(edgeSpecimen, "edge-settings.png", at:edgePoint)
        let settingsPages: [(PreferencesPage, String)] = [
            (.home, "home"), (.appLanguage, "app-language"), (.devices, "devices"), (.speechModel, "speech-model"),
            (.models, "model-center"), (.modelConnections, "model-connections"),
            (.captionSource, "caption-source"), (.directions, "directions"), (.meetingTranscription, "meeting-transcription"),
            (.diagnosticReadiness, "readiness"),
            (.meetings, "meetings"), (.meetingApplication, "meeting-app"), (.myLanguage, "my-language"),
            (.peerLanguage, "peer-language"), (.records, "records"), (.coaching, "coaching")
        ]
        func settingsSnapshot(_ page: PreferencesPage, _ name: String, review: NotebookReview? = nil, showHistory: Bool = false) throws {
            let panel = OrbSurface(expanded: true, defaults: defaults)
            panel.showSettings()
            panel.settingsCompact = page == .home || page == .devices
            try radialSnapshot(panel, "settings-" + name + ".png", at: CGPoint(x: 1240, y: 550),
                               pageOverride: page, previewReview: review, showHistory: showHistory)
        }
        vm.key = "fixture-only"
        vm.consent = true
        vm.inStats.firstRenderLatency = 0.24
        vm.outStats.firstRenderLatency = 0.31
        vm.inStats.inputLevel = 0.65
        vm.inStats.outputLevel = 0.48
        vm.outStats.inputLevel = 0.41
        vm.outStats.outputLevel = 0.56
        for (page, name) in settingsPages {
            try settingsSnapshot(page, name, review: page == .coaching ? exampleReview : nil)
        }
        let centerStore = ModelConnectionsStore(defaults: defaults, writeKey: { _, _ in throw CallError("Fixture cannot store credentials") })
        var centerAPI = ModelConnectionRecord(adapter: .openAITranscription)
        centerAPI.name = "Рабочее распознавание"; centerAPI.model = "speech-model"; centerAPI.cloudAllowed = true
        centerAPI.endpoint = "https://speech.example.test/v1"
        try centerStore.save(centerAPI)
        let centerCases: [(String, ModelSettingsPage)] = [
            ("connections", .overview),
            ("types", .types(nil)),
            ("choose-dictation", .task(.dictation)),
            ("choose-meetings", .task(.meetings)),
            ("choose-text", .task(.text)),
            ("choose-diarization", .task(.diarization)),
            ("add", .types(.dictation)),
            ("cloud", .kind(.cloud, nil)),
            ("local", .kind(.local, nil)),
            ("own-api", .kind(.api, nil)),
            ("programs", .kind(.program, nil)),
            ("openai", .service(.openAI, nil)),
            ("apple", .editor(centerStore.document.connections.first { $0.adapter == .appleSpeech }!, nil)),
            ("api", .editor(centerAPI, nil)),
            ("saved", .saved(centerAPI)),
            ("command", .editor(ModelConnectionRecord(adapter: .sttCommand), .dictation, selectOnSave: true)),
            ("diarization", .editor(ModelConnectionRecord(adapter: .sherpaONNX), nil)),
            ("diarization-command", .editor(ModelConnectionRecord(adapter: .diarizationCommand), nil)),
            ("provider-edit", .provider(.actions(.live), .speech)),
            ("provider-key", .provider(.key(.openAI), .speech)),
            ("incoming", .direction(.incoming))
        ]
        for (name, screen) in centerCases {
            try settingsSnapshot(.connectionFlow(screen), "connection-" + name)
        }
        try settingsSnapshot(.coaching, "coaching-empty")
        try settingsSnapshot(.coaching, "coaching-history", review: exampleReview, showHistory: true)
        let diagnosticPanel = OrbSurface(expanded: true, defaults: defaults)
        diagnosticPanel.showSettings()
        diagnosticPanel.settingsCompact = false
        try radialSnapshot(diagnosticPanel, "settings-diagnostics-ready.png", at: CGPoint(x: 1240, y: 550),
                           pageOverride: .diagnosticReadiness, callRoute: .virtualOnly)
        for (submenu, name) in [(ModelSubmenu.speech(height: 106), "speech"), (.captions, "captions")] {
            diagnosticPanel.modelSubmenu = submenu
            try radialSnapshot(diagnosticPanel, "settings-models-" + name + ".png", at: CGPoint(x: 1240, y: 550),
                               pageOverride: .models)
        }
        vm.key = ""
        let devicePanel = OrbSurface(expanded: true, defaults: defaults)
        devicePanel.showSettings()
        vm.active = false
        for (route, name) in [(DeviceRoute.microphone, "microphone"), (.listening, "listening"), (.call, "call")] {
            devicePanel.deviceRoute = route
            let picker = NSHostingView(rootView: DeviceRoutePanel(vm: vm, route: route, close: {}).frame(width: CallSourcePicker.width))
            devicePanel.devicePanelHeight = ceil(picker.fittingSize.height)
            try radialSnapshot(devicePanel, "settings-" + name + "-picker.png", at: CGPoint(x: 1240, y: 550), section: .routes)
        }
        let meterInterpreter = Interpreter(notebookReview: emptyReview, previewMicrophoneLevel: 0.61, defaults: defaults)
        meterInterpreter.devices = vm.devices
        meterInterpreter.micUID = vm.micUID
        meterInterpreter.virtualUID = vm.virtualUID
        meterInterpreter.speakerUID = vm.speakerUID
        devicePanel.deviceRoute = .microphone
        let activeMicPicker = NSHostingView(rootView: DeviceRoutePanel(vm: meterInterpreter, route: .microphone, close: {}).frame(width: CallSourcePicker.width))
        devicePanel.devicePanelHeight = ceil(activeMicPicker.fittingSize.height)
        try radialSnapshot(devicePanel, "settings-microphone-active.png", at: CGPoint(x: 1240, y: 550),
                           section: .routes, interpreter: meterInterpreter)
        vm.active = false
        let modelPanel = OrbSurface(expanded: true, defaults: defaults)
        modelPanel.drawer = .models
        modelPanel.modelListHeight = ModelChooser.fittedHeight(vm)
        modelPanel.modelSubmenu = .connectionHint
        try radialSnapshot(modelPanel, "model-connection-hint.png", at: CGPoint(x: 1230, y: 400))
        for (page, name) in [(ModelProviderPage.providers, "providers"), (.key(.deepl), "key")] {
            modelPanel.modelSubmenu = .provider(page)
            try radialSnapshot(modelPanel, "model-" + name + ".png", at: CGPoint(x: 1230, y: 400))
        }
        let providerPreview = Interpreter(notebookReview: emptyReview, defaults: defaults)
        providerPreview.key = "fixture-only"
        modelPanel.modelListHeight = ModelChooser.fittedHeight(providerPreview)
        for (page, name) in [(ModelProviderPage.actions(.live), "actions"), (.disconnect(.openAI), "disconnect")] {
            modelPanel.modelSubmenu = .provider(page)
            try radialSnapshot(modelPanel, "model-" + name + ".png", at: CGPoint(x: 1230, y: 400), interpreter: providerPreview)
        }
        vm.active = true
        let sourcePanel = OrbSurface(expanded: true, defaults: defaults)
        sourcePanel.drawer = .source
        let sampleSources = vm.sources
        let samplePID = vm.sourceID
        let sampleAuto = vm.autoSource
        // The source chooser uses the same synthetic applications as the settings screens.
        vm.sources = sampleApps
        vm.sourceID = sampleApps[0].id
        vm.autoSource = false
        sourcePanel.fitSources(count: vm.sources.count, manual: true)
        try radialSnapshot(sourcePanel, "source-drawer.png", at: CGPoint(x: 1230, y: 400))
        sourcePanel.sourceListOpen = false
        try radialSnapshot(sourcePanel, "source-capsule.png", at: CGPoint(x: 1230, y: 400))
        vm.autoSource = sampleAuto
        vm.sources = sampleSources
        vm.sourceID = samplePID
        for expanded in [false, true] {
            let specimen = OrbSurface(expanded:expanded, defaults: defaults); specimen.activeSession = vm.active
            try radialSnapshot(specimen,expanded ? "expanded.png" : "compact.png",at:CGPoint(x:640,y:400))
        }
        let quietSpeech = OrbSurface(expanded:true, defaults: defaults)
        quietSpeech.pin(.speech)
        let quietCall = Interpreter(notebookReview:emptyReview, defaults: defaults)
        quietCall.active = true
        quietCall.outPhase = .live
        try radialSnapshot(quietSpeech, "speech-panel-off.png", at:CGPoint(x:1240,y:520),
                           interpreter:quietCall)
        quietCall.listeningMode = .translationOnly
        quietCall.subtitlesEnabled = true
        try radialSnapshot(quietSpeech, "speech-panel-incoming.png", at:CGPoint(x:1240,y:520),
                           interpreter:quietCall)
        quietCall.outgoingMode = .translation
        quietCall.ownTranslationVolume = 0.35
        try radialSnapshot(quietSpeech, "speech-panel-continuous.png", at:CGPoint(x:1240,y:520),
                           interpreter:quietCall)
        let layoutEditor = OrbSurface(defaults: defaults)
        layoutEditor.beginLayoutEdit()
        layoutEditor.moveInDraft(.transport, to: 0)
        try radialSnapshot(layoutEditor, "radial-edit.png", at: CGPoint(x: 640, y: 400))
        let cornerRing=OrbSurface(expanded:true, defaults: defaults);cornerRing.activeSession=true
        try radialSnapshot(cornerRing,"radial-edge.png",at:CGPoint(x:1258,y:400))
        try radialSnapshot(cornerRing,"radial-corner.png",at:CGPoint(x:1240,y:764))
        func captionFixture(at timestamp: Date) -> [CaptionPhrase] {
            var captions = LiveCaptionPhrases()
            captions.append("Слышишь меня?", direction: .incoming, at: timestamp.addingTimeInterval(-0.2))
            captions.append("Yes, I can hear you.", direction: .outgoing, at: timestamp.addingTimeInterval(-0.1))
            captions.append("\nДавайте обсудим план на следующую неделю.", direction: .incoming, at: timestamp)
            return captions.recent(includeOutgoing: true)
        }
        cornerRing.setCaptions(true)
        try radialSnapshot(cornerRing,"radial-captions.png",at:CGPoint(x:1240,y:764),
                           captionPreview: captionFixture(at: Date()))
        for control in RadialMenuLayout.controls {
            let hoveredSurface = OrbSurface(expanded:true, defaults: defaults)
            hoveredSurface.activeSession = vm.active
            hoveredSurface.hovered = control
            hoveredSurface.trackPointer(inMenu:false,sector:control,now:1)
            try radialSnapshot(hoveredSurface,"hover-\(control.rawValue).png",at:CGPoint(x:640,y:400))
        }
        let languageSurface = OrbSurface(expanded: true, defaults: defaults)
        languageSurface.beginSessionSetup()
        let languageFixture = Interpreter(defaults: defaults)
        try radialSnapshot(languageSurface, "session-launch.png", at: CGPoint(x: 1170, y: 400),
                           interpreter: languageFixture)
        languageSurface.openLanguageChoice(.mine)
        try radialSnapshot(languageSurface, "session-launch-language-picker.png", at: CGPoint(x: 1170, y: 400),
                           interpreter: languageFixture)
        let compact = StudioRemote(vm: vm, navigation: navigation, shortcuts: shortcuts, surface:OrbSurface(defaults: defaults), toggleExpansion: {}, transport: {}, settings: { _ in }, endSession: {})
        vm.inStats.lastFrame = Date()
        try render(compact, size: NSSize(width: 44, height: 44), to: directory.appendingPathComponent("compact-quiet.png"), dark: true)
        vm.inStats.inputLevel = 0.65
        try render(compact, size: NSSize(width: 44, height: 44), to: directory.appendingPathComponent("compact-input.png"), dark: true)
        vm.inStats.inputLevel = 0
        vm.inStats.received = 0.7
        try render(compact, size: NSSize(width: 44, height: 44), to: directory.appendingPathComponent("compact-api-received.png"), dark: true)
        vm.inStats.renderedVoice = true
        vm.inStats.lastOutput = Date()
        try render(compact, size: NSSize(width: 44, height: 44), to: directory.appendingPathComponent("compact-rendered.png"), dark: true)
        let preview=OrbSurface(defaults: defaults); preview.setCaptions(true)
        try radialSnapshot(preview, "captions.png", at: CGPoint(x: 640, y: 400),
                           captionPreview: captionFixture(at: Date()))
        try radialSnapshot(preview, "captions-empty.png", at: CGPoint(x: 640, y: 400),
                           captionPreview: captionFixture(at: Date().addingTimeInterval(-20)))
        preview.edgePose = OrbEdgePose(side: .right)
        try radialSnapshot(preview, "captions-docked.png", at: CGPoint(x: 1280, y: 400),
                           captionPreview: captionFixture(at: Date()))
    }

    // Native hosting captures NSSwitch and the AppKit drag grip. Never display
    // the gallery's dozens of windows or change system appearance settings.
    // AppKit's offscreen bitmap path is for layout QA only. Keep the native
    // appearance; documentation captures must use a live composited window.
    private static func render<V: View>(_ view: V, size: NSSize, to url: URL, dark: Bool) throws {
        let bounds = NSRect(origin: .zero, size: size)
        let window = PassivePanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        let backing = Color(white: dark ? 0.18 : 0.92)
        let content = view.studioMonochrome()
            .background(backing)
            .environment(\.colorScheme, dark ? .dark : .light)
        let host = FirstClickHost(rootView: content)
        window.isOpaque = true
        window.backgroundColor = NSColor(white: dark ? 0.18 : 0.92, alpha: 1)
        host.sizingOptions = []
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else { throw CallError("Не удалось отрисовать интерфейс.") }
        host.cacheDisplay(in: bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CallError("Не удалось создать PNG.") }
        try data.write(to: url, options: .atomic)
    }
}
