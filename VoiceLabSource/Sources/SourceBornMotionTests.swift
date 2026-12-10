import Foundation
import SwiftUI

@MainActor enum SourceBornMotionTests {
    static func run() {
        for edge: CGFloat in [20,1260] {
            let source=CGRect(x:edge-20,y:380,width:40,height:40)
            let target=CGRect(x:edge<640 ? 70 : 842,y:350,width:368,height:78)
            let bead=SourceBornGeometry.frame(target:target,source:source,progress:0.08)
            SelfTests.assert(bead.width<10 && bead.height<10 && source.insetBy(dx:-4,dy:-4).intersects(bead),
                             "source birth: initial bead straddles the real \(edge<640 ? "left" : "right") parent rim")
            var previous=CGFloat.zero
            for i in 1...100 {
                let box=SourceBornGeometry.frame(target:target,source:source,progress:CGFloat(i)/100)
                SelfTests.assert(box.width.isFinite && box.height.isFinite && box.width*box.height>=previous-0.01,
                                 "source birth: continuous nonnegative growing volume \(edge) \(i)")
                previous=box.width*box.height
            }
            SelfTests.assert(SourceBornGeometry.frame(target:target,source:source,progress:1)==target,
                             "source birth: exact final native-size frame at \(edge)")
        }
        // Inspect every fraction in both directions: glyphs must never be
        // visible while their native-size surface is still being clipped.
        let source=CGRect(x:500,y:400,width:80,height:80)
        for direction in [CGPoint(x:-1,y:0),CGPoint(x:1,y:0),CGPoint(x:0,y:-1),CGPoint(x:0,y:1)] {
            let target=CGRect(x:540+direction.x*280-184,y:440+direction.y*180-39,width:368,height:78)
            for i in 0...1000 {
                let p=CGFloat(i)/1000
                let frame=SourceBornGeometry.frame(target:target,source:source,progress:p,sourceRadius:40)
                if StickyPreviewMotion.ink(p)>0 {
                    SelfTests.assert(frame==target,"source birth: ink only on complete native-size surface \(i) \(direction)")
                }
            }
        }
        SelfTests.assert(StickyPreviewMotion.ink(0.84)==0 && StickyPreviewMotion.ink(1)==1,
                         "source birth: reverse close removes ink before surface shrinks")
        for sign: CGFloat in [-1,1] {
            let root=CGRect(x:500,y:400,width:80,height:80)
            let target=CGRect(x:sign>0 ? 598 : 114,y:401,width:368,height:78)
            for i in 1...1000 {
                let box=SourceBornGeometry.frame(target:target,source:root,progress:CGFloat(i)/1000,sourceRadius:40)
                SelfTests.assert(sign>0 ? box.minX>=root.maxX-14 : box.maxX<=root.minX+14,
                                 "source birth: sheet unfolds outward without crossing the rigid root \(sign) \(i)")
            }
        }
        let circle=CGRect(x:400,y:300,width:152,height:152)
        // A moving face alone leaves a gap after its seed has left the
        // source. Probe the whole connecting axis of the painted union.
        let anchor=CGRect(x:480,y:380,width:80,height:40)
        for direction in [CGPoint(x:-1,y:0),CGPoint(x:1,y:0),CGPoint(x:0,y:-1),CGPoint(x:0,y:1)] {
            let target=CGRect(x:520+direction.x*280-120,y:400+direction.y*180-45,width:240,height:90)
            for step in 1...40 {
                let face=SourceBornGeometry.frame(target:target,source:anchor,progress:CGFloat(step)/40)
                let surface=HiddenOrbControlSilhouette(parent:face,child:.zero,parentRadius:14,launchSource:anchor)
                    .path(in:anchor.union(target))
                let union=surface.union(Path(roundedRect:anchor,cornerRadius:14))
                for sample in 1...12 {
                    let t=CGFloat(sample)/13
                    let point=CGPoint(x:anchor.midX+(face.midX-anchor.midX)*t,
                                      y:anchor.midY+(face.midY-anchor.midY)*t)
                    SelfTests.assert(union.contains(point),"source birth: connected launch surface \(direction) \(step) \(sample)")
                }
                SelfTests.assert(!surface.contains(CGPoint(x:anchor.midX,y:anchor.midY)),
                                 "source birth: source never receives a second material layer")
            }
        }
        let diagonal=SourceBornGeometry.frame(target:CGRect(x:600,y:520,width:368,height:78),source:circle,progress:0.001,sourceRadius:76)
        SelfTests.assert(abs(hypot(diagonal.midX-circle.midX,diagonal.midY-circle.midY)-74)<0.1,
                         "source birth: diagonal bead starts on the circular rim, not its bounding square")
        var geometry=SourceBornFrameBody()
        geometry.retarget(CGRect(x:10,y:20,width:100,height:50),directly:false)
        geometry.retarget(CGRect(x:800,y:320,width:300,height:90),directly:false)
        geometry.step(0.04)
        let before=geometry.frame, velocities=geometry.axes.map(\.velocity)
        geometry.retarget(CGRect(x:50,y:500,width:200,height:70),directly:false)
        SelfTests.assert(geometry.frame==before && geometry.axes.map(\.velocity)==velocities,
                         "source birth: geometry retarget preserves every displayed edge and velocity")
        for _ in 0..<480 { geometry.step(1/240) }
        SelfTests.assert(geometry.frame==CGRect(x:50,y:500,width:200,height:70),
                         "source birth: interrupted geometry arrives exactly at new destination")
        var body=SourceBornBody(); body.setVisible(true,reduced:false)
        for _ in 0..<30 { body.step(1/240) }
        let position=body.spring.value, velocity=body.spring.velocity
        body.setVisible(false,reduced:false)
        SelfTests.assert(body.spring.value==position && body.spring.velocity==velocity,
                         "source birth: interrupted opening preserves position and velocity")
        for _ in 0..<8 { body.step(1/240) }
        let p=body.spring.value, v=body.spring.velocity
        body.setVisible(true,reduced:false)
        SelfTests.assert(body.spring.value==p && body.spring.velocity==v,
                         "source birth: rapid reopening retargets force without restart")
        for _ in 0..<480 { body.step(1/240) }
        SelfTests.assert(body.progress==1,"source birth: interrupted spring settles at the final frame")
        body.setVisible(false,reduced:true)
        SelfTests.assert(body.progress==0 && body.spring.velocity==0,"source birth: Reduce Motion closes immediately")
        body.setVisible(true,reduced:true)
        SelfTests.assert(body.progress==1 && body.spring.velocity==0,"source birth: Reduce Motion opens without travel")
    }
}
