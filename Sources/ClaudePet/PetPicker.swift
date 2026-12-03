import AppKit

/// The pets to choose from, side by side in tiles, each in its first idle frame; the one worn is ringed.
/// It sits under the menu bar panel's "Pet" row and opens with it.
final class PetPicker: NSView {
    struct Choice: Equatable {
        /// Nil for the built-in pixel pet.
        let id: String?
        let name: String
        /// Trimmed to the pet itself; nil while it is still being read.
        let image: CGImage?
        /// Pixel art: scaled without smoothing.
        let pixel: Bool
    }

    var choices: [Choice] = [] { didSet { if choices != oldValue { needsDisplay = true } } }
    var selectedID: String? { didSet { if selectedID != oldValue { needsDisplay = true } } }
    var onPick: ((String?) -> Void)?

    private static let tile = CGSize(width: 62, height: 80)
    private static let gap: CGFloat = 6
    private static let inset: CGFloat = 8
    private var hovered: Int? { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var pressed: Int?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func columns(_ width: CGFloat) -> Int {
        max(1, Int((width - 2 * Self.inset + Self.gap) / (Self.tile.width + Self.gap)))
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        let rows = (max(choices.count, 1) + columns(width) - 1) / columns(width)
        return 2 * Self.inset + CGFloat(rows) * Self.tile.height + CGFloat(rows - 1) * Self.gap
    }

    /// Tiles laid out from the left, the row centred as a whole.
    private func tileRect(_ index: Int) -> CGRect {
        let perRow = columns(bounds.width)
        let used = min(choices.count, perRow)
        let rowWidth = CGFloat(used) * Self.tile.width + CGFloat(used - 1) * Self.gap
        let left = (bounds.width - rowWidth) / 2
        let row = index / perRow, column = index % perRow
        return CGRect(x: left + CGFloat(column) * (Self.tile.width + Self.gap),
                      y: Self.inset + CGFloat(row) * (Self.tile.height + Self.gap),
                      width: Self.tile.width, height: Self.tile.height)
    }

    private func index(at point: CGPoint) -> Int? {
        choices.indices.first { tileRect($0).contains(point) }
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) { hovered = index(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { hovered = nil }
    override func mouseDown(with event: NSEvent) { pressed = index(at: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard let pressed, index(at: convert(event.locationInWindow, from: nil)) == pressed else { return }
        let choice = choices[pressed]
        if choice.id != selectedID { onPick?(choice.id) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let theme = PanelTheme.current(effectiveAppearance)
        for (i, choice) in choices.enumerated() {
            let rect = tileRect(i)
            let selected = choice.id == selectedID
            let plate = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
            (selected ? theme.accent.withAlphaComponent(0.12) : theme.text.withAlphaComponent(hovered == i ? 0.07 : 0.035)).setFill()
            plate.fill()
            if selected {
                theme.accent.setStroke()
                let ring = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: 9.5, yRadius: 9.5)
                ring.lineWidth = 1.5
                ring.stroke()
            }

            let box = CGRect(x: rect.minX + 9, y: rect.minY + 8, width: rect.width - 18, height: 46)
            if let image = choice.image {
                let scale = min(box.width / CGFloat(image.width), box.height / CGFloat(image.height))
                let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                // Standing on the box's floor, centred across it.
                let target = CGRect(x: box.midX - size.width / 2, y: box.maxY - size.height, width: size.width, height: size.height)
                ctx.saveGState()
                ctx.interpolationQuality = choice.pixel ? .none : .high
                // CGImage rows go bottom-up in a flipped view.
                ctx.translateBy(x: 0, y: target.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(image, in: CGRect(x: target.minX, y: 0, width: target.width, height: target.height))
                ctx.restoreGState()
            }

            let name = choice.name.attributed(.systemFont(ofSize: 10.5, weight: selected ? .semibold : .medium),
                                              selected ? theme.text : theme.secondary)
            let width = min(name.size().width + 1, rect.width - 8)
            name.draw(at: CGPoint(x: rect.midX - width / 2, y: rect.maxY - 20), width: width)
        }
    }

    /// Tests: picks the tile at this position.
    func pick(_ index: Int) {
        guard choices.indices.contains(index) else { return }
        onPick?(choices[index].id)
    }

    /// The opaque part of an image: frames carry room around the pet that would make it look small.
    static func trimmed(_ image: CGImage) -> CGImage {
        guard let bounds = opaqueBounds(image) else { return image }
        return image.cropping(to: bounds) ?? image
    }

    /// Bounds of the pixels with alpha over 24, rows counted from the top as `cropping` counts them.
    static func opaqueBounds(_ image: CGImage) -> CGRect? {
        let w = image.width, h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { buffer in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h { for x in 0..<w where rgba[(y * w + x) * 4 + 3] > 24 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        guard maxX >= minX, maxY >= minY else { return nil }
        // Row 0 of the buffer is the top of the image.
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }
}

/// A row's "opens below" sign: a chevron pointing right, or down while open.
final class DisclosureAccessory: NSView {
    var isOpen = false { didSet { needsDisplay = true } }
    override var fittingSize: NSSize { NSSize(width: 14, height: 14) }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let theme = PanelTheme.current(effectiveAppearance)
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let chevron = NSBezierPath()
        if isOpen {
            chevron.move(to: CGPoint(x: c.x - 4.5, y: c.y - 2))
            chevron.line(to: CGPoint(x: c.x, y: c.y + 2.5))
            chevron.line(to: CGPoint(x: c.x + 4.5, y: c.y - 2))
        } else {
            chevron.move(to: CGPoint(x: c.x - 2, y: c.y - 4.5))
            chevron.line(to: CGPoint(x: c.x + 2.5, y: c.y))
            chevron.line(to: CGPoint(x: c.x - 2, y: c.y + 4.5))
        }
        chevron.lineWidth = 1.6
        chevron.lineCapStyle = .round
        chevron.lineJoinStyle = .round
        theme.tertiary.setStroke()
        chevron.stroke()
    }
}
