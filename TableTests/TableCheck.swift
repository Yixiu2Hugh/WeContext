import SwiftUI
import AppKit

func copyText(_ value: String) { fatalError("Clipboard access forbidden") }

@main
struct TableCheck {
    static let work = #"""
    ### WorkBuddy · 跟进计划
    | 客户 | 本周进展 | 下一步 |
    | --- | --- | --- |
    | 华东区 | **已确认**<BR>门店试点<br />下周复盘 | 周五回访 |
    | 华南区 | 预约演示
    核对名单 | 周四跟进 |
    | 西南区 | 方案 A \| B&lt;br/&gt;等待反馈 | 暂缓 |
    本周共跟进三个区域。
    """#
    static let codex = #"""
    ### Codex · 导入校验
    | 检查项 | 示例 | 结果 | 备注 |
    | --- | --- | --- | --- |
    | 行内代码 | ```a|b<br>c```\n```C:\new\notes``` | 通过 | 原样保留 |
    | 空行 | 第一行<br><br/>第三行 | 通过 | 中间留空 |
    | 长文本 | 该记录包含多条跟进内容，需要逐项核对客户反馈、负责人及下次跟进时间，并在导入结束后复查。 | 通过 | 自动折行 |
    | 空值 || 待定 | 保留空列 |
    导入结束，保留原始记录。
    """#

    static func check() {
        func cells(_ line: String, _ expected: [String]) {
            let value = ReadingTable.Row(line).cells
            precondition(value == expected, "\(value) != \(expected)")
        }
        cells(#"|a<br>b<Br/>c<BR />d&lt;br&gt;e&#60;br/&#62;f&#x3C;br&#x3E;g\n\r\nh|"#,
              ["a\nb\nc\nd\ne\nf\ng\n\nh"])
        cells(#"||a\|b|``x|y``|`<br>\n`|C:\new\notes|\\nas\new|https://example.invalid/\n||"#,
              ["","a|b","``x|y``","`<br>\\n`","C:\\new\\notes",#"\\nas\new"#,#"https://example.invalid/\n"#,""])
        let unc = #"\\nas\new"#
        let display = try! AttributedString(markdown: ReadingTable.markdown(unc),
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        precondition(String(display.characters) == unc)
        cells(#"a\|b|c||d"#, ["a|b", "c", "", "d"])
        cells(#"|a&amp;lt;br&amp;gt;b&#10;c|d\\ne|[文档](https://example.invalid/\new)|"#,
              ["a\nb\nc", #"d\\ne"#, #"[文档](https://example.invalid/\new)"#])
        let multiple = "|a|b|c|\n|-|-|-|\n|甲\n乙|丙\n丁|戊\n己|\n|1|2|3|\n正文"
        guard case .table(let joined) = ReadingBlock.parse(multiple)[0],
              joined == [["a","b","c"],["甲\n乙","丙\n丁","戊\n己"],["1","2","3"]]
        else { fatalError("continuation") }
        guard case .table(let rows) = ReadingBlock.parse(work)[1],
              rows.count == 4, rows[2] == ["华南区","预约演示\n核对名单","周四跟进"],
              case .table(let checks) = ReadingBlock.parse(codex)[1], checks[4][1] == "",
              case .line(_, let tail, _) = ReadingBlock.parse(work)[2], tail == "本周共跟进三个区域。"
        else { fatalError("row boundaries") }
        let input = "|x|y|\n|-|-|\n|a|b\n|c|d|\n正文 | 保留<br>\\n\n```txt\n|a<br>|b|\n```"
        let blocks = ReadingBlock.parse(input)
        guard blocks.count == 3, case .table(let table) = blocks[0], table.count == 3,
              case .line(_, "正文 | 保留<br>\\n", _) = blocks[1],
              case .code("txt","|a<br>|b|") = blocks[2] else { fatalError("block boundaries") }
    }

    @MainActor static func main() throws {
        check()
        NSApplication.shared.setActivationPolicy(.prohibited)
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        for (name, width, dark) in [("浅色", 840, false), ("深色", 840, true), ("窄屏", 350, false)] {
            let content = VStack(alignment: .leading, spacing: 24) {
                ReadingText(work)
                ReadingText(codex)
            }.padding(20).frame(width: CGFloat(width), alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(WS.canvas).environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 800),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.setContentSize(host.fittingSize)
            func layout() {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.12))
                host.layoutSubtreeIfNeeded()
            }
            layout()
            func capture(_ suffix: String) throws {
                let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let path = output.appendingPathComponent("微盛·AI对话记录同步管家-1.2.2-表格\(name)\(suffix).png")
                try bitmap.representation(using: .png, properties: [:])!.write(to: path)
            }
            try capture("")
            func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
            let scrolls = views(host).compactMap { $0 as? NSScrollView }
            print(name, host.bounds, scrolls.map { $0.documentView!.bounds })
            if width < 400 {
                guard let scroll = scrolls.last, let document = scroll.documentView else { fatalError("no scroller") }
                let clip = scroll.contentView
                let end = document.bounds.width - clip.bounds.width
                precondition(end > 0)
                clip.scroll(to: NSPoint(x: end, y: 0))
                scroll.reflectScrolledClipView(clip)
                layout()
                precondition(abs(clip.bounds.minX - end) < 1)
                try capture("右端")
            }
            window.contentView = nil
        }
    }
}
