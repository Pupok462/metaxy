import SwiftUI

/// The continuous backdrop in StickyOrbScene supplies the native material.
/// These faces only add surface shading, so they cannot cover the glyph layer.
struct OrbWheelFace<S: Shape>: View {
    let shape: S
    let selected: Bool

    @WidgetReduceTransparency private var reduced: Bool

    var body: some View {
        Group {
            if #available(macOS 26.0,*), !reduced {
                // The scene glass is the face of wheel and panels alike. Only
                // a hairline and the selection are drawn on top of it.
                shape.fill(.white.opacity(selected ? 0.18 : 0.001))
                    .overlay { shape.stroke(.white.opacity(selected ? 0.28 : 0.10), lineWidth: 0.6) }
            } else {
                painted
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var painted: some View {
        shape.fill(LinearGradient(colors: [
            Color(white: selected ? 0.45 : 0.32).opacity(0.82),
            Color(white: selected ? 0.25 : 0.14).opacity(0.78),
            Color(white: selected ? 0.33 : 0.21).opacity(0.78)
        ], startPoint: .topLeading, endPoint: .bottomTrailing))
        .overlay {
            shape.stroke(LinearGradient(colors: [
                .white.opacity(0.55), .white.opacity(0.10), .white.opacity(0.24)
            ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
        }
    }
}

struct OrbSectorInk: View, Equatable {
    let path: Path
    let face: Path
    let selected: Bool
    var guided=false

    var body: some View {
        let box = path.boundingRect
        let local = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -box.minX, ty: box.maxY)
        OrbWheelFace(shape: face.applying(local), selected: selected)
            .overlay { face.applying(local).fill(MetaxyIdentity.activeInk.opacity(guided ? 0.24 : 0)) }
            .background(Color.clear)
            .frame(width: box.width, height: box.height)
            .contentShape(path.applying(local))
    }
}

struct OrbSectorHighlight<Content: View>: View {
    @ObservedObject var hover: OrbHoverSelection
    let control: OrbControl
    let pinned: OrbControl?
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        let selected = (pinned ?? hover.control) == control
        // Input highlighting is immediate. Animating this tiny brightness/
        // glyph change invalidated the glass compositor for every crossed
        // sector; the preview shell and explicit button press still animate.
        content(selected)
    }
}
