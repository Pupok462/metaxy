import AppKit

/// Native version of the approved spiral study. Only forces determine the
/// approach; the accepted v5 solution owns the short contact and settling.
struct OrbizSpiralMotion {
    static let flightStart = 2.12
    static let shared = OrbizSpiralMotion(attraction: 0.5)
    static let source = OrbizBirthPhysics()
    static let step = 1.0 / 240
    struct State {
        var radius: Double
        var radialVelocity: Double
        var angle: Double
        var angularVelocity: Double
    }
    struct Capture { let time: Double; let state: State }
    let attraction: Double
    let capture: Capture
    let states: [State]
    var duration: Double { capture.time + OrbizBirthPhysics.duration - Self.source.capture }
    static let initialRadius = hypot(650.0, 113.6)
    static let initialAngle = atan2(-113.6, -650.0)
    static var contactRadius: Double { let s=source.sample(source.capture); return hypot(s[0],s[1]) }
    static var contactAngle: Double { let s=source.sample(source.capture); return atan2(s[1],s[0]) }
    init(attraction: Double) {
        self.attraction=min(2,max(0.4,attraction))
        var state=State(radius:Self.initialRadius,radialVelocity:0,angle:Self.initialAngle,angularVelocity:0)
        var samples=[state], contact: Capture?
        let dt=Self.step
        var pull=1.0
        for n in 1...6000 {
            let time=Double(n)*dt
            pull += (self.attraction-pull)*(1-exp(-dt/0.18))
            if time+1e-10 >= Self.flightStart {
                let r=state.radius,v=state.radialVelocity,w=state.angularVelocity,k=7.5*pull
                let acceleration = -k*(r-Self.contactRadius)-2*sqrt(k)*v
                let targetW=(0.45+3.4*(1-r/Self.initialRadius))*pow(pull,0.15)
                state.radialVelocity += acceleration*dt
                state.radius += state.radialVelocity*dt
                state.angularVelocity += (targetW-w)/0.30*dt
                let previous=state.angle
                state.angle += state.angularVelocity*dt
                let next=Self.contactAngle+(floor((previous-Self.contactAngle)/(2 * .pi))+1)*2 * .pi
                if state.radius<Self.contactRadius+9 && state.angle>=next {
                    contact=Capture(time:time,state:state)
                }
            }
            samples.append(state)
            if contact != nil { break }
        }
        precondition(contact != nil,"The bounded attraction model must reach contact")
        states=samples; capture=contact!
    }
    func sample(_ time: Double) -> State {
        let p=min(Double(states.count-1),max(0,time/Self.step)),i=Int(p),j=min(i+1,states.count-1),u=p-Double(i)
        let a=states[i],b=states[j]
        return State(radius:mix(a.radius,b.radius,u),radialVelocity:mix(a.radialVelocity,b.radialVelocity,u),
                     angle:mix(a.angle,b.angle,u),angularVelocity:mix(a.angularVelocity,b.angularVelocity,u))
    }
    private func mix(_ a:Double,_ b:Double,_ p:Double)->Double { a+(b-a)*p }
    private func phase(_ t:Double,_ a:Double,_ b:Double)->Double { OrbizBirthPhysics.smooth(t,a,b) }
    private func hermite(_ a:Double,_ b:Double,_ va:Double,_ vb:Double,_ time:Double)->Double {
        let d=0.22,u=min(1,max(0,time/d)),u2=u*u,u3=u2*u
        return (2*u3-3*u2+1)*a+(u3-2*u2+u)*d*va+(-2*u3+3*u2)*b+(u3-u2)*d*vb
    }
    /// Equal arc-length samples of the production cubic contours. The ready
    /// view itself renders the original cubic paths, not this sampled polygon.
    static let contours: [[CGPoint]] = (0..<2).map { side in
        var dense:[CGPoint]=[], current=CGPoint.zero
        OrbitMark.contour(side).applyWithBlock { item in
            let e=item.pointee
            if e.type == .moveToPoint { current=e.points[0] }
            if e.type == .addCurveToPoint {
                let a=current,b=e.points[0],c=e.points[1],d=e.points[2]
                for n in 0..<16 {
                    let t=CGFloat(n)/16,u=1-t
                    dense.append(CGPoint(x:u*u*u*a.x+3*u*u*t*b.x+3*u*t*t*c.x+t*t*t*d.x,
                                         y:u*u*u*a.y+3*u*u*t*b.y+3*u*t*t*c.y+t*t*t*d.y))
                }
                current=d
            }
        }
        dense.append(dense[0]); var lengths=[CGFloat(0)]
        for n in 1..<dense.count { lengths.append(lengths.last!+hypot(dense[n].x-dense[n-1].x,dense[n].y-dense[n-1].y)) }
        var j=0
        return (0..<144).map { n in
            let distance=lengths.last!*CGFloat(n)/144
            while lengths[j+1]<distance { j+=1 }
            let p=(distance-lengths[j])/(lengths[j+1]-lengths[j])
            return CGPoint(x:dense[j].x+(dense[j+1].x-dense[j].x)*p,y:dense[j].y+(dense[j+1].y-dense[j].y)*p)
        }
    }
    private static func area(_ points:[CGPoint])->Double {
        points.indices.reduce(0) { sum,i in let a=points[i],b=points[(i+1)%points.count];return sum+a.x*b.y-b.x*a.y }
    }
    private func local(_ side:Int,_ angle:Double)->[CGPoint] {
        let c=OrbizBirthPhysics.centroids[side],cs=cos(angle),sn=sin(angle),scale=145*1.182/120
        return Self.contours[side].map { p in
            let x=p.x-c[0],y=p.y-c[1]
            return CGPoint(x:(x*cs-y*sn)*scale,y:(x*sn+y*cs)*scale)
        }
    }
    private func cubic(_ a:CGPoint,_ b:CGPoint,_ c:CGPoint,_ d:CGPoint)->[CGPoint] {
        (0...16).map { n in
            let t=Double(n)/16,u=1-t
            return CGPoint(x:u*u*u*a.x+3*u*u*t*b.x+3*u*t*t*c.x+t*t*t*d.x,
                           y:u*u*u*a.y+3*u*u*t*b.y+3*u*t*t*c.y+t*t*t*d.y)
        }
    }
    private func birth(_ t:Double,_ side:Int)->(polygons:[[CGPoint]],center:CGPoint) {
        let q=t-Double(side)*0.09,sign=side==0 ? 1.0 : -1.0,wall=side==0 ? 0.0 : 1440.0
        let y=450+(side==0 ? -80.0 : 80.0),growth=phase(q,0.20,1.15),detach=1.94
        let cx=mix(-32,70,phase(q,0.20,1.70)),stretch=sin(.pi*phase(q,0.78,1.94))
        let rx=mix(32,50,growth)*(1+0.19*stretch),ry=44*growth*(1-0.16*stretch)
        let target=local(side,Self.source.sample(0.36)[side*3+2]).map { CGPoint(x:$0.x*sign,y:$0.y) }
        let first=atan2(target[0].y,target[0].x),orientation=Self.area(target)>0 ? 1.0 : -1.0,morph=phase(q,1.15,2.43)
        let body=target.enumerated().map { n,p in
            let a=first+orientation*2 * .pi*Double(n)/144
            return CGPoint(x:cx+mix(cos(a)*rx,p.x,morph),y:mix(sin(a)*ry*(1-0.10*cos(a)),p.y,morph))
        }
        let root=36*phase(q,0.20,0.92)*(1-phase(q,detach,detach+0.28)),px=min(22,max(-8,cx-24))
        let bend=sin(.pi*phase(q,0.75,detach))*7
        let half=min(root*0.60,(9+8*phase(q,0.6,1.25))*(1-phase(q,1.30,detach)))
        let recoil=phase(q,detach,detach+0.28),fx=mix(px,-2,recoil),fy=bend*(1-recoil)
        let foot=cubic(.init(x:-2,y:-root),.init(x:fx*0.3,y:-root),.init(x:fx*0.62,y:fy-half),.init(x:fx,y:fy-half))
            + cubic(.init(x:fx,y:fy+half),.init(x:fx*0.62,y:fy+half),.init(x:fx*0.3,y:root),.init(x:-2,y:root))
        let tailRecoil=phase(q,detach,detach+0.25),tx=mix(px,cx,tailRecoil),th=18*growth*(1-tailRecoil)
        let ty=bend*(1-tailRecoil),length=cx-tx
        let tail=cubic(.init(x:tx,y:ty-half),.init(x:tx+length*0.38,y:ty-half),.init(x:cx-length*0.40,y:-th),.init(x:cx,y:-th))
            + cubic(.init(x:cx,y:th),.init(x:cx-length*0.40,y:th),.init(x:tx+length*0.38,y:ty+half),.init(x:tx,y:ty+half))
        let shear=0.48*phase(q,0.6,1.64),localShear=shear*(1-phase(q,1.94,2.65))
        let polygons=[body,foot,tail].enumerated().map { part,points in
            var p=points.map { p in
                CGPoint(x:wall+sign*p.x,y:y+p.y-sign*(part==0 ? shear*cx+localShear*(p.x-cx) : shear*p.x))
            }
            if Self.area(p)<0 { p.reverse() };return p
        }
        return (polygons,CGPoint(x:wall+sign*cx,y:y-sign*shear*cx))
    }
    func pose(time:Double,size:CGSize)->OrbizBirthPose {
        let t=max(0,time),source=Self.source,joined=t>=capture.time
        let st=joined ? min(6,source.capture+t-capture.time) : 0.36
        let shrink=phase(st,4.45,5.55),radius=mix(145,StickyOrbGeometry.orbRadius,shrink)
        let fit=min(size.width/1440,size.height/900),scale=mix(fit,1,shrink)
        let extra=max(0,(size.width-1440*fit)/2),state=sample(t)
        let finalMatch=phase(st,5.1,5.8),glyphScale=radius*2*scale*(26/StickyOrbGeometry.orbDiameter)/120
        var polygons:[[CGPoint]]=[],centers:[CGPoint]=[],angles:[Double]=[]
        for side in 0..<2 {
            let sign=side==0 ? -1.0 : 1.0,c=OrbizBirthPhysics.centroids[side]
            var b=birth(t,side),center=b.center,angle=source.sample(0.36)[side*3+2],edge=sign
            if !joined && t>=Self.flightStart {
                let a=state.angle+Double(side) * .pi
                center=CGPoint(x:720+state.radius*cos(a),y:450+state.radius*sin(a))
                let rotation=(source.sample(source.capture)[side*3+2]-angle+a-(Self.contactAngle+Double(side) * .pi))*phase(t,Self.flightStart,Self.flightStart+0.65)
                for part in [0,2] { b.polygons[part]=b.polygons[part].map { p in
                    let x=p.x-b.center.x,y=p.y-b.center.y
                    return CGPoint(x:center.x+x*cos(rotation)-y*sin(rotation),y:center.y+x*sin(rotation)+y*cos(rotation))
                } }
                angle+=rotation
                let contraction=(Self.initialRadius-state.radius)/(Self.initialRadius-Self.contactRadius)
                edge=cos(a)/abs(cos(Self.initialAngle))*(1-phase(contraction,0,0.87))
            }
            if joined {
                let s=source.sample(st),age=t-capture.time,j=side*3
                center=CGPoint(x:720+s[j]*radius/145,y:450+s[j+1]*radius/145);angle=s[j+2];edge=0
                if age<0.22 {
                    let c=capture.state,a=c.angle+Double(side) * .pi,cs=cos(a),sn=sin(a)
                    let startAngle=source.sample(source.capture)[j+2]+a-(Self.contactAngle+Double(side) * .pi)
                    let end=source.sample(source.capture+0.22),lo=source.sample(source.capture+0.22-Self.step),hi=source.sample(source.capture+0.22+Self.step)
                    center.x=720+hermite(c.radius*cs,end[j],c.radialVelocity*cs-c.radius*c.angularVelocity*sn,(hi[j]-lo[j])*120,age)
                    center.y=450+hermite(c.radius*sn,end[j+1],c.radialVelocity*sn+c.radius*c.angularVelocity*cs,(hi[j+1]-lo[j+1])*120,age)
                    let endAngle=end[j+2]+((startAngle-end[j+2])/(2 * .pi)).rounded()*2 * .pi
                    angle=hermite(startAngle,endAngle,c.angularVelocity,(hi[j+2]-lo[j+2])*120,age)
                }
                var body=local(side,angle).map { CGPoint(x:center.x+$0.x*radius/145,y:center.y+$0.y*radius/145) }
                if Self.area(body)<0 { body.reverse() }
                b.polygons=[body,b.polygons[1],Array(repeating:center,count:34)]
            }
            let finalCenter=CGPoint(x:(c[0]-60)*glyphScale,y:(c[1]-60)*glyphScale)
            let projected=CGPoint(x:(center.x-720)*scale+edge*extra,y:(center.y-450)*scale)
            centers.append(CGPoint(x:mix(projected.x,finalCenter.x,finalMatch),y:mix(projected.y,finalCenter.y,finalMatch)))
            angles.append(mix(angle,2 * .pi,finalMatch))
            // Native rest matches the exact 120-point production view box;
            // this last subpixel correction removes the study's centroid bias.
            var target=Self.contours[side].map { CGPoint(x:($0.x-60)*glyphScale,y:($0.y-60)*glyphScale) }
            if Self.area(target)<0 { target.reverse() }
            for part in 0..<3 {
                let factor=part==1 ? sign : edge
                polygons.append(b.polygons[part].enumerated().map { n,p in
                    let dest=part==0 ? target[n] : finalCenter
                    return CGPoint(x:mix((p.x-720)*scale+factor*extra,dest.x,finalMatch),y:mix((p.y-450)*scale,dest.y,finalMatch))
                })
            }
        }
        return OrbizBirthPose(diameter:radius*2*scale,positions:centers,angles:angles,
            stretches:Array(repeating:CGSize(width:1,height:1),count:2),
            glassOpacity:joined ? phase(st,source.capture+0.04,source.capture+0.65) : 0,
            nameOpacity:phase(st,3.55,3.95)*(1-phase(st,4.45,4.85)),polygons:polygons)
    }
}
