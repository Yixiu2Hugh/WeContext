// Sync and archive boundary regressions. Synthetic temporary libraries only; no real
// source, clipboard, configuration, profile or iCloud location is touched.
//
// From the project root:
//   d=$(mktemp -d /private/tmp/ws-final-sync.XXXXXX)
//   swift build -c release --scratch-path "$d" --product SelfCheck
//   swiftc -O -I "$d/release/Modules" -I Sources/CSQLite -I "$d/release/CZstd.build" \
//     SyncPolishTests/main.swift "$d/release"/{SyncCore,ImporterKit}.build/*.o \
//     "$d/release"/CZstd.build/{common,decompress}/*.o -lsqlite3 -o "$d/polish"
//   mkdir -p "$d/home"
//   HOME="$d/home" CFFIXED_USER_HOME="$d/home" "$d/polish"
//
// Verify both the timeline and every version through the live and staged directories.
// Run the same sequence in the isolated HOME and the system temporary directory.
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
func elapsed(_ start: Date) -> String { String(format: "%.4f", -start.timeIntervalSinceNow) }

let manager = FileManager.default
let dates = SyntheticFixture.fixedDates

struct Fixture {
    let home: URL
    let library: URL
    let state: LocalStateStore
    let source: URL
    let reader: ArchiveReader
    func run(_ range: HistoryRange = .week, now: Date = dates.now) -> ImportProgress {
        ImportCoordinator(libraryRoot: library, home: home, device: DeviceIdentity(id: "polish", name: "Polish"),
                          settings: LocalSettings(historyRange: range), state: state, onProgress: { _ in }).run(now: now)
    }
    func texts() -> [String] {
        guard let row = reader.summaries().first, let loaded = try? reader.load(sessionFolder: row.folder) else { return [] }
        return loaded.session.messages.map(\.text)
    }
    func versions() -> Int {
        guard let row = reader.summaries().first else { return 0 }
        return (try? manager.contentsOfDirectory(atPath: row.folder.appendingPathComponent("versions").path).count) ?? 0
    }
}

func workBuddyFixture(lines: [Data], base: URL = manager.temporaryDirectory) throws -> Fixture {
    let home = base.resolvingSymlinksInPath()
        .appendingPathComponent("ws-polish-" + UUID().uuidString, isDirectory: true)
    let folder = home.appendingPathComponent(".workbuddy/projects/demo", isDirectory: true)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    let source = folder.appendingPathComponent(UUID().uuidString + ".jsonl")
    try lines.reduce(into: Data()) { $0 += $1 }.write(to: source)
    let library = home.appendingPathComponent("library", isDirectory: true)
    return Fixture(home: home, library: library,
                   state: LocalStateStore(directory: home.appendingPathComponent("state")),
                   source: source, reader: ArchiveReader(layout: LibraryLayout(root: library)))
}

func line(_ id: String, _ text: String, _ date: Date?) throws -> Data {
    try SyntheticFixture.make(.workbuddy, id: id, text: text, date: date)
}

/// Order in which conversation.md numbers entries. The reader follows this order, and
/// HANDOFF.md cites these numbers, so it has to be the event order.
func documentOrder(_ fixture: Fixture) -> [String] {
    guard let row = fixture.reader.summaries().first else { return [] }
    let url = row.folder.appendingPathComponent(String(format: "versions/%08d/conversation.md", row.version))
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.components(separatedBy: "**[").dropFirst().map { entry in
        String(entry.prefix(60)).replacingOccurrences(of: "\n", with: " ")
    }
}

func remove(_ fixture: Fixture) { try? manager.removeItem(at: fixture.home) }

// MARK: - Range changes keep the timeline in event order

/// Widening pulls in events that sit earlier in time than what the narrow archive already held.
/// Before the fix those were appended after the retained ones, so widening and then narrowing
/// each rewrote the numbered order.
func rangeChangeKeepsTimelineOrder() throws {
    let home = manager.homeDirectoryForCurrentUser
    guard home.path == ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
          home.path == ProcessInfo.processInfo.environment["HOME"] else { throw Failure(message: "isolated HOME required") }
    let regular = try rangeSequence("HOME", base: home)
    let temporary = try rangeSequence("TEMP", base: manager.temporaryDirectory)
    check("HOME 与 TEMP 五轮的版本归属、指针、消息和清理结果完全一致", regular == temporary)
}

// Compare each version against the bytes and directory identity captured
// when it was the checked, readable current version. A rewrite is not a move.
struct PublishedVersion: Equatable {
    let device, inode: UInt64
    let files: [String:Data]
    init(_ directory: URL) throws {
        let attrs = try manager.attributesOfItem(atPath: directory.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              let volume = attrs[.systemNumber] as? NSNumber,
              let number = attrs[.systemFileNumber] as? NSNumber else { throw Failure(message:"missing version directory") }
        device = volume.uint64Value
        inode = number.uint64Value
        var snapshot = [String:Data]()
        for path in try manager.subpathsOfDirectory(atPath: directory.path) {
            let file = directory.appendingPathComponent(path)
            let type = try manager.attributesOfItem(atPath:file.path)[.type] as? FileAttributeType
            if type == .typeDirectory { snapshot[path + "/"] = Data() }
            else if type == .typeRegular { snapshot[path] = try Data(contentsOf:file) }
            else { throw Failure(message:"unexpected link or special file") }
        }
        files = snapshot
    }
}

func rangeSequence(_ location: String, base: URL) throws -> [String] {
    let fixture = try workBuddyFixture(lines: [
        try line("boundary", "七天内", Calendar.current.date(byAdding: .day, value: -7, to: dates.now)!.addingTimeInterval(3600)),
        try line("month", "一个月内", dates.now.addingTimeInterval(-20 * 86400)),
        try line("year", "一年内", dates.oneYearAgo.addingTimeInterval(3600)),
    ], base: base)
    defer { remove(fixture) }
    struct Pointer: Decodable { let version: Int; let digest: String }
    struct Pending: Decodable {
        struct Item: Decodable { let version: Int; let digest: String }
        let agent, folder, sessionID: String
        let versions: [Item]
    }
    var history = [Int:PublishedVersion](), trace = [String]()
    var v3Pointer: Data?
    func verify(_ result: ImportProgress, step: Int) throws -> Bool {
        let rows = fixture.reader.summaries()
        guard rows.count == 1, let row = rows.first else { throw Failure(message:"expected one session") }
        let current = try fixture.reader.load(sessionFolder:row.folder)
        let bytes = try Data(contentsOf:row.folder.appendingPathComponent("current.json"))
        let head = try JSONDecoder().decode(Pointer.self,from:bytes)
        let n = min(step,3), name = { (v:Int) in String(format:"%08d",v) }
        let live = row.folder.appendingPathComponent("versions")
        let aside = fixture.library.appendingPathComponent(".cleanup/polish/\(row.agent.rawValue)/\(row.folder.lastPathComponent)")
        let active = try manager.contentsOfDirectory(atPath:live.path).sorted()
        let moved = manager.fileExists(atPath:aside.path) ? try manager.contentsOfDirectory(atPath:aside.path).sorted() : []
        let version = try PublishedVersion(live.appendingPathComponent(name(n)))
        if step <= 3 { history[n] = version }
        if step == 3 { v3Pointer = bytes }
        let messages = current.session.messages.map(\.text)
        let observation = "step=\(step) head=\(head.version) live=\(active) pending=\(moved) staged=\(result.stagedVersions) deleted=\(result.deletedVersions) messages=\(messages)"
        let parent = fixture.reader.layout.agentDirectory(deviceID: "polish", deviceName: "Polish", agent: .workbuddy)
        let alias = parent.path != row.folder.deletingLastPathComponent().path
        print("OBSERVE \(location) alias=\(alias) \(observation)")
        trace.append(observation)
        guard result.phase == .completed, result.failedSessions.isEmpty,
              result.deletedVersions == 0, result.freedBytes == 0, result.expiredCount == 0, result.removedCopies == 0,
              result.importedThisRun == (step == 1 ? 1 : 0), result.updatedThisRun == ([2,3].contains(step) ? 1 : 0),
              result.stagedVersions == (step == 2 ? 1 : 0), active == (n == 1 ? [name(1)] : (2...n).map(name)),
              moved == (n == 1 ? [] : [name(1)]), (active + moved).sorted() == (1...n).map(name),
              !current.fallback, head.version == n, current.version == n, row.version == n,
              let manifest = version.files["manifest.json"], head.digest == SHA256Hex.hash(data:manifest),
              step < 3 || bytes == v3Pointer,
              messages == Array(["一年内","一个月内","七天内"].suffix(n)) else { return false }
        for v in 1...n {
            let root = v == 1 && n > 1 ? aside : live
            guard try PublishedVersion(root.appendingPathComponent(name(v))) == history[v] else { return false }
        }
        if n >= 2 {
            let record = fixture.home.appendingPathComponent("state/cleanup-pending-v1.json")
            let ledger = try JSONDecoder().decode([Pending].self,from:Data(contentsOf:record))
            guard ledger.count == 1, let entry = ledger.first, entry.folder == row.folder.lastPathComponent,
                  entry.agent == row.agent.rawValue, entry.sessionID == current.session.id,
                  entry.versions.count == 1, entry.versions[0].version == 1,
                  let first = history[1]?.files["manifest.json"],
                  entry.versions[0].digest == SHA256Hex.hash(data:first) else { return false }
        }
        return true
    }
    let first = fixture.run(.week)
    check("\(location) 首版可读且未清理",try verify(first, step:1))
    let week = fixture.texts()
    check("7 天只收范围内一条", week == ["七天内"], "\(week)")

    let second = fixture.run(.month)
    check("\(location) v1 原目录已移入待清区且账本匹配，v2 完整",try verify(second, step:2))
    let month = fixture.texts()
    check("扩到 1 个月按时间先后排列", month == ["一个月内", "七天内"], "\(month)")
    check("扩到 1 个月后文档编号与事件时间一致",
          documentOrder(fixture).first?.contains("一个月内") == true, "\(documentOrder(fixture))")

    let third = fixture.run(.year)
    check("\(location) v1/v2 完整，v3 为当前版本",try verify(third, step:3))
    let year = fixture.texts()
    check("扩到 1 年按时间先后排列", year == ["一年内", "一个月内", "七天内"], "\(year)")

    let narrowed = fixture.run(.week)
    check("缩回 7 天不新增版本", narrowed.updatedThisRun == 0 && narrowed.importedThisRun == 0, "\(narrowed)")
    check("缩回 7 天后已归档内容保留且顺序不变", fixture.texts() == ["一年内", "一个月内", "七天内"], "\(fixture.texts())")
    // week -> v1, month -> v2, year -> v3. Narrowing must not add a v4: the message set is unchanged.
    check("\(location) 缩回 7 天后仍有三个原版，v3 指针原样，无删除或新增",try verify(narrowed,step:4))

    let again = fixture.run(.week)
    check("重复归档完全无变化", again.parsedSessions == 0 && again.skippedUnchanged == 1
          && again.importedThisRun == 0 && again.updatedThisRun == 0, "\(again)")
    let stable = try verify(again, step:5)
    check("\(location) 重复归档后顺序、三个原版、账本与指针均稳定",
          fixture.texts() == ["一年内", "一个月内", "七天内"] && stable)
    return trace
}

/// A cancelled scan must stop between sessions, keep what it published, and let the next scan
/// finish the remainder without publishing a second version of anything.
func cancelThenResumePublishesEachSessionOnce() throws {
    let fixture = try workBuddyFixture(lines: (0..<60).map { try line("m\($0)", "正文 \($0)", dates.yesterday) })
    defer { remove(fixture) }
    let folder = fixture.source.deletingLastPathComponent()
    let extra = try (0..<120).map { index -> URL in
        let url = folder.appendingPathComponent("s\(index).jsonl")
        try (0..<80).map { try line("m\($0)", "会话 \(index) \($0)", dates.yesterday) }
            .reduce(into: Data()) { $0 += $1 }.write(to: url)
        return url
    }
    let job = ImportCoordinator(libraryRoot: fixture.library, home: fixture.home,
                                device: DeviceIdentity(id: "polish", name: "Polish"),
                                settings: LocalSettings(historyRange: .week), state: fixture.state, onProgress: { _ in })
    let finished = DispatchSemaphore(value: 0)
    let box = ProgressBox()
    DispatchQueue.global().async { box.value = job.run(now: dates.now); finished.signal() }
    let deadline = Date().addingTimeInterval(15)
    while fixture.reader.summaries().count < 12 && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    let publishedAtCancel = fixture.reader.summaries().count
    let requested = Date()
    job.cancel()
    let stopped = finished.wait(timeout: .now() + 15) == .success
    let cancelled = box.value
    // Cancellation is cooperative: the session in flight when cancel() arrives still finishes,
    // so a few more may be published after the sample was taken. Nothing may be re-published.
    let publishedAfterCancel = fixture.reader.summaries().count
    check("取消后阶段为 cancelled", stopped && cancelled?.phase == .cancelled, "phase=\(String(describing: cancelled?.phase))")
    check("取消在 5 秒内停下", stopped && Date().timeIntervalSince(requested) < 5,
          "elapsed=\(elapsed(requested))")
    check("取消后没有写完剩余会话", (cancelled?.completedSessions ?? 0) < 1 + extra.count,
          "completed=\(cancelled?.completedSessions ?? -1)")
    check("已发布的会话在取消后仍可读", publishedAtCancel > 0 && publishedAfterCancel >= publishedAtCancel
          && publishedAfterCancel < 1 + extra.count, "sampled=\(publishedAtCancel) rows=\(publishedAfterCancel)")

    let resumed = fixture.run()
    let rows = fixture.reader.summaries()
    let multiVersion = rows.filter {
        ((try? manager.contentsOfDirectory(atPath: $0.folder.appendingPathComponent("versions").path).count) ?? 0) != 1
    }
    check("续扫补完剩余会话且无失败", resumed.phase == .completed && resumed.failedSessions.isEmpty
          && rows.count == 1 + extra.count, "phase=\(resumed.phase) rows=\(rows.count) failed=\(resumed.failedSessions)")
    check("取消后续扫不产生重复版本", multiVersion.isEmpty, "bad=\(multiVersion.count)")
    check("续扫把已发布的会话按未变化跳过", resumed.skippedUnchanged == publishedAfterCancel
          && resumed.importedThisRun == rows.count - publishedAfterCancel,
          "skipped=\(resumed.skippedUnchanged) imported=\(resumed.importedThisRun) published=\(publishedAfterCancel)")
}

final class ProgressBox { var value: ImportProgress? }

// MARK: - A source that vanishes, reappears or is half written

func sourceVanishingMidScanKeepsArchiveConsistent() throws {
    let fixture = try workBuddyFixture(lines: (0..<400).map { try line("m\($0)", "正文 \($0)", dates.yesterday) })
    defer { remove(fixture) }
    let removed = RemovedFlag()
    let job = ImportCoordinator(libraryRoot: fixture.library, home: fixture.home,
                                device: DeviceIdentity(id: "polish", name: "Polish"),
                                settings: LocalSettings(historyRange: .week), state: fixture.state) { progress in
        // Remove the source after the list is built and before its body is read.
        if progress.phase == .importing, !removed.value {
            removed.value = true
            try? manager.removeItem(at: fixture.source)
        }
    }
    let result = job.run(now: dates.now)
    check("扫描中来源消失：不发布残档", fixture.reader.summaries().isEmpty, "rows=\(fixture.reader.summaries().count)")
    check("扫描中来源消失：不崩溃且计入失败", result.phase == .completed && !result.failedSessions.isEmpty,
          "phase=\(result.phase) failed=\(result.failedSessions)")
    check("扫描中来源消失：不留下版本目录",
          !manager.fileExists(atPath: fixture.library.appendingPathComponent(".staging/polish").path)
          || ((try? manager.contentsOfDirectory(atPath: fixture.library.appendingPathComponent(".staging/polish").path).isEmpty) ?? true),
          "staging=\(((try? manager.subpathsOfDirectory(atPath: fixture.library.path)) ?? []).filter { $0.contains(".staging") })")

    let saved = try (0..<3).map { try line("m\($0)", "重现 \($0)", dates.yesterday) }.reduce(into: Data()) { $0 += $1 }
    try saved.write(to: fixture.source)
    let again = fixture.run()
    check("来源重现后干净导入一次", again.importedThisRun == 1 && again.failedSessions.isEmpty
          && fixture.reader.summaries().count == 1 && fixture.versions() == 1,
          "imported=\(again.importedThisRun) rows=\(fixture.reader.summaries().count) versions=\(fixture.versions())")
    let repeatScan = fixture.run()
    check("重现后再扫为未变化", repeatScan.skippedUnchanged == 1 && repeatScan.updatedThisRun == 0, "\(repeatScan)")
}

final class RemovedFlag { var value = false }

func halfWrittenLineIsNotPublishedThenCompletesOnce() throws {
    var partial = try line("a", "半写", dates.yesterday)
    partial.removeLast()
    let fixture = try workBuddyFixture(lines: [partial])
    defer { remove(fixture) }
    let first = fixture.run()
    check("未写完的末行不发布为消息", first.phase == .completed && fixture.texts().isEmpty,
          "phase=\(first.phase) texts=\(fixture.texts())")

    try (partial + Data([10]) + (try line("b", "完整", dates.now))).write(to: fixture.source)
    let second = fixture.run()
    check("补完后一次导入两条", second.importedThisRun == 1 && second.updatedThisRun == 0
          && second.failedSessions.isEmpty && fixture.texts() == ["半写", "完整"], "\(second) \(fixture.texts())")
    let third = fixture.run()
    check("补完后再扫为未变化", third.skippedUnchanged == 1 && third.parsedSessions == 0, "\(third)")
}

func iCloudPlaceholderSourceIsSkippedUntilDownloaded() throws {
    let fixture = try workBuddyFixture(lines: [try line("a", "正文", dates.yesterday)])
    defer { remove(fixture) }
    let placeholder = fixture.source.deletingLastPathComponent()
        .appendingPathComponent("." + fixture.source.lastPathComponent + ".icloud")
    try manager.moveItem(at: fixture.source, to: placeholder)
    let evicted = fixture.run()
    check("来源是 .icloud 占位：不导入、不报失败", evicted.phase == .completed
          && evicted.totalSessions == 0 && evicted.failedSessions.isEmpty && fixture.reader.summaries().isEmpty,
          "phase=\(evicted.phase) total=\(evicted.totalSessions) failed=\(evicted.failedSessions)")
    try manager.moveItem(at: placeholder, to: fixture.source)
    let downloaded = fixture.run()
    check("占位下载完成后导入", downloaded.importedThisRun == 1 && downloaded.failedSessions.isEmpty, "\(downloaded)")
}

func evictedArchivePointerFallsBackAndDoesNotDuplicate() throws {
    let fixture = try workBuddyFixture(lines: [try line("a", "正文", dates.yesterday)])
    defer { remove(fixture) }
    _ = fixture.run()
    guard let row = fixture.reader.summaries().first else { check("首次归档", false); return }
    let current = row.folder.appendingPathComponent("current.json")
    let placeholder = row.folder.appendingPathComponent(".current.json.icloud")
    try manager.moveItem(at: current, to: placeholder)
    let loaded = try? fixture.reader.load(sessionFolder: row.folder)
    check("current.json 被逐出：回退到已在本机的版本", loaded?.fallback == true && loaded?.version == row.version,
          "loaded=\(loaded?.version ?? -1) fallback=\(loaded?.fallback ?? false)")
    let rescanned = fixture.run()
    // The pointer cannot be verified while it is evicted, so the scan refuses to publish over it.
    // The user is told that rather than a generic read/write failure, and is not told to suspect the disk.
    let reported = rescanned.failedSessions.first ?? ""
    check("current.json 被逐出：提示说明版本未完整到达并已保留原档",
          !rescanned.failedSessions.isEmpty && reported.contains("尚未完整到达") && reported.contains("已保留原档案"),
          "reported=\(reported)")
    check("current.json 被逐出：不误报为通用读写失败，也不泄露路径",
          !reported.contains("读取或写入失败") && !reported.contains(fixture.home.path), "reported=\(reported)")
    check("current.json 被逐出：重扫不产生重复版本", fixture.versions() == 1 && rescanned.updatedThisRun == 0,
          "versions=\(fixture.versions()) \(rescanned)")
    check("current.json 被逐出：列表仍可浏览", !fixture.reader.summaries().isEmpty,
          "rows=\(fixture.reader.summaries().count)")
    try manager.moveItem(at: placeholder, to: current)
    let restored = fixture.run()
    check("指针下载完成后失败消失且仍只有一个版本", restored.failedSessions.isEmpty
          && restored.updatedThisRun == 0 && fixture.versions() == 1, "\(restored) versions=\(fixture.versions())")
}

// MARK: - Range boundary and unknown time

func sevenDayBoundaryAndUnknownTime() throws {
    let boundary = Calendar.current.date(byAdding: .day, value: -7, to: dates.now)!
    let fixture = try workBuddyFixture(lines: [
        try line("before", "早一秒", boundary.addingTimeInterval(-1)),
        try line("exact", "恰好七天", boundary),
        try line("unknown", "未知时间", nil),
        try line("inside", "六天", boundary.addingTimeInterval(86400)),
        try line("future", "未来", dates.now.addingTimeInterval(3600)),
    ])
    defer { remove(fixture) }
    let result = fixture.run(.week)
    check("恰好 7 天算在内，早 1 秒、未来和未知时间排除",
          fixture.texts() == ["恰好七天", "六天"], "\(fixture.texts())")
    check("未知时间与范围外分别计数", result.skippedUnknownTime == 1 && result.skippedOutOfRange == 2,
          "unknown=\(result.skippedUnknownTime) outside=\(result.skippedOutOfRange)")
    // A day later the exact-boundary event is out of range and the future event has become eligible.
    // Archived content is never removed, so the first two stay and the third is added exactly once.
    let nextDay = fixture.run(.week, now: dates.now.addingTimeInterval(86400))
    check("滚动一天后旧档保留且新合格事件补入一次", fixture.texts() == ["恰好七天", "六天", "未来"]
          && nextDay.updatedThisRun == 1 && nextDay.importedThisRun == 0, "\(nextDay) \(fixture.texts())")
    check("滚动一天后旧档仍未被删除", fixture.reader.summaries().count == 1 && fixture.versions() == 2,
          "rows=\(fixture.reader.summaries().count) versions=\(fixture.versions())")
}

// MARK: - Unwritable library and empty sources

func readOnlyLibraryReportsFailureAndRecovers() throws {
    let fixture = try workBuddyFixture(lines: [try line("a", "正文", dates.yesterday)])
    defer { remove(fixture) }
    _ = fixture.run()
    let before = fixture.reader.summaries().first
    func setPermissions(_ root: URL, directory: Int, file: Int) throws {
        try manager.setAttributes([.posixPermissions: directory], ofItemAtPath: root.path)
        for sub in (try? manager.subpathsOfDirectory(atPath: root.path)) ?? [] {
            let url = root.appendingPathComponent(sub)
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            try? manager.setAttributes([.posixPermissions: isDirectory ? directory : file], ofItemAtPath: url.path)
        }
    }
    try setPermissions(fixture.library, directory: 0o555, file: 0o444)
    defer { try? setPermissions(fixture.library, directory: 0o755, file: 0o644) }

    let handle = try FileHandle(forWritingTo: fixture.source)
    try handle.seekToEnd()
    try handle.write(contentsOf: try line("z", "只读期追加", dates.now))
    try handle.close()
    let denied = fixture.run()
    let during = fixture.reader.summaries().first
    let readable = during.flatMap { try? fixture.reader.load(sessionFolder: $0.folder) }
    check("整库只读：报告失败而不是静默成功", !denied.failedSessions.isEmpty && denied.importedThisRun == 0
          && denied.updatedThisRun == 0, "failed=\(denied.failedSessions) imported=\(denied.importedThisRun) updated=\(denied.updatedThisRun)")
    check("整库只读：旧档仍可读且未被改动", before?.version == during?.version
          && readable?.version == before?.version && readable?.fallback == false,
          "before=\(before?.version ?? -1) during=\(during?.version ?? -1) readable=\(readable?.version ?? -1)")

    try setPermissions(fixture.library, directory: 0o755, file: 0o644)
    let recovered = fixture.run()
    let final = fixture.reader.summaries()
    check("恢复可写后补上更新且无重复版本", recovered.updatedThisRun == 1 && recovered.failedSessions.isEmpty
          && final.count == 1 && fixture.versions() == 2 && fixture.texts().contains("只读期追加"),
          "\(recovered) rows=\(final.count) versions=\(fixture.versions()) texts=\(fixture.texts())")
}

func emptySourcesCompleteAndLeaveLibraryBrowsable() throws {
    let fixture = try workBuddyFixture(lines: [try line("a", "正文", dates.yesterday)])
    defer { remove(fixture) }
    try manager.removeItem(at: fixture.source.deletingLastPathComponent())
    let result = fixture.run()
    check("空来源：扫描完成、候选为零、不报失败", result.phase == .completed && result.totalSessions == 0
          && result.failedSessions.isEmpty, "phase=\(result.phase) total=\(result.totalSessions)")
    check("空来源：资料库仍登记本机设备", !fixture.reader.devices().isEmpty, "\(fixture.reader.devices())")
}

// MARK: - Unchanged scans must not rewrite the archive

func unchangedScanRewritesNothing() throws {
    let fixture = try workBuddyFixture(lines: (0..<4).map { try line("m\($0)", "正文 \($0)", dates.yesterday) })
    defer { remove(fixture) }
    _ = fixture.run()
    func stamp(_ root: URL) -> [String: Date] {
        var result = [String: Date]()
        guard let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return result }
        for case let url as URL in enumerator {
            result[url.path] = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        return result
    }
    let progress = fixture.home.appendingPathComponent("state/progress.json")
    let progressBefore = try Data(contentsOf: progress)
    let before = stamp(fixture.library)
    var samples = [Double]()
    var last: ImportProgress?
    for _ in 0..<5 {
        let start = Date()
        let result = fixture.run()
        samples.append(-start.timeIntervalSinceNow)
        last = result
        check("无变化扫描不解析、不新增、不更新", result.parsedSessions == 0 && result.importedThisRun == 0
              && result.updatedThisRun == 0 && result.skippedUnchanged == 1, "\(result)")
    }
    let after = stamp(fixture.library)
    let touched = before.filter { after[$0.key] != $0.value }
    check("无变化扫描不改写资料库内任何文件", touched.isEmpty && before.count == after.count,
          "entries=\(before.count) touched=\(touched.keys.map { ($0 as NSString).lastPathComponent })")
    check("无变化扫描不重写 progress.json", progressBefore == (try Data(contentsOf: progress)))
    check("重复扫描后仍只有一个版本", fixture.versions() == 1, "versions=\(fixture.versions())")
    print("unchanged scan seconds:", samples.map { String(format: "%.4f", $0) }.joined(separator: " "), "last:", last.map { "skipped=\($0.skippedUnchanged)" } ?? "")
}

// MARK: - Run

do {
    try rangeChangeKeepsTimelineOrder()
    try cancelThenResumePublishesEachSessionOnce()
    try sourceVanishingMidScanKeepsArchiveConsistent()
    try halfWrittenLineIsNotPublishedThenCompletesOnce()
    try iCloudPlaceholderSourceIsSkippedUntilDownloaded()
    try evictedArchivePointerFallsBackAndDoesNotDuplicate()
    try sevenDayBoundaryAndUnknownTime()
    try readOnlyLibraryReportsFailureAndRecovers()
    try emptySourcesCompleteAndLeaveLibraryBrowsable()
    try unchangedScanRewritesNothing()
} catch {
    print("ERROR", error)
    exit(2)
}
print("passed=\(passed) failed=\(failed)")
exit(failed == 0 ? 0 : 1)
