import SwiftUI

/// VoiceLab's shared visual language. The glass is a control material;
/// large content regions stay on a quiet, readable tinted background.
enum StudioGlassPalette {
    // Foreground roles adapt to the window appearance; every RGB channel is neutral.
    static let icon: Color = .primary
    static let selected: Color = .primary
    static let mutedSignal = Color(white: 0.66)
    static let warning: Color = .primary
    static let critical: Color = .primary
    static let ink = Color(white: 0.115)
    // Mid-gray gives native prominent buttons a legible white title in either appearance.
    static let controlTint = Color(white: 0.44)
    static let activeTrack = Color(white: 0.52)
}

struct StudioAmbientBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.voiceLabSnapshotOpaqueMaterial) private var snapshotOpaque
    var body: some View {
        ZStack {
            if scheme == .dark {
                LinearGradient(colors: [Color(white:0.14), Color(white:0.19), Color(white:0.105)], startPoint:.topLeading,endPoint:.bottomTrailing)
            } else {
                LinearGradient(colors: [Color(white:0.91), Color(white:0.96), Color(white:0.89)], startPoint:.topLeading,endPoint:.bottomTrailing)
            }
            if !reduceTransparency && !snapshotOpaque {
                RadialGradient(colors:[Color.white.opacity(scheme == .dark ? 0.065 : 0.21),.clear],center:.topLeading,startRadius:10,endRadius:480)
                RadialGradient(colors:[Color.black.opacity(scheme == .dark ? 0.095:0.06),.clear],center:.bottomTrailing,startRadius:0,endRadius:460)
            }
        }.ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct StudioCardModifier: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.voiceLabSnapshotOpaqueMaterial) private var snapshotOpaque
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        content
            .background {
                shape.fill(scheme == .dark ? Color.white.opacity(reduceTransparency || snapshotOpaque ? 0.10 : 0.047) : Color.white.opacity(reduceTransparency || snapshotOpaque ? 0.9 : 0.53))
            }
            .overlay {
                shape.strokeBorder(LinearGradient(colors:[Color.white.opacity(scheme == .dark ? 0.14:0.85),Color.white.opacity(scheme == .dark ? 0.035:0.22)],startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:0.75)
            }
    }
}

private struct StudioGlassModifier: ViewModifier {
    let radius: CGFloat
    let tint: Color?
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.voiceLabSnapshotOpaqueMaterial) private var snapshotOpaque
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        if reduceTransparency || snapshotOpaque {
            content.background(scheme == .dark ? StudioGlassPalette.ink : Color(nsColor:.windowBackgroundColor),in:shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.14),lineWidth:1))
        } else if #available(macOS 26.0, *) {
            if let tint {
                content.glassEffect(.regular.tint(tint).interactive(interactive),in:shape)
            } else {
                content.glassEffect(.regular.interactive(interactive),in:shape)
            }
        } else {
            content.background(.regularMaterial,in:shape)
                .overlay { shape.fill((tint ?? .clear).opacity(0.20)).allowsHitTesting(false) }
                .overlay { shape.strokeBorder(.white.opacity(0.18),lineWidth:0.8).allowsHitTesting(false) }
        }
    }
}
extension View {
    func studioMonochrome() -> some View {
        self.tint(StudioGlassPalette.controlTint).accentColor(StudioGlassPalette.controlTint)
            .symbolRenderingMode(.monochrome)
    }
    func studioCard(_ radius:CGFloat = 20)->some View{modifier(StudioCardModifier(radius:radius))}
    func studioGlass(_ radius:CGFloat=18,tint:Color?=nil,interactive:Bool=false)->some View{
        modifier(StudioGlassModifier(radius:radius,tint:tint,interactive:interactive))
    }
}

/// Subtle direct-manipulation feedback. Honors Reduce Motion.
struct StudioGlassPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration:Configuration)->some View{
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.965 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(reduceMotion ? nil:.spring(response:0.3,dampingFraction:0.75),value:configuration.isPressed)
    }
}
