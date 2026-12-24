import AppKit
import ApplicationServices
import Security
import SyncCore

@MainActor
enum Client {
    static func url(_ target: AgentKind) -> URL? {
        guard AgentKind.continuationTargets.contains(target) else { return nil }
        let codex = target == .codex
        let identifier = codex ? "com.openai.codex" : "com.tencent.workbuddy.mac"
        let team = codex ? "2DC432GLL2" : "FN2V63AD2J"
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return nil }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return nil }
        return url
    }

    static var canPaste: Bool { AXIsProcessTrusted() }

    static func requestAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    enum Outcome {
        case verified(String), unopened(String), empty(String), uncertain(String), interrupted(String), permission

        func message(_ agent: AgentKind, copy: () -> Bool) -> String {
            let name = agent == .codex ? "Codex" : "WorkBuddy"
            let reason: String, action: String
            switch self {
            case .verified(let text): return text
            case .unopened(let text):
                reason = text
                action = "请手动打开" + name + "，新建空白任务后粘贴。"
            case .empty(let text):
                reason = text
                action = "请在" + name + "手动新建空白任务后粘贴。"
            case .permission:
                reason = "WorkBuddy 预填需要辅助功能权限"
                action = "请在 WorkBuddy 新建空白任务后粘贴。"
            case .uncertain(let text), .interrupted(let text):
                reason = text
                action = "请先检查" + name + "草稿，仅在空白新任务中粘贴，避免重复。"
            }
            let copied = copy()
            if copied {
                switch self {
                case .empty, .uncertain, .permission:
                    return "已复制对话交接说明并打开" + name + "，若未新建任务并粘贴，可手动粘贴该说明继续对话"
                default: break
                }
            }
            let status = copied ? "已复制对话交接说明" : "复制失败，请点「复制说明」重试"
            return status + "。" + reason + "。" + (copied ? "" : "复制成功后，") + action
        }
    }

    @MainActor final class Clipboard {
        let board: NSPasteboard
        private(set) var generation: Int
        private var snapshot: String?
        init(_ board: NSPasteboard) {
            self.board = board
            generation = board.changeCount
            snapshot = board.string(forType: .string)
        }
        // changeCount only moves on a clear; another app's plain setString leaves it alone.
        var unchanged: Bool { board.changeCount == generation && board.string(forType: .string) == snapshot }

        // Only adopt generations returned by our own clear, never a later observation.
        func clearIfOwned() -> Bool {
            guard unchanged else { return false }
            generation = board.clearContents()
            snapshot = board.string(forType: .string)
            return unchanged
        }
        // WorkBuddyPaste writes the board itself; re-read only while our generation still holds.
        func adopt() -> Bool {
            guard board.changeCount == generation else { return false }
            snapshot = board.string(forType: .string)
            return true
        }
        func copy(_ text: String) -> Bool {
            clearIfOwned() && board.setString(text, forType: .string) && adopt()
                && snapshot?.utf8.elementsEqual(text.utf8) == true
        }
        func restore(_ saved: [NSPasteboardItem]) -> String {
            guard clearIfOwned() else { return "剪贴板已变化，已保留新内容。" }
            guard let copies = fresh(saved), copies.isEmpty || board.writeObjects(copies), adopt() else { return "原剪贴板未能恢复。" }
            return ""
        }
        // An item already written to a board throws on a second write, so always hand over new copies.
        private func fresh(_ saved: [NSPasteboardItem]) -> [NSPasteboardItem]? {
            var copies = [NSPasteboardItem]()
            for item in saved {
                let copy = NSPasteboardItem()
                var types = 0
                for type in item.types { if let data = item.data(forType: type), copy.setData(data, forType: type) { types += 1 } }
                guard types > 0 else { return nil }
                copies.append(copy)
            }
            return copies
        }
    }

    static func open(_ target: AgentKind, prompt: HandoffComposer.Prompt, paste: Bool, clipboard: Clipboard,
                     valid: @escaping () -> Bool, report: @escaping (Outcome) -> Void) {
        guard let app = url(target) else { report(.unopened("未找到或无法核实客户端")); return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let codex = paste && target == .codex
        var pending = true
        var launchTask: Task<Void, Never>?
        let complete: (NSRunningApplication?, Error?) -> Void = { running, error in
            DispatchQueue.main.async {
                guard pending else { return }
                pending = false
                guard error == nil, let running, running.bundleURL == app else {
                    report(.unopened("无法确认客户端已启动")); return
                }
                launchTask = Task { @MainActor in
                    for _ in 0..<60 {
                        guard valid(), !Task.isCancelled else { return }
                        if running.isTerminated { report(.unopened("客户端已退出，请重新打开后重试")); return }
                        if running.isFinishedLaunching && running.isActive && NSWorkspace.shared.frontmostApplication == running {
                            if !paste { report(.verified("已打开客户端。")); return }
                            if codex { report(.uncertain("Codex 已打开，无法核实新建和预填")); return }
                            guard AXIsProcessTrusted() else { report(.permission); return }
                            WorkBuddyPaste.attempt(running, text: prompt.text, clipboard: clipboard, valid: valid, report: report)
                            return
                        }
                        do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
                    }
                    report(.unopened("未确认客户端启动并激活，请先检查已有草稿"))
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            guard pending else { return }
            pending = false
            launchTask?.cancel()
            report(.unopened("启动超时，请先检查已有草稿"))
        }
        if codex {
            guard let link = HandoffComposer.codexURL(for: prompt),
                  NSWorkspace.shared.urlForApplication(toOpen: link)?.resolvingSymlinksInPath() == app.resolvingSymlinksInPath() else {
                pending = false
                report(.unopened("Codex 链接处理程序不匹配")); return
            }
            NSWorkspace.shared.open([link], withApplicationAt: app, configuration: config, completionHandler: complete)
        } else {
            NSWorkspace.shared.openApplication(at: app, configuration: config, completionHandler: complete)
        }
    }
}

@MainActor
enum WorkBuddyPaste {
    static func value(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &result) == .success else { return nil }
        return result
    }
    static func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let result = value(node, key), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }

    private static var busy = false
    static func attempt(_ target: NSRunningApplication, text: String, clipboard: Client.Clipboard, valid: @escaping () -> Bool, report: @escaping (Client.Outcome) -> Void) {
        guard !busy else { report(.interrupted("正在处理上一条说明")); return }
        busy = true
        Task {
            defer { busy = false }
            var verified = false, attempted = false
            let message = await run(target, text, clipboard, valid, { attempted = true }, { verified = true })
            guard valid() else { report(.interrupted("交接已取消")); return }
            report(verified ? .verified(message) : attempted ? .uncertain(message) : .empty(message))
        }
    }

    private struct Page {
        var state = WorkBuddyFlow.State()
        var tab, field, send: AXUIElement?
    }

    // Only the verified 5.13.2 preferences panel can coexist with a task.
    // Unknown roles, editable controls and incomplete trees fail closed.
    private static func preferences(_ window: AXUIElement) -> Bool {
        guard value(window,"AXMain") as? Bool == false,
              value(window,"AXFocused") as? Bool == false,
              value(window,"AXSubrole") as? String == "AXStandardWindow" else { return false }
        var proof = WorkBuddyFlow.Settings()
        var queue = [window], count = 0
        let keys = ["AXRole","AXChildren","AXDOMClassList"] as CFArray
        while let item = queue.popLast() {
            count += 1
            var array: CFArray?
            guard count < 350, AXUIElementCopyMultipleAttributeValues(item,keys,[],&array) == .success,
                  let fields = array as? [Any], fields.count == 3, let role = fields[0] as? String else { return false }
            let classes = (fields[2] as? [String] ?? []).joined(separator:" ").lowercased()
            var controls = [String]()
            if role == "AXButton" || role == "AXRadioButton" {
                controls = ["AXTitle","AXDescription"].compactMap { value(item,$0) as? String }
            }
            if role == "AXComboBox" {
                let hints = ["AXTitle","AXDescription","AXPlaceholderValue"].compactMap { value(item,$0) as? String }
                guard hints.contains("搜索设置项"), value(item,"AXExpanded") as? Bool == false,
                      value(item,"AXFocused") as? Bool == false else { return false }
            }
            guard proof.include(role,classes,controls) else { return false }
            if let children = fields[1] as? [AXUIElement] { queue += children }
            else if ["AXWindow","AXGroup","AXWebArea","AXTabGroup"].contains(role) { return false }
        }
        return proof.confirmed
    }

    private static func taskWindow(_ app: AXUIElement, _ windows: [AXUIElement]) -> AXUIElement? {
        guard !windows.isEmpty, windows.count <= 2, let front = element(app,"AXFocusedWindow"),
              windows.filter({ CFEqual(front,$0) }).count == 1, value(front,"AXMain") as? Bool == true,
              value(front,"AXMinimized") as? Bool == false,
              windows.allSatisfy({ CFEqual(front,$0) || preferences($0) }),
              let still = element(app,"AXFocusedWindow"), CFEqual(still,front) else { return nil }
        return front
    }

    // Hit test the actual AX control's centre for occlusion. No pointer events.
    private static func exposed(_ node: AXUIElement, in window: AXUIElement) -> Bool {
        var point = CGPoint.zero, size = CGSize.zero
        guard let rawPoint = value(node,"AXPosition"), let rawSize = value(node,"AXSize"),
              CFGetTypeID(rawPoint) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID(),
              AXValueGetValue(rawPoint as! AXValue,.cgPoint,&point), AXValueGetValue(rawSize as! AXValue,.cgSize,&size),
              size.width > 0, size.height > 0 else { return false }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x + size.width/2),
                  Float(point.y + size.height/2),&hit) == .success, let hit,
              let owner = element(hit,"AXWindow"), CFEqual(owner,window) else { return false }
        var cursor = hit
        for _ in 0..<65 {
            if CFEqual(cursor,node) { return true }
            guard let parent = element(cursor,"AXParent") else { break }
            cursor = parent
        }
        return false
    }

    private static func blank(_ field: AXUIElement) -> Bool {
        guard let content = value(field,"AXValue") as? String else { return false }
        var queue = value(field,"AXChildren") as? [AXUIElement] ?? []
        var leaves = [String](), count = 0
        while let item = queue.popLast() {
            count += 1
            guard count <= 12 else { return false }
            switch value(item,"AXRole") as? String {
            case "AXGroup":
                guard let children = value(item,"AXChildren") as? [AXUIElement] else { return false }
                queue += children
            case "AXStaticText":
                guard let leaf = value(item,"AXValue") as? String else { return false }
                leaves.append(leaf)
            default: return false
            }
        }
        return (content.isEmpty && leaves.isEmpty) || WorkBuddyFlow.slateBlank(content,leaves)
    }

    private static func inspect(_ window: AXUIElement, app: AXUIElement, expected: String) -> Page {
        var page = Page()
        let focus = element(app, "AXFocusedUIElement")
        var stack: [(AXUIElement,Int,AXUIElement?)] = [(window,0,nil)]
        var count = 0, webAreas = 0
        var fieldRoot: AXUIElement?, sendRoot: AXUIElement?
        var fields = [AXUIElement](), tabs = [AXUIElement](), buttons = [AXUIElement]()
        let keys = ["AXRole","AXChildren","AXDOMClassList","AXSubrole"] as CFArray
        while let (node, depth, ancestor) = stack.popLast() {
            count += 1
            guard count < 3000, depth < 65 else { return Page() }
            var array: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, keys, [], &array) == .success,
                  let items = array as? [Any], items.count == 4, let role = items[0] as? String else { return Page() }
            let classes = (items[2] as? [String] ?? []).joined(separator: " ").lowercased()
            let tokens = Set(classes.split(separator:" ").map(String.init))
            if role == "AXWebArea" { webAreas += 1 }
            let root = ancestor ?? (tokens.isDisjoint(with: ["wb-home-composer","wb-home-composer__input-slot","wb-home-route__input-box"]) ? nil : node)
            if !tokens.isDisjoint(with:["cr-message-list","cr-message-list-viewport","conversation-timeline","cr-message-item","conversation-detail","cr-message-list--virtual-anchored"]) {
                page.state.history = true
            }
            let sub = items[3] as? String ?? ""
            if ["AXSheet","AXDialog","AXPopover","AXMenu"].contains(role) || sub == "AXDialog" {
                page.state.wrongFocus = true
                return page
            }
            if ["AXRadioButton","AXTab","AXButton","AXTabButton"].contains(role) {
                let name = (value(node,"AXTitle") as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? value(node,"AXDescription") as? String ?? ""
                if ["新建任务","New Task","New task"].contains(name),
                   tokens.contains("conversation-list-tab-button") {
                    tabs.append(node)
                }
                if role == "AXButton" && (classes.contains("cr-send-button") || ["发送","发送消息","Send","Send message"].contains(name)) {
                    buttons.append(node); sendRoot = root
                }
                if ["移除附件","删除附件","移除文件","删除文件","Remove attachment","Remove file"].contains(where: name.hasPrefix) { page.state.occupied = true }
            }
            if ["attachment-item","file-chip","attachment-chip","image-preview","file-preview","send-button--stop","send-button--sending"].contains(where: classes.contains) {
                page.state.occupied = true
            }
            if ["AXTextArea","AXTextField","AXComboBox","AXSearchField"].contains(role) {
                let hint = (value(node,"AXPlaceholderValue") as? String ?? "").lowercased()
                if sub == "AXSearchField" || hint.contains("搜索") || hint.contains("search") || classes.contains("search") {
                    page.state.wrongFocus = true
                } else if role == "AXTextArea" || classes.contains("prosemirror") || classes.contains("tiptap") || value(node,"AXMultiline") as? Bool == true {
                    fields.append(node); fieldRoot = root
                } else { page.state.wrongFocus = true }
                continue
            }
            if ["AXStaticText","AXImage","AXLink"].contains(role) { continue }
            for child in items[1] as? [AXUIElement] ?? [] { stack.append((child, depth+1, root)) }
        }
        guard webAreas == 1, tabs.count == 1, let tab = tabs.first,
              let owner = element(tab,"AXWindow"), CFEqual(owner,window),
              let tabClasses = value(tab,"AXDOMClassList") as? [String] else { return page }
        page.tab = tab
        let active = tabClasses.contains("active")
        page.state.selected = (value(tab,"AXSelected") as? Bool ?? active) && active
        if fields.count > 1 || buttons.count > 1 { page.state.wrongFocus = true; return page }
        guard let field = fields.first, let content = value(field,"AXValue") as? String else {
            if !fields.isEmpty || !buttons.isEmpty { page.state.selected = nil }
            return page
        }
        page.field = field
        if !blank(field) { page.state.occupied = true }
        guard let button = buttons.first, let enabled = value(button,"AXEnabled") as? Bool,
              value(field,"AXEnabled") as? Bool == true, let owner = element(field,"AXWindow"), CFEqual(owner,window)
        else { page.state.selected = nil; return page }
        guard let sendWindow = element(button,"AXWindow"), CFEqual(sendWindow,window) else { return Page() }
        if let fieldRoot, let sendRoot, CFEqual(fieldRoot,sendRoot),
           let parentWindow = element(fieldRoot,"AXWindow"), CFEqual(parentWindow,window) {
            page.state.homeComposer = true
        }
        page.send = button
        page.state.editor = true
        page.state.focused = focus.map { CFEqual($0,field) } == true && value(field,"AXFocused") as? Bool == true
        page.state.occupied = page.state.occupied || enabled
        page.state.matches = enabled && content.utf8.elementsEqual(expected.utf8)
        return page
    }

    private static func run(_ target: NSRunningApplication, _ text: String, _ clipboard: Client.Clipboard, _ valid: () -> Bool, _ attempted: () -> Void, _ verified: () -> Void) async -> String {
        let uncertain = "未确认 WorkBuddy 预填结果"
        guard target.bundleIdentifier == "com.tencent.workbuddy.mac", let url = target.bundleURL,
              Bundle(url: url)?.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String == "5.13.2"
        else { return "无法核实 WorkBuddy 5.13.2" }
        let app = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.35)
        func active() -> Bool { valid() && target.isActive && NSWorkspace.shared.frontmostApplication == target && !target.isTerminated }
        var flow = WorkBuddyFlow(), window: AXUIElement?, editor: AXUIElement?
        let deadline = ContinuousClock.now + .seconds(12)
        var enabledAX = false
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(140))
            guard valid() else { return "交接已取消" }
            var page = Page()
            page.state.trusted = AXIsProcessTrusted()
            page.state.active = active()
            if page.state.active && page.state.trusted {
                if !enabledAX {
                    AXUIElementSetAttributeValue(app,"AXManualAccessibility" as CFString,kCFBooleanTrue)
                    enabledAX = true
                }
                let windows = value(app,"AXWindows") as? [AXUIElement] ?? []
                if let w = taskWindow(app,windows) {
                    if let window, !CFEqual(window,w) { return "窗口已切换" }
                    window = w
                    page = inspect(w,app:app,expected:text)
                    if let editor, let field = page.field, !CFEqual(editor,field) { return "编辑器已切换" }
                    if page.state.confirmed { editor = page.field }
                    page.state.windows = 1
                } else { page.state.windows = windows.count }
                if !active() { return "已切换应用" }
            }
            switch flow.next(page.state) {
            case .wait: continue
            case .stop(let reason): return reason
            case .create:
                guard let tab = page.tab, let window, exposed(tab,in:window), active(), AXUIElementPerformAction(tab,"AXPress" as CFString) == .success else { return "无法执行新建任务" }
            case .focus:
                guard let field = page.field, let window, exposed(field,in:window), active(), AXUIElementSetAttributeValue(field,"AXFocused" as CFString,kCFBooleanTrue) == .success else { return "无法聚焦任务编辑器" }
            case .paste:
                guard let window, let editor else { return "无法确认编辑器" }
                return await paste(target,app,window,editor,text,uncertain,flow,clipboard,valid,attempted,verified)
            case .success: return uncertain
            }
        }
        return "等待超时，无法确认独立新建输入区，可能仍在历史页或页面尚未加载完成"
    }

    private static func paste(_ target: NSRunningApplication, _ app: AXUIElement, _ window: AXUIElement,
                              _ field: AXUIElement, _ text: String, _ uncertain: String, _ sent: WorkBuddyFlow, _ clipboard: Client.Clipboard, _ valid: () -> Bool, _ attempted: () -> Void, _ verified: () -> Void) async -> String {
        var flow = sent
        func current() -> Bool {
            guard valid(), AXIsProcessTrusted(), let windows = value(app,"AXWindows") as? [AXUIElement], let w = taskWindow(app,windows), CFEqual(w,window), exposed(field,in:window),
                  let f = element(app,"AXFocusedUIElement"), CFEqual(f,field),
                  value(field,"AXFocused") as? Bool == true else { return false }
            return target.isActive && NSWorkspace.shared.frontmostApplication == target
        }
        guard clipboard.unchanged else { return "剪贴板已变化" }
        let board = clipboard.board, original = clipboard.generation
        let failed = "无法安全使用剪贴板"
        var saved = [NSPasteboardItem]()
        guard let items = board.pasteboardItems ?? (board.types?.isEmpty == true ? [] : nil) else { return failed }
        for item in items {
            let copy = NSPasteboardItem()
            guard !item.types.isEmpty else { return failed }
            for type in item.types {
                guard let data = item.data(forType:type), copy.setData(data,forType:type) else { return failed }
            }
            saved.append(copy)
        }
        let check = inspect(window,app:app,expected:text)
        guard check.state.confirmed, check.state.focused, !check.state.occupied,
              !check.state.wrongFocus, let f = check.field, CFEqual(f,field), let button = check.send, let tab = check.tab,
              let down = CGEvent(keyboardEventSource:nil,virtualKey:9,keyDown:true),
              let up = CGEvent(keyboardEventSource:nil,virtualKey:9,keyDown:false),
              current(), board.changeCount == original else { return "焦点、草稿或剪贴板已变化" }
        guard clipboard.clearIfOwned() else { return "剪贴板已变化" }
        let owned = clipboard.generation
        func restore() -> String { clipboard.restore(saved) }
        func verifiedPage() -> Bool {
            let live = inspect(window,app:app,expected:text)
            return live.state.confirmed && live.state.focused && !live.state.wrongFocus && !live.state.occupied
                && live.tab.map { CFEqual($0,tab) } == true && live.field.map { CFEqual($0,field) } == true
                && live.send.map { CFEqual($0,button) } == true
        }
        guard board.changeCount == owned, board.setString(text,forType:.string),
              clipboard.adopt(),
              board.string(forType:.string) == text, value(button,"AXEnabled") as? Bool == false,
              verifiedPage(), blank(field), current(), board.changeCount == owned else { return "新建页、焦点、草稿或剪贴板已变化" + restore() }
        down.flags = .maskCommand
        up.flags = .maskCommand
        attempted()
        down.postToPid(target.processIdentifier)
        up.postToPid(target.processIdentifier)
        func selection() -> CFRange? {
            guard let raw = value(field, "AXSelectedTextRange"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &range) else { return nil }
            return range
        }
        var adjusted = false
        var matched = false
        for _ in 0..<20 {
            try? await Task.sleep(for:.milliseconds(100))
            guard current(), board.changeCount == owned else { break }
            let live = inspect(window,app:app,expected:text)
            guard live.state.confirmed, !live.state.wrongFocus, live.state.focused,
                  let liveField = live.field, CFEqual(field,liveField),
                  let liveSend = live.send, CFEqual(button,liveSend) else { break }
            if flow.next(live.state) == .success {
                if matched {
                    guard let range = selection() else { return uncertain + restore() }
                    if WorkBuddyFlow.caretAtEnd(range, text: text) {
                        verified()
                        return "已核对 WorkBuddy 草稿和末尾光标，请补充内容后自行发送。" + restore()
                    }
                    var caret = CFRange(location: text.utf16.count, length: 0)
                    guard !adjusted, let end = AXValueCreate(.cfRange, &caret), current(),
                          board.changeCount == owned, (value(field,"AXValue") as? String)?.utf8.elementsEqual(text.utf8) == true,
                          AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, end) == .success else {
                        return uncertain + restore()
                    }
                    adjusted = true
                    matched = false
                    continue
                }
                matched = true
            } else { matched = false }
        }
        return uncertain + restore()
    }
}
