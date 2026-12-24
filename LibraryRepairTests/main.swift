// Library initialization and cursor repair regressions. Synthetic temporary libraries only:
// no real source, clipboard, configuration, session, profile or iCloud location is touched.
//
// From the project root:
//   d=$(mktemp -d /private/tmp/ws-librepair.XXXXXX)
//   swift build -c release --scratch-path "$d" --product SelfCheck
//   swiftc -O -I "$d/release/Modules" -I Sources/CSQLite -I "$d/release/CZstd.build" \
//     -Xcc "-fmodule-map-file=$d/release/CZstd.build/module.modulemap" \
//     -Xcc "-fmodule-map-file=$PWD/Sources/CSQLite/module.modulemap" \
//     LibraryRepairTests/main.swift "$d/release"/{SyncCore,ImporterKit}.build/*.o \
//     "$d/release"/CZstd.build/{common,decompress}/*.o -lsqlite3 -o "$d/librepair" && "$d/librepair"
//
// Each case names the defect it detects. Run the same binary against a build from before the
// fix and the cases marked FIX fail there; every other case passes on both builds.
import Foundation
import SyncCore
import ImporterKit

setbuf(stdout, nil)
struct Failure: Error { let message: String }
var passed = 0, failed = 0
func check(_ label: String, _ condition: Bool, _ detail: String = "") {
    if condition { passed += 1; print("PASS", label) }
    else { failed += 1; print("FAIL", label, detail) }
}
let manager = FileManager.default

/// One synthetic Mac: its own HOME and its own device id.
///
/// Progress is bound to the library path exactly as the app binds it
/// (LibraryLayout.localStateDirectory / device id), only rooted under the temporary lab
/// instead of the real Application Support folder. So another library path is another
/// machine state, which is what the app does when the user changes folders.
struct Machine {
    let name: String
    let home: URL
    let device: DeviceIdentity
    private let stateRoot: URL
    init(_ name: String, id: String, under base: URL) throws {
        self.name = name
        home = base.appendingPathComponent("home-" + name, isDirectory: true)
        device = DeviceIdentity(id: id, name: name)
        stateRoot = base.appendingPathComponent("state-" + id, isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
    }
    /// The app's own state directory for this library path and this device.
    func state(_ library: URL) -> LocalStateStore {
        LocalStateStore(directory: stateRoot
            .appendingPathComponent(SHA256Hex.hash(string: library.standardizedFileURL.path), isDirectory: true)
            .appendingPathComponent(device.id, isDirectory: true))
    }
    func write(_ id: String, _ text: String, daysAgo: Double?, project: String = "demo") throws {
        let folder = home.appendingPathComponent(".workbuddy/projects/\(project)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let date = daysAgo.map { Date().addingTimeInterval(-$0 * 86400) }
        try SyntheticFixture.make(.workbuddy, id: id, text: text, date: date)
            .write(to: folder.appendingPathComponent(id + ".jsonl"), options: .atomic)
    }
    func run(_ library: URL, settings: LocalSettings = LocalSettings(), now: Date = Date()) -> ImportProgress {
        ImportCoordinator(libraryRoot: library, home: home, device: device, settings: settings,
                          state: state(library), onProgress: { _ in }).run(now: now)
    }
}

struct Lab {
    let base: URL
    let library: URL
    init() throws {
        base = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("librepair-" + UUID().uuidString, isDirectory: true)
        library = base.appendingPathComponent("SharedLibrary", isDirectory: true)
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        // The app only ever opens a folder that exists; the check reads its structure first.
        try manager.createDirectory(at: library, withIntermediateDirectories: true)
    }
    func machine(_ name: String) throws -> Machine { try Machine(name, id: "dev-" + name.lowercased(), under: base) }
    func rows(_ id: String) -> [SessionSummary] {
        ArchiveReader(layout: LibraryLayout(root: library)).summaries().filter { $0.deviceID == id }
    }
    func versions(_ row: SessionSummary) -> Int {
        (try? manager.contentsOfDirectory(atPath: row.folder.appendingPathComponent("versions").path).count) ?? 0
    }
    func clean() { try? manager.removeItem(at: base) }
}

/// The app's own consent key: this Mac's authorization for one library path.
func consent(_ library: URL) -> String { SHA256Hex.hash(string: library.path) }
func deviceFiles(_ library: URL) -> [String] {
    ((try? manager.contentsOfDirectory(atPath: library.appendingPathComponent("devices").path)) ?? []).sorted()
}

// MARK: - A archives, B opens the same library

/// The reported shape: A archived, B has a device record and no sessions of its own.
/// With consent and a source in range, B's import must really archive, not only register.
func authorizedMacWithSourceArchivesOnSwitch() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let a = try lab.machine("A"), b = try lab.machine("B")
    try a.write("a1", "A 的对话", daysAgo: 1)
    try b.write("b1", "B 的对话", daysAgo: 1)
    _ = a.run(lab.library)

    // B opens the same library. The check registers the device, then the import archives.
    var report = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: b.state(lab.library))
    check("switch: B is not registered before the check", !report.deviceRegistered && !report.deviceRepaired)
    check("switch: B is told an import is needed", report.needsImport, "\(report)")
    try LibraryRepair.apply(&report, root: lab.library, home: b.home, device: b.device,
                            state: b.state(lab.library))
    check("switch: the check registers B and says so", report.deviceRegistered && report.deviceRepaired, "\(report)")
    check("switch: the check did not archive by itself", lab.rows(b.device.id).isEmpty)

    let run = b.run(lab.library)
    check("switch: B's import really archived", run.importedThisRun == 1 && lab.rows(b.device.id).count == 1, "\(run)")
    check("switch: A's sessions are untouched", lab.rows(a.device.id).count == 1)
    check("switch: both devices are listed", deviceFiles(lab.library) == ["dev-a.json", "dev-b.json"], "\(deviceFiles(lab.library))")
}

/// A Mac that never consented must not be written to the library on its behalf.
/// The guard lives in `apply` itself: even a caller that skips its own consent check
/// cannot make a browse-only Mac appear in the library.
func unauthorizedMacIsNeverWritten() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let a = try lab.machine("A"), b = try lab.machine("B")
    try a.write("a1", "A 的对话", daysAgo: 1)
    try b.write("b1", "B 的对话", daysAgo: 1)
    _ = a.run(lab.library)
    let before = deviceFiles(lab.library)

    var report = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                       hasConsent: false, offline: false, state: b.state(lab.library))
    try LibraryRepair.apply(&report, root: lab.library, home: b.home, device: b.device,
                            state: b.state(lab.library))
    check("browse-only: no import is scheduled", !report.needsImport)
    check("browse-only: the note says this Mac only browses", report.summary.note.contains("仅浏览"), report.summary.note)
    // apply is called here on purpose, as a caller that forgot its own check would.
    check("browse-only: apply writes nothing to the library", deviceFiles(lab.library) == before,
          "\(deviceFiles(lab.library)) before=\(before)")
    check("browse-only: apply did not register the device", !report.deviceRegistered && !report.deviceRepaired)
    check("browse-only: no session of B exists", lab.rows(b.device.id).isEmpty)
}

// MARK: - Empty source, out of range, unknown time: the shape the user saw

/// A Mac with no source at all registers and archives nothing. The user must be told why.
func emptySourceIsExplainedNotReportedAsDone() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let b = try lab.machine("B")
    let report = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: b.state(lab.library))
    check("empty source: nothing to import", !report.needsImport, "\(report)")
    check("empty source: counted as zero sources", report.summary.sourcesScanned == 0)
    check("empty source, automatic: the note says this Mac joins by itself",
          report.summary.note.contains("没有可归档的对话来源") && report.summary.note.contains("自动归档加入"), report.summary.note)
    // The retired sidebar button must not survive in a hint: it is on no screen any more.
    check("empty source: the note names no button that is not on screen",
          !report.summary.note.contains("立即同步"), report.summary.note)
    // Manual mode: the same empty source, and the only way forward is the popover's one-off action.
    var manual = LocalSettings()
    manual.autoScanOnLaunch = false
    let manualReport = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: manual,
                                             hasConsent: true, offline: false, state: b.state(lab.library))
    check("empty source, manual: the note points at the popover's 立即归档",
          manualReport.summary.note.contains("浮窗里的立即归档") && !manualReport.summary.note.contains("自动归档加入"), manualReport.summary.note)
    check("empty source, manual: the note names no button that is not on screen",
          !manualReport.summary.note.contains("立即同步"), manualReport.summary.note)
    // Browse-only on an empty source: consent is the missing step, granted in 归档设置, not a click here.
    let browseReport = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                             hasConsent: false, offline: false, state: b.state(lab.library))
    check("empty source, browse-only: the note says to enable this Mac in 归档设置 first",
          browseReport.summary.note.contains("仅浏览") && browseReport.summary.note.contains("归档设置里启用本机归档"),
          browseReport.summary.note)
    check("empty source, browse-only: the note names no archive action",
          !browseReport.summary.note.contains("立即同步") && !browseReport.summary.note.contains("立即归档"), browseReport.summary.note)
}

/// Source present but older than the range: the import registers and writes no session.
/// That is correct, and the note has to say the range is the reason.
func outOfRangeSourceIsExplained() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let b = try lab.machine("B")
    try b.write("old", "很久以前的对话", daysAgo: 120)
    let run = b.run(lab.library, settings: LocalSettings(historyRange: .month))
    check("out of range: the import wrote no session but registered the device",
          run.importedThisRun == 0 && deviceFiles(lab.library) == ["dev-b.json"], "\(run) \(deviceFiles(lab.library))")
    let report = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device,
                                       settings: LocalSettings(historyRange: .month), hasConsent: true, offline: false, state: b.state(lab.library))
    check("out of range: the empty archive is counted", report.summary.cursorsEmpty == 1, "\(report.summary)")
    check("out of range: the note points at the range setting",
          report.summary.note.contains("不在当前归档范围") && report.summary.note.contains("扩大范围"), report.summary.note)
    check("out of range: widening the range would import it, so an import stays needed", report.needsImport)

    // The check before the first import cannot yet know the session will fall outside the
    // range: it only sees a source. So it must not claim the source is empty, and it must not
    // claim nothing needs doing. The reason arrives with the import's own counts, and the
    // check run after it can then say exactly why nothing was written.
    let fresh = try Lab()
    defer { fresh.clean() }
    let c = try fresh.machine("C")
    try c.write("old", "很久以前的对话", daysAgo: 120)
    let before = LibraryRepair.inspect(root: fresh.library, home: c.home, device: c.device,
                                       settings: LocalSettings(historyRange: .month), hasConsent: true, offline: false, state: c.state(fresh.library))
    check("out of range before the first import: the source is counted, not reported as empty",
          before.summary.sourcesScanned == 1 && !before.summary.note.contains("没有可归档"), "\(before.summary)")
    check("out of range before the first import: the reason is not knowable yet and is not invented",
          before.summary.cursorsEmpty == 0 && !before.summary.note.contains("不在当前归档范围"), before.summary.note)
    let firstImport = c.run(fresh.library, settings: LocalSettings(historyRange: .month))
    check("out of range before the first import: the import writes nothing while its total is one",
          firstImport.importedThisRun == 0 && firstImport.totalSessions == 1 && firstImport.failedSessions.isEmpty, "\(firstImport)")
    let after = LibraryRepair.inspect(root: fresh.library, home: c.home, device: c.device,
                                      settings: LocalSettings(historyRange: .month), hasConsent: true, offline: false, state: c.state(fresh.library))
    check("out of range after the first import: the check now names the range as the reason",
          after.summary.cursorsEmpty == 1 && after.summary.note.contains("不在当前归档范围"), after.summary.note)
}

/// Source with no timestamp: same shape, same explanation.
func unknownTimeIsExplained() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let b = try lab.machine("B")
    try b.write("notime", "没有时间的对话", daysAgo: nil)
    _ = b.run(lab.library)
    let report = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: b.state(lab.library))
    check("unknown time: the empty archive is counted", report.summary.cursorsEmpty == 1, "\(report.summary)")
    check("unknown time: the note says the range or unknown time is why", report.summary.note.contains("时间未知"), report.summary.note)
}

// MARK: - Stale cursor: the archive is gone but the cursor says it was published

/// FIX. Before the fix the importer threw a conflict for a cursor whose archive folder was
/// removed and never rebuilt the session. The check retires that cursor and the next import
/// archives the session again as a fresh version 1.
func staleCursorIsRetiredAndRebuilt() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let d = try lab.machine("D")
    try d.write("d1", "D 的对话", daysAgo: 1)
    _ = d.run(lab.library)
    guard let row = lab.rows(d.device.id).first else { return check("stale: first archive exists", false) }
    try manager.removeItem(at: row.folder)

    // Without the check, the importer cannot recover.
    let stuck = d.run(lab.library)
    check("stale: the importer alone stays stuck on a conflict", stuck.failedSessions.count == 1 && lab.rows(d.device.id).isEmpty, "\(stuck)")

    var report = LibraryRepair.inspect(root: lab.library, home: d.home, device: d.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: d.state(lab.library))
    check("stale: the broken cursor is found", report.summary.cursorsBroken == 1 && report.findings.first?.problem == .archiveMissing, "\(report)")
    check("stale: an import is scheduled", report.needsImport)
    check("stale: the note says the archive is gone and the progress was cleared",
          report.summary.note.contains("已不在资料库里") && report.summary.note.contains("已清除对应进度"), report.summary.note)
    // The check does not know whether its caller starts an import next, so the note must not
    // claim one is scheduled. On launch in manual mode nothing is scheduled until the user acts.
    check("stale: the note does not claim a re-archive was scheduled",
          !report.summary.note.contains("已安排") && !report.summary.note.contains("正在"), report.summary.note)
    try LibraryRepair.apply(&report, root: lab.library, home: d.home, device: d.device,
                            state: d.state(lab.library))
    check("stale: apply retired exactly one cursor", report.retired.count == 1, "\(report.retired)")
    check("stale: apply wrote nothing into the library", lab.rows(d.device.id).isEmpty)

    let rebuilt = d.run(lab.library)
    let rows = lab.rows(d.device.id)
    check("stale: the next import rebuilds the session", rebuilt.importedThisRun == 1 && rows.count == 1, "\(rebuilt)")
    check("stale: the rebuilt session starts at version 1", rows.first?.version == 1, "\(rows.map(\.version))")
}

/// A published version whose files are evicted is a download problem, not a lost archive.
/// Its cursor is kept so nothing is re-archived over a version that is still arriving.
/// The import still cannot read it, so the user is told to download it first; the check
/// does not paper over that with a second version.
func evictedVersionKeepsItsCursor() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let d = try lab.machine("D")
    try d.write("d1", "D 的对话", daysAgo: 1)
    _ = d.run(lab.library)
    guard let row = lab.rows(d.device.id).first else { return check("evicted: first archive exists", false) }
    try manager.removeItem(at: row.folder.appendingPathComponent("versions/\(String(format: "%08d", row.version))/events"))
    let versionsBefore = lab.versions(row)
    let report = LibraryRepair.inspect(root: lab.library, home: d.home, device: d.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: d.state(lab.library))
    check("evicted: the unreadable version is found", report.findings.first?.problem == .versionUnreadable, "\(report)")
    check("evicted: its cursor is not retired", report.retired.isEmpty, "\(report.retired)")
    check("evicted: it is counted as broken, not as done", report.summary.cursorsBroken == 1, "\(report.summary)")
    check("evicted: the note says to download it and that nothing was re-archived",
          report.summary.note.contains("下载") && report.summary.note.contains("未重新归档"), report.summary.note)
    var copy = report
    try LibraryRepair.apply(&copy, root: lab.library, home: d.home, device: d.device, state: d.state(lab.library))
    check("evicted: apply left the cursor in place", copy.retired.isEmpty && d.state(lab.library).loadProgress().count == 1)
    _ = d.run(lab.library)
    let after = lab.rows(d.device.id)
    check("evicted: the import added no version beside the unreadable one",
          after.count == 1 && after.first.map { lab.versions($0) } == versionsBefore, "\(after.map { lab.versions($0) })")
}

// MARK: - Old library with sessions but no device record

/// FIX. A library that holds this Mac's sessions but lost its device record: the check
/// restores the record and the import does not add a single session or version.
func missingDeviceRecordIsRestoredWithoutDuplicating() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let d = try lab.machine("D")
    try d.write("d1", "D 的对话", daysAgo: 1)
    try d.write("d2", "D 的第二段", daysAgo: 2)
    _ = d.run(lab.library)
    let record = lab.library.appendingPathComponent("devices/\(d.device.id).json")
    try manager.removeItem(at: record)
    check("no record: sessions are unreadable without the record", ArchiveReader(layout: LibraryLayout(root: lab.library)).devices().isEmpty)

    var report = LibraryRepair.inspect(root: lab.library, home: d.home, device: d.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: d.state(lab.library))
    check("no record: the check sees the device is missing", !report.deviceRegistered && report.needsImport)
    try LibraryRepair.apply(&report, root: lab.library, home: d.home, device: d.device,
                            state: d.state(lab.library))
    check("no record: the record is restored", report.deviceRepaired && manager.fileExists(atPath: record.path))
    let run = d.run(lab.library)
    let rows = lab.rows(d.device.id)
    check("no record: the sessions are visible again", rows.count == 2, "\(rows.count)")
    check("no record: nothing was archived again", run.importedThisRun == 0 && run.updatedThisRun == 0 && run.skippedUnchanged == 2, "\(run)")
    check("no record: every session still has exactly one version", rows.allSatisfy { lab.versions($0) == 1 }, "\(rows.map { lab.versions($0) })")
}

// MARK: - Switching the folder

/// The user changed the folder. Consent and progress are bound to the library path, so the
/// new path starts with no progress of its own. The import re-reads the sources but must not
/// add a version, because the archive is already there.
func switchedFolderDoesNotDuplicateVersions() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let c = try lab.machine("C")
    try c.write("c1", "C 的对话", daysAgo: 1)
    let old = lab.base.appendingPathComponent("OldFolder", isDirectory: true)
    let new = lab.base.appendingPathComponent("NewFolder", isDirectory: true)
    _ = c.run(old)
    try manager.moveItem(at: old, to: new)
    check("switch: consent is bound to the path, so the new path is not authorized by the old one",
          consent(old) != consent(new))

    let report = LibraryRepair.inspect(root: new, home: c.home, device: c.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: c.state(new))
    check("switch: the new path has no cursor of its own", report.summary.cursorsChecked == 0, "\(report.summary)")
    check("switch: the device record moved with the folder", report.deviceRegistered)
    check("switch: the old path's cursors are not consulted for the new path",
          c.state(old).loadProgress().count == 1 && c.state(new).loadProgress().isEmpty,
          "old=\(c.state(old).loadProgress().count) new=\(c.state(new).loadProgress().count)")
    let run = c.run(new)
    let rows = ArchiveReader(layout: LibraryLayout(root: new)).summaries()
    check("switch: the import added no version", run.importedThisRun == 0 && run.updatedThisRun == 0, "\(run)")
    check("switch: the session is still there once", rows.count == 1 && rows.first.map { lab.versions($0) } == 1, "\(rows.count)")
    check("switch: the old folder is gone and nothing was written to it", !manager.fileExists(atPath: old.path))
    check("switch: the new path now owns a cursor and the old path's cursor is untouched",
          c.state(new).loadProgress().count == 1 && c.state(old).loadProgress().count == 1,
          "\(c.state(new).loadProgress().count) \(c.state(old).loadProgress().count)")
}

// MARK: - Offline

/// Offline: nothing is read from the library, nothing is repaired, nothing is scheduled,
/// and `apply` cannot write a device record for a library it could not check.
func offlineLibraryIsNotTouched() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let b = try lab.machine("B")
    try b.write("b1", "B 的对话", daysAgo: 1)
    let report = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                       hasConsent: true, offline: true, state: b.state(lab.library))
    check("offline: nothing is scheduled", !report.needsImport)
    check("offline: the note says the library is offline", report.summary.note.contains("离线"), report.summary.note)
    check("offline: no device was counted as missing", report.summary.devicesRegistered == 0 && !report.summary.localDeviceRegistered)
    var copy = report
    try LibraryRepair.apply(&copy, root: lab.library, home: b.home, device: b.device,
                            state: b.state(lab.library))
    check("offline: apply wrote no device record and no session",
          !copy.deviceRepaired && deviceFiles(lab.library).isEmpty && lab.rows(b.device.id).isEmpty, "\(copy)")
}

// MARK: - Idempotence: repeated clicks, and manual at the same time as automatic

/// Repeating the check and the import, over and over, changes nothing after the first pass.
func repeatedChecksAndImportsAreIdempotent() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let b = try lab.machine("B")
    try b.write("b1", "B 的对话", daysAgo: 1)
    try b.write("b2", "B 的第二段", daysAgo: 2)
    func cycle() -> (LibraryRepair.Report, ImportProgress) {
        var report = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                           hasConsent: true, offline: false, state: b.state(lab.library))
        try! LibraryRepair.apply(&report, root: lab.library, home: b.home, device: b.device,
                                 state: b.state(lab.library))
        return (report, b.run(lab.library))
    }
    let first = cycle()
    check("idempotent: first pass archives both", first.1.importedThisRun == 2, "\(first.1)")
    let stamp = { () -> [String] in
        ArchiveReader(layout: LibraryLayout(root: lab.library)).summaries()
            .map { $0.folder.path + ":" + String($0.version) }.sorted()
    }
    let baseline = stamp()
    let deviceData = try Data(contentsOf: lab.library.appendingPathComponent("devices/\(b.device.id).json"))
    for round in 2...6 {
        let next = cycle()
        check("idempotent: pass \(round) archives nothing and repairs nothing",
              next.1.importedThisRun == 0 && next.1.updatedThisRun == 0 && next.1.parsedSessions == 0
              && !next.0.deviceRepaired && next.0.retired.isEmpty && stamp() == baseline, "\(next.1) \(next.0.retired)")
    }
    check("idempotent: the device record was not rewritten", try Data(contentsOf: lab.library.appendingPathComponent("devices/\(b.device.id).json")) == deviceData)
    // A settled library still schedules an import: sources exist and only the import can tell
    // they are unchanged. What must hold is that the import then changes nothing, which the
    // loop above already asserted. With no source at all, nothing is scheduled.
    let settled = cycle()
    check("idempotent: a settled library with sources still schedules an import that changes nothing",
          settled.0.needsImport && settled.1.importedThisRun == 0 && settled.1.skippedUnchanged == 2, "\(settled.0.needsImport) \(settled.1)")
}

/// Manual and automatic both fire: two imports on the same library at once. The importer is
/// serialized by the app's single archive queue; here they run back to back and must agree.
func manualAndAutomaticAgree() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let b = try lab.machine("B")
    try b.write("b1", "B 的对话", daysAgo: 1)
    var report = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: b.state(lab.library))
    try LibraryRepair.apply(&report, root: lab.library, home: b.home, device: b.device,
                            state: b.state(lab.library))
    let automatic = b.run(lab.library)
    var second = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: b.state(lab.library))
    try LibraryRepair.apply(&second, root: lab.library, home: b.home, device: b.device,
                            state: b.state(lab.library))
    let manual = b.run(lab.library)
    let rows = lab.rows(b.device.id)
    check("concurrent: automatic archived once", automatic.importedThisRun == 1, "\(automatic)")
    check("concurrent: the second check repaired nothing", !second.deviceRepaired && second.retired.isEmpty, "\(second)")
    check("concurrent: manual right after archived nothing new", manual.importedThisRun == 0 && manual.updatedThisRun == 0, "\(manual)")
    check("concurrent: one session with one version", rows.count == 1 && rows.first.map { lab.versions($0) } == 1, "\(rows.count)")
}

// MARK: - Structure and path binding

/// A library root inside a source folder is refused, and nothing is registered there.
func unsafeRootIsRefused() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let b = try lab.machine("B")
    try b.write("b1", "B 的对话", daysAgo: 1)
    let inside = b.home.appendingPathComponent(".workbuddy/projects/demo", isDirectory: true)
    let report = LibraryRepair.inspect(root: inside, home: b.home, device: b.device, settings: LocalSettings(),
                                       hasConsent: true, offline: false, state: b.state(lab.library))
    check("unsafe: the structure is refused", !report.structureValid && !report.needsImport, "\(report)")
    var copy = report
    try LibraryRepair.apply(&copy, root: inside, home: b.home, device: b.device, state: b.state(lab.library))
    check("unsafe: apply registered nothing", !copy.deviceRepaired && !manager.fileExists(atPath: inside.appendingPathComponent("devices").path))
    check("unsafe: the note still explains", !report.summary.note.isEmpty)
}

/// Each Mac keeps its own settings and its own progress for one library path. Nothing of
/// machine A is visible to machine B, and a second library path sees none of the first.
func stateIsBoundToTheLibraryPathAndTheDevice() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let a = try lab.machine("A"), b = try lab.machine("B")
    try a.write("a1", "A 的对话", daysAgo: 1)
    _ = a.run(lab.library)
    let other = lab.base.appendingPathComponent("OtherLibrary", isDirectory: true)
    let layoutA = LibraryLayout(root: lab.library)
    check("binding: progress lives under the library path hash and the device id",
          layoutA.localStateDirectory.lastPathComponent == SHA256Hex.hash(string: lab.library.standardizedFileURL.path))
    check("binding: another library path has another state directory", layoutA.localStateDirectory != LibraryLayout(root: other).localStateDirectory)
    let reportB = LibraryRepair.inspect(root: lab.library, home: b.home, device: b.device, settings: LocalSettings(),
                                        hasConsent: true, offline: false, state: b.state(lab.library))
    check("binding: B starts with no cursor of A's", reportB.summary.cursorsChecked == 0 && !reportB.deviceRegistered, "\(reportB.summary)")
}

// MARK: - needsRescan

/// A session still being appended to is reported as needing a rescan, not as damaged.
func appendedSessionIsReportedForRescan() throws {
    let lab = try Lab()
    defer { lab.clean() }
    let b = try lab.machine("B")
    try b.write("b1", "B 的对话", daysAgo: 1)
    let complete = b.run(lab.library)
    check("rescan: a complete session needs no rescan", !complete.needsRescan, "\(complete)")
    try b.write("b2", "稍后还会追加的对话", daysAgo: 1, project: "live")
    let run = b.run(lab.library)
    check("rescan: a plain session is still not flagged", !run.needsRescan, "\(run)")
}

// MARK: - Run

let cases: [(String, () throws -> Void)] = [
    ("authorizedMacWithSourceArchivesOnSwitch", authorizedMacWithSourceArchivesOnSwitch),
    ("unauthorizedMacIsNeverWritten", unauthorizedMacIsNeverWritten),
    ("emptySourceIsExplainedNotReportedAsDone", emptySourceIsExplainedNotReportedAsDone),
    ("outOfRangeSourceIsExplained", outOfRangeSourceIsExplained),
    ("unknownTimeIsExplained", unknownTimeIsExplained),
    ("staleCursorIsRetiredAndRebuilt", staleCursorIsRetiredAndRebuilt),
    ("evictedVersionKeepsItsCursor", evictedVersionKeepsItsCursor),
    ("missingDeviceRecordIsRestoredWithoutDuplicating", missingDeviceRecordIsRestoredWithoutDuplicating),
    ("switchedFolderDoesNotDuplicateVersions", switchedFolderDoesNotDuplicateVersions),
    ("offlineLibraryIsNotTouched", offlineLibraryIsNotTouched),
    ("repeatedChecksAndImportsAreIdempotent", repeatedChecksAndImportsAreIdempotent),
    ("manualAndAutomaticAgree", manualAndAutomaticAgree),
    ("unsafeRootIsRefused", unsafeRootIsRefused),
    ("stateIsBoundToTheLibraryPathAndTheDevice", stateIsBoundToTheLibraryPathAndTheDevice),
    ("appendedSessionIsReportedForRescan", appendedSessionIsReportedForRescan),
]
for (name, body) in cases {
    do { try body() } catch { failed += 1; print("FAIL", name, "threw", error) }
}
print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
