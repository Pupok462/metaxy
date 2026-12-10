import Foundation

/// All frames are in AppKit screen points. Store the header separately so
/// opening the transcript does not change the pointer's grab offset.
struct CaptionDocking {
    /// The contact normal and position along a rounded tile edge, relative
    /// to the orb. Screen coordinates would lose the contact when it moves.
    struct Attachment: Codable, Equatable {
        let normal: CGPoint
        let anchor: CGPoint
        let depth: Int

        var isValid: Bool {
            normal.x.isFinite && normal.y.isFinite && anchor.x.isFinite && anchor.y.isFinite &&
                abs(hypot(normal.x, normal.y) - 1) < 0.001 &&
                (0...1).contains(anchor.x) && (0...1).contains(anchor.y) && (0...2).contains(depth)
        }
    }
    private(set) var attachment: Attachment?
    private(set) var floating: CGRect?
    private(set) var draggedHeader: CGRect?
    private var grabFrame: CGRect?
    private var released = false
    static let breakDistance: CGFloat = 60
    static let captureDistance: CGFloat = 32

    struct Contact {
        let hub: CGPoint
        let radius: CGFloat
        let visibleCount: Int

        func gap(to header: CGRect) -> CGFloat {
            guard let tile = CaptionStackLayout.nearestTile(in: header, to: hub, visibleCount: visibleCount) else { return .infinity }
            return max(0, CaptionStackLayout.distance(from: hub, to: tile.rect) - radius)
        }
    }

    init(floating: CGRect? = nil, attachment: Attachment? = nil) {
        self.floating = floating
        self.attachment = floating == nil && attachment?.isValid == true ? attachment : nil
    }

    private static let joinedGap: CGFloat = 7

    private static func tile(in header: CGRect, depth: Int) -> CGRect {
        let current = CaptionStackLayout.currentTile(in: header, history: false, extendsUp: false)
        guard depth > 0 else { return current }
        return CGRect(x: current.minX, y: current.maxY + CaptionStackLayout.spacing +
            CGFloat(depth - 1) * (CaptionStackLayout.previousHeight + CaptionStackLayout.spacing),
            width: current.width, height: CaptionStackLayout.previousHeight)
    }

    /// The native stack is bottom-aligned in a stable 202pt header. Empty
    /// previous-row slots are not painted or clickable and may share the
    /// wheel's envelope. Keep the footer and every occupied row reserved.
    static func occupiedFrame(in header: CGRect, visibleCount: Int, history: Bool) -> CGRect {
        guard !history else { return header }
        let top = tile(in: header, depth: max(0, min(3, visibleCount) - 1)).maxY
        return CGRect(x: header.minX, y: header.minY, width: header.width,
                      height: min(header.height, max(0, top - header.minY)))
    }

    /// Move the entire stack clear of the circle, including older visible rows.
    private static func clear(_ header: CGRect, along normal: CGPoint, contact: Contact) -> CGRect {
        func offset(_ amount: CGFloat) -> CGRect { header.offsetBy(dx: normal.x * amount, dy: normal.y * amount) }
        func gap(_ frame: CGRect) -> CGFloat {
            guard let tile = CaptionStackLayout.nearestTile(in: frame, to: contact.hub, visibleCount: contact.visibleCount) else { return .infinity }
            return CaptionStackLayout.distance(from: contact.hub, to: tile.rect) - contact.radius
        }
        guard gap(header) < joinedGap else { return header }
        var low: CGFloat = 0, high: CGFloat = max(header.width, header.height) + contact.radius * 2 + joinedGap
        for _ in 0..<36 {
            let mid = (low + high) / 2
            if gap(offset(mid)) < joinedGap { low = mid } else { high = mid }
        }
        return offset(high)
    }

    private static func contactAttachment(header: CGRect, contact: Contact) -> Attachment? {
        guard var nearest = CaptionStackLayout.nearestTile(in: header, to: contact.hub, visibleCount: contact.visibleCount) else { return nil }
        var frame = header
        if CaptionStackLayout.distance(from: contact.hub, to: nearest.rect) <= contact.radius {
            let dx = nearest.rect.midX - contact.hub.x, dy = nearest.rect.midY - contact.hub.y
            let length = hypot(dx, dy)
            let outward = length > 0.001 ? CGPoint(x: dx / length, y: dy / length) : CGPoint(x: 0, y: -1)
            frame = clear(frame, along: outward, contact: contact)
            guard let next = CaptionStackLayout.nearestTile(in: frame, to: contact.hub, visibleCount: contact.visibleCount) else { return nil }
            nearest = next
        }
        let core = nearest.rect.insetBy(dx: CaptionStackLayout.cornerRadius, dy: CaptionStackLayout.cornerRadius)
        let q = CGPoint(x: min(max(contact.hub.x, core.minX), core.maxX),
                        y: min(max(contact.hub.y, core.minY), core.maxY))
        let dx = q.x - contact.hub.x, dy = q.y - contact.hub.y, length = hypot(dx, dy)
        guard length > 0.001, core.width > 0, core.height > 0 else { return nil }
        return Attachment(normal: CGPoint(x: dx / length, y: dy / length),
            anchor: CGPoint(x: (q.x - core.minX) / core.width, y: (q.y - core.minY) / core.height), depth: nearest.depth)
    }

    func attachedDock(default dock: CGRect, contact: Contact, screen: CGRect) -> CGRect {
        let size = Self.fit(dock, in: screen).size
        let empty = CGRect(origin: .zero, size: size)
        let depth = min(attachment?.depth ?? 0, max(0, min(3, contact.visibleCount) - 1))
        let desired: CGRect
        if let attachment {
            let core = Self.tile(in: empty, depth: depth).insetBy(dx: CaptionStackLayout.cornerRadius, dy: CaptionStackLayout.cornerRadius)
            let reach = contact.radius + Self.joinedGap + CaptionStackLayout.cornerRadius
            let q = CGPoint(x: contact.hub.x + attachment.normal.x * reach,
                            y: contact.hub.y + attachment.normal.y * reach)
            desired = Self.clear(empty.offsetBy(dx: q.x - core.minX - attachment.anchor.x * core.width,
                dy: q.y - core.minY - attachment.anchor.y * core.height), along: attachment.normal, contact: contact)
        } else {
            desired = Self.fit(dock, in: screen)
        }
        let fitted = Self.fit(desired, in: screen)
        if contact.gap(to: fitted) >= Self.joinedGap - 0.01 && contact.gap(to: fitted) <= Self.captureDistance { return fitted }
        // Screen fitting can move the current row away from the orb even for
        // the default dock. Repair that contact as well as a saved attachment.
        // At a display edge, choose the nearest reachable contact on the orb.
        // Keep the saved contact so moving away from the edge restores it.
        var candidates = [Self.fit(dock, in: screen)]
        for step in 0..<32 {
            let angle = CGFloat(step) * .pi / 16
            let normal = CGPoint(x: cos(angle), y: sin(angle))
            let row = Self.tile(in: empty, depth: depth)
            let centered = empty.offsetBy(dx: contact.hub.x - row.midX, dy: contact.hub.y - row.midY)
            candidates.append(Self.fit(Self.clear(centered, along: normal, contact: contact), in: screen))
        }
        return candidates.filter { contact.gap(to: $0) >= Self.joinedGap - 0.01 && contact.gap(to: $0) <= Self.captureDistance }
            .min { hypot($0.midX - desired.midX, $0.midY - desired.midY) < hypot($1.midX - desired.midX, $1.midY - desired.midY) } ?? fitted
    }

    static func fit(_ rect: CGRect, in screen: CGRect) -> CGRect {
        let safe = screen.insetBy(dx: 3, dy: 3)
        let w = min(rect.width, safe.width), h = min(rect.height, safe.height)
        return CGRect(x: min(max(rect.minX, safe.minX), safe.maxX - w),
                      y: min(max(rect.minY, safe.minY), safe.maxY - h), width: w, height: h)
    }

    func header(dock: CGRect, in screen: CGRect) -> CGRect {
        Self.fit(draggedHeader ?? floating ?? dock, in: screen)
    }

    func standaloneHeader(dock: CGRect, in screen: CGRect) -> CGRect {
        let fallback = CGRect(x: screen.midX - 190, y: screen.minY + 28,
                              width: 380, height: CaptionStackLayout.headerHeight)
        return header(dock: dock.isNull || dock.isEmpty ? fallback : dock, in: screen)
    }

    mutating func dropDetached() {
        if let draggedHeader { floating = draggedHeader }
        attachment = nil
        draggedHeader = nil; grabFrame = nil; released = false
    }

    private func distance(_ frame: CGRect, from dock: CGRect) -> CGFloat {
        hypot(frame.midX - dock.midX, frame.minY - dock.minY)
    }

    mutating func move(by delta: CGPoint, dock: CGRect, screen: CGRect) {
        if grabFrame == nil {
            grabFrame = header(dock: dock, in: screen)
            released = floating != nil
        }
        guard let grabFrame else { return }
        let frame = Self.fit(grabFrame.offsetBy(dx: delta.x, dy: delta.y), in: screen)
        draggedHeader = frame
        if distance(frame, from: dock) >= Self.breakDistance { released = true }
    }

    func strength(dock: CGRect, contact: Contact? = nil) -> CGFloat {
        guard let draggedHeader else { return floating == nil ? 1 : 0 }
        let limit = released ? Self.captureDistance : Self.breakDistance
        let original = max(0, 1 - distance(draggedHeader, from: dock) / limit)
        guard released, let contact else { return original }
        return max(original, 1 - contact.gap(to: draggedHeader) / Self.captureDistance)
    }

    /// Return true for a magnetic release. The caller can settle back onto
    /// the live dock before clearing the last presentation frame.
    mutating func drop(dock: CGRect, overHub: Bool, contact: Contact? = nil) -> Bool {
        guard let draggedHeader else { return false }
        let attach = !released || distance(draggedHeader, from: dock) <= Self.captureDistance || overHub ||
            (contact.map { $0.gap(to: draggedHeader) <= Self.captureDistance } ?? false)
        floating = attach ? nil : draggedHeader
        if attach, released, let contact, contact.gap(to: draggedHeader) <= Self.captureDistance || overHub {
            attachment = Self.contactAttachment(header: draggedHeader, contact: contact)
        } else if !attach { attachment = nil }
        grabFrame = nil
        if !attach { self.draggedHeader = nil }
        return attach
    }

    mutating func settle(_ frame: CGRect?) {
        draggedHeader = frame
        grabFrame = nil
        released = false
    }
}
