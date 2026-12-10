import SwiftUI

/// Two inset wells share the enclosing liquid surface and its connection to the orb.
struct SpeechGlassBlock: ViewModifier {
    var active = false
    var emphasized = false
    @WidgetReduceTransparency private var opaque: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:13,style:.continuous)
        content.background {
            shape.fill(opaque ? Color(white:0.19) : .black.opacity(emphasized ? 0.07 : 0.15))
                .overlay {
                    shape.fill(LinearGradient(colors:[.white.opacity(active ? 0.17 : emphasized ? 0.10 : 0.065),.clear],
                                              startPoint:.topLeading,endPoint:.bottomTrailing))
                }
                .overlay {
                    shape.strokeBorder(LinearGradient(colors:[.white.opacity(emphasized ? 0.55 : 0.25),.white.opacity(emphasized ? 0.26 : 0.09)],
                                                      startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:0.75)
                }
                .allowsHitTesting(false)
        }
    }
}

private final class SpeechHover: ObservableObject {
    @Published var inside = false
}

struct SpeechRowHighlight: ViewModifier {
    var active: Bool
    @StateObject private var hover = SpeechHover()
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.background(.white.opacity(hover.inside && enabled ? 0.11 : active ? 0.065 : 0),
                           in:RoundedRectangle(cornerRadius:8,style:.continuous))
            .contentShape(Rectangle())
            .onHover { hover.inside = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration:0.14),value:hover.inside)
    }
}
