import Foundation
import Darwin

/// What the ledger says of one session folder. `single` tells a stamp of this release, which
/// left the folder with the one version its pointer names, from one an earlier release wrote
/// for the copies alone: one of those does not decode here, so such a folder is looked at again.
struct RetentionStamp: Codable {
    let stamp: String
    let cleanup: FileSyncOptions
    let activity: Date?
    let single: Bool
}

extension Pointer {
    // A positive high-water mark prevents reusing version numbers after re-import.
    var retiredVersion: Int? {
        guard version == 0, title.isEmpty, digest.hasPrefix("expired:"),
              let n = Int(digest.dropFirst(8)), (1...99999999).contains(n) else { return nil }
        return n
    }
}

extension ArchiveReader {
    func retiredVersion(_ folder: URL) -> Int? {
        (try? decode(Pointer.self, read(folder.appendingPathComponent("current.json"))))?.retiredVersion
    }

    /// Whether what keeps `folder` from being verified as the session it says it is, is no more
    /// than files that are still only in the cloud: its pointer, the manifest of the version that
    /// pointer names, or a file its manifest lists, is evicted here. Asks for the download either
    /// way. False for a folder whose files are all here and still do not agree: what is in doubt
    /// there is its identity.
    func stillInCloud(_ folder: URL) -> Bool {
        func evicted(_ url: URL) -> Bool {
            guard let safe = try? checked(url, under: layout.root) else { return false }
            do { _ = try Self.readChecked(safe); return false } catch { return Self.isEvicted(error) }
        }
        let file = folder.appendingPathComponent("current.json")
        // The pointer itself.
        if evicted(file) { download(folder); return true }
        guard let pointer = try? decode(Pointer.self, read(file)), pointer.retiredVersion == nil, pointer.version > 0 else { return false }
        let directory = folder.appendingPathComponent(String(format: "versions/%08d", pointer.version))
        let index = directory.appendingPathComponent("manifest.json")
        if evicted(index) { download(folder); return true }
        guard let (_, info) = try? manifest(folder, version: pointer.version, digest: pointer.digest),
              info.files.keys.sorted().map({ directory.appendingPathComponent($0) }).contains(where: evicted) else { return false }
        download(folder)
        return true
    }
}

extension ArchivedSession {
    var lastActivity: Date? {
        var dates = [lastMessageAt, updatedAt].compactMap { $0 }
        dates += messages.compactMap(\.sentAt)
        dates += toolCalls.compactMap(\.startedAt)
        dates += toolCalls.compactMap(\.completedAt)
        dates += fileChanges.compactMap(\.changedAt)
        return dates.max()
    }

    // Keep the transcript and event identity, never reach back into a workspace. A copy is
    // cleared by its reference: the message that shows it, and the bytes the manifest hashes
    // its path to. A reference this version does not classify takes the category an older
    // version gave the very same reference with the same bytes; one nothing classifies is
    // kept. Says which stored files the cleared references named. The new version is written
    // from the references that remain, so the bytes of a file a plain attachment also shows
    // are written again under that attachment, cleared or not.
    mutating func discardCopies(_ cleanup: FileSyncOptions, digests: [String:String], inherited: [String:String]) -> Set<String> {
        var candidates = Set<String>()
        for m in messages.indices {
            for i in messages[m].attachments.indices {
                var item = messages[m].attachments[i]
                guard let path = item.archivedRelativePath else { continue }
                let file = LoadedSession.normalize(path)
                let kind = ["input", "output"].contains(item.category ?? "") ? item.category
                    : inherited["\(messages[m].id)\u{1}\(item.id)\u{1}\(digests[file] ?? "")"]
                if kind == "input" && cleanup.input || kind == "output" && cleanup.output {
                    candidates.insert(file)
                    item.category = kind
                    item.archivedRelativePath = nil
                    item.sourcePath = nil
                    item.embeddedData = nil
                    item.availability = .missing
                    item.syncStatus = "disabled"
                    messages[m].attachments[i] = item
                }
            }
        }
        for i in fileChanges.indices {
            guard let path = fileChanges[i].artifactPath else { continue }
            if cleanup.output {
                candidates.insert(path)
                fileChanges[i].artifactPath = nil
                fileChanges[i].artifactStatus = nil
            }
        }
        return candidates
    }

    private static func stored(_ path: String) -> String { path.contains("/") ? path : "attachments/" + path }

    /// The kinds of what a version can hold that another does not carry, each by the name the
    /// cleanup says of it, in a fixed order.
    static let carriedKinds = ["消息", "附件副本", "工具调用", "工具返回值", "文件改动", "产物副本"]

    /// What this version recorded that `kept` does not have, turn by turn and by content: a
    /// message by its event and its text (or, for one an older release filed under another
    /// event, by its role, time, text and phase), a tool call by its event, its call and what it
    /// returned (the same call with another output, or with none left, has not carried the
    /// output it had; a call that had not returned yet has no output to carry), a file change by
    /// its event and its path and content, and every file they still show: an attachment by the
    /// path its bytes are stored under, an artifact by its path. A file goes unasked only where
    /// `clearing` lets it: a copy of a category the user asked to clear. What is outside the
    /// range now is not asked for. Says what is missing, each once; empty when all is carried.
    func uncarried(by kept: ArchivedSession, since cutoff: Date, clearing: FileSyncOptions) -> [String] {
        let separator = "\u{1}"
        func required(_ date: Date?) -> Bool { date.map { $0 >= cutoff } ?? true }
        func callKey(_ call: ToolCall) -> String { call.id + separator + call.callID + separator + call.name + separator + (call.arguments ?? "") }
        func changeKey(_ change: FileChange) -> String {
            change.id + separator + change.path + separator + change.kind + separator + (change.diff ?? "") + separator + (change.content ?? "")
        }
        /// What a call returned, when it returned something.
        func returnedOutput(_ call: ToolCall) -> String? { call.output.flatMap { $0.isEmpty ? nil : $0 } }
        var turns = Set<String>(), calls = Set<String>(), outputs = Set<String>(), changes = Set<String>()
        var attachments = Set<String>(), artifacts = Set<String>(), cleared = Set<String>()
        for message in kept.messages {
            turns.insert(message.id + separator + message.text)
            turns.insert([message.role.rawValue, message.sentAt.map { String($0.timeIntervalSince1970) } ?? "", message.text, message.phase ?? ""].joined(separator: separator))
            for item in message.attachments {
                // A copy the kept version shows as cleared was cleared under these settings.
                if item.syncStatus == "disabled" { cleared.insert(message.id + separator + item.id) }
                else if let path = item.archivedRelativePath { attachments.insert(Self.stored(path)) }
            }
        }
        for call in kept.toolCalls {
            calls.insert(callKey(call))
            if let output = returnedOutput(call) { outputs.insert(callKey(call) + separator + output) }
        }
        for change in kept.fileChanges {
            changes.insert(changeKey(change))
            if let path = change.artifactPath { artifacts.insert(path) }
        }
        var missing = Set<String>()
        for message in messages where required(message.sentAt) {
            let same = turns.contains(message.id + separator + message.text)
                || turns.contains([message.role.rawValue, message.sentAt.map { String($0.timeIntervalSince1970) } ?? "", message.text, message.phase ?? ""].joined(separator: separator))
            if !same { missing.insert("消息") }
            for item in message.attachments where item.syncStatus != "disabled" {
                guard let path = item.archivedRelativePath else { continue }
                let asked = !(item.category == "input" && clearing.input || item.category == "output" && clearing.output)
                if asked, !attachments.contains(Self.stored(path)), !cleared.contains(message.id + separator + item.id) { missing.insert("附件副本") }
            }
        }
        for call in toolCalls where required(call.startedAt ?? call.completedAt) {
            if !calls.contains(callKey(call)) { missing.insert("工具调用") }
            // What a call returned is content of its own. A later version that shows the same
            // call with another output, or with none, has not carried it.
            else if let output = returnedOutput(call), !outputs.contains(callKey(call) + separator + output) { missing.insert("工具返回值") }
        }
        for change in fileChanges where required(change.changedAt) {
            if !changes.contains(changeKey(change)) { missing.insert("文件改动") }
            // An artifact goes unasked only when output copies are cleared; then every one left.
            if let path = change.artifactPath, !clearing.output, !artifacts.contains(path) { missing.insert("产物副本") }
        }
        return Self.carriedKinds.filter(missing.contains)
    }

    /// Whether `kept` carries all of this version that is still in range (`uncarried`).
    func superseded(by kept: ArchivedSession, since cutoff: Date, clearing: FileSyncOptions) -> Bool {
        uncarried(by: kept, since: cutoff, clearing: clearing).isEmpty
    }
}

/// One version directory of a session, as it was when this Mac moved it into the pending
/// directory.
struct PendingVersion: Codable, Equatable {
    let version: Int
    /// What its manifest hashed to.
    let digest: String
}

/// What this Mac moved out of one session folder and has not deleted yet.
struct PendingSession: Codable, Equatable {
    let agent: AgentKind
    let folder: String
    let sessionID: String
    var versions: [PendingVersion]
}

/// One session folder's pass.
struct RetentionOutcome {
    /// Older versions moved into the pending directory.
    var staged = 0
    /// Pending items deleted, and the bytes that went with them: what was unlinked, counted
    /// as this pass went and whatever else it left undone.
    var deleted = 0
    var freed = 0
    /// Copies struck from the version the session keeps, by the clean snapshot of this pass.
    var struck = 0
    var expired = false
    /// The version the clean snapshot of this pass committed: one more name in the folder.
    var committed: Int?
    /// That commit by the record its write left. Its copies count as cleared, and anything is
    /// moved on the strength of it, only while the pointer names this version by this digest.
    var commit: CommitRecord?
    var activity: Date?
    /// Pending items kept: not as the record has them, or not whole on this Mac.
    var mismatched = [Int]()
    /// A version the pointer came to name in the instant the pass moved it out, put back.
    var restored: Int?
    /// What stayed in the session folder, a line each saying what and why.
    var kept = [String]()
    /// The version the session keeps does not read whole here.
    var unreadable = false
    var waitingUpload = false
    /// The pass was stopped; what it did until then counts.
    var stopped = false
    /// Nothing is left in this folder for a later pass to do.
    var settled: Bool { mismatched.isEmpty && kept.isEmpty && !unreadable && !waitingUpload && !stopped }
}

/// A clean snapshot the archive writer committed for a pass, as its own record names it: the
/// version, and what its manifest hashed to. The pointer must carry both for anything the pass
/// counts on that commit.
struct Committed {
    let read: LoadedSession
    let record: CommitRecord
}

/// Two phases, never both for one version in one pass. A pass first deletes what an earlier
/// pass of this Mac moved into the pending directory (`.cleanup/<device id>/` inside the
/// library), then moves what it retires there: an older version directory leaves its session
/// folder by one rename, and is deleted by a later pass only. A version is moved only beside a
/// version that reads whole and carries every turn of it, and a pending item is deleted only
/// while the session still keeps one that does; in a cloud library both wait until that
/// version is confirmed uploaded. Copies are cleared by a new version the archive writer
/// commits, never by taking a file from a version a manifest still lists. Nothing is removed
/// recursively, and anything that is not as its record has it stays and is named.
struct ArchiveRetention {
    let reader: ArchiveReader
    let device: DeviceIdentity
    let settings: LocalSettings
    let cutoff: Date
    /// iCloud evidence of the library.
    let cloud: CloudSync.Provider

    private var layout: LibraryLayout { reader.layout }

    /// Finder's file, or the placeholder iCloud left for one it evicted.
    private static func finder(_ name: String) -> Bool { name == ".DS_Store" || name.hasSuffix(".DS_Store.icloud") }

    /// This Mac's pending directory for the sessions of one source: inside the library, so
    /// what is moved into it stays in the cloud by one rename, and named by this device, so no
    /// other Mac empties it.
    private func pending(_ agent: AgentKind) throws -> URL {
        try checked(layout.root.appendingPathComponent(".cleanup/" + device.id + "/" + agent.rawValue, isDirectory: true), under: layout.root)
    }

    /// Where version `version` of a session sits, in its session folder or in the pending directory.
    private func slot(_ area: URL, _ version: Int) -> URL { area.appendingPathComponent(String(format: "%08d", version), isDirectory: true) }
    private func version(_ folder: URL, _ n: Int) -> URL { folder.appendingPathComponent(String(format: "versions/%08d", n), isDirectory: true) }
    private func placeholder(_ url: URL) -> URL { url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud") }

    /// One session folder, under the caller's lock. `recorded` is what earlier passes moved
    /// out of it; `retire` is false once the ledger says this pointer was brought down under
    /// these settings, which leaves only the deleting to do. `record` is given the folder's
    /// pending items before anything moves; `commit` publishes a session's clean snapshot as
    /// its next version, through the archive writer, and says by which record. Returns what is
    /// still pending afterwards.
    ///
    /// The order is the rule. First the folder is looked at whole: what is in it that is not a
    /// version of it is named, and nothing is taken while a version directory above the pointer
    /// is there or a cloud placeholder stands beside a file of the version the session keeps
    /// (a conflict copy beside the pointer is named and passed over, as earlier rounds had it).
    /// Then what earlier passes moved out is deleted, then copies are cleared by a commit that
    /// is read back as that very commit, then the older versions leave. Before each time the
    /// pass takes from the folder it looks again, and after each time: the folder changed under
    /// the pass, it stops, and a pointer that came to name a version it just moved out has that
    /// version put back.
    func apply(_ input: URL, agent: AgentKind, recorded: PendingSession?, retire: Bool,
               record: (PendingSession) throws -> Void, commit: (ArchivedSession, LoadedSession) throws -> Committed,
               cancelled: () -> Bool) throws -> (RetentionOutcome, [PendingVersion]) {
        let folder = try checked(input, under: layout.root)
        var out = RetentionOutcome()
        var left = [PendingVersion]()
        let pointer = folder.appendingPathComponent("current.json")
        var pointerData = try reader.read(pointer)
        let head = try decode(Pointer.self, pointerData)
        let expired = head.retiredVersion
        // Recovery first: a pointer that names a version this Mac moved into the pending
        // directory has it back in the session folder before anything else is looked at.
        var carried = recorded?.versions ?? []
        if expired == nil, let recorded, !carried.isEmpty {
            let (still, back, refused) = try reclaim(folder, agent: agent, recorded: recorded)
            if let back {
                carried = still
                out.restored = back
                out.kept.append("指针指向已移入待清理的第 \(back) 版，已移回归档目录，已保留")
            } else if let refused {
                out.kept.append("指针指向已移入待清理的第 \(refused) 版，它未能核对完整，未移回，已保留")
            }
        }
        // The folder must be the session it says it is: filed under this device and source by
        // a name a release of this app gave, with a pointer, a manifest and a body that agree.
        // The caller judged it so too; an unowned folder is refused whole.
        let owner = expired == nil ? ArchiveOwnership.establish(folder: folder, agent: agent, device: device.id, reader: reader) : nil
        if expired == nil, owner == nil { throw StorageError.conflict }
        var sessionID = owner?.session.id ?? recorded?.sessionID ?? ""
        // What the session keeps, read whole through the reader, optional files included and
        // none of them evicted. Every deletion and every move below is measured against it,
        // and every pass reads it again: what an earlier pass verified counts for nothing.
        var kept: LoadedSession?
        if owner != nil, let loaded = try? reader.loadOriginal(sessionFolder: folder),
           loaded.version == head.version, !loaded.fallback, whole(loaded) { kept = loaded }
        let foreign = recorded != nil && recorded!.sessionID != sessionID
        let area = try pending(agent).appendingPathComponent(folder.lastPathComponent, isDirectory: true)
        // The names the folder holds as the pass opens it. What comes in while the pass works
        // is neither acted on nor stamped as seen to (the caller stamps a folder only that the
        // pass says is settled).
        let opening = names(folder)
        var moved = Set<String>()
        // Every way out of the folder goes through here, so that the value returned is the one
        // that says the folder changed under the pass (a defer would come too late for it).
        func finish(_ left: [PendingVersion]) -> (RetentionOutcome, [PendingVersion]) {
            // The clean snapshot this pass committed is another commit's now: what it cleared
            // is not cleared any more, and counts as nothing of this pass.
            if let commit = out.commit, !namesCommit(commit) {
                out.struck = 0
                out.committed = nil
                out.commit = nil
                out.kept.append("清理期间归档目录有变化，本次提交的干净版本已被另一份提交取代，未计清除的副本")
            }
            // What the pass itself left behind is not a change that came in while it worked:
            // the versions it moved out, and the clean snapshot it committed.
            var expected = opening?.filter { !moved.contains($0) } ?? []
            if let committed = out.committed { expected.append(String(format: "versions/%08d", committed)) }
            if expired == nil, out.settled, opening != nil {
                let now = names(folder) ?? []
                // What came in while the pass worked is neither acted on nor stamped as seen
                // to, and a file beside the pointer is named as it would have been at the start.
                let late = now.filter { !expected.contains($0) }.sorted()
                var said = Set<String>()
                for name in late {
                    let note = name.hasPrefix("versions/") ? "清理期间归档目录有变化，下次维护再看" : stray(name)
                    if let note, said.insert(note).inserted { out.kept.append(note) }
                }
                if now != expected.sorted(), said.isEmpty { out.kept.append("清理期间归档目录有变化，下次维护再看") }
            }
            return (out, left)
        }
        // A second pointer file that names a version exactly as it is on disk says nothing new.
        // Any other file beside the pointer, a conflict copy whose digest matches no version
        // here included, stays and is named.
        func stray(_ name: String) -> String? {
            let other = (try? reader.read(folder.appendingPathComponent(name))).flatMap { try? decode(Pointer.self, $0) }
            return other.map({ point in (try? reader.manifest(folder, version: point.version, digest: point.digest)) != nil }) == true
                ? nil : "归档目录里多出「\(name)」，与当前版本不一致，已保留"
        }
        // The folder as the pass read it: the pointer file and the version the session keeps,
        // compared again before each time the pass takes from the folder.
        guard var verified = shape(folder, version: kept?.version) else {
            // Not everything in the folder can be seen, and nothing is taken on what cannot be.
            out.mismatched = carried.map(\.version)
            out.unreadable = true
            reader.download(folder)
            return finish(carried)
        }
        func intact() -> Bool { (try? reader.read(pointer)) == pointerData && shape(folder, version: kept?.version) == verified }
        /// Whether the pointer of the folder names the commit `record` stands for.
        func namesCommit(_ record: CommitRecord) -> Bool {
            (try? decode(Pointer.self, reader.read(pointer))).map { $0.version == record.version && $0.digest == record.digest } ?? false
        }
        // One version out of the folder by one rename, each time on a folder that is still the
        // one this pass read, and looked at again at once. A pointer that came, in the instant
        // of the rename, to name the version just moved out has it put back whole by the same
        // rename before the pass says anything: the version the pointer names never stays in
        // the pending directory. Says whether the pass may go on.
        func moveOut(_ item: PendingVersion) throws -> Bool {
            let name = String(format: "versions/%08d", item.version)
            let changed = "清理期间归档发生变化，其余版本已保留，下次维护再看"
            guard intact() else { return heldBack(saying: changed) }
            try move(version(folder, item.version), to: slot(area, item.version))
            moved.insert(name)
            left.append(item)
            out.staged += 1
            // Asked again at once: a stop that came during the rename is seen now, and the
            // folder is looked at once more before this says anything.
            if cancelled() { out.stopped = true; return intact() || heldBack(saying: changed) }
            return intact() || heldBack(saying: changed)
        }
        // The folder changed under the pass: it stops and takes nothing more. What is already
        // in the pending directory, and what the pass was still about to take, is looked at
        // for a pointer that came to name one of those versions, and names one: that version
        // goes back now, whole or not at all, and the others stay where they are for the next
        // pass. `left` must already hold everything the pass is leaving in the pending directory.
        // `unchanged` is what the pass says of the folder itself, which it leaves to the next pass.
        func heldBack(saying unchanged: String) -> Bool {
            let (still, back, refused) = (try? reclaim(folder, agent: agent, recorded: PendingSession(
                agent: agent, folder: folder.lastPathComponent, sessionID: sessionID, versions: left))) ?? (left, nil, nil)
            if let back {
                left = still
                let name = String(format: "versions/%08d", back)
                if moved.remove(name) != nil { out.staged -= 1 }
                out.restored = back
                out.kept.append("清理期间指针改指已移入待清理的第 \(back) 版，已把它移回归档目录，已保留")
            } else {
                if let refused {
                    out.kept.append("清理期间指针改指已移入待清理的第 \(refused) 版，它未能核对完整，未移回，已保留")
                }
                out.kept.append(unchanged)
            }
            return false
        }

        // A file of the version the session keeps beside iCloud's placeholder for it: what
        // state that file is in is not known, so nothing is taken on the version.
        if let kept, let listed = kept.verifiedFiles, listed.keys.contains(where: { verified[$0] != nil && verified[Self.shadow($0)] != nil }) {
            out.kept.append("当前版本里有文件与它的 iCloud 占位并存，状态未明，本次未移入、未删除")
            reader.download(folder)
            return finish(carried)
        }

        // What the folder holds, seen before anything is taken from it. Finder's file is passed
        // over; anything else that is not a version directory of this folder stays and is named.
        let numbers = ((try? files.contentsOfDirectory(atPath: folder.appendingPathComponent("versions").path)) ?? []).sorted().compactMap { name -> Int? in
            if let n = Int(name), n > 0, name == String(format: "%08d", n) { return n }
            if !Self.finder(name) { out.kept.append("版本目录里多出「\(name)」，已保留") }
            return nil
        }
        for name in ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        where !["current.json", "versions"].contains(name) && !Self.finder(name) {
            if let note = stray(name) { out.kept.append(note) }
        }
        // A version directory above the pointer that no write of this Mac explains is never
        // taken for the latest version and never built over: the pointer that names it may
        // still be on its way. Nothing leaves this folder, nothing in it is deleted, until a
        // pointer reaches it: said first, and what the pass then does is nothing at all.
        let above = numbers.filter { $0 > (expired ?? head.version) }
        if !above.isEmpty {
            out.kept.append("有比当前指针新的版本目录（第 \(above.map(String.init).joined(separator: "、")) 版），已保留全部旧版本，待其指针到达后处理")
            return finish(carried)
        }

        // Phase two: what earlier passes moved out, each item as its record has it.
        if !carried.isEmpty {
            if foreign || (expired == nil && kept == nil) {
                // Not this session's any more, or nothing here that reads whole to hold against.
                out.mismatched = carried.map(\.version)
                left = carried
                if !foreign { out.unreadable = true; reader.download(folder) }
            } else if !uploaded(kept, pointer: pointer) {
                out.waitingUpload = true
                left = carried
            } else {
                items: for (index, item) in carried.enumerated() {
                    if cancelled() { out.stopped = true; left += carried[index...]; break }
                    // The session must still be what this pass read. What changed, and what
                    // the pointer came to name, is settled first (`heldBack`).
                    guard intact() else {
                        left += carried[index...]
                        _ = heldBack(saying: "清理期间归档发生变化，其余待清理项已保留")
                        break
                    }
                    // Gone: deleted by a pass that stopped before it could say so.
                    guard files.fileExists(atPath: slot(area, item.version).path) else { continue }
                    switch remove(item, at: slot(area, item.version), source: agent, sessionID: sessionID, kept: kept, intact: intact) {
                    case .deleted(let freed):
                        out.deleted += 1
                        out.freed += freed
                    case .kept(let freed):
                        out.freed += freed
                        if intact() { out.mismatched.append(item.version); left.append(item) }
                        else {
                            // What is left of the session is not what was verified: this item
                            // and every one after it stay, each once, except one the pointer
                            // came to name in the meantime: that one goes back now.
                            left += carried[index...]
                            _ = heldBack(saying: "清理期间归档发生变化，其余待清理项已保留")
                            break items
                        }
                    }
                }
            }
        }
        if out.stopped { return finish(left) }

        // An expiry that stopped between its pointer and its moves: the rest goes the same
        // way. With no record left, the versions themselves must say whose they are, all alike.
        if let expired {
            var items = [PendingVersion]()
            for n in numbers.filter({ $0 <= expired }) {
                guard let (info, digest) = try? self.manifest(folder, n),
                      info.deviceID == device.id, info.source == agent, sessionID.isEmpty || info.sessionID == sessionID else {
                    out.unreadable = true
                    reader.download(folder)
                    return finish(left)
                }
                sessionID = info.sessionID
                items.append(PendingVersion(version: n, digest: digest))
            }
            guard !items.isEmpty else { return finish(left) }
            // The retired pointer is in the cloud before the versions leave the folder it names.
            guard uploaded(nil, pointer: pointer) else { out.waitingUpload = true; return finish(left) }
            if cancelled() { out.stopped = true; return finish(left) }
            try record(PendingSession(agent: agent, folder: folder.lastPathComponent, sessionID: sessionID, versions: left + items))
            for item in items {
                if cancelled() { out.stopped = true; break }
                guard try moveOut(item) else { break }
            }
            return finish(left)
        }

        // Nothing here that reads whole holds anything against: nothing leaves, and the
        // folder is not stamped, so the next pass reads it again.
        guard let owner, retire else { return finish(left) }
        guard let held = kept else {
            out.unreadable = true
            reader.download(folder)
            return finish(left)
        }

        // The older versions: what they hold, read against their own manifests, whole and with
        // nothing in them but their own files. One that is not stays where it is and is named;
        // it does not hold the others back.
        var older = [Int: (manifest: Manifest, session: ArchivedSession, digest: String)]()
        var inherited = [String:String]()
        let before = numbers.filter { $0 < head.version }
        for n in before {
            guard let (info, digest) = try? self.manifest(folder, n), info.sessionID == owner.session.id, info.originSessionID == owner.manifest.originSessionID,
                  let body = try? reader.read(version(folder, n).appendingPathComponent("events/session.json")),
                  info.files["events/session.json"] == SHA256Hex.hash(data: body),
                  let session = try? TranscriptVisibility.decodeSession(body), session.id == info.sessionID, session.source == agent,
                  session.originSessionID == info.originSessionID, Set(session.order).count == session.order.count,
                  let own = try? contents(info, source: owner.session.source, version: n, sessionID: owner.session.id, in: version(folder, n)), own.extra.isEmpty, own.lacking.isEmpty
            else {
                out.kept.append("第 \(n) 版未能完整读取、缺文件或多出文件，已保留")
                try? cloud.download(version(folder, n))
                continue
            }
            older[n] = (info, session, digest)
            for message in session.messages {
                for item in message.attachments {
                    if let kind = item.category, let path = item.archivedRelativePath, let hash = info.files[LoadedSession.normalize(path)] {
                        inherited["\(message.id)\u{1}\(item.id)\u{1}\(hash)"] = kind
                    }
                }
            }
        }

        // Expiry: the session is retired whole, as an earlier release retired it, when every one
        // of its versions is read and every one of them is past the cutoff. The pointer is
        // retired first so nothing reads a half-moved folder as a session; the versions leave
        // by one rename each, once the retired pointer is in the cloud.
        let activities = [held.session.lastActivity].compactMap { $0 } + older.values.compactMap { $0.session.lastActivity }
        out.activity = activities.count == before.count + 1 ? activities.max() : nil
        if settings.rollingRetention == true, let latest = out.activity, latest < cutoff,
           let (info, digest) = try? self.manifest(folder, head.version, digest: head.digest),
           let own = try? contents(info, source: owner.session.source, version: head.version, sessionID: owner.session.id, in: version(folder, head.version)),
           own.extra.isEmpty, own.lacking.isEmpty {
            var items = before.compactMap { n in older[n].map { PendingVersion(version: n, digest: $0.digest) } }
            items.append(PendingVersion(version: head.version, digest: digest))
            if cancelled() { out.stopped = true; return finish(left) }
            try record(PendingSession(agent: agent, folder: folder.lastPathComponent, sessionID: owner.session.id, versions: left + items))
            // Still the folder this pass read when the pointer is retired, and retired by the
            // pointer this pass wrote: one that another writer put in its place is not.
            guard intact() else {
                out.kept.append("清理期间归档发生变化，本次未作废会话，下次维护再看")
                return finish(left)
            }
            try json(Pointer(version: 0, digest: "expired:" + String(head.version), title: "")).write(to: pointer, options: .atomic)
            pointerData = try reader.read(pointer)
            guard (try? decode(Pointer.self, pointerData))?.retiredVersion == head.version else { throw StorageError.conflict }
            // From here the folder is the retired pointer alone: the versions are on their way
            // out, and what must stay as it was for each to leave is that pointer.
            kept = nil
            guard let retired = shape(folder, version: nil) else { throw StorageError.conflict }
            verified = retired
            out.expired = true
            guard uploaded(nil, pointer: pointer) else { out.waitingUpload = true; return finish(left) }
            for item in items {
                if cancelled() { out.stopped = true; break }
                guard try moveOut(item) else { break }
            }
            return finish(left)
        }

        // Copies the user asked to clear leave by a new version that carries the session
        // without them: built by the archive writer from the version that reads whole,
        // committed by the writer's own pointer, and read back whole before anything of the
        // version before it leaves.
        if settings.copyCleanup.isEnabled, var session = kept?.session {
            let struck = session.discardCopies(settings.copyCleanup, digests: kept?.verifiedFiles ?? [:], inherited: inherited)
            if !struck.isEmpty {
                if cancelled() { out.stopped = true; return finish(left) }
                // The session is still the one this pass read, up to the moment of the commit.
                // (The writer decides on the pointer and the version on disk itself, and refuses
                // what changed since they were read.)
                guard intact() else {
                    out.kept.append("清理期间归档发生变化，本次未清除副本，下次维护再看")
                    return finish(left)
                }
                let done = try commit(session, held)
                // Read back with nothing cached. It is this pass's commit only while it is that
                // commit itself: the pointer names it by its record's version and digest, the
                // manifest of the version read hashes to that digest and lists the files the
                // reader verified, the version is whole and not one the reader fell back to,
                // it carries every turn of the version before it, and it shows no copy left of
                // the kinds the settings clear. A commit of the same version number by another
                // digest is another commit: nothing of this pass is counted on it.
                guard let read = try? reader.loadOriginal(sessionFolder: folder), read.version == done.record.version, !read.fallback, whole(read),
                      let payload = try? reader.read(read.directory.appendingPathComponent("manifest.json")),
                      SHA256Hex.hash(data: payload) == done.record.digest, (try? decode(Manifest.self, payload))?.files == read.verifiedFiles,
                      namesCommit(done.record) else { throw StorageError.conflict }
                var clean = read.session
                guard held.session.superseded(by: clean, since: cutoff, clearing: settings.copyCleanup),
                      clean.discardCopies(settings.copyCleanup, digests: read.verifiedFiles ?? [:], inherited: inherited).isEmpty else {
                    throw StorageError.conflict
                }
                kept = read
                out.struck = struck.count
                out.committed = done.record.version
                out.commit = done.record
                pointerData = try reader.read(pointer)
                guard let fresh = shape(folder, version: kept?.version) else { throw StorageError.conflict }
                verified = fresh
                // The version before it is an older version now, and leaves only as one: whole,
                // with nothing in it but its own files.
                if let (info, digest) = try? self.manifest(folder, head.version, digest: head.digest),
                   let own = try? contents(info, source: owner.session.source, version: head.version, sessionID: owner.session.id, in: version(folder, head.version)),
                   own.extra.isEmpty, own.lacking.isEmpty {
                    older[head.version] = (info, held.session, digest)
                } else { out.kept.append("第 \(head.version) 版缺文件或多出文件，已保留") }
            }
        }

        // Phase one. An older version leaves only when the version the session keeps has
        // every turn of it that is still in range; one with content of its own stays and is named.
        guard let retained = kept else { return finish(left) }
        var retiring = [PendingVersion]()
        for n in numbers.filter({ $0 < retained.version }) {
            guard let (_, session, digest) = older[n] else { continue }
            // One with content of its own stays and is named, by what the version the session
            // keeps does not have of it: a turn, a tool call or what it returned, a file change.
            let missing = session.uncarried(by: retained.session, since: cutoff, clearing: settings.copyCleanup)
            guard missing.isEmpty else {
                out.kept.append("第 \(n) 版有当前版本没有的内容，已保留（\(missing.joined(separator: "、"))）")
                continue
            }
            retiring.append(PendingVersion(version: n, digest: digest))
        }
        guard !retiring.isEmpty else { return finish(left) }
        if !uploaded(retained, pointer: pointer) { out.waitingUpload = true; return finish(left) }
        if cancelled() { out.stopped = true; return finish(left) }
        // Recorded before anything moves, so a pass cut short leaves no item unaccounted for.
        try record(PendingSession(agent: agent, folder: folder.lastPathComponent, sessionID: owner.session.id, versions: left + retiring))
        for item in retiring {
            if cancelled() { out.stopped = true; break }
            guard try moveOut(item) else { break }
        }
        return finish(left)
    }

    /// Puts back into the session folder the version the pointer names when that version is
    /// one this Mac moved into the pending directory: the recorded item, in the pending
    /// directory, whose manifest hashes to the pointer's digest and says the session of the
    /// record. One rename, the move undone: nothing is written and nothing deleted. A pointer
    /// that names anything else, an item that is not the commit it names (the same version by
    /// another digest) or a folder that holds that version already leaves things as they are;
    /// one that cannot be read now has its download asked for and stays. Says what is still
    /// pending, and the version put back.
    func reclaim(_ input: URL, agent: AgentKind, recorded: PendingSession) throws -> (left: [PendingVersion], restored: Int?, refused: Int?) {
        let folder = try checked(input, under: layout.root)
        guard let head = try? decode(Pointer.self, reader.read(folder.appendingPathComponent("current.json"))), head.version > 0, head.retiredVersion == nil,
              let item = recorded.versions.first(where: { $0.version == head.version }) else { return (recorded.versions, nil, nil) }
        let aside = slot(try pending(agent).appendingPathComponent(folder.lastPathComponent, isDirectory: true), item.version)
        let home = version(folder, item.version)
        guard files.fileExists(atPath: aside.path), !files.fileExists(atPath: home.path) else { return (recorded.versions, nil, nil) }
        let index = aside.appendingPathComponent("manifest.json")
        guard let payload = try? reader.read(index) else { try? cloud.download(index); return (recorded.versions, nil, item.version) }
        // Whole or not at all: the version goes back only as the manifest says it is, every file
        // of it read and hashed.
        guard item.digest == head.digest, SHA256Hex.hash(data: payload) == head.digest, let manifest = try? decode(Manifest.self, payload),
              manifest.version == item.version, manifest.deviceID == device.id, manifest.source == agent, manifest.sessionID == recorded.sessionID,
              let held = try? contents(manifest, source: agent, version: item.version, sessionID: recorded.sessionID, in: aside),
              held.extra.isEmpty, held.lacking.isEmpty,
              manifest.files.keys.sorted().allSatisfy({ path in
                  (try? reader.read(aside.appendingPathComponent(path))).map { SHA256Hex.hash(data: $0) == manifest.files[path] } ?? false
              }) else {
            return (recorded.versions, nil, item.version)
        }
        try move(aside, to: home)
        return (recorded.versions.filter { $0.version != item.version }, item.version, nil)
    }

    /// Of what is recorded for a session, the items that are in the pending directory. An
    /// item the directory does not have was recorded by a pass that stopped before its move.
    func present(_ recorded: PendingSession) -> [PendingVersion] {
        guard let area = try? pending(recorded.agent).appendingPathComponent(recorded.folder, isDirectory: true) else { return [] }
        return recorded.versions.filter { Self.kind(slot(area, $0.version), S_IFDIR) }
    }

    /// What sits in this Mac's pending directory that the record `recorded` (as the pass
    /// leaves it) does not account for. A folder left empty by a deletion is taken away;
    /// anything else stays and is named, for the user to look at.
    func orphans(recorded: [PendingSession]) -> [String] {
        var out = [String]()
        guard let base = try? checked(layout.root.appendingPathComponent(".cleanup/" + device.id, isDirectory: true), under: layout.root),
              let agents = try? files.contentsOfDirectory(atPath: base.path) else { return out }
        for agent in agents {
            guard let folders = try? files.contentsOfDirectory(atPath: base.appendingPathComponent(agent).path) else { continue }
            for folder in folders {
                guard let area = try? checked(base.appendingPathComponent(agent + "/" + folder, isDirectory: true), under: layout.root),
                      let items = try? files.contentsOfDirectory(atPath: area.path) else { continue }
                let known = Set(recorded.filter { $0.agent.rawValue == agent && $0.folder == folder }.flatMap { $0.versions.map(\.version) })
                for name in items where !Self.finder(name) && !known.contains(Int(name) ?? 0) {
                    let path = area.appendingPathComponent(name)
                    guard Self.kind(path, S_IFDIR), emptyFolder(path) else {
                        out.append("「\(agent)/\(folder)/\(name)」不在移入时的记录里")
                        continue
                    }
                    clear(path)
                }
                if (try? files.contentsOfDirectory(atPath: area.path))?.allSatisfy(Self.finder) == true { clear(area) }
            }
        }
        return out
    }

    /// Whether the folder holds nothing but Finder's files, folders included.
    private func emptyFolder(_ url: URL) -> Bool {
        ((try? entries(url))?.keys.allSatisfy { $0.split(separator: "/").last.map(String.init).map(Self.finder) == true }) == true
    }

    /// Takes away a folder that holds nothing but Finder's files: each file by `unlink`, which
    /// refuses a folder, each folder by `rmdir`, which refuses anything else. Nothing is
    /// removed recursively.
    private func clear(_ url: URL) {
        for name in (try? files.contentsOfDirectory(atPath: url.path)) ?? [] {
            let child = url.appendingPathComponent(name)
            if Self.finder(name), Self.kind(child, S_IFREG) { _ = unlink(child.path) }
            else if Self.kind(child, S_IFDIR) { clear(child) }
        }
        _ = rmdir(url.path)
    }

    private enum Removal { case deleted(freed: Int), kept(freed: Int) }

    /// The name iCloud gives the placeholder of an evicted file, by the path the manifest
    /// lists the file under: `.name.icloud` beside where the file was.
    private static func shadow(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        return parts.dropLast().map { $0 + "/" }.joined() + "." + (parts.last ?? "") + ".icloud"
    }

    /// What the directory of a version holds against its manifest: the files it has that the
    /// manifest does not list, and those the manifest lists that are not there, neither as a
    /// file nor as iCloud's placeholder for one. nil when the manifest is not this session's own
    /// (this device, `source`, `sessionID`, the transcript and no file but its own optional
    /// ones) or the directory cannot be listed: nothing is taken on either.
    private func contents(_ manifest: Manifest, source: AgentKind, version: Int, sessionID: String, in dir: URL) throws -> (extra: [String], lacking: [String])? {
        let transcript = ["events/session.json", "conversation.md", "HANDOFF.md"]
        guard manifest.schema == 1, manifest.version == version, manifest.deviceID == device.id, manifest.source == source,
              manifest.sessionID == sessionID, transcript.allSatisfy({ manifest.files[$0] != nil }),
              manifest.files.keys.allSatisfy({ path in transcript.contains(path)
                  || (ArchiveReader.isOptional(path) && LoadedSession.isSafeRelativePath(path) && path.split(separator: "/").count == 2) })
        else { return nil }
        // Nothing in the directory but the manifest's files, iCloud's placeholder for a file
        // that is not there and Finder's. A placeholder beside its own file is not the file's
        // stand-in but one more thing the directory holds: the state of that file is not
        // known, and the item is not as its record has it.
        let allowed = manifest.files.keys.reduce(into: Set(["manifest.json"])) { $0.insert($1) }
        let found = try entries(dir)
        return (found.keys.filter { name in
            guard !name.hasSuffix("/"), !allowed.contains(name) else { return false }
            return !(name.hasSuffix(".icloud") && manifest.files.keys.contains { found[$0] == nil && Self.shadow($0) == name })
        }.sorted(),
        manifest.files.keys.filter { found[$0] == nil && found[Self.shadow($0)] == nil }.sorted())
    }

    /// Deletes one pending item while `kept` is the version the session keeps (nil once the
    /// session is retired) and `intact` says the folder is still the one this pass read. The
    /// item must be as its record has it: its manifest is the recorded one, the directory holds
    /// that manifest's files and nothing else (what a stopped pass deleted aside), its turns are
    /// in the version that is kept, and every file matches its hash before the first one goes. A
    /// file found otherwise, one that is still only in the cloud (it has no bytes here to free,
    /// and its download is asked for) or one that cannot be read keeps the item whole, with as
    /// much of it as is left; nothing is removed recursively.
    private func remove(_ item: PendingVersion, at dir: URL, source: AgentKind, sessionID: String, kept: LoadedSession?, intact: () -> Bool) -> Removal {
        var freed = 0
        // A file of the item that is still only in the cloud is asked for, and fails the item.
        func read(_ url: URL) throws -> Data {
            do { return try reader.read(url) }
            catch {
                if ArchiveReader.isEvicted(error) { try? cloud.download(url) }
                throw error
            }
        }
        do {
            let index = try checked(dir.appendingPathComponent("manifest.json"), under: dir)
            // The manifest is the last file to go: an item left without it was deleted, to its
            // folders, by a pass that stopped before it could take them away.
            guard files.fileExists(atPath: index.path) || files.fileExists(atPath: placeholder(index).path) else {
                guard try entries(dir).keys.allSatisfy({ $0.hasSuffix("/") }) else { throw StorageError.conflict }
                clear(dir)
                return Self.gone(dir) ? .deleted(freed: 0) : .kept(freed: 0)
            }
            let payload = try read(index)
            guard SHA256Hex.hash(data: payload) == item.digest else { throw StorageError.conflict }
            let manifest = try decode(Manifest.self, payload)
            guard let held = try contents(manifest, source: source, version: item.version, sessionID: sessionID, in: dir), held.extra.isEmpty else { throw StorageError.conflict }
            // Nothing of the item is left but its manifest: a pass stopped after the last of the
            // item's files went and before the manifest did. It goes now, and the folders with it.
            if held.lacking.count == manifest.files.count {
                guard unlink(index.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                clear(dir)
                return Self.gone(dir) ? .deleted(freed: payload.count) : .kept(freed: payload.count)
            }
            if let kept {
                let body = try read(dir.appendingPathComponent("events/session.json"))
                guard manifest.files["events/session.json"] == SHA256Hex.hash(data: body) else { throw StorageError.conflict }
                let session = try TranscriptVisibility.decodeSession(body)
                guard session.id == sessionID, session.source == manifest.source, session.originSessionID == manifest.originSessionID,
                      session.superseded(by: kept.session, since: cutoff, clearing: settings.copyCleanup) else { throw StorageError.conflict }
            }
            // Read and matched first, all of it, then unlinked: each file is the one just read,
            // and the session is still the one this pass read.
            var verified = [(url: URL, size: Int, stamp: String?)]()
            // Payloads first and the events last: should this be cut short, what is left of
            // the item is its transcript, and until the manifest goes it is still the version
            // it was.
            let order = manifest.files.keys.sorted { left, right in
                let (first, second) = (left.hasPrefix("events/"), right.hasPrefix("events/"))
                return first != second ? !first : left < right
            } + ["manifest.json"]
            for path in order {
                let url = try checked(dir.appendingPathComponent(path), under: dir)
                // Missing with no placeholder: removed by a pass that stopped inside this item.
                if !files.fileExists(atPath: url.path), !files.fileExists(atPath: placeholder(url).path) { continue }
                let data = try read(url)
                guard SHA256Hex.hash(data: data) == (path == "manifest.json" ? item.digest : manifest.files[path]) else { throw StorageError.unavailable }
                verified.append((url, data.count, stamp(url)))
            }
            guard intact() else { throw StorageError.conflict }
            for file in verified {
                guard stamp(file.url) == file.stamp else { throw StorageError.conflict }
                // `unlink` on a file that was read: it refuses a folder, so nothing goes that
                // was not matched.
                guard unlink(file.url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                freed += file.size
            }
            // Deleted is what is gone. An item whose directory is still there, whatever it holds
            // now, is kept and said so, with the bytes that did go.
            clear(dir)
            return Self.gone(dir) ? .deleted(freed: freed) : .kept(freed: freed)
        } catch {
            return .kept(freed: freed)
        }
    }

    /// Whether no folder sits at `url` any more.
    private static func gone(_ url: URL) -> Bool { !kind(url, S_IFDIR) }

    /// Whether the pointer, the manifest and every payload of the version the session keeps
    /// are confirmed uploaded. A library that is not in the cloud needs no evidence; one
    /// whose state cannot be told waits as one that is.
    private func uploaded(_ kept: LoadedSession?, pointer: URL) -> Bool {
        guard ((try? cloud.cloud(layout.root)) ?? nil) != false else { return true }
        let evidence = [pointer] + (kept.map { session in
            [session.directory.appendingPathComponent("manifest.json")]
                + (session.verifiedFiles ?? [:]).keys.sorted().map { session.directory.appendingPathComponent($0) }
        } ?? [])
        return evidence.allSatisfy { ((try? cloud.state($0))?.uploaded) == true }
    }

    /// One entry as it stands: kind, inode, size and change time. Nothing is followed.
    private func stamp(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return "\(info.st_mode & S_IFMT):\(info.st_ino):\(info.st_size):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }

    /// What the ledger's stamp of a session folder is taken from: the pointer file, and the
    /// names the folder holds at its root and under versions. A folder is spared another look
    /// only while both are as the pass left them, so an older version, or a file, that comes in
    /// late is seen. nil when either cannot be listed.
    func ledgerStamp(_ folder: URL) -> String? {
        guard let pointer = fileStamp(folder.appendingPathComponent("current.json")), let names = names(folder) else { return nil }
        return pointer + "/" + names.joined(separator: "/")
    }

    /// The names the session folder holds, at its root and under versions, Finder's left out.
    /// nil when either cannot be listed.
    private func names(_ folder: URL) -> [String]? {
        func list(_ dir: URL, _ prefix: String) throws -> [String] {
            try files.contentsOfDirectory(atPath: dir.path).filter { !Self.finder($0) }.map { prefix + $0 }
        }
        guard let root = try? list(folder, ""), let versions = try? list(folder.appendingPathComponent("versions"), "versions/") else { return nil }
        return (root + versions).sorted()
    }

    private static func kind(_ url: URL, _ mode: mode_t) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == mode
    }

    /// A folder as it stands: kind and inode. Its time is left out, as it moves whenever a
    /// neighbour comes or goes, Finder's file included.
    private func folderStamp(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return "\(info.st_mode & S_IFMT):\(info.st_ino)"
    }

    /// Every entry under `url`, by relative path (a folder's ends in `/`), as it stands.
    /// Finder's file is left out: Finder may come and go while the pass works. A folder that
    /// cannot be listed fails the whole listing: what cannot be seen is not known to be nothing.
    private func entries(_ url: URL) throws -> [String: String] {
        var out = [String: String]()
        func walk(_ dir: URL, _ prefix: String) throws {
            for name in try files.contentsOfDirectory(atPath: dir.path) where !Self.finder(name) {
                let child = dir.appendingPathComponent(name)
                if Self.kind(child, S_IFDIR) {
                    out[prefix + name + "/"] = folderStamp(child) ?? "gone"
                    try walk(child, prefix + name + "/")
                } else { out[prefix + name] = stamp(child) ?? "gone" }
            }
        }
        try walk(url, "")
        return out
    }

    /// The pointer file and the version the session keeps, as they stand: compared with what
    /// the pass verified before each time it takes from the folder. nil when any of it cannot
    /// be listed.
    private func shape(_ folder: URL, version: Int?) -> [String: String]? {
        var out = [String: String]()
        if let version {
            guard let inside = try? entries(self.version(folder, version)) else { return nil }
            out = inside
        }
        out["current.json"] = stamp(folder.appendingPathComponent("current.json")) ?? "gone"
        return out
    }

    /// The manifest of version `n` of the folder, and what it hashed to on disk.
    private func manifest(_ folder: URL, _ n: Int, digest: String? = nil) throws -> (Manifest, String) {
        let (dir, info) = try reader.manifest(folder, version: n, digest: digest)
        return (info, SHA256Hex.hash(data: try reader.read(dir.appendingPathComponent("manifest.json"))))
    }

    /// Whether every optional file of a version the reader loaded is here and verified: one
    /// the reader merely reports as evicted does not do.
    private func whole(_ loaded: LoadedSession) -> Bool {
        (loaded.verifiedFiles ?? [:]).keys.allSatisfy { !ArchiveReader.isOptional($0) || loaded.fileVerification($0) == .verified }
    }

    /// One rename, inside the library: the directory keeps its inode and its place in the
    /// cloud. It fails rather than fall back to a copy.
    private func move(_ from: URL, to: URL) throws {
        try files.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !files.fileExists(atPath: to.path) else { throw StorageError.conflict }
        guard rename(from.path, to.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
