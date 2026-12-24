import SwiftUI
@testable import SyncCore

// The two file entries of the reader: paths written in the text of a
// conversation held on this Mac, and the promise that a row's body never reads
// a file. Everything runs in a throwaway folder under the output directory.
@main enum FileEntryCheck {
    static var failures = 0

    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        func expect(_ passed: Bool, _ message: String) {
            if !passed { failures += 1; print("FAIL", message) } else { print("ok", message) }
        }
        let manager = FileManager.default
        // A stand-in home, so nothing in the real home is opened or resolved.
        let home = out.appendingPathComponent("file-entry-home-\(UUID().uuidString)")
        try! manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        func make(_ name: String, _ text: String = "内容") -> URL {
            let url = home.appendingPathComponent(name)
            try! manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! Data(text.utf8).write(to: url)
            return url
        }
        let doc = make("项目 报告/季度 总结.txt")
        let folder = home.appendingPathComponent("项目 报告")
        let script = make("工具/run.sh")
        let inside = make("链接目标.txt")
        let link = home.appendingPathComponent("指向内部.txt")
        try! manager.createSymbolicLink(at: link, withDestinationURL: inside)
        let escape = home.appendingPathComponent("指向外部.txt")
        try! manager.createSymbolicLink(at: escape, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        let binary = make("工具/ledger")
        try! manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let plain = make("项目 报告/说明")
        try! manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plain.path)

        let router = FileActionRouter()
        var opened = [String]()
        var states = [String: FileActionRouter.State]()
        @MainActor func tap(_ key: String) -> Bool {
            router.run(key, check: { .success(doc) }, state: { states[key] = $0 }, open: { _ in opened.append(key) })
        }
        let waiter = PolishHarness(size: CGSize(width: 720, height: 400))
        expect(tap("A") && !tap("A") && tap("B"), "A double tap suppressed, B accepted")
        _ = waiter.waitFor("B", timeout: 5) { !opened.isEmpty }
        expect(opened == ["B"] && states["A"] == .idle, "B alone opens and stale A stops checking")
        expect(tap("A"), "A accepted again after B")
        router.cancelAll()
        expect(tap("A"), "new session accepts same key")
        _ = waiter.waitFor("new A", timeout: 5) { opened.count == 2 }
        expect(opened == ["B", "A"], "old A cannot clear or open new A")

        // 1. Recognition is conservative: only a clear /Users/<name>/ or ~/ path.
        let text = "报告在 /Users/x/项目 报告/季度 总结.txt，脚本 /Users/x/工具/run.sh:120。见 [链接](/Users/x/a.txt) 和 https://x.com//Users/x/a.txt 与 file:///Users/x/a.txt；[敏感文件] 和 ~/a.txt 与 ~/项目 报告 请查看"
        let found = LocalPathResolver.candidates(in: text)
        expect(found.contains("/Users/x/项目 报告/季度 总结.txt"), "a clear absolute path with spaces is recognised")
        expect(found.contains("/Users/x/工具/run.sh:120") == false, "an editor position with a line number is left as text")
        expect(found.contains("/Users/x/a.txt") == false, "a Markdown link target or URL is not a path")
        expect(found.allSatisfy { !$0.hasPrefix("https") && !$0.hasPrefix("file:") }, "URLs are not paths")
        expect(found.contains { $0.hasPrefix("[") } == false, "a redacted placeholder is not a path")
        expect(found.contains("~/a.txt"), "a ~ path is recognised")
        expect(found.contains("~/项目 报告") == false, "a path with spaces and no extension is left as text")
        expect(LocalPathResolver.candidates(in: "相对路径 docs/x.txt").isEmpty, "a relative path is not recognised")
        expect(LocalPathResolver.candidates(in: "~/项目 报告 和 ~/b.txt") == ["~/b.txt"], "a second path after a connective is split off")
        expect(LocalPathResolver.candidates(in: "路径 /Users/x/docs/ 是目录") == ["/Users/x/docs"], "a trailing slash is dropped")

        // 2. Resolution: inside the stand-in home, real file or folder only.
        func resolveOK(_ text: String) -> LocalPathTarget? {
            if case .success(let target) = LocalPathResolver.resolve(text, home: home) { return target }
            return nil
        }
        func resolveFails(_ text: String) -> Bool {
            if case .failure = LocalPathResolver.resolve(text, home: home) { return true }
            return false
        }
        func tilde(_ url: URL) -> String { "~" + url.path.dropFirst(home.path.count) }
        let target = resolveOK(tilde(doc))
        expect(target?.kind == .file && target?.url == doc.standardizedFileURL.resolvingSymlinksInPath(), "a real file resolves")
        expect(resolveOK(tilde(folder))?.kind == .directory, "a real folder resolves as a directory")
        expect(resolveFails(tilde(home.appendingPathComponent("不 存在.txt"))), "a missing file does not resolve")
        expect(resolveFails(tilde(script)), "a script does not resolve")
        expect(LocalPathResolver.candidates(in: home.path + "/../outside.txt").isEmpty, "a path with .. is not even recognised as a candidate")
        expect(resolveFails(tilde(binary)), "an executable with no extension is refused")
        expect(resolveOK(tilde(plain))?.kind == .file, "a plain file with no extension and no execute bit is accepted")
        expect(resolveFails("/etc/hosts"), "a path outside home does not resolve")
        // A link inside home pointing outside is refused; one pointing inside resolves.
        expect(resolveOK(tilde(link)) != nil, "a link to a file inside home resolves to its target")
        expect(resolveFails(tilde(escape)), "a link pointing outside home is refused")

        // 3. The tap rechecks: the file must still be the same thing.
        if let target {
            expect((try? LocalPathResolver.recheck(target, home: home).get()) == target.url, "an unchanged file passes the recheck")
            try! manager.removeItem(at: doc)
            expect(resolveFails(target.text), "a file removed after resolution fails the recheck")
            try! Data("内容".utf8).write(to: doc)
        }

        // 4. Rendering, local device only: the path under the paragraph becomes
        //    an entry; the same text on another device stays plain text.
        for (look, width, dark) in [("浅色", CGFloat(720), false), ("深色", CGFloat(720), true), ("窄窗", CGFloat(420), false)] {
            let harness = PolishHarness(size: CGSize(width: width, height: 420), dark: dark)
            harness.model.device = (id: "dev-local", name: "本机")
            harness.model.selected = SessionSummary(folder: home, deviceID: "dev-local", deviceName: "本机", agent: .workbuddy,
                                                    title: "本机路径", preview: "", lastMessageAt: nil, version: 1, project: nil, status: "complete")
            var session = ArchivedSession(id: "paths", source: .workbuddy, originSessionID: "paths", title: "本机路径",
                                          messages: [Message(id: "a", role: .assistant, sentAt: Date(timeIntervalSince1970: 1_700_000_000), text: "整理好的报告在 \(doc.path)，文件夹是 \(folder.path)。")],
                                          completeness: .complete, isOriginDeleted: false)
            session.order = ["a"]
            harness.mount(session)
            _ = harness.waitFor("ready", timeout: 10) { harness.documentHeight > 50 }
            harness.spin(0.3)
            harness.snapshot(out.appendingPathComponent("未打包-终轮性能-本机路径-\(look).png"))
            harness.window.contentView = nil
            // Another device: the same words, no entry.
            harness.model.selected = SessionSummary(folder: home, deviceID: "dev-other", deviceName: "另一台", agent: .workbuddy,
                                                    title: "本机路径", preview: "", lastMessageAt: nil, version: 1, project: nil, status: "complete")
            harness.mount(session)
            _ = harness.waitFor("ready", timeout: 10) { harness.documentHeight > 50 }
            harness.spin(0.3)
            harness.snapshot(out.appendingPathComponent("未打包-终轮性能-本机路径-远端-\(look).png"))
            harness.window.contentView = nil
        }

        // 5. A row's body never reads a file: rendering the same attachment row
        //    many times must not read or hash the file once per body.
        let big = make("大文件.txt", String(repeating: "x", count: 200_000))
        let digest = SHA256Hex.hash(data: try! Data(contentsOf: big))
        // The layout an archived session really has, and the id it really carries
        // (<device>/<Source>/<hash>): a manifest is read only for the session, source, device
        // and folders it names, so the fixture is built the way the importer builds one.
        let library = home.appendingPathComponent("lib")
        // The identity the importer really gives a session: the client's id is the origin,
        // the archived id is its hash, and the folder is the start of the key hashed from the
        // device, the importer's source name and the origin.
        let origin = "workbuddy:file-entry"
        let sessionID = "dev-local/WorkBuddy/" + SHA256Hex.hash(string: origin)
        let folderKey = SHA256Hex.hash(string: "dev-local|workbuddy|" + origin)
        let version = LibraryLayout(root: library).sessionDirectory(deviceID: "dev-local", deviceName: "本机", agent: .workbuddy, folderName: "S-" + folderKey.prefix(32))
            .appendingPathComponent("versions/00000001")
        let files = version.appendingPathComponent("files")
        try! manager.createDirectory(at: files, withIntermediateDirectories: true)
        try! manager.copyItem(at: big, to: files.appendingPathComponent(digest + ".txt"))
        let attachment = AttachmentRef(id: "big", name: "大文件.txt", kind: "file", archivedRelativePath: "files/" + digest + ".txt",
                                       availability: .archived, category: "output", syncStatus: "synced")
        var session = ArchivedSession(id: sessionID, source: .workbuddy, originSessionID: origin, title: "大文件",
                                      messages: [Message(id: "m", role: .assistant, sentAt: Date(timeIntervalSince1970: 1_700_000_000), text: "见附件", attachments: [attachment])],
                                      completeness: .complete, isOriginDeleted: false)
        session.order = ["m"]
        // The body and the two rendered documents, laid out and listed the way the real writer
        // lays them out: the manifest carries their hashes beside the synced file's, and the
        // body is the very session the manifest names. A manifest that lists the file but not
        // the body is not an archive a reader can vouch for, so nothing in it is offered.
        try! manager.createDirectory(at: version.appendingPathComponent("events"), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try! encoder.encode(session).write(to: version.appendingPathComponent("events/session.json"))
        try! SessionRenderer.write(session, to: version)
        var hashes = [String: String]()
        hashes["files/" + digest + ".txt"] = digest
        for name in ["conversation.md", "HANDOFF.md", "events/session.json"] {
            hashes[name] = SHA256Hex.hash(data: try! Data(contentsOf: version.appendingPathComponent(name)))
        }
        let manifest: [String: Any] = ["schema": 1, "sessionID": sessionID, "originSessionID": origin, "deviceID": "dev-local", "source": "WorkBuddy",
                                       "title": "t", "preview": "见附件", "version": 1, "messageCount": 1, "files": hashes]
        let manifestData = try! JSONSerialization.data(withJSONObject: manifest)
        try! manifestData.write(to: version.appendingPathComponent("manifest.json"))
        // The pointer beside the versions, as the importer writes it: this version, and the
        // hash of the manifest bytes. The manifest is read only when the pointer vouches for it.
        let writePointer = { (data: Data) in
            let pointer: [String: Any] = ["version": 1, "digest": SHA256Hex.hash(data: data), "title": "t"]
            try! JSONSerialization.data(withJSONObject: pointer).write(to: version.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("current.json"))
        }
        writePointer(manifestData)
        let loaded = LoadedSession(session: session, directory: version, version: 1, fallback: false, verifiedFiles: hashes)
        // A cache hit carries no manifest hashes; before this change every body
        // re-read and re-hashed the file. Now the core verifier does it once in
        // the background, one file at a time, and a row only reads the result.
        let harness = PolishHarness(size: CGSize(width: 720, height: 400))
        harness.model.device = (id: "dev-local", name: "本机")
        harness.model.selected = SessionSummary(folder: version, deviceID: "dev-local", deviceName: "本机", agent: .workbuddy,
                                                title: "大文件", preview: "", lastMessageAt: nil, version: 1, project: nil, status: "complete")
        let verifier = SessionFileVerifier()
        let cacheHit = LoadedSession(session: session, directory: version, version: 1, fallback: false, verifiedFiles: nil)
        expect(cacheHit.fileURL("files/" + digest + ".txt") == nil, "a cache hit starts with the file unverified, so no link is shown before it is checked")
        var verifiedSnapshot: LoadedSession?
        var progress = 0
        verifier.verify(cacheHit, generation: 1) { snapshot, generation, outcome in
            DispatchQueue.main.async {
                verifiedSnapshot = snapshot
                progress += 1
                expect(generation == 1, "the verifier hands back the caller's generation")
                expect(outcome == .completed || outcome == nil, "the verifier reports progress then completion")
            }
        }
        let verified = harness.waitFor("verified", timeout: 10) {
            verifiedSnapshot?.fileVerification("files/" + digest + ".txt") == .verified
        }
        expect(progress >= 2, "the verifier publishes per file and once at completion, got \(progress)")
        print("background verification of a 200 KB file settled after ms", Int(verified * 1000))
        expect(verified >= 0 && verifiedSnapshot?.fileURL("files/" + digest + ".txt") != nil, "the background verifier confirms the file")
        // The transcript renders the same session from a cache hit and must not
        // hash the file on the main thread while rows are laid out.
        let pulse = Pulse(); harness.pulse = pulse; pulse.start()
        harness.mount(cacheHit)
        _ = harness.waitFor("ready", timeout: 10) { harness.documentHeight > 50 }
        harness.spin(0.5)
        pulse.stop()
        let gap = Pulse.summary(pulse.gaps)
        print(String(format: "cache-hit transcript mount: main-thread gap p50=%.0f p95=%.0f max=%.0f ms", gap.p50 * 1000, gap.p95 * 1000, gap.max * 1000))
        // The tap recheck re-hashes on demand and is the only place a read happens.
        let tapStart = ProcessInfo.processInfo.systemUptime
        let state = loaded.reverifyFile("files/" + digest + ".txt")
        let tapElapsed = ProcessInfo.processInfo.systemUptime - tapStart
        print(String(format: "tap recheck (read + SHA256) for a 200 KB file took %.1f ms", tapElapsed * 1000))
        expect(state == .verified, "the tap recheck verifies the file")
        // Tamper: the tap recheck refuses it.
        try! Data("替换".utf8).write(to: files.appendingPathComponent(digest + ".txt"))
        expect(loaded.reverifyFile("files/" + digest + ".txt") == .failed, "a tampered file fails the tap recheck")
        expect(loaded.fileURL("files/" + digest + ".txt") == nil, "a tampered file has no URL")
        try! manager.removeItem(at: files.appendingPathComponent(digest + ".txt"))
        try! manager.copyItem(at: big, to: files.appendingPathComponent(digest + ".txt"))

        // Drive the production action path with two spies instead of Quick Look or Finder.
        let table = ArtifactTable()
        var retained = attachment
        retained.category = nil
        retained.syncStatus = nil
        var historical = session
        historical.messages[0].attachments = [retained]
        let archive = LoadedSession(session: historical, directory: version, version: 1, fallback: false, verifiedFiles: hashes)
        let copy = files.appendingPathComponent(digest + ".txt")
        var old = FileChange(id: "old", path: "/project/old.txt", kind: "add", artifactPath: retained.archivedRelativePath)
        var only = session
        only.messages = []
        only.fileChanges = [old]
        only.order = [old.id]
        let history = ArtifactTable()
        let snapshot = LoadedSession(session: only, directory: version, version: 1, fallback: false, verifiedFiles: hashes)
        history.prepare(snapshot)
        expect(history.entry(for: old)?.state == .unverified, "historical change waits for verification")
        _ = waiter.waitFor("verify change", timeout: 5) { !history.verifying }
        expect(history.entry(for: old)?.url == copy, "legacy nil status opens verified historical change")
        old.kind = "update"
        expect(history.entry(for: old)?.url == copy, "historical update verified")
        for kind in ["move", "delete"] {
            old.kind = kind
            expect(history.entry(for: old) == nil, "reject " + kind)
        }
        old.kind = "add"
        old.artifactStatus = "pending"
        expect(history.entry(for: old) == nil, "reject pending change")
        old.artifactStatus = nil
        let noHash = LoadedSession(session: only, directory: version, version: 2, fallback: false, verifiedFiles: [:])
        history.prepare(noHash)
        _ = waiter.waitFor("missing hash", timeout: 5) { !history.verifying }
        expect(history.entry(for: old)?.state == .failed, "historical change without hash denied")
        history.prepare(snapshot)
        _ = waiter.waitFor("restore hash", timeout: 5) { !history.verifying }
        table.prepare(archive)
        let first = table.entry(for: retained)!
        expect(table.merge(first, .failed), "manual result accepted while initial scan is pending")
        _ = waiter.waitFor("background result", timeout: 5) { !table.verifying }
        expect(table.entry(for: retained)?.state == .failed, "late background success cannot overwrite manual result")
        var blocked = retained
        blocked.needsConfirmation = true
        expect(table.entry(for: blocked) == nil, "pending legacy attachment refused")
        blocked = retained
        blocked.archivedRelativePath = "../" + first.path
        expect(table.entry(for: blocked) == nil, "unsafe historical path refused")
        var actions = [ArtifactTable.Intent]()
        var phase = FileActionRouter.State.idle
        @MainActor func perform(_ intent: ArtifactTable.Intent) {
            expect(table.perform(intent, entry: table.entry(for: retained)!, files: router,
                                 state: { phase = $0 }, preview: { _ in actions.append(.preview) },
                                 reveal: { _ in actions.append(.reveal) }), "accepted " + intent.rawValue)
            expect(waiter.waitFor("action", timeout: 5) { phase != .checking } >= 0, "action settled")
        }
        for intent in [ArtifactTable.Intent.check, .preview, .reveal] {
            let prior = actions
            try! Data("替换".utf8).write(to: copy)
            if let entry = history.entry(for: old) {
                expect(history.perform(intent, entry: entry, files: router, state: { phase = $0 },
                                       preview: { _ in actions.append(.preview) }, reveal: { _ in actions.append(.reveal) }), "check historical change")
                _ = waiter.waitFor("historical tap", timeout: 5) { phase != .checking }
                expect(actions == prior && history.entry(for: old)?.state == .failed, "tampered historical change refused")
            }
            perform(intent)
            expect(actions == prior && table.entry(for: retained)?.url == nil, "tamper denied on tap")
            if case .failed = phase {} else { expect(false, "retry missing") }
            try! Data(contentsOf: big).write(to: copy)
            perform(intent)
            expect(table.entry(for: retained)?.url == copy, "retained attachment verified after retry")
            expect(actions == (intent == .check ? prior : prior + [intent]), "retry retains exact intent " + intent.rawValue)
        }
        try! manager.removeItem(at: copy)
        table.prepare(archive)
        history.prepare(snapshot)
        _ = waiter.waitFor("missing copy", timeout: 5) { !table.verifying && !history.verifying }
        expect(history.entry(for: old)?.state == .failed, "missing historical copy denied")
        expect(table.entry(for: retained)?.state == .failed, "missing before download")
        try! manager.copyItem(at: big, to: copy)
        table.reload(archive, current: archive, ready: true)
        _ = waiter.waitFor("same version reload", timeout: 5) { !table.verifying }
        expect(table.entry(for: retained)?.url == copy && !table.merge(first, .failed), "same version reload verifies and rejects old callback")
        let prior = actions
        table.perform(.preview, entry: table.entry(for: retained)!, files: router,
                      state: { phase = $0 }, preview: { _ in actions.append(.preview) }, reveal: { _ in actions.append(.reveal) })
        table.reload(nil, current: archive, ready: true)
        _ = waiter.waitFor("switch", timeout: 5) { phase != .checking }
        expect(phase == .idle && table.entries.isEmpty && actions == prior, "switch discards in-flight preview and old entries")

        // 5b. The real cache-hit path at size: LibraryCache.load builds a
        //     LoadedSession with no manifest hashes, so before this change every
        //     row body re-read and hashed the file. Measured with a 20 MB file
        //     (the same code path as 50 MB, kept to a size the suite can afford).
        //     The second version is written by the real writer on top of the first, so
        //     the body on disk names the 20 MB file and the manifest lists it with its
        //     hash; the snapshot the checks below use is the one LibraryCache hands back
        //     for that version, loaded from disk, never one assembled here.
        let big20 = make("大文件-20MB.txt", String(repeating: "x", count: 20 * 1024 * 1024))
        let digest20 = SHA256Hex.hash(data: try! Data(contentsOf: big20))
        // The device the archive is filed under is registered the way the importer registers
        // it, so the real reader lists the session and the real cache can find it: a library
        // with no device record has no candidates, however complete its session folder is.
        let writer20 = ArchiveWriter(layout: LibraryLayout(root: library), device: DeviceIdentity(id: "dev-local", name: "本机"), home: home, approvals: [])
        try! writer20.register()
        precondition(try! ArchiveReader(layout: LibraryLayout(root: library)).summaries().count == 1, "the real reader lists the first version once the device is registered")
        var session20 = session
        // The new attachment comes in as a classified file the writer reads from a source
        // path and stores under files/ by its content hash, as the importer does; the one
        // already archived is reused from the prior version.
        session20.messages[0].attachments = [attachment,
                                             AttachmentRef(id: "big20", name: "大文件-20MB.txt", kind: "file", mime: "text/plain", size: 20 * 1024 * 1024,
                                                           sourcePath: big20.path, availability: .archived, category: "output")]
        let prior20 = try! ArchiveReader(layout: LibraryLayout(root: library)).load(sessionFolder: version.deletingLastPathComponent().deletingLastPathComponent())
        let written20 = try! writer20.write(session20, folder: prior20.directory.deletingLastPathComponent().deletingLastPathComponent(), prior: prior20)
        precondition(written20.version == 2 && written20.session.messages[0].attachments[1].archivedRelativePath == "files/" + digest20 + ".txt",
                     "the writer filed the 20 MB file under its content hash in version 2")
        // The real cache, refreshed against the library as it is now, hands back the new
        // version; that snapshot is what the checks below use.
        let cache20 = try! LibraryCache(directory: out.appendingPathComponent("file-entry-cache-\(UUID().uuidString)"))
        let index20 = try! SearchIndex(url: out.appendingPathComponent("file-entry-index-\(UUID().uuidString).sqlite"))
        try! cache20.refresh(reader: ArchiveReader(layout: LibraryLayout(root: library)), index: index20) { _ in }
        let rows20 = try! cache20.snapshot()
        precondition(rows20.count == 1 && rows20[0].version == 2, "the cache lists the one session at version 2")
        let cacheHit20 = try! cache20.load(rows20[0])
        precondition(cacheHit20.session == written20.session && cacheHit20.verifiableFiles.contains("files/" + digest20 + ".txt"),
                     "the cached snapshot is the written body and maps the 20 MB file")
        // The body on disk and the cache agree, and both name the 20 MB file.
        let disk20 = try! ArchiveReader(layout: LibraryLayout(root: library)).load(sessionFolder: rows20[0].folder)
        precondition(disk20.session == cacheHit20.session && disk20.session.messages[0].text.contains("见附件")
                     && disk20.session.messages[0].attachments.contains { $0.archivedRelativePath == "files/" + digest20 + ".txt" },
                     "the disk session and the cached one are the same and name the 20 MB file")
        expect(cacheHit20.fileURL("files/" + digest20 + ".txt") == nil, "20 MB cache hit: no link before verification")
        let verifier20 = SessionFileVerifier()
        var snapshot20: LoadedSession?
        let vStart = ProcessInfo.processInfo.systemUptime
        verifier20.verify(cacheHit20, generation: 2) { snapshot, _, outcome in
            DispatchQueue.main.async {
                snapshot20 = snapshot
                if outcome != nil { print(String(format: "20 MB background verification took %.0f ms", (ProcessInfo.processInfo.systemUptime - vStart) * 1000)) }
            }
        }
        let vDone = harness.waitFor("verified 20MB", timeout: 30) { snapshot20?.fileVerification("files/" + digest20 + ".txt") == .verified }
        expect(vDone >= 0, "20 MB file verifies in the background")
        // What a row body costs now: reading the published state, no hashing.
        let bodyStart = ProcessInfo.processInfo.systemUptime
        var reads = 0
        for _ in 0..<1000 { if snapshot20?.fileVerification("files/" + digest20 + ".txt") == .verified { reads += 1 } }
        let bodyMs = (ProcessInfo.processInfo.systemUptime - bodyStart) * 1000
        print(String(format: "1000 row-body state reads for a 20 MB file took %.2f ms (was one full read + SHA256 each)", bodyMs))
        expect(reads == 1000 && bodyMs < 50, "a row body reads the verified state without hashing the file")
        let tap20 = ProcessInfo.processInfo.systemUptime
        let tapState20 = cacheHit20.reverifyFile("files/" + digest20 + ".txt")
        print(String(format: "20 MB tap recheck (read + SHA256) took %.0f ms", (ProcessInfo.processInfo.systemUptime - tap20) * 1000))
        expect(tapState20 == .verified, "20 MB tap recheck verifies")

        // 6. Switching sessions drops the previous session's result: a verifier
        //    cancelled while working reports the cancellation and nothing else.
        let cancelled = SessionFileVerifier()
        var outcomes = [FileVerificationOutcome?]()
        var cancelledCallbacks = 0
        cancelled.verify(cacheHit, generation: 7) { _, generation, outcome in
            DispatchQueue.main.async {
                if outcome == .cancelled { cancelledCallbacks += 1 }
                outcomes.append(outcome)
                expect(generation == 7, "a cancelled verifier still hands back the generation it was given")
            }
        }
        cancelled.cancel()
        harness.spin(0.4)
        expect(cancelledCallbacks == 1, "cancel is reported exactly once")
        expect(!outcomes.contains(where: { $0 == .completed }), "a cancelled verifier never reports completion")
        print("label", CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "run")
        print("failures", failures)
        harness.window.contentView = nil
        if failures > 0 { exit(1) }
    }
}
