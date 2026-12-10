import SwiftUI

/// The hidden mode has a real rectangular parent, never a replacement Orbiz.
/// Its child uses the same joined meniscus and native glass as sector panels.
struct HiddenOrbControlSilhouette: Shape {
    var parent: CGRect
    var child: CGRect
    var parentRadius: CGFloat
    var launchSource: CGRect = .zero
    var launchRadius: CGFloat = 14
    var attachments: [StickyGlassAttachment] = []
    func path(in rect: CGRect) -> Path {
        var result=Path()
        let parentVisible=min(parent.width,parent.height)>1
        let radius=min(parentRadius,min(parent.width,parent.height)/2)
        if parentVisible { result=Path(roundedRect:parent,cornerRadius:radius) }
        if parentVisible, !launchSource.isEmpty {
            let sourceRadius=min(launchRadius,min(launchSource.width,launchSource.height)/2)
            if let neck=StickyGlassSilhouette.bridge(from:launchSource,radius:sourceRadius,
                to:parent,radius:radius,startWidth:13,endWidth:13) {
                result=result.union(neck)
            }
            // The real source is already painted by its own host. The new
            // surface meets its edge without adding a second layer over it.
            result=result.subtracting(Path(roundedRect:launchSource,cornerRadius:sourceRadius))
        }
        if min(child.width,child.height)>1 {
            let childRadius=min(11,min(child.width,child.height)/2)
            result=StickyGlassAttachment(parent:parentVisible ? parent : .zero,child:child,
                parentRadius:radius,childRadius:childRadius).joining(result)
        }
        for attachment in attachments { result = attachment.joining(result) }
        return result
    }
}

/// World-space targets stay stable while the host grows to fit a new peer.
/// Weighted child geometry and emergence share one SwiftUI animation clock,
/// including reversal; the parent itself never repeats its birth.
struct HiddenOrbControlScene: View, Animatable {
    @Environment(\.sourceBornHostPose) private var hostPose
    typealias RectVector=AnimatablePair<AnimatablePair<CGFloat,CGFloat>,AnimatablePair<CGFloat,CGFloat>>
    let canvas: CGRect
    var parent: CGRect
    var child: CGRect
    var emergence: CGFloat
    var parentRadius: CGFloat
    let parentSize: CGSize
    let childSize: CGSize
    let parentIdentity: AnyHashable?
    let childIdentity: AnyHashable?
    let parentRevision: AnyHashable?
    let parentContent: AnyView
    let childContent: AnyView
    let animated: Bool
    var attachments: [StickyGlassAttachment] = []
    @ObservedObject var attachmentMotion = SourceBornMotion.still
    @State private var retainedParent=CGRect.zero
    @State private var retainedParentRadius: CGFloat=18

    private var displayedParent: CGRect {
        parentIdentity == nil && !retainedParent.isEmpty ? retainedParent : parent
    }
    private var displayedParentRadius: CGFloat {
        parentIdentity == nil && !retainedParent.isEmpty ? retainedParentRadius : parentRadius
    }

    private static func vector(_ rect: CGRect) -> RectVector {
        .init(.init(rect.minX,rect.minY),.init(rect.width,rect.height))
    }
    private static func rectangle(_ v: RectVector) -> CGRect {
        CGRect(x:v.first.first,y:v.first.second,width:max(0,v.second.first),height:max(0,v.second.second))
    }
    var animatableData: AnimatablePair<AnimatablePair<RectVector,RectVector>,AnimatablePair<CGFloat,CGFloat>> {
        get { .init(.init(Self.vector(displayedParent),Self.vector(child)),.init(emergence,displayedParentRadius)) }
        set {
            parent=Self.rectangle(newValue.first.first); child=Self.rectangle(newValue.first.second)
            emergence=newValue.second.first; parentRadius=newValue.second.second
        }
    }
    private func local(_ rect: CGRect) -> CGRect {
        guard !rect.isEmpty else { return .zero }
        return CGRect(x:rect.minX-canvas.minX,y:canvas.maxY-rect.maxY,width:rect.width,height:rect.height)
    }
    var body: some View {
        // Semantic dismissal removes the identity before the outer host's
        // source clock finishes. Hold the last painted parent, including the
        // animatable endpoint, rather than interpolating world space to zero.
        let parentTarget=displayedParent, parentRadius=displayedParentRadius
        let parent=hostPose.map { SourceBornGeometry.frame(target:parentTarget,source:$0.source,
            progress:$0.progress,sourceRadius:$0.circularSource ? min($0.source.width,$0.source.height)/2 : $0.sourceRadius) } ?? parentTarget
        let parentInk=hostPose?.ink ?? 1
        let amount=max(0,min(1,emergence))
        let destination=amount>0.0001 ? CGRect(x:child.minX/amount,y:child.minY/amount,
            width:child.width/amount,height:child.height/amount) : .zero
        let sheet=SourceBornGeometry.frame(target:destination,source:parent,progress:amount,sourceRadius:parentRadius)
        let ink=StickyPreviewMotion.ink(amount)*parentInk
        let parentLocal=local(parent), childLocal=local(sheet)
        let parentInteractive=parentIdentity != nil && StickyPreviewMotion.settled(parent,for:parentSize)
        let childInteractive=childIdentity != nil && StickyPreviewMotion.settled(sheet,for:childSize)
        // The native matte must include the source throughout birth. The
        // ink remains in target coordinates; only this fixed backing grows
        // to include the launch source, rather than clipping its early bead.
        let materialCanvas=hostPose.map { canvas.union($0.source).insetBy(dx:-12,dy:-12) } ?? canvas
        let shift=CGSize(width:canvas.minX-materialCanvas.minX,height:materialCanvas.maxY-canvas.maxY)
        let materialParent=parentLocal.offsetBy(dx:shift.width,dy:shift.height)
        let materialChild=childLocal.isEmpty ? CGRect.zero : childLocal.offsetBy(dx:shift.width,dy:shift.height)
        let launchSource=hostPose.map { CGRect(x:$0.source.minX-materialCanvas.minX,
            y:materialCanvas.maxY-$0.source.maxY,width:$0.source.width,height:$0.source.height) } ?? .zero
        let attachments = attachmentMotion === SourceBornMotion.still ? self.attachments : self.attachments.compactMap {
            $0.revealed(in: attachmentMotion.pose)
        }
        let silhouette=HiddenOrbControlSilhouette(parent:materialParent,child:materialChild,parentRadius:parentRadius,
            launchSource:launchSource,launchRadius:hostPose?.sourceRadius ?? 14,
            attachments:attachments.map { $0.mapped { local($0).offsetBy(dx:shift.width,dy:shift.height) } })
        let rim=materialParent.union(materialChild.isEmpty ? materialParent : materialChild)
        ZStack(alignment:.topLeading) {
            OrbLens(shape:silhouette,gradientFrame:rim,canvasSize:materialCanvas.size)
                .frame(width:materialCanvas.width,height:materialCanvas.height)
                .offset(x:-shift.width,y:-shift.height)
                .allowsHitTesting(false).accessibilityHidden(true)
            StickyPanelInk(content:parentContent,identity:parentIdentity,size:parentSize,
                viewport:parentLocal,radius:parentRadius,animated:animated,interactive:parentInteractive,
                retentionVisible:min(parent.width,parent.height)>1,contentRevision:parentRevision)
                .opacity(parentInk).disabled(!parentInteractive)
            StickyPanelInk(content:childContent,identity:childIdentity,size:childSize,
                viewport:childLocal,radius:11,animated:animated,interactive:childInteractive,
                retentionVisible:ink>0)
                .opacity(ink).disabled(!childInteractive)
            if parentInteractive {
                Color.clear.frame(width:parentLocal.width,height:parentLocal.height)
                    .hiddenOrbHitFace(corner:parentRadius)
                    .position(x:parentLocal.midX,y:parentLocal.midY).allowsHitTesting(false)
            }
            if childInteractive {
                Color.clear.frame(width:childLocal.width,height:childLocal.height)
                    .hiddenOrbHitFace(corner:11)
                    .position(x:childLocal.midX,y:childLocal.midY).allowsHitTesting(false)
            }
        }
        .frame(width:canvas.width,height:canvas.height,alignment:.topLeading)
        .onChange(of:parent,initial:true) { _, value in
            if parentIdentity != nil && !value.isEmpty { retainedParent=value; retainedParentRadius=parentRadius }
        }
        .onChange(of:parentRadius) { _, value in
            if parentIdentity != nil && !parent.isEmpty { retainedParentRadius=value }
        }
    }
}
