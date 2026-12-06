import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let defaultPort: UInt16 = 47319

    private let tracker = SessionTracker()
    private let quotas = QuotaStore()
    private let usageAPI = OAuthUsageSource()
    /// Tests: made-up hearts and energy levels.
    private var vitalsOverride: Vitals?
    private let updates = UpdateChecker()
    private let requests = RequestCenter()
    private var pet: PetController!
    private var server: EventServer!
    private var statusItem: NSStatusItem!
    private let panel = ControlPanel()
    private let settings = SettingsController()
    private let stats = StatsController(ledger: .shared)
    private let claudeLogin = ClaudeLogin()
    /// Read when the settings window comes forward and after each action, not on every refresh.
    private var hookStatus: HookSetup.Status?
    private var hookBackups: (original: HookSetup.Backup?, latest: HookSetup.Backup?)
    private var hookMessage: (text: String, isError: Bool)?
    private var serverStatus = tr("démarrage…", "starting…")
    /// One-shot timer to the next moment something changes on its own (see `scheduleWake`).
    private var wakeTimer: Timer?
    private var lastHistoryCheck = Date.distantPast
    /// Clicking the sleeping pet wakes it with a wave, until this date.
    private var wavingUntil: Date?
    private static let waveDuration: TimeInterval = 2.5
    private var termSource: DispatchSourceSignal?
    /// Claude Desktop's Code-tab sessions, re-read from its records every couple of seconds.
    /// CLAUDE_PET_DESKTOP_SESSIONS points a test instance at a copy instead.
    private let desktop = AppDelegate.devSetting("CLAUDE_PET_DESKTOP_SESSIONS")
        .map { DesktopSessionReader(root: URL(fileURLWithPath: $0)) } ?? DesktopSessionReader()
    private let desktopRead = DesktopReadState(key: AppDelegate.devSetting("CLAUDE_PET_DESKTOP_SESSIONS") == nil
        ? "desktopReadTurnEdges" : "desktopReadTurnEdges.test")
    /// What the list shows, `unread` set; `desktopAll` keeps archived and older ones for the read state.
    private var desktopSessions: [DesktopSession] = []
    /// The words each card shows, from the end of the session's transcript.
    private let digest = TranscriptDigest()
    private var desktopTimer: Timer?
    private static let desktopPollInterval: TimeInterval = 2

    /// An accessory app shows no menu bar, but AppKit still routes key equivalents through its main
    /// menu: without an Edit menu, ⌘A, ⌘C, ⌘V, ⌘X and ⌘Z do nothing in any of its text fields.
    private static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        let items: [(String, Selector, String, NSEvent.ModifierFlags)] = [
            ("Undo", Selector(("undo:")), "z", .command),
            ("Redo", Selector(("redo:")), "z", [.command, .shift]),
            ("Cut", #selector(NSText.cut(_:)), "x", .command),
            ("Copy", #selector(NSText.copy(_:)), "c", .command),
            ("Paste", #selector(NSText.paste(_:)), "v", .command),
            ("Select All", #selector(NSText.selectAll(_:)), "a", .command),
        ]
        for (title, action, key, flags) in items {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            edit.addItem(item)
        }
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        let main = NSMenu()
        main.addItem(editItem)
        return main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `kill`/`pkill` send SIGTERM, which skips applicationWillTerminate: route it through a normal quit
        // so the endpoint file is removed.
        signal(SIGTERM, SIG_IGN)
        termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource?.setEventHandler { NSApp.terminate(nil) }
        termSource?.resume()
        NSApp.mainMenu = Self.editMenu()

        // Nothing runs (no server, no pet, no icon) before the user has accepted the installation.
        if UserDefaults.standard.bool(forKey: Self.setupAcceptedKey) {
            start()
            // After the pet shows up. Not after the onboarding, which has just installed this version's hooks.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.checkHookUpdate() }
        } else {
            showOnboarding()
        }
    }

    // MARK: First launch

    static let setupAcceptedKey = "setupAccepted"
    private var onboarding: OnboardingWindowController?

    /// Lists what the installation does, with Accept / Refuse. Refusing quits: the next launch asks again.
    private func showOnboarding() {
        let setup = HookSetup.standard
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var path = setup.settingsURL.path
        if path.hasPrefix(home + "/") { path = "~" + path.dropFirst(home.count) }
        let controller = OnboardingWindowController(plan: OnboardingPlan(
            settingsPath: path, existingStatusLine: setup.existingStatusLine(), hookCount: HookSetup.expectedHooks
        ))
        controller.onAccept = { [unowned self, unowned controller] readQuotas, launchAtLogin in
            do {
                try setup.install()
            } catch {
                return error.localizedDescription
            }
            OAuthUsageSource.isEnabled = readQuotas
            // Not worth failing the installation over: the settings show the real state and can retry.
            if launchAtLogin { LoginItem.set(true) }
            // A fresh install lives in the notch when there is one: start() then docks the pet directly.
            if NotchGeometry.find() != nil { UserDefaults.standard.set(true, forKey: PetController.notchKey) }
            UserDefaults.standard.set(true, forKey: Self.setupAcceptedKey)
            DispatchQueue.main.async {
                controller.showSuccessAndClose { [unowned self] in
                    self.onboarding = nil
                    self.start()
                    self.startTutorialIfNeeded()
                }
            }
            return nil
        }
        controller.onRefuse = { NSApp.terminate(nil) }
        onboarding = controller
        controller.show()
    }

    // MARK: Hook update

    /// The app version whose hook update the user put off ("Later"): asked again with the next one.
    static let hookUpdateDismissedKey = "hookUpdateDismissedVersion"
    private var hookUpdate: HookUpdateController?
    /// Outcome of the last check, for GET /state while no prompt is open.
    private var hookUpdateState = "not_checked"

    /// CFBundleVersion is the commit count, which always grows: a new version is always a new key.
    private static var appBuild: String {
        let info = Bundle.main.infoDictionary
        return info?["CFBundleVersion"] as? String ?? info?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    /// Hooks written by another version are offered an update, never rewritten silently. Nothing when
    /// they were never installed or were uninstalled: that is the user's choice. `force` ignores Later.
    private func checkHookUpdate(force: Bool = false) {
        guard hookUpdate == nil else { return }
        let setup = HookSetup.standard
        guard let changes = setup.pendingChanges() else {
            hookUpdateState = "not_installed"
            return
        }
        guard !changes.isEmpty else {
            hookUpdateState = "up_to_date"
            return
        }
        if !force, UserDefaults.standard.string(forKey: Self.hookUpdateDismissedKey) == Self.appBuild {
            hookUpdateState = "dismissed"
            return
        }
        let controller = HookUpdateController(changes: changes, version: Self.appVersion,
                                              settingsPath: (setup.settingsURL.path as NSString).abbreviatingWithTildeInPath)
        controller.onUpdate = { [unowned self] in
            let report = try setup.install()
            self.hookUpdateState = "updated"
            self.hookMessage = nil
            self.reloadHooks()
            self.settings.refresh()
            return report.changed ? tr("Hooks à jour", "Hooks up to date") + Self.backupNote(report)
                                  : tr("Déjà à jour : rien n'a changé", "Already up to date: nothing changed")
        }
        controller.onLater = { [unowned self] in
            UserDefaults.standard.set(Self.appBuild, forKey: Self.hookUpdateDismissedKey)
            self.hookUpdateState = "dismissed"
        }
        controller.onFinish = { [unowned self, weak controller] in
            if self.hookUpdate === controller { self.hookUpdate = nil }
            // Closed by the app without an answer (a test): asked again at the next launch.
            if self.hookUpdateState == "open" { self.hookUpdateState = "closed" }
        }
        hookUpdate = controller
        hookUpdateState = "open"
        controller.show()
    }

    /// The settings' buttons may make the prompt moot, or change what it lists.
    private func refreshHookUpdate() {
        guard let prompt = hookUpdate, prompt.phase == .idle else { return }
        if let changes = HookSetup.standard.pendingChanges(), !changes.isEmpty {
            prompt.update(changes: changes)
        } else {
            hookUpdateState = "up_to_date"
            prompt.dismiss()
        }
    }

    // MARK: First-run tutorial

    private var tutorial: TutorialOverlay?

    /// Once ever, right after the installation, and only where it makes sense: the pet docked in a notch.
    private func startTutorialIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: TutorialOverlay.doneKey) else { return }
        guard pet.mode == .notch, NotchGeometry.find() != nil else {
            UserDefaults.standard.set(true, forKey: TutorialOverlay.doneKey)
            return
        }
        // Let the onboarding window finish fading before the screen dims.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.startTutorial() }
    }

    private func startTutorial() {
        guard tutorial == nil, pet.isVisible, let overlay = TutorialOverlay(pet: pet) else { return }
        overlay.onFinish = { [unowned self] in self.tutorial = nil }
        tutorial = overlay
        overlay.start()
    }

    // MARK: Start

    private func start() {
        pet = PetController()
        pet.view.contextMenuProvider = { [unowned self] in self.buildMenu() }
        pet.onClick = { [unowned self] in
            self.wakeUp()
            self.openClaudeCode()
        }
        pet.onModeChange = { [unowned self] in self.tutorial?.petModeChanged($0) }
        pet.onDemoAlertChange = { [unowned self] in self.refresh() }
        pet.onOpenSession = { [unowned self] session in
            guard let url = session.openURL else { return }
            self.desktopRead.markRead(session)
            self.readDesktopSessions()
            NSWorkspace.shared.open(url)
            // Desktop switches to the session but stays behind the app in front: bring it forward.
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop")
                .first?.activate(options: [.activateAllWindows])
        }
        pet.onDismissSession = { [unowned self] session in
            self.desktopRead.dismiss(session)
            self.readDesktopSessions(force: true)
        }
        pet.onToggleRead = { [unowned self] card in
            // The card may have been drawn before the last read: decide on the session as it is now.
            let session = self.desktopSessions.first { $0.id == card.id } ?? card
            if session.unread { self.desktopRead.markRead(session) } else { self.desktopRead.markUnread(session) }
            self.readDesktopSessions(force: true)
        }
        pet.onFollowUp = { [unowned self] session, text in self.sendFollowUp(text, to: session) }
        pet.onNewSession = { [unowned self] voice in self.openNewSession(in: NewSessionTarget.chosen, voice: voice) }
        pet.onNewSessionMenu = { view, button in NewSessionMenu.pop(in: view, under: button) }
        pet.show()
        if let id = PetSkin.chosenID { applySkin(id) }
        readDesktopSessions()
        let poll = Timer(timeInterval: Self.desktopPollInterval, repeats: true) { [unowned self] _ in
            self.readDesktopSessions()
        }
        poll.tolerance = 0.5
        RunLoop.main.add(poll, forMode: .common)
        desktopTimer = poll
        requests.onChange = { [unowned self] in
            self.pet.showRequest(self.requests.current, waiting: max(0, self.requests.queue.count - 1))
        }
        requests.onEnd = { [unowned self] request, end in
            // Another request of the same session keeps the alert.
            guard !self.requests.queue.contains(where: { $0.session == request.session }) else { return }
            switch end {
            case .allowed:
                self.tracker.answered(session: request.session, state: .working, toolName: request.tool)
            case .denied, .answered:
                // Claude goes on with the denial or the answers.
                self.tracker.answered(session: request.session, state: .thinking)
            case .cancelled:
                // Killed hook: measured on an interrupt (Esc in the terminal), after which Claude waits for a
                // new prompt without any hook. If another app allowed it instead, PostToolUse follows.
                self.tracker.answered(session: request.session, state: .idle)
            case .released:
                // "Ignorer" sets the session aside itself; otherwise a hook has moved the session on.
                return
            }
            self.refresh()
        }
        pet.requestView.onAllow = { [unowned self] in self.requests.allow($0) }
        pet.requestView.onDeny = { [unowned self] in self.requests.deny($0) }
        pet.requestView.onAnswer = { [unowned self] in self.requests.answer($0, $1) }
        pet.requestView.onUnderstood = { [unowned self] _ in self.tutorial?.understood() }
        pet.requestView.onDismiss = { [unowned self] id in
            // "Ignorer": Claude's dialog keeps the request, the pet stops alerting for it.
            if let request = self.requests.queue.first(where: { $0.id == id }),
               !self.requests.queue.contains(where: { $0.session == request.session && $0.id != id }) {
                self.tracker.setAside(session: request.session, toolName: request.tool)
            }
            self.requests.dismiss(id)
            self.refresh()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = StatusIcon.make() ?? NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: nil)
            button.setAccessibilityLabel("Claude Pet")
            button.target = self
            button.action = #selector(statusItemClicked)
            // On press, like a menu.
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        setUpPanel()
        setUpSettings()

        let port = Self.devSetting("CLAUDE_PET_PORT").flatMap(UInt16.init) ?? Self.defaultPort
        server = EventServer(preferredPort: port)
        // CLAUDE_PET_NO_PUBLISH=1 runs a dev instance (with another CLAUDE_PET_PORT) that hooks never reach.
        let publishes = Self.devSetting("CLAUDE_PET_NO_PUBLISH") == nil
        server.onReady = { port in if publishes { Endpoint.publish(port: port) } }
        server.onDuplicate = { port in
            NSLog("claude-pet: une autre instance tourne déjà sur le port %d, on quitte", Int(port))
            NSApp.terminate(nil)
        }
        server.onEvent = { [unowned self] event in
            self.tracker.handle(event)
            if let id = event["session_id"] as? String {
                self.requests.sessionMoved(id, event: event)
                if event["hook_event_name"] as? String == "SessionEnd" {
                    self.quotas.forget(session: id)
                } else if let transcript = event["transcript_path"] as? String {
                    TranscriptUsage.read(transcript) { tokens in
                        self.quotas.estimateContext(session: id, tokens: tokens)
                        self.refresh()
                    }
                }
            }
            self.refresh()
        }
        usageAPI.onLoginNeed = { [unowned self] in self.settings.refresh() }
        claudeLogin.onChange = { [unowned self] in self.settings.refresh() }
        claudeLogin.onSignedIn = { [unowned self] in self.usageAPI.reload() }
        usageAPI.onUpdate = { [unowned self] parsed in
            self.quotas.offerAPI(parsed)
            self.claudeLogin.reset()
            self.refresh()
        }
        usageAPI.start()
        updates.onChange = { [unowned self] in self.refresh() }
        updates.start()

        server.onAsk = { [unowned self] payload, respond in
            // The permission hook is the blocking one now: it also tells the tracker Claude waits.
            if payload["hook_event_name"] as? String == "PermissionRequest" {
                self.tracker.handle(payload)
                self.refresh()
            }
            // Hidden pet: nobody would see it, leave it all to Claude's own dialog.
            guard self.pet.isVisible else {
                respond(nil)
                return nil
            }
            return self.requests.add(payload, respond: respond)
        }
        server.onAskCancelled = { [unowned self] id in self.requests.cancel(id) }

        server.onStatus = { [unowned self] status in
            self.quotas.handleStatus(status)
            self.refresh()
        }
        server.onControl = { [unowned self] control in
            if let notch = control["notch"] as? Bool { self.pet.setNotchMode(notch) }
            let radius = (control["notch_radius"] as? Double).map { CGFloat($0) }
            let ear = (control["notch_ear"] as? Double).map { CGFloat($0) }
            if radius != nil || ear != nil { self.pet.tuneNotch(radius: radius, ear: ear) }
            if control["renew_usage_token"] as? Bool == true { self.usageAPI.renewNow() }
            // Tests: checks GitHub now, or pretends it answered this version ("" forgets it).
            if control["check_updates"] as? Bool == true { self.updates.checkInBackground() }
            if control["install_update"] as? Bool == true { self.updates.install() }
            // Tests: open or close the request panel as a hover would.
            if let reveal = control["reveal"] as? Bool { self.pet.revealRequest(reveal) }
            // Tests: open the Desktop sessions card, or click one of its rows.
            if let reveal = control["sessions"] as? Bool { self.pet.revealSessions(reveal) }
            if let name = control["sessions_tool"] as? String { self.pet.pressSessionsTool(name) }
            if let value = control["sessions_progress"] as? Double { self.pet.sessionsProgress(value) }
            if let row = control["sessions_open"] as? Int { self.pet.openSessionCard(row) }
            // Tests: wear a Codex pet by id ("" for the pixel pet).
            if let id = control["skin"] as? String { self.chooseSkin(id.isEmpty ? nil : id) }
            if let id = control["sessions_toggle_read"] as? String { self.pet.toggleReadSessionCard(id) }
            if let id = control["sessions_dismiss"] as? String { self.pet.dismissSessionCard(id) }
            // Tests: the hearts' threshold, made-up levels ({} for the real ones) and the tooltip.
            if let threshold = control["vitals_threshold"] as? Int {
                Vitals.threshold = threshold
                self.pet.vitalsSettingChanged()
            }
            if let test = control["vitals_test"] as? [String: Any] {
                func meter(_ key: String) -> Vitals.Meter? {
                    (test[key] as? Double).map { Vitals.Meter(left: $0, detail: "\(key): \(Int(($0 * 100).rounded()))% left · resets in 2d 4h") }
                }
                self.vitalsOverride = test.isEmpty ? nil
                    : Vitals(hearts: meter("hearts"), energy: meter("energy"), stale: test["stale"] as? String)
                self.refresh()
            }
            if let hover = control["vitals_hover"] as? Bool { self.pet.hoverVitals(hover) }
            // Tests: starts a new session as the menu would ({"folders": [...], "voice": true}).
            if let new = control["new_session"] as? [String: Any] {
                let folders = new["folders"] as? [String] ?? []
                let target = NewSessionTarget(name: folders.first.map { ($0 as NSString).lastPathComponent } ?? "", folders: folders)
                self.openNewSession(in: target, voice: new["voice"] as? Bool == true)
            }
            if let follow = control["sessions_follow"] as? [String: Any], let row = follow["row"] as? Int,
               let text = follow["text"] as? String { self.pet.followUpSessionCard(row, text: text) }
            // Tests: renders the pet's windows to PNG, even with the display asleep.
            if let path = control["snapshot"] as? String { self.pet.snapshot(to: path) }
            // Tests: presses a request button by its title, as a click would.
            if let title = control["press"] as? String { self.pet.requestView.press(title) }
            if let text = control["type"] as? String { self.pet.requestView.typeOther(text) }
            // Tests: opens the menu bar panel, renders it, presses one of its controls.
            if let open = control["panel"] as? Bool, let button = self.statusItem.button {
                open ? self.panel.open(from: button) : self.panel.close()
                if open { self.readTokens() }
            }
            if let path = control["panel_snapshot"] as? String { self.panel.snapshot(to: path) }
            if let name = control["panel_press"] as? String { self.panel.view.press(name) }
            // Tests: "light" / "dark" for the panel only, "" follows the system again.
            if let look = control["panel_appearance"] as? String {
                self.panel.window.appearance = look.isEmpty ? nil : NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
                Self.redraw(self.panel.view)
            }
            // Tests: the settings window, the same way.
            if let open = control["settings"] as? Bool { open ? self.openSettings() : self.settings.close() }
            if let look = control["settings_appearance"] as? String {
                self.settings.window.appearance = look.isEmpty ? nil : NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
                Self.redraw(self.settings.view)
            }
            if let name = control["settings_press"] as? String { self.settings.view.press(name) }
            if let path = control["settings_snapshot"] as? String { self.settings.snapshot(to: path) }
            if let y = control["settings_scroll"] as? Double { self.settings.scroll(to: CGFloat(y)) }
            if let path = control["settings_window_snapshot"] as? String { self.settings.windowSnapshot(to: path) }
            // Tests: the statistics window, the same way; a hover at {"x", "y"} from its top-left corner.
            if let open = control["stats"] as? Bool { open ? self.openStats() : self.stats.close() }
            if let look = control["stats_appearance"] as? String {
                self.stats.window.appearance = look.isEmpty ? nil : NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
                Self.redraw(self.stats.view)
            }
            if let names = control["stats_press"] as? String {
                names.split(separator: ",").forEach { self.stats.view.press(String($0)) }
                self.stats.recompute(animated: false)
            }
            if let point = control["stats_hover"] as? [String: Double] {
                self.stats.view.hover(at: point.isEmpty ? nil : CGPoint(x: point["x"] ?? 0, y: point["y"] ?? 0))
            }
            if let size = control["stats_size"] as? [String: Double], let w = size["w"], let h = size["h"] {
                var frame = self.stats.window.frame
                frame.origin.y += frame.height - h
                frame.size = CGSize(width: w, height: h)
                self.stats.window.setFrame(frame, display: true)
            }
            if let path = control["stats_snapshot"] as? String { self.stats.snapshot(to: path) }
            // Tests: the first-run tutorial, whether it was already seen or not.
            if let on = control["tutorial"] as? Bool { on ? self.startTutorial() : self.tutorial?.stop() }
            if control["tutorial_skip"] as? Bool == true { self.tutorial?.skip() }
            // Tests: the explanation bubble's buttons.
            if let button = control["tutorial_press"] as? String {
                if button == "understood" { self.tutorial?.understood() }
                if button == "confused" { self.tutorial?.confused() }
            }
            if let path = control["tutorial_snapshot"] as? String { self.tutorial?.snapshot(to: path) }
            // Tests: the hook update prompt. "hook_update_check" is the launch check (Later counts),
            // "hook_update" true opens it whatever Later said, false closes it without counting as Later.
            if control["hook_update_check"] as? Bool == true { self.checkHookUpdate() }
            if let open = control["hook_update"] as? Bool { open ? self.checkHookUpdate(force: true) : self.hookUpdate?.dismiss() }
            if let look = control["hook_update_appearance"] as? String, let prompt = self.hookUpdate {
                prompt.window.appearance = look.isEmpty ? nil : NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
                Self.redraw(prompt.window.contentView!)
            }
            if let name = control["hook_update_press"] as? String { self.hookUpdate?.press(name) }
            if let path = control["hook_update_snapshot"] as? String { self.hookUpdate?.snapshot(to: path) }
        }
        server.stateProvider = { [unowned self] in
            var snapshot = self.tracker.snapshot()
            snapshot["port"] = self.server.port.map { Int($0) } ?? NSNull()
            // What the pet actually shows (a click's wave wins over the tracker's state).
            snapshot["shown"] = self.shownDisplay().state.rawValue
            snapshot["quotas"] = self.quotas.snapshot()
            let vitals = self.quotas.vitals()
            snapshot["vitals"] = [
                "hearts": vitals.hearts.map { $0.left } ?? NSNull(), "energy": vitals.energy.map { $0.left } ?? NSNull(),
                "threshold": Vitals.threshold, "shown": self.pet.vitalsShown,
                "stale": self.vitalsStaleNote() ?? NSNull(),
            ] as [String: Any]
            snapshot["usage_api"] = self.usageAPI.status
            snapshot["usage_token_expires_at"] = self.usageAPI.tokenExpiresAt.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull()
            snapshot["notch"] = self.pet.mode != .floating
            snapshot["login_item"] = LoginItem.state.rawValue
            snapshot["click_through"] = self.pet.panel.ignoresMouseEvents
            snapshot["requests"] = self.requests.queue.map { ["id": $0.id, "session": $0.session, "tool": $0.tool] }
            snapshot["ax_trusted"] = AXIsProcessTrusted()
            snapshot["sessions_editing"] = self.pet.sessionsEditingID ?? NSNull()
            snapshot["sessions_keyboard"] = self.pet.sessionsKeyboard
            snapshot["sessions_expanded"] = self.pet.sessionsExpanded
            snapshot["sessions_centering"] = self.pet.sessionsCentering
            snapshot["skin"] = self.pet.skin.map { ["id": $0.info.id, "version": $0.version, "looks": $0.looks.count] } ?? NSNull()
            snapshot["desktop_sessions"] = self.desktopSessions.map { s -> [String: Any] in
                ["id": s.id, "title": s.title, "status": s.status.label, "detail": s.detail ?? NSNull(),
                 "unread": s.unread, "pinned": s.pinned, "alerts": s.alerts]
            }
            snapshot["notch_radius"] = Double(NotchGeometry.bottomRadius)
            snapshot["notch_ear"] = Double(NotchGeometry.earRadius)
            snapshot["tutorial"] = self.tutorial?.stateName ?? NSNull()
            snapshot["usage_needs_login"] = self.usageAPI.needsLogin
            snapshot["claude_login"] = {
                switch self.claudeLogin.state {
                case .idle: return "idle"
                case .waiting: return "waiting"
                case .done: return "done"
                case .failed: return "failed"
                }
            }()
            snapshot["stats"] = self.stats.isOpen
            snapshot["stats_responses"] = TokenLedger.shared.isLoaded ? TokenLedger.shared.entries.count : NSNull()
            snapshot["update"] = self.updates.state.name
            snapshot["current_version"] = self.updates.currentVersion ?? NSNull()
            snapshot["latest_version"] = self.updates.latestVersion ?? NSNull()
            snapshot["update_last_check"] = self.updates.lastCheck.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull()
            snapshot["update_automatic"] = self.updates.isAutomatic
            snapshot["update_error"] = self.updates.lastError ?? NSNull()
            let setup = HookSetup.standard, hooks = setup.status()
            snapshot["hooks_installed"] = hooks.installedHooks
            snapshot["hooks_up_to_date"] = hooks.upToDate
            snapshot["hook_update"] = self.hookUpdate?.stateName ?? self.hookUpdateState
            snapshot["hook_update_changes"] = setup.pendingChanges()?.map { ["kind": $0.kind.rawValue, "target": $0.target, "fields": $0.fields] } ?? NSNull()
            snapshot["hook_update_dismissed"] = UserDefaults.standard.string(forKey: Self.hookUpdateDismissedKey) ?? NSNull()
            return snapshot
        }
        server.onStatusChange = { [unowned self] status in
            self.serverStatus = status
            NSLog("claude-pet: %@", status)
        }
        server.start()

        wake()
    }

    /// Runs whatever changes on its own (transient states, sleep, timeouts, minute countdowns), then
    /// schedules itself for the next such moment. Hooks and clicks refresh directly.
    private func wake() {
        let now = Date()
        // Claude Desktop rewrites its usage history at most every 270 s: a stat every 30 s is plenty.
        if now.timeIntervalSince(lastHistoryCheck) >= 30 {
            lastHistoryCheck = now
            quotas.reloadDesktopHistory()
        }
        tracker.tick(now: now)
        refresh()
    }

    private func scheduleWake() {
        let now = Date()
        // At least once a minute, for the countdowns and data ages in the gauge tooltips.
        var next = now.addingTimeInterval(60)
        if let deadline = tracker.nextDeadline(now: now), deadline < next { next = deadline }
        if let until = wavingUntil, until > now, until < next { next = until }
        // Deadlines are strict comparisons: land just after them.
        let delay = max(0.05, next.timeIntervalSince(now) + 0.05)
        wakeTimer?.invalidate()
        let timer = Timer(timeInterval: delay, repeats: false) { [unowned self] _ in self.wake() }
        timer.tolerance = min(1, delay * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        wakeTimer = timer
    }

    func applicationWillTerminate(_ notification: Notification) {
        Endpoint.unpublish()
        claudeLogin.stop()
        TokenLedger.shared.flush(wait: true)
    }

    /// The figures are older than three polls of the usage API: how old, and why when the API says.
    private func vitalsStaleNote(now: Date = Date()) -> String? {
        guard let last = quotas.lastUpdate, now.timeIntervalSince(last) > 15 * 60 else { return nil }
        var note = tr("Usage pas à jour depuis \(QuotaStore.duration(last, now))", "Usage not updated for \(QuotaStore.duration(last, now))")
        if OAuthUsageSource.isEnabled, !usageAPI.isUpToDate { note += " · " + usageAPI.status }
        return note
    }

    private func refresh() {
        let display = shownDisplay()
        pet.update(state: display.state, tool: display.tool)
        let leader = tracker.leader
        pet.updateGauges(quotas.gauges(
            leader: leader?.id,
            leaderFolder: leader?.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        ).map { ($0.value, $0.detail) })
        var vitals = vitalsOverride ?? quotas.vitals()
        if vitalsOverride == nil { vitals.stale = vitalsStaleNote() }
        pet.updateVitals(vitals)
        panel.refresh()
        settings.refresh()
        scheduleWake()
    }

    /// What the pet shows: the tracker's state, unless a click made it wave, which wins for a moment
    /// whatever Claude is doing. A Desktop session that ended its turn waiting on the user raises the
    /// pet's hand too: no hook says so, only Desktop's own record of the session.
    private func shownDisplay() -> (state: PetState, tool: ToolKind?) {
        if let until = wavingUntil, Date() < until { return (.waving, nil) }
        // The tutorial's explanation is a request too: the pet raises its hand for it.
        if pet.demoAlert { return (.waiting, nil) }
        let display = tracker.display()
        if display.state.priority < PetState.waiting.priority, desktopSessions.contains(where: \.alerts) {
            return (.waiting, nil)
        }
        return display
    }

    private func readDesktopSessions(force: Bool = false) {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == DesktopReadState.desktopBundleID
        let all = desktopRead.apply(to: desktop.readAll(), desktopFrontmost: frontmost)
        let sessions = DesktopSessionList.visible(all).map { s -> DesktopSession in
            var s = s
            if let words = digest.detail(for: s) { s.detail = words }
            return s
        }
        guard force || sessions != desktopSessions else { return }
        desktopSessions = sessions
        pet.showSessions(sessions, force: force)
        refresh()
    }

    /// A click on the pet (or its picture in the panel) makes it say hello, then it goes back to its
    /// state. Asleep, it wakes up and falls asleep again 10 s later if nothing happens.
    /// A click on the pet takes the user to Claude Code: to the session waiting on them if there is one
    /// (unread, most pressing first), else to the session Desktop last showed, on its Code tab.
    private func openClaudeCode() {
        let waiting = desktopSessions.filter(\.unread).sorted { a, b in
            if a.status != b.status { return a.status > b.status }
            return (a.activity ?? .distantPast) > (b.activity ?? .distantPast)
        }.first
        let shown = desktop.readAll().filter { !$0.archived }
            .max { ($0.focusedAt ?? .distantPast) < ($1.focusedAt ?? .distantPast) }
        let target = waiting ?? shown
        if let target { desktopRead.markRead(target) }
        let url = target?.openURL ?? URL(string: "claude://code/continue?session=last")!
        NSWorkspace.shared.open(url)
        NSRunningApplication.runningApplications(withBundleIdentifier: DesktopReadState.desktopBundleID)
            .first?.activate(options: [.activateAllWindows])
        readDesktopSessions(force: true)
    }

    /// Wears a Codex pet (nil: the pixel pet) and remembers the choice.
    private func chooseSkin(_ id: String?) {
        PetSkin.chosenID = id
        guard let id else {
            pet.setSkin(nil)
            return
        }
        applySkin(id)
    }

    /// Cutting a spritesheet takes a moment: done off the main thread, then worn.
    private func applySkin(_ id: String) {
        guard let info = PetSkin.installed().first(where: { $0.id == id }) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let skin = PetSkin(info)
            DispatchQueue.main.async { [weak self] in
                guard let self, PetSkin.chosenID == id else { return }
                self.pet.setSkin(skin)
            }
        }
    }

    private func wakeUp() {
        if tracker.display().state == .sleeping { tracker.poke() }
        wavingUntil = Date().addingTimeInterval(Self.waveDuration)
        refresh()
    }

    // MARK: Menu bar panel

    @objc private func statusItemClicked() {
        guard let button = statusItem.button else { return }
        panel.toggle(from: button)
        if panel.isOpen { readTokens() }
    }

    private func setUpPanel() {
        panel.modelProvider = { [unowned self] in self.panelModel() }
        panel.view.onPoke = { [unowned self] in self.wakeUp() }
        panel.view.onSettings = { [unowned self] in self.openSettings() }
        panel.window.onSettings = { [unowned self] in self.openSettings() }
        panel.view.onQuit = { NSApp.terminate(nil) }
        panel.view.onToggleVisible = { [unowned self] in self.toggleVisible() }
        panel.view.onToggleNotch = { [unowned self] in self.toggleNotch() }
        panel.view.onStats = { [unowned self] in self.openStats() }
        panel.view.onPickPet = { [unowned self] id in
            self.chooseSkin(id)
            self.panel.refresh()
        }
        panel.view.onLayoutChange = { [unowned self] in self.panel.refresh() }
        panel.view.onUpdate = { [unowned self] in
            self.panel.close()
            self.updates.install()
        }
    }

    // Shared by the panel and the settings window.
    private func toggleVisible() {
        pet.isVisible ? pet.hide() : pet.show()
        panel.refresh()
        settings.refresh()
    }

    private func toggleNotch() {
        pet.setNotchMode(!pet.wantsNotch)
        panel.refresh()
        settings.refresh()
        // The flight takes about a second: show where the pet landed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            self.panel.refresh()
            self.settings.refresh()
        }
    }

    private static func redraw(_ view: NSView) {
        view.needsDisplay = true
        view.subviews.forEach(redraw)
    }

    private func panelModel() -> ControlPanelView.Model {
        var m = ControlPanelView.Model()
        let display = shownDisplay()
        let leader = tracker.leader
        let folder = leader?.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        m.state = display.state
        m.tool = display.tool
        m.toolName = display.state == .working ? leader?.toolName : nil
        m.project = folder
        m.sessions = tracker.sessions.count
        m.gauges = quotas.gauges(leader: leader?.id, leaderFolder: folder)
        m.usageStatus = usageLine()
        m.serverOK = server.port != nil
        m.server = server.port == nil ? serverLine() : tr("En écoute", "Listening")
        m.serverDetail = serverLine()
        m.petVisible = pet.isVisible
        m.notch = pet.wantsNotch
        m.notchAvailable = pet.notchAvailable
        m.transitioning = pet.isTransitioning
        m.update = updateLine
        if TokenLedger.shared.isLoaded {
            let today = StatsSummary(entries: TokenLedger.shared.entries, query: StatsQuery(period: .today))
            m.statsToday = StatsFormat.compact(Double(today.total)) + " tokens"
        }
        m.pets = petChoices()
        m.petID = PetSkin.chosenID
        return m
    }

    /// Each pet's first idle frame, by folder, read once in the background.
    private var petThumbnails: [URL: CGImage] = [:]
    private var readingThumbnails = Set<URL>()
    private lazy var pixelThumbnail: CGImage? = SpriteComposer.frame(state: .idle, tool: nil, t: 0, bubble: false)
        .makeImage().map(PetPicker.trimmed)

    /// The pixel pet, then the installed pets; a missing thumbnail is read now and the panel redrawn.
    private func petChoices() -> [PetPicker.Choice] {
        let installed = PetSkin.installed()
        let missing = installed.filter { petThumbnails[$0.folder] == nil && !readingThumbnails.contains($0.folder) }
        if !missing.isEmpty {
            missing.forEach { readingThumbnails.insert($0.folder) }
            DispatchQueue.global(qos: .userInitiated).async {
                let read = missing.compactMap { info in PetSkin.thumbnail(info).map { (info.folder, PetPicker.trimmed($0)) } }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    for (folder, image) in read { self.petThumbnails[folder] = image }
                    self.panel.refresh()
                }
            }
        }
        return [PetPicker.Choice(id: nil, name: "Claude", image: pixelThumbnail, pixel: true)]
            + installed.map { PetPicker.Choice(id: $0.id, name: $0.name, image: petThumbnails[$0.folder], pixel: false) }
    }

    // MARK: Statistics window

    /// The panel's statistics row shows today's tokens: read what Claude Code wrote since last time.
    private func readTokens() {
        TokenLedger.shared.refresh { [weak self] in self?.panel.refresh() }
    }

    private func openStats() {
        panel.close()
        stats.open()
    }

    private func usageLine() -> String {
        var usage = tr("Compte : ", "Account: ") + usageAPI.status
        if let last = usageAPI.lastSuccess, !usageAPI.isUpToDate {
            usage += tr(" · il y a \(QuotaStore.duration(last, Date()))", " · \(QuotaStore.duration(last, Date())) ago")
        }
        return usage
    }

    private func serverLine() -> String {
        if let port = server.port { return tr("En écoute", "Listening") + " · 127.0.0.1:\(port)" }
        return serverStatus.prefix(1).uppercased() + serverStatus.dropFirst()
    }

    // MARK: Settings window

    private func openSettings() {
        panel.close()
        settings.open()
    }

    private func reloadHooks() {
        let setup = HookSetup.standard
        hookStatus = setup.status()
        let original = setup.originalBackup(), latest = setup.latestBackup()
        // The same file twice would offer the same restore twice.
        hookBackups = (original, latest.flatMap { $0.url == original?.url ? nil : $0 })
    }

    /// The last failure of the login item toggle, shown under it until the next try.
    private var loginMessage: String?

    private func setUpSettings() {
        settings.modelProvider = { [unowned self] in self.settingsModel() }
        settings.onActivate = { [unowned self] in self.reloadHooks() }
        let view = settings.view
        view.onToggleVisible = { [unowned self] in self.toggleVisible() }
        view.onToggleNotch = { [unowned self] in self.toggleNotch() }
        view.onToggleUsageAPI = { [unowned self] in
            OAuthUsageSource.isEnabled.toggle()
            OAuthUsageSource.isEnabled ? self.usageAPI.start() : self.usageAPI.stop()
            self.settings.refresh()
        }
        view.onClaudeLogin = { [unowned self] in
            // The same button cancels a sign-in that is waiting for the browser.
            if self.claudeLogin.state == .waiting { self.claudeLogin.cancel() } else { self.claudeLogin.start() }
            self.settings.refresh()
        }
        view.onToggleUpdates = { [unowned self] in
            self.updates.isAutomatic.toggle()
            self.settings.refresh()
        }
        view.onOpenUpdate = { [unowned self] in self.updates.install() }
        view.onCheckUpdatesNow = { [unowned self] in self.updates.checkManually() }
        view.onToggleLogin = { [unowned self] in
            self.loginMessage = LoginItem.set(LoginItem.state != .on)
            self.settings.refresh()
        }
        view.onScale = { [unowned self] in
            self.pet.setScale($0)
            self.settings.refresh()
        }
        view.onCorner = { [unowned self] in
            self.pet.move(to: $0)
            self.settings.refresh()
        }
        view.onInstall = { [unowned self] in
            let wasInstalled = (self.hookStatus?.installedHooks ?? 0) > 0
            self.runHookAction { try HookSetup.standard.install() } done: { report in
                guard report.changed else { return tr("Déjà à jour : rien n'a changé", "Already up to date: nothing changed") }
                return (wasInstalled ? tr("Réinstallé", "Reinstalled") : tr("Installé", "Installed")) + Self.backupNote(report)
            }
        }
        view.onUninstall = { [unowned self] in
            self.runHookAction { try HookSetup.standard.uninstall() } done: { report in
                report.changed ? tr("Désinstallé", "Uninstalled") + Self.backupNote(report) : tr("Rien à désinstaller", "Nothing to uninstall")
            }
        }
        view.onRestore = { [unowned self] backup in
            self.runHookAction { try HookSetup.standard.restore(backup) } done: { report in
                let what = backup.isOriginal ? tr("Copie d'origine restaurée", "Original copy restored")
                                             : tr("Copie du \(SettingsView.format(backup.date)) restaurée", "Copy from \(SettingsView.format(backup.date)) restored")
                return what + (report.backupURL.map { tr(" · fichier actuel copié dans ", " · current file copied to ") + $0.lastPathComponent } ?? "")
            }
        }
    }

    private static func backupNote(_ report: HookSetup.Report) -> String {
        report.backupURL.map { tr(" · sauvegarde : ", " · backup: ") + $0.lastPathComponent } ?? ""
    }

    /// Runs an install, uninstall or restore, then shows its outcome and the new state.
    private func runHookAction(_ action: () throws -> HookSetup.Report, done: (HookSetup.Report) -> String) {
        do {
            hookMessage = (done(try action()), false)
        } catch {
            hookMessage = (tr("Échec : ", "Failed: ") + error.localizedDescription, true)
        }
        reloadHooks()
        settings.refresh()
        refreshHookUpdate()
    }

    private func settingsModel() -> SettingsView.Model {
        var m = SettingsView.Model()
        m.petVisible = pet.isVisible
        m.notch = pet.wantsNotch
        m.notchAvailable = pet.notchAvailable
        m.transitioning = pet.isTransitioning
        m.scale = pet.scale
        if pet.mode == .floating, let screen = pet.panel.screen ?? NSScreen.main {
            let area = screen.visibleFrame, frame = pet.panel.frame
            let free = CGSize(width: max(1, area.width - frame.width), height: max(1, area.height - frame.height))
            m.spot = CGPoint(x: (frame.minX - area.minX) / free.width, y: (frame.minY - area.minY) / free.height)
        }
        m.login = LoginItem.state
        m.loginMessage = loginMessage
        m.usageAPI = OAuthUsageSource.isEnabled
        m.usageStatus = usageLine()
        m.usageHealthy = OAuthUsageSource.isEnabled ? usageAPI.isUpToDate : nil
        m.usageNeedsLogin = usageAPI.needsLogin
        m.claudeLogin = claudeLogin.state
        m.update = updates.state
        m.updateCurrent = updates.currentVersion
        m.updateLastCheck = updates.lastCheck
        m.updateAutomatic = updates.isAutomatic
        m.hooks = hookStatus
        m.settingsPath = (HookSetup.standard.settingsURL.path as NSString).abbreviatingWithTildeInPath
        m.hookMessage = hookMessage?.text
        m.hookMessageIsError = hookMessage?.isError ?? false
        m.originalBackup = hookBackups.original
        m.latestBackup = hookBackups.latest
        m.version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        m.server = serverLine()
        m.serverOK = server.port != nil
        return m
    }

    // MARK: Pet's context menu

    /// Test settings: from the environment, or from the defaults for an app that Sparkle relaunched
    /// (without the environment it was started with). Never set for real users.
    static func devSetting(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name] ?? UserDefaults.standard.string(forKey: name)
    }

    /// The panel's and the menu's update line; nil while there's nothing to install.
    private var updateLine: String? {
        switch updates.state {
        case .ready(let version): return tr("Redémarrer pour passer à la v\(version)", "Restart to update to v\(version)")
        case .available(let version): return tr("Mise à jour disponible : v\(version)…", "Update available: v\(version)…")
        default: return nil
        }
    }

    // MARK: Follow-up

    /// Sends a follow-up into a Desktop session. Desktop has no way to take a message from another app,
    /// so this does what the user would: opens the session, pastes the text in its prompt and presses
    /// Return. That needs Accessibility (to send the keystrokes). Desktop stays in front on that session,
    /// where the answer will appear. Desktop's record then says whether a turn started; if none did, the
    /// text stays on the clipboard to paste by hand.
    private func sendFollowUp(_ text: String, to session: DesktopSession) {
        let pasteboard = NSPasteboard.general
        guard let url = session.openURL else { return }
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        guard trusted else {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            NSWorkspace.shared.open(url)
            pet.flashSessions(tr("Autorise l'accessibilité ; texte copié", "Allow Accessibility; text copied"))
            return
        }
        let saved = pasteboard.string(forType: .string)
        let sentAt = Date()
        desktopRead.markRead(session)
        NSWorkspace.shared.open(url)
        NSRunningApplication.runningApplications(withBundleIdentifier: DesktopReadState.desktopBundleID)
            .first?.activate(options: [.activateAllWindows])
        // Desktop switches sessions and focuses its prompt; give it a moment before typing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == DesktopReadState.desktopBundleID else {
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                self.pet.flashSessions(tr("Claude n'est pas devant ; texte copié", "Claude didn't come forward; text copied"))
                return
            }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            Self.postKey(9, flags: .maskCommand)   // ⌘V
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                Self.postKey(36)                      // Return
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    let started = self.desktop.readAll().first { $0.id == session.id }
                        .map { ($0.userFrame ?? .distantPast) >= sentAt } ?? false
                    if started {
                        if let saved {
                            pasteboard.clearContents()
                            pasteboard.setString(saved, forType: .string)
                        }
                        self.pet.flashSessions(tr("Envoyé", "Sent") + " · " + session.title)
                    } else {
                        pasteboard.clearContents()
                        pasteboard.setString(text, forType: .string)
                        self.pet.flashSessions(tr("Pas parti ; texte copié", "Didn't go through; text copied"))
                    }
                }
            }
        }
    }

    // MARK: New session

    /// Opens Desktop's new-session composer on the target, in front. With `voice`, also presses the
    /// composer's record button so the user can just talk, which takes Accessibility; without it the
    /// composer just waits there for typing.
    private func openNewSession(in target: NewSessionTarget, voice: Bool) {
        NSWorkspace.shared.open(target.url)
        NSRunningApplication.runningApplications(withBundleIdentifier: DesktopReadState.desktopBundleID)
            .first?.activate(options: [.activateAllWindows])
        guard voice else { return }
        guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) else {
            pet.flashSessions(tr("Autorise l'accessibilité pour la voix", "Allow Accessibility for voice"))
            return
        }
        // Desktop takes a moment to show the composer; look for its button for a few seconds.
        let deadline = Date().addingTimeInterval(4)
        func attempt() {
            if DesktopComposer.pressRecord() { return }
            guard Date() < deadline else {
                pet.flashSessions(tr("Bouton micro introuvable", "Couldn't find the mic button"))
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: attempt)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: attempt)
    }

    private static func postKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let display = tracker.display()
        var status = "Claude \(display.state.label)"
        if let tool = tracker.leader?.toolName, display.state == .working { status += " (\(tool))" }
        menu.addItem(disabled: status)
        let count = tracker.sessions.count
        menu.addItem(disabled: tr(count == 1 ? "1 session suivie" : "\(count) sessions suivies", count == 1 ? "1 session tracked" : "\(count) sessions tracked"))
        menu.addItem(disabled: tr("Serveur : ", "Server: ") + serverStatus)
        var quotaStatus = tr("Quotas (API) : ", "Quotas (API): ") + usageAPI.status
        if let last = usageAPI.lastSuccess, !usageAPI.isUpToDate {
            quotaStatus += tr(", dernier succès il y a \(QuotaStore.duration(last, Date()))", ", last success \(QuotaStore.duration(last, Date())) ago")
        }
        menu.addItem(disabled: quotaStatus)
        menu.addItem(.separator())

        menu.addItem(action: pet.isVisible ? tr("Masquer", "Hide") : tr("Afficher", "Show"), key: "h") { [unowned self] in
            self.pet.isVisible ? self.pet.hide() : self.pet.show()
        }

        let notchAvailable = pet.notchAvailable
        let notchItem = menu.addItem(action: notchAvailable ? tr("Vivre dans l'encoche", "Live in the notch") : tr("Vivre dans l'encoche (aucune encoche)", "Live in the notch (no notch)"), key: "n") { [unowned self] in
            self.pet.setNotchMode(!self.pet.wantsNotch)
        }
        notchItem.state = pet.wantsNotch ? .on : .off
        notchItem.isEnabled = notchAvailable && !pet.isTransitioning

        let apiItem = menu.addItem(action: tr("Lire les quotas avec le compte Claude Code", "Read quotas with the Claude Code account")) { [unowned self] in
            OAuthUsageSource.isEnabled.toggle()
            OAuthUsageSource.isEnabled ? self.usageAPI.start() : self.usageAPI.stop()
        }
        apiItem.state = OAuthUsageSource.isEnabled ? .on : .off

        let docked = pet.mode != .floating
        let position = NSMenu()
        let corners: [(String, PetController.Corner)] = [
            (tr("En bas à droite", "Bottom right"), .bottomRight), (tr("En bas à gauche", "Bottom left"), .bottomLeft),
            (tr("En haut à droite", "Top right"), .topRight), (tr("En haut à gauche", "Top left"), .topLeft),
        ]
        for (title, corner) in corners {
            position.addItem(action: title) { [unowned self] in self.pet.move(to: corner) }
        }
        menu.addItem(submenu: position, title: tr("Position", "Position")).isEnabled = !docked

        let size = NSMenu()
        for scale in 3...8 {
            let item = size.addItem(action: "×\(scale)") { [unowned self] in self.pet.setScale(scale) }
            item.state = scale == pet.scale ? .on : .off
        }
        menu.addItem(submenu: size, title: tr("Taille", "Size"))

        let window = NSMenu()
        for hours in DesktopSessionList.windowChoices {
            let title = hours % 24 == 0 ? tr("\(hours / 24) j", "\(hours / 24) day\(hours == 24 ? "" : "s")") : "\(hours) h"
            let item = window.addItem(action: title) { [unowned self] in
                DesktopSessionList.windowHours = hours
                self.readDesktopSessions(force: true)
            }
            item.state = hours == DesktopSessionList.windowHours ? .on : .off
        }
        menu.addItem(submenu: window, title: tr("Sessions récentes", "Recent sessions"))

        let vitals = NSMenu()
        for threshold in Vitals.thresholdChoices {
            let title: String
            switch threshold {
            case 100: title = tr("Toujours", "Always")
            case 0: title = tr("Jamais", "Never")
            default: title = tr("Sous \(threshold) % restants", "Below \(threshold)% left")
            }
            let item = vitals.addItem(action: title) { [unowned self] in
                Vitals.threshold = threshold
                self.pet.vitalsSettingChanged()
            }
            item.state = threshold == Vitals.threshold ? .on : .off
        }
        menu.addItem(submenu: vitals, title: tr("Cœurs d'usage", "Usage hearts"))

        let pets = NSMenu()
        let pixel = pets.addItem(action: tr("Claude (pixel)", "Claude (pixel)")) { [unowned self] in self.chooseSkin(nil) }
        pixel.state = PetSkin.chosenID == nil ? .on : .off
        let installed = PetSkin.installed()
        if !installed.isEmpty { pets.addItem(.separator()) }
        for info in installed {
            let item = pets.addItem(action: info.name) { [unowned self] in self.chooseSkin(info.id) }
            item.toolTip = info.description
            item.state = PetSkin.chosenID == info.id ? .on : .off
        }
        pets.addItem(.separator())
        pets.addItem(action: tr("Ouvrir le dossier des pets", "Open Pets Folder")) {
            let folder = PetSkin.folders[1]
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        }
        pets.addItem(action: tr("Trouver des pets sur petdex.dev", "Find Pets on petdex.dev")) {
            NSWorkspace.shared.open(URL(string: "https://petdex.dev")!)
        }
        menu.addItem(submenu: pets, title: tr("Pet", "Pet"))

        let rows = NSMenu()
        for count in DesktopSessionList.maxRowsChoices {
            let item = rows.addItem(action: "\(count)") { [unowned self] in
                DesktopSessionList.maxRows = count
                self.readDesktopSessions(force: true)
            }
            item.state = count == DesktopSessionList.maxRows ? .on : .off
        }
        menu.addItem(submenu: rows, title: tr("Sessions affichées", "Sessions shown"))

        menu.addItem(.separator())
        if let line = updateLine {
            menu.addItem(action: line) { [unowned self] in self.updates.install() }
        }
        menu.addItem(action: tr("Réglages…", "Settings…"), key: ",") { [unowned self] in self.openSettings() }
        menu.addItem(action: tr("Quitter Claude Pet", "Quit Claude Pet"), key: "q") { NSApp.terminate(nil) }
        return menu
    }
}

/// Closure-backed menu items, to keep the menu code declarative.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, key: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }

    required init(coder: NSCoder) { fatalError("unused") }

    @objc private func fire() { handler() }
}

private extension NSMenu {
    func addItem(disabled title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        addItem(item)
    }

    @discardableResult
    func addItem(action title: String, key: String = "", handler: @escaping () -> Void) -> NSMenuItem {
        let item = ClosureMenuItem(title: title, key: key, handler: handler)
        addItem(item)
        return item
    }

    @discardableResult
    func addItem(submenu: NSMenu, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        addItem(item)
        return item
    }
}
