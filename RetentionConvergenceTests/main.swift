// WeContext 1.5.6: the archive cleanup in two phases. An older version of a session this Mac
// owns leaves its session folder by one rename, into a pending directory of this device, and is
// deleted by a later pass only, and only while the session keeps a version that reads whole,
// carries every turn of it and is confirmed uploaded (in a library that is in the cloud). A
// copy the user asked to clear leaves by a new version the archive writer commits. Synthetic
// temporary libraries and homes only: no real source, library, configuration, profile or iCloud
// location is touched.
//
// Built like FileArtifactTests, as one module with the archive sources and the coordinator
// (so the internal manifest, pointer and record types can be built; see run.zsh next to this
// file). The cases are in FlowCases.swift (the complete flow and what is kept, and why),
// RecoveryCases.swift (a pass that did not finish, an item that is not as recorded, a pointer
// that is late), ReviewCases.swift (what the independent reviews left, under these rules),
// FifthReviewCases.swift (the sixth candidate: the folder checked whole before anything is
// taken and re-checked around every move, the commit read back as this pass's own, and what a
// pass reports held to what it did) and SixthReviewCases.swift (the seventh candidate: the
// record of a write that did not finish is kept while its pointer cannot be read, and ends
// only by a pointer that names another commit):
//   swiftc -O -I <ImporterKit modules> -Xcc "-fmodule-map-file=<CZstd modulemap>" \
//     -Xcc "-fmodule-map-file=Sources/CSQLite/module.modulemap" \
//     Sources/SyncCore/Domain/*.swift Sources/SyncCore/Archive/*.swift Sources/SyncCore/Search/*.swift \
//     Sources/SyncCore/Import/ImportCoordinator.swift <ImporterAdapter.swift> \
//     RetentionConvergenceTests/*.swift <ImporterKit objects> <CZstd objects> -lsqlite3 -o <out>
//
// What the cases are built on:
// - `Lab`: one scratch home with a library of its own, the local state beside it, one device.
// - `Session`: one conversation archived version by version through the archive writer
//   itself, the way an import publishes, with the cursor an import leaves behind (`vouch`).
// - `Sky`: iCloud's stand-in: what it confirms as uploaded, what it is asked to download, and
//   the two moments a pass can be met with a change in between (as it asks, as it is told to
//   download).
// - `pass`: the standalone cleanup pass the app runs after a run and on its own.
import Foundation
import ImporterKit
import Darwin

setbuf(stdout, nil)
var passed = 0, failed = 0
func check(_ label: String, _ condition: Bool, _ detail: String = "") {
    if condition { passed += 1; print("PASS", label) }
    else { failed += 1; print("FAIL", label, detail) }
}
/// What a case is built on. When it does not hold the case stops, with that one failure.
func require(_ label: String, _ condition: Bool, _ detail: String = "") throws {
    check(label, condition, detail)
    if !condition { throw Unsatisfied(label: label) }
}
struct Unsatisfied: Error { let label: String }

/// Which of the named conditions of a check do not hold, for its detail. Each is given as
/// `["what it says", whether it holds]`.
func fails(_ named: [Any]...) -> String {
    let lost = named.filter { !($0.last as? Bool ?? true) }.compactMap { $0.first as? String }
    return lost.isEmpty ? "" : "不成立：" + lost.joined(separator: "、")
}

/// iCloud's placeholder for `url`, evicted: named as iCloud names it.
func shadow(_ url: URL) -> URL { url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud") }

let manager = FileManager.default
let dates = SyntheticFixture.fixedDates
let agent = AgentKind.workbuddy
let png = Data([137,80,78,71,13,10,26,10, 1,2,3,4,5,6,7,8])

// MARK: - Fixtures

/// A scratch directory with no symlink in any component, under this run's own home (the
/// runner sets HOME to a scratch home, never the real one). The archive reader requires both.
func scratch(_ prefix: String) -> URL {
    let base = manager.homeDirectoryForCurrentUser.appendingPathComponent(".cache/ws-retention-tests", isDirectory: true)
    try! manager.createDirectory(at: base, withIntermediateDirectories: true)
    let url = base.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
    try! manager.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Neither copies nor expiry asked for: 1.5.6 still brings every session to one version.
func plain() -> LocalSettings {
    LocalSettings(historyRange: .year, includeAttachments: true, syncInputFiles: false, syncOutputFiles: false, fileSyncMigrated: true)
}

/// Which copies the user asked to clear, and whether old sessions expire. The sync boxes are
/// off, as they must be for the clearing choices to mean anything.
func clearing(input: Bool = false, output: Bool = false, expiry: Bool = false) -> LocalSettings {
    var settings = plain()
    settings.clearInputCopies = input
    settings.clearOutputCopies = output
    settings.rollingRetention = expiry
    return settings
}

/// The settings of a forced pass, by the name the child process is given.
func modeSettings(_ mode: String) -> LocalSettings {
    mode == "clear" ? clearing(input: true, output: true) : mode == "expire" ? clearing(expiry: true) : plain()
}

func bytes(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }

@discardableResult
func write(_ data: Data, to url: URL) throws -> URL {
    try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    return url
}

func entries(_ url: URL) -> [String] { ((try? manager.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }

/// Every entry under `url` with its bytes, by path relative to `url`: a link or anything else
/// that is neither a file nor a folder is marked, so nothing can change without showing.
func snapshot(_ url: URL) -> [String: Data] {
    var out = [String: Data]()
    func walk(_ dir: URL, _ prefix: String) {
        for name in entries(dir) {
            let child = dir.appendingPathComponent(name)
            var st = stat()
            guard lstat(child.path, &st) == 0 else { continue }
            if st.st_mode & S_IFMT == S_IFDIR { walk(child, prefix + name + "/") }
            else if st.st_mode & S_IFMT == S_IFREG { out[prefix + name] = try? Data(contentsOf: child) }
            else { out[prefix + name] = Data([0xff]) }
        }
    }
    walk(url, "")
    return out
}

/// The bytes of every file in a snapshot.
func total(_ files: [String: Data]) -> Int { files.values.reduce(0) { $0 + $1.count } }

/// How many names a file has: 1 for a file of its own.
func links(_ url: URL) -> Int {
    var st = stat()
    return lstat(url.path, &st) == 0 ? Int(st.st_nlink) : -1
}

/// The pointer that named `version` of the session in `folder`, carrying the digest of the
/// manifest of version `digestOf` (the same version unless a case says otherwise).
func pointer(_ version: Int, digestOf named: Int? = nil, of folder: URL) throws -> Data {
    let manifest = folder.appendingPathComponent(String(format: "versions/%08d/manifest.json", named ?? version))
    return try json(Pointer(version: version, digest: SHA256Hex.hash(data: bytes(manifest)), title: ""))
}

/// iCloud's placeholder for a file it evicted: the file is gone and `.name.icloud` is in its
/// place.
func evict(_ url: URL) throws {
    try? manager.removeItem(at: url)
    try write(Data(), to: url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud"))
}

func restore(_ data: Data, to url: URL) throws {
    try? manager.removeItem(at: url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud"))
    try data.write(to: url)
}

/// What Finder leaves in a folder it showed: its file at the root, in versions/ and in the
/// first two version directories.
func finderFiles(in folder: URL) throws -> [URL] {
    let versions = folder.appendingPathComponent("versions")
    let placed = [folder, versions] + entries(versions).prefix(2).map { versions.appendingPathComponent($0) }
    return try placed.map { try write(Data([0, 0, 0, 1, 66, 117, 100, 1]), to: $0.appendingPathComponent(".DS_Store")) }
}

func prefix(_ n: Int) -> String { String(format: "versions/%08d/", n) }

/// The part of a folder's snapshot that is one version directory of it, keyed as the snapshot
/// of that directory alone is.
func part(_ snapshot: [String: Data], _ n: Int) -> [String: Data] {
    var out = [String: Data]()
    for (path, data) in snapshot where path.hasPrefix(prefix(n)) { out[String(path.dropFirst(prefix(n).count))] = data }
    return out
}

/// The part of a pending directory's snapshot that is item `n` of it, keyed as the snapshot
/// of that item's own directory is (and as `part` keys a version of a session folder).
func item(_ snapshot: [String: Data], _ n: Int) -> [String: Data] {
    let start = String(format: "%08d/", n)
    return snapshot.filter { $0.key.hasPrefix(start) }.reduce(into: [:]) { $0[String($1.key.dropFirst(start.count))] = $1.value }
}

/// How two snapshots differ, for the detail of a check: the paths one has and the other does
/// not, and those whose bytes differ.
func difference(_ left: [String: Data], _ right: [String: Data]) -> String {
    var out = [String]()
    for path in Set(left.keys).subtracting(right.keys) { out.append("只在左侧：" + path) }
    for path in Set(right.keys).subtracting(left.keys) { out.append("只在右侧：" + path) }
    for path in Set(left.keys).intersection(right.keys) where left[path] != right[path] { out.append("内容不同：" + path) }
    return out.sorted().joined(separator: "，")
}

/// Removes every file under `dir`, Finder's files and the folders aside: what a removal of
/// this app stopped after the files and before the folders leaves.
func empty(_ dir: URL) throws {
    for name in entries(dir) {
        let child = dir.appendingPathComponent(name)
        var st = stat()
        guard lstat(child.path, &st) == 0 else { continue }
        if st.st_mode & S_IFMT == S_IFDIR { try empty(child) }
        else if name != ".DS_Store" { try manager.removeItem(at: child) }
    }
}

/// The names a session with copies keeps, by content.
let inputName = SHA256Hex.hash(data: Data("需求正文\n".utf8)) + ".txt"
let outputName = SHA256Hex.hash(data: Data("交付正文\n".utf8)) + ".txt"
let plainName = SHA256Hex.hash(data: png) + ".png"

/// iCloud's stand-in: what it confirms as uploaded, what it was asked to download, and whether
/// it can say at all.
final class Sky {
    var confirmed = Set<String>()
    var asked = [URL]()
    var silent = false
    /// Confirms every file as uploaded, those not written yet included: a cloud that is never
    /// what a pass waits for.
    var confirmsAll = false
    /// How many times the pass asked, and what is to happen as it asks the n-th time: the one
    /// moment a pass of the app can be met with a change in between, as a sync delivers one.
    var asks = 0
    var onAsk: ((Int) -> Void)?
    /// What is to happen as the pass is told to download `url`: the other moment a change can
    /// come in between, inside the deleting of an item.
    var onDownload: ((URL) -> Void)?

    /// Confirms the file `url`, or every file under it, as it stands now.
    func confirm(_ url: URL) {
        var st = stat()
        if lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG { confirmed.insert(url.path) }
        for path in snapshot(url).keys { confirmed.insert(url.appendingPathComponent(path).path) }
    }

    var provider: CloudSync.Provider {
        CloudSync.Provider(cloud: { _ in true }, state: { [weak self] url in
            guard let self else { return CloudSync.State(uploaded: nil, current: nil) }
            self.asks += 1
            self.onAsk?(self.asks)
            guard !self.silent else { return CloudSync.State(uploaded: nil, current: nil) }
            return CloudSync.State(uploaded: self.confirmsAll || self.confirmed.contains(url.path))
        }, download: { [weak self] url in self?.asked.append(url); self?.onDownload?(url) })
    }
}

/// One scratch home with a library, the local state beside it and one device.
final class Lab {
    let root: URL
    let library: URL
    let state: LocalStateStore
    let device = DeviceIdentity(id: "retain", name: "Retain")
    let reader: ArchiveReader
    let writer: ArchiveWriter

    init() throws {
        root = scratch("ws-retention-")
        library = root.appendingPathComponent("资料库", isDirectory: true)
        try manager.createDirectory(at: library, withIntermediateDirectories: true)
        state = LocalStateStore(directory: root.appendingPathComponent("state", isDirectory: true))
        reader = ArchiveReader(layout: LibraryLayout(root: library))
        writer = ArchiveWriter(layout: reader.layout, device: device, home: root, approvals: [])
        try writer.register()
    }

    /// The lab at `root`, as the process that made it left it: for a pass run by a child
    /// process of a check, in the lab its parent made.
    init(opening root: URL) throws {
        self.root = root
        library = root.appendingPathComponent("资料库", isDirectory: true)
        state = LocalStateStore(directory: root.appendingPathComponent("state", isDirectory: true))
        reader = ArchiveReader(layout: LibraryLayout(root: library))
        writer = ArchiveWriter(layout: reader.layout, device: device, home: root, approvals: [])
    }

    /// This Mac's pending directory for one session: inside the library, named by the device.
    func aside(_ session: Session) -> URL {
        library.appendingPathComponent(".cleanup/" + device.id + "/" + agent.rawValue + "/" + session.folder.lastPathComponent, isDirectory: true)
    }
    func slot(_ session: Session, _ n: Int) -> URL { aside(session).appendingPathComponent(String(format: "%08d", n), isDirectory: true) }
    /// What is on record as moved into the pending directory and not deleted yet.
    func record() -> [PendingSession] { (try? state.readPending()) ?? [] }
    func record(_ session: Session) -> [PendingVersion] {
        record().first { $0.agent == agent && $0.folder == session.folder.lastPathComponent }?.versions ?? []
    }
    /// What sits in the pending directory of `session`, by version number.
    func pending(_ session: Session) -> [Int] {
        ((try? manager.contentsOfDirectory(atPath: aside(session).path)) ?? []).compactMap(Int.init).sorted()
    }

    /// The settings on disk are what the pass is given, as after the user saves them.
    func adopt(_ settings: LocalSettings) throws {
        try state.savePreferences(LibraryPreferences(settings: settings, deviceNameOverride: nil))
    }

    /// What the ledger's stamp of `folder` is under `settings`: what spares the folder another
    /// look while it holds.
    func stamp(_ settings: LocalSettings, of folder: URL) -> String? {
        ArchiveRetention(reader: reader, device: device, settings: settings, cutoff: settings.historyRange.earliestDate(at: dates.now),
                         cloud: .system).ledgerStamp(folder)
    }

    private func coordinator(_ settings: LocalSettings, cloud: CloudSync.Provider?) -> ImportCoordinator {
        let coordinator = ImportCoordinator(libraryRoot: library, home: root, device: device, settings: settings, state: state, onProgress: { _ in })
        if let cloud { coordinator.cloud = cloud }
        return coordinator
    }

    /// The standalone cleanup pass: the one the app runs on its own and after a save. Without
    /// `cloud` the library is a local one, which asks iCloud for nothing.
    func pass(_ settings: LocalSettings, at now: Date = dates.now, cloud: CloudSync.Provider? = nil) -> ImportProgress {
        coordinator(settings, cloud: cloud).maintainOnly(now: now)
    }

    /// One scan and archive of this home's sources, with the cleanup that follows it.
    func run(_ settings: LocalSettings, at now: Date = dates.now, cloud: CloudSync.Provider? = nil) -> ImportProgress {
        coordinator(settings, cloud: cloud).run(now: now)
    }
}

/// A reader and a cache that have never seen this library: what they read is all on disk.
func cold(_ lab: Lab) -> ArchiveReader { ArchiveReader(layout: LibraryLayout(root: lab.library)) }
func coldRows(_ lab: Lab, _ tag: String) throws -> (versions: [Int], body: LoadedSession?) {
    let cache = try LibraryCache(directory: lab.root.appendingPathComponent("cold-" + tag))
    try cache.refresh(reader: cold(lab), index: try SearchIndex(url: lab.root.appendingPathComponent("cold-" + tag + ".sqlite")), update: { _ in })
    let rows = try cache.snapshot()
    return (rows.map(\.version), rows.first.flatMap { try? cache.load($0) })
}
/// Whether a reader that never saw the library reads the session whole, with `turns` messages.
func readsWhole(_ lab: Lab, _ session: Session, _ turns: Int? = nil) -> Bool {
    guard let live = try? cold(lab).loadOriginal(sessionFolder: session.folder), !live.fallback else { return false }
    return turns.map { live.session.messages.count == $0 } ?? true
}

/// One conversation archived version by version through the archive writer itself. With
/// `copies` it carries an input copy, an output copy and a plain attachment, each of them
/// archived from a file of its own under the scratch home; `attachments` replaces them.
final class Session {
    let lab: Lab
    let device: DeviceIdentity
    let origin: String
    let key: String
    let folder: URL
    let project: URL
    let title: String
    private let writer: ArchiveWriter
    private let first: [AttachmentRef]
    private(set) var body: ArchivedSession
    private(set) var version = 0

    init(_ lab: Lab, id: String = "00000000-0000-4000-8000-0000000000c1", title: String = "长会话", copies: Bool = false,
         start: Date = dates.yesterday, device: DeviceIdentity? = nil, folderName: String? = nil,
         attachments: [AttachmentRef]? = nil) throws {
        self.lab = lab
        self.device = device ?? lab.device
        self.title = title
        origin = agent.rawValue.lowercased() + ":" + id
        key = ArchiveIdentity.progressKey(device: self.device.id, agent: agent, clientSessionID: origin)
        let layout = lab.reader.layout
        folder = layout.sessionDirectory(deviceID: self.device.id, deviceName: self.device.name, agent: agent,
                                         folderName: folderName ?? ArchiveIdentity.folderName(device: self.device.id, agent: agent, clientSessionID: origin))
        project = lab.root.appendingPathComponent("项目-" + id.suffix(4), isDirectory: true)
        writer = ArchiveWriter(layout: layout, device: self.device, home: lab.root, approvals: [])
        var synced = [AttachmentRef]()
        var changes = [FileChange]()
        if copies {
            let input = try write(Data("需求正文\n".utf8), to: project.appendingPathComponent("需求.txt"))
            let output = try write(Data("交付正文\n".utf8), to: project.appendingPathComponent("交付.txt"))
            synced = [
                AttachmentRef(id: "in-1", name: "需求.txt", kind: "file", sourcePath: input.path, availability: .missing, category: "input", syncStatus: "pending"),
                AttachmentRef(id: "plain-1", name: "截图.png", kind: "image", embeddedData: png, availability: .embedded),
            ]
            changes = [FileChange(id: "out-1", path: output.path, kind: "add", changedAt: start)]
        }
        first = attachments ?? synced
        body = ArchivedSession(id: ArchiveIdentity.sessionID(device: self.device.id, agent: agent, clientSessionID: origin), source: agent,
                               originSessionID: origin, title: title, projectName: "项目", originProjectPath: project.path,
                               createdAt: start, updatedAt: start, lastMessageAt: start, fileChanges: changes)
    }

    var versions: URL { folder.appendingPathComponent("versions", isDirectory: true) }
    var pointer: URL { folder.appendingPathComponent("current.json") }
    func directory(_ n: Int) -> URL { versions.appendingPathComponent(String(format: "%08d", n)) }
    func file(_ n: Int, _ name: String) -> URL { directory(n).appendingPathComponent(name) }
    /// Every entry in versions/, as named.
    var names: [String] { entries(versions) }
    var numbers: [Int] { names.compactMap { Int($0) } }
    var current: Int { (try? decode(Pointer.self, bytes(pointer)))?.version ?? 0 }
    var cursor: SessionProgress? { lab.state.loadProgress()[key] }

    /// Names under files/ of every version: the synced input and output copies.
    func copies() -> [String] {
        numbers.flatMap { n in entries(directory(n).appendingPathComponent("files")).map { String(format: "%08d/", n) + $0 } }.sorted()
    }
    func currentCopies() -> [String] { entries(directory(current).appendingPathComponent("files")).sorted() }
    func currentAttachments() -> [String] { entries(directory(current).appendingPathComponent("attachments")).sorted() }

    /// One more turn, archived as its own version the way an import publishes one.
    @discardableResult
    func turn(_ text: String = "继续", at date: Date? = nil) throws -> Int {
        let n = body.messages.count
        let message = Message(id: "m\(n + 1)", role: n % 2 == 0 ? .user : .assistant,
                              sentAt: date ?? (body.lastMessageAt ?? dates.yesterday).addingTimeInterval(60),
                              text: "\(text) 第 \(n + 1) 句", attachments: n == 0 ? first : [])
        return try publish(oneMore(message))
    }

    /// `base` with `message` at its end.
    func following(_ base: ArchivedSession, with message: Message) -> ArchivedSession {
        var next = base
        next.messages.append(message)
        next.order.append(message.id)
        next.lastMessageAt = max(message.sentAt ?? dates.yesterday, base.lastMessageAt ?? dates.yesterday)
        next.updatedAt = next.lastMessageAt
        return next
    }

    /// The body as it stands with `message` at its end.
    func oneMore(_ message: Message) -> ArchivedSession { following(body, with: message) }

    /// Archives `next` as a new version whatever it holds, for the versions a case builds.
    @discardableResult
    func publish(_ next: ArchivedSession) throws -> Int {
        let prior = version == 0 ? nil : try lab.reader.loadOriginal(sessionFolder: folder)
        let published = try writer.write(next, folder: folder, prior: prior, readableChanges: version == 0 ? Set(next.fileChanges.map(\.id)) : [])
        body = published.session
        version = published.version
        return version
    }

    /// What the version on disk holds, for after a pass published a version of its own: the
    /// body kept here is then the one of the version before it.
    func reload() throws { body = try lab.reader.loadOriginal(sessionFolder: folder).session }

    /// The cursor an import leaves behind: this session's key, the version on disk and the
    /// stamps of its files.
    func vouch() {
        var progress = lab.state.loadProgress()
        // An import files a cursor under its own key, and names that key as the session's id.
        progress[key] = SessionProgress(sessionID: key, source: agent, folderName: folder.lastPathComponent, version: current,
                                        fingerprint: "fingerprint", skippedUnknownTimeCount: 0, skippedOld: 0, retry: false,
                                        latestEligibleTime: nil, skippedByType: false, sourceStamp: nil,
                                        publishedStamp: archiveStamp(folder, version: current))
        lab.state.saveProgress(progress)
    }

    func loaded() -> LoadedSession? { try? lab.reader.load(sessionFolder: folder) }
}

/// A lab whose one session has `count` versions, with or without copies, its cursor vouching
/// and `settings` saved. An `old` session started 400 days ago.
func prepared(_ count: Int = 3, copies: Bool = true, title: String = "会话", settings: LocalSettings = clearing(input: true, output: true),
              old: Bool = false) throws -> (Lab, Session) {
    let lab = try Lab()
    do {
        let session = try Session(lab, title: title, copies: copies, start: old ? dates.now.addingTimeInterval(-400 * 86_400) : dates.yesterday)
        for _ in 1...count { _ = try session.turn() }
        session.vouch()
        try lab.adopt(settings)
        return (lab, session)
    } catch {
        try? manager.removeItem(at: lab.root)
        throw error
    }
}

/// A pass with nothing left to do: completed, moved nothing, deleted nothing, cleared nothing,
/// and has nothing to say.
func idle(_ result: ImportProgress) -> Bool {
    result.phase == .completed && result.stagedVersions == 0 && result.deletedVersions == 0 && result.freedBytes == 0
        && result.removedCopies == 0 && result.expiredCount == 0 && result.cleanupNotes.isEmpty && result.failedSessions.isEmpty
}

/// What `versions` of `session` looked like in `before`, as the record writes them.
func items(_ before: [String: Data], _ versions: [Int]) -> [PendingVersion] {
    versions.map { PendingVersion(version: $0, digest: SHA256Hex.hash(data: before[prefix($0) + "manifest.json"] ?? Data())) }
}
func entry(_ session: Session, _ versions: [PendingVersion]) -> PendingSession {
    PendingSession(agent: agent, folder: session.folder.lastPathComponent, sessionID: session.body.id, versions: versions)
}

// The child's part of a force-quit check: one pass on the lab at `root`, which the parent
// process kills from without. It says on disk that it is about to start, and by its exit code
// 71 that it got to the end instead.
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--pass" {
    let lab = try! Lab(opening: URL(fileURLWithPath: CommandLine.arguments[2]))
    let settings = modeSettings(CommandLine.arguments[3])
    try! lab.adopt(settings)
    try! Data().write(to: lab.root.appendingPathComponent("started"))
    _ = lab.pass(settings)
    _exit(71)
}

// MARK: - Suite

typealias Case = (String, () throws -> Void)
let cases: [Case] = [
    ("longSessionConverges", longSessionConverges),
    ("copiesLeaveByANewVersion", copiesLeaveByANewVersion),
    ("independentChoices", independentChoices),
    ("sharedPictureStays", sharedPictureStays),
    ("conflictFilesArePassedOver", conflictFilesArePassedOver),
    ("waitsForUpload", waitsForUpload),
    ("otherMacsAreUntouched", otherMacsAreUntouched),
    ("expiryRetiresThenDeletes", expiryRetiresThenDeletes),
    ("newTurnsDoNotReset", newTurnsDoNotReset),
    ("uniqueOldVersionStays", uniqueOldVersionStays),
    ("ledgerOfEarlierRelease", ledgerOfEarlierRelease),
    ("lockHeldElsewhere", lockHeldElsewhere),
    ("realImportClearsOnlyTheCopy", realImportClearsOnlyTheCopy),
    ("clearedPictureKeepsItsClearedState", clearedPictureKeepsItsClearedState),
    ("interruptedPassesRecover", interruptedPassesRecover),
    ("forceQuitsRecover", forceQuitsRecover),
    ("abnormalRetainedVersionKeepsPending", abnormalRetainedVersionKeepsPending),
    ("pendingItemsAreCheckedBeforeTheyGo", pendingItemsAreCheckedBeforeTheyGo),
    ("latePointer", latePointer),
    ("commitRecords", commitRecords),
    ("outOfOrderArrivals", outOfOrderArrivals),
    ("changesDuringThePass", changesDuringThePass),
    ("uploadEvidence", uploadEvidence),
    ("unreadableOldVersionsAreKept", unreadableOldVersionsAreKept),
    ("pendingItemsWithObstacles", pendingItemsWithObstacles),
    ("evictedRetainedVersion", evictedRetainedVersion),
    ("expiryIsWhole", expiryIsWhole),
    ("selectionChangesWhileWaiting", selectionChangesWhileWaiting),
    ("conflictNoticesFollowTheFiles", conflictNoticesFollowTheFiles),
    ("whatComesLateIsSeen", whatComesLateIsSeen),
    ("foldersOutsideThisPassAreUntouched", foldersOutsideThisPassAreUntouched),
    ("ordinaryPictureInAnotherMessage", ordinaryPictureInAnotherMessage),
    ("copyIsKnownByItsOwnReference", copyIsKnownByItsOwnReference),
    ("cursorFollowsTheRecord", cursorFollowsTheRecord),
    ("failuresLeaveEverything", failuresLeaveEverything),
    ("evictedFinderFilesArePassedOver", evictedFinderFilesArePassedOver),
    ("aCommitIsBoundToItsRecord", aCommitIsBoundToItsRecord),
    ("mixedPlaceholderKeepsTheItem", mixedPlaceholderKeepsTheItem),
    ("aheadDirectoryStopsBeforeDeleting", aheadDirectoryStopsBeforeDeleting),
    ("writeRecordSurvivesAnEvictedManifest", writeRecordSurvivesAnEvictedManifest),
    ("pointedPendingVersionGoesBack", pointedPendingVersionGoesBack),
    ("recordWithoutItemsIsCleared", recordWithoutItemsIsCleared),
    ("toolOutputOnlyTheOldVersionHas", toolOutputOnlyTheOldVersionHas),
    ("importerKeepsAReplacedToolOutput", importerKeepsAReplacedToolOutput),
    ("pointerSwappedDuringTheDownload", pointerSwappedDuringTheDownload),
    ("displacedCommitCountsForNothing", displacedCommitCountsForNothing),
    ("aWriteRefusesAPriorThatIsNotTheCommit", aWriteRefusesAPriorThatIsNotTheCommit),
    ("pointerChangesWhileVersionsLeave", pointerChangesWhileVersionsLeave),
    ("anotherCommitAtTheSameVersion", anotherCommitAtTheSameVersion),
    ("damageBetweenPhasesRecoversOnRescan", damageBetweenPhasesRecoversOnRescan),
    ("movedVersionNamedByThePointerGoesBack", movedVersionNamedByThePointerGoesBack),
    ("placeholderInKeptVersionStopsTheFolder", placeholderInKeptVersionStopsTheFolder),
    ("undeletableLeftoverIsNotCountedAsDeleted", undeletableLeftoverIsNotCountedAsDeleted),
    ("pointerNamesAPendingVersionDuringDeletion", pointerNamesAPendingVersionDuringDeletion),
    ("writeRecordSurvivesAPointerInTheCloud", writeRecordSurvivesAPointerInTheCloud),
    ("aScanWhileThePointerIsInTheCloudWritesNothing", aScanWhileThePointerIsInTheCloudWritesNothing),
    ("writeRecordWithAManifestInTheCloudAndWithNothingEvicted", writeRecordWithAManifestInTheCloudAndWithNothingEvicted),
    ("aRecordIsKeptWhileThePointerCannotBeRead", aRecordIsKeptWhileThePointerCannotBeRead),
    ("aFirstVersionRecordIsWrittenOnlyWhereThereIsNoPointer", aFirstVersionRecordIsWrittenOnlyWhereThereIsNoPointer),
]
let only = CommandLine.arguments.count == 2 ? CommandLine.arguments[1] : ""
for (name, test) in cases where only.isEmpty || only == name {
    do { try test() } catch {
        // A case stops on what it was built on not holding (said by its own failed check), or
        // on what it did not expect: that is a failure of the case, not a shorter case.
        if error is Unsatisfied { print("--", name, "stopped:", error) }
        else { failed += 1; print("FAIL", name, "stopped:", error) }
    }
}
print("RetentionConvergence: \(passed) passed, \(failed) failed")
exit(failed == 0 && (only.isEmpty || cases.contains { $0.0 == only }) ? 0 : 1)
