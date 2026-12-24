import SwiftUI
@testable import SyncCore

// Renders the reply-reading details in the same offscreen host as the other
// checks, in light, dark and narrow, and measures the result in pixels so a
// style claim is backed by the image and not by reading the source.
@main enum StyleCheck {
    static var failures = 0

    @MainActor static func main() {
        setbuf(stdout, nil)
 NSApplication.shared.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        func expect(_ passed: Bool, _ message: String) {
            if !passed { failures += 1; print("FAIL", message) } else { print("ok", message) }
        }

        let script = (0..<14).map {
            "王经理您好，第 \($0 + 1) 句：上周提到的方案已按门店分配好线索，方便的话周一上午花十分钟过一下？"
        }.joined(separator: "\n")
        let reply = """
        ## 本周优先跟进 3 家客户
        先联系已确认预算的两家客户，再核对试用即将到期的客户。

        没找到 `data/客流.csv`，请确认文件路径，或先运行 `ledger sync --store 07`。

        ```text
        \(script)
        ```

        ### 三级标题示例
        #### 四级标题示例
        收尾一行正文，用来对比各级标题的高度。
        """
        let variants: [(String, CGFloat, Bool)] = [("浅色", 720, false), ("深色", 720, true), ("窄窗", 420, false)]
        for (name, width, dark) in variants {
            let harness = PolishHarness(size: CGSize(width: width, height: 900), dark: dark)
            var session = PolishFixture.session(turns: 1)
            if let index = session.messages.firstIndex(where: { $0.id == "a0" }) { session.messages[index].text = reply }
            if let index = session.messages.firstIndex(where: { $0.id == "a0" }) {
                session.messages[index].attachments = [
                    AttachmentRef(id: "gone", name: "回访.pdf", kind: "file", availability: .missing, category: "output", syncStatus: "missing"),
                    AttachmentRef(id: "big", name: "门店视频.mov", kind: "file", availability: .tooLarge, category: "input", syncStatus: "tooLarge"),
                    AttachmentRef(id: "wait", name: "待确认.pdf", kind: "file", availability: .sensitivePending, category: "output", syncStatus: "pending"),
                    AttachmentRef(id: "plain", name: "原附件.txt", kind: "file", availability: .missing),
                ]
            }
            harness.model.selected = SessionSummary(folder: URL(fileURLWithPath: "/polish-nonexistent"), deviceID: "polish-local", deviceName: "本机",
                                                    agent: .workbuddy, title: "样式", preview: "", lastMessageAt: nil, version: 1, project: nil, status: "complete")
            harness.mount(session, restore: "q0")
            _ = harness.waitFor("ready", timeout: 10) { harness.documentHeight > 300 }
            harness.spin(0.3)
            harness.snapshot(out.appendingPathComponent("未打包-终轮性能-样式-\(name)-\(CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "after").png"))
            harness.window.contentView = nil
        }
        print("failures", failures)
        if failures > 0 { exit(1) }
    }
}
