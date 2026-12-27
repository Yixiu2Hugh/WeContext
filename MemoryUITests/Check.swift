import SwiftUI
import SyncCore

private final class FixtureServer: MemoryServing {
    let endpoint = "http://127.0.0.1:19327/mcp"
    var authorized = Set<AgentKind>()
    var handshakes = Set<AgentKind>()
    var reads = 0
    var connected: Set<AgentKind> { reads += 1; return handshakes }
    var events = [URL?]()
    var onGrant: (() throws -> Void)?
    var failing = false

    func grant(_ client: AgentKind) throws -> String {
        if failing { throw CocoaError(.fileWriteNoPermission) }
        try onGrant?()
        authorized.insert(client)
        handshakes.remove(client)
        return "fixture-" + client.rawValue
    }

    func revoke(_ client: AgentKind) throws {
        if failing { throw CocoaError(.fileWriteNoPermission) }
        authorized.remove(client)
        handshakes.remove(client)
    }

    func start(localDirectory: URL) throws {
        if failing { throw POSIXError(.EADDRINUSE) }
        events.append(localDirectory)
    }

    func stop() { events.append(nil); handshakes.removeAll() }
}

@main @MainActor enum MemoryCheck {
    static func check(_ condition: Bool, _ name: String) {
        precondition(condition, name)
        print("PASS " + name)
    }

    static func wait(_ until: () -> Bool) {
        let end = Date().addingTimeInterval(8)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(until())
    }

    static func main() throws {
        setbuf(stdout, nil)
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        precondition(CommandLine.arguments.last == "--memory-offscreen")
        precondition(home == URL(fileURLWithPath: ".scratch/preview-home").standardizedFileURL.resolvingSymlinksInPath())
        NSApplication.shared.setActivationPolicy(.prohibited)
        let defaults = UserDefaults(suiteName: "MemoryCheck." + UUID().uuidString)!
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = MemoryClipboard { board }
        let server = FixtureServer()
        let access = MemoryAccess(defaults: defaults, service: server, clipboard: clipboard)
        let model = AppModel(appearanceDefaults: defaults, memory: access)
        let cloud = home.appendingPathComponent(UUID().uuidString)
        let legacy = cloud.appendingPathComponent("微盛·AI对话记录同步管家")
        let fresh = cloud.appendingPathComponent("WeContext")
        check(productName == "WeContext" && AppModel.cloudLibrary(in: cloud, current: nil).path == fresh.path, "new library")
        for folder in [legacy, fresh] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        check(AppModel.cloudLibrary(in: cloud, current: nil).path == legacy.path &&
              AppModel.cloudLibrary(in: cloud, current: fresh).path == fresh.path, "legacy and current paths")
        access.show()
        access.setEnabled(true)
        check(!access.enabled && !access.running, "no library")
        model.testOpen(legacy, delay: nil)
        wait { model.idleForTest }
        check(!access.enabled && server.events.isEmpty && access.directory != nil, "default off")
        server.failing = true
        access.setEnabled(true)
        check(!access.running && access.failure.contains("19327"), "occupied port")
        server.failing = false
        access.start()
        server.failing = true
        access.grant(.codex, rotating: false)
        check(!access.running && !access.canCopy(.codex) && access.notice.contains("未能保存"), "failed grant stops service")
        server.failing = false
        access.setEnabled(true)
        check(access.running && server.events.last!?.path == LibraryLayout(root: legacy).localStateDirectory.appendingPathComponent(model.device.id).path, "retry with ready directory")
        for client in AgentKind.allCases {
            clipboard.clear()
            let before = board.changeCount
            let fields = MemoryField.fields(for: client)
            access.copy(.entry, for: client)
            access.copy(fields[0], for: client)
            check(!access.canCopy(client) && board.changeCount == before, "unauthorized " + client.rawValue)
            access.grant(client, rotating: false)
            check(access.canCopy(client) && board.changeCount == before && access.connected.isEmpty, "explicit grant only")
            var parts = [String]()
            for field in fields {
                access.copy(field, for: client)
                parts.append(board.string(forType: .string)!)
                check(board.types!.contains(.init("org.nspasteboard.ConcealedType")) &&
                      board.types!.contains(.init("org.nspasteboard.TransientType")), "sensitive markers")
            }
            try parts.joined(separator: "\n").write(to: home.appendingPathComponent(client.rawValue), atomically: true, encoding: .utf8)
            let previous = board.changeCount
            access.copy(.entry, for: client)
            if client == .workbuddy {
                check(fields == [.json] && MemoryField.copyOptions(for: client) == [.json, .entry], "WorkBuddy copy actions")
                check(board.changeCount != previous && board.types!.contains(.init("org.nspasteboard.ConcealedType")) &&
                      board.types!.contains(.init("org.nspasteboard.TransientType")), "protected entry")
                try board.string(forType: .string)!.write(to: home.appendingPathComponent("entry"), atomically: true, encoding: .utf8)
            } else {
                check(board.changeCount == previous && MemoryField.copyOptions(for: client) == fields, "reject entry " + client.rawValue)
            }
        }
        server.handshakes = [.codex]
        access.refresh()
        check(access.connected == [.codex], "handshake")
        access.grant(.codex, rotating: false)
        check(access.connected == [.codex], "no implicit rotation")
        access.grant(.codex, rotating: true)
        check(access.connected.isEmpty, "rotation")
        server.failing = true
        access.revoke(.codex)
        check(!access.enabled && !access.running && access.notice.contains("失败"), "failed revoke")
        server.failing = false
        access.setEnabled(true)
        access.revoke(.codex)
        check(!access.canCopy(.codex) && access.authorized.count == 3, "independent revoke")
        access.grant(.workbuddy, rotating: true)
        access.copy(.json, for: .workbuddy)
        access.hide()
        let reads = server.reads
        access.refresh()
        access.show()
        check(server.reads == reads + 1 && board.string(forType: .string) == nil && !access.canCopy(.workbuddy), "dismiss clears secrets and pauses polling")
        check(clipboard.copy("fixture", lifetime: .milliseconds(25)), "timer copy")
        wait { board.string(forType: .string) == nil }
        check(clipboard.copy("fixture") && board.setString("replacement", forType: .string), "overwrite")
        clipboard.clear()
        check(board.string(forType: .string) == "replacement", "preserve overwrite")
        model.choosing = true
        check(!access.running && access.directory == nil, "stop before choosing")
        model.choosing = false
        check(access.running, "cancel switch")
        model.testOpen(fresh, delay: nil)
        check(!access.running && server.events.last! == nil, "stop before switch")
        wait { model.idleForTest }
        check(!access.running && !access.enabled && server.events.last! == nil, "new library requires independent consent")
        let prior = LibraryLayout(root: legacy).localStateDirectory.appendingPathComponent(model.device.id)
        access.connect(.codex, copying: .toml, rotating: true, confirmedDirectory: prior)
        check(!access.enabled && !access.running && server.events.last! == nil && access.notice.contains("已切换"), "stale library prompt rejected")
        access.setEnabled(true)
        check(access.running && server.events.last!?.path == LibraryLayout(root: fresh).localStateDirectory.appendingPathComponent(model.device.id).path, "switch to new directory")
        access.setDirectory(nil)
        let restored = MemoryAccess(defaults: defaults, service: server, clipboard: clipboard)
        restored.setDirectory(home)
        check(!restored.running && !restored.enabled, "no inherited service on another directory")
        restored.setDirectory(LibraryLayout(root: fresh).localStateDirectory.appendingPathComponent(model.device.id))
        check(restored.running, "restore explicit opt-in")
        server.handshakes = [.workbuddy]
        for (name, width, dark, client) in [("quick", 820, false, AgentKind.workbuddy), ("compact", 470, false, .workbuddy), ("light", 740, false, .workbuddy), ("merge", 420, true, .workbuddy), ("dark", 740, true, .codex), ("narrow", 430, false, .doubao), ("work", 740, true, .doubaoWork), ("off", 740, false, .workbuddy)] {
            if name == "off" { restored.setEnabled(false) }
            restored.show()
            if name == "quick" {
                restored.revoke(client)
                restored.setEnabled(false)
            }
            if name == "light" { restored.connect(client, copying: .entry, rotating: false) }
            if name == "work" || name == "merge" { restored.grant(client, rotating: true) }
            if name == "dark" {
                server.handshakes = [.workbuddy]
                restored.refresh()
            }
            var sheet = MemorySheet(access: restored, initialClient: client)
            if name != "quick" { sheet.availableWidth = CGFloat(width) }
            let host = NSHostingView(rootView: sheet.environment(\.colorScheme, dark ? .dark : .light))
            let size = host.intrinsicContentSize
            print("Measured", name, size)
            check(size == CGSize(width: width, height: 592), "intrinsic sheet " + name)
            let frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            host.layoutSubtreeIfNeeded()
            check(!window.isVisible && host.bounds.width == frame.width, "offscreen " + name)
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "out/\(name).png"))
            if width <= 470 {
                func scrollView(in view: NSView) -> NSScrollView? {
                    if let scroll = view as? NSScrollView { return scroll }
                    return view.subviews.compactMap { scrollView(in: $0) }.first
                }
                guard let scroll = scrollView(in: host), let document = scroll.documentView else {
                    preconditionFailure("Missing narrow scroll view")
                }
                check(document.bounds.width <= scroll.bounds.width + 1, name + " fits without horizontal scrolling")
                guard name == "merge" else { continue }
                let clip = scroll.contentView
                let bottom = document.isFlipped ? document.bounds.maxY - clip.bounds.height : document.bounds.minY
                clip.scroll(to: NSPoint(x: 0, y: bottom))
                scroll.reflectScrolledClipView(clip)
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                check(abs(clip.bounds.minY - bottom) < 2, "narrow actions reachable")
                host.layoutSubtreeIfNeeded()
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "out/merge-actions.png"))
            }
        }
        check(!restored.running && !MemoryAccess(defaults: defaults, service: server).enabled, "persist off")
        if ProcessInfo.processInfo.environment["WECONTEXT_SHEET_ONLY"] == "1" {
            print("PASS memory sheet layout")
            return
        }
        let quick = FixtureServer()
        let flow = MemoryAccess(defaults: defaults, service: quick, clipboard: clipboard)
        flow.setDirectory(home)
        flow.connect(.workbuddy, copying: .entry, rotating: false)
        check(!flow.running, "hidden quick connect blocked")
        flow.show()
        flow.connect(.codex, copying: .entry, rotating: false)
        check(!flow.enabled, "wrong client cannot start service")
        quick.failing = true
        let beforeFailure = board.changeCount
        flow.connect(.codex, copying: .toml, rotating: false)
        check(!flow.running && flow.authorized.isEmpty && board.changeCount == beforeFailure, "failed startup grants and copies nothing")
        flow.setEnabled(false)
        quick.failing = false
        for (client, field) in [(AgentKind.workbuddy, MemoryField.entry), (.codex, .toml), (.doubao, .url), (.doubaoWork, .url), (.workbuddy, .json)] {
            flow.connect(client, copying: field, rotating: field == .json)
            let expected = try field.value(endpoint: quick.endpoint, token: "fixture-" + client.rawValue)
            check(flow.running && flow.canCopy(client) && board.string(forType: .string) == expected, "quick connect " + client.rawValue)
            let generation = board.changeCount
            flow.connect(client, copying: field, rotating: false)
            check(board.changeCount == generation && flow.connected.isEmpty, "no implicit renewal or handshake")
        }
        flow.setEnabled(false)
        check(board.string(forType: .string) == nil, "quick connect cleanup")
        try RecallPayload.archive.write(to: home.appendingPathComponent("export.zip"))
        try RecallPayload.markdown.write(to: home.appendingPathComponent("payload.md"))
        let fm = FileManager.default
        let codex = RecallInstall(client: .codex)
        let skill = home.appendingPathComponent(codex.skill)
        let config = home.appendingPathComponent(codex.config)
        func rejected(_ name: String, _ body: () throws -> Void) {
            do { try body(); preconditionFailure(name) } catch { print("PASS " + name) }
        }
        let generation = board.changeCount
        flow.recall(.codex, action: .skill, confirmedDirectory: home)
        check(codex.installed() && quick.authorized.count == 4 && !flow.enabled, "skill only preserves old grants")
        flow.checkRecall(.workbuddy)
        check(flow.notice.contains("公共目录") && flow.connected.isEmpty, "shared discovery independent of connection")
        flow.recall(.codex, action: .setup, confirmedDirectory: home)
        check(!fm.fileExists(atPath: config.path) && board.changeCount == generation, "no reset or clipboard")
        flow.copyRecall()
        check(board.string(forType: .string) == String(decoding: RecallPayload.markdown, as: UTF8.self), "private board recall")
        flow.forget()
        try codex.remove(skillOnly: true)
        try fm.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: skill, withDestinationURL: config)
        rejected("deny symlink") { try codex.install(endpoint: quick.endpoint, grant: nil) }
        try fm.removeItem(at: skill)
        try RecallPayload.markdown.write(to: skill)
        try codex.install(endpoint: quick.endpoint, grant: nil)
        rejected("never remove unmanaged match") { try codex.remove(skillOnly: true) }
        try fm.removeItem(at: skill)
        flow.revoke(.codex)
        quick.onGrant = { try Data("concurrent".utf8).write(to: config) }
        flow.recall(.codex, action: .setup, confirmedDirectory: home)
        let concurrent = try Data(contentsOf: config)
        check(concurrent == Data("concurrent".utf8) && !codex.installed() && !flow.enabled && quick.authorized.count == 3 && !quick.authorized.contains(.codex), "rollback on concurrent edit")
        quick.onGrant = nil
        let project = #"[projects."/Users/fixture/My Project.v1"]"#
        let trust = #"trust_level = "trusted""#
        let valid = project + " # keep\n" + trust + "\n"
        let conflicts = [
            "x = [1 2]", "x = {a=1, 'a'=2}", "x = {a=1,}", "x = [1,,2]",
            "[[skills.config]]\na = 1\na = 2", "[skills.config]\n[[skills.config]]",
            "['mcp_servers'.'WeContext'.http_headers]", "mcp_servers.wecontext.url = 'x'",
            "mcp_servers = {other={}}", #"[mcp_servers."\u0077econtext"]"#,
            "['mcp_servers']\n'wecontext' = {}", "['projects'.'/tmp/../a']",
            "# comment\r\n[mcp_servers.wecontext]\r\n", "[mcp_servers.wecontext]\n", "x = [",
            "x = 1\nx = 2", "[[tables]]", valid + project, valid + trust,
            valid + "[mcp_servers.wecontext]", valid + #"[mcp_servers."wecontext"]"#,
            "projects = true\n" + valid, valid + "[projects]\nfoo = 1\n[projects]",
            #"[projects."/Users/fixture/broken]"#, project + " trailing",
            #"[projects."/Users/fixture/\u0041"]"#, #"[projects."relative"]"#,
            #"[projects."/Users/fixture/a"].bad"#, valid + "[mcp_servers]\nwecontext = true"
        ]
        for invalid in conflicts {
            let bytes = Data(invalid.utf8)
            try bytes.write(to: config)
            let before = try fm.attributesOfItem(atPath: config.path)
            rejected("unsafe TOML") { try codex.install(endpoint: quick.endpoint) { fatalError() } }
            let after = try fm.attributesOfItem(atPath: config.path)
            let unchanged = try Data(contentsOf: config)
            check(unchanged == bytes && before[.systemFileNumber] as? NSNumber == after[.systemFileNumber] as? NSNumber
                  && !fm.fileExists(atPath: skill.path), "conflict leaves both targets untouched")
        }
        let eventsBeforeRefusal = quick.events.count
        quick.onGrant = { fatalError("unexpected grant") }
        flow.recall(.codex, action: .setup, confirmedDirectory: home)
        check(flow.notice.contains("手动配置与移除") && flow.notice.contains("不重置授权")
              && !quick.authorized.contains(.codex) && quick.events.count == eventsBeforeRefusal && !flow.enabled,
              "actionable refusal before service start or grant")
        quick.onGrant = nil
        var fixture = """
        # retain
        model = 'fixture'
        args = ["a", '#', { k = [1, 2] }]
        list = [
          'a', # comment
          "[mcp_servers.wecontext]",
        ]
        [plugins."fixture@local.v2"]
        'quoted.key' = { enabled = true, nested = { label = 'a,b' } }

        """
        for n in 0..<112 {
            fixture += "[[skills.config]]\npath = '/fixture/\(n)'\nenabled = true\n"
        }
        for n in 0..<214 {
            fixture += "[projects.\"/fixture/中文 项目.v2/\(n)\"]\n" + trust + "\n"
        }
        fixture += "[mcp_servers.other]\ncommand = 'fixture' # no final newline"
        let original = Data(fixture.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        try original.write(to: config)
        setenv("CODEX_HOME", home.appendingPathComponent("elsewhere").path, 1)
        rejected("non-default CODEX_HOME") { try codex.install(endpoint: quick.endpoint) { fatalError() } }
        unsetenv("CODEX_HOME")
        try original.write(to: config)
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: config.path)
        rejected("read only config") { try codex.install(endpoint: quick.endpoint) { fatalError() } }
        try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: config.path)
        rejected("writable by others") { try codex.install(endpoint: quick.endpoint) { fatalError() } }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        flow.recall(.codex, action: .setup, confirmedDirectory: cloud)
        check(!codex.installed(), "stale confirmation")
        flow.recall(.codex, action: .setup, confirmedDirectory: home)
        check(codex.installed() && quick.authorized.count == 4 && flow.connected.isEmpty, "setup does not imply handshake")
        let merged = try Data(contentsOf: config)
        check(merged.starts(with: original), "Codex preserves original prefix")
        try merged.write(to: home.appendingPathComponent("merged.toml"))
        try RecallInstall(client: .codex).remove(skillOnly: false)
        let restoredBytes = try Data(contentsOf: config)
        check(restoredBytes == original && codex.installed(), "restore exact bytes separately")
        try restoredBytes.write(to: home.appendingPathComponent("restored.toml"))
        try codex.remove(skillOnly: true)
        check(!fm.fileExists(atPath: skill.path), "Codex removes managed skill separately")
        try codex.install(endpoint: quick.endpoint, grant: nil)
        try Data("user edit".utf8).write(to: skill)
        rejected("preserve edited skill") { try codex.remove(skillOnly: true) }
        let wb = RecallInstall(client: .workbuddy)
        let json = home.appendingPathComponent(wb.config)
        try fm.createSymbolicLink(at: json.deletingLastPathComponent(), withDestinationURL: home)
        rejected("deny directory symlink") { try wb.install(endpoint: quick.endpoint, grant: nil) }
        try fm.removeItem(at: json.deletingLastPathComponent())
        try fm.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: false)
        for invalid in [#"{"mcpServers":{"wecontext":{}}}"#, #"{"mcpServers":{},"mcpServers":{}}"#, #"{"mcpServers":{"a":{},}}"#] {
            try Data(invalid.utf8).write(to: json)
            rejected("unsafe JSON") { try wb.install(endpoint: quick.endpoint) { fatalError() } }
        }
        try fm.removeItem(at: json)
        try wb.install(endpoint: quick.endpoint) { "fixture" }
        try Data("user edit".utf8).write(to: json)
        rejected("preserve edited MCP") { try wb.remove(skillOnly: false) }
        for client in [AgentKind.doubao, .doubaoWork] {
            rejected("manual only") { try RecallInstall(client: client).install(endpoint: quick.endpoint, grant: nil) }
        }
    }
}
