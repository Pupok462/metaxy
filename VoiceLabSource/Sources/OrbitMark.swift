import AppKit
import SwiftUI

/// «Metaxy»: two independent voices, with room for an answer between them.
/// Dock, menu bar and Orbiz all use these exact contours.
struct OrbitMark: Shape {
    var lobe: Int? = nil
    static let aspectRatio: CGFloat = 1
    static let viewBox = CGRect(x: 0, y: 0, width: 120, height: 120)
    private static let base: [CGPoint] = [
        .init(x:60,y:13), .init(x:46,y:10), .init(x:27,y:19), .init(x:15,y:33),
        .init(x:3,y:47), .init(x:1,y:64), .init(x:11,y:75),
        .init(x:20,y:85), .init(x:35,y:86), .init(x:48,y:81),
        .init(x:55,y:78), .init(x:52,y:75), .init(x:44,y:72),
        .init(x:33,y:68), .init(x:30,y:62), .init(x:35,y:56),
        .init(x:41,y:48), .init(x:58,y:44), .init(x:65,y:34),
        .init(x:73,y:24), .init(x:72,y:15), .init(x:60,y:13)
    ]
    private static let gesture: [CGPoint] = [
        .init(x:4,y:1), .init(x:3,y:-1), .init(x:-1,y:-2), .init(x:-2,y:0),
        .init(x:-3,y:3), .init(x:-2,y:4), .init(x:2,y:1),
        .init(x:5,y:0), .init(x:8,y:-3), .init(x:10,y:-6),
        .init(x:8,y:-6), .init(x:4,y:-5), .init(x:-1,y:-6),
        .init(x:-5,y:-5), .init(x:-6,y:-1), .init(x:-3,y:3),
        .init(x:0,y:5), .init(x:5,y:6), .init(x:7,y:4),
        .init(x:6,y:1), .init(x:4,y:2), .init(x:4,y:1)
    ]
    static func contour(_ index: Int, amount: Double = 0) -> CGPath {
        let a = amount.isFinite ? CGFloat(min(1, max(0, amount))) : 0
        func point(_ i: Int) -> CGPoint {
            var p = CGPoint(x: base[i].x + gesture[i].x*a, y: base[i].y + gesture[i].y*a)
            if index == 1 {
                p = CGPoint(x: 120-p.x, y: 120-p.y)
                p.x += (p.y-60)*0.025 + 2.5
            } else { p.x -= 2.5 }
            return p
        }
        let path = CGMutablePath()
        path.move(to: point(0))
        for i in stride(from: 1, to: base.count, by: 3) {
            path.addCurve(to: point(i+2), control1: point(i), control2: point(i+1))
        }
        path.closeSubpath()
        return path
    }
    static func geometry(in rect: CGRect, lobe: Int? = nil, first: Double = 0, second: Double = 0) -> CGPath {
        let scale = min(rect.width / viewBox.width, rect.height / viewBox.height)
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: rect.midX - 60*scale, ty: rect.midY - 60*scale)
        let mark = CGMutablePath()
        for index in (lobe.map { [$0] } ?? [0, 1]) {
            mark.addPath(contour(index, amount: index == 0 ? first : second), transform: transform)
        }
        return mark
    }
    func path(in rect: CGRect) -> Path { Path(Self.geometry(in: rect, lobe: lobe)) }
    static func menuBarImage(description: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(geometry(in: rect.insetBy(dx: 0.5, dy: 0.5)))
            context.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}
