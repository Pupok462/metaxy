import SwiftUI

/// Offscreen QA uses the same opaque accessibility material as the live
/// interface. Never change the user's accessibility or widget preferences.
/// Only StudioSnapshots sets this environment flag; normal views default off.
private struct SnapshotOpaqueMaterialKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var voiceLabSnapshotOpaqueMaterial: Bool {
        get { self[SnapshotOpaqueMaterialKey.self] }
        set { self[SnapshotOpaqueMaterialKey.self] = newValue }
    }
}

/// The existing defaults key preserves the widget appearance chosen in older builds.
@propertyWrapper
struct WidgetReduceTransparency: DynamicProperty {
    static let preferenceKey = "studio.widget.followSystemTransparency"
    @Environment(\.accessibilityReduceTransparency) private var systemReduction
    @Environment(\.voiceLabSnapshotOpaqueMaterial) private var snapshotOpaque
    @AppStorage("studio.widget.followSystemTransparency") private var followsSystem = true
    var wrappedValue: Bool { snapshotOpaque || (followsSystem && systemReduction) }
}


/// Liquid glass is the system material alone: refraction, rim light and
/// shadow come from AppKit for the whole joined silhouette. Painted highlights
/// and gradients on top made the surface read as plastic. `studio.glass.lens`
/// ("clear", "regular", "painted") exists for side-by-side checks on screen.
enum OrbGlassLook {
    case clear, regular, painted
    static var current: OrbGlassLook {
        resolve(UserDefaults.standard.string(forKey: "studio.glass.lens"))
    }
    static func resolve(_ stored: String?) -> OrbGlassLook {
        switch stored {
        // Owner's choice 01.12: frosted `.regular` is the default; `.clear`
        // read as too transparent.
        case "clear": return .clear
        case "painted": return .painted
        default: return .regular
        }
    }
    /// Legibility floor under white ink on `.clear`. One value for every
    /// surface so wheel, panels and captions keep the same tone.
    static var dimming: Double {
        let stored = UserDefaults.standard.double(forKey: "studio.glass.dimming")
        return stored > 0 ? min(0.8, stored) : 0.22
    }
}

struct OrbLens<S: Shape>: View {
    let shape: S
    var lit = false
    var tintAmount: CGFloat = 0
    // A joined shape can be animated inside a stable canvas. Preserve the
    // original local rim light instead of stretching its gradient to that canvas.
    var gradientFrame: CGRect? = nil
    var canvasSize: CGSize? = nil
    private var rimStart: UnitPoint {
        guard let f = gradientFrame, let size = canvasSize, size.width > 0, size.height > 0 else { return .topLeading }
        return UnitPoint(x: f.minX / size.width, y: f.minY / size.height)
    }
    private var rimEnd: UnitPoint {
        guard let f = gradientFrame, let size = canvasSize, size.width > 0, size.height > 0 else { return .bottomTrailing }
        return UnitPoint(x: f.maxX / size.width, y: f.maxY / size.height)
    }
    @WidgetReduceTransparency private var reduced: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    // Apply the reading scrim to the whole lens, including the wheel and
    // connecting neck. Captions must not paint a separate card over it.
    private var contrastTone: some View {
        shape.fill(StudioGlassPalette.ink.opacity(contrast == .increased ? 0.94 : 0))
    }

    var body: some View {
        if #available(macOS 26.0,*), !reduced, OrbGlassLook.current != .painted {
            systemGlass
        } else {
            painted
        }
    }

    @available(macOS 26.0,*)
    private var systemGlass: some View {
        let look = OrbGlassLook.current
        return ZStack {
            if canvasSize != nil {
                // macOS 26's native glass flashes its white fallback while a
                // complex effect shape is reallocated on rapid pointer moves.
                // Preserve one immobile native matte surface, animate only
                // its alpha mask; the shared silhouette and rim stay intact.
                Color.clear.glassEffect(look == .clear ? .clear : .regular, in: Rectangle())
                    .mask { shape.fill(.white) }
            } else {
                Color.clear.glassEffect(look == .clear ? .clear : .regular, in: shape)
            }
            if look == .clear {
                shape.fill(.black.opacity(OrbGlassLook.dimming + 0.12 * tintAmount))
            }
            contrastTone
            if lit { shape.fill(.white.opacity(0.07)) }
            // One rim for the whole joined contour: wheel, neck and panels
            // share it, so the join reads as a single drop on dark backdrops.
            shape.stroke(LinearGradient(stops: [
                .init(color: .white.opacity(0.46), location: 0),
                .init(color: .white.opacity(0.12), location: 0.42),
                .init(color: .white.opacity(0.08), location: 0.62),
                .init(color: .white.opacity(0.30), location: 1)
            ], startPoint: rimStart, endPoint: rimEnd), lineWidth: 0.9)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private var painted: some View {
        ZStack {
            if #available(macOS 26.0,*), !reduced {
                Color.clear.glassEffect(.regular,in:shape)
            } else if reduced {
                shape.fill(Color(white: 0.16))
            } else {
                shape.fill(.regularMaterial)
            }
            if tintAmount > 0 {
                // With Reduce Transparency the backing above is opaque. Keep
                // the same ink and edge lighting in both appearances.
                shape.fill(LinearGradient(stops: [
                    .init(color: Color(white: 0.235), location: 0),
                    .init(color: Color(white: 0.145), location: 0.56),
                    .init(color: Color(white: 0.20), location: 1)
                ], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .opacity(tintAmount * (reduced ? 1 : 0.43))
                shape.stroke(LinearGradient(stops: [
                    .init(color: .white.opacity(0.9), location: 0),
                    .init(color: .white.opacity(0.22), location: 0.32),
                    .init(color: .white.opacity(0.08), location: 0.60),
                    .init(color: .white.opacity(0.42), location: 1)
                ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
                    .opacity(tintAmount)
            }
            contrastTone
            shape.fill(LinearGradient(stops:[
                .init(color:.white.opacity(lit ? 0.30 : 0.17),location:0),
                .init(color:.clear,location:0.44),
                .init(color:.black.opacity(0.10),location:0.75),
                .init(color:.white.opacity(0.12),location:1)
            ],startPoint:.topLeading,endPoint:.bottomTrailing))
            // A displaced mask catches the light only along edges facing the light source.
            shape.fill(.white)
                .overlay { shape.fill(.black).offset(x:1.2,y:1.8).blendMode(.destinationOut) }
                .compositingGroup().blur(radius:0.55).opacity(lit ? 0.8 : 0.57)
            shape.fill(.white)
                .overlay { shape.fill(.black).offset(x:-0.7,y:-1).blendMode(.destinationOut) }
                .compositingGroup().blur(radius:0.7).opacity(0.24)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct OrbLensPress: ButtonStyle {
    let direction: CGVector
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduced ? 0.97 : 1)
            .offset(x:configuration.isPressed && !reduced ? -1.4*direction.dx : 0,
                    y:configuration.isPressed && !reduced ? -1.4*direction.dy : 0)
            .animation(reduced ? nil : .easeOut(duration:0.13),value:configuration.isPressed)
    }
}
