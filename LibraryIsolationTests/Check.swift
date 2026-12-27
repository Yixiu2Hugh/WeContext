import Foundation
import ImporterKit
@testable import SyncCore

// Keep this executable independent of hardware IDs, application launch and network clients.
enum DeviceIdentityResolver {
    static func current() -> DeviceIdentity { DeviceIdentity(id: "reader", name: "Test Mac") }
}

// A scan that matches nothing still needs to stop inside sqlite3_step. The same
// hook also lets us exchange a library while a query is already executing.
private final class ScanCheckpoint: Operation, @unchecked Sendable {
    private(set) var checks = 0
    var exchange: (() -> Void)?
    override var isCancelled: Bool {
        checks += 1
        if checks == 4 { exchange?() }
        return exchange == nil && checks >= 4
    }
}

@main @MainActor enum LibraryIsolationTests {
    typealias Object = [String: Any]
    static let fm = FileManager.default
    static let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath()

    static func wait(_ label: String, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(done(), label)
    }

    static func idle(_ app: AppModel) -> Bool {
        app.idleForTest && !app.preparingLibrary && !app.busy && !app.opening && !app.searching
    }

    static func open(_ root: URL) -> AppModel {
        let model = AppModel()
        model.testOpen(root, delay: nil)
        wait("open") { idle(model) && model.indexed }
        return model
    }

    static func call(_ tool: String, _ params: Object, _ directory: URL) throws -> Object {
        let result = try MemoryTools.call(tool, arguments: params, localDirectory: directory)
        let text = (result["content"] as! [Object])[0]["text"] as! String
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as! Object
    }

    static func source(_ text: String, in base: URL) throws {
        let folder = base.appendingPathComponent(".workbuddy/projects/test")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let entry = try SyntheticFixture.make(.workbuddy, id: "u", text: text, date: Date().addingTimeInterval(-120))
        try entry.write(to: folder.appendingPathComponent("00000000-0000-4000-8000-000000000001.jsonl"))
    }

    static func main() throws {
        setbuf(stdout, nil)
        let expected = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("home").resolvingSymlinksInPath()
        precondition(home.path == expected.path && home.deletingLastPathComponent().lastPathComponent.hasPrefix("wc-library-test."))
        precondition(fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath().path.hasPrefix(home.path + "/"))
        UserDefaults.standard.set(false, forKey: "memoryMCPEnabled")
        let root = home.appendingPathComponent("ArchiveFixture")
        let moved = home.appendingPathComponent("moved")
        let layout = LibraryLayout(root: root)
        let device = DeviceIdentityResolver.current()
        try source("SpringOrchard", in: home)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        UserDefaults.standard.set(true, forKey: "import." + SHA256Hex.hash(string: root.path))
        let model = open(root)
        precondition(model.canArchive)
        model.start()
        wait("publish first session") { idle(model) }
        model.refresh()
        wait("first snapshot") { idle(model) && model.summaries.count == 1 }
        let folder = model.summaries[0].folder
        let local = layout.localStateDirectory.appendingPathComponent(device.id)
        precondition(model.device == device)
        precondition(local.path == model.memory.directory?.path, "local=\(local) expected=\(String(describing: model.memory.directory))")
        precondition(fm.fileExists(atPath: local.path) && local.standardizedFileURL.path == local.resolvingSymlinksInPath().standardizedFileURL.path,
                     "nonphysical directory \(local.path), resolved=\(local.resolvingSymlinksInPath().path)")
        let results = try call("search_conversations", ["query": "SpringOrchard"], local)
        guard let rows = results["results"] as? [Object], rows.count == 1, let reference = rows[0]["reference"] as? String else {
            preconditionFailure("expected one search result, got \(results)")
        }
        print("PASS same library import, index and memory reference")

        func matches(_ text: String) -> Int {
            model.keyword = text
            model.search()
            wait("query") { idle(model) }
            return model.hits.count
        }
        try fm.moveItem(at: folder, to: moved)
        let placeholder = folder.deletingLastPathComponent().appendingPathComponent("." + folder.lastPathComponent + ".icloud")
        try Data().write(to: placeholder)
        model.refresh()
        wait("placeholder") { idle(model) }
        precondition(matches("SpringOrchard") == 1)
        try fm.removeItem(at: placeholder)
        let unreadable = layout.devicesDirectory.appendingPathComponent("invalid.json")
        try Data("invalid".utf8).write(to: unreadable)
        model.refresh()
        wait("partial inventory") { idle(model) }
        precondition(matches("SpringOrchard") == 1)
        try fm.removeItem(at: unreadable)
        model.refresh()
        wait("confirmed absent") { idle(model) }
        precondition(model.summaries.isEmpty && model.loaded == nil && matches("SpringOrchard") == 0)
        let reopened = open(root)
        precondition(reopened.summaries.isEmpty)
        try fm.moveItem(at: moved, to: folder)
        model.refresh()
        wait("restored") { idle(model) }
        precondition(matches("SpringOrchard") == 1)
        print("PASS placeholder and incomplete inventory retained, confirmed move pruned, restore indexed once")

        let gate = DispatchSemaphore(value: 0)
        model.testHoldArchive(gate)
        model.start()
        precondition(model.busy)
        try fm.moveItem(at: root, to: moved)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        gate.signal()
        wait("old queue declined new library") { idle(model) && model.choosing }
        let files = try fm.contentsOfDirectory(atPath: root.path)
        precondition(files.isEmpty && !model.canArchive && model.hits.isEmpty && model.loaded == nil)
        let old = try call("get_conversation_context", ["reference": reference], local)
        precondition((old["error"] as? Object)?["code"] as? String == "index_stale")
        let otherHome = home.appendingPathComponent("second")
        try source("WinterLily", in: otherHome)
        let newLocal = layout.localStateDirectory.appendingPathComponent(device.id)
        precondition(local != newLocal)
        let run = ImportCoordinator(libraryRoot: root, home: otherHome, device: device, settings: LocalSettings(),
                                    state: LocalStateStore(directory: newLocal), onProgress: { _ in }).run()
        precondition(run.importedThisRun == 1 && run.failedSessions.isEmpty)
        let second = open(root)
        precondition(second.summaries.count == 1 && !second.canArchive)
        let foreign = try call("get_conversation_context", ["reference": reference], newLocal)
        precondition((foreign["error"] as? Object)?["code"] as? String == "reference_stale")
        for word in ["WinterLily", "SpringOrchard", "WinterLily"] {
            second.keyword = word
            second.search()
        }
        wait("latest query") { idle(second) }
        precondition(second.hits.count == 1 && second.hits[0].snippet.contains("WinterLily"))
        print("PASS queued replacement writes nothing, old references rejected, latest query wins")

        let index = try SearchIndex(url: newLocal.appendingPathComponent("queries.sqlite"))
        let messages = (0..<2000).map { Message(id: "m\($0)", role: .user, sentAt: nil, text: "demo \($0)") }
        let session = ArchivedSession(id: "test", source: .workbuddy, originSessionID: "test", title: "demo", messages: messages)
        try index.replace(session: session, deviceID: device.id, folderPath: folder.path)
        let cancelled = ScanCheckpoint()
        do {
            _ = try index.search(SearchQuery(text: "无"), limit: 10, cancellation: cancelled)
            preconditionFailure("zero-hit scan ignored cancellation")
        } catch is CancellationError {}
        let hits = try index.search(SearchQuery(text: "demo"), limit: 10)
        precondition(cancelled.checks >= 4 && hits.count == 10)
        print("PASS cancellation within SQLite scan and immediate connection reuse")
        let exchange = ScanCheckpoint()
        let detached = home.appendingPathComponent("detached")
        exchange.exchange = {
            try! FileManager.default.moveItem(at: root, to: detached)
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }
        do {
            _ = try index.search(SearchQuery(text: "de"), limit: 10, cancellation: exchange)
            preconditionFailure("query leaked results after replacement")
        } catch StorageError.libraryChanged {}
        precondition(exchange.checks >= 4)
        print("PASS replacement during nonempty query rejected before returning results")
        try settingsFailures()
        try firstUse()
        try interruptedJournal()
    }
}
