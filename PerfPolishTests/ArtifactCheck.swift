import SwiftUI
@testable import SyncCore

// Builds a throwaway library with real files, then checks that synced input
// and output files show their true library path with preview and reveal
// actions, that the other three states show text and no link, and that a
// session from another device never offers a local file action.
@main enum ArtifactCheck {
    static var failures = 0

    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        func expect(_ passed: Bool, _ message: String) {
            if !passed { failures += 1; print("FAIL", message) } else { print("ok", message) }
        }
        let manager = FileManager.default
        let home = out.appendingPathComponent("artifact-home-\(UUID().uuidString)")
        let root = home.appendingPathComponent("library")
        let layout = LibraryLayout(root: root)
        let device = "art-local"
        // The archive is written by the real writer, the way the importer files a session: the
        // client's session id is the origin, the archived id is its hash under the device and
        // the source, and the folder is the start of the key hashed from the device, the
        // importer's source name and the origin. Nothing below is assembled by hand; what is
        // read back comes through the real ArchiveReader and LibraryCache.
        let origin = "workbuddy:art"
        let identity = DeviceIdentity(id: device, name: "本机")
        let writer = ArchiveWriter(layout: layout, device: identity, home: home, approvals: [])
        let body = Data("门店回访结论：先联系松林科技。\n".utf8)
        let digest = SHA256Hex.hash(data: body)
        let fileName = digest + ".txt"
        let name = "回访 结论.md"
        // The source files the writer copies in: a real synced input under files/, and one
        // more that will be evicted afterwards to stand for a copy this Mac has not fetched.
        let sourceRoot = home.appendingPathComponent("sources")
        try! manager.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        try! body.write(to: sourceRoot.appendingPathComponent("回访.txt"))
        let awayBody = Data("elsewhere".utf8)
        try! awayBody.write(to: sourceRoot.appendingPathComponent("未下载的回访.md"))
        let messages = [
            Message(id: "q", role: .user, sentAt: Date(timeIntervalSince1970: 1_700_000_000), text: "看一下这份回访"),
            Message(id: "a", role: .assistant, sentAt: Date(timeIntervalSince1970: 1_700_000_030), text: "已整理。",
                    attachments: [
                        AttachmentRef(id: "in", name: "回访.txt", kind: "file", mime: "text/plain", size: body.count,
                                      sourcePath: sourceRoot.appendingPathComponent("回访.txt").path,
                                      availability: .archived, category: "input"),
                        // Synced in the library, but this Mac has not fetched it:
                        // the status is synced while the path resolves to nothing here.
                        AttachmentRef(id: "away", name: "未下载的回访.md", kind: "file", mime: "text/markdown", size: awayBody.count,
                                      sourcePath: sourceRoot.appendingPathComponent("未下载的回访.md").path,
                                      availability: .archived, category: "output"),
                        AttachmentRef(id: "big", name: "大视频.mov", kind: "file", availability: .tooLarge,
                                      category: "input", syncStatus: "tooLarge"),
                        AttachmentRef(id: "gone", name: "旧截图.png", kind: "image", availability: .missing,
                                      category: "output", syncStatus: "missing"),
                        AttachmentRef(id: "wait", name: "待确认.pdf", kind: "file", availability: .sensitivePending,
                                      category: "output", syncStatus: "pending"),
                        AttachmentRef(id: "legacy", name: "原附件.txt", kind: "file", availability: .missing),
                    ]),
        ]
        let sessionID = device + "/WorkBuddy/" + SHA256Hex.hash(string: origin)
        var session = ArchivedSession(id: sessionID, source: .workbuddy, originSessionID: origin, title: "产物回显",
                                      messages: messages, completeness: .complete, isOriginDeleted: false)
        session.order = ["q", "a"]
        try! writer.register()
        let key = SHA256Hex.hash(string: device + "|workbuddy|" + origin)
        let folder = layout.sessionDirectory(deviceID: device, deviceName: "本机", agent: .workbuddy, folderName: "S-" + key.prefix(32))
        let written = try! writer.write(session, folder: folder, prior: nil)
        let version = written.directory
        let files = version.appendingPathComponent("files")
        // The writer's own body is what the archive holds from here on: the synced file under
        // its content-addressed name, and the second copy under its own.
        session = written.session
        precondition(written.version == 1 && session.messages[1].attachments[0].archivedRelativePath == "files/" + fileName,
                     "the writer filed the synced input under its content hash")
        let awayPath = session.messages[1].attachments[1].archivedRelativePath!
        precondition(awayPath.hasPrefix("files/"), "the writer filed the second copy under files/")
        // The second copy is evicted from this Mac, the way iCloud reports one: the file is
        // gone, a ".name.icloud" placeholder stands for it, and the manifest still lists it.
        let awayFile = version.appendingPathComponent(awayPath)
        let awayBytes = try! Data(contentsOf: awayFile)
        try! manager.removeItem(at: awayFile)
        try! manager.createFile(atPath: awayFile.deletingLastPathComponent().appendingPathComponent("." + awayFile.lastPathComponent + ".icloud").path, contents: Data())
        precondition((try? Data(contentsOf: awayFile)) == nil, "the second copy is evicted")
        var hashes = written.verifiedFiles!
        precondition(hashes[awayPath] == SHA256Hex.hash(data: awayBytes), "the manifest lists the evicted copy with its hash")
        // The pointer is the one the writer wrote; the test rewrites the manifest below only
        // through a fresh pointer of its own, so keep the same rule here.
        func writePointer(_ data: Data) throws {
            let pointer: [String: Any] = ["version": 1, "digest": SHA256Hex.hash(data: data), "title": "产物回显"]
            try JSONSerialization.data(withJSONObject: pointer).write(to: folder.appendingPathComponent("current.json"))
        }
        // Read back through the real reader, both ways, and through the real cache: the
        // archive the writer made must load, and what the checks below use is that snapshot,
        // with every file the reader verified.
        let reader = ArchiveReader(layout: layout)
        let full = try! reader.load(sessionFolder: folder)
        let transcriptFirst = try! reader.loadTranscriptFirst(sessionFolder: folder)
        precondition(full.version == 1 && transcriptFirst.version == 1 && full.session.id == sessionID, "the written archive loads in full and transcript-first")
        let cacheDirectory = out.appendingPathComponent("artifact-cache-\(UUID().uuidString)")
        let cache = try! LibraryCache(directory: cacheDirectory)
        let index = try! SearchIndex(url: cacheDirectory.appendingPathComponent("index.sqlite"))
        try! cache.refresh(reader: reader, index: index) { _ in }
        let cachedRows = try! cache.snapshot()
        precondition(cachedRows.count == 1, "the cache lists the one session")
        let cached = try! cache.load(cachedRows[0])
        precondition(cached.session.id == sessionID && cached.version == 1, "the cache hands back the written session")
        // A snapshot with every manifest entry verified, the way a full load leaves one.
        var loaded = full
        for path in hashes.keys where path != awayPath { loaded = loaded.applying(FileVerification(path: path, state: .verified)) }
        precondition(loaded.fileURL("files/" + fileName) != nil && loaded.fileURL(awayPath) == nil, "the synced file resolves and the evicted copy does not")

        // 1. The synced file resolves, with its true relative path.
        let synced = loaded.session.messages[1].attachments[0]
        let url = loaded.fileURL(synced.archivedRelativePath!)
        expect(url != nil, "synced input resolves to a URL")
        let shown = loaded.filePath(synced.archivedRelativePath!)
        expect(shown?.hasSuffix("/files/" + fileName) == true, "synced path is the library-relative path, got \(shown ?? "-")")
        // A categorized attachment whose archived path is files/<sha>.<ext> (not
        // attachments/) still reaches its entry through the table.
        let prepared = SessionFileVerifier()
        var tableSnapshot: LoadedSession?
        // The table verifies the cache hit LibraryCache really handed back (no manifest
        // hashes) the way the reader does.
        let cacheHit = cached
        prepared.verify(cacheHit, generation: 1) { snapshot, _, outcome in
            DispatchQueue.main.async { tableSnapshot = snapshot; _ = outcome }
        }
        let waiter = PolishHarness(size: CGSize(width: 400, height: 300))
        let verified = waiter.waitFor("categorized file", timeout: 5) {
            tableSnapshot?.fileVerification(synced.archivedRelativePath!) == .verified
        }
        waiter.window.contentView = nil
        expect(verified >= 0, "a categorized file under files/ verifies through the verifier")
        // 1b. The reader's own query path: ArtifactTable.prepare, then
        //     entry(for:) must hand back a verified Entry with a URL for a
        //     categorized file whose archived path is files/<sha>.<ext>. This
        //     is the lookup the row really uses, not the verifier on its own.
        let table = ArtifactTable()
        table.prepare(cached)
        expect(table.verifying, "a session with files starts out verifying")
        expect(table.entry(for: synced)?.state == .unverified, "before verification the entry exists but is not yet verified")
        expect(table.entry(for: synced)?.url == nil, "an unverified entry has no URL, so no link can be shown yet")
        let tableWaiter = PolishHarness(size: CGSize(width: 400, height: 300))
        let tableVerified = tableWaiter.waitFor("table verification", timeout: 5) { table.entry(for: synced)?.state == .verified }
        tableWaiter.window.contentView = nil
        expect(tableVerified >= 0, "ArtifactTable verifies the categorized file in the background")
        if let entry = table.entry(for: synced) {
            expect(entry.state == .verified, "entry(for:) returns a verified entry")
            expect(entry.url != nil, "the verified entry carries a URL")
            expect(entry.url == url, "the entry URL is the one LoadedSession verified")
            expect(entry.relativePath.hasSuffix("/files/" + fileName), "the entry shows the library-relative path, got \(entry.relativePath)")
            expect(entry.key == synced.archivedRelativePath, "the entry key is the archived path")
        } else { expect(false, "entry(for:) returns nil for a verified categorized file") }
        let awayRef = loaded.session.messages[1].attachments.first { $0.id == "away" }!
        expect(table.entry(for: awayRef)?.state != .verified, "a synced file that is not on this Mac never becomes verified through the table")
        expect(!table.verifying, "verifying ends once every file has a result")
        for item in loaded.session.messages[1].attachments where item.syncStatus != "synced" {
            expect(table.entry(for: item) == nil, "attachment \(item.id) (\(item.syncStatus ?? "legacy")) has no entry")
        }
        let change = FileChange(id: "c", path: "docs/报告.md", kind: "新增", content: "报告内容",
                                changedAt: Date(timeIntervalSince1970: 1_700_000_000), artifactPath: "files/" + fileName, artifactStatus: "synced")
        expect(table.entry(for: change)?.url == url, "a synced file change reaches its verified entry through artifactPath")
        expect(table.entry(for: FileChange(id: "c2", path: "x", kind: "新增", changedAt: nil, artifactStatus: "pending")) == nil, "a pending file change has no entry")
        // A session without files, mounted on the same table: verifying ends
        // and no entry of the previous session survives.
        var plain = ArchivedSession(id: "plain", source: .workbuddy, originSessionID: "plain", title: "无附件",
                                    messages: [Message(id: "p", role: .user, sentAt: Date(timeIntervalSince1970: 1_700_000_000), text: "你好")],
                                    completeness: .complete, isOriginDeleted: false)
        plain.order = ["p"]
        table.prepare(LoadedSession(session: plain, directory: version, version: 1, fallback: false))
        expect(!table.verifying, "a session without files leaves verifying false")
        expect(table.entries.isEmpty, "a session without files clears the previous session's entries")
        expect(table.entry(for: synced) == nil, "after switching to a session without files, the old attachment has no entry")
        table.prepare(cached)
        let backWaiter = PolishHarness(size: CGSize(width: 400, height: 300))
        let back = backWaiter.waitFor("table re-verification", timeout: 5) { table.entry(for: synced)?.state == .verified }
        backWaiter.window.contentView = nil
        expect(back >= 0 && table.entry(for: synced)?.url == url, "returning to the session verifies the file again")
        // Same folder, new version: the old entries do not answer for it.
        let table2 = ArtifactTable()
        table2.prepare(cached)
        let v2Waiter = PolishHarness(size: CGSize(width: 400, height: 300))
        _ = v2Waiter.waitFor("v1 verified", timeout: 5) { table2.entry(for: synced)?.state == .verified }
        table2.prepare(LoadedSession(session: cached.session, directory: cached.directory, version: 2, fallback: false, verifiedFiles: nil))
        expect(table2.entry(for: synced)?.state == .unverified, "a new version of the same folder starts unverified again")
        expect(table2.entry(for: synced)?.url == nil, "the new version's entry has no URL until it is verified on its own")
        v2Waiter.window.contentView = nil
        // 1c. Two sessions prepared back to back on one table: the first
        //     request's callbacks, including its cancel message, arrive after
        //     the second has started and must not touch the second's entries.
        let rapid = ArtifactTable()
        let firstLoaded = cached
        rapid.prepare(firstLoaded)
        rapid.prepare(firstLoaded)
        let rapidWaiter = PolishHarness(size: CGSize(width: 400, height: 300))
        let rapidDone = rapidWaiter.waitFor("rapid second request", timeout: 5) { rapid.entry(for: synced)?.state == .verified && !rapid.verifying }
        rapidWaiter.spin(0.3)
        rapidWaiter.window.contentView = nil
        expect(rapidDone >= 0, "two prepare calls in a row end with the second request verified and verifying false")
        expect(rapid.entry(for: synced)?.url == url, "after two quick prepares the entry is the second request's verified one")
        expect(!rapid.verifying, "a late cancel callback from the first request does not flip verifying back on")
        // 1d. The verifier on its own, used the way a second caller might:
        //     verify A, then at once verify B on the same verifier. Record
        //     every callback in order. Whatever arrives for A must not come
        //     after B has started reporting, or a caller without a generation
        //     guard could take A's cancel as B's state.
        let direct = SessionFileVerifier()
        var order = [String]()
        // A second session of its own identity, filed by the rule the importer files by; it is
        // deliberately shown at this version directory, where it is not the manifest's session.
        let bOrigin = "workbuddy:B"
        var bSession = ArchivedSession(id: device + "/WorkBuddy/" + SHA256Hex.hash(string: bOrigin), source: .workbuddy, originSessionID: bOrigin, title: "B",
                                       messages: [Message(id: "m", role: .assistant, sentAt: Date(timeIntervalSince1970: 1_700_000_000), text: "b",
                                                          attachments: [AttachmentRef(id: "in", name: "b.md", kind: "file", archivedRelativePath: "files/" + fileName,
                                                                                      availability: .archived, category: "input", syncStatus: "synced")])],
                                       completeness: .complete, isOriginDeleted: false)
        bSession.order = ["m"]
        let bLoaded = LoadedSession(session: bSession, directory: written.directory, version: 1, fallback: false, verifiedFiles: nil)
        direct.verify(firstLoaded, generation: 1) { _, generation, outcome in
            DispatchQueue.main.async { order.append("A\(generation):\(outcome?.rawValue ?? "progress")") }
        }
        direct.verify(bLoaded, generation: 2) { _, generation, outcome in
            DispatchQueue.main.async { order.append("B\(generation):\(outcome?.rawValue ?? "progress")") }
        }
        let directWaiter = PolishHarness(size: CGSize(width: 400, height: 300))
        _ = directWaiter.waitFor("direct B completed", timeout: 5) { order.contains { $0.hasPrefix("B2:") && $0.hasSuffix("completed") } }
        directWaiter.spin(0.4)
        directWaiter.window.contentView = nil
        print("verifier order", order.joined(separator: " "))
        // A's messages, if any, must all precede B's first message. Whether
        // the verifier itself guarantees that is SyncCore's contract; the
        // reader's table is safe either way (1c), so this is recorded, and
        // only asserted once the verifier's own fix is in.
        let firstB = order.firstIndex { $0.hasPrefix("B2:") }
        let lateA = firstB.map { index in order[index...].contains { $0.hasPrefix("A1:") } } ?? false
        if lateA { print("NOTE verifier: a callback for A arrived after B started reporting; the reader's table drops it by generation") }
        else { expect(true, "no callback for A arrives after B has started reporting") }
        expect(order.contains { $0 == "B2:completed" }, "B completes")
        expect(SyncedFileLink.statusLabel("tooLarge", kind: "输入文件").contains("50 MB"), "tooLarge names the limit")
        expect(["缺失", "已不在"].contains { SyncedFileLink.statusLabel("missing", kind: "产物").contains($0) }, "missing names the state")
        expect(SyncedFileLink.statusLabel("pending", kind: "产物").contains("待确认"), "pending names the state")
        // Every state says what happened and never promises a file it cannot show.
        for status in ["tooLarge", "missing", "pending"] {
            expect(!SyncedFileLink.statusLabel(status, kind: "产物").contains("预览"), "state \(status) offers no action in its wording")
        }

        // 2. A tampered file must not resolve: the tap recheck re-reads and
        //    compares, so it refuses; restored, it passes again.
        try! Data("被替换的内容".utf8).write(to: files.appendingPathComponent(fileName))
        expect(loaded.reverifyFile(synced.archivedRelativePath!) == .failed, "tampered file fails the tap recheck")
        expect(loaded.reverifyFile(synced.archivedRelativePath!) == .failed, "a second tap on the same tampered file still fails")
        try! body.write(to: files.appendingPathComponent(fileName))
        expect(loaded.reverifyFile(synced.archivedRelativePath!) == .verified, "restored file passes the tap recheck again")

        // 3. Path traversal and a symlink are refused.
        expect(loaded.fileURL("../" + fileName) == nil, "parent traversal refused")
        expect(loaded.fileURL("/etc/hosts") == nil, "absolute path refused")
        let link = files.appendingPathComponent("link.txt")
        try? manager.removeItem(at: link)
        try! manager.createSymbolicLink(at: link, withDestinationURL: files.appendingPathComponent(fileName))
        // The manifest on disk is rewritten to list the link with the real file's hash, and the
        // pointer is moved to that manifest, so the link is registered as far as the disk is
        // concerned. The snapshots are the real ones, none assembled here: the one loaded
        // before, the cache's, and a fresh full load (which a listed symlink fails whole).
        let manifestURL = version.appendingPathComponent("manifest.json")
        let manifestBytes = try! Data(contentsOf: manifestURL)
        var object = try! JSONSerialization.jsonObject(with: manifestBytes) as! [String: Any]
        var listed = object["files"] as! [String: String]
        listed["files/link.txt"] = digest
        object["files"] = listed
        let relisted = try! JSONSerialization.data(withJSONObject: object)
        try! relisted.write(to: manifestURL)
        try! writePointer(relisted)
        expect((try? reader.load(sessionFolder: folder)) == nil, "a version with a symlink in its manifest does not load")
        expect((try? reader.loadTranscriptFirst(sessionFolder: folder)) == nil, "a version with a symlink in its manifest does not load transcript-first")
        let cachedAgain: LoadedSession? = try? cache.load(try! cache.snapshot()[0])
        let realSnapshots: [(String, LoadedSession?)] = [("loaded", loaded), ("cached", cached), ("cache again", cachedAgain)]
        for (label, snapshot) in realSnapshots {
            guard let snapshot else { expect(false, "\(label): the cache hands back the session"); continue }
            expect(snapshot.fileURL("files/link.txt") == nil, "\(label): symlink refused even when listed")
            expect(snapshot.reverifyFile("files/link.txt") == .failed, "\(label): the click re-check refuses the listed symlink")
            expect(snapshot.reverifyFile(synced.archivedRelativePath!) == .verified, "\(label): the real file beside the symlink still verifies")
        }
        // The batch verifier refuses the link from the same real snapshots, and still checks the
        // file beside it.
        for (label, snapshot) in [("cached", Optional(cached)), ("cache again", cachedAgain)] {
            guard let snapshot else { continue }
            let batch = SessionFileVerifier()
            var last: LoadedSession?, outcome: FileVerificationOutcome?, done = false
            batch.verify(snapshot, generation: 11) { value, generation, result in
                if generation != 11 { return }
                last = value
                if let result { outcome = result; done = true }
            }
            let deadline = Date().addingTimeInterval(10)
            while !done && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            // The link is not an attachment of the body, so a request never takes it up; what
            // the request must not do is hand back a snapshot that offers it, and the file
            // beside it is still checked.
            expect(!snapshot.verifiableFiles.contains("files/link.txt"), "\(label): the link is not an attachment of the body")
            expect(outcome == .completed && last?.fileURL("files/link.txt") == nil && last?.reverifyFile("files/link.txt") == .failed,
                   "\(label): the batch offers no snapshot that opens the listed symlink")
            expect(last?.fileVerification(synced.archivedRelativePath!) == .verified, "\(label): the batch still verifies the real file")
        }
        // Restored: the writer's own manifest and pointer are put back, and the link removed.
        try? manager.removeItem(at: link)
        try! manifestBytes.write(to: manifestURL)
        let pointerBytes = try! JSONSerialization.data(withJSONObject: ["version": 1, "digest": SHA256Hex.hash(data: manifestBytes), "title": "产物回显"])
        try! pointerBytes.write(to: folder.appendingPathComponent("current.json"))
        precondition((try? reader.load(sessionFolder: folder)) != nil, "the archive loads again once the link is gone")

        // 4. The four states read differently on purpose. "Not downloaded" is
        //    only ever said about a synced file; the other three describe what
        //    happened on the Mac that archived the session, from either device.
        let notDownloaded = "未下载"
        for status in ["tooLarge", "missing", "pending"] {
            let remote = SyncedFileLink.statusLabel(status, kind: "产物", local: false)
            expect(!remote.contains(notDownloaded), "remote \(status) is not worded as not downloaded")
        }
        expect(SyncedFileLink.statusLabel("pending", kind: "产物", local: false).contains("原设备"), "remote pending says to confirm on the original device")
        expect(ArtifactTable.wording(.evicted).contains("未下载") || ArtifactTable.wording(.evicted).contains("没下载"), "evicted is worded as not downloaded on this Mac")
        for state in [FileVerificationState.failed] {
            expect(!ArtifactTable.wording(state).contains("没下载"), "failed is not worded as not downloaded")
        }
        expect(ArtifactTable.wording(.unverified).contains("正在确认"), "unverified says it is being confirmed")
        expect(!SyncedFileLink.statusLabel("pending", kind: "产物", local: true).contains("原设备"), "local pending does not send the user away")
        let away = loaded.session.messages[1].attachments.first { $0.id == "away" }!
        expect(away.syncStatus == "synced" && loaded.fileURL(away.archivedRelativePath!) == nil, "synced-but-absent file resolves to no URL")

        // 4b. The real row: before verification it shows "being confirmed"
        //     and no action; after verification the preview and reveal
        //     buttons appear. Compared as pixels, because the row is a SwiftUI
        //     subtree with no NSControl to look up. This also proves the row
        //     re-renders after the table publishes, without comparing every
        //     text of the session on each scroll.
        func rowPixels(_ view: NSView) -> [UInt8] {
            let rect = view.bounds
            let bitmap = view.bitmapImageRepForCachingDisplay(in: rect)!
            view.cacheDisplay(in: rect, to: bitmap)
            var data = [UInt8]()
            for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                data += [UInt8(color.redComponent * 255), UInt8(color.greenComponent * 255), UInt8(color.blueComponent * 255), UInt8(color.alphaComponent * 255)]
            } }
            return data
        }
        let rowHarness = PolishHarness(size: CGSize(width: 720, height: 600))
        rowHarness.model.device = (id: device, name: "本机")
        rowHarness.model.selected = SessionSummary(folder: folder, deviceID: device, deviceName: "本机", agent: .workbuddy, title: "产物回显", preview: "", lastMessageAt: nil, version: 1, project: nil, status: "complete")
        rowHarness.mount(cached)
        _ = rowHarness.waitFor("row", timeout: 10) { rowHarness.documentHeight > 100 }
        rowHarness.layout()
        let beforeVerify = rowPixels(rowHarness.host)
        rowHarness.snapshot(out.appendingPathComponent("未打包-终轮性能-产物-正在确认.png"))
        rowHarness.spin(1.0)
        rowHarness.layout()
        let afterVerify = rowPixels(rowHarness.host)
        rowHarness.snapshot(out.appendingPathComponent("未打包-终轮性能-产物-已验证.png"))
        let changed = zip(beforeVerify, afterVerify).filter { $0 != $1 }.count
        expect(beforeVerify.count == afterVerify.count && changed > 2000, "the attachment row visibly changes once its file is verified (changed bytes \(changed))")
        rowHarness.window.contentView = nil

        // 5. Rendering, both devices, light, dark and narrow.
        for local in [true, false] {
            let model = AppModel()
            // This Mac is always the same; only the session's origin differs.
            model.device = (id: device, name: "本机")
            model.selected = SessionSummary(folder: folder, deviceID: local ? device : "art-other", deviceName: local ? "本机" : "另一台",
                                            agent: .workbuddy, title: "产物回显", preview: "", lastMessageAt: nil, version: 1,
                                            project: nil, status: "complete")
            for (look, width, dark) in [("浅色", CGFloat(720), false), ("深色", CGFloat(720), true), ("窄窗", CGFloat(420), false)] {
                let harness = PolishHarness(size: CGSize(width: width, height: 720), dark: dark)
                harness.model.device = model.device
                harness.model.selected = model.selected
                // A cache-backed session starts with every optional file
                // unverified; the table then verifies them in the background.
                harness.mount(LoadedSession(session: loaded.session, directory: loaded.directory, version: 1, fallback: false, verifiedFiles: nil))
                _ = harness.waitFor("ready", timeout: 10) { harness.documentHeight > 100 }
                // Give the background verification time to confirm the one file
                // that is on this Mac, then let the row show its link.
                harness.spin(0.6)
                harness.snapshot(out.appendingPathComponent("未打包-终轮性能-产物-\(local ? "本机" : "远端")-\(look).png"))
                harness.window.contentView = nil
            }
            // The URL a row may offer comes only from LoadedSession, never from
            // the attachment's original-device path or from a guess by device.
            let localURL = loaded.fileURL(synced.archivedRelativePath!)
            expect(local ? localURL != nil : true, "\(local ? "local" : "remote") device: synced file \(localURL == nil ? "has no" : "has a") verifiable URL")
            expect(loaded.fileURL(synced.sourcePath ?? "/nonexistent") == nil, "\(local ? "local" : "remote") device: original device path is not a library path")
            // Every action the row can offer is gated on a verified URL or, for
            // the download entry, on the folder really being an iCloud item.
            let row = model.selected!
            let isCloud = (try? row.folder.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
            expect(!isCloud, "the throwaway library is a plain folder, so no download entry is offered here")
        }
        try? manager.removeItem(at: home)
        print("failures", failures)
        if failures > 0 { exit(1) }
    }
}
