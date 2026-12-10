import AppKit
import SwiftUI

private struct SourceBornHostPoseKey: EnvironmentKey {
    static let defaultValue: SourceBornMotion.Pose? = nil
}
private struct SourceBornManagedGlassKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var sourceBornHostPose: SourceBornMotion.Pose? {
        get { self[SourceBornHostPoseKey.self] }
        set { self[SourceBornHostPoseKey.self] = newValue }
    }
    var sourceBornManagedGlass: Bool {
        get { self[SourceBornManagedGlassKey.self] }
        set { self[SourceBornManagedGlassKey.self] = newValue }
    }
}

/// Shared source-relative geometry. A bead straddles the actual parent rim;
/// its long axis grows first, then its breadth, without scaling any text.
enum SourceBornGeometry {
    static func frame(target: CGRect, source: CGRect, progress: CGFloat, sourceRadius: CGFloat? = nil) -> CGRect {
        guard !target.isEmpty, !source.isEmpty, progress > 0 else { return .zero }
        if progress >= 1 { return target }
        let center = CGPoint(x: source.midX, y: source.midY)
        let dx = target.midX-center.x, dy = target.midY-center.y
        let distance = max(0.001,hypot(dx,dy)), nx=dx/distance, ny=dy/distance
        let corner = min(sourceRadius ?? 14,min(source.width,source.height)/2)
        let core=source.insetBy(dx:corner,dy:corner)
        let cx=min(max(target.midX,core.minX),core.maxX)
        let cy=min(max(target.midY,core.minY),core.maxY)
        let edgeDistance=max(0.001,hypot(target.midX-cx,target.midY-cy))
        let rim=CGPoint(x:cx+(target.midX-cx)/edgeDistance*corner,
                        y:cy+(target.midY-cy)/edgeDistance*corner)
        // The same staged law as the existing sector panels, now usable
        // from a rectangular parent as well as the circular Orbiz.
        let seed=CGPoint(x:rim.x-nx*2,y:rim.y-ny*2)
        return StickyPreviewMotion.frame(target:target.offsetBy(dx:-seed.x,dy:-seed.y),
            radius:3,progress:progress).offsetBy(dx:seed.x,dy:seed.y)
    }
}

struct SourceBornBody {
    var spring=OrbJellySpring(stiffness:170,damping:27)
    mutating func setVisible(_ visible: Bool, reduced: Bool) {
        spring.target=visible ? 1 : 0
        if reduced { spring.snap() }
    }
    mutating func step(_ elapsed: CGFloat) {
        var dt=min(0.05,max(0,elapsed))
        while dt>0.000001 { let h=min(dt,1/240); spring.step(h); dt-=h }
        if spring.settled(0.001) { spring.snap() }
    }
    var progress: CGFloat { min(1,max(0,spring.value)) }
}

/// Retargetable rectangle: layout can change during a flight without replacing
/// the displayed position or throwing away the velocity of any edge.
struct SourceBornFrameBody {
    var axes=(0..<4).map { _ in OrbJellySpring(stiffness:220,damping:30) }
    var initialized=false
    var frame: CGRect { CGRect(x:axes[0].value,y:axes[1].value,width:max(0,axes[2].value),height:max(0,axes[3].value)) }
    var settled: Bool { axes.allSatisfy { $0.settled(0.025) } }
    mutating func retarget(_ rect: CGRect, directly: Bool) {
        let values=[rect.minX,rect.minY,rect.width,rect.height]
        for i in 0..<4 { axes[i].target=values[i]; if directly || !initialized { axes[i].snap() } }
        initialized=true
    }
    mutating func step(_ elapsed: CGFloat) {
        var dt=min(0.05,max(0,elapsed))
        while dt>0.000001 { let h=min(dt,1/240); for i in 0..<4 { axes[i].step(h) }; dt-=h }
        for i in 0..<4 where axes[i].settled(0.025) { axes[i].snap() }
    }
    mutating func snap() { for i in 0..<4 { axes[i].snap() } }
}

/// One clock for the glass, meniscus, ink and hit region. Reversal changes
/// only the force target; position and velocity remain untouched.
@MainActor final class SourceBornMotion: NSObject, ObservableObject {
    static let still=SourceBornMotion()
    struct Pose: Equatable {
        var source=CGRect.zero, target=CGRect.zero, content=CGRect.zero
        var sourceRadius: CGFloat=14
        var circularSource=false
        var progress: CGFloat=0
        var geometrySettled=true
        var viewport: CGRect { SourceBornGeometry.frame(target:target,source:source,progress:progress,sourceRadius:circularSource ? min(source.width,source.height)/2 : sourceRadius) }
        var ink: CGFloat { StickyPreviewMotion.ink(progress) }
        var retained: Bool { progress>0 || !target.isEmpty }
        var settled: Bool { progress==1 && geometrySettled }
    }
    @Published private(set) var pose=Pose()
    private(set) var body=SourceBornBody()
    private(set) var visible=false
    private var link: CADisplayLink?
    private weak var hostingView: NSView?
    private var last: CFTimeInterval?
    private var sourceBody=SourceBornFrameBody(), targetBody=SourceBornFrameBody(), contentBody=SourceBornFrameBody()
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var onRest: (() -> Void)?
    func attach(to view: NSView) {
        guard hostingView !== view || link == nil else { return }
        link?.invalidate(); hostingView=view; last=nil
        let link=view.displayLink(target:self,selector:#selector(tick))
        link.preferredFrameRateRange=CAFrameRateRange(minimum:30,maximum:120,preferred:60)
        link.add(to:.main,forMode:.common); link.isPaused=settled; self.link=link
    }
    func setVisible(_ value: Bool) {
        visible=value; body.setVisible(value,reduced:reduceMotion())
        publish(); wake()
        if reduceMotion() {
            Task { @MainActor [weak self] in
                guard let self, self.visible==value else { return }
                self.onRest?()
            }
        }
    }
    func configure(source: CGRect, target: CGRect, content: CGRect, sourceRadius: CGFloat = 14, followDirectly: Bool = false) {
        guard visible, !source.isEmpty, !target.isEmpty else { return }
        let direct=followDirectly || reduceMotion() || !pose.retained
        sourceBody.retarget(source,directly:direct)
        targetBody.retarget(target,directly:direct)
        contentBody.retarget(content,directly:direct)
        var next=pose; next.circularSource=abs(sourceRadius-min(source.width,source.height)/2)<0.01
        if !next.circularSource { next.sourceRadius=sourceRadius }; if next != pose { pose=next }
        publish(); wake()
    }
    func finish() { link?.invalidate(); link=nil; hostingView=nil }
    private var settled: Bool {
        body.spring.settled(0.001) && (body.progress==0 || (sourceBody.settled && targetBody.settled && contentBody.settled))
    }
    private func wake() {
        if settled { link?.isPaused=true }
        else if link?.isPaused != false { last=nil; link?.isPaused=false }
    }
    private func publish() {
        var next=pose; next.progress=body.progress
        next.source=sourceBody.frame; next.target=targetBody.frame; next.content=contentBody.frame
        next.geometrySettled=sourceBody.settled && targetBody.settled && contentBody.settled
        if !visible && body.progress==0 {
            next=Pose(); sourceBody=SourceBornFrameBody(); targetBody=SourceBornFrameBody(); contentBody=SourceBornFrameBody()
        }
        if next != pose { pose=next }
    }
    @objc private func tick(_ sender: CADisplayLink) {
        let dt=last.map { sender.timestamp-$0 } ?? sender.duration; last=sender.timestamp
        if reduceMotion() {
            body.setVisible(visible,reduced:true); sourceBody.snap(); targetBody.snap(); contentBody.snap()
        } else {
            body.step(CGFloat(dt)); sourceBody.step(CGFloat(dt)); targetBody.step(CGFloat(dt)); contentBody.step(CGFloat(dt))
        }
        publish()
        if settled { sender.isPaused=true; onRest?() }
    }
}

struct SourceBornInk<Content: View>: View {
    @ObservedObject var motion: SourceBornMotion
    let canvas: CGRect
    let interactive: Bool
    let content: Content
    var revision: AnyHashable=0
    @State private var retained: Content?
    var body: some View {
        let pose=motion.pose, viewport=pose.viewport
        let delta=CGPoint(x:viewport.midX-pose.target.midX,y:viewport.midY-pose.target.midY)
        let spread=StickyPreviewMotion.ramp(pose.progress,from:0.72,to:StickyPreviewMotion.surfaceReady)
        let shifted=pose.content.offsetBy(dx:delta.x,dy:delta.y)
        let mask=CGRect(x:viewport.minX+(shifted.minX-viewport.minX)*spread,
                        y:viewport.minY+(shifted.minY-viewport.minY)*spread,
                        width:viewport.width+(shifted.width-viewport.width)*spread,
                        height:viewport.height+(shifted.height-viewport.height)*spread)
        let shown=interactive ? content : (retained ?? content)
        shown.frame(width:pose.content.width,height:pose.content.height)
            .transaction { $0.animation=nil }
            .position(x:pose.content.midX+delta.x-canvas.minX,y:canvas.maxY-pose.content.midY-delta.y)
            .frame(width:canvas.width,height:canvas.height,alignment:.topLeading)
            .mask {
                RoundedRectangle(cornerRadius:min(14,min(mask.width,mask.height)/2)*(1-spread))
                    .frame(width:mask.width,height:mask.height)
                    .position(x:mask.midX-canvas.minX,y:canvas.maxY-mask.midY)
            }
            .opacity(pose.ink)
            .transformPreference(NotebookHitZones.self) { if !interactive || !pose.settled { $0.removeAll() } }
            .allowsHitTesting(interactive && pose.settled)
            .accessibilityHidden(!interactive || !pose.settled)
            .onChange(of:revision,initial:true) { _, _ in if interactive { retained=content } }
            .onChange(of:interactive,initial:true) { _, value in if value { retained=content } }
            .onChange(of:pose.retained) { _, value in if !value { retained=nil } }
    }
}
