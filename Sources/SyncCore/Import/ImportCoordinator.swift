import Foundation
import ImporterKit
import os

public enum ImportPhase: String, Sendable, Hashable {
    case idle
    case scanning
    case importing
    case paused
    case cancelled
    case completed
    case failed
}

public struct ImportProgress: Sendable, Hashable {
    public var expiredCount = 0
    /// Copies the cleanup struck from the versions the sessions keep, by the clean snapshots
    /// it committed. The bytes of a struck copy sit in the older version that was moved into
    /// the pending directory, and are counted as deleted, and as freed, only when that
    /// version is: by a later pass.
    public var removedCopies = 0
    /// Older version directories moved into the pending directory. Nothing is freed by a move.
    public var stagedVersions = 0
    /// Pending items a pass deleted, and the bytes it unlinked: what it freed, no more.
    public var deletedVersions = 0
    public var freedBytes = 0
    /// Sessions whose older versions and pending items stayed: waiting for the version they
    /// keep to be confirmed uploaded, or because it does not read whole here, or because
    /// something in the folder or the pending directory is not as it should be. The last kind
    /// is named in `cleanupDetails`.
    public var waitingUpload = 0
    public var unreadable = 0
    public var keptVersions = 0
    public var cleanupDetails: [String] = []
    public var damaged = 0
    public var parsedSessions = 0
    public var skippedUnchanged = 0
    public var phase: ImportPhase
    public var completedSessions: Int
    public var totalSessions: Int
    public var currentTitle: String
    public var importedThisRun: Int
    public var updatedThisRun: Int
    public var skippedUnknownTime: Int
    public var skippedOutOfRange: Int
    public var skippedDeleted: Int
    public var skippedExcluded: Int
    public var skippedByType = 0
    public var matchedByAgent = [AgentKind: Int]()
    public var matchedSessions: Int { matchedByAgent.values.reduce(0, +) }
    /// Sessions left mid-write or still being appended to at the source. Nothing is wrong with
    /// them and the next run picks them up, which is a different story from a damaged session
    /// the user has to look at in the original client.
    public var needsRescan = false
    /// Sessions whose archived copies were left alone after a run because the source could not
    /// be read completely this time (a read failure, damage, an unknown or future time, a
    /// record still being written). The other sessions were cleaned as usual.
    public var deferredCleanup = 0
    /// Sessions whose archived copies are kept for good, not for this run only: the folder is
    /// readable but its name cannot be proven to be its own (an older release's naming, or a
    /// client's session id the redactor changed before the archive was written). Nothing a
    /// later run does changes that, so these are not "try again next time"; the pass says why
    /// each is kept, and this count is how many. Internal to the module: the archive panel
    /// reads `cleanupNotes`, which says the same in words, and nothing outside SyncCore sets
    /// or reads the number.
    var keptForGood = 0
    /// The cleanup after a run stopped part-way because the archive settings changed while it
    /// was running. What it cleaned before that counts in removedCopies; what it did not reach
    /// is neither cleaned nor deferred, and the next run starts over.
    public var cleanupInterrupted = false
    public var settingsUnavailable = false
    public var failedSessions: [String]
    public var startedAt: Date?
    public var finishedAt: Date?

    public init(phase: ImportPhase = .idle, completedSessions: Int = 0, totalSessions: Int = 0, currentTitle: String = "",
                importedThisRun: Int = 0, updatedThisRun: Int = 0, skippedUnknownTime: Int = 0, skippedOutOfRange: Int = 0,
                skippedDeleted: Int = 0, skippedExcluded: Int = 0, failedSessions: [String] = [],
                startedAt: Date? = nil, finishedAt: Date? = nil) {
        self.phase = phase
        self.completedSessions = completedSessions
        self.totalSessions = totalSessions
        self.currentTitle = currentTitle
        self.importedThisRun = importedThisRun
        self.updatedThisRun = updatedThisRun
        self.skippedUnknownTime = skippedUnknownTime
        self.skippedOutOfRange = skippedOutOfRange
        self.skippedDeleted = skippedDeleted
        self.skippedExcluded = skippedExcluded
        self.failedSessions = failedSessions
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    public var fraction: Double {
        guard totalSessions > 0 else { return 0 }
        return Double(min(completedSessions, totalSessions)) / Double(totalSessions)
    }

    /// What the archive panel says about cleanup after a run, in order. Each line is true on
    /// its own: what was moved into the pending directory, what was deleted from it and how
    /// much that freed, the copies struck from the versions the sessions keep, the sessions
    /// expired, what stayed and why, and a cleanup that stopped part-way. A count is given
    /// only for a pass that ran to the end and only when it is not zero: when the pass was
    /// cancelled or interrupted, no line counts what it did, and a stopped pass says so.
    public var cleanupNotes: [String] {
        var notes = [String]()
        if phase == .cancelled {
            notes.append("清理已停止，本次未清理完，下次归档时继续。")
        } else if cleanupInterrupted {
            notes.append("归档设置在清理期间已更改，清理未完成，下次归档时按新设置继续。")
        } else {
            if expiredCount > 0 { notes.append("清理过期会话 \(expiredCount) 条") }
            if removedCopies > 0 { notes.append("文件副本：已从当前版本清除 \(removedCopies) 份") }
            if stagedVersions > 0 { notes.append("旧版本归档：已移入待清理 \(stagedVersions) 个") }
            if deletedVersions > 0 {
                notes.append("待清理的旧版本：已删除 \(deletedVersions) 个 · 释放约 "
                             + ByteCountFormatter.string(fromByteCount: Int64(freedBytes), countStyle: .file))
            }
            if waitingUpload > 0 { notes.append("\(waitingUpload) 个会话等待当前版本上传 iCloud，本次未移入、未删除。") }
            if unreadable > 0 { notes.append("\(unreadable) 个会话的当前版本未完整读取，其旧版本和待清理项已保留。") }
        }
        if keptVersions > 0 { notes.append("\(keptVersions) 项已保留，原因见清理明细。") }
        if keptForGood > 0 { notes.append("\(keptForGood) 个会话无法核实归档归属，已长期保留其文件副本，不再自动清理。") }
        if deferredCleanup > 0 { notes.append("\(deferredCleanup) 个会话本次未能完整读取，其文件副本暂未清理，下次归档时再处理。") }
        return notes
    }
}

/// What the first-run preview shows. Nothing is written to the library before the user confirms.
public struct ImportPreview: Sendable {
    public var inventory: SourceInventory
    public var candidateSessions: Int
    public var estimatedBytes: Int
    public var perAgent: [AgentKind: Int]
    public var range: HistoryRange
    public var earliest: Date
    public var alreadyArchived: Int

    public init(inventory: SourceInventory, candidateSessions: Int, estimatedBytes: Int, perAgent: [AgentKind: Int],
                range: HistoryRange, earliest: Date, alreadyArchived: Int) {
        self.inventory = inventory
        self.candidateSessions = candidateSessions
        self.estimatedBytes = estimatedBytes
        self.perAgent = perAgent
        self.range = range
        self.earliest = earliest
        self.alreadyArchived = alreadyArchived
    }
}

public enum ImportCoordinatorError: Error, LocalizedError {
    case libraryNotConfigured
    case sourceUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .libraryNotConfigured: return "尚未选择资料库"
        case .sourceUnavailable(let reason): return "来源不可用：\(reason)"
        }
    }
}

public final class ImportCoordinator: @unchecked Sendable {
    let state: LocalStateStore
    let writer: ArchiveWriter
    let reader: ArchiveReader
    let settings: LocalSettings
    let onProgress: @Sendable (ImportProgress) -> Void
    let condition = NSCondition()
    private var paused = false
    private var cancelled = false
    /// iCloud evidence of the library, for the cleanup's two phases.
    var cloud = CloudSync.Provider.system

    public init(libraryRoot: URL, home: URL, device: DeviceIdentity, settings: LocalSettings,
                state: LocalStateStore, authorization: LibraryAuthorization? = nil,
                onProgress: @escaping @Sendable (ImportProgress) -> Void) {
        let layout = LibraryLayout(root: libraryRoot, authorization: LibraryAuthorization(root: libraryRoot, parent: authorization, state: state))
        writer = ArchiveWriter(layout: layout, device: device, home: home, approvals: state.approvals)
        reader = ArchiveReader(layout: layout)
        self.state = state
        self.settings = settings
        self.onProgress = onProgress
    }

    /// Where the writer keeps its open commit records, in this Mac's state: one folder has one at a time.
    private var journal: ArchiveJournal {
        ArchiveJournal(open: { [self] record in
            try state.updateCommits { records in
                try writer.layout.writes.verify()
                guard !records.contains(where: { $0.agent == record.agent && $0.folder == record.folder }) else {
                    throw LocalStateStore.JournalUnavailable()
                }
                return records + [record]
            }
        }, close: { [self] record in
            try state.updateCommits { records in
                try writer.layout.writes.verify()
                guard records.contains(record) else { throw LocalStateStore.JournalUnavailable() }
                return records.filter { $0 != record }
            }
        })
    }

    /// Finishes what a write of this Mac started and did not commit: a version directory
    /// already moved into its session folder whose pointer was not written. Without it the
    /// folder would hold a version no pointer explains, which nothing may build on.
    ///
    /// What it finds committed it keeps for the cleanup of the same call, by folder: the
    /// pointer is on disk, and what a pass cut right after the write left undone is the cursor
    /// following it.
    private var followed = [String: CommitRecord]()

    private func finishWrites() throws {
        followed = [:]
        guard try !state.readCommits().isEmpty else { return }
        guard let lock = try CommitLock.take(writer.layout.stagingDirectory.appendingPathComponent("retention.lock"),
                                             using: writer.layout.writes) else { throw ArchiveBusy() }
        defer { lock.release() }
        var settled = [CommitRecord]()
        try state.updateCommits { records in
            try writer.layout.writes.verify()
            let result = writer.settle(records)
            try writer.layout.writes.verify()
            settled = result.committed
            return result.open
        }
        for record in settled { followed[record.agent.rawValue + "/" + record.folder] = record }
    }

    private var settingsCurrent: Bool { writer.layout.writes.preferences?.current != false }

    // Recheck the same policy revision even for a deferred checkpoint.
    private func saveProgress(_ progress: [String: SessionProgress]) {
        guard settingsCurrent else { return }
        state.saveProgress(progress)
    }

    private func preferencesForPass() throws -> LibraryPreferences {
        let prefs = try writer.layout.writes.checkedPreferences(state)
        _ = try state.readCommits()
        return prefs ?? LibraryPreferences(deviceNameOverride: nil)
    }

    public func pause() { condition.lock(); paused = true; condition.unlock() }
    public func resume() { condition.lock(); paused = false; condition.broadcast(); condition.unlock() }
    public func cancel() { writer.layout.writes.revoke(); condition.lock(); cancelled = true; condition.broadcast(); condition.unlock() }

    /// One scan of this Mac's importable sources: the importer's own path and symlink
    /// rules, newest first. The library check counts from the same list, so the two can
    /// never disagree about what a source is.
    public static func importableSources(home: URL) -> [SourceSnapshot] {
        let snapshots = ImporterKit.scanSources(home: home, options: ScanOptions(includeDeleted: true, includeBackgroundAutomations: true))
        return snapshots.filter { item in
            let path = item.fileURL.standardizedFileURL.path
            guard item.fileURL.resolvingSymlinksInPath().path == path else { return false }
            if item.source == .doubao || item.source == .doubaoWork {
                let root = ImporterKit.doubaoRoots(home: home)[item.source == .doubao ? 0 : 1]
                return ([item.fileURL] + item.transcriptURLs).allSatisfy {
                    $0.standardizedFileURL.path.hasPrefix(root.path + "/") &&
                    $0.resolvingSymlinksInPath().path == $0.standardizedFileURL.path
                }
            }
            return [".workbuddy/projects", ".codex/sessions", ".codex/archives", ".codex/archived_sessions"].contains {
                path.hasPrefix(home.appendingPathComponent($0).path + "/")
            }
        }.sorted { ($0.updatedAt ?? $0.modifiedAt ?? .distantPast) > ($1.updatedAt ?? $1.modifiedAt ?? .distantPast) }
    }

    private func sources() -> [SourceSnapshot] { Self.importableSources(home: writer.home) }

    /// The version of the import rules that decide what a record becomes. It is part of a
    /// source's fingerprint for the sources a rule change touches, so a library archived
    /// before the change does not read as "unchanged": the next run parses those sources
    /// again, archives what the new rules make of them as a new version, and the run after
    /// that finds them unchanged again. The user's progress is kept: every cursor stays, and
    /// a run that stops part-way resumes where it was, because each cursor is saved as it
    /// moves. Sources the rules did not change keep their fingerprint and are not re-read.
    ///
    /// 1: context compaction. Codex `compacted` events and WorkBuddy's compaction flags are
    ///    archived as a marker plus the summary; an archive made before this has neither.
    static let compactionRule = 1
    static func ruleStamp(_ agent: AgentKind) -> Data {
        // Codex and WorkBuddy are the two sources whose records carry a compaction.
        guard agent == .codex || agent == .workbuddy else { return Data() }
        return Data("|rules:compaction=\(compactionRule)".utf8)
    }

    /// One scanned source list handed from a library check to the import that follows it on
    /// the caller's own serial queue. Written and read on that queue only, and only while both
    /// sides carry the same token and the library is still the one it was scanned for; a list
    /// that is not taken is dropped, never kept for a later run.
    public final class ScannedSources: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: (token: UUID, epoch: UInt64, list: [SourceSnapshot], library: LibraryStamp, at: UInt64)?
        private var epoch: UInt64 = 0
        public init() {}
        /// How long a scanned list may be handed on: only to the import queued right behind the
        /// check on the same serial queue, which starts within milliseconds. A pass that was
        /// held back (the app was busy, a sheet was open) runs seconds or more later, and the
        /// sources may have changed without the app being told; such a pass scans for itself,
        /// so a source added meanwhile is archived in that pass and not missed. Internal to
        /// the type: no other code needs the number, and a release exports none of it.
        private static let handoffWindow: UInt64 = 2_000_000_000
        /// The sources as they stand: it changes whenever `invalidate()` is called, which the
        /// app does as soon as it learns the sources changed.
        public func currentEpoch() -> UInt64 { lock.lock(); defer { lock.unlock() }; return epoch }
        /// Keeps a list scanned while `epoch` was current, for the library whose stamp is
        /// `library`. A list is kept with the epoch of the scan that made it and the identity of
        /// the library folder it was scanned for, so a change that arrived during the scan, or a
        /// library swapped at the same path after it, is not missed.
        public func keep(_ token: UUID, _ list: [SourceSnapshot], epoch: UInt64, library: LibraryStamp) {
            lock.lock(); defer { lock.unlock() }
            // A change learned of while the scan ran makes the list stale before it is even
            // kept; it is not kept, so nothing of a withdrawn or out-of-date request lingers.
            guard epoch == self.epoch else { return }
            pending = (token, epoch, list, library, DispatchTime.now().uptimeNanoseconds)
        }
        /// Takes the list kept for `token`, when it is still the one scanned for this request,
        /// it was scanned a moment ago, nothing has said the sources changed since, and the
        /// library is still the one it was scanned for (`library`, read again now by the
        /// caller). Otherwise nil, and the list is dropped: the caller scans for itself.
        public func take(_ token: UUID, library: LibraryStamp?) -> [SourceSnapshot]? {
            lock.lock(); defer { lock.unlock() }
            defer { pending = nil }
            guard let held = pending, let library, held.token == token, held.epoch == epoch, held.library == library,
                  DispatchTime.now().uptimeNanoseconds - held.at < Self.handoffWindow else { return nil }
            return held.list
        }
        /// Releases the list at once, for a request that will not run.
        public func drop() { lock.lock(); pending = nil; lock.unlock() }
        /// The sources changed, or the device or library was switched: every list scanned
        /// before now is out of date, kept or not, and the request it was scanned for scans
        /// again for itself.
        public func invalidate() { lock.lock(); epoch &+= 1; pending = nil; lock.unlock() }
    }

    public func preview(now: Date = Date()) -> ImportPreview {
        let inventory = ImporterKit.sourceInventory(home: writer.home)
        let candidates = sources()
        let counts = Dictionary(grouping: candidates, by: { $0.source.archiveKind }).mapValues(\.count)
        return ImportPreview(inventory: inventory, candidateSessions: candidates.count, estimatedBytes: inventory.totalBytes,
                             perAgent: counts, range: settings.historyRange, earliest: settings.historyRange.earliestDate(at: now), alreadyArchived: 0)
    }

    private struct ReadAhead: Sendable {
        let group = DispatchGroup()
        let value = OSAllocatedUnfairLock<ParsedSession?>(initialState: nil)
        let stamp: String

        static func stampForSmallSource(_ snapshot: SourceSnapshot) -> String? {
            guard !snapshot.isCompressed, snapshot.byteCount <= 256 << 10 else { return nil }
            var total = 0
            var stamps = [String]()
            for url in snapshot.transcriptURLs {
                var info = stat()
                guard !TranscriptLineReader.isCompressed(url),
                      url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
                      let stamp = fileStamp(url), lstat(url.path, &info) == 0,
                      info.st_size >= 0, info.st_size <= (256 << 10) - total else { return nil }
                total += Int(info.st_size)
                stamps.append(stamp)
            }
            return total == snapshot.byteCount ? stamps.joined(separator: "/") : nil
        }
    }

    private func prefetch(_ snapshot: SourceSnapshot, prefs: LibraryPreferences,
                          progress: [String: SessionProgress], seen: Set<String>) -> ReadAhead? {
        guard !(settings.skipOriginDeleted && snapshot.isDeleted),
              settings.includeAutomations || !snapshot.isBackgroundAutomation,
              settings.includeSubagents || snapshot.source != .workbuddy || snapshot.parentSessionID == nil,
              prefs.excludedProjectPaths.isEmpty, !prefs.excludedSessionIDs.contains(snapshot.sessionID),
              !Task.isCancelled else { return nil }
        let key = SHA256Hex.hash(string: writer.device.id + "|" + snapshot.source.rawValue + "|" + snapshot.sessionID)
        guard progress[key] == nil, !seen.contains(key), let stamp = ReadAhead.stampForSmallSource(snapshot) else { return nil }
        let slot = ReadAhead(stamp: stamp)
        DispatchQueue.global(qos: .utility).async(group: slot.group) { [self] in
            autoreleasepool {
                condition.lock()
                let stop = cancelled || paused
                condition.unlock()
                guard !stop, ReadAhead.stampForSmallSource(snapshot) == stamp,
                      let parsed = try? ImporterKit.readSession(snapshot, contextText: TranscriptVisibility.userText),
                      parsed.completeness == .complete,
                      !parsed.messages.contains(where: { !$0.attachments.isEmpty }),
                      ReadAhead.stampForSmallSource(snapshot) == stamp else { return }
                slot.value.withLock { $0 = parsed }
            }
        }
        return slot
    }

    /// The cleanup, after a run and on its own. Brings every session this Mac owns down to
    /// the version its pointer names, whatever the settings are, in two phases (see
    /// `ArchiveRetention`): what an earlier pass moved into the pending directory is deleted,
    /// then the older versions of this pass are moved there.
    ///
    /// `skipping` holds the archive keys whose copies this pass must leave alone: the run
    /// just found their source unreadable, damaged or still being written, so what is on disk
    /// is not known to be a complete copy. Every other session goes through the same
    /// retention checks as before. A skipped session is counted, not reported as cleaned.
    ///
    /// `blocked` names, by archive identity, every session this Mac has found unreadable in
    /// full and has not read completely since. It protects the folder directly, without a
    /// lookup through the progress: a folder that no progress entry maps onto, one that maps
    /// ambiguously, and one whose cursor still says retry or skipped-by-type are all left
    /// alone too. The protection covers the whole session, so an expired session is not
    /// removed either.
    private func maintain(now: Date, result: inout ImportProgress, progress: inout [String:SessionProgress],
                          blocked: [String: BlockedSession] = [:]) {
        func stopped() -> Bool {
            guard writer.layout.writes.valid else { return true }
            condition.lock()
            defer { condition.unlock() }
            return cancelled || paused
        }
        // The cleanup stops itself when the settings change under it.
        func halted() -> Bool { stopped() || !settingsCurrent }
        guard !halted() else { return }
        // Writes and cleanup hold one lock between them, on this Mac. A pass that cannot take
        // it does nothing and says so; a library that cannot hold the lock file is not one
        // this pass can take from.
        let taken: CommitLock?
        do { taken = try CommitLock.take(writer.layout.stagingDirectory.appendingPathComponent("retention.lock"), using: writer.layout.writes) }
        catch {
            if writer.layout.writes.valid { result.failedSessions.append("无法锁定资料库，本次未清理。请检查访问权限后重试。") }
            return
        }
        guard let lock = taken else {
            result.failedSessions.append("资料库正被另一处写入或清理，本次未移入、未删除，下次自动重试。")
            return
        }
        defer { lock.release() }
        // The cursor of the folder being passed, for a clean snapshot it commits.
        var follow: String?
        // The cursor follows a clean snapshot the moment the pointer names it, and is saved
        // then: a pass cut short after that leaves no cursor naming the version before it.
        func committed(_ version: Int, _ key: String?, _ folder: URL) {
            guard let key, var entry = progress[key] else { return }
            entry.version = version
            entry.publishedStamp = archiveStamp(folder, version: version)
            progress[key] = entry
            saveProgress(progress)
        }
        let policy = ArchiveRetention(reader: reader, device: writer.device, settings: settings,
                                      cutoff: settings.historyRange.earliestDate(at: now), cloud: cloud)
        // A clean snapshot is published through the archive writer itself, under the lock
        // this pass holds and with its commit record, so a pass cut in between leaves nothing
        // for the next one to meet unexplained. (The closure is given where it is used, below:
        // it follows the cursor, so it must not outlive this call.)
        // What earlier passes left pending, fixed here: nothing this pass moves in is
        // deleted in it. A record that cannot be read hides items this pass may not delete
        // and must not write over.
        let atStart: [PendingSession]
        do { atStart = try state.readPending() } catch {
            result.failedSessions.append("待清理记录无法读取，本次未移入、未删除旧版本；请检查本机状态目录后重试。")
            return
        }
        var pending = atStart
        // Whether the record on disk was rewritten in this pass: what it is to say at the end
        // is written then, also where that is what the pass started from.
        var rewrote = false
        var visited = Set<String>()
        // What the pass committed is on disk when it leaves through here, a cancelled or
        // interrupted pass included: the record of what it moved and what is still pending.
        // An item the record names and the directory has lost is forgotten by the next pass.
        defer { if (pending != atStart || rewrote) && writer.layout.writes.valid { try? state.savePending(pending) } }
        // Given a folder's pending items before anything moves: written at once.
        func record(_ entry: PendingSession) throws {
            try writer.layout.writes.verify()
            var next = pending.filter { $0.agent != entry.agent || $0.folder != entry.folder }
            next.append(entry)
            try state.savePending(next)
            pending = next
            rewrote = true
        }
        // A folder's items after its pass, as the pass leaves them: the ones it deleted are
        // dropped, the ones it kept and the ones it just moved in stay.
        func remaining(_ agent: AgentKind, _ folder: String, _ left: [PendingVersion]) {
            pending = pending.compactMap { entry in
                guard entry.agent == agent, entry.folder == folder else { return entry }
                return left.isEmpty ? nil : PendingSession(agent: agent, folder: folder, sessionID: entry.sessionID, versions: left)
            }
        }
        let ledger = state.directory.appendingPathComponent("retention-v1.json")
        let oldLedger = try? Data(contentsOf: ledger)
        var saved = oldLedger.flatMap { try? decode([String:RetentionStamp].self, $0) } ?? [:]
        // A stamp says a pointer was brought down under these cleanup settings; it spares
        // the folder that work again, and nothing else: what is pending for it is still deleted.
        // A session already past the cutoff is looked at again only where that could come to
        // something, with expiry on: the stamp still says when it was last active, so turning
        // expiry on brings every such session up the next pass.
        func stamped(_ id: String, _ folder: URL, _ policy: ArchiveRetention) -> Bool {
            saved[id].map {
                $0.cleanup == settings.copyCleanup && $0.stamp == policy.ledgerStamp(folder)
                    && (settings.rollingRetention != true || $0.activity.map { $0 >= policy.cutoff } ?? true)
            } ?? false
        }
        var ledgerFailed = false
        // Reported before returning on every path below, through this second defer, which
        // runs after the one that writes: defers run last-in first-out, so it is declared first.
        defer {
            if ledgerFailed { result.failedSessions.append("清理账本无法写入，已清理的记录未保存；请检查本机状态目录后重试。") }
        }
        // Only a pass that changed a stamp writes the ledger, so it is the only one that can
        // fail at it: the pass runs whatever the settings are since 1.5.6, and one that found
        // no session of this Mac, in a library that holds none yet, has nothing to say about
        // the file.
        var ledgerChanged = false
        defer {
            if ledgerChanged, writer.layout.writes.valid, let data = try? json(saved), data != oldLedger,
               (try? data.write(to: ledger, options: .atomic)) == nil { ledgerFailed = true }
        }
        // A cursor names the folder it published, so it is looked up by that name. More than
        // one cursor for a name is a mapping that cannot be trusted, and such a folder is left
        // alone; a name with no cursor is a session this Mac cannot vouch for, left alone too.
        var byPath = [String: [String]]()
        for (key, entry) in progress { byPath[entry.source.rawValue + "/" + entry.folderName, default: []].append(key) }
        func deferred(_ result: inout ImportProgress) { result.deferredCleanup += 1 }
        // Kept for good: readable, but its ownership cannot be proven, so no pass will ever
        // clean it. Counted apart from a session this run merely could not read.
        func kept(_ result: inout ImportProgress) { result.keptForGood += 1 }
        for agent in AgentKind.allCases {
            let parent = writer.layout.agentDirectory(deviceID: writer.device.id, deviceName: "", agent: agent)
            if !files.fileExists(atPath: parent.path) { continue }
            guard let safe = try? checked(parent, under: writer.layout.root),
                  let folders = try? files.contentsOfDirectory(at: safe, includingPropertiesForKeys: nil) else {
                result.failedSessions.append(agent.displayName + " · 归档目录不可用，清理已跳过。")
                continue
            }
            for folder in folders where folder.lastPathComponent.hasPrefix("S") {
                if stopped() { result.phase = .cancelled; return }
                let id = agent.rawValue + "/" + folder.lastPathComponent
                let pointer = folder.appendingPathComponent("current.json")
                guard (try? checked(pointer, under: writer.layout.root)) != nil else {
                    result.failedSessions.append(agent.displayName + " · 路径异常，清理已跳过。")
                    continue
                }
                visited.insert(id)
                var recorded = atStart.first { $0.agent == agent && $0.folder == folder.lastPathComponent }
                var done = stamped(id, folder, policy)
                if done, recorded == nil { continue }
                let title = agent.displayName + " · " + TranscriptVisibility.title((try? decode(Pointer.self, reader.read(pointer)))?.title ?? "")
                // What one folder's pass came to, counted and said apart: moved, deleted, kept.
                func take(_ outcome: RetentionOutcome, _ key: String?) {
                    result.stagedVersions += outcome.staged
                    result.deletedVersions += outcome.deleted
                    result.freedBytes += outcome.freed
                    result.removedCopies += outcome.struck
                    result.keptVersions += outcome.kept.count + outcome.mismatched.count
                    result.cleanupDetails += outcome.kept.map { title + " · " + $0 }
                    if !outcome.mismatched.isEmpty {
                        result.cleanupDetails.append(title + " · 待清理的第 "
                            + outcome.mismatched.map(String.init).joined(separator: "、") + " 版未能核对一致（有改动、多出文件或尚未从 iCloud 下载），已保留")
                    }
                    if outcome.unreadable { result.unreadable += 1 }
                    if outcome.waitingUpload { result.waitingUpload += 1 }
                    if outcome.expired { result.expiredCount += 1 }
                    // An expired session takes its cursor with it. The cursor of a clean
                    // snapshot does not wait for this: it followed inside the pass, the moment
                    // the commit's pointer was on disk.
                    if let key, outcome.expired { progress[key] = nil }
                }
                // Already retired: nothing is left to expire. What is still there is an expiry
                // that stopped between its pointer and its moves, or items of it waiting to be
                // deleted, and they need no cursor and no stamp.
                let retired = reader.retiredVersion(folder) != nil
                // Recovery before any check of the cursor: a pointer that names a version this
                // Mac itself moved into the pending directory has it back in the session folder
                // now, or the folder reads as nothing of this session's. The pass that follows
                // then judges the folder as it stands.
                if !retired, let entry = recorded, !entry.versions.isEmpty {
                    // What the pending directory does not have was recorded by a pass that
                    // stopped before its move, and is not pending.
                    let present = policy.present(entry)
                    if present.count != entry.versions.count {
                        remaining(agent, folder.lastPathComponent, present)
                        recorded = present.isEmpty ? nil : PendingSession(agent: agent, folder: folder.lastPathComponent, sessionID: entry.sessionID, versions: present)
                    }
                    if let entry = recorded, !entry.versions.isEmpty {
                        do {
                            let (still, back, refused) = try policy.reclaim(folder, agent: agent, recorded: entry)
                            if let back {
                                remaining(agent, folder.lastPathComponent, still)
                                recorded = still.isEmpty ? nil : PendingSession(agent: agent, folder: folder.lastPathComponent, sessionID: entry.sessionID, versions: still)
                                done = stamped(id, folder, policy)
                                result.keptVersions += 1
                                result.cleanupDetails.append(title + " · 指针指向已移入待清理的第 \(back) 版，已移回归档目录，已保留")
                            } else if let refused {
                                result.keptVersions += 1
                                result.cleanupDetails.append(title + " · 指针指向已移入待清理的第 \(refused) 版，它未能核对完整，未移回，已保留")
                            }
                        } catch {
                            result.failedSessions.append(title + " · 指针所指的版本在待清理目录里，未能移回归档目录，已保留；请检查同步状态和文件完整性。")
                            continue
                        }
                    }
                }
                var cursor: String?
                if !retired {
                    // Known unreadable: the record names this device, source and folder, whatever
                    // the progress says. Nothing is deleted either way. What the folder is decides
                    // only how the pass accounts for keeping it: a folder whose name cannot be
                    // proven its own (an older release's naming, or a client's session id the
                    // redactor changed) is kept for good, and would be kept for good even were the
                    // source to come back and read completely, so it is not promised to a later
                    // pass; a folder that is the session it says it is is merely unreadable this
                    // time, and the next run that reads it completely may clean it as usual. The
                    // source's own failure is still reported by the run that met it.
                    if blocked[writer.device.id + "/" + id] != nil {
                        switch ArchiveOwnership.examine(folder: folder, agent: agent, device: writer.device.id, reader: reader) {
                        case .legacyNaming:
                            kept(&result)
                            result.failedSessions.append(agent.displayName + " · 归档目录使用旧版命名，无法核实归属，已保留该会话及其文件副本。")
                        case .redactedOrigin:
                            kept(&result)
                            result.failedSessions.append(agent.displayName + " · 来源编号已脱敏，无法核实归档归属，已保留该会话及其文件副本。")
                        case .owned, .unowned:
                            deferred(&result)
                        }
                        continue
                    }
                    // The folder must be the session it says it is, on its own: filed under this
                    // device and source by a name a release gave, with a pointer, a manifest and a
                    // body that agree, and in the current naming under its own key. A folder
                    // that fails this is kept whole, whatever the progress says about it, and the
                    // pass says so. The retention pass makes the same check; doing it here first
                    // is what keeps a refused folder out of the integrity error, which would
                    // describe it as a damaged archive instead of one that is not where it belongs.
                    // A folder under the name an earlier release used is kept too, and for a
                    // different reason: it still reads, searches and hands off, but the rule that
                    // named it hashed the client's session id by a rule the archive does not keep,
                    // so nothing on disk can prove the folder is where that session was filed. A
                    // modern archive renamed into that shape looks exactly the same. So the name
                    // authorises no deletion, here and in the retention pass alike.
                    //
                    // A session whose client id the redactor changed is kept for a reason of its
                    // own: the archive holds the redaction mark as its origin, and from that
                    // neither the session's id nor its key can be taken again. It reads, searches
                    // and hands off as ever; only the cleanup is paused, for good.
                    //
                    // Both are kept for good, not deferred to a later run: nothing a later pass
                    // does makes the name provable, so neither is counted among the sessions this
                    // run could not read.
                    switch ArchiveOwnership.examine(folder: folder, agent: agent, device: writer.device.id, reader: reader) {
                    case .owned: break
                    case .legacyNaming:
                        kept(&result)
                        result.failedSessions.append(agent.displayName + " · 归档目录使用旧版命名，无法核实归属，已保留该会话及其文件副本。")
                        continue
                    case .redactedOrigin:
                        kept(&result)
                        result.failedSessions.append(agent.displayName + " · 来源编号已脱敏，无法核实归档归属，已保留该会话及其文件副本。")
                        continue
                    case .unowned:
                        // A folder whose pointer, manifest or a file of its version is still
                        // only in the cloud is not one whose identity is in doubt: it is one
                        // this pass could not read whole. It is counted as that, and its files
                        // are asked for.
                        if reader.stillInCloud(folder) { result.unreadable += 1 }
                        else {
                            deferred(&result)
                            result.failedSessions.append(agent.displayName + " · 归档目录与其中记录的身份不一致，已保留该会话及其文件副本。")
                        }
                        continue
                    }
                    // The cursor must vouch for exactly this folder and for the version on disk.
                    guard let keys = byPath[id], keys.count == 1, let key = keys.first, var entry = progress[key],
                          entry.source == agent, entry.folderName == folder.lastPathComponent, !entry.retry, entry.skippedByType != true,
                          let current = try? decode(Pointer.self, reader.read(pointer)),
                          current.version > 0, entry.publishedStamp != nil else { deferred(&result); continue }
                    if entry.version != current.version || entry.publishedStamp != archiveStamp(folder, version: current.version) {
                        // One version behind a pointer this Mac's own writer put there, over
                        // the very version the cursor vouches for: the record of that write says
                        // so, and names the pointer that is on disk. The pass that wrote it was
                        // cut before the cursor could follow; it follows now, whether or not the
                        // session's source is still there to be archived again.
                        guard let record = followed[id], record.version == current.version, record.digest == current.digest,
                              let base = record.base.flatMap({ try? decode(Pointer.self, $0) }), base.version == entry.version,
                              let stamp = archiveStamp(folder, version: current.version) else { deferred(&result); continue }
                        entry.version = current.version
                        entry.publishedStamp = stamp
                        progress[key] = entry
                        saveProgress(progress)
                    }
                    cursor = key
                    // The cursor's key must be this session's own. A key is the hash of the
                    // device, the source and the session's id in the client, and the archive's
                    // manifest names the same three things, so the two can be checked against
                    // each other for every folder naming, old or new. A cursor whose key is any
                    // other hash does not belong to this folder, whatever it says about the
                    // version: the session is kept and the pass says so.
                    guard Self.cursorOwnsFolder(entry, key: key, folder: folder, agent: agent, reader: reader, device: writer.device.id) else {
                        deferred(&result)
                        result.failedSessions.append(agent.displayName + " · 进度记录与归档目录不对应，已保留该会话及其文件副本。")
                        continue
                    }
                }
                do {
                    let (outcome, left) = try autoreleasepool {
                        follow = cursor
                        defer { follow = nil }
                        return try policy.apply(folder, agent: agent, recorded: recorded, retire: !done && !retired,
                                                record: record, commit: { [self] session, prior in
                            let home = prior.directory.deletingLastPathComponent().deletingLastPathComponent()
                            // The writer's record of this write stays open until the cursor has
                            // followed the pointer: a pass cut in between is healed from the
                            // record (`finishWrites`), source or no source.
                            var opened: CommitRecord?
                            let clean = try writer.write(session, folder: home, prior: prior, holding: lock, journal: ArchiveJournal(
                                open: { record in opened = record; try self.journal.open(record) }, close: { _ in }))
                            // The pointer on disk is the one this write put there, by its record.
                            // A pointer that came in its place is another commit's: nothing of
                            // this one, the read-back that follows included, is to vouch for it.
                            guard let opened, writer.names(opened, in: home) else { throw StorageError.conflict }
                            committed(clean.version, follow, home)
                            try self.journal.close(opened)
                            // Handed back by its record: the pass reads the version again, and
                            // counts on it only while the pointer still names that very commit.
                            return Committed(read: clean, record: opened)
                        }, cancelled: halted)
                    }
                    take(outcome, cursor)
                    remaining(agent, folder.lastPathComponent, left)
                    if !done && !retired && !outcome.stopped {
                        // A stamp only for a folder nothing is left to do in: one that keeps an
                        // older version, or waits for the cloud, is looked at again next time.
                        saved[id] = outcome.settled && !outcome.expired
                            ? RetentionStamp(stamp: policy.ledgerStamp(folder) ?? "", cleanup: settings.copyCleanup, activity: outcome.activity, single: true) : nil
                        ledgerChanged = true
                    }
                    if outcome.stopped {
                        if stopped() { result.phase = .cancelled; return }
                        result.cleanupInterrupted = true
                        return
                    }
                } catch {
                    if error is LocalStateStore.JournalUnavailable {
                        result.failedSessions.append(error.localizedDescription)
                        result.cleanupInterrupted = true
                        return
                    }
                    // The retention pass stops itself when the settings change under it, with
                    // the same error a real integrity problem raises. Say which one it was.
                    if stopped() { result.phase = .cancelled; return }
                    if !settingsCurrent { result.cleanupInterrupted = true; return }
                    result.failedSessions.append(title + " · 归档清理未完成，请检查同步状态和文件完整性。")
                }
            }
        }
        // Recorded for a folder the library no longer has: kept, and said, for the user.
        for entry in pending where !visited.contains(entry.agent.rawValue + "/" + entry.folder) {
            result.keptVersions += 1
            let line = entry.agent.displayName + " · " + entry.folder + " · 会话目录已不在资料库，其待清理项已保留，请核对后处理。"
            result.cleanupDetails.append(line)
            result.failedSessions.append(line)
        }
        let unknown = policy.orphans(recorded: pending)
        result.keptVersions += unknown.count
        result.cleanupDetails += unknown.map { "待清理目录 · " + $0 + "，已保留，请核对后处理。" }
    }

    /// Whether a progress key is the key of the session archived in this folder.
    ///
    /// The folder is asked first what it is (`ArchiveOwnership.establish`): it must be filed
    /// under this device and source by a name a release gave, with a pointer, a manifest and a
    /// body that agree on the session's id, source and client's session id, and, in the
    /// current naming, under the very key its identity hashes to. The cursor's key must then
    /// be that key. So a cursor whose key is any other hash, a folder renamed to a name of
    /// the right shape but not its own, a manifest whose origin was edited with the pointer
    /// and the key edited to match while the body still names the first session, all fail
    /// here, whatever they say about the version. The same judgement guards the retention
    /// pass itself, so the cleanup after a run and the standalone pass reach one answer.
    static func cursorOwnsFolder(_ entry: SessionProgress, key: String, folder: URL, agent: AgentKind, reader: ArchiveReader, device: String) -> Bool {
        guard let owner = ArchiveOwnership.establish(folder: folder, agent: agent, device: device, reader: reader) else { return false }
        return owner.key == key
    }

    // The maintenance pass on its own, whether or not source scanning is manual. It brings
    // every session this Mac owns down to one version whatever the settings are, and, when
    // the settings ask for it, expires old sessions and clears archived copies. It keeps the
    // sessions known to be unreadable: they stay in the set, and their copies stay where they
    // are, until a run reads them completely.
    public func maintainOnly(now: Date = Date()) -> ImportProgress {
        var result = ImportProgress(phase: .completed, startedAt: now)
        do {
            guard try preferencesForPass().settings == settings else { return result }
        } catch {
            result.phase = .failed
            result.settingsUnavailable = error is LocalStateStore.SettingsUnavailable
            result.failedSessions.append(error.localizedDescription)
            result.finishedAt = Date()
            return result
        }
        guard writer.layout.writes.valid, let current = writer.layout.writes.stamp,
              (try? state.bind(current)) != nil else {
            result.phase = .cancelled
            result.finishedAt = Date()
            return result
        }
        guard let blocked = try? state.readBlocked() else {
            result.failedSessions.append("受阻会话记录无法读取，本次未清理文件副本；请检查本机状态目录后重试。")
            result.finishedAt = Date()
            return result
        }
        var progress = state.loadProgress()
        do { try finishWrites() }
        catch {
            result.phase = .failed
            result.settingsUnavailable = error is LocalStateStore.SettingsUnavailable
            result.failedSessions.append(error.localizedDescription)
            result.finishedAt = Date()
            return result
        }
        maintain(now: now, result: &result, progress: &progress, blocked: blocked)
        // What the pass committed is saved when it stopped part-way as well, so the next
        // pass does not clean the same copies twice or forget a version it committed.
        if !settingsCurrent {
            result.cleanupInterrupted = true
            result.settingsUnavailable = true
            result.failedSessions.append(LocalStateStore.SettingsUnavailable().localizedDescription)
        }
        if result.expiredCount + result.removedCopies > 0 { saveProgress(progress) }
        result.finishedAt = Date()
        return result
    }

    /// `scanned` is this run's source list when the caller already scanned the sources on
    /// this same serial queue, right before this run, for the library check that precedes it.
    /// It spares that one scan and nothing else: the list is never kept past this call, and a
    /// run that arrives without one scans for itself exactly as before.
    public func run(now: Date = Date(), scanned: [SourceSnapshot]? = nil) -> ImportProgress {
        var result = ImportProgress(phase: .scanning, startedAt: now)
        let earliest = settings.historyRange.earliestDate(at: now).timeIntervalSince1970
        onProgress(result)
        var progress = state.loadProgress()
        let authorizations = (try? json(writer.approvals.sorted())) ?? Data()
        do {
            let prefs = try preferencesForPass()
            if let bound = try state.identity(), bound != writer.layout.writes.stamp { throw StorageError.libraryChanged }
            if writer.layout.writes.stamp == nil && state.hasArchiveState { throw StorageError.libraryChanged }
            try writer.register()
            try writer.layout.writes.verify()
            guard let current = writer.layout.writes.stamp else { throw StorageError.libraryChanged }
            try state.bind(current)
            try finishWrites()
            let list = scanned ?? sources()
            result.totalSessions = list.count
            result.phase = .importing
            onProgress(result)
            var nextUpdate = Date()
            var seen = Set<String>()
            var retriedThisRun = Set<String>()
            // Sessions this Mac could not read completely, by archive identity. Loaded with
            // the progress and saved with it, so the standalone cleanup pass keeps them too.
            // A session leaves the set only when a run reads it completely.
            // The set can fail to be read (its path is taken, the file is damaged). That is
            // not "none known": the pass after this run then cannot tell which sessions to
            // keep, so it does not clean at all, and the run says why.
            let blockedRead = try? state.readBlocked()
            var blocked = blockedRead ?? [:]
            let blockedBefore = blocked
            // Whether the set on disk can be relied on by the cleanup after this run: it
            // could be read at the start, and what this run added to it can be written back.
            var blockedDurable = blockedRead != nil
            let blockedReadable = blockedDurable
            let options = try json(settings) + authorizations
            var changes = 0
            var checkpoint = Date()
            defer { if changes > 0 && writer.layout.writes.stamp?.status == .current { saveProgress(progress) } }
            // Written before the cleanup below runs, and again on the way out of a run that
            // stopped early, so what this run recorded is never lost; the first write is the
            // one that decides here if the cleanup may run.
            defer { if blocked != blockedBefore && writer.layout.writes.stamp?.status == .current { state.saveBlocked(blocked) } }
            var pending: ReadAhead?
            defer { pending?.group.wait() }
            // The folders under the older naming of this device and source, read by their
            // transcript once for the whole run and asked for each source that has no cursor.
            // Nothing of it outlives the run, so a library that changes under a long run is
            // read again by the next one and never continued from what this run remembers.
            var priorFilings = ArchiveOwnership.PriorFilings(device: writer.device.id, reader: reader)
            func block(_ key: String, agent: AgentKind, name: String) {
                blocked[writer.device.id + "/" + agent.rawValue + "/" + name] =
                    BlockedSession(sessionID: key, deviceID: writer.device.id, source: agent, folderName: name)
                // The session's cursor, if it has one, is made to say the same, so a cleanup
                // that cannot read the blocked set still keeps the session through the cursor.
                if var entry = progress[key] {
                    entry.retry = true
                    progress[key] = entry
                    changes += 1
                }
            }
            for (index, snapshot) in list.enumerated() {
                let ready = pending
                pending = nil
                ready?.group.wait()
                condition.lock()
                if paused && !cancelled {
                    condition.unlock()
                    result.phase = .paused
                    onProgress(result)
                    condition.lock()
                    while paused && !cancelled { condition.wait() }
                }
                let stop = cancelled
                condition.unlock()
                if !settingsCurrent { throw LocalStateStore.SettingsUnavailable() }
                if stop || !writer.layout.writes.valid { result.phase = .cancelled; break }
                result.phase = .importing
                let agent: AgentKind = snapshot.source.archiveKind
                result.currentTitle = agent.displayName
                defer {
                    result.completedSessions += 1
                    if changes >= 64 || (changes > 0 && Date().timeIntervalSince(checkpoint) >= 2) {
                        changes = 0
                        checkpoint = Date()
                        if writer.layout.writes.stamp?.status == .current { saveProgress(progress) }
                    }
                    if Date() >= nextUpdate {
                        nextUpdate = Date().addingTimeInterval(0.15)
                        onProgress(result)
                    }
                }
                if settings.skipOriginDeleted && snapshot.isDeleted { result.skippedDeleted += 1; continue }
                let id = snapshot.sessionID
                let key = ArchiveIdentity.progressKey(device: writer.device.id, source: snapshot.source, clientSessionID: id)
                let previous = progress[key]
                let derivedName = "S-" + String(key.prefix(32))
                // Without a cursor the session would be filed under the name its key gives,
                // and a folder an earlier release filed it under (the older naming, a short id)
                // would stay beside it: one session reading as two. So a run with no cursor
                // asks first whether a folder under this device and source already holds this
                // very session (`ArchiveOwnership.PriorFilings.filing`, which reads every
                // folder under the older naming by its transcript, once for the run, and asks
                // `sameSession` of it, as the cursor's own folder is asked before any write).
                // One such folder that verifies whole is continued under its own name; one
                // whose version is not whole is still where the session lives, so nothing is
                // opened beside it and the run records the retry; two cannot be chosen
                // between, and the run refuses and says so. The read stops at once on a
                // cancel, and the run then ends here, as it would have at the top of the loop.
                var priorFiling: ArchiveOwnership.PriorFiling = .none
                if previous == nil {
                    let derived = writer.layout.sessionDirectory(deviceID: writer.device.id, deviceName: writer.device.name, agent: agent, folderName: derivedName)
                    // A folder under the current naming is the one the key files the session
                    // under; when it is there the run continues it (or refuses it, if it holds
                    // another session), and no second folder is opened. The lookup is needed,
                    // and paid for, only when it is not.
                    if !files.fileExists(atPath: derived.path) {
                        priorFiling = priorFilings.filing(agent: agent,
                                                          identifier: ArchiveIdentity.sessionID(device: writer.device.id, agent: agent, clientSessionID: id),
                                                          origin: Redactor.redact(id).text,
                                                          cancelled: {
                                                              condition.lock(); defer { condition.unlock() }
                                                              return cancelled
                                                          })
                        condition.lock()
                        let stopped = cancelled
                        condition.unlock()
                        if stopped { result.phase = .cancelled; break }
                    }
                }
                let name = previous?.folderName ?? {
                    if case .found(_, let folderName) = priorFiling { return folderName }
                    return derivedName
                }()
                let folder = writer.layout.sessionDirectory(deviceID: writer.device.id, deviceName: writer.device.name, agent: agent, folderName: name)
                let fingerprint = SHA256Hex.hash(data: try json(snapshot) + options + Self.ruleStamp(agent))
                guard seen.insert(key).inserted else { continue }
                // A record the scan already knows to be an automation or a subagent is skipped
                // before it is read. Its archived version is still there, so the session is
                // one this run did not read in full: it is kept away from the cleanup by
                // device, source and folder, whatever the progress said about it before, and
                // its cursor says the same for the standalone cleanup pass. Until a run with
                // the type allowed reads it completely, neither its copies nor the session
                // are removed.
                if (!settings.includeAutomations && snapshot.isBackgroundAutomation)
                    || (!settings.includeSubagents && snapshot.source == .workbuddy && snapshot.parentSessionID != nil) {
                    result.skippedByType += 1
                    if var entry = previous {
                        entry.fingerprint = fingerprint
                        entry.skippedByType = true
                        entry.retry = true
                        progress[key] = entry
                        block(key, agent: agent, name: name)
                    } else if files.fileExists(atPath: folder.path) {
                        // Archived once, but no cursor says so: the folder alone is protected.
                        block(key, agent: agent, name: name)
                        changes += 1
                    }
                    continue
                }
                guard !prefs.excludedSessionIDs.contains(id), !prefs.excludedProjectPaths.contains(snapshot.projectPath ?? "") else {
                    result.skippedExcluded += 1
                    continue
                }
                let taskSource = agent == .doubao || agent == .doubaoWork
                let parts = snapshot.transcriptURLs.compactMap { url in
                    fileStamp(url) ?? (taskSource ? "missing" : nil)
                }
                guard parts.count == snapshot.transcriptURLs.count else {
                    result.failedSessions.append(result.currentTitle + " · 来源文件不可用")
                    block(key, agent: agent, name: name)
                    continue
                }
                let sourceStamp = parts.joined(separator: "/")
                // What the lookup without a cursor found, now that the source is known to be
                // readable: refused here, before anything is parsed or written. Neither
                // writes a success: the first names no folder of its own (a cursor naming the
                // current folder, which does not exist, would let the next run's write
                // through), so the next run asks again and refuses again; the second names
                // the old folder, so the next run meets it as the cursor's own folder and is
                // refused by the identity check, as a run with a cursor always was.
                if case .ambiguous = priorFiling {
                    result.failedSessions.append(result.currentTitle + " · 归档目录中有多处记录无法确认为同一会话，已保留原档案，请人工核对。")
                    block(key, agent: agent, name: derivedName)
                    changes += 1
                    continue
                }
                if case .unconfirmed(let oldFolder) = priorFiling {
                    // A short-id archive that would be this session under an earlier release,
                    // but cannot be confirmed: not written into, and no second folder beside
                    // it. The cursor names the old folder at version 0 and says retry, which
                    // records no success and keeps the next run on the same refusal; the old
                    // folder is protected from the cleanup.
                    progress[key] = SessionProgress(sessionID: key, source: agent, folderName: oldFolder, version: 0, fingerprint: fingerprint,
                                                    skippedUnknownTimeCount: 0, skippedOld: 0, retry: true,
                                                    sourceStamp: sourceStamp, publishedStamp: nil)
                    result.failedSessions.append(result.currentTitle + " · " + StorageError.identity.errorDescription!)
                    block(key, agent: agent, name: oldFolder)
                    changes += 1
                    continue
                }
                if case .incomplete(_, let oldFolder) = priorFiling {
                    // The folder an earlier release filed this very session under is there and
                    // vouches for the session, but its current version is not whole: an
                    // attachment or a synced file is missing or does not hash to what the
                    // manifest says (an evicted or damaged copy, a sync still arriving). It is
                    // still where the session lives, so no second folder is opened beside it,
                    // and nothing is written into it: a version built on a body whose files
                    // were not verified would carry a copy nothing vouches for. The cursor
                    // names the old folder at version 0 and says retry, which records no
                    // success and keeps the next run on the same folder; the folder's bytes
                    // are left exactly as they are and the cleanup keeps away from it. Once
                    // the files read whole again the next run continues the session there,
                    // in place, from the version it really has.
                    progress[key] = SessionProgress(sessionID: key, source: agent, folderName: oldFolder, version: 0, fingerprint: fingerprint,
                                                    skippedUnknownTimeCount: 0, skippedOld: 0, retry: true,
                                                    sourceStamp: sourceStamp, publishedStamp: nil)
                    result.failedSessions.append(result.currentTitle + " · " + StorageError.incomplete.errorDescription!)
                    block(key, agent: agent, name: oldFolder)
                    changes += 1
                    continue
                }
                // Upgrade old progress without re-decoding unchanged compressed sources.
                // A changed or missing pointer must still go through full validation.
                var checkpointRecord = previous
                if var legacy = previous, legacy.sourceStamp == nil, !legacy.retry, legacy.fingerprint == fingerprint {
                    let stamp = archiveStamp(folder, version: legacy.version)
                    let pointer = try? decode(Pointer.self, reader.read(folder.appendingPathComponent("current.json")))
                    if legacy.version == 0 || (stamp != nil && pointer?.version == legacy.version) {
                        legacy.sourceStamp = sourceStamp
                        legacy.publishedStamp = stamp
                        progress[key] = legacy
                        checkpointRecord = legacy
                        changes += 1
                    }
                }
                if let previous = checkpointRecord, !previous.retry, previous.fingerprint == fingerprint,
                   previous.sourceStamp == sourceStamp,
                   previous.version == 0 || (previous.publishedStamp != nil && previous.publishedStamp == archiveStamp(folder, version: previous.version)) {
                    result.skippedUnchanged += 1
                    result.skippedUnknownTime += previous.skippedUnknownTimeCount
                    result.skippedOutOfRange += previous.skippedOld
                    if previous.skippedByType == true {
                        result.skippedByType += 1
                    } else if let latest = previous.latestEligibleTime, latest >= earliest, latest <= now.timeIntervalSince1970 {
                        result.matchedByAgent[agent, default: 0] += 1
                    }
                    continue
                }
                do {
                    result.parsedSessions += 1
                    let parsed: ParsedSession
                    if let ready, ready.stamp == sourceStamp, !Task.isCancelled,
                       let cached = ready.value.withLock({ $0 }),
                       ReadAhead.stampForSmallSource(snapshot) == sourceStamp {
                        parsed = cached
                    } else {
                        if ready != nil && snapshot.transcriptURLs.contains(where: {
                            $0.resolvingSymlinksInPath().path != $0.standardizedFileURL.path
                        }) { throw StorageError.unsafe }
                        parsed = try ImporterKit.readSession(snapshot, contextText: TranscriptVisibility.userText)
                    }
                    if (!settings.includeAutomations && parsed.isAutomation == true)
                        || (!settings.includeSubagents && parsed.isSubagent == true) {
                        result.skippedByType += 1
                        progress[key] = SessionProgress(sessionID: key, source: agent, folderName: name,
                                                        version: previous?.version ?? 0, fingerprint: fingerprint,
                                                        skippedUnknownTimeCount: 0, skippedOld: 0,
                                                        retry: parsed.completeness != .complete, skippedByType: true,
                                                        sourceStamp: sourceStamp, publishedStamp: previous?.publishedStamp)
                        block(key, agent: agent, name: name)
                        changes += 1
                        continue
                    }
                    if prefs.excludedProjectPaths.contains(parsed.projectPath ?? "") { result.skippedExcluded += 1; continue }
                    let prior = try? reader.loadOriginal(sessionFolder: folder)
                    if prior == nil, files.fileExists(atPath: folder.path) {
                        // The folder is there but does not read whole. When its body and
                        // identity read and vouch for this very session, the session lives in
                        // it and only its files are not whole (an evicted or damaged copy): the
                        // same refusal the first scan without a cursor gave, so the run keeps
                        // saying what is wrong and the retry stays recorded, and no second
                        // folder is opened. Otherwise it is not known what the folder is, and
                        // the conflict is reported as ever.
                        if let body = try? reader.loadTranscriptFirst(sessionFolder: folder),
                           ArchiveOwnership.sameSession(body.session,
                                                        identifier: ArchiveIdentity.sessionID(device: writer.device.id, agent: agent, clientSessionID: id),
                                                        device: writer.device.id, agent: agent, origin: Redactor.redact(snapshot.sessionID).text) {
                            throw StorageError.incomplete
                        }
                    }
                    if prior?.fallback == true || (prior == nil && reader.retiredVersion(folder) == nil && ((previous?.version ?? 0) > 0 || files.fileExists(atPath: folder.path))) {
                        throw StorageError.conflict
                    }
                    // A folder may be built on only when it already holds this very session,
                    // whatever its naming. The folder is found through the cursor's name, or
                    // the name this source's key files it under; an archive filed under that
                    // name by another source (its folder moved here whole) reads as an
                    // archive, a redacted one reads even though its name cannot be proven its
                    // own, and so does one under an older release's name, so readability alone
                    // says nothing about which session it is. Before any of its body,
                    // attachments or changes is reused, the archive is asked whether it is
                    // this very session (`ArchiveOwnership.sameSession`): its source and its
                    // origin must be this source's, and an id in the shape the importer gives
                    // must be the very id this source derives, under an older release's name
                    // as under its own. A mismatch is refused here, nothing is written, the
                    // archive keeps its bytes, the cursor keeps the version it really
                    // published and is made to say the session is to be read again, and the
                    // cleanup keeps away from the folder. The conversion's own filter
                    // (`ImporterAdapter.continuable`) is not what decides this: it only keeps
                    // the conversion from building on another session's body, and a write
                    // that builds on nothing is still a write into that folder.
                    if let prior, !ArchiveOwnership.sameSession(prior.session,
                                                                identifier: ArchiveIdentity.sessionID(device: writer.device.id, agent: agent, clientSessionID: id),
                                                                device: writer.device.id, agent: agent, origin: Redactor.redact(snapshot.sessionID).text) {
                        if previous == nil {
                            progress[key] = SessionProgress(sessionID: key, source: agent, folderName: name, version: 0, fingerprint: fingerprint,
                                                            skippedUnknownTimeCount: 0, skippedOld: 0, retry: true,
                                                            sourceStamp: sourceStamp, publishedStamp: nil)
                            changes += 1
                        }
                        throw StorageError.identity
                    }
                    if taskSource && parsed.completeness != .complete && prior != nil {
                        result.damaged += 1
                        block(key, agent: agent, name: name)
                        continue
                    }
                    if previous == nil, prior == nil, index + 1 < list.count, !snapshot.isCompressed,
                       snapshot.byteCount <= 256 << 10, !snapshot.transcriptURLs.contains(where: TranscriptLineReader.isCompressed) {
                        pending = prefetch(list[index + 1], prefs: prefs, progress: progress, seen: seen)
                    }
                    let converted = ImporterAdapter.convert(parsed, snapshot: snapshot, previous: prior?.session, device: writer.device,
                                                           range: settings.historyRange, now: now, attachments: settings.includeAttachments,
                                                           fileSync: settings.fileSync, rolling: settings.recordsClearedCopies,
                                                           attachmentHome: writer.home, approvals: writer.approvals)
                    let session = converted.session
                    result.skippedUnknownTime += converted.unknown
                    result.skippedOutOfRange += converted.outside
                    var version = prior?.version ?? 0
                    if ready != nil && snapshot.transcriptURLs.map({ fileStamp($0) ?? "missing" }).joined(separator: "/") != sourceStamp {
                        retriedThisRun.insert(key)
                        continue
                    }
                    if converted.latestEligibleTime != nil {
                        result.matchedByAgent[agent, default: 0] += 1
                        let published = try writer.write(session, folder: folder, prior: prior, readableChanges: converted.readableChanges, journal: journal)
                        if version == 0 { result.importedThisRun += 1 }
                        else if published.version != version { result.updatedThisRun += 1 }
                        version = published.version
                    }
                    if parsed.completeness != .complete || !parsed.warnings.isEmpty {
                        result.damaged += 1
                        block(key, agent: agent, name: name)
                    }
                    progress[key] = SessionProgress(sessionID: key, source: agent, folderName: name, version: version, fingerprint: fingerprint,
                                                    skippedUnknownTimeCount: converted.unknown, skippedOld: converted.outside,
                                                    retry: parsed.completeness != .complete || converted.hasFutureEvents,
                                                    latestEligibleTime: converted.latestEligibleTime,
                                                    sourceStamp: sourceStamp, publishedStamp: archiveStamp(folder, version: version))
                    if parsed.completeness != .complete || converted.hasFutureEvents {
                        retriedThisRun.insert(key)
                        block(key, agent: agent, name: name)
                    } else {
                        // Read completely, and what is on disk is what this run published: the
                        // session is no longer one the cleanup has to keep away from. Its
                        // record under the folder written now goes, and so does every other
                        // record this session left under another name: the one a refusal
                        // without a cursor wrote under the derived current name while two
                        // older folders vouched for the session (`ambiguous`), which that
                        // refusal named because it had no folder of its own. The session is
                        // now continued in one folder, so those placeholders are resolved. A
                        // record of another session under the very same folder is not this
                        // session's to clear, and stays.
                        for (recordKey, record) in blocked where record.sessionID == key {
                            if record.deviceID == writer.device.id && record.source == agent
                               && (record.folderName == name || !files.fileExists(atPath: writer.layout.sessionDirectory(deviceID: writer.device.id, deviceName: writer.device.name, agent: agent, folderName: record.folderName).path)) {
                                blocked.removeValue(forKey: recordKey)
                            }
                        }
                    }
                    changes += 1
                } catch {
                    guard writer.layout.writes.valid else { result.phase = .cancelled; break }
                    if error is LocalStateStore.JournalUnavailable || error is LocalStateStore.SettingsUnavailable { throw error }
                    // A known storage state already says what happened and what was kept; only
                    // collapse unexpected errors, so an evicted or half-arrived version is not
                    // reported as a generic read/write failure.
                    let reason = (error as? StorageError)?.errorDescription
                        ?? (error is ArchiveBusy ? "资料库正被另一处写入或清理，本次未归档，下次自动重试。" : "读取或写入失败")
                    result.failedSessions.append(result.currentTitle + " · " + reason)
                    block(key, agent: agent, name: name)
                }
            }
            // Maintenance after a run used to wait for every source to be complete, so one
            // session still being appended to kept the copies of every finished one. Now only
            // the sessions this run found unreadable, damaged or still being written are left
            // for a later run; the rest are cleaned under the same retention checks. Since
            // 1.5.6 it runs whatever the settings are: every session is brought down to one
            // version, and the settings add expiring sessions and clearing copies.
            if !writer.layout.writes.valid { result.phase = .cancelled }
            if result.phase != .cancelled {
                // The set is saved first, so the pass below and the standalone pass after it
                // read what this run recorded. A set that could not be written back is not
                // left to the pass: the cursors of the sessions recorded in this run say they
                // are not to be trusted, which keeps their copies, but the pass could still
                // clean a session an earlier run recorded and this one did not see. So the
                // pass waits and the run says why.
                if blocked != blockedBefore, !state.saveBlocked(blocked) { blockedDurable = false }
                if !blockedDurable {
                    // The set on disk could not be read or written: what this run recorded is
                    // complete for the sessions it saw, but not for the ones an earlier run recorded
                    // and this one did not see. Cleaning now could remove a copy an earlier
                    // run asked to keep, so the pass waits and says so.
                    result.failedSessions.append(blockedReadable
                        ? "受阻会话记录无法写入，本次未清理文件副本；请检查本机状态目录后重试。"
                        : "受阻会话记录无法读取，本次未清理文件副本；请检查本机状态目录后重试。")
                } else {
                    if prefs.settings == settings { maintain(now: now, result: &result, progress: &progress, blocked: blocked) }
                }
                changes += 1
            }
            if !settingsCurrent { throw LocalStateStore.SettingsUnavailable() }
            if result.phase != .cancelled { result.phase = .completed }
            result.needsRescan = !retriedThisRun.isEmpty
        } catch {
            if condition.withLock({ cancelled }) { result.phase = .cancelled }
            else {
                result.phase = .failed
                result.settingsUnavailable = error is LocalStateStore.SettingsUnavailable
                result.failedSessions.append(error.localizedDescription)
            }
        }
        result.finishedAt = Date()
        onProgress(result)
        return result
    }
}
