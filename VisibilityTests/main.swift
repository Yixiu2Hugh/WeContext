// swiftc Sources/SyncCore/Domain/Models.swift Sources/SyncCore/Archive/TranscriptVisibility.swift VisibilityTests/main.swift -o "$TMPDIR/visibility-check" && "$TMPDIR/visibility-check"
import Foundation

typealias V = TranscriptVisibility
let reminder = #"<system-reminder data-role="system"><user_info>hidden</user_info><automation_system_reminder>example <user_query></automation_system_reminder></system-reminder>"#
let time = "<system-reminder data-role='system'><current_time>hidden</current_time></system-reminder>"
let query = "帮我定位\n上一轮失败的原因 🧭"
let work = reminder + "\n" + time + "\n<user_query>\n" + query + "\n</user_query>"
let env = "<environment_context><cwd>hidden</cwd></environment_context>"
let agents = "# AGENTS.md instructions for /demo\n\n<INSTRUCTIONS>\nhidden\n</INSTRUCTIONS>"
let codex = agents + env + "\n" + query + "\n<subagent_notification>hidden</subagent_notification>"
for input in [work, codex, work + "\n" + time, query + env, reminder + query + time,
              "# Context from my IDE:\n## Active file: hidden\n## My request for Codex:\n" + query,
              "You are working inside Orca, a multi-agent IDE. You are a dispatched worker.\nYour task ID is: hidden\n=== TASK ===\n" + query] {
    precondition(V.userText(input) == query, input)
}
for tag in ["developer_instructions", "permissions instructions", "turn_aborted", "task-notification", "system_notification", "system"] {
    precondition(V.userText("<\(tag)>hidden</\(tag)>").isEmpty)
}
for sample in ["  系统提示词怎么写？developer vs system\n", "请评价下面的提示词：\n" + reminder,
               "<system>sample</system> 这段提示词对吗？", "请解释 <developer>sample</developer>",
               "~~~xml\n" + env + "\n~~~", "> " + env, "解释 <system>sample</system> 的含义",
               "讨论 AGENTS.md instructions", "<system-reminder>未闭合", "let x = \"<developer>sample</developer>\""] {
    precondition(V.userText(sample) == sample, sample)
}
precondition(V.preview(String(work.prefix(120))).isEmpty)
precondition(V.title(String(work.prefix(100))) == "未命名会话")
precondition(V.preview(work) == query)
precondition(V.preview("请评价以下提示词：\n" + reminder) == "请评价以下提示词：\n" + reminder)
precondition(V.preview("示例 <user_query>内容</user_query>") == "示例 <user_query>内容</user_query>")
precondition(V.preview("<system-reminder data-role=\"sys").isEmpty)
precondition(V.preview("真实问题\n<environment_context>hidden") == "真实问题")
for source in AgentKind.allCases {
    let input = source == .codex ? codex : work
    let attachment = AttachmentRef(id: "ref", name: "文件.pdf", kind: "file", availability: .archived)
    let tool = ToolCall(id: "t", callID: "1", name: "test", output: env, status: .success)
    var session = ArchivedSession(id: "id", source: source, originSessionID: "origin",
        title: String(input.replacingOccurrences(of: "\n", with: " ").prefix(100)),
        messages: [
            Message(id: "a", role: .user, sentAt: nil, text: "hidden"),
            Message(id: "b", role: .user, sentAt: nil, text: "hidden"),
            Message(id: "c", role: .user, sentAt: Date(timeIntervalSince1970: 100), text: input),
            Message(id: "d", role: .user, sentAt: nil, text: env, attachments: [attachment]),
            Message(id: "e", role: .assistant, sentAt: nil, text: reminder, phase: "commentary"),
            Message(id: "f", role: .user, sentAt: nil, text: "hidden", phase: "developer")
        ], toolCalls: [tool])
    session.order = ["a", "b", "c", "t", "d", "e", "f"]
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .millisecondsSince1970
    let normal = try encoder.encode(session)
    precondition((try? V.decodeSession(normal)) == session)
    var json = try JSONSerialization.jsonObject(with: normal) as! [String: Any]
    var rows = json["messages"] as! [[String: Any]]
    rows[0]["role"] = "system"
    rows[1]["role"] = "developer"
    json["messages"] = rows
    let original = try V.decodeSession(JSONSerialization.data(withJSONObject: json))
    let clean = V.filtered(original)
    precondition(original.messages.count == 6 && original.messages[2].text == input)
    precondition(clean.order == ["c","t","d","e"] && clean.toolCalls == [tool])
    precondition(clean.messages.map(\.text) == [query, "", reminder] && clean.messages[1].attachments == [attachment])
    precondition(clean.title == query.replacingOccurrences(of: "\n", with: " "))
    precondition(V.filtered(clean) == clean)
}
print("Visibility checks passed")
