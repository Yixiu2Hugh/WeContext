import ImporterKit
import Darwin
import Foundation

struct Manifest: Codable {
    var schema = 1
    let sessionID: String
    let originSessionID: String
    let deviceID: String
    let source: AgentKind
    let title: String
    let preview: String
    let project: String?
    let model: String?
    let lastMessageAt: Date?
    var version: Int
    let messageCount: Int
    var files: [String: String]
}

struct Pointer: Codable {
    let version: Int
    let digest: String
    let title: String
}

enum StorageError: String, LocalizedError {
    case libraryChanged = "资料库身份已变化、暂时无法核对或授权已撤销，已停止写入。请核对资料库后重新确认。"
    case unavailable = "尚未下载完整版本，或文件校验失败。请下载后重试。"
    case conflict = "本机上次写入的版本尚未完整到达，已保留原档案。"
    /// The folder the cursor names, or the one this source's key files it under, holds an
    /// archive whose source or client's session id is not this source's, or whose id in the
    /// importer's shape is another session's. Nothing proves it is the same session, so
    /// nothing of it is built on and nothing is written into it. Said apart from `conflict`,
    /// which is about a version this Mac itself could not finish reading: here the archive
    /// reads well, it is simply not vouched for as this session.
    case identity = "归档目录中已有记录与本次来源无法确认为同一会话，已保留原档案。"
    /// The folder the cursor would name, or the one an earlier release filed this very
    /// session under, holds this session (its body and identity read and vouch for it), but
    /// its current version is not whole: an attachment or a synced file is missing or does
    /// not match its manifest. The folder is where the session lives, so no second folder is
    /// opened beside it; nothing is written into it until it reads whole again, and the run
    /// records the retry. Said apart from `unavailable`, which is said of a folder that is
    /// simply not this Mac's to read yet.
    case incomplete = "归档目录中已有本会话的记录，但附件缺失或校验失败，已保留原档案；恢复后将续写该目录。"
    case unsafe = "资料库目录不安全或与来源重叠。请选择独立文件夹。"
    /// The session folder holds a version directory above its pointer that no write of this
    /// Mac can account for: an archive another Mac has not finished, or one whose pointer has
    /// not arrived yet. Nothing is built over it and nothing is written into the folder. The
    /// write is taken up again by the next archive once the pointer reaches that version.
    case ahead = "归档目录里有比当前指针新的版本目录（另一处尚未写完或尚未同步完成的归档），本次未写入，已保留原档案；其指针到达后下次归档时自动重试，长期未到达时可核对后把该目录移出归档目录。"
    var errorDescription: String? { rawValue }
}

/// Another pass of this Mac is writing to or cleaning the library right now, and did not let
/// go within a second. Nothing was written; the next archive takes the session again.
struct ArchiveBusy: Error {}

/// The library's write lock: the one file `.staging/retention.lock`, held with `flock` while a
/// version is moved into a session folder and while the cleanup moves archive content out of
/// one or deletes it. It holds on this Mac only; every Mac locks the copy of its own library.
/// Never modify the shared journal without successfully acquiring the lock.
final class CommitLock {
    private var fd: Int32

    /// nil when another holder did not let go within a second.
    static func take(_ url: URL, using access: LibraryAuthorization? = nil) throws -> CommitLock? {
        let writes = access ?? LibraryAuthorization(root: url.deletingLastPathComponent().deletingLastPathComponent())
        let fd = try writes.openLock(url)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var waited = 0
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                close(fd)
                throw error
            }
            guard waited < 1_000_000 else { close(fd); return nil }
            usleep(10_000)
            waited += 10_000
        }
        guard writes.valid else { close(fd); throw StorageError.libraryChanged }
        return CommitLock(fd: fd)
    }

    private init(fd: Int32) { self.fd = fd }

    func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}

/// A version a write of this Mac moved into its session folder but did not yet name with the
/// pointer. The record is written before the move, so a write cut in between is finished by the
/// next pass instead of being met as a version directory no pointer explains.
struct CommitRecord: Codable, Equatable {
    let agent: AgentKind
    let folder: String
    let version: Int
    /// What the manifest of that version hashed to when it was moved in.
    let digest: String
    /// The pointer as it was just before; nil when the folder had none that read.
    let base: Data?
}

/// Where the writer keeps its open commit records. Both are the writer's to call, in order.
struct ArchiveJournal {
    /// Before the version directory is moved into the session folder. A throw refuses the
    /// write: nothing is moved.
    var open: (CommitRecord) throws -> Void
    /// Once the pointer names the version.
    var close: (CommitRecord) throws -> Void
    static let none = ArchiveJournal(open: { _ in }, close: { _ in })
}

let files = FileManager.default

func checked(_ url: URL, under root: URL) throws -> URL {
    let base = root.standardizedFileURL
    let path = url.standardizedFileURL
    guard path.path.hasPrefix(base.path + "/"),
          path.resolvingSymlinksInPath().path == path.path,
          base.resolvingSymlinksInPath().path == base.path else { throw StorageError.unsafe }
    return path
}

func json<Value: Encodable>(_ value: Value) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .millisecondsSince1970
    return try encoder.encode(value)
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws -> Value {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .millisecondsSince1970
    return try decoder.decode(type, from: data)
}

struct ArchiveWriter {
    let layout: LibraryLayout
    let device: DeviceIdentity
    let home: URL
    let approvals: Set<String>

    init(layout: LibraryLayout, device: DeviceIdentity, home: URL, approvals: Set<String>) {
        // A reader's layout can predate first creation. Only a writer created
        // afterwards may bind it, and never over a previously observed stamp.
        self.layout = layout.writes.stamp == nil && LibraryLayout.stamp(root: layout.root) != nil
            ? LibraryLayout(root: layout.root) : layout
        self.device = device
        self.home = home
        self.approvals = approvals
    }

    func register() throws {
        let root = layout.root
        let protected = [".workbuddy", ".codex"].map { home.appendingPathComponent($0) } + ImporterKit.doubaoRoots(home: home)
        for source in protected {
            let path = source.resolvingSymlinksInPath().path
            if root.path == path || root.path.hasPrefix(path + "/") { throw StorageError.unsafe }
        }
        try layout.writes.registerRoot(root)
        let record = try checked(layout.deviceRecordFile(deviceID: device.id), under: root)
        try layout.writes.makeDirectory(record.deletingLastPathComponent())
        let old = try? decode(DeviceRecord.self, Data(contentsOf: record))
        if old?.name != device.name {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            let value = DeviceRecord(id: device.id, name: Redactor.redact(device.name).text, firstSeenAt: old?.firstSeenAt ?? Date(), lastWriteAt: Date(), appVersion: version)
            try layout.writes.write(json(value), to: record)
        }
    }

    private func materialize(_ item: AttachmentRef, prior: URL?, at destination: URL) throws -> AttachmentRef {
        var file = item
        file.sourcePath = nil
        file.embeddedData = nil
        file.archivedRelativePath = nil
        let limit = 50 * 1024 * 1024
        var bytes: Data?
        if let prior, let previous = item.archivedRelativePath {
            bytes = try Data(contentsOf: checked(prior.appendingPathComponent("attachments/" + previous), under: prior))
        } else {
            if item.needsConfirmation || Redactor.isSensitiveAttachmentName(item.name) {
                file.availability = .sensitivePending
                return file
            }
            bytes = item.embeddedData
            if let path = item.sourcePath, bytes == nil {
                let url = URL(fileURLWithPath: path).standardizedFileURL
                let permitted = [".workbuddy/blobs", ".workbuddy/clipboard-images", ".codex/attachments"].contains {
                    url.path.hasPrefix(home.appendingPathComponent($0).path + "/")
                }
                let userSelected = approvals.contains(SHA256Hex.hash(string: item.id + url.path))
                guard permitted || userSelected, path.hasPrefix("/"), !Redactor.isSensitivePath(path),
                      url.resolvingSymlinksInPath().path == url.path else {
                    file.availability = .sensitivePending
                    return file
                }
                guard let props = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      props.isRegularFile == true else { file.availability = .missing; return file }
                guard (props.fileSize ?? Int.max) <= limit else { file.availability = .tooLarge; return file }
                bytes = try? Data(contentsOf: url)
                if !permitted, let bytes, !approvals.contains(SHA256Hex.hash(data: bytes) + item.id) {
                    file.availability = .sensitivePending
                    return file
                }
            }
        }
        guard let data = bytes else {
            if file.availability == .archived || file.availability == .embedded { file.availability = .missing }
            return file
        }
        guard data.count <= limit else { file.availability = .tooLarge; return file }
        let ext: String
        if data.starts(with: [137,80,78,71,13,10,26,10]) { ext = "png" }
        else if data.starts(with: [255,216,255]) { ext = "jpg" }
        else if data.starts(with: Data("%PDF-".utf8)), approvals.contains(SHA256Hex.hash(data: data) + item.id) || prior != nil && item.archivedRelativePath != nil { ext = "pdf" }
        else if let text = String(data: data, encoding: .utf8), !text.contains("\0"),
                Redactor.redact(text).redactionCount == 0, !text.contains("BEGIN PRIVATE"),
                ["txt","md","csv"].contains((item.name as NSString).pathExtension.lowercased()) { ext = "txt" }
        else { file.availability = .sensitivePending; return file }
        let filename = SHA256Hex.hash(data: data) + "." + ext
        try layout.writes.write(data, to: destination.appendingPathComponent(filename))
        file.archivedRelativePath = filename
        file.availability = .archived
        return file
    }

    /// `holding` is the library's write lock, when the caller already holds it (the cleanup
    /// does); otherwise the write takes it for itself.
    func write(_ input: ArchivedSession, folder: URL, prior: LoadedSession?, readableChanges: Set<String> = [],
               holding: CommitLock? = nil, journal: ArchiveJournal? = nil) throws -> LoadedSession {
        try layout.writes.verify()
        let folder = try checked(folder, under: layout.root)
        let versions = try checked(folder.appendingPathComponent("versions"), under: layout.root)
        let pointer = try checked(folder.appendingPathComponent("current.json"), under: layout.root)
        let stage = try checked(layout.stagingDirectory.appendingPathComponent(device.id + "/" + UUID().uuidString), under: layout.root)
        var staged = true
        defer { if staged { try? layout.writes.discardStage(stage) } }
        let attachmentRoot = stage.appendingPathComponent("attachments")
        try layout.writes.makeDirectory(attachmentRoot)
        let fileRoot = stage.appendingPathComponent("files")
        try layout.writes.makeDirectory(fileRoot)
        // Retained files are copied only from the previous manifest.
        let reused = FileMaterializer(prior: prior, root: fileRoot, attachments: attachmentRoot, writes: layout.writes)
        var session = input
        for index in session.messages.indices {
            session.messages[index].attachments = try session.messages[index].attachments.map { item in
                // A copy already archived in the previous version is reused as is, whichever
                // folder it lives in and whether or not it is still classified. This is what
                // keeps a file readable after the user unchecks its box.
                if item.archivedRelativePath != nil { return try reused.settle(item) }
                guard item.category != nil else { return try materialize(item, prior: nil, at: attachmentRoot) }
                // Images stay on the legacy attachment path (it owns the allowed image folders
                // and embedded bytes); everything else is a synced file under files/. A copy
                // the cleanup cleared keeps that state, an image as much as any other file.
                guard item.kind == "image", item.syncStatus != "disabled" else { return try reused.settle(item) }
                var archived = try materialize(item, prior: nil, at: attachmentRoot)
                archived.syncStatus = archived.availability == .archived ? "synced"
                    : archived.availability == .tooLarge ? "tooLarge"
                    : archived.availability == .missing ? "missing" : "pending"
                return archived
            }
        }
        // Output artifacts: add/update changes only. Each referenced path is read at most once
        // per write and only when it was not already archived under the same content.
        var artifactCache = [String: String]()
        for index in session.fileChanges.indices {
            let change = session.fileChanges[index]
            guard ["add", "update"].contains(change.kind) else { continue }
            // Neither a retained status nor a same-path cache hit authorizes source access.
            guard readableChanges.contains(change.id) else {
                if let path = change.artifactPath {
                    try reused.copyVerified(path, into: fileRoot)
                }
                continue
            }
            let result = try reused.settleArtifact(change, cache: &artifactCache)
            session.fileChanges[index].artifactPath = result.path
            session.fileChanges[index].artifactStatus = result.status
        }
        if let prior, prior.session == session { return prior }
        let own = try holding == nil ? CommitLock.take(try checked(layout.stagingDirectory.appendingPathComponent("retention.lock"), under: layout.root), using: layout.writes) : nil
        guard holding != nil || own != nil else { throw ArchiveBusy() }
        defer { own?.release() }
        // Do not leave an empty session if a staged write is cancelled.
        // move creates the destination parents only after the journal opens.
        let existing: [Int]
        do { existing = try files.contentsOfDirectory(atPath: versions.path).compactMap(Int.init) }
        catch CocoaError.fileReadNoSuchFile { existing = [] }
        let latest = existing.max() ?? 0
        guard latest >= 0, latest < 99999999 else { throw StorageError.conflict }
        // A version directory above the pointer that no write of this Mac accounts for is
        // never built over: the next one would hide it, and the cleanup would read its
        // arrival as the pointer's. The open records were settled before this write.
        let head = try? decode(Pointer.self, ArchiveReader(layout: layout).read(pointer))
        if let floor = head?.retiredVersion ?? head?.version, existing.contains(where: { $0 > floor }) { throw StorageError.ahead }
        let version = max(latest, head?.retiredVersion ?? 0) + 1
        guard version <= 99999999 else { throw StorageError.conflict }
        // The version this write builds on is the one the pointer names now, as the caller read
        // it: its manifest on disk still hashes to the pointer's digest and still lists the files
        // the caller verified. A version the reader fell back to, and a version whose directory
        // or pointer another commit replaced since it was read, are not built on: what would be
        // written hides that commit. The ordinary archive and the cleanup's clean snapshot come
        // through here alike, under the lock, each decided on what is on disk at this moment.
        if let prior {
            let payload = try? ArchiveReader(layout: layout).read(prior.directory.appendingPathComponent("manifest.json"))
            let onDisk = payload.flatMap { try? decode(Manifest.self, $0) }
            guard !prior.fallback, head?.retiredVersion == nil, head?.version == prior.version, let payload, let expected = prior.verifiedFiles,
                  SHA256Hex.hash(data: payload) == head?.digest, onDisk?.version == prior.version, onDisk?.files == expected else {
                throw StorageError.conflict
            }
        }
        let target = versions.appendingPathComponent(String(format: "%08d", version))
        try SessionRenderer.write(session, to: stage, using: layout.writes)
        let events = stage.appendingPathComponent("events")
        try layout.writes.makeDirectory(events)
        try layout.writes.write(json(session), to: events.appendingPathComponent("session.json"))
        var hashes = [String:String]()
        let names = ["conversation.md", "HANDOFF.md", "events/session.json"]
            + (try files.contentsOfDirectory(atPath: attachmentRoot.path)).map { "attachments/" + $0 }
            + (try files.contentsOfDirectory(atPath: fileRoot.path)).map { "files/" + $0 }
        for name in names {
            hashes[name] = SHA256Hex.hash(data: try Data(contentsOf: stage.appendingPathComponent(name)))
        }
        let manifest = Manifest(sessionID: session.id, originSessionID: session.originSessionID, deviceID: device.id, source: session.source, title: session.title,
                                preview: String((session.messages.last?.text ?? "").prefix(120)), project: session.originProjectPath, model: session.model,
                                lastMessageAt: session.lastMessageAt, version: version, messageCount: session.messages.count, files: hashes)
        let payload = try json(manifest)
        try layout.writes.write(payload, to: stage.appendingPathComponent("manifest.json"))
        let digest = SHA256Hex.hash(data: payload)
        let record = CommitRecord(agent: session.source, folder: folder.lastPathComponent, version: version, digest: digest,
                                  base: try? Data(contentsOf: pointer))
        try layout.writes.verify()
        try journal?.open(record)
        try layout.writes.move(stage, to: target)
        staged = false
        try layout.writes.write(json(Pointer(version: version, digest: digest, title: session.title)), to: pointer)
        try journal?.close(record)
        return LoadedSession(session: session, directory: target, version: version, fallback: false, verifiedFiles: hashes)
    }

    /// Finishes the writes of this Mac an earlier pass did not get to commit, from the records
    /// it left: a version directory that is the one its record names, in a folder whose pointer
    /// is still what it was, gets the pointer that was due to it. A folder whose pointer already
    /// names that version by that digest was written to the end, and only what came after the
    /// write (the cursor following it) was cut short. Must be called under the lock. Says which
    /// records are left open, which is a record whose folder is not where this device files it,
    /// one whose version is on disk but cannot be read right now, and one whose pointer cannot
    /// be read and compared right now, and which writes it found committed, by their records.
    ///
    /// A record is dropped only for what the disk says: the version directory never came, or it
    /// holds another commit, or the pointer names another commit. A manifest that is still
    /// only in the cloud, or that cannot be read this moment, says nothing of the kind: the
    /// write is as unfinished as it was, so its record stays for the pass that can read it.
    /// Neither says a pointer that cannot be read and compared: one still only in the cloud,
    /// one that will not read this moment or does not read as a pointer, or one that is gone
    /// while the record began from one. It is neither taken for another commit's nor written
    /// over: the record stays for the pass that can read it.
    func settle(_ records: [CommitRecord]) -> (open: [CommitRecord], committed: [CommitRecord]) {
        var open = [CommitRecord](), committed = [CommitRecord]()
        let reader = ArchiveReader(layout: layout)
        for record in records {
            guard layout.writes.valid else { return (records, []) }
            guard let folder = try? checked(layout.sessionDirectory(deviceID: device.id, deviceName: "", agent: record.agent, folderName: record.folder), under: layout.root) else {
                open.append(record); continue
            }
            let directory = folder.appendingPathComponent(String(format: "versions/%08d", record.version), isDirectory: true)
            guard files.fileExists(atPath: directory.path) else {
                if !reader.confirmedMissing(directory) { open.append(record) }
                continue
            }
            let payload: Data
            do { payload = try reader.read(directory.appendingPathComponent("manifest.json")) }
            catch {
                if ArchiveReader.isEvicted(error) { try? files.startDownloadingUbiquitousItem(at: directory.appendingPathComponent("manifest.json")) }
                open.append(record); continue
            }
            if SHA256Hex.hash(data: payload) == record.digest, let manifest = try? decode(Manifest.self, payload), manifest.version == record.version {
                let pointer = folder.appendingPathComponent("current.json")
                // The pointer as it is now, read by the reader's rule: a file that is only in
                // the cloud does not read. That there is none at all, and no placeholder for
                // one, is what a record without a base was written beside, and the one state in
                // which "none" is what the base is compared with. A pointer that is there and
                // will not read says nothing yet, so the record stays and the pointer is asked
                // for, as the manifest above is.
                let now: Data?
                do { now = try reader.read(pointer) }
                catch {
                    if ArchiveReader.isEvicted(error) { try? files.startDownloadingUbiquitousItem(at: pointer) }
                    let placeholder = pointer.deletingLastPathComponent().appendingPathComponent("." + pointer.lastPathComponent + ".icloud")
                    guard !files.fileExists(atPath: pointer.path), !files.fileExists(atPath: placeholder.path) else {
                        open.append(record); continue
                    }
                    now = nil
                }
                let head = now.flatMap { try? decode(Pointer.self, $0) }
                if now == record.base {
                    // Only over the pointer the record began from, and the record closes only
                    // once the pointer is written: a write that fails leaves things as they were.
                    let due = try? json(Pointer(version: record.version, digest: record.digest, title: manifest.title))
                    if let due, (try? layout.writes.write(due, to: pointer)) != nil { committed.append(record) } else { open.append(record) }
                } else if head?.version == record.version, head?.digest == record.digest {
                    committed.append(record)
                } else if head == nil {
                    // Not read as a pointer, or gone while the record began from one: whether
                    // it is still the base's successor or another commit's is not known yet.
                    open.append(record)
                }
            }
        }
        return (open, committed)
    }

    /// Whether the pointer of `folder` names the commit `record` stands for, by version and
    /// digest. A pointer that names the same version by another digest, or another version, is
    /// another commit's, and nothing of this one may be taken as vouched for by it.
    func names(_ record: CommitRecord, in folder: URL) -> Bool {
        (try? decode(Pointer.self, ArchiveReader(layout: layout).read(folder.appendingPathComponent("current.json"))))
            .map { $0.version == record.version && $0.digest == record.digest } ?? false
    }
}

/// Copies opt-in input/output files into the version directory with the same guarantees as
/// attachments: content-addressed name, one copy per byte sequence, size ceiling, sensitive
/// and executable rejection, and reuse of bytes already archived in the previous version.
struct FileMaterializer {
    let prior: LoadedSession?
    let root: URL
    let attachments: URL
    let writes: LibraryAuthorization

    static let textExtensions: Set<String> = ["txt", "md", "csv", "json", "html", "js", "ts", "swift", "py", "css", "xml", "yml", "yaml", "log", "svg"]
    /// Packages and scripts are never offered as an openable artifact, whatever their bytes look like.
    static let blockedExtensions: Set<String> = [
        "app", "command", "sh", "tool", "zsh", "bash", "csh", "fish", "ksh", "bash_profile", "bashrc", "zshrc",
        "pyc", "pyo", "ps1", "psm1", "bat", "cmd", "vbs", "jar", "class", "dll", "dylib", "so",
        "bin", "exe", "msi", "pkg", "dmg", "iso", "run", "scpt", "applescript", "action", "workflow", "terminal",
        "crx", "xpi", "apk", "ipa", "deb", "rpm", "launchd", "plist", "inetloc", "webloc", "url", "shortcut",
    ]
    static let binaryExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "pdf", "zip", "xlsx", "docx", "pptx"]

    private static let limit = FileSyncOptions.limitBytes
    /// Every extension `storedExtension` can produce. Anything else in a manifest is not ours.
    static let openableExtensions: Set<String> = binaryExtensions.union(textExtensions)

    /// A categorized attachment. Reuses the prior copy when present; otherwise reads the
    /// referenced file once and writes it under files/.
    func settle(_ item: AttachmentRef) throws -> AttachmentRef {
        var file = item
        file.sourcePath = nil
        file.embeddedData = nil
        // Already archived in a previous version (either folder): reuse those bytes where they
        // are. Nothing is read from the user's project again.
        if let previous = item.archivedRelativePath {
            let full = previous.contains("/") ? previous : "attachments/" + previous
            try copyVerified(full, into: full.hasPrefix("attachments/") ? attachments : root)
            file.availability = .archived
            file.syncStatus = item.category == nil ? nil : "synced"
            return file
        }
        guard let path = item.sourcePath else {
            // A deliberately cleared classified copy keeps that state on later rescans.
            if file.category != nil, file.syncStatus == "disabled" {
                file.availability = .missing
                return file
            }
            // No readable reference: an item ImporterKit flagged unsafe is waiting for the user,
            // one whose source is gone is missing, one that was too large stays too large.
            if item.needsConfirmation || item.availability == .sensitivePending {
                file.availability = .sensitivePending; file.syncStatus = "pending"
            } else if item.availability == .tooLarge {
                file.availability = .tooLarge; file.syncStatus = "tooLarge"
            } else {
                file.availability = .missing; file.syncStatus = "missing"
            }
            return file
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let outcome = Self.read(url, name: item.name)
        switch outcome {
        case .tooLarge:
            file.availability = .tooLarge; file.syncStatus = "tooLarge"
        case .missing:
            file.availability = .missing; file.syncStatus = "missing"
        case .blocked:
            file.availability = .sensitivePending; file.syncStatus = "pending"
        case .bytes(let data):
            let ext = Self.storedExtension(for: data, suggested: item.name)
            guard !ext.isEmpty else { file.availability = .sensitivePending; file.syncStatus = "pending"; return file }
            let name = SHA256Hex.hash(data: data) + "." + ext
            try write(data, named: name, in: root)
            file.archivedRelativePath = "files/" + name
            file.availability = .archived
            file.syncStatus = "synced"
        }
        return file
    }

    // Check the exact buffer we write, even if the previous version passed loadOriginal.
    func copyVerified(_ path: String, into directory: URL) throws {
        let name = (path as NSString).lastPathComponent
        guard let prior, path == directory.lastPathComponent + "/" + name,
              let expected = prior.verifiedFiles?[path] else { throw StorageError.conflict }
        let url = try checked(prior.directory.appendingPathComponent(path), under: prior.directory)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= Self.limit,
              let bytes = try? Data(contentsOf: url), SHA256Hex.hash(data: bytes) == expected else {
            throw StorageError.conflict
        }
        try write(bytes, named: name, in: directory)
    }

    struct ArtifactResult { let path: String?; let status: String }

    /// An add/update file change. Only the path the event names is read; the inline diff or
    /// content is never turned into a file.
    func settleArtifact(_ change: FileChange, cache: inout [String: String]) throws -> ArtifactResult {
        // Only an absolute path the event itself named is ever read. A relative path is never
        // joined onto the project directory or the session cwd: the archive cannot prove which
        // folder the tool meant, so the change waits instead of copying a guess.
        guard change.path.hasPrefix("/"), !change.path.contains("\0") else { return ArtifactResult(path: nil, status: "pending") }
        let url = URL(fileURLWithPath: change.path).standardizedFileURL
        guard url.pathComponents.contains("..") == false else { return ArtifactResult(path: nil, status: "pending") }
        if let cached = cache[url.path] {
            return ArtifactResult(path: cached.isEmpty ? nil : cached, status: cached.isEmpty ? "missing" : "synced")
        }
        switch Self.read(url, name: (change.path as NSString).lastPathComponent) {
        case .tooLarge: return ArtifactResult(path: nil, status: "tooLarge")
        case .missing:
            cache[url.path] = ""
            return ArtifactResult(path: nil, status: "missing")
        case .blocked: return ArtifactResult(path: nil, status: "pending")
        case .bytes(let data):
            let ext = Self.storedExtension(for: data, suggested: (change.path as NSString).lastPathComponent)
            guard !ext.isEmpty else { return ArtifactResult(path: nil, status: "pending") }
            let name = SHA256Hex.hash(data: data) + "." + ext
            try write(data, named: name, in: root)
            cache[url.path] = "files/" + name
            return ArtifactResult(path: "files/" + name, status: "synced")
        }
    }

    private func write(_ data: Data, named name: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(name)
        if files.fileExists(atPath: url.path) { return }
        try writes.write(data, to: url)
    }

    enum Outcome { case bytes(Data), missing, tooLarge, blocked }

    /// Reads one explicitly referenced file. Rejects anything that is not a plain readable
    /// regular file, anything behind a symlink, sensitive paths, oversized files and
    /// executable packages or scripts.
    static func read(_ url: URL, name: String) -> Outcome {
        let path = url.path
        guard path.hasPrefix("/"), !path.contains("\0") else { return .blocked }
        let ext = (name as NSString).pathExtension.lowercased()
        if blockedExtensions.contains(ext) { return .blocked }
        // Anything inside an application bundle or another package is not a document.
        let components = url.pathComponents
        if components.contains(where: { $0.hasSuffix(".app") || $0.hasSuffix(".tool") || $0.hasSuffix(".bundle") || $0.hasSuffix(".framework") }) {
            return .blocked
        }
        if Redactor.isSensitivePath(path) || Redactor.isSensitiveAttachmentName(name) { return .blocked }
        guard url.resolvingSymlinksInPath().path == url.path else { return .blocked }
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        guard info.st_mode & S_IFMT == S_IFREG else { return .blocked }
        // A file carrying an executable bit is a program, not a document to open.
        guard info.st_mode & 0o111 == 0 else { return .blocked }
        guard Int(info.st_size) <= limit else { return .tooLarge }
        guard let data = try? Data(contentsOf: url) else { return .missing }
        guard data.count <= limit else { return .tooLarge }
        // Never keep a file that still carries a credential after the content checks.
        if let text = String(data: data, encoding: .utf8), !text.contains("\0"),
           Redactor.redact(text).redactionCount > 0 || text.contains("BEGIN PRIVATE") { return .blocked }
        return .bytes(data)
    }

    /// Chooses the stored extension from the bytes first and the suggested name second, so a
    /// script cannot be laundered by renaming it, and a text file keeps its real type.
    static func storedExtension(for data: Data, suggested: String) -> String {
        if data.starts(with: [137,80,78,71,13,10,26,10]) { return "png" }
        if data.starts(with: [255,216,255]) { return "jpg" }
        if data.starts(with: Data("%PDF-".utf8)) { return "pdf" }
        if data.starts(with: [71,73,70,56]) { return "gif" }
        if data.starts(with: [255,216]) { return "jpg" }
        if data.starts(with: [66,77]) { return "bmp" }
        let suggestedExt = (suggested as NSString).pathExtension.lowercased()
        if binaryExtensions.contains(suggestedExt), isBinary(data) { return suggestedExt }
        // Anything else is stored as text only when it really is text; otherwise it is a
        // document we keep with its own extension so the reader can offer Quick Look.
        if let text = String(data: data, encoding: .utf8), !text.contains("\0") {
            return textExtensions.contains(suggestedExt) ? suggestedExt : "txt"
        }
        return binaryExtensions.contains(suggestedExt) ? suggestedExt : ""
    }

    private static func isBinary(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let sample = data.prefix(4096)
        return sample.contains(0) || sample.filter { $0 < 9 || ($0 > 13 && $0 < 32) }.count > sample.count / 10
    }
}
