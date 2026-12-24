import SwiftUI
@testable import SyncCore

final class AppModel: ObservableObject {
    @Published var jump: String?
    var keyword = ""
    var readingPositions = [String:String]()
    var selected: SessionSummary?
    var device = (id: "fixture", name: "Fixture")
    var busy = false
    func approve(_ item: AttachmentRef) { fatalError() }
    func select(_ row: SessionSummary?, download: Bool = false) { fatalError() }
}

/// Stands where the detail view does in the app: reads the stub model and rebuilds the
/// transcript with its reading state, as a jump or keyword change reaches it on screen.
struct OutlineReader: View {
    let loaded: LoadedSession
    @ObservedObject var model: AppModel
    var body: some View {
        let reading = ReaderState(deviceID: model.selected?.deviceID ?? "", local: model.selected?.deviceID == model.device.id,
                                  keyword: model.keyword, jump: model.jump, busy: model.busy, folder: model.selected?.folder)
        let positions = ReadingPositions(restore: { model.readingPositions[$0] }, save: { model.readingPositions[$0] = $1 })
        Transcript(loaded: loaded, preview: .constant(nil), state: reading, actions: .unavailable, positions: positions)
            .equatable()
    }
}

@main enum Check {
    static func session(_ count: Int) -> ArchivedSession {
        let samples = [
            ("本周优先跟进哪些客户？", "先联系已确认预算的松林科技和青谷零售，再回访下周试用到期的北岸商贸。"),
            ("松林科技上次提了哪些需求？", "运营希望按门店分配线索，区域经理需要查看每家门店的跟进进度。"),
            ("试点选哪两家门店比较合适？", "建议选客流稳定的江南店和近期新开的湖畔店，便于对比不同阶段的使用情况。"),
            ("帮我整理一份门店回访提纲", "先问店长上周收到了多少条线索，再核对首次联系时间。最后请店长挑一条未成交记录，说明跟进中遇到的困难。"),
            ("回访结果怎么记录？", "按门店记录线索量、首次联系时间和未成交原因。每个问题附一条实际记录，方便周会复盘。"),
            ("周会上要看哪些指标？", "先看当日联系率，再看预约到店率。两家门店分别列出本周和上周的数据。")
        ]
        var messages = [Message(id: "hidden", role: .user, sentAt: nil, text: "<system-reminder data-role=\"system\">hidden</system-reminder>")]
        for i in 0..<count {
            let pair = samples[i % samples.count]
            messages.append(Message(id: "q\(i)", role: .user, sentAt: nil, text: pair.0))
            messages.append(Message(id: "p\(i)", role: .assistant, sentAt: nil, text: "过程", phase: "commentary"))
            messages.append(Message(id: "a\(i)", role: .assistant, sentAt: nil, text: pair.1))
        }
        messages.append(Message(id: "file", role: .user, sentAt: nil, text: "", attachments: [
            AttachmentRef(id: "doc", name: "回访.pdf", kind: "file", availability: .missing)
        ]))
        return TranscriptVisibility.filtered(ArchivedSession(id: "demo", source: .codex, originSessionID: "demo", title: "测试", messages: messages))
    }

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let large = session(10000)
        let start = Date()
        let items = OutlineQuestion.build(ReadingRow.build(large))
        precondition(items.count == 10001 && items[6].title == items[0].title && items[6].id != items[0].id)
        precondition(items[0].answer.hasPrefix("先联系") && items.last!.title.contains("回访.pdf") && items.last!.answer == "未记录最终答复")
        precondition(OutlineQuestion.window(count: items.count, turn: 10001, capacity: 32).last == 10000)
        print("10001 turns", Date().timeIntervalSince(start))
        for (name,width) in [("浅色",720),("深色",720),("窄屏",362),("长会话",480)] {
            let model = AppModel()
            let size = CGSize(width: width, height: 600)
            let loaded = LoadedSession(session: name == "长会话" ? large : session(12),
                                       directory: output.appendingPathComponent("versions/demo"), version: 1, fallback: false)
            let dark = name == "深色"
            model.readingPositions[output.path] = "q2"
            let root = OutlineReader(loaded: loaded, model: model)
                .frame(width: size.width, height: size.height).environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            func settle() {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(name == "长会话" ? 1.0 : 0.35))
                host.layoutSubtreeIfNeeded()
            }
            func scroll(_ view: NSView) -> NSScrollView? {
                if let v = view as? NSScrollView { return v }
                return view.subviews.compactMap(scroll).first
            }
            settle()
            let reader = scroll(host)!
            func report(_ label: String) {
                print(name, label, model.readingPositions[output.path] ?? "-", reader.documentVisibleRect.minY, reader.documentView!.bounds.height)
            }
            report("restore")
            precondition(model.readingPositions[output.path] == "q2" && reader.documentVisibleRect.minY > 100)
            if name != "长会话" {
                let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name + ".png"))
            }
            if name == "浅色" {
                // Deliver local events only to the offscreen view, never to the system event stream.
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: 14, y: 300),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                    if type == .leftMouseDown { host.mouseDown(with: event) } else { host.mouseUp(with: event) }
                }
                settle()
                report("press")
                precondition(model.readingPositions[output.path] == "q6")
            }
            for key in ["file", "q0", name == "长会话" ? "a5000" : "a5"] {
                model.jump = key
                settle()
                report(key)
                precondition(model.readingPositions[output.path] == key)
                if key == "q0" { precondition(reader.documentVisibleRect.minY < 100) }
                if key == "file" { precondition(reader.documentVisibleRect.maxY >= reader.documentView!.bounds.height - 2) }
            }
            reader.contentView.scroll(to: .zero)
            reader.reflectScrolledClipView(reader.contentView)
            settle()
            report("manual")
            precondition(model.readingPositions[output.path] == "q0")
            window.contentView = nil
        }
    }
}

func copyText(_ text: String) { fatalError() }

extension AgentKind { var isDoubaoTask: Bool { self == .doubao || self == .doubaoWork } }
