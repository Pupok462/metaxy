import SwiftUI

/// The lenses stay in their physical slots. Glyphs move independently, so the
/// drop target keeps its actual shape at every display edge.
struct OrbLayoutEditor: View {
    @ObservedObject var surface: OrbSurface
    let placement: OrbPlacement
    let presentation: (OrbControl) -> (title: String, icon: String, color: Color)
    @Environment(\.accessibilityReduceMotion) private var reduced
    @GestureState private var lift: Lift?

    private struct Lift {
        let control: OrbControl
        var point: CGPoint
        var target: Int?
    }

    private var slots: [OrbControl] { surface.controlOrder }
    private var order: [OrbControl] { surface.draftOrder ?? slots }
    private var radius: CGFloat { placement.radius }
    private var motion: Animation? { reduced ? nil : .spring(response: 0.25, dampingFraction: 0.83) }
    private var transform: CGAffineTransform {
        CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: radius - placement.ringCenter.x, ty: radius + placement.ringCenter.y)
    }

    private func slot(at point: CGPoint) -> Int? {
        placement.control(at: point.applying(transform.inverted())).flatMap { slots.firstIndex(of: $0) }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .local)
            .updating($lift) { event, state, _ in
                guard let start = slot(at: event.startLocation) else { return }
                let target = slot(at: event.location)
                state = Lift(control: order[start], point: event.location, target: target)
            }
            .onEnded { event in
                withAnimation(motion) {
                    if let start = slot(at: event.startLocation), let target = slot(at: event.location) {
                        surface.moveInDraft(order[start], to: target)
                    }
                }
            }
    }

    var body: some View {
        let preview = lift.flatMap { drag in drag.target.map { OrbSurface.moving(drag.control, in: order, to: $0) } } ?? order
        let hitShape = slots.reduce(into: Path()) { path, id in
            if let sector = placement.sectors[id] { path.addPath(sector.applying(transform)) }
        }
        ZStack(alignment: .topLeading) {
            ForEach(slots, id: \.self) { slot in
                if let face = placement.faces[slot]?.applying(transform) {
                    let targeted = lift?.target.map { slots[$0] == slot } ?? false
                    OrbWheelFace(shape: face, selected: targeted || (lift == nil && surface.hovered == slot))
                    face.fill(StudioGlassPalette.icon.opacity(targeted ? 0.22 : 0.035))
                        .animation(motion, value: targeted)
                }
            }
            ForEach(preview, id: \.self) { id in
                if let index = preview.firstIndex(of: id), let symbol = placement.symbols[slots[index]] {
                    let home = symbol.applying(transform)
                    let picked = lift?.control == id
                    let point = picked ? lift?.point ?? home : home
                    let item = presentation(id)
                    if picked, !reduced {
                        // A small bead stays on the receiving lens as the lifted
                        // glyph approaches. Break the neck beyond its elastic reach.
                        let gap = hypot(point.x - home.x, point.y - home.y)
                        if gap > 8 && gap < 46 {
                            let bead = 12 * min(1, (46 - gap) / 15)
                            StickyGlassSilhouette(
                                orb: CGRect(x: home.x - bead / 2, y: home.y - bead / 2, width: bead, height: bead),
                                menu: CGRect(x: point.x - 15, y: point.y - 15, width: 30, height: 30),
                                submenu: .zero, menuRadius: 15)
                                .fill(StudioGlassPalette.icon.opacity(0.24)).allowsHitTesting(false)
                        }
                    }
                    OrbWheelGlyph(control: id, fallback: item.icon,
                        size: placement.disk.size == placement.ringFrame.size ? 16 : 14)
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 1.5, y: 1)
                        .frame(width: 32, height: 32)
                        .background {
                            if picked { OrbWheelFace(shape: Circle(), selected: true) }
                        }
                        .position(point)
                        .animation(picked ? nil : motion, value: home)
                        .zIndex(picked ? 1 : 0)
                }
            }
        }
        .frame(width: radius * 2, height: radius * 2)
        .contentShape(hitShape)
        .gesture(drag)
        .accessibilityRepresentation {
            ForEach(order, id: \.self) { id in
                if let index = order.firstIndex(of: id) {
                    Text(L10n.text(presentation(id).title))
                        .accessibilityValue(L10n.format("Позиция {0} из {1}", String(describing: (index + 1)), String(describing: (order.count))))
                        .accessibilityAdjustableAction { direction in
                            if direction == .increment { surface.moveInDraft(id, to: index + 1) }
                            if direction == .decrement { surface.moveInDraft(id, to: index - 1) }
                        }
                }
            }
        }
    }
}

struct OrbLayoutEditBar: View {
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L10n.text("Перетащи сектора"), systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
            HStack(spacing: 6) {
                Spacer()
                Button(L10n.text("Отмена"), action: cancel).buttonStyle(.plain)
                    .padding(.horizontal, 6)
                Button(action: confirm) {
                    Label(L10n.text("Готово"), systemImage: "checkmark")
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(StudioGlassPalette.icon.opacity(0.18), in: Capsule())
                }.buttonStyle(StudioGlassPressStyle())
            }.font(.system(size: 11, weight: .medium))
        }.padding(.horizontal, 12).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
