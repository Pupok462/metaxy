import AppKit
import SwiftUI

enum OrbDrawer {
    case models, source, settings, consent
    var title: String {
        switch self {
        case .models: return "Модели перевода"
        case .source: return "Источник звонка"
        case .settings: return "Настройки"
        case .consent: return "Начать перевод звонка?"
        }
    }
    var icon: String {
        switch self {
        case .models: return "cpu"
        case .source: return "rectangle.on.rectangle"
        case .settings: return "gearshape"
        case .consent: return "play.fill"
        }
    }

}
/// Sector highlight is a small, independent invalidation lane. Moving the
/// pointer across the wheel doesn't rebuild a full preview / settings tree.
@MainActor final class OrbHoverSelection: ObservableObject {
    @Published var control: OrbControl?
    /// Physical pointer, independent of a drawer's pinned selection.
    @Published var pointer: OrbControl?
}

@MainActor final class OrbSurface: ObservableObject {
    @Published var firstLaunchActive = false
    func allowsFirstLaunch(_ intent: FirstLaunchIntent) -> Bool {
        FirstLaunchPolicy.allows(intent, active:firstLaunchActive, step:firstLaunchTarget)
    }
    @Published var firstLaunchTarget: FirstLaunchStep?
    @Published var firstLaunchCoach: FirstLaunchCoachPresentation?
    let firstLaunchMotion = FirstLaunchMotion()
    static let hiddenPreferenceKey = "studio.orb.hidden"
    @Published private(set) var hidden: Bool
    /// Only an explicit visibility setting changes this persisted preference.
    /// Background session, layout and repair events may never reset it.
    func setHidden(_ hidden: Bool) {
        guard self.hidden != hidden else { return }
        self.hidden = hidden
        defaults.set(hidden, forKey: Self.hiddenPreferenceKey)
        if hidden {
            closeSessionSetup()
            drawer = nil
            expanded = false
            history = false
        }
    }
    @Published var expanded: Bool { didSet { if !expanded { cancelLayoutEdit(); clearSelection() } } }
    @Published var drawer: OrbDrawer? { didSet { if drawer != .consent { returnToLaunchFromConsent = false }; if drawer != nil { cancelLayoutEdit(); clearSelection() }; if drawer != .settings { deviceRoute = nil }; if drawer != .models { modelSubmenu = nil }; if drawer == .source && oldValue != .source { sourceListOpen = true } } }
    private var settingsParent: OrbDrawer?
    let hoverSelection = OrbHoverSelection()
    var hovered: OrbControl? {
        get { hoverSelection.control }
        set {
            let old = hoverSelection.control
            guard old != newValue else { return }
            // Voice/edge grips and the layout editor still need their own
            // surface updates. Ordinary sector lighting is handled below.
            if !radial || editingOrder || old == .voice || newValue == .voice || old == .back || newValue == .back {
                objectWillChange.send()
            }
            hoverSelection.control = newValue
        }
    }
    @Published var preview: OrbControl? {
        didSet { if oldValue == .models && preview != .models && modelSubmenu == .connectionHint { modelSubmenu = nil } }
    }
    @Published var pinned: OrbControl?
    @Published private(set) var hint: OrbControl?
    private var hintTask: Task<Void, Never>?
    private var pendingHint: OrbControl?
    private var hintDeadline: TimeInterval?
    static let hintDwell: TimeInterval = 0.15
    let panelHintMotion = SourceBornMotion()
    @Published private var retainedPanelHintText: String?
    @Published var panelHintText: String? {
        didSet {
            guard oldValue != panelHintText else { return }
            if let text = panelHintText { retainedPanelHintText = text }
            panelHintMotion.setVisible(panelHintText != nil)
        }
    }

    private var panelHintAnchor: CGRect?
    func setPanelHint(_ text: String?, anchor: CGRect?) {
        if let text {
            hintOnOrb = false
            panelHintAnchor = anchor
            panelHintText = text
        } else { panelHintText = nil }
    }

    /// True while the caption hangs on the orb itself (a file over it) instead of the settings capsule.
    private(set) var hintOnOrb = false

    func settlePanelHint() {
        if !panelHintMotion.pose.retained { retainedPanelHintText = nil; hintOnOrb = false }
    }

    /// The file-drop caption: anchored to the orb, so it works with no panel open and a closed wheel.
    func setDropHint(_ text: String?) {
        if text != nil { hintOnOrb = true; panelHintAnchor = nil }
        panelHintText = text
    }

    func attachedHint(in placement: OrbPlacement) -> OrbAttachedHint? {
        guard drawer == .settings || hintOnOrb, !dragging,
              let text = panelHintText ?? (panelHintMotion.pose.retained ? retainedPanelHintText : nil) else { return nil }
        // A drop caption on the orb must not cover an open panel or the live call-route pill.
        let capsuleShown = drawer != nil || expanded || history || wide || showsCallRoute
        let avoiding = (hintOnOrb ? (capsuleShown ? [placement.capsule] : []) : [placement.ringFrame])
            + [placement.captionSources] + (captions ? [placement.captionDock] : [])
        let parent = hintOnOrb ? orbHintParent(placement) : placement.capsule
        let radius = hintOnOrb ? parent.width / 2 : OrbPanelStyle.corner
        if hintOnOrb {
            // macOS draws the dragged file's image level with the pointer, so
            // the drop caption prefers the space above or below the orb.
            let band = CGRect(x: placement.captionScreen.minX, y: parent.minY - 4,
                              width: placement.captionScreen.width, height: parent.height + 8)
            if let hint = OrbAttachedHint.resolve(text: L10n.text(text), parent: parent, screen: placement.captionScreen,
                                                  avoiding: avoiding + [band], parentRadius: radius) { return hint }
        }
        return OrbAttachedHint.resolve(text: L10n.text(text), parent: parent, screen: placement.captionScreen,
            avoiding: avoiding, anchor: hintOnOrb ? nil : panelHintAnchor, parentRadius: radius)
    }

    private func orbHintParent(_ placement: OrbPlacement) -> CGRect {
        let hub = placement.visibleHub(radial: wheelOpen)
        let r = wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius
        return CGRect(x: hub.x - r, y: hub.y - r, width: 2 * r, height: 2 * r)
    }

    private func clearHint() {
        hintTask?.cancel(); hintTask = nil
        pendingHint = nil; hintDeadline = nil
        if hint != nil { hint = nil }
    }

    private func trackHint(_ sector: OrbControl?, now: TimeInterval, debounce: Bool) {
        guard radial, !editingOrder, !dragging, pinned == nil,
              let sector, RadialMenuLayout.controls.contains(sector) else { clearHint(); return }
        if hint == sector { return }
        if !debounce || (pendingHint == sector && now >= (hintDeadline ?? .infinity)) {
            clearHint(); hint = sector; return
        }
        guard pendingHint != sector else { return }
        clearHint()
        pendingHint = sector
        let deadline = now + Self.hintDwell
        hintDeadline = deadline
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.hintDwell))
            guard !Task.isCancelled, let self, self.pendingHint == sector, self.hintDeadline == deadline else { return }
            if let callback = self.onHoverDeadline { callback() }
            else { self.trackHint(sector, now: deadline, debounce: true) }
        }
    }
    @Published private(set) var sessionSetup = false
    @Published private(set) var languageChoice: MeetingLanguageDirection?
    @Published var callLanguageDirection: MeetingLanguageDirection = .peer
    private var returnToLaunchFromConsent = false
    var editingLanguages: Bool { radial && pinned == .transport && sessionSetup && languageChoice != nil }
    var callLanguagePickerOpen: Bool { radial && pinned == .language }

    /// The globe opens an explicit pair picker, including during a live call.
    func toggleLanguagePicker() {
        guard allowsFirstLaunch(.control(.language)), !(firstLaunchActive && callLanguagePickerOpen) else { return }
        let wasOpen = pinned == .language
        drawer = nil
        cancelLayoutEdit()
        clearSelection()
        guard !wasOpen else { return }
        expanded = true
        callLanguageDirection = .peer
        pinned = .language
        preview = .language
        hovered = .language
    }

    /// Manual launch always enters the language-pair page; it never starts audio.
    func beginSessionSetup() {
        guard !activeSession, !sessionSetup else { return }
        expanded = true
        drawer = nil
        cancelLayoutEdit()
        clearSelection()
        pinned = .transport
        preview = .transport
        hovered = .transport
        sessionSetup = true
    }

    func closeSessionSetup() {
        if languageChoice != nil { languageChoice = nil }
        if sessionSetup { sessionSetup = false }
    }

    func openLanguageChoice(_ direction: MeetingLanguageDirection) {
        guard radial, pinned == .transport, sessionSetup, !activeSession else { return }
        languageChoice = direction
    }

    func closeLanguageChoice() { languageChoice = nil }

    func showSessionConsent() {
        guard sessionSetup && !activeSession else { return }
        returnToLaunchFromConsent = true
        drawer = .consent
    }
    private var leftSectorAt: TimeInterval?
    private var lastEnteredSector: OrbControl?
    private var lastSectorChange: TimeInterval?
    private var pendingHoverDeadline: TimeInterval?
    private var hoverTask: Task<Void, Never>?
    private(set) var pendingHoverPreview: OrbControl?
    /// The real host resamples the physical pointer at the deadline, rather
    /// than committing a stale sector if AppKit coalesced a later move.
    var onHoverDeadline: (() -> Void)?
    static let hoverDwell: TimeInterval = 0.075
    private static let burstWindow: TimeInterval = 0.12

    private func cancelHoverIntent(resetBurst: Bool = false) {
        hoverTask?.cancel(); hoverTask = nil
        pendingHoverPreview = nil; pendingHoverDeadline = nil
        if resetBurst { lastEnteredSector = nil; lastSectorChange = nil }
    }

    private func commitHover(_ control: OrbControl) {
        cancelHoverIntent()
        if preview != control { preview = control }
    }

    private func scheduleHover(_ control: OrbControl, now: TimeInterval) {
        cancelHoverIntent()
        pendingHoverPreview = control
        let deadline = now + Self.hoverDwell
        pendingHoverDeadline = deadline
        hoverTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.hoverDwell))
            guard !Task.isCancelled, let self, self.pendingHoverPreview == control,
                  self.pendingHoverDeadline == deadline else { return }
            if let callback = self.onHoverDeadline { callback() }
            else { self.resolveHoverIntent(now: deadline) } // deterministic standalone fixture
        }
    }

    private func resolveHoverIntent(now: TimeInterval) {
        guard let control = pendingHoverPreview, let deadline = pendingHoverDeadline, now >= deadline else { return }
        guard radial, !editingOrder, !dragging, pinned == nil, lastEnteredSector == control else {
            cancelHoverIntent(resetBurst: true); return
        }
        commitHover(control)
    }

    func trackPointer(inMenu: Bool, sector: OrbControl?, now: TimeInterval, debounce: Bool = true) {
        let pointer = !dragging && !editingOrder && allowsFirstLaunch(.hover) ? sector : nil
        if hoverSelection.pointer != pointer { hoverSelection.pointer = pointer }
        guard allowsFirstLaunch(.hover) else { clearHint(); cancelHoverIntent(resetBurst:true); return }
        trackHint(sector, now: now, debounce: debounce)
        // Hover never opens cards. Settings opens its attached drawer only
        // after an explicit sector click.
        if let sector, RadialMenuLayout.controls.contains(sector) {
            cancelHoverIntent(resetBurst: true)
            leftSectorAt = nil
            if pinned == nil && preview != nil { preview = nil }
            return
        }
        guard radial, !editingOrder, !dragging, pinned == nil else {
            leftSectorAt = nil; cancelHoverIntent(resetBurst: true); return
        }
        if let sector {
            leftSectorAt = nil
            if !debounce || preview == nil {
                // The first ordinary hover and explicit QA baseline are immediate.
                lastEnteredSector = sector; lastSectorChange = now
                commitHover(sector)
            } else if lastEnteredSector != sector {
                let rapid = lastSectorChange.map { now >= $0 && now - $0 < Self.burstWindow } ?? false
                lastEnteredSector = sector; lastSectorChange = now
                if rapid && preview != sector { scheduleHover(sector, now: now) }
                else { commitHover(sector) }
            } else {
                resolveHoverIntent(now: now)
            }
        } else if inMenu {
            // Moving onto the existing preview is intentional; don't swap
            // its controls out from under a pending click.
            leftSectorAt = nil; cancelHoverIntent(resetBurst: true)
        } else {
            cancelHoverIntent(resetBurst: true)
            if preview != pinned {
                if let leftSectorAt {
                    if now - leftSectorAt >= 0.25 { preview = pinned }
                } else { leftSectorAt = now }
            }
        }
    }

    private func clearSelection() {
        if hoverSelection.pointer != nil { hoverSelection.pointer = nil }
        clearHint()
        leftSectorAt = nil
        cancelHoverIntent(resetBurst: true)
        closeSessionSetup()
        if preview != nil { preview = nil }
        if pinned != nil { pinned = nil }
        if hovered != nil { hovered = nil }
    }
    func pin(_ control: OrbControl) {
        clearHint()
        guard !RadialMenuLayout.controls.contains(control) else { clearSelection(); return }
        cancelHoverIntent(resetBurst: true)
        closeSessionSetup()
        pinned = pinned == control ? nil : control
        preview = pinned
        hovered = pinned
        leftSectorAt = nil
    }
    @Published var placement: OrbPlacement?
    @Published var panelFrame: CGRect = .zero
    @Published var dragging = false { didSet { if dragging { clearHint() } } }
    @Published var edgePose: OrbEdgePose?
    let jelly = OrbJelly()
    /// The isolated compact grip can use native contour input strips. Leave
    /// shared caption, route, drawer, and keyboard surfaces on the usual host.
    var usesCompactEdgeMask: Bool {
        guard let pose = edgePose, pose.spread == 1, pose.pull == 0 else { return false }
        return !expanded && drawer == nil && !dragging && !captions && !history && !wide && !showsCallRoute
    }
    @Published var devicePanelHeight: CGFloat = 145
    @Published var deviceRoute: DeviceRoute?
    private static let settingsMaximumWidth: CGFloat = 322
    private static let settingsMaximumBodyHeight: CGFloat = 315
    @Published var settingsBodyHeight: CGFloat = 176
    private var measuredSettingsHeights: [PreferencesPage: CGFloat] = [:]

    func prepareSettingsPage(_ page: PreferencesPage) {
        settingsCompact = page == .home || page == .devices
        if let measured = measuredSettingsHeights[page] { settingsBodyHeight = measured }
    }

    func fitSettingsPage(_ page: PreferencesPage, height: CGFloat) {
        guard modelSubmenu?.settingsChoiceTitle == nil, height.isFinite, height > 0 else { return }
        let fitted = min(Self.settingsMaximumBodyHeight, max(36, ceil(height)))
        measuredSettingsHeights[page] = fitted
        if abs(fitted - settingsBodyHeight) > 1 { settingsBodyHeight = fitted }
    }
    @Published var settingsCompact = true
    @Published var modelSubmenu: ModelSubmenu?
    var editingProvider: Bool {
        if case .provider(.key) = modelSubmenu { return true }
        return false
    }
    var radial: Bool { expanded && drawer == nil }
    /// The wheel stays out while a sector's own page is open, so every sector
    /// opens the same way: a panel attached to the open wheel (owner, 01.12).
    /// `radial` still means "no page open" for hover previews.
    var wheelOpen: Bool { expanded && drawer != .consent }
    @Published var activeSession = false { didSet { if activeSession { closeSessionSetup(); if drawer == .consent { drawer = nil } } } }
    @Published var speechPreviewHeight: CGFloat = 318
    @Published var settingsPreviewSize = CGSize(width: 286, height: 171)
    var otherPreviewSizes: [OrbControl: CGSize] {
        [
            .speech: CGSize(width: 312, height: speechPreviewHeight),
            .language: CGSize(width: 260, height: 308),
            .transport: sessionSetup && !activeSession
                ? CGSize(width: 326, height: editingLanguages ? 266 : 211)
                : CGSize(width: 270, height: activeSession ? 178 : 145),
            .settings: settingsPreviewSize
        ]
    }
    @Published var showsCallRoute = false
    @Published var sourceListOpen = true
    @Published var sourceBodyHeight: CGFloat = 40
    func fitSources(count: Int, manual: Bool) {
        let rows = max(1, min(count, CallSourcePicker.visibleRows)) + (manual ? 1 : 0)
        let height = CGFloat(rows) * CallSourcePicker.row + (manual ? 6 : 5)
        if height != sourceBodyHeight { sourceBodyHeight = height }
    }
    @Published var captionDocking = CaptionDocking()
    let captionMotion = SourceBornMotion()
    @Published var captions = false
    @Published var history = false
    @Published var wide = false
    @Published var extendsRight = false
    @Published var extendsUp = false

    private let defaults: UserDefaults
    private static let orderKey = "studio.orb.controlOrder"
    @Published private(set) var controlOrder: [OrbControl]
    @Published private(set) var draftOrder: [OrbControl]?
    var editingOrder: Bool { draftOrder != nil }

    init(expanded: Bool = false, defaults: UserDefaults = .standard) {
        self.expanded = expanded
        self.defaults = defaults
        hidden = defaults.bool(forKey: Self.hiddenPreferenceKey)
        let saved = defaults.stringArray(forKey: Self.orderKey) ?? []
        controlOrder = RadialMenuLayout.migratedOrder(saved)
        if saved != controlOrder.map(\.rawValue) { defaults.set(controlOrder.map(\.rawValue), forKey: Self.orderKey) }
    }

    func beginLayoutEdit() {
        guard !editingOrder else { return }
        expanded = true
        drawer = nil
        settingsParent = nil
        clearSelection()
        draftOrder = controlOrder
    }

    func moveInDraft(_ control: OrbControl, to index: Int) {
        guard let draftOrder else { return }
        self.draftOrder = Self.moving(control, in: draftOrder, to: index)
    }

    static func moving(_ control: OrbControl, in order: [OrbControl], to index: Int) -> [OrbControl] {
        guard order.indices.contains(index), let from = order.firstIndex(of: control), from != index else { return order }
        var result = order
        result.remove(at: from)
        result.insert(control, at: index)
        return result
    }

    func confirmLayoutEdit() {
        guard let draftOrder else { return }
        controlOrder = draftOrder
        defaults.set(draftOrder.map(\.rawValue), forKey: Self.orderKey)
        cancelLayoutEdit()
    }

    func cancelLayoutEdit() {
        if draftOrder != nil { draftOrder = nil }
    }

    func setCaptions(_ enabled: Bool) {
        guard captions != enabled else { return }
        captionMotion.setVisible(enabled)
        captions = enabled
        // Keep outgoing history until the shared glass absorbs the window.
        // With no rendered body there is nothing to retain (pure/offscreen use).
        if !enabled && !captionMotion.pose.retained { history=false; captionDocking.settle(nil) }
    }
    func toggleControls() {
        expanded.toggle()
        drawer = nil
        settingsParent = nil
    }
    func dismissRing() {
        expanded = false
    }
    /// Repair replaces the open panel without collapsing the wheel or captions.
    func dismissPanels() {
        drawer = nil
        settingsParent = nil
        cancelLayoutEdit()
        clearSelection()
    }
    func finishFileSelection(wasExpanded: Bool) {
        guard drawer == .settings else { return }
        back()
        if !wasExpanded && drawer == nil { dismissRing() }
    }

    func showSettings() {
        if drawer != .settings { settingsParent = drawer }
        expanded = true; drawer = .settings
    }
    func back() {
        let returnToLaunch = drawer == .consent && returnToLaunchFromConsent
        drawer = drawer == .settings ? settingsParent : nil
        settingsParent = nil
        if returnToLaunch { beginSessionSetup() }
    }

    var headerHeight: CGFloat { drawer == .source ? CallSourcePicker.heading : drawer == .settings ? SettingsPanelStyle.headerHeight : drawer == .models ? ModelMenuLayout.heading : drawer != nil ? 46 : captions ? CaptionStackLayout.headerHeight : 44 }
    private var compactWidth: CGFloat { captions ? 380 : showsCallRoute ? 285 : wide ? 104 : 44 }
    var compactSize: CGSize { CGSize(width:compactWidth,height:captions ? CaptionStackLayout.headerHeight : 44) }
    var headerWidth: CGFloat {
        if drawer == .settings, modelSubmenu?.settingsChoiceTitle != nil {
            return modelSubmenu == .captions ? 264 : 218
        }
        return drawer == .source ? CallSourcePicker.width : drawer == .models ? ModelMenuLayout.width : drawer == .settings ? (settingsCompact ? 286 : Self.settingsMaximumWidth) : drawer != nil ? 360 : radial && !captions ? 44 : compactWidth }
    @Published var modelListHeight = ModelMenuLayout.bodyHeight(rows: ModelMenuLayout.maxRows)
    var bodyHeight: CGFloat {
        guard expanded else { return 0 }
        switch drawer {
        case nil: return 0
        case .settings: return modelSubmenu?.settingsChoiceTitle != nil ? 40 : settingsBodyHeight
        case .consent: return 156
        case .source: return sourceListOpen ? sourceBodyHeight : 0
        case .models: return modelListHeight
        }
    }
    var size: CGSize {
        CGSize(width:headerWidth, height:headerHeight + (drawer != nil && expanded ? bodyHeight : 0))
    }

    func arrange(at center:CGPoint,in bounds:CGRect, visibleCaptions: Int = 0) -> OrbPlacement {
        var hub = edgePose?.anchor(at: center.y, in: bounds) ?? RadialMenuLayout.clampHub(center,to:bounds)
        if wheelOpen, let pose = edgePose { hub.x += pose.side.inward * pose.wheelInset }
        // The ring exists even while collapsed. Its paths, diameter and
        // screen-space origin must not change when the menu is toggled.
        var placement = RadialMenuLayout.place(at:hub,screen:bounds,
            captions:captions ? CGSize(width:compactWidth-44,height:CaptionStackLayout.headerHeight) : nil, order:controlOrder, edge:edgePose?.wheelInset == 0 ? edgePose?.side : nil)
        placement.captionScreen = bounds
        let grip = CGRect(x:hub.x-24,y:hub.y-24,width:48,height:48)
        // Prefer a horizontal dock when the stack fits. A vertical dock
        // below the hub otherwise reserves two empty rows between the orb
        // and the current phrase, making its connector unnecessarily long.
        func captionCapsule(size: CGSize, around anchor: CGRect, near center: CGPoint,
                            latestCenter: CGFloat) -> CGRect {
            var capsule = RadialMenuLayout.panel(size: size, near: center, in: bounds, avoiding: [anchor])
            guard captions, capsule.width > 0 else { return capsule }
            let safe = bounds.insetBy(dx: 3, dy: 3)
            let leftRoom = max(0, anchor.minX - 7 - safe.minX)
            let rightRoom = max(0, safe.maxX - anchor.maxX - 7)
            let chooseRight = leftRoom >= size.width && rightRoom >= size.width
                ? extendsRight : rightRoom >= leftRoom
            let available = chooseRight ? rightRoom : leftRoom
            if safe.height >= size.height && available >= min(size.width, 300) {
                let width = min(size.width, available)
                capsule = CGRect(x: chooseRight ? anchor.maxX + 7 : anchor.minX - 7 - width,
                                 y: min(max(center.y - latestCenter, safe.minY), safe.maxY - size.height),
                                 width: width, height: size.height)
            } else if capsule.maxX <= anchor.minX || capsule.minX >= anchor.maxX {
                capsule.origin.y = min(max(center.y - latestCenter, safe.minY), safe.maxY - capsule.height)
            }
            return capsule
        }
        var compactCapsule = compactWidth > 44
            ? captionCapsule(size: compactSize, around: grip, near: hub,
                latestCenter: CaptionStackLayout.latestCenterFromBottom)
            : CGRect(origin: hub, size: .zero)
        // Anchor to the visible ring, rather than reserving the legacy action
        // panel even when no preview is open. Align the occupied phrase row;
        // the two transparent rows above it must not push the dock away.
        var radialCaption = captions
            ? captionCapsule(size: CGSize(width: compactWidth - 44, height: CaptionStackLayout.headerHeight),
                around: placement.ringFrame, near: placement.ringCenter,
                latestCenter: CaptionStackLayout.latestCenterFromBottom)
            : placement.capsule
        if captions {
            let occupiedCaptions = history ? 3 : visibleCaptions
            var compactHeader = compactCapsule
            compactHeader.size.height = CaptionStackLayout.headerHeight
            compactHeader = captionDocking.attachedDock(default: compactHeader,
                contact: .init(hub: placement.visibleHub(radial: wheelOpen),
                    radius: wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius, visibleCount: occupiedCaptions), screen: bounds)
            radialCaption = captionDocking.attachedDock(default: radialCaption,
                contact: .init(hub: placement.ringCenter, radius: placement.radius, visibleCount: occupiedCaptions), screen: bounds)
            compactCapsule = compactHeader
            placement.captionDock = radial ? radialCaption : compactHeader
        }
        if radial && captions {
            placement.capsule = CaptionDocking.occupiedFrame(in: radialCaption,
                visibleCount: visibleCaptions, history: history)
        }
        // The window must have the same origin and size before and after a
        // click (including while captions, history or the live pill are on).
        placement.reservedCapsules = radialCaption.union(compactCapsule)
        if !radial {
            placement.capsule = drawer == nil ? compactCapsule
                : RadialMenuLayout.panel(size:size,near:hub,in:bounds,avoiding:[grip])
        }
        // Keep the preview attached to the ring. The open selector uses the
        // same header and hugs the compact orb when the sectors retract.
        let safe = bounds.insetBy(dx: 3, dy: 3)
        let ring = placement.ringFrame
        // Pages hang off the open wheel, not a collapsed bead.
        let compactOrb = wheelOpen ? ring : StickyOrbGeometry.orbFrame(at: hub)
        if editingOrder {
            placement.layoutEditor = StickyOrbGeometry.panel(size: CGSize(width: 218, height: 76), around: ring, in: bounds,
                avoiding: captions ? [radialCaption.insetBy(dx: -4, dy: -4)] : [])
        }
        let modelSize = CGSize(width: ModelMenuLayout.width, height: ModelMenuLayout.heading + modelListHeight)
        // Use one attachment face for every hover card whenever space allows.
        // Otherwise a short pill can jump across the ring to a different face
        // from the taller card it is replacing.
        let avoidance = captions ? [radialCaption.insetBy(dx: -4, dy: -4)] : []
        let previewSizes = Array(otherPreviewSizes.values) + [modelSize,
            CGSize(width: CallSourcePicker.width, height: CallSourcePicker.heading),
            CGSize(width: 326, height: 266)] // reserve the launch and language-list envelope
        let envelopeSize = CGSize(width: previewSizes.map(\.width).max() ?? modelSize.width,
                                  height: previewSizes.map(\.height).max() ?? modelSize.height)
        let preferred: StickyOrbGeometry.Side = edgePose.map { $0.side == .left ? .right : .left } ?? .below
        let envelope = StickyOrbGeometry.panel(size: envelopeSize, around: ring, in: bounds, avoiding: avoidance, facing: preferred)
        let previewFacing = StickyOrbGeometry.side(of: envelope, around: ring)
        if wheelOpen {
            placement.hint = StickyOrbGeometry.panel(size: OrbWheelHint.maximumSize, around: ring, in: bounds,
                avoiding: avoidance, facing: previewFacing)
        }
        placement.modelPreview = StickyOrbGeometry.panel(size: modelSize, around: ring, in: bounds,
                                                          avoiding: avoidance, facing: previewFacing)
        for (control, previewSize) in otherPreviewSizes {
            placement.otherPreviews[control] = StickyOrbGeometry.panel(
                size: previewSize, around: ring, in: bounds,
                avoiding: avoidance, facing: previewFacing)
        }
        let sourceAnchor = drawer == .source ? compactOrb : ring
        let sourceSize = CGSize(width: CallSourcePicker.width,
                                height: drawer == .source ? size.height : CallSourcePicker.heading)
        var attachedSource = StickyOrbGeometry.panel(size: sourceSize, around: sourceAnchor, in: bounds,
                                                     avoiding: drawer == .source ? [] : avoidance,
                                                     facing: drawer == .source ? nil : previewFacing)
        if attachedSource.maxX <= sourceAnchor.minX || attachedSource.minX >= sourceAnchor.maxX {
            var aligned = attachedSource
            aligned.origin.y = min(max(sourceAnchor.midY + CallSourcePicker.heading / 2 - aligned.height,
                                       safe.minY), safe.maxY - aligned.height)
            if drawer == .source || !avoidance.contains(where: { $0.intersects(aligned) }) {
                attachedSource = aligned
            }
        }
        placement.sourcePicker = attachedSource
        if drawer == .source { placement.capsule = placement.sourcePicker }
        if drawer == .models {
            let orb = compactOrb
            let facing = StickyOrbGeometry.side(of: placement.modelPreview, around: ring)
            let attached = StickyOrbGeometry.panel(size: size, around: orb, in: bounds, facing: facing)
            if !attached.isNull {
                placement.capsule = attached
                placement.stickyModels = true
            }
        }
        if let modelSubmenu, drawer == .models || (radial && preview == .models) {
            let parent = radial ? placement.modelPreview : placement.capsule
            let anchorY = modelSubmenu == .captions ? parent.minY + ModelMenuLayout.footer / 2 + 5
                : parent.maxY - ModelMenuLayout.heading / 2
            let obstacle = radial ? ring : compactOrb
            let aboveHeader = CGRect(x: min(max(safe.minX, parent.maxX - modelSubmenu.size.width), safe.maxX - modelSubmenu.size.width),
                                     y: parent.maxY + StickyOrbGeometry.submenuGap,
                                     width: modelSubmenu.size.width, height: modelSubmenu.size.height)
            if modelSubmenu == .connectionHint, safe.contains(aboveHeader), !obstacle.insetBy(dx: -3, dy: -3).intersects(aboveHeader) {
                placement.captionSources = aboveHeader
            } else {
                placement.captionSources = StickyOrbGeometry.submenu(size: modelSubmenu.size, parent: parent,
                    anchorY: anchorY, avoiding: obstacle, in: bounds)
            }
        }
        if drawer == .settings || drawer == .consent {
            let facing = placement.otherPreviews[.settings].flatMap { StickyOrbGeometry.side(of: $0, around: ring) }
            // Reserve room for every settings page, then grow down from one
            // top-leading corner. Navigation and late body measurements must
            // leave the header (especially Back) at the same screen position.
            let envelopeSize = drawer == .settings
                ? CGSize(width: Self.settingsMaximumWidth, height: headerHeight + Self.settingsMaximumBodyHeight)
                : size
            let envelope = StickyOrbGeometry.panel(size: envelopeSize, around: compactOrb, in: bounds, facing: facing)
            let attached = drawer == .settings && !envelope.isNull
                ? CGRect(x: envelope.minX, y: envelope.maxY - min(size.height, envelope.height),
                         width: min(size.width, envelope.width), height: min(size.height, envelope.height))
                : envelope
            if !attached.isNull {
                placement.capsule = attached
                placement.stickyAuxiliary = true
                if drawer == .settings, let deviceRoute {
                    placement.captionSources = StickyOrbGeometry.submenu(
                        size: CGSize(width: CallSourcePicker.width, height: devicePanelHeight), parent: attached,
                        anchorY: attached.maxY - headerHeight - CGFloat(deviceRoute.rawValue) * (SettingsPanelStyle.stackedRow + 1) - SettingsPanelStyle.stackedRow / 2,
                        avoiding: compactOrb, in: bounds)
                } else if drawer == .settings, let modelSubmenu {
                    let size = modelSubmenu == .captions
                        ? CGSize(width: 202, height: CGFloat(1 + SelectableModel.choices(for: .captionTranscription).count) * 32 + 8)
                        : modelSubmenu.size
                    let y = modelSubmenu.settingsChoiceTitle == nil ? attached.maxY - headerHeight / 2
                        : attached.midY + size.height / 2 - min(size.height / 2, 16)
                    placement.captionSources = StickyOrbGeometry.submenu(size: size, parent: attached,
                        anchorY: y, avoiding: compactOrb, in: bounds)
                }
            }
        }
        return placement
    }
}

struct OrbGlassGroup<Content: View>: View {
    @WidgetReduceTransparency private var reduced: Bool
    @ViewBuilder var content: () -> Content
    var body: some View {
        if #available(macOS 26.0,*), !reduced { GlassEffectContainer(spacing:0) { content() } }
        else { content() }
    }
}
final class OrbOptionHover: ObservableObject {
    @Published var hovered = false
}
