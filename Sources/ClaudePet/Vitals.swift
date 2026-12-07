import AppKit

/// Usage left, as an adventure game shows health: hearts for the 5-hour window, an energy bar for the
/// week (`QuotaStore.vitals`).
struct Vitals: Equatable {
    struct Meter: Equatable {
        /// 0…1 of the window still available.
        var left: Double
        /// Name, percentage left and reset, for the tooltip.
        var detail: String
    }

    var hearts: Meter?
    var energy: Meter?
    /// Set while the figures are old (`AppDelegate.vitalsStaleNote`): how old, and why. The bars turn
    /// grey and a clock stands beside them.
    var stale: String?

    /// Shown once a meter falls to this percentage left; 100 always shows them, 0 never does.
    static let thresholdKey = "vitalsThreshold"
    static let thresholdChoices = [100, 75, 50, 25, 0]
    static var threshold: Int {
        get {
            let saved = UserDefaults.standard.object(forKey: thresholdKey) as? Int
            return saved.flatMap { thresholdChoices.contains($0) ? $0 : nil } ?? 50
        }
        set { UserDefaults.standard.set(newValue, forKey: thresholdKey) }
    }

    /// Low enough on either meter to be worth showing.
    func isDue(threshold: Int) -> Bool {
        guard threshold > 0 else { return false }
        // Old figures can hide a low quota: show that they are old.
        if stale != nil { return true }
        let levels = [hearts?.left, energy?.left].compactMap { $0 }
        guard let lowest = levels.min() else { return false }
        return threshold >= 100 || lowest * 100 <= Double(threshold)
    }
}

/// The hearts and energy bar over the pet's head, in a click-through window of their own so the pet's
/// window and hit-testing stay as they are. The pet keeps their place reserved whether they show or
/// not (`PetController.vitalsReserve`), so cards above the pet never move when they fade in.
final class VitalsHUD {
    private let panel: NSPanel
    private let view = VitalsView()
    private var shown = false

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0
        panel.contentView = view
    }

    /// Size of the bars for a pet scale, in points.
    static func barsSize(scale: Int) -> CGSize { VitalsView.barsSize(unit: VitalsView.unit(scale: scale)) }

    /// `bars`: where the bars go on screen. The window extends above them for the tooltip.
    func place(bars: CGRect, scale: Int, below pet: NSWindow) {
        view.unit = VitalsView.unit(scale: scale)
        let width = max(bars.width, 400)
        let frame = CGRect(x: bars.midX - width / 2, y: bars.minY, width: width, height: bars.height + VitalsView.tooltipRoom)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if shown { panel.order(.below, relativeTo: pet.windowNumber) }
    }

    func update(_ vitals: Vitals) { view.vitals = vitals }

    func setShown(_ on: Bool, below pet: NSWindow) {
        guard on != shown else { return }
        shown = on
        if on {
            panel.order(.below, relativeTo: pet.windowNumber)
        } else {
            view.hovered = false
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.35
            panel.animator().alphaValue = on ? 1 : 0
        }, completionHandler: { [weak self] in
            guard let self, !self.shown else { return }
            self.panel.orderOut(nil)
        })
    }

    /// The tooltip, while the cursor (screen coordinates) is over the bars.
    func hover(at mouse: CGPoint) {
        let over = shown && view.hoverRect.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY).insetBy(dx: -4, dy: -4).contains(mouse)
        if view.hovered != over { view.hovered = over }
    }

    var isShown: Bool { shown }
    /// While shown, for test snapshots.
    var contentView: NSView? { shown ? view : nil }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// Draws the pixel hearts and the energy bar, bottom-centred, with the tooltip above them.
final class VitalsView: NSView {
    var vitals = Vitals() { didSet { if vitals != oldValue { needsDisplay = true } } }
    var hovered = false { didSet { needsDisplay = true } }
    /// Points per art pixel.
    var unit: CGFloat = 2 { didSet { if unit != oldValue { needsDisplay = true } } }

    static let tooltipRoom: CGFloat = 76
    private static let heartCount = 5
    /// 9×8 heart: `o` outline, `f` fill, `h` shine.
    private static let heart = [
        ".oo...oo.",
        "ohfo.offo",
        "offfofffo",
        "offfffffo",
        ".offfffo.",
        "..offfo..",
        "...ofo...",
        "....o....",
    ]
    private static let heartSize = (w: 9, h: 8)
    private static let gap = 1
    private static let barHeight = 5
    /// 7×7 clock beside the hearts while the figures are old: `o` outline, `w` face, `h` hands.
    private static let clock = [
        "..ooo..",
        ".owhwo.",
        "owwhwwo",
        "owwhhwo",
        "owwwwwo",
        ".owwwo.",
        "..ooo..",
    ]
    private static let clockGap = 2

    static func unit(scale: Int) -> CGFloat { max(1.5, CGFloat(scale) * 0.4) }

    static func barsSize(unit u: CGFloat) -> CGSize {
        let w = heartCount * heartSize.w + (heartCount - 1) * gap
        return CGSize(width: CGFloat(w) * u, height: CGFloat(heartSize.h + 2 + barHeight) * u)
    }

    /// The bars, in view coordinates: bottom-centred.
    var barsRect: CGRect {
        let size = Self.barsSize(unit: unit)
        return CGRect(x: (bounds.width - size.width) / 2, y: 0, width: size.width, height: size.height)
    }

    /// The bars, and the clock when it shows: where hovering opens the tooltip.
    var hoverRect: CGRect {
        guard vitals.stale != nil else { return barsRect }
        let bars = barsRect
        return CGRect(x: bars.minX, y: bars.minY, width: bars.width + CGFloat(Self.clockGap + 7) * unit, height: bars.height)
    }

    override var isFlipped: Bool { false }

    private static let outline = NSColor(srgbRed: 0.10, green: 0.06, blue: 0.10, alpha: 0.92)
    private static let heartFill = NSColor(srgbRed: 0.93, green: 0.20, blue: 0.29, alpha: 1)
    private static let heartShine = NSColor(srgbRed: 1.0, green: 0.78, blue: 0.80, alpha: 1)
    private static let empty = NSColor(srgbRed: 0.22, green: 0.12, blue: 0.16, alpha: 0.72)
    private static let staleFill = NSColor(srgbRed: 0.50, green: 0.52, blue: 0.58, alpha: 1)
    private static let staleShine = NSColor(srgbRed: 0.78, green: 0.80, blue: 0.85, alpha: 1)
    private static let clockFace = NSColor(srgbRed: 0.99, green: 0.84, blue: 0.36, alpha: 1)

    private static func energyColor(_ left: Double) -> NSColor {
        if left < 0.10 { return NSColor(srgbRed: 0.93, green: 0.26, blue: 0.24, alpha: 1) }
        if left < 0.20 { return NSColor(srgbRed: 0.98, green: 0.78, blue: 0.22, alpha: 1) }
        return NSColor(srgbRed: 0.36, green: 0.84, blue: 0.40, alpha: 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              vitals.hearts != nil || vitals.energy != nil || vitals.stale != nil else { return }
        let stale = vitals.stale != nil
        // No 5-hour figure yet: grey hearts rather than empty ones, which would read as none left.
        let heartsUnknown = vitals.hearts == nil
        let u = unit
        let bars = barsRect
        ctx.setShouldAntialias(false)

        func px(_ x: Int, _ y: Int, originX: CGFloat, top: CGFloat, _ color: NSColor) {
            // Art rows count down from the top.
            color.setFill()
            CGRect(x: originX + CGFloat(x) * u, y: top - CGFloat(y + 1) * u, width: u, height: u).fill()
        }

        // Hearts, full ones first, each in quarters (bottom-left, top-left, top-right, bottom-right).
        let quarters = Self.quarters(vitals.hearts?.left ?? 1)
        let top = bars.maxY
        for i in 0..<Self.heartCount {
            let originX = bars.minX + CGFloat(i * (Self.heartSize.w + Self.gap)) * u
            let filled = max(0, min(4, quarters - i * 4))
            for (y, row) in Self.heart.enumerated() {
                for (x, ch) in row.enumerated() where ch != "." {
                    if ch == "o" { px(x, y, originX: originX, top: top, Self.outline); continue }
                    let left = x <= 4, upper = y <= 3
                    let quarter = left ? (upper ? 1 : 0) : (upper ? 2 : 3)
                    let on = quarter < filled
                    let grey = stale || heartsUnknown
                    let lit = ch == "h" ? (grey ? Self.staleShine : Self.heartShine) : (grey ? Self.staleFill : Self.heartFill)
                    px(x, y, originX: originX, top: top, on ? lit : Self.empty)
                }
            }
        }

        // Energy bar under the hearts, with an outline one art pixel wide.
        let barTop = top - CGFloat(Self.heartSize.h + 2) * u
        let bar = CGRect(x: bars.minX, y: barTop - CGFloat(Self.barHeight) * u, width: bars.width, height: CGFloat(Self.barHeight) * u)
        if let energy = vitals.energy {
            Self.outline.setFill()
            bar.fill()
            let inner = bar.insetBy(dx: u, dy: u)
            Self.empty.setFill()
            inner.fill()
            // Whole art pixels, so the bar steps like the hearts do.
            let cells = Int((inner.width / u).rounded(.down))
            let lit = energy.left > 0 ? max(1, Int((Double(cells) * energy.left).rounded())) : 0
            if lit > 0 {
                let fill = CGRect(x: inner.minX, y: inner.minY, width: CGFloat(lit) * u, height: inner.height)
                let color = stale ? Self.staleFill : Self.energyColor(energy.left)
                color.setFill()
                fill.fill()
                color.blended(withFraction: 0.45, of: .white)?.setFill()
                CGRect(x: fill.minX, y: fill.maxY - u, width: fill.width, height: u).fill()
            }
        }
        if stale {
            let originX = bars.maxX + CGFloat(Self.clockGap) * u
            for (y, row) in Self.clock.enumerated() {
                for (x, ch) in row.enumerated() where ch != "." {
                    px(x, y, originX: originX, top: top, ch == "w" ? Self.clockFace : Self.outline)
                }
            }
        }
        ctx.setShouldAntialias(true)

        guard hovered else { return }
        // How old, then why, each on a line of its own.
        let staleLines = vitals.stale?.components(separatedBy: " · ") ?? []
        let lines = staleLines + [vitals.hearts?.detail, vitals.energy?.detail].compactMap { $0 }
        let text = NSAttributedString(string: lines.joined(separator: "\n"), attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        var box = CGRect(x: bars.midX - size.width / 2 - 8, y: bars.maxY + 4, width: size.width + 16, height: size.height + 8)
        box.origin.x = min(max(box.minX, 2), bounds.width - box.width - 2)
        NSColor(white: 0.08, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
        text.draw(at: CGPoint(x: box.minX + 8, y: box.minY + 4))
    }

    /// Quarter hearts lit for a fraction left; any usage left lights at least one.
    static func quarters(_ left: Double) -> Int {
        let total = heartCount * 4
        let q = Int((left * Double(total)).rounded())
        return left > 0 ? max(1, min(total, q)) : 0
    }
}
