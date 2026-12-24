import SwiftUI
@testable import SyncCore

// Drives the real Transcript in an offscreen NSHostingView with synthetic data only.
// Everything is local to this process: no window is shown, no system event is posted,
// the clipboard is never read or written, and no real archive is opened.
#if !NAV_APP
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

func copyText(_ text: String) { fatalError("the navigation check never copies") }


#endif

/// Stands where the detail view does in the app: reads the model and rebuilds the transcript
/// with its reading state, as a jump or keyword change reaches it on screen. Compiled for
/// both the stub model here and the app's own model under NAV_APP.
struct NavReader: View {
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

enum NavFixture {
    static let table = """
    | 门店 | 区域 | 本周线索 | 上周线索 | 首次联系 | 未成交原因 | 负责人 | 下次回访 | 备注 |
    | --- | --- | --- | --- | --- | --- | --- | --- | --- |
    | 江南店 | 华东 | 128 | 110 | 周一 | 价格待批 | 周敏 | 下周一 | 客流稳定，店长希望增加区域汇总 |
    | 湖畔店 | 华东 | 76 | 91 | 周二 | 试用未开通 | 李承 | 下周二 | 新店，陈列尚未到位 |
    | 北岸商贸 | 华北 | 203 | 187 | 周三 | 预算未确认 | 吴笛 | 下周三 | 需要补一份门店回访提纲 |
    | 松林科技 | 华南 | 64 | 72 | 周四 | 决策人出差 | 郑楠 | 下周四 | 先确认门店分配线索的口径 |
    | 青谷零售 | 华南 | 158 | 149 | 周五 | 合同条款 | 何露 | 下周五 | 对比两家门店的客流变化 |
    """

    static func session(turns: Int, heavy: Bool) -> ArchivedSession {
        var order = [String]()
        var messages = [Message]()
        var tools = [ToolCall]()
        var files = [FileChange]()
        let questions = [
            "本周优先跟进哪些客户？",
            "试点选哪两家门店比较合适？",
            "帮我整理一份门店回访提纲",
            "周会上要看哪些指标？",
            "对比两家门店的客流变化并给出表格",
        ]
        let answers = [
            "先联系已确认预算的松林科技和青谷零售，再回访下周试用到期的北岸商贸。",
            "建议选客流稳定的江南店和近期新开的湖畔店，便于对比不同阶段的使用情况。",
            "先问店长上周收到了多少条线索，再核对首次联系时间。最后请店长挑一条未成交记录，说明跟进中遇到的困难。",
            "先看当日联系率，再看预约到店率。两家门店分别列出本周和上周的数据。\n\n" + table,
            String(repeating: table + "\n\n", count: 4),
        ]
        for turn in 0..<turns {
            let question = "q\(turn)", note = "n\(turn)", answer = "a\(turn)", call = "t\(turn)", edit = "f\(turn)"
            let base = 1_700_000_000.0 + Double(turn) * 600
            let stamp = Date(timeIntervalSince1970: base)
            messages.append(Message(id: question, role: .user, sentAt: stamp, text: questions[turn % questions.count] + " 第 \(turn + 1) 轮"))
            messages.append(Message(id: note, role: .assistant, sentAt: stamp, text: "过程更新 \(turn + 1)", phase: "commentary"))
            if heavy {
                tools.append(ToolCall(id: call, callID: call, name: "Bash",
                                      arguments: "{\"command\":\"ledger --store \(turn) --week current\"}",
                                      output: String(repeating: "已核对第 \(turn) 轮的门店记录，未发现重复。\n", count: turn == 704 ? 30000 : 3),
                                      status: .success, startedAt: stamp, completedAt: stamp.addingTimeInterval(1.2)))
                files.append(FileChange(id: edit, path: "docs/门店/第\(turn)轮回访.md", kind: "修改",
                                        diff: "@@ -1,1 +1,2 @@\n-第 \(turn) 轮\n+第 \(turn) 轮（已复核）", changedAt: stamp))
            }
            messages.append(Message(id: answer, role: .assistant, sentAt: stamp.addingTimeInterval(30), text: heavy && turn == 600 ? String(repeating: table + "\n\n", count: 36) : answers[turn % answers.count]))
            order += [question, note, answer] + (heavy ? [call, edit] : [])
        }
        if heavy && turns > 704 {
            for index in 0..<48 {
                let key = "extra-\(index)"
                tools.append(ToolCall(id: key, callID: key, name: "Bash", arguments: "ledger",
                                      output: "done", status: .success, startedAt: nil, completedAt: nil))
                order.insert(key, at: order.firstIndex(of: "f704")!)
            }
        }
        var session = ArchivedSession(
            id: "nav-fixture", source: CommandLine.arguments.last == "workbuddy" ? .workbuddy : .codex, originSessionID: "nav-fixture", title: "合成导航测试",
            messages: messages, toolCalls: tools, fileChanges: files,
            issues: [], redactionCount: 0, completeness: .complete, isOriginDeleted: false)
        session.order = order
        return TranscriptVisibility.filtered(session)
    }
}

@MainActor final class Harness {
    let host: NSHostingView<AnyView>
    let window: NSWindow
    let model: AppModel
    let size: CGSize
    private var cachedReader: NSScrollView?
    var reader: NSScrollView {
        if let cachedReader, cachedReader.window === window { return cachedReader }
        var found: NSScrollView?
        func hunt(_ view: NSView) {
            if let scroll = view as? NSScrollView { found = found ?? scroll; return }
            view.subviews.forEach(hunt)
        }
        hunt(host)
        precondition(found != nil, "Transcript did not build a NSScrollView")
        cachedReader = found
        return found!
    }

    init(size: CGSize, dark: Bool = false) {
        #if NAV_APP
        model = AppModel(appearanceDefaults: UserDefaults(suiteName: "NavCheck." + UUID().uuidString)!)
        #else
        model = AppModel()
        #endif
        self.size = size
        host = NSHostingView(rootView: AnyView(EmptyView()))
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
    }
    static let directory = URL(fileURLWithPath: "/nonexistent/versions/demo")
    static let folder = "/nonexistent"

    func mount(_ turns: Int, heavy: Bool, restore: String?, version: Int = 1) {
        cachedReader = nil
        let session = NavFixture.session(turns: turns, heavy: heavy)
        let loaded = LoadedSession(session: session, directory: Harness.directory, version: version, fallback: false)
        if let restore { model.readingPositions[Harness.folder] = restore }
        host.rootView = AnyView(NavReader(loaded: loaded, model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.colorScheme, window.appearance?.name == .darkAqua ? .dark : .light))
        layout()
    }

    func layout() { host.layoutSubtreeIfNeeded() }

    func spin(_ seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.004)) }
        host.layoutSubtreeIfNeeded()
    }

    func waitFor(_ label: String, timeout: Double = 6, _ condition: () -> Bool) -> Double {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            host.layoutSubtreeIfNeeded()
            if condition() { return Date().timeIntervalSince(start) }
        }
        print("TIMEOUT waiting for \(label)")
        return Date().timeIntervalSince(start)
    }

    var visibleTop: CGFloat { reader.documentVisibleRect.minY }
    var documentHeight: CGFloat { reader.documentView?.bounds.height ?? 0 }
    var viewportHeight: CGFloat { reader.documentVisibleRect.height }
    var atBottom: Bool { reader.documentVisibleRect.maxY >= documentHeight - 2 }
}

@main enum NavCheck {
    static var frames = [String: CGRect]()
    static var hovered: Int?
    static var failures = 0
    static var directoryHits = 0

    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let harness = Harness(size: CGSize(width: 720, height: 600))
        precondition(ReadingBlock.parse(NavFixture.table).contains {
            if case .table(let rows) = $0 { return rows.count == 6 }
            return false
        })
        let source = String(repeating: "中👩‍💻", count: 30000) + NavFixture.table
        var joined = "", cursor = source.startIndex
        while cursor < source.endIndex {
            let next = ReaderPages<Text>.end(source, from: cursor)
            precondition(next > cursor)
            joined += source[cursor..<next]
            cursor = next
        }
        precondition(joined == source)
        harness.mount(1200, heavy: true, restore: "q150")
        func expect(_ passed: Bool, _ label: String) {
            if !passed { failures += 1; print("FAIL", label) }
        }
        func arrived(_ id: String) -> Bool {
            guard let frame = frames[id] else { return false }
            return abs(frame.minY) <= 1 || (harness.atBottom && frame.minY >= -1 && frame.minY < 600)
        }
        var samples = [Double]()
        func verify(_ id: String, action: () -> Void) {
            let start = ProcessInfo.processInfo.systemUptime
            var last = start, worst = 0.0
            action()
            var hits = 0
            repeat {
                harness.spin(0.005)
                let now = ProcessInfo.processInfo.systemUptime
                worst = max(worst, now - last)
                last = now
                hits = arrived(id) ? hits + 1 : 0
            } while hits < 2 && last - start < 2
            samples.append(last - start)
            harness.spin(0.25)
            print(id, "ms", Int(1000 * (last - start)), "worstTick", Int(worst * 1000),
                  "y", frames[id]?.minY ?? -9999, "bottom", harness.atBottom)
            expect(hits == 2 && arrived(id) && harness.model.readingPositions[Harness.folder] == id, id)
            if !arrived(id) { print("miss", id, harness.visibleTop, frames.mapValues { $0.minY }) }
            expect(worst < 0.5, "stall \(id)")
        }
        verify("q150") {}
        var point = NSPoint(x: 18, y: 504)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: harness.window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        func findRail(_ view: NSView) -> OutlineHover.Rail? {
            if let rail = view as? OutlineHover.Rail { return rail }
            return view.subviews.compactMap(findRail).first
        }
        let rail = findRail(harness.host)!
        rail.mouseMoved(with: event(.mouseMoved))
        harness.spin(0.05)
        print("hover", hovered as Any)
        expect(hovered == 134, "hover")
        verify("q134") {
            harness.host.mouseDown(with: event(.leftMouseDown))
            harness.host.mouseUp(with: event(.leftMouseUp))
        }
        for key in ["q1199", "q0", "a600", "q1199", "q1", "a1198", "q1199", "q2"] {
            verify(key) { harness.model.jump = key }
        }
        for key in ["q1199", "q0", "q1199", "q0", "q1199", "q0"] {
            harness.model.jump = key
            harness.spin(0.06)
        }
        verify("q604") { harness.model.jump = "q604" }
        let resizeStart = ProcessInfo.processInfo.systemUptime
        harness.window.setContentSize(CGSize(width: 470, height: 600))
        for _ in 0..<10 { harness.spin(0.06) }
        print("resize ms", Int((ProcessInfo.processInfo.systemUptime - resizeStart)*1000))
        let reader = harness.reader
        print("resize", reader.bounds.width, frames["q604"]?.minY as Any)
        expect(reader.window === harness.window && abs(reader.bounds.width - 470) <= 1 && arrived("q604"), "resize")
        func clickBar(_ x: CGFloat) {
            point = NSPoint(x: x, y: 581)
            harness.host.mouseDown(with: event(.leftMouseDown))
            harness.host.mouseUp(with: event(.leftMouseUp))
            harness.spin(0.04)
        }
        func checkDirectory() {
            for x: CGFloat in [18, 30, 68] {
                let before = directoryHits
                clickBar(x)
                expect(directoryHits == before + 1, "directory icon/gap/count at x=\(x)")
            }
        }
        checkDirectory()
        func checkLast(_ width: CGFloat) {
            for distance: CGFloat in [81, 70, 35] {
                harness.model.jump = nil
                harness.spin(0.04)
                verify("q0") { harness.model.jump = "q0" }
                verify("q1199") { clickBar(width - distance) }
            }
        }
        verify("q1199") { clickBar(430) }
        harness.model.keyword = "ledger" 
        verify("t704") { harness.model.jump = "t704" }
        print("tool height", frames["t704"]?.height as Any)
        expect((frames["t704"]?.height ?? 0) > 100, "tool expanded")
        harness.model.jump = "q1199"
        harness.mount(1200, heavy: true, restore: nil, version: 2)
        harness.host.rootView = AnyView(EmptyView())
        harness.layout()
        harness.spin(0.01)
        frames.removeAll()
        harness.mount(1200, heavy: true, restore: nil, version: 3)
        verify("q0") { harness.model.jump = "q0" }
        verify("q1199") { harness.model.jump = "q1199" }
        let times = samples.sorted()
        for percentile in [50, 95, 100] {
            print("p", percentile, "ms", Int(times[(times.count * percentile + 99) / 100 - 1] * 1000))
        }
        let probe = OutlineAligner()
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        probe.scroll = scroll
        probe.indices = ["first": 0, "middle": 1, "last": 2]
        let location = ReadingLocation(turn: 1, frame: CGRect(x: 0, y: -30, width: 280, height: 400))
        probe.report(["first": location])
        expect(probe.visibleEdge("middle", before: true) != nil, "departure before target")
        expect(probe.visibleEdge("middle", before: false) == nil, "same side cannot recover")
        probe.report(["last": location])
        expect(probe.visibleEdge("first", before: true) == nil, "reverse jump cannot arm recovery")
        expect(probe.visibleEdge("middle", before: false)?.position == -30, "crossing uses measured edge")
        scroll.contentView.setBoundsOrigin(CGPoint(x: 0, y: 20))
        expect(probe.visibleEdge("middle", before: false) == nil, "reject stale bounds")
        probe.report(["last": location, "middle": location])
        expect(probe.visibleEdge("middle", before: false) == nil, "built target uses normal alignment")
        probe.pinned = "middle"
        probe.userScrolled(to: 20, duringJump: true)
        expect(probe.pinned == nil && !probe.correcting && probe.target == nil, "gesture releases pin")
        print("navigation guard checks complete")
        for width: CGFloat in [470, 780, 1080] {
            harness.window.setContentSize(CGSize(width: width, height: 600))
            harness.spin(0.7)
            let host = harness.host
            let rail = findRail(host)!
            let x = rail.convert(rail.bounds, to: host).minX
            print("rail origin", width, x, "body", frames["q1199"] as Any)
            expect(abs(x) < 0.5 && !harness.window.isVisible, "rail at viewport edge")
            let layout = OutlineLayout(width: width)
            let expectedX: CGFloat = width == 470 ? 40 : width == 780 ? 86 : 160
            let expectedWidth: CGFloat = width == 470 ? 416 : width == 780 ? 670 : 760
            let body = frames["q1199"] ?? .zero
            print("layout", width, "line", layout.lineX, "hit", rail.bounds.width, "body", body)
            expect(layout.lineX == (width == 470 ? 7 : 16), "line origin")
            expect(abs(body.minX - expectedX) <= 1 && abs(body.width - expectedWidth) <= 1, "reader column")
            let longest = QuestionOutline.lineWidth(index: 0, hovering: 0, active: false)
            expect(rail.bounds.width >= layout.lineX + longest && rail.bounds.width < body.minX, "hover clearance")
            print("checking icon, gap and text at width", width)
            checkDirectory()
            checkLast(width)
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            try! bitmap.representation(using: .png, properties: [:])!.write(
                to: output.appendingPathComponent("reader-\(Int(width)).png"))
            let first = rail.convert(NSPoint(x: 18, y: 7), to: nil)
            point = first
            rail.mouseMoved(with: event(.mouseMoved))
            harness.spin(0.08)
            expect(hovered != nil, "first rail hover")
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(
                to: output.appendingPathComponent("hover-\(Int(width)).png"))
            let target = hovered
            rail.mouseExited(with: event(.mouseMoved))
            harness.spin(0.05)
            expect(hovered == nil, "rail exit")
            if let target {
                harness.model.jump = nil
                harness.spin(0.04)
                point = rail.convert(NSPoint(x: rail.bounds.maxX - 2, y: 7), to: nil)
                verify("q\(target)") {
                    host.mouseDown(with: event(.leftMouseDown))
                    host.mouseUp(with: event(.leftMouseUp))
                }
                verify("q1199") { harness.model.jump = "q1199" }
            }
        }
        harness.window.contentView = nil
        print("failures", failures)
        if failures > 0 { exit(1) }
    }
}

#if !NAV_APP
extension AgentKind { var isDoubaoTask: Bool { self == .doubao || self == .doubaoWork } }
#endif
