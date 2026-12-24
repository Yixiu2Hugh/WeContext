import Foundation
import ImporterKit

extension ImporterChecks {
    static func checkTasks(_ check: (String, Bool) -> Void) throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let roots = ImporterKit.doubaoRoots(home: home)
        let recent = "## [2026-12-19T13:48:14.011794201Z] 需求\n重复\n"
        let old = "## [2026-12-01T13:48:14.011794201Z] 需求\n重复\n"
        let answer = #"{"role":"assistant","content":"答","reasoning":"PRIVATE"}"# + "\n"
        let echo = #"{"role":"user","content":"重复"}"# + "\n"
        let tools = #"{"role":"assistant","tool_calls":[{"id":"1","function":{"name":"search","arguments":"PRIVATE"}}]}"# + "\n" +
            #"{"role":"tool","tool_call_id":"1","content":"PRIVATE"}"# + "\n"
        for (i, root) in roots.enumerated() {
            let dir = root.appendingPathComponent("s/agents/m_x/system")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try ((i == 0 ? "# agent\n<!-- PRIVATE -->\n" : "") + recent).write(to: dir.appendingPathComponent("assignment.md"), atomically: true, encoding: .utf8)
            try ((i == 0 ? tools : "") + answer).write(to: dir.appendingPathComponent("trajectory.jsonl"), atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("s"))
        }
        let items = ImporterKit.scanSources(home: home)
        check("pair-isolation", items.count == 2 && Set(items.map(\.sessionID)).count == 2)
        for item in items {
            let session = try ImporterKit.readSession(item)
            let encoded = try JSONEncoder().encode(session)
            check("pair-layout", session.completeness == .complete && session.messages.map(\.text) == ["重复","答"] &&
                session.toolCalls.count == (item.source == .doubao ? 1 : 0) && !String(decoding: encoded, as: UTF8.self).contains("PRIVATE"))
        }
        guard let item = items.first else { return }
        let a = item.segments[0], b = item.segments[1]
        func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
        let initial = ImporterKit.readIncremental(item)
        check("pair-dedup", ImporterKit.readIncremental(item, from: initial.newCursor).events.isEmpty)
        try write(recent.replacingOccurrences(of: "重复", with: "更新"), a)
        let changed = ImporterKit.readIncremental(item, from: initial.newCursor)
        check("pair-assignment-only", changed.reset && changed.events != initial.events)
        try write(answer.replacingOccurrences(of: "答", with: "更新答"), b)
        let reply = ImporterKit.readIncremental(item, from: changed.newCursor)
        check("pair-trajectory-only", reply.reset && reply.events != changed.events)
        try write(old + recent, a)
        let ambiguous = try ImporterKit.readSession(item)
        check("pair-ambiguous", ambiguous.completeness == .partial && ambiguous.messages.map(\.role) == [.user,.user])
        try write(answer.replacingOccurrences(of: "答", with: "旧") + echo + answer, b)
        let next = ImporterKit.readIncremental(item, from: initial.newCursor)
        check("pair-reload", next.reset && next.events.count == 4)
        let cutoff = ISO8601DateFormatter().date(from: "2026-12-12T13:48:14Z")!
        let filtered = try ImporterKit.readSession(item, eventFilter: { ($0.eventDate ?? .distantPast) >= cutoff })
        check("pair-week", filtered.messages.map(\.text) == ["重复","答"])
        let handle = try FileHandle(forWritingTo: b)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{".utf8))
        try handle.close()
        let broken = ImporterKit.readIncremental(item, from: next.newCursor)
        check("pair-tail", !broken.reset && broken.events.isEmpty && broken.newCursor == next.newCursor && broken.completeness == .partial)
        try write("", b)
        let truncated = ImporterKit.readIncremental(item, from: next.newCursor)
        check("pair-truncate", truncated.newCursor == next.newCursor && !truncated.reset && truncated.events.isEmpty)
        try write(echo + answer + echo + answer, b)
        let recovered = ImporterKit.readIncremental(item, from: truncated.newCursor)
        check("pair-recover", recovered.reset && recovered.events.count == 4)
        try write(recent + "```\n" + old + "```\n", a)
        try write(answer, b)
        let code = try ImporterKit.readSession(item)
        check("pair-code", code.messages.count == 2 && code.messages.first?.text.contains("2026-12-01") == true)
        try fm.removeItem(at: b)
        let missing = try ImporterKit.readSession(item)
        check("pair-missing", missing.completeness == .partial && missing.messages.count == 1)
        try fm.createSymbolicLink(at: b, withDestinationURL: a)
        let linked = try ImporterKit.readSession(item)
        check("pair-link", linked.completeness == .partial && linked.messages.count == 1)
    }
}
