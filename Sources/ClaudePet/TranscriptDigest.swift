import Foundation

/// The few sentences that say what a session's latest turn came to, read from the end of its Claude Code
/// transcript (`~/.claude/projects/<project>/<session>.jsonl`): the recap and question of its wrap-up
/// when it called one, a question it asked, or else the opening of its closing message.
///
/// Only the end of each file is read, and only again when the file changed. Like Desktop's session
/// records, the transcript is another program's file: anything unexpected yields nothing.
final class TranscriptDigest {
    struct Turn: Equatable {
        /// What is now true: the wrap-up's recap, else the closing message's first sentences.
        var recap: String?
        /// What the session asks the user: the wrap-up's question, an `AskUserQuestion`, or the closing
        /// message's last question.
        var ask: String?
        /// The latest thing said in a turn still running.
        var latest: String?
    }

    private let projects: URL
    private var paths: [String: URL] = [:]
    private var cache: [URL: (modified: Date, turn: Turn?)] = [:]

    init(projects: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")) {
        self.projects = projects
    }

    /// What a card shows for a session, or nil to keep Desktop's own summary. Two parts are joined by a
    /// line break, one line each: what it did, then what it asks.
    func detail(for session: DesktopSession) -> String? {
        guard let turn = turn(for: session) else { return nil }
        // "Done." says less than Desktop's own summary.
        let recap = turn.recap.flatMap { $0.count >= 12 ? $0 : nil }
        switch session.status {
        case .running:
            return turn.latest
        case .needsYou:
            return Self.join(recap, turn.ask) ?? session.detail
        case .blocked:
            // An error says more than anything the model wrote before it.
            return session.detail ?? Self.join(turn.ask, recap)
        case .review, .done:
            return Self.join(recap ?? session.detail, turn.ask)
        }
    }

    private static func join(_ a: String?, _ b: String?) -> String? {
        switch (a, b) {
        case let (a?, b?): return a == b || a.contains(b) ? a : a + "\n" + b
        case let (a?, nil): return a
        case let (nil, b?): return b
        default: return nil
        }
    }

    func turn(for session: DesktopSession) -> Turn? {
        guard let id = session.transcriptId, let file = path(for: id) else { return nil }
        guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            paths[id] = nil
            return nil
        }
        if let hit = cache[file], hit.modified == modified { return hit.turn }
        let turn = Self.read(file)
        cache[file] = (modified, turn)
        return turn
    }

    private func path(for id: String) -> URL? {
        if let known = paths[id], FileManager.default.fileExists(atPath: known.path) { return known }
        let name = id + ".jsonl"
        for dir in (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            let file = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) {
                paths[id] = file
                return file
            }
        }
        return nil
    }

    // MARK: Reading

    /// Reads back from the end of the file to the user's last prompt, widening the window when one huge
    /// line (a pasted image, a long tool result) pushes it out of reach.
    static func read(_ file: URL) -> Turn? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        var window: UInt64 = 256 * 1024
        while true {
            let start = size > window ? size - window : 0
            try? handle.seek(toOffset: start)
            guard let data = try? handle.readToEnd() else { return nil }
            var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
            if start > 0, !lines.isEmpty { lines.removeFirst() }  // cut in the middle
            if let turn = scan(lines.reversed()) { return turn }
            if start == 0 || window >= 4 * 1024 * 1024 { return nil }
            window *= 4
        }
    }

    /// Nil when the turn's start was not reached and nothing was found on the way.
    private static func scan<S: Sequence>(_ lines: S) -> Turn? where S.Element == Data.SubSequence {
        var wrapUp: [String: Any]?
        var question: String?
        var texts: [String] = []  // newest first
        var reachedStart = false
        for raw in lines {
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(raw))) as? [String: Any],
                  let type = entry["type"] as? String else { continue }
            let content = (entry["message"] as? [String: Any])?["content"]
            if type == "user" {
                if entry["isMeta"] as? Bool == true { continue }
                if content is String { reachedStart = true; break }
                if let blocks = content as? [[String: Any]],
                   blocks.contains(where: { $0["type"] as? String == "text" }),
                   !blocks.contains(where: { $0["type"] as? String == "tool_result" }) { reachedStart = true; break }
                continue
            }
            guard type == "assistant", let blocks = content as? [[String: Any]] else { continue }
            for block in blocks.reversed() {
                switch block["type"] as? String {
                case "text":
                    if let text = block["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        texts.append(text)
                    }
                case "tool_use":
                    let name = block["name"] as? String ?? ""
                    let input = block["input"] as? [String: Any]
                    if name.hasSuffix("wrap_up"), wrapUp == nil { wrapUp = input }
                    if name == "AskUserQuestion", question == nil,
                       let first = (input?["questions"] as? [[String: Any]])?.first {
                        question = first["question"] as? String
                    }
                default: break
                }
            }
        }
        guard reachedStart || wrapUp != nil || question != nil || !texts.isEmpty else { return nil }

        let closing = texts.first.map(plain)
        var turn = Turn()
        turn.recap = (wrapUp?["recap"] as? String).map(plain) ?? closing.flatMap { lead($0) }
        turn.ask = (wrapUp?["ask"] as? String).map(plain) ?? question.map(plain) ?? closing.flatMap(lastQuestion)
        turn.latest = closing.flatMap { lead($0) }
        if turn.recap == nil && turn.ask == nil && turn.latest == nil { return reachedStart ? Turn() : nil }
        return turn
    }

    // MARK: Text

    /// Markdown down to the words: no code blocks, tables, headings' marks, emphasis or link targets.
    static func plain(_ markdown: String) -> String {
        var lines: [String] = []
        var inCode = false
        for var line in markdown.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inCode.toggle(); continue }
            if inCode || trimmed.hasPrefix("|") || trimmed.hasPrefix("<") { continue }
            line = trimmed
            // A heading, or a line that is all bold, introduces what follows: it ends like a label.
            let heading = line.hasPrefix("#") || (line.hasPrefix("**") && line.hasSuffix("**") && line.count > 4
                && !line.dropFirst(2).dropLast(2).contains("**"))
            for prefix in ["#### ", "### ", "## ", "# ", "> ", "- ", "* ", "• "] where line.hasPrefix(prefix) {
                line.removeFirst(prefix.count)
            }
            if heading && !(line.hasSuffix(":") || line.hasSuffix("：")) { line += ":" }
            if let r = line.range(of: #"^\d+[.)] "#, options: .regularExpression) { line.removeSubrange(r) }
            lines.append(line)
        }
        var text = lines.joined(separator: "\n")
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        for mark in ["**", "__", "`"] { text = text.replacingOccurrences(of: mark, with: "") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The sentences of a plain text, a line break counting as an end too.
    static func sentences(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        let ends: Set<Character> = [".", "!", "?", "。", "！", "？"]
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            if c == "\n" {
                if !current.trimmingCharacters(in: .whitespaces).isEmpty { result.append(current) }
                current = ""
                continue
            }
            current.append(c)
            // "e.g." or "1.5" carry on: an end is followed by a space, a line break, the end, or is CJK.
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            if ends.contains(c), next == " " || next == "\n" || "。！？".contains(c) {
                result.append(current)
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { result.append(current) }
        return result.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The opening of a message, about two lines' worth: what it leads with is what it came to.
    static func lead(_ text: String, limit: Int = 160) -> String? {
        var out = ""
        for sentence in sentences(text) {
            // A heading or a label ("Inputs:") introduces something rather than saying it.
            if sentence.hasSuffix(":") || sentence.hasSuffix("：") { if out.isEmpty { continue } else { break } }
            if out.isEmpty { out = sentence } else if out.count + sentence.count < limit { out += " " + sentence } else { break }
            if out.count >= limit / 2 { break }
        }
        return out.isEmpty ? nil : out
    }

    /// The last question in a message: what it ends up asking.
    static func lastQuestion(_ text: String) -> String? {
        sentences(text).last { $0.hasSuffix("?") || $0.hasSuffix("？") }
    }
}
