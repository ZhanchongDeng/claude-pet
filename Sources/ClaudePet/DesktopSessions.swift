import AppKit

/// One Code-tab session of Claude Desktop, as the app records it on disk.
struct DesktopSession: Equatable {
    enum Status: Int, Comparable {
        /// Ordered by how much it wants the user: the list puts the highest first.
        case done = 0, running, review, blocked, needsYou

        static func < (a: Status, b: Status) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
            case .needsYou: return tr("t'attend", "needs you")
            case .blocked: return tr("bloquée", "blocked")
            case .review: return tr("à relire", "ready for review")
            case .running: return tr("en cours", "running")
            case .done: return tr("terminée", "done")
            }
        }

        var color: NSColor {
            switch self {
            case .needsYou: return NSColor(srgbRed: 1.0, green: 0.55, blue: 0.2, alpha: 1)
            case .blocked: return NSColor(srgbRed: 1.0, green: 0.33, blue: 0.33, alpha: 1)
            case .review: return NSColor(srgbRed: 0.29, green: 0.56, blue: 1.0, alpha: 1)
            case .running: return NSColor(srgbRed: 0.98, green: 0.80, blue: 0.18, alpha: 1)
            case .done: return NSColor(white: 0.55, alpha: 1)
            }
        }

        /// A finished turn the user has not read: the bell's count, the bar at rest and the card's check.
        static let unreadColor = NSColor(srgbRed: 0.24, green: 0.84, blue: 0.55, alpha: 1)
    }

    /// `local_…`: what the `claude://code/continue?session=` link takes.
    let id: String
    /// The Claude Code session id its hooks report as `session_id`.
    let cliSessionId: String?
    /// The Claude Code transcript (`~/.claude/projects/*/<id>.jsonl`) holding the latest turn.
    let transcriptId: String?
    let title: String
    let cwd: String?
    let status: Status
    /// What it did, or what it waits for: Desktop's short summary, replaced by the transcript's own words
    /// when they can be read (`TranscriptDigest`).
    var detail: String?
    /// Pinned in Desktop's sidebar (`isStarred`).
    let pinned: Bool
    let archived: Bool
    /// When a turn last started or ended: a later edge than the one read is something new.
    let turnEdge: Date?
    /// When the user last switched to it in Desktop.
    let focusedAt: Date?
    let activity: Date?
    /// When the user last sent it a message.
    let userFrame: Date?
    /// Set by `DesktopReadState`: the last turn ended after the user last looked at it.
    var unread = false

    /// The pet raises its hand: a session waits on the user and they have not looked since.
    var alerts: Bool { unread && status >= .blocked }
    /// The collapsed pill shows: an unread session that waits on the user or has work to review.
    var calls: Bool { unread && status >= .review }

    var openURL: URL? { URL(string: "claude://code/continue?session=\(id)") }
}

/// Reads Claude Desktop's per-session records (`claude-code-sessions/<account>/<org>/local_*.json`).
///
/// These files are the desktop app's own state, not a published format: every field is optional here,
/// a file that fails to parse is skipped, and nothing is ever written to them. Only files whose
/// modification date changed are parsed again.
final class DesktopSessionReader {
    /// A turn that started this long ago with no activity since is treated as over (a quit app, a crash).
    static let runningTimeout: TimeInterval = 20 * 60

    let root: URL
    private var cache: [URL: (modified: Date, session: DesktopSession?)] = [:]

    init(root: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")) {
        self.root = root
    }

    /// Every session on record, archived ones included (the read state needs to know which one Desktop
    /// shows), in no particular order.
    func readAll(now: Date = Date()) -> [DesktopSession] {
        var seenFiles = Set<URL>()
        var result: [DesktopSession] = []
        for file in sessionFiles() {
            seenFiles.insert(file)
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            var entry = cache[file]
            // A running state only lasts while the session keeps moving: look again once it may have expired.
            let expired = entry?.session.map { $0.status == .running && now.timeIntervalSince($0.activity ?? .distantPast) > Self.runningTimeout } ?? false
            if entry?.modified != modified || expired {
                entry = (modified, Self.parse(file, now: now))
                cache[file] = entry
            }
            if let session = entry?.session { result.append(session) }
        }
        cache = cache.filter { seenFiles.contains($0.key) }
        return result
    }

    private func sessionFiles() -> [URL] {
        let fm = FileManager.default
        var files: [URL] = []
        for account in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for org in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                for file in (try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                    files.append(file)
                }
            }
        }
        return files
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
    }

    static func parse(_ file: URL, now: Date) -> DesktopSession? {
        guard let data = try? Data(contentsOf: file),
              let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = d["sessionId"] as? String else { return nil }
        let activity = date(d["lastActivityAt"])
        let turnEdge = date(d["lastTurnEdgeAt"])
        let userFrame = date(d["latestUserFrameAt"])
        let summary = d["postTurnSummary"] as? [String: Any]
        // The summary describes one assistant message: only trust it for the latest one.
        let summaryCurrent = summary != nil && (d["postTurnSummaryFor"] as? String) == (d["lastAssistantUuid"] as? String)
        let category = summaryCurrent ? summary?["status_category"] as? String : nil
        let needsAction = (summary?["needs_action"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let statusDetail = (summary?["status_detail"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let errorAt = date(d["errorAt"])
        let error = d["error"] as? String

        // A turn edge is written when a turn starts and again when it ends; the user's message lands
        // just after the start edge. So a user message at or after the last edge is a turn in progress.
        let running: Bool = {
            guard let userFrame, let turnEdge, userFrame >= turnEdge else { return false }
            return now.timeIntervalSince(activity ?? userFrame) < runningTimeout
        }()

        let status: DesktopSession.Status
        var detail: String?
        if running {
            status = .running
        } else if let error, let errorAt, errorAt >= (turnEdge ?? .distantPast) {
            status = .blocked
            detail = error
        } else if summaryCurrent && needsAction != nil {
            status = .needsYou
            detail = needsAction
        } else if category == "blocked" {
            status = .needsYou
            detail = statusDetail
        } else if category == "review_ready" {
            status = .review
            detail = statusDetail
        } else {
            status = .done
            detail = summaryCurrent ? statusDetail : nil
        }
        if detail == nil {
            detail = (d["turnWrapUp"] as? [String: Any])?["description"] as? String
        }

        return DesktopSession(
            id: id,
            cliSessionId: d["cliSessionId"] as? String,
            transcriptId: (d["lastAssistantCliSessionId"] as? String) ?? (d["cliSessionId"] as? String),
            title: (d["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tr("Session sans titre", "Untitled session"),
            cwd: d["cwd"] as? String,
            status: status,
            detail: detail,
            pinned: d["isStarred"] as? Bool ?? false,
            archived: d["isArchived"] as? Bool ?? false,
            turnEdge: turnEdge,
            focusedAt: date(d["lastFocusedAt"]),
            activity: activity,
            userFrame: userFrame
        )
    }
}

/// Which session turns the user has seen. Desktop keeps its own unread marks in its window's memory,
/// out of reach, so this follows the same rule: a turn that ends while the user is not looking at its
/// session is unread until they look at it.
///
/// "Looking at it" means Desktop is the frontmost app and the session is the one it last switched to
/// (the latest `lastFocusedAt`), or the user switched to it after the turn ended, or opened it from
/// the pet. What was read is kept per session as the turn edge read, in the user defaults.
final class DesktopReadState {
    private let key: String
    static let desktopBundleID = "com.anthropic.claudefordesktop"
    private var edges: [String: Double]
    /// Marked unread from the pet, with when: unread until the user switches to the session after that,
    /// opens it from the pet, or a newer turn ends (which is news of its own).
    private var forced: [String: Double]
    private var forcedKey: String { key + ".markedUnread" }
    /// Dismissed from the pet, with when: gone from the pet until a turn ends after that, like a
    /// notification that comes back with the next news.
    private var dismissed: [String: Double]
    private var dismissedKey: String { key + ".dismissed" }

    /// `key`: a test instance reading other records keeps its marks apart from the real ones.
    init(key: String = "desktopReadTurnEdges") {
        self.key = key
        forced = UserDefaults.standard.dictionary(forKey: key + ".markedUnread") as? [String: Double] ?? [:]
        dismissed = UserDefaults.standard.dictionary(forKey: key + ".dismissed") as? [String: Double] ?? [:]
        if let saved = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] {
            edges = saved
        } else {
            edges = [:]
            // First run: what already happened counts as read, only what comes next is news.
            firstRun = true
        }
    }
    private var firstRun = false

    /// Updates what was read from the sessions as they are now; returns them with `unread` set, leaving
    /// out the ones dismissed since their last turn ended.
    func apply(to sessions: [DesktopSession], desktopFrontmost: Bool) -> [DesktopSession] {
        var changed = false
        func markRead(_ s: DesktopSession) {
            guard let edge = s.turnEdge?.timeIntervalSince1970, edge > (edges[s.id] ?? 0) else { return }
            edges[s.id] = edge
            changed = true
        }
        if firstRun {
            sessions.forEach(markRead)
            firstRun = false
            changed = true
        }
        let shown = sessions.filter { !$0.archived }.max { ($0.focusedAt ?? .distantPast) < ($1.focusedAt ?? .distantPast) }
        for s in sessions {
            if let focused = s.focusedAt, let edge = s.turnEdge, focused >= edge { markRead(s) }
        }
        if desktopFrontmost, let shown, shown.status != .running { markRead(shown) }

        let ids = Set(sessions.map(\.id))
        if edges.keys.contains(where: { !ids.contains($0) }) {
            edges = edges.filter { ids.contains($0.key) }
            changed = true
        }
        if changed { UserDefaults.standard.set(edges, forKey: key) }

        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let kept = forced.filter { id, marked in
            guard let s = byID[id], s.status != .running else { return false }
            let switched = (s.focusedAt?.timeIntervalSince1970 ?? 0) > marked
            let newer = (s.turnEdge?.timeIntervalSince1970 ?? 0) > marked
            return !switched && !newer
        }
        if kept.count != forced.count {
            forced = kept
            UserDefaults.standard.set(forced, forKey: forcedKey)
        }

        // A running session's edge is when its turn started: it stays dismissed until that turn ends.
        let stillDismissed = dismissed.filter { id, at in
            guard let s = byID[id] else { return false }
            return s.status == .running || (s.turnEdge?.timeIntervalSince1970 ?? 0) <= at
        }
        if stillDismissed.count != dismissed.count {
            dismissed = stillDismissed
            UserDefaults.standard.set(dismissed, forKey: dismissedKey)
        }

        return sessions.filter { dismissed[$0.id] == nil }.map { s in
            var s = s
            let edge = s.turnEdge?.timeIntervalSince1970 ?? 0
            s.unread = s.status != .running && (edge > (edges[s.id] ?? 0) || forced[s.id] != nil)
            return s
        }
    }

    func markRead(_ session: DesktopSession) {
        if forced.removeValue(forKey: session.id) != nil { UserDefaults.standard.set(forced, forKey: forcedKey) }
        guard let edge = session.turnEdge?.timeIntervalSince1970 else { return }
        edges[session.id] = max(edges[session.id] ?? 0, edge)
        UserDefaults.standard.set(edges, forKey: key)
    }

    /// Read, and off the pet until its next turn ends.
    func dismiss(_ session: DesktopSession, at now: Date = Date()) {
        markRead(session)
        dismissed[session.id] = now.timeIntervalSince1970
        UserDefaults.standard.set(dismissed, forKey: dismissedKey)
    }

    /// Back to unread, like Desktop's "Mark as unread". A running session has nothing to read yet.
    func markUnread(_ session: DesktopSession) {
        guard session.status != .running else { return }
        forced[session.id] = Date().timeIntervalSince1970
        UserDefaults.standard.set(forced, forKey: forcedKey)
    }
}

/// What the list shows, from the user's two settings.
enum DesktopSessionList {
    static let windowKey = "sessionsWindowHours"
    static let maxRowsKey = "sessionsMaxRows"
    static let windowChoices = [3, 6, 12, 24, 48, 72, 168]
    static let maxRowsChoices = [3, 5, 8, 10]

    /// Sessions with no activity for this many hours leave the list (pinned ones stay).
    static var windowHours: Int {
        get { (UserDefaults.standard.object(forKey: windowKey) as? Int) ?? 24 }
        set { UserDefaults.standard.set(newValue, forKey: windowKey) }
    }

    static var maxRows: Int {
        get { (UserDefaults.standard.object(forKey: maxRowsKey) as? Int) ?? 5 }
        set { UserDefaults.standard.set(newValue, forKey: maxRowsKey) }
    }

    /// Unarchived and recent (or pinned); pinned first, then the ones wanting the user, then the most recent.
    static func visible(_ all: [DesktopSession], now: Date = Date()) -> [DesktopSession] {
        let window = TimeInterval(windowHours) * 3600
        return all.filter { s in
            !s.archived && (s.pinned || now.timeIntervalSince(s.activity ?? .distantPast) < window)
        }.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            if a.status != b.status { return a.status > b.status }
            return (a.activity ?? .distantPast) > (b.activity ?? .distantPast)
        }
    }
}
