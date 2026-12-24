import SwiftUI
@testable import SyncCore

@main enum FoldCheck {
    @MainActor static func dense() {
        let h = PolishHarness(size: CGSize(width: 780, height: 660))
        var s = ArchivedSession(id: "dense", source: .codex, originSessionID: "dense", title: "密集工具")
        s.messages = [Message(id: "u", role: .user, sentAt: nil, text: "核对库存"),
                      Message(id: "a", role: .assistant, sentAt: nil, text: "库存核对完成。", phase: "final")]
        s.toolCalls = (0..<5000).map { ToolCall(id: "c\($0)", callID: "\($0)", name: "核对第 \($0 + 1) 项", output: "已核对", status: .success) }
        s.order = ["u"] + s.toolCalls.map(\.id) + ["a"]
        let pulse = Pulse()
        h.pulse = pulse
        PerfFrames.values.removeAll()
        h.mount(s)
        let ready = h.waitFor("dense") { PerfFrames.values["c0"] != nil }
        h.spin(0.15)
        print("5000 calls mount ms", Int(ready * 1000), "height", h.documentHeight)
        precondition(ready >= 0 && h.documentHeight < 800)
        pulse.start()
        h.model.keyword = "核对"
        h.model.jump = "c4998"
        let elapsed = h.waitFor("dense search") { (PerfFrames.values["c0"]?.height ?? 0) > 120 }
        h.spin(0.25)
        pulse.stop()
        let gap = Pulse.summary(pulse.gaps).max
        print("search step 4999 ms", Int(elapsed * 1000), "height", h.documentHeight, "gap ms", Int(gap * 1000))
        precondition(elapsed >= 0 && gap < 0.25 && h.documentHeight < 1200)
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        h.snapshot(out.appendingPathComponent("search.png"))
        h.model.jump = "c3501"
        h.spin(0.35)
        precondition((PerfFrames.values["c0"]?.height ?? 0) > 500 && h.documentHeight < 3000)
        h.snapshot(out.appendingPathComponent("another-hit.png"))
        h.model.keyword = ""
        h.model.jump = nil
        s.id = "other"
        h.mount(s, version: 2)
        h.spin(0.35)
        precondition((PerfFrames.values["c0"]?.height ?? 999) < 100 && h.rail() == nil)
        h.unmount()
    }

    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { print("FAIL watchdog"); exit(2) }
        dense()
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        let stamp = Date(timeIntervalSince1970: 1710000000)
        func note(_ id: String, _ text: String, _ phase: String? = nil) -> Message {
            Message(id: id, role: .assistant, sentAt: stamp, text: text, phase: phase)
        }
        let q = Message(id: "q", role: .user, sentAt: stamp, text: "请对比两个方案，推荐一个给我。")
        let a = note("a", "建议选方案二。它保留了原有流程，试点成本也更低。")
        var s = ArchivedSession(id: "one", source: .workbuddy, originSessionID: "test", title: "对比")
        s.messages = [q, note("n", "先检查两个方案的成本。"), note("alias", "先检查两个方案的成本。"),
                      note("m", "成本核对完成，正在确认试点范围。"), a]
        s.toolCalls = [ToolCall(id: "t", callID: "t", name: "对比成本", status: .success)]
        s.fileChanges = [FileChange(id: "f", path: "方案对比.md", kind: "新建")]
        s.markers = ["end": "acp-terminal:end_turn"]
        s.order = ["q","n","alias","t","m","f","a","end"]
        let rows = ReadingRow.build(s)
        precondition(rows.map(\.id) == ["q","t","a"] && rows.last?.message == a)
        precondition(rows[1].keys == ["n","alias","t","m","f"] && rows[1].steps.count == 4)
        precondition(rows[1].stepOffsets["alias"] == 0 && rows[1].stepOffsets["f"] == 3)
        precondition(rows[1].summary == "1 次工具调用 · 1 个文件变更")
        precondition(OutlineQuestion.build(rows).first?.answer == a.text)
        precondition(ReadingRow.prefersFixedLayout(rows))
        let multi = PolishFixture.session(turns: 1200)
        let many = ReadingRow.build(multi)
        precondition(!ReadingRow.prefersFixedLayout(many) && many.count == 3600)
        for agent in [AgentKind.doubao, .doubaoWork, .codex] {
            var sample = s
            sample.source = agent
            sample.markers = [:]
            for i in 1...4 { sample.messages[i].phase = i == 4 || agent != .codex ? "final" : "commentary" }
            precondition(ReadingRow.build(sample).map(\.id) == ["q","t","a"])
        }
        var partial = s
        partial.messages = [q, note("n","中断前可用的结果","commentary")]
        partial.toolCalls[0].status = .error
        partial.markers = ["end":"turn_aborted"]
        let interrupted = ReadingRow.build(partial)
        precondition(interrupted.last?.message?.id == "n" && interrupted[1].hasWarning)
        precondition(interrupted[1].summary.contains("中断") && interrupted[1].summary.contains("失败"))
        var plain = ArchivedSession(id: "plain", source: .workbuddy, originSessionID: "plain", title: "")
        plain.messages = [q,note("1","第一部分"),note("2","第二部分")]
        precondition(ReadingRow.build(plain).map(\.id) == ["q","1","2"])
        var attachment = s
        let file = AttachmentRef(id:"x",name:"核对表.xlsx",kind:"file",availability:.missing)
        attachment.messages[3].attachments = [file]
        precondition(ReadingRow.build(attachment)[1].deliveries == [file])
        attachment.messages.append(Message(id:"d", role:.assistant,sentAt:nil,text:"",attachments:[file]))
        precondition(ReadingRow.build(attachment).contains { $0.message == a })
        print("PASS grouping, replies, warnings, aliases, attachments, four clients, 1200 turns")
        let h = PolishHarness(size: CGSize(width: 720, height: 620))
        PerfFrames.values.removeAll()
        h.mount(s)
        h.spin(0.4)
        precondition(h.rail() == nil)
        h.snapshot(out.appendingPathComponent("collapsed.png"))
        func click() {
            let y = h.size.height - QuestionOutline.barHeight - PerfFrames.values["t"]!.minY - 13
            h.mouse(.leftMouseDown, x: 140, y: y)
            h.mouse(.leftMouseUp, x: 140, y: y)
            h.spin(0.25)
        }
        click()
        print("expanded", PerfFrames.values["t"]!.height)
        precondition(PerfFrames.values["t"]!.height > 120)
        h.snapshot(out.appendingPathComponent("expanded.png"))
        click()
        precondition(PerfFrames.values["t"]!.height < 90)
        h.mount(PolishFixture.session(turns: 2), version: 3)
        h.spin(0.35)
        precondition(h.rail() != nil)
        h.snapshot(out.appendingPathComponent("two.png"))
        print("PASS click expand/collapse, one turn without rail, two with rail")
        exit(0)
    }
}
