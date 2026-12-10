import AppKit
import CoreText
import SwiftUI

/// Break at the last word that fits the actual text column and keep the newest lines.
struct CaptionTail: NSViewRepresentable {
    let message: String
    static let font = NSFont.systemFont(ofSize:13,weight:.medium)

    static func lastLines(_ message:String, width:CGFloat) -> String {
        guard width > 0 else { return "" }
        let text = message as NSString
        let typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(string:message,attributes:[.font:font]))
        var lines: [String] = []
        var start = 0
        while start < text.length {
            let count = CTTypesetterSuggestLineBreak(typesetter,start,Double(width))
            let length = count > 0 ? count : text.rangeOfComposedCharacterSequence(at:start).length
            lines.append(text.substring(with:NSRange(location:start,length:length)).trimmingCharacters(in:.whitespacesAndNewlines))
            start += length
        }
        return lines.suffix(2).joined(separator:"\n")
    }

    final class Label: NSTextField {
        var message = ""
        private var previousWidth: CGFloat = -1
        private var previousText = ""
        override func layout() {
            super.layout()
            guard bounds.width != previousWidth || previousText != message else { return }
            previousWidth = bounds.width
            previousText = message
            stringValue = CaptionTail.lastLines(message,width:bounds.width)
        }
    }
    func makeNSView(context: Context) -> Label {
        let label = Label(labelWithString:"")
        label.font = Self.font
        label.textColor = .white
        label.cell?.usesSingleLineMode = false
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byClipping
        label.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        return label
    }
    func updateNSView(_ label:Label,context:Context) {
        label.message = message
        label.setAccessibilityLabel(message)
        label.needsLayout = true
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:Label,context:Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let text = Self.lastLines(message,width:width)
        let lines = text.contains("\n") ? 2 : 1
        return CGSize(width:width,height:CGFloat(lines)*ceil(Self.font.ascender-Self.font.descender+Self.font.leading)+2)
    }
}
