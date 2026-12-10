import AppKit
import SwiftUI

enum FirstLaunchMotionPhase: String { case hidden, emerging, moving, resting, closing }

/// The rendered body is independent of the semantic tour state. Changing a
/// step changes spring targets; it never replaces a flight already in progress.
struct FirstLaunchMotionPose: Equatable {
    var frame = CGRect.zero
    var unfold: CGFloat = 0
    var inkOpacity: CGFloat = 0
    var neckWidth: CGFloat = 13
    var neckBend: CGFloat = 0
    var interactive = false
    var attachment = CGRect.zero
    var rootBlend: CGFloat = 0
    var squash: CGFloat = 0
}

struct FirstLaunchMotionBody {
    var x = OrbJellySpring(stiffness: 116, damping: 20)
    var y = OrbJellySpring(stiffness: 116, damping: 20)
    var width = OrbJellySpring(stiffness: 160, damping: 23)
    var height = OrbJellySpring(stiffness: 142, damping: 22)
    var unfold = OrbJellySpring(stiffness: 145, damping: 23)
    var neckWidth = OrbJellySpring(value:13, target:13, stiffness:180, damping:25)
    var neckBend = OrbJellySpring(stiffness:150, damping:23)
    var attachmentX = OrbJellySpring(stiffness:150,damping:24)
    var attachmentY = OrbJellySpring(stiffness:150,damping:24)
    var attachmentWidth = OrbJellySpring(stiffness:150,damping:24)
    var attachmentHeight = OrbJellySpring(stiffness:150,damping:24)
    var rootBlend = OrbJellySpring(stiffness:150,damping:24)
    var pulse = OrbJellySpring(stiffness:180,damping:19)
    private(set) var phase = FirstLaunchMotionPhase.hidden
    private(set) var destination = CGRect.zero
    private(set) var target = CGRect.zero
    private(set) var screen = CGRect.zero
    private(set) var dragging = false
    private(set) var entryEdge = OrbEdge.left
    private(set) var age: CGFloat = 0
    private var idleTime: CGFloat = 0
    private var opening = false
    private var retracting = false
    private var idleAllowed = true
    private var breath = OrbJellySpring(stiffness:20,damping:9)
    private enum Route { case direct, lift, cross, land }
    private var route = Route.direct
    private var routeY: CGFloat = 0
    private var routeHoldX: CGFloat = 0
    private var obstacle: CGRect?
    private var routeHalfWidth: CGFloat = 0
    private var routeHalfHeight: CGFloat = 0

    /// Includes the corridor once, at semantic retarget time. The native
    /// compositor does not resize its window on each waypoint/physics frame.
    var travelEnvelope: CGRect {
        guard route != .direct else { return destination }
        let a = CGRect(x:routeHoldX-routeHalfWidth,y:routeY-routeHalfHeight,
                       width:routeHalfWidth*2,height:routeHalfHeight*2)
        let b = a.offsetBy(dx:destination.midX-routeHoldX,dy:0)
        return destination.union(a).union(b)
    }

    static func ramp(_ value: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
        let t = min(1, max(0, (value - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    mutating func retarget(frame: CGRect, target: CGRect, screen: CGRect,
                          dragging: Bool = false, reduceMotion: Bool = false, usesRoot: Bool = false,
                          obstacle: CGRect? = nil) {
        guard frame.width > 0, frame.height > 0 else { return }
        // An interrupted entrance continues with its current volume and
        // momentum. A new destination must not keep the old growth schedule
        // or bypass the same protected-wheel route used by settled steps.
        if opening && frame != destination { opening = false }
        if retracting { setBodyResponse(stiffness:150,damping:25); retracting=false }
        self.screen = screen; self.target = target; self.dragging = dragging
        destination = frame
        if phase == .hidden {
            if frame.maxX <= target.minX { entryEdge = .left }
            else if frame.minX >= target.maxX { entryEdge = .right }
            else { entryEdge = abs(frame.midX-screen.minX) <= abs(screen.maxX-frame.midX) ? .left : .right }
            let seedX = entryEdge == .left ? screen.minX - 8 : screen.maxX + 8
            x.value = seedX; y.value = min(max(frame.midY, screen.minY + 22), screen.maxY - 22)
            width.value = 20; height.value = 28; unfold.value = 0
            x.velocity = 0; y.velocity = 0; width.velocity = 0; height.velocity = 0; unfold.velocity = 0
            age = 0; idleTime = 0; opening = true; phase = .emerging
            attachmentX.value = target.midX; attachmentY.value = target.midY
            attachmentWidth.value = target.width; attachmentHeight.value = target.height
            rootBlend.value = usesRoot ? 1 : 0
        } else if phase == .closing {
            // Reversing a close retains every component of momentum.
            opening = false; phase = .moving
        } else if !settled { phase = opening ? .emerging : .moving }
        else { phase = .moving }
        x.target = frame.midX; y.target = frame.midY
        width.target = frame.width; height.target = frame.height; unfold.target = 1
        attachmentX.target = target.midX; attachmentY.target = target.midY
        attachmentWidth.target = target.width; attachmentHeight.target = target.height
        rootBlend.target = usesRoot ? 1 : 0
        planRoute(around:obstacle)
        if reduceMotion { snap() }
    }

    private static func segment(_ a: CGPoint, _ b: CGPoint, intersects rect: CGRect) -> Bool {
        var low: CGFloat = 0, high: CGFloat = 1
        for (start,delta,minValue,maxValue) in [
            (a.x,b.x-a.x,rect.minX,rect.maxX),(a.y,b.y-a.y,rect.minY,rect.maxY)
        ] {
            if abs(delta) < 0.00001 {
                if start < minValue || start > maxValue { return false }
            } else {
                let v1 = (minValue-start)/delta, v2 = (maxValue-start)/delta
                low = max(low,min(v1,v2)); high = min(high,max(v1,v2))
                if low > high { return false }
            }
        }
        return true
    }

    private mutating func planRoute(around body: CGRect?) {
        route = .direct; obstacle = body
        guard let body, !body.isEmpty else { return }
        routeHalfWidth = max(width.value,destination.width)/2
        routeHalfHeight = max(height.value,destination.height)/2
        let avoid = body.insetBy(dx:-routeHalfWidth-8,dy:-routeHalfHeight-8)
        let start = CGPoint(x:x.value,y:y.value)
        let finish = CGPoint(x:destination.midX,y:destination.midY)
        guard !avoid.contains(start), !avoid.contains(finish),
              Self.segment(start,finish,intersects:avoid) else { return }
        let safe = screen.insetBy(dx:16,dy:16)
        let top = body.maxY + routeHalfHeight + 12
        let bottom = body.minY - routeHalfHeight - 12
        var candidates = [CGFloat]()
        if top + routeHalfHeight <= safe.maxY { candidates.append(top) }
        if bottom - routeHalfHeight >= safe.minY { candidates.append(bottom) }
        guard let corridor = candidates.min(by:{ abs($0-start.y)+abs($0-finish.y) < abs($1-start.y)+abs($1-finish.y) }) else { return }
        routeY = corridor; routeHoldX = x.value; route = .lift
        x.target = routeHoldX; y.target = routeY
    }

    private mutating func advanceRoute() {
        guard let obstacle else { return }
        switch route {
        case .direct: break
        case .lift:
            let clear = routeY > obstacle.midY
                ? y.value-routeHalfHeight > obstacle.maxY+8
                : y.value+routeHalfHeight < obstacle.minY-8
            if clear { route = .cross; x.target = destination.midX }
        case .cross:
            let clear = destination.midX > obstacle.midX
                ? x.value-routeHalfWidth > obstacle.maxX+8
                : x.value+routeHalfWidth < obstacle.minX-8
            if clear { route = .land; y.target = destination.midY }
        case .land:
            if x.settled(0.06) && y.settled(0.06) { route = .direct }
        }
    }

    /// Equal response for position and size makes the whole silhouette flow
    /// into its parent. Independent size/position responses left a tiny bead
    /// at the old card site with a long, nearly invisible neck behind it.
    /// Retuning changes only forces, never the current position or momentum.
    private mutating func setBodyResponse(stiffness: CGFloat, damping: CGFloat) {
        func tuned(_ spring: OrbJellySpring) -> OrbJellySpring {
            OrbJellySpring(value:spring.value,velocity:spring.velocity,target:spring.target,
                           stiffness:stiffness,damping:damping)
        }
        x=tuned(x); y=tuned(y); width=tuned(width); height=tuned(height); unfold=tuned(unfold)
    }

    mutating func retractIntoAttachment(reduceMotion: Bool = false) {
        guard phase != .hidden else { return }
        opening = false; retracting = true; phase = .closing; route = .direct
        setBodyResponse(stiffness:150,damping:25)
        x.target = target.midX; y.target = target.midY
        width.target = 0; height.target = 0; unfold.target = 0
        if reduceMotion { snap() }
    }

    mutating func unfoldFromAttachment(frame: CGRect, target: CGRect, screen: CGRect,
                               usesRoot: Bool, reduceMotion: Bool) {
        // Called only after the previous silhouette has fully disappeared.
        self = FirstLaunchMotionBody()
        retarget(frame:frame,target:target,screen:screen,reduceMotion:reduceMotion,usesRoot:usesRoot)
        guard !reduceMotion else { return }
        setBodyResponse(stiffness:150,damping:25)
        x.value = target.midX; x.target = frame.midX
        y.value = target.midY; y.target = frame.midY
        width.value = 0; height.value = 0; unfold.value = 0
        width.target = frame.width; height.target = frame.height
        opening = false; phase = .emerging
    }

    mutating func close(reduceMotion: Bool = false) {
        retractIntoAttachment(reduceMotion:reduceMotion)
    }

    mutating func setIdleAllowed(_ allowed: Bool) { idleAllowed = allowed }
    mutating func press() {
        guard phase != .hidden else { return }
        pulse.velocity = min(12,pulse.velocity + 9)
    }

    /// The hand carries the whole coordinate system, while relative spring
    /// velocity continues unchanged. A bounded reaction leaves a few points
    /// of mass behind the hand instead of a world-space 100 pt chase.
    mutating func carry(_ delta: CGVector) {
        guard phase != .hidden, phase != .closing else { return }
        x.value += delta.dx; x.target += delta.dx
        y.value += delta.dy; y.target += delta.dy
        destination = destination.offsetBy(dx:delta.dx,dy:delta.dy)
        target = target.offsetBy(dx:delta.dx,dy:delta.dy)
        attachmentX.value += delta.dx; attachmentX.target += delta.dx
        attachmentY.value += delta.dy; attachmentY.target += delta.dy
        routeHoldX += delta.dx; routeY += delta.dy
        obstacle = obstacle?.offsetBy(dx:delta.dx,dy:delta.dy)
        // Per-distance impulse keeps the lag independent of event frequency;
        // even a 4000 pt/s drag leaves less than 18 pt of relative motion.
        let reaction = OrbJellyBody.limit(CGVector(dx:-delta.dx * 0.3,dy:-delta.dy * 0.3),20)
        x.velocity += reaction.dx; y.velocity += reaction.dy
        phase = .moving
    }

    var speed: CGFloat { hypot(x.velocity, y.velocity) }
    var settled: Bool {
        route == .direct && x.settled(0.06) && y.settled(0.06) && width.settled(0.06) && height.settled(0.06) && unfold.settled(0.002)
    }

    private mutating func snap() {
        if phase != .closing {
            x.target = destination.midX; y.target = destination.midY
            width.target = destination.width; height.target = destination.height; unfold.target = 1
        }
        x.snap(); y.snap(); width.snap(); height.snap(); unfold.snap()
        attachmentX.snap(); attachmentY.snap(); attachmentWidth.snap(); attachmentHeight.snap(); rootBlend.snap()
        neckWidth.target = 13; neckBend.target = 0
        neckWidth.snap(); neckBend.snap()
        breath.target = 0; breath.snap()
        pulse.target = 0; pulse.snap()
        opening = false; idleTime = 0; route = .direct
        phase = phase == .closing ? .hidden : .resting
    }

    mutating func step(_ elapsed: CGFloat, reduceMotion: Bool = false) {
        guard phase != .hidden else { return }
        if reduceMotion { snap(); return }
        let dt = min(max(elapsed, 0), 0.1)
        var left = dt
        while left > 0.000001 {
            let h = min(CGFloat(1) / 240, left)
            age += h; idleTime += h
            if opening {
                // Longitudinal stretch leads the cross-sectional volume.
                // This reads as a bud being drawn out of the wall, not a
                // small rectangular card scaling uniformly from its centre.
                width.target = 64 + (destination.width - 64) * Self.ramp(age, 0.075, 0.24)
                height.target = 28 + (destination.height - 28) * Self.ramp(age, 0.16, 0.34)
                if age >= 0.34 { opening = false }
            }
            x.step(h); y.step(h); width.step(h); height.step(h); unfold.step(h)
            advanceRoute()
            attachmentX.step(h); attachmentY.step(h); attachmentWidth.step(h); attachmentHeight.step(h); rootBlend.step(h)
            let dx = x.value - target.midX, dy = y.value - target.midY
            let length = max(1,hypot(dx,dy))
            let transverse = (-x.velocity * dy + y.velocity * dx) / length
            neckBend.target = 12 * tanh(-transverse * 0.025 / 12)
            let stretch = max(0,length-hypot(destination.midX-target.midX,destination.midY-target.midY))
            neckWidth.target = max(6,13/sqrt(1+stretch/70))
            neckBend.step(h); neckWidth.step(h)
            breath.target = idleAllowed ? 1 : 0; breath.step(h)
            pulse.step(h)
            left -= h
        }
        if retracting && width.value < 0.5 && height.value < 0.5 && unfold.value < 0.003 &&
            hypot(x.value-target.midX,y.value-target.midY)<0.5 {
            snap(); return
        }
        if settled && !opening {
            if phase == .closing { snap() }
            else { phase = .resting }
        } else if phase != .closing { phase = opening ? .emerging : .moving }
    }

    var pose: FirstLaunchMotionPose {
        guard phase != .hidden else { return .init() }
        let w = max(0.001, width.value), h = max(0.001, height.value)
        let volume = min(w / max(1, destination.width), h / max(1, destination.height))
        let ink = Self.ramp(min(unfold.value, volume), 0.76, 0.995)
        // Idle breath deforms only the glass neck. Text and click targets
        // stay still; all positional movement comes from real inertia.
        let idle = sin(idleTime * 1.04) * 0.55 * breath.value * Self.ramp(age,0.7,1.4)
        let bend = neckBend.value + idle
        let neck = min(max(6,min(13,neckWidth.value)), min(w,h)*0.25)
        return .init(frame: CGRect(x: x.value - w / 2, y: y.value - h / 2, width: w, height: h),
                     unfold: min(1, max(0, unfold.value)), inkOpacity: ink,
                     neckWidth: neck, neckBend: bend,
                     interactive: phase != .closing && route == .direct && ink > 0.98 && speed < 80 && !dragging,
                     attachment:CGRect(x:attachmentX.value-max(1,attachmentWidth.value)/2,
                                       y:attachmentY.value-max(1,attachmentHeight.value)/2,
                                       width:max(1,attachmentWidth.value),height:max(1,attachmentHeight.value)),
                     rootBlend:min(1,max(0,rootBlend.value)),squash:min(0.7,max(-0.3,pulse.value)))
    }
}

/// A separate display-link lane: no tour measurement, step update or native
/// window resize is performed on a physics frame.
@MainActor final class FirstLaunchMotion: NSObject, ObservableObject {
    static let still = FirstLaunchMotion()
    @Published private(set) var pose = FirstLaunchMotionPose()
    @Published private(set) var presentation: FirstLaunchCoachPresentation?
    @Published private(set) var previousPresentation: FirstLaunchCoachPresentation?
    private(set) var body = FirstLaunchMotionBody()
    private(set) var envelope = CGRect.zero
    var onEnvelopeChange: (() -> Void)?
    private var link: CADisplayLink?
    private var last: CFTimeInterval?
    private var closing = false
    private var pending: (value: FirstLaunchCoachPresentation, screen: CGRect, dragging: Bool, root: CGRect?)?
    private var afterWithdrawal: (() -> Void)?
    var isWithdrawing: Bool { afterWithdrawal != nil }
    /// A semantic fold can retain the old body's drag pose until it finishes.
    /// Compare new requests with the accepted destination, not that old pose.
    var requestedDragging: Bool { pending?.dragging ?? body.dragging }
    private var wasResting = false
    private var preferenceObserver: NSObjectProtocol?
    private var inkAge: CGFloat = 1
    var inkFadeIn: CGFloat { FirstLaunchMotionBody.ramp(inkAge,0,0.10) }
    var inkFadeOut: CGFloat { 1 - FirstLaunchMotionBody.ramp(inkAge,0,0.045) }
    /// An isolated QA fixture can exercise the preference without changing
    /// the user's macOS accessibility setting.
    var reducedMotionOverride: Bool?
    var clockRunning: Bool { link?.isPaused == false }
    private var reducedMotion: Bool { reducedMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var retained: Bool { presentation != nil }
    var renderedFrame: CGRect { pose.frame }
    var animating: Bool { body.phase != .hidden && body.phase != .resting }

    override init() {
        super.init()
        preferenceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.preferenceChanged() }
            }
    }

    func attach(to view: NSView) {
        link?.invalidate()
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func retarget(_ value: FirstLaunchCoachPresentation?, screen: CGRect, dragging: Bool, root: CGRect? = nil) {
        // Closing/pausing invalidates a semantic withdrawal, but keeps its
        // current fold and velocity. A following resume can become pending.
        if value == nil { afterWithdrawal = nil }
        guard afterWithdrawal == nil else { return }
        guard let value else {
            pending = nil
            guard retained else { return }
            closing = true; body.retractIntoAttachment(reduceMotion:reducedMotion)
            pose = body.pose
            if body.phase == .hidden { finishWithdrawal(); return }
            last = nil; link?.isPaused = false
            return
        }
        if let old = presentation, !reducedMotion {
            let moved = hypot(value.frame.midX-old.frame.midX,value.frame.midY-old.frame.midY)>32
            let resized = abs(value.frame.width-old.frame.width)>8 || abs(value.frame.height-old.frame.height)>8
            // A dragged group remains one live body. Semantic relocation is
            // staged; repeated requests only replace the invisible destination.
            if pending != nil || (!dragging && (old.identity != value.identity || moved || resized)) {
                pending = (value,screen,dragging,root)
                if body.phase != .closing { body.retractIntoAttachment() }
                pose = body.pose; last = nil; link?.isPaused = false
                return
            }
        }
        apply(value,screen:screen,dragging:dragging,root:root)
    }

    private func apply(_ value: FirstLaunchCoachPresentation, screen: CGRect, dragging: Bool, root: CGRect?) {
        let fresh = presentation == nil || body.phase == .hidden
        presentation = value; previousPresentation = nil; inkAge = 1
        closing = false; pending = nil
        let target = value.usesRoot ? (root ?? value.target ?? value.frame) : (value.target ?? value.frame)
        if fresh {
            body.unfoldFromAttachment(frame:value.frame,target:target,screen:screen,usesRoot:value.usesRoot,reduceMotion:reducedMotion)
        } else {
            body.retarget(frame:value.frame,target:target,screen:screen,dragging:dragging,
                          reduceMotion:reducedMotion,usesRoot:value.usesRoot,obstacle:root)
        }
        pose = body.pose
        envelope = value.frame.union(pose.frame).insetBy(dx:-28,dy:-28).intersection(screen)
        wasResting = body.phase == .resting
        last = nil; link?.isPaused = reducedMotion
    }

    func withdraw(_ completion: @escaping () -> Void) {
        pending = nil; afterWithdrawal = completion
        guard retained else { finishWithdrawal(); return }
        closing = true; body.retractIntoAttachment(reduceMotion:reducedMotion)
        pose = body.pose
        if body.phase == .hidden { finishWithdrawal(); return }
        last = nil; link?.isPaused = false
    }

    private func finishWithdrawal() {
        let next = pending, completion = afterWithdrawal
        pending = nil; afterWithdrawal = nil
        clear()
        if let next { apply(next.value,screen:next.screen,dragging:next.dragging,root:next.root); onEnvelopeChange?() }
        completion?()
    }

    func carry(_ delta: CGVector) {
        body.carry(delta)
        if reducedMotion { body.step(0,reduceMotion:true) }
        pose = body.pose
        if retained { last = nil; link?.isPaused = reducedMotion }
    }

    func press() {
        guard !reducedMotion else { return }
        body.press(); last = nil; link?.isPaused = false
    }

    func preferenceChanged() {
        guard retained else { return }
        if reducedMotion {
            if let next = pending {
                pending = nil; body = FirstLaunchMotionBody(); presentation = nil
                apply(next.value,screen:next.screen,dragging:next.dragging,root:next.root)
                onEnvelopeChange?(); return
            }
            inkAge = 1; previousPresentation = nil
            body.step(0,reduceMotion:true); pose = body.pose
            if body.phase == .hidden { finishWithdrawal(); return }
            envelope = body.destination.insetBy(dx:-18,dy:-18).intersection(body.screen)
            link?.isPaused = true; onEnvelopeChange?()
        } else { last = nil; link?.isPaused = false }
    }

    private func clear() {
        link?.isPaused = true; presentation = nil; previousPresentation = nil; pose = .init(); envelope = .zero
        closing = false; onEnvelopeChange?()
    }

    @objc private func tick(_ link: CADisplayLink) {
        let dt = last.map { link.timestamp - $0 } ?? link.duration
        last = link.timestamp
        let reduced = reducedMotion
        if reduced { inkAge = 1; previousPresentation = nil }
        else { inkAge += CGFloat(min(0.1,max(0,dt))) }
        if inkAge >= 0.10, previousPresentation != nil { previousPresentation = nil }
        if let card = presentation {
            body.setIdleAllowed(!card.frame.contains(NSEvent.mouseLocation))
        }
        body.step(CGFloat(dt), reduceMotion: reduced)
        pose = body.pose
        // Once the remaining silhouette is wholly inside its opaque parent,
        // its invisible spring tail must not delay the next semantic step.
        if body.phase == .closing, pose.inkOpacity == 0,
           body.target.insetBy(dx:2,dy:2).contains(pose.frame) { finishWithdrawal(); return }
        if body.phase == .hidden { finishWithdrawal(); return }
        let resting = body.phase == .resting
        if resting && !wasResting {
            envelope = body.destination.insetBy(dx: -18, dy: -18).intersection(body.screen)
            onEnvelopeChange?()
        }
        wasResting = resting
        link.preferredFrameRateRange = CAFrameRateRange(minimum: resting ? 20 : 30,
                                                        maximum: resting ? 30 : 120,
                                                        preferred: resting ? 30 : 60)
        if reduced { link.isPaused = true }
    }
}

/// Native-size ink is clipped by the growing body; glyphs are never stretched.
struct FirstLaunchCoachInk: View {
    @ObservedObject var motion: FirstLaunchMotion
    let canvas: CGRect
    var body: some View {
        if let card = motion.presentation {
            let pose = motion.pose
            ZStack(alignment:.topLeading) {
                if let old = motion.previousPresentation {
                    old.content.frame(width:old.frame.width,height:old.frame.height,alignment:.topLeading)
                        .opacity(motion.inkFadeOut)
                        .allowsHitTesting(false).disabled(true).accessibilityHidden(true)
                }
                card.content
                    .frame(width:card.frame.width,height:card.frame.height,alignment:.topLeading)
                    .opacity(motion.inkFadeIn)
                    .transaction { $0.animation = nil }
                    .id(card.identity)
            }
                .frame(width: pose.frame.width, height: pose.frame.height, alignment: .topLeading)
                .clipped()
                .opacity(pose.inkOpacity)
                .allowsHitTesting(pose.interactive)
                .disabled(!pose.interactive).accessibilityHidden(!pose.interactive)
                .notebookHitZone(enabled:pose.interactive)
                .position(x: pose.frame.midX - canvas.minX, y: canvas.maxY - pose.frame.midY)
        }
    }
}
