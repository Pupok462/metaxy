import Foundation
import CoreGraphics
import SwiftUI

@MainActor enum FirstLaunchTests {
    static func run() {
        FirstLaunchMotionTests.run()
        func check(_ value: Bool, _ text: String) { SelfTests.assert(value,"first launch: "+text) }
        let physics=OrbizBirthPhysics()
        check(abs(physics.capture-2.01875)<0.00001,"native attraction reaches the accepted capture time")
        check(physics.reboundPerBody>1 && physics.reboundPerBody<2,"captured bodies only rebound microscopically")
        let expected=[-3.72916502,46.0525807,4.34118732,3.72916502,-46.0525807,4.34118732]
        check(zip(physics.sample(2.5),expected).allSatisfy { abs($0-$1)<0.000001 },"native coupled motion matches accepted v5 reference")
        check(abs(physics.sample(0.1)[1]+80)>0.5,"pre-release vibration is visible")
        check(abs(physics.sample(6)[2]-2 * .pi)<0.000001,"rotation settles before the ready state")
        check(abs(OrbizBirthPhysics(attraction:120_000_000).capture-physics.capture)>0.05,"changing mutual force changes the flight")
        let spiral=OrbizSpiralMotion.shared
        check(spiral.attraction == 0.5 && abs(spiral.capture.time-5.575)<0.000001,
              "the approved half-strength spiral reaches magnetic contact at the reference time")
        let reference=spiral.sample(3)
        check(abs(reference.radius-345.37274398866253)<0.01 && abs(reference.radialVelocity+366.97539736424346)<0.01 &&
              abs(reference.angle+2.4388413116415553)<0.0001 && abs(reference.angularVelocity-1.3241623885318745)<0.0001,
              "native spiral position and momentum match the approved browser reference")
        var monotonic=true, previous=spiral.sample(OrbizSpiralMotion.flightStart)
        for n in Int(ceil(OrbizSpiralMotion.flightStart/OrbizSpiralMotion.step))...Int(ceil(spiral.capture.time/OrbizSpiralMotion.step)) {
            let state=spiral.sample(Double(n)*OrbizSpiralMotion.step)
            monotonic = monotonic && state.radius<=previous.radius+0.000001 && state.angle>=previous.angle-0.000001 &&
                [state.radius,state.radialVelocity,state.angle,state.angularVelocity].allSatisfy(\.isFinite)
            previous=state
        }
        check(monotonic && spiral.capture.state.radius<OrbizSpiralMotion.contactRadius+9,
              "both spiral bodies tighten and turn in one direction until bounded magnetic contact")
        func area(_ polygon:[CGPoint]) -> CGFloat {
            guard polygon.count>2 else { return 0 }
            return abs(polygon.indices.reduce(CGFloat(0)) { value,i in
                let a=polygon[i],b=polygon[(i+1)%polygon.count]
                return value+a.x*b.y-b.x*a.y
            })/2
        }
        func clip(_ polygon:[CGPoint],x:CGFloat,keepRight:Bool)->[CGPoint] {
            guard let last=polygon.last else { return [] }
            var result:[CGPoint]=[],previous=last
            for point in polygon {
                let inside=keepRight ? point.x>=x : point.x<=x
                let wasInside=keepRight ? previous.x>=x : previous.x<=x
                if inside != wasInside {
                    let fraction=(x-previous.x)/(point.x-previous.x)
                    result.append(CGPoint(x:x,y:previous.y+(point.y-previous.y)*fraction))
                }
                if inside { result.append(point) }
                previous=point
            }
            return result
        }
        func visibleArea(_ polygon:[CGPoint],_ size:CGSize)->CGFloat {
            area(clip(clip(polygon,x:-size.width/2,keepRight:true),x:size.width/2,keepRight:false))
        }
        func polygonDifference(_ a:[[CGPoint]],_ b:[[CGPoint]])->CGFloat {
            guard a.count == b.count && zip(a,b).allSatisfy({ $0.count == $1.count }) else { return .infinity }
            return zip(a,b).flatMap { zip($0,$1).map { hypot($0.x-$1.x,$0.y-$1.y) } }.max() ?? .infinity
        }
        var blank=true,growth=true,flightFits=true
        for size in [CGSize(width:800,height:560),CGSize(width:1440,height:900),CGSize(width:1920,height:1080)] {
            let start=OrbizBirthPose(time:0,size:size)
            blank = blank && start.positions[0].x < -size.width/2 && start.positions[1].x > size.width/2 &&
                start.polygons.count == 6 && start.polygons.allSatisfy { visibleArea($0,size)<0.000001 } && start.glassOpacity == 0
            for part in [0,3] {
                let lip=visibleArea(OrbizBirthPose(time:0.35,size:size).polygons[part],size)
                let middle=visibleArea(OrbizBirthPose(time:0.7,size:size).polygons[part],size)
                let full=visibleArea(OrbizBirthPose(time:1.15,size:size).polygons[part],size)
                growth = growth && lip>0 && middle>lip && full>middle
            }
            for n in Int(ceil(OrbizSpiralMotion.flightStart*60))...Int(ceil(spiral.capture.time*60)) {
                let pose=OrbizBirthPose(time:Double(n)/60,size:size)
                flightFits = flightFits && [0,3].allSatisfy { part in pose.polygons[part].allSatisfy {
                    $0.x.isFinite && $0.y.isFinite && abs($0.x)<=size.width/2+0.01 && abs($0.y)<=size.height/2+0.01
                } }
            }
        }
        check(blank,"the first frame is blank with both bodies beyond the physical screen edges")
        check(growth,"a small cap grows into volume at both edges on three screen sizes")
        check(flightFits,"both detached spiral bodies remain within three physical screen sizes")
        for size in [CGSize(width:800,height:560),CGSize(width:1440,height:900),CGSize(width:1920,height:1080)] {
            let bounds=CGRect(origin:.zero,size:size)
            var clear=true, visibleAtRest=false, scaled=true
            for tick in 0...Int(ceil(OrbizBirthPose.duration*120)) {
                let pose=OrbizBirthPose(time:Double(tick)/120,size:size)
                let caption=OrbizBirthCaptionLayout(pose:pose,bounds:bounds)
                clear = clear && caption.nameFrame.maxY<=bounds.midY-pose.diameter/2-17.99 && bounds.contains(caption.nameFrame) && bounds.contains(caption.frame)
                if caption.promptOpacity>0 { clear = clear && caption.frame.width>=213 && caption.frame.height>=38.8 }
                visibleAtRest=caption.opacity>0.999 && caption.promptOpacity>0.999
                scaled = scaled && abs(caption.nameFontSize-20*sqrt(max(40,pose.diameter)/40))<0.0001
                if pose.diameter>150 { scaled = scaled && caption.nameFontSize>38 }
            }
            check(clear && visibleAtRest,"name stays above the circle and the attached prompt fits at \(Int(size.width)) pt")
            check(scaled,"wordmark follows the actual birth diameter continuously at \(Int(size.width)) pt")
        }
        let readyBounds=CGRect(origin:.zero,size:OrbizBirthCaptionLayout.readySize)
        let readyPose=OrbizBirthPose(time:OrbizBirthPose.duration,size:readyBounds.size)
        let readyCaption=OrbizBirthCaptionLayout(pose:readyPose,bounds:readyBounds)
        for language in AppLanguage.allCases {
            let text=L10n.text("Нажмите, чтобы начать",language:language)
            let layout=OrbizBirthPromptLayout(text:text)
            check(layout.textSize.width<=OrbizBirthPromptLayout.contentSize.width-3 &&
                  layout.textSize.height<=OrbizBirthPromptLayout.contentSize.height-1 &&
                  layout.font.pointSize>0 && layout.font.pointSize<=12 &&
                  readyCaption.frame.contains(layout.frame(center:CGPoint(x:readyCaption.frame.midX,y:readyCaption.frame.midY))),
                  "localized start label fits the native capsule at a modest size in \(language.rawValue)")
        }
        let extendedPrompt=OrbizBirthPromptLayout(text:String(repeating:"Нажмите, чтобы начать ",count:3))
        check(extendedPrompt.textSize.width<=OrbizBirthPromptLayout.contentSize.width-3 && extendedPrompt.font.pointSize<12,
              "extended start labels shrink to fit without truncation")
        check(readyBounds.insetBy(dx:8,dy:8).contains(readyCaption.frame.union(readyCaption.nameFrame)),"ready window retains the wordmark above and the attached start prompt below")
        let readyRoot=CGRect(x:readyBounds.midX-20,y:readyBounds.midY-20,width:40,height:40)
        var absorption=true, readableEarly=false, submerged=false
        var withdrawal=OrbizBirthCaptionLayout.withdrawalBody(pose:readyPose,bounds:readyBounds)
        for i in 0...240 {
            let motion=withdrawal.pose
            let caption=OrbizBirthCaptionLayout(pose:readyPose,bounds:readyBounds,withdrawal:motion)
            let delta=hypot(caption.frame.midX-readyBounds.midX,caption.frame.midY-readyBounds.midY)
            if withdrawal.phase != .hidden {
                absorption = absorption && abs(delta-58*motion.unfold)<0.001 && abs(caption.frame.width-220*motion.unfold)<0.001
                if motion.unfold<0.1 { submerged = submerged || readyRoot.contains(caption.frame) }
            }
            if i==2 { readableEarly=caption.promptOpacity>0.5 && caption.frame.width>190 }
            absorption = absorption && caption.promptOpacity == motion.inkOpacity
            let shape=StickyGlassSilhouette(orb:readyRoot,menu:.zero,submenu:.zero,coach:caption.frame,
                coachNeckWidth:motion.neckWidth,coachNeckBend:motion.neckBend,coachRootBlend:1,coachSquash:motion.squash).path(in:.zero)
            var contours=0
            shape.cgPath.applyWithBlock { if $0.pointee.type == .moveToPoint { contours += 1 } }
            absorption = absorption && contours == 1
            withdrawal.step(1.0/120)
        }
        check(absorption && submerged && withdrawal.phase == .hidden,"start uses native withdrawal through full absorption without an orphan neck")
        check(readableEarly,"start text follows native ink withdrawal instead of vanishing on the first movement")
        let reducedWithdrawal=OrbizBirthCaptionLayout.withdrawalBody(pose:readyPose,bounds:readyBounds,reduceMotion:true)
        check(reducedWithdrawal.phase == .hidden && reducedWithdrawal.pose.frame.isEmpty,"reduced motion absorbs the whole start prompt immediately")
        check(!FirstLaunchStep.orb.requiresInteraction,"step one offers Next without a second mandatory hub activation")
        check(FirstLaunchStep.allCases == [.orb,.languages,.voice,.captions,.dictation,.settings,.modelCenter,.modelConnections,.models,.dock],
              "the tour explains wheel actions then follows settings, model center and connections through separate real clicks")
        let controls: [OrbControl] = [.ownVoice,.captions,.language,.dictation,.voice,.speech,.settings,.models,.source,.transport,.back]
        let nonControlIntents: [FirstLaunchIntent] = [.drag,.shortcut,.navigation,.dismiss,.hover,.contextMenu,.scroll]
        for step in FirstLaunchStep.allCases {
            check(controls.allSatisfy { FirstLaunchPolicy.allows(.control($0),active:true,step:step) == (step.control == $0) },
                  "only the current real control is available during \(step.rawValue)")
            check(nonControlIntents.allSatisfy { intent in
                switch intent {
                case .drag: return FirstLaunchPolicy.allows(intent,active:true,step:step) == (step == .dock)
                default: return !FirstLaunchPolicy.allows(intent,active:true,step:step)
                }
            },"unrelated input cannot dismiss, replace or move the anchor during \(step.rawValue)")
            check((controls.map(FirstLaunchIntent.control)+nonControlIntents).allSatisfy {
                !FirstLaunchPolicy.allows($0,active:true,step:step,transitioning:true)
            },"withdrawal locks underlying input during \(step.rawValue)")
        }
        check((controls.map(FirstLaunchIntent.control)+nonControlIntents).allSatisfy {
            !FirstLaunchPolicy.allows($0,active:true,step:nil) && FirstLaunchPolicy.allows($0,active:false,step:nil,transitioning:true)
        },"birth and missing anchors deny app input while a completed tour restores it")
        check([FirstLaunchStep.voice,.captions,.dictation].allSatisfy { !$0.requiresInteraction && $0.shortcut != nil },
              "wheel explanations offer optional native bindings without requiring a live action")
        check(ShortcutAction.dictation.defaultChord != nil,"new profiles have a default dictation shortcut")
        let pages: [StudioSection] = [.home,.models,.keys,.routes,.records,.shortcuts,.appLanguage,.readiness]
        for step in FirstLaunchStep.allCases {
            for page in pages {
                let expected = (step == .settings && page == .home) || (step == .modelCenter && page == .models) || (step == .modelConnections && page == .keys)
                check(FirstLaunchPolicy.allows(.settingsPage(page),active:true,step:step) == expected,
                      "navigation \(page) is allowed only at its real tutorial destination from \(step.rawValue)")
                check(!FirstLaunchPolicy.allows(.settingsPage(page),active:true,step:step,transitioning:true),
                      "repeated navigation cannot skip a folding \(step.rawValue) card")
            }
        }
        check([FirstLaunchStep.settings,.modelCenter,.modelConnections].allSatisfy(\.requiresInteraction),
              "every route to connections waits for a real user click instead of offering Next")
        check(!FirstLaunchStep.models.requiresInteraction && !FirstLaunchStep.dock.requiresInteraction,
              "connections and placement remain explanations rather than readiness gates")
        let final=OrbizBirthPose(time:OrbizBirthPose.duration,size:CGSize(width:1440,height:900))
        check(final.diameter == StickyOrbGeometry.orbDiameter && final.diameter == 40 && abs(final.glyphScale-26/120.0)<0.000001,
              "birth finishes at the production 40 point glass and 26 point glyph size")
        check(final.positions.enumerated().allSatisfy { i,p in
            let c=OrbizBirthPhysics.centroids[i]
            return hypot(p.x-(c[0]-60)*final.glyphScale,p.y-(c[1]-60)*final.glyphScale)<0.000001
        },"both birth lobes finish on the actual OrbitMark view box")
        let contact=OrbizBirthPose(time:spiral.capture.time,size:CGSize(width:1440,height:900))
        let beforeContact=OrbizBirthPose(time:spiral.capture.time-0.00001,size:CGSize(width:1440,height:900))
        let afterContact=OrbizBirthPose(time:spiral.capture.time+0.00001,size:CGSize(width:1440,height:900))
        check(polygonDifference(beforeContact.polygons,contact.polygons)<0.02 && polygonDifference(contact.polygons,afterContact.polygons)<0.02,
              "magnetic contact preserves the position of every body contour point")
        var contactVelocity=true
        for side in 0..<2 {
            let a=beforeContact.positions[side],b=contact.positions[side],c=afterContact.positions[side]
            contactVelocity = contactVelocity && hypot((b.x-a.x)-(c.x-b.x),(b.y-a.y)-(c.y-b.y))/0.00001<2
        }
        check(contactVelocity,"the contact bridge preserves incoming linear velocity")
        var handoffs=true, momentum=true, nearest=true, endings=true,polygonHandoffs=true,movingHandoff=false
        for time in [0.35,0.7,1.9,2.3,3.8,spiral.capture.time+0.1,OrbizBirthPose.duration-0.4] {
            let pose=OrbizBirthPose(time:time,size:CGSize(width:1440,height:900))
            var transition=OrbizBirthTransition(time:time,size:CGSize(width:1440,height:900))
            let handoff=transition.pose
            handoffs = handoffs && zip(handoff.positions,pose.positions).allSatisfy { hypot($0.x-$1.x,$0.y-$1.y)<0.000001 } &&
                abs(handoff.diameter-pose.diameter)<0.000001 && handoff.angles == pose.angles && handoff.stretches == pose.stretches
            polygonHandoffs = polygonHandoffs && polygonDifference(handoff.polygons,pose.polygons)<0.000001
            let h=0.0001
            let before=OrbizBirthPose(time:time-h,size:CGSize(width:1440,height:900))
            let after=OrbizBirthPose(time:time+h,size:CGSize(width:1440,height:900))
            func values(_ sample:OrbizBirthPose)->[CGFloat] {
                [sample.diameter,sample.positions[0].x,sample.positions[0].y,sample.positions[1].x,sample.positions[1].y,
                 CGFloat(sample.angles[0]),CGFloat(sample.angles[1]),sample.stretches[0].width,sample.stretches[0].height,
                 CGFloat(sample.glassOpacity),CGFloat(sample.nameOpacity)] +
                sample.polygons.flatMap { $0.flatMap { [$0.x,$0.y] } }
            }
            let expectedVelocity=zip(values(before),values(after)).map { ($1-$0)/CGFloat(2*h) }
            let carried=transition.channels+transition.contourChannels
            momentum = momentum && carried.count == expectedVelocity.count &&
                zip(carried,expectedVelocity).allSatisfy { $0.velocity.isFinite && abs($0.velocity-$1)<0.000001 }
            movingHandoff = movingHandoff || expectedVelocity.contains { abs($0)>0.01 }
            nearest = nearest && [5,6].allSatisfy { abs(transition.channels[$0].target-transition.channels[$0].value) <= .pi+0.000001 }
            for _ in 0..<480 { transition.step(1/120) }
            endings = endings && transition.settled && abs(transition.pose.diameter-StickyOrbGeometry.orbDiameter)<0.02 && transition.pose.angles.allSatisfy { abs(sin($0))<0.001 && cos($0)>0.999 }
        }
        check(handoffs,"interrupting any birth phase begins at the exact current contour pose")
        check(polygonHandoffs,"interrupting edge growth, spiral or joining retains every current contour point")
        check(momentum && movingHandoff,"interrupted birth carries the sampled trajectory and contour velocity")
        check(nearest,"interrupting birth chooses the nearest final angle without an extra full turn")
        check(endings,"interrupted birth settles at the native 40 point mark")
        var reducedHandoff=OrbizBirthTransition(time:0.22,size:CGSize(width:1440,height:900))
        reducedHandoff.step(0,reducedMotion:true)
        check(reducedHandoff.settled && (reducedHandoff.channels+reducedHandoff.contourChannels).allSatisfy { $0.velocity == 0 } && reducedHandoff.pose.diameter == StickyOrbGeometry.orbDiameter,
              "Reduce Motion resolves interrupted birth immediately without residual velocity")
        let suite="local.voicelab.qa.firstlaunch.\(UUID().uuidString)", defaults=UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let flow=FirstLaunchProgress(defaults:defaults)
        check(flow.needsBirth,"new profile starts with birth")
        defaults.set("{100, 100}",forKey:"studio.panel.topRight")
        check(FirstLaunchProgress(defaults:defaults).needsBirth,"paused birth is not mistaken for an existing installation")
        flow.activate()
        check(flow.step == .orb && !flow.completed,"birth click starts the visible first onboarding step")
        flow.go(.languages)
        check(FirstLaunchProgress(defaults:defaults).step == .languages,"interrupted tour restores its saved step")
        for legacy in ["readiness","checklist","devices","routes"] {
            defaults.set(["stage":"tour","step":legacy],forKey:FirstLaunchProgress.key)
            check(FirstLaunchProgress(defaults:defaults).step == .models,"legacy \(legacy) restores at connections without a readiness gate")
        }
        flow.finish(); check(FirstLaunchProgress(defaults:defaults).completed,"explicit completion survives launch")
        flow.replay(); check(flow.step == .orb && !flow.completed,"manual replay starts at the real orb")
        defaults.removeObject(forKey:FirstLaunchProgress.key)
        check(FirstLaunchProgress(defaults:defaults).completed,"existing placement migrates without an unsolicited intro")
        var withdrawn: (() -> Void)?, withdrawalCount=0, setupFinished=false, draggingAtFinish=false
        let interruptedDone=FirstLaunchFlow(defaults:defaults,adapter:.init(
            center:{ .zero },activate:{ _ in },
            snapshot:{ _ in FirstLaunchSnapshot(screen:CGRect(x:0,y:0,width:1440,height:850),docked:false,dragging:draggingAtFinish,
                configuration:.init(pair:"",validPair:false,mode:"",translationSelected:false,missing:["Модель не подключена"])) },
            prepare:{ _ in },dock:{ _,done in done() },window:{ nil },present:{ _ in },
            withdraw:{ done in withdrawalCount += 1; withdrawn=done },
            setupActive:{ active in if !active { setupFinished=true } },reduceMotion:{ true }))
        interruptedDone.progress.go(.dock)
        interruptedDone.advance(); interruptedDone.advance()
        check(withdrawalCount == 1,"Done needs no model, mode or docking and repeated activation does not restart withdrawal")
        interruptedDone.back(); withdrawn?()
        check(!interruptedDone.progress.completed && interruptedDone.progress.step == .models && !setupFinished,
              "Back during Done withdrawal cancels completion and retains the setup gate")
        interruptedDone.close()
        interruptedDone.progress.go(.dock)
        interruptedDone.advance(); draggingAtFinish=true; withdrawn?()
        check(!interruptedDone.progress.completed && !interruptedDone.transitioning && !setupFinished,
              "dragging during Done withdrawal cancels completion and restores the final step")
        draggingAtFinish=false
        interruptedDone.advance(); withdrawn?()
        check(interruptedDone.progress.completed && setupFinished,"explicit Done finishes an undocked unconfigured profile after dragging ends")
        interruptedDone.close()
        let screens=[CGRect(x:0,y:0,width:1440,height:850),CGRect(x:-1512,y:120,width:1512,height:920),CGRect(x:0,y:0,width:800,height:560)]
        var fits=true
        for screen in screens {
            for x in [screen.minX,screen.midX,screen.maxX-44] {
                for y in [screen.minY,screen.midY,screen.maxY-44] {
                    let target=CGRect(x:x,y:y,width:44,height:44)
                    let card=FirstLaunchCardLayout.frame(target:target,screen:screen,size:CGSize(width:288,height:240))
                    fits = fits && screen.insetBy(dx:16,dy:16).contains(card) && !card.intersects(target)
                }
            }
        }
        check(fits,"coach fits corners, both walls, small screens and negative display coordinates")
        if NativeUISmoke.hasWindowServer {
            let anchorWindow=NSWindow(contentRect:CGRect(x:30,y:40,width:600,height:500),styleMask:.borderless,backing:.buffered,defer:false)
            anchorWindow.isReleasedWhenClosed=false
            let anchorRoot=NSView(frame:CGRect(x:0,y:0,width:600,height:500))
            let anchorParent=NSView(frame:CGRect(x:20,y:30,width:260,height:200))
            let anchor=FirstLaunchAnchorView(frame:CGRect(x:12,y:14,width:92,height:26))
            anchor.name="test.moving-parent"
            anchorParent.addSubview(anchor); anchorRoot.addSubview(anchorParent); anchorWindow.contentView=anchorRoot
            var ancestorChanges=0
            let ancestorObserver=NotificationCenter.default.addObserver(forName:FirstLaunchAnchorView.geometryChanged,object:anchorWindow,queue:nil) { _ in ancestorChanges += 1 }
            let anchorBefore=FirstLaunchAnchorView.frame(anchor.name,in:anchorWindow)!
            let localBefore=anchor.frame
            anchorParent.setFrameOrigin(CGPoint(x:269,y:260))
            let anchorAfter=FirstLaunchAnchorView.frame(anchor.name,in:anchorWindow)!
            check(ancestorChanges>0 && anchor.frame == localBefore &&
                  abs(anchorAfter.minX-anchorBefore.minX-249)<0.001 && abs(anchorAfter.minY-anchorBefore.minY-230)<0.001,
                  "a parent move invalidates the real screen anchor even when its local frame stays fixed")
            ancestorChanges=0
            anchorParent.setBoundsOrigin(CGPoint(x:5,y:6))
            check(ancestorChanges>0,"a parent scroll transform also invalidates the real screen anchor")
            NotificationCenter.default.removeObserver(ancestorObserver)
            anchor.removeFromSuperview(); anchorWindow.close()
        } else {
            print("SKIP: first launch window anchor requires WindowServer")
        }
        let wheel=CGRect(x:600,y:340,width:152,height:152), sector=CGRect(x:600,y:420,width:65,height:65)
        let coach=FirstLaunchCardLayout.frame(target:sector,screen:screens[0],size:CGSize(width:288,height:220),avoiding:[wheel])
        check(!coach.intersects(wheel),"sector coach also avoids the rest of the real wheel")
        let body=CGRect(x:0,y:100,width:44,height:44)
        let card=CGRect(x:80,y:20,width:288,height:220)
        let connected=StickyGlassSilhouette(orb:body,menu:.zero,submenu:.zero,coach:card).path(in:.zero)
        check(connected.contains(CGPoint(x:62,y:122)) && connected.contains(CGPoint(x:22,y:122)),"coach and target belong to the same native glass silhouette")
        func contours(_ path: Path) -> Int {
            var count=0
            path.cgPath.applyWithBlock { if $0.pointee.type == .moveToPoint { count += 1 } }
            return count
        }
        var joined=true
        for side in [OrbEdge.left,.right] {
            for y: CGFloat in [-100,0,100] {
                let dock=OrbEdgePose(side:side,spread:1,pull:0)
                let root=CGRect(x:-22,y:-22,width:44,height:44)
                let coach=CGRect(x:side == .left ? 62 : -350,y:y-110,width:288,height:220)
                let shape=StickyGlassSilhouette(orb:root,menu:.zero,submenu:.zero,edgePose:dock,coach:coach)
                joined = joined && contours(shape.path(in:.zero)) == 1
            }
        }
        check(joined,"native coach contour stays joined to the real folded body on both walls and at vertical offsets")
        var allSides=true
        for card in [CGRect(x:80,y:-88,width:288,height:220),CGRect(x:-368,y:-88,width:288,height:220),
                     CGRect(x:-122,y:-260,width:288,height:220),CGRect(x:-122,y:84,width:288,height:220)] {
            allSides = allSides && contours(StickyGlassSilhouette(orb:CGRect(x:0,y:0,width:44,height:44),menu:.zero,submenu:.zero,coach:card).path(in:.zero)) == 1
        }
        check(allSides,"standard native meniscus joins the coach on all four sides without an internal rim")
        let hintParent=CGRect(x:400,y:300,width:300,height:280)
        let hintCases: [(CGRect,CGPoint)] = [
            (CGRect(x:112,y:424,width:280,height:32),CGPoint(x:400,y:440)),
            (CGRect(x:708,y:424,width:280,height:32),CGPoint(x:700,y:440)),
            (CGRect(x:410,y:260,width:280,height:32),CGPoint(x:550,y:300)),
            (CGRect(x:410,y:588,width:280,height:32),CGPoint(x:550,y:580))]
        var hintJoined=true, noInternalRim=true, hiddenHintJoined=true
        for (child,seam) in hintCases {
            let attachment=StickyGlassAttachment(parent:hintParent,child:child,parentRadius:18,
                childRadius:16,startWidth:3.2,endWidth:3.2)
            let path=attachment.joining(Path(roundedRect:hintParent,cornerRadius:18))
            hintJoined = hintJoined && contours(path) == 1 && path.contains(seam)
            let rim=path.cgPath.copy(strokingWithWidth:0.9,lineCap:.butt,lineJoin:.miter,miterLimit:10)
            noInternalRim = noInternalRim && !rim.contains(seam,using:.evenOdd)
            let hidden=HiddenOrbControlSilhouette(parent:hintParent,child:.zero,parentRadius:18,
                attachments:[attachment]).path(in:.zero)
            hiddenHintJoined = hiddenHintJoined && contours(hidden) == 1 && hidden.contains(seam)
        }
        check(hintJoined,"shared attachments join thin hint necks on all four sides")
        check(noInternalRim,"the parent rim disappears inside the hint neck instead of crossing it")
        check(hiddenHintJoined,"hidden-orb controls use the same unified attachment contour")
        var elasticJoined=true
        for side in [OrbEdge.left,.right] {
            for y: CGFloat in [-100,0,100] {
                for width: CGFloat in [6,13] {
                    for bend: CGFloat in [-12,0,12] {
                        let dock=OrbEdgePose(side:side,spread:1,pull:0)
                        let root=CGRect(x:-22,y:-22,width:44,height:44)
                        let coach=CGRect(x:side == .left ? 62 : -350,y:y-110,width:288,height:220)
                        let shape=StickyGlassSilhouette(orb:root,menu:.zero,submenu:.zero,edgePose:dock,coach:coach,coachNeckWidth:width,coachNeckBend:bend)
                        elasticJoined = elasticJoined && contours(shape.path(in:.zero)) == 1
                    }
                }
            }
        }
        check(elasticJoined,"stretching and bending the native coach neck retains one glass body on both walls and in corners")
    }
}
