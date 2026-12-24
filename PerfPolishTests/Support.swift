import SwiftUI
@testable import SyncCore

/// Row frames injected by the build script into Timeline.swift.
enum PerfFrames { static var values = [String: CGRect](); static var hit: CGRect? = nil }
enum PerfCounters { static var scrollTo = 0; static var clipScroll = 0; static var preference = 0; static var preferenceTime = 0.0; static var generation = 0; static var userTakeover = 0 }

// Shared harness for the final reading-performance round. Every check mounts the
// real Transcript in an offscreen NSHostingView with synthetic sessions only:
// no window is shown, no system event is posted, the clipboard is never touched
// and no real archive, preference or user folder is opened.
final class AppModel: ObservableObject {
    @Published var jump: String?
    @Published var loaded: LoadedSession?
    @Published var opening = false
    var keyword = ""
    var readingPositions = [String:String]()
    var selected: SessionSummary?
    var device = (id: "polish-local", name: "Polish Mac")
    var busy = false
    /// Set when a row asks for a download. The check never reaches iCloud.
    var downloadRequests = 0
    func approve(_ item: AttachmentRef) { fatalError("the polish check never approves attachments") }
    func select(_ row: SessionSummary?, download: Bool = false) { if download { downloadRequests += 1 } }
}

func copyText(_ text: String) { fatalError("the polish check never writes the clipboard") }

extension AgentKind { var isDoubaoTask: Bool { self == .doubao || self == .doubaoWork } }

/// Stands where the detail view does in the app: the one place that reads the stub model
/// and rebuilds the transcript with its reading state, so a jump or a keyword change still
/// reaches the transcript exactly as it does on screen.
struct PolishReader: View {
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

enum PolishFixture {
    static let table = """
    | 门店 | 区域 | 本周线索 | 上周线索 | 首次联系 | 未成交原因 | 负责人 | 下次回访 | 备注 |
    | --- | --- | --- | --- | --- | --- | --- | --- | --- |
    | 江南店 | 华东 | 128 | 110 | 周一 | 价格待批 | 周敏 | 下周一 | 客流稳定，店长希望增加区域汇总 |
    | 湖畔店 | 华东 | 76 | 91 | 周二 | 试用未开通 | 李承 | 下周二 | 新店，陈列尚未到位 |
    | 北岸商贸 | 华北 | 203 | 187 | 周三 | 预算未确认 | 吴笛 | 下周三 | 需要补一份门店回访提纲 |
    | 松林科技 | 华南 | 64 | 72 | 周四 | 决策人出差 | 郑楠 | 下周四 | 先确认门店分配线索的口径 |
    | 青谷零售 | 华南 | 158 | 149 | 周五 | 合同条款 | 何露 | 下周五 | 对比两家门店的客流变化 |
    """

    static func session(turns: Int, agent: AgentKind = .workbuddy, id: String = "polish", heavyOutput: Int = 0) -> ArchivedSession {
        var order = [String]()
        var messages = [Message]()
        var tools = [ToolCall]()
        var files = [FileChange]()
        let questions = [
            "本周优先跟进哪些客户？", "试点选哪两家门店比较合适？", "帮我整理一份门店回访提纲",
            "周会上要看哪些指标？", "对比两家门店的客流变化并给出表格",
        ]
        let answers = [
            "先联系已确认预算的松林科技和青谷零售，再回访下周试用到期的北岸商贸。",
            "建议选客流稳定的江南店和近期新开的湖畔店，便于对比不同阶段的使用情况。",
            "先问店长上周收到了多少条线索，再核对首次联系时间。最后请店长挑一条未成交记录，说明跟进中的困难。",
            "先看当日联系率，再看预约到店率。两家门店分别列出本周和上周的数据。\n\n" + table,
            String(repeating: table + "\n\n", count: 4),
        ]
        for turn in 0..<turns {
            let question = "q\(turn)", note = "n\(turn)", answer = "a\(turn)", call = "t\(turn)", edit = "f\(turn)"
            let stamp = Date(timeIntervalSince1970: 1_700_000_000 + Double(turn) * 600)
            messages.append(Message(id: question, role: .user, sentAt: stamp, text: questions[turn % questions.count] + " 第 \(turn + 1) 轮"))
            messages.append(Message(id: note, role: .assistant, sentAt: stamp, text: "过程更新 \(turn + 1)", phase: "commentary"))
            tools.append(ToolCall(id: call, callID: call, name: "Bash",
                                  arguments: "{\"command\":\"ledger --store \(turn) --week current\"}",
                                  output: String(repeating: "已核对第 \(turn) 轮的门店记录，未发现重复。\n",
                                                 count: heavyOutput > 0 ? heavyOutput : (turn % 5 == 4 ? 3000 : 3)),
                                  status: .success, startedAt: stamp, completedAt: stamp.addingTimeInterval(1.2)))
            files.append(FileChange(id: edit, path: "docs/门店/第\(turn)轮回访.md", kind: "修改",
                                    diff: "@@ -1,1 +1,2 @@\n-第 \(turn) 轮\n+第 \(turn) 轮（已复核）", changedAt: stamp))
            messages.append(Message(id: answer, role: .assistant, sentAt: stamp.addingTimeInterval(30),
                                    text: turn == 600 ? String(repeating: table + "\n\n", count: 36)
                                         : turn % 3 == 2 ? answers[4] : answers[turn % answers.count]))
            order += [question, note, answer, call, edit]
        }
        var session = ArchivedSession(
            id: id, source: agent, originSessionID: id, title: "合成压力测试 \(turns) 轮",
            messages: messages, toolCalls: tools, fileChanges: files,
            issues: [], redactionCount: 0, completeness: .complete, isOriginDeleted: false)
        session.order = order
        return TranscriptVisibility.filtered(session)
    }
}

/// Focused measurement of a single reply's cost: layout time for one row, and
/// the time to jump to the row after it from far away.
enum PolishProbe {
    @MainActor static func measure(_ name: String, text: String, turns: Int = 1200, harness: PolishHarness? = nil) {
        var session = PolishFixture.session(turns: turns)
        // Replace turn 600's answer with the probe text.
        if let index = session.messages.firstIndex(where: { $0.id == "a600" }) {
            session.messages[index].text = text
        }
        let h = harness ?? PolishHarness(size: CGSize(width: 720, height: 600))
        h.mount(session, restore: "q0")
        _ = h.waitFor("probe", timeout: 10) { h.documentHeight > 1000 }
        let pulse = Pulse()
        h.pulse = pulse
        pulse.start()
        let start = ProcessInfo.processInfo.systemUptime
        h.model.jump = "q600"
        var hits = 0
        repeat {
            h.spin(0.005)
            hits = PerfFrames.values["q600"].map { abs($0.minY) <= 1 } == true ? hits + 1 : 0
        } while hits < 2 && ProcessInfo.processInfo.systemUptime - start < 8
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        pulse.stop()
        let s = Pulse.summary(pulse.gaps)
        print(String(format: "probe %@ bytes=%d arrive=%.0fms gap p50=%.0f p95=%.0f max=%.0f",
                     name, text.utf8.count, elapsed * 1000, s.p50 * 1000, s.p95 * 1000, s.max * 1000))
        if harness == nil { h.window.contentView = nil }
    }
}

/// Main-thread heartbeat. The harness pumps the run loop in short slices and
/// records how long each slice was blocked, which is the time the reader could
/// not answer input. No timer thread is involved, so the numbers are exactly
/// the gaps the user would have seen on the main thread.
final class Pulse {
    private var last = 0.0
    private(set) var gaps = [Double]()
    private(set) var running = false

    func start() {
        gaps.removeAll()
        last = ProcessInfo.processInfo.systemUptime
        running = true
    }

    func tick() {
        guard running else { return }
        let now = ProcessInfo.processInfo.systemUptime
        gaps.append(now - last)
        last = now
    }

    func stop() {
        running = false
        gaps.removeAll { $0 < 0.012 }
    }

    /// Percentiles over the stalls only (gaps above the 4 ms probe interval).
    static func summary(_ values: [Double]) -> (p50: Double, p95: Double, max: Double) {
        let sorted = values.filter { $0 >= 0.012 }.sorted()
        guard !sorted.isEmpty else { return (0, 0, 0) }
        func at(_ percentile: Int) -> Double { sorted[min(sorted.count - 1, (sorted.count * percentile + 99) / 100 - 1)] }
        return (at(50), at(95), at(100))
    }
}

@MainActor final class PolishHarness {
    let host: NSHostingView<AnyView>
    let window: NSWindow
    let model = AppModel()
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
        self.size = size
        host = NSHostingView(rootView: AnyView(EmptyView()))
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
    }

    static let folder = "/polish-nonexistent"
    static let directory = URL(fileURLWithPath: "/polish-nonexistent/versions/1")

    func mount(_ session: ArchivedSession, version: Int = 1, restore: String? = nil, width: CGFloat? = nil) {
        mount(LoadedSession(session: session, directory: Self.directory, version: version, fallback: false), restore: restore, width: width)
    }

    /// The key Transcript files a reading position under: the session folder
    /// above `versions/<n>`, derived the same way the reader derives it.
    static func folder(of loaded: LoadedSession) -> String {
        loaded.directory.deletingLastPathComponent().deletingLastPathComponent().path
    }

      /// Mount an already loaded session, so verified file hashes travel with it.
    func mount(_ loaded: LoadedSession, restore: String? = nil, width: CGFloat? = nil) {
        cachedReader = nil
        // Filed under the folder the reader will read it from: the one derived
        // from this session's directory, not a fixed path. With the fixed path
        // every session shared one key, so a session mounted into its own
        // folder restored nothing and inherited the previous session's position.
        model.readingPositions[Self.folder(of: loaded)] = restore
        host.rootView = AnyView(PolishReader(loaded: loaded, model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.colorScheme, window.appearance?.name == .darkAqua ? .dark : .light))
        if let width { window.setContentSize(CGSize(width: width, height: size.height)) }
        layout()
    }

    func unmount() {
        host.rootView = AnyView(EmptyView())
        cachedReader = nil
        layout()
    }

    func layout() { host.layoutSubtreeIfNeeded() }

    var pulse: Pulse?
    func spin(_ seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            host.layoutSubtreeIfNeeded()
            pulse?.tick()
        }
    }

    @discardableResult
    func waitFor(_ label: String, timeout: Double = 8, _ condition: () -> Bool) -> Double {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            host.layoutSubtreeIfNeeded()
            pulse?.tick()
            if condition() { return Date().timeIntervalSince(start) }
        }
        print("TIMEOUT waiting for \(label)")
        return -1
    }

    var visibleTop: CGFloat { reader.documentVisibleRect.minY }
    var documentHeight: CGFloat { reader.documentView?.bounds.height ?? 0 }
    var atBottom: Bool { reader.documentVisibleRect.maxY >= documentHeight - 2 }

    func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, window: NSWindow? = nil) {
        let target = window ?? self.window
        let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                                       context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        switch type {
        case .leftMouseDown: target.contentView?.mouseDown(with: event)
        case .leftMouseUp: target.contentView?.mouseUp(with: event)
        default: break
        }
    }

    func snapshot(_ url: URL) {
        layout()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }

    func rail() -> OutlineHover.Rail? {
        func find(_ view: NSView) -> OutlineHover.Rail? {
            if let rail = view as? OutlineHover.Rail { return rail }
            return view.subviews.compactMap(find).first
        }
        return find(host)
    }
}

extension NSView {
    var descendants: [NSView] { subviews + subviews.flatMap(\.descendants) }
}
