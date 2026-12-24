import Foundation
import ImporterKit
import Darwin
import os

// Stage timing without touching the shared tree: the same internal calls ImportCoordinator.run()
// makes, in the same order, each wrapped in a timer. run() itself is also timed end to end so
// the two numbers can be checked against each other.

var stageTimes = [String: Double]()
var stageCalls = [String: Int]()
var stageWorst = [String: Double]()

func stage<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
    let start = DispatchTime.now()
    defer {
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        stageTimes[name, default: 0] += seconds
        stageCalls[name, default: 0] += 1
        stageWorst[name] = max(stageWorst[name] ?? 0, seconds)
    }
    return try body()
}

final class ProgressSink {
    var count = 0
    let probe: Probe
    init(_ probe: Probe) { self.probe = probe }
    func call(_ value: ImportProgress) { count += 1; probe.progress() }
}

struct World {
    let root: URL
    let home: URL
    let library: URL
    let local: URL
    let fixture: Fixture.Layout
    let results: JSONL
}

func makeWorld(label: String, count: Int) throws -> World {
    let suffix = ProcessInfo.processInfo.environment["SCANNER_PAIRED"] == "1" ? "paired" : UUID().uuidString
    let root = Settings.out.appendingPathComponent(label + "-" + suffix, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let fixture = try Fixture.build(home: home, count: count)
    return try siblingWorld(label, root: root, home: home, fixture: fixture, suffix: "")
}

/// A second library over the same read-only sources. Codex transcripts record their own
/// absolute folder, so two libraries are only byte-comparable when they share one home.
func siblingWorld(_ label: String, root: URL, home: URL, fixture: Fixture.Layout, suffix: String) throws -> World {
    let library = root.appendingPathComponent("library" + suffix, isDirectory: true)
    let local = root.appendingPathComponent("local" + suffix, isDirectory: true)
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    return World(root: root, home: home, library: library, local: local, fixture: fixture,
                 results: JSONL(Settings.out.appendingPathComponent("samples.jsonl")))
}

func coordinator(_ world: World, _ probe: Probe, library: URL? = nil, local: URL? = nil) -> (ImportCoordinator, ProgressSink) {
    let sink = ProgressSink(probe)
    let job = ImportCoordinator(libraryRoot: library ?? world.library, home: world.home, device: DeviceIdentity(id: "perf-device", name: "perf"),
                                settings: LocalSettings(historyRange: .month), state: LocalStateStore(directory: local ?? world.local)) { sink.call($0) }
    return (job, sink)
}

struct StagedTotals {
    var parsed = 0, imported = 0, updated = 0, skipped = 0, failed = 0
    var cancelled = false
}

/// The run() loop, step by step. Mirrors ImportCoordinator.run() and reports the same totals.
func stagedScan(now: Date, settings: LocalSettings, state: LocalStateStore, writer: ArchiveWriter, reader: ArchiveReader,
                stopAfter: Int? = nil) -> StagedTotals {
    var totals = StagedTotals()
    var progress = state.loadProgress()
    let authorizations = (try? json(writer.approvals.sorted())) ?? Data()
    let options = (try? json(settings)) ?? Data()
    try? writer.register()
    let list = stage("inventory") {
        ImporterKit.scanSources(home: writer.home, options: ScanOptions(includeDeleted: true, includeBackgroundAutomations: true))
            .filter { item in
                let path = item.fileURL.standardizedFileURL.path
                guard item.fileURL.resolvingSymlinksInPath().path == path else { return false }
                if item.source == .doubao || item.source == .doubaoWork {
                    let root = ImporterKit.doubaoRoots(home: writer.home)[item.source == .doubao ? 0 : 1]
                    return ([item.fileURL] + item.transcriptURLs).allSatisfy {
                        $0.standardizedFileURL.path.hasPrefix(root.path + "/") && $0.resolvingSymlinksInPath().path == $0.standardizedFileURL.path
                    }
                }
                return [".workbuddy/projects", ".codex/sessions", ".codex/archives", ".codex/archived_sessions"].contains {
                    path.hasPrefix(writer.home.appendingPathComponent($0).path + "/")
                }
            }.sorted { ($0.updatedAt ?? $0.modifiedAt ?? .distantPast) > ($1.updatedAt ?? $1.modifiedAt ?? .distantPast) }
    }
    for (index, snapshot) in list.enumerated() {
        if let stopAfter, index >= stopAfter { totals.cancelled = true; break }
        let agent: AgentKind = snapshot.source.archiveKind
        let key = SHA256Hex.hash(string: writer.device.id + "|" + snapshot.source.rawValue + "|" + snapshot.sessionID)
        let previous = progress[key]
        let name = previous?.folderName ?? "S-" + String(key.prefix(32))
        let folder = writer.layout.sessionDirectory(deviceID: writer.device.id, deviceName: writer.device.name, agent: agent, folderName: name)
        let fingerprint = stage("fingerprint") { SHA256Hex.hash(data: ((try? json(snapshot)) ?? Data()) + options) }
        let taskSource = agent == .doubao || agent == .doubaoWork
        let sourceStamp = stage("sourceStamp") {
            snapshot.transcriptURLs.compactMap { fileStamp($0) ?? (taskSource ? "missing" : nil) }.joined(separator: "/")
        }
        let archive = stage("archiveStamp") { archiveStamp(folder, version: previous?.version ?? 0) }
        if let previous, !previous.retry, previous.fingerprint == fingerprint, previous.sourceStamp == sourceStamp,
           previous.version == 0 || (previous.publishedStamp != nil && previous.publishedStamp == archive) {
            totals.skipped += 1
            continue
        }
        do {
            totals.parsed += 1
            let parsedSession = try stage("parse") { try ImporterKit.readSession(snapshot, contextText: TranscriptVisibility.userText) }
            let prior = try? stage("loadPrior") { try reader.loadOriginal(sessionFolder: folder) }
            let converted = stage("convert") {
                ImporterAdapter.convert(parsedSession, snapshot: snapshot, previous: prior?.session, device: writer.device,
                                        range: settings.historyRange, now: now, attachments: settings.includeAttachments, fileSync: settings.fileSync)
            }
            let before = prior?.version ?? 0
            if converted.latestEligibleTime != nil {
                let published = try stage("write") { try writer.write(converted.session, folder: folder, prior: prior) }
                if before == 0 { totals.imported += 1 } else if published.version != before { totals.updated += 1 }
                progress[key] = SessionProgress(sessionID: key, source: agent, folderName: name, version: published.version, fingerprint: fingerprint,
                                                skippedUnknownTimeCount: converted.unknown, skippedOld: converted.outside,
                                                retry: parsedSession.completeness != .complete || converted.hasFutureEvents,
                                                latestEligibleTime: converted.latestEligibleTime,
                                                sourceStamp: sourceStamp, publishedStamp: archiveStamp(folder, version: published.version))
            }
        } catch {
            totals.failed += 1
            if totals.failed <= 5 { print("    STAGED FAILED \(snapshot.source.rawValue) \(snapshot.sessionID.prefix(40)): \(error)") }
        }
    }
    if !totals.cancelled { stage("checkpoint") { state.saveProgress(progress) } }
    return totals
}

func cacheAndIndex(_ world: World) throws -> (LibraryCache, SearchIndex, ArchiveReader) {
    let cache = try LibraryCache(directory: world.local)
    let index = try SearchIndex(url: world.local.appendingPathComponent("index-visible-102.sqlite"))
    return (cache, index, ArchiveReader(layout: LibraryLayout(root: world.library)))
}

func refresh(_ cache: LibraryCache, _ index: SearchIndex, _ reader: ArchiveReader, _ probe: Probe, name: String) throws {
    try stage(name) {
        try cache.refresh(reader: reader, index: index) { _ in probe.progress() }
    }
}

/// Every stored version directory.
func versionCount(_ library: URL) -> Int {
    var total = 0
    if let enumerator = FileManager.default.enumerator(at: library, includingPropertiesForKeys: nil) {
        for case let url as URL in enumerator where url.lastPathComponent == "session.json" { total += 1 }
    }
    return total
}

/// Every archived file under the session folders, by relative path and content.
func libraryDigest(_ world: World) -> String {
    var lines = [String]()
    if let enumerator = FileManager.default.enumerator(at: world.library, includingPropertiesForKeys: nil) {
        for case let url as URL in enumerator {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, url.lastPathComponent != ".DS_Store" else { continue }
            let rel = url.path.replacingOccurrences(of: world.library.path + "/", with: "")
            guard !rel.hasPrefix("devices/") else { continue }
            guard let bytes = try? Data(contentsOf: url) else { fatalError("unreadable \(rel)") }
            lines.append(rel + " " + SHA256Hex.hash(data: bytes) + " " + String(info.st_size))
        }
    }
    return SHA256Hex.hash(data: Data(lines.sorted().joined(separator: "\n").utf8))
}

/// Content of every session's current version, independent of the library path and of how
/// many earlier versions a library happens to keep.
func contentDigest(_ world: World) -> (sessions: Int, versions: Int, digest: String) {
    var latest = [String: (Int, [String])]()
    var total = 0
    if let enumerator = FileManager.default.enumerator(at: world.library, includingPropertiesForKeys: nil) {
        for case let url as URL in enumerator {
            // manifest.json is left out: it carries the version number, which legitimately
            // differs between a library that has applied increments and a fresh one.
            guard ["session.json", "conversation.md", "HANDOFF.md"].contains(url.lastPathComponent) else { continue }
            total += url.lastPathComponent == "session.json" ? 1 : 0
            // <session>/versions/<nnnnnnnn>/(events/session.json | conversation.md | HANDOFF.md | manifest.json)
            let parts = url.path.split(separator: "/").map(String.init)
            guard let marker = parts.lastIndex(of: "versions"), marker >= 1, marker + 1 < parts.count,
                  let version = Int(parts[marker + 1]) else { continue }
            let key = parts[marker - 1]
            let name = parts[(marker + 2)...].joined(separator: "/")
            let entry = (name, (try? Data(contentsOf: url)).map { SHA256Hex.hash(data: $0) } ?? "unreadable")
            if let prior = latest[key], prior.0 > version { continue }
            if latest[key]?.0 != version { latest[key] = (version, []) }
            latest[key]?.1.append(key + " " + name + " " + entry.1)
        }
    }
    let lines = latest.values.sorted { $0.0 == $1.0 ? $0.1.first ?? "" < $1.1.first ?? "" : $0.0 < $1.0 }.flatMap(\.1)
    return (latest.count, total, SHA256Hex.hash(data: Data(lines.sorted().joined(separator: "\n").utf8)))
}

func record(_ probe: Probe, _ world: World, _ label: String) {
    let sample = probe.end(label: label, stages: stageTimes, calls: stageCalls)
    world.results.append(sample)
    print(String(format: "%@  wall=%.3fs cpu=%.3fs mainGapMax=%.0fms rss=%.0fMB peakFootprint=%.0fMB endFootprint=%.0fMB callbacks=%d",
                 label, sample.wall, sample.cpuUser + sample.cpuSystem, sample.maxMainGapMS, sample.peakRSSMB,
                 sample.peakFootprintMB, sample.endFootprintMB, sample.progressCallbacks))
    for name in stageTimes.keys.sorted() {
        let padded = name.padding(toLength: max(name.count, 14), withPad: " ", startingAt: 0)
        print("    " + padded + " " + String(format: "%8.3fs  calls=%6d  worst=%.4fs", stageTimes[name]!, stageCalls[name] ?? 0, stageWorst[name] ?? 0))
    }
    stageTimes.removeAll(); stageCalls.removeAll(); stageWorst.removeAll()
}

func digestOf(_ world: World, library: URL? = nil) -> String {
    guard let library else { return libraryDigest(world) }
    return libraryDigest(World(root: world.root, home: world.home, library: library, local: world.local, fixture: world.fixture, results: world.results))
}

/// A failing check prints its message and exits, instead of trapping without any output.
func check(_ condition: Bool, _ message: @autoclosure () -> String) {
    if !condition { print("CHECK FAILED: \(message())"); exit(2) }
}

func verifyScanBoundaries() throws {
    let world = try makeWorld(label: "boundaries", count: 1)
    defer { try? files.removeItem(at: world.root) }
    let original = world.fixture.changed[0]
    let second = original.deletingLastPathComponent().appendingPathComponent("wb-00000004.jsonl")
    let body = try String(contentsOf: original, encoding: .utf8)
    try Data(body.replacingOccurrences(of: "seed-0", with: "seed-4").utf8).write(to: second)
    let state = LocalStateStore(directory: world.local)
    let device = DeviceIdentity(id: "perf-device", name: "perf")
    let holder = OSAllocatedUnfairLock<ImportCoordinator?>(initialState: nil)
    let job = ImportCoordinator(libraryRoot: world.library, home: world.home, device: device,
                                settings: LocalSettings(), state: state) { value in
        guard value.completedSessions == 1, let current = holder.withLock({ $0 }) else { return }
        if value.phase == .importing { current.pause() }
        if value.phase == .paused { current.cancel() }
    }
    holder.withLock { $0 = job }
    let stopped = job.run(now: Fixture.now)
    holder.withLock { $0 = nil }
    check(stopped.phase == .cancelled && stopped.completedSessions == 1 && state.loadProgress().count == 1 &&
          versionCount(world.library) == 1, "pause/cancel checkpoint")
    let resumed = coordinator(world, Probe()).0.run(now: Fixture.now)
    check(resumed.skippedUnchanged == 1 && resumed.importedThisRun == 1 && versionCount(world.library) == 2, "resume checkpoint")
    let fresh = try siblingWorld("race", root: world.root, home: world.home, fixture: world.fixture, suffix: "-race")
    let mutation = ImportCoordinator(libraryRoot: fresh.library, home: world.home, device: device,
                                     settings: LocalSettings(), state: LocalStateStore(directory: fresh.local)) { value in
        if value.phase == .importing && value.completedSessions == 1 {
            for path in [original, second] {
                let data = try! Data(contentsOf: path)
                let changed = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "说明文字", with: "改写文字")
                try! Data(changed.utf8).write(to: path, options: .atomic)
            }
        }
    }
    let raced = mutation.run(now: Fixture.now)
    check(raced.importedThisRun == 2 && raced.failedSessions.isEmpty, "race import")
    let sessions = mutation.reader.summaries().map { try! mutation.reader.load(sessionFolder: $0.folder).session }
    check(sessions.filter { $0.messages.contains { $0.text.contains("改写文字") } }.count == 1, "stale read-ahead")
    let recovery = coordinator(fresh, Probe()).0
    let next = recovery.run(now: Fixture.now)
    check(next.updatedThisRun == 1 && versionCount(fresh.library) == 3, "race recovery")
    let stable = recovery.run(now: Fixture.now)
    check(stable.parsedSessions == 0 && stable.skippedUnchanged == 2, "duplicate version")
    let folder = mutation.reader.summaries().first { $0.version == 2 }!.folder
    let before = libraryDigest(fresh)
    try Data("invalid".utf8).write(to: folder.appendingPathComponent("versions/00000002/manifest.json"))
    let damaged = libraryDigest(fresh)
    let conflict = recovery.run(now: Fixture.now)
    check(before != damaged && conflict.failedSessions.count == 1 && libraryDigest(fresh) == damaged, "prior corruption")
    print("PASS pause cancel checkpoint resume mutation stable corrupt-prior negative-control")
}

func run() throws {
    setbuf(stdout, nil)
    try FileManager.default.createDirectory(at: Settings.out, withIntermediateDirectories: true)
    if ProcessInfo.processInfo.environment["SCANNER_BOUNDARIES"] == "1" {
        try verifyScanBoundaries()
        return
    }
    if ProcessInfo.processInfo.environment["SCANNER_PERF_MICRO"] != nil {
        // Only the inner-cost breakdown, on a freshly built source tree.
        let world = try makeWorld(label: "micro", count: Settings.count)
        try Micro.run(home: world.home)
        return
    }
    if ProcessInfo.processInfo.environment["SCANNER_PERF_MAINPROBE"] != nil {
        // The progress callback's cost on a real main thread, over a real first archive.
        let world = try makeWorld(label: "mainprobe", count: Settings.count)
        try MainProbe.run(world: world)
        return
    }
    print("sessions=\(Settings.count) rounds=\(Settings.rounds)")
    // The fast paths must be indistinguishable from the originals before any timing matters.
    let redactionChecked = Equivalence.verifyRedaction()
    let hexChecked = Equivalence.verifyHex()
    let kitGateChecked = Equivalence.verifyKitHintGate()
    print("equivalence: redaction \(redactionChecked) inputs, hex \(hexChecked) byte values and sizes, kit hint gate \(kitGateChecked) inputs - all identical to the originals")

    // SCANNER_PERF_ONLY=<round index> runs one round in this process and exits, so peak memory
    // is measured per round instead of accumulating across rounds in one process.
    let only = ProcessInfo.processInfo.environment["SCANNER_PERF_ONLY"].flatMap(Int.init)
    for round in 0..<(Settings.rounds + 2) {
        if let only, round != only { continue }
        let tag = round < 2 ? "warmup" : "r\(round - 1)"
        Fixture.resetAppends()
        let world = try makeWorld(label: "full-\(tag)", count: Settings.count)
        let probe = Probe()
        let heartbeat = probe.startMainThreadHeartbeat()

        // 1. first archive through the real entry point
        probe.begin()
        let (job, _) = coordinator(world, probe)
        var result = job.run(now: Fixture.now)
        record(probe, world, "first.run.\(tag)")
        if !result.failedSessions.isEmpty { print("FIRST ARCHIVE FAILED phase=\(result.phase) parsed=\(result.parsedSessions) total=\(result.totalSessions): \(result.failedSessions.prefix(5))") }
        check(result.failedSessions.isEmpty, "first archive failed")
        let firstDigest = libraryDigest(world)
        let firstVersions = versionCount(world.library)
        let firstImported = result.importedThisRun
        check(firstImported == Settings.count && firstVersions == Settings.count, "missing first versions")
        let firstContent = contentDigest(world)
        // A/B runs compare this line between sides: every session's current session.json,
        // conversation.md and HANDOFF.md, hashed, plus the version count.
        print("RESULT first library=\(firstDigest) content=\(firstContent.digest) sessions=\(firstContent.sessions) versions=\(firstVersions) imported=\(firstImported)")

        // 2. the same archive step by step, to split the end-to-end number into stages
        let world2 = try siblingWorld("staged", root: world.root, home: world.home, fixture: world.fixture, suffix: "-staged")
        probe.begin()
        let writer2 = ArchiveWriter(layout: LibraryLayout(root: world2.library), device: DeviceIdentity(id: "perf-device", name: "perf"), home: world2.home, approvals: [])
        let staged = stagedScan(now: Fixture.now, settings: LocalSettings(historyRange: .month), state: LocalStateStore(directory: world2.local),
                                writer: writer2, reader: ArchiveReader(layout: LibraryLayout(root: world2.library)))
        record(probe, world2, "first.staged.\(tag)")
        check(staged.failed == 0 && staged.imported == firstImported, "staged \(staged.imported) imported vs run \(firstImported)")
        check(libraryDigest(world2) == firstDigest, "staged replica differs from run() byte for byte")

        // 3. no-change rescan
        probe.begin()
        result = job.run(now: Fixture.now)
        record(probe, world, "unchanged.\(tag)")
        check(result.parsedSessions == 0 && result.importedThisRun == 0 && result.updatedThisRun == 0,
              "unchanged scan parsed or wrote: parsed=\(result.parsedSessions) imported=\(result.importedThisRun) updated=\(result.updatedThisRun) skipped=\(result.skippedUnchanged) failed=\(result.failedSessions.prefix(3))")
        check(libraryDigest(world) == firstDigest && versionCount(world.library) == firstVersions, "unchanged scan changed the library")

        // 4. cancel part-way, then resume (before any append, so it converges on the first archive)
        // Same sources, a third library, and no appends: the state the first archive left.
        let world3 = try siblingWorld("cancel", root: world.root, home: world.home, fixture: world.fixture, suffix: "-cancel")
        probe.begin()
        let (job3, _) = coordinator(world3, probe)
        let cancelledDone = DispatchSemaphore(value: 0)
        let canceller = Thread { Thread.sleep(forTimeInterval: 0.05); job3.cancel(); cancelledDone.signal() }
        canceller.start()
        let cancelledRun = job3.run(now: Fixture.now)
        cancelledDone.wait()
        record(probe, world3, "cancel.\(tag)")
        // The app builds a new ImportCoordinator for every start(); a cancelled coordinator
        // never clears its flag, so resuming on the same instance would do nothing.
        probe.begin()
        let (jobResume, _) = coordinator(world3, probe)
        let resumed = jobResume.run(now: Fixture.now)
        record(probe, world3, "resume.\(tag)")
        check(cancelledRun.phase == .cancelled, "cancel did not report cancelled")
        check(resumed.failedSessions.isEmpty, "resume failed: \(resumed.failedSessions.prefix(3))")
        let resumedVersions = versionCount(world3.library)
        let resumedDigest = libraryDigest(world3)
        check(resumedVersions == firstVersions, "cancel/resume version count \(resumedVersions) vs \(firstVersions); cancelled after \(cancelledRun.completedSessions) imported \(cancelledRun.importedThisRun), resume imported \(resumed.importedThisRun) updated \(resumed.updatedThisRun) parsed \(resumed.parsedSessions) skipped \(resumed.skippedUnchanged)")
        check(resumedDigest == firstDigest, "cancel/resume content differs")
        print("RESULT resume library=\(resumedDigest) versions=\(resumedVersions)")

        // 5. incremental 1 / 3 / 20 appended to plain transcripts
        var versionsAfter = firstVersions
        for increment in [1, 3, 20] {
            try Fixture.append(increment, to: world.fixture)
            probe.begin()
            result = job.run(now: Fixture.now)
            record(probe, world, "incremental\(increment).\(tag)")
            check(result.updatedThisRun == increment && result.importedThisRun == 0 && result.parsedSessions == increment,
                         "incremental \(increment): parsed \(result.parsedSessions) updated \(result.updatedThisRun)")
            versionsAfter += increment
            print("RESULT incremental\(increment) library=\(libraryDigest(world)) versions=\(versionsAfter)")
            check(versionCount(world.library) == versionsAfter, "version count \(versionCount(world.library)) vs \(versionsAfter)")
        }

        // 6. switch library: same sources, new library path, empty progress
        let switchedLibrary = world.root.appendingPathComponent("library-switched", isDirectory: true)
        let switchedLocal = world.root.appendingPathComponent("local-switched", isDirectory: true)
        try FileManager.default.createDirectory(at: switchedLibrary, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: switchedLocal, withIntermediateDirectories: true)
        probe.begin()
        let (job4, _) = coordinator(world, probe, library: switchedLibrary, local: switchedLocal)
        let switched = job4.run(now: Fixture.now)
        record(probe, world, "switchLibrary.\(tag)")
        check(switched.failedSessions.isEmpty, "switch failed: \(switched.failedSessions.prefix(3))")
        let switchedContent = contentDigest(World(root: world.root, home: world.home, library: switchedLibrary, local: switchedLocal, fixture: world.fixture, results: world.results))
        let currentContent = contentDigest(world)
        // Version totals differ by design (the primary library kept the increment history);
        // what must match is the content of every session's current version.
        check(switchedContent.sessions == currentContent.sessions && switchedContent.digest == currentContent.digest,
              "switched library differs: \(switchedContent) vs \(currentContent)")
        check(switchedContent.versions == firstVersions, "switched library should hold one version per session: \(switchedContent.versions) vs \(firstVersions)")
        print("RESULT switch library=\(libraryDigest(World(root: world.root, home: world.home, library: switchedLibrary, local: switchedLocal, fixture: world.fixture, results: world.results))) content=\(switchedContent.digest) sessions=\(switchedContent.sessions) versions=\(switchedContent.versions)")

        // 7. cache refresh + search index, first build and unchanged
        let (cache, index, reader) = try cacheAndIndex(world)
        probe.begin()
        try refresh(cache, index, reader, probe, name: "cache.refresh.first")
        record(probe, world, "cacheFirst.\(tag)")
        probe.begin()
        try refresh(cache, index, reader, probe, name: "cache.refresh.unchanged")
        record(probe, world, "cacheUnchanged.\(tag)")
        let rows = try cache.snapshot()
        check(rows.count == Settings.count, "cache rows \(rows.count) vs sessions \(Settings.count)")
        let hidden = try index.search(SearchQuery(text: "probe-hidden"))
        check(hidden.isEmpty, "hidden context leaked into the search index")
        let visible = try index.search(SearchQuery(text: "合成的说明文字"))
        check(!visible.isEmpty, "visible text missing from the search index")
        check(versionCount(world.library) == versionsAfter, "cache refresh must not add versions")

        heartbeat.cancel()
        if !Settings.keep {
            try? FileManager.default.removeItem(at: world.root)
        }
        // Everything this round created is out of scope here. What is still resident was
        // retained by something longer-lived than the round.
        print(String(format: "afterRound.\(tag)  resident=%.0fMB peak=%.0fMB", residentFootprintMB(), probe.currentPeakRSSMB()))
    }
}

do { try run() } catch { print("FAILED: \(error)"); exit(1) }
