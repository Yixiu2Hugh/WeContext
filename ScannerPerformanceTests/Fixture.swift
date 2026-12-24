import Foundation
import ImporterKit

// Synthetic transcripts with the real structural features of each source. Everything here is
// made up: no real conversation, path, token or user name is read or copied.

enum Fixture {
    static let now = SyntheticFixture.fixedDates.now

    enum Shape: Int, CaseIterable {
        case normal, longText, tools, table
    }

    static func encode(_ value: [String: Any]) -> Data {
        (try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) + Data([10])
    }

    private static func paragraph(_ seed: Int, _ count: Int) -> String {
        (0..<count).map { part in
            "第\(part + 1)段：这里是合成的说明文字，用来模拟真实的回复长度。编号 \(seed)-\(part)，不是任何真实会话的内容。"
        }.joined(separator: "\n\n")
    }

    private static let tableMarkdown = """
    | 指标 | 修改前 | 修改后 | 结论 |
    | --- | ---: | ---: | --- |
    | 首次归档 | 12.4 s | 5.1 s | 快 2.4 倍 |
    | 增量归档 | 3.2 s | 1.0 s | 快 3.2 倍 |
    | 无变化补扫 | 2.0 s | 0.4 s | 快 5.0 倍 |
    | 主线程最大间隔 | 180 ms | 60 ms | 可浏览 |
    """

    /// A credential-shaped string so the redaction path is exercised the way real transcripts do.
    private static let credential = "sk-synthetic0000000000000000000000000000"

    private static func body(_ shape: Shape, seed: Int) -> String {
        switch shape {
        case .normal: return paragraph(seed, 2)
        case .longText: return paragraph(seed, 28) + "\n\n" + tableMarkdown
        case .tools: return paragraph(seed, 1)
        case .table: return "对比结果如下。\n\n" + tableMarkdown + "\n\n" + paragraph(seed, 2)
        }
    }

    static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func workBuddyLine(_ kind: String, _ index: Int, shape: Shape, seed: Int, date: Date) -> Data {
        let ms = Int64(date.timeIntervalSince1970 * 1000)
        let text: String
        switch kind {
        case "meta":
            return encode(["type": "session-meta", "sessionId": "seed-\(seed)", "cwd": "/Users/someone/Projects/demo-\(seed % 7)",
                           "timestamp": ms, "meta": ["codebuddy.ai/sessionTitle": [["aiTitle": "合成会话 \(seed)"]]]])
        case "user":
            text = "<system-reminder>合成环境提示，不应出现在归档里 probe-hidden-\(seed)</system-reminder>\n请帮我分析第 \(index) 个问题。\n" + body(shape, seed: seed)
            return encode(["type": "message", "role": "user", "id": "wb-u-\(index)", "content": [["type": "input_text", "text": text]], "timestamp": ms])
        case "assistant":
            text = body(shape, seed: seed + index) + (index % 5 == 0 ? "\n\n密钥示例：\(credential)" : "")
            return encode(["type": "message", "role": "assistant", "id": "wb-a-\(index)",
                           "content": [["type": "output_text", "text": text]], "timestamp": ms,
                           "providerData": ["requestModelName": "synthetic-model", "usage": ["inputTokens": 1200, "outputTokens": 800, "totalTokens": 2000]]])
        case "call":
            return encode(["type": "function_call", "callId": "call-\(index)", "name": index % 3 == 0 ? "read_file" : "shell",
                           "arguments": "{\"path\": \"/Users/someone/Projects/demo-\(seed % 7)/src/file\(index).swift\"}",
                           "timestamp": ms, "parentId": "wb-a-\(index)"])
        case "result":
            return encode(["type": "function_call_result", "callId": "call-\(index)", "name": "shell", "status": "success",
                           "output": ["type": "text", "text": "第 \(index) 步输出：合成命令输出，共 \(20 + index) 行。"],
                           "timestamp": ms])
        case "change":
            return encode(["type": "acp-terminal-state", "stopReason": "end_turn", "timestamp": ms,
                           "providerData": ["turnFileChanges": [["path": "/Users/someone/Projects/demo-\(seed % 7)/src/file\(index).swift",
                                                                 "operation": "update"]]]])
        default:
            return encode(["type": "context-usage", "contextTokens": 1500, "timestamp": ms,
                           "usageByCategory": ["a": 500, "b": 1000]])
        }
    }

    private static func codexLine(_ kind: String, _ index: Int, shape: Shape, seed: Int, date: Date, folder: URL) -> Data {
        let stamp = iso(date)
        let text: String
        switch kind {
        case "meta":
            return encode(["timestamp": stamp, "type": "session_meta",
                           "payload": ["id": "00000000-0000-4000-8000-\(String(format: "%012d", seed))", "cwd": folder.path,
                                       "cli_version": "0.0.0-synthetic", "timestamp": stamp]])
        case "user":
            text = "# AGENTS.md instructions for /Users/someone/Projects/demo\n<INSTRUCTIONS>\n合成上下文，不应出现 probe-hidden-\(seed)\n</INSTRUCTIONS>\n\n请检查第 \(index) 项。\n" + body(shape, seed: seed)
            return encode(["timestamp": stamp, "type": "response_item",
                           "payload": ["type": "message", "role": "user", "id": "cx-u-\(index)", "content": [["type": "input_text", "text": text]]]])
        case "assistant":
            text = body(shape, seed: seed + index) + (index % 5 == 0 ? "\n\nAuthorization: Bearer syntheticTokenValue000000000000" : "")
            return encode(["timestamp": stamp, "type": "response_item",
                           "payload": ["type": "message", "role": "assistant", "id": "cx-a-\(index)", "content": [["type": "output_text", "text": text]]]])
        case "call":
            let arguments: [String: Any] = ["cmd": ["ls", "-la", "/Users/someone/Projects/demo-\(seed % 7)"]]
            let payload: [String: Any] = ["type": "function_call", "call_id": "call-\(index)", "name": "shell", "arguments": arguments]
            return encode(["timestamp": stamp, "type": "response_item", "payload": payload])
        case "result":
            return encode(["timestamp": stamp, "type": "response_item",
                           "payload": ["type": "function_call_output", "call_id": "call-\(index)", "status": "completed",
                                       "output": ["type": "text", "text": "total 0\n合成输出 \(index)"]]])
        case "change":
            return encode(["timestamp": stamp, "type": "event_msg",
                           "payload": ["type": "item_completed", "item": ["type": "FileChange", "status": "completed",
                                                                       "changes": ["/Users/someone/Projects/demo-\(seed % 7)/src/file\(index).swift":
                                                                                   ["type": "update", "unified_diff": "@@ -1,1 +1,2 @@\n-old\n+new \(index)"]]]]])
        default:
            return encode(["timestamp": stamp, "type": "event_msg",
                           "payload": ["type": "token_count", "info": ["total_token_usage": ["input_tokens": 900, "output_tokens": 300, "total_tokens": 1200],
                                                                    "model_context_window": 200000]]])
        }
    }

    private static func doubaoTask(at system: URL, shape: Shape, seed: Int) throws {
        try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
        var questions = ""
        var trajectory = Data()
        let base = now.addingTimeInterval(-Double(3 * 86400) - Double(seed % 500) * 60)
        for turn in 0..<3 {
            let date = base.addingTimeInterval(Double(turn) * 600)
            // The parser only accepts a UTC stamp with 1-9 fractional digits.
            // It aligns a trajectory group with a requirement only when the first user row
            // repeats the requirement text verbatim.
            let question = body(shape, seed: seed + turn)
            questions += "## [\(iso(date))] 需求\n" + question + "\n\n"
            trajectory += encode(["role": "user", "content": question])
            trajectory += encode(["role": "assistant", "content": nil, "tool_calls": [["id": "tc-\(turn)", "function": ["name": "browser_navigate"]]]])
            trajectory += encode(["role": "tool", "tool_call_id": "tc-\(turn)", "content": "合成工具输出 \(turn)\n第二行"])
            trajectory += encode(["role": "assistant", "content": body(shape, seed: seed + turn + 1)])
        }
        try Data(questions.utf8).write(to: system.appendingPathComponent("assignment.md"))
        try trajectory.write(to: system.appendingPathComponent("trajectory.jsonl"))
    }

    struct Layout {
        let home: URL
        var changed: [URL] = []
    }

    /// Writes `count` sessions spread over the four sources and four shapes.
    static func build(home: URL, count: Int, zstdEvery: Int = 5) throws -> Layout {
        let fm = FileManager.default
        var layout = Layout(home: home)
        for name in [".workbuddy/projects", ".codex/sessions/2026/12/19", ".codex/archived_sessions"] {
            try fm.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        var index = [String: Int]()
        func next(_ key: String) -> Int { index[key, default: 0] += 1; return index[key]! }
        let sources: [AgentSource] = [.workbuddy, .codex, .doubao, .doubaoWork]
        for seed in 0..<count {
            let source = sources[seed % sources.count]
            let shape = Shape(rawValue: seed % Shape.allCases.count)!
            let turns = shape == .normal ? 4 : (shape == .tools ? 10 : 6)
            var data = Data()
            switch source {
            case .workbuddy:
                let folder = home.appendingPathComponent(".workbuddy/projects/demo-\(seed % 7)")
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                // Deterministic: two builds of the same seed produce identical sources, so
                // run() and the stage-by-stage replica can be compared byte for byte.
                let path = folder.appendingPathComponent("wb-\(String(format: "%08d", seed)).jsonl")
                data += workBuddyLine("meta", 0, shape: shape, seed: seed, date: now.addingTimeInterval(-3600))
                for turn in 0..<turns {
                    let date = now.addingTimeInterval(-3600 + Double(turn) * 30)
                    data += workBuddyLine("user", turn, shape: shape, seed: seed, date: date)
                    data += workBuddyLine("assistant", turn, shape: shape, seed: seed, date: date.addingTimeInterval(5))
                    if shape == .tools || turn % 3 == 0 {
                        data += workBuddyLine("call", turn, shape: shape, seed: seed, date: date.addingTimeInterval(6))
                        data += workBuddyLine("result", turn, shape: shape, seed: seed, date: date.addingTimeInterval(7))
                        data += workBuddyLine("change", turn, shape: shape, seed: seed, date: date.addingTimeInterval(8))
                    }
                    data += workBuddyLine("usage", turn, shape: shape, seed: seed, date: date.addingTimeInterval(9))
                }
                try data.write(to: path)
                layout.changed.append(path)
            case .codex:
                let archived = seed % 11 == 0
                let folder = home.appendingPathComponent(archived ? ".codex/archived_sessions" : ".codex/sessions/2026/12/19")
                let uuid = "00000000-0000-4000-8000-\(String(format: "%012d", seed))"
                let path = folder.appendingPathComponent("rollout-2026-12-19T12-00-00-\(uuid).jsonl")
                data += codexLine("meta", 0, shape: shape, seed: seed, date: now.addingTimeInterval(-3600), folder: folder)
                for turn in 0..<turns {
                    let date = now.addingTimeInterval(-3600 + Double(turn) * 30)
                    data += codexLine("user", turn, shape: shape, seed: seed, date: date, folder: folder)
                    data += codexLine("assistant", turn, shape: shape, seed: seed, date: date.addingTimeInterval(5), folder: folder)
                    if shape == .tools || turn % 3 == 0 {
                        data += codexLine("call", turn, shape: shape, seed: seed, date: date.addingTimeInterval(6), folder: folder)
                        data += codexLine("result", turn, shape: shape, seed: seed, date: date.addingTimeInterval(7), folder: folder)
                        data += codexLine("change", turn, shape: shape, seed: seed, date: date.addingTimeInterval(8), folder: folder)
                    }
                    data += codexLine("usage", turn, shape: shape, seed: seed, date: date.addingTimeInterval(9), folder: folder)
                }
                if archived || seed % zstdEvery == 0 {
                    try data.write(to: path)
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    process.arguments = ["zstd", "-q", "--rm", path.path]
                    try process.run(); process.waitUntilExit()
                    precondition(process.terminationStatus == 0)
                    layout.changed.append(path.appendingPathExtension("zst"))
                } else {
                    try data.write(to: path)
                    layout.changed.append(path)
                }
            case .doubao, .doubaoWork:
                let name = source == .doubao ? "Doubao" : "DoubaoWork"
                let sessions = home.appendingPathComponent("Library/Application Support/\(name)/Default/.\(name.lowercased())/agent_mode/workspace/.sessions", isDirectory: true)
                let agent = sessions.appendingPathComponent("task-\(String(format: "%06d", seed))/agents/m_\(String(format: "%04d", next("agent")))", isDirectory: true)
                try doubaoTask(at: agent.appendingPathComponent("system", isDirectory: true), shape: shape, seed: seed)
            }
        }
        // Codex title index: the same file the real client keeps next to sessions/.
        var titles = Data()
        for seed in 0..<count where seed % 4 == 1 {
            titles += encode(["id": "00000000-0000-4000-8000-\(String(format: "%012d", seed))", "thread_name": "合成会话 \(seed)",
                              "updated_at": iso(now.addingTimeInterval(-1800))])
        }
        try titles.write(to: home.appendingPathComponent(".codex/session_index.jsonl"))
        return layout
    }

    /// Appends one exchange to `count` existing WorkBuddy and Codex transcripts.
    /// Resets the append counter, so every round appends the same ids and stamps.
    static func resetAppends() { appended = 0 }

    private static var appended = 0

    /// Appends to the first `count` plain transcripts. Every call uses new ids and stamps,
    /// so a file touched by two calls really gains two exchanges. Stamps stay below `now`:
    /// an event dated after `now` is a future event and the archive deliberately drops it.
    static func append(_ count: Int, to layout: Layout) throws {
        let plain = layout.changed.filter { $0.pathExtension != "zst" }.prefix(count)
        let batch = appended
        appended += 1
        for (offset, path) in plain.enumerated() {
            let codex = path.lastPathComponent.hasPrefix("rollout-")
            let date = now.addingTimeInterval(-90 + Double(batch) * 10)
            var line: Data
            if codex {
                line = codexLine("user", 900 + batch * 100 + offset, shape: .normal, seed: 900 + batch * 100 + offset, date: date, folder: path.deletingLastPathComponent())
            } else {
                line = workBuddyLine("user", 900 + batch * 100 + offset, shape: .normal, seed: 900 + batch * 100 + offset, date: date)
            }
            if let handle = try? FileHandle(forWritingTo: path) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            }
        }
    }
}
