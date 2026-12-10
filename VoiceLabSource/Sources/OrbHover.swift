import SwiftUI

enum OrbControl: String, Hashable {
    case ownVoice, captions, language, dictation
    case voice, speech, settings, models, source, transport, back

    static func underPointer(_ point: CGPoint, in zones: [Self: CGRect]) -> Self? {
        zones.first { _, rect in
            guard !rect.isEmpty else { return false }
            return CGPath(ellipseIn:rect,transform:nil).contains(point)
        }?.key
    }
}

struct OrbHoverZones: PreferenceKey {
    static var defaultValue: [OrbControl: CGRect] = [:]
    static func reduce(value: inout [OrbControl: CGRect], nextValue: () -> [OrbControl: CGRect]) {
        value.merge(nextValue(),uniquingKeysWith:{ _, newest in newest })
    }
}

private struct OrbHoverEffect: ViewModifier {
    let control: OrbControl
    let highlighted: Bool
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content
            .overlay {
                Circle().fill(tint.opacity(0.13))
                    .opacity(highlighted ? 1 : 0).allowsHitTesting(false).accessibilityHidden(true)
            }
            .scaleEffect(highlighted && !reduced ? 1.08 : 1)
            .shadow(color:tint.opacity(highlighted ? 0.38 : 0),radius:3)
            .animation(reduced ? nil : .spring(response:0.23,dampingFraction:0.79),value:highlighted)
            // Measure the unscaled target. Hovering must never move its own boundary.
            .background(GeometryReader { proxy in
                Color.clear.preference(key:OrbHoverZones.self,value:[control:proxy.frame(in:.named("notebook-window"))])
            })
    }
}
extension View {
    func orbHover(_ control: OrbControl, current: OrbControl?, tint: Color) -> some View {
        modifier(OrbHoverEffect(control:control,highlighted:current == control,tint:tint))
    }
}

/// One template for every panel that grows out of a ring sector: shape,
/// header, row, separator. DESIGN.md, «Панели секторов».
enum OrbPanelStyle {
    static let corner: CGFloat = 18
    static let inset: CGFloat = 10
    // 30, not 32: five models plus the captions row must stay a compact
    // menu (≤ 200 pt, NotebookTests).
    static let row: CGFloat = 30
    static let titleFont = Font.system(size: 13, weight: .semibold)
    static let rowFont = Font.system(size: 13)
    static let detailFont = Font.system(size: 11)
    static let iconFont = Font.system(size: 15, weight: .regular)
    static let iconWidth: CGFloat = 21
    static let hoverFill = 0.075
}

/// A stable trailing column for selection. Never shift the title or an
/// adjacent action as the current item changes.
struct OrbSelectionMark: View {
    let selected: Bool
    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(StudioGlassPalette.selected)
            .frame(width: 14, height: 14)
            .opacity(selected ? 1 : 0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

/// Leading glyph in a fixed column so titles align across panels.
struct OrbRowLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 9) {
            configuration.icon.font(OrbPanelStyle.iconFont).frame(width: OrbPanelStyle.iconWidth)
                .foregroundStyle(StudioGlassPalette.icon)
            configuration.title.font(OrbPanelStyle.rowFont).lineLimit(1)
        }
    }
}

/// Command row: no resting fill (rows are not separate capsules), a hover
/// and press wash like the settings and model rows.
struct SoftMenuRow: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SoftMenuRowBody(configuration: configuration)
    }
}

private struct SoftMenuRowBody: View {
    let configuration: ButtonStyleConfiguration
    @StateObject private var hover = OrbOptionHover()
    var body: some View {
        configuration.label.labelStyle(OrbRowLabel()).frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,8).frame(height:OrbPanelStyle.row)
            .background(Color.primary.opacity(configuration.isPressed ? 0.14 : hover.hovered ? OrbPanelStyle.hoverFill : 0),
                        in:RoundedRectangle(cornerRadius:6))
            .contentShape(Rectangle())
            .onHover { hover.hovered = $0 }
    }
}
struct OrbLayoutInputs: Equatable {
    let center: CGPoint
    let bounds: CGRect
    let size: CGSize
    let compactSize: CGSize
    let header: CGFloat
    let right: Bool
    let up: Bool
    let radial: Bool
    let wheelOpen: Bool
    let drawer: OrbDrawer?
    var history = false
    var controlOrder = RadialMenuLayout.controls
    var editingOrder = false
    var devicePanelHeight: CGFloat = 145
    var deviceRoute: DeviceRoute?
    var modelSubmenu: ModelSubmenu?
    var modelListHeight: CGFloat = 0
    var otherPreviewSizes: [OrbControl: CGSize] = [:]
    var captionAttachment: CaptionDocking.Attachment?
    var visibleCaptions = 0
    var panelHintText: String?
}

/// Local shadows preserve glyph contrast even where the diffuse backdrop fades completely.
struct OrbFloatingInk: ViewModifier {
    var enabled = true
    @WidgetReduceTransparency private var reduced: Bool
    func body(content: Content) -> some View {
        if !enabled { content } else {
        content
            .shadow(color:.black.opacity(0.85),radius:1.4)
            .shadow(color:.black.opacity(0.72),radius:3.7,y:1)
            .background {
                EllipticalGradient(stops:[
                    .init(color:StudioGlassPalette.ink.opacity(reduced ? 0.95 : 0.30),location:0),
                    .init(color:StudioGlassPalette.ink.opacity(reduced ? 0.74 : 0.14),location:0.52),
                    .init(color:.clear,location:1)
                ],center:.center,startRadiusFraction:0,endRadiusFraction:0.5)
                .allowsHitTesting(false)
            }
        }
    }
}
