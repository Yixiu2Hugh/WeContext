import SwiftUI
@testable import SyncCore

// Offscreen only. Events are delivered to local view methods, never to NSApp or the system.
@main @MainActor enum Review {
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath() }
    static func main() throws {
        setbuf(stdout, nil)
        precondition(home.path == URL(fileURLWithPath: ".scratch/preview-home").standardizedFileURL.resolvingSymlinksInPath().path)
        NSApplication.shared.setActivationPolicy(.prohibited)
        if CommandLine.arguments[1] == "--memory-offscreen" { try MemoryCheck.main(); return }
        NSApp.applicationIconImage = NSImage(contentsOfFile: "Resources/icon.png")
        let out = URL(fileURLWithPath: CommandLine.arguments.last!)
        switch CommandLine.arguments[1] {
        case "ui": try UICheck.main()
        case "scenes": try scenes(out)
        case "keyboard": try keyboard(out)
        #if UI_REGRESSION
        case "regression": try regression(out)
        #endif
        default: fatalError()
        }
    }

    static func model() throws -> AppModel {
        let m = AppModel(appearanceDefaults: .uiTest)
        m.device = DeviceIdentity(id: "desk", name: "MacBook Air")
        m.name = m.device.name
        m.root = home.appendingPathComponent("研究室")
        m.choosing = false
        m.indexed = true
        m.choices = nil
        let stamp = Calendar.current.startOfDay(for: Date()).addingTimeInterval(34200)
        m.devices = [("desk","MacBook Air"), ("lab","研究组的 Mac Studio")].map {
            DeviceRecord(id: $0.0, name: $0.1, firstSeenAt: stamp, lastWriteAt: stamp, appVersion: "1")
        }
        let titles = ["跨设备同步评审纪要与下阶段客户端改版计划，补充完整的异常恢复路径及验收要求",
                      "试点门店的回访提纲", "数据导出失败如何恢复", "月度指标口径复盘", "评审中暂缓的三个问题",
                      "收集试点的产品反馈", "整理会议结论与后续计划", "门店预约登记表", "研发联调清单", "明天的工作安排"]
        let rows: [SessionSummary] = try titles.enumerated().map { i, title in
            let device = m.devices[i % 2]
            let agent: AgentKind = [.codex, .workbuddy, .doubao, .doubaoWork][i % 4]
            let entry: [String:Any] = ["deviceID":device.id, "deviceName":device.name, "agent":agent.rawValue,
                "folder":m.root!.appendingPathComponent("row-\(i)").absoluteString, "title":title,
                "lastMessageAt":stamp.addingTimeInterval(-Double(i)*900).timeIntervalSinceReferenceDate,
                "version":1, "status": i == 3 ? "等待下载" : "本地可读", "project":i % 2 == 0 ? "跨设备同步" : "产品研究",
                "preview":"SYNTHETIC_PREVIEW_HIDDEN"]
            return try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: entry))
        }
        m.summaries = rows
        let file = AttachmentRef(id:"document", name:"试点地区使用情况与跨设备同步客户端迭代计划和验收操作手册（待确认最终版）.pdf",kind:"document",availability:.sensitivePending)
        var session = ArchivedSession(id:"archive-a",source:.codex,originSessionID:"a",title:rows[0].title)
        for i in 1...48 {
            let q = Message(id:"q\(i)",role:.user,sentAt:stamp,text:"第 \(i) 项评审结论是什么？请保留研发的原话，说明切换设备后如何再次找到这段记录。",attachments:[file])
            let a = Message(id:"a\(i)",role:.assistant,sentAt:stamp,text:"## 先核对两台 Mac 上的资料库\n\n两边选择同一个文件夹，再核对来源和归档时间。打开长对话后，可以从提问目录跳到指定轮次。\n\n" + String(repeating:"保留原话和对应的时间，方便回到交接前的讨论。",count:6))
            session.messages += [q,a]
            session.order += [q.id,a.id]
        }
        m.selected = rows[0]
        m.loaded = LoadedSession(session:session,directory:rows[0].folder.appendingPathComponent("versions/1"),version:1,fallback:false)
        return m
    }

    static func host<V:View>(_ v: V, _ width: CGFloat, _ height: CGFloat, _ dark: Bool) -> (NSWindow, NSView) {
        let size = CGSize(width: width, height: height)
        let w = NSWindow(contentRect: CGRect(origin: .zero,size:size), styleMask: .borderless, backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = NSHostingView(rootView: v.frame(width:width,height:height).environment(\.locale, Locale(identifier:"zh_CN")))
        w.contentView = view
        UICheck.settle(view, 0.32)
        precondition(!w.isVisible && !w.isKeyWindow && view.bounds.size == size)
        return (w, view)
    }

    static func scenes(_ out: URL) throws {
        SessionPreviewVisibility.store(false)
        for name in ["long","compact","dark","hidden","no-hit","source-empty","busy","offline","loading","retry","connector","small-connector","cleanup","picker","transfer","confirm"] {
            let m = try model()
            let dark = ["dark","offline","small-connector","cleanup","busy"].contains(name)
            m.appearance = dark ? .dark : .light
            m.appearance.apply()
            var size = CGSize(width: name == "compact" ? 720 : name == "dark" ? 1240 : 1000, height: name == "dark" ? 800 : 650)
            var scene = AnyView(RootView())
            switch name {
            case "hidden", "no-hit", "source-empty":
                m.sidebarHidden = true
                m.filter = "desk" + AgentKind.codex.rawValue
                if name != "hidden" {
                    m.selected = nil
                    m.loaded = nil
                    if name == "no-hit" { m.keyword = "门店" }
                    else { m.summaries = m.summaries.filter { $0.agent != .codex } }
                }
            case "busy":
                m.busy = true
                m.progress = ImportProgress(phase:.importing,completedSessions:28,totalSessions:72)
            case "offline","loading":
                m.offline = name == "offline"
                m.indexed = false
                m.selected = nil
                m.loaded = nil
                m.summaries = []
            case "retry":
                m.loaded = nil
                m.offline = true
                m.hint = "资料库离线，暂时无法读取这段记录。"
            case "connector","small-connector":
                size = CGSize(width:name == "connector" ? 820 : 420, height:592)
                m.memory.setDirectory(home)
                precondition(!m.memory.enabled && !m.memory.running)
                scene = AnyView(MemoryPanel(access:m.memory))
            case "cleanup":
                var s = LocalSettings()
                s.clearInputCopies = true
                scene = AnyView(FileSyncToggles(settings:.constant(s)).font(.system(size:15)).foregroundStyle(WS.ink).padding(24).background(WS.canvas))
                size = CGSize(width:660,height:340)
            case "picker":
                let items = OutlineQuestion.build(ReadingRow.build(m.loaded!.session))
                scene = AnyView(QuestionPicker(items:items,turn:38,select:{ _ in }).background(WS.canvas))
                size = CGSize(width:310,height:360)
            case "transfer":
                m.showReport(CloudReport(checkedAt:Date(timeIntervalSince1970:1700000000),isCloud:true,pendingUploads:12,pendingDownloads:3,requestedDownloads:1,unknown:0,errors:["资料库中的文件尚未就绪。"],devices:[]))
                scene = AnyView(ArchivePanel().background(WS.canvas))
                size = CGSize(width:380,height:504)
            case "confirm":
                let scratch = home.appendingPathComponent("source-estimate")
                m.estimate(scratch)
                let end = Date().addingTimeInterval(6)
                while Date() < end && m.preview == nil { RunLoop.main.run(until:Date().addingTimeInterval(0.02)) }
                precondition(m.preview != nil)
                m.candidate = home.appendingPathComponent("本地资料库/研究室")
                m.preview?.perAgent = [.codex:22,.workbuddy:30,.doubao:26,.doubaoWork:11]
                m.preview?.candidateSessions = 89
                m.preview?.estimatedBytes = 9200000
            default: break
            }
            let (w, view) = host(scene.environmentObject(m),size.width,size.height,dark)
            try UICheck.shot(view,out.appendingPathComponent(name+".png"))
            print("SHOT",name,view.bounds.size)
            w.contentView = nil
        }
    }

    static func find<T: NSView>(_ type: T.Type, _ v: NSView) -> T? {
        if let item = v as? T { return item }
        for child in v.subviews { if let item = find(type, child) { return item } }
        return nil
    }

    static func localKey(_ window: NSWindow, _ code: UInt16, _ value: String) {
        precondition(!window.isVisible && !window.isKeyWindow)
        let flags: NSEvent.ModifierFlags = [125,126].contains(code) ? [.numericPad,.function] : []
        let key = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:window.windowNumber,context:nil,characters:value,charactersIgnoringModifiers:value,isARepeat:false,keyCode:code)!
        window.sendEvent(key)
        UICheck.settle(window.contentView!,0.2)
    }

    static func keyboard(_ out: URL) throws {
        let m = try model()
        m.root = nil // Selection changes only. Nothing on disk to open.
        let (w,v) = host(RootView().environmentObject(m),1000,650,false)
        let keys = find(SessionKeys.Responder.self, v)!
        precondition(w.makeFirstResponder(keys))
        func arrow(_ code: UInt16) {
            keys.keyDown(with:NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:w.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:code)!)
            UICheck.settle(v)
        }
        arrow(125)
        precondition(m.selected == m.summaries[1])
        try UICheck.shot(v, out.appendingPathComponent("focus.png"))
        arrow(126)
        arrow(126)
        precondition(m.selected == m.summaries[0])
        print("PASS local keyDown down/up/boundary")
        // Also record the unchanged baseline's behavior using the very same events.
        m.focusSearch = UUID()
        UICheck.settle(v,0.2)
        precondition(w.firstResponder is NSTextView)
        localKey(w,36,"\r")
        print("OBSERVE Return list focus", w.firstResponder is SessionKeys.Responder)
        try UICheck.shot(v,out.appendingPathComponent("return.png"))
        w.contentView = nil

        var picked: Int?
        let choices = [OutlineQuestion(id:"a",turn:1,title:"第 2 家门店"),
                       OutlineQuestion(id:"b",turn:2,title:"后续计划"),
                       OutlineQuestion(id:"c",turn:3,title:"门店复盘")]
        let (picker,body) = host(QuestionPicker(items:choices,turn:1,select:{ picked = $0.turn }).background(WS.canvas),310,360,false)
        precondition(picker.firstResponder is NSTextView)
        localKey(picker,125,"\u{f701}")
        try UICheck.shot(body,out.appendingPathComponent("picker-down.png"))
        localKey(picker,36,"\r")
        print("OBSERVE Down Return",picked as Any)
        localKey(picker,126,"\u{f700}")
        localKey(picker,19,"2")
        precondition((picker.firstResponder as? NSTextView)?.string == "2")
        try UICheck.shot(body,out.appendingPathComponent("picker-2.png"))
        localKey(picker,36,"\r")
        print("OBSERVE 2 Return",picked as Any)
        picker.contentView = nil
    }

    #if UI_REGRESSION
    static func regression(_ out: URL) throws {
        let m = try model()
        m.root = nil
        m.filter = "desk" + AgentKind.codex.rawValue
        m.keyword = "门店"
        let scope = SearchScope(m)
        precondition(scope.source == "MacBook Air · Codex" && m.groups.isEmpty)
        scope.broaden(m)
        precondition(m.filter.isEmpty && m.keyword == "门店" && m.filtered.count == 2)
        print("PASS 0 -> 2 matching sessions across sources, original keyword kept")
        m.project = "跨设备同步"
        m.days = 7
        precondition(m.groups.isEmpty)
        SearchScope(m).broaden(m)
        precondition(m.keyword == "门店" && m.days == 0 && m.project.isEmpty && m.filtered.count == 2)
        SearchScope(m).broaden(m)
        precondition(m.keyword.isEmpty && m.filtered.count == 10)
        m.filter = "no-longer-listed"
        precondition(m.groups.isEmpty && SearchScope(m).source != nil)
        SearchScope(m).broaden(m)
        precondition(m.filtered.count == 10 && m.filter.isEmpty)
        print("PASS project/date -> keyword -> all, missing source reset")
        m.summaries = []
        m.indexed = false
        m.offline = true
        precondition(EmptyState.resolve(m,filtered:false) == .offline)
        print("PASS offline, no cache, indexing incomplete")

        var settings = LocalSettings()
        precondition(FileSyncToggles.cleanupScope(settings).isEmpty)
        settings.clearInputCopies = true
        settings.clearOutputCopies = true
        precondition(FileSyncToggles.cleanupScope(settings) == "输入文件和产物文件")
        settings.syncInputFiles = true
        precondition(FileSyncToggles.cleanupScope(settings) == "产物文件")
        settings.syncOutputFiles = true
        precondition(FileSyncToggles.cleanupScope(settings).isEmpty)
        print("PASS cleanup scope follows actual input/output switches")

        let items = [OutlineQuestion(id:"a",turn:1,title:"第 2 家门店"),
                     OutlineQuestion(id:"b",turn:2,title:"后续计划"),
                     OutlineQuestion(id:"c",turn:3,title:"门店复盘")]
        precondition(QuestionPicker.results(items,query:" 2 ").map(\.id) == ["b","a"])
        precondition(QuestionPicker.results(items,query:"门店").map(\.id) == ["a","c"])
        precondition(QuestionPicker.results(items,query:"999").isEmpty)
        print("PASS exact turn before incidental digits, substring results retained")

        let app = try model()
        app.root = nil
        app.choices = .workbuddy
        let row = app.selected
        let before = LibrarySplit.load()
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1240,height:720),styleMask:.borderless,backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:.accessibilityHighContrastAqua)
        let view = NSHostingView(rootView:RootView().environmentObject(app))
        window.contentView = view
        for width: CGFloat in [1240,938,937,720,850,1000] {
            window.setContentSize(CGSize(width:width,height:650))
            UICheck.settle(view,0.32)
            precondition(!window.isVisible && !window.isKeyWindow)
            let compact = width < LibrarySplit.threeColumnWidth
            precondition(app.sidebarHidden == compact && app.selected == row && app.loaded != nil)
            let keys = find(SessionKeys.Responder.self,view)!
            let bounds = keys.convert(keys.bounds,to:view)
            print("WIDTH",width,"sessions",bounds,"reader",width-bounds.maxX-1)
            precondition(bounds.width >= 250 && width-bounds.maxX-1 >= 468 && LibrarySplit.load() == before)
            if width == 720 {
                try UICheck.shot(view, out.appendingPathComponent("workbuddy-720.png"))
                app.sidebarHidden = false
                UICheck.settle(view)
                precondition(find(SessionKeys.Responder.self,view) == nil && app.selected == row)
                try UICheck.shot(view, out.appendingPathComponent("sources-720.png"))
                app.focusSearch = UUID()
                UICheck.settle(view,0.18)
                precondition(app.sidebarHidden && find(NSTextField.self,view) != nil && window.firstResponder is NSTextView)
                print("SEARCH responder",String(describing:window.firstResponder.map { type(of:$0) }))
                try UICheck.shot(view, out.appendingPathComponent("search-720.png"))
                print("PASS search command restores list at 720")
            }
        }
        precondition(!app.sidebarHidden && app.selected == row && app.loaded != nil)
        print("PASS width transitions keep selection, transcript and stored split")
        app.focusSearch = UUID()
        UICheck.settle(view,0.2)
        precondition(window.firstResponder is NSTextView)
        localKey(window,36,"\r")
        print("RETURN responder",String(describing:window.firstResponder.map { type(of:$0) }))
        precondition(window.firstResponder is SessionKeys.Responder && app.loaded != nil)
        print("PASS Return from search enters list and keeps open first result")
        localKey(window,125,"\u{f701}")
        precondition(app.selected == app.summaries[1])
        print("PASS Down after Return selects the second session")
        window.contentView = nil

        var picked: Int?
        let (listWindow,_) = host(QuestionPicker(items:items,turn:1,select:{ picked = $0.turn }).background(WS.canvas),310,360,false)
        precondition(listWindow.firstResponder is NSTextView)
        localKey(listWindow,125,"\u{f701}")
        localKey(listWindow,36,"\r")
        print("PICKED",picked as Any)
        precondition(picked == 2)
        localKey(listWindow,126,"\u{f700}")
        localKey(listWindow,36,"\r")
        precondition(picked == 1)
        localKey(listWindow,19,"2")
        print("QUERY", (listWindow.firstResponder as? NSTextView)?.string as Any)
        precondition((listWindow.firstResponder as? NSTextView)?.string == "2")
        try UICheck.shot(listWindow.contentView!, out.appendingPathComponent("picker-2.png"))
        localKey(listWindow,36,"\r")
        print("PICKED NUMERIC", picked as Any)
        precondition(picked == 2)
        print("PASS question picker Down, Up, numeric query and Return")
        listWindow.contentView = nil

        let folder = home.appendingPathComponent("资料库/跨设备评审/versions/00000001")
        let fixture = try model()
        let transcript = LoadedSession(session:fixture.loaded!.session,directory:folder,version:1,fallback:false)
        let prompt = HandoffComposer.prompt(for:transcript,agent:.workbuddy)
        let (previewWindow,previewView) = host(HandoffPreview(prompt:prompt).frame(width:380,height:340).background(WS.canvas),380,340,false)
        try UICheck.shot(previewView, out.appendingPathComponent("prompt.png"))
        previewWindow.contentView = nil

        let prefs = try model()
        prefs.root = home.appendingPathComponent("本地资料库/研究室")
        prefs.settings.clearOutputCopies = true
        let (w,v) = host(PreferencesView().environmentObject(prefs),660,640,false)
        try UICheck.shot(v, out.appendingPathComponent("settings-warning.png"))
        w.contentView = nil
    }
    #endif
}
