import AppKit
import Combine
import SwiftUI

/// The identity is the event type, never a randomly generated notification ID.
struct SystemHUDItem: Equatable {
    func localized(language: AppLanguage = L10n.language) -> Self {
        var value = self
        if kind == .volume, title.hasPrefix("Мой перевод · ") {
            let device = String(title.dropFirst("Мой перевод · ".count))
            value.title = L10n.format("Мой перевод · {0}", device, language: language)
        } else {
            value.title = L10n.text(title, language: language)
        }
        value.subtitle = L10n.text(subtitle, language: language)
        value.button = button.map { L10n.text($0, language: language) }
        value.accessibilityDetails = accessibilityDetails.map { L10n.text($0, language: language) }
        return value
    }
    enum Kind: String, Hashable { case connection, recording, alert, callEnd, language, volume, confirmation }
    enum Tone: String { case neutral, warning, error, success }
    var kind: Kind
    var title: String
    var subtitle: String
    var symbol = "waveform.circle"
    var trailingSymbol: String?
    var tone: Tone = .neutral
    /// Describes the capsule action to accessibility; its visible affordance is a chevron.
    var button: String?
    var progress: Double?
    var volume: Double?
    var showsProgress = false
    var persistent = false
    var accessibilityDetails: String?
    var lifetime: TimeInterval { kind == .volume ? 1.2 : 3 }
    static func ownVolume(_ value: Double, device: String) -> Self {
        .init(kind: .volume, title: "Мой перевод · " + device, subtitle: "", symbol: "speaker",
              volume: value.isFinite ? min(1, max(0, value)) : 0)
    }
    static var recordingStarted: Self {
        .init(kind: .recording, title: "Запись звонка идёт", subtitle: "Не записывать этот звонок", symbol: "record.circle")
    }
    static var recordingSkipped: Self {
        .init(kind: .recording, title: "Звонок не записывается", subtitle: "Следующий будет записан", symbol: "nosign",
              accessibilityDetails: "Этот звонок не записывается. Следующий звонок запишется.")
    }
    static func attention(_ value: ActivityState.Attention) -> Self? {
        let reason: ActivityState.Reason, error: Bool
        switch value {
        case .none: return nil
        case .needsAction(let cause, _): reason = cause; error = false
        case .error(let cause, _): reason = cause; error = true
        }
        let title: String, subtitle: String, symbol: String
        switch reason {
        // Shape and copy communicate the problem without an urgent yellow/red accent.
        // `message` keeps the full diagnostic text in AX help.
        case .incomingFailed: (title, subtitle, symbol) = ("Нет перевода звонка", "Проверь связь", "waveform.path.badge.minus")
        case .outgoingFailed: (title, subtitle, symbol) = ("Мой перевод не идёт", "Проверь связь", "waveform.path.badge.minus")
        case .sharedLoopbackBlocked: (title, subtitle, symbol) = ("Вход не подтверждён", "Голос остановлен", "mic.slash")
        case .callInputUnknown: (title, subtitle, symbol) = ("Вход не подтверждён", "Проверь микрофон", "mic")
        case .callInputOther: (title, subtitle, symbol) = ("Другой микрофон", "Выбери виртуальный", "mic")
        case .callInputMixed: (title, subtitle, symbol) = ("Несколько входов", "Проверь микрофон", "mic")
        case .monitorUnavailable: (title, subtitle, symbol) = ("Выход недоступен", "Перевод не слышен", "headphones")
        case .silentIncoming: (title, subtitle, symbol) = ("Нет звука звонка", "Проверь источник", "speaker.slash")
        }
        return .init(kind: .alert, title: title, subtitle: subtitle,
                     symbol: symbol, tone: error ? .error : .warning,
                     button: "Открыть настройки", persistent: true, accessibilityDetails: value.message)
    }
}

struct SystemHUDStore {
    struct Entry { var item: SystemHUDItem; var deadline: TimeInterval? }
    private(set) var entries: [Entry] = []
    mutating func show(_ item: SystemHUDItem, now: TimeInterval) {
        let entry = Entry(item: item, deadline: item.persistent ? nil : now + item.lifetime)
        if let index = entries.firstIndex(where: { $0.item.kind == item.kind }) { entries[index] = entry }
        else { entries.append(entry) }
        while entries.count > 3 {
            let victim = entries.firstIndex(where: { !$0.item.persistent && $0.item.kind != item.kind }) ?? 0
            entries.remove(at: victim)
        }
    }
    mutating func dismiss(_ kind: SystemHUDItem.Kind) { entries.removeAll { $0.item.kind == kind } }
    mutating func expire(now: TimeInterval) { entries.removeAll { $0.deadline.map { $0 <= now } ?? false } }
}

private final class HUDPanel: NSPanel {
    var targetFrame: NSRect?
    var motionID = UUID()
    var isMoving = false
    var isRetiring = false
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class HUDInkView: NSView {
    var paint: ((NSRect) -> Void)?
    override func draw(_ dirtyRect: NSRect) { paint?(dirtyRect) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Shared native HUD geometry, based on the two macOS 26 captures in `ref/` at 2×.
/// The approved C revision keeps the glass/volume geometry and uses left-aligned notification
/// copy, contextual silver icons and a small action chevron.
struct SystemHUDProfile: Equatable {
    enum Glass: Equatable { case regular, clear }
    let size: NSSize
    /// Continuous-curvature corner (the shape `NSGlassEffectView.cornerRadius` draws).
    let cornerRadius: CGFloat
    let glass: Glass
    /// Brightest glass seen in the reference interior (p99.5). A darken blend keeps the
    /// capsule dark over light content; over dark content the system glass is unchanged.
    let clampWhite: CGFloat
    /// Reference interior median, used when Reduce Transparency removes the glass.
    let solidWhite: CGFloat
    /// White alpha of successive 0.5 pt rings inward from the edge (the 1 pt specular rim).
    let rim: [CGFloat]

    static let notification = Self(size: NSSize(width: 272.5, height: 52), cornerRadius: 25.5, glass: .regular,
                                   clampWhite: 33 / 255, solidWhite: 27 / 255, rim: [0.127, 0.075, 0.01])
    static let volume = Self(size: NSSize(width: 292, height: 64), cornerRadius: 24, glass: .clear,
                             clampWhite: 62 / 255, solidWhite: 48 / 255, rim: [0.49, 0.19, 0.04, 0.03])
    static func of(_ item: SystemHUDItem) -> Self { item.volume == nil ? .notification : .volume }

    // Shared typography (CoreText fit to both references: residual 0.04 / 0.06 / 0.001 / 0.008).
    static let titleFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let subtitleFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    static let ringFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let titleColor = NSColor.white.withAlphaComponent(0.96)
    static let secondaryColor = NSColor.white.withAlphaComponent(0.60)
    static let iconColor = NSColor(srgbRed: 188 / 255, green: 195 / 255, blue: 203 / 255, alpha: 1)
    /// Title baseline below the capsule top, identical in both references.
    static let titleBaseline: CGFloat = 23
    static let subtitleBaseline: CGFloat = 38
    /// One leading edge for both notification lines, independent of their natural widths.
    static let textLeading: CGFloat = 56
    static let iconCenterX: CGFloat = 29.5
    static let iconPointSize: CGFloat = 22
    static let actionPointSize: CGFloat = 12
    static let actionCenterInset: CGFloat = 22
    /// Progress ring: centre 26.1 pt from the trailing edge, 16.25 pt centre-line radius, 4 pt stroke.
    static let ringCenterInset: CGFloat = 26.1
    static let ringRadius: CGFloat = 16.25
    static let ringWidth: CGFloat = 4
    static let ringTrackAlpha: CGFloat = 0.15
    /// Minimum spacing between text and neighbouring icon/control (not measurable in the references).
    static let textGap: CGFloat = 8
    // Volume (ref/hud-volume.png).
    static let volumeTitleX: CGFloat = 16
    static let speakerPointSize: CGFloat = 13
    static let speakerWeight = NSFont.Weight.light
    static let speakerCenterY: CGFloat = 42
    static let quietSpeakerCenterX: CGFloat = 20
    static let loudSpeakerCenterInset: CGFloat = 24.5
    static let trackLeading: CGFloat = 30.5
    static let trackTrailing: CGFloat = 39
    static let trackCenterY: CGFloat = 41
    static let trackHeight: CGFloat = 4
    static let trackAlpha: CGFloat = 0.08
    static let tickCount = 17
    static let tickInset: CGFloat = 5
    static let tickOffset: CGFloat = 6
    static let tickDiameter: CGFloat = 2
    static let tickAlpha: CGFloat = 0.11
}

/// Visible capsule bounds measured in the supplied 2× macOS HUD references.
/// The surrounding screenshot crop is not the size of the system window.
enum SystemHUDMetrics {
    static let notification = SystemHUDProfile.notification.size
    static let volume = SystemHUDProfile.volume.size
    static let margin = NSSize(width: 4, height: 6)
    static func capsuleSize(for item: SystemHUDItem) -> NSSize { SystemHUDProfile.of(item).size }
    static func panelSize(for item: SystemHUDItem) -> NSSize {
        let capsule = capsuleSize(for: item)
        // AppKit rounds borderless window sizes to whole points. Keep the visible
        // capsule independent so the 545px reference remains exact on Retina.
        return NSSize(width: ceil(capsule.width + 2 * margin.width), height: ceil(capsule.height + 2 * margin.height))
    }
    static func capsule(in bounds: NSRect, for item: SystemHUDItem) -> NSRect {
        let size = capsuleSize(for: item)
        return NSRect(x: bounds.maxX - margin.width - size.width, y: margin.height, width: size.width, height: size.height)
    }
    /// The single outline used for glass, clamp, rim, hit-testing and window mouse pass-through.
    static func shape(_ rect: NSRect, radius: CGFloat) -> CGPath {
        let r = max(0, min(radius, rect.height / 2, rect.width / 2))
        return RoundedRectangle(cornerRadius: r, style: .continuous).path(in: rect).cgPath
    }
}

/// One screen-centred origin for every notification, including the wider volume HUD.
/// Use the physical display centre: a side Dock must not move the HUD away from the notch.
struct SystemHUDPlacement {
    let screen: NSRect
    let centerX: CGFloat
    let top: CGFloat
    init(screen: NSRect, visible: NSRect, safeAreaTop: CGFloat, notchCenterX: CGFloat? = nil) {
        self.screen = screen
        centerX = notchCenterX ?? screen.midX
        top = min(visible.maxY, screen.maxY - safeAreaTop) - 8
    }
    init(screen: NSScreen?) {
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        var notchCenterX: CGFloat?
        if let left = screen?.auxiliaryTopLeftArea, let right = screen?.auxiliaryTopRightArea {
            notchCenterX = (left.maxX + right.minX) / 2
        }
        self.init(screen: frame, visible: screen?.visibleFrame ?? frame, safeAreaTop: screen?.safeAreaInsets.top ?? 0,
                  notchCenterX: notchCenterX)
    }
    func frame(for item: SystemHUDItem, top: CGFloat) -> NSRect {
        let size = SystemHUDMetrics.panelSize(for: item)
        let capsule = SystemHUDMetrics.capsule(in: NSRect(origin: .zero, size: size), for: item)
        // WindowServer rounds borderless window origins to whole points; snap before
        // animation so mixed widths share the same centre instead of rounding in opposite directions.
        // Resolve half-point ties toward +infinity on every display, including those left of the main screen.
        let x = floor(centerX - capsule.midX + 0.5)
        return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }
    func concealedFrame(for frame: NSRect) -> NSRect {
        NSRect(x: frame.minX, y: screen.maxY, width: frame.width, height: frame.height)
    }
}

/// Positions are in the view's coordinates (y up). `title`/`subtitle` are the actual line boxes.
struct SystemHUDContentLayout {
    let profile: SystemHUDProfile
    let icon: NSRect, title: NSRect, subtitle: NSRect, button: NSRect, progress: NSRect, trailing: NSRect
    let titleBaseline: CGFloat, subtitleBaseline: CGFloat
    let titleFits: Bool, subtitleFits: Bool
    /// Kept for callers of the earlier contract: text never wraps or shrinks now.
    var wrapsTitle: Bool { false }
    var titleSize: CGFloat { SystemHUDProfile.titleFont.pointSize }
    var subtitleSize: CGFloat { SystemHUDProfile.subtitleFont.pointSize }
    var titleFont: NSFont { SystemHUDProfile.titleFont }
    var subtitleFont: NSFont { SystemHUDProfile.subtitleFont }

    static func lineHeight(_ font: NSFont) -> CGFloat { ceil(font.ascender - font.descender) }
    static func width(_ text: String, _ font: NSFont) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font])), nil, nil, nil))
    }
    static func symbolSize(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular) -> NSSize {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))?.size ?? NSSize(width: pointSize, height: pointSize)
    }

    /// `scale` is the backing scale: line origins snap to device pixels like the system text.
    init(item: SystemHUDItem, capsule: NSRect, scale: CGFloat = 2) {
        let p = SystemHUDProfile.self
        profile = .of(item)
        let top = capsule.maxY
        titleBaseline = top - p.titleBaseline
        subtitleBaseline = top - p.subtitleBaseline
        func line(_ x: CGFloat, _ width: CGFloat, _ baseline: CGFloat, _ font: NSFont) -> NSRect {
            NSRect(x: x, y: baseline + font.descender, width: width, height: font.ascender - font.descender)
        }
        if item.volume != nil {
            let width = capsule.width - 2 * p.volumeTitleX
            let titleWidth = Self.width(item.title, p.titleFont)
            title = line(capsule.minX + p.volumeTitleX, min(titleWidth, width), titleBaseline, p.titleFont)
            subtitle = line(capsule.minX + p.volumeTitleX, 0, subtitleBaseline, p.subtitleFont)
            titleFits = titleWidth <= width; subtitleFits = true
            icon = .zero; button = .zero; progress = .zero; trailing = .zero
            return
        }
        let iconSize = Self.symbolSize(item.symbol, pointSize: p.iconPointSize)
        icon = NSRect(x: capsule.minX + p.iconCenterX - iconSize.width / 2, y: capsule.midY - iconSize.height / 2,
                      width: iconSize.width, height: iconSize.height)
        let ringCenter = NSPoint(x: capsule.maxX - p.ringCenterInset, y: capsule.midY)
        let outer = p.ringRadius + p.ringWidth / 2
        progress = NSRect(x: ringCenter.x - outer, y: ringCenter.y - outer, width: 2 * outer, height: 2 * outer)
        let trailingSize = item.trailingSymbol.map { Self.symbolSize($0, pointSize: p.iconPointSize) } ?? .zero
        trailing = NSRect(x: ringCenter.x - trailingSize.width / 2, y: ringCenter.y - trailingSize.height / 2,
                          width: trailingSize.width, height: trailingSize.height)
        // The entire capsule remains clickable. Reserve only a small chevron, not a labelled pill.
        button = item.button == nil ? .zero : NSRect(x: capsule.maxX - p.actionCenterInset - 12, y: capsule.midY - 12, width: 24, height: 24)
        let occupied: NSRect? = item.button != nil ? button : item.showsProgress ? progress : item.trailingSymbol != nil ? trailing : nil
        let minX = max(capsule.minX + p.textLeading, icon.maxX + p.textGap)
        // Without a trailing control the text may reach the mirror of the icon's leading edge.
        let maxX = occupied.map { $0.minX - p.textGap } ?? capsule.maxX - (icon.minX - capsule.minX)
        func place(_ text: String, _ font: NSFont, _ baseline: CGFloat) -> (NSRect, Bool) {
            let natural = Self.width(text, font), width = min(natural, max(0, maxX - minX))
            let x = (minX * scale).rounded(.up) / scale
            return (line(x, width, baseline, font), natural <= maxX - minX)
        }
        (title, titleFits) = place(item.title, p.titleFont, titleBaseline)
        (subtitle, subtitleFits) = place(item.subtitle, p.subtitleFont, subtitleBaseline)
    }
}

/// Live renderer: system glass + darken clamp + measured rim and content in one outline.
final class SystemHUDView: NSView {
    var item: SystemHUDItem { didSet { needsLayout = true; ink.needsDisplay = true; updateAccessibility() } }
    var action: (() -> Void)? { didSet { updateAccessibility() } }
    var buttonAction: (() -> Void)? { didSet { updateAccessibility() } }
    private let ink = HUDInkView()
    private let content = NSView()
    private let clamp = CAShapeLayer()
    private var material: NSView?
    private var installedProfile: SystemHUDProfile?
    private var reducedTransparency = false
    private var usesGlass = false
    init(item: SystemHUDItem) {
        self.item = item
        super.init(frame: NSRect(origin: .zero, size: SystemHUDMetrics.panelSize(for: item)))
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        content.wantsLayer = true
        clamp.compositingFilter = "darkenBlendMode"
        content.layer?.addSublayer(clamp)
        ink.paint = { [weak self] rect in self?.drawContents(rect) }
        // Ink stays outside the glass content: NSGlassEffectView resamples its contentView slightly,
        // which shifted the rim and thinned 1 px strokes in the matched capture.
        addSubview(ink)
        updateAccessibility()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    var profile: SystemHUDProfile { .of(item) }
    var capsule: NSRect { SystemHUDMetrics.capsule(in: bounds, for: item) }
    var contentLayout: SystemHUDContentLayout { SystemHUDContentLayout(item: item, capsule: capsule, scale: window?.backingScaleFactor ?? 2) }
    var outline: CGPath { SystemHUDMetrics.shape(capsule, radius: profile.cornerRadius) }
    /// Capsule-shaped hit test for an arbitrary rect (e.g. `contentLayout.button`).
    static func contains(_ point: NSPoint, in rect: NSRect) -> Bool {
        SystemHUDMetrics.shape(rect, radius: rect.height / 2).contains(point)
    }
    /// Hit test of the drawn HUD outline (the same path as glass, clamp and rim).
    func shapeContains(_ point: NSPoint) -> Bool { outline.contains(point) }

    private func installMaterial() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        guard installedProfile != profile || reducedTransparency != reduce || material == nil else { return }
        installedProfile = profile; reducedTransparency = reduce
        material?.removeFromSuperview(); content.removeFromSuperview(); usesGlass = false
        let host: NSView
        if reduce {
            host = NSView(); host.wantsLayer = true
            host.layer?.backgroundColor = NSColor(white: profile.solidWhite, alpha: 1).cgColor
            host.addSubview(content)
        } else if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = profile.glass == .clear ? .clear : .regular
            glass.contentView = content
            host = glass; usesGlass = true
        } else {
            let effect = NSVisualEffectView()
            effect.material = .hudWindow; effect.blendingMode = .behindWindow; effect.state = .active
            effect.addSubview(content)
            host = effect
        }
        host.wantsLayer = true
        addSubview(host, positioned: .below, relativeTo: ink)
        material = host
    }
    override func layout() {
        super.layout()
        installMaterial()
        let box = capsule
        material?.frame = box
        if #available(macOS 26.0, *), let glass = material as? NSGlassEffectView { glass.cornerRadius = profile.cornerRadius }
        let local = NSRect(origin: .zero, size: box.size)
        let shape = SystemHUDMetrics.shape(local, radius: profile.cornerRadius)
        if !usesGlass {
            let mask = CAShapeLayer(); mask.path = shape; material?.layer?.mask = mask
        }
        content.frame = local
        if content.layer?.sublayers?.first !== clamp { clamp.removeFromSuperlayer(); content.layer?.insertSublayer(clamp, at: 0) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        clamp.frame = local; clamp.path = shape
        clamp.fillColor = NSColor(white: profile.clampWhite, alpha: 1).cgColor
        clamp.isHidden = reducedTransparency
        CATransaction.commit()
        // Ink draws in view coordinates so `contentLayout` rects are the drawn rects.
        ink.frame = bounds
        ink.needsDisplay = true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { shapeContains(convert(point, from: superview)) ? self : nil }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard shapeContains(point) else { return }
        if Self.contains(point, in: contentLayout.button), buttonAction != nil { _ = performButtonAction() }
        else { action?() }
    }
    @objc func performButtonAction() -> Bool { guard let buttonAction else { return false }; buttonAction(); return true }
    override func accessibilityPerformPress() -> Bool { guard let action else { return false }; action(); return true }
    private func updateAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(action == nil ? .staticText : .button)
        setAccessibilityLabel(item.title + ". " + item.subtitle)
        setAccessibilityHelp(item.accessibilityDetails ?? item.button)
        setAccessibilityValue(item.volume.map { String(Int(($0 * 100).rounded())) + "%" })
        setAccessibilityCustomActions(buttonAction != nil ? [NSAccessibilityCustomAction(name: item.button ?? L10n.text("Повторить"), target: self, selector: #selector(performButtonAction))] : [])
    }
    private var accent: NSColor { SystemHUDProfile.iconColor }
    private func drawContents(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let box = capsule, p = SystemHUDProfile.self
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        context.addPath(outline); context.clip()
        for (index, alpha) in profile.rim.enumerated() {
            let inset = 0.25 + 0.5 * CGFloat(index)
            context.addPath(SystemHUDMetrics.shape(box.insetBy(dx: inset, dy: inset), radius: profile.cornerRadius - inset))
            context.setStrokeColor(NSColor.white.withAlphaComponent(contrast ? min(1, alpha * 2 + 0.2) : alpha).cgColor)
            context.setLineWidth(0.5); context.strokePath()
        }
        if let volume = item.volume { drawVolume(volume, in: box); return }
        let layout = contentLayout
        symbol(item.symbol, in: layout.icon, pointSize: p.iconPointSize, color: accent)
        line(item.title, font: p.titleFont, color: p.titleColor, in: layout.title, baseline: layout.titleBaseline)
        line(item.subtitle, font: p.subtitleFont, color: p.secondaryColor, in: layout.subtitle, baseline: layout.subtitleBaseline)
        if item.button != nil {
            symbol("chevron.right", in: layout.button, pointSize: p.actionPointSize, weight: .medium, color: p.secondaryColor)
        } else if item.showsProgress {
            let center = NSPoint(x: layout.progress.midX, y: layout.progress.midY)
            context.addArc(center: center, radius: p.ringRadius, startAngle: 0, endAngle: 2 * .pi, clockwise: false)
            context.setStrokeColor(NSColor.white.withAlphaComponent(p.ringTrackAlpha).cgColor)
            context.setLineWidth(p.ringWidth); context.strokePath()
            let fraction = item.progress.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
            let sweep = 2 * .pi * CGFloat(fraction ?? 0.23)
            if sweep > 0 {
                context.addArc(center: center, radius: p.ringRadius, startAngle: .pi / 2, endAngle: .pi / 2 - sweep, clockwise: true)
                context.setStrokeColor(accent.cgColor); context.setLineCap(.round)
                context.setLineWidth(p.ringWidth); context.strokePath()
            }
            if let fraction {
                let label = "\(Int((fraction * 100).rounded(.down)))", width = SystemHUDContentLayout.width(label, p.ringFont)
                line(label, font: p.ringFont, color: p.secondaryColor, in: NSRect(x: center.x - width / 2, y: center.y - 8, width: width, height: 16),
                     baseline: center.y - p.ringFont.capHeight / 2)
            } else {
                let size = SystemHUDContentLayout.symbolSize("ellipsis", pointSize: p.ringFont.pointSize, weight: .semibold)
                symbol("ellipsis", in: NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height),
                       pointSize: p.ringFont.pointSize, weight: .semibold, color: p.secondaryColor)
            }
        } else if let name = item.trailingSymbol {
            symbol(name, in: layout.trailing, pointSize: p.iconPointSize, color: .white)
        }
    }
    /// Track/fill geometry inside the volume capsule right-aligned in `bounds` (fill is linear in value).
    static func volumeBar(in bounds: NSRect, value: Double) -> (track: NSRect, fill: NSRect) {
        let p = SystemHUDProfile.self, size = SystemHUDProfile.volume.size
        let capsule = NSRect(x: bounds.maxX - SystemHUDMetrics.margin.width - size.width, y: SystemHUDMetrics.margin.height,
                             width: size.width, height: size.height)
        let track = NSRect(x: capsule.minX + p.trackLeading, y: capsule.maxY - p.trackCenterY - p.trackHeight / 2,
                           width: capsule.width - p.trackLeading - p.trackTrailing, height: p.trackHeight)
        let fraction = value.isFinite ? min(1, max(0, value)) : 0
        return (track, NSRect(x: track.minX, y: track.minY, width: track.width * fraction, height: track.height))
    }
    /// Centres of the 17 step dots under the track, snapped to device pixels as in the reference.
    static func volumeTicks(track: NSRect, scale: CGFloat = 2) -> [NSPoint] {
        let p = SystemHUDProfile.self, span = track.width - 2 * p.tickInset
        return (0..<p.tickCount).map {
            let x = track.minX + p.tickInset + span * CGFloat($0) / CGFloat(p.tickCount - 1)
            return NSPoint(x: (x * scale).rounded() / scale, y: track.midY - p.tickOffset)
        }
    }
    private func drawVolume(_ value: Double, in box: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let p = SystemHUDProfile.self, layout = contentLayout
        line(item.title, font: p.titleFont, color: p.titleColor, in: layout.title, baseline: layout.titleBaseline)
        for (name, x) in [("speaker.fill", box.minX + p.quietSpeakerCenterX), ("speaker.wave.3.fill", box.maxX - p.loudSpeakerCenterInset)] {
            let size = SystemHUDContentLayout.symbolSize(name, pointSize: p.speakerPointSize, weight: p.speakerWeight)
            symbol(name, in: NSRect(x: x - size.width / 2, y: box.maxY - p.speakerCenterY - size.height / 2, width: size.width, height: size.height),
                   pointSize: p.speakerPointSize, weight: p.speakerWeight, color: .white)
        }
        let bar = Self.volumeBar(in: bounds, value: value)
        context.addPath(SystemHUDMetrics.shape(bar.track, radius: bar.track.height / 2))
        context.setFillColor(NSColor.white.withAlphaComponent(p.trackAlpha).cgColor); context.fillPath()
        for center in Self.volumeTicks(track: bar.track, scale: window?.backingScaleFactor ?? 2) {
            context.addEllipse(in: NSRect(x: center.x - p.tickDiameter / 2, y: center.y - p.tickDiameter / 2, width: p.tickDiameter, height: p.tickDiameter))
        }
        context.setFillColor(NSColor.white.withAlphaComponent(p.tickAlpha).cgColor); context.fillPath()
        if bar.fill.width > 0 {
            context.addPath(SystemHUDMetrics.shape(bar.fill, radius: bar.fill.height / 2))
            context.setFillColor(NSColor.white.cgColor); context.fillPath()
        }
    }
    /// One line at an exact baseline; text that exceeds its box is tail-truncated (full text stays in AX).
    private func line(_ value: String, font: NSFont, color: NSColor, in rect: NSRect, baseline: CGFloat) {
        guard !value.isEmpty, rect.width > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        var line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: attributes))
        if CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) > rect.width + 0.01 {
            let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            line = CTLineCreateTruncatedLine(line, Double(rect.width), .end, token) ?? line
        }
        context.saveGState(); context.textMatrix = .identity
        context.textPosition = CGPoint(x: rect.minX, y: baseline)
        CTLineDraw(line, context); context.restoreGState()
    }
    /// SF Symbols are drawn at their natural size for the configured point size (never stretched).
    private func symbol(_ name: String, in rect: NSRect, pointSize: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight)) else { return }
        let size = image.size
        let target = NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
        let tinted = NSImage(size: size, flipped: false) { r in image.draw(in: r); color.setFill(); r.fill(using: .sourceAtop); return true }
        tinted.draw(in: target)
    }
}

@MainActor
final class SystemHUD {
    static let shared = SystemHUD()
    private(set) var store = SystemHUDStore()
    private var panels: [SystemHUDItem.Kind: HUDPanel] = [:]
    private var actions: [SystemHUDItem.Kind: () -> Void] = [:]
    private var buttonActions: [SystemHUDItem.Kind: () -> Void] = [:]
    private var timer: Timer?
    var onFixReadiness: ((CallReadiness.ID) -> Void)?
    var onFixAttention: ((ActivityState.Attention) -> Void)?
    var onOpenTranscript: ((UUID) -> Void)?
    var onOpenRecordingIssue: (() -> Void)?
    var onVolume: ((Double, String) -> Void)?
    var visibleWindows: [NSWindow] { store.entries.compactMap { panels[$0.item.kind] } }

    private let rendersWindows: Bool
    init(rendersWindows: Bool = true) {
        self.rendersWindows = rendersWindows
        onVolume = { [weak self] value, device in self?.showVolume(value, device: device) }
    }
    @discardableResult func performAction(_ kind: SystemHUDItem.Kind) -> Bool {
        guard store.entries.contains(where: { $0.item.kind == kind }), let action = actions[kind] else { return false }
        action()
        return true
    }
    func showVolume(_ value: Double, device: String) { show(.ownVolume(value, device: device)) }
    func refreshLanguage() { render() }

    func show(_ item: SystemHUDItem, action: (() -> Void)? = nil) {
        show(item, buttonAction: nil, action: action)
    }
    func show(_ item: SystemHUDItem, buttonAction: (() -> Void)?, action: (() -> Void)?) {
        store.show(item, now: ProcessInfo.processInfo.systemUptime)
        actions[item.kind] = action
        buttonActions[item.kind] = buttonAction
        render()
        if timer == nil {
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            self.timer = timer; RunLoop.main.add(timer, forMode: .common)
        }
    }
    func dismiss(_ kind: SystemHUDItem.Kind) { store.dismiss(kind); actions.removeValue(forKey: kind); buttonActions.removeValue(forKey: kind); render() }
    func close() { timer?.invalidate(); timer = nil; panels.values.forEach { $0.motionID = UUID(); $0.close() }; panels.removeAll(); actions.removeAll(); buttonActions.removeAll(); store = SystemHUDStore() }
    private func tick() { store.expire(now: ProcessInfo.processInfo.systemUptime); render(); if store.entries.isEmpty { timer?.invalidate(); timer = nil } }
    private func animate(_ panel: HUDPanel, to frame: NSRect, alpha: CGFloat, duration: TimeInterval, completion: (() -> Void)? = nil) {
        let id = UUID(); panel.motionID = id; panel.isMoving = true; panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(frame, display: true)
            panel.animator().alphaValue = alpha
        } completionHandler: { [weak panel] in
            MainActor.assumeIsolated {
                guard let panel, panel.motionID == id else { return }
                panel.isMoving = false
                completion?()
            }
        }
    }
    private func render() {
        guard rendersWindows else { return }
        let placement = SystemHUDPlacement(screen: NSScreen.main ?? NSScreen.screens.first)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let kinds = Set(store.entries.map { $0.item.kind })
        for (kind, panel) in panels where !kinds.contains(kind) && !panel.isRetiring {
            actions.removeValue(forKey: kind); buttonActions.removeValue(forKey: kind)
            panel.isRetiring = true
            let destination = reduceMotion ? panel.frame : placement.concealedFrame(for: panel.frame)
            animate(panel, to: destination, alpha: 0, duration: reduceMotion ? 0.12 : 0.2) { [weak self, weak panel] in
                guard let self, let panel, panel.isRetiring, self.panels[kind] === panel else { return }
                self.panels.removeValue(forKey: kind); panel.close()
            }
        }
        var top = placement.top
        for entry in store.entries {
            let presentation = entry.item.localized()
            let size = SystemHUDMetrics.panelSize(for: presentation)
            let panel: HUDPanel
            let isNew = panels[entry.item.kind] == nil
            if let existing = panels[entry.item.kind] { panel = existing }
            else {
                panel = HUDPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
                panel.hasShadow = false; panel.level = .statusBar
                panel.animationBehavior = .none
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
                panel.hidesOnDeactivate = false; panel.contentView = SystemHUDView(item: presentation)
                panels[entry.item.kind] = panel
            }
            let frame = placement.frame(for: presentation, top: top)
            top = frame.minY - 4
            let wasRetiring = panel.isRetiring; panel.isRetiring = false
            if isNew {
                panel.setFrame(reduceMotion ? frame : placement.concealedFrame(for: frame), display: true)
                panel.alphaValue = 0; panel.orderFrontRegardless()
            }
            if isNew || wasRetiring || panel.targetFrame != frame {
                panel.targetFrame = frame
                animate(panel, to: frame, alpha: 1, duration: reduceMotion ? 0.12 : 0.32)
            }
            if let view = panel.contentView as? SystemHUDView {
                view.frame = NSRect(origin: .zero, size: size)
                if view.item != presentation { view.item = presentation }
                view.action = actions[entry.item.kind]
                view.buttonAction = buttonActions[entry.item.kind]
                let location = NSPoint(x: NSEvent.mouseLocation.x - panel.frame.minX, y: NSEvent.mouseLocation.y - panel.frame.minY)
                panel.ignoresMouseEvents = panel.isMoving || !view.shapeContains(location)
            }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }
}

@MainActor enum TranslationDropSound {
    static func enabled(_ value: Any?) -> Bool { (value as? NSNumber)?.boolValue ?? true }
    private static var playing: [NSSound] = []
    static var interfacesEnabled: Bool { readInterfacesEnabled() }
    static func readInterfacesEnabled(copyValue: (CFString, CFString, CFString, CFString) -> CFPropertyList? = { CFPreferencesCopyValue($0, $1, $2, $3) }) -> Bool {
        let key = "com.apple.sound.uiaudio.enabled" as CFString
        let domain = kCFPreferencesAnyApplication
        return enabled(copyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            ?? copyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
    }
    static func play(enabled: Bool) {
        guard interfacesEnabled, let file = Bundle.main.url(forResource: enabled ? "drop-on" : "drop-off", withExtension: "wav") else { return }
        playing.removeAll { !$0.isPlaying }
        if let sound = NSSound(contentsOf: file, byReference: true) { playing.append(sound); sound.play() }
    }
}

@MainActor
final class SystemHUDSessionBridge {
    let hud: SystemHUD
    private weak var vm: Interpreter?
    private var tracker: ActivityEventTracker
    private var observer: AnyCancellable?
    private var processingObserver: AnyCancellable?
    private var lastQueuedCount = 0
    private var lastProcessing: TranscriptHQ.Job?
    private var scheduled = false
    private var lastClosedRecording: ClosedCallRecording?
    private var discardError: String?
    private var startIssueID: UUID?
    private var attention = ActivityState.Attention.none
    init(vm: Interpreter, hud: SystemHUD? = nil) {
        self.vm = vm; self.hud = hud ?? .shared; tracker = ActivityEventTracker(initial: vm.activitySnapshot)
        observer = vm.objectWillChange.sink { [weak self] in
            guard let self, !self.scheduled else { return }; self.scheduled = true
            DispatchQueue.main.async { [weak self] in self?.update() }
        }
        vm.transcriptHQ.onQueuedFileFailure = { [weak self] job in
            self?.hud.show(.init(kind: .alert, title: job.title, subtitle: job.fileName, symbol: "exclamationmark",
                                 tone: .warning, button: "Открыть", accessibilityDetails: job.message),
                           action: { [weak self] in self?.hud.onOpenTranscript?(job.id) })
        }
        processingObserver = vm.transcriptHQ.objectWillChange.sink { [weak self] in
            guard let self, !self.scheduled else { return }; self.scheduled = true
            DispatchQueue.main.async { [weak self] in self?.update() }
        }
    }
    func update() {
        scheduled = false
        guard let vm else { return }
        for event in tracker.update(vm.activitySnapshot) { consume(event) }
        if let issue = vm.startIssue, issue.resolvesWhenReady,
           let check = vm.callReadiness.first(where: { $0.id == issue.target }), check.ready || !check.required {
            vm.startIssue = nil
        }
        if let issue = vm.startIssue, issue.id != startIssueID, !vm.active {
            startIssueID = issue.id
            hud.show(.init(kind: .alert, title: "Звонок пока не запущен", subtitle: issue.message,
                           symbol: "checklist", button: "Исправить", persistent: true),
                     action: { [weak hud] in hud?.onFixReadiness?(issue.target) })
        } else if startIssueID != nil && (vm.startIssue == nil || vm.active) {
            startIssueID = nil
            if vm.activityState.attention == .none { hud.dismiss(.alert) }
        }
        if discardError != vm.recordingDiscardError {
            discardError = vm.recordingDiscardError
            if let error = discardError {
                hud.show(.init(kind: .recording, title: "Запись остановлена", subtitle: "Не перенесена в Корзину", symbol: "exclamationmark", tone: .error, button: "Открыть", persistent: true,
                               accessibilityDetails: "Не удалось переместить в Корзину: " + error), action: { [weak hud] in hud?.onOpenRecordingIssue?() })
            }
        }
        if let recording = vm.lastClosedRecording, recording != lastClosedRecording, vm.transcriptHQ.jobs[recording.sessionID] == nil {
            lastClosedRecording = recording
            let minutes = max(1, Int(ceil(recording.duration / 60)))
            hud.show(.init(kind: .callEnd, title: recording.complete ? "Звонок записан · \(minutes) мин" : "Запись сохранена частично", subtitle: recording.complete ? "Запись готова к обработке" : "Проверь дорожки звонка", symbol: "doc.text", tone: recording.complete ? .success : .warning, button: recording.complete ? nil : "Открыть", showsProgress: false), action: { [weak hud] in hud?.onOpenTranscript?(recording.sessionID) })
        }
        if let job = vm.transcriptHQ.latest, job != lastProcessing || lastQueuedCount != vm.transcriptHQ.queuedCount {
            lastQueuedCount = vm.transcriptHQ.queuedCount
            lastProcessing = job
            let runningFile = job.isFile && !job.complete && !job.failed && !job.waitingForManual
            let queue = lastQueuedCount > 0 ? "+\(lastQueuedCount) · " : ""
            let eta = job.estimate.isEmpty ? "" : job.estimate + " · "
            hud.show(.init(kind: .callEnd, title: job.title,
                           subtitle: runningFile ? eta + queue + job.fileName : job.message, symbol: "doc.text", tone: job.failed ? .warning : .success,
                           button: job.failed || job.waitingForManual ? "Открыть" : nil, progress: job.fraction,
                           showsProgress: !job.failed && !job.waitingForManual, persistent: !job.complete && !job.failed && !job.waitingForManual),
                     action: { [weak hud] in hud?.onOpenTranscript?(job.id) })
        }
    }
    func consume(_ event: ActivityEvent) {
        switch event {
        case .connected(let connection):
            hud.show(.init(kind: .connection, title: "Подключён к " + connection.sourceName,
                           subtitle: connection.myLanguage.uppercased() + " ⇄ " + connection.peerLanguage.uppercased() + " · " + connection.outputDevice,
                           symbol: "waveform.circle", accessibilityDetails: "Metaxy подключён к " + connection.sourceName))
        case .recordingStarted:
            hud.show(.recordingStarted, action: { [weak self] in
                self?.vm?.discardCurrentCallRecording()
                self?.hud.show(.recordingSkipped)
            })
        case .translationChanged(_, let enabled): TranslationDropSound.play(enabled: enabled)
        case .languageChanged: break // The selected pair is already visible in the globe picker.
        case .volumeChanged(let value, let device):
            if vm?.monitorUnavailable == true || attention.target == .ownMonitorOutput { hud.dismiss(.volume) }
            else { hud.onVolume?(value, device) }
        case .callEnded(let id):
            guard let vm, vm.activitySessionID == id else { return }
            hud.dismiss(.alert); hud.dismiss(.recording); attention = .none
            guard vm.transcriptHQ.jobs[id] == nil else { return }
            hud.show(.init(kind: .callEnd, title: "Звонок завершён", subtitle: vm.recordingState, symbol: "doc.text"), action: { [weak hud] in hud?.onOpenTranscript?(id) })
        case .processingProgress(let progress):
            guard vm?.transcriptHQ.jobs[progress.sessionID] == nil else { return }
            hud.show(.init(kind: .callEnd, title: "Звонок записан", subtitle: progress.message, symbol: "doc.text", tone: .success, progress: progress.fraction, showsProgress: true, persistent: progress.fraction != 1), action: { [weak hud] in hud?.onOpenTranscript?(progress.sessionID) })
        case .attentionChanged(let new):
            let previous = attention; attention = new
            if new.target == .ownMonitorOutput { hud.dismiss(.volume) }
            guard new != .none else {
                hud.dismiss(.alert)
                if previous != .none, vm?.active == true { hud.show(.init(kind: .confirmation, title: "Перевод снова доходит", subtitle: "Вход звонка: " + (vm?.virtuals.first(where: { $0.uid == vm?.virtualUID })?.name ?? "подключён"), symbol: "checkmark", tone: .success)) }
                return
            }
            guard let item = SystemHUDItem.attention(new) else { return }
            hud.show(item, action: { [weak hud] in hud?.onFixAttention?(new) })
        }
    }
}
