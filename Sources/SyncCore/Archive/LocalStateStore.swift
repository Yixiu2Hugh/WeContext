import Foundation

public struct LocalSettings: Codable, Sendable, Hashable {
    public var historyRange: HistoryRange
    public var skipOriginDeleted: Bool
    public var includeAttachments: Bool
    public var autoScanOnLaunch: Bool
    public var includeAutomations = false
    public var includeSubagents = false
    /// Opt-in file sync. Off by default so an upgrade never starts copying a workspace.
    public var syncInputFiles = false { didSet { if syncInputFiles { clearInputCopies = nil } } }
    public var syncOutputFiles = false { didSet { if syncOutputFiles { clearOutputCopies = nil } } }
    /// nil until the user saves settings once with a build that knows about file sync.
    /// A nil value is old data and is interpreted as "neither box checked".
    public var fileSyncMigrated: Bool?
    public var rollingRetention: Bool?
    // Missing fields (including older libraries) never authorize deleting copies.
    public var clearInputCopies: Bool?
    public var clearOutputCopies: Bool?

    var copyCleanup: FileSyncOptions {
        FileSyncOptions(input: !syncInputFiles && clearInputCopies == true,
                        output: !syncOutputFiles && clearOutputCopies == true)
    }

    /// Whether the importer records a classified file whose sync is off as a cleared copy
    /// ("disabled"), instead of as a plain attachment: so while old sessions expire or copies
    /// are cleared. Since 1.5.6 the archive is brought down to one version whatever the
    /// settings are, so this no longer decides whether the cleanup runs at all.
    public var recordsClearedCopies: Bool {
        rollingRetention == true || copyCleanup.isEnabled
    }

    public init(historyRange: HistoryRange = .month, skipOriginDeleted: Bool = true,
                includeAttachments: Bool = true, autoScanOnLaunch: Bool = true,
                syncInputFiles: Bool = false, syncOutputFiles: Bool = false, fileSyncMigrated: Bool? = nil) {
        self.historyRange = historyRange
        self.skipOriginDeleted = skipOriginDeleted
        self.includeAttachments = includeAttachments
        self.autoScanOnLaunch = autoScanOnLaunch
        self.syncInputFiles = syncInputFiles
        self.syncOutputFiles = syncOutputFiles
        self.fileSyncMigrated = fileSyncMigrated
    }

    /// What the importer applies for this archive run. Both flags are only honoured once the
    /// settings have been explicitly migrated; before that the answer is always "off", which
    /// is the original attachments-only behaviour.
    public var fileSync: FileSyncOptions {
        guard fileSyncMigrated == true else { return .none }
        return FileSyncOptions(input: syncInputFiles, output: syncOutputFiles)
    }
}

public struct SessionProgress: Codable, Sendable, Hashable {
    public var sessionID: String
    public var source: AgentKind
    public var folderName: String
    public var version: Int
    public var fingerprint: String
    public var skippedUnknownTimeCount: Int
    public var skippedOld: Int
    public var retry: Bool
    public var latestEligibleTime: Double?
    public var skippedByType: Bool?
    var sourceStamp: String?
    var publishedStamp: String?
}

/// One archived session this Mac could not read completely the last time it tried: the
/// source was unreadable, damaged, dated in the future, or skipped by type. Its copies are
/// left alone by every cleanup pass, the one after a run and the standalone one alike, until
/// a later run reads the same session completely.
///
/// The record names the archive itself, not a cursor: the device that archived it, the
/// source and the session folder under it. So the protection holds when progress.json is
/// missing, old or does not map onto the folder, which is exactly when a lookup through
/// the progress would find nothing and let the pass clean a session it knows nothing about.
public struct BlockedSession: Codable, Sendable, Hashable {
    /// The archive key the importer uses for this session (device, source and session id).
    public var sessionID: String
    public var deviceID: String
    public var source: AgentKind
    public var folderName: String
    /// `<device>/<source>/<folder>`: the same identity the retention ledger files a session under.
    public var archiveID: String { deviceID + "/" + source.rawValue + "/" + folderName }

    public init(sessionID: String, deviceID: String, source: AgentKind, folderName: String) {
        self.sessionID = sessionID
        self.deviceID = deviceID
        self.source = source
        self.folderName = folderName
    }
}

public struct LibraryPreferences: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var settings: LocalSettings
    public var deviceNameOverride: String?
    public var excludedProjectPaths: [String]
    public var excludedSessionIDs: [String]
    /// True when a stored range was retired or invalid and had to be reset to the default.
    public var didResetRange: Bool

    public init(schemaVersion: Int = 1, settings: LocalSettings = LocalSettings(), deviceNameOverride: String?,
                excludedProjectPaths: [String] = [], excludedSessionIDs: [String] = [], didResetRange: Bool = false) {
        self.schemaVersion = schemaVersion
        self.settings = settings
        self.deviceNameOverride = deviceNameOverride
        self.excludedProjectPaths = excludedProjectPaths
        self.excludedSessionIDs = excludedSessionIDs
        self.didResetRange = didResetRange
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, settings, deviceNameOverride, excludedProjectPaths, excludedSessionIDs
    }

    /// Decodes defensively: a retired or hand-edited range value falls back to the default
    /// instead of failing the whole file or widening what gets archived.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        let raw = try container.decode(RawSettings.self, forKey: .settings)
        guard schemaVersion == 1, raw.historyRange != nil else {
            throw LocalStateStore.SettingsUnavailable()
        }
        let range = HistoryRange.safe(rawValue: raw.historyRange)
        didResetRange = raw.historyRange != range.rawValue
        settings = LocalSettings(
            historyRange: range,
            skipOriginDeleted: raw.skipOriginDeleted ?? true,
            includeAttachments: raw.includeAttachments ?? true,
            autoScanOnLaunch: raw.autoScanOnLaunch ?? true
        )
        settings.includeAutomations = raw.includeAutomations ?? false
        settings.includeSubagents = raw.includeSubagents ?? false
        // Missing flags in older files do not opt in. A malformed value rejects the file.
        settings.syncInputFiles = raw.syncInputFiles ?? false
        settings.syncOutputFiles = raw.syncOutputFiles ?? false
        settings.fileSyncMigrated = raw.fileSyncMigrated
        if !didResetRange, raw.syncInputFiles != nil, raw.syncOutputFiles != nil {
            settings.rollingRetention = raw.rollingRetention
            if !settings.syncInputFiles { settings.clearInputCopies = raw.clearInputCopies }
            if !settings.syncOutputFiles { settings.clearOutputCopies = raw.clearOutputCopies }
        }
        deviceNameOverride = try container.decodeIfPresent(String.self, forKey: .deviceNameOverride)
        excludedProjectPaths = container.contains(.excludedProjectPaths) ? try container.decode([String].self, forKey: .excludedProjectPaths) : []
        excludedSessionIDs = container.contains(.excludedSessionIDs) ? try container.decode([String].self, forKey: .excludedSessionIDs) : []
    }

    private struct RawSettings: Decodable {
        var historyRange: String?
        var skipOriginDeleted: Bool?
        var includeAttachments: Bool?
        var autoScanOnLaunch: Bool?
        var includeAutomations: Bool?
        var includeSubagents: Bool?
        var syncInputFiles: Bool?
        var syncOutputFiles: Bool?
        var fileSyncMigrated: Bool?
        var rollingRetention: Bool?
        var clearInputCopies: Bool?
        var clearOutputCopies: Bool?
    }
}

public final class LocalStateStore: @unchecked Sendable {
    public let directory: URL
    private let queue = DispatchQueue(label: "com.wshoto.ai-conversation-sync.local-state")
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder.iso8601

    public init(directory: URL) {
        self.directory = directory

    }

    private var identityURL: URL { directory.appendingPathComponent("library-identity-v1.json") }

    func identity() throws -> LibraryStamp? {
        do { return try decode(LibraryStamp.self, Data(contentsOf: identityURL)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    // Pre-binding releases have no identity record. A cursor or journal
    // still rules out treating a missing library as a new destination.
    var hasArchiveState: Bool {
        [progressURL, commitsURL, pendingURL, blockedURL, directory.appendingPathComponent("retention-v1.json")].contains {
            var info = stat()
            return lstat($0.path, &info) == 0 || errno != ENOENT
        }
    }

    public func isBound(to stamp: LibraryStamp) -> Bool { (try? identity()) == stamp }

    func bind(_ stamp: LibraryStamp) throws {
        if let saved = try identity() {
            guard saved == stamp else { throw StorageError.libraryChanged }
            return
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do { try json(stamp).write(to: identityURL, options: .withoutOverwriting) }
        catch { guard try identity() == stamp else { throw error } }
    }

    public struct SettingsUnavailable: LocalizedError {
        public init() {}
        public var errorDescription: String? {
            "无法核对本机设置，设置未更改。请恢复设置文件和读取权限，重新选择资料库。"
        }
    }

    // An absent entry is distinct from a failed lookup. In particular, fileExists
    // returns false for a denied parent and a broken link can yield ENOENT on read.
    private static func directoryPresent(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard errno == ENOENT else { throw SettingsUnavailable() }
            return false
        }
        guard info.st_mode & S_IFMT == S_IFDIR, access(url.path, R_OK | X_OK) == 0 else {
            throw SettingsUnavailable()
        }
        return true
    }

    // A binding locates the cache. Only a completed policy transaction
    // makes this physical library independent of the path-only source.
    fileprivate enum Origin: String { case local, pending, cache, legacy, unrelated }
    private var originKey: String { "policy.v1." + settingsKey }
    private var origin: Origin? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: originKey) else { return nil }
            return Origin(rawValue: raw) ?? .pending
        }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: originKey) }
    }
    private var selectionKey: String { "selected.v1." + settingsKey }

    // Called only before an explicit selection replaces a 1.5.6 switch.
    // This retains evidence of a prior policy, never assigns it to a root.
    public func preserveHistory(granted: Bool) {
        UserDefaults.standard.set(true, forKey: selectionKey)
        if granted { requireSettings() }
    }

    fileprivate enum ProgressSnapshot: Equatable, Sendable {
        case missing, unreadable, invalid, records([String: SessionProgress])
        var values: [String: SessionProgress]? {
            switch self {
            case .missing: return [:]
            case .records(let values): return values
            case .unreadable, .invalid: return nil
            }
        }
    }

    // The display-only loadProgress() fallback cannot distinguish an empty
    // cursor from a failed read. Never use it to make a migration decision.
    private func progressSnapshot() -> ProgressSnapshot {
        let revision = FileRevision(progressURL)
        guard revision.present else { return .missing }
        guard revision.current, let data = try? Data(contentsOf: progressURL), revision.current else { return .unreadable }
        guard let list = try? decoder.decode([SessionProgress].self, from: data) else { return .invalid }
        var byID: [String: SessionProgress] = [:]
        for record in list {
            guard !record.sessionID.isEmpty, record.version >= 0, record.version <= 99999999,
                  !record.folderName.contains("/"), record.folderName != ".", record.folderName != "..",
                  record.version == 0 || !record.folderName.isEmpty,
                  byID.updateValue(record, forKey: record.sessionID) == nil else { return .invalid }
        }
        return .records(byID)
    }

    fileprivate struct ProgressPlan: Equatable, Sendable {
        let old, local: ProgressSnapshot
        enum Action { case keep, copy, conflict }
        var action: Action {
            guard let incoming = old.values, let current = local.values else { return .conflict }
            if incoming.isEmpty { return .keep }
            if current.isEmpty { return .copy }
            return incoming.allSatisfy { current[$0.key] == $0.value } ? .keep : .conflict
        }
    }

    public struct PreferenceSource: Equatable, Sendable {
        fileprivate let origin: Origin
        public let saved: LibraryPreferences?
        fileprivate var original: LibraryPreferences?
        fileprivate var draft: LibraryPreferences?
        fileprivate var progress: ProgressPlan?
        fileprivate var stamp: LibraryStamp?
        public fileprivate(set) var needsReview = false
        public var legacy: Bool { origin == .legacy }
        public var legacyCacheOnly: Bool { origin == .cache }
        public var conflict: Bool { progress?.action == .conflict }
        public var pending: Bool { origin == .pending || origin == .unrelated || conflict }
    }

    // 1.5.6 created a catalog and an index even when the user only browsed.
    // Recognize the cache layout, never read its rows or adopt its permissions.
    private func legacyCacheOnly() throws -> Bool {
        guard try Self.directoryPresent(directory) else { return false }
        let index = "index-visible-102.sqlite"
        let visible = directory.appendingPathComponent("visible-102")
        let names = try files.contentsOfDirectory(atPath: directory.path)
        guard Set(names).isSubset(of: ["visible-102", index, index + "-shm", index + "-wal"]),
              names.contains(index), try Self.directoryPresent(visible) else { return false }
        let database = FileRevision(directory.appendingPathComponent(index))
        let catalog = FileRevision(visible.appendingPathComponent("catalog.json"))
        // The catalog is materialized with the first row, not with the empty index.
        guard database.present, database.current, catalog.current else { return false }
        if catalog.present { return true }
        return try files.contentsOfDirectory(atPath: visible.path).isEmpty
    }

    private var browseMarker: URL { directory.appendingPathComponent("legacy-browse-v1") }
    private var reviewKey: String { "review.v1." + settingsKey }
    private var needsComparison: Bool {
        origin == .cache || UserDefaults.standard.bool(forKey: reviewKey) || FileRevision(browseMarker).present
    }
    private var opening: PreferenceSource?
    public var fromLegacyBrowser: Bool { opening?.legacyCacheOnly ?? (origin == .cache) }
    public var awaitingPolicy: Bool { opening?.pending ?? (origin == .pending) }
    public var canOfferConnector: Bool { !awaitingPolicy || opening?.origin == .unrelated }

    // Path-only releases registered the writing device in the shared library.
    // A missing or inconsistent archive witness cannot be replaced by local
    // search rows, a bookmark to this path, or a newly created empty binding.
    private func matchesLibrary(_ stamp: LibraryStamp, device: String) throws -> Bool {
        if let recorded = try identity() { return recorded == stamp }
        let layout = LibraryLayout(root: URL(fileURLWithPath: stamp.path))
        var folder = stat(), policy = stat()
        guard stamp.status == .current, lstat(stamp.path, &folder) == 0,
              lstat(settingsURL.path, &policy) == 0 else { return false }
        // A folder created after this policy is not the original. Age by
        // itself never establishes authority over a recovery ledger.
        let birth = folder.st_birthtimespec, saved = policy.st_mtimespec
        guard (birth.tv_sec, birth.tv_nsec) <= (saved.tv_sec, saved.tv_nsec) else { return false }
        // A settings-only draft has no archive checkpoint to transfer. The
        // picker still requires explicit confirmation that this is the original.
        if !FileRevision(progressURL).present, try readCommits().isEmpty, try readPending().isEmpty,
           try readBlocked().isEmpty { return true }
        let url = layout.deviceRecordFile(deviceID: device)
        guard let safe = try? checked(url, under: layout.root), FileRevision(safe).current,
              let data = try? Data(contentsOf: safe),
              let record = try? decode(DeviceRecord.self, data), record.id == device else { return false }
        return stamp.status == .current
    }

    // When bringing over a previously published cursor, verify a physical
    // archive witness as well. A device can have written to multiple libraries.
    private static func matchesPublication(_ entries: [String: SessionProgress], stamp: LibraryStamp, device: String) -> Bool {
        let layout = LibraryLayout(root: URL(fileURLWithPath: stamp.path))
        var published = false
        for record in entries.values where record.version > 0 {
            published = true
            let folder = layout.sessionDirectory(deviceID: device, deviceName: "", agent: record.source,
                                                 folderName: record.folderName)
            if let prior = record.publishedStamp, let safe = try? checked(folder, under: layout.root),
               archiveStamp(safe, version: record.version) == prior { return true }
        }
        return !published
    }

    // Inspection does not publish ownership, receipts, settings or journals.
    public static func preferenceSource(_ stamp: LibraryStamp?, device: String, legacy: URL,
                                        previouslySelected: Bool = false, previouslyGranted: Bool = false) throws -> PreferenceSource {
        let old = LocalStateStore(directory: legacy)
        let bound = stamp.map { LocalStateStore(directory: $0.directory.appendingPathComponent(device)) }
        if let bound { _ = try directoryPresent(bound.directory) }
        let local = try bound?.savedPreferences()
        if bound?.origin == .local { return PreferenceSource(origin: .local, saved: local) }
        let exists = try directoryPresent(legacy)
        let prior = try old.savedPreferences()
        try old.checkBindingPreferences(prior)
        if var policy = prior {
            guard let stamp, let bound, try old.matchesLibrary(stamp, device: device) else {
                return PreferenceSource(origin: .unrelated, saved: local)
            }
            if let draft = local {
                // Do not re-enable stale auto-import, file copying, retention
                // or a wider time range over the user's newer local choices.
                policy.settings = draft.settings
                policy.didResetRange = draft.didResetRange
                policy.excludedProjectPaths += draft.excludedProjectPaths.filter { !policy.excludedProjectPaths.contains($0) }
                policy.excludedSessionIDs += draft.excludedSessionIDs.filter { !policy.excludedSessionIDs.contains($0) }
                policy.deviceNameOverride = draft.deviceNameOverride ?? policy.deviceNameOverride
            }
            let progress = ProgressPlan(old: old.progressSnapshot(), local: bound.progressSnapshot())
            if progress.action == .copy, let entries = progress.old.values,
               !matchesPublication(entries, stamp: stamp, device: device) {
                return PreferenceSource(origin: .unrelated, saved: local)
            }
            return PreferenceSource(origin: .legacy, saved: policy, original: prior, draft: local,
                                    progress: progress, stamp: stamp,
                                    needsReview: local != nil || bound.needsComparison)
        }
        guard !previouslyGranted else { throw SettingsUnavailable() }
        if exists {
            guard stamp != nil, try old.legacyCacheOnly() else { throw SettingsUnavailable() }
            return PreferenceSource(origin: .cache, saved: local)
        }
        let historical = previouslySelected || bound?.origin != nil || UserDefaults.standard.bool(forKey: old.selectionKey)
        return PreferenceSource(origin: historical ? .pending : .local, saved: local)
    }

    // A browsing session can create its own index and identity. The displayed
    // policy is a proposal. No migration receipt or data is published here.
    public static func browse(_ stamp: LibraryStamp, device: String, source: PreferenceSource) throws -> LocalStateStore {
        let store = LocalStateStore(directory: stamp.directory.appendingPathComponent(device))
        if !store.isBound(to: stamp) {
            guard stamp.status == .current else { throw StorageError.libraryChanged }
            try store.bind(stamp)
        }
        if source.legacyCacheOnly && !FileRevision(store.browseMarker).present {
            try Data().write(to: store.browseMarker, options: .withoutOverwriting)
        }
        // Remember only the need to review a late policy, even if the
        // cache is evicted. This flag cannot authorize or finish a migration.
        if source.legacyCacheOnly { UserDefaults.standard.set(true, forKey: store.reviewKey) }
        store.opening = source
        return store
    }

    // Commit is called for an explicit save or import confirmation only.
    // Neither browsing nor cold restore calls this code. A partial commit
    // remains unreceipted and is reconciled against the same source on retry.
    public static func commit(_ stamp: LibraryStamp, device: String, legacy: URL,
                              preview: PreferenceSource) throws -> LocalStateStore {
        let root = URL(fileURLWithPath: stamp.path)
        guard stamp.status == .current,
              LibraryLayout(root: root).legacyDirectory.appendingPathComponent(device).standardizedFileURL.path == legacy.standardizedFileURL.path
        else { throw StorageError.libraryChanged }
        let store = LocalStateStore(directory: stamp.directory.appendingPathComponent(device))
        let source = try preferenceSource(stamp, device: device, legacy: legacy)
        guard source == preview, !source.pending else { throw SettingsUnavailable() }
        if source.legacy {
            let original = LocalStateStore(directory: legacy)
            guard let plan = source.progress, let merged = source.saved else { throw SettingsUnavailable() }
            let stage = stamp.directory.appendingPathComponent(UUID().uuidString)
            defer { try? files.removeItem(at: stage) }
            let staged = LocalStateStore(directory: stage)
            try staged.bind(stamp)
            let keep = ["approvals.json", "blocked-v1.json", "retention-v1.json", "write-commits-v1.json",
                        "write-commits-v1.known", "cleanup-pending-v1.json"]
            let commits = try original.readCommits()
            let contents = try files.contentsOfDirectory(atPath: legacy.path)
            var records = keep.filter(contents.contains)
            if plan.action == .copy { records.append("progress.json") }
            for name in records {
                let file = try checked(legacy.appendingPathComponent(name), under: legacy)
                guard FileRevision(file).current else { throw StorageError.unsafe }
                try files.copyItem(at: file, to: stage.appendingPathComponent(name))
            }
            guard try staged.readCommits() == commits, try original.readCommits() == commits else { throw JournalUnavailable() }
            if plan.action == .copy && staged.progressSnapshot() != plan.old { throw SettingsUnavailable() }
            try staged.encoder.encode(merged).write(to: staged.settingsURL, options: .withoutOverwriting)
            guard stamp.status == .current, try staged.savedPreferences() == merged,
                  try preferenceSource(stamp, device: device, legacy: legacy) == source else { throw SettingsUnavailable() }

            if store.isBound(to: stamp) {
                // Keep the active cache. Preflight all journals before publishing
                // any of them. An identical earlier publication is idempotent.
                let cursor = FileRevision(store.progressURL), settings = store.preferenceRevision
                let journals = records.filter { $0 != "progress.json" }
                for name in journals {
                    let target = store.directory.appendingPathComponent(name)
                    let revision = FileRevision(target)
                    if revision.present {
                        guard revision.current, try Data(contentsOf: target) == Data(contentsOf: stage.appendingPathComponent(name)),
                              revision.current else { throw SettingsUnavailable() }
                    }
                }
                guard store.progressSnapshot() == plan.local, try store.savedPreferences() == source.draft,
                      try original.savedPreferences() == source.original, original.progressSnapshot() == plan.old else {
                    throw SettingsUnavailable()
                }
                for name in journals {
                    let target = store.directory.appendingPathComponent(name)
                    let file = stage.appendingPathComponent(name)
                    guard stamp.status == .current, store.isBound(to: stamp) else { throw StorageError.libraryChanged }
                    if FileRevision(target).present {
                        guard try Data(contentsOf: target) == Data(contentsOf: file) else { throw SettingsUnavailable() }
                    } else if renameatx_np(AT_FDCWD, file.path, AT_FDCWD, target.path, UInt32(RENAME_EXCL)) != 0 {
                        throw SettingsUnavailable()
                    }
                }
                guard stamp.status == .current, store.isBound(to: stamp), settings.current, cursor.current,
                      try original.savedPreferences() == source.original, original.progressSnapshot() == plan.old else {
                    throw SettingsUnavailable()
                }
                if plan.action == .copy {
                    // An empty target has no progress to lose. A nonempty one
                    // is never rewritten, including when both records agree.
                    let data = try Data(contentsOf: staged.progressURL)
                    guard cursor.current else { throw SettingsUnavailable() }
                    try data.write(to: store.progressURL, options: cursor.present ? .atomic : .withoutOverwriting)
                }
                guard settings.current, stamp.status == .current else { throw SettingsUnavailable() }
                if merged != source.draft {
                    try staged.encoder.encode(merged).write(to: store.settingsURL,
                                                       options: settings.present ? .atomic : .withoutOverwriting)
                }
            } else {
                guard rename(stage.path, store.directory.path) == 0 else { throw SettingsUnavailable() }
            }
            let expected = plan.action == .copy ? plan.old : plan.local
            guard store.progressSnapshot() == expected, try original.savedPreferences() == source.original,
                  original.progressSnapshot() == plan.old, try original.matchesLibrary(stamp, device: device),
                  try original.readCommits() == commits else { throw SettingsUnavailable() }
        }
        guard stamp.status == .current, try store.savedPreferences() == source.saved else { throw SettingsUnavailable() }
        try store.bind(stamp)
        if source.saved != nil { store.requireSettings() }
        store.origin = source.legacy ? .local : source.origin
        return store
    }

    // Existing core clients explicitly pass the snapshot being committed.
    public static func open(_ stamp: LibraryStamp, device: String, legacy: URL,
                            preview: PreferenceSource) throws -> LocalStateStore {
        try commit(stamp, device: device, legacy: legacy, preview: preview)
    }

    // All mutation boundaries share the same witness as the settings file.
    // A late policy invalidates a pass even when the local draft never changed.
    struct PolicyRevision: Sendable {
        let local: FileRevision
        let fallback: FileRevision?
        let permitted: Bool
        var current: Bool { permitted && local.current && (fallback?.current ?? true) }
    }

    var policyRevision: PolicyRevision {
        let local = preferenceRevision
        let denied = PolicyRevision(local: local, fallback: nil, permitted: false)
        switch opening?.origin ?? origin {
        case .pending, .legacy, .unrelated: return denied
        case .cache:
            guard let stamp = try? identity() else { return denied }
            let old = LibraryLayout(root: URL(fileURLWithPath: stamp.path)).legacyDirectory.appendingPathComponent(directory.lastPathComponent)
            let prior = LocalStateStore(directory: old)
            // The absence of a policy depends on the whole cache layout.
            // A journal can reappear before settings during a staged restore.
            let revision = FileRevision(old, directory: true)
            guard revision.present, (try? prior.legacyCacheOnly()) == true,
                  !UserDefaults.standard.bool(forKey: prior.settingsKey) else { return denied }
            return PolicyRevision(local: local, fallback: revision, permitted: true)
        default: return PolicyRevision(local: local, fallback: nil, permitted: true)
        }
    }

    public func checkPolicy() throws {
        guard policyRevision.current else { throw SettingsUnavailable() }
    }

    // Both ends of a query check the same live library, including the
    // interval after a swap but before the next UI refresh. Offline retains
    // access to the previously confirmed local snapshot.
    static func isScoped(_ local: URL) -> Bool {
        local.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "bound-v1"
    }

    public static func readable(_ local: URL) -> Bool {
        guard isScoped(local) else { return true }
        guard let saved = try? LocalStateStore(directory: local).identity(),
              saved.directory.path == local.deletingLastPathComponent().path else { return false }
        return saved.status != .replaced
    }

    private var approvalsURL: URL { directory.appendingPathComponent("approvals.json") }
    public var approvals: Set<String> {
        guard let data = try? Data(contentsOf: approvalsURL) else { return [] }
        return (try? decoder.decode(Set<String>.self, from: data)) ?? []
    }

    public func approve(_ item: AttachmentRef, at url: URL) throws {
        let safe = url.standardizedFileURL
        let props = try safe.resourceValues(forKeys: [.isRegularFileKey,.fileSizeKey])
        guard !item.needsConfirmation, item.name == safe.lastPathComponent, !Redactor.isSensitivePath(safe.path),
              props.isRegularFile == true, (props.fileSize ?? Int.max) <= 32 << 20,
              safe.path == safe.resolvingSymlinksInPath().path else { throw StorageError.unsafe }
        let bytes = try Data(contentsOf: safe)
        var records = approvals
        records.insert(SHA256Hex.hash(string: item.id + safe.path))
        records.insert(SHA256Hex.hash(data: bytes) + item.id)
        try encoder.encode(records).write(to: approvalsURL, options: .atomic)
    }

    private var settingsURL: URL { directory.appendingPathComponent("settings.json") }
    private var progressURL: URL { directory.appendingPathComponent("progress.json") }

    // Pin a revision when queued. Check metadata and access at mutation
    // boundaries, without decoding the settings JSON for every session.
    struct FileRevision: Sendable {
        private enum Entry: Equatable, Sendable {
            case missing, file(dev_t, ino_t, off_t, Int, Int)
        }
        private let url: URL
        private let entry: Entry?

        private let directory: Bool
        private static func inspect(_ url: URL, directory: Bool) -> Entry? {
            var info = stat()
            if lstat(url.path, &info) != 0 {
                guard errno == ENOENT else { return nil }
                let placeholder = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
                return lstat(placeholder.path, &info) != 0 && errno == ENOENT ? .missing : nil
            }
            guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG), info.st_flags & UInt32(SF_DATALESS) == 0,
                  access(url.path, directory ? R_OK | X_OK : R_OK) == 0 else { return nil }
            return .file(info.st_dev, info.st_ino, info.st_size, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec)
        }
        init(_ url: URL, directory: Bool = false) {
            self.url = url
            self.directory = directory
            entry = Self.inspect(url, directory: directory)
        }
        var present: Bool { entry != .missing }
        var current: Bool { entry != nil && entry == Self.inspect(url, directory: directory) }
    }

    var preferenceRevision: FileRevision { FileRevision(settingsURL) }
    private var settingsKey: String { "settings.v1." + SHA256Hex.hash(string: directory.standardizedFileURL.path) }

    // Keep the fact of a previous save outside the directory that might go
    // missing. Never cache the contents of a permission or its exclusions here.
    public func requireSettings() {
        let key = settingsKey
        if !UserDefaults.standard.bool(forKey: key) { UserDefaults.standard.set(true, forKey: key) }
    }

    public func checkBindingPreferences(_ saved: LibraryPreferences?) throws {
        if saved == nil && (hasArchiveState || UserDefaults.standard.bool(forKey: settingsKey)) { throw SettingsUnavailable() }
    }

    private var observedSettings = false

    public func savedPreferences() throws -> LibraryPreferences? {
        try queue.sync {
            let revision = preferenceRevision
            if !revision.present {
                guard !observedSettings, !UserDefaults.standard.bool(forKey: settingsKey) else { throw SettingsUnavailable() }
                return nil
            }
            observedSettings = true
            guard revision.current, let data = try? Data(contentsOf: settingsURL),
                  let prefs = try? decoder.decode(LibraryPreferences.self, from: data), revision.current else {
                throw SettingsUnavailable()
            }
            return prefs
        }
    }

    // For display only. No permission, mutation or cleanup decision uses these defaults.
    public func loadPreferences() -> LibraryPreferences {
        (try? savedPreferences()) ?? LibraryPreferences(deviceNameOverride: nil)
    }

    /// Writes the whole file in one go or not at all. Throws when the write fails, so a caller
    /// never takes in-memory settings as saved: a read-only or unreachable library keeps the
    /// previous file, and a migration flag counts only once this write has succeeded.
    public func savePreferences(_ prefs: LibraryPreferences, replacing expected: LibraryPreferences?) throws {
        let revision = policyRevision
        guard revision.current, try savedPreferences() == expected else { throw SettingsUnavailable() }
        try savePreferences(prefs, revision: revision)
    }

    // Explicit whole-file replacement for setup and restore. Interactive edits
    // use replacing: and must first account for every existing exclusion.
    public func savePreferences(_ prefs: LibraryPreferences) throws {
        try savePreferences(prefs, revision: nil)
    }

    private func savePreferences(_ prefs: LibraryPreferences, revision: PolicyRevision?) throws {
        try queue.sync {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try encoder.encode(prefs)
            guard revision?.current != false else { throw SettingsUnavailable() }
            try data.write(to: settingsURL, options: revision?.local.present == false ? .withoutOverwriting : .atomic)
            observedSettings = true
            requireSettings()
        }
    }

    public func loadProgress() -> [String: SessionProgress] {
        guard let data = try? Data(contentsOf: progressURL),
              let list = try? decoder.decode([SessionProgress].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    public func saveProgress(_ progress: [String: SessionProgress]) {
        queue.sync { try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); try? encoder.encode(Array(progress.values).sorted { $0.sessionID < $1.sessionID }).write(to: progressURL, options: .atomic) }
    }

    private var commitsURL: URL { directory.appendingPathComponent("write-commits-v1.json") }

    public struct JournalUnavailable: LocalizedError {
        public var errorDescription: String? { "无法读写本机归档断点。请恢复断点文件和访问权限后重试。" }
    }

    // A missing journal is safe only until this store has used one. Keep this
    // fact across relaunches, including when the journal currently contains [].
    private var journalMarker: URL { directory.appendingPathComponent("write-commits-v1.known") }
    private var observedJournal = false

    private func readJournal(_ revision: FileRevision) throws -> [CommitRecord] {
        if !revision.present {
            var info = stat()
            guard !observedJournal, lstat(journalMarker.path, &info) != 0, errno == ENOENT else {
                throw JournalUnavailable()
            }
            return []
        }
        observedJournal = true
        guard revision.current, let data = try? Data(contentsOf: commitsURL),
              let records = try? decoder.decode([CommitRecord].self, from: data), revision.current,
              Set(records.map { $0.agent.rawValue + "/" + $0.folder }).count == records.count,
              records.allSatisfy({ $0.version > 0 && $0.version <= 99999999 && !$0.folder.isEmpty
                  && !$0.folder.contains("/") && $0.folder != "." && $0.folder != ".."
                  && $0.digest.utf8.count == 64 && $0.digest.allSatisfy(\.isHexDigit) }) else {
            throw JournalUnavailable()
        }
        return records
    }

    func readCommits() throws -> [CommitRecord] {
        try queue.sync { try readJournal(FileRevision(commitsURL)) }
    }

    // Read-only inspection for existing diagnostics. Writers use updateCommits
    // under the library's CommitLock and never derive writes from this fallback.
    func loadCommits() -> [CommitRecord] {
        queue.sync { (try? decode([CommitRecord].self, Data(contentsOf: commitsURL))) ?? [] }
    }

    func updateCommits(_ change: ([CommitRecord]) throws -> [CommitRecord]) throws {
        try queue.sync {
            let revision = FileRevision(commitsURL)
            let before = try readJournal(revision)
            let after = try change(before)
            guard !revision.present || before != after else { return }
            do {
                try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try encoder.encode(after.sorted { ($0.agent.rawValue, $0.folder, $0.version) < ($1.agent.rawValue, $1.folder, $1.version) })
                guard revision.current else { throw JournalUnavailable() }
                try data.write(to: commitsURL, options: revision.present ? .atomic : .withoutOverwriting)
                observedJournal = true
                var info = stat()
                if lstat(journalMarker.path, &info) != 0 {
                    guard errno == ENOENT else { throw JournalUnavailable() }
                    try Data().write(to: journalMarker, options: .withoutOverwriting)
                }
            } catch { throw JournalUnavailable() }
        }
    }

    func saveCommits(_ records: [CommitRecord]) throws {
        try updateCommits { _ in records }
    }

    private var pendingURL: URL { directory.appendingPathComponent("cleanup-pending-v1.json") }

    public enum PendingReadError: Error, Equatable { case unreadable }

    /// What this Mac moved out of session folders into its pending directory and has not
    /// deleted yet, each item as it was when moved. Throws when a file is there and cannot be
    /// read: the pass then knows of no item it may delete, and must not write over the record
    /// of the items it cannot see; a missing file is an empty list.
    func readPending() throws -> [PendingSession] {
        let revision = FileRevision(pendingURL)
        guard revision.present else { return [] }
        guard revision.current else { throw PendingReadError.unreadable }
        guard let data = try? Data(contentsOf: pendingURL),
              let list = try? decoder.decode([PendingSession].self, from: data) else { throw PendingReadError.unreadable }
        return list
    }

    /// Writes the record in one go or not at all. It is called before anything is moved, so it
    /// throws: a record that cannot be written moves nothing.
    func savePending(_ sessions: [PendingSession]) throws {
        try queue.sync {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try encoder.encode(sessions.sorted { ($0.agent.rawValue, $0.folder) < ($1.agent.rawValue, $1.folder) }).write(to: pendingURL, options: .atomic)
        }
    }

    private var blockedURL: URL { directory.appendingPathComponent("blocked-v1.json") }

    /// The blocked set could not be read. There is no file: nothing is known, which is fine.
    /// There is a file and it cannot be read or decoded (its path is taken by a folder, the
    /// disk is gone, the content is damaged): the pass cannot know which sessions to keep, and
    /// must not clean on the strength of the progress alone.
    public enum BlockedReadError: Error, Equatable { case unreadable }

    /// Sessions known to be unreadable in full, by archive identity. Throws when a file is
    /// there and cannot be read; a missing file is an empty set.
    public func readBlocked() throws -> [String: BlockedSession] {
        var info = stat()
        if lstat(blockedURL.path, &info) != 0 {
            if errno == ENOENT { return [:] }
            throw BlockedReadError.unreadable
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw BlockedReadError.unreadable }
        guard let data = try? Data(contentsOf: blockedURL),
              let list = try? decoder.decode([BlockedSession].self, from: data) else { throw BlockedReadError.unreadable }
        return Dictionary(list.map { ($0.archiveID, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    /// Sessions known to be unreadable in full, by archive identity. Reads as "none known"
    /// when the file is missing or cannot be read; a cleanup pass that must know uses
    /// `readBlocked()` and refuses to clean when the set cannot be read.
    public func loadBlocked() -> [String: BlockedSession] {
        (try? readBlocked()) ?? [:]
    }

    /// Writes the whole set in one go or not at all. False when the set could not be written:
    /// the caller then has to keep the sessions it wanted to record by other means.
    @discardableResult
    public func saveBlocked(_ blocked: [String: BlockedSession]) -> Bool {
        queue.sync {
            // Scanning can reconstruct a readable but malformed blocked set.
            // A denied or undownloaded file must not be replaced.
            guard FileRevision(blockedURL).current else { return false }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try encoder.encode(Array(blocked.values).sorted { $0.archiveID < $1.archiveID }).write(to: blockedURL, options: .atomic)
                return true
            } catch { return false }
        }
    }
}
