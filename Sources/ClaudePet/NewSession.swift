import AppKit

/// Where a new Desktop Code session starts: this computer in Desktop's own folder, one of the environments
/// the user saved in Desktop, or a folder they picked.
struct NewSessionTarget: Codable, Equatable {
    var name: String
    /// Empty: this computer, in whatever folder Desktop would pick.
    var folders: [String]

    static let thisComputer = NewSessionTarget(name: tr("Cet ordinateur", "This computer"), folders: [])

    /// Desktop's new-session link: its composer opens on these folders, with the prompt focused.
    var url: URL {
        var c = URLComponents(string: "claude://code/new")!
        c.queryItems = folders.map { URLQueryItem(name: "folder", value: $0) }
        return c.url!
    }

    /// The menu's second line: the folders, home shortened to ~.
    var detail: String? {
        guard !folders.isEmpty else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return folders.map { $0.hasPrefix(home) ? "~" + $0.dropFirst(home.count) : $0 }.joined(separator: " + ")
    }

    /// Where the pencil and the voice button open new sessions: this computer until the user picks
    /// something else from their right-click menu.
    static var chosen: NewSessionTarget {
        get {
            guard let data = UserDefaults.standard.data(forKey: "newSessionTarget"),
                  let t = try? JSONDecoder().decode(NewSessionTarget.self, from: data) else { return .thisComputer }
            return t
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "newSessionTarget") }
    }

    /// The environments saved in Desktop that run on this computer, most recently used first. SSH and
    /// cloud ones are left out: Desktop's link can't name them.
    static func savedEnvironments(file: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/ccd-session-presets.json")) -> [NewSessionTarget] {
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accounts = root["byAccount"] as? [String: Any] else { return [] }
        var found: [(used: Double, target: NewSessionTarget)] = []
        for case let account as [String: Any] in accounts.values {
            for case let preset as [String: Any] in (account["presets"] as? [Any]) ?? [] {
                guard let target = preset["target"] as? [String: Any], target["kind"] as? String == "local",
                      let cwd = target["cwd"] as? String else { continue }
                let folders = [cwd] + ((target["additionalFolders"] as? [String]) ?? [])
                let name = (preset["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (cwd as NSString).lastPathComponent
                found.append(((preset["lastUsedAt"] as? Double) ?? 0, NewSessionTarget(name: name, folders: folders)))
            }
        }
        return found.sorted { $0.used > $1.used }.map(\.target)
    }

    /// What the menu lists: this computer, the saved environments, and the default if it is none of them.
    static func all() -> [NewSessionTarget] {
        var list = [thisComputer] + savedEnvironments()
        let last = chosen
        if !list.contains(where: { $0.folders == last.folders }) { list.append(last) }
        return list
    }
}

/// A right click on the pencil or the voice button: where new sessions open. Picking one only makes it
/// the default; a plain click on either button then opens there straight away.
enum NewSessionMenu {
    static func pop(in view: NSView, under rect: CGRect) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let header = NSMenuItem(title: tr("Ouvrir les nouvelles sessions dans", "Open new sessions in"), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        let chosen = NewSessionTarget.chosen
        for target in NewSessionTarget.all() {
            let item = ClosureMenuItem(title: target.name, key: "") { NewSessionTarget.chosen = target }
            if let detail = target.detail {
                let title = NSMutableAttributedString(string: target.name + "\n", attributes: [.font: NSFont.menuFont(ofSize: 0)])
                title.append(NSAttributedString(string: detail, attributes: [
                    .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor]))
                item.attributedTitle = title
            }
            if target.folders == chosen.folders { item.state = .on }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: tr("Choisir un dossier…", "Choose folder…"), key: "") {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = tr("Choisir", "Choose")
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else { return }
            NewSessionTarget.chosen = NewSessionTarget(name: url.lastPathComponent, folders: [url.path])
        })
        menu.popUp(positioning: nil, at: CGPoint(x: rect.minX, y: view.isFlipped ? rect.maxY : rect.minY), in: view)
    }
}

/// Desktop's Code composer, reached through Accessibility.
enum DesktopComposer {
    /// Clicks the record button of a new-session composer in Desktop's front window. False while that
    /// composer isn't showing yet: a session's own page has a "…, rename session" title button, and its
    /// record button would speak into that session instead.
    static func pressRecord() -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: DesktopReadState.desktopBundleID).first
        else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = value(root, kAXFocusedWindowAttribute) as! AXUIElement? else { return false }
        var record: AXUIElement?
        var sessionPage = false
        var visited = 0
        func walk(_ e: AXUIElement, depth: Int) {
            visited += 1
            guard visited < 20000, depth < 60, !sessionPage else { return }
            let role = value(e, kAXRoleAttribute) as? String
            if role == kAXButtonRole || role == kAXCheckBoxRole {
                let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute]
                    .compactMap { value(e, $0) as? String }.joined(separator: " ").lowercased()
                if role == kAXButtonRole, label.hasSuffix("rename session") { sessionPage = true; return }
                if role == kAXCheckBoxRole, label.contains("record"), record == nil { record = e }
            }
            for child in (value(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(child, depth: depth + 1) }
        }
        walk(window, depth: 0)
        guard !sessionPage, let record, let center = center(of: record) else { return false }
        // The button listens for a tap of the pointer (tap to start, tap again to stop and send; hold to
        // talk), which an Accessibility press doesn't make: click it, then put the pointer back.
        let back = CGEvent(source: nil)?.location ?? center
        let source = CGEventSource(stateID: .hidSystemState)
        func post(_ type: CGEventType, _ at: CGPoint) {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
        post(.leftMouseDown, center)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            post(.leftMouseUp, center)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { post(.mouseMoved, back) }
        }
        return true
    }

    /// The element's middle, in screen coordinates from the top left (what CGEvent takes).
    private static func center(of element: AXUIElement) -> CGPoint? {
        guard let p = value(element, kAXPositionAttribute), let s = value(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size),
              size.width > 0 else { return nil }
        return CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var v: AnyObject?
        AXUIElementCopyAttributeValue(element, attribute as CFString, &v)
        return v
    }
}
