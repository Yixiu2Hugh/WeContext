import AppKit
import SwiftUI
@testable import SyncCore
import ImporterKit

// Isolated regression for the final continuation polish. Uses only uniquely named
// pasteboards, mock opens and a scratch library; never the general pasteboard,
// a real client, the real clipboard or the real user library.
@main
enum HandoffPolishCheck {
    @MainActor static func main() throws {
        let isolated = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        guard isolated.lastPathComponent == "preview-home",
              isolated.deletingLastPathComponent().lastPathComponent == ".scratch",
              ["HOME", "CFFIXED_USER_HOME"].allSatisfy({
                  ProcessInfo.processInfo.environment[$0].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == isolated.path
              }), support.resolvingSymlinksInPath().path.hasPrefix(isolated.path + "/") else { exit(12) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failures = 0
        func expect(_ ok: Bool, _ label: String) {
            print((ok ? "PASS " : "FAIL ") + label)
            if !ok { failures += 1 }
        }
        let text = NSPasteboard.PasteboardType.string
        // followSource writes the real continuation preference; save it and put it back at the end.
        let defaults = UserDefaults.standard
        let savedTarget = defaults.object(forKey: "continuationTarget")
        defer {
            if let savedTarget { defaults.set(savedTarget, forKey: "continuationTarget") }
            else { defaults.removeObject(forKey: "continuationTarget") }
        }

        // A. Clipboard detects an external change that never clears the board.
        do {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let clip = Client.Clipboard(board)
            expect(clip.unchanged, "clipboard fresh board is unchanged")
            expect(board.setString("用户在别处复制", forType: text), "external plain setString succeeds")
            expect(board.changeCount == clip.generation, "external plain setString does not move changeCount")
            expect(!clip.unchanged, "external plain setString is detected despite unchanged changeCount")
            expect(!clip.copy("预填"), "copy refuses a board changed by another app")
            expect(board.string(forType: text) == "用户在别处复制", "refused copy leaves the other app's content")

            let mine = Client.Clipboard(board)
            expect(mine.unchanged, "new clipboard adopts the current content")
            expect(mine.copy("我们的说明"), "copy succeeds on an owned board")
            expect(mine.unchanged, "our own copy keeps the board unchanged")
            expect(board.string(forType: text) == "我们的说明", "our copy is what the board holds")
            let held = mine.generation
            expect(board.clearContents() == held + 1, "an external clear advances changeCount")
            expect(!mine.unchanged, "external clear is detected")
            expect(!mine.copy("再次预填"), "copy refuses after an external clear")
        }

        // B. Restore puts the original back and never overwrites a newer copy.
        do {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let original = NSPasteboardItem()
            expect(original.setString("原内容", forType: text), "seed original item")
            expect(board.writeObjects([original]), "seed original board")
            let clip = Client.Clipboard(board)
            // Copy the original before anything clears the board, which is the order WorkBuddyPaste uses.
            let saved = (board.pasteboardItems ?? []).map { item -> NSPasteboardItem in
                let copy = NSPasteboardItem()
                for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
                return copy
            }
            expect(saved.first?.string(forType: text) == "原内容", "saved copy holds the original before the clear")
            expect(clip.copy("临时预填"), "temporary prefill succeeds")
            expect(original.types.isEmpty, "clearing the board empties an item it had already written")
            expect(clip.restore([original]) == "原剪贴板未能恢复。", "restore refuses an item the clear emptied instead of writing nothing")
            expect(board.string(forType: text) == nil, "a refused restore leaves the board empty rather than silently wrong")
            let again = Client.Clipboard(board)
            expect(again.copy("临时预填"), "second prefill on the same board succeeds")
            expect(again.restore(saved) == "", "restore returns no warning on an owned board")
            expect(board.string(forType: text) == "原内容", "restore puts the original content back")
            expect(again.unchanged, "restored board is unchanged again")

            let second = NSPasteboard.withUniqueName()
            defer { second.releaseGlobally() }
            let clip2 = Client.Clipboard(second)
            expect(clip2.copy("临时预填"), "second temporary prefill succeeds")
            expect(second.setString("用户刚复制", forType: text), "external overwrite without clear")
            // The board changed, so restore refuses before touching it.
            let warning = clip2.restore([original])
            expect(!warning.isEmpty, "restore reports a changed board")
            expect(second.string(forType: text) == "用户刚复制", "restore keeps the other app's content")

            let third = NSPasteboard.withUniqueName()
            defer { third.releaseGlobally() }
            let clip3 = Client.Clipboard(third)
            expect(clip3.copy("临时预填"), "third temporary prefill succeeds")
            expect(clip3.restore([original]) == "原剪贴板未能恢复。", "restore never throws on an item another board already wrote")
            expect(clip3.restore(saved) == "", "restore accepts an unbound copy on a third board")
            expect(third.string(forType: text) == "原内容", "the unbound copy restores its content")
        }

        // C. Failure copy never claims a success, and an exited client names its next step.
        do {
            let copied = Client.Outcome.unopened("未启动").message(.workbuddy, copy: { true })
            expect(copied == "已复制对话交接说明。未启动。请手动打开WorkBuddy，新建空白任务后粘贴。", "unopened keeps the manual fallback verbatim")
            let failed = Client.Outcome.unopened("未启动").message(.workbuddy, copy: { false })
            expect(failed == "复制失败，请点「复制说明」重试。未启动。复制成功后，请手动打开WorkBuddy，新建空白任务后粘贴。", "copy failure is reported, not a success")
            let exited = Client.Outcome.unopened("客户端已退出，请重新打开后重试").message(.workbuddy, copy: { true })
            expect(exited.contains("客户端已退出，请重新打开后重试"), "exited client names the next step")
            expect(!exited.contains("已打开"), "exited client is not reported as opened")
            let success = "已核对 WorkBuddy 草稿和末尾光标，请补充内容后自行发送。"
            expect(Client.Outcome.verified(success).message(.workbuddy, copy: { true }) == success, "verified success text is returned verbatim")
            expect(!Client.Outcome.uncertain("未核实").message(.codex, copy: { true }).isEmpty, "codex uncertain has a fallback")
        }

        // D. The state machine pastes at most once and never reports success on a lost frame.
        do {
            var flow = WorkBuddyFlow()
            var state = WorkBuddyFlow.State()
            state.selected = true; state.editor = true; state.homeComposer = true; state.focused = true
            expect(flow.next(state) == .wait, "first confirmed frame only stabilises")
            expect(flow.next(state) == .paste, "second confirmed frame pastes once")
            state.matches = true
            expect(flow.next(state) == .success, "matched frame after paste reports success")
            state.focused = false
            expect(flow.next(state) == .wait, "lost focus after paste waits, never pastes again")
            state.focused = true; state.matches = false
            expect(flow.next(state) == .wait, "unmatched content after paste waits, never reports success")
            state.wrongFocus = true
            expect(flow.next(state) == .stop("焦点已移到其他输入框"), "wrong focus after paste stops with the reason")
        }

        // E. Caret and blank-slate guards.
        do {
            let prompt = HandoffComposer.compose(folder: URL(fileURLWithPath: "/中文 + & 🧑‍💻/版本"))
            expect(prompt.hasSuffix(HandoffComposer.continuationMarker), "prompt ends at the continuation marker")
            expect(!prompt.hasSuffix("：\n"), "prompt has no newline after the marker")
            expect(WorkBuddyFlow.caretAtEnd(CFRange(location: prompt.utf16.count, length: 0), text: prompt), "caret at utf16 end is accepted")
            expect(!WorkBuddyFlow.caretAtEnd(CFRange(location: prompt.count, length: 0), text: prompt), "caret at swift count is rejected for emoji")
            expect(!WorkBuddyFlow.slateBlank("", []), "an empty editor is not the slate shape and takes the empty branch")
            expect(!WorkBuddyFlow.slateBlank("用户草稿", ["用户草稿"]), "a real draft is not blank")
            expect(WorkBuddyFlow.owns(3, 3) && !WorkBuddyFlow.owns(3, 4), "clipboard generation ownership is exact")
        }

        // F. Settings helpers: archive mode, follow source, browse only.
        do {
            let suite = "com.wshoto.handoff-test." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(appearanceDefaults: defaults)
            let fixture = isolated.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
            func openFixture(authorized: Bool) {
                UserDefaults.standard.set(authorized, forKey: "import." + SHA256Hex.hash(string: fixture.path))
                model.testOpen(fixture, delay: nil)
                spin { model.root == fixture && model.idleForTest && !model.preparingLibrary }
            }
            openFixture(authorized: false)
            expect(model.archiveMode == "仅浏览", "unconsented library reports browse only")
            expect(!model.canArchive, "unconsented library cannot archive")
            let key = "import." + SHA256Hex.hash(string: model.root!.path)
            openFixture(authorized: true)
            defer { UserDefaults.standard.removeObject(forKey: key) }
            model.settings.autoScanOnLaunch = false
            expect(model.archiveMode == "手动归档", "consented library with auto off reports manual")
            model.settings.autoScanOnLaunch = true
            expect(model.archiveMode == "自动归档", "consented library with auto on reports automatic")
            model.offline = true
            expect(model.archiveMode == "资料库离线", "offline wins over the archive preference")
            model.offline = false

            model.setBrowseOnly()
            expect(model.archiveMode == "仅浏览", "set browse only revokes consent and reports browse only")
            expect(model.stopped, "set browse only stops automatic entry points")
            openFixture(authorized: true)
            model.busy = true
            model.setBrowseOnly()
            expect(model.archiveMode != "仅浏览", "set browse only refuses while archiving")
            model.busy = false
            model.testHandoff(true)
            model.setBrowseOnly()
            expect(model.archiveMode != "仅浏览", "set browse only refuses during a handoff")
            model.testHandoff(false)
            model.setBrowseOnly()
            expect(model.archiveMode == "仅浏览", "set browse only works again once idle")
        }

        // G. Copy only works on a readable fallback version; paste refuses it with a clear next step.
        do {
            let manager = FileManager.default
            let home = manager.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
            guard home.lastPathComponent == "preview-home" else {
                expect(false, "copy-only check needs the isolated preview home")
                print("failures=\(failures)")
                exit(failures == 0 ? 0 : 1)
            }
            let root = home.appendingPathComponent(UUID().uuidString)
            let layout = LibraryLayout(root: root)
            defer {
                try? manager.removeItem(at: root)
                try? manager.removeItem(at: layout.localStateDirectory)
            }
            func put(_ value: [String: Any], _ url: URL) throws -> String {
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: value)
                try data.write(to: url)
                return SHA256Hex.hash(data: data)
            }
            let messages = [["id": "u", "role": "user", "text": "查看销售计划", "attachments": []],
                            ["id": "a", "role": "assistant", "text": "本周优先跟进", "attachments": []]] as [[String: Any]]
            _ = try put(["id": "h-1", "name": "测试 Mac", "firstSeenAt": 1000, "lastWriteAt": 2000, "appVersion": "1.0"],
                        layout.deviceRecordFile(deviceID: "h-1"))
            // Doubao and DoubaoWork are not continuation targets and must resolve to WorkBuddy.
            for (index, agent) in [AgentKind.doubao, .codex, .doubaoWork, .workbuddy].enumerated() {
                let id = "h-1"
                // Under the naming an earlier release gave (S<sequence>-<24 upper hex>), which the
                // reader accepts by the identity chain: this fixture's id is its own, not derived.
                let folder = layout.sessionDirectory(deviceID: id, deviceName: "测试 Mac", agent: agent, folderName: String(format: "S%03d-", index) + String(repeating: "A", count: 24))
                let version = folder.appendingPathComponent("versions/00000001")
                let body = try put(["id": id, "source": agent.rawValue, "originSessionID": id, "title": "来源\(index)",
                    "messages": messages, "order": ["u", "a"], "markers": [:], "toolCalls": [], "fileChanges": [],
                    "issues": [], "redactionCount": 0, "isOriginDeleted": false, "completeness": "complete"],
                    version.appendingPathComponent("events/session.json"))
                var hashes = ["events/session.json": body]
                for name in ["conversation.md", "HANDOFF.md"] {
                    let data = Data("说明".utf8)
                    try data.write(to: version.appendingPathComponent(name))
                    hashes[name] = SHA256Hex.hash(data: data)
                }
                let digest = try put(["schema": 1, "sessionID": id, "originSessionID": id, "deviceID": id, "source": agent.rawValue,
                    "title": "来源\(index)", "preview": "来源\(index)", "version": 1, "messageCount": 2, "files": hashes],
                    version.appendingPathComponent("manifest.json"))
                // Only the WorkBuddy row gets a pointer ahead of what is on disk, so it loads as a fallback.
                let pointer = agent == .workbuddy ? 2 : 1
                _ = try put(["version": pointer, "digest": digest, "title": "来源\(index)"], folder.appendingPathComponent("current.json"))
            }

            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let model = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.handoff-test." + UUID().uuidString)!)
            model.testBoard = board
            let reader = ArchiveReader(layout: layout)
            let rows = reader.summaries()
            expect(rows.count == 4, "four sources are catalogued")
            let fallbackRow = rows.first { $0.agent == .workbuddy }
            expect(fallbackRow?.version == 2, "the catalog lists version 2 while only version 1 is on disk")
            guard let row = fallbackRow else {
                expect(false, "fallback summary exists")
                print("failures=\(failures)")
                exit(1)
            }
            let loaded = try reader.load(sessionFolder: row.folder)
            expect(loaded.fallback && loaded.version == 1, "pointer ahead of on-disk versions yields a fallback load")
            // Follow source resolves each row to its own client, with the two Doubao kinds falling back to WorkBuddy.
            model.choices = .codex
            expect(model.target == .codex, "manual choice overrides the source")
            model.followSource()
            let order: [AgentKind] = [.doubao, .codex, .doubaoWork, .workbuddy]
            let resolved = order.map { source -> AgentKind in
                model.selected = rows.first { $0.agent == source }
                return model.target
            }
            expect(model.choices == nil, "follow source leaves choices nil")
            expect(resolved == [.workbuddy, .codex, .workbuddy, .workbuddy], "follow source maps the four sources to WorkBuddy, Codex, WorkBuddy, WorkBuddy")
            model.testHandoff(true)
            model.choices = .codex
            model.followSource()
            expect(model.choices == .codex, "follow source does nothing during a handoff")
            model.testHandoff(false)
            model.followSource()
            expect(model.choices == nil, "follow source clears the target once idle")
            model.testOpen(root, delay: nil)
            spin { model.idleForTest && !model.opening && !model.preparingLibrary }
            model.selected = row
            model.loaded = loaded
            model.choices = .workbuddy
            var opened = 0
            model.mockOpen = { _, _, _, callback in opened += 1; callback(.verified("不应到达")) }
            model.continueDialog()
            spin { !model.handoff }
            expect(opened == 0, "paste refuses a fallback version without opening the client")
            expect(model.targetStatus == "档案已变化、离线或不完整，请下载并重试。", "paste names the download retry for a fallback version")

            model.continueDialog(copyOnly: true)
            spin { !model.handoff }
            expect(opened == 0, "copy only never opens the client")
            expect(model.targetStatus == "已复制对话交接说明", "copy only succeeds on a readable fallback version")
            expect(board.string(forType: text) == HandoffComposer.compose(folder: loaded.directory), "copy only copies the exact loaded version path")

            // G2. The modern positive case, beside the old-shape fallback above: a session the
            //     real writer files under this release's naming (the client's session id is the
            //     origin, the archived id is its hash, the folder is the start of its key). It
            //     must be catalogued, load in full and transcript-first, be cached and indexed
            //     by the real cache, hand off its files, and copy its handoff text.
            do {
                let modernRoot = home.appendingPathComponent(UUID().uuidString)
                let modernLayout = LibraryLayout(root: modernRoot)
                defer { try? manager.removeItem(at: modernRoot); try? manager.removeItem(at: modernLayout.localStateDirectory) }
                let device = DeviceIdentity(id: "h-modern", name: "现代 Mac")
                let writer = ArchiveWriter(layout: modernLayout, device: device, home: home, approvals: [])
                try writer.register()
                let origin = "01986f3c-5b2f-7cc1-9f3e-2f6f4f8f1a22"
                let agent = AgentKind.workbuddy
                let id = device.id + "/" + agent.rawValue + "/" + SHA256Hex.hash(string: origin)
                let key = SHA256Hex.hash(string: device.id + "|workbuddy|" + origin)
                let folder = modernLayout.sessionDirectory(deviceID: device.id, deviceName: device.name, agent: agent, folderName: "S-" + key.prefix(32))
                var session = ArchivedSession(id: id, source: agent, originSessionID: origin, title: "现代来源",
                                              messages: [Message(id: "u", role: .user, sentAt: Date(timeIntervalSince1970: 1_700_000_000), text: "查看现代计划"),
                                                         Message(id: "a", role: .assistant, sentAt: Date(timeIntervalSince1970: 1_700_000_030), text: "本周优先跟进现代")],
                                              completeness: .complete, isOriginDeleted: false)
                session.order = ["u", "a"]
                let written = try writer.write(session, folder: folder, prior: nil)
                precondition(written.version == 1 && written.session.id == id && folder.lastPathComponent == "S-" + key.prefix(32), "the writer filed the modern session under its own key")
                let reader = ArchiveReader(layout: modernLayout)
                let modernRows = reader.summaries()
                expect(modernRows.count == 1 && modernRows[0].folder == folder && modernRows[0].version == 1, "a modern derived folder is catalogued")
                let full = try reader.load(sessionFolder: folder)
                let first = try reader.loadTranscriptFirst(sessionFolder: folder)
                expect(full.version == 1 && full.session.id == id && first.version == 1 && first.session.id == id && !full.fallback, "a modern derived folder loads in full and transcript-first")
                expect(try Data(contentsOf: full.handoffURL) == Data(contentsOf: folder.appendingPathComponent("versions/00000001/HANDOFF.md")), "the loaded snapshot's handoff file is the archive's own")
                let state = try modernLayout.localStateDirectory.appendingPathComponent(device.id).path
                try manager.createDirectory(at: URL(fileURLWithPath: state), withIntermediateDirectories: true)
                let cache = try LibraryCache(directory: URL(fileURLWithPath: state))
                let index = try SearchIndex(url: URL(fileURLWithPath: state).appendingPathComponent("index-visible-102.sqlite"))
                try cache.refresh(reader: reader, index: index) { _ in }
                let cachedRows = try cache.snapshot()
                let cached = try cachedRows.first.map { try cache.load($0) }
                expect(cachedRows.count == 1 && cached?.session.id == id && cached?.handoffURL == full.handoffURL, "the real cache hands back the modern session with its handoff")
                expect(try index.search(SearchQuery(text: "本周优先跟进现代"), limit: 10).count == 1, "the real index finds the modern session")
                let composed = HandoffComposer.compose(folder: full.directory)
                expect(composed.contains(full.directory.path + "/") && HandoffComposer.endsAtContinuationMarker(composed), "the modern session composes a handoff that points at its own version folder")
                let handoffText = try Data(contentsOf: full.handoffURL)
                let writtenHandoff = try Data(contentsOf: written.directory.appendingPathComponent("HANDOFF.md"))
                expect(handoffText == writtenHandoff && String(decoding: handoffText, as: UTF8.self).contains("本周优先跟进现代"), "the modern session's handoff file carries its last answer")
            }

            // H. A long status hint never covers the action row, for both targets in light and dark.
            // DetailView stacks the hint above the buttons, so a long one can only compress the transcript.
            let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.temporaryDirectory.path)
            try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let copied = { () -> Bool in true }
            model.testPublish(rows)
            model.indexed = true
            let states: [(String, String, Bool, AgentKind)] = [
                ("WorkBuddy-已核对", Client.Outcome.verified("已核对 WorkBuddy 草稿和末尾光标，请补充内容后自行发送。").message(.workbuddy, copy: copied), false, .workbuddy),
                ("WorkBuddy-需手动", Client.Outcome.empty("未确认独立新建输入区").message(.workbuddy, copy: copied), false, .workbuddy),
                ("WorkBuddy-需权限", Client.Outcome.permission.message(.workbuddy, copy: copied), true, .workbuddy),
                ("WorkBuddy-已退出", Client.Outcome.unopened("客户端已退出，请重新打开后重试").message(.workbuddy, copy: copied), false, .workbuddy),
                ("WorkBuddy-启动超时", Client.Outcome.unopened("启动超时，请先检查已有草稿").message(.workbuddy, copy: copied), false, .workbuddy),
                ("WorkBuddy-剪贴板变化", "剪贴板已变化，请点击「复制说明」后手动粘贴。请先检查草稿，仅在空白新任务中粘贴。", false, .workbuddy),
                ("Codex-已打开", Client.Outcome.uncertain("Codex 已打开，无法核实新建和预填").message(.codex, copy: copied), false, .codex),
                ("Codex-未启动", Client.Outcome.unopened("未启动").message(.codex, copy: copied), false, .codex),
                ("跟随来源-WorkBuddy", Client.Outcome.empty("未确认独立新建输入区").message(.workbuddy, copy: copied), false, .workbuddy),
            ]
            // Each frame is built, drawn, read and released inside its own autorelease pool, so a
            // pool drain marks the end of a frame and the footprint read after it is what the
            // process retains, not what the frame still holds. HANDOFF_FRAME_MODE=render draws the
            // same 36 frames without reading pixels or writing PNGs, as the control for the hold.
            let frameMode = ProcessInfo.processInfo.environment["HANDOFF_FRAME_MODE"] ?? "pool"
            func residentMB() -> Int {
                var info = mach_task_basic_info()
                var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
                let kr = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                    }
                }
                return kr == KERN_SUCCESS ? Int(info.resident_size / 1_048_576) : -1
            }
            func footprint() -> Int { residentMB() }
            for (name, status, needsAccess, agent) in states {
                model.choices = name.hasPrefix("跟随") ? nil : agent
                for (width, dark) in [(1000, false), (1000, true), (1240, false), (1240, true)] {
                    let scheme = dark ? "dark" : "light"
                    let size = width == 1000 ? "窄窗" : "默认"
                    var rows: Set<Int>?
                    var pixelsHigh = 0
                    autoreleasepool {
                        model.targetStatus = status
                        model.testNeedsAccess(needsAccess)
                        let frame = CGRect(x: 0, y: 0, width: width, height: 650)
                        let host = NSHostingView(rootView: RootView().environmentObject(model).environment(\.colorScheme, dark ? .dark : .light))
                        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
                        window.contentView = host
                        host.frame = frame
                        host.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                        host.layoutSubtreeIfNeeded()
                        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        if frameMode != "render" {
                            try? bitmap.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent("未打包-终轮续聊-\(name)-\(size)-\(scheme).png"))
                            // Read the backing pixels directly. colorAt(x:y:) makes an NSColor and a
                            // converted NSColor per pixel, about six million autoreleased objects per
                            // Retina bitmap. The view under test is not involved in that cost.
                            let action = dark ? (0x30, 0x5F, 0xCD) : (0x2B, 0x60, 0xDD)
                            var found = Set<Int>()
                            let rep = bitmap.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
                            let readable = rep.map { $0.bitmapData != nil && $0.bitsPerPixel == 32 && $0.bitsPerSample == 8 && $0.samplesPerPixel >= 3 && $0.colorSpace.colorSpaceModel == .rgb } ?? false
                            if let rep, readable, let base = rep.bitmapData {
                                // 32bpp display-cache bitmaps are RGBA or ARGB; alpha is read from the
                                // rep's own format rather than assumed.
                                let order = rep.bitmapFormat.contains(.alphaFirst) ? [1, 2, 3] : [0, 1, 2]
                                let bpr = rep.bytesPerRow
                                for y in 0..<rep.pixelsHigh {
                                    let row = base + y * bpr
                                    for x in 0..<rep.pixelsWide {
                                        let offset = x * 4
                                        let r = Int(row[offset + order[0]]), g = Int(row[offset + order[1]]), b = Int(row[offset + order[2]])
                                        if abs(r - action.0) < 24 && abs(g - action.1) < 24 && abs(b - action.2) < 24 { found.insert(y); break }
                                    }
                                }
                            }
                            rows = readable ? found : nil
                            pixelsHigh = rep?.pixelsHigh ?? 0
                        }
                        // Drop this frame's references inside the pool: the pool drain that follows
                        // releases the hosting view, its SwiftUI graph, the window and the bitmap.
                        host.removeFromSuperview()
                        window.contentView = nil
                        bitmap.size = .zero
                    }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    print("footprint \(frameMode) \(name) \(size) \(scheme): \(footprint()) MB")
                    // The primary button must still be drawn near the bottom and sit inside the window.
                    if frameMode != "render", let rows {
                        let ok = rows.contains { $0 > pixelsHigh - 90 } && (rows.max() ?? 0) < pixelsHigh - 4
                        expect(ok, "\(name): the continue button still renders inside the \(size) \(scheme) window")
                    }
                }
            }
            model.targetStatus = ""
            model.testNeedsAccess(false)
        }

        // I. A run that archives nothing still owes the user a reason. start() used to clear
        // the hint unconditionally when the run finished, so "新增 0 · 更新 0" with an empty
        // hint was all the user saw, and the reason the check had just found was lost.
        // Drives the real syncNow() path: prepareLibrary and start() on the same serial queue,
        // then the run's own completion. The HOME is the isolated one this check runs under.
        do {
            let realHome = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
            let projects = realHome.appendingPathComponent(".workbuddy/projects", isDirectory: true)
            // Nothing of the user's own sources may be read: the isolated HOME has none, and
            // this check would be reading a real one if it did.
            expect(!FileManager.default.fileExists(atPath: projects.path),
                   "the isolated HOME has no WorkBuddy sources before this section writes its own")
            func write(_ id: String, _ text: String, daysAgo: Double?) throws {
                let folder = projects.appendingPathComponent("hint-" + id, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let date = daysAgo.map { Date().addingTimeInterval(-$0 * 86400) }
                let line = try SyntheticFixture.make(.workbuddy, id: id, text: text, date: date)
                try line.write(to: folder.appendingPathComponent(id + ".jsonl"), options: Data.WritingOptions.atomic)
            }
            let remove = { try? FileManager.default.removeItem(at: projects) }
            defer { remove() }
            func open(_ library: URL) -> AppModel {
                let model = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.handoff-hint." + UUID().uuidString)!)
                UserDefaults.standard.set(true, forKey: "import." + SHA256Hex.hash(string: library.path))
                model.testOpen(library, delay: nil)
                spin { model.root == library && model.idleForTest }
                return model
            }
            func settle(_ model: AppModel) {
                model.syncNow()
                spin { !model.busy && !model.preparingLibrary && model.idleForTest && model.progress.finishedAt != nil }
            }

            // Out of range: the source exists, so before the run the note cannot name the range.
            // After the run archived nothing, the hint has to say the range is why.
            try write("hint-old", "很久以前的对话", daysAgo: 120)
            let outOfRange = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("hint-out-of-range-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: outOfRange, withIntermediateDirectories: true)
            let model = open(outOfRange)
            model.settings = LocalSettings(historyRange: .month)
            settle(model)
            expect(model.progress.importedThisRun == 0 && model.progress.totalSessions == 1,
                   "out of range: the run scanned one source and archived nothing")
            expect(model.hint.contains("不在当前归档范围"),
                   "out of range: the hint names the range after a run that archived nothing, got \"\(model.hint)\"")

            // Empty source: nothing to scan, and the hint says so instead of staying empty.
            try remove()
            let empty = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("hint-empty-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            let emptyModel = open(empty)
            settle(emptyModel)
            expect(emptyModel.progress.totalSessions == 0, "empty source: the run scanned nothing")
            expect(emptyModel.hint.contains("没有可归档的对话来源"),
                   "empty source: the hint says there is no source, got \"\(emptyModel.hint)\"")

            // An archive that went missing is repaired by the check before the run, so the run
            // rebuilds it and no stale failure text is left behind. This is the explicit path:
            // syncNow schedules the check and the import on the same serial queue, in that order.
            try write("hint-old", "很久以前的对话", daysAgo: 120)
            let stale = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("hint-stale-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
            let staleModel = open(stale)
            staleModel.settings = LocalSettings(historyRange: .year)
            settle(staleModel)
            expect(staleModel.progress.importedThisRun == 1, "missing archive: the first run archived the session")
            expect(staleModel.hint.isEmpty, "missing archive: a run that archived something leaves no note, got \"\(staleModel.hint)\"")
            let rows = ArchiveReader(layout: LibraryLayout(root: stale)).summaries()
            guard let row = rows.first else {
                expect(false, "missing archive: the archived session is listed")
                try remove()
                return print("failures=\(failures + 1)")
            }
            try FileManager.default.removeItem(at: row.folder)
            settle(staleModel)
            expect(staleModel.progress.failedSessions.isEmpty,
                   "missing archive: the check retires the cursor so the run does not hit a conflict, got \(staleModel.progress.failedSessions)")
            expect(staleModel.progress.importedThisRun == 1 && ArchiveReader(layout: LibraryLayout(root: stale)).summaries().count == 1,
                   "missing archive: the run right after the check rebuilds the session")
            expect(staleModel.hint.isEmpty || !staleModel.hint.contains("尚未完整到达"),
                   "missing archive: no stale conflict text is left in the hint, got \"\(staleModel.hint)\"")
            try remove()
        }

        // J. A one-off archive asked for while the library is still loading must not import on
        // the previous progress. scanAction() used to call start() straight away, and start()
        // reads whatever state the old library left behind.
        do {
            let realHome = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
            let projects = realHome.appendingPathComponent(".workbuddy/projects", isDirectory: true)
            func write(_ id: String, _ text: String) throws {
                let folder = projects.appendingPathComponent("pend-" + id, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let line = try SyntheticFixture.make(.workbuddy, id: id, text: text, date: Date())
                try line.write(to: folder.appendingPathComponent(id + ".jsonl"), options: Data.WritingOptions.atomic)
            }
            let remove = { try? FileManager.default.removeItem(at: projects) }
            try write("pend", "正在进行的对话")
            defer { remove() }
            func library(_ name: String) throws -> URL {
                let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                    .appendingPathComponent("hint-" + name + "-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                return url
            }
            func open(_ url: URL, gate: DispatchSemaphore?) -> AppModel {
                let model = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.handoff-pend." + UUID().uuidString)!)
                UserDefaults.standard.set(true, forKey: "import." + SHA256Hex.hash(string: url.path))
                model.testOpen(url, delay: gate)
                return model
            }

            // 1. scanAction() while configuring only records the request. No gate is used: the
            //    gate fixture holds busy forever because it is not a real run, so nothing would
            //    ever release it. configure() runs its catalog load off the main thread, so the
            //    request is made inside that real window and start() would import on the
            //    previous progress.
            let first = try library("pend-first")
            let held = open(first, gate: nil)
            held.settings = LocalSettings(historyRange: .year)
            spin { held.root == first }
            expect(!held.idleForTest, "configuring: the library is still loading when the request is made")
            held.scanAction()
            // busy is the gate fixture's own hold on the queue, so only scanCount says whether an
            // import was started: start() increments it before queuing anything. Right after the
            // call configure may already have finished on the main queue, so allow the deferred
            // start to be the only one and never two.
            expect(held.scanCount == 0, "configuring: scanAction does not start an import, scanCount=\(held.scanCount)")
            // Old progress from the first library stays what the archive queue would read.
            let firstState = LibraryLayout(root: first).localStateDirectory.appendingPathComponent(held.device.id)
            let progressFile = firstState.appendingPathComponent("progress.json")
            // A cursor whose archive folder does not exist, so the check must retire it first.
            let staleCursor: [String: Any] = ["sessionID": "stale", "source": "workbuddy", "folderName": "S-stale",
                                              "version": 3, "fingerprint": "old", "skippedUnknownTimeCount": 0,
                                              "skippedOld": 0, "retry": false]
            try FileManager.default.createDirectory(at: firstState, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: [staleCursor]).write(to: progressFile, options: .atomic)

            // 2. configure finishes: the explicit check is queued first and start() second, on the
            //    same serial queue, so the stale cursor is retired on disk before this run reads it.
            spin { held.idleForTest && held.scanCount > 0 }
            expect(held.scanCount == 1, "configuring: the deferred request starts exactly one import, scanCount=\(held.scanCount)")
            spin { !held.busy && !held.preparingLibrary && held.idleForTest && held.progress.finishedAt != nil }
            let firstProgress = LocalStateStore(directory: firstState).loadProgress()
            expect(firstProgress["stale"] == nil,
                   "configuring: the cursor the check retired is still gone after the run, keys=\(firstProgress.keys.sorted())")
            let onDisk = (try? JSONSerialization.jsonObject(with: Data(contentsOf: progressFile))) as? [[String: Any]] ?? []
            expect(!onDisk.contains { ($0["sessionID"] as? String) == "stale" },
                   "configuring: progress.json on disk no longer holds the stale cursor, entries=\(onDisk.count)")
            expect(held.progress.importedThisRun == 1 && held.progress.failedSessions.isEmpty,
                   "configuring: the run after the check rebuilds the session, imported=\(held.progress.importedThisRun) failed=\(held.progress.failedSessions)")
            expect(ArchiveReader(layout: LibraryLayout(root: first)).summaries().count == 1,
                   "configuring: exactly one session is archived, no duplicate from the stale cursor")

            // 3. Repeated syncs while busy still coalesce into one deferred pass; the explicit
            //    request above adds nothing to that path.
            let second = try library("pend-second")
            let busyModel = open(second, gate: nil)
            busyModel.settings = LocalSettings(historyRange: .year)
            spin { busyModel.root == second && busyModel.idleForTest }
            let before = busyModel.scanCount
            busyModel.settings.autoScanOnLaunch = false
            busyModel.syncNow()
            spin { busyModel.busy }
            for _ in 0..<15 { busyModel.syncNow() }
            expect(busyModel.deferredManual, "busy: repeated syncNow leaves one deferred manual pass")
            spin { !busyModel.busy && !busyModel.preparingLibrary && busyModel.idleForTest && busyModel.progress.finishedAt != nil && !busyModel.deferredManual }
            expect(busyModel.scanCount == before + 2,
                   "busy: the first sync plus one coalesced deferred pass, scanCount=\(busyModel.scanCount) before=\(before)")
            try? FileManager.default.removeItem(at: firstState)
            try? FileManager.default.removeItem(at: LibraryLayout(root: second).localStateDirectory)

            // 4. Both explicit entry points ask during configuring: the one-off button and ⌘R
            //    record the same single request, and configure runs it once, not once per click.
            let third = try library("pend-third")
            let both = open(third, gate: nil)
            both.settings = LocalSettings(historyRange: .year)
            spin { both.root == third }
            expect(!both.idleForTest, "configuring: the library is still loading for the ⌘R request")
            both.scanAction()
            both.syncNow()
            both.syncNow()
            both.scanAction()
            expect(both.scanCount == 0, "configuring: repeated scanAction and syncNow start nothing yet, scanCount=\(both.scanCount)")
            spin { both.idleForTest && both.scanCount > 0 && !both.busy && !both.preparingLibrary && both.progress.finishedAt != nil }
            expect(both.scanCount == 1, "configuring: four explicit requests become one import, scanCount=\(both.scanCount)")
            expect(!both.deferredManual && both.progress.importedThisRun == 1 && both.progress.failedSessions.isEmpty,
                   "configuring: the single import archives the session, imported=\(both.progress.importedThisRun) failed=\(both.progress.failedSessions)")
            try? FileManager.default.removeItem(at: LibraryLayout(root: third).localStateDirectory)

            // 5. A request made during configuring is visible while it waits, and goes away with it.
            let waiting = try library("pend-wait")
            let waitModel = open(waiting, gate: nil)
            waitModel.settings = LocalSettings(historyRange: .year)
            spin { waitModel.root == waiting }
            waitModel.scanAction()
            expect(waitModel.pendingExplicitRequestVisible,
                   "configuring: a waiting explicit request is visible, so the click does not look ignored")
            waitModel.cancel()
            expect(!waitModel.pendingExplicitRequestVisible && waitModel.stopped,
                   "configuring: stop withdraws the waiting request")
            spin { waitModel.idleForTest }
            expect(waitModel.scanCount == 0 && !waitModel.pendingExplicitRequestVisible,
                   "configuring: a withdrawn request does not start after configure, scanCount=\(waitModel.scanCount)")

            // 6. Withdrawing consent withdraws the request too, and a library switch never carries
            //    the old library's request into the new one.
            let withdrawn = try library("pend-withdraw")
            let withdrawModel = open(withdrawn, gate: nil)
            withdrawModel.settings = LocalSettings(historyRange: .year)
            spin { withdrawModel.root == withdrawn }
            withdrawModel.scanAction()
            withdrawModel.setBrowseOnly()
            spin { withdrawModel.idleForTest }
            expect(withdrawModel.scanCount == 0 && withdrawModel.browseOnly,
                   "configuring: browse-only withdraws the waiting request, scanCount=\(withdrawModel.scanCount)")

            let from = try library("pend-from"), to = try library("pend-to")
            let switchModel = open(from, gate: nil)
            switchModel.settings = LocalSettings(historyRange: .year)
            spin { switchModel.root == from }
            switchModel.scanAction()
            switchModel.testOpen(to, delay: nil)
            spin { switchModel.root == to && switchModel.idleForTest }
            expect(switchModel.scanCount == 0 && !switchModel.pendingExplicitRequestVisible,
                   "configuring: switching libraries drops the old library's request, scanCount=\(switchModel.scanCount)")

            // 7. A fast A to B to A switch: the first configure of A is still loading when B opens
            //    and A opens again. The first completion must not run against the second A.
            let again = try library("pend-again"), other = try library("pend-other")
            let fastModel = open(again, gate: nil)
            fastModel.settings = LocalSettings(historyRange: .year)
            spin { fastModel.root == again }
            let scansBefore = fastModel.scanCount
            fastModel.testOpen(other, delay: nil)
            fastModel.testOpen(again, delay: nil)
            spin { fastModel.root == again && fastModel.idleForTest }
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            expect(fastModel.scanCount == scansBefore && !fastModel.busy,
                   "configuring: a stale completion for the first A never starts an import, scanCount=\(fastModel.scanCount)")

            // 8. The onboarding path: confirm(true) starts the first import while configure is still
            //    loading, then repeated syncs arrive during configuring. They must coalesce into the
            //    one deferred pass the running import's completion starts, and stop must withdraw it.
            let onboard = try library("pend-onboard")
            let onboarding = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.handoff-onboard." + UUID().uuidString)!)
            // A first run has no previous grant. A grant with missing settings is a recovery case.
            expect(!UserDefaults.standard.bool(forKey: "import." + SHA256Hex.hash(string: onboard.path)),
                   "onboarding: a new library starts without a previous grant")
            onboarding.settings = LocalSettings(historyRange: .year)
            onboarding.estimate(onboard)
            spin { onboarding.preview != nil }
            onboarding.settings = LocalSettings(historyRange: .year, autoScanOnLaunch: false)
            onboarding.confirm(true)
            let afterConfirm = onboarding.scanCount
            expect(onboarding.canArchive && afterConfirm == 1, "onboarding: explicit confirmation starts the first import")
            for _ in 0..<15 { onboarding.syncNow() }
            expect(onboarding.deferredManual,
                   "onboarding: repeated syncs during configuring leave one deferred pass, pending=\(onboarding.pendingExplicitRequestVisible) scans=\(onboarding.scanCount)")
            spin { onboarding.scanCount == afterConfirm + 1 && !onboarding.busy && onboarding.idleForTest && !onboarding.preparingLibrary }
            expect(onboarding.scanCount == afterConfirm + 1,
                   "onboarding: the deferred pass runs once, scans=\(onboarding.scanCount) afterConfirm=\(afterConfirm)")
            onboarding.syncNow()
            onboarding.syncNow()
            onboarding.cancel()
            spin { !onboarding.busy && onboarding.idleForTest && !onboarding.preparingLibrary }
            // The first of the two starts a run at once (idle, so nothing is deferred); the second
            // arrives while it runs and is the deferred pass. Stop withdraws that pass and cancels
            // the running one, so the count stays at the run stop caught.
            expect(onboarding.stopped && !onboarding.deferredManual && onboarding.scanCount == afterConfirm + 2,
                   "onboarding: stop withdraws the queued pass, stopped=\(onboarding.stopped) deferred=\(onboarding.deferredManual) scans=\(onboarding.scanCount)")
            onboarding.scanAction()
            spin { !onboarding.busy && onboarding.idleForTest && onboarding.scanCount == afterConfirm + 3 }
            expect(!onboarding.stopped && onboarding.scanCount == afterConfirm + 3,
                   "onboarding: the one-off button resumes with exactly one import, scans=\(onboarding.scanCount)")
            try? FileManager.default.removeItem(at: LibraryLayout(root: onboard).localStateDirectory)
        }

        // K. A settings write that fails must not look saved, and must not leave the in-memory
        // settings ahead of the file. The sheet stays open with one plain line, a library switch
        // and the one-off archive do not run, and the appearance is unaffected: it is saved
        // before the archive settings, exactly as before.
        do {
            let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("hint-savefail-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let model = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.handoff-save." + UUID().uuidString)!)
            UserDefaults.standard.set(true, forKey: "import." + SHA256Hex.hash(string: url.path))
            model.testOpen(url, delay: nil)
            spin { model.root == url && model.idleForTest }
            let stateDirectory = LibraryLayout(root: url).localStateDirectory.appendingPathComponent(model.device.id)
            let settingsFile = stateDirectory.appendingPathComponent("settings.json")

            // Success path first: one save writes the file, a second save replaces it, and reading
            // back shows the second value. The write is synchronous and atomic, so nothing older
            // can land after it.
            model.name = "第一台 Mac"
            model.settings = LocalSettings(historyRange: .month)
            expect(model.save() && model.saveFailure.isEmpty, "save: the first save succeeds and clears any failure text")
            let firstBytes = try Data(contentsOf: settingsFile)
            model.settings = LocalSettings(historyRange: .year)
            expect(model.save(), "save: the second save succeeds")
            let secondBytes = try Data(contentsOf: settingsFile)
            let stored = LocalStateStore(directory: stateDirectory).loadPreferences()
            expect(firstBytes != secondBytes && stored.settings.historyRange == .year,
                   "save: two saves in a row leave the second value on disk, range=\(stored.settings.historyRange)")
            expect(stored.deviceNameOverride == "第一台 Mac", "save: the device name is written with the settings")
            let scans = model.scanCount
            expect(scans == 0, "save: saving never archives, scanCount=\(scans)")

            // Deterministic failure that depends on neither permissions nor who runs the check:
            // the settings path is replaced by a directory, so the atomic write cannot succeed.
            let before = try Data(contentsOf: settingsFile)
            try FileManager.default.removeItem(at: settingsFile)
            try FileManager.default.createDirectory(at: settingsFile, withIntermediateDirectories: true)
            let keptSettings = model.settings, keptName = model.name
            model.settings = LocalSettings(historyRange: .week)
            model.name = "改名后的 Mac"
            model.exclusions = "/tmp/不应写入"
            expect(!model.save(), "save: a failed write returns false")
            expect(model.settings == keptSettings && model.name == keptName && model.exclusions.isEmpty,
                   "save: a failed write puts the in-memory settings, name and exclusions back")
            expect(!model.saveFailure.isEmpty && model.saveFailure.contains("未更改"),
                   "save: a failed write names that the settings were not changed, got \"\(model.saveFailure)\"")
            expect(AppModel.saveFailureMessage(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteVolumeReadOnlyError)).contains("只读"),
                   "save: a read-only volume is named as the reason")
            expect(AppModel.saveFailureMessage(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)).contains("磁盘"),
                   "save: a full disk is named as the reason")
            expect(AppModel.saveFailureMessage(NSError(domain: "other", code: 1)).contains("无法写入"),
                   "save: an unknown error falls back to one plain line")
            // Put the previous file back and confirm it is exactly what the model now shows.
            try FileManager.default.removeItem(at: settingsFile)
            try before.write(to: settingsFile, options: .atomic)
            expect(LocalStateStore(directory: stateDirectory).loadPreferences().settings == keptSettings,
                   "save: the previous settings file is intact after a failed write")
            expect(model.settings == keptSettings, "save: the model shows the file's settings, not the failed draft")

            // The sheet: a failed save stays open, shows one line, and neither switches nor archives.
            var sheet: [PreferencesView.Action: () -> Void] = [:]
            var draft: Binding<LocalSettings>?
            model.preferences = true
            var generation = 0
            func makeSheet() -> some View {
                generation += 1
                let current = generation
                return PreferencesView(inspectDraft: { if current == generation { draft = $0 } },
                                       inspectActions: { if current == generation { sheet = $0 } })
                    .environmentObject(model).id(current)
            }
            let frame = CGRect(x: 0, y: 0, width: 660, height: 640)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: makeSheet())
            func flush() {
                window.contentView!.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            }
            flush()
            func act(_ wanted: PreferencesView.Action, _ label: String) {
                guard let perform = sheet[wanted] else { expect(false, "save sheet does not offer \(wanted): \(label)"); return }
                perform(); flush()
            }
            // Make the write fail again, this time through the sheet.
            try FileManager.default.removeItem(at: settingsFile)
            try FileManager.default.createDirectory(at: settingsFile, withIntermediateDirectories: true)
            let appearanceBefore = model.savedAppearance
            draft?.wrappedValue.historyRange = .quarter
            let scansBefore = model.scanCount
            act(.save, "failed save")
            expect(model.preferences, "save sheet: a failed save keeps the sheet open")
            expect(model.settings.historyRange == .year, "save sheet: the draft is not applied to the model, range=\(model.settings.historyRange)")
            expect(model.saveFailure.contains("未更改"), "save sheet: the sheet has one failure line, got \"\(model.saveFailure)\"")
            // A second failed save replaces the line, it does not pile up.
            let firstLine = model.saveFailure
            act(.save, "second failed save")
            expect(model.saveFailure == firstLine, "save sheet: a repeated failure keeps the one current line")
            act(.switchLibrary, "failed switch")
            expect(!model.choosing && model.root == url, "save sheet: a failed save does not switch libraries")
            if model.canArchive && !model.browseOnly {
                act(.archiveOnce, "failed archive once")
                expect(model.scanCount == scansBefore, "save sheet: a failed save does not start the one-off archive")
            }
            expect(model.savedAppearance == appearanceBefore, "save sheet: a failed archive save leaves the saved appearance alone")
            // Cancelling after a failed save: the sheet closes and nothing claims the draft took
            // effect. The model still holds the previous settings; the file is left alone.
            act(.cancel, "cancel after a failed save")
            expect(!model.preferences, "save sheet: cancel closes the sheet")
            expect(model.settings.historyRange == .year && model.name == keptName,
                   "save sheet: cancel after a failed save leaves the previous settings in effect, range=\(model.settings.historyRange)")
            // The file is still the blocked location, so cancel cannot have written anything to it.
            var isDirectory: ObjCBool = false
            expect(FileManager.default.fileExists(atPath: settingsFile.path, isDirectory: &isDirectory) && isDirectory.boolValue,
                   "save sheet: cancel after a failed save writes nothing")
            // Reopen the sheet: it shows what is in effect, not the failed draft, and a retry works.
            model.preferences = true
            window.contentView = NSHostingView(rootView: makeSheet())
            flush()
            expect(draft?.wrappedValue.historyRange == .year, "save sheet: reopening shows the settings in effect, not the failed draft")
            // Fix the location and retry: the same sheet saves, the line goes away, the sheet closes,
            // and the appearance the user picked in that sheet is saved too, exactly as before.
            try FileManager.default.removeItem(at: settingsFile)
            draft?.wrappedValue.historyRange = .week
            // Removing the obstruction alone leaves a known settings file missing.
            // Restore its original bytes before expecting the retry to succeed.
            act(.save, "retry with settings still missing")
            expect(model.preferences && !model.saveFailure.isEmpty && model.settings == keptSettings
                   && !FileManager.default.fileExists(atPath: settingsFile.path),
                   "save sheet: a missing known file cannot be replaced with defaults")
            try before.write(to: settingsFile, options: .atomic)
            let appearance = model.appearance
            model.appearance = appearance == .light ? .dark : .light
            act(.save, "retry after fix")
            expect(!model.preferences && model.saveFailure.isEmpty, "save sheet: a successful retry closes the sheet and clears the line")
            expect(LocalStateStore(directory: stateDirectory).loadPreferences().settings.historyRange == .week,
                   "save sheet: the retried value is on disk")
            expect(model.savedAppearance == model.appearance && model.appearance != appearance,
                   "save sheet: the appearance is saved on the successful save, as before")
            window.contentView = nil

            // A read-only state folder keeps the file readable, so its bytes can be compared:
            // a failed save leaves them exactly as they were, and nothing is written in part.
            let bytesBefore = try Data(contentsOf: settingsFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stateDirectory.path)
            func restorePermissions() {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDirectory.path)
            }
            let beforeFailure = model.settings, nameBeforeFailure = model.name
            model.settings = LocalSettings(historyRange: .week)
            model.name = "不应落盘"
            model.exclusions = "/tmp/a\n/tmp/b"
            let failed = model.save()
            let bytesAfter = try Data(contentsOf: settingsFile)
            restorePermissions()
            expect(!failed, "save: a read-only state folder fails the save")
            expect(bytesBefore == bytesAfter, "save: a failed write leaves settings.json byte for byte unchanged")
            expect(model.settings == beforeFailure && model.name == nameBeforeFailure && model.exclusions.isEmpty,
                   "save: name, settings and exclusions are all put back together, none is written in part")
            let onDisk = LocalStateStore(directory: stateDirectory).loadPreferences()
            expect(onDisk.settings == beforeFailure && onDisk.deviceNameOverride != "不应落盘" && onDisk.excludedProjectPaths.isEmpty,
                   "save: the file holds the previous name, settings and exclusions")
            expect(!model.saveFailure.isEmpty && model.saveFailure.contains("权限"),
                   "save: a permission failure names the permission, got \"\(model.saveFailure)\"")
            // A successful save writes all three in one go.
            model.settings = LocalSettings(historyRange: .quarter)
            model.name = "第二台 Mac"
            model.exclusions = "/tmp/only"
            expect(model.save() && model.saveFailure.isEmpty, "save: the next save after the fix succeeds and clears the line")
            let all = LocalStateStore(directory: stateDirectory).loadPreferences()
            expect(all.settings.historyRange == .quarter && all.deviceNameOverride == "第二台 Mac" && all.excludedProjectPaths == ["/tmp/only"],
                   "save: a successful save writes settings, name and exclusions together")
            try? FileManager.default.removeItem(at: LibraryLayout(root: url).localStateDirectory)

            // Save-and-switch: the switch happens only after the save is on disk. On a failed save
            // the current library, its settings and the sheet all stay.
            let current = try FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("hint-switchsave-" + UUID().uuidString, isDirectory: true)
            let next = try FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("hint-switchsave-next-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
            let switcher = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.handoff-switchsave." + UUID().uuidString)!)
            UserDefaults.standard.set(true, forKey: "import." + SHA256Hex.hash(string: current.path))
            switcher.testOpen(current, delay: nil)
            spin { switcher.root == current && switcher.idleForTest }
            switcher.settings = LocalSettings(historyRange: .year)
            switcher.save()
            let currentState = LibraryLayout(root: current).localStateDirectory.appendingPathComponent(switcher.device.id)
            let currentFile = currentState.appendingPathComponent("settings.json")
            let bytesKept = try Data(contentsOf: currentFile)
            var switchSheet: [PreferencesView.Action: () -> Void] = [:]
            var switchDraft: Binding<LocalSettings>?
            switcher.preferences = true
            var switchGeneration = 0
            let switchWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 660, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
            func makeSwitchSheet() -> some View {
                switchGeneration += 1
                let currentGeneration = switchGeneration
                return PreferencesView(inspectDraft: { if currentGeneration == switchGeneration { switchDraft = $0 } },
                                       inspectActions: { if currentGeneration == switchGeneration { switchSheet = $0 } })
                    .environmentObject(switcher).id(currentGeneration)
            }
            switchWindow.contentView = NSHostingView(rootView: makeSwitchSheet())
            func flushSwitch() {
                switchWindow.contentView!.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            }
            flushSwitch()
            switcher.candidate = next
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: currentState.path)
            switchDraft?.wrappedValue.historyRange = .week
            switchSheet[.switchLibrary]?()
            flushSwitch()
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: currentState.path)
            expect(switcher.root == current && !switcher.choosing && switcher.preferences,
                   "save and switch: a failed save keeps the current library, the picker closed and the sheet open")
            expect(switcher.settings.historyRange == .year, "save and switch: the model keeps the current library's settings")
            expect(try Data(contentsOf: currentFile) == bytesKept, "save and switch: a failed save leaves the current settings file unchanged")
            expect(switcher.saveFailure.contains("权限"), "save and switch: the sheet names the failure, got \"\(switcher.saveFailure)\"")
            // Fixed: the same click saves first, then switches.
            switchDraft?.wrappedValue.historyRange = .week
            switchSheet[.switchLibrary]?()
            flushSwitch()
            expect(LocalStateStore(directory: currentState).loadPreferences().settings.historyRange == .week,
                   "save and switch: the settings are written before the switch")
            expect(switcher.preferences == false, "save and switch: the sheet closes once the save succeeded")
            switchWindow.contentView = nil
            try? FileManager.default.removeItem(at: LibraryLayout(root: current).localStateDirectory)
        }

        // L. The migration flag counts only once its write has succeeded.
        do {
            let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("hint-migrate-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let stateDirectory = LibraryLayout(root: url).localStateDirectory.appendingPathComponent(DeviceIdentityResolver.current().id)
            let store = LocalStateStore(directory: stateDirectory)
            let settingsFile = stateDirectory.appendingPathComponent("settings.json")
            var prefs = LibraryPreferences(deviceNameOverride: nil)
            prefs.settings.syncInputFiles = true
            try store.savePreferences(prefs)
            expect(LocalStateStore(directory: stateDirectory).loadPreferences().settings.fileSyncMigrated == nil,
                   "migrate: the flag starts unset")
            // A direct throw from the store, so the contract itself is covered and not only the model.
            try FileManager.default.removeItem(at: settingsFile)
            try FileManager.default.createDirectory(at: settingsFile, withIntermediateDirectories: true)
            var migrated = prefs
            migrated.settings.fileSyncMigrated = true
            var threw = false
            do { try store.savePreferences(migrated) } catch { threw = true }
            expect(threw, "migrate: savePreferences throws when the write fails")
            try FileManager.default.removeItem(at: settingsFile)
            try store.savePreferences(prefs)
            expect(LocalStateStore(directory: stateDirectory).loadPreferences().settings.fileSyncMigrated == nil,
                   "migrate: after a failed write nothing says the library was migrated")
            try store.savePreferences(migrated)
            expect(LocalStateStore(directory: stateDirectory).loadPreferences().settings.fileSyncMigrated == true,
                   "migrate: the flag is set only after the write succeeds")
            try? FileManager.default.removeItem(at: LibraryLayout(root: url).localStateDirectory)
        }

        // M. One explicit request is archived once, whichever completion arrives first. While the
        // request is still waiting for configure, configure's completion owns it; the completion of
        // a run that was already archiving must leave it alone. Before the fix that completion
        // started a pass of its own, then configure's completion saw the request still waiting and
        // queued a second one, so confirm(true) plus fifteen ⌘R gave three passes instead of two.
        // The catalog gate holds the queue configure loads on, so the order is made, not timed.
        do {
            let realHome = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
            let projects = realHome.appendingPathComponent(".workbuddy/projects", isDirectory: true)
            expect(!FileManager.default.fileExists(atPath: projects.path),
                   "ownership: the isolated HOME has no WorkBuddy sources before this section writes its own")
            func write(_ id: String, _ text: String) throws {
                let folder = projects.appendingPathComponent("own-" + id, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let line = try SyntheticFixture.make(.workbuddy, id: id, text: text, date: Date())
                try line.write(to: folder.appendingPathComponent(id + ".jsonl"), options: Data.WritingOptions.atomic)
            }
            let remove = { try? FileManager.default.removeItem(at: projects) }
            try write("once", "一次显式请求只补扫一次")
            defer { remove() }
            func library(_ name: String) throws -> URL {
                let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                    .appendingPathComponent("own-" + name + "-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                return url
            }
            func model() -> AppModel {
                let fresh = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.handoff-own." + UUID().uuidString)!)
                fresh.settings = LocalSettings(historyRange: .year, autoScanOnLaunch: false)
                return fresh
            }
            func settled(_ fresh: AppModel) {
                spin { !fresh.busy && !fresh.preparingLibrary && fresh.idleForTest && fresh.progress.finishedAt != nil }
                // A completion already enqueued on the main queue lands here, so a second
                // pass that a wrong claim would start is counted, not missed.
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                spin { !fresh.busy && !fresh.preparingLibrary && fresh.idleForTest }
            }
            func consent(_ url: URL) {
                UserDefaults.standard.set(true, forKey: "import." + SHA256Hex.hash(string: url.path))
            }
            func open(_ fresh: AppModel, _ url: URL, gate: DispatchSemaphore?) {
                consent(url)
                fresh.testOpen(url, delay: gate)
            }

            // 1. The order that failed: confirm(true) starts the first run, it finishes while
            //    configure is still loading, and fifteen ⌘R are all recorded during configuring.
            //    The run's completion must not spend the request; configure's completion runs it
            //    once, after the explicit library check.
            try write("once", "一次显式请求只补扫一次")
            let first = try library("first")
            let gate = DispatchSemaphore(value: 0)
            let onboarding = model()
            onboarding.testHoldCatalog(gate)
            onboarding.estimate(first)
            spin { onboarding.preview != nil }
            onboarding.confirm(true)
            let immediate = onboarding.scanCount
            expect(immediate == 1, "ownership: confirm(true) starts the first run at once, scans=\(immediate)")
            expect(onboarding.busy, "ownership: the first run is still archiving when the requests arrive")
            for _ in 0..<15 { onboarding.syncNow() }
            expect(onboarding.pendingExplicitRequestVisible && onboarding.scanCount == immediate,
                   "ownership: fifteen requests during configuring stay one recorded request, pending=\(onboarding.pendingExplicitRequestVisible) scans=\(onboarding.scanCount)")
            // The first run finishes on the archive queue while configure still waits on the gate,
            // so its completion sees the request waiting. That is the order that failed.
            spin { !onboarding.busy && onboarding.scanCount == immediate }
            expect(!onboarding.idleForTest && onboarding.pendingExplicitRequestVisible,
                   "ownership: configure is still loading after the first run finished, pending=\(onboarding.pendingExplicitRequestVisible)")
            gate.signal()
            settled(onboarding)
            expect(onboarding.scanCount == immediate + 1,
                   "ownership: the request is archived once after configure, settled=\(onboarding.scanCount) immediate=\(immediate)")
            expect(!onboarding.deferredManual && !onboarding.pendingExplicitRequestVisible,
                   "ownership: the request is no longer pending once it ran, deferred=\(onboarding.deferredManual)")
            expect(ArchiveReader(layout: LibraryLayout(root: first)).summaries().count == 1,
                   "ownership: one session is archived, the extra pass archived nothing new")

            // 2. The same window without a first run: the request is the only pass.
            let second = try library("second")
            let secondGate = DispatchSemaphore(value: 0)
            let plain = model()
            plain.testHoldCatalog(secondGate)
            open(plain, second, gate: nil)
            spin { plain.root == second }
            expect(!plain.idleForTest, "ownership: no-first-run library is still loading")
            for _ in 0..<15 { plain.syncNow() }
            expect(plain.scanCount == 0, "ownership: no-first-run requests start nothing while configuring, scans=\(plain.scanCount)")
            secondGate.signal()
            settled(plain)
            expect(plain.scanCount == 1,
                   "ownership: without a first run the request is exactly one pass, settled=\(plain.scanCount)")

            // 3. Stop withdraws the request while it still waits for configure.
            let third = try library("third")
            let thirdGate = DispatchSemaphore(value: 0)
            let stopped = model()
            stopped.testHoldCatalog(thirdGate)
            stopped.estimate(third)
            spin { stopped.preview != nil }
            stopped.confirm(true)
            let stopImmediate = stopped.scanCount
            for _ in 0..<15 { stopped.syncNow() }
            stopped.cancel()
            expect(!stopped.pendingExplicitRequestVisible && stopped.stopped,
                   "ownership: stop withdraws the waiting request")
            spin { !stopped.busy && stopped.scanCount == stopImmediate }
            thirdGate.signal()
            settled(stopped)
            expect(stopped.scanCount == stopImmediate && !stopped.pendingExplicitRequestVisible,
                   "ownership: a withdrawn request is not archived after configure, settled=\(stopped.scanCount) immediate=\(stopImmediate)")

            // 4. Switching libraries drops the request made for the previous one.
            let from = try library("from"), to = try library("to")
            let switchGate = DispatchSemaphore(value: 0)
            let switcher = model()
            switcher.testHoldCatalog(switchGate)
            switcher.estimate(from)
            spin { switcher.preview != nil }
            switcher.confirm(true)
            let switchImmediate = switcher.scanCount
            for _ in 0..<15 { switcher.syncNow() }
            spin { !switcher.busy && switcher.scanCount == switchImmediate }
            // Switch while the old configure is still held, so its completion is the stale one.
            open(switcher, to, gate: nil)
            spin { switcher.root == to && switcher.idleForTest }
            switchGate.signal()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            spin { !switcher.busy && switcher.idleForTest }
            settled(switcher)
            expect(switcher.scanCount == switchImmediate && !switcher.pendingExplicitRequestVisible,
                   "ownership: switching libraries does not carry the old request into the new one, settled=\(switcher.scanCount) immediate=\(switchImmediate)")

            // 5. A request made while a run is archiving coalesces into the one deferred pass,
            //    and the catalog refresh that lands right after the run's completion adds none.
            let busy = try library("busy")
            let busyModel = model()
            open(busyModel, busy, gate: nil)
            spin { busyModel.root == busy && busyModel.idleForTest }
            let before = busyModel.scanCount
            busyModel.syncNow()
            spin { busyModel.busy }
            for _ in 0..<15 { busyModel.syncNow() }
            expect(busyModel.deferredManual && busyModel.pendingExplicitRequestVisible,
                   "ownership: a request while busy is visible as one deferred pass")
            settled(busyModel)
            busyModel.refresh()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            spin { busyModel.idleForTest }
            expect(busyModel.scanCount == before + 2 && !busyModel.deferredManual,
                   "ownership: busy plus fifteen requests is one coalesced pass, and a later refresh adds none, settled=\(busyModel.scanCount) before=\(before)")

            for url in [first, second, third, from, to, busy] {
                try? FileManager.default.removeItem(at: LibraryLayout(root: url).localStateDirectory)
            }
        }

        // Confirmation must fail closed even if this destination used to be authorized.
        do {
            let fm = FileManager.default
            let defaults = UserDefaults.standard
            let projects = isolated.appendingPathComponent(".workbuddy/projects")
            precondition(!fm.fileExists(atPath: projects.path))
            let project = projects.appendingPathComponent("demo")
            try fm.createDirectory(at: project, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: projects) }
            let id = "00000000-0000-4000-8000-000000000009"
            let line = try SyntheticFixture.make(.workbuddy, id: id, text: "20 days ago",
                                                 date: Date().addingTimeInterval(-20 * 86400))
            try line.write(to: project.appendingPathComponent(id + ".jsonl"))
            for scenario in ["first", "authorized", "switch", "browse"] {
                let model = AppModel()
                let target = isolated.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                let layout = LibraryLayout(root: target)
                let folder = layout.localStateDirectory.appendingPathComponent(model.device.id)
                precondition(folder.resolvingSymlinksInPath().path.hasPrefix(isolated.path + "/"))
                let store = LocalStateStore(directory: folder)
                let key = "import." + SHA256Hex.hash(string: target.path)
                let saved = LibraryPreferences(settings: LocalSettings(historyRange: .year, autoScanOnLaunch: true),
                    deviceNameOverride: "目标", excludedProjectPaths: ["excluded"], excludedSessionIDs: ["skip"])
                try store.savePreferences(saved)
                defaults.removeObject(forKey: "libraryRoot")
                if scenario != "first" { defaults.set(true, forKey: key) }
                if scenario == "switch" {
                    // A previously authorized target must have an actual binding, just
                    // like the authorized and browse cases. A path flag alone is legacy.
                    model.testOpen(target, delay: nil)
                    spin { model.idleForTest }
                    expect(model.root == target && model.canArchive && model.scanCount == 0,
                           "switch previously authorized target is bound without scanning")
                    let old = isolated.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try fm.createDirectory(at: old, withIntermediateDirectories: true)
                    model.estimate(old)
                    spin { model.preview != nil }
                    model.confirm(false)
                    spin { model.idleForTest }
                } else if scenario != "first" {
                    model.testOpen(target, delay: nil)
                    defaults.set(target.path, forKey: "libraryRoot")
                    spin { model.idleForTest }
                    model.sourceChanged()
                    expect(model.hasQueuedScanForTest, "\(scenario) pending source event before confirmation")
                }
                let prior = model.root
                let priorSettings = model.settings
                let lastRoot = defaults.string(forKey: "libraryRoot")
                model.estimate(target)
                spin { model.preview != nil }
                expect(model.preview != nil && model.settings.historyRange == .year, "\(scenario) target loaded")
                model.settings.historyRange = .week
                model.settings.includeSubagents = true
                let draft = model.settings
                let full = scenario == "authorized" || scenario == "switch"
                if full { model.confirmationWriteError = CocoaError(.fileWriteOutOfSpace) }
                else { try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path) }
                defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
                model.confirm(true)
                model.syncNow()
                model.sourceChanged()
                spin { !model.busy && model.idleForTest }
                expect(model.choosing && model.candidate == target && model.preview != nil && model.settings == draft
                       && model.saveFailure.contains(full ? "磁盘已满" : "权限"), "\(scenario) failed save keeps draft and error")
                expect(model.root == prior && defaults.string(forKey: "libraryRoot") == lastRoot
                       && defaults.object(forKey: key) == nil && store.loadPreferences() == saved,
                       "\(scenario) no stale consent, root change or preference overwrite")
                let restarted = AppModel()
                restarted.restore()
                spin { restarted.idleForTest }
                RunLoop.main.run(until: Date().addingTimeInterval(0.65))
                let count = ArchiveReader(layout: layout).summaries().count
                expect([model, restarted].allSatisfy { !$0.busy && !$0.hasQueuedScanForTest && $0.scanCount == 0 && !$0.canArchive }
                       && count == 0, "\(scenario) no queued scan or restored import, 20-day sessions=\(count)")
                if scenario == "browse" {
                    defaults.set(true, forKey: key)
                    model.confirm(false)
                    spin { model.idleForTest }
                    expect(!model.choosing && !model.canArchive && model.scanCount == 0 && model.saveFailure.isEmpty
                           && store.loadPreferences() == saved, "read-only browse revokes consent without saving")
                    continue
                }
                if scenario == "switch" {
                    model.cancelConfirmation()
                    expect(model.root == prior && model.settings == priorSettings && model.candidate == nil
                           && model.preview == nil && model.saveFailure.isEmpty, "cancel restores original library draft")
                    model.estimate(target)
                    spin { model.preview != nil }
                    model.settings = draft
                }
                model.confirmationWriteError = nil
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
                model.confirm(true)
                // A first confirmation writes the draft onto the preferences already stored for
                // that destination and always turns on rolling retention for a newly authorized
                // library. Everything else on disk (name, exclusions) is kept as it was.
                var expected = saved
                expected.settings.autoScanOnLaunch = draft.autoScanOnLaunch
                expected.settings.historyRange = draft.historyRange
                expected.settings.rollingRetention = true
                expected.settings.includeAutomations = draft.includeAutomations
                expected.settings.includeSubagents = draft.includeSubagents
                expected.didResetRange = false
                let committed = store.loadPreferences()
                expect(model.root == target && model.canArchive && model.scanCount == 1 && model.saveFailure.isEmpty
                       && committed == expected && model.name == "目标", "\(scenario) retry commits target before scan")
                expect(committed.settings.rollingRetention == true && committed.deviceNameOverride == "目标",
                       "\(scenario) first confirmation enables rolling retention on the target library")
                spin { !model.busy && model.idleForTest && model.progress.finishedAt != nil }
                let after = ArchiveReader(layout: layout).summaries().count
                expect(model.progress.finishedAt != nil && model.scanCount == 1 && after == 0,
                       "\(scenario) week retry finished, 20-day sessions=\(after)")
                model.setBrowseOnly()
                if scenario == "first" {
                    model.estimate(target)
                    spin { model.preview != nil }
                    model.settings.historyRange = .year
                    model.confirm(true)
                    spin { !model.busy && model.idleForTest && model.progress.finishedAt != nil }
                    expect(ArchiveReader(layout: layout).summaries().count == 1, "year positive control includes 20-day session")
                    model.setBrowseOnly()
                }
            }
        }

        // S1. While an archive is running, the sheet's Save button and its ⌘S shortcut are both
        // unavailable, so a save cannot silently drop the draft and close the sheet. When the
        // archive finishes, saving works again and applies exactly the draft that was typed.
        do {
            let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("hint-busysave-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let model = AppModel(appearanceDefaults: UserDefaults(suiteName: "com.wshoto.handoff-busysave." + UUID().uuidString)!)
            UserDefaults.standard.set(true, forKey: "import." + SHA256Hex.hash(string: url.path))
            model.testOpen(url, delay: nil)
            spin { model.root == url && model.idleForTest }
            let stateDirectory = LibraryLayout(root: url).localStateDirectory.appendingPathComponent(model.device.id)
            let settingsFile = stateDirectory.appendingPathComponent("settings.json")

            // The settings already in effect, on disk, before the sheet is opened.
            model.settings = LocalSettings(historyRange: .year)
            precondition(model.save() && model.saveFailure.isEmpty, "S1 baseline save")
            let baselineBytes = try Data(contentsOf: settingsFile)
            let baseline = model.settings

            var sheet: [PreferencesView.Action: () -> Void] = [:]
            var draft: Binding<LocalSettings>?
            model.preferences = true
            var generation = 0
            func makeBusySheet() -> some View {
                generation += 1
                let current = generation
                return PreferencesView(inspectDraft: { if current == generation { draft = $0 } },
                                       inspectActions: { if current == generation { sheet = $0 } })
                    .environmentObject(model).id(current)
            }
            let frame = CGRect(x: 0, y: 0, width: 660, height: 640)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: makeBusySheet())
            func flushBusy() {
                window.contentView!.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            }
            flushBusy()
            expect(draft?.wrappedValue.historyRange == .year, "S1: the sheet opens showing the settings in effect")
            // The user types a draft while the archive runs.
            draft?.wrappedValue.historyRange = .week
            model.busy = true
            flushBusy()

            if let save = sheet[.save] {
                save()
                flushBusy()
                expect(model.preferences, "S1: Save while busy keeps the sheet open")
                expect(model.settings == baseline, "S1: Save while busy leaves the model's settings alone, range=\(model.settings.historyRange)")
                expect((try? Data(contentsOf: settingsFile)) == baselineBytes, "S1: Save while busy writes nothing to disk")
                expect(draft?.wrappedValue.historyRange == .week, "S1: Save while busy keeps the draft, range=\(String(describing: draft?.wrappedValue.historyRange))")
                expect(model.saveFailure.isEmpty, "S1: Save while busy shows no error, got \"\(model.saveFailure)\"")
            } else { expect(false, "S1: the sheet offers Save") }
            // ⌘S is delivered to the offscreen window as a process-local key event, the way
            // AppKit hands the user's own keystroke to the key window. It never reaches the
            // system event stream, so no frontmost app and no real keyboard is involved.
            func pressCommandS() {
                guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1),
                      let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [.command],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1) else {
                    expect(false, "S1: a ⌘S key event can be built"); return
                }
                window.sendEvent(down)
                window.sendEvent(up)
                flushBusy()
            }
            pressCommandS()
            expect(model.preferences, "S1: ⌘S while busy keeps the sheet open")
            expect(model.settings == baseline, "S1: ⌘S while busy leaves the model's settings alone, range=\(model.settings.historyRange)")
            expect((try? Data(contentsOf: settingsFile)) == baselineBytes, "S1: ⌘S while busy writes nothing to disk")
            expect(draft?.wrappedValue.historyRange == .week, "S1: ⌘S while busy keeps the draft, range=\(String(describing: draft?.wrappedValue.historyRange))")

            // The archive finishes: the same sheet, the same draft, and Save now works.
            model.busy = false
            flushBusy()
            expect(draft?.wrappedValue.historyRange == .week, "S1: finishing the archive keeps the draft, range=\(String(describing: draft?.wrappedValue.historyRange))")
            pressCommandS()
            expect(!model.preferences, "S1: ⌘S after the archive closes the sheet")
            expect(model.settings.historyRange == .week && model.saveFailure.isEmpty, "S1: ⌘S after the archive applies the draft, range=\(model.settings.historyRange)")
            expect(LocalStateStore(directory: stateDirectory).loadPreferences().settings.historyRange == .week, "S1: ⌘S after the archive puts the draft on disk")

            // The button on its own, from a fresh sheet: the settings ⌘S just saved are what
            // it opens with, a new draft survives an archive that runs in between, and the
            // button then applies exactly that draft.
            let afterShortcut = model.settings
            let afterShortcutBytes = try Data(contentsOf: settingsFile)
            model.preferences = true
            window.contentView = NSHostingView(rootView: makeBusySheet())
            flushBusy()
            expect(model.preferences, "S1: the reopened sheet is open")
            expect(draft?.wrappedValue.historyRange == .week, "S1: the reopened sheet shows the settings ⌘S saved")
            draft?.wrappedValue.historyRange = .quarter
            model.busy = true
            flushBusy()
            if let saveWhileBusy = sheet[.save] {
                saveWhileBusy()
                flushBusy()
                expect(model.preferences, "S1: the button while busy keeps the reopened sheet open")
                expect(model.settings == afterShortcut && (try? Data(contentsOf: settingsFile)) == afterShortcutBytes,
                       "S1: the button while busy leaves the saved settings and the file alone")
                expect(draft?.wrappedValue.historyRange == .quarter, "S1: the button while busy keeps the new draft, range=\(String(describing: draft?.wrappedValue.historyRange))")
                model.busy = false
                flushBusy()
                saveWhileBusy()
                flushBusy()
                expect(!model.preferences, "S1: the button after the archive closes the sheet")
                expect(model.settings.historyRange == .quarter && model.saveFailure.isEmpty, "S1: the button after the archive applies the new draft, range=\(model.settings.historyRange)")
                expect(LocalStateStore(directory: stateDirectory).loadPreferences().settings.historyRange == .quarter, "S1: the new draft is what reaches disk after the archive")
            } else { expect(false, "S1: the reopened sheet offers Save") }
            window.contentView = nil
            try? FileManager.default.removeItem(at: LibraryLayout(root: url).localStateDirectory)
        }

        print("failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    @MainActor private static func spin(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }
}
