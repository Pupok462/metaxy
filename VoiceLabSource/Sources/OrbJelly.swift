import AppKit
import SwiftUI

/// One sample of the soft body. Screen coordinates, y up: `offset` is how far
/// the free end of the jelly trails its root.
struct OrbJellyPose: Equatable {
    var peek: CGFloat = 0
    var offset: CGVector = .zero
    var attachmentOffset: CGVector = .zero
}

/// A damped oscillator. Frame-rate independent through fixed substeps.
struct OrbJellySpring {
    var value: CGFloat = 0
    var velocity: CGFloat = 0
    var target: CGFloat = 0
    let stiffness: CGFloat
    let damping: CGFloat

    mutating func step(_ dt: CGFloat) {
        velocity += ((target - value) * stiffness - velocity * damping) * dt
        value += velocity * dt
    }
    mutating func snap() { value = target; velocity = 0 }
    func settled(_ tolerance: CGFloat) -> Bool {
        abs(value - target) < tolerance && abs(velocity) < tolerance * 12
    }
}

/// Pure physics: what the pointer and the dragging hand do to the jelly.
struct OrbJellyBody {
    static let maxOffset: CGFloat = 11
    static let maxTouch: CGFloat = 10
    static let maxAttachmentOffset: CGFloat = 18
    private static let substep: CGFloat = 1 / 240

    var peek = OrbJellySpring(stiffness: 190, damping: 18)
    // Critical damping (c >= 2 * sqrt(k)): keep the soft drag, but return
    // without crossing the resting contour and ringing after the hand stops.
    var dx = OrbJellySpring(stiffness: 210, damping: 29)
    var dy = OrbJellySpring(stiffness: 210, damping: 29)
    var attachmentX = OrbJellySpring(stiffness: 175, damping: 27)
    var attachmentY = OrbJellySpring(stiffness: 175, damping: 27)
    /// Where the resting pointer draws the surface.
    var touch = CGVector.zero
    private var carried = CGVector.zero, stirred = CGVector.zero
    private var carriedSpeed = CGVector.zero, stirredSpeed = CGVector.zero

    /// The whole drop was moved by the hand; the soft end lags behind it.
    mutating func carry(_ d: CGVector) { carried.dx += d.dx; carried.dy += d.dy }
    /// The pointer moved through the surface and takes it along a little.
    mutating func stir(_ d: CGVector) { stirred.dx += d.dx; stirred.dy += d.dy }

    static func limit(_ v: CGVector, _ bound: CGFloat) -> CGVector {
        let length = hypot(v.dx, v.dy)
        guard length > 0.001 else { return .zero }
        let k = bound * tanh(length / bound) / length
        return CGVector(dx: v.dx * k, dy: v.dy * k)
    }

    mutating func step(_ elapsed: CGFloat) {
        let dt = min(max(elapsed, 0.001), 1 / 30)
        func follow(_ speed: inout CGVector, _ motion: inout CGVector, _ time: CGFloat) {
            let blend = 1 - exp(-dt / time)
            speed.dx += (motion.dx / dt - speed.dx) * blend
            speed.dy += (motion.dy / dt - speed.dy) * blend
            motion = .zero
        }
        follow(&carriedSpeed, &carried, 0.045)
        follow(&stirredSpeed, &stirred, 0.06)
        let pull = Self.limit(CGVector(dx: -carriedSpeed.dx * 0.02 + stirredSpeed.dx * 0.008 + touch.dx,
                                       dy: -carriedSpeed.dy * 0.02 + stirredSpeed.dy * 0.008 + touch.dy), Self.maxOffset)
        dx.target = pull.dx; dy.target = pull.dy
        // Panels have mass of their own. Hover only deforms the orb; moving
        // the group pulls its attached panels, then lets them return home.
        let trail = Self.limit(CGVector(dx: -carriedSpeed.dx * 0.055,
                                       dy: -carriedSpeed.dy * 0.055), Self.maxAttachmentOffset)
        attachmentX.target = trail.dx; attachmentY.target = trail.dy
        var left = dt
        while left > 0.00001 {
            let h = min(Self.substep, left)
            peek.step(h); dx.step(h); dy.step(h)
            attachmentX.step(h); attachmentY.step(h)
            left -= h
        }
    }

    var pose: OrbJellyPose {
        OrbJellyPose(peek: min(1.3, max(-0.2, peek.value)),
                     offset: Self.limit(CGVector(dx: dx.value, dy: dy.value), Self.maxOffset * 1.25),
                     attachmentOffset: Self.limit(CGVector(dx: attachmentX.value, dy: attachmentY.value), Self.maxAttachmentOffset))
    }
    var settled: Bool {
        hypot(carriedSpeed.dx, carriedSpeed.dy) < 2 && hypot(stirredSpeed.dx, stirredSpeed.dy) < 2 &&
            carried == .zero && stirred == .zero &&
            peek.settled(0.004) && dx.settled(0.04) && dy.settled(0.04) &&
            attachmentX.settled(0.04) && attachmentY.settled(0.04)
    }
    mutating func rest() {
        carried = .zero; stirred = .zero; carriedSpeed = .zero; stirredSpeed = .zero
        let pull = Self.limit(touch, Self.maxOffset)
        dx.target = pull.dx; dy.target = pull.dy
        peek.snap(); dx.snap(); dy.snap()
        attachmentX.target = 0; attachmentY.target = 0
        attachmentX.snap(); attachmentY.snap()
    }
}

/// Painted contour, mark and click surface all read this single pose. The
/// display link runs only while something is still moving.
@MainActor
final class OrbJelly: NSObject, ObservableObject {
    static let still = OrbJelly()
    @Published private(set) var pose = OrbJellyPose()
    /// `true` on the last frame of a motion.
    var onFrame: ((Bool) -> Void)?
    @Published private(set) var fileMotion = OrbFileMotion()

    func fileTarget(_ target: OrbFileTarget?) {
        guard target != fileMotion.target else { return }
        fileMotion.target = target
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            _ = fileMotion.step(0, reduced: true)
        } else if driven {
            wake()
        }
    }

    private var body = OrbJellyBody()
    private var link: CADisplayLink?
    private var last: CFTimeInterval?
    private var pointer: CGPoint?

    var driven: Bool { link != nil }
    var moving: Bool { link?.isPaused == false }
    /// Retain the native drag canvas until the last carry frame is painted.
    private(set) var carryingPanels = false
    /// Without a display link (snapshots) the caller's own peek is used.
    func pose(peek: Bool) -> OrbJellyPose { driven ? pose : OrbJellyPose(peek: peek ? 1 : 0) }

    func attach(to view: NSView) {
        link?.invalidate()
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// `pointer` is relative to the visible hub, nil when it is not over it.
    func hover(pointer now: CGPoint?, edge: OrbEdge?, peek: Bool) {
        guard driven else { return }
        let target: CGFloat = peek ? 1 : 0
        var touch = CGVector.zero
        if let now {
            // A dock leans along its wall toward the pointer. A free drop is
            // only drawn slightly, so it never slides out from a click.
            touch = edge != nil
                ? CGVector(dx: 0, dy: OrbJellyBody.maxTouch * tanh(now.y / 42))
                : CGVector(dx: now.x * 0.09, dy: now.y * 0.09)
            if let old = pointer { body.stir(CGVector(dx: now.x - old.x, dy: now.y - old.y)) }
        }
        let stirred = now != nil && pointer != nil && now != pointer
        pointer = now
        guard body.peek.target != target || body.touch != touch || stirred else { return }
        body.peek.target = target
        body.touch = touch
        wake()
    }

    func carry(_ delta: CGVector) {
        guard driven, delta != .zero else { return }
        pointer = nil
        body.touch = .zero
        body.peek.target = 0
        body.carry(delta)
        carryingPanels = true
        wake()
    }

    /// Landing on or leaving the wall leaves the surface ringing.
    func kick(peek: CGFloat = 0, offset: CGVector = .zero) {
        guard driven else { return }
        body.peek.velocity += peek
        body.dx.velocity += offset.dx
        body.dy.velocity += offset.dy
        wake()
    }

    private func wake() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            body.touch = .zero
            body.rest()
            finish()
            return
        }
        if link?.isPaused == true { last = nil; link?.isPaused = false }
    }

    private func finish() {
        link?.isPaused = true
        carryingPanels = false
        if pose != body.pose { pose = body.pose }
        onFrame?(true)
    }

    @objc private func tick(_ link: CADisplayLink) {
        let elapsed = last.map { link.timestamp - $0 } ?? link.duration
        last = link.timestamp
        var fileMoving = false
        if fileMotion.ready > 0 || fileMotion.target != nil {
            fileMoving = fileMotion.step(CGFloat(elapsed), reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            body.touch = .zero; body.rest(); finish(); return
        }
        body.step(CGFloat(elapsed))
        guard fileMoving || !body.settled else { body.rest(); finish(); return }
        pose = body.pose
        onFrame?(false)
    }
}

/// The free drop: the trailing side is drawn into a soft tail, the leading
/// side stays on the circle so the mark keeps its clearance.
enum OrbJellyDrop {
    static let tail: CGFloat = 0.62
    static func path(in orb: CGRect, offset: CGVector) -> Path {
        let length = hypot(offset.dx, offset.dy)
        guard length > 0.05 else { return Path(ellipseIn: orb) }
        let r = orb.width / 2
        let s = min(1, length / r)
        let ux = offset.dx / length, uy = offset.dy / length
        var path = Path()
        for index in 0..<72 {
            let angle = CGFloat(index) / 72 * 2 * .pi
            let u = cos(angle)
            let back = (1 + u) / 2
            let along = r * (u + s * tail * back * back)
            let across = r * sin(angle) * (1 - s * 0.20 * back)
            let p = CGPoint(x: orb.midX + ux * along - uy * across, y: orb.midY + uy * along + ux * across)
            if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        return path
    }
}

/// Keeps the per-frame work to the glass itself; the rest of the panel does
/// not observe the jelly.
struct OrbJellyLens: View {
    @ObservedObject var jelly: OrbJelly
    let silhouette: StickyGlassSilhouette
    let peek: Bool
    let tint: CGFloat
    let gradientFrame: CGRect
    let canvasSize: CGSize

    var body: some View {
        let pose = jelly.pose(peek: peek)
        let motion = jelly.fileMotion
        let shape = silhouette.softened(pose, file: motion)
        let glass = shape.path(in: CGRect(origin: .zero, size: canvasSize))
        let hub = CGPoint(x: shape.orb.midX + shape.drawingOffset.x, y: shape.orb.midY + shape.drawingOffset.y)
        let tip = motion.tip(at: hub, radius: shape.orb.width / 2, docked: shape.edgePose != nil)
        // One path and one lens identity through docking and tear-off: native
        // glass recreated at the moment of release flashes.
        OrbLens(shape: glass,
                tintAmount: tint, gradientFrame: gradientFrame, canvasSize: canvasSize)
            .frame(width: canvasSize.width, height: canvasSize.height)
            .overlay {
                if motion.amount > 0 {
                    let blue = MetaxyIdentity.activeInk
                    let light = RadialGradient(colors: [blue, blue.opacity(0.76), .clear],
                        center: UnitPoint(x: tip.x / max(1, canvasSize.width), y: tip.y / max(1, canvasSize.height)),
                        startRadius: 0, endRadius: 32)
                    glass.fill(light).opacity(0.38 * motion.amount)
                    glass.stroke(light, lineWidth: 1.2).opacity(motion.amount)
                }
            }
            .allowsHitTesting(false)
    }
}

/// The mark rides the same jelly, fitted into the contour it is drawn on.
struct OrbJellyMark<Mark: View>: View {
    @ObservedObject var jelly: OrbJelly
    let hub: CGPoint
    let worldHub: CGPoint
    let pose: OrbEdgePose?
    let radial: Bool
    let peek: Bool
    let screen: CGRect
    let size: CGFloat
    let recording: Bool
    @ViewBuilder let mark: (CGFloat) -> Mark

    var body: some View {
        let soft = jelly.pose(peek: peek)
        let brand = OrbHubInkLayout.make(hub: worldHub, pose: pose, radial: radial, peek: peek, screen: screen,
                                         jelly: radial ? nil : soft)
        ZStack {
            mark(brand.width).opacity(1 - jelly.fileMotion.ready)
            if jelly.fileMotion.ready > 0 {
                OrbFileGlyph(motion: jelly.fileMotion, width: brand.width)
                if recording {
                    OrbRecordingDot(width: brand.width).opacity(jelly.fileMotion.ready)
                }
            }
        }
            .frame(width: size, height: size)
            .position(x: hub.x + brand.center.x - worldHub.x, y: hub.y + worldHub.y - brand.center.y)
    }
}
