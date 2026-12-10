import Foundation
import CoreGraphics
import SwiftUI

/// Deterministic probes of the motion model. Retarget is checked before a
/// simulation step, so a reset cannot be hidden by a later settled frame.
@MainActor enum FirstLaunchMotionTests {
    static func run() {
        func check(_ value: Bool, _ text: String) { SelfTests.assert(value,"first launch motion: "+text) }
        func state(_ b: FirstLaunchMotionBody) -> [CGFloat] {
            [b.x.value,b.x.velocity,b.y.value,b.y.velocity,
             b.width.value,b.width.velocity,b.height.value,b.height.velocity,
             b.unfold.value,b.unfold.velocity,b.neckWidth.value,b.neckWidth.velocity,
             b.neckBend.value,b.neckBend.velocity,
             b.attachmentX.value,b.attachmentX.velocity,b.attachmentY.value,b.attachmentY.velocity,
             b.attachmentWidth.value,b.attachmentWidth.velocity,b.attachmentHeight.value,b.attachmentHeight.velocity,
             b.rootBlend.value,b.rootBlend.velocity,b.pulse.value,b.pulse.velocity]
        }
        func gap(_ a: CGRect, _ b: CGRect) -> CGFloat {
            [abs(a.minX-b.minX),abs(a.minY-b.minY),abs(a.width-b.width),abs(a.height-b.height)].max() ?? 0
        }
        func advance(_ b: inout FirstLaunchMotionBody, seconds: CGFloat, hz: Int = 120, reduced: Bool = false) {
            for _ in 0..<Int(seconds*CGFloat(hz)) { b.step(1/CGFloat(hz),reduceMotion:reduced) }
        }
        let screen=CGRect(x:0,y:0,width:1440,height:850)
        let leftTarget=CGRect(x:0,y:400,width:44,height:44)
        let rightTarget=CGRect(x:1396,y:400,width:44,height:44)
        let leftCard=CGRect(x:62,y:312,width:288,height:220)
        let rightCard=CGRect(x:1090,y:312,width:288,height:220)
        let middleTarget=CGRect(x:650,y:350,width:152,height:152)
        for (card,target) in [(leftCard,leftTarget),(rightCard,rightTarget),
                              (CGRect(x:582,y:520,width:288,height:220),middleTarget),
                              (CGRect(x:582,y:112,width:288,height:220),middleTarget),
                              (CGRect(x:862,y:312,width:288,height:220),CGRect(x:640,y:400,width:204,height:32))] {
            var staged=FirstLaunchMotionBody()
            staged.unfoldFromAttachment(frame:card,target:target,screen:screen,usesRoot:true,reduceMotion:false)
            check(staged.pose.frame.width<0.01 && !staged.pose.interactive &&
                  target.contains(CGPoint(x:staged.x.value,y:staged.y.value)),"reveal starts inside the actual parent with no visible volume or clickable ink")
            var followsParent=true
            for _ in 0..<300 {
                staged.step(1/120)
                let progress=staged.pose.frame.width/card.width
                followsParent = followsParent && abs(staged.x.value-(target.midX+(card.midX-target.midX)*progress))<0.01 &&
                    abs(staged.y.value-(target.midY+(card.midY-target.midY)*progress))<0.01
            }
            check(followsParent && gap(staged.pose.frame,card)<0.1 && staged.pose.interactive,"the card grows out of its attachment with position and volume in phase")
            let before=state(staged)
            staged.retractIntoAttachment()
            check(state(staged)==before,"retraction preserves every current position and velocity")
            var previousNeck=staged.pose.neckWidth, narrows=true
            var previousDistance=hypot(staged.x.value-target.midX,staged.y.value-target.midY), approaches=true, tinyInside=true
            for _ in 0..<300 where staged.phase != .hidden {
                staged.step(1/120)
                if staged.phase != .hidden {
                    let distance=hypot(staged.x.value-target.midX,staged.y.value-target.midY)
                    approaches = approaches && distance<=previousDistance+0.001
                    previousDistance=distance
                    if min(staged.pose.frame.width,staged.pose.frame.height)<8 {
                        tinyInside = tinyInside && target.contains(staged.pose.frame)
                    }
                    narrows = narrows && staged.pose.neckWidth<=previousNeck+0.001 && !staged.pose.interactive
                    previousNeck=staged.pose.neckWidth
                }
            }
            check(approaches && narrows && tinyInside && staged.phase == .hidden,"card and neck are absorbed into the parent before the final sub-rim volume disappears")
            staged.unfoldFromAttachment(frame:card,target:target,screen:screen,usesRoot:true,reduceMotion:true)
            check(gap(staged.pose.frame,card)<0.001 && staged.pose.interactive,"reduced motion skips local reveal without hiding controls")
            staged.retractIntoAttachment(reduceMotion:true)
            check(staged.phase == .hidden,"reduced motion withdraws without residual geometry")
        }
        let panel=CGRect(x:100,y:40,width:240,height:320), row=CGRect(x:120,y:80,width:200,height:32)
        var attached=true
        for i in 1...100 {
            let sheet=StickyPreviewMotion.frame(target:panel,radius:76,progress:CGFloat(i)/100)
            let anchor=StickyPreviewMotion.attachment(row,destination:panel,sheet:sheet)
            attached = attached && sheet.insetBy(dx:-0.001,dy:-0.001).contains(anchor)
        }
        check(attached && StickyPreviewMotion.attachment(row,destination:panel,sheet:panel)==row,
              "the connector follows the painted settings row throughout native panel unfolding")
        let root=CGRect(x:0,y:0,width:40,height:40)
        let baseline=StickyGlassSilhouette(orb:root,menu:.zero,submenu:.zero).path(in:.zero).cgPath
        for size in [CGSize(width:0.001,height:0.001), CGSize(width:5,height:0.99),
                     CGSize(width:0.99,height:5), CGSize(width:5,height:1)] {
            let tiny=CGRect(x:180-size.width/2,y:20-size.height/2,width:size.width,height:size.height)
            let shape=StickyGlassSilhouette(orb:root,menu:.zero,submenu:.zero,coach:tiny,coachNeckWidth:min(size.width,size.height)*0.25)
            check(shape.path(in:.zero).cgPath == baseline,"sub-rim coach and neck disappear together without a residual stroke")
        }
        for size in [CGSize(width:5,height:1.01), CGSize(width:184,height:36)] {
            let visible=CGRect(x:180-size.width/2,y:20-size.height/2,width:size.width,height:size.height)
            let shape=StickyGlassSilhouette(orb:root,menu:.zero,submenu:.zero,coach:visible,coachNeckWidth:min(13,min(size.width,size.height)*0.25)).path(in:.zero)
            check(shape.contains(CGPoint(x:visible.midX,y:visible.midY)) && shape.contains(CGPoint(x:80,y:20)),
                  "visible coach and its continuous bridge return together above the rim threshold")
        }
        let lifecycle=FirstLaunchMotion()
        let coach=FirstLaunchCoachPresentation(identity:"before",frame:leftCard,target:leftTarget,usesRoot:true,content:AnyView(EmptyView()))
        let resumed=FirstLaunchCoachPresentation(identity:"resume",frame:rightCard,target:rightTarget,usesRoot:true,content:AnyView(EmptyView()))
        lifecycle.reducedMotionOverride=true
        lifecycle.retarget(coach,screen:screen,dragging:false)
        lifecycle.reducedMotionOverride=false
        var staleCompletion=false
        lifecycle.withdraw { staleCompletion=true }
        lifecycle.retarget(nil,screen:screen,dragging:false)
        lifecycle.retarget(resumed,screen:screen,dragging:false)
        lifecycle.reducedMotionOverride=true; lifecycle.preferenceChanged()
        check(!staleCompletion && lifecycle.presentation?.identity == "resume" && lifecycle.pose.interactive,
              "pause during withdrawal cancels the stale callback and preserves the resume capsule")
        lifecycle.reducedMotionOverride=false
        lifecycle.withdraw { staleCompletion=true }
        lifecycle.retarget(nil,screen:screen,dragging:false)
        lifecycle.retarget(coach,screen:screen,dragging:false)
        lifecycle.reducedMotionOverride=true; lifecycle.preferenceChanged()
        check(!staleCompletion && lifecycle.presentation?.identity == "before" && lifecycle.pose.interactive,
              "close and immediate restart cannot be erased by the old withdrawal completion")
        lifecycle.retarget(coach,screen:screen,dragging:true)
        lifecycle.reducedMotionOverride=false
        lifecycle.retarget(resumed,screen:screen,dragging:false)
        check(lifecycle.body.dragging && !lifecycle.requestedDragging,
              "accepted drag release uses the pending destination while the old body folds")
        lifecycle.reducedMotionOverride=true; lifecycle.preferenceChanged()
        var body=FirstLaunchMotionBody()
        check(body.phase == .hidden,"a new body is hidden")
        body.retarget(frame:leftCard,target:leftTarget,screen:screen)
        let seed=body.pose
        check(seed.frame.width*seed.frame.height < leftCard.width*leftCard.height*0.2,
              "edge emergence begins as a small body instead of a full card")
        check(body.entryEdge == .right && abs(seed.frame.intersection(screen).width-2)<0.000001,
              "a card inward of the left dock begins as a two point lip at the opposite edge")
        advance(&body,seconds:0.13)
        let flying=state(body), flyingFrame=body.pose.frame, flyingNeck=body.pose
        check(abs(body.x.velocity)+abs(body.y.velocity)+abs(body.width.velocity)+abs(body.height.velocity)>1,
              "the emerging body carries measurable momentum")
        body.retarget(frame:rightCard,target:rightTarget,screen:screen,usesRoot:true)
        check(state(body) == flying && gap(body.pose.frame,flyingFrame)<0.000001,
              "retarget during emergence preserves current geometry and every velocity")
        check(abs(body.pose.neckBend-flyingNeck.neckBend)<0.000001 && abs(body.pose.neckWidth-flyingNeck.neckWidth)<0.000001,
              "retarget also preserves the rendered bend and thickness of the live connection")
        check(body.pose.attachment == flyingNeck.attachment && body.pose.rootBlend == flyingNeck.rootBlend,
              "retarget keeps the attachment endpoint and root transition continuous")
        advance(&body,seconds:0.05)
        let closing=state(body), closingFrame=body.pose.frame
        body.close()
        check(state(body) == closing && gap(body.pose.frame,closingFrame)<0.000001,
              "closing changes targets without moving or stopping the body")
        body.step(1/120)
        let reopening=state(body), reopeningFrame=body.pose.frame
        body.retarget(frame:leftCard,target:leftTarget,screen:screen)
        check(state(body) == reopening && gap(body.pose.frame,reopeningFrame)<0.000001,
              "reopening an unfinished close continues from its position and speed")

        var continuous=true, finite=true
        for i in 0..<40 {
            advance(&body,seconds:1/60)
            let before=state(body), frame=body.pose.frame
            body.retarget(frame:i.isMultiple(of:2) ? rightCard : leftCard,
                          target:i.isMultiple(of:2) ? rightTarget : leftTarget,screen:screen)
            continuous = continuous && before == state(body) && gap(frame,body.pose.frame)<0.000001
            let p=body.pose
            finite = finite && [p.frame.minX,p.frame.minY,p.frame.width,p.frame.height,p.neckWidth,p.neckBend].allSatisfy { $0.isFinite }
        }
        check(continuous,"forty rapid state reversals never restart the spring")
        check(finite,"rapid state reversals keep body and connector finite")
        advance(&body,seconds:8)
        check(gap(body.pose.frame,leftCard)<1.1 && body.pose.interactive,
              "the latest step wins and the readable card settles at its target")
        let settled=body.pose.frame
        var idleDrift: CGFloat=0
        for _ in 0..<480 { body.step(1/120); idleDrift=max(idleDrift,gap(settled,body.pose.frame)) }
        check(idleDrift<1.1,"idle life stays below one point of card motion")

        var sixty=FirstLaunchMotionBody(), oneTwenty=FirstLaunchMotionBody()
        sixty.retarget(frame:leftCard,target:leftTarget,screen:screen)
        oneTwenty.retarget(frame:leftCard,target:leftTarget,screen:screen)
        advance(&sixty,seconds:0.5,hz:60); advance(&oneTwenty,seconds:0.5,hz:120)
        check(gap(sixty.pose.frame,oneTwenty.pose.frame)<0.3,
              "60 and 120 Hz displays produce the same physical trajectory")

        var walls=true
        for screen in [screen,CGRect(x:-1512,y:120,width:1512,height:920),CGRect(x:0,y:0,width:800,height:560)] {
            for left in [true,false] {
                let target=CGRect(x:left ? screen.minX : screen.maxX-44,y:screen.midY-22,width:44,height:44)
                let card=FirstLaunchCardLayout.frame(target:target,screen:screen,size:CGSize(width:288,height:220))
                var b=FirstLaunchMotionBody(); b.retarget(frame:card,target:target,screen:screen)
                advance(&b,seconds:5)
                walls = walls && screen.insetBy(dx:14,dy:14).contains(b.pose.frame) && !b.pose.frame.intersects(target)
            }
        }
        check(walls,"both walls settle safely on small and negative-coordinate displays")

        var entrances=true, overshoot: CGFloat=0
        for left in [true,false] {
            let target=CGRect(x:650,y:350,width:152,height:152)
            let card=CGRect(x:left ? 344 : 820,y:316,width:288,height:220)
            var b=FirstLaunchMotionBody(); b.retarget(frame:card,target:target,screen:screen)
            entrances = entrances && b.entryEdge == (left ? .left : .right) && abs(b.pose.frame.intersection(screen).width-2)<0.000001
            for _ in 0..<600 {
                b.step(1/120)
                entrances = entrances && !b.pose.frame.intersects(target)
                overshoot=max(overshoot,left ? b.pose.frame.maxX-card.maxX : card.minX-b.pose.frame.minX)
            }
        }
        check(entrances,"each birth route stays on its card side and never passes through the full wheel")
        check(overshoot<=8,"card emergence stays within eight points of its final inward edge (worst \(String(format:"%.2f",Double(overshoot))) pt)")

        var routeClear=true, routeSettles=true, routeContinuous=true
        let wheel=CGRect(x:650,y:350,width:152,height:152)
        let west=CGRect(x:344,y:316,width:288,height:220), east=CGRect(x:820,y:316,width:288,height:220)
        for fromWest in [true,false] {
            let start=fromWest ? west : east, end=fromWest ? east : west
            var b=FirstLaunchMotionBody()
            b.retarget(frame:start,target:wheel,screen:screen,reduceMotion:true,obstacle:wheel)
            let before=state(b)
            b.retarget(frame:end,target:wheel,screen:screen,obstacle:wheel)
            routeContinuous = routeContinuous && state(b) == before
            for _ in 0..<960 {
                b.step(1/120)
                routeClear = routeClear && !b.pose.frame.intersects(wheel) && screen.insetBy(dx:14,dy:14).contains(b.pose.frame)
            }
            routeSettles = routeSettles && gap(b.pose.frame,end)<0.1
            b.retarget(frame:start,target:wheel,screen:screen,obstacle:wheel)
            for pause: CGFloat in [0.12,0.4,0.7] {
                advance(&b,seconds:pause)
                let current=state(b), frame=b.pose.frame
                b.retarget(frame:b.destination == start ? end : start,target:wheel,screen:screen,obstacle:wheel)
                routeContinuous = routeContinuous && current == state(b) && frame == b.pose.frame
            }
        }
        check(routeClear,"step side flips travel around the whole wheel with a safe screen margin")
        check(routeSettles,"the routed step reaches the latest requested native card frame")
        check(routeContinuous,"reversing a lift or crossing route preserves every current spring value and velocity")

        // A state change can arrive before the staged native card has unfolded.
        // The entire future card must avoid the wheel, even while its ink is hidden.
        for fromWest in [true,false] {
            for delay: CGFloat in [0.05,0.15,0.30] {
                let start=fromWest ? west : east, end=fromWest ? east : west
                let label="\(fromWest ? "west" : "east") after \(String(format:"%.2f",Double(delay))) s"
                var b=FirstLaunchMotionBody()
                b.retarget(frame:start,target:wheel,screen:screen,obstacle:wheel)
                advance(&b,seconds:delay)
                let current=state(b), frame=b.pose.frame
                b.retarget(frame:end,target:wheel,screen:screen,obstacle:wheel)
                check(current == state(b) && frame == b.pose.frame,
                      "early opening reversal from \(label) preserves current pose and every velocity")
                var clear=true
                for _ in 0..<960 {
                    b.step(1/120)
                    clear = clear && !b.pose.frame.intersects(wheel)
                }
                check(clear,"early opening reversal from \(label) never crosses the whole wheel")
                check(gap(b.pose.frame,end)<0.1 && b.pose.interactive,
                      "early opening reversal from \(label) unfolds and settles at the latest destination")
            }
        }

        var drag=FirstLaunchMotionBody()
        drag.retarget(frame:leftCard,target:leftTarget,screen:screen,reduceMotion:true)
        var dragContinuous=true, neckFinite=true, worstDragLag: CGFloat=0
        for i in 1...100 {
            let delta=CGFloat(i)*6
            drag.carry(CGVector(dx:6,dy:0))
            let before=state(drag)
            drag.retarget(frame:leftCard.offsetBy(dx:delta,dy:0),target:leftTarget.offsetBy(dx:delta,dy:0),screen:screen,dragging:true)
            dragContinuous = dragContinuous && state(drag) == before
            drag.step(1/120)
            worstDragLag=max(worstDragLag,abs(drag.pose.frame.midX-(leftCard.midX+delta)))
            neckFinite = neckFinite && drag.pose.neckWidth>0 && drag.pose.neckWidth<30 && abs(drag.pose.neckBend)<30
        }
        check(dragContinuous,"dragging keeps the attached body's velocity across native geometry updates")
        check(worstDragLag<=18,"the co-moving card follows the hand with at most eighteen points of inertial lag")
        check(neckFinite,"dragging keeps the elastic neck bounded and nonzero")
        let drop=leftCard.offsetBy(dx:600,dy:0)
        drag.retarget(frame:drop,target:leftTarget.offsetBy(dx:600,dy:0),screen:screen)
        advance(&drag,seconds:5)
        check(gap(drag.pose.frame,drop)<1.1,"release settles the card after inertial following")

        var fastDragLag: CGFloat=0, fastRelease=true
        for speed: CGFloat in [2000,4000] {
            for hz in [60,120] {
                for direction: CGFloat in [-1,1] {
                    let card=direction>0 ? leftCard : rightCard
                    let target=direction>0 ? leftTarget : rightTarget
                    var b=FirstLaunchMotionBody(); b.retarget(frame:card,target:target,screen:screen,reduceMotion:true)
                    let dt=1/CGFloat(hz), dx=direction*speed*dt
                    let samples=Int(0.2*CGFloat(hz))
                    for i in 1...samples {
                        b.carry(CGVector(dx:dx,dy:0))
                        let move=CGFloat(i)*dx
                        b.retarget(frame:card.offsetBy(dx:move,dy:0),target:target.offsetBy(dx:move,dy:0),screen:screen,dragging:true)
                        b.step(dt)
                        fastDragLag=max(fastDragLag,abs(b.pose.frame.midX-b.destination.midX))
                    }
                    let before=state(b), destination=b.destination
                    b.retarget(frame:destination,target:b.target,screen:screen)
                    fastRelease = fastRelease && state(b) == before
                    advance(&b,seconds:4)
                    fastRelease = fastRelease && gap(b.pose.frame,destination)<0.1
                }
            }
        }
        check(fastDragLag<=18,"fast 2000 and 4000 point per second drags at 60 and 120 Hz stay within eighteen points of the hand (worst \(String(format:"%.2f",Double(fastDragLag))) pt)")
        check(fastRelease,"fast drags in either direction release without a pose or velocity reset and settle")

        let beforePress=drag.pose.frame, positionBeforePress=drag.x.value
        drag.press()
        check(drag.pose.frame == beforePress && drag.x.value == positionBeforePress && drag.pulse.velocity>0,
              "press feedback adds elastic energy without changing the body's current pose")
        advance(&drag,seconds:0.2)
        check(abs(drag.pose.squash)>0.001,"press feedback deforms the glass while preserving native ink geometry")
        drag.setIdleAllowed(false)
        advance(&drag,seconds:5)
        let underPointer=drag.pose
        advance(&drag,seconds:1)
        check(abs(drag.pose.neckBend-underPointer.neckBend)<0.001 && gap(drag.pose.frame,underPointer.frame)<0.001,
              "hovering over the card removes idle breath without moving the text or controls")

        var reduced=FirstLaunchMotionBody()
        reduced.retarget(frame:rightCard,target:rightTarget,screen:screen,reduceMotion:true)
        let still=reduced.pose.frame
        advance(&reduced,seconds:3,reduced:true)
        check(gap(still,rightCard)<0.000001 && gap(still,reduced.pose.frame)<0.000001 && reduced.pose.interactive,
              "Reduce Motion presents readable ink immediately and disables idle motion")
        reduced.close(reduceMotion:true)
        check(reduced.phase == .hidden,"Reduce Motion closes immediately")
        var switched=FirstLaunchMotionBody()
        switched.retarget(frame:leftCard,target:leftTarget,screen:screen)
        advance(&switched,seconds:0.1)
        switched.step(1/120,reduceMotion:true)
        check(gap(switched.pose.frame,leftCard)<0.000001 && state(switched).enumerated().filter { $0.offset.isMultiple(of:2) == false }.allSatisfy { $0.element == 0 },
              "enabling Reduce Motion mid-flight resolves every spring to its current destination")
    }
}
