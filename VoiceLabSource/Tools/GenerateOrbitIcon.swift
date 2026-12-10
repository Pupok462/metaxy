import AppKit
import CoreGraphics
import Foundation

/// Reproduce the production ICNS from OrbitMark's exact vector geometry.
/// Usage: ./Tools/generate-orbit-icon.sh
@main struct GenerateOrbitIcon {
    enum Ink: String {
        case blue, black
        var color: CGColor {
            self == .blue ? CGColor(srgbRed: 0.24, green: 0.48, blue: 0.86, alpha: 1)
                : CGColor(srgbRed: 23.0/255, green: 24.0/255, blue: 28.0/255, alpha: 1)
        }
    }
    static func render(side: Int, ink: Ink) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                bytesPerRow: side * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
        context.setShouldAntialias(true)
        let face = CGRect(x: 95, y: 103, width: 834, height: 834)
        let tile = CGPath(roundedRect: face, cornerWidth: 196, cornerHeight: 196, transform: nil)
        func gray(_ value: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
            CGColor(srgbRed: value, green: value, blue: value, alpha: alpha)
        }
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: gray(0, 0.29))
        context.setFillColor(gray(0.80))
        context.addPath(tile); context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.addPath(tile); context.clip()
        let gradient = CGGradient(colorsSpace: space, colors: [gray(0.99), gray(0.96), gray(0.88)] as CFArray, locations: [0, 0.52, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: 230, y: 940), end: CGPoint(x: 770, y: 95), options: [])
        context.restoreGState()
        let rim = CGPath(roundedRect: face.insetBy(dx: 2, dy: 2), cornerWidth: 194, cornerHeight: 194, transform: nil)
        context.setStrokeColor(gray(1, 0.66)); context.setLineWidth(3.5)
        context.addPath(rim); context.strokePath()
        context.saveGState()
        context.translateBy(x: 0, y: 1024); context.scaleBy(x: 1, y: -1)
        context.setFillColor(ink.color)
        context.addPath(OrbitMark.geometry(in: CGRect(x: 202, y: 202, width: 620, height: 620)))
        context.fillPath()
        context.restoreGState()
        guard let image = context.makeImage(), let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw NSError(domain: "OrbitIcon", code: 1)
        }
        return data
    }
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let ink = Ink(rawValue: CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "blue") else {
            throw NSError(domain: "OrbitIcon.InvalidInk", code: 2)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let suffix = scale == 2 ? "@2x" : ""
                let file = folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
                try render(side: size * scale, ink: ink).write(to: file)
            }
        }
    }
}
