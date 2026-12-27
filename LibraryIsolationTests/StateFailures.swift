import Foundation
import ImporterKit
@testable import SyncCore

extension LibraryIsolationTests {
    // An existing session exclusion and a newly arriving, eligible session. Only the
    // latter may ever reach the archive. Exercise the actual queue and cold restore.
    static func settingsFailures() throws {
        let root = home.appendingPathComponent("SettingsFixture")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let layout = LibraryLayout(root: root), reader = ArchiveReader(layout: layout)
        let device = DeviceIdentityResolver.current()
        let local = layout.localStateDirectory.appendingPathComponent(device.id)
        let old = LocalStateStore(directory: layout.legacyDirectory.appendingPathComponent(device.id))
        let sources = ImportCoordinator.importableSources(home: home)
        precondition(sources.count == 1)
        let prefs = LibraryPreferences(settings: LocalSettings(autoScanOnLaunch: false), deviceNameOverride: nil,
                                       excludedSessionIDs: [sources[0].sessionID])
        try old.savePreferences(prefs)
        let original = old.directory.appendingPathComponent("settings.json")
        let bytes = try Data(contentsOf: original)
        let approvals = old.directory.appendingPathComponent("approvals.json")
        let approvalBytes = Data(#"["fixture-approval"]"#.utf8)
        try approvalBytes.write(to: approvals)
        try old.savePending([])
        try old.saveCommits([])
        let recoveryFiles = ["approvals.json", "cleanup-pending-v1.json", "write-commits-v1.json"]
        func preserved(_ directory: URL) throws -> [Data] {
            try recoveryFiles.map { try Data(contentsOf: directory.appendingPathComponent($0)) }
        }
        let originals = try preserved(old.directory)
        let model = AppModel()
        func preview() {
            model.estimate(root)
            wait("settings preview") { model.preview != nil }
        }
        let parent = layout.legacyDirectory
        for before in [true, false] {
            if !before { preview() }
            precondition(chmod(parent.path, 0) == 0)
            if before { preview() }
            model.confirm(true)
            precondition(chmod(parent.path, 0o700) == 0)
            let intact = try preserved(old.directory)
            let content = try Data(contentsOf: original)
            precondition(intact == originals && content == bytes && !model.saveFailure.isEmpty && !model.canArchive)
            precondition(!fm.fileExists(atPath: local.path) && reader.summaries().isEmpty)
        }
        preview()
        try fm.removeItem(at: original)
        model.confirm(true)
        precondition(!model.saveFailure.isEmpty && !model.canArchive && !fm.fileExists(atPath: local.path))
        try bytes.write(to: original)
        preview()
        model.confirm(true)
        wait("migration") { idle(model) }
        let settings = local.appendingPathComponent("settings.json")
        let saved = try Data(contentsOf: settings)
        precondition(model.canArchive && model.progress.skippedExcluded == 1 && reader.summaries().isEmpty)
        let state = LocalStateStore(directory: local)
        let migrated = try preserved(local)
        let retained = try preserved(old.directory)
        let actual = try state.savedPreferences()
        precondition(retained == originals && migrated == originals && actual == prefs && actual?.settings.rollingRetention == nil)
        print("PASS EACCES before and after preview, no new binding, retry kept original approvals, journals and policy")
        let extra = home.appendingPathComponent(".workbuddy/projects/test/" + SyntheticFixture.oldID + ".jsonl")
        try SyntheticFixture.make(.workbuddy, id: "ok", text: "Eligible", date: Date().addingTimeInterval(-30)).write(to: extra)
        let midPass = ImportCoordinator(libraryRoot: root, home: home, device: device, settings: prefs.settings,
                                        state: state) { progress in
            if progress.phase == .importing && progress.completedSessions == 0 { precondition(chmod(settings.path, 0) == 0) }
        }
        let denied = midPass.run()
        precondition(chmod(settings.path, 0o600) == 0)
        precondition(denied.settingsUnavailable && reader.summaries().isEmpty && state.loadProgress().isEmpty)
        print("PASS read permission lost after preflight, no body or progress")
        let gate = DispatchSemaphore(value: 0)
        model.testHoldArchive(gate)
        model.scanAction()
        precondition(model.busy && chmod(settings.path, 0) == 0)
        defer { chmod(settings.path, 0o600) }
        gate.signal()
        wait("queued scan refused") { idle(model) }
        precondition(!model.canArchive && !model.hint.isEmpty && model.progress.settingsUnavailable && reader.summaries().isEmpty)
        precondition(!model.save() && !model.saveFailure.isEmpty)
        let cold = AppModel()
        cold.restore()
        precondition(!cold.canArchive && !cold.hint.isEmpty)
        precondition(chmod(settings.path, 0o600) == 0)
        let restored = try Data(contentsOf: settings)
        precondition(saved == restored && state.loadProgress().isEmpty)
        print("PASS missing between preview and confirmation, session exclusion, queued scan, save, cold restore")
        for data in [Data("{".utf8), Data("{}".utf8),
                     Data(#"{"settings":{"historyRange":"month"},"excludedSessionIDs":null}"#.utf8)] {
            try data.write(to: settings, options: .atomic)
            let job = ImportCoordinator(libraryRoot: root, home: home, device: device, settings: prefs.settings, state: state) { _ in }
            let maintenance = job.maintainOnly()
            precondition(maintenance.settingsUnavailable && !maintenance.failedSessions.isEmpty)
            let scan = job.run()
            precondition(scan.settingsUnavailable && scan.importedThisRun == 0 && reader.summaries().isEmpty)
            let untouched = try Data(contentsOf: settings)
            precondition(untouched == data)
        }
        try fm.removeItem(at: settings)
        let standalone = ImportCoordinator(libraryRoot: root, home: home, device: device, settings: prefs.settings,
                                           state: LocalStateStore(directory: local)) { _ in }
        precondition(standalone.run().settingsUnavailable && standalone.maintainOnly().settingsUnavailable)
        let missing = AppModel()
        missing.estimate(root)
        wait("missing preview") { missing.preview != nil }
        missing.confirm(true)
        precondition(!missing.canArchive && !missing.saveFailure.isEmpty && !fm.fileExists(atPath: settings.path))
        try saved.write(to: settings)
        preview()
        model.confirm(true)
        wait("settings restored") { idle(model) }
        let rows = reader.summaries()
        precondition(rows.count == 1)
        let only = try reader.loadOriginal(sessionFolder: rows[0].folder)
        precondition(only.session.messages.map(\.text) == ["Eligible"] && only.version == 1)
        model.settings.autoScanOnLaunch = true
        precondition(model.save())
        let active = try Data(contentsOf: settings)
        let scans = model.scanCount
        model.sourceChanged()
        precondition(model.hasQueuedScanForTest)
        precondition(chmod(settings.path, 0) == 0)
        wait("delayed event refused") { model.scanCount > scans && idle(model) }
        precondition(model.progress.settingsUnavailable && !model.canArchive)
        print("PASS delayed source event rechecks settings before import")
        model.tick()
        wait("automatic refused") { idle(model) }
        precondition(model.progress.settingsUnavailable && !model.canArchive)
        precondition(chmod(settings.path, 0o600) == 0)
        let again = try Data(contentsOf: settings)
        precondition(active == again)
        model.tick()
        wait("automatic restored") { idle(model) }
        // The changed settings invalidate the fingerprint once. Repeating the same
        // pass must then take the unchanged path without creating another version.
        precondition(model.canArchive && model.progress.skippedExcluded == 1 && model.progress.failedSessions.isEmpty)
        precondition(model.progress.importedThisRun + model.progress.updatedThisRun == 0)
        model.tick()
        wait("unchanged after automatic retry") { idle(model) }
        precondition(model.canArchive && model.progress.skippedExcluded == 1 && model.progress.skippedUnchanged == 1)
        model.refresh()
        wait("exclusion refresh") { idle(model) && model.summaries.count == 1 }
        let cache = try LibraryCache(directory: local)
        let cached = try cache.snapshot()
        precondition(cached.count == 1)
        let body = try cache.load(cached[0])
        precondition(body.session.messages.map(\.text) == ["Eligible"])
        for (word, count) in [("SpringOrchard", 0), ("Eligible", 1)] {
            model.keyword = word
            model.search()
            wait("exclusion search") { idle(model) }
            let response = try call("search_conversations", ["query": word], local)
            precondition(model.hits.count == count && (response["results"] as? [Object])?.count == count)
        }
        print("PASS archive, visible cache, UI search and MCP show eligible only")
        model.setBrowseOnly()
        print("PASS corrupt, missing, manual and auto retry; only eligible session written once")
    }

    static func firstUse() throws {
        let fresh = home.appendingPathComponent("NeverCreated")
        let model = AppModel()
        model.estimate(fresh)
        wait("new preview") { model.preview != nil }
        precondition(!fm.fileExists(atPath: fresh.path))
        model.confirm(true)
        wait("new import") { idle(model) }
        let layout = LibraryLayout(root: fresh)
        let local = layout.localStateDirectory.appendingPathComponent(model.device.id)
        let saved = try LocalStateStore(directory: local).savedPreferences()
        precondition(saved?.settings.rollingRetention == true && model.canArchive && model.progress.importedThisRun == 2)
        precondition(ArchiveReader(layout: layout).summaries().count == 2)
        model.setBrowseOnly()
        print("PASS explicit first use creates requested directory, enables retention and imports both available sources")
    }

    static func interruptedJournal() throws {
        let h = home.appendingPathComponent("JournalFixture")
        let root = h.appendingPathComponent("Destination")
        let area = h.appendingPathComponent(".workbuddy/projects/test")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: area, withIntermediateDirectories: true)
        let a = area.appendingPathComponent(SyntheticFixture.mixedID + ".jsonl")
        let b = area.appendingPathComponent(SyntheticFixture.oldID + ".jsonl")
        let now = Date()
        func line(_ i: Int) throws -> Data {
            try SyntheticFixture.make(.workbuddy, id: "m\(i)", text: "Turn\(i)", date: now.addingTimeInterval(Double(i - 100)))
        }
        try line(1).write(to: a)
        let device = DeviceIdentityResolver.current(), layout = LibraryLayout(root: root)
        let reader = ArchiveReader(layout: layout)
        let local = layout.localStateDirectory.appendingPathComponent(device.id)
        let state = LocalStateStore(directory: local)
        try state.savePreferences(LibraryPreferences(deviceNameOverride: nil))
        func task() -> ImportCoordinator {
            ImportCoordinator(libraryRoot: root, home: h, device: device, settings: LocalSettings(),
                              state: LocalStateStore(directory: local)) { _ in }
        }
        precondition(task().run().importedThisRun == 1)
        let folder = reader.summaries()[0].folder, pointer = folder.appendingPathComponent("current.json")
        let original = try Data(contentsOf: pointer), first = try reader.loadOriginal(sessionFolder: folder)
        let cursor = try Data(contentsOf: local.appendingPathComponent("progress.json"))
        var next = first.session
        next.messages.append(Message(id: "m2", role: .user, sentAt: now.addingTimeInterval(-98), text: "Turn2"))
        let writer = ArchiveWriter(layout: layout, device: device, home: h, approvals: [])
        let second = try writer.write(next, folder: folder, prior: first)
        let manifest = second.directory.appendingPathComponent("manifest.json")
        let digest = SHA256Hex.hash(data: try Data(contentsOf: manifest))
        try original.write(to: pointer, options: .atomic)
        try state.saveCommits([CommitRecord(agent: .workbuddy, folder: folder.lastPathComponent,
                                            version: 2, digest: digest, base: original)])
        let journal = local.appendingPathComponent("write-commits-v1.json")
        let record = try Data(contentsOf: journal)
        try (line(1) + line(2) + line(3)).write(to: a)
        try line(4).write(to: b)
        let queue = ImportCoordinator.importableSources(home: h).filter { $0.fileURL == b }
        precondition(queue.count == 1)
        for fault in ["denied", "invalid", "missing"] {
            if fault == "denied" { precondition(chmod(journal.path, 0) == 0) }
            if fault == "invalid" { try Data("[{}".utf8).write(to: journal, options: .atomic) }
            if fault == "missing" { try fm.removeItem(at: journal) }
            let maintenance = task().maintainOnly()
            let run = task().run(scanned: queue)
            precondition(!maintenance.failedSessions.isEmpty && !run.failedSessions.isEmpty && run.importedThisRun == 0)
            if fault == "denied" { precondition(chmod(journal.path, 0o600) == 0) }
            let untouched = try? Data(contentsOf: journal)
            precondition(untouched == (fault == "missing" ? nil : fault == "invalid" ? Data("[{}".utf8) : record))
            let head = try Data(contentsOf: pointer)
            let unchanged = try Data(contentsOf: local.appendingPathComponent("progress.json"))
            let payload = try Data(contentsOf: manifest)
            precondition(head == original && cursor == unchanged && SHA256Hex.hash(data: payload) == digest)
            precondition(reader.summaries().count == 1)
            try record.write(to: journal, options: .atomic)
            print("PASS journal \(fault) blocks maintenance and B, A pointer, v2 manifest and progress unchanged")
        }
        precondition(task().maintainOnly().failedSessions.isEmpty)
        let recovered = try reader.loadOriginal(sessionFolder: folder)
        precondition(recovered.version == 2 && recovered.session.messages.map(\.text) == ["Turn1", "Turn2"])
        let pass = task().run(), repeatPass = task().run()
        let rows = try reader.summaries().map { try reader.loadOriginal(sessionFolder: $0.folder) }
        precondition(pass.failedSessions.isEmpty && repeatPass.failedSessions.isEmpty && pass.importedThisRun == 1)
        precondition(repeatPass.skippedUnchanged == 2 && rows.count == 2)
        precondition(rows.contains { $0.version == 3 && $0.session.messages.map(\.text) == ["Turn1", "Turn2", "Turn3"] })
        precondition(rows.contains { $0.version == 1 && $0.session.messages.map(\.text) == ["Turn4"] })
        print("PASS cold recovery v2 then v3, B once, no duplicates")

        // Lose the journal after the pass-level read. The locked read before
        // publication must still reject this new version and leave B retryable.
        let oldJournal = try Data(contentsOf: journal)
        let before = try Data(contentsOf: local.appendingPathComponent("progress.json"))
        try (line(4) + line(5)).write(to: b)
        let late = ImportCoordinator(libraryRoot: root, home: h, device: device, settings: LocalSettings(),
                                     state: LocalStateStore(directory: local)) { progress in
            if progress.phase == .importing && progress.completedSessions == 0 { precondition(chmod(journal.path, 0) == 0) }
        }
        let result = late.run(scanned: ImportCoordinator.importableSources(home: h).filter { $0.fileURL == b })
        precondition(chmod(journal.path, 0o600) == 0)
        let after = try Data(contentsOf: local.appendingPathComponent("progress.json"))
        let preserved = try Data(contentsOf: journal)
        precondition(result.phase == .failed && !result.failedSessions.isEmpty && result.updatedThisRun == 0)
        precondition(before == after && oldJournal == preserved && task().run().updatedThisRun == 1)
        let retry = try reader.summaries().map { try reader.loadOriginal(sessionFolder: $0.folder) }
        precondition(retry.contains { $0.version == 2 && $0.session.messages.map(\.text) == ["Turn4", "Turn5"] })
        print("PASS journal denied after preflight, no cursor advance, retry updates B once")
    }
}
