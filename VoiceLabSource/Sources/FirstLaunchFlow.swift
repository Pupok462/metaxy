import AppKit
import SwiftUI
import QuartzCore

enum FirstLaunchStep: String, CaseIterable, Codable {
    case orb, languages, voice, captions, dictation, settings, modelCenter, modelConnections, models, dock
    var title: String {
        switch self {
        case .orb: return "Это ваш Orbiz"
        case .settings: return "Начнём с настроек"
        case .modelCenter: return "Откройте подключения"
        case .modelConnections: return "Найдём подключения"
        case .models: return "Здесь подключаются модели"
        case .languages: return "Вы и собеседник"
        case .voice: return "Перевод вашего голоса"
        case .captions: return "Субтитры собеседника"
        case .dictation: return "Диктовка в любое поле"
        case .dock: return "Orbiz можно прикрепить к краю"
        }
    }
    var detail: String {
        switch self {
        case .orb: return "Orbiz всегда рядом: здесь перевод, субтитры и диктовка. Его можно перенести в удобное место. Давайте настроим всё по шагам."
        case .settings: return "Нажмите шестерёнку. Здесь находятся устройства, модели и сочетания клавиш. Все эти настройки можно изменить позже."
        case .modelCenter: return "Нажмите «Подключения» в настройках. Здесь можно добавить облачный сервис, локальную модель, свой API или программу."
        case .modelConnections: return "Здесь выбираются модели для каждой задачи. Нажмите «Добавить подключение», чтобы перейти к подключению сервиса."
        case .models: return "Вы нашли подключения. Здесь можно добавить модель или открыть нужного провайдера. Ключи сейчас не запрашиваем — подключите модель после знакомства, перед первым переводом."
        case .languages: return "Нажмите «Язык». Слева — ваш язык, справа — язык собеседника. Пару можно поменять в любой момент."
        case .voice: return "Кнопка с человеком включает и выключает перевод вашего голоса в звонке. При желании назначьте сочетание клавиш — как в настройках. Во время знакомства звук не включается."
        case .captions: return "Кнопка субтитров показывает и скрывает текст речи собеседника во время звонка. Для быстрого переключения можно назначить сочетание клавиш."
        case .dictation: return "Кнопка микрофона запускает диктовку: произнесите текст, затем остановите запись, чтобы вставить его в выбранное поле. Можно назначить сочетание клавиш."
        case .dock: return "Перетащите Orbiz к левому или правому краю — он мягко закрепится. Можно оставить его в любом удобном месте. Нажмите «Готово», когда закончите знакомство."
        }
    }
    var index: Int { Self.allCases.firstIndex(of: self)! }
    var requiresInteraction: Bool { [.settings,.modelCenter,.modelConnections].contains(self) }
    var permitsSettingsNavigation: Bool { self == .modelCenter || self == .modelConnections }
    var shortcut: ShortcutAction? {
        switch self {
        case .voice: return .outgoing
        case .captions: return .captions
        case .dictation: return .dictation
        default: return nil
        }
    }
}

/// User input is allowlisted separately from internal prepare/layout work.
/// A nil target during a fold deliberately permits no underlying controls.
enum FirstLaunchIntent {
    case control(OrbControl), settingsPage(StudioSection), drag, shortcut, navigation, dismiss, hover, contextMenu, scroll
}
enum FirstLaunchPolicy {
    static func allows(_ intent: FirstLaunchIntent, active: Bool, step: FirstLaunchStep?, transitioning: Bool = false) -> Bool {
        guard active else { return true }
        guard !transitioning, let step else { return false }
        switch intent {
        case .control(let control): return step.control == control
        case .settingsPage(let page):
            return (step == .settings && page == .home) ||
                (step == .modelCenter && page == .models) ||
                (step == .modelConnections && page == .keys)
        case .drag: return step == .dock
        default: return false
        }
    }
}

enum FirstLaunchMode: String, CaseIterable {
    case captions, listening, both
    var title: String {
        switch self {
        case .captions: return "Читать субтитры"
        case .listening: return "Слышать перевод"
        case .both: return "Перевод в обе стороны"
        }
    }
}

struct FirstLaunchConfiguration: Equatable {
    var pair = ""
    var validPair = false
    var mode = ""
    var translationSelected = false
    var missing: [String] = []
    var ready: Bool { validPair && translationSelected && missing.isEmpty }
    var summary: String {
        if !validPair { return "Выберите два разных языка на шаге 2." }
        if !translationSelected { return "Выберите режим перевода на шаге 3." }
        if !missing.isEmpty { return "Осталось настроить: " + missing.joined(separator: ", ") + "." }
        return "Настройки готовы. Откройте приложение звонка. Если включён перевод вашего голоса, выберите в нём микрофон Metaxy. Первое подключение к модели проверится при запуске звонка."
    }
}

@MainActor extension Interpreter {
    var firstLaunchConfiguration: FirstLaunchConfiguration {
        .init(pair: "\(target) → \(outTarget)", validPair:languagePair.isSupported && target != outTarget,
              mode:listeningMode.playsAudio ? (duplex && outgoingMode == .translation ? "Перевод в обе стороны" : "Слышать перевод") : subtitlesEnabled ? "Читать субтитры" : duplex && outgoingMode == .translation ? "Перевод моего голоса" : "Режим перевода не выбран",
              translationSelected:listeningMode.playsAudio || subtitlesEnabled || (duplex && (outgoingMode == .translation || copilotEnabled)),
              missing:callReadiness.filter { $0.id != .application && $0.required && !$0.ready }.map(\.title))
    }
    func configureFirstLaunchMode(_ mode: FirstLaunchMode) {
        guard !active else { return }
        duplex = mode == .both
        applyPreset(mode == .captions ? .captionsOnly : mode == .listening ? .listenOnly : .both)
        persistPreferences()
    }
}

/// Only the explicit final action completes the tour. A dismissed window keeps
/// the saved step; old installations are migrated without replaying first run.
@MainActor final class FirstLaunchProgress {
    static let key = "metaxy.firstLaunch.v1"
    private let defaults: UserDefaults
    private(set) var stage: String
    private(set) var step: FirstLaunchStep
    var completed: Bool { stage == "complete" }
    var needsBirth: Bool { stage == "birth" }
    init(defaults: UserDefaults) {
        self.defaults = defaults
        let saved = defaults.dictionary(forKey: Self.key)
        stage = saved?["stage"] as? String ?? "birth"
        let raw = saved?["step"] as? String ?? ""
        step = FirstLaunchStep(rawValue:raw) ?? (["devices", "routes", "readiness", "checklist"].contains(raw) ? .models : .orb)
        if saved == nil && (defaults.bool(forKey: "voiceLab.calls.consent.v2") || defaults.string(forKey: "studio.panel.topRight") != nil) {
            stage = "complete"; save()
        }
        if !["birth", "tour", "complete"].contains(stage) { stage = "birth" }
        save()
    }
    func activate() { stage = "tour"; step = .orb; save() }
    func go(_ next: FirstLaunchStep) { stage = "tour"; step = next; save() }
    func finish() { stage = "complete"; save() }
    func replay() { stage = "tour"; step = .orb; save() }
    private func save() { defaults.set(["stage":stage, "step":step.rawValue], forKey:Self.key) }
}

struct FirstLaunchSnapshot {
    var screen: CGRect
    var target: CGRect?
    var avoiding: [CGRect] = []
    var expanded = false
    var settings = false
    var devices = false
    var languages = false
    var docked = false
    var dragging = false
    var configuration = FirstLaunchConfiguration()
}

enum FirstLaunchCardLayout {
    /// All coordinates are AppKit screen coordinates, including secondary displays.
    static func frame(target: CGRect, screen: CGRect, size: CGSize, avoiding: [CGRect] = []) -> CGRect {
        let safe = screen.insetBy(dx:16,dy:16), gap: CGFloat = 18
        let candidates = [
            CGRect(x:target.maxX+gap,y:target.midY-size.height/2,width:size.width,height:size.height),
            CGRect(x:target.minX-gap-size.width,y:target.midY-size.height/2,width:size.width,height:size.height),
            CGRect(x:target.midX-size.width/2,y:target.minY-gap-size.height,width:size.width,height:size.height),
            CGRect(x:target.midX-size.width/2,y:target.maxY+gap,width:size.width,height:size.height)
        ]
        let preferred=target.midX <= screen.midX ? [0,1,2,3] : [1,0,2,3]
        let scored=candidates.enumerated().map { index, proposed -> (CGRect,CGFloat) in
            let frame=CGRect(x:min(max(proposed.minX,safe.minX),max(safe.minX,safe.maxX-size.width)),
                y:min(max(proposed.minY,safe.minY),max(safe.minY,safe.maxY-size.height)),width:size.width,height:size.height)
            let area=([target]+avoiding).reduce(CGFloat(0)) { total, obstacle in
                let overlap=frame.intersection(obstacle)
                return total+(overlap.isNull ? 0 : overlap.width*overlap.height)
            }
            let slide=hypot(frame.minX-proposed.minX,frame.minY-proposed.minY)
            return (frame,area*1000+slide*0.1+CGFloat(preferred.firstIndex(of:index)!)*8)
        }
        return scored.min { $0.1 < $1.1 }!.0
    }
    static func connection(card: CGRect, target: CGRect) -> (CGPoint,CGPoint) {
        let y=min(max(target.midY,card.minY+24),card.maxY-24)
        let x=min(max(target.midX,card.minX+24),card.maxX-24)
        if card.minX >= target.maxX { return (CGPoint(x:card.minX,y:y),CGPoint(x:target.maxX,y:target.midY)) }
        if card.maxX <= target.minX { return (CGPoint(x:card.maxX,y:y),CGPoint(x:target.minX,y:target.midY)) }
        if card.maxY <= target.minY { return (CGPoint(x:x,y:card.maxY),CGPoint(x:target.midX,y:target.minY)) }
        return (CGPoint(x:x,y:card.minY),CGPoint(x:target.midX,y:target.maxY))
    }
}

@MainActor final class FirstLaunchAnchorView: NSView {
    static let geometryChanged=Notification.Name("MetaxyFirstLaunchAnchorGeometry")
    var name = ""
    static var views: [String: NSHashTable<FirstLaunchAnchorView>] = [:]
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if Self.views[name] == nil { Self.views[name] = .weakObjects() }
        Self.views[name]?.add(self)
        observeAncestorGeometry()
        NotificationCenter.default.post(name:Self.geometryChanged,object:window)
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        observeAncestorGeometry()
    }
    private func observeAncestorGeometry() {
        let center=NotificationCenter.default
        center.removeObserver(self,name:NSView.frameDidChangeNotification,object:nil)
        center.removeObserver(self,name:NSView.boundsDidChangeNotification,object:nil)
        guard window != nil else { return }
        var ancestor=superview
        while let view=ancestor {
            view.postsFrameChangedNotifications=true
            view.postsBoundsChangedNotifications=true
            center.addObserver(self,selector:#selector(ancestorGeometryChanged(_:)),name:NSView.frameDidChangeNotification,object:view)
            center.addObserver(self,selector:#selector(ancestorGeometryChanged(_:)),name:NSView.boundsDidChangeNotification,object:view)
            ancestor=view.superview
        }
    }
    @objc private func ancestorGeometryChanged(_ notification: Notification) {
        // A native tab keeps its local frame when SwiftUI repositions its
        // drawer. Follow the ancestor's screen transform without an idle timer.
        NotificationCenter.default.post(name:Self.geometryChanged,object:window)
    }
    override func setFrameOrigin(_ point: NSPoint) {
        let changed=frame.origin != point
        super.setFrameOrigin(point)
        // SwiftUI can move a tab without changing its size, especially when
        // Reduce Motion skips the unfolding interval. Keep its live contact.
        if changed { NotificationCenter.default.post(name:Self.geometryChanged,object:window) }
    }
    override func setFrameSize(_ size: NSSize) {
        let changed=frame.size != size
        super.setFrameSize(size)
        if changed { NotificationCenter.default.post(name:Self.geometryChanged,object:window) }
    }
    static func frame(_ name: String, in window: NSWindow?) -> CGRect? {
        guard let view = views[name]?.allObjects.first(where: { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty }), let window = view.window else { return nil }
        return window.convertToScreen(view.convert(view.bounds,to:nil))
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
private struct FirstLaunchAnchor: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> FirstLaunchAnchorView { let v=FirstLaunchAnchorView(); v.name=name; return v }
    func updateNSView(_ view: FirstLaunchAnchorView, context: Context) {}
}
extension View {
    func firstLaunchAnchor(_ name: String) -> some View { background(FirstLaunchAnchor(name:name).allowsHitTesting(false)) }
}

private final class FirstLaunchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var escape: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { escape?() }
}

/// Screen-space geometry and ink for the existing Orbiz glass canvas.
/// No coach window or independent material is created.
struct FirstLaunchCoachPresentation: Equatable {
    var identity: String
    var frame: CGRect
    var target: CGRect?
    var usesRoot: Bool
    var content: AnyView
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.frame == rhs.frame && lhs.target == rhs.target && lhs.usesRoot == rhs.usesRoot
    }
}

/// A value in the real controls' tree, never a second window around them.
private struct FirstLaunchTargetKey: EnvironmentKey { static let defaultValue: FirstLaunchStep? = nil }
private struct FirstLaunchNavigationKey: EnvironmentKey {
    static let defaultValue: (StudioSection) -> Void = { _ in }
}
extension EnvironmentValues {
    var firstLaunchNavigation: (StudioSection) -> Void {
        get { self[FirstLaunchNavigationKey.self] }
        set { self[FirstLaunchNavigationKey.self] = newValue }
    }
    var firstLaunchTarget: FirstLaunchStep? {
        get { self[FirstLaunchTargetKey.self] }
        set { self[FirstLaunchTargetKey.self] = newValue }
    }
}
extension FirstLaunchStep {
    var control: OrbControl? {
        switch self {
        case .settings: return .settings
        case .languages: return .language
        case .voice: return .ownVoice
        case .captions: return .captions
        case .dictation: return .dictation
        default: return nil
        }
    }
}

private struct FirstLaunchCard: View {
    let step: FirstLaunchStep
    let canFinish: Bool
    let configuration: FirstLaunchConfiguration
    let binding: AnyView
    let next: () -> Void, back: () -> Void, pause: () -> Void
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("\(step.index+1) / \(FirstLaunchStep.allCases.count)").font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
                Spacer()
                Button(action:pause) { Image(systemName:"xmark").font(.system(size:10,weight:.medium)).frame(width:22,height:22) }
                    .buttonStyle(.plain).accessibilityLabel(L10n.text("Продолжить обучение позже"))
            }
            // Only the coach's own words carry the approved start-prompt shimmer.
            Text(L10n.text(step.title)).font(OrbPanelStyle.titleFont)
                .modifier(MetaxyChromaticTextShimmer(active:true))
            Text(L10n.text(step.detail)).font(SettingsPanelStyle.bodyFont).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
                .modifier(MetaxyChromaticTextShimmer(active:true))
            if step == .languages {
                Text(configuration.pair).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary)
            }
            if step.shortcut != nil { binding }
            HStack {
                if step != .orb { Button(L10n.text("Назад"),action:back).buttonStyle(.plain).font(SettingsPanelStyle.detailFont).frame(minHeight:30) }
                Spacer()
                if !step.requiresInteraction {
                    Button(L10n.text(step == .dock ? "Готово" : "Дальше"),action:next)
                        .buttonStyle(.plain).font(SettingsPanelStyle.detailFont).frame(minHeight:30)
                        .disabled((step == .dock && !canFinish) || (step == .languages && !configuration.validPair))
                }
            }.frame(minHeight:30)
        }
        .padding(16).frame(width:288,alignment:.leading)
        .foregroundStyle(.primary)
        .preferredColorScheme(.dark)
    }
}

private struct FirstLaunchShortcutCard: View {
    let editor: AnyView
    let back: () -> Void
    var body: some View {
        VStack(spacing:12) {
            HStack(spacing:10) {
                Button(action:back) { Image(systemName:"chevron.left").frame(width:16,height:22) }
                    .buttonStyle(.plain).accessibilityLabel(L10n.text("Назад к знакомству"))
                Text(L10n.text("Горячие клавиши")).font(OrbPanelStyle.titleFont)
                    .modifier(MetaxyChromaticTextShimmer(active:true))
                Spacer()
            }
            Divider()
            editor
        }
        .padding(16).frame(width:288)
        .foregroundStyle(.primary).preferredColorScheme(.dark)
    }
}

@MainActor final class FirstLaunchFlow {
    struct Adapter {
        let center: () -> CGPoint
        let activate: (CGPoint) -> Void
        let snapshot: (FirstLaunchStep) -> FirstLaunchSnapshot
        let prepare: (FirstLaunchStep) -> Void
        let dock: (OrbEdge?, @escaping () -> Void) -> Void
        let window: () -> NSWindow?
        let present: (FirstLaunchCoachPresentation?) -> Void
        var highlight: (FirstLaunchStep?) -> Void = { _ in }
        var pulse: () -> Void = {}
        var withdraw: (@escaping () -> Void) -> Void = { $0() }
        var conceal: (FirstLaunchStep) -> Bool = { _ in true }
        var chooseMode: (FirstLaunchMode) -> Void = { _ in }
        var binding: (ShortcutAction) -> AnyView = { _ in AnyView(EmptyView()) }
        var capturing: () -> ShortcutAction? = { nil }
        var bindingEditor: (ShortcutAction) -> AnyView = { _ in AnyView(EmptyView()) }
        var cancelCapture: () -> Bool = { false }
        var setupActive: (Bool) -> Void = { _ in }
        var cancelDock: () -> Void = {}
        var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    }
    let progress: FirstLaunchProgress
    private let adapter: Adapter
    private(set) var birth: NSPanel?
    private var presenting = false
    var card: NSWindow? { presenting ? adapter.window() : nil }
    var coachFrame: CGRect { targetCardFrame }
    private var content = AnyView(EmptyView())
    private var reminder = false
    private var updatePending=false
    private(set) var transitioning=false
    private var transitionTask: Task<Void,Never>?
    private var transitionRevision=0
    private var measuredHeight: CGFloat=220
    private(set) var updateCount=0
    private(set) var measurementCount=0
    private var escapeMonitor: Any?
    private var anchorObserver: NSObjectProtocol?
    private var fingerprint = ""
    private var freeChosen = false
    private var targetCardFrame = CGRect.zero
    private var lastDocked = false
    private var placing = false
    private var placementTravelling = false
    private var placementEdge: OrbEdge?
    private(set) var events: [String] = []
    private(set) var paused = false
    var birthVisible: Bool { birth?.isVisible == true }
    var active: Bool { !progress.completed && !paused }
    init(defaults: UserDefaults, adapter: Adapter) { progress=FirstLaunchProgress(defaults:defaults); self.adapter=adapter }
    func start(replay: Bool = false) {
        if birthVisible {
            (birth?.contentView as? OrbizBirthView)?.continueAfterInterruption()
            birth?.makeKeyAndOrderFront(nil); return
        }
        if card?.isVisible == true { update(); return }
        close()
        if replay { progress.replay() }
        guard !progress.completed else { return }
        adapter.setupActive(true)
        paused=false
        freeChosen=false
        anchorObserver=NotificationCenter.default.addObserver(forName:FirstLaunchAnchorView.geometryChanged,object:nil,queue:.main) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestUpdate() }
        }
        if progress.needsBirth { showBirth() }
        else { events.append("tour.resume"); adapter.prepare(progress.step); showTour() }
        if escapeMonitor == nil {
            escapeMonitor=NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
                guard event.keyCode == 53 else { return event }
                if self?.adapter.cancelCapture() != true { self?.pause() }; return nil
            }
        }
    }
    private func showBirth() {
        guard let screen=NSScreen.main else { return }
        let panel=FirstLaunchPanel(contentRect:screen.frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed=false; panel.level = .statusBar
        panel.backgroundColor = .clear; panel.isOpaque=false; panel.hasShadow=false
        panel.hidesOnDeactivate=false
        panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.stationary,.ignoresCycle]
        panel.animationBehavior = .none; panel.ignoresMouseEvents=true
        panel.escape={ [weak self] in self?.pause() }
        let view=OrbizBirthView(frame:CGRect(origin:.zero,size:screen.frame.size))
        view.activate={ [weak self] in self?.activate() }
        panel.contentView=view; birth=panel
        let ready: () -> Void = { [weak self, weak panel] in
            guard let self, let panel else { return }
            self.events.append("birth.ready")
            // The transparent animation canvas never intercepts other apps.
            // At rest only the small central start control owns input.
            let center=CGPoint(x:panel.frame.midX,y:panel.frame.midY)
            let size=OrbizBirthCaptionLayout.readySize
            panel.setFrame(CGRect(x:center.x-size.width/2,y:center.y-size.height/2,width:size.width,height:size.height),display:true)
            panel.ignoresMouseEvents=false
            panel.makeKeyAndOrderFront(nil); panel.orderFrontRegardless()
        }
        view.onReady=ready
        panel.orderFrontRegardless()
        if view.ready { ready() }
    }
    func activate() {
        guard progress.needsBirth, let panel=birth, let view=panel.contentView as? OrbizBirthView, view.ready else { return }
        let center=CGPoint(x:panel.frame.midX,y:panel.frame.midY)
        // Reveal the real hub under the stationary birth mark before removing it.
        adapter.activate(center); progress.activate()
        events.append(contentsOf:["orb.activate","tour.start"])
        panel.ignoresMouseEvents=true
        NSAnimationContext.runAnimationGroup { context in
            context.duration=adapter.reduceMotion() ? 0 : 0.18
            panel.animator().alphaValue=0
        } completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, let panel, self.birth === panel else { return }
                panel.orderOut(nil); panel.close(); self.birth=nil
                self.adapter.prepare(self.progress.step); self.showTour()
            }
        }
    }
    private func showTour() {
        presenting=true
        fingerprint=""; targetCardFrame = .zero; update()
    }
    /// Coalesce the existing native presentation notifications, including drag.
    /// Idle tours do no work; drag never queues overlapping window animations.
    func requestUpdate() {
        guard (presenting || reminder), !updatePending else { return }
        updatePending=true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updatePending=false
            if self.paused { self.placeReminder() } else { self.update() }
        }
    }
    func update() {
        guard !paused, presenting, !transitioning, progress.stage == "tour" else { return }
        updateCount += 1
        adapter.highlight(progress.step)
        let step=progress.step, snap=adapter.snapshot(step)
        if step == .dock {
            let docked=snap.docked && !snap.dragging
            if docked && !lastDocked { events.append("orb.docked") }
            lastDocked=docked
        }
        // A missing source must never leave an unattached recovery card.
        // Withdraw along the retained connection, restore the actual UI, then
        // reveal from its freshly measured anchor using the normal transition.
        guard let target=snap.target else {
            events.append("tour.restore.\(step.rawValue)")
            transition(to:step)
            return
        }
        let finish = !snap.dragging
        let capture=step.shortcut.flatMap { adapter.capturing() == $0 ? $0 : nil }
        let stamp="\(L10n.language.rawValue)-\(step.rawValue)-\(finish)-\(snap.configuration.pair)-\(snap.configuration.validPair)-\(capture != nil)"
        if fingerprint != stamp {
            fingerprint=stamp
            let view: AnyView
            if let capture {
                view=AnyView(FirstLaunchShortcutCard(editor:adapter.bindingEditor(capture),back:{ [weak self] in
                    _ = self?.adapter.cancelCapture()
                }))
            } else {
                view=AnyView(FirstLaunchCard(step:step,canFinish:finish,configuration:snap.configuration,
                binding:step.shortcut.map(adapter.binding) ?? AnyView(EmptyView()),
                next:{ [weak self] in self?.adapter.pulse(); self?.advance() },
                back:{ [weak self] in self?.adapter.pulse(); self?.back() },
                pause:{ [weak self] in self?.adapter.pulse(); self?.pause() }))
            }
            let host=NSHostingView(rootView:view)
            host.setFrameSize(CGSize(width:288,height:300))
            content=view
            measuredHeight=max(130,host.fittingSize.height)
            measurementCount += 1
        }
        let frame=FirstLaunchCardLayout.frame(target:target,screen:snap.screen,size:CGSize(width:288,height:measuredHeight),avoiding:snap.avoiding)
        targetCardFrame=frame
        adapter.present(.init(identity:stamp,frame:frame,target:target,
            usesRoot:step == .orb || step == .dock || (snap.expanded && (step == .settings || step.shortcut != nil || (step == .languages && !snap.languages))),
            content:content))
    }

    /// Only the real, currently allowed route can complete a navigation step.
    /// Preparing or recovering a visible page never counts as a user click.
    func followSettings(_ page: StudioSection) {
        guard progress.stage == "tour", !paused,
              FirstLaunchPolicy.allows(.settingsPage(page),active:true,step:progress.step,transitioning:transitioning) else { return }
        events.append("tour.navigate.\(page)")
        advance()
    }

    func advance() {
        let step=progress.step, snap=adapter.snapshot(step)
        if step == .dock {
            guard !transitioning, !snap.dragging else { return }
            let revision=transitionRevision
            transitioning=true
            adapter.withdraw { [weak self] in
                guard let self, !self.paused, self.transitioning else { return }
                guard self.transitionRevision == revision, self.progress.step == .dock else {
                    self.prepareTransition(); return
                }
                // A drag can start while the final card is folding.
                let final=self.adapter.snapshot(.dock)
                guard !final.dragging else {
                    self.transitioning=false; self.fingerprint=""; self.update(); return
                }
                self.events.append("tour.complete"); self.progress.finish(); self.close(); self.adapter.setupActive(false)
            }
            return
        }
        if step == .languages && !snap.configuration.validPair { return }
        let next=FirstLaunchStep.allCases[step.index+1]
        events.append("tour.step.\(next.rawValue)")
        transition(to:next)
    }
    func back() {
        guard progress.step.index>0 else { return }
        let step=FirstLaunchStep.allCases[progress.step.index-1]
        transition(to:step)
    }
    /// Freeze the old surface until its coach has folded. Only then mutate
    /// real controls and wait for their native anchors before revealing ink.
    private func transition(to step: FirstLaunchStep) {
        _ = adapter.cancelCapture()
        if placing { adapter.cancelDock(); placing=false; placementTravelling=false; transitioning=false }
        progress.go(step)
        transitionRevision += 1
        guard !transitioning else { return }
        transitioning=true
        adapter.highlight(nil)
        adapter.withdraw { [weak self] in self?.prepareTransition() }
    }

    private func prepareTransition() {
        guard transitioning, !paused else { return }
        let folded=adapter.conceal(progress.step)
        transitionTask?.cancel()
        transitionTask=Task { [weak self] in
            guard let self else { return }
            if folded && !self.adapter.reduceMotion() { try? await Task.sleep(for:.milliseconds(180)) }
            guard !Task.isCancelled, self.transitioning, !self.paused else { return }
            while true {
                let revision=self.transitionRevision, step=self.progress.step
                self.adapter.prepare(step)
                // Actual controls finish their native unfold before a connected
                // coach appears; geometry notifications alone may precede paint.
                if !self.adapter.reduceMotion() { try? await Task.sleep(for:.milliseconds(180)) }
                else { await Task.yield() }
                guard !Task.isCancelled, self.transitioning, !self.paused else { return }
                if revision == self.transitionRevision { break }
                let folded=self.adapter.conceal(self.progress.step)
                if folded && !self.adapter.reduceMotion() { try? await Task.sleep(for:.milliseconds(180)) }
                guard !Task.isCancelled else { return }
            }
            self.transitioning=false; self.fingerprint=""; self.update()
        }
    }

    func place(_ edge: OrbEdge?) {
        guard progress.step == .dock, !paused else { return }
        placementEdge=edge; freeChosen=edge == nil
        if placing {
            if placementTravelling { adapter.dock(edge) { [weak self] in self?.finishPlacement() } }
            return
        }
        guard !transitioning else { return }
        placing=true; transitioning=true
        adapter.withdraw { [weak self] in
            guard let self, self.placing, !self.paused else { return }
            self.placementTravelling=true
            self.adapter.dock(self.placementEdge) { [weak self] in self?.finishPlacement() }
        }
    }
    private func finishPlacement() {
        guard placing else { return }
        placing=false; placementTravelling=false; transitioning=false; fingerprint=""; update()
    }

    func pause() {
        _ = adapter.cancelCapture()
        if let view=birth?.contentView as? OrbizBirthView, !view.ready {
            if !events.contains("birth.interrupt") { events.append("birth.interrupt") }
            view.finishGracefully { [weak self] in self?.pause() }
            return
        }
        paused=true
        events.append("tour.pause")
        if let birth { adapter.activate(CGPoint(x:birth.frame.midX,y:birth.frame.midY)) }
        close()
        reminder=true; placeReminder()
    }
    private func placeReminder() {
        guard reminder else { return }
        let snap=adapter.snapshot(.orb), center=adapter.center()
        let target=snap.target ?? CGRect(x:center.x-22,y:center.y-22,width:44,height:44)
        let frame=FirstLaunchCardLayout.frame(target:target,screen:snap.screen,size:CGSize(width:184,height:36),avoiding:snap.avoiding)
        let ink=AnyView(Button(L10n.text("Продолжить знакомство")) { [weak self] in self?.adapter.pulse(); self?.start() }
            .buttonStyle(.plain).font(SettingsPanelStyle.fieldFont)
            .frame(width:184,height:36).preferredColorScheme(.dark))
        adapter.present(.init(identity:"resume",frame:frame,target:target,usesRoot:true,content:ink))
    }
    func close() {
        placing=false; placementTravelling=false; adapter.cancelDock()
        transitionTask?.cancel(); transitionTask=nil
        transitioning=false; transitionRevision += 1
        adapter.highlight(nil)
        if let anchorObserver { NotificationCenter.default.removeObserver(anchorObserver) }; anchorObserver=nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }; escapeMonitor=nil
        presenting=false; reminder=false
        adapter.present(nil)
        birth?.orderOut(nil); birth?.close(); birth=nil
    }
}
