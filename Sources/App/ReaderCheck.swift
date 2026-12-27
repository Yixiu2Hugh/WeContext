#if DEBUG
import SwiftUI
import SyncCore

@MainActor func checkReader() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let prompt = HandoffComposer.compose(folder: URL(fileURLWithPath: "/中文 + & 🧑‍💻/版本"))
    precondition(WorkBuddyFlow.caretAtEnd(CFRange(location: prompt.utf16.count, length: 0), text: prompt))
    precondition(!WorkBuddyFlow.caretAtEnd(CFRange(location: prompt.count, length: 0), text: prompt))
    precondition(!WorkBuddyFlow.caretAtEnd(CFRange(location: 0, length: prompt.utf16.count), text: prompt))
    checkAgentIcons()
    if CommandLine.arguments.contains("--icons-only") { return }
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
    func wait(_ label: String = "", file: StaticString = #fileID, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(condition(), "wait timed out at \(file):\(line)\(label.isEmpty ? "" : " (\(label))")")
    }
    func put(_ value: [String:Any], _ url: URL) throws -> String {
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject:value)
        try data.write(to:url)
        return SHA256Hex.hash(data:data)
    }
    let kinds = AgentKind.allCases
    precondition(AgentKind.continuationTargets == [.workbuddy, .codex])
    let total = kinds.count
    for (i,agent) in kinds.enumerated() {
        let device = "demo-\(i)"
        _ = try put(["id":device,"name":"测试 Mac","firstSeenAt":1000,"lastWriteAt":2000,"appVersion":"1.0.\(i)"], layout.deviceRecordFile(deviceID:device))
        let origin = "reader-check-session-" + agent.rawValue
        let sessionID = FixtureArchive.sessionID(device: device, agent: agent, origin: origin)
        let folder = layout.sessionDirectory(deviceID:device,deviceName:"测试 Mac",agent:agent,folderName: FixtureArchive.folderName(device: device, agent: agent, origin: origin))
        let version = folder.appendingPathComponent("versions/00000001")
        let hidden = "<system-reminder data-role=\"system\">HiddenFixture</system-reminder>"
        let query = hidden + "<user_query>查看销售计划</user_query>"
        let messages = [["id":"sys","role":"user","text":hidden,"attachments":[]],["id":"user","role":"user","text":query,"attachments":[]],["id":"final","role":"assistant","text":"本周优先跟进","attachments":[]]] as [[String:Any]]
        let body = try put(["id":sessionID,"source":agent.rawValue,"originSessionID":origin,"title":hidden,
            "messages":messages,"order":["sys","user","final"],"markers":[:],"toolCalls":[],"fileChanges":[],
            "issues":[],"redactionCount":0,"isOriginDeleted":false,"completeness":"complete"], version.appendingPathComponent("events/session.json"))
        var hashes = ["events/session.json":body]
        for name in ["conversation.md","HANDOFF.md"] {
            let data = Data(hidden.utf8)
            try data.write(to:version.appendingPathComponent(name))
            hashes[name] = SHA256Hex.hash(data:data)
        }
        let digest = try put(["schema":1,"sessionID":sessionID,"originSessionID":origin,"deviceID":device,"source":agent.rawValue,"title":hidden,
            "preview":hidden,"version":1,"messageCount":3,"files":hashes],version.appendingPathComponent("manifest.json"))
        _ = try put(["version":1,"digest":digest,"title":hidden],folder.appendingPathComponent("current.json"))
    }
    let first = AppModel()
    first.testOpen(root,delay:nil)
    wait { first.indexed && first.summaries.count == total }
    precondition(first.summaries.allSatisfy { !$0.title.contains("HiddenFixture") && !$0.preview.contains("HiddenFixture") })
    let gate = DispatchSemaphore(value:0)
    defer { gate.signal() }
    let model = AppModel()
    model.testOpen(root,delay:gate)
    wait { model.summaries.count == total }
    for row in model.summaries {
        model.filter = row.deviceID + row.agent.rawValue
        precondition(model.groups.flatMap { $0.1 } == [row])
        model.select(row)
        wait { model.loaded != nil && !model.opening }
        precondition(model.loaded?.session.source == row.agent)
        if row.agent.isDoubaoTask {
            model.choices = nil
            precondition(model.target == .workbuddy)
            model.choices = .codex
            precondition(model.target == .codex)
            model.choices = nil
        }
        model.filter = ""
        precondition(model.loaded?.session.messages.map(\.text) == ["查看销售计划","本周优先跟进"])
    }
    model.keyword = "优先跟进"
    model.search()
    wait { model.hits.count == total }
    precondition(model.busy && !model.choosing && model.hits.allSatisfy { !$0.snippet.contains("HiddenFixture") })
    precondition(model.groups.flatMap { $0.1 }.count == total)
    model.select(model.groups.flatMap { $0.1 }.last)
    wait { !model.opening }
    let beforeStep = model.selected?.id
    model.stepSelection(-1)
    wait { model.selected?.id != beforeStep && !model.opening }
    let stepped = model.groups.flatMap { $0.1 }
    let steppedIndex = stepped.firstIndex { $0.id == beforeStep } ?? 0
    precondition(model.selected?.id == stepped[max(0, steppedIndex - 1)].id)
    model.stepSelection(1)
    wait { model.selected?.id == beforeStep && !model.opening }
    model.days = 7
    precondition(model.groups.isEmpty)
    model.days = 0
    model.project = "无匹配"
    precondition(model.groups.isEmpty)
    model.project = ""
    model.filter = model.summaries[0].deviceID
    precondition(model.groups.first?.1.count == 1 && model.counts[model.filter] == 1)
    model.filter = ""
    precondition(model.groups.first?.1.count == total)
    let directory = layout.localStateDirectory.appendingPathComponent(model.device.id)
    let index = try SearchIndex(url:directory.appendingPathComponent("index-visible-102.sqlite"))
    let hiddenHits = try index.search(SearchQuery(text:"HiddenFixture"))
    precondition(hiddenHits.isEmpty)
    let previous = model.selected?.id
    model.refresh()
    wait { model.indexed && !model.opening }
    precondition(model.selected?.id == previous && model.loaded != nil && model.keyword == "优先跟进")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    model.testBoard = board
    var launches = 0
    model.mockOpen = { agent, prompt, paste, report in
        precondition(paste && agent == model.target && prompt.sessionFolder == model.loaded?.directory)
        launches += 1
        report(.verified("模拟完成"))
    }
    for agent in AgentKind.continuationTargets {
        model.choices = agent
        model.continueDialog()
        model.continueDialog()
        wait { !model.handoff }
        precondition(model.targetStatus == "模拟完成" && agent == model.target)
    }
    precondition(launches == AgentKind.continuationTargets.count)
    print("PASS both targets, duplicate clicks suppressed, mock only")
    var copies = 0
    model.mockCopy = { text in
        copies += 1
        precondition(text == HandoffComposer.compose(folder: model.loaded!.directory))
        return true
    }
    let originalOpen = model.mockOpen
    for agent in AgentKind.continuationTargets {
        model.choices = agent
        let cases: [Client.Outcome] = [.unopened("未启动"), .empty("未新建"), .empty("未预填"), .uncertain("未核实"), .permission, .interrupted("交接已取消"), .verified("成功")]
        for outcome in cases {
            let before = copies
            model.mockOpen = { _, _, _, callback in callback(outcome); callback(.unopened("重复回调")) }
            model.continueDialog()
            wait { !model.handoff }
            if case .verified = outcome {
                precondition(model.targetStatus == "成功" && copies == before)
            } else {
                precondition(copies == before + 1 && model.targetStatus.contains("已复制对话交接说明"))
                switch outcome {
                case .empty, .uncertain, .permission:
                    let expected = agent == .codex
                        ? "已复制对话交接说明并打开Codex，若未新建任务并粘贴，可手动粘贴该说明继续对话"
                        : "已复制对话交接说明并打开WorkBuddy，若未新建任务并粘贴，可手动粘贴该说明继续对话"
                    precondition(model.targetStatus == expected)
                case .unopened, .interrupted: precondition(!model.targetStatus.contains("并打开"))
                case .verified: preconditionFailure()
                }
            }
        }
        model.mockOpen = { _, _, _, callback in callback(.uncertain("未确认")) }
        func externalCopy() {
            board.clearContents()
            precondition(board.setString("用户刚复制", forType: .string))
        }
        let count = copies
        model.continueDialog()
        externalCopy()
        wait { !model.handoff }
        precondition(copies == count && board.string(forType: .string) == "用户刚复制")
        precondition(model.targetStatus.contains("剪贴板已变化") && !model.targetStatus.contains("已复制"))
        if agent == .workbuddy {
            for interrupted in [true, false] {
                model.testClipboard = { clipboard in
                    let saved = NSPasteboardItem()
                    precondition(saved.setString("原内容", forType: .string))
                    precondition(clipboard.copy("临时预填"))
                    if interrupted { externalCopy() }
                    let warning = clipboard.restore([saved])
                    precondition(warning.isEmpty != interrupted)
                    precondition(board.string(forType: .string) == (interrupted ? "用户刚复制" : "原内容"))
                }
                model.continueDialog()
                wait { !model.handoff }
                precondition(model.targetStatus.contains("剪贴板已变化") == interrupted)
                precondition(model.targetStatus.contains("已复制对话交接说明") != interrupted)
                precondition(board.string(forType: .string) == (interrupted ? "用户刚复制" : HandoffComposer.compose(folder: model.loaded!.directory)))
            }
            model.testClipboard = nil
        }
        print("PASS clipboard generation",agent.rawValue)
        let save = model.mockCopy
        model.mockCopy = { _ in false }
        model.mockOpen = { _, _, _, callback in callback(.empty("失败")) }
        model.continueDialog()
        wait { !model.handoff }
        precondition(model.targetStatus.contains("复制失败") && !model.targetStatus.contains("已复制"))
        model.mockCopy = save
        model.continueDialog(copyOnly: true)
        wait { !model.handoff }
        precondition(model.targetStatus == "已复制对话交接说明")
        var deferred: ((Client.Outcome) -> Void)?
        model.mockOpen = { _, _, _, callback in deferred = callback }
        model.continueDialog()
        wait { deferred != nil }
        let prior = copies
        let row = model.selected!
        model.select(nil)
        deferred?(.unopened("过期"))
        precondition(copies == prior && model.targetStatus.isEmpty)
        model.select(row)
        wait { !model.opening }
    }
    model.mockOpen = originalOpen
    print("PASS isolated fallback both targets, readback, failures, duplicate + stale callbacks")
    checkListFocus(model: model)
    let suite = "com.wshoto.appearance-test." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    precondition(AppAppearance.load(from: defaults) == .system)
    defaults.set("unsupported", forKey: AppAppearance.key)
    let test = AppModel(appearanceDefaults: defaults)
    precondition(test.appearance == .system)
    test.appearance.apply()
    precondition(NSApp.appearance == nil)
    test.estimate(root)
    wait { test.preview != nil }
    test.confirm(false)
    wait { test.indexed }
    precondition(!test.choosing && !test.busy)
    test.preferences = true
    let frame = CGRect(x: 0,y: 0,width: 660,height: 640)
    let window = NSWindow(contentRect: frame,styleMask: .borderless,backing: .buffered,defer: false)
    var draft: Binding<LocalSettings>?
    var generation = 0
    var sheetActions: [PreferencesView.Action: () -> Void] = [:]
    func makeSheet() -> some View {
        generation += 1
        let current = generation
        return PreferencesView(inspectDraft: { if current == generation { draft = $0 } },
                               inspectActions: { if current == generation { sheetActions = $0 } })
            .environmentObject(test).id(current)
    }
    var host = NSHostingView(rootView: makeSheet())
    window.contentView = host
    host.frame = frame
    func flush() {
        window.contentView!.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    }
    flush()
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    // The bottom row is driven by name through the sheet's own action table, not by position: an
    // offscreen SwiftUI button exposes neither title nor identifier to AppKit, and the row has three
    // buttons or four depending on consent. The table is built under the same conditions as the row.
    func action(_ wanted: PreferencesView.Action) {
        guard let perform = sheetActions[wanted] else {
            preconditionFailure("the sheet does not offer \(wanted) in this state (has \(sheetActions.keys.sorted { "\($0)" < "\($1)" }))")
        }
        perform()
        flush()
    }
    func offersArchiveOnce() -> Bool { sheetActions[.archiveOnce] != nil }
    let initial = test.settings
    func edit() {
        flush()
        // Offscreen SwiftUI switches draw through AppKit but receive gestures in SwiftUI.
        precondition(all(window.contentView!).compactMap { $0 as? NSSwitch }.count >= 2, "the sheet's switches draw through AppKit")
        var update = draft!.wrappedValue
        update.includeAutomations = true
        update.includeSubagents = true
        update.includeAttachments = !initial.includeAttachments
        update.autoScanOnLaunch = !initial.autoScanOnLaunch
        draft!.wrappedValue = update
        flush()
        let selector = all(window.contentView!).compactMap { $0 as? NSSegmentedControl }.first { $0.segmentCount == 5 }!
        selector.selectedSegment = 0
        selector.sendAction(selector.action, to: selector.target)
        flush()
        let field = all(window.contentView!).compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        field.stringValue = "模拟设备"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        let text = all(window.contentView!).compactMap { $0 as? NSTextView }.first { $0.isEditable }!
        text.string = "/模拟/项目"
        text.didChangeText()
        flush()
    }
    func reopen() {
        test.preferences = true
        window.contentView = nil
        host = NSHostingView(rootView: makeSheet())
        window.contentView = host
        host.frame = frame
        flush()
    }
    func choose(_ appearance: AppAppearance) {
        let picker = all(window.contentView!).compactMap { $0 as? NSSegmentedControl }.first { $0.segmentCount == 3 }!
        picker.selectedSegment = AppAppearance.allCases.firstIndex(of: appearance)!
        picker.sendAction(picker.action, to: picker.target)
        flush()
        precondition(test.appearance == appearance)
        if appearance == .system { precondition(NSApp.appearance == nil) }
        else {
            let expected: NSAppearance.Name = appearance == .dark ? .darkAqua : .aqua
            precondition(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == expected)
        }
    }
    choose(.dark)
    precondition(AppAppearance.load(from: defaults) == .system)
    choose(.light)
    choose(.system)
    // Simulate inherited changes on this isolated AppKit window only.
    for appearance in [NSAppearance.Name.darkAqua, .aqua] {
        window.appearance = NSAppearance(named: appearance)
        flush()
        precondition(host.effectiveAppearance.bestMatch(from: [.darkAqua,.aqua]) == appearance)
    }
    window.appearance = nil
    choose(.dark)
    precondition(!offersArchiveOnce(), "a browse-only Mac is not offered an archive button")
    action(.save)
    precondition(!test.preferences && test.scanCount == 0 && AppModel(appearanceDefaults: defaults).appearance == .dark)
    reopen()
    choose(.light)
    edit()
    action(.cancel)
    precondition(test.appearance == .dark && NSApp.appearance?.name == .darkAqua)
    precondition(!test.preferences && test.settings == initial && test.name != "模拟设备" && test.exclusions.isEmpty)
    reopen()
    edit()
    choose(.light)
    precondition(draft!.wrappedValue.includeAttachments != initial.includeAttachments)
    action(.switchLibrary)
    precondition(AppAppearance.load(from: defaults) == .light)
    precondition(test.choosing && !test.preferences && test.settings.historyRange == .week)
    precondition(test.name == "模拟设备" && test.exclusions == "/模拟/项目")
    precondition(test.settings.includeAttachments != initial.includeAttachments && test.settings.autoScanOnLaunch != initial.autoScanOnLaunch)
    precondition(test.settings.includeAutomations && test.settings.includeSubagents)
    let saved = LocalStateStore(directory: directory).loadPreferences()
    precondition(saved.settings == test.settings && saved.deviceNameOverride == "模拟设备")
    test.choosing = false
    reopen()
    choose(.system)
    // Plain save: persists the appearance and never archives. An unauthorized Mac is not even offered the
    // one-off archive button, so the path into the confirmation flow is scanAction(), the same call the
    // popover and the empty state use.
    let scansBeforeSave = test.scanCount
    action(.save)
    precondition(AppAppearance.load(from: defaults) == .system && NSApp.appearance == nil)
    precondition(test.scanCount == scansBeforeSave && !test.busy, "saving preferences must not start a scan")
    print("PASS native appearance picker, fallback, inheritance, preview, cancel, save without scan, switch, save")
    precondition(!offersArchiveOnce(), "a browse-only Mac is not offered an archive button")
    test.scanAction()
    wait { test.preview != nil }
    precondition(test.choosing && !test.busy && test.candidate?.path == root.path && test.scanCount == scansBeforeSave,
                 "an unauthorized Mac asking to archive is sent to confirmation, not to a scan")
    print("PASS settings cancel, save and switch, browse-only confirmation")
    // Archive mode, the file-sync switches and their migration flag, cancel-restore for the switches, and
    // that only the explicit one-off button archives. A separate model and library, so nothing here
    // touches the fixtures the later checks count.
    do {
        let ownRoot = home.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: ownRoot, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: ownRoot) }
        let own = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.own." + UUID().uuidString)!)
        let ownStore = LocalStateStore(directory: LibraryLayout(root: ownRoot).localStateDirectory.appendingPathComponent(own.device.id))
        own.estimate(ownRoot)
        wait { own.preview != nil }
        precondition(own.archiveMode == "仅浏览" && !own.canArchive, "unauthorized is browse-only")
        // The sheet only opens once a library is configured: estimate() alone leaves no store to save to,
        // which is the welcome page's confirm step. Browse-only keeps this Mac out of the library.
        own.confirm(false)
        wait { own.indexed }
        precondition(own.archiveMode == "仅浏览" && !own.canArchive && own.scanCount == 0, "browse-only consent archives nothing")
        var sheet: [PreferencesView.Action: () -> Void] = [:]
        var ownDraft: Binding<LocalSettings>?
        var sheetWindow: NSWindow?
        func openSheet() {
            own.preferences = true
            var generation = 0
            let current = { generation += 1; return generation }()
            let host = NSHostingView(rootView: PreferencesView(
                inspectDraft: { if current == generation { ownDraft = $0 } },
                inspectActions: { if current == generation { sheet = $0 } }).environmentObject(own).id(current))
            let frame = CGRect(x: 0, y: 0, width: 660, height: 640)
            sheetWindow = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            sheetWindow!.contentView = host
            host.frame = frame
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
        }
        func run(_ wanted: PreferencesView.Action, _ what: String) {
            guard let perform = sheet[wanted] else { preconditionFailure("sheet does not offer \(wanted): \(what)") }
            perform()
            RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        }
        // Browse-only on an empty library: no one-off button, and the stored settings predate the switches.
        openSheet()
        precondition(sheet[.archiveOnce] == nil, "browse-only: no one-off archive button")
        precondition(ownStore.loadPreferences().settings.fileSyncMigrated == nil && !ownStore.loadPreferences().settings.fileSync.isEnabled,
                     "a library saved before the switches existed decodes as off and unmigrated")
        var withFiles = ownDraft!.wrappedValue
        withFiles.syncInputFiles = true
        withFiles.syncOutputFiles = true
        ownDraft!.wrappedValue = withFiles
        precondition(withFiles.fileSync == .none, "an unmigrated draft never reaches the importer as enabled")
        run(.cancel, "cancel after turning both on")
        precondition(!own.preferences && !own.settings.syncInputFiles && !own.settings.syncOutputFiles && !own.settings.fileSync.isEnabled,
                     "cancel discards the switches")
        precondition(ownStore.loadPreferences().settings.fileSyncMigrated == nil, "cancel never migrates")
        openSheet()
        precondition(!ownDraft!.wrappedValue.syncInputFiles && !ownDraft!.wrappedValue.syncOutputFiles, "reopened sheet shows the stored off state")
        withFiles = ownDraft!.wrappedValue
        withFiles.syncInputFiles = true
        ownDraft!.wrappedValue = withFiles
        run(.save, "save with input on")
        let afterFiles = ownStore.loadPreferences().settings
        precondition(afterFiles.syncInputFiles && !afterFiles.syncOutputFiles && afterFiles.fileSyncMigrated == true
                     && afterFiles.fileSync == FileSyncOptions(input: true, output: false),
                     "saving writes the flag and the importer sees the switch")
        precondition(!own.busy && own.scanCount == 0, "saving the switches never archives")
        openSheet()
        precondition(ownDraft!.wrappedValue.syncInputFiles && ownDraft!.wrappedValue.fileSyncMigrated == true, "reopened sheet shows the saved switch")
        var off = ownDraft!.wrappedValue
        off.syncInputFiles = false
        ownDraft!.wrappedValue = off
        run(.save, "save with input off")
        precondition(ownStore.loadPreferences().settings.fileSyncMigrated == true && !ownStore.loadPreferences().settings.fileSync.isEnabled,
                     "turning the switch off keeps the flag and disables file sync")
        // Authorize on the same empty library: the one-off button appears and manual mode reads as manual.
        own.choosing = true
        own.estimate(ownRoot)
        wait { own.preview != nil }
        own.confirm(true)
        wait { !own.busy && own.indexed }
        let scansAfterConsent = own.scanCount
        openSheet()
        precondition(own.canArchive && sheet[.archiveOnce] != nil, "an authorized Mac is offered the one-off archive button")
        precondition(own.archiveMode == (own.settings.autoScanOnLaunch ? "自动归档" : "手动归档"), "mode follows the automatic preference")
        off = ownDraft!.wrappedValue
        off.autoScanOnLaunch = false
        ownDraft!.wrappedValue = off
        run(.save, "save manual mode")
        precondition(own.archiveMode == "手动归档" && ownStore.loadPreferences().settings.autoScanOnLaunch == false, "manual mode persists")
        precondition(own.scanCount == scansAfterConsent, "plain save in manual mode does not archive")
        own.offline = true
        precondition(own.archiveMode == "资料库离线", "offline outranks the preference")
        own.offline = false
        precondition(own.archiveMode == "手动归档")
        // The button is disabled while offline, so the action is withheld for the same reason.
        own.offline = true
        run(.archiveOnce, "one-off while offline")
        precondition(own.scanCount == scansAfterConsent, "no archive while offline")
        own.offline = false
        run(.archiveOnce, "one-off archive")
        wait { own.scanCount == scansAfterConsent + 1 && !own.busy }
        precondition(own.scanCount == scansAfterConsent + 1, "only the explicit one-off button archives")
        sheetWindow?.contentView = nil
        print("PASS archive mode, file switches, migration on save only, cancel restore, one-off archive")
    }
    let live = AppModel()
    live.estimate(root)
    wait { live.preview != nil }
    live.confirm(false)
    wait { live.indexed && live.cloudReport?.devices.count == total }
    let before = live.lastCheck
    let source = live.summaries.first!.folder
    // A second session of the same device and source, as the importer files one: its own
    // client's session id, so its own id and its own folder.
    let sourceManifest = try JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("versions/00000001/manifest.json"))) as! [String:Any]
    let remoteDevice = sourceManifest["deviceID"] as! String, remoteAgent = AgentKind(rawValue: sourceManifest["source"] as! String)!
    let remoteOrigin = "reader-check-second-session"
    let remoteID = FixtureArchive.sessionID(device: remoteDevice, agent: remoteAgent, origin: remoteOrigin)
    let remote = source.deletingLastPathComponent().appendingPathComponent(FixtureArchive.folderName(device: remoteDevice, agent: remoteAgent, origin: remoteOrigin))
    try manager.copyItem(at: source, to: remote)
    var remoteBody = try JSONSerialization.jsonObject(with: Data(contentsOf: remote.appendingPathComponent("versions/00000001/events/session.json"))) as! [String:Any]
    remoteBody["id"] = remoteID
    remoteBody["originSessionID"] = remoteOrigin
    let remoteBodyHash = try put(remoteBody, remote.appendingPathComponent("versions/00000001/events/session.json"))
    var remoteManifest = sourceManifest
    remoteManifest["sessionID"] = remoteID
    remoteManifest["originSessionID"] = remoteOrigin
    var remoteHashes = remoteManifest["files"] as! [String:String]
    remoteHashes["events/session.json"] = remoteBodyHash
    remoteManifest["files"] = remoteHashes
    let remoteDigest = try put(remoteManifest, remote.appendingPathComponent("versions/00000001/manifest.json"))
    _ = try put(["version":1,"digest":remoteDigest,"title":remoteManifest["title"] as! String],remote.appendingPathComponent("current.json"))
    for _ in 0..<12 { live.sourceChanged() }
    live.syncNow()
    wait { live.summaries.count == total + 1 && live.lastCheck != before }
    precondition(live.browseOnly && !live.busy && live.scanCount == 0)
    let scope = live.summaries.first { $0.folder.path == remote.path }!
    let filter = scope.deviceID + scope.agent.rawValue
    let otherAgent = live.summaries.first { $0.deviceID != scope.deviceID }!
    let isolated = UserDefaults(suiteName: suite)!
    let selection = AppModel(appearanceDefaults: isolated)
    selection.root = root
    selection.choosing = false
    selection.changeFilter(filter)
    precondition(selection.selected == nil)
    let rows = live.summaries
    selection.testPublish(rows)
    let choices = selection.groups.flatMap { $0.1 }
    precondition(choices.count == 2 && selection.selected == choices[0])
    wait { selection.loaded != nil }
    selection.select(choices[1])
    selection.testPublish(Array(rows.reversed()))
    selection.testPublish(rows)
    precondition(selection.selected == choices[1])
    selection.changeFilter(otherAgent.deviceID + otherAgent.agent.rawValue)
    precondition(selection.selected == otherAgent)
    selection.changeFilter(scope.deviceID)
    precondition(selection.selected == choices[0])
    selection.changeFilter(filter)
    precondition(selection.selected == choices[1])
    selection.keyword = "销售"
    selection.search()
    selection.select(choices[0])
    selection.keyword = ""
    selection.search()
    precondition(selection.selected == choices[1])
    selection.days = 7
    precondition(selection.selected == nil && selection.loaded == nil)
    selection.days = 0
    wait { selection.loaded?.directory.deletingLastPathComponent().deletingLastPathComponent().path == choices[1].id }
    selection.testPublish([choices[0]])
    precondition(selection.selected == choices[0])
    selection.testPublish([])
    precondition(selection.selected == nil && selection.loaded == nil)
    let reopened = AppModel(appearanceDefaults: isolated)
    reopened.root = root
    reopened.choosing = false
    reopened.changeFilter(filter)
    reopened.testPublish([choices[0]])
    reopened.testPublish(rows)
    precondition(reopened.selected == choices[1])
    reopened.root = home.appendingPathComponent("other-library")
    reopened.changeFilter(filter)
    precondition(reopened.selected == choices[0])
    print("PASS first batch, manual choice, reorder, device/agent/library isolation, search, dates, restart, disappearance, stale detail")
    let pointer = remote.appendingPathComponent("current.json")
    let original = remote.appendingPathComponent("versions/00000001")
    let next = remote.appendingPathComponent("versions/00000002")
    try manager.copyItem(at: original, to: next)
    let manifestURL = next.appendingPathComponent("manifest.json")
    var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String:Any]
    manifest["version"] = 2
    let hash = try put(manifest, manifestURL)
    _ = try put(["version":2,"digest":hash,"title":"第二版"],pointer)
    wait { live.summaries.contains { $0.folder.path == remote.path && $0.version == 2 } }
    precondition(live.scanCount == 0)
    let count = live.summaries.count
    let last = live.lastCheck
    live.syncNow()
    wait { live.lastCheck != last && live.idleForTest }
    precondition(live.summaries.count == count && live.scanCount == 0)
    print("PASS two-device browse only, manual pull, watcher new version, unchanged, no import loop")
    let manual = AppModel()
    let other = home.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: other, withIntermediateDirectories: true)
    defer {
        try? manager.removeItem(at: other)
        try? manager.removeItem(at: LibraryLayout(root: other).localStateDirectory)
    }
    manual.estimate(other)
    wait { manual.preview != nil }
    manual.settings.autoScanOnLaunch = false
    manual.confirm(true)
    // confirm(true) may start its first run before configure has finished loading, or leave
    // that to the request recorded below, depending on where configure is when it is called.
    let immediate = manual.scanCount
    for _ in 0..<15 { manual.syncNow() }
    // Every click is taken: during configuring they coalesce into one recorded request, after
    // it into one deferred pass. A run confirm already started may finish on the main queue
    // before this line, so deferredManual alone cannot be required here.
    precondition(manual.pendingExplicitRequestVisible || manual.deferredManual || manual.busy,
                 "manual sync clicks are received, pending=\(manual.pendingExplicitRequestVisible) deferred=\(manual.deferredManual) busy=\(manual.busy)")
    wait("manual coalesced request settles") {
        !manual.busy && manual.idleForTest && !manual.preparingLibrary && manual.progress.finishedAt != nil
    }
    // Only one extra pass may come out of configuring: the first run (if confirm started one)
    // plus the one coalesced request, never none and never more.
    let settled = manual.scanCount
    precondition(settled == immediate + 1 && settled > 0,
                 "manual coalesced scan count, settled=\(settled) immediate=\(immediate)")
    for _ in 0..<15 { manual.sourceChanged() }
    RunLoop.main.run(until: Date().addingTimeInterval(0.8))
    precondition(manual.scanCount == settled && !manual.deferredManual)
    manual.syncNow()
    manual.syncNow()
    manual.cancel()
    wait { !manual.busy }
    precondition(manual.stopped && !manual.deferredManual && manual.scanCount == settled + 1,
                 "stop withdraws the deferred pass, scanCount=\(manual.scanCount) settled=\(settled)")
    manual.scanAction()
    wait("manual resume after stop") { !manual.busy && manual.idleForTest && manual.scanCount == settled + 2 }
    precondition(!manual.stopped)
    print("PASS busy manual scan coalesced, auto off, stop and resume")
    let detached = home.appendingPathComponent(UUID().uuidString)
    try manager.moveItem(at: root, to: detached)
    defer { try? manager.removeItem(at: detached) }
    model.continueDialog()
    wait { !model.handoff }
    precondition(launches == AgentKind.continuationTargets.count && model.targetStatus.contains("离线"))
    let offline = AppModel()
    // A cold offline open must use the already confirmed identity, just like launch.
    UserDefaults.standard.set(root.path, forKey: "libraryRoot")
    offline.restore()
    wait { offline.offline && offline.summaries.count == total + 1 }
    offline.select(offline.summaries[0])
    wait { offline.loaded != nil }
    offline.keyword = "优先跟进"
    offline.search()
    wait { offline.hits.count == total + 1 }
    precondition(!manager.fileExists(atPath:root.path))
    try manager.moveItem(at: detached, to: root)
    offline.syncNow()
    wait { !offline.offline && offline.summaries.count == total + 1 }
    precondition(offline.scanCount == 0)
    print("PASS disconnected cache, reconnect and pull")
    var dense = ArchivedSession(id:"dense",source:.codex,originSessionID:"demo",title:"合成")
    let user = Message(id:"u",role:.user,sentAt:Date(),text:"核对")
    let answer = Message(id:"a",role:.assistant,sentAt:Date(),text:"保留正文")
    dense.messages = [user,answer]
    dense.toolCalls = (0..<5000).map { ToolCall(id:"c\($0)",callID:"\($0)",name:"检查",status:.unknown) }
    dense.order = ["u"] + dense.toolCalls.map(\.id) + ["a"]
    let started = Date()
    let denseRows = ReadingRow.build(dense)
    precondition(denseRows.count == 3 && denseRows[1].steps.count == 5000 && denseRows.last?.message == answer)
    print("PASS offline, 5000 calls grouped in",Int(Date().timeIntervalSince(started)*1000),"ms")
    print("PASS legacy 1.0.0/1.0.1, filtered list/index/detail, blocked scan queue, restart, selection and query")
}

@MainActor private func checkListFocus(model: AppModel) {
    model.keyword = ""
    model.search()
    model.filter = ""
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    for (width, dark) in [(1240, false), (1240, true), (1000, false), (1000, true)] {
        let frame = CGRect(x: 0, y: 0, width: width, height: 700)
        let host = NSHostingView(rootView: RootView().environmentObject(model).environment(\.colorScheme, dark ? .dark : .light))
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let keys = descendants(host).compactMap { $0 as? SessionKeys.Responder }.first!
        let bounds = keys.convert(keys.bounds, to: host)
        precondition(bounds.minX > 150 && bounds.maxX < frame.width - 400 && bounds.height > 350)
        precondition(keys.focusRingType == NSFocusRingType.none && window.makeFirstResponder(keys))
        precondition(window.firstResponder === keys)
        let rows = model.groups.flatMap { $0.1 }
        model.select(rows[0])
        for (code, expected) in [(125, 1), (126, 0)] {
            let chars = code == 125 ? "\u{F701}" : "\u{F700}"
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(code))!
            window.firstResponder?.keyDown(with: event)
            precondition(model.selected?.id == rows[expected].id)
        }
        model.focusSearch = UUID()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(descendants(host).contains { ($0 as? NSTextField)?.isEditable == true })
        window.contentView = nil
    }
    print("PASS list responder, arrows, search field, light/dark at 1240 and 1000")
}

@MainActor private func checkAgentIcons() {
    for dark in [false, true] {
        for size: CGFloat in [18, 20, 22] {
            for agent in AgentKind.allCases {
                let host = NSHostingView(rootView: AgentIcon(agent: agent, size: size)
                    .padding(6).environment(\.colorScheme, dark ? .dark : .light))
                host.frame = CGRect(x: 0, y: 0, width: size+12, height: size+12)
                host.layoutSubtreeIfNeeded()
                let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: bitmap)
                var plate = CGRect.null, glyph = CGRect.null
                for x in 0..<bitmap.pixelsWide {
                    for y in 0..<bitmap.pixelsHigh {
                        guard let c = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
                        let pixel = CGRect(x:x,y:y,width:1,height:1)
                        plate = plate.union(pixel)
                        // Dark hair/clothing excludes both pale backgrounds.
                        if agent.isDoubaoTask ? c.brightnessComponent < 0.48 : c.saturationComponent > 0.22 {
                            glyph = glyph.union(pixel)
                        }
                    }
                }
                let unit = CGFloat(bitmap.pixelsWide) * size / (size+12)
                print(agent, dark, size, unit, plate.size, glyph.size)
                if let dir = ProcessInfo.processInfo.environment["ICON_REPORT"] {
                    let file = "\(agent)-\(dark)-\(Int(size)).png"
                    try! bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:dir).appendingPathComponent(file))
                }
                // Explicit bounds force new sources to define their own optical target.
                let minimum: CGSize
                switch agent {
                case .doubao: minimum = CGSize(width: 0.53, height: 0.75)
                case .doubaoWork: minimum = CGSize(width: 0.61, height: 0.83)
                case .codex, .workbuddy: minimum = CGSize(width: 0.71, height: 0.68)
                }
                precondition(glyph.width >= minimum.width * unit && glyph.height >= minimum.height * unit,
                             "Undersized glyph \(agent) at \(size)pt")
                if agent.isDoubaoTask {
                    precondition(plate.width <= unit && plate.height <= unit)
                }
                precondition(plate.minX > 0 && plate.minY > 0 && plate.maxX < CGFloat(bitmap.pixelsWide) && plate.maxY < CGFloat(bitmap.pixelsHigh))
            }
        }
    }
}
#endif
