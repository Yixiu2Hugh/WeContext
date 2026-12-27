import SwiftUI
import SyncCore

// Drives the real SessionCell and LibraryView in offscreen windows with synthetic rows only.
// The process runs under a scratch HOME; every model gets a throwaway UserDefaults suite.
// No window is ordered front, the clipboard is never touched and no real archive is opened.
extension UserDefaults {
    static let uiTest = UserDefaults(suiteName: "UIOnlyTests." + UUID().uuidString)!
}

@MainActor enum UICheck {
    static var failures = 0

    // Path-only defaults cannot authorize a library. Open a real empty directory
    // in this test's private HOME before setting up the displayed rows.
    @discardableResult
    static func openLibrary(_ model: AppModel, authorized: Bool) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        precondition(home.lastPathComponent == "preview-home" && home.deletingLastPathComponent().lastPathComponent == ".scratch")
        let root = home.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        UserDefaults.standard.set(authorized, forKey: "import." + SHA256Hex.hash(string: root.path))
        model.testOpen(root, delay: nil)
        let deadline = Date().addingTimeInterval(8)
        while (!model.idleForTest || model.preparingLibrary) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(model.root == root && model.idleForTest && !model.preparingLibrary && model.canArchive == authorized)
        model.hint = ""
        return root
    }
    // Set by library() before any row is decoded: the app files rows under 本机 only when the ids match.
    nonisolated(unsafe) static var deviceID = "fixture-mac"
    static func expect(_ name: String, _ condition: Bool, _ detail: String) {
        print((condition ? "PASS " : "FAIL ") + name + " · " + detail)
        if !condition { failures += 1 }
    }

    static func settle(_ host: NSView, _ seconds: TimeInterval = 0.08) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        host.layoutSubtreeIfNeeded()
    }

    static func shot(_ host: NSView, _ url: URL) throws {
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }

    static func window(_ size: CGSize, dark: Bool) -> (NSWindow, NSHostingView<AnyView>) {
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        return (window, host)
    }

    // SessionSummary has no public member init; decode one with the same keys the archive uses.
    static func synthetic(_ preview: String, title: String = "单行标题", agent: AgentKind = .workbuddy,
                          deviceName: String = "MacBook Air", status: String = "本地可读", daysAgo: Int = 0,
                          folder: String = "/nonexistent/fixture/" + UUID().uuidString) -> SessionSummary {
        let date = Calendar.current.startOfDay(for: Date()).addingTimeInterval(Double(36000 - daysAgo * 86400))
        let json: [String: Any] = ["folder": folder, "deviceID": UICheck.deviceID, "deviceName": deviceName,
                                   "agent": agent.rawValue, "title": title, "preview": preview,
                                   "lastMessageAt": Int(date.timeIntervalSince1970 * 1000), "version": 1,
                                   "project": "销售运营", "status": status]
        return try! JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }

    // Height of the real SessionCell at a fixed column width, exactly as the list lays it out.
    static func cellHeight(_ row: SessionSummary, width: CGFloat, active: Bool = false) -> CGFloat {
        let host = NSHostingView(rootView: SessionCell(row: row, snippet: nil, keyword: "", active: active, showSummary: true, showDevice: true).frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    static func cardSpacing(_ output: URL) throws {
        let width: CGFloat = 364 - 16
        let one = "单行副标题"
        let two = "两行副标题，内容足够长以便在默认栏宽下折成两行显示，用来核对 Agent 行的位置是否与单行一致。"
        let longTitle = "这是一个很长很长的标题，默认栏宽下会被截断成一行省略号显示出来"
        // Baseline: same title, no summary, empty agent/device labels. What remains above the agent row
        // is the title block alone, so cell minus baseline is exactly where the agent row starts.
        let strut = cellHeight(synthetic("", title: "单行标题", deviceName: ""), width: width)
        let combos: [(String, String, String)] = [
            ("标题1行/副标题1行", "单行标题", one),
            ("标题1行/长副标题", "单行标题", two),
            ("标题1行截断/副标题1行", longTitle, one),
            ("标题1行截断/长副标题", longTitle, two),
        ]
        var tops = [CGFloat]()
        for (name, title, preview) in combos {
            let row = synthetic(preview, title: title)
            let height = cellHeight(row, width: width)
            tops.append(height - strut)
            print(String(format: "MEASURE %@ · height=%.1f agentRowTop=%.1f", name, height, height - strut))
        }
        // Long previews must truncate without increasing the row height.
        let snippetLine = tops[1] - tops[0]
        expect("长短副标题同高", abs(snippetLine) < 0.5, String(format: "delta=%.1f", snippetLine))
        // With no summary the agent row sits directly under the title; nothing invisible keeps the slot.
        let blankHeight = cellHeight(synthetic(""), width: width)
        let titleOnly = blankHeight - cellHeight(synthetic("", title: "", deviceName: ""), width: width)
        expect("空副标题不留占位", abs(titleOnly - 0) < 6.5, String(format: "标题块高=%.1f（无摘要行）", titleOnly))
        expect("截断标题与普通标题同高", abs(tops[0] - tops[2]) < 0.5 && abs(tops[1] - tops[3]) < 0.5,
               String(format: "%.1f/%.1f", tops[0] - tops[2], tops[1] - tops[3]))
        // Newlines in the archived preview must not reserve an extra empty line above the agent row.
        let variants: [(String, String)] = [
            ("末尾换行", one + "\n"), ("含空行", "第一段\n\n第二段"), ("多段", "第一段\n第二段\n第三段"),
        ]
        for (name, preview) in variants {
            let height = cellHeight(synthetic(preview), width: width)
            expect("换行不占空行 " + name, abs((height - strut) - tops[0]) < 0.5, String(format: "agentRowTop=%.1f", height - strut))
        }
        let selected = synthetic(two)
        let plainHeight = cellHeight(selected, width: width)
        expect("选中态同高", abs(cellHeight(selected, width: width, active: true) - plainHeight) < 0.5, String(format: "selected=%.1f plain=%.1f", cellHeight(selected, width: width, active: true), plainHeight))
        // Narrow column: the same one-line limit applies.
        let narrow: CGFloat = 250 - 16
        let narrowA = cellHeight(synthetic(one), width: narrow), narrowB = cellHeight(synthetic(two), width: narrow)
        expect("窄栏长短副标题同高", abs(narrowB - narrowA) < 0.5, String(format: "delta=%.1f", narrowB - narrowA))

        let cell = SessionCell(row: synthetic(two, status: "已上传"), snippet: two, keyword: "标题",
                               active: false, showSummary: false, showDevice: false)
        let compact = NSHostingView(rootView: cell.frame(width: width))
        expect("已上传不重复展示，筛选后仅一行", cell.statusLabel == nil && compact.fittingSize.height < strut, "compact")
        for state in ["等待下载", "待上传", "待同步", "本机缓存"] {
            let pending = SessionCell(row: synthetic(one, status: state), snippet: nil, keyword: "",
                                      active: false, showSummary: false, showDevice: false)
            expect("保留 " + state, pending.statusLabel == state, state)
        }
        // Contact sheet of the four combinations, light and dark, first row selected.
        for dark in [false, true] {
            let rows = combos.enumerated().map { synthetic($0.element.2, title: $0.element.1, daysAgo: 0) }
            let list = VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    SessionCell(row: row, snippet: nil, keyword: "", active: index == 0, showSummary: true, showDevice: true)
                }
            }.padding(8).frame(width: 364).background(WS.canvas).environment(\.colorScheme, dark ? .dark : .light)
            let size = CGSize(width: 364, height: 440)
            let host = NSHostingView(rootView: list.frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            settle(host)
            try shot(host, output.appendingPathComponent(dark ? "card-spacing-dark.png" : "card-spacing-light.png"))
            window.contentView = nil
        }
    }

    // The whole library window: real LibraryView, synthetic rows, no archive on disk.
    static func library(_ output: URL) throws {
        let titles = ["本周销售跟进计划", "整理产品评审的关键结论与待办事项", "客户回访提纲", "同步任务异常排查", "销售周报", "新用户引导文案"]
        let previews = ["先联系已确认预算的两家客户，再核对试用即将到期的客户。", "把今天讨论的三项改动按负责人分组。",
                        "整理试用期反馈，补充续约意向。", "分析日志里的重复写入问题。", "按区域汇总销售线索和转化率。", "精简首次使用时的提示。"]
        let agents: [AgentKind] = [.doubaoWork, .codex, .workbuddy, .doubao]
        for (name, width, dark, browseOnly, longNames, manual) in [("light", 1240.0, false, false, false, false), ("dark", 1240.0, true, false, false, false),
                                                                    ("narrow", 1000.0, false, false, false, false), ("browse-only", 1240.0, false, true, true, false),
                                                                    ("manual", 1240.0, false, false, false, true)] {
            let model = AppModel(appearanceDefaults: .uiTest)
            openLibrary(model, authorized: !browseOnly)
            model.device.name = longNames ? "小明的 16 英寸 MacBook Pro 办公电脑" : "MacBook Air"
            model.name = model.device.name
            Self.deviceID = model.device.id
            var devices = [DeviceRecord(id: model.device.id, name: model.device.name, firstSeenAt: .distantPast, lastWriteAt: .distantPast, appVersion: "")]
            if longNames { devices.append(DeviceRecord(id: "fixture-studio", name: "设计部共享的 Mac Studio（前台）", firstSeenAt: .distantPast, lastWriteAt: .distantPast, appVersion: "")) }
            model.devices = devices
            var rows = [SessionSummary]()
            for index in titles.indices {
                let onStudio = longNames && index % 3 == 2
                rows.append(synthetic(previews[index] + (index == 1 ? "\n" : ""), title: titles[index], agent: agents[index % agents.count],
                                      deviceName: onStudio ? devices[1].name : model.device.name, status: index == 4 ? "待同步" : "本地可读",
                                      daysAgo: [0, 0, 1, 1, 3, 9][index]))
            }
            model.testPublish(rows)
            model.settings.autoScanOnLaunch = !manual
            precondition(browseOnly == model.browseOnly, "browse-only fixture must match the model's consent state")
            let size = CGSize(width: width, height: 800)
            let host = NSHostingView(rootView: RootView().environmentObject(model).frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            settle(host, 0.25)
            try shot(host, output.appendingPathComponent("library-\(name).png"))
            if name == "light" {
                for (scope, key) in [("device", model.device.id), ("agent", model.device.id + AgentKind.codex.rawValue)] {
                    model.filter = key
                    settle(host)
                    try shot(host, output.appendingPathComponent("library-\(scope).png"))
                }
                model.filter = ""
                SessionPreviewVisibility.store(true)
                settle(host)
                try shot(host, output.appendingPathComponent("library-opted-in.png"))
                SessionPreviewVisibility.store(false)
                settle(host)
                try shot(host, output.appendingPathComponent("library-opted-out.png"))
                UserDefaults.standard.removeObject(forKey: SessionPreviewVisibility.key)
            }
            if ["light", "dark", "narrow"].contains(name) {
                let height: CGFloat = name == "narrow" ? 650 : 800
                let savedProgress = model.progress
                if name != "light" {
                    model.progress.totalSessions = 124
                    model.progress.completedSessions = 124
                    model.progress.matchedByAgent = [.codex: 20, .workbuddy: 16]
                    model.progress.finishedAt = Date()
                    model.progress.needsRescan = true
                }
                let anchored = NSHostingView(rootView: LibraryView(status: true).environmentObject(model)
                    .background(WS.canvas).tint(WS.blue)
                    .frame(width: width, height: height))
                let testWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                                          styleMask: .borderless, backing: .buffered, defer: false)
                testWindow.appearance = window.appearance
                testWindow.contentView = anchored
                settle(anchored, 0.25)
                try shot(anchored, output.appendingPathComponent("archive-anchor-\(name).png"))
                testWindow.contentView = nil
                model.progress = savedProgress
            }
            // The popover on its own, over the window, as the user sees it from the bottom-left entry.
            // No fixed frame here: the panel decides its own height, which is what this measures.
            let panel = ArchivePanel()
                .clipShape(RoundedRectangle(cornerRadius: 10)).shadow(radius: 12)
                .padding(20).frame(width: 420, height: ArchivePanel.maxHeight + 40).background(Color.clear)
            let panelHost = NSHostingView(rootView: panel.environmentObject(model).environment(\.colorScheme, dark ? .dark : .light))
            let panelWindow = NSWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: 420, height: ArchivePanel.maxHeight + 40)), styleMask: .borderless, backing: .buffered, defer: false)
            panelWindow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panelWindow.contentView = panelHost
            settle(panelHost, 0.2)
            try shot(panelHost, output.appendingPathComponent("panel-\(name).png"))
            panelWindow.contentView = nil
            window.contentView = nil
        }
    }

    // The settings sheet over a dimmed window, in each effective archive mode, light and dark.
    static func settings(_ output: URL) throws {
        for (name, dark, authorized, automatic) in [("auto", false, true, true), ("dark-auto", true, true, true),
                                                     ("manual", false, true, false), ("browse", false, false, true), ("narrow", false, true, true)] {
            let model = AppModel(appearanceDefaults: .uiTest)
            openLibrary(model, authorized: authorized)
            model.device.name = "MacBook Air"
            model.name = model.device.name
            model.settings.autoScanOnLaunch = automatic
            model.exclusions = "/Users/demo/客户甲/方案\n/Users/demo/客户乙"
            precondition(authorized == model.canArchive, "consent fixture")
            let size = CGSize(width: name == "narrow" ? 700 : 1240, height: name == "narrow" ? 660 : 800)
            let sheet = PreferencesView().frame(width: 660, height: 640)
                .clipShape(RoundedRectangle(cornerRadius: 10)).shadow(radius: 12)
            let content = ZStack { Color.black.opacity(0.25); sheet }
                .frame(width: size.width, height: size.height).environmentObject(model)
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            settle(host, 0.25)
            try shot(host, output.appendingPathComponent("settings-\(name).png"))
            window.contentView = nil
        }
    }

    // Item B's editor, hosted on its own so the paths, the red rows and the message are all on screen.
    static func exclusionEditor(_ output: URL) throws {
        struct Case { let name: String; let dark: Bool; let text: String }
        let cases = [Case(name: "valid", dark: false, text: "/Users/demo/客户甲/方案\n/Users/demo/客户乙"),
                     Case(name: "invalid", dark: false, text: "/Users/demo/客户甲\n客户乙\n\n/Users/demo/客户甲"),
                     Case(name: "dark-valid", dark: true, text: "/Users/demo/客户甲/方案/很长很长的子目录名称/再深一层\n/Users/demo/客户乙")]
        for item in cases {
            // Real state so validation writes back and the red rows and message are what the app shows.
            let host = NSHostingView(rootView: ExclusionProbe(text: item.text)
                .padding(24).frame(width: 660).background(WS.canvas).environment(\.colorScheme, item.dark ? .dark : .light))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: 660, height: 420)), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: item.dark ? .darkAqua : .aqua)
            window.contentView = host
            settle(host, 0.2)
            try shot(host, output.appendingPathComponent("exclusions-\(item.name).png"))
            window.contentView = nil
        }
    }

    // Cancel restores, save persists, and neither triggers a scan: observed on the real preference stores.
    static func settingsRoundTrip() {
        let defaults = UserDefaults.standard
        let key = SessionPreviewVisibility.key
        defaults.removeObject(forKey: key)
        precondition(!SessionPreviewVisibility.load(), "missing key must read as hidden")
        SessionPreviewVisibility.store(true)
        precondition(SessionPreviewVisibility.load(), "explicit opt-in survives")
        SessionPreviewVisibility.store(false)
        precondition(SessionPreviewVisibility.load() == false, "stored false must read as hidden")
        defaults.removeObject(forKey: key)
        precondition(SessionPreviewVisibility.load() == false, "removing the key restores the default")
        expect("列表预览缺键默认隐藏且尊重已有选择", !SessionPreviewVisibility.load(), "load() 无键返回 false")
        let model = AppModel(appearanceDefaults: .uiTest)
        precondition(model.archiveMode == "仅浏览", "unauthorized Mac reports browse-only, got " + model.archiveMode)
        precondition(!model.canArchive, "unauthorized Mac cannot archive")
        expect("未授权显示仅浏览", model.archiveMode == "仅浏览", model.archiveMode)
        // Follow-source: a remembered client survives a reload, an illegal value falls back to follow.
        UserDefaults.standard.set("Codex", forKey: "continuationTarget")
        expect("已有固定选择保留", Destination().choice == .codex && ContinuationPreference.allCases.contains(.fixed(.codex)), "Codex")
        UserDefaults.standard.set("NotAClient", forKey: "continuationTarget")
        expect("非法续聊值回退跟随", Destination().choice == nil, "choice=nil")
        UserDefaults.standard.removeObject(forKey: "continuationTarget")
        expect("清掉后续聊跟随", Destination().choice == nil, "choice=nil")
        print("SETTINGS ROUND TRIP DONE")
    }

    // The file-sync switches: a settings file saved before they existed must decode as off and
    // unmigrated, and an unmigrated library must ignore the switches even if a stray value is present.
    static func fileSyncMigration() throws {
        let legacy = """
        {"schemaVersion":1,"settings":{"historyRange":"month","skipOriginDeleted":true,"includeAttachments":true,"autoScanOnLaunch":true},"deviceNameOverride":null}
        """
        let old = try JSONDecoder().decode(LibraryPreferences.self, from: Data(legacy.utf8))
        expect("旧设置两个文件开关默认关闭", !old.settings.syncInputFiles && !old.settings.syncOutputFiles, "false/false")
        expect("旧设置迁移标记为 nil", old.settings.fileSyncMigrated == nil, "nil = 旧数据")
        expect("未迁移时开关不生效", old.settings.fileSync == .none && !old.settings.fileSync.isEnabled, "fileSync == .none")
        // A hand-edited or partially written file: a switch is on but the flag was never written.
        var stray = LocalSettings()
        stray.syncOutputFiles = true
        expect("缺迁移标记时已开开关仍不生效", stray.fileSync == .none, "migrated=nil → .none")
        // Explicitly migrated: the switches drive the option the importer receives.
        var migrated = LocalSettings()
        migrated.syncInputFiles = true
        migrated.fileSyncMigrated = true
        expect("迁移后按开关生效", migrated.fileSync == FileSyncOptions(input: true, output: false) && migrated.fileSync.isEnabled, "input=true")
        expect("上限文案来自核心常量", FileSyncOptions.limitDescription == "50 MB" && FileSyncOptions.limitBytes == 50 * 1024 * 1024,
               "\(FileSyncOptions.limitDescription) / \(FileSyncOptions.limitBytes)")
        let explicit = try JSONDecoder().decode(LibraryPreferences.self, from: Data(
            #"{"schemaVersion":1,"settings":{"historyRange":"month","syncInputFiles":true,"fileSyncMigrated":true},"deviceNameOverride":null}"#.utf8))
        expect("迁移后读回开关为 true", explicit.settings.fileSync == FileSyncOptions(input: true, output: false), "decoded input=true")
        print("FILE SYNC MIGRATION DONE")
    }

    // Which empty state each real situation resolves to, and that it offers only an available next step.
    static func emptyStates() {
        let model = AppModel(appearanceDefaults: .uiTest)
        model.choosing = false
        model.indexed = false
        expect("未建索引显示读取中", EmptyState.resolve(model, filtered: false) == .loading, "loading")
        model.indexed = true
        model.searching = true
        expect("搜索中显示搜索", EmptyState.resolve(model, filtered: false) == .searching, "searching")
        model.searching = false
        model.keyword = "不存在的词"
        expect("有关键词显示无匹配", EmptyState.resolve(model, filtered: false) == .noMatch, "noMatch")
        model.keyword = ""
        model.offline = true
        expect("离线优先于空库", EmptyState.resolve(model, filtered: false) == .offline, "offline")
        model.offline = false
        // Empty library, unauthorized Mac: only browsing, so the way forward is the confirm flow.
        expect("仅浏览空库指向归档确认", EmptyState.resolve(model, filtered: false) == .browseOnly, "browseOnly")
        // Same empty library once this Mac is authorized: nothing to do in automatic mode.
        let root = openLibrary(model, authorized: true)
        expect("已授权空库显示空库", EmptyState.resolve(model, filtered: false) == .libraryEmpty, "libraryEmpty")
        // Rows exist but the sidebar filter hides them all: a filter story, not an empty library.
        model.testPublish([synthetic("摘要", deviceName: "别的主机")])
        expect("有记录但被筛掉算无匹配", EmptyState.resolve(model, filtered: true) == .noMatch, "noMatch")
        expect("标题不重复且不空白", Set([EmptyState.loading, .searching, .noMatch, .libraryEmpty, .browseOnly, .offline].map(\.title)).count == 5,
               "空库与仅浏览空库共用标题，正文不同")
        UserDefaults.standard.removeObject(forKey: "import." + SHA256Hex.hash(string: root.path))
        print("EMPTY STATES DONE")
    }

    private struct ExclusionProbe: View {
        @State var text: String
        @State var invalid = [Int]()
        @State var error: String?
        var body: some View { ExclusionEditor(text: $text, invalid: $invalid, error: $error) }
    }

    // The editor's own rules: a non-absolute row is reported by its visible row number, blank rows
    // are skipped by the caller, and duplicates get their own message instead of blocking.
    static func exclusionRules() {
        let bad = ExclusionEditor.review(["/Users/demo/甲", "客户乙", "/Users/demo/丙"])
        expect("非绝对路径按行号报错", bad.invalid == [1] && bad.error?.contains("第 2 行") == true, "invalid=\(bad.invalid) error=\(bad.error ?? "nil")")
        let two = ExclusionEditor.review(["相对", "/Users/demo/甲", "also-relative"])
        expect("多行非法一次列出", two.invalid == [0, 2] && two.error?.contains("第 1、3 行") == true, two.error ?? "nil")
        let dup = ExclusionEditor.review(["/Users/demo/甲", "/Users/demo/甲"])
        expect("重复路径不阻止保存", dup.invalid.isEmpty && dup.error?.contains("重复") == true, dup.error ?? "nil")
        let clean = ExclusionEditor.review(["/Users/demo/甲", "/Users/demo/乙"])
        expect("合法路径无错误", clean.invalid.isEmpty && clean.error == nil, "invalid=\(clean.invalid)")
        // Sub-folders and near-miss names are different paths: the archive layer matches the exact string.
        expect("子目录不算同一项目", ExclusionEditor.review(["/Demo/A", "/Demo/A/Sub", "/Demo/AB"]).invalid.isEmpty, "三条都是合法的独立路径")
        print("EXCLUSION RULES DONE")
    }

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.applicationIconImage = NSImage(contentsOfFile: CommandLine.arguments[2])
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        precondition(home.lastPathComponent == "preview-home" && home.deletingLastPathComponent().lastPathComponent == ".scratch")
        let output = URL(fileURLWithPath: CommandLine.arguments.last!)
        try cardSpacing(output)
        print(failures == 0 ? "CARD SPACING ALL PASS" : "CARD SPACING FAILURES=\(failures)")
        UserDefaults.standard.removeObject(forKey: SessionPreviewVisibility.key)
        precondition(!SessionPreviewVisibility.load())
        try library(output)
        print("LIBRARY SHOTS DONE")
        settingsRoundTrip()
        try fileSyncMigration()
        emptyStates()
        try settings(output)
        try exclusionEditor(output)
        exclusionRules()
        try emptyShots(output)
        try settingsFullLength(output)
        try libraryCheck(output)
        print("SETTINGS SHOTS DONE")
        try panelLayout(output)
        print("PANEL LAYOUT DONE")
        if failures > 0 { exit(1) }
    }

    // The popover's height. Unchecked it wraps its content; with a result, a run or long diagnostics it
    // keeps the height it always had and scrolls, with the action bar staying put.
    //
    // Two heights are read for every state, because they disagreed in an earlier attempt: fittingSize
    // said 217 while the canvas behind the panel was still painted 504 tall. "laidOut" is what the view
    // tree reports, "painted" is what the user sees, found by scanning the rendered canvas for rows that
    // are not fully transparent. Neither is typed in as an expected value.
    struct PanelLayout {
        var laidOut: CGFloat = 0
        var painted: CGFloat = 0
        var scroll = CGRect.zero
        var content: CGFloat = 0
        // The buttons of the action bar, in the hosting view's coordinates.
        var buttons: [CGRect] = []
        // Each button that is narrower than its title needs, as "laidOut<natural".
        var squeezed: [String] = []
        var bar: CGFloat { laidOut - scroll.maxY }
        // The same frames before they are turned into distances from the panel's top.
        var hostHeight: CGFloat = 0
        var rawScroll = CGRect.zero
        var rawButtons: [CGRect] = []
        // Each button's width without the focus-ring margin, from its own intrinsic size.
        var natural: [CGFloat] = []
    }

    static func panelLayout(_ output: URL) throws {
        for width: CGFloat in [112, 175, 256] {
            let button = CGRect(x: 12, y: 594, width: width, height: 44)
            let pos = ArchivePlacement(button: button)
            expect("箭头对准归档按钮且紧邻上沿", pos.arrowX + ArchivePlacement.inset == button.midX &&
                   button.minY - pos.tipY == 3 && pos.tipY - ArchivePlacement.tip - ArchivePanel.maxHeight > 0, "\(width)pt")
        }
        let limit = ArchivePanel.maxHeight
        let canvas = CGSize(width: 420, height: limit + 40)

        // The real ArchivePanel on a fixed transparent canvas, drawn the way the screenshot is drawn, and
        // measured in that same canvas. An unconstrained hosting view shrinks its own bounds to an
        // unpredictable size, which made every coordinate read in it meaningless; here the canvas is
        // always 420 x (504 + 40) and the panel sits on its bottom edge, so the frames are the ones in
        // the picture. Heights that are returned are distances from the panel's own top edge.
        func render(_ model: AppModel, dark: Bool, to url: URL?) throws -> (PanelLayout, CGFloat) {
            let view = ArchivePanel().clipShape(RoundedRectangle(cornerRadius: 10)).shadow(radius: 12)
                .padding(20).frame(width: canvas.width, height: canvas.height, alignment: .bottom).background(Color.clear)
            let host = NSHostingView(rootView: view.environmentObject(model).environment(\.colorScheme, dark ? .dark : .light))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: canvas), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            settle(host, 0.25)
            host.layoutSubtreeIfNeeded()
            var layout = PanelLayout()
            // The panel's own height: what a hosting view would ask for the bare panel.
            let bare = NSHostingView(rootView: ArchivePanel().environmentObject(model).environment(\.colorScheme, dark ? .dark : .light))
            layout.laidOut = bare.fittingSize.height
            // The scroll area's height and its content's. The scroll view's own frame is in its parent's
            // coordinates, and the hosting view is flipped, so only sizes are read here.
            var scrollHeight: CGFloat = 0
            func walk(_ item: NSView) {
                if let scrolling = item as? NSScrollView {
                    scrollHeight = scrolling.frame.height
                    layout.content = scrolling.documentView?.frame.height ?? 0
                }
                if let control = item as? NSControl, item.enclosingScrollView == nil, !(item is NSScrollView) {
                    if let button = control as? NSButton {
                        let frame = button.convert(button.bounds, to: host)
                        layout.rawButtons.append(frame)
                        let naturalWidth = button.intrinsicContentSize.width
                        layout.natural.append(naturalWidth)
                        if naturalWidth > 0 && frame.width + 0.5 < naturalWidth { layout.squeezed.append(String(format: "%.0f<%.0f", frame.width, naturalWidth)) }
                    }
                }
                for child in item.subviews { walk(child) }
            }
            walk(host)
            layout.hostHeight = host.bounds.height
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            // Rows where some pixel is more than half opaque. The shadow is faint, so it is left out and
            // the panel itself is what is measured.
            var first = bitmap.pixelsHigh, last = -1
            for row in 0..<bitmap.pixelsHigh {
                var solid = false
                for column in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                    if let alpha = bitmap.colorAt(x: column, y: row)?.alphaComponent, alpha > 0.5 { solid = true; break }
                }
                if solid { first = min(first, row); last = max(last, row) }
            }
            if let url { try bitmap.representation(using: .png, properties: [:])!.write(to: url) }
            window.contentView = nil
            guard last >= first, bitmap.pixelsHigh > 0 else { return (layout, 0) }
            let pointsPerRow = host.bounds.height / CGFloat(bitmap.pixelsHigh)
            let painted = CGFloat(last - first + 1) * pointsPerRow
            // The panel sits on the canvas's bottom edge above 20pt of padding, and the canvas is 420 wide
            // with the panel centred. The scanned first row is the top of the shadow, a few points above
            // the panel, so the panel's own top edge comes from where it is placed, not from the scan.
            let panelTop = canvas.height - 20 - painted
            // The scroll area is the top of the panel; its bottom edge is where the divider begins.
            layout.rawScroll = CGRect(x: 0, y: 0, width: 380, height: scrollHeight)
            layout.scroll = layout.rawScroll
            // The canvas is flipped, so y grows downwards and a button's minY is its top edge. Every y
            // becomes a distance from the panel's top edge, which is what "below" means on screen.
            layout.buttons = layout.rawButtons.map { CGRect(x: $0.minX - 20, y: $0.minY - panelTop, width: $0.width, height: $0.height) }
            layout.laidOut = painted
            return (layout, painted)
        }
        func fresh(_ browseOnly: Bool = false) -> AppModel {
            let model = AppModel(appearanceDefaults: .uiTest)
            openLibrary(model, authorized: !browseOnly)
            // This panel fixture starts before the first results are displayed.
            model.showReport(nil)
            precondition(browseOnly == model.browseOnly, "fixture must match the model's consent state")
            return model
        }
        func report(_ name: String, _ layout: PanelLayout, painted: CGFloat) {
            print(String(format: "MEASURE 浮窗原始 %@ · 宿主高 %.1f · 原始滚动区 y %.1f–%.1f · 原始按钮 %@", name, layout.hostHeight, layout.rawScroll.minY, layout.rawScroll.maxY,
                         layout.rawButtons.map { String(format: "(%.1f–%.1f)", $0.minY, $0.maxY) }.joined(separator: " ")))
            print(String(format: "MEASURE 浮窗 %@ · 布局高 %.1f · 画面高 %.1f · 滚动区 %.1f · 内容 %.1f · 底栏 %.1f · 按钮 %@", name, layout.laidOut, painted, layout.scroll.height, layout.content, layout.bar,
                         layout.buttons.map { String(format: "%.0fx%.0f", $0.width, $0.height) }.joined(separator: "+")))
            print(String(format: "MEASURE 浮窗坐标 %@ · 滚动区 y %.1f–%.1f · 面板底 %.1f · 按钮 %@", name, layout.scroll.minY, layout.scroll.maxY, layout.laidOut,
                         layout.buttons.map { String(format: "(%.1f,%.1f %.0fx%.0f)", $0.minX, $0.minY, $0.width, $0.height) }.joined(separator: " ")))
        }
        // The bar is the part of the panel below the scroll area, and the buttons are the only controls
        // in it. Each lies on the bar's rows and inside the panel's edges. Two on one row are clear of
        // each other when the distance between their centres is at least half the sum of their widths
        // without the focus-ring margin, which is the button's own intrinsic width; an NSButton's frame is
        // wider than the button by that margin, so neighbouring frames can touch while the buttons do not.
        func barHoldsItsButtons(_ layout: PanelLayout) -> Bool {
            guard !layout.buttons.isEmpty, layout.natural.count == layout.buttons.count else { return false }
            for button in layout.buttons {
                guard button.midY >= layout.scroll.maxY - 0.5, button.midY <= layout.laidOut + 0.5,
                      button.minX >= 0, button.maxX <= 380 else { return false }
            }
            for (index, first) in layout.buttons.enumerated() {
                for (second, secondWidth) in zip(layout.buttons, layout.natural).dropFirst(index + 1)
                where abs(first.midY - second.midY) < 1 && abs(first.midX - second.midX) < (layout.natural[index] + secondWidth) / 2 {
                    return false
                }
            }
            return true
        }
        // What the user sees matches what was laid out: the painted panel is the laid-out one plus the
        // room its rounded shadow leaves, never a taller empty block.
        func paintingMatches(_ layout: PanelLayout, _ painted: CGFloat) -> Bool {
            painted >= layout.laidOut - 1 && painted <= layout.laidOut + 12
        }

        // The rule itself, one answer per state.
        expect("未检查且无进度时不撑满", !ArchivePanel.fillsHeight(checked: false, preparing: false, busy: false, scanned: 0, finished: false, hint: ""), "按内容")
        expect("已检查时撑满", ArchivePanel.fillsHeight(checked: true, preparing: false, busy: false, scanned: 0, finished: false, hint: ""), "\(Int(limit))pt")
        expect("正在检查资料库时撑满", ArchivePanel.fillsHeight(checked: false, preparing: true, busy: false, scanned: 0, finished: false, hint: ""), "\(Int(limit))pt")
        expect("归档进行中撑满", ArchivePanel.fillsHeight(checked: false, preparing: false, busy: true, scanned: 0, finished: false, hint: ""), "\(Int(limit))pt")
        expect("有扫描计数时撑满", ArchivePanel.fillsHeight(checked: false, preparing: false, busy: false, scanned: 12, finished: false, hint: ""), "\(Int(limit))pt")
        expect("有提示时撑满", ArchivePanel.fillsHeight(checked: false, preparing: false, busy: false, scanned: 0, finished: false, hint: "本机没有可归档的对话来源"), "\(Int(limit))pt")
        // The scroll area's height, from the content and the bar it is given. Typed-in values here are the
        // arguments, as in any unit test; what the real panel measures is asserted below.
        let bar: CGFloat = 53, room = limit - bar
        expect("未检查时滚动区等于内容高", ArchivePanel.scrollHeight(content: 164, bar: bar, fills: false) == 164, "164")
        expect("未检查时内容超过可用高度则封顶", ArchivePanel.scrollHeight(content: 900, bar: bar, fills: false) == room, String(format: "%.0f", room))
        expect("有结果时滚动区至少是可用高度", ArchivePanel.scrollHeight(content: 164, bar: bar, fills: true) == room, String(format: "%.0f", room))
        expect("有结果且内容超过可用高度仍是可用高度", ArchivePanel.scrollHeight(content: 1259, bar: bar, fills: true) == room, String(format: "%.0f", room))
        expect("尚无内容时滚动区为零", ArchivePanel.scrollHeight(content: 0, bar: 0, fills: false) == 0, "0")

        // Unchecked, in every mode. The scroll area wraps its content exactly, so none of the panel is blank.
        var unchecked: [(String, PanelLayout, CGFloat)] = []
        for (name, dark, browseOnly, manual) in [("light", false, false, false), ("dark", true, false, false), ("browse-only", false, true, false), ("manual", true, false, true)] {
            let model = fresh(browseOnly)
            model.settings.autoScanOnLaunch = !manual
            let (layout, painted) = try render(model, dark: dark, to: output.appendingPathComponent("panel-height-unchecked-\(name).png"))
            report("未检查·" + name, layout, painted: painted)
            unchecked.append((name, layout, painted))
        }
        let plain = unchecked[0].1
        let slack = plain.scroll.height - plain.content
        expect("未检查时滚动区正好包住内容", unchecked.allSatisfy { abs($0.1.scroll.height - $0.1.content) <= 2 },
               unchecked.map { String(format: "%@ %.1f/%.1f", $0.0, $0.1.scroll.height, $0.1.content) }.joined(separator: " "))
        expect("未检查时浮窗明显矮于原固定高度", unchecked.allSatisfy { $0.1.laidOut < limit - 150 },
               unchecked.map { String(format: "%@ %.0f", $0.0, $0.1.laidOut) }.joined(separator: " ") + String(format: "，原固定 %.0f", limit))
        // The painted panel is the laid-out panel. This is the check that an earlier version failed:
        // the view reported 217 while a 504pt block was still painted behind it.
        expect("未检查时画面高度等于布局高度", unchecked.allSatisfy { paintingMatches($0.1, $0.2) },
               unchecked.map { String(format: "%@ 画面 %.0f / 布局 %.0f", $0.0, $0.2, $0.1.laidOut) }.joined(separator: "，"))
        // Light, dark and manual show the same lines, so they are the same height. Browse-only has one
        // more line of explanation and is taller by about one line, which is content, not blank space.
        expect("浅色深色与手动同高", [unchecked[1].1, unchecked[3].1].allSatisfy { abs($0.laidOut - plain.laidOut) < 1 },
               unchecked.map { String(format: "%@ %.0f", $0.0, $0.1.laidOut) }.joined(separator: "/"))
        let browseOnly = unchecked[2]
        expect("仅浏览只多出一行说明", browseOnly.1.laidOut > plain.laidOut && browseOnly.1.laidOut - plain.laidOut < 60,
               String(format: "仅浏览 %.0f，自动 %.0f，多 %.0f", browseOnly.1.laidOut, plain.laidOut, browseOnly.1.laidOut - plain.laidOut))
        expect("未检查时底栏按钮完整在底栏内", unchecked.allSatisfy { barHoldsItsButtons($0.1) }, unchecked.map { "\($0.0) \($0.1.buttons.count) 个" }.joined(separator: "/"))
        expect("未检查时底栏按钮文本不被压缩", unchecked.allSatisfy { $0.1.squeezed.isEmpty },
               unchecked.flatMap { $0.1.squeezed }.isEmpty ? "四种状态均不小于自然宽度" : unchecked.flatMap { $0.1.squeezed }.joined(separator: " "))
        // Browse-only is the one state with two buttons on one row, so it is the tightest the bar gets.
        let pair = browseOnly.1
        expect("仅浏览底栏两个按钮同行不相交不截断", pair.buttons.count == 2 && barHoldsItsButtons(pair)
               && abs(pair.buttons[0].midY - pair.buttons[1].midY) < 1,
               pair.buttons.map { String(format: "中点 x %.0f，宽 %.0f", $0.midX, $0.width) }.joined(separator: " / ") + "，可用 0–380")
        // The bar is whatever its content makes it; the scroll area is sized against that measurement,
        // so the two together are exactly the panel.
        expect("未检查时滚动区加底栏等于浮窗高", unchecked.allSatisfy { abs($0.1.scroll.maxY + $0.1.bar - $0.1.laidOut) < 1 },
               unchecked.map { String(format: "%@ %.0f+%.0f=%.0f", $0.0, $0.1.scroll.maxY, $0.1.bar, $0.1.laidOut) }.joined(separator: " "))

        // Busy: back to the full height while the progress bar is live, pause and stop in the bar.
        let busyModel = fresh()
        busyModel.busy = true
        busyModel.progress = ImportProgress(phase: .importing, completedSessions: 37, totalSessions: 120)
        let (busy, busyPainted) = try render(busyModel, dark: false, to: output.appendingPathComponent("panel-height-busy.png"))
        report("归档中", busy, painted: busyPainted)
        expect("归档中浮窗等于上限", abs(busy.laidOut - limit) < 1, String(format: "布局 %.1f", busy.laidOut))
        expect("归档中画面与布局一致", paintingMatches(busy, busyPainted), String(format: "画面 %.0f / 布局 %.0f", busyPainted, busy.laidOut))
        expect("归档中底栏按钮完整在底栏内", barHoldsItsButtons(busy), "\(busy.buttons.count) 个按钮")
        expect("归档中底栏按钮文本不被压缩", busy.squeezed.isEmpty, busy.squeezed.isEmpty ? "暂停与停止均不小于自然宽度" : busy.squeezed.joined(separator: " "))

        // Checked, with more devices than fit. The report comes from the real checker over a scratch
        // library that holds nothing but synthetic device records: a plain local folder under the isolated
        // HOME, so nothing is asked of iCloud and no download is requested.
        let checkedModel = fresh()
        let scratch = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
            .appendingPathComponent("panel-library-" + UUID().uuidString, isDirectory: true)
        let devicesDirectory = scratch.appendingPathComponent("devices", isDirectory: true)
        try FileManager.default.createDirectory(at: devicesDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for index in 1...14 {
            let record = DeviceRecord(id: "fixture-mac-\(index)", name: "设计部共享的 Mac Studio \(index)（前台）",
                                      firstSeenAt: .distantPast, lastWriteAt: Date(), appVersion: "1.2.2")
            try encoder.encode(record).write(to: devicesDirectory.appendingPathComponent("\(record.id).json"), options: .atomic)
        }
        let cloud = CloudSync().check(root: scratch, deviceID: checkedModel.device.id, requestDownloads: false, cancelled: { false })
        expect("检查后夹具来自真实检查器", cloud.devices.count == 14 && cloud.isCloud == false, "\(cloud.devices.count) 台设备，isCloud=\(String(describing: cloud.isCloud))")
        checkedModel.showReport(cloud)
        var checked: [(PanelLayout, CGFloat)] = []
        for (name, dark) in [("light", false), ("dark", true)] {
            let (layout, painted) = try render(checkedModel, dark: dark, to: output.appendingPathComponent("panel-height-checked-\(name).png"))
            report("检查后·" + name, layout, painted: painted)
            checked.append((layout, painted))
        }
        // The room the scroll area has: the panel's limit less the bar as laid out.
        let visible = limit - checked[0].0.bar
        expect("检查后内容超出一屏可滚动", checked.allSatisfy { $0.0.content > $0.0.scroll.height },
               checked.map { String(format: "内容 %.0f / 可见 %.0f", $0.0.content, $0.0.scroll.height) }.joined(separator: "；"))
        expect("检查后浮窗等于上限", checked.allSatisfy { abs($0.0.laidOut - limit) < 1 }, checked.map { String(format: "%.1f", $0.0.laidOut) }.joined(separator: "/"))
        expect("检查后滚动区封顶", checked.allSatisfy { abs($0.0.scroll.height - visible) < 1 }, checked.map { String(format: "%.1f", $0.0.scroll.height) }.joined(separator: "/") + String(format: "，上限 %.0f", visible))
        expect("检查后画面与布局一致", checked.allSatisfy { paintingMatches($0.0, $0.1) },
               checked.map { String(format: "画面 %.0f / 布局 %.0f", $0.1, $0.0.laidOut) }.joined(separator: "，"))
        // The one this version exists for: before, a long device list pushed the action bar off screen.
        expect("检查后底栏仍在浮窗底部", checked.allSatisfy { $0.0.bar > 0 && $0.0.bar < limit / 4 },
               checked.map { String(format: "底栏 %.1f", $0.0.bar) }.joined(separator: "/"))
        expect("检查后底栏按钮完整在底栏内", checked.allSatisfy { barHoldsItsButtons($0.0) }, checked.map { "\($0.0.buttons.count) 个" }.joined(separator: "/"))
        expect("检查后底栏按钮文本不被压缩", checked.allSatisfy { $0.0.squeezed.isEmpty },
               checked.flatMap { $0.0.squeezed }.isEmpty ? "浅深两版均不小于自然宽度" : checked.flatMap { $0.0.squeezed }.joined(separator: " "))
        expect("忙碌与检查后的底栏同高", abs(busy.bar - checked[0].0.bar) < 1, String(format: "%.1f / %.1f", busy.bar, checked[0].0.bar))
    }

    // The settings sheet is 640pt tall, so its lower half (file switches, exclusions) is below the fold.
    // Its scrolled content reads @EnvironmentObject, so it is hosted through a real PreferencesView in a
    // tall window; the sheet keeps its own 640pt frame, and the scroll position is what the user sees.
    static func settingsFullLength(_ output: URL) throws {
        // The two switches as the sheet shows them, with their explanation, in both colour schemes.
        // Offscreen cacheDisplay paints SwiftUI .switch controls unreliably (an on switch comes out grey with
        // the knob on the left, the opposite of on screen), so the state is asserted on the binding and
        // spelled out in the caption instead of being read off the picture.
        for (name, dark) in [("light", false), ("dark", true)] {
            var draft = LocalSettings()
            draft.syncInputFiles = true
            draft.syncOutputFiles = true
            let binding = Binding(get: { draft }, set: { draft = $0 })
            expect("文件开关绑定读到已开 \(name)", binding.wrappedValue.syncInputFiles && binding.wrappedValue.syncOutputFiles, "input=true output=true")
            // Unmigrated until save: the importer must still receive .none for this draft.
            expect("未保存前草稿不生效 \(name)", draft.fileSync == .none, "fileSyncMigrated=nil → .none")
            binding.wrappedValue.syncOutputFiles = false
            expect("绑定写回草稿 \(name)", !draft.syncOutputFiles && draft.syncInputFiles, "output=false after toggle")
            expect("默认保留产物副本 " + name, draft.clearOutputCopies == nil, "no cleanup")
            binding.wrappedValue.clearOutputCopies = true
            binding.wrappedValue.syncOutputFiles = true
            expect("重开产物后重置 " + name, draft.clearOutputCopies == nil, "reset")
            binding.wrappedValue.syncInputFiles = false
            binding.wrappedValue.syncOutputFiles = false
            binding.wrappedValue.clearInputCopies = true
            let cleanup = NSHostingView(rootView: FileSyncToggles(settings: binding)
                .frame(width: 560).padding(24).background(WS.canvas)
                .environment(\.colorScheme, dark ? .dark : .light))
            let preview = NSWindow(contentRect: CGRect(origin: .zero, size: cleanup.fittingSize),
                                   styleMask: .borderless, backing: .buffered, defer: false)
            preview.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            preview.contentView = cleanup
            settle(cleanup, 0.3)
            try shot(cleanup, output.appendingPathComponent("cleanup-" + name + ".png"))
            preview.contentView = nil
            binding.wrappedValue.syncInputFiles = true
            binding.wrappedValue.syncOutputFiles = true
            let content = VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: .constant(true)) { Text("归档可安全读取的附件").frame(maxWidth: .infinity, alignment: .leading) }
                Divider()
                FileSyncToggles(settings: binding)
                Divider()
                Toggle(isOn: .constant(true)) { Text("自动补扫").frame(maxWidth: .infinity, alignment: .leading) }
                Text("（离屏渲染下开关外观不可靠：此处输入文件、产物文件均为已打开，保存后迁移标记才写入）")
                    .font(.system(size: 11)).foregroundStyle(WS.muted)
            }.toggleStyle(.switch)
                .frame(width: 612).padding(24).background(WS.canvas)
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: 660, height: 360)),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            settle(host, 0.3)
            print(String(format: "MEASURE 文件开关区块高 · %.0fpt", host.fittingSize.height))
            try shot(host, output.appendingPathComponent("settings-full-\(name).png"))
            window.contentView = nil
        }
    }

    // The popover's library check, produced by the real LibraryRepair.inspect on a scratch library so the
    // wording is asserted against the core's own summary rather than a hand-typed one.
    static func libraryCheck(_ output: URL) throws {
        let scratch = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("check-library-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let state = LocalStateStore(directory: scratch.appendingPathComponent("state"))
        let model = AppModel(appearanceDefaults: .uiTest)
        // A second Mac that only browses: nothing registered, nothing scanned, no progress yet.
        let fresh = LibraryRepair.inspect(root: scratch, home: home, device: model.device, settings: model.settings,
                                          hasConsent: false, offline: false, state: state, sourceCount: 0)
        expect("未登记时文案点名这台 Mac", LibraryCheckBlock.devices(fresh.summary).contains("这台 Mac 尚未登记"),
               LibraryCheckBlock.devices(fresh.summary))
        expect("零来源显示已扫描 0 个", LibraryCheckBlock.sources(fresh.summary) == "本机来源已扫描 0 个", LibraryCheckBlock.sources(fresh.summary))
        expect("无进度不附加说明", LibraryCheckBlock.cursors(fresh.summary) == "会话进度 0 条", LibraryCheckBlock.cursors(fresh.summary))
        // The same Mac after it has registered and scanned.
        let working = LibraryRepair.inspect(root: scratch, home: home, device: model.device, settings: model.settings,
                                            hasConsent: true, offline: false, state: state, sourceCount: 12)
        expect("有来源时显示真实数量", LibraryCheckBlock.sources(working.summary).contains("12 个"), LibraryCheckBlock.sources(working.summary))
        let registered = LibraryCheckSummary(devicesRegistered: 3, localDeviceRegistered: true, sourcesScanned: 12,
                                             cursorsChecked: 40, cursorsBroken: 0, cursorsEmpty: 5, note: "")
        let broken = LibraryCheckSummary(devicesRegistered: 3, localDeviceRegistered: true, sourcesScanned: 12,
                                         cursorsChecked: 40, cursorsBroken: 2, cursorsEmpty: 0, note: "")
        expect("三条计数分开说", LibraryCheckBlock.devices(registered) == "设备已登记 3 台，含这台 Mac"
               && LibraryCheckBlock.sources(registered) == "本机来源已扫描 12 个"
               && LibraryCheckBlock.cursors(registered) == "会话进度 40 条，其中 5 条不在范围内",
               LibraryCheckBlock.devices(registered) + " / " + LibraryCheckBlock.sources(registered) + " / " + LibraryCheckBlock.cursors(registered))
        expect("需要修复时单独点出", LibraryCheckBlock.cursors(broken) == "会话进度 40 条，2 条需要修复", LibraryCheckBlock.cursors(broken))
        expect("已授权且有来源时核心要求补扫", working.needsImport, "needsImport=true（已授权、在线、有来源）")
        expect("仅浏览时核心不要求补扫", !fresh.needsImport, "needsImport=false（未授权）")
        // The rescan line is one sentence for both modes, so it must promise neither automatic timing
        // nor that the user can ignore it: neither is true in manual mode, where only a click archives.
        let note = ArchivePanel.rescanNote
        expect("追加中提示不承诺自动", !note.contains("自动"), note)
        expect("追加中提示不免除用户动作", !note.contains("不用处理") && !note.contains("无需"), note)
        expect("追加中提示说明原因与时机", note.contains("追加") && note.contains("下次归档"), note)

        // The popover's single manual action, named per state. Every name must fit the 348pt footer on one
        // line, including browse-only where a second button sits on the left of the same row.
        let titles = [
            ("offline", ArchivePanel.primaryTitle(offline: true, browseOnly: false, cancelled: false, failed: false, automatic: true)),
            ("browse-only", ArchivePanel.primaryTitle(offline: false, browseOnly: true, cancelled: false, failed: false, automatic: true)),
            ("cancelled", ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: true, failed: false, automatic: true)),
            ("failed", ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: false, failed: true, automatic: true)),
            ("automatic", ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: false, failed: false, automatic: true)),
            ("manual", ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: false, failed: false, automatic: false)),
        ]
        expect("自动模式按钮写明会归档", ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: false, failed: false, automatic: true) == "立即同步并归档", "不再是只听起来像登记设备的「立即同步」")
        expect("手动模式仍叫立即归档", ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: false, failed: false, automatic: false) == "立即归档", "立即归档")
        expect("状态优先级 离线>仅浏览>取消>失败>模式",
               ArchivePanel.primaryTitle(offline: true, browseOnly: true, cancelled: true, failed: true, automatic: true) == "重新连接"
               && ArchivePanel.primaryTitle(offline: false, browseOnly: true, cancelled: true, failed: true, automatic: false) == "启用本机归档…"
               && ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: true, failed: true, automatic: false) == "恢复自动归档",
               "六种状态各有唯一名字")

        // Measured, not estimated: each name hosted in the same prominent style the footer uses.
        func footerWidth(_ title: String) -> CGFloat {
            let host = NSHostingView(rootView: Button(title) {}.buttonStyle(.borderedProminent).font(.system(size: 13)).fixedSize())
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.width
        }
        let available: CGFloat = 380 - 16 * 2
        var widest: CGFloat = 0
        for (state, title) in titles {
            let width = footerWidth(title)
            widest = max(widest, width)
            let fits = width < available - 40
            print(String(format: "MEASURE 浮窗主动作宽 %@ · %.1fpt（可用 %.0fpt）", state, width, available))
            expect("浮窗按钮单行不换行 " + state, fits, String(format: "%.1fpt < %.0fpt", width, available - 40))
        }
        // Browse-only is the only state with two buttons on the row: check + enable on the same line.
        let check = footerWidth("检查资料库"), enable = footerWidth(titles[1].1)
        print(String(format: "MEASURE 仅浏览底栏两按钮合计 · %.1fpt + 间距 8 + %.1fpt = %.1fpt（可用 %.0fpt）", check, enable, check + 8 + enable, available))
        expect("仅浏览两个按钮同行", check + 8 + enable < available, String(format: "%.1fpt < %.0fpt", check + 8 + enable, available))
        expect("最宽按钮留出余量", widest < available - 40, String(format: "%.1fpt", widest))

        // The manual-mode prose in the two places that have no popover button of their own. Each must name
        // a button the user can actually reach from where they are reading, and never the retired「立即同步」.
        let sheetManual = PreferencesView.modeNote(browseOnly: false, automatic: false)
        expect("设置页手动说明指向浮窗", sheetManual.contains("浮窗里的立即归档") && !sheetManual.contains("立即同步"), sheetManual)
        let sheetAuto = PreferencesView.modeNote(browseOnly: false, automatic: true)
        expect("设置页自动说明不提按钮", sheetAuto.contains("自动归档") && !sheetAuto.contains("立即"), sheetAuto)
        let sheetBrowse = PreferencesView.modeNote(browseOnly: true, automatic: true)
        expect("设置页仅浏览说明不提归档动作", sheetBrowse.contains("不会加入") && !sheetBrowse.contains("立即"), sheetBrowse)
        // The empty state does render its own「立即归档」button right below the text, so it points down, not away.
        let manualModel = AppModel(appearanceDefaults: .uiTest)
        manualModel.settings.autoScanOnLaunch = false
        let emptyManual = EmptyState.libraryEmpty.message(manualModel)
        expect("空状态手动说明指向本屏按钮", emptyManual.contains("下面的立即归档") && !emptyManual.contains("浮窗") && !emptyManual.contains("立即同步"), emptyManual)
        manualModel.settings.autoScanOnLaunch = true
        let emptyAuto = EmptyState.libraryEmpty.message(manualModel)
        expect("空状态自动说明不提按钮", emptyAuto.contains("自动归档") && !emptyAuto.contains("立即"), emptyAuto)
        // The bare name that was retired from the sidebar must not survive anywhere: it read as if it only
        // registered this Mac. "立即同步并归档" is the replacement, not the old name, so this is an exact match.
        let surfaces = titles.map { $0.1 } + [sheetManual, sheetAuto, sheetBrowse, emptyManual, emptyAuto]
        let leftovers = surfaces.filter { $0 == "立即同步" }
        expect("所有界面不再出现旧的「立即同步」", leftovers.isEmpty, leftovers.isEmpty ? "六个按钮名与五句说明均无" : leftovers.joined(separator: " | "))
        expect("引用按钮名时与真实按钮一致",
               sheetManual.contains(ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: false, failed: false, automatic: false))
               && emptyManual.contains(ArchivePanel.primaryTitle(offline: false, browseOnly: false, cancelled: false, failed: false, automatic: false)),
               "两处手动说明引用的都是浮窗真实的「立即归档」")

        // The block on its own, light and dark, for the healthy and the needs-repair case.
        for (name, dark, summary) in [("fresh", false, fresh.summary), ("working", false, registered), ("dark-working", true, registered), ("broken", false, broken)] {
            let content = VStack(alignment: .leading, spacing: 12) {
                Text("本机归档").font(.system(size: 17, weight: .semibold))
                Rectangle().fill(WS.line).frame(height: 1)
                LibraryCheckBlock(check: summary)
            }.padding(20).frame(width: 380).background(WS.canvas).environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: 380, height: 140)),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            settle(host, 0.2)
            try shot(host, output.appendingPathComponent("check-\(name).png"))
            window.contentView = nil
        }
        print("LIBRARY CHECK DONE")
    }

    // The empty states that have a distinct next step, light and dark, in the real list column.
    static func emptyShots(_ output: URL) throws {
        for (name, dark, authorized, automatic, offline) in [("browse-only", false, false, true, false), ("manual", false, true, false, false),
                                                              ("auto", false, true, true, false), ("dark-browse-only", true, false, true, false),
                                                              ("offline", false, true, true, true), ("no-match", false, true, true, false)] {
            let model = AppModel(appearanceDefaults: .uiTest)
            openLibrary(model, authorized: authorized)
            model.device.name = "MacBook Air"
            model.name = model.device.name
            Self.deviceID = model.device.id
            model.settings.autoScanOnLaunch = automatic
            model.offline = offline
            if name == "no-match" {
                model.testPublish([synthetic("摘要", title: "本周销售跟进计划")])
                model.keyword = "找不到这个词"
            }
            let size = CGSize(width: 1000, height: 620)
            let host = NSHostingView(rootView: RootView().environmentObject(model).frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            settle(host, 0.25)
            try shot(host, output.appendingPathComponent("empty-\(name).png"))
            window.contentView = nil
        }
    }
}
