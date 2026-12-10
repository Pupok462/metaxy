import SwiftUI

/// Attach glass before painting it. A second lens/window leaves the parent's
/// rim visible through the neck even if both surfaces use the same material.
struct StickyGlassAttachment: Equatable {
    var parent: CGRect
    var child: CGRect
    var parentRadius: CGFloat
    var childRadius: CGFloat
    var startWidth: CGFloat = 13
    var endWidth: CGFloat = 13
    var maximumDistance: CGFloat = .infinity
    var bend: CGFloat = 0

    var bounds: CGRect { parent.union(child) }
    func mapped(_ transform: (CGRect) -> CGRect) -> Self {
        var result = self
        result.parent = transform(parent); result.child = transform(child)
        return result
    }
    /// Glass and ink sample the same source-born pose, including retraction.
    func revealed(in pose: SourceBornMotion.Pose) -> Self? {
        guard pose.retained, !pose.viewport.isEmpty else { return nil }
        var result = self
        result.parent = pose.source; result.child = pose.viewport
        return result
    }
    func joining(_ glass: Path) -> Path {
        guard min(child.width, child.height) > 1 else { return glass }
        let radius = min(childRadius, min(child.width, child.height) / 2)
        var result = glass.union(Path(roundedRect: child, cornerRadius: radius))
        if !parent.isEmpty, let neck = StickyGlassSilhouette.bridge(
            from: parent, radius: min(parentRadius, min(parent.width, parent.height) / 2),
            to: child, radius: radius, startWidth: startWidth, endWidth: endWidth,
            maximumDistance: maximumDistance, bend: bend) {
            result = result.union(neck)
        }
        return result
    }
}

/// One silhouette means refraction, edge highlights and shadows are continuous
/// through the bridge instead of leaving outlines between the joined surfaces.
struct StickyGlassSilhouette: Shape {
    let orb: CGRect
    let menu: CGRect
    let submenu: CGRect
    var menuRadius: CGFloat = 13
    var menuNeckWidth: CGFloat? = nil

    var edgePose: OrbEdgePose? = nil
    var edgePeek: CGFloat = 0
    var jelly = CGVector.zero
    var caption: CGRect = .zero
    var captionStrength: CGFloat = 1
    var drawingOffset: CGPoint = .zero
    var activityScale = CGSize(width: 1, height: 1)
    var attention: CGRect = .zero
    var attentionRadius: CGFloat = 13
    var featureDrops: [CGRect] = []
    var coach: CGRect = .zero
    var coachTarget: CGRect = .zero
    var coachUsesRoot = true
    var coachNeckWidth: CGFloat = 13
    var coachNeckBend: CGFloat = 0
    var coachRootBlend: CGFloat? = nil
    var coachSquash: CGFloat = 0
    var attachments: [StickyGlassAttachment] = []

    var animatableData: AnimatablePair<CGFloat,AnimatablePair<CGFloat,CGFloat>> {
        get { .init(edgePeek,.init(edgePose?.spread ?? 0,edgePose?.pull ?? 0)) }
        set {
            edgePeek = newValue.first
            edgePose?.spread = newValue.second.first
            edgePose?.pull = newValue.second.second
        }
    }

    /// Screen y points up, drawing y points down.
    func softened(_ pose: OrbJellyPose) -> Self {
        var result = self
        result.edgePeek = pose.peek
        result.jelly = CGVector(dx: pose.offset.dx, dy: -pose.offset.dy)
        return result
    }

    /// Place the exact same contour in a fixed host canvas. Native glass
    /// must not be resized/recreated as the sheet grows frame by frame.
    func translated(dx: CGFloat, dy: CGFloat) -> Self {
        // Translate *after* the boolean union. Re-running CoreGraphics' path
        // operations in a different coordinate space can change the tangent
        // rounding on a barely intersecting frame.
        var result = self
        result.drawingOffset.x += dx
        result.drawingOffset.y += dy
        return result
    }

    func path(in rect: CGRect) -> Path {
        var glass = OrbJellyDrop.path(in: orb, offset: jelly)
        var contactOrb = orb
        if let pose = edgePose {
            let edgeFrame = CGRect(x:pose.side == .left ? orb.midX : orb.midX - 72,
                                   y:orb.midY-OrbEdgePose.halfHeight,width:72,height:OrbEdgePose.halfHeight*2)
            glass = OrbEdgeGlass(side:pose.side,spread:pose.spread,pull:pose.pull,peek:edgePeek,lean:pose.lean(jelly),stretch:pose.stretch(jelly)).path(in:edgeFrame)
            // A contact disc sits inside the thickest part of the body. It
            // defines bridge tangents only and never adds a second glass face.
            let rest = OrbEdgePose.depth(peek:edgePeek) / 2
            let r = rest + (StickyOrbGeometry.orbRadius - rest) * (1 - pose.adhesion)
            let inset = pose.glyphInset(peek: edgePeek)
            let cx = orb.midX + pose.side.inward * inset
            let cy = orb.midY + pose.lean(jelly) * inset / pose.reach(peek: edgePeek)
            contactOrb = CGRect(x:cx-r,y:cy-r,width:2*r,height:2*r)
        }
        let transform = CGAffineTransform(translationX: orb.midX, y: orb.midY)
            .scaledBy(x: activityScale.width, y: activityScale.height)
            .translatedBy(x: -orb.midX, y: -orb.midY)
        glass = glass.applying(transform)
        contactOrb = contactOrb.applying(transform)
        for drop in featureDrops + (attention.isEmpty ? [] : [attention]) {
            let radius = drop == attention ? min(attentionRadius, min(drop.width, drop.height)/2) : min(drop.width, drop.height)/2
            glass = StickyGlassAttachment(parent:contactOrb,child:drop,parentRadius:contactOrb.width/2,
                childRadius:radius,startWidth:drop == attention ? 8 : 3.2,endWidth:drop == attention ? 8 : 3.2).joining(glass)
        }
        if menu.width > 1, menu.height > 1 {
            let radius = min(menuRadius, min(menu.width, menu.height) / 2)
            glass = StickyGlassAttachment(parent:contactOrb,child:menu,parentRadius:contactOrb.width/2,
                childRadius:radius,startWidth:menuNeckWidth ?? min(28,orb.width*0.30),
                endWidth:menuNeckWidth ?? min(25,17+max(0,orb.width-40)*0.12)).joining(glass)
        }
        if submenu.width > 1, submenu.height > 1 {
            let radius = min(11, min(submenu.width, submenu.height) / 2)
            glass = StickyGlassAttachment(parent:menu,child:submenu,parentRadius:menuRadius,childRadius:radius).joining(glass)
        }
        if caption.width > 1, caption.height > 1 {
            let radius = min(CaptionStackLayout.cornerRadius, min(caption.width, caption.height) / 2)
            glass = StickyGlassAttachment(parent:captionStrength > 0 ? contactOrb : .zero,child:caption,
                parentRadius:contactOrb.width/2,childRadius:radius,startWidth:min(24,contactOrb.width*0.30)*captionStrength,
                endWidth:17*captionStrength,maximumDistance:CaptionDocking.breakDistance).joining(glass)
        }
        // The shared rim is 0.9 pt even when its fill has collapsed. Cull
        // the sub-rim body and its bridge together so a disappearing capsule
        // cannot leave a long stroked hairline. Motion keeps running unchanged.
        if min(coach.width, coach.height) > 1 {
            let coach = self.coach.insetBy(dx:-self.coach.width * coachSquash * 0.0175,
                                          dy:self.coach.height * coachSquash * 0.0125)
            let coachRadius = min(OrbPanelStyle.corner, min(coach.width, coach.height) / 2)
            // Use the exact production contact disc, including the 17 pt
            // folded edge body. A separate 44 pt target box left a visible gap.
            let target: CGRect
            if let blend = coachRootBlend, !coachTarget.isEmpty {
                target = CGRect(x:coachTarget.minX+(contactOrb.minX-coachTarget.minX)*blend,
                                y:coachTarget.minY+(contactOrb.minY-coachTarget.minY)*blend,
                                width:coachTarget.width+(contactOrb.width-coachTarget.width)*blend,
                                height:coachTarget.height+(contactOrb.height-coachTarget.height)*blend)
            } else { target = coachUsesRoot ? contactOrb : coachTarget }
            let rootAmount = coachRootBlend ?? (coachUsesRoot ? 1 : 0)
            let smallRadius = min(18,min(target.width,target.height)/2)
            let targetRadius = smallRadius + (min(target.width,target.height)/2-smallRadius)*rootAmount
            glass = StickyGlassAttachment(parent:target,child:coach,parentRadius:targetRadius,childRadius:coachRadius,
                startWidth:coachUsesRoot ? min(coachNeckWidth,target.width*0.30) : coachNeckWidth,
                endWidth:coachNeckWidth,bend:coachNeckBend).joining(glass)
        }
        for attachment in attachments { glass = attachment.joining(glass) }
        return drawingOffset == .zero ? glass : glass.applying(CGAffineTransform(translationX: drawingOffset.x, y: drawingOffset.y))
    }

    func rootPath(in rect: CGRect) -> Path {
        var root = self
        root = StickyGlassSilhouette(orb: orb, menu: .zero, submenu: .zero, edgePose: edgePose, edgePeek: edgePeek, jelly: jelly, drawingOffset: drawingOffset, activityScale: activityScale)
        root.attention = .zero; root.featureDrops = []
        return root.path(in: rect)
    }

    private struct Contact {
        let point: CGPoint
        let normal: CGVector
    }

    /// Project onto the actual rounded boundary, rather than its square box.
    private static func contact(on rect: CGRect, radius: CGFloat, toward point: CGPoint) -> Contact {
        let core = rect.insetBy(dx: radius, dy: radius)
        let center = CGPoint(x: min(max(point.x, core.minX), core.maxX),
                             y: min(max(point.y, core.minY), core.maxY))
        let delta = CGVector(dx: point.x - center.x, dy: point.y - center.y)
        let length = hypot(delta.dx, delta.dy)
        let normal = length > 0.001
            ? CGVector(dx: delta.dx / length, dy: delta.dy / length)
            : CGVector(dx: 1, dy: 0)
        return Contact(point: offset(center, along: normal, by: radius), normal: normal)
    }

    private static func offset(_ p: CGPoint, along v: CGVector, by d: CGFloat) -> CGPoint {
        CGPoint(x: p.x + v.dx * d, y: p.y + v.dy * d)
    }

    /// Concave cubic curves form the stretched meniscus. The ends penetrate
    /// both shapes and the union eliminates their internal edges.
    static func bridge(from a: CGRect, radius ar: CGFloat,
                               to b: CGRect, radius br: CGFloat,
                               startWidth: CGFloat, endWidth: CGFloat,
                               maximumDistance: CGFloat = .infinity, bend: CGFloat = 0) -> Path? {
        // Bounding-box containment is not rounded-shape containment: a small
        // diagonal bead may be inside the circle's box but outside its rim.
        // The facing-normal checks below reject actual overlap/containment.
        let facing = contact(on: b, radius: br, toward: CGPoint(x: a.midX, y: a.midY))
        let start = contact(on: a, radius: ar, toward: facing.point)
        let last = contact(on: b, radius: br, toward: start.point)
        let dx = last.point.x - start.point.x, dy = last.point.y - start.point.y
        let distance = hypot(dx, dy)
        // Keep the meniscus through subpixel separation during absorption.
        // A visual-size cutoff disconnected the two surfaces just before
        // contact; only a numerically zero direction needs to be excluded.
        guard distance > 0.000001, distance <= maximumDistance else { return nil }

        let direction = CGVector(dx: dx / distance, dy: dy / distance)
        guard start.normal.dx * direction.dx + start.normal.dy * direction.dy > 0.05,
              last.normal.dx * direction.dx + last.normal.dy * direction.dy < -0.05 else { return nil }
        let transverse = CGVector(dx: -direction.dy, dy: direction.dx)
        let proximity = maximumDistance.isFinite ? max(0, 1 - pow(distance / maximumDistance, 2)) : 1
        let wa = min(startWidth, min(a.width, a.height) * 0.38) * proximity
        let wb = min(endWidth, min(b.width, b.height) * 0.38) * proximity

        // The connector must meet the glass contour tangentially on both
        // sides. A straight cut through the silhouette leaves sharp elbows.
        func join(_ rect: CGRect, radius: CGFloat, center: Contact,
                  width: CGFloat, sign: CGFloat) -> Contact {
            let sample = offset(offset(center.point, along: transverse, by: sign * width),
                                along: center.normal, by: 1)
            return contact(on: rect, radius: radius, toward: sample)
        }
        func tangent(_ normal: CGVector, sign: CGFloat) -> CGVector {
            CGVector(dx: sign * normal.dy, dy: -sign * normal.dx)
        }
        func inside(_ contact: Contact) -> CGPoint {
            offset(contact.point, along: contact.normal, by: -0.45)
        }

        let aTop = join(a, radius: ar, center: start, width: wa, sign: 1)
        let aBottom = join(a, radius: ar, center: start, width: wa, sign: -1)
        let bTop = join(b, radius: br, center: last, width: wb, sign: 1)
        let bBottom = join(b, radius: br, center: last, width: wb, sign: -1)
        // Thin necks need room for both 0.9 pt rims. Limit their inward
        // handles so the glass does not collapse to a stroked hairline.
        func tension(_ width: CGFloat) -> CGFloat {
            min(width * 1.12, 8 + distance * 0.45,
                (width - min(1.6, width * 0.5)) * 4 / 3)
        }
        let aTension = tension(wa)
        let bTension = tension(wb)
        func curved(_ path: inout Path, from p0: CGPoint, to p3: CGPoint, _ p1: CGPoint, _ p2: CGPoint) {
            guard abs(bend) > 0.001 else { path.addCurve(to:p3,control1:p1,control2:p2); return }
            func half(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x:(a.x+b.x)/2,y:(a.y+b.y)/2) }
            let q0=half(p0,p1), q1=half(p1,p2), q2=half(p2,p3)
            let r0=half(q0,q1), r1=half(q1,q2), middle=half(r0,r1)
            // A de Casteljau split keeps the native contact tangents. Move
            // only the middle knot and its two handles: C1 at the bend, and
            // no elbow where the stretched meniscus touches either body.
            let amount = min(max(-distance * 0.24, bend), distance * 0.24)
            let shift = CGVector(dx:transverse.dx * amount,dy:transverse.dy * amount)
            func moved(_ p: CGPoint) -> CGPoint { CGPoint(x:p.x+shift.dx,y:p.y+shift.dy) }
            path.addCurve(to:moved(middle),control1:q0,control2:moved(r0))
            path.addCurve(to:p3,control1:moved(r1),control2:q2)
        }
        var path = Path()
        // Keep the visible curves on the real boundary with its exact
        // tangent. Only the closing caps penetrate the bodies. Moving the
        // curves inside made the union clip them at an angle, leaving elbows.
        path.move(to: aTop.point)
        curved(&path, from:aTop.point, to:bTop.point,
               offset(aTop.point, along:tangent(aTop.normal,sign:1),by:aTension),
               offset(bTop.point, along:tangent(bTop.normal,sign:1),by:-bTension))
        path.addLine(to: inside(bTop))
        path.addLine(to: inside(bBottom))
        path.addLine(to: bBottom.point)
        curved(&path, from:bBottom.point, to:aBottom.point,
               offset(bBottom.point, along:tangent(bBottom.normal,sign:-1),by:-bTension),
               offset(aBottom.point, along:tangent(aBottom.normal,sign:-1),by:aTension))
        path.addLine(to: inside(aBottom))
        path.addLine(to: inside(aTop))
        path.closeSubpath()
        return path
    }
}

/// Screen-local coordinates with the hub at the origin. Grow the near edge
/// into a round bead first, then unfold the panel away from that contact.
enum StickyPreviewMotion {
    static let duration = 0.28
    static let geometry = Animation.smooth(duration: duration, extraBounce: 0)
    // The outer emergence ramp already gates the first reveal. Adding a
    // second 90 ms delay to every identity swap hid the latest preview when
    // crossing sectors and retained many old view graphs at 60 Hz.
    // Keep the shell's original staged geometry and native text size.
    static let inkTransition = AnyTransition.asymmetric(
        insertion: .opacity.animation(.easeOut(duration: 0.10)),
        removal: .opacity.animation(.easeOut(duration: 0.045)))

    static func ramp(_ progress: CGFloat, from start: CGFloat, to end: CGFloat) -> CGFloat {
        let t = min(1, max(0, (progress - start) / (end - start)))
        return t * t * (3 - 2 * t)
    }

    // Finish the surface before revealing native-size ink. The same scalar is
    // traversed backwards on dismissal, so ink leaves before any edge shrinks.
    static let surfaceReady: CGFloat = 0.82
    static func ink(_ progress: CGFloat) -> CGFloat { ramp(progress, from: 0.84, to: 1) }

    static func frame(target: CGRect, radius: CGFloat, progress: CGFloat) -> CGRect {
        guard progress > 0, !target.isEmpty else { return .zero }
        let progress = min(1, progress / surfaceReady)
        guard progress < 1 else { return target }

        // Keep the contact away from a sharp box corner for diagonal menus.
        let inset = min(12, min(target.width, target.height) / 2)
        let inner = target.insetBy(dx: inset, dy: inset)
        let x = min(max(0, inner.minX), inner.maxX)
        let y = min(max(0, inner.minY), inner.maxY)
        let distance = max(0.001, hypot(x, y))
        let nx = x / distance, ny = y / distance
        let contact = CGPoint(x: x - nx * inset, y: y - ny * inset)
        let bead = min(22, target.width, target.height) * ramp(progress, from: 0, to: 0.30)
        let extensionAmount = ramp(progress, from: 0.19, to: 0.98)
        let breadth = ramp(progress, from: 0.29, to: 0.89)
        let width = bead + (target.width - bead) * (abs(nx) >= abs(ny) ? extensionAmount : breadth)
        let height = bead + (target.height - bead) * (abs(nx) >= abs(ny) ? breadth : extensionAmount)
        let travel = ramp(progress, from: 0.09, to: 0.76)
        let seed = radius - 3
        let cx = nx * seed + (contact.x - nx * seed) * travel
        let cy = ny * seed + (contact.y - ny * seed) * travel
        // The bead straddles the rim. At full size the facing edge is fixed
        // to the panel's real attachment, including near a display corner.
        let u = (contact.x - target.minX) / target.width
        let v = (contact.y - target.minY) / target.height
        // Keep the facing attachment fixed as the long axis unfolds. Moving
        // its fraction from the centre to the edge made a wide sheet sweep
        // backwards across Orbiz before returning to its destination.
        let overlap = bead * 0.5 * (1 - extensionAmount)
        return CGRect(x: cx - width * u - nx * overlap,
                      y: cy - height * v - ny * overlap, width: width, height: height)
    }

    /// Content is laid out exactly once at its destination size. Only its
    /// viewport changes during the glass animation, never the glyph scale.
    static func contentFrame(size: CGSize, in viewport: CGRect) -> CGRect {
        CGRect(x: viewport.midX - size.width / 2, y: viewport.midY - size.height / 2,
               width: size.width, height: size.height)
    }

    static func settled(_ viewport: CGRect, for size: CGSize) -> Bool {
        abs(viewport.width - size.width) < 2 && abs(viewport.height - size.height) < 2
    }

    /// Use the painted sheet, not a second spring clock, for its child anchor.
    static func attachment(_ target: CGRect, destination: CGRect, sheet: CGRect) -> CGRect {
        guard !destination.isEmpty, !sheet.isEmpty,
              destination.insetBy(dx:-1,dy:-1).contains(CGPoint(x:target.midX,y:target.midY)) else { return target }
        return CGRect(x:sheet.minX+(target.minX-destination.minX)*sheet.width/destination.width,
                      y:sheet.minY+(target.minY-destination.minY)*sheet.height/destination.height,
                      width:target.width*sheet.width/destination.width,
                      height:target.height*sheet.height/destination.height)
    }
}

/// Replacing a page gives its outgoing and incoming ink separate identities
/// and native-size layouts. In particular, a short source pill must never
/// become the layout proposal for the much taller speech menu.
struct StickyPanelInk<Content: View>: View {
    let content: Content
    let identity: AnyHashable?
    let size: CGSize
    let viewport: CGRect
    let radius: CGFloat
    let animated: Bool
    let interactive: Bool
    let retentionVisible: Bool
    var contentRevision: AnyHashable? = nil
    private struct Snapshot {
        let content: Content
        let identity: AnyHashable
        let size: CGSize
    }
    @State private var retained: Snapshot?

    private var current: Snapshot? {
        identity.map { Snapshot(content: content, identity: $0, size: size) }
    }

    var body: some View {
        // A closing scene already has nil identity and a default menu size.
        // Retain just its last page, until the SAME glass clock hides its ink.
        // Keeping the identity stable avoids a second, earlier removal fade.
        let shown = current ?? (animated && retentionVisible ? retained : nil)
        let nativeFrame = StickyPreviewMotion.contentFrame(size: shown?.size ?? size, in: viewport)
        ZStack {
            if let shown {
                shown.content
                    .frame(width: max(1, nativeFrame.width), height: max(1, nativeFrame.height), alignment: .topLeading)
                    // Keep all nested text/layout updates independent of the shell.
                    .transaction { $0.animation = nil }
                    .id(shown.identity)
                    .transition(animated ? StickyPreviewMotion.inkTransition : .identity)
            }
        }
        .frame(width: max(0, viewport.width), height: max(0, viewport.height))
        .clipShape(RoundedRectangle(cornerRadius: max(0, radius)))
        .contentShape(Rectangle())
        // Child geometry preferences can extend beyond the clip during a
        // transition. Use the actual viewport as the pass-through hit zone.
        .transformPreference(NotebookHitZones.self) { $0.removeAll() }
        .notebookHitZone(enabled: interactive)
        .allowsHitTesting(interactive)
        .accessibilityHidden(!interactive)
        .position(x: viewport.midX, y: viewport.midY)
        .onChange(of: identity, initial: true) { _, _ in
            if let current { retained = current }
            else if !animated || !retentionVisible { retained = nil }
        }
        .onChange(of: size) { _, _ in
            if let current { retained = current }
        }
        .onChange(of: contentRevision) { _, _ in
            if let current { retained = current }
        }
        .onChange(of: retentionVisible) { _, visible in
            if !visible && identity == nil { retained = nil }
        }
        .onChange(of: animated) { _, enabled in
            if !enabled && identity == nil { retained = nil }
        }
    }
}

/// One animation transaction for appearance, switching, nested panels and
/// resizing. All animatable fields retarget on the very same curve.
struct StickySceneTarget: Equatable {
    let menu: CGRect
    let sources: CGRect
    let menuIdentity: AnyHashable?
    let sourcesIdentity: AnyHashable?
    let diameter: CGFloat
    let corner: CGFloat
    let tint: CGFloat
}

/// Geometry is relative to the fixed hub. The enclosing NSPanel may resize
/// without shifting the start/end of the animation.
struct StickyOrbScene<MenuContent: View, SourcesContent: View>: View, Animatable {
    typealias RectVector = AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>>

    var hub: CGPoint
    let canvasSize: CGSize
    var menuRect: CGRect
    var sourceRect: CGRect
    var orbDiameter: CGFloat
    var emergence: CGFloat
    var sourceEmergence: CGFloat = 0
    let menuSize: CGSize
    let sourceSize: CGSize
    let menuIdentity: AnyHashable?
    let sourcesIdentity: AnyHashable?
    let lit: Bool
    let menuContent: MenuContent
    let sourcesContent: SourcesContent
    var menuContentRevision: AnyHashable? = nil
    var menuRadius: CGFloat = 13
    var menuInteractive = true
    var menuNeckWidth: CGFloat? = nil
    var settingsTint: CGFloat = 0
    var animated = true

    var edgePose: OrbEdgePose? = nil
    var edgePeek: CGFloat = 0

    var jelly = OrbJelly.still
    var captionRect: CGRect = .zero
    var captionStrength: CGFloat = 1
    var activity: ActivityOrbVisual? = nil
    var activityMenu = false
    var attentionRect: CGRect = .zero
    var featureDrops: [CGRect] = []
    var rigidRoot = false
    @ObservedObject var coachMotion = FirstLaunchMotion.still
    @ObservedObject var captionMotion = SourceBornMotion.still
    @ObservedObject var attachmentMotion = SourceBornMotion.still
    var coachWorldHub = CGPoint.zero
    var captionWorldHub: CGPoint? = nil
    var attachments: [StickyGlassAttachment] = []

    private static func vector(_ rect: CGRect) -> RectVector {
        .init(.init(rect.midX, rect.midY), .init(rect.width, rect.height))
    }

    private static func rectangle(_ vector: RectVector) -> CGRect {
        let width = max(0, vector.second.first), height = max(0, vector.second.second)
        return CGRect(x: vector.first.first - width / 2, y: vector.first.second - height / 2,
                      width: width, height: height)
    }

    typealias PanelVector = AnimatablePair<AnimatablePair<RectVector, RectVector>, AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>>>
    var animatableData: AnimatablePair<PanelVector, AnimatablePair<RectVector,CGFloat>> {
        get { .init(.init(.init(Self.vector(menuRect), Self.vector(sourceRect)), .init(.init(orbDiameter, emergence), .init(menuRadius, settingsTint))), .init(Self.vector(attentionRect),sourceEmergence)) }
        set {
            let panels = newValue.first
            menuRect = Self.rectangle(panels.first.first)
            sourceRect = Self.rectangle(panels.first.second)
            orbDiameter = max(1, panels.second.first.first)
            emergence = panels.second.first.second
            menuRadius = max(0, panels.second.second.first)
            settingsTint = min(1, max(0, panels.second.second.second))
            attentionRect = Self.rectangle(newValue.second.first)
            sourceEmergence = newValue.second.second
        }
    }

    private func relativeCoach(_ rect: CGRect) -> CGRect {
        guard !rect.isEmpty else { return .zero }
        return CGRect(x:rect.minX-coachWorldHub.x,y:coachWorldHub.y-rect.maxY,width:rect.width,height:rect.height)
    }

    var body: some View {
        let motionPose = coachMotion.pose
        // Motion owns the rendered silhouette, including its absence after
        // withdrawal. Falling back to semantic layout resurrected the empty
        // card at its old site while Orbiz travelled to the screen edge.
        let coachRect = coachMotion.retained ? relativeCoach(motionPose.frame) : .zero
        let requestedCoachTarget = coachMotion.retained ? relativeCoach(motionPose.attachment) : .zero
        let coachUsesRoot = coachMotion.presentation?.usesRoot ?? true
        let viewport=captionMotion.pose.viewport
        let captionHub=captionWorldHub ?? coachWorldHub
        let captionRect = captionMotion.pose.retained ? (viewport.isEmpty ? .zero : CGRect(
            x:viewport.minX-captionHub.x,y:captionHub.y-viewport.maxY,width:viewport.width,height:viewport.height)) : self.captionRect
        let attachments = attachmentMotion === SourceBornMotion.still ? self.attachments : self.attachments.compactMap {
            $0.revealed(in: attachmentMotion.pose)?.mapped {
                CGRect(x:$0.minX-captionHub.x,y:captionHub.y-$0.maxY,width:$0.width,height:$0.height)
            }
        }
        let radius = orbDiameter / 2
        let orb = CGRect(x: -radius, y: -radius, width: orbDiameter, height: orbDiameter)
        // SwiftUI interpolates the destination rect from zero along with
        // emergence. Unweight it before sampling the staged motion. This
        // keeps a reversed hover on its current trajectory without timers.
        let amount = max(0, emergence)
        let destination = amount > 0.0001 ? CGRect(x: menuRect.minX / amount, y: menuRect.minY / amount,
            width: menuRect.width / amount, height: menuRect.height / amount) : .zero
        let sheet = StickyPreviewMotion.frame(target: destination, radius: radius, progress: min(1, amount))
        let sourceAmount=max(0,min(1,sourceEmergence))
        let sourceDestination = sourceAmount > 0.0001 ? CGRect(x:sourceRect.minX/sourceAmount,y:sourceRect.minY/sourceAmount,
            width:sourceRect.width/sourceAmount,height:sourceRect.height/sourceAmount) : .zero
        let sourceSheet=SourceBornGeometry.frame(target:sourceDestination,source:sheet,progress:sourceAmount)
        let sourceInk=StickyPreviewMotion.ink(sourceAmount)
        let coachTarget = coachUsesRoot ? requestedCoachTarget : StickyPreviewMotion.attachment(requestedCoachTarget,destination:destination,sheet:sheet)
        let ink = StickyPreviewMotion.ink(amount)
        let roundness = StickyPreviewMotion.ramp(amount, from: 0.45, to: 0.98)
        let corner = min(menuRadius + (min(sheet.width, sheet.height) / 2 - menuRadius) * (1 - roundness), min(sheet.width, sheet.height) / 2)
        let rootBounds = edgePose.map { CGRect(x:$0.side == .left ? -4 : -72,y:-OrbEdgePose.halfHeight,width:76,height:OrbEdgePose.halfHeight*2) } ?? orb
        let bounds = attachments.reduce(featureDrops.reduce(rootBounds.union(sheet).union(sourceSheet).union(captionRect).union(attentionRect).union(coachRect)) { $0.union($1) }) { $0.union($1.bounds) }
        // Build the exact original local contour first, then move the finished
        // path onto the fixed backing canvas.
        let silhouette = StickyGlassSilhouette(
                orb: orb.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                menu: sheet.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                submenu: sourceSheet.offsetBy(dx: -bounds.minX, dy: -bounds.minY), menuRadius: corner, menuNeckWidth: menuNeckWidth,
                edgePose: edgePose, edgePeek: edgePeek,
                caption: captionRect.isEmpty ? .zero : captionRect.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                captionStrength: captionStrength,
                activityScale: rigidRoot ? CGSize(width: 1, height: 1) : activity?.scale ?? CGSize(width: 1, height: 1),
                attention: attentionRect.isEmpty ? .zero : attentionRect.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                attentionRadius: activityMenu ? 13 : 26,
                featureDrops: featureDrops.map { $0.offsetBy(dx: -bounds.minX, dy: -bounds.minY) },
                coach: coachRect.isEmpty ? .zero : coachRect.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                coachTarget: coachTarget.isEmpty ? .zero : coachTarget.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                coachUsesRoot: coachUsesRoot,
                coachNeckWidth: coachMotion.retained ? motionPose.neckWidth : 13,
                coachNeckBend: coachMotion.retained ? -motionPose.neckBend : 0,
                coachRootBlend:coachMotion.retained ? motionPose.rootBlend : nil,
                coachSquash:coachMotion.retained ? motionPose.squash : 0,
                attachments: attachments.map { $0.mapped { $0.offsetBy(dx: -bounds.minX, dy: -bounds.minY) } })
            .translated(dx: hub.x + bounds.minX, dy: hub.y + bounds.minY)
        // The original rim gradient still spans the actual animated drop,
        // not the host envelope. Only the backing surface has fixed size.
        let rimBounds = bounds.offsetBy(dx: hub.x, dy: hub.y)
        ZStack(alignment: .topLeading) {
            OrbJellyLens(jelly: jelly, silhouette: silhouette, peek: edgePeek > 0.5, lit: lit, tint: settingsTint,
                         gradientFrame: rimBounds, canvasSize: canvasSize)
            // Caption tone belongs to the animated surface, not the ink's
            // full-size layout. Otherwise a second card appears through the
            // growing mask, with square grey corners and clipped first words.
            if !captionRect.isEmpty {
                CaptionSurfaceTone()
                    .frame(width:captionRect.width,height:captionRect.height)
                    .position(x:hub.x+captionRect.midX,y:hub.y+captionRect.midY)
                    .mask {
                        silhouette.path(in: CGRect(origin:.zero,size:canvasSize))
                            .subtracting(silhouette.rootPath(in:CGRect(origin:.zero,size:canvasSize)))
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            // Activity is shown by the hub and controls, never by a perimeter ring.
            StickyPanelInk(content: menuContent, identity: menuIdentity, size: menuSize,
                           viewport: sheet.offsetBy(dx: hub.x, dy: hub.y), radius: corner,
                           animated: animated, interactive: menuInteractive && menuIdentity != nil && StickyPreviewMotion.settled(sheet, for: menuSize),
                           retentionVisible: ink > 0, contentRevision: menuContentRevision)
                .opacity(ink)
            StickyPanelInk(content: sourcesContent, identity: sourcesIdentity, size: sourceSize,
                           viewport: sourceSheet.offsetBy(dx: hub.x, dy: hub.y), radius: 11,
                           animated: animated, interactive: sourcesIdentity != nil && StickyPreviewMotion.settled(sourceSheet, for: sourceSize),
                           retentionVisible: sourceInk > 0)
                .opacity(sourceInk)
        }
    }
}
