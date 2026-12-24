import Foundation

/// Read-only projection. Validate the original event count and attachment paths before filtering.
public enum TranscriptVisibility {
    private static let hiddenRoles: Set<String> = ["system", "developer", "system_notification", "system-reminder"]
    private static let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))

    /// Released schema 1 has only user/assistant. Preserve count for validation if a producer
    /// also supplied explicit privileged roles. Unknown roles still fail normal decoding.
    public static func decodeSession(_ data: Data) throws -> ArchivedSession {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        do { return try decoder.decode(ArchivedSession.self, from: data) }
        catch {
            guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var rows = root["messages"] as? [[String: Any]] else { throw error }
            var changed = false
            for i in rows.indices {
                guard let role = rows[i]["role"] as? String, hiddenRoles.contains(role.lowercased()) else { continue }
                rows[i]["role"] = "user"
                rows[i]["phase"] = role.lowercased()
                changed = true
            }
            guard changed else { throw error }
            root["messages"] = rows
            return try decoder.decode(ArchivedSession.self, from: JSONSerialization.data(withJSONObject: root))
        }
    }

    // Tokenize once per pass. A literal unpaired tag is not evidence of an injected block.
    private static let token = try! NSRegularExpression(
        pattern: #"<(/?)(system-reminder|system_notification|system-notification|system_instructions|system_prompt|developer_instructions|environment_context|permissions instructions|instructions|user_instructions|skills_instructions|collaboration_mode|turn_aborted|subagent_notification|task-notification|automation_system_reminder|user_query|system|developer)(?:\s[^<>]*)?>"#,
        options: .caseInsensitive)
    private static let agents = try! NSRegularExpression(pattern: #"^# AGENTS\.md instructions(?: for [^\r\n]*?)?\s*(?=<INSTRUCTIONS>)"#, options: .caseInsensitive)

    private static func strip(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        var lower = text.startIndex
        if let header = agents.firstMatch(in: text, range: range), let r = Range(header.range, in: text) {
            lower = r.upperBound
        }
        var stack: [(String, String.Index)] = []
        var blocks: [(String, Range<String.Index>)] = []
        token.enumerateMatches(in: text, range: range) { result, _, _ in
            guard let result, let r = Range(result.range, in: text),
                  let name = Range(result.range(at: 2), in: text) else { return }
            let tag = text[name].lowercased()
            if result.range(at: 1).length == 0 {
                stack.append((tag, r.lowerBound))
            } else if let last = stack.lastIndex(where: { $0.0 == tag }) {
                let start = stack[last].1
                stack.removeSubrange(last...)
                if stack.isEmpty { blocks.append((tag, start..<r.upperBound)) }
            }
        }
        guard !blocks.isEmpty else { return text }
        var upper = text.endIndex
        var rest = blocks[...]
        while let (tag, r) = rest.first, tag != "user_query", lower <= r.lowerBound,
              text[lower..<r.lowerBound].allSatisfy(\.isWhitespace) {
            // Generic role tags in ordinary prose can be literal prompt examples.
            if ["system", "developer"].contains(tag), blocks.count == 1, r.upperBound != text.endIndex { break }
            lower = r.upperBound
            rest.removeFirst()
        }
        if lower != text.startIndex && rest.count == blocks.count { lower = text.startIndex }
        while let (tag, r) = rest.last, tag != "user_query",
              text[r.upperBound..<upper].allSatisfy(\.isWhitespace) {
            // Preserve inline examples, Markdown quotes and explicitly introduced samples.
            if ["system", "developer"].contains(tag), blocks.count == 1 { break }
            let before = text[lower..<r.lowerBound]
            let last = before.last(where: { !$0.isWhitespace })
            if last == ":" || last == "：" || (last == ">" && rest.first?.0 != "user_query" && rest.count == 1) { break }
            if before.last?.isWhitespace == false && !before.hasSuffix("</user_query>") &&
                !["system-reminder", "environment_context", "subagent_notification", "system_notification"].contains(tag) { break }
            upper = r.lowerBound
            rest.removeLast()
        }
        let core = String(text[lower..<upper]).trimmingCharacters(in: whitespace)
        if rest.count == 1, core.hasPrefix("<user_query>"), core.hasSuffix("</user_query>") {
            return String(core.dropFirst("<user_query>".count).dropLast("</user_query>".count))
                .trimmingCharacters(in: whitespace)
        }
        return lower == text.startIndex && upper == text.endIndex ? text : core
    }

    public static func userText(_ raw: String) -> String {
        let original = raw.trimmingCharacters(in: whitespace)
        guard !original.isEmpty else { return "" }
        var text = original
        while true {
            let previous = text
            if text.hasPrefix("You are working inside Orca, a multi-agent IDE. You are a dispatched worker."),
               text.contains("Your task ID is:"), let task = text.range(of: "\n=== TASK ===") {
                text = String(text[task.upperBound...]).trimmingCharacters(in: whitespace)
            }
            if text.hasPrefix("# Context from my IDE:"), let request = text.range(of: "\n## My request for Codex:") {
                text = String(text[request.upperBound...]).trimmingCharacters(in: whitespace)
            }
            if text.contains("<") { text = strip(text) }
            if previous == text { return text == original ? raw : text }
        }
    }

    /// Metadata can end mid-envelope because the writer takes only 100/120 characters.
    public static func preview(_ raw: String) -> String {
        let text = userText(raw)
        let trimmed = text.trimmingCharacters(in: whitespace)
        if trimmed.hasPrefix("# AGENTS.md instructions for ") ||
            (trimmed.hasPrefix("# AGENTS.md instructions") && trimmed.contains("<INSTRUCTIONS>")) { return "" }
        if trimmed.hasPrefix("<system-reminder data-role="), !trimmed.contains(">") { return "" }
        if trimmed.hasPrefix("You are working inside Orca, a multi-agent IDE. You are a dispatched worker.") { return "" }
        if trimmed.hasPrefix("# Context from my IDE:"), trimmed.contains("## ") { return "" }
        if let match = token.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           match.range(at: 1).length == 0, let r = Range(match.range, in: trimmed) {
            if r.lowerBound == trimmed.startIndex {
                if trimmed[r] == "<user_query>" {
                    return String(trimmed[r.upperBound...]).trimmingCharacters(in: whitespace)
                }
                if (trimmed[r] == "<system>" || trimmed[r] == "<developer>") && trimmed.contains("</") { return text }
                return ""
            }
            let before = trimmed[..<r.lowerBound].trimmingCharacters(in: whitespace)
            if !before.hasSuffix(":"), !before.hasSuffix("："), !before.hasSuffix(">"),
               !trimmed[r.upperBound...].contains("</"),
               trimmed[r].hasPrefix("<system-reminder") || trimmed[r] == "<environment_context>" {
                return before
            }
        }
        return text
    }

    public static func title(_ raw: String) -> String {
        let value = preview(raw)
        return value.isEmpty ? "未命名会话" : value
    }

    public static func filtered(_ session: ArchivedSession) -> ArchivedSession {
        var result = session
        var removed = Set<String>()

        var rebuild = false
        result.messages = session.messages.compactMap { message in
            let privileged = hiddenRoles.contains(message.phase?.lowercased() ?? "")
            guard privileged || message.role == .user else { return message }
            var copy = message
            copy.text = privileged ? "" : userText(message.text)
            if message.text != copy.text, !session.title.isEmpty,
               message.text.replacingOccurrences(of: "\n", with: " ").hasPrefix(session.title) {
                rebuild = true
            }
            if privileged || (copy.text.isEmpty && copy.attachments.isEmpty) {
                removed.insert(message.id)
                return nil
            }
            return copy
        }
        result.order.removeAll { removed.contains($0) }
        result.title = preview(session.title)
        if rebuild || result.title.isEmpty {
            let first = result.messages.first { $0.role == .user && !$0.text.isEmpty }?.text
                ?? result.messages.first?.text ?? ""
            result.title = title(String(first.replacingOccurrences(of: "\n", with: " ").prefix(100)))
        }
        return result
    }
}
