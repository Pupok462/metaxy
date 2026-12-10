import AppKit
import SwiftUI

/// The label shares the panel's attachment face and glass, but never owns input.
enum OrbWheelHint {
    static let maximumSize = CGSize(width: 272, height: 32)
    static let fontSize: CGFloat = 12

    static func frame(text: String, reserved: CGRect, ring: CGRect) -> CGRect {
        guard !reserved.isNull, !reserved.isEmpty else { return .null }
        let width = min(reserved.width, ceil((text as NSString).size(withAttributes:
            [.font: NSFont.systemFont(ofSize: fontSize, weight: .medium)]).width) + 26)
        let side = StickyOrbGeometry.side(of: reserved, around: ring)
        let x = side == .right ? reserved.minX : side == .left ? reserved.maxX - width : reserved.midX - width / 2
        return CGRect(x: x, y: reserved.minY, width: width, height: reserved.height)
    }
}

/// Shared caption typography for the wheel and compact settings actions.
struct OrbWheelHintLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: OrbWheelHint.fontSize, weight: .medium))
            .foregroundStyle(.white.opacity(0.96)).lineLimit(1)
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Keep the subtitle metaphor a screen with lines, without a chat-bubble tail.
private struct OrbCaptionFrame: Shape {
    func path(in rect: CGRect) -> Path {
        Path(roundedRect: rect.insetBy(dx: 0.8, dy: 0.8), cornerRadius: rect.height * 0.17)
    }
}

private struct OrbCaptionLine: Shape {
    var start: CGFloat
    var end: CGFloat
    var row: CGFloat
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let y = rect.minY + rect.height * row
        path.move(to: CGPoint(x: rect.minX + rect.width * start, y: y))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * end, y: y))
        return path
    }
}

private struct OrbCaptionGlyph: View {
    let size: CGFloat
    var first: CGFloat = 0
    var second: CGFloat = 0
    var ink: Double = 1
    private var stroke: StrokeStyle { .init(lineWidth: size * 0.095, lineCap: .round, lineJoin: .round) }
    var body: some View {
        ZStack {
            OrbCaptionFrame().stroke(style: stroke)
            OrbCaptionLine(start: 0.20, end: 0.43, row: 0.68).stroke(style: stroke)
            OrbCaptionLine(start: 0.57, end: 0.80, row: 0.68).stroke(style: stroke)
            OrbCaptionLine(start: 0.20, end: 0.80, row: 0.30)
                .trim(from: 0, to: first).stroke(style: stroke).opacity(ink)
            OrbCaptionLine(start: 0.20, end: 0.66, row: 0.49)
                .trim(from: 0, to: second).stroke(style: stroke).opacity(ink)
        }.frame(width: size * 1.25, height: size * 0.91)
    }
}

/// A clock exists only while a glyph is hovered; the panel never animates.
private struct OrbGlyphLoop<Content: View>: View {
    let content: (Double) -> Content
    @State private var began = Date()
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            content(max(0, context.date.timeIntervalSince(began)))
        }
    }
}

private func orbGlyphEase(_ value: Double) -> CGFloat {
    CGFloat((1 - cos(.pi * min(1, max(0, value)))) / 2)
}

private struct OrbCaptionHover: View {
    let size: CGFloat
    var body: some View {
        OrbGlyphLoop { elapsed in
            let phase = elapsed.truncatingRemainder(dividingBy: 2.6)
            return OrbCaptionGlyph(size: size,
                first: orbGlyphEase((phase - 0.12) / 0.42),
                second: orbGlyphEase((phase - 0.40) / 0.42),
                ink: 1 - Double(orbGlyphEase((phase - 1.65) / 0.40)))
        }
    }
}

private struct OrbMicrophoneHover: View {
    let size: CGFloat
    var body: some View {
        OrbGlyphLoop { elapsed in
            let phase = elapsed.truncatingRemainder(dividingBy: 2.4)
            let fill = phase < 1.2 ? orbGlyphEase((phase - 0.15) / 0.85)
                : 1 - orbGlyphEase((phase - 1.2) / 0.85)
            return Image(systemName: "mic")
                .overlay {
                    Image(systemName: "mic.fill")
                        .mask {
                            GeometryReader { geometry in
                                // The lower third is the unchanged stand and pickup arc.
                                Rectangle().frame(height: geometry.size.height * (0.34 + 0.66 * fill))
                                    .frame(maxHeight: .infinity, alignment: .bottom)
                            }
                        }
                }
                .font(.system(size: size, weight: .medium))
        }
    }
}

private struct OrbTranslationBubble: Shape {
    var rightTail = false
    func path(in rect: CGRect) -> Path {
        var path = Path()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        path.move(to: point(0.18, 0.04))
        path.addLine(to: point(0.82, 0.04))
        path.addQuadCurve(to: point(0.96, 0.18), control: point(0.96, 0.04))
        path.addLine(to: point(0.96, 0.66))
        path.addQuadCurve(to: point(0.82, 0.80), control: point(0.96, 0.80))
        if rightTail {
            path.addLine(to: point(0.79, 0.80)); path.addLine(to: point(0.79, 1.0))
            path.addLine(to: point(0.57, 0.80))
        } else {
            path.addLine(to: point(0.43, 0.80)); path.addLine(to: point(0.21, 1.0))
            path.addLine(to: point(0.21, 0.80))
        }
        path.addLine(to: point(0.18, 0.80))
        path.addQuadCurve(to: point(0.04, 0.66), control: point(0.04, 0.80))
        path.addLine(to: point(0.04, 0.18))
        path.addQuadCurve(to: point(0.18, 0.04), control: point(0.04, 0.04))
        path.closeSubpath()
        return path
    }
}

/// Keep both letters upright as their speech bubbles exchange positions.
private struct OrbTranslationGlyph: View {
    let size: CGFloat
    var turn: CGFloat = 0
    private var x: CGFloat { -size * 0.28 * cos(.pi * turn) }
    private var y: CGFloat { -size * 0.17 * cos(.pi * turn) + size * 0.38 * sin(.pi * turn) }
    var body: some View {
        ZStack {
            ZStack {
                OrbTranslationBubble().stroke(style: .init(lineWidth: size * 0.085, lineCap: .round, lineJoin: .round))
                Text("A").font(.system(size: size * 0.67, weight: .semibold)).offset(y: -size * 0.075)
            }.frame(width: size * 0.94, height: size * 0.93).offset(x: x, y: y)
            OrbTranslationBubble(rightTail: true).fill()
                .frame(width: size * 0.94, height: size * 0.93).offset(x: -x, y: -y)
            Text("文").font(.system(size: size * 0.61, weight: .bold))
                .offset(x: -x, y: -y - size * 0.075).blendMode(.destinationOut)
        }.compositingGroup().frame(width: size * 1.58, height: size * 1.30)
    }
}

private struct OrbTranslationHover: View {
    let size: CGFloat
    var body: some View {
        OrbGlyphLoop { elapsed in
            let phase = elapsed.truncatingRemainder(dividingBy: 2.8)
            let turn = phase < 1.4 ? orbGlyphEase((phase - 0.25) / 0.85)
                : 1 + orbGlyphEase((phase - 1.65) / 0.85)
            return OrbTranslationGlyph(size: size, turn: turn)
        }
    }
}

struct OrbWheelGlyph: View {
    let control: OrbControl
    let fallback: String
    var size: CGFloat = 17
    var active = false
    var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var animating: Bool { hovered && !reducedMotion }
    private var symbol: Image {
        Image(systemName: control == .ownVoice ? "person.wave.2" : control == .language ? "translate" : fallback)
    }

    @ViewBuilder private var animatedSymbol: some View {
        switch control {
        case .settings:
            symbol.symbolEffect(.rotate.wholeSymbol, options: .repeating.speed(0.45), isActive: animating)
        case .ownVoice:
            symbol.symbolEffect(.variableColor.cumulative.dimInactiveLayers, options: .repeating.speed(0.8), isActive: animating)
        default:
            symbol
        }
    }

    var body: some View {
        ZStack {
            if control == .captions {
                if animating { OrbCaptionHover(size: size) }
                else { OrbCaptionGlyph(size: size) }
            } else if control == .language {
                if animating { OrbTranslationHover(size: size) }
                else { OrbTranslationGlyph(size: size) }
            } else if control == .dictation && animating {
                OrbMicrophoneHover(size: size)
            } else {
                animatedSymbol
                    .font(.system(size: size, weight: .medium))
                    .symbolEffectsRemoved(!animating)
                    // Discard the native effect's return-to-rest tail on exit.
                    .id(animating)
            }
            if active {
                Circle().fill(.white).frame(width: 3, height: 3).offset(y: size * 0.84)
            }
        }
    }
}
