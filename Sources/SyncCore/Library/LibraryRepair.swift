import Foundation
import ImporterKit

/// What one initialization check found. Every field is a fact about the library and this
/// Mac's own state; nothing here says "all done" unless the sources and the cursors agree.
public struct LibraryCheckSummary: Sendable, Hashable {
    /// Device records in the library that parse and whose file name matches their id.
    public let devicesRegistered: Int
    /// This Mac's own record exists.
    public let localDeviceRegistered: Bool
    /// Source snapshots on this Mac, counted the same way the importer counts them.
    public let sourcesScanned: Int
    /// Entries in this Mac's progress file for this library.
    public let cursorsChecked: Int
    /// Cursors that claim a published version whose archive is no longer readable.
    public let cursorsBroken: Int
    /// Cursors that are complete, but whose sessions fell outside the range or carry no time.
    public let cursorsEmpty: Int
    /// One line for the user. Empty when there is nothing they need to know.
    public let note: String

    public init(devicesRegistered: Int, localDeviceRegistered: Bool, sourcesScanned: Int,
                cursorsChecked: Int, cursorsBroken: Int, cursorsEmpty: Int, note: String) {
        self.devicesRegistered = devicesRegistered
        self.localDeviceRegistered = localDeviceRegistered
        self.sourcesScanned = sourcesScanned
        self.cursorsChecked = cursorsChecked
        self.cursorsBroken = cursorsBroken
        self.cursorsEmpty = cursorsEmpty
        self.note = note
    }
}

/// Pure diagnosis and repair for the moment a library is opened or re-synced. It never
/// archives a session: that stays with the import scheduler. It only reads the library,
/// reads this Mac's own state, and may write this Mac's own device record and progress.
public enum LibraryRepair {
    /// Why a cursor's archive is unreadable. The two are treated differently, because
    /// only one of them is safe to rebuild.
    public enum CursorProblem: Sendable, Hashable {
        /// The session folder is gone from this library. Nothing here can bring it back,
        /// so its cursor is retired and the next import archives the session afresh.
        case archiveMissing
        /// The folder is there but the published version cannot be read back. Its files may
        /// be evicted or still arriving from iCloud, where a copy may still exist, so the
        /// cursor is kept: rebuilding here could add a version beside the one still in transit.
        case versionUnreadable
    }

    public struct Finding: Sendable, Hashable {
        public var problem: CursorProblem
        public var sessionID: String
        public var source: AgentKind
        public var version: Int
        public var folderName: String
    }

    public struct Report: Sendable, Hashable {
        fileprivate var identity: LibraryStamp?
        public var structureValid: Bool
        public var deviceRegistered: Bool
        public var deviceRepaired: Bool
        public var summary: LibraryCheckSummary
        public var findings: [Finding]
        /// Progress keys retired by this check because their archive is gone.
        public var retired: [String]
        /// True when this Mac has consent, is online, and there is a reason to schedule an import.
        public var needsImport: Bool
        /// True only when this Mac consented and is online. `apply` writes nothing otherwise.
        public var authorized: Bool
    }

    /// Whether the library root can hold a device record and does not sit inside a source folder.
    public static func structureValid(root: URL, home: URL) -> Bool {
        guard root.isFileURL, root.path == root.resolvingSymlinksInPath().path,
              root.path != "/", root.path != home.resolvingSymlinksInPath().path else { return false }
        let protected = [".workbuddy", ".codex"].map { home.appendingPathComponent($0) } + ImporterKit.doubaoRoots(home: home)
        for source in protected {
            let path = source.resolvingSymlinksInPath().path
            if root.path == path || root.path.hasPrefix(path + "/") { return false }
        }
        return files.isWritableFile(atPath: root.path)
    }

    /// Device records that parse and whose file name matches the id inside.
    public static func deviceRecords(root: URL) -> [DeviceRecord] {
        ArchiveReader(layout: LibraryLayout(root: root)).devices()
    }

    /// Writes this Mac's own device record if it is missing or its name changed. This is the
    /// one public way to register a device without running an import, so the app never has
    /// to reach for the archive writer. It writes nothing else in the library.
    public static func registerDevice(_ device: DeviceIdentity, root: URL, home: URL,
                                      approvals: Set<String>) throws {
        try ArchiveWriter(layout: LibraryLayout(root: root), device: device, home: home,
                          approvals: approvals).register()
    }

    /// Source snapshots on this Mac under the importer's own path and symlink rules.
    public static func sourceCount(home: URL) -> Int {
        // Counted from the importer's own list, so the check and the import agree on what a source is.
        ImportCoordinator.importableSources(home: home).count
    }

    /// Cursors whose published version cannot be read back from the library.
    ///
    /// A cursor is only trusted when the archive it names still loads. Without that the
    /// importer throws a conflict on every later run and the session never comes back, which
    /// is how a Mac ends up with a device record and no sessions of its own.
    public static func brokenCursors(_ progress: [String: SessionProgress], root: URL,
                                     deviceID: String, deviceName: String) -> [Finding] {
        let layout = LibraryLayout(root: root)
        let reader = ArchiveReader(layout: layout)
        var findings = [Finding]()
        for (key, entry) in progress.sorted(by: { $0.key < $1.key }) {
            guard entry.version > 0, entry.folderName.hasPrefix("S") else { continue }
            let folder = layout.sessionDirectory(deviceID: deviceID, deviceName: deviceName,
                                                 agent: entry.source, folderName: entry.folderName)
            let safe = (try? checked(folder, under: root)) != nil
            guard safe, files.fileExists(atPath: folder.path) else {
                let problem: CursorProblem = safe && reader.confirmedMissing(folder) ? .archiveMissing : .versionUnreadable
                findings.append(Finding(problem: problem, sessionID: key, source: entry.source,
                                        version: entry.version, folderName: entry.folderName))
                continue
            }
            // Fast path: five lstat calls say whether the published version's core files are
            // all there. Only when one is missing is the session read back in full to tell
            // an evicted version from one the reader can still fall back from.
            if archiveStamp(folder, version: entry.version) != nil { continue }
            // The reader falls back to an older version on its own. Only a session that loads
            // nothing at all is one this Mac can no longer show.
            if (try? reader.loadOriginal(sessionFolder: folder)) == nil {
                findings.append(Finding(problem: .versionUnreadable, sessionID: key, source: entry.source,
                                        version: entry.version, folderName: entry.folderName))
            }
        }
        return findings
    }

    /// Retires cursors whose archive folder is gone, so the next import rebuilds those
    /// sessions. A version that is merely unreadable keeps its cursor. Returns the keys it
    /// removed. Nothing is written here; the caller saves the result.
    public static func retireMissingArchives(progress: inout [String: SessionProgress],
                                             findings: [Finding]) -> [String] {
        let gone = Set(findings.filter { $0.problem == .archiveMissing }.map(\.sessionID))
        guard !gone.isEmpty else { return [] }
        let removed = progress.keys.filter { gone.contains($0) }.sorted()
        for key in removed { progress.removeValue(forKey: key) }
        return removed
    }

    /// Cursors that are complete but hold no event, because every event was outside the range
    /// or carried no time. They are finished, not pending, and say why nothing was archived.
    public static func emptyArchives(progress: [String: SessionProgress]) -> Int {
        progress.values.filter { $0.version == 0 && $0.latestEligibleTime == nil && $0.skippedByType != true }.count
    }

    /// Reads the library and this Mac's state. Writes nothing.
    public static func inspect(root: URL, home: URL, device: DeviceIdentity, settings: LocalSettings,
                              hasConsent: Bool, offline: Bool, state: LocalStateStore,
                              sourceCount: Int? = nil, rebuildMissing: Bool = true) -> Report {
        let identity = LibraryLayout.stamp(root: root)
        let valid = identity != nil && structureValid(root: root, home: home)
        let records = valid && !offline ? deviceRecords(root: root) : []
        let registered = records.contains { $0.id == device.id }
        let sources = offline ? 0 : (sourceCount ?? (valid ? Self.sourceCount(home: home) : 0))
        let progress = state.loadProgress()
        let findings = valid && !offline ? brokenCursors(progress, root: root, deviceID: device.id, deviceName: device.name) : []
        var remaining = progress
        let retired = rebuildMissing ? retireMissingArchives(progress: &remaining, findings: findings) : []
        let empty = emptyArchives(progress: remaining)
        let unreadable = findings.filter { $0.problem == .versionUnreadable }.count
        let missing = retired.count
        var needs = !registered || sources > 0 || missing > 0
        if progress.isEmpty, sources == 0 { needs = false }
        let note = !rebuildMissing && findings.contains { $0.problem == .archiveMissing }
            ? "有会话已移出资料库，已保留归档进度。若要从本机来源恢复，请手动归档。"
            : describe(registered: registered, sources: sources, empty: empty,
                            broken: missing, unreadable: unreadable, hasConsent: hasConsent, offline: offline,
                            automatic: settings.autoScanOnLaunch)
        let summary = LibraryCheckSummary(devicesRegistered: records.count, localDeviceRegistered: registered,
                                         sourcesScanned: sources, cursorsChecked: remaining.count,
                                         cursorsBroken: findings.count, cursorsEmpty: empty, note: note)
        return Report(identity: identity, structureValid: valid, deviceRegistered: registered, deviceRepaired: false,
                      summary: summary, findings: findings, retired: retired,
                      needsImport: hasConsent && !offline && needs, authorized: hasConsent && !offline)
    }

    /// Applies what `inspect` found. Idempotent: a second call on a healthy library writes
    /// nothing. Only this Mac's device record and this Mac's progress file are written.
    /// A Mac that has not consented, or is offline, is left alone: `inspect` records that
    /// decision, so a caller that forgets to check consent still cannot write on its behalf.
    public static func apply(_ report: inout Report, root: URL, home: URL, device: DeviceIdentity,
                            state: LocalStateStore,
                            authorization: LibraryAuthorization? = nil,
                            register: ((DeviceIdentity) throws -> Void)? = nil) throws {
        guard report.structureValid, report.authorized else { return }
        guard let identity = report.identity, identity.belongs(to: root) else { throw StorageError.libraryChanged }
        let writes = LibraryAuthorization(root: root, parent: authorization ?? LibraryAuthorization(identity), state: state)
        _ = try writes.checkedPreferences(state)
        _ = try state.readCommits()
        guard writes.stamp == identity else { throw StorageError.libraryChanged }
        try writes.verify()
        if let saved = try state.identity(), saved != identity { throw StorageError.libraryChanged }
        if !report.deviceRegistered {
            if let register {
                try register(device)
            } else {
                try ArchiveWriter(layout: LibraryLayout(root: root, authorization: writes), device: device,
                                  home: home, approvals: state.approvals).register()
            }
            report.deviceRegistered = true
            report.deviceRepaired = true
            report.summary = LibraryCheckSummary(
                devicesRegistered: report.summary.devicesRegistered + 1, localDeviceRegistered: true,
                sourcesScanned: report.summary.sourcesScanned, cursorsChecked: report.summary.cursorsChecked,
                cursorsBroken: report.summary.cursorsBroken, cursorsEmpty: report.summary.cursorsEmpty, note: report.summary.note)
        }
        guard !report.retired.isEmpty else { return }
        var progress = state.loadProgress()
        let reader = ArchiveReader(layout: LibraryLayout(root: root))
        let confirmed = report.findings.filter { finding in
            guard finding.problem == .archiveMissing, let cursor = progress[finding.sessionID],
                  cursor.version == finding.version, cursor.folderName == finding.folderName, cursor.source == finding.source else { return false }
            return reader.confirmedMissing(reader.layout.sessionDirectory(deviceID: device.id, deviceName: device.name,
                                                                          agent: finding.source, folderName: finding.folderName))
        }
        let removed = retireMissingArchives(progress: &progress, findings: confirmed)
        guard !removed.isEmpty else { report.retired = []; return }
        try writes.verify()
        state.saveProgress(progress)
        report.retired = removed
        report.needsImport = true
    }

    /// The one line the popover shows. It states what was found and, when something is off,
    /// the next step, so "finished with nothing new" is never mistaken for "everything is synced".
    public static func describe(registered: Bool, sources: Int, empty: Int, broken: Int, unreadable: Int,
                                hasConsent: Bool, offline: Bool, automatic: Bool = true) -> String {
        if offline { return "资料库离线，本机记录和进度尚未核对。" }
        // Every line names a step the user can reach from where they read it, never a button that is not
        // on screen: the sidebar's「立即同步」is gone. Browse-only grants consent in 归档设置, manual
        // mode's one-off action is the popover's「立即归档」, automatic mode needs no click.
        if !hasConsent {
            return sources == 0
                ? "这台 Mac 仅浏览，不会加入本机对话。本机也没有可归档的对话来源；要加入，请先在归档设置里启用本机归档。"
                : "这台 Mac 仅浏览，不会加入本机对话。要加入，请先在归档设置里启用本机归档。"
        }
        // States what happened, never what the caller will do next. Whether a re-archive is
        // scheduled is the caller's decision: syncNow and scanAction start an import right
        // after this, while the silent check on launch in manual mode only retires the cursor
        // and waits for the user. One sentence has to be true in both cases.
        if broken > 0 { return "有 \(broken) 条本机会话的归档已不在资料库里，已清除对应进度，下次归档会重新写入。" }
        if unreadable > 0 { return "有 \(unreadable) 条本机会话的归档在这台 Mac 上读不完整，未重新归档以免重复。请在资料库里下载完整后再同步。" }
        if sources == 0 {
            return automatic
                ? "本机没有可归档的对话来源。安装或打开 AI 客户端产生对话后，这台 Mac 会自动归档加入。"
                : "本机没有可归档的对话来源。安装或打开 AI 客户端产生对话后，点浮窗里的立即归档即可加入。"
        }
        if empty > 0 {
            return "本机 \(empty) 个会话不在当前归档范围内（时间未知或早于范围），未写入资料库。可在归档设置里扩大范围。"
        }
        if !registered { return "已登记本机，本机对话尚未归档。" }
        return ""
    }
}
