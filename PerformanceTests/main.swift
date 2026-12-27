import Foundation
import SyncCore
import ImporterKit

func elapsed(_ start: Date) -> String { String(format: "%.3f", -start.timeIntervalSinceNow) }
// Two complete, independently published versions of the same session. The first is
// the original tree saved before the scan, the second comes from the new publication.
// This library has its own current pointer, cache and index. Do not run cleanup here.
func checkDualVersion(home: URL, row: SessionSummary, expected: ArchivedSession) throws {
    let fm = FileManager.default
    // Directory enumeration may return /private/var even when Foundation's
    // temporary directory resolves to /var. Build the exact same absolute ID.
    let dual = home.appendingPathComponent("dual")
    guard let physical = realpath(dual.path, nil) else { throw CocoaError(.fileReadUnknown) }
    defer { free(physical) }
    let layout = LibraryLayout(root: URL(fileURLWithFileSystemRepresentation: physical, isDirectory: true, relativeTo: nil))
    let reader = ArchiveReader(layout: layout)
    let folder = layout.sessionDirectory(deviceID: row.deviceID, deviceName: row.deviceName,
                                         agent: row.agent, folderName: row.folder.lastPathComponent)
    let local = home.appendingPathComponent("dual-local")
    let cache = try LibraryCache(directory: local)
    let index = try SearchIndex(url: local.appendingPathComponent("index.sqlite"))
    func refresh() throws {
        try cache.refresh(reader: reader, index: index) { _ in }
    }
    let original = try reader.load(sessionFolder: folder)
    precondition(original.version == 1 && !original.fallback && original.session.id == expected.id)
    let version = "versions/00000002"
    try fm.copyItem(at: row.folder.appendingPathComponent(version), to: folder.appendingPathComponent(version))
    let current = folder.appendingPathComponent("current.json")
    try Data(contentsOf: row.folder.appendingPathComponent("current.json")).write(to: current, options: .atomic)
    let versions = try fm.contentsOfDirectory(atPath: folder.appendingPathComponent("versions").path).sorted()
    precondition(versions == ["00000001", "00000002"])
    let second = try reader.load(sessionFolder: folder)
    precondition(second.version == 2 && !second.fallback && second.session == expected && second.session != original.session)
    try refresh()
    let row = try cache.snapshot().first { $0.id == folder.path }!
    precondition(row.version == 2)
    let missing = folder.appendingPathComponent("versions/00000002/events/session.json")
    let bytes = try Data(contentsOf: missing)
    try fm.removeItem(at: missing)
    let fallback = try reader.load(sessionFolder: row.folder)
    try refresh()
    let retained = try cache.load(row)
    precondition(fallback.version == 1 && fallback.fallback && retained.version == 2)
    precondition(fallback.session == original.session && retained.session == expected)
    try bytes.write(to: missing)
    try refresh()
    let recovered = try cache.snapshot().first { $0.id == row.id }
    precondition(recovered?.status == "本地可读")
    let cold = try reader.load(sessionFolder: folder)
    precondition(!cold.fallback && cold.version == 2 && cold.session == expected)
    print("dual versions: fallback v1, cache v2 and cold recovery passed")
}

func run() throws {
    let fm = FileManager.default
    // Optional isolated, physical fixture base. Preserve the standard temporary default.
    let base = ProcessInfo.processInfo.environment["PERF_FIXTURE_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    let home = (base ?? fm.temporaryDirectory).resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let library = home.appendingPathComponent("library")
    let local = home.appendingPathComponent("local")
    let reader = ArchiveReader(layout: LibraryLayout(root: library))
    let dates = SyntheticFixture.fixedDates
    var changed = [URL]()
    for i in 0..<200 {
        let agent: AgentSource = i < 100 ? .workbuddy : .codex
        let folder = home.appendingPathComponent(i < 100 ? ".workbuddy/projects/demo" : ".codex/sessions")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent((i < 100 ? "" : "rollout-2026-12-18T12-00-00-") + UUID().uuidString + ".jsonl")
        var data = Data()
        for n in 0..<(i % 50 == 0 ? 300 : 4) {
            data += try SyntheticFixture.make(agent, id: "m-\(n)", text: "<system-reminder>hiddenprobe</system-reminder>\n可见测试 \(i) \(n)", date: dates.yesterday.addingTimeInterval(Double(n+i)))
        }
        try data.write(to: path)
        if i < 3 { changed.append(path) }
        if i >= 100 && i % 5 == 0 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["zstd","-q","--rm",path.path]
            try p.run(); p.waitUntilExit()
            precondition(p.terminationStatus == 0)
        }
    }
    func scan(_ expected: Int) {
        let t = Date()
        let job = ImportCoordinator(libraryRoot: library, home: home, device: DeviceIdentity(id: "one", name: "test"),
            settings: LocalSettings(), state: LocalStateStore(directory: local)) { _ in }
        let r = job.run(now: dates.now)
        print("scan", elapsed(t), "parsed", r.parsedSessions, "skipped", r.skippedUnchanged, "created", r.importedThisRun, "updated", r.updatedThisRun, "failed", r.failedSessions.count)
        precondition(r.parsedSessions == expected && r.failedSessions.isEmpty && r.skippedUnchanged == 200-expected)
    }
    scan(200)
    let cache = try LibraryCache(directory: local)
    let index = try SearchIndex(url: local.appendingPathComponent("index-visible-102.sqlite"))
    func refresh() throws {
        let start = Date()
        var count = 0
        try cache.refresh(reader: reader, index: index) { rows in
            if count == 0 { print("first", rows.count, elapsed(start)) }
            count += 1
            precondition(!rows.contains { $0.title.contains("hiddenprobe") || $0.preview.contains("hiddenprobe") })
        }
        print("refresh", elapsed(start), "callbacks", count)
    }
    try refresh()
    let t = Date()
    let rows = try LibraryCache(directory: local).snapshot()
    print("restart", rows.count, elapsed(t))
    precondition(rows.count == 200)
    let baseline = Date()
    let other = try SearchIndex(url: local.appendingPathComponent("baseline.sqlite"))
    for row in reader.summaries() {
        try other.replace(session: reader.load(sessionFolder: row.folder).session, deviceID: row.deviceID, folderPath: row.id)
    }
    print("full reload and reindex", elapsed(baseline))
    func stamps() throws -> [String: Date] {
        let dir = local.appendingPathComponent("visible-102")
        return try Dictionary(uniqueKeysWithValues: fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).map {
            ($0.lastPathComponent, try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!)
        })
    }
    let progress = local.appendingPathComponent("progress.json")
    var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: progress)) as! [[String:Any]]
    for i in legacy.indices {
        legacy[i]["sourceStamp"] = nil
        legacy[i]["publishedStamp"] = nil
    }
    try JSONSerialization.data(withJSONObject: legacy).write(to: progress)
    print("migrate old progress")
    scan(0)
    let beforeScan = try Data(contentsOf: progress)
    let initial = try stamps()
    scan(0)
    try refresh()
    let stable = try stamps()
    let afterScan = try Data(contentsOf: progress)
    precondition(initial == stable && beforeScan == afterScan)
    // Freeze genuine v1 publications before the normal scan converges to a single version.
    try fm.copyItem(at: library, to: home.appendingPathComponent("dual"))
    for url in changed {
        try (Data(contentsOf: url) + SyntheticFixture.make(.workbuddy, id: "extra", text: "增量验证", date: dates.now)).write(to: url)
    }
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { scan(3); try! refresh(); done.signal() }
    var reads = 0, worst = 0.0
    repeat {
        let start = Date()
        let detail = try cache.load(rows.last!)
        let hits = try index.search(SearchQuery(text: "可见测试"), limit: 10)
        precondition(!detail.session.messages.isEmpty && hits.count == 10)
        reads += 1
        worst = max(worst, -start.timeIntervalSinceNow)
    } while done.wait(timeout: .now() + 0.002) == .timedOut
    let diff = try stamps().filter { initial[$0.key] != $0.value && $0.key != "catalog.json" }
    print("body writes", diff.count, "concurrent reads", reads, "max seconds", worst)
    precondition(diff.count == 3)
    let hits = try index.search(SearchQuery(text: "增量验证"))
    let hidden = try index.search(SearchQuery(text: "hiddenprobe"))
    precondition(hits.count == 3 && hidden.isEmpty)
    let row = try cache.snapshot().first { $0.version == 2 }!
    let versions = try fm.contentsOfDirectory(atPath: row.folder.appendingPathComponent("versions").path)
    precondition(versions == ["00000002"])
    let expected = try reader.load(sessionFolder: row.folder)
    precondition(expected.version == 2 && !expected.fallback)
    try checkDualVersion(home: home, row: row, expected: expected.session)

    let missing = row.folder.appendingPathComponent("versions/00000002/events/session.json")
    let bytes = try Data(contentsOf: missing)
    try fm.removeItem(at: missing)
    let unavailable = try? reader.load(sessionFolder: row.folder)
    let fast = try? reader.loadTranscriptFirst(sessionFolder: row.folder)
    precondition(unavailable == nil && fast == nil)
    try refresh()
    let cachedRow = try cache.snapshot().first { $0.id == row.id }!
    let retained = try cache.load(cachedRow)
    precondition(cachedRow.status == "本机缓存" && retained.fallback && retained.version == 2 && retained.session == expected.session)
    try bytes.write(to: missing)
    try refresh()
    let recovered = try cache.snapshot().first { $0.id == row.id }
    precondition(recovered?.status == "本地可读")
    let cold = try reader.load(sessionFolder: row.folder)
    let recoveredFast = try reader.loadTranscriptFirst(sessionFolder: row.folder)
    precondition(!cold.fallback && cold.version == 2 && cold.session == expected.session)
    precondition(!recoveredFast.fallback && recoveredFast.version == 2 && recoveredFast.session == expected.session)
    print("single version: cold unavailable, cache v2 and cold recovery passed")
    let snapshot = try stamps()
    let rebuilt = try SearchIndex(url: local.appendingPathComponent("rebuilt.sqlite"))
    try cache.refresh(reader: reader, index: rebuilt) { _ in }
    let post = try stamps()
    let restored = try rebuilt.search(SearchQuery(text: "增量验证"))
    precondition(snapshot == post && restored.count == 3)
    print("index recovery without body writes passed")
}
setbuf(stdout, nil)
do { try run() } catch { print(error); exit(1) }
