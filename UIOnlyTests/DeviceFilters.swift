import SwiftUI
@testable import SyncCore
import ImporterKit

// Come from the fixture, never the Mac's hardware or a user profile.
enum DeviceIdentityResolver {
    static func current() -> DeviceIdentity { DeviceIdentity(id:"demo-air",name:"办公 Mac") }
}
private final class NoServer: MemoryServing {
    let endpoint = "", authorized = Set<AgentKind>(), connected = Set<AgentKind>()
    func grant(_ client:AgentKind) throws -> String { fatalError() }
    func revoke(_ client:AgentKind) throws { fatalError() }
    func start(localDirectory: URL) throws { fatalError() }
    func stop() {}
}

@main @MainActor enum DeviceFilters {
    static let fm = FileManager.default
    static let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
    static let out = URL(fileURLWithPath:CommandLine.arguments[1])
    static let a = "demo-air", b = "demo-lab", agent = "demo-air" + AgentKind.workbuddy.rawValue
    static let date = Calendar.current.startOfDay(for:Date()).addingTimeInterval(32400)
    static func main() throws {
        setbuf(stdout,nil)
        let original = CommandLine.arguments.contains("--source-check")
        let expected = URL(fileURLWithPath:original ? "original/.scratch/preview-home" : ".scratch/preview-home").standardizedFileURL.resolvingSymlinksInPath()
        let cwd = URL(fileURLWithPath:fm.currentDirectoryPath)
        let output = URL(fileURLWithPath:CommandLine.arguments.last!)
        let parent = original ? output.deletingLastPathComponent() : output
        precondition(home.path == expected.path && cwd.lastPathComponent.hasPrefix("wc-device-") &&
                     cwd.deletingLastPathComponent().path == parent.path)
        print("PASS isolated HOME",home.path)
        NSApplication.shared.setActivationPolicy(.prohibited)
        if original { try renderFixtures(); return }
        NSApp.applicationIconImage = NSImage(contentsOfFile:"Resources/icon.png")
        let defaults = UserDefaults(suiteName:"device-filter-" + UUID().uuidString)!
        let memory = MemoryAccess(defaults:defaults,service:NoServer(),clipboard:MemoryClipboard(board:{ fatalError() }))
        precondition(!memory.enabled)
        let m = AppModel(appearanceDefaults:defaults,memory:memory)
        let layout = LibraryLayout(root:home.appendingPathComponent("资料库甲"))
        try add(layout,a,"办公 Mac",.workbuddy,"门店回访计划","运营",0)
        precondition(layout.localStateDirectory.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"))
        // Mirror the reviewer: known device and local source, manual mode, no live import.
        let src = home.appendingPathComponent(".workbuddy/projects/Test")
        try fm.createDirectory(at:src,withIntermediateDirectories:true)
        try SyntheticFixture.make(.workbuddy,id:"test",text:"门店回访计划",date:date)
            .write(to:src.appendingPathComponent(SyntheticFixture.mixedID+".jsonl"))
        let store = LocalStateStore(directory:layout.localStateDirectory.appendingPathComponent(a))
        try store.savePreferences(LibraryPreferences(settings:LocalSettings(autoScanOnLaunch:false),deviceNameOverride:"办公 Mac"))
        UserDefaults.standard.set(true,forKey:"import."+SHA256Hex.hash(string:layout.root.path))
        m.testOpen(layout.root,delay:nil)
        idle(m)
        precondition(m.canArchive && !m.settings.autoScanOnLaunch && m.scanCount == 0)
        precondition(m.devices.count == 1 && m.summaries.count == 1 && m.loaded != nil)
        m.changeFilter(agent)
        idle(m)
        try show("01-open",m)
        try denied(layout.devicesDirectory) {
            refresh(m)
            precondition(!m.offline && m.indexed && m.summaries.count == 1 && m.filtered.count == 1)
            try show("02-denied",m)
            try show("03-denied-dark",m,dark:true)
            #if !DEVICE_OBSERVE
            precondition(m.deviceListIncomplete && m.cachedDeviceIDs == [a] && m.hint.isEmpty)
            precondition(m.devices.map(\.id) == [a] && m.filter == agent && m.loaded != nil)
            precondition(SearchScope(m).source == "办公 Mac（缓存） · WorkBuddy")
            #endif
        }
        refresh(m)
        precondition(m.devices.count == 1 && m.filter == agent && m.loaded != nil)
        try show("04-recovered",m)
        #if !DEVICE_OBSERVE
        precondition(!m.deviceListIncomplete && m.cachedDeviceIDs.isEmpty && SearchScope(m).source == "办公 Mac · WorkBuddy")
        print("PASS permission loss does not erase the selected source, recovery removes cached label")
        #endif
        try add(layout,b,"研究 Mac",.codex,"门店试点结论","运营",1)
        try add(layout,a,"办公 Mac",.codex,"库存核对","研发",2)
        refresh(m)
        precondition(m.devices.count == 2 && m.summaries.count == 3)
        m.project = "运营"
        m.days = 7
        m.keyword = "门店"
        m.search()
        idle(m)
        try denied(layout.deviceRecordFile(deviceID:a)) {
            refresh(m)
            try show("05-partial",m)
            try show("06-partial-narrow",m,width:720,dark:true)
            #if !DEVICE_OBSERVE
            precondition(m.deviceListIncomplete && m.cachedDeviceIDs == [a] && m.devices.count == 2)
            precondition(m.archivedAgents(on:a).count == 2 && m.counts[a] == 2)
            precondition(m.filtered.count == 1 && m.filtered[0].deviceID == a)
            precondition(SearchScope(m).source == "办公 Mac（缓存） · WorkBuddy")
            m.changeFilter(b)
            idle(m)
            precondition(SearchScope(m).source == "研究 Mac" && m.filtered.count == 1 && m.selected?.deviceID == b)
            m.changeFilter(a + AgentKind.codex.rawValue)
            precondition(m.groups.isEmpty && m.selected == nil && m.loaded == nil)
            try show("07-empty-query",m,width:720)
            SearchScope(m).broaden(m)
            idle(m)
            precondition(m.filter.isEmpty && m.filtered.count == 2 && m.project == "运营" && m.days == 7 && m.keyword == "门店")
            m.project = "不存在"
            precondition(m.groups.isEmpty)
            SearchScope(m).broaden(m)
            idle(m)
            precondition(m.project.isEmpty && m.days == 0 && m.filtered.count == 2 && m.keyword == "门店")
            SearchScope(m).broaden(m)
            m.search()
            idle(m)
            precondition(m.keyword.isEmpty && m.filtered.count == 3)
            print("PASS partial device read, switch scope, empty state, clear source then project/date then query")
            try keys(m)
            #endif
        }
        refresh(m)
        #if !DEVICE_OBSERVE
        try regression(m,layout)
        #endif
        print("FINISHED")
    }

    static func idle(_ m:AppModel) {
        let deadline = Date().addingTimeInterval(15)
        repeat {
            RunLoop.main.run(until:Date().addingTimeInterval(0.025))
            precondition(Date() < deadline,"timeout")
        } while !(m.idleForTest && !m.preparingLibrary && !m.busy && !m.opening && !m.searching)
    }
    static func refresh(_ m:AppModel) { m.refresh(); idle(m) }
    static func denied(_ url:URL,_ action:() throws -> Void) throws {
        precondition(url.path.hasPrefix(home.path + "/"))
        let mode = (try fm.attributesOfItem(atPath:url.path)[.posixPermissions] as! NSNumber).uint16Value
        precondition(chmod(url.path,0) == 0)
        defer { precondition(chmod(url.path,mode) == 0) }
        precondition(access(url.path,R_OK) != 0)
        try action()
    }
    static func add(_ layout:LibraryLayout,_ device:String,_ name:String,_ kind:AgentKind,_ title:String,_ project:String,_ index:Int) throws {
        func put(_ data:[String:Any],_ url:URL) throws -> String {
            try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            let bytes = try JSONSerialization.data(withJSONObject:data)
            try bytes.write(to:url)
            return SHA256Hex.hash(data:bytes)
        }
        let stamp = Int((date.timeIntervalSince1970 - Double(index * 300))*1000)
        _ = try put(["id":device,"name":name,"firstSeenAt":stamp,"lastWriteAt":stamp,"appVersion":"demo"],layout.deviceRecordFile(deviceID:device))
        let origin = "trial-" + String(index)
        let id = FixtureArchive.sessionID(device:device,agent:kind,origin:origin)
        let folder = layout.sessionDirectory(deviceID:device,deviceName:name,agent:kind,folderName:FixtureArchive.folderName(device:device,agent:kind,origin:origin))
        let v = folder.appendingPathComponent("versions/00000001")
        let lines:[[String:Any]] = [["id":"q","role":"user","text":title,"sentAt":stamp,"attachments":[]],
                                    ["id":"r","role":"assistant","text":"请在周四回访，记录反馈。","sentAt":stamp,"attachments":[]]]
        let event = try put(["id":id,"source":kind.rawValue,"originSessionID":origin,"title":title,"messages":lines,
            "order":["q","r"],"markers":[:],"toolCalls":[],"fileChanges":[],"issues":[],"redactionCount":0,"isOriginDeleted":false,"completeness":"complete"],v.appendingPathComponent("events/session.json"))
        var hashes = ["events/session.json":event]
        for leaf in ["conversation.md","HANDOFF.md"] {
            let data = Data(title.utf8)
            try data.write(to:v.appendingPathComponent(leaf))
            hashes[leaf] = SHA256Hex.hash(data:data)
        }
        let digest = try put(["schema":1,"sessionID":id,"originSessionID":origin,"deviceID":device,"source":kind.rawValue,
                              "title":title,"preview":title,"lastMessageAt":stamp,"project":project,"version":1,"messageCount":2,"files":hashes],v.appendingPathComponent("manifest.json"))
        _ = try put(["version":1,"digest":digest,"title":title],folder.appendingPathComponent("current.json"))
    }

    static func host(_ m:AppModel,width:CGFloat=1000,dark:Bool=false) -> NSWindow {
        m.sidebarHidden = false
        m.appearance = dark ? .dark : .light
        m.appearance.apply()
        let rect = CGRect(x:0,y:0,width:width,height:650)
        let w = NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        w.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        w.contentView = NSHostingView(rootView:RootView().environmentObject(m).environment(\.locale,Locale(identifier:"zh_CN")))
        RunLoop.main.run(until:Date().addingTimeInterval(0.38))
        precondition(!w.isVisible && !w.isKeyWindow && w.contentView?.bounds.size == rect.size)
        return w
    }
    static func show(_ name:String,_ m:AppModel,width:CGFloat=1000,dark:Bool=false) throws {
        let w = host(m,width:width,dark:dark)
        let v = w.contentView!
        v.layoutSubtreeIfNeeded()
        let bitmap = v.bitmapImageRepForCachingDisplay(in:v.bounds)!
        v.cacheDisplay(in:v.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent(name+".png"))
        w.contentView = nil
        let matched = m.filter.isEmpty || m.devices.contains { device in device.id == m.filter ||
            m.archivedAgents(on:device.id).contains { m.filter == device.id + $0.rawValue } }
        print(name,"rows",m.summaries.count,"devices",m.devices.map(\.id),"selected",m.filter,"matches",m.filtered.count,"entry",matched,"indexed",m.indexed,"offline",m.offline,"hint",m.hint.debugDescription)
    }

    #if !DEVICE_OBSERVE
    static func keys(_ m:AppModel) throws {
        m.changeFilter(a)
        idle(m)
        precondition(m.filtered.count == 2)
        let w = host(m,width:720)
        defer { w.contentView = nil }
        precondition(m.sidebarHidden)
        m.sidebarHidden = false
        RunLoop.main.run(until:Date().addingTimeInterval(0.2))
        m.focusSearch = UUID()
        RunLoop.main.run(until:Date().addingTimeInterval(0.2))
        precondition(m.sidebarHidden && w.firstResponder is NSTextView)
        func send(_ code:UInt16,_ text:String) {
            precondition(!w.isVisible && !w.isKeyWindow)
            let flags:NSEvent.ModifierFlags = code == 36 ? [] : [.function,.numericPad]
            let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:w.windowNumber,context:nil,characters:text,charactersIgnoringModifiers:text,isARepeat:false,keyCode:code)!
            w.sendEvent(event)
            RunLoop.main.run(until:Date().addingTimeInterval(0.2))
            idle(m)
        }
        send(36,"\r")
        precondition(w.firstResponder is SessionKeys.Responder && m.selected == m.filtered[0])
        send(125,"\u{f701}")
        precondition(m.selected == m.filtered[1] && m.loaded != nil)
        send(126,"\u{f700}")
        precondition(m.selected == m.filtered[0] && m.filter == a)
        print("PASS 720: source pane -> search -> Return -> Down -> Up stays inside the cached device")
    }

    static func regression(_ m:AppModel,_ layout:LibraryLayout) throws {
        precondition(m.cachedDeviceIDs.isEmpty && !m.deviceListIncomplete)
        let record = layout.deviceRecordFile(deviceID:b)
        let away = home.appendingPathComponent("暂存设备")
        let folder = m.summaries.first { $0.deviceID == b }!.folder
        m.changeFilter(b + AgentKind.codex.rawValue)
        try fm.moveItem(at:record,to:away)
        refresh(m)
        precondition(!m.deviceListIncomplete && m.cachedDeviceIDs == [b] && m.filtered.count == 1)
        precondition(SearchScope(m).source == "研究 Mac（缓存） · Codex")
        try show("08-metadata-away",m)
        try fm.moveItem(at:away,to:record)
        refresh(m)
        precondition(m.devices.count == 2 && m.cachedDeviceIDs.isEmpty && m.selected?.deviceID == b)
        print("PASS metadata disappears while cached session remains; restored without duplicate")
        let hold = home.appendingPathComponent("暂存会话")
        try fm.moveItem(at:folder,to:hold)
        refresh(m)
        let probe = ArchiveReader(layout:layout)
        let inventory = probe.inventory()
        print("REMOVAL",m.filter,m.filtered.count,m.counts[b] as Any,"devices",m.devices.map(\.id),"catalog",m.summaries.count,
              "complete",inventory.complete,"parent",inventory.parents.contains(folder.deletingLastPathComponent().standardizedFileURL.path),
              "missing",probe.confirmedMissing(folder,enumerated:true),"device list incomplete",m.deviceListIncomplete,"hint",m.hint)
        precondition(m.filter == b && m.filtered.isEmpty && m.counts[b] == nil)
        try denied(layout.devicesDirectory) {
            refresh(m)
            precondition(m.filter == b && m.devices.count == 2 && m.deviceListIncomplete)
        }
        try fm.moveItem(at:record,to:away)
        refresh(m)
        precondition(m.filter.isEmpty && m.devices.map(\.id) == [a] && m.filtered.count == 2)
        precondition(m.cachedDeviceIDs.isEmpty && !m.deviceListIncomplete)
        try show("09-removed",m)
        try fm.moveItem(at:hold,to:folder)
        try fm.moveItem(at:away,to:record)
        refresh(m)
        precondition(m.filter.isEmpty && m.filtered.count == 3 && m.devices.count == 2)
        m.changeFilter(b)
        idle(m)
        precondition(m.filtered.count == 1 && m.selected?.deviceID == b)
        print("PASS confirmed removal: client -> device -> all, then explicit re-selection on return")

        let other = LibraryLayout(root:home.appendingPathComponent("资料库乙"))
        try add(other,a,"乙库办公机",.codex,"独立任务","乙库",4)
        m.keyword = "门店"; m.search(); m.project = "运营"; m.days = 7
        try denied(layout.devicesDirectory) {
            refresh(m)
            precondition(m.deviceListIncomplete && m.cachedDeviceIDs == [a,b])
            let gate = DispatchSemaphore(value:0)
            m.testHoldCatalog(gate)
            m.refresh()
            m.testOpen(other.root,delay:nil)
            gate.signal()
            idle(m)
            precondition(m.root == other.root && m.filter.isEmpty && m.keyword.isEmpty && m.days == 0 && m.project.isEmpty)
            precondition(m.cachedDeviceIDs.isEmpty && !m.deviceListIncomplete && m.devices.map(\.name) == ["乙库办公机"])
            precondition(m.summaries.count == 1 && m.selected?.deviceName == "乙库办公机" && m.loaded?.session.title == "独立任务")
            try show("10-switch",m)
        }
        print("PASS queued refresh from old library ignored even with reused device ID")

        let empty = LibraryLayout(root:home.appendingPathComponent("空库"))
        try fm.createDirectory(at:empty.devicesDirectory,withIntermediateDirectories:true)
        m.testOpen(empty.root,delay:nil)
        idle(m)
        precondition(m.devices.isEmpty && m.summaries.isEmpty && m.filter.isEmpty && m.selected == nil && m.loaded == nil)
        precondition(!m.deviceListIncomplete && m.cachedDeviceIDs.isEmpty)
        try denied(empty.devicesDirectory) {
            refresh(m)
            precondition(m.devices.isEmpty && EmptyState.resolve(m,filtered:false) == .devicesUnavailable)
            try show("11-denied-empty",m)
        }
        refresh(m)
        precondition(EmptyState.resolve(m,filtered:false) == .browseOnly && m.devices.isEmpty)
        try fm.moveItem(at:empty.devicesDirectory,to:home.appendingPathComponent("移走空目录"))
        refresh(m)
        precondition(!m.deviceListIncomplete && m.devices.isEmpty)
        print("PASS empty, unreadable, restored empty and never populated directories remain distinct")

        let noIndex = LibraryLayout(root:home.appendingPathComponent("仅标题"))
        try add(noIndex,b,"离线机",.codex,"回访草案","项目",5)
        let path = noIndex.localStateDirectory.appendingPathComponent(a).appendingPathComponent("index-visible-102.sqlite")
        precondition(path.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"))
        try fm.createDirectory(at:path,withIntermediateDirectories:true)
        m.testOpen(noIndex.root,delay:nil)
        idle(m)
        m.changeFilter(b); m.keyword = "回访"; m.search()
        idle(m)
        precondition(m.titleOnly && m.filtered.count == 1)
        try denied(noIndex.devicesDirectory) {
            refresh(m)
            precondition(m.filtered.count == 1 && m.filter == b && m.cachedDeviceIDs == [b])
        }
        refresh(m)
        precondition(m.filtered.count == 1 && m.cachedDeviceIDs.isEmpty && m.scanCount == 0)
        print("PASS no index: title-only read preserves filter and query, no archive request")
    }
    #endif
}
