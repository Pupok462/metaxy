import AppKit
import SwiftUI
import QuartzCore

private final class OrbizBirthInk: NSView {
    override var isFlipped: Bool { true }
}

/// The accepted two-body simulation, revealed from the physical display edges.
/// The final pose uses the production mark's view box, rather than an imitation.
struct OrbizBirthPose {
    static let physics = OrbizBirthPhysics()
    static let duration = OrbizSpiralMotion.shared.duration
    let diameter: CGFloat
    let positions: [CGPoint]
    let angles: [Double]
    /// Local contour deformation only. The production mark is exact at rest.
    let stretches: [CGSize]
    let glyphScale: CGFloat
    let glassOpacity: Double
    let nameOpacity: Double
    /// Six fixed-topology polygons: body, wall foot and retracting neck per side.
    let polygons: [[CGPoint]]
    init(time: Double, size: CGSize) {
        self = OrbizSpiralMotion.shared.pose(time:time,size:size)
    }
    init(diameter: CGFloat, positions: [CGPoint], angles: [Double], stretches: [CGSize], glassOpacity: Double, nameOpacity: Double, polygons: [[CGPoint]]) {
        self.diameter=diameter; self.positions=positions; self.angles=angles; self.stretches=stretches
        glyphScale=diameter*(26/StickyOrbGeometry.orbDiameter)/120
        self.glassOpacity=glassOpacity; self.nameOpacity=nameOpacity; self.polygons=polygons
    }
}

/// A cancellation is a new destination for the same moving contours. Capture
/// the analytic flight's derivative at the handoff instead of restarting it.
struct OrbizBirthTransition {
    private(set) var channels: [OrbJellySpring]
    private(set) var contourChannels: [OrbJellySpring]
    private let polygonCounts: [Int]
    private let destination: [CGFloat]
    private let initialGlassOpacity: Double
    init(time: Double, size: CGSize) {
        let h=0.0001
        let currentPose=OrbizBirthPose(time:time,size:size)
        let beforePose=OrbizBirthPose(time:max(0,time-h),size:size)
        let afterPose=OrbizBirthPose(time:time+h,size:size)
        let targetPose=OrbizBirthPose(time:OrbizBirthPose.duration,size:size)
        let current=Self.values(currentPose), before=Self.values(beforePose), after=Self.values(afterPose)
        var target=Self.values(targetPose)
        polygonCounts=currentPose.polygons.map(\.count)
        func points(_ pose: OrbizBirthPose) -> [CGFloat] { pose.polygons.flatMap { $0.flatMap { [$0.x,$0.y] } } }
        let p=points(currentPose), lo=points(beforePose), hi=points(afterPose), end=points(targetPose)
        contourChannels=p.enumerated().map { i,value in
            OrbJellySpring(value:value,velocity:(hi[i]-lo[i])/CGFloat(time<h ? h : 2*h),target:end[i],stiffness:100,damping:20)
        }
        // Equivalent final orientations avoid manufacturing an extra turn
        // when a pause interrupts the first peek through the screen edge.
        for i in [5,6] { target[i]=current[i]+atan2(sin(target[i]-current[i]),cos(target[i]-current[i])) }
        destination=target
        initialGlassOpacity=Double(current[9])
        channels=current.enumerated().map { i,value in
            OrbJellySpring(value:value,velocity:(after[i]-before[i])/CGFloat(time<h ? h : 2*h),target:target[i],stiffness:100,damping:20)
        }
    }
    private static func values(_ pose: OrbizBirthPose) -> [CGFloat] {
        [pose.diameter,pose.positions[0].x,pose.positions[0].y,pose.positions[1].x,pose.positions[1].y,
         CGFloat(pose.angles[0]),CGFloat(pose.angles[1]),pose.stretches[0].width,pose.stretches[0].height,
         CGFloat(pose.glassOpacity),CGFloat(pose.nameOpacity)]
    }
    mutating func step(_ elapsed: Double, reducedMotion: Bool = false) {
        if reducedMotion {
            for i in channels.indices { channels[i].snap() }
            for i in contourChannels.indices { contourChannels[i].snap() }
            return
        }
        var remaining=CGFloat(min(max(0,elapsed),1.0/30))
        while remaining>0.000001 {
            let h=min(remaining,1/240)
            for i in channels.indices { channels[i].step(h) }
            for i in contourChannels.indices { contourChannels[i].step(h) }
            remaining-=h
        }
    }
    var settled: Bool { channels.allSatisfy { $0.settled(0.008) } && contourChannels.allSatisfy { $0.settled(0.008) } }
    var pose: OrbizBirthPose {
        let q=channels.map(\.value)
        let distance=max(hypot(q[1]-destination[1],q[2]-destination[2]),hypot(q[3]-destination[3],q[4]-destination[4]))
        let proximity=1-OrbizBirthPhysics.smooth(Double(distance),40,140)
        var offset=0
        let polygons=polygonCounts.map { count -> [CGPoint] in
            defer { offset += count*2 }
            return (0..<count).map { CGPoint(x:contourChannels[offset+$0*2].value,y:contourChannels[offset+$0*2+1].value) }
        }
        return OrbizBirthPose(diameter:max(1,q[0]),positions:[CGPoint(x:q[1],y:q[2]),CGPoint(x:q[3],y:q[4])],
            angles:[Double(q[5]),Double(q[6])],stretches:Array(repeating:CGSize(width:max(0.1,q[7]),height:max(0.1,q[8])),count:2),
            glassOpacity:max(initialGlassOpacity,Double(min(1,max(0,q[9])))*proximity),nameOpacity:Double(min(1,max(0,q[10]))),polygons:polygons)
    }
}

/// The birth and the production UI use the same joined glass silhouette.
/// The prompt is part of that contour, not a second material over the desktop.
@MainActor private final class OrbizBirthGlassState: ObservableObject {
    @Published var diameter: CGFloat = StickyOrbGeometry.orbDiameter
    @Published var promptPose = FirstLaunchMotionPose()
}
private struct OrbizBirthGlass: View {
    @ObservedObject var state: OrbizBirthGlassState
    var body: some View {
        GeometryReader { proxy in
            let rect=CGRect(x:(proxy.size.width-state.diameter)/2,y:(proxy.size.height-state.diameter)/2,
                            width:state.diameter,height:state.diameter)
            let prompt=state.promptPose
            let shape=StickyGlassSilhouette(orb:rect,menu:.zero,submenu:.zero,coach:prompt.frame,
                coachNeckWidth:prompt.neckWidth,coachNeckBend:prompt.neckBend,
                coachRootBlend:1,coachSquash:prompt.squash)
            OrbLens(shape:shape.path(in:.zero),gradientFrame:prompt.frame.isEmpty ? rect : rect.union(prompt.frame),canvasSize:proxy.size)
        }.allowsHitTesting(false)
    }
}

/// Name above the circle at every scale; a connected native prompt below.
/// Position and volume share one progress value, including its absorption.
struct OrbizBirthCaptionLayout {
    static let readySize=CGSize(width:260,height:232)
    let nameFrame: CGRect
    let nameFontSize: CGFloat
    let frame: CGRect
    let opacity: CGFloat
    let promptOpacity: CGFloat
    let promptPose: FirstLaunchMotionPose
    init(pose: OrbizBirthPose, bounds: CGRect, withdrawal: FirstLaunchMotionPose? = nil) {
        let compact=1-FirstLaunchMotionBody.ramp(pose.diameter,40,140)
        let growth=FirstLaunchMotionBody.ramp(compact,0.65,1)
        let destination=CGRect(x:bounds.midX-110,y:bounds.midY+pose.diameter/2+18,width:220,height:40)
        frame=withdrawal?.frame ?? CGRect(x:bounds.midX+(destination.midX-bounds.midX)*growth-destination.width*growth/2,
                     y:bounds.midY+(destination.midY-bounds.midY)*growth-destination.height*growth/2,
                     width:destination.width*growth,height:destination.height*growth)
        // Scale continuously with the real circle, including an interrupted
        // birth. The settled 40 pt hub keeps its existing 20 pt wordmark.
        let nameScale=sqrt(max(40,pose.diameter)/40)
        nameFontSize=20*nameScale
        nameFrame=CGRect(x:bounds.midX-110*nameScale,y:bounds.midY-pose.diameter/2-18-28*nameScale,
                         width:220*nameScale,height:28*nameScale)
        opacity=FirstLaunchMotionBody.ramp(CGFloat(pose.glassOpacity),0.82,1)
        promptOpacity=withdrawal?.inkOpacity ?? FirstLaunchMotionBody.ramp(growth,0.97,1)
        promptPose=withdrawal ?? .init(frame:frame,unfold:growth,inkOpacity:promptOpacity,
            neckWidth:min(13,frame.height*0.25),rootBlend:1)
    }

    static func withdrawalBody(pose: OrbizBirthPose, bounds: CGRect, reduceMotion: Bool = false) -> FirstLaunchMotionBody {
        let caption=Self(pose:pose,bounds:bounds)
        let root=CGRect(x:bounds.midX-pose.diameter/2,y:bounds.midY-pose.diameter/2,
                        width:pose.diameter,height:pose.diameter)
        var body=FirstLaunchMotionBody()
        body.retarget(frame:caption.frame,target:root,screen:bounds,reduceMotion:true,usesRoot:true)
        body.setIdleAllowed(false)
        body.retractIntoAttachment(reduceMotion:reduceMotion)
        return body
    }
}

/// Measure the actual localized glyphs once, preserving the capsule and its
/// withdrawal geometry. Keep a modest size; long translations shrink to fit.
@MainActor struct OrbizBirthPromptLayout {
    static let contentSize=CGSize(width:188,height:28)
    let font: NSFont
    let textSize: CGSize
    init(text: String) {
        func measure(_ size: CGFloat) -> CGSize {
            (text as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:size,weight:.medium)])
        }
        func fits(_ size: CGFloat) -> Bool {
            let measured=measure(size)
            return measured.width<=Self.contentSize.width-4 && measured.height<=Self.contentSize.height-2
        }
        var lower: CGFloat=1, upper: CGFloat=12
        if fits(upper) { lower=upper }
        else {
            for _ in 0..<14 {
                let middle=(lower+upper)/2
                if fits(middle) { lower=middle } else { upper=middle }
            }
        }
        font = .systemFont(ofSize:floor(lower*4)/4,weight:.medium)
        textSize=(text as NSString).size(withAttributes:[.font:font])
    }
    func frame(center: CGPoint) -> CGRect {
        CGRect(x:center.x-Self.contentSize.width/2,y:center.y-Self.contentSize.height/2,
               width:Self.contentSize.width,height:Self.contentSize.height)
    }
}

@MainActor private final class OrbizBirthPromptState: ObservableObject {
    @Published var shimmers=false
}

/// Native adaptation of the chromatic wash in 21st.dev's Dia Text Reveal:
/// https://21st.dev/@soralabs/components/dia-text-reveal
/// Keep the glyphs readable while the sky-blue highlight loops. Both ends
/// sit fully outside the glyphs, so restarting the sweep has no visible seam.
struct MetaxyChromaticTextShimmer: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweep=false
    private var enabled: Bool { active && !reduceMotion }
    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { proxy in
                    let band=max(72,min(150,proxy.size.width*0.95))
                    LinearGradient(stops:[
                        .init(color:.clear,location:0),
                        .init(color:Color(red:128/255,green:183/255,blue:1),location:0.3),
                        .init(color:Color(red:169/255,green:217/255,blue:1),location:0.5),
                        .init(color:Color(red:228/255,green:244/255,blue:1),location:0.7),
                        .init(color:.clear,location:1)
                    ],startPoint:.topLeading,endPoint:.bottomTrailing)
                        .frame(width:band,height:proxy.size.height)
                        .offset(x:sweep ? proxy.size.width+band : -band)
                        .animation(enabled ? .linear(duration:4).repeatForever(autoreverses:false) : nil,value:sweep)
                }.mask(content)
                .opacity(enabled ? 1 : 0)
                .accessibilityHidden(true)
            }
            .onAppear { sweep=enabled }
            .onChange(of:enabled) { _,enabled in sweep=enabled }
    }
}

private struct OrbizBirthPrompt: View {
    @ObservedObject var state: OrbizBirthPromptState
    let text: String
    let font: NSFont
    var body: some View {
        Text(text).font(Font(font)).lineLimit(1).fixedSize()
            .foregroundStyle(.white.opacity(0.86))
            .modifier(MetaxyChromaticTextShimmer(active:state.shimmers))
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .allowsHitTesting(false)
    }
}

/// Only two small vector layers move. There is no full-screen draw pass,
/// background, glow, video, or independent painted version of the glass.
@MainActor final class OrbizBirthView: NSView {
    override var isFlipped: Bool { true }
    var activate: (() -> Void)?
    var onReady: (() -> Void)?
    private(set) var ready=false
    private let started=ProcessInfo.processInfo.systemUptime
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval?
    private var transition: OrbizBirthTransition?
    private var finishAction: (() -> Void)?
    private let button=NSButton(title:L10n.text("Начать"),target:nil,action:nil)
    private let glassState=OrbizBirthGlassState()
    private lazy var glass=NSHostingView(rootView:AnyView(OrbizBirthGlass(state:glassState).preferredColorScheme(.dark)))
    private let productionMark=NSHostingView(rootView:OrbizHubSymbol(width:26))
    private var startRetraction: FirstLaunchMotionBody?
    private let ink=OrbizBirthInk()
    private let birthInk=NSColor(MetaxyIdentity.activeInk).usingColorSpace(.deviceRGB)!
    private var lobes: [CAShapeLayer]=[]
    private let name=NSTextField(labelWithString:"Metaxy")
    private var nameFontSize: CGFloat = 0
    private let promptState=OrbizBirthPromptState()
    private let promptLayout=OrbizBirthPromptLayout(text:L10n.text("Нажмите, чтобы начать"))
    private lazy var prompt=NSHostingView(rootView:OrbizBirthPrompt(state:promptState,
        text:L10n.text("Нажмите, чтобы начать"),font:promptLayout.font))
    private let reducedOverride: Bool?
    private var reduced: Bool { reducedOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    init(frame: CGRect, reducedMotion: Bool? = nil) {
        reducedOverride=reducedMotion
        super.init(frame:frame)
        wantsLayer=true; layer?.backgroundColor=NSColor.clear.cgColor
        glass.wantsLayer=true; addSubview(glass)
        // AppKit places subview backing layers above manually inserted root
        // layers. Keep the two contours in their own view above the glass.
        ink.wantsLayer=true; addSubview(ink)
        for i in 0..<2 {
            let lobe=CAShapeLayer(); lobe.path=OrbitMark.contour(i)
            lobe.fillColor=birthInk.cgColor
            lobe.anchorPoint = .zero; lobe.bounds = OrbitMark.viewBox
            ink.layer?.addSublayer(lobe); lobes.append(lobe)
        }
        productionMark.wantsLayer=true; productionMark.layer?.backgroundColor=NSColor.clear.cgColor
        addSubview(productionMark)
        styleName(fontSize:20)
        name.isHidden=false; addSubview(name)
        prompt.wantsLayer=true; prompt.layer?.backgroundColor=NSColor.clear.cgColor
        addSubview(prompt)
        button.target=self; button.action=#selector(begin)
        button.isBordered=false; button.isTransparent=true; button.keyEquivalent="\r"
        button.setAccessibilityLabel(L10n.text("Начать знакомство с Metaxy")); button.focusRingType = .none
        button.isEnabled=false; addSubview(button)
        if reduced { becomeReady() }
        else { startLink() }
        render()
    }
    private func styleName(fontSize: CGFloat) {
        guard abs(fontSize-nameFontSize)>0.01 else { return }
        nameFontSize=fontSize
        name.font = .systemFont(ofSize:fontSize,weight:.semibold); name.alignment = .center
        // Attribute the paragraph explicitly: assigning an attributed string
        // otherwise resets NSTextField's centered alignment to leading.
        let titleParagraph=NSMutableParagraphStyle(); titleParagraph.alignment = .center
        name.attributedStringValue=NSAttributedString(string:"Metaxy",attributes:[
            .font:NSFont.systemFont(ofSize:fontSize,weight:.semibold),
            .foregroundColor:birthInk,
            .paragraphStyle:titleParagraph])
    }
    required init?(coder:NSCoder) { nil }
    private var elapsed: Double { reduced || ready ? OrbizBirthPose.duration : min(OrbizBirthPose.duration,ProcessInfo.processInfo.systemUptime-started) }
    private func becomeReady() {
        guard !ready else { return }
        ready=true; button.isEnabled=true; link?.isPaused=true
        onReady?(); render(); window?.makeFirstResponder(button)
        let action=finishAction; finishAction=nil; action?()
    }
    override func layout() { super.layout(); render() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { link?.invalidate(); link=nil }
        else if ready { window?.makeFirstResponder(button) }
        else if link == nil { startLink() }
        render()
    }
    private func startLink() {
        guard link == nil else { link?.isPaused=false; return }
        let driver=displayLink(target:self,selector:#selector(tick(_:)))
        driver.add(to:.main,forMode:.common); link=driver
    }
    @objc private func tick(_ driver: CADisplayLink) {
        let dt=lastFrame.map { driver.timestamp-$0 } ?? driver.duration
        lastFrame=driver.timestamp
        if var closing=startRetraction {
            closing.step(CGFloat(dt),reduceMotion:reduced)
            startRetraction=closing; render()
            let absorbed=closing.pose.inkOpacity == 0 && closing.target.insetBy(dx:2,dy:2).contains(closing.pose.frame)
            if closing.phase == .hidden || absorbed { link?.isPaused=true; activate?() }
        } else if var next=transition {
            next.step(dt,reducedMotion:reduced); transition=next; render()
            if next.settled || reduced { transition=nil; becomeReady() }
        } else {
            render()
            if elapsed>=OrbizBirthPose.duration || reduced { becomeReady() }
        }
    }
    /// Used by pause/escape during entry. Repeated requests retain the current
    /// transition and its velocity; only the continuation is replaced.
    func finishGracefully(_ completion: @escaping () -> Void) {
        guard !ready else { completion(); return }
        finishAction=completion
        if transition == nil { transition=OrbizBirthTransition(time:elapsed,size:bounds.size) }
        if reduced { transition?.step(0,reducedMotion:true); transition=nil; becomeReady() }
        else { startLink() }
    }
    func continueAfterInterruption() { finishAction=nil }
    private func render() {
        guard bounds.width>0 else { return }
        let pose=transition?.pose ?? OrbizBirthPose(time:elapsed,size:bounds.size), center=CGPoint(x:bounds.midX,y:bounds.midY)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        ink.frame=bounds
        let extent=max(300,290*min(bounds.width/1440,bounds.height/900))+8
        // The ready panel shrinks to 260 × 232. Keeping a 300 pt native glass
        // canvas outside it clips the material's backdrop and turns it black.
        // Production lenses keep their material canvas inside the host window.
        glass.frame=ready ? bounds : CGRect(x:center.x-extent/2,y:center.y-extent/2,width:extent,height:extent)
        // Production glass is never a translucent ghost: like every Orbiz
        // surface it emerges as a growing drop at full material strength.
        let emergence=FirstLaunchMotionBody.ramp(CGFloat(pose.glassOpacity),0,1)
        let glassDiameter=pose.diameter*emergence
        if glassState.diameter != glassDiameter { glassState.diameter=glassDiameter }
        glass.alphaValue=emergence>0.001 ? 1 : 0
        productionMark.frame=CGRect(x:center.x-13,y:center.y-13,width:26,height:26)
        productionMark.isHidden = !ready
        ink.isHidden=ready
        for i in 0..<2 {
            if ready {
                // The original cubic production mark, exactly 26 pt inside the
                // 40 pt hub. No sampled contour remains at the handoff.
                lobes[i].path=OrbitMark.contour(i)
                lobes[i].setAffineTransform(CGAffineTransform(translationX:center.x,y:center.y)
                    .scaledBy(x:26/120,y:26/120).translatedBy(x:-60,y:-60))
            } else {
                let path=CGMutablePath()
                for poly in pose.polygons[(i*3)..<(i*3+3)] {
                    guard let first=poly.first else { continue }
                    path.move(to:first)
                    for point in poly.dropFirst() { path.addLine(to:point) }
                    path.closeSubpath()
                }
                lobes[i].path=path
                lobes[i].setAffineTransform(CGAffineTransform(translationX:center.x,y:center.y))
            }
            lobes[i].fillColor=birthInk.blended(withFraction:emergence,of:.white.withAlphaComponent(0.98))!.cgColor
        }
        let caption=OrbizBirthCaptionLayout(pose:pose,bounds:bounds,withdrawal:startRetraction?.pose)
        var localPrompt=caption.promptPose
        if !localPrompt.frame.isEmpty { localPrompt.frame=localPrompt.frame.offsetBy(dx:-glass.frame.minX,dy:-glass.frame.minY) }
        if glassState.promptPose != localPrompt { glassState.promptPose=localPrompt }
        styleName(fontSize:caption.nameFontSize)
        name.frame=caption.nameFrame; name.alphaValue=caption.opacity*(startRetraction?.pose.inkOpacity ?? 1)
        prompt.frame=promptLayout.frame(center:CGPoint(x:caption.frame.midX,y:caption.frame.midY))
        prompt.alphaValue=caption.opacity*caption.promptOpacity
        let shimmers=ready && !reduced && startRetraction == nil && window != nil
        if promptState.shimmers != shimmers { promptState.shimmers=shimmers }
        button.frame=CGRect(x:center.x-30,y:center.y-30,width:60,height:60).union(caption.frame)
        CATransaction.commit()
    }
    @objc private func begin() {
        guard ready, startRetraction == nil else { return }
        button.isEnabled=false
        startRetraction=OrbizBirthCaptionLayout.withdrawalBody(
            pose:OrbizBirthPose(time:elapsed,size:bounds.size),bounds:bounds,reduceMotion:reduced)
        lastFrame=nil
        if reduced { render(); activate?() }
        else { startLink() }
    }
    func pressStart() -> Bool { guard ready else { return false }; button.performClick(nil); return true }
}
