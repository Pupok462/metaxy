import SwiftUI

struct CaptionPhrase: Identifiable, Equatable {
    struct ID: Hashable { let direction: Direction; let number: Int }
    let id: ID
    var text: String
    let began: Date
    var updated: Date
}

struct CaptionPhraseFeed {
    let direction: Direction
    private(set) var phrases: [CaptionPhrase] = []
    private var nextNumber = 0
    private var pendingSpace = false
    private var pendingBreak = false

    init(_ direction: Direction) { self.direction = direction }

    mutating func append(_ delta: String, at date: Date) {
        if let last = phrases.last, date.timeIntervalSince(last.updated) > 2.5 { pendingBreak = true }
        for character in delta {
            if character.isWhitespace {
                pendingSpace = true
                if character.isNewline { pendingBreak = true }
                continue
            }
            let previous = phrases.last?.text ?? ""
            let last = previous.last
            let closingMark = "»”’)]".contains(character)
            let sentenceEnd = pendingSpace && last.map { ".?!…»”".contains($0) } == true &&
                !["т.е.", "т.к.", "т.д.", "г.", "Dr.", "Mr.", "e.g."].contains(previous.split(separator:" ").last.map(String.init) ?? "")
            let full = (pendingSpace && previous.count >= 48) || previous.count >= 68
            let eastAsianEnd = last.map { "。！？".contains($0) } == true
            if phrases.isEmpty || pendingBreak || (!closingMark && (sentenceEnd || full || eastAsianEnd)) {
                var carry = ""
                if full, !pendingSpace, !pendingBreak, let space = previous.lastIndex(of: " ") {
                    carry = String(previous[previous.index(after: space)...])
                    phrases[phrases.count - 1].text = String(previous[..<space])
                }
                phrases.append(CaptionPhrase(id: .init(direction: direction, number: nextNumber), text: carry, began: date, updated: date))
                nextNumber += 1
                if phrases.count > 3 { phrases.removeFirst() }
            } else if pendingSpace { phrases[phrases.count - 1].text += " " }
            phrases[phrases.count - 1].text.append(character)
            phrases[phrases.count - 1].updated = date
            pendingSpace = false
            pendingBreak = false
        }
    }

    func projecting(_ draft: String, at date: Date) -> Self {
        guard !draft.isEmpty else { return self }
        var copy = self
        copy.append("\n" + draft, at: date)
        return copy
    }
}

struct LiveCaptionPhrases {
    var incoming = CaptionPhraseFeed(.incoming)
    var outgoing = CaptionPhraseFeed(.outgoing)
    private var draft = ""
    private var draftDate = Date.distantPast

    mutating func preview(_ value: String, at date: Date = Date()) {
        guard draft != value else { return }
        draft = value
        draftDate = date
    }

    mutating func append(_ text: String, direction: Direction, at date: Date = Date()) {
        if direction == .incoming {
            draft = ""
            incoming.append(text, at: date)
        } else { outgoing.append(text, at: date) }
    }

    func recent(includeOutgoing: Bool) -> [CaptionPhrase] {
        let all = incoming.projecting(draft, at: draftDate).phrases + (includeOutgoing ? outgoing.phrases : [])
        return Array(all.sorted {
            if $0.updated != $1.updated { return $0.updated < $1.updated }
            if $0.id.direction != $1.id.direction { return $0.id.direction == .incoming }
            return $0.id.number < $1.id.number
        }.suffix(3))
    }

    static func lifetime(depth: Int) -> Double { [9, 7, 5][min(2,depth)] }

    static func visible(_ phrases: [CaptionPhrase], at now: Date) -> [CaptionPhrase] {
        phrases.enumerated().compactMap { index, phrase in
            now.timeIntervalSince(phrase.updated) < lifetime(depth: phrases.count - index - 1) ? phrase : nil
        }
    }
}

/// Keep each phrase at its own native size while the other phrases move.
/// These dimensions also reserve a stable caption region in the NSPanel.
enum CaptionStackLayout {
    static let previousHeight: CGFloat = 40
    static let currentHeight: CGFloat = 78
    static let spacing: CGFloat = 5
    static let stackHeight = previousHeight * 2 + currentHeight + spacing * 2
    static let footerHeight: CGFloat = 16
    static let headerHeight = stackHeight + footerHeight + 18
    static let cornerRadius: CGFloat = 14
    static let horizontalPadding: CGFloat = 6
    static let latestCenterFromBottom =
        (headerHeight - stackHeight - footerHeight - spacing) / 2
        + footerHeight + spacing + currentHeight / 2

    /// AppKit screen coordinates. The latest tile always occupies this exact
    /// region even when no completed phrase is currently visible.
    static func currentTile(in panel: CGRect, history: Bool, extendsUp: Bool) -> CGRect {
        let offset = latestCenterFromBottom
        return CGRect(x: panel.minX + horizontalPadding,
                      y: panel.minY + offset - currentHeight / 2,
                      width: max(0, panel.width - horizontalPadding * 2), height: currentHeight)
    }

    /// The exact face shared by layout, glass and native ink. History is
    /// one reading surface, while live captions attach only the nearest row.
    static func surface(in header: CGRect, to anchor: CGPoint, visibleCount: Int, history: Bool) -> Attachment? {
        if history {
            let current=currentTile(in:header,history:false,extendsUp:false)
            return Attachment(depth:0,rect:CGRect(x:current.minX,y:current.minY,width:current.width,height:stackHeight))
        }
        return nearestTile(in:header,to:anchor,visibleCount:visibleCount)
    }

    struct Attachment: Equatable {
        let depth: Int
        let rect: CGRect
    }

    static func distance(from anchor: CGPoint, to box: CGRect) -> CGFloat {
        let radius = min(cornerRadius, min(box.width, box.height) / 2)
        let core = box.insetBy(dx: radius, dy: radius)
        let dx = max(core.minX - anchor.x, anchor.x - core.maxX, 0)
        let dy = max(core.minY - anchor.y, anchor.y - core.maxY, 0)
        return max(0, hypot(dx, dy) - radius)
    }

    /// The rows are bottom-aligned by LiveCaptionStack. Only the rows that
    /// are actually visible (or the empty-state row) may receive the glass
    /// connector. A bridge to the last row must never cross another row.
    static func nearestTile(in header: CGRect, to anchor: CGPoint, visibleCount: Int,
                            strength: CGFloat = 1, maximumDistance: CGFloat = .infinity) -> Attachment? {
        guard strength > 0 else { return nil }
        let current = currentTile(in: header, history: false, extendsUp: false)
        let count = max(1, min(3, visibleCount))
        let candidates = (0..<count).map { depth -> Attachment in
            if depth == 0 { return Attachment(depth: depth, rect: current) }
            return Attachment(depth: depth, rect: CGRect(x: current.minX,
                y: current.maxY + spacing + CGFloat(depth - 1) * (previousHeight + spacing),
                width: current.width, height: previousHeight))
        }.filter { !$0.rect.isEmpty && header.contains($0.rect) }
        func distance(_ tile: Attachment) -> CGFloat {
            // Use the rounded surface rather than a false connection to a
            // transparent corner; this is the same face the glass draws.
            Self.distance(from: anchor, to: tile.rect)
        }
        let nearest = candidates.min { a, b in
            let da = distance(a), db = distance(b)
            return abs(da - db) < 0.01 ? a.depth < b.depth : da < db
        }
        return nearest.flatMap { distance($0) <= maximumDistance ? $0 : nil }
    }
}

/// One fill, fitted to the same growing viewport as its only glass rim.
struct CaptionSurfaceTone: View {
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        RoundedRectangle(cornerRadius:CaptionStackLayout.cornerRadius)
            .fill(StudioGlassPalette.ink.opacity(contrast == .increased ? 0.94 : 0.68))
            .padding(0.8)
    }
}

struct CaptionGlassTile<Content: View>: View {
    let current: Bool
    var attached = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let face = RoundedRectangle(cornerRadius: CaptionStackLayout.cornerRadius)
        content()
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: current ? CaptionStackLayout.currentHeight : CaptionStackLayout.previousHeight)
            .background {
                if !attached {
                    OrbLens(shape: face)
                    CaptionSurfaceTone()
                }
            }
            .contentShape(face)
            .notebookHitZone()
    }

}

struct CaptionSpeaker: View {
    let direction: Direction
    var language: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: direction == .incoming ? "arrow.down.left" : "arrow.up.right")
                .font(.system(size: 9, weight: .bold))
                .accessibilityHidden(true)
            Text(L10n.text(direction == .incoming ? "Собеседник" : "Я"))
                .font(.system(size: 11, weight: .semibold))
            if let language, !language.isEmpty {
                Spacer(minLength: 4)
                Text(verbatim: language.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.white.opacity(0.10), in: Capsule())
            }
        }
        .foregroundStyle(.white.opacity(0.88))
    }
}

/// A frozen reading surface: new speech keeps streaming behind this view,
/// without moving the user's scroll position. An attached history shares the
/// growing host surface; standalone history retains individual glass cards.
struct CaptionHistoryStack: View {
    let turns: [TranscriptHistory.Turn]
    let incomingLanguage: String
    let outgoingLanguage: String
    var attached = false

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: CaptionStackLayout.spacing) {
                    ForEach(Array(turns.enumerated()), id: \.offset) { index, turn in
                        let face = RoundedRectangle(cornerRadius: CaptionStackLayout.cornerRadius)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                CaptionSpeaker(direction: turn.direction,
                                    language: turn.direction == .incoming ? incomingLanguage : outgoingLanguage)
                                Text(verbatim: String(format: "%02d:%02d", Int(turn.start) / 60, Int(turn.start) % 60))
                                    .font(.system(size: 9, design: .monospaced)).foregroundStyle(.white.opacity(0.76))
                            }
                            Text(verbatim: turn.text.trimmingCharacters(in: .whitespacesAndNewlines))
                                .font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background {
                            if !attached { OrbLens(shape: face); CaptionSurfaceTone() }
                        }
                        .id(index)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onAppear { if !turns.isEmpty { reader.scrollTo(turns.count - 1, anchor: .bottom) } }
        }
        .frame(height: CaptionStackLayout.stackHeight)
        .clipShape(RoundedRectangle(cornerRadius: CaptionStackLayout.cornerRadius))
        .notebookHitZone()
        .accessibilityLabel(L10n.text("История субтитров"))
        .accessibilityIdentifier("captions.history.scroll")
    }
}

struct LiveCaptionStack: View {
    let phrases: [CaptionPhrase]
    let incomingLanguage: String
    let outgoingLanguage: String
    var originalText: String? = nil
    var emptyText: String? = nil
    var visibleEntries: [CaptionPhrase]? = nil
    var linkedDepth: Int? = nil
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast

    private var movement: AnyTransition {
        guard !reduced else { return .opacity }
        return .asymmetric(insertion: .offset(y: 6).combined(with: .opacity),
                           removal: .offset(y: -8).combined(with: .opacity))
    }

    @ViewBuilder var body: some View {
        if let visibleEntries { stack(visibleEntries) }
        else {
            TimelineView(.periodic(from: .now, by: 0.3)) { clock in
                stack(LiveCaptionPhrases.visible(phrases, at: clock.date))
            }
        }
    }

    private func stack(_ entries: [CaptionPhrase]) -> some View {
            VStack(alignment:.leading, spacing: CaptionStackLayout.spacing) {
                ForEach(entries) { phrase in
                    let depth = entries.count - 1 - (entries.firstIndex(where: { $0.id == phrase.id }) ?? 0)
                    let outgoing = phrase.id.direction == .outgoing
                    CaptionGlassTile(current: depth == 0, attached: depth == linkedDepth) {
                        VStack(alignment: .leading, spacing: 3) {
                            if depth == 0 {
                                CaptionSpeaker(direction: phrase.id.direction,
                                               language: outgoing ? outgoingLanguage : incomingLanguage)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                if depth > 0 {
                                    Image(systemName: outgoing ? "arrow.up.right" : "arrow.down.left")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                Text(verbatim: phrase.text)
                                    .font(.system(size: depth == 0 ? 15 : 13, weight: depth == 0 ? .semibold : .medium))
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .foregroundStyle(.white.opacity(contrast == .increased || depth == 0 ? 1 : depth == 1 ? 0.91 : 0.80))
                            if depth == 0, !outgoing, let originalText, !originalText.isEmpty {
                                Text(verbatim: originalText)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.76))
                                    .lineLimit(1).truncationMode(.head)
                            }
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel((outgoing ? L10n.text("Я") + ", " + outgoingLanguage : L10n.text("Собеседник") + ", " + incomingLanguage) + ". " + phrase.text)
                    .transition(movement)
                }
                if entries.isEmpty, let emptyText {
                    CaptionGlassTile(current: true, attached: linkedDepth == 0) {
                        Label {
                            Text(L10n.text(emptyText)).font(.system(size: 13, weight: .medium)).lineLimit(2)
                        } icon: {
                            Image(systemName: "captions.bubble").font(.system(size: 15))
                        }
                        .foregroundStyle(.white.opacity(0.88))
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxWidth:.infinity,alignment:.leading)
            .frame(height: CaptionStackLayout.stackHeight, alignment: .bottom)
            .animation(reduced ? .easeOut(duration:0.14) : .easeOut(duration:0.24),value:entries.map(\.id))
    }
}
