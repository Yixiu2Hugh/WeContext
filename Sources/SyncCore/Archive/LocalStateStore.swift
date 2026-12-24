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
        let raw = try? container.decodeIfPresent(RawSettings.self, forKey: .settings)
        let range = HistoryRange.safe(rawValue: raw?.historyRange)
        didResetRange = raw?.historyRange != range.rawValue
        settings = LocalSettings(
            historyRange: range,
            skipOriginDeleted: raw?.skipOriginDeleted ?? true,
            includeAttachments: raw?.includeAttachments ?? true,
            autoScanOnLaunch: raw?.autoScanOnLaunch ?? true
        )
        settings.includeAutomations = raw?.includeAutomations ?? false
        settings.includeSubagents = raw?.includeSubagents ?? false
        // Explicit migration: an absent or non-boolean value is old data and reads as "not
        // opted in" and "not migrated". A stored true/false is kept exactly as written.
        settings.syncInputFiles = raw?.syncInputFiles ?? false
        settings.syncOutputFiles = raw?.syncOutputFiles ?? false
        settings.fileSyncMigrated = raw?.fileSyncMigrated
        if !didResetRange, raw?.syncInputFiles != nil, raw?.syncOutputFiles != nil {
            settings.rollingRetention = raw?.rollingRetention
            if !settings.syncInputFiles { settings.clearInputCopies = raw?.clearInputCopies }
            if !settings.syncOutputFiles { settings.clearOutputCopies = raw?.clearOutputCopies }
        }
        deviceNameOverride = try container.decodeIfPresent(String.self, forKey: .deviceNameOverride)
        excludedProjectPaths = try container.decodeIfPresent([String].self, forKey: .excludedProjectPaths) ?? []
        excludedSessionIDs = try container.decodeIfPresent([String].self, forKey: .excludedSessionIDs) ?? []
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
    let directory: URL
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

    public func loadPreferences() -> LibraryPreferences {
        guard let data = try? Data(contentsOf: settingsURL),
              let prefs = try? decoder.decode(LibraryPreferences.self, from: data) else {
            return LibraryPreferences(deviceNameOverride: nil)
        }
        return prefs
    }

    /// Writes the whole file in one go or not at all. Throws when the write fails, so a caller
    /// never takes in-memory settings as saved: a read-only or unreachable library keeps the
    /// previous file, and a migration flag counts only once this write has succeeded.
    public func savePreferences(_ prefs: LibraryPreferences) throws {
        try queue.sync {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try encoder.encode(prefs).write(to: settingsURL, options: .atomic)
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

    /// The version directories writes of this Mac moved into session folders and did not yet
    /// name with the pointer. Reads as none when the file is missing or cannot be read: the
    /// writer refuses to build over a version directory no pointer explains either way.
    func loadCommits() -> [CommitRecord] {
        guard let data = try? Data(contentsOf: commitsURL) else { return [] }
        return (try? decoder.decode([CommitRecord].self, from: data)) ?? []
    }

    /// Written before a version directory is moved into its session folder, so it throws: a
    /// record that cannot be written refuses the commit.
    func saveCommits(_ records: [CommitRecord]) throws {
        try queue.sync {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try encoder.encode(records.sorted { ($0.agent.rawValue, $0.folder, $0.version) < ($1.agent.rawValue, $1.folder, $1.version) })
                .write(to: commitsURL, options: .atomic)
        }
    }

    private var pendingURL: URL { directory.appendingPathComponent("cleanup-pending-v1.json") }

    public enum PendingReadError: Error, Equatable { case unreadable }

    /// What this Mac moved out of session folders into its pending directory and has not
    /// deleted yet, each item as it was when moved. Throws when a file is there and cannot be
    /// read: the pass then knows of no item it may delete, and must not write over the record
    /// of the items it cannot see; a missing file is an empty list.
    func readPending() throws -> [PendingSession] {
        guard FileManager.default.fileExists(atPath: pendingURL.path) else { return [] }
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
        guard FileManager.default.fileExists(atPath: blockedURL.path) else { return [:] }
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
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try encoder.encode(Array(blocked.values).sorted { $0.archiveID < $1.archiveID }).write(to: blockedURL, options: .atomic)
                return true
            } catch { return false }
        }
    }
}
