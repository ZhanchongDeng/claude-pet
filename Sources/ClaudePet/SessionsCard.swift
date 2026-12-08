import AppKit

/// Colors for the cards, light or dark with the system.
private struct CardTheme {
    let card: NSColor
    let cardBorder: NSColor
    let title: NSColor
    let detail: NSColor
    let dim: NSColor
    let button: NSColor
    let buttonGlyph: NSColor
    let field: NSColor
    let shadow: NSColor

    static func current(_ appearance: NSAppearance) -> CardTheme {
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return CardTheme(card: NSColor(white: 0.17, alpha: 0.98), cardBorder: NSColor(white: 1, alpha: 0.08),
                             title: .white, detail: NSColor(white: 1, alpha: 0.62), dim: NSColor(white: 1, alpha: 0.4),
                             button: NSColor(white: 1, alpha: 0.14), buttonGlyph: NSColor(white: 1, alpha: 0.75),
                             field: NSColor(white: 1, alpha: 0.1), shadow: NSColor(white: 0, alpha: 0.45))
        }
        return CardTheme(card: NSColor(white: 1, alpha: 0.98), cardBorder: NSColor(white: 0, alpha: 0.06),
                         title: NSColor(white: 0.08, alpha: 1), detail: NSColor(white: 0.38, alpha: 1), dim: NSColor(white: 0.55, alpha: 1),
                         button: NSColor(white: 0, alpha: 0.12), buttonGlyph: NSColor(white: 1, alpha: 0.95),
                         field: NSColor(white: 0, alpha: 0.12), shadow: NSColor(white: 0, alpha: 0.18))
    }
}

/// One card as drawn: where, and how visible its background and its text are.
private struct CardItem {
    let session: DesktopSession
    let rect: CGRect
    let background: CGFloat
    let content: CGFloat
}

/// Codex-style activity under the pet: a pill of buttons (write, voice, expand), then the sessions as
/// rounded cards. Collapsed, only the most pressing session shows, with the others stacked behind it;
/// expanded, the whole list (pinned first, up to the row setting).
///
/// Both are the two ends of one layout: every card has a stacked place and a list place, and
/// `progress` (0 collapsed, 1 expanded) moves it between them with a little spring, so expanding
/// spreads the stack out instead of swapping one view for another.
final class SessionsCard: NSObject, NSTextFieldDelegate {
    static let cardWidth: CGFloat = 340
    /// A title and two lines of what the session came to.
    static let cardHeight: CGFloat = 78
    static let fieldHeight: CGFloat = 46
    static let toolbarSize = CGSize(width: 172, height: 44)
    static let gap: CGFloat = 10
    static let spacing: CGFloat = 8
    /// How far each card behind the first one peeks out, and how much narrower it is.
    static let stackStep: CGFloat = 12
    static let stackInset: CGFloat = 12
    static let maxStacked = 3
    /// Room around the content for the drawn shadows.
    static let margin: CGFloat = 18
    static let animationDuration: CFTimeInterval = 0.38
    /// The panel fades in and out on its own frame clock (eased, with a short slide toward the pet).
    static let fadeInDuration: CFTimeInterval = 0.32
    static let fadeOutDuration: CFTimeInterval = 0.26
    static let fadeSlide: CGFloat = 6

    private let panel: KeyablePanel
    private let content = ActivityView()

    /// The whole list, in display order; `active` is what the collapsed stack is about.
    private(set) var sessions: [DesktopSession] = []
    /// The pet or the cards are hovered.
    var showsToolbar = false
    /// 0 the little bar, 1 the toolbar: the bar grows into the toolbar and shrinks back.
    private var toolbarProgress: CGFloat = 0
    private var toolbarFrom: CGFloat = 0
    private var toolbarStart: CFTimeInterval = 0
    private var toolbarTarget: CGFloat = 0
    private(set) var expanded = false
    /// The bell was pressed: the cards are out (the stack, or the list when `expanded`).
    private(set) var trayOpen = false
    /// The session whose follow-up field is open.
    private(set) var editingID: String?
    private var anchor = CGRect.zero
    private var flashText: String?
    private var flashWork: DispatchWorkItem?

    /// 0 stacked, 1 spread into the list.
    private var progress: CGFloat = 0
    private var animationFrom: CGFloat = 0
    private var animationStart: CFTimeInterval = 0
    /// 0 tray closed (only the toolbar or its little bar), 1 the cards out.
    private var openProgress: CGFloat = 0
    private var openFrom: CGFloat = 0
    private var openStart: CFTimeInterval = 0
    /// Ticks with the screen's refresh (120 Hz on ProMotion) while anything moves; nil at rest.
    private var ticker: AnyObject?
    /// 0 out of sight, 1 shown: the panel's alpha and slide.
    private var fade: CGFloat = 0
    private var fadeFrom: CGFloat = 0
    private var fadeTarget: CGFloat = 0
    private var fadeStart: CFTimeInterval = 0
    private var fadingOut: Bool { fadeTarget == 0 }

    var onHover: ((Bool) -> Void)?
    var onOpen: ((DesktopSession) -> Void)?
    var onDismiss: ((DesktopSession) -> Void)?
    var onToggleRead: ((DesktopSession) -> Void)?
    /// A follow-up to send, with the app that had the keyboard before the field took it.
    var onFollowUp: ((DesktopSession, String) -> Void)?
    /// The pencil (false) or the voice button (true): a new session where new sessions open.
    var onNewSession: ((_ voice: Bool) -> Void)?
    /// A right click on either: the menu that picks where new sessions open, anchored to that button.
    var onNewSessionMenu: ((_ view: NSView, _ button: CGRect) -> Void)?
    /// The follow-up field takes or gives back the keyboard.
    var onEditing: ((Bool) -> Void)?
    var onLayoutChange: (() -> Void)?

    override init() {
        panel = KeyablePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.contentView = content
        content.owner = self
    }

    var isVisible: Bool { panel.isVisible && !fadingOut }
    /// Tests: where the keyboard is.
    var keyboardState: [String: Any] {
        ["panel_key": panel.isKeyWindow, "allows_key": panel.allowsKey, "app_active": NSApp.isActive,
         "first_responder": panel.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
         "field": content.field != nil, "key_window": NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil"]
    }
    var contentView: NSView? { panel.isVisible ? content : nil }
    /// Tests: the toolbar's middle on screen.
    var toolbarMidX: CGFloat? { content.toolbarMidX.map { panel.frame.minX + $0 } }

    /// Unread or running: what the collapsed stack shows, most pressing first.
    var active: [DesktopSession] {
        sessions.filter { $0.unread || $0.status == .running }.sorted { a, b in
            if a.unread != b.unread { return a.unread }
            if a.status != b.status { return a.status > b.status }
            return (a.activity ?? .distantPast) > (b.activity ?? .distantPast)
        }
    }

    /// What the stack is made of: the sessions wanting attention, else simply the list.
    private var stackSource: [DesktopSession] { active.isEmpty ? sessions : active }

    /// The card on top of the collapsed stack.
    private var topID: String? { editingID ?? stackSource.first?.id }

    /// Every card that can be drawn, never more than the row limit: when the limit leaves the top card
    /// out, it takes the first row and the last row goes.
    private var cards: [DesktopSession] {
        let limit = max(1, DesktopSessionList.maxRows)
        var list = Array(sessions.prefix(limit))
        if let id = topID, !list.contains(where: { $0.id == id }), let top = sessions.first(where: { $0.id == id }) {
            list.insert(top, at: 0)
            list.removeLast(list.count - limit)
        }
        return list
    }

    /// The cards that can be clicked, in order.
    var shownCards: [DesktopSession] {
        guard openProgress > 0.5 else { return [] }
        if progress > 0.5 { return cards }
        return topID.flatMap { id in sessions.first { $0.id == id } }.map { [$0] } ?? []
    }

    /// The little bar under the pet at rest: green while anything is unread (the bell's count), yellow while
    /// sessions only run, grey otherwise.
    private var restColor: NSColor? {
        if active.contains(where: \.unread) { return DesktopSession.Status.unreadColor }
        return active.isEmpty ? nil : DesktopSession.Status.running.color
    }

    func setSessions(_ list: [DesktopSession]) {
        sessions = list
        if let id = editingID, !list.contains(where: { $0.id == id }) { endEditing() }
        refresh()
    }

    /// Stack ↔ list. Expanding opens the tray first if it was closed.
    func setExpanded(_ on: Bool) {
        if on && !trayOpen { setTrayOpen(true) }
        guard on != expanded else { return }
        expanded = on
        animationFrom = progress
        animationStart = CACurrentMediaTime()
        animate()
        onLayoutChange?()
    }

    /// The bell, and the fold button once the stack is all that is left.
    func setTrayOpen(_ on: Bool) {
        if !on {
            if editingID != nil { endEditing() }
            setExpanded(false)
        }
        guard on != trayOpen else { return }
        trayOpen = on
        openFrom = openProgress
        openStart = CACurrentMediaTime()
        animate()
        onLayoutChange?()
    }

    private func animate() {
        if ticker == nil {
            let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
            if #available(macOS 14.0, *), let screen {
                let link = screen.displayLink(target: self, selector: #selector(tick))
                link.add(to: .main, forMode: .common)
                ticker = link
            } else {
                let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in self?.step() }
                RunLoop.main.add(timer, forMode: .common)
                ticker = timer
            }
        }
        step()
    }

    @objc private func tick() { step() }

    private func stopTicking() {
        if #available(macOS 14.0, *), let link = ticker as? CADisplayLink { link.invalidate() }
        (ticker as? Timer)?.invalidate()
        ticker = nil
    }

    private func step() {
        let now = CACurrentMediaTime()
        let t = min(1, (now - animationStart) / Self.animationDuration)
        let target: CGFloat = expanded ? 1 : 0
        progress = t >= 1 ? target : animationFrom + (target - animationFrom) * Self.spring(CGFloat(t))
        let u = min(1, (now - openStart) / (Self.animationDuration * 0.8))
        let openTarget: CGFloat = trayOpen ? 1 : 0
        openProgress = u >= 1 ? openTarget : openFrom + (openTarget - openFrom) * Self.spring(CGFloat(u))
        // Growing has the spring; shrinking eases out without one, so leaving is calm.
        let growing = toolbarTarget > toolbarFrom
        let v = min(1, (now - toolbarStart) / (growing ? 0.4 : 0.34))
        let eased = growing ? Self.spring(CGFloat(v)) : Self.easeInOut(CGFloat(v))
        toolbarProgress = v >= 1 ? toolbarTarget : toolbarFrom + (toolbarTarget - toolbarFrom) * eased
        let fadingIn = fadeTarget > fadeFrom
        let w = min(1, (now - fadeStart) / (fadingIn ? Self.fadeInDuration : Self.fadeOutDuration))
        fade = w >= 1 ? fadeTarget : fadeFrom + (fadeTarget - fadeFrom) * (fadingIn ? Self.easeOut(CGFloat(w)) : Self.easeInOut(CGFloat(w)))
        if t >= 1 && u >= 1 && v >= 1 && w >= 1 { stopTicking() }
        if panel.isVisible {
            panel.alphaValue = fade
            if fade == 0 && fadingOut { finishFadeOut() } else { relayout() }
        }
    }

    /// Cubic, so a change starts and ends without a jolt.
    private static func easeInOut(_ t: CGFloat) -> CGFloat { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }
    private static func easeOut(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }

    /// Ease-out with a small overshoot, so the cards settle like Codex's.
    private static func spring(_ t: CGFloat) -> CGFloat {
        let s: CGFloat = 1.25
        let u = t - 1
        return 1 + (s + 1) * u * u * u + s * u * u
    }

    /// Shows what there is to show near the pet, or fades out when there is nothing.
    func show(near anchor: CGRect) {
        self.anchor = anchor
        guard relayout() else {
            fadeOut()
            return
        }
        if !panel.isVisible || fadingOut {
            if !panel.isVisible {
                fade = 0
                panel.alphaValue = 0
                relayout()
                panel.orderFrontRegardless()
            }
            setFade(1)
        }
    }

    private func setFade(_ target: CGFloat) {
        fadeFrom = fade
        fadeTarget = target
        fadeStart = CACurrentMediaTime()
        animate()
    }

    func hide() {
        if editingID != nil { endEditing() }
        fadeOut()
    }

    private func fadeOut() {
        guard panel.isVisible, !fadingOut else { return }
        setFade(0)
    }

    private func finishFadeOut() {
        panel.orderOut(nil)
        // Collapsed again for next time, without animating out of sight.
        if !expanded { progress = 0 }
        if !trayOpen { openProgress = 0 }
    }

    func follow(_ anchor: CGRect) {
        guard panel.isVisible else { return }
        self.anchor = anchor
        relayout()
    }

    private func refresh() {
        if panel.isVisible { relayout() }
    }

    /// A short line in place of the toolbar ("Sent", "Copied…").
    func flash(_ text: String, for seconds: TimeInterval = 3) {
        flashText = text
        flashWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.flashText = nil
            self?.refresh()
            self?.onLayoutChange?()
        }
        flashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        refresh()
        onLayoutChange?()
    }

    // MARK: Follow-up

    /// Opens the follow-up field. Called from a click (the reply button), it takes the
    /// keyboard right away, inside that click: macOS only hands the keyboard to a non-activating panel
    /// when the user clicks it, so taking it later (or from code) leaves the keys with the app in front.
    func beginFollowUp(_ id: String) {
        if !trayOpen { setTrayOpen(true) }
        editingID = id
        allowKeyboard(true)
        refresh()
        focusField()
    }

    /// Gives the keyboard to the field. Inside a click on the panel; a click on the field itself also lands here.
    fileprivate func focusField() {
        guard let field = content.field else { return }
        // The pet is an accessory app: activating it in answer to the click is what makes macOS route
        // the keys here rather than to the app in front. That app gets them back when the field closes.
        if !NSApp.isActive, let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.allowsKey = true
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    /// The app that had the keyboard before the follow-up field took it.
    private var previousApp: NSRunningApplication?

    /// `handBack`: give the keyboard back to the app that had it (not when a send activates Claude).
    func endEditing(handBack: Bool = true) {
        guard editingID != nil else { return }
        editingID = nil
        content.fieldText = ""
        if panel.isKeyWindow { panel.makeFirstResponder(nil); panel.resignKey() }
        allowKeyboard(false)
        if handBack, NSApp.isActive { previousApp?.activate(options: []) }
        previousApp = nil
        refresh()
    }

    private func allowKeyboard(_ on: Bool) {
        panel.allowsKey = on
        onEditing?(on)
    }

    fileprivate func send() {
        guard let id = editingID, let session = sessions.first(where: { $0.id == id }) else { return }
        let text = content.fieldText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        endEditing(handBack: false)
        onFollowUp?(session, text)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            content.fieldText = control.stringValue
            send()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            endEditing()
            onLayoutChange?()
            return true
        default:
            return false
        }
    }

    func controlTextDidChange(_ note: Notification) {
        content.fieldText = (note.object as? NSTextField)?.stringValue ?? ""
    }

    /// Tests: types into the open follow-up field and sends it.
    func typeAndSend(_ text: String) {
        content.fieldText = text
        content.field?.stringValue = text
        send()
    }

    // MARK: Layout

    /// Lays the toolbar and the cards out for the current progress. Positions are first worked out as
    /// distances from the pet (the toolbar nearest, the cards beyond it), then mirrored when the panel
    /// sits above the pet, so the edge next to the pet never moves while the panel grows or shrinks.
    @discardableResult
    private func relayout() -> Bool {
        let theme = CardTheme.current(content.effectiveAppearance)
        content.theme = theme
        let toolbarShown = showsToolbar || trayOpen || editingID != nil || flashText != nil
        let wanted: CGFloat = toolbarShown ? 1 : 0
        if wanted != toolbarTarget {
            toolbarTarget = wanted
            toolbarFrom = toolbarProgress
            toolbarStart = CACurrentMediaTime()
            // Started from here: the step that follows lays out again.
            DispatchQueue.main.async { [weak self] in self?.animate() }
        }
        let open = openProgress
        let p = progress
        let cards = open > 0.001 ? self.cards : []
        let topIndex = topID.flatMap { id in cards.firstIndex { $0.id == id } }

        // The toolbar's place is always kept, the little bar sitting in it at rest, so the cards never
        // move when the toolbar comes and goes.
        let toolbarHeight = Self.toolbarSize.height
        let cardsStart = toolbarHeight + Self.gap
        let heights = cards.map { $0.id == editingID ? Self.cardHeight + Self.fieldHeight : Self.cardHeight }

        // Distance from the pet of each card's list place, and of the stack's top place.
        var listY: [CGFloat] = []
        var y = cardsStart
        for h in heights { listY.append(y); y += h + Self.spacing }
        let topHeight = topIndex.map { heights[$0] } ?? Self.cardHeight
        let stacked = min(max(stackSource.count - 1, 0), Self.maxStacked)
        // Opening slides the cards out from under the toolbar.
        let slide = (1 - open) * -14

        var placed: [(item: CardItem, order: Int)] = []
        var behindRank = 0
        var extent: CGFloat = toolbarHeight
        for (i, session) in cards.enumerated() {
            let listRect = CGRect(x: 0, y: listY[i], width: Self.cardWidth, height: heights[i])
            let stackRect: CGRect
            var stackBackground: CGFloat = 0
            var stackContent: CGFloat = 0
            if i == topIndex {
                stackRect = CGRect(x: 0, y: cardsStart, width: Self.cardWidth, height: topHeight)
                stackBackground = 1
                stackContent = 1
            } else {
                behindRank += 1
                let rank = CGFloat(behindRank)
                stackRect = CGRect(x: rank * Self.stackInset, y: cardsStart + rank * Self.stackStep,
                                   width: Self.cardWidth - 2 * rank * Self.stackInset, height: topHeight)
                if behindRank <= stacked && topIndex != nil { stackBackground = 1 - rank * 0.12 }
            }
            let rect = Self.mix(stackRect, listRect, p).offsetBy(dx: 0, dy: slide)
            // Text comes in over the second half of the spread, and leaves over the first half of the gathering.
            let contentAlpha = (stackContent + (1 - stackContent) * max(0, min(1, (p - 0.35) / 0.65))) * open
            let background = (stackBackground + (1 - stackBackground) * min(1, max(0, p) * 1.6)) * open
            guard background > 0.01 || contentAlpha > 0.01 else { continue }
            placed.append((CardItem(session: session, rect: rect, background: min(1, background), content: min(1, contentAlpha)),
                           i == topIndex ? Int.max : -behindRank))
            extent = max(extent, rect.maxY)
        }
        // Back to front: the deepest stacked card first, the top card last.
        let items = placed.sorted { $0.order < $1.order }.map(\.item)

        let m = Self.margin
        let size = CGSize(width: Self.cardWidth + 2 * m, height: extent + 2 * m)
        let visible = (NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main)?.visibleFrame ?? anchor
        // Below the pet, like Codex; above it when the screen ends first. Decided on the full list's
        // height, so the panel does not jump sides while the list opens.
        let fullHeight = cardsStart + CGFloat(max(cards.count, 1)) * (Self.cardHeight + Self.spacing) + 2 * m
        let below = anchor.minY - fullHeight + m - 2 >= visible.minY
        var frame = CGRect(x: anchor.midX - size.width / 2, y: anchor.minY - size.height + m - 2, width: size.width, height: size.height)
        if !below { frame.origin.y = anchor.maxY - m + 2 }
        // Fading in it rises toward the pet, fading out it drifts back.
        let fadeOffset = (1 - fade) * Self.fadeSlide
        frame.origin.y += below ? -fadeOffset : fadeOffset
        frame.origin.x = min(max(frame.minX, visible.minX - m + 8), visible.maxX - frame.width + m - 8)

        // Into the (flipped) view: below the pet the distance runs down from the top, above it up from the bottom.
        func place(_ r: CGRect) -> CGRect {
            let x = m + r.minX
            return below ? CGRect(x: x, y: m + r.minY, width: r.width, height: r.height)
                         : CGRect(x: x, y: size.height - m - r.maxY, width: r.width, height: r.height)
        }
        // The toolbar (and the bar at rest) sits under the middle of the pet, even when the panel is
        // pushed in from a screen edge; only the cards move over.
        var slot = place(CGRect(x: 0, y: 0, width: Self.toolbarSize.width, height: toolbarHeight))
        slot.origin.x = min(max(anchor.midX - frame.minX - slot.width / 2, m), size.width - m - slot.width)
        content.layoutContent(items: items.map { CardItem(session: $0.session, rect: place($0.rect), background: $0.background, content: $0.content) },
                              toolbar: slot, toolbarProgress: toolbarProgress, restColor: restColor, badge: active.filter(\.unread).count,
                              trayOpen: trayOpen, flash: flashText, expanded: expanded, editingID: editingID)
        panel.setFrame(frame, display: true)
        return true
    }

    private static func mix(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
               width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
    }
}

/// Draws the toolbar and the cards, and routes clicks.
private final class ActivityView: NSView {
    weak var owner: SessionsCard?
    var theme = CardTheme.current(NSAppearance(named: .aqua)!)
    private var items: [CardItem] = []
    private var toolbar: CGRect?
    var toolbarMidX: CGFloat? { toolbar?.midX }
    private var toolbarProgress: CGFloat = 0
    /// The toolbar's buttons take clicks once it has (nearly) grown.
    private var toolbarShown: Bool { toolbarProgress > 0.9 }
    private var restColor: NSColor?
    private var badge = 0
    private var trayOpen = false
    private var flash: String?
    private var expanded = false
    private var editingID: String?
    private var hoveredCard: String?
    private var hoveredControl: String?
    private(set) var field: NSTextField?
    var fieldText = ""

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Cards that take clicks: mostly visible ones.
    private var clickable: [CardItem] { items.filter { $0.content > 0.5 } }

    func layoutContent(items: [CardItem], toolbar: CGRect, toolbarProgress: CGFloat, restColor: NSColor?, badge: Int,
                       trayOpen: Bool, flash: String?, expanded: Bool, editingID: String?) {
        self.items = items
        self.toolbar = toolbar
        self.toolbarProgress = toolbarProgress
        self.restColor = restColor
        self.badge = badge
        self.trayOpen = trayOpen
        self.flash = flash
        self.expanded = expanded
        self.editingID = editingID
        if let id = hoveredCard, !clickable.contains(where: { $0.session.id == id }) { hoveredCard = nil }
        syncField()
        needsDisplay = true
    }

    private func syncField() {
        guard let id = editingID, let item = items.first(where: { $0.session.id == id && $0.content > 0.99 }) else {
            field?.removeFromSuperview()
            field = nil
            return
        }
        let rect = item.rect
        let frame = CGRect(x: rect.minX + 16, y: rect.minY + SessionsCard.cardHeight - 4, width: rect.width - 32, height: 34)
        if field == nil {
            let f = OtherField()
            f.textColor = theme.title
            f.layer?.backgroundColor = theme.field.cgColor
            f.layer?.cornerRadius = 17
            f.placeholderAttributedString = NSAttributedString(string: tr("Répondre", "Follow up"), attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: theme.dim,
            ])
            f.font = .systemFont(ofSize: 13)
            f.delegate = owner
            f.stringValue = fieldText
            // A click on the field while another app has the keyboard: take it back, inside this click.
            f.onClick = { [weak self] in self?.owner?.focusField() }
            addSubview(f)
            field = f
        }
        field?.frame = frame
    }

    // MARK: Geometry of the controls

    /// The buttons that take clicks: only once the toolbar has grown.
    private func toolbarButtons() -> [(name: String, rect: CGRect)] {
        guard let toolbar, toolbarShown else { return [] }
        return toolbarButtonRects(toolbar)
    }

    private func toolbarButtonRects(_ toolbar: CGRect) -> [(name: String, rect: CGRect)] {
        guard flash == nil else { return [] }
        let w = toolbar.width / 3
        return ["write", "voice", trayOpen ? "collapse" : "bell"].enumerated().map { i, name in
            (name, CGRect(x: toolbar.minX + CGFloat(i) * w, y: toolbar.minY, width: w, height: toolbar.height))
        }
    }

    /// The status icon, which toggles read and unread.
    private func iconRect(_ card: CGRect) -> CGRect { CGRect(x: card.minX + 10, y: card.minY + 6, width: 32, height: 32) }
    private func closeRect(_ card: CGRect) -> CGRect { CGRect(x: card.minX - 6, y: card.minY - 6, width: 22, height: 22) }
    private func replyRect(_ card: CGRect) -> CGRect {
        CGRect(x: card.maxX - 52, y: card.minY + (SessionsCard.cardHeight - 38) / 2, width: 38, height: 38)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { owner?.onHover?(true) }
    override func mouseExited(with event: NSEvent) {
        hoveredCard = nil
        hoveredControl = nil
        needsDisplay = true
        owner?.onHover?(false)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let card = clickable.last { $0.rect.insetBy(dx: -8, dy: -8).contains(p) }?.session.id
        var control = toolbarButtons().first { $0.rect.contains(p) }?.name
        if control == nil, let item = clickable.last(where: { $0.rect.contains(p) }), item.session.status != .running,
           iconRect(item.rect).contains(p) { control = "icon:" + item.session.id }
        if card != hoveredCard || control != hoveredControl {
            hoveredCard = card
            hoveredControl = control
            needsDisplay = true
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Clicks on the empty margin go through to whatever is underneath.
        let p = convert(point, from: superview)
        let toolbarHit = toolbar.map { morphRect(in: $0).insetBy(dx: -12, dy: -8).contains(p) } ?? false
        let onSomething = items.contains { $0.rect.insetBy(dx: -8, dy: -8).contains(p) } || toolbarHit
        return onSomething ? super.hitTest(point) : nil
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let owner else { return }
        if let button = toolbarButtons().first(where: { $0.rect.contains(p) }) {
            press(button.name)
            return
        }
        // Topmost first: the last drawn.
        for item in clickable.reversed() {
            let session = item.session
            if hoveredCard == session.id, closeRect(item.rect).contains(p) { owner.onDismiss?(session); return }
            if session.id != editingID, replyRect(item.rect).contains(p) { owner.beginFollowUp(session.id); return }
            if session.status != .running, iconRect(item.rect).contains(p) { owner.onToggleRead?(session); return }
            if item.rect.contains(p) {
                guard session.id != editingID else { return }
                // The stack spreads into the list on a click; in the list, a click opens the session.
                if owner.expanded { owner.onOpen?(session) } else { owner.setExpanded(true) }
                return
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let button = toolbarButtons().first(where: { $0.rect.contains(p) && ($0.name == "write" || $0.name == "voice") }) {
            pickNewSessionTarget(under: button.rect)
        }
    }

    /// The menu of where new sessions open (tests too, under the pencil).
    func pickNewSessionTarget(under rect: CGRect? = nil) {
        guard let owner else { return }
        if owner.editingID != nil { owner.endEditing() }
        owner.onNewSessionMenu?(self, rect ?? toolbarButtons().first { $0.name == "write" }?.rect ?? bounds)
    }

    /// Toolbar buttons by name (tests too): "write", "voice", "bell", "collapse", "expand".
    func press(_ name: String) {
        guard let owner else { return }
        switch name {
        case "write", "voice":
            // A new session, not a reply: each card has its own reply button.
            if owner.editingID != nil { owner.endEditing() }
            owner.onNewSession?(name == "voice")
        case "bell":
            owner.setTrayOpen(true)
        case "collapse":
            if owner.expanded { owner.setExpanded(false) } else { owner.setTrayOpen(false) }
        case "expand":
            owner.setExpanded(!owner.expanded)
        default:
            break
        }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        if let toolbar { drawToolbar(toolbar) }
        for item in items { drawCard(item) }
    }

    private func withShadow(_ blur: CGFloat, alpha: CGFloat = 1, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = theme.shadow.withAlphaComponent(theme.shadow.alphaComponent * alpha)
        shadow.shadowBlurRadius = blur
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.set()
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The bar at rest (44 × 8) grown toward the toolbar's full slot by `toolbarProgress`.
    private func morphRect(in slot: CGRect) -> CGRect {
        let t = max(0, toolbarProgress)
        let w = 44 + (slot.width - 44) * t, h = 8 + (slot.height - 8) * t
        return CGRect(x: slot.midX - w / 2, y: slot.midY - h / 2, width: w, height: h)
    }

    private func drawToolbar(_ slot: CGRect) {
        let t = min(1, max(0, toolbarProgress))
        let rect = morphRect(in: slot)
        let pill = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        let rest = restColor ?? NSColor(white: 0.6, alpha: 0.55)
        let fill = rest.blended(withFraction: min(1, t * 1.4), of: theme.card) ?? theme.card
        withShadow(8 + 2 * t, alpha: restColor == nil && t < 0.5 ? 0.4 : 0.8) { fill.setFill(); pill.fill() }
        theme.cardBorder.withAlphaComponent(theme.cardBorder.alphaComponent * t).setStroke()
        pill.stroke()
        // The buttons come in over the last part of the growth, and leave first when it shrinks.
        let ramp = min(1, max(0, (t - 0.4) / 0.6))
        let iconAlpha = ramp * ramp * (3 - 2 * ramp)
        guard iconAlpha > 0.01, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.setAlpha(iconAlpha)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        drawToolbarContent(slot)
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    private func drawToolbarContent(_ rect: CGRect) {
        if let flash {
            let text = flash.attributed(.systemFont(ofSize: 12, weight: .semibold), theme.title)
            let w = min(text.size().width, rect.width - 20)
            text.draw(at: CGPoint(x: rect.midX - w / 2, y: rect.midY - text.size().height / 2), width: w)
            return
        }
        let buttons = toolbarButtonRects(rect)
        for (i, b) in buttons.enumerated() {
            if i > 0 {
                theme.cardBorder.withAlphaComponent(0.15).setFill()
                NSBezierPath(rect: CGRect(x: b.rect.minX, y: b.rect.minY + 12, width: 1, height: b.rect.height - 24)).fill()
            }
            if hoveredControl == b.name {
                theme.field.withAlphaComponent(0.6).setFill()
                NSBezierPath(roundedRect: b.rect.insetBy(dx: 8, dy: 6), xRadius: 10, yRadius: 10).fill()
            }
            let symbol: String
            switch b.name {
            case "write": symbol = "square.and.pencil"
            case "voice": symbol = "waveform"
            case "bell": symbol = "bell"
            default: symbol = "chevron.down"
            }
            let center = CGPoint(x: b.rect.midX, y: b.rect.midY)
            drawSymbol(symbol, center: center, size: 15, color: theme.title)
            if b.name == "bell", badge > 0 {
                let text = "\(min(badge, 99))".attributed(.systemFont(ofSize: 9, weight: .bold), .white)
                let w = max(14, ceil(text.size().width) + 6)
                let r = CGRect(x: center.x + 3, y: center.y - 13, width: w, height: 14)
                DesktopSession.Status.unreadColor.setFill()
                NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
                text.draw(at: CGPoint(x: r.midX - text.size().width / 2, y: r.minY + 1), width: w)
            }
        }
    }

    private func drawCard(_ item: CardItem) {
        let s = item.session, rect = item.rect
        let path = NSBezierPath(roundedRect: rect, xRadius: 22, yRadius: 22)
        withShadow(14, alpha: item.background) { theme.card.withAlphaComponent(0.98 * item.background).setFill(); path.fill() }
        theme.cardBorder.withAlphaComponent(theme.cardBorder.alphaComponent * item.background).setStroke()
        path.stroke()
        guard item.content > 0.01, let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.saveGState()
        ctx.setAlpha(item.content)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        path.addClip()
        let live = s.unread || s.status == .running
        if hoveredControl == "icon:" + s.id {
            theme.field.withAlphaComponent(0.8).setFill()
            NSBezierPath(ovalIn: iconRect(rect).insetBy(dx: 2, dy: 2)).fill()
        }
        drawStatusIcon(s, center: CGPoint(x: rect.minX + 26, y: rect.minY + 22), live: live)

        let editing = s.id == editingID
        let hovered = hoveredCard == s.id && !editing && item.content > 0.99
        let rightRoom: CGFloat = hovered ? 62 : 20
        let titleX = rect.minX + 42
        let titleWidth = rect.maxX - rightRoom - titleX - (s.pinned ? 16 : 0)
        let title = oneLine(s.title, .systemFont(ofSize: 14, weight: live ? .bold : .semibold), live ? theme.title : theme.detail)
        title.draw(at: CGPoint(x: titleX, y: rect.minY + 12), width: titleWidth)
        if s.pinned {
            let w = min(title.size().width, titleWidth)
            drawSymbol("pin.fill", center: CGPoint(x: titleX + w + 10, y: rect.minY + 21), size: 9, color: theme.dim)
        }
        let folder = s.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        let detail = s.status == .running && s.detail == nil ? tr("En cours…", "Working…") : (s.detail ?? folder ?? "")
        // The icon says the status; the two lines say what it came to. Two parts get a line each.
        let detailWidth = rect.maxX - rightRoom - titleX
        let parts = detail.components(separatedBy: "\n")
        if parts.count >= 2 {
            oneLine(parts[0], .systemFont(ofSize: 12.5), theme.detail).draw(at: CGPoint(x: titleX, y: rect.minY + 32), width: detailWidth)
            oneLine(parts[1], .systemFont(ofSize: 12.5, weight: live ? .medium : .regular), live ? theme.title : theme.detail)
                .draw(at: CGPoint(x: titleX, y: rect.minY + 49), width: detailWidth)
        } else {
            twoLines(detail, .systemFont(ofSize: 12.5), theme.detail)
                .draw(with: CGRect(x: titleX, y: rect.minY + 32, width: detailWidth, height: 34),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        if hovered {
            let reply = replyRect(rect)
            theme.button.setFill()
            NSBezierPath(ovalIn: reply).fill()
            drawSymbol("return", center: CGPoint(x: reply.midX, y: reply.midY), size: 13, color: theme.buttonGlyph)
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        // Dismiss, in the corner like Codex: outside the card's clip.
        if hovered {
            let close = closeRect(rect)
            withShadow(4) { theme.card.setFill(); NSBezierPath(ovalIn: close).fill() }
            drawSymbol("xmark", center: CGPoint(x: close.midX, y: close.midY), size: 9, color: theme.title)
        }
    }

    private func drawStatusIcon(_ s: DesktopSession, center: CGPoint, live: Bool) {
        let r: CGFloat = 8.5
        let rect = CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
        // Unread "done" is green, like the bar and the bell's count: grey is kept for what was read.
        let color = live ? (s.status == .done ? DesktopSession.Status.unreadColor : s.status.color) : theme.dim
        if s.status == .running {
            color.withAlphaComponent(0.25).setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5))
            ring.lineWidth = 2.5
            ring.stroke()
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: r - 1.5, startAngle: -90, endAngle: 60)
            arc.lineWidth = 2.5
            arc.lineCapStyle = .round
            color.setStroke()
            arc.stroke()
            return
        }
        color.setFill()
        NSBezierPath(ovalIn: rect).fill()
        let glyph: String
        switch s.status {
        case .needsYou: glyph = "questionmark"
        case .blocked: glyph = "exclamationmark"
        case .review: glyph = "eye.fill"
        default: glyph = "checkmark"
        }
        drawSymbol(glyph, center: center, size: 9, color: .white, weight: .heavy)
    }

    private func drawSymbol(_ name: String, center: CGPoint, size: CGFloat, color: NSColor, weight: NSFont.Weight = .semibold) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [color]))
        let image = base.withSymbolConfiguration(config) ?? base
        let s = image.size
        image.draw(in: CGRect(x: center.x - s.width / 2, y: center.y - s.height / 2, width: s.width, height: s.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// Wraps, and ends in "…" where the space runs out.
    private func twoLines(_ text: String, _ font: NSFont, _ color: NSColor) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.lineSpacing = 1
        return NSAttributedString(string: text.replacingOccurrences(of: "\n", with: " "),
                                  attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private func oneLine(_ text: String, _ font: NSFont, _ color: NSColor) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: text.replacingOccurrences(of: "\n", with: " "),
                                  attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
}

extension SessionsCard {
    /// Tests: a toolbar button by name.
    func press(_ name: String) { content.press(name) }
    func pickNewSessionTarget() { content.pickNewSessionTarget() }

    /// Tests: renders the cards at a given expansion, as the animation would show them.
    func snapshotProgress(_ value: CGFloat) {
        stopTicking()
        progress = value
        refresh()
    }
}
