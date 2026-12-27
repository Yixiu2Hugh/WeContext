import Foundation
import ImporterKit

public struct SessionSummary: Identifiable, Hashable, Codable, Sendable {
    public var id: String { folder.path }
    public let folder: URL
    public let deviceID: String
    public let deviceName: String
    public let agent: AgentKind
    public let title: String
    public let preview: String
    public let lastMessageAt: Date?
    public let version: Int
    public let project: String?
    public let status: String
    public internal(set) var cacheRevision: String?
}

/// What the reader knows about one optional archive file (attachments/ or files/).
///   - unverified: not checked yet in this snapshot; never offered as a link
///   - verified:   bytes match the manifest hash
///   - evicted:    not on this Mac (resource key or ".name.icloud" placeholder); download, then retry
///   - failed:     everything else. Hash mismatch, symlink, unsafe path, permission error,
///                 a file that is gone with no placeholder, a non-regular file.
public enum FileVerificationState: String, Sendable, Codable, Hashable {
    case unverified, verified, evicted, failed
}

/// Outcome of checking one file on disk right now. `state` is never `unverified`.
public struct FileVerification: Sendable, Hashable {
    public let path: String
    public let state: FileVerificationState
    public init(path: String, state: FileVerificationState) {
        self.path = path
        self.state = state
    }
}

public struct LoadedSession {
    public let session: ArchivedSession
    public let directory: URL
    public let version: Int
    public let fallback: Bool
    /// Hashes from the manifest that was verified for this version. nil when the session
    /// came from the local cache; the manifest is then re-read on demand before a file
    /// can be verified. Used to validate `verified` entries on the next re-check.
    let verifiedFiles: [String: String]?
    /// Verification results for optional files, filled in by SessionFileVerifier or by a
    /// click-time re-check. A value is immutable once published; an update produces a new
    /// LoadedSession. Only paths with state .verified are ever returned as URLs.
    private let fileStates: [String: FileVerificationState]
    public var handoffURL: URL { directory.appendingPathComponent("HANDOFF.md") }
    public init(session: ArchivedSession, directory: URL, version: Int, fallback: Bool, verifiedFiles: [String: String]? = nil,
                fileStates: [String: FileVerificationState] = [:]) {
        self.session = session
        self.directory = directory
        self.version = version
        self.fallback = fallback
        self.verifiedFiles = verifiedFiles
        self.fileStates = fileStates
    }

    /// A copy that carries the verification result for one file. The receiver is unchanged.
    public func applying(_ result: FileVerification) -> LoadedSession {
        LoadedSession(session: session, directory: directory, version: version, fallback: fallback,
                      verifiedFiles: verifiedFiles, fileStates: fileStates.merging([result.path: result.state]) { _, new in new })
    }

    /// Same version folder, version, fallback flag, manifest hashes and per-file results as
    /// `other`. What a view needs to tell a snapshot that changed (a file checked since, a
    /// downloaded copy, a fallback) from the one it showed before, without reading the
    /// session itself, which the caller compares on its own.
    public func sameVerification(as other: LoadedSession) -> Bool {
        directory == other.directory && version == other.version && fallback == other.fallback
            && verifiedFiles == other.verifiedFiles && fileStates == other.fileStates
    }

    /// Current verification state of an archived file. O(1): reads a snapshot, never the disk.
    public func fileVerification(_ path: String) -> FileVerificationState {
        fileStates[Self.normalize(path)] ?? .unverified
    }
    var fileVerificationStates: [String: FileVerificationState] { fileStates }

    public func attachmentURL(_ item: AttachmentRef) -> URL? {
        // Legacy attachments are stored under attachments/ and referenced by bare name.
        guard let path = item.archivedRelativePath else { return nil }
        return verifiedFile(path)?.url
    }

    /// Resolves an archived file for display. O(1): returns a URL only when this snapshot
    /// already verified the file against the manifest. nil for unverified, evicted and
    /// failed alike, so a link is never offered before the bytes have been checked.
    /// Nothing here executes the file.
    public func fileURL(_ path: String) -> URL? { verifiedFile(path)?.url }

    /// Library-relative path of an archived file, for "synced" wording. Same guarantees as
    /// `fileURL(_:)`; nil when the file is not verified.
    public func filePath(_ path: String) -> String? { verifiedFile(path)?.relativePath }

    /// A bare name is a legacy attachment under attachments/; a path with a folder is used as is.
    static func normalize(_ path: String) -> String {
        path.contains("/") ? path : "attachments/" + path
    }

    public func artifactURL(_ change: FileChange) -> URL? { change.artifactPath.flatMap { verifiedFile($0)?.url } }
    public func artifactPath(_ change: FileChange) -> String? { change.artifactPath.flatMap { verifiedFile($0)?.relativePath } }

    /// One list shared with the writer and the cloud check, so a link is only ever offered
    /// for a file type the archive itself produced.
    private static let allowedExtensions = FileMaterializer.openableExtensions

    /// Checks the path shape only, without touching the disk. The same gate is applied before
    /// any hash is computed, so a path that can never be linked is never read either.
    private static func linkablePath(_ raw: String?) -> String? {
        guard let raw, Self.isSafeRelativePath(raw) else { return nil }
        let path = normalize(raw)
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let name = parts.last ?? ""
        guard !name.isEmpty, !name.hasPrefix("."), Self.allowedExtensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
        // Legacy attachments always live directly under attachments/; so do synced files under files/.
        guard parts.count == 2, ["attachments", "files"].contains(parts[0]) else { return nil }
        return path
    }

    private func verifiedFile(_ raw: String?) -> (url: URL, relativePath: String)? {
        guard let path = Self.linkablePath(raw), fileStates[path] == .verified else { return nil }
        return (directory.appendingPathComponent(path), Self.libraryRelative(directory: directory, file: path))
    }

    /// Every optional file this session may offer, in a stable order (attachments first).
    /// Only paths that could ever be linked are listed; the rest are refused without a read.
    public var verifiableFiles: [String] {
        var paths = Set<String>()
        for item in session.messages.flatMap(\.attachments) {
            if let path = Self.linkablePath(item.archivedRelativePath) { paths.insert(path) }
        }
        for change in session.fileChanges {
            if let path = Self.linkablePath(change.artifactPath) { paths.insert(path) }
        }
        return paths.sorted { lhs, rhs in
            let left = lhs.hasPrefix("attachments/"), right = rhs.hasPrefix("attachments/")
            return left != right ? left : lhs < rhs
        }
    }

    /// Reads the file right now and compares it with the manifest. Synchronous and complete:
    /// use for a click, or from SessionFileVerifier in the background. A missing manifest
    /// hash is `failed`, not a pass.
    ///
    /// Read-only: nothing here writes, renames or deletes an archive file, and nothing here
    /// executes one; the file is only read and hashed. The result describes the disk at this
    /// moment and is not kept, so a `failed` or `evicted` can be retried by calling again.
    public func reverifyFile(_ path: String) -> FileVerificationState {
        reverifyFile(path, hashes: nil)
    }

    /// `hashes` is this version's manifest, already loaded and version-checked by the request
    /// that checks several files of one session, so the manifest is read once for that request
    /// and not once per file. nil reads it here, which is what a click does: the re-check must
    /// see the disk as it is now and never a list kept from an earlier request. The hashes are
    /// only what the file is compared with; the file itself is still read and hashed right now.
    ///
    /// Whatever supplies the hashes, the manifest on disk decides: a request passes hashes it
    /// read from the manifest a moment ago, which are used only if the manifest is still this
    /// snapshot's own; a click with none reads it here. Either way the path must still be
    /// listed with that hash, and a hash the snapshot itself was loaded with must agree with
    /// it. A manifest that is not the snapshot's own, or that no longer lists the path, refuses
    /// the file; the batch verifier applies the same rule to every file of a request.
    func reverifyFile(_ path: String, hashes: [String: String]?) -> FileVerificationState {
        guard let path = Self.linkablePath(path) else { return .failed }
        let url = directory.appendingPathComponent(path)
        // The manifest on disk, right now, is the only thing that says which file is expected.
        // A snapshot loaded in full carries the hashes it was loaded with; they authorise
        // nothing on their own: the manifest is read again and must still list this path with
        // the same hash. A file struck from the manifest (with the pointer's digest updated to
        // match, as a later version of the archive would do) is no longer offered, however
        // well its bytes match the hash the snapshot remembers.
        // `hashes`, when a request passes some, is the manifest that request read and checked
        // to be the snapshot's own a moment ago, so the manifest is read once for that request
        // and not once more per file; the path must still be listed there, and a hash the
        // snapshot itself was loaded with must agree with it. A click passes none and reads
        // the manifest here.
        let expected: String?
        if let hashes {
            expected = hashes[path]
        } else {
            expected = manifestHashes()?[path]
        }
        guard let expected else { return .failed }
        if let carried = verifiedFiles?[path], carried != expected { return .failed }
        guard let local = try? checked(url, under: directory) else { return .failed }
        do {
            let bytes = try ArchiveReader.readForVerification(local)
            return SHA256Hex.hash(data: bytes) == expected ? .verified : .failed
        } catch ArchiveReader.NotDownloaded.evicted {
            return .evicted
        } catch {
            return .failed
        }
    }

    /// "<device folder>/<Agent>/<session folder>/versions/00000012/files/<name>"
    static func libraryRelative(directory: URL, file: String) -> String {
        let parts = directory.path.split(separator: "/").map(String.init)
        let tail = Array(parts.suffix(5))
        return (tail + [file]).joined(separator: "/")
    }

    /// Cache-backed sessions carry no manifest of their own. This reads it on demand, and is
    /// nil unless the manifest on disk is this snapshot's own: same version, and the same
    /// session, source and device as the body, filed under the device and source folders the
    /// manifest names. A manifest that belongs to another session, another device or another
    /// folder is refused whole, however well its version and file hashes line up, so none of
    /// its files is offered as a link. Nothing is kept: each call sees the disk as it is now.
    func manifestHashes() -> [String: String]? {
        pointerCheckedManifest()?.files
    }

    /// The manifest of this snapshot's version directory, when it is this snapshot's own:
    /// the manifest and the bytes it was decoded from, so the caller can hash them without
    /// reading the file again.
    ///
    /// Two judgements decide, and both must hold:
    /// - the disk's own (`ArchiveOwnership.readable`, the same the cleanup and the retention
    ///   pass make): the folder is one this app files sessions under, by a name a release gave
    ///   (the current `S-<32 lower hex>`, or the older `S<sequence>-<24 upper hex>`; never a
    ///   word, a look-alike prefix or upper-case digits), filed under the device and source
    ///   folders it names, and the body beside the manifest is the session the manifest says it
    ///   is, down to the client's session id. For the current naming the folder is where this
    ///   very session's key files it, unless the redactor changed the client's id before the
    ///   archive was written (then the chain alone vouches, as for a legacy name);
    /// - the caller's (`ArchiveOwnership.matches`): the manifest names this snapshot's version,
    ///   session id, source, device and client's session id, and sits in this snapshot's own
    ///   version folder. A snapshot taken before the folder was replaced whole by another
    ///   session of the same device, source and version, or before the manifest's version was
    ///   edited while the version folder and the pointer were left alone, is not this
    ///   manifest's caller.
    ///
    /// A copy of the archive under another name, a manifest whose origin was edited while the
    /// body names another session, a manifest from another session however well its version
    /// and file hashes line up, is refused whole, so none of its files is offered as a link.
    /// The batch verifier and a click both come here, so neither offers what the other refuses.
    func ownedManifest() -> (manifest: Manifest, payload: Data)? {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let sessionFolder = directory.deletingLastPathComponent().deletingLastPathComponent()
        guard let safe = try? checked(manifestURL, under: directory), let payload = ArchiveReader.readIfPresent(safe),
              let manifest = try? decode(Manifest.self, payload),
              directory.lastPathComponent == String(format: "%08d", version),
              manifest.version == version,
              ArchiveOwnership.readable(folder: sessionFolder, directory: directory, manifest: manifest) != nil,
              ArchiveOwnership.matches(self, manifest: manifest)
        else { return nil }
        return (manifest, payload)
    }

    /// `ownedManifest()`, and the pointer of the session folder agrees: the version is the
    /// one the pointer names and the manifest's bytes hash to the pointer's digest, or it is
    /// an earlier version the pointer still counts (one below the current, none retired).
    /// A manifest replaced with another content under the same identity and version does not
    /// hash to the digest, so none of its hashes is used.
    func pointerCheckedManifest() -> Manifest? {
        guard let (manifest, payload) = ownedManifest() else { return nil }
        let sessionFolder = directory.deletingLastPathComponent().deletingLastPathComponent()
        let agentFolder = sessionFolder.deletingLastPathComponent()
        let deviceFolder = agentFolder.deletingLastPathComponent()
        let libraryRoot = deviceFolder.deletingLastPathComponent()
        guard let pointerURL = try? checked(sessionFolder.appendingPathComponent("current.json"), under: libraryRoot),
              let pointerData = ArchiveReader.readIfPresent(pointerURL),
              let pointer = try? decode(Pointer.self, pointerData), pointer.retiredVersion == nil else { return nil }
        if pointer.version == version {
            guard SHA256Hex.hash(data: payload) == pointer.digest else { return nil }
            return manifest
        }
        // An earlier version: the pointer's digest does not cover it. What vouches for it is
        // that the archive filed it before the current one and nothing retired it.
        guard version > 0, version < pointer.version else { return nil }
        return manifest
    }

    private func onDemandHash(_ path: String) -> String? { manifestHashes()?[path] }

    static func isSafeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0")
            && !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }
}

public struct ArchiveReader {
    public let layout: LibraryLayout
    public init(layout: LibraryLayout) { self.layout = layout }

    /// Thrown only for a file that is evicted from this Mac. Any other read failure keeps its
    /// own error so it is never mistaken for "not downloaded".
    public enum NotDownloaded: Error { case evicted }

    func read(_ url: URL) throws -> Data {
        let local = try checked(url, under: layout.root)
        return try Self.readChecked(local)
    }

    /// The eviction rule, for a URL already confirmed to sit inside its root. Shared by the
    /// load path and the background file check so both agree on what "not on this Mac" means.
    static func readChecked(_ local: URL) throws -> Data {
        // iCloud reports an evicted file either through the resource key or, on a volume that
        // does not expose it, by leaving a ".name.icloud" placeholder and no file. Both mean
        // "not on this Mac yet"; a file that is simply gone with no placeholder is not evicted
        // and keeps its own read error.
        if files.fileExists(atPath: local.path) == false {
            let placeholder = local.deletingLastPathComponent().appendingPathComponent("." + local.lastPathComponent + ".icloud")
            if files.fileExists(atPath: placeholder.path) { throw NotDownloaded.evicted }
        } else if let status = try? local.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
                  status == .notDownloaded {
            throw NotDownloaded.evicted
        }
        return try Data(contentsOf: local)
    }

    /// True only for the evicted case above.
    public static func isEvicted(_ error: Error) -> Bool {
        if let error = error as? NotDownloaded, case .evicted = error { return true }
        return false
    }

    /// Reads one already-checked file for hashing. Throws `NotDownloaded.evicted` for a real
    /// eviction and the underlying error for everything else, so a caller can tell them apart.
    public static func readForVerification(_ local: URL) throws -> Data { try readChecked(local) }

    /// Reads a small metadata file. A file that is evicted (or otherwise unreadable) is nil:
    /// used for the on-demand manifest only, never for content the reader must trust.
    static func readIfPresent(_ local: URL) -> Data? { try? readChecked(local) }

    func children(_ root: URL) -> [URL] {
        guard (try? checked(root, under: layout.root)) != nil else { return [] }
        return (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    }

    public func devices() -> [DeviceRecord] {
        children(layout.devicesDirectory).compactMap { url -> DeviceRecord? in
            guard let device = try? decode(DeviceRecord.self, read(url)), url.lastPathComponent == device.id + ".json" else { return nil }
            return device
        }.sorted { $0.name < $1.name }
    }

    private func deviceListComplete(_ records: [DeviceRecord]) -> Bool {
        guard let names = try? files.contentsOfDirectory(atPath: checked(layout.devicesDirectory, under: layout.root).path)
        else { return false }
        let expected = Set(records.map { $0.id + ".json" })
        return Set(names.filter { $0.hasSuffix(".json") || $0.hasSuffix(".json.icloud") }) == expected
    }

    /// A new, empty library may not have a devices folder yet. This exception
    /// is for the source picker only, never for cache deletion decisions.
    public func deviceListing() -> (records: [DeviceRecord], complete: Bool) {
        let records = devices()
        let complete = deviceListComplete(records) || (records.isEmpty && confirmedMissing(layout.devicesDirectory))
        return (records, complete)
    }

    func manifest(_ folder: URL, version: Int, digest: String?) throws -> (URL, Manifest) {
        let directory = folder.appendingPathComponent(String(format: "versions/%08d", version))
        let data = try read(directory.appendingPathComponent("manifest.json"))
        if let digest, SHA256Hex.hash(data: data) != digest { throw StorageError.unavailable }
        let manifest = try decode(Manifest.self, data)
        let expected = layout.agentDirectory(deviceID: manifest.deviceID, deviceName: "", agent: manifest.source)
        guard manifest.schema == 1, manifest.version == version, folder.deletingLastPathComponent().standardizedFileURL.path == expected.standardizedFileURL.path else { throw StorageError.unavailable }
        return (directory, manifest)
    }

    struct Candidate {
        let folder: URL
        let device: DeviceRecord
        let agent: AgentKind
        let modified: Date
    }

    // fileExists also returns false for access failures. Only a complete
    // listing of a local parent without a logical entry can prove absence.
    func confirmedMissing(_ url: URL, enumerated: Bool = false) -> Bool {
        guard let safe = try? checked(url, under: layout.root) else { return false }
        let parent = safe.deletingLastPathComponent(), name = safe.lastPathComponent
        var info = stat()
        guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              lstat(safe.path, &info) != 0, errno == ENOENT,
              lstat(parent.appendingPathComponent("." + name + ".icloud").path, &info) != 0, errno == ENOENT else { return false }
        if enumerated { return true }
        guard let entries = try? files.contentsOfDirectory(atPath: parent.path) else { return false }
        return !entries.contains(name) && !entries.contains("." + name + ".icloud")
    }

    func candidates() -> [Candidate] { inventory().rows }

    func inventory() -> (rows: [Candidate], parents: Set<String>, complete: Bool) {
        var parents = Set<String>()
        var list = [Candidate]()
        let records = devices()
        var complete = deviceListComplete(records)
        for device in records {
            for agent in AgentKind.allCases {
                let parent = layout.agentDirectory(deviceID: device.id, deviceName: device.name, agent: agent)
                guard (try? checked(parent, under: layout.root)) != nil else { complete = false; continue }
                let folders: [URL]
                do { folders = try files.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey]) }
                catch CocoaError.fileReadNoSuchFile {
                    if files.fileExists(atPath: parent.deletingLastPathComponent().appendingPathComponent("." + agent.rawValue + ".icloud").path) { complete = false }
                    continue
                } catch { complete = false; continue }
                parents.insert(parent.standardizedFileURL.path)
                for folder in folders where folder.lastPathComponent.hasPrefix("S") {
                    let date = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    list.append(Candidate(folder: folder, device: device, agent: agent, modified: date ?? .distantPast))
                }
            }
        }
        return (list.sorted { $0.modified > $1.modified }, parents, complete)
    }

    func summary(_ item: Candidate) -> SessionSummary {
        let folder = item.folder
        let pointer = try? decode(Pointer.self, read(folder.appendingPathComponent("current.json")))
        let current = pointer.flatMap { try? manifest(folder, version: $0.version, digest: $0.digest) }
        let info = current?.1
        var status = "等待下载"
        if let (directory, manifest) = current {
            status = "本地可读"
            for name in manifest.files.keys {
                guard let item = try? checked(directory.appendingPathComponent(name), under: directory),
                      let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isUbiquitousItemKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingStatusKey]),
                      values.isRegularFile == true, values.ubiquitousItemDownloadingStatus != .notDownloaded else { status = "待同步"; break }
                if values.isUbiquitousItem == true && status != "待上传" { status = values.ubiquitousItemIsUploaded == true ? "已上传" : "待上传" }
            }
        }
        return SessionSummary(folder: folder, deviceID: item.device.id, deviceName: item.device.name, agent: item.agent,
                              title: TranscriptVisibility.title(info?.title ?? pointer?.title ?? "待下载会话"),
                              preview: TranscriptVisibility.preview(info?.preview ?? "仅搜索到标题"),
                              lastMessageAt: info?.lastMessageAt, version: pointer?.version ?? 0, project: info?.project, status: status)
    }

    public func summaries() -> [SessionSummary] {
        candidates().filter { retiredVersion($0.folder) == nil }.map { item in autoreleasepool { summary(item) } }
            .sorted { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) }
    }

    public func download(_ folder: URL) {
        guard let safe = try? checked(folder, under: layout.root) else { return }
        try? files.startDownloadingUbiquitousItem(at: safe)
        try? files.startDownloadingUbiquitousItem(at: safe.appendingPathComponent("current.json"))
        guard let pointer = try? decode(Pointer.self, read(safe.appendingPathComponent("current.json"))) else { return }
        let directory = safe.appendingPathComponent(String(format: "versions/%08d", pointer.version))
        try? files.startDownloadingUbiquitousItem(at: directory.appendingPathComponent("manifest.json"))
        guard let (_, info) = try? manifest(safe, version: pointer.version, digest: pointer.digest) else { return }
        for name in info.files.keys.sorted() {
            if let url = try? checked(directory.appendingPathComponent(name), under: directory) { try? files.startDownloadingUbiquitousItem(at: url) }
        }
    }

    /// Loads a session and verifies every manifest entry, optional files included. This is the
    /// default and the behaviour every existing caller keeps: a snapshot returned here offers
    /// a link only for a file whose bytes were just checked, so a large attachment costs its
    /// hash on load.
    public func load(sessionFolder folder: URL) throws -> LoadedSession {
        let original = try loadSession(sessionFolder: folder, mode: .full)
        return LoadedSession(session: TranscriptVisibility.filtered(original.session), directory: original.directory,
                             version: original.version, fallback: original.fallback, verifiedFiles: original.verifiedFiles,
                             fileStates: original.fileVerificationStates)
    }

    /// Loads a session for reading: the transcript files are verified in full and the body is
    /// usable at once, while the optional files (attachments/, files/) are not read yet. Each
    /// one starts `unverified` and `fileURL(_:)` returns nil for it until a
    /// `SessionFileVerifier` has checked it in the background or the user clicked it. This is
    /// the opt-in fast path; `load(sessionFolder:)` stays the complete default.
    public func loadTranscriptFirst(sessionFolder folder: URL) throws -> LoadedSession {
        let original = try loadSession(sessionFolder: folder, mode: .transcriptFirst)
        return LoadedSession(session: TranscriptVisibility.filtered(original.session), directory: original.directory,
                             version: original.version, fallback: original.fallback, verifiedFiles: original.verifiedFiles,
                             fileStates: original.fileVerificationStates)
    }

    /// How much of an archive is checked while loading it.
    enum LoadMode {
        /// The transcript files are verified in full. Optional files (attachments/, files/) are
        /// not read at all: each one starts `unverified` and is checked later by
        /// SessionFileVerifier or a click. Nothing unverified is ever offered as a link.
        case transcriptFirst
        /// Every manifest entry is read and hashed, including optional files. Used where the
        /// caller will reuse archived bytes (the importer building on a prior version) or has
        /// to decide whether an archive is intact (library repair). A tampered optional file
        /// fails the version here, exactly as it always did.
        case full
    }

    /// Full verification. Kept for the importer and library repair, which must not build on
    /// a version whose stored bytes no longer match its manifest.
    func loadOriginal(sessionFolder folder: URL) throws -> LoadedSession {
        try loadSession(sessionFolder: folder, mode: .full)
    }

    func loadSession(sessionFolder folder: URL, mode: LoadMode) throws -> LoadedSession {
        // Only a folder a release of this app named is an archive at all. A word, a look-alike
        // prefix or upper-case digits is not a session folder, whatever it holds; a copy of an
        // archive under such a name is not loaded here, so no entry (this one, the transcript-
        // first one, the cache's or a click) can offer its files from it. What the folder holds
        // is then judged by `ArchiveOwnership.readable` below, once the body is decoded: the
        // pointer, the manifest and the body must agree down to the client's session id, and in
        // the current naming the folder must be where the session's own key files it, unless
        // the redactor changed that id before the archive was written (then the chain alone
        // vouches, as for a legacy name, and the folder authorises no deletion).
        guard SessionFolderShape(folder.lastPathComponent) != .unknown else { throw StorageError.unavailable }
        let pointer = try? decode(Pointer.self, read(folder.appendingPathComponent("current.json")))
        if pointer?.retiredVersion != nil { throw StorageError.unavailable }
        let older = children(folder.appendingPathComponent("versions")).compactMap { Int($0.lastPathComponent) }
            .filter { $0 > 0 && $0 < (pointer?.version ?? Int.max) }.sorted(by: >)
        for version in (pointer.map { [$0.version] } ?? []) + older {
            do {
                let latest = pointer?.version == version
                let (directory, info) = try manifest(folder, version: version, digest: latest ? pointer?.digest : nil)
                var body: Data?
                var states: [String: FileVerificationState] = [:]
                for (name, hash) in info.files {
                    // The path check comes first in both modes: a symlink, an unsafe path or a
                    // file outside the version directory fails the version before any read.
                    let url = try checked(directory.appendingPathComponent(name), under: directory)
                    let bytes: Data
                    do {
                        // Transcript-first: an optional file is not read while loading. The
                        // transcript becomes readable without hashing 50 MB, and the file is
                        // checked in the background before any link is offered.
                        if mode == .transcriptFirst, Self.isOptional(name) { continue }
                        bytes = try read(url)
                    } catch {
                        // Only a real eviction is tolerated, and only for a file the reader can
                        // refuse to link later. A tampered file, a symlink, an unsafe path or a
                        // permission failure still fails the version, exactly as before.
                        guard Self.isOptional(name), Self.isEvicted(error) else { throw error }
                        states[name] = .evicted
                        continue
                    }
                    guard SHA256Hex.hash(data: bytes) == hash else { throw StorageError.unavailable }
                    if Self.isOptional(name) { states[name] = .verified }
                    if name == "events/session.json" { body = bytes }
                }
                guard let body, info.files["HANDOFF.md"] != nil, info.files["conversation.md"] != nil,
                      ArchiveOwnership.readable(folder: folder, directory: directory, manifest: info) != nil
                else { continue }
                let session = try TranscriptVisibility.decodeSession(body)
                guard session.id == info.sessionID, session.source == info.source, session.messages.count == info.messageCount,
                      Set(session.order).count == session.order.count,
                      session.messages.flatMap(\.attachments).allSatisfy({ item in
                          // Legacy attachments are bare names under attachments/. Categorized
                          // ones already carry their folder. Either way the manifest must list them.
                          item.archivedRelativePath.map { info.files[$0.contains("/") ? $0 : "attachments/" + $0] != nil } ?? true
                      }),
                      // A change shown as synced must point at a file the manifest actually has.
                      session.fileChanges.allSatisfy({ change in
                          change.artifactStatus == "synced" ? change.artifactPath.flatMap { info.files[$0] } != nil : true
                      }) else { continue }
                return LoadedSession(session: session, directory: directory, version: version, fallback: !latest,
                                     verifiedFiles: info.files, fileStates: states)
            } catch {
                continue
            }
        }
        throw StorageError.unavailable
    }

    static func isOptional(_ name: String) -> Bool {
        name.hasPrefix("attachments/") || name.hasPrefix("files/")
    }
}
