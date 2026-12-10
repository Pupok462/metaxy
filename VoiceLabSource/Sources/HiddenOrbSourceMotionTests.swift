import AppKit

/// Source-flight canvases can begin far from the native-size panel. Hit
/// geometry remains in the actual content's coordinates throughout the trip.
@MainActor enum HiddenOrbSourceMotionTests {
    static func run() {
        for origin in [CGPoint(x:620,y:320),CGPoint(x:-1410,y:120),CGPoint(x:200,y:940)] {
            let frame=CGRect(origin:origin,size:CGSize(width:368,height:240))
            let faces=[HiddenOrbHitRegion(rect:CGRect(x:0,y:0,width:368,height:160),corner:18),
                       HiddenOrbHitRegion(rect:CGRect(x:0,y:172,width:368,height:68),corner:11)]
            func world(_ local: CGPoint) -> CGPoint {
                CGPoint(x:frame.minX+local.x,y:frame.maxY-local.y)
            }
            for point in [CGPoint(x:184,y:80),CGPoint(x:184,y:200)] {
                SelfTests.assert(HiddenOrbPresentation.containsScreenPoint(world(point),frame:frame,regions:faces),
                                 "hidden source: native panel ink receives clicks on offset displays")
            }
            for point in [CGPoint(x:0,y:0),CGPoint(x:184,y:166),CGPoint(x:-20,y:80),CGPoint(x:390,y:80)] {
                SelfTests.assert(!HiddenOrbPresentation.containsScreenPoint(world(point),frame:frame,regions:faces),
                                 "hidden source: corners, body gap and flight envelope pass through")
            }
        }
    }
}
