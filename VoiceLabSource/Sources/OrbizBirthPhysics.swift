import Foundation

/// Native port of the accepted v5 study. Fixed-step integration keeps flight,
/// body alignment and the captured pair's angular momentum in one simulation.
struct OrbizBirthPhysics {
    static let duration = 6.0
    static let centroids = [[31.576640933848605, 46.1156962818849], [88.77046665910453, 73.88430371811518]]
    static let rest = 90.80603303598919
    let samples: [[Double]]
    let capture: Double
    let reboundPerBody: Double
    let captureAngle: Double
    let finalAngle: Double

    static func smooth(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let x = min(1, max(0, (t-a)/(b-a)))
        return x*x*(3-2*x)
    }
    func sample(_ time: Double) -> [Double] {
        let p = min(Double(samples.count-1), max(0, time*120)), i = Int(p)
        return zip(samples[i], samples[min(i+1, samples.count-1)]).map { $0+($1-$0)*(p-Double(i)) }
    }

    init(attraction: Double = 180_000_000) {
        let inertia = 1270.3407695889327, rest = Self.rest, dt = 1.0/960
        let restAngle = atan2(Self.centroids[1][1]-Self.centroids[0][1], Self.centroids[1][0]-Self.centroids[0][0])
        func wrap(_ x: Double) -> Double { atan2(sin(x), cos(x)) }
        func smooth(_ t: Double, _ a: Double, _ b: Double) -> Double { Self.smooth(t,a,b) }
        var q = [1300.0,160], u = [-600.0,36]
        var phi = atan2(q[1],q[0]), theta = phi-restAngle
        var angles = [theta+0.12,theta-0.12], w = [0.0,0.0]
        var delta = [0.0,0.0], dv = [0.0,0.0]
        var contact: Double?, momentum = 0.0, radius = hypot(q[0],q[1]), rv = 0.0
        var detent: Double?, rebound = 0.0, contactAngle = 0.0, result: [[Double]] = []
        for step in 0...5760 {
            let t = Double(step)*dt
            var pos: [Double], a: [Double]
            if t < 0.36 {
                let env = smooth(t,0,0.10)*(1-smooth(t,0.22,0.36))
                let tx = env*2.6*sin(2 * .pi*10*t), ty = env*0.6*sin(2 * .pi*13*t)
                pos = [-q[0]/2-tx,-q[1]/2-ty,q[0]/2+tx,q[1]/2+ty]
                let tw = env*0.025*sin(2 * .pi*10*t)
                a = [angles[0]+tw,angles[1]-tw]
            } else if contact == nil {
                radius = hypot(q[0],q[1])
                let n = q.map { $0/radius }, tangent = [-n[1],n[0]]
                let orbitalW = (q[0]*u[1]-q[1]*u[0])/(radius*radius)
                phi += wrap(atan2(q[1],q[0])-phi)
                let desired = phi-restAngle, frequency = 4+28*pow(1-min(1,(radius-rest)/900),2)
                let torque = (0..<2).map { -inertia*(frequency*frequency*wrap(angles[$0]-desired)+1.4*frequency*(w[$0]-orbitalW)) }
                let reaction = -(torque[0]+torque[1])/radius
                let gravity = -0.5*attraction*radius/pow(radius*radius+110*110,1.5)
                for k in 0..<2 {
                    u[k] += (2*(gravity*n[k]+reaction*tangent[k])-0.08*u[k])*dt
                    q[k] += u[k]*dt
                }
                for i in 0..<2 {
                    w[i] += (torque[i]/inertia-0.08*w[i])*dt
                    angles[i] += w[i]*dt
                }
                let next = hypot(q[0],q[1])
                if next <= rest {
                    contact = t; phi += wrap(atan2(q[1],q[0])-phi); theta = phi-restAngle
                    contactAngle = theta
                    momentum = 0.5*(q[0]*u[1]-q[1]*u[0])+inertia*(w[0]+w[1])
                    let radial = (q[0]*u[0]+q[1]*u[1])/next
                    let incomingW = (q[0]*u[1]-q[1]*u[0])/(rest*rest)
                    radius = rest; rv = -radial*0.055
                    for i in 0..<2 { delta[i] = wrap(angles[i]-theta); dv[i] = w[i]-incomingW }
                }
                pos = [-q[0]/2,-q[1]/2,q[0]/2,q[1]/2]; a = angles
            } else {
                let age = t-contact!, moment = radius*radius/2+2*inertia
                for i in 0..<2 {
                    dv[i] += (-600*delta[i]-48*dv[i])*dt; delta[i] += dv[i]*dt
                }
                var omega = (momentum-inertia*(dv[0]+dv[1]))/moment
                let resistance = 0.6+1.8*smooth(age,0.12,0.50)
                if abs(omega)<2 && age>0.45 && detent == nil { detent = (theta/(2 * .pi)).rounded()*2 * .pi }
                var torque = -resistance*momentum
                if let detent {
                    torque += moment*(-24*smooth(age,0.45,0.8)*(theta-detent)-6.5*omega*smooth(age,0.8,1.3))
                }
                momentum += torque*dt
                omega = (momentum-inertia*(dv[0]+dv[1]))/moment; theta += omega*dt
                rv += (radius*omega*omega-1800*(radius-rest)-80*rv)*dt; radius += rv*dt
                if radius<rest { radius=rest; rv=max(0,-rv*0.035) }
                rebound=max(rebound,radius-rest)
                if age>2 && abs(omega)<0.0005 && abs(wrap(theta))<0.0001 && abs(rv)<0.001 {
                    theta=(theta/(2 * .pi)).rounded()*2 * .pi; momentum=0; rv=0; radius=rest
                    delta=[0,0]; dv=[0,0]
                }
                q=[radius*cos(theta+restAngle),radius*sin(theta+restAngle)]
                pos=[-q[0]/2,-q[1]/2,q[0]/2,q[1]/2]; a=delta.map { theta+$0 }
            }
            if step%8 == 0 { result.append([pos[0],pos[1],a[0],pos[2],pos[3],a[1]]) }
        }
        samples=result; capture=contact ?? Self.duration; reboundPerBody=rebound/2
        captureAngle=contactAngle; finalAngle=theta
    }
}
