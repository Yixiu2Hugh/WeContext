#if DEBUG
import SwiftUI
import SyncCore

/// A fixture session filed the way the importer files a real one, so the archive passes the
/// ownership check the reader and the cleanup make. `origin` is the client's own session id,
/// made up for the fixture; the session's id is the device, the source and its hash; the
/// folder is the start of the key hashed from the device, the source and that origin.
enum FixtureArchive {
    static func sessionID(device: String, agent: AgentKind, origin: String) -> String {
        FixtureArchiveIdentity.sessionID(device: device, agent: agent, clientSessionID: origin)
    }
    static func folderName(device: String, agent: AgentKind, origin: String) -> String {
        FixtureArchiveIdentity.folderName(device: device, agent: agent, clientSessionID: origin)
    }
}

@MainActor func renderFixtures() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    NSApp.applicationIconImage = NSImage(contentsOfFile: "Resources/icon.png")
    let manager = FileManager.default
    let home = manager.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
    precondition(home.lastPathComponent == "preview-home" && home.deletingLastPathComponent().lastPathComponent == ".scratch")
    let root = home.appendingPathComponent(UUID().uuidString)
    let layout = LibraryLayout(root: root)
    precondition(layout.localStateDirectory.path.hasPrefix(home.path + "/"))
    defer {
        try? manager.removeItem(at: root)
        try? manager.removeItem(at: layout.localStateDirectory)
    }
    func put(_ value: [String:Any], _ url: URL) throws -> String {
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject:value)
        try data.write(to:url)
        return SHA256Hex.hash(data:data)
    }
    NSApp.applicationIconImage = NSImage(contentsOfFile: CommandLine.arguments[2])
    let titles = ["本周销售跟进计划", "整理产品评审的关键结论与待办事项", "客户回访提纲", "同步任务异常排查", "销售周报", "新用户引导文案", "季度复盘", "门店运营数据对比", "版本发布清单"]
    let previews = ["先联系已确认预算的两家客户，再核对试用即将到期的客户。", "把今天讨论的三项改动按负责人分组。", "整理试用期反馈，补充续约意向。", "分析日志里的重复写入问题。", "按区域汇总销售线索和转化率。", "精简首次使用时的提示。", "汇总各组目标和完成情况。", "对比两家门店的客流变化。", "核对安装流程和升级说明。"]
    let model = AppModel()
    model.device.name = "MacBook Air"
    model.name = model.device.name
    for i in titles.indices {
        let agent: AgentKind = [AgentKind.doubaoWork, .codex, .workbuddy, .doubao][i % 4]
        let device = i % 3 == 2 ? "demo-studio" : model.device.id
        let name = i % 3 == 2 ? "Mac Studio" : model.device.name
        let date = Calendar.current.startOfDay(for: Date()).addingTimeInterval(Double(36000 - i * 1820 - (i / 3) * 86400))
        let stamp = Int(date.timeIntervalSince1970 * 1000)
        let answer = """
        ## 本周优先跟进 3 家客户
        先联系**已确认预算**的两家客户，再核对试用即将到期的客户。上周的跟进表里有一条重复记录，已按企业去重。

        | 客户 | 阶段 | 下次跟进 |
        | --- | --- | --- |
        | 松林科技 | 方案确认 | 周一上午 |
        | 青谷零售 | 报价沟通 | 周一下午 |
        | 北岸商贸 | 试用到期 | 周二上午 |

        ### 跟进清单
        - [x] 合并重复的企业记录
        - [ ] 和销售负责人确认下次沟通时间
        """
        _ = try put(["id":device,"name":name,"firstSeenAt":1000,"lastWriteAt":2000,"appVersion":"1.0.\(i)"], layout.deviceRecordFile(deviceID:device))
        let origin = "fixture-session-" + String(i)
        let sessionID = FixtureArchive.sessionID(device: device, agent: agent, origin: origin)
        let folder = layout.sessionDirectory(deviceID:device,deviceName:name,agent:agent,folderName: FixtureArchive.folderName(device: device, agent: agent, origin: origin))
        let version = folder.appendingPathComponent("versions/00000001")
        let hidden = "<system-reminder data-role=\"system\">HiddenFixture</system-reminder>"
        let query = "帮我复盘上周的销售跟进。哪些客户需要优先联系？把结果整理成表格。"
        let messages = [["id":"sys","role":"user","text":hidden,"attachments":[]],["id":"user","role":"user","sentAt":agent.isDoubaoTask ? stamp : stamp-90000,"text":query,"attachments":[]],["id":"final","role":"assistant","text":answer,"sentAt":stamp,"attachments":[]]] as [[String:Any]]
        let body = try put(["id":sessionID,"source":agent.rawValue,"originSessionID":origin,"title":titles[i],
            "messages":messages,"order":["sys","user","final"],"markers":[:],"toolCalls":[],"fileChanges":[],
            "issues":[],"redactionCount":0,"isOriginDeleted":false,"completeness":"complete"], version.appendingPathComponent("events/session.json"))
        var hashes = ["events/session.json":body]
        for name in ["conversation.md","HANDOFF.md"] {
            let data = Data(hidden.utf8)
            try data.write(to:version.appendingPathComponent(name))
            hashes[name] = SHA256Hex.hash(data:data)
        }
        let digest = try put(["schema":1,"sessionID":sessionID,"originSessionID":origin,"deviceID":device,"source":agent.rawValue,"title":titles[i],
            "preview":previews[i],"lastMessageAt":stamp,"project":"销售运营","version":1,"messageCount":3,"files":hashes],version.appendingPathComponent("manifest.json"))
        _ = try put(["version":1,"digest":digest,"title":titles[i]],folder.appendingPathComponent("current.json"))
    }
    let reader = ArchiveReader(layout: layout)
    model.devices = reader.devices()
    model.summaries = reader.summaries()
    if CommandLine.arguments.contains("--selection-check") {
        let rows = model.summaries
        let slow = rows[0], last = rows[2]
        func spin(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func finish() {
            let end = Date().addingTimeInterval(2)
            while model.opening && Date() < end { spin(0.005) }
            precondition(!model.opening)
        }
        model.select(slow)
        precondition(!model.opening)
        model.root = root
        model.choosing = false
        model.testRead = { if $0.id == slow.id { Thread.sleep(forTimeInterval: 0.45) } }
        model.select(slow)
        spin(0.04)
        let start = Date()
        for i in 0..<100 { model.select(rows[1 + i % 7]) }
        model.select(last)
        model.testPublish(rows.reversed())
        finish()
        print("latest ms", -start.timeIntervalSinceNow * 1000)
        spin(0.5)
        precondition(model.selected?.id == last.id && model.loaded?.session.title == last.title)
        model.readTimeout = 0.08
        model.select(slow)
        finish()
        precondition(model.loaded == nil)
        model.testPublish(rows)
        precondition(!model.opening)
        model.select(slow)
        model.select(nil)
        model.root = home
        spin(0.5)
        precondition(!model.opening && model.loaded == nil && model.selected == nil)
        model.root = root
        model.readTimeout = 20
        let moved = root.appendingPathComponent("missing")
        try manager.moveItem(at: last.folder, to: moved)
        model.select(last, download: true)
        finish()
        precondition(model.loaded == nil)
        try manager.moveItem(at: moved, to: last.folder)
        model.select(last, download: true)
        finish()
        precondition(model.loaded?.session.title == last.title)
        print("selection PASS")
        return
    }
    let sourceCheck = CommandLine.arguments.contains("--source-check")
    if sourceCheck {
        let rows = model.summaries
        let key = "demo-studio" + AgentKind.workbuddy.rawValue
        model.changeFilter(key)
        model.testPublish([])
        precondition(model.filter == key && model.archivedAgents(on: "demo-studio").isEmpty)
        model.testPublish(rows)
        model.reconcileSource()
        precondition(model.filter == key && model.archivedAgents(on: "demo-studio") == [.workbuddy, .codex, .doubaoWork])
        model.keyword = "无匹配"
        model.days = 1
        model.project = "无匹配"
        precondition(model.filtered.isEmpty && model.archivedAgents(on: model.device.id).count == 4)
        model.testPublish(rows.filter { $0.deviceID != "demo-studio" })
        precondition(model.filter == key)
        model.reconcileSource()
        precondition(model.filter == "demo-studio")
        model.keyword = ""
        model.days = 0
        model.project = ""
        model.changeFilter("")
        model.testPublish(rows)
        model.estimate(root)
        let deadline = Date().addingTimeInterval(10)
        while model.preview == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        precondition(model.preview != nil)
        print("source checks PASS")
    }
    model.selected = model.summaries.first!
    model.loaded = try reader.load(sessionFolder: model.selected!.folder)
    model.showReport(CloudSync().check(root: root, deviceID: model.device.id, requestDownloads: false, cancelled: { false }))
    model.root = root
    model.indexed = true
    model.settings.historyRange = .week
    model.choices = .workbuddy
    model.progress = ImportProgress(phase: .importing, completedSessions: 28, totalSessions: 72)
    let output = URL(fileURLWithPath: CommandLine.arguments.last!)
    let continuationCheck = CommandLine.arguments.contains("--continue-check")
    for name in continuationCheck ? ["Continue","DarkContinue"] : sourceCheck ? ["Library","Dark","Empty","ZeroWelcome","DarkOneWelcome","WideWelcome","DarkSmallWelcome"] : ["Library","Dark","Diagnostics","DarkDiagnostics","Narrow","Collapsed","Search","Empty","Welcome","Settings","Continue","DarkSettings","DarkContinue","DarkWelcome"] {
        let dark = name.hasPrefix("Dark")
        model.appearance = dark ? .dark : .light
        model.appearance.apply()
        let small = name != "Library" && name != "Dark"
        let size = CGSize(width: name == "DarkSmallWelcome" ? 480 : small ? 1000 : 1240, height: small ? 650 : 800)
        model.choosing = name.hasSuffix("Welcome")
        model.root = model.choosing ? nil : URL(fileURLWithPath: "/Users/Demo/资料库/AI 对话")
        model.choices = dark && name.hasSuffix("Continue") ? .codex : .workbuddy
        let outcome: Client.Outcome = dark ? .uncertain("Codex 已打开，无法核实新建和预填") : .empty("未确认独立新建输入区")
        model.targetStatus = name.hasSuffix("Continue") ? outcome.message(model.target, copy: { true }) : ""
        model.busy = ["Library","Dark","Search"].contains(name)
        model.progress = model.busy ? ImportProgress(phase: .importing, completedSessions: 28, totalSessions: 72) : ImportProgress()
        model.sidebarHidden = name == "Collapsed"
        model.keyword = name == "Search" ? "销售" : name == "Empty" ? "未命中" : ""
        if sourceCheck {
            model.candidate = URL(fileURLWithPath: "/Users/Demo/资料库/AI 对话")
            let numbers = name == "ZeroWelcome" ? [0,0,0,0] : name == "DarkOneWelcome" ? [3,0,0,0] : [123456,12345,55555,999999]
            model.preview?.perAgent = Dictionary(uniqueKeysWithValues: zip(AgentKind.allCases, numbers))
            model.preview?.candidateSessions = numbers.reduce(0,+)
            model.preview?.estimatedBytes = numbers[0] == 3 ? 54000 : 123456789
            if name == "Empty", let row = model.summaries.first(where: { $0.agent == .workbuddy && $0.deviceID == model.device.id }) {
                model.summaries += Array(repeating: row, count: 123455)
            }
        }
        let content = ZStack {
            RootView()
            if name.hasSuffix("Diagnostics") {
                ArchivePanel().clipShape(RoundedRectangle(cornerRadius: 10)).shadow(radius: 12)
                    .padding(.leading, 26).padding(.bottom, 56)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            if name.hasSuffix("Settings") {
                Color.black.opacity(0.25)
                Group {
                    PreferencesView()
                }.clipShape(RoundedRectangle(cornerRadius: 10)).shadow(radius: 12)
            }
        }.frame(width: size.width,height: size.height).environmentObject(model)
            .environment(\.locale, Locale(identifier: "zh_CN"))
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: CGRect(origin:.zero,size:size), styleMask:.borderless, backing:.buffered, defer:false)
        window.contentView = host
        host.frame.size = size
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in:host.bounds, to:bitmap)
        try bitmap.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent(name + ".png"))
        window.contentView = nil
    }
}
#endif
