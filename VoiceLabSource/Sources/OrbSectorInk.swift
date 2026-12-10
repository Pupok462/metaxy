import SwiftUI

/// The continuous backdrop in StickyOrbScene supplies the native material.
/// These faces only add surface shading, so they cannot cover the glyph layer.
struct OrbWheelFace<S: Shape>: View {
    let shape: S
    let selected: Bool

    var body: some View {
        // OrbLens owns the backdrop and outer rim in every material mode,
        // including Reduce Transparency. Keep only dividers and selection
        // here so the wheel cannot replace that shared face with another grey.
        shape.fill(.white.opacity(selected ? 0.18 : 0.001))
            .overlay { shape.stroke(.white.opacity(selected ? 0.28 : 0.10), lineWidth: 0.6) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        // An open page is navigation state, not a pressed sector. Only the
        // physical pointer supplies transient feedback, also beside a drawer.
        let selected = hover.pointer == control
        // Input highlighting is immediate. Animating this tiny brightness/
        // glyph change invalidated the glass compositor for every crossed
        // sector; the preview shell and explicit button press still animate.
        content(selected)
    }
}
