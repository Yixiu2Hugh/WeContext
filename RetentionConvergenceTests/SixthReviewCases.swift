// WeContext 1.5.6, the seventh candidate: what the sixth review found in the recovery of a
// write that did not finish. A write stopped between its version directory and its pointer
// leaves a record, and the next pass is to finish the pointer from it. That pass read the
// pointer with `try?`, so a pointer that was only in the cloud at that moment read as "no
// pointer": the record was neither finished nor kept, and with it gone the session could not
// be written to again (a version above the pointer is never built over, by design). The cases
// here keep the record through every state in which the pointer cannot be read and compared,
// and drop it only when the pointer names another commit. Every state is entered through the
// official entries: a standalone pass and a source scan.
//
// This file has no top-level code of its own: it is built with main.swift, as one module.

import Foundation
import Darwin

/// Appends to a session's source a user message "demo`n`".
private func appended(_ source: URL, _ n: Int) throws {
    let tm = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
    let row: [String: Any] = ["type": "message", "role": "user", "id": "u\(n)", "timestamp": tm + Int64(n) * 1000,
                              "content": [["type": "input_text", "text": "demo\(n)"]]]
    try write(bytes(source) + JSONSerialization.data(withJSONObject: row) + Data([10]), to: source)
}

/// One lab whose session was archived from a real source and then written to by a write that
/// did not finish, the way the sixth review's probe makes one: the write saves its own record,
/// the pointer's path is taken for the moment the pointer is to be written (so the version
/// directory arrives and the pointer does not), and the old pointer is put back whole.
/// Returns the lab, the folder, the bytes of that old pointer and the session's source.
private func interruptedWrite() throws -> (lab: Lab, folder: URL, base: Data, source: URL) {
    let lab = try Lab()
    do {
        try lab.adopt(plain())
        let source = lab.root.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-0000000000e1.jsonl")
        try appended(source, 0)
        _ = lab.run(plain())
        guard let folder = cold(lab).summaries().first?.folder else { throw Unsatisfied(label: "第一次扫描归出第 1 版") }
        let versions = folder.appendingPathComponent("versions")
        try require("第一次扫描归出第 1 版", entries(versions) == ["00000001"], "\(entries(versions))")
        let pointer = folder.appendingPathComponent("current.json")
        let base = bytes(pointer)
        let prior = try cold(lab).loadOriginal(sessionFolder: folder)
        var body = prior.session
        let extra = Message(id: "local-extra", role: .assistant, sentAt: dates.yesterday.addingTimeInterval(5), text: "UNIQUE_NEW_TURN")
        body.messages.append(extra)
        body.order.append(extra.id)
        let saved = lab.root.appendingPathComponent("pointer.saved")
        let journal = ArchiveJournal(open: { record in
            try lab.state.saveCommits([record])
            try manager.moveItem(at: pointer, to: saved)
            try manager.createDirectory(at: pointer, withIntermediateDirectories: false)
        }, close: { _ in fatalError("the pointer was not meant to be written") })
        var refused: Error?
        do { _ = try lab.writer.write(body, folder: folder, prior: prior, journal: journal) } catch { refused = error }
        try require("写入停在目录到位、指针没写：第 1、2 版都在，指针写不进去",
                    refused != nil && entries(versions) == ["00000001", "00000002"], "\(String(describing: refused)) \(entries(versions))")
        try manager.removeItem(at: pointer)
        try manager.moveItem(at: saved, to: pointer)
        return (lab, folder, base, source)
    } catch {
        try? manager.removeItem(at: lab.root)
        throw error
    }
}

/// A lab of three versions and a fourth whose pointer was not written, its record saved with
/// the pointer it began from: what a pass finds after a write that stopped between the two.
private func uncommitted() throws -> (lab: Lab, session: Session, old: Data, fresh: Data) {
    let (lab, session) = try prepared(3, copies: false, settings: plain())
    do {
        let old = bytes(session.pointer)
        _ = try session.turn("写到一半")
        let fresh = bytes(session.pointer)
        try write(old, to: session.pointer)
        session.vouch()
        try lab.state.saveCommits([CommitRecord(agent: agent, folder: session.folder.lastPathComponent, version: 4,
                                                 digest: SHA256Hex.hash(data: bytes(session.file(4, "manifest.json"))), base: old)])
        return (lab, session, old, fresh)
    } catch {
        try? manager.removeItem(at: lab.root)
        throw error
    }
}

/// What is on disk for the session in `folder`: for the detail of a check.
private func standing(_ lab: Lab, _ folder: URL) -> String {
    let live = try? cold(lab).loadOriginal(sessionFolder: folder)
    return "versions \(entries(folder.appendingPathComponent("versions"))) reads v\(live?.version ?? 0) fallback \(live?.fallback ?? false) "
        + "records \(lab.state.loadCommits().count) cursor \(lab.state.loadProgress().values.first?.version ?? -1)"
}

/// iCloud's placeholder for `folder`'s pointer is there and the pointer itself is not.
private func onlyInCloud(_ folder: URL) -> Bool {
    let pointer = folder.appendingPathComponent("current.json")
    return !manager.fileExists(atPath: pointer.path) && manager.fileExists(atPath: shadow(pointer).path)
}

/// What sits in this Mac's pending directory for the session in `folder`, by version number.
private func aside(_ lab: Lab, _ folder: URL) -> [Int] {
    entries(lab.library.appendingPathComponent(".cleanup/retain/WorkBuddy/" + folder.lastPathComponent)).compactMap(Int.init)
}

/// The text of every message a reader without cache reads in `folder`, in the body's order.
private func words(_ lab: Lab, _ folder: URL) -> [String]? {
    guard let live = try? cold(lab).loadOriginal(sessionFolder: folder) else { return nil }
    let byID = Dictionary(live.session.messages.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
    return live.session.order.map { byID[$0] ?? "?" }
}

// MARK: - The blocker (sixth review), and a scan that meets the pointer in the cloud

/// A source scan comes while the pointer the record began from is still only in the cloud.
/// The scan reads the new version as a fallback, says so, and writes nothing over a pointer it
/// cannot check: the record stays. Once the pointer reads again the standalone pass finishes
/// the write from the record, and the next scan, finding the session whole, goes on from it:
/// once, not twice.
func aScanWhileThePointerIsInTheCloudWritesNothing() throws {
    let made = try interruptedWrite()
    let lab = made.lab, folder = made.folder, source = made.source
    defer { try? manager.removeItem(at: lab.root) }
    let versions = folder.appendingPathComponent("versions")
    let pointer = folder.appendingPathComponent("current.json")
    let record = lab.state.loadCommits()
    let all = ["demo0", "UNIQUE_NEW_TURN", "demo10"]
    try evict(pointer)
    try appended(source, 10)
    for scan in 1...2 {
        let waiting = lab.run(plain())
        check("指针还只是云占位时第 \(scan) 次来源扫描：不写、不移、不删，记录和占位原样，并说明这次没有归档",
              lab.state.loadCommits() == record && onlyInCloud(folder) && entries(versions) == ["00000001", "00000002"]
              && waiting.stagedVersions == 0 && waiting.deletedVersions == 0 && waiting.importedThisRun == 0 && waiting.updatedThisRun == 0
              && !waiting.failedSessions.isEmpty, standing(lab, folder) + " \(waiting.failedSessions)")
    }
    // The pointer is back, whole.
    try restore(made.base, to: pointer)
    let ready = lab.pass(plain())
    check("原指针回来：独立维护按记录补上指针，记录关闭；版本这一轮不动（上一次扫描把这个会话记为受阻，等来源读完整）",
          (try? decode(Pointer.self, bytes(pointer)))?.version == 2 && lab.state.loadCommits().isEmpty
          && entries(versions) == ["00000001", "00000002"] && ready.stagedVersions == 0 && ready.deletedVersions == 0
          && (try? cold(lab).loadOriginal(sessionFolder: folder))?.fallback == false,
          standing(lab, folder) + " \(ready.cleanupDetails) \(ready.failedSessions)")
    let next = lab.run(plain())
    let third = folder.appendingPathComponent("versions/00000003"), kept = snapshot(third)
    check("其后的来源扫描重新读完整，从第 2 版接着写：第 3 版带全三句，没有回退，两个旧版本这一轮移入、不删",
          entries(versions) == ["00000003"] && aside(lab, folder) == [1, 2] && (try? decode(Pointer.self, bytes(pointer)))?.version == 3
          && words(lab, folder) == all && (try? cold(lab).loadOriginal(sessionFolder: folder))?.fallback == false
          && lab.state.loadProgress().values.first?.version == 3
          && next.updatedThisRun == 1 && next.stagedVersions == 2 && next.deletedVersions == 0 && next.failedSessions.isEmpty,
          standing(lab, folder) + " \(next.cleanupDetails) \(next.failedSessions)")
    let again = lab.run(plain())
    check("再扫一次：没有新消息就没有新版本，第 3 版一个字节不变；上一轮移入的两个这一轮删除，不多不少",
          entries(versions) == ["00000003"] && snapshot(third) == kept && again.updatedThisRun == 0 && again.importedThisRun == 0
          && again.stagedVersions == 0 && again.deletedVersions == 2 && aside(lab, folder).isEmpty && again.failedSessions.isEmpty,
          standing(lab, folder) + " \(again.failedSessions)")
    check("落盘：库里只剩第 3 版，指针摘要是第 3 版清单的摘要，写入记录为空，来源确有新消息",
          lab.state.loadCommits().isEmpty
          && (try? decode(Pointer.self, bytes(pointer)))?.digest == SHA256Hex.hash(data: bytes(third.appendingPathComponent("manifest.json")))
          && String(decoding: bytes(source), as: UTF8.self).contains("demo10"), standing(lab, folder))
}

/// The blocker in the review's own order. The pointer the record began from is, for a while,
/// only in the cloud when the standalone pass comes to finish the write. The record stays and
/// the pointer is not written over; once the pointer reads again the write is finished from the
/// record, and the source scan that follows goes on from it: once, not twice.
func writeRecordSurvivesAPointerInTheCloud() throws {
    let made = try interruptedWrite()
    let lab = made.lab, folder = made.folder, source = made.source
    defer { try? manager.removeItem(at: lab.root) }
    let versions = folder.appendingPathComponent("versions"), second = folder.appendingPathComponent("versions/00000002")
    let pointer = folder.appendingPathComponent("current.json")
    let record = lab.state.loadCommits()
    try require("中断留下的记录指向第 2 版，底子是原指针，摘要与第 2 版的清单一致",
                record.count == 1 && record.first?.version == 2 && record.first?.base == made.base
                && record.first?.digest == SHA256Hex.hash(data: bytes(second.appendingPathComponent("manifest.json"))), "\(record)")
    let written = snapshot(second)
    let all = ["demo0", "UNIQUE_NEW_TURN", "demo10"]
    try evict(pointer)
    let first = lab.pass(plain())
    check("旧指针还只是云占位：写入记录保留，不写指针，不移、不删，第 2 版逐字节还在",
          lab.state.loadCommits() == record && onlyInCloud(folder) && first.stagedVersions == 0 && first.deletedVersions == 0
          && first.freedBytes == 0 && entries(versions) == ["00000001", "00000002"] && snapshot(second) == written,
          standing(lab, folder) + " \(first.cleanupDetails) \(first.failedSessions)")
    check("无缓存的读者这时读到的是第 2 版，并说明是指针读不出后的回退：中断的那次写入没有丢",
          words(lab, folder) == ["demo0", "UNIQUE_NEW_TURN"] && (try? cold(lab).loadOriginal(sessionFolder: folder))?.fallback == true,
          standing(lab, folder))
    // The pointer is back, whole.
    try restore(made.base, to: pointer)
    let ready = lab.pass(plain())
    check("原指针回来：按记录补上指针，光标跟上，第 1 版这一轮移入、不删，记录关闭",
          (try? decode(Pointer.self, bytes(pointer)))?.version == 2 && lab.state.loadCommits().isEmpty && ready.stagedVersions == 1
          && ready.deletedVersions == 0 && entries(versions) == ["00000002"] && aside(lab, folder) == [1]
          && lab.state.loadProgress().values.first?.version == 2 && ready.failedSessions.isEmpty,
          standing(lab, folder) + " \(ready.cleanupDetails) \(ready.failedSessions)")
    // A new message arrives in the source.
    try appended(source, 10)
    let next = lab.run(plain())
    let third = folder.appendingPathComponent("versions/00000003"), kept = snapshot(third)
    check("其后的来源扫描从第 2 版接着写：第 3 版带全三句，没有回退；上一轮移入的第 1 版这一轮删除，第 2 版这一轮只移入",
          entries(versions) == ["00000003"] && aside(lab, folder) == [2] && (try? decode(Pointer.self, bytes(pointer)))?.version == 3
          && words(lab, folder) == all && (try? cold(lab).loadOriginal(sessionFolder: folder))?.fallback == false
          && next.updatedThisRun == 1 && next.stagedVersions == 1 && next.deletedVersions == 1 && next.failedSessions.isEmpty,
          standing(lab, folder) + " \(next.cleanupDetails) \(next.failedSessions)")
    let again = lab.run(plain())
    check("再扫一次：没有新消息就没有新版本，第 3 版一个字节不变；只删除上一轮移入的第 2 版，不重复移入、不重复删除",
          entries(versions) == ["00000003"] && snapshot(third) == kept && again.importedThisRun == 0 && again.updatedThisRun == 0
          && again.stagedVersions == 0 && again.deletedVersions == 1 && aside(lab, folder).isEmpty && again.failedSessions.isEmpty,
          standing(lab, folder) + " \(again.failedSessions)")
    let last = lab.run(plain())
    check("第三次扫描：无事可做", last.importedThisRun == 0 && last.updatedThisRun == 0 && last.stagedVersions == 0 && last.deletedVersions == 0
          && snapshot(third) == kept, standing(lab, folder))
    check("落盘：库里只剩第 3 版，指针摘要是第 3 版清单的摘要，写入记录为空，来源确有新消息",
          lab.state.loadCommits().isEmpty
          && (try? decode(Pointer.self, bytes(pointer)))?.digest == SHA256Hex.hash(data: bytes(third.appendingPathComponent("manifest.json")))
          && String(decoding: bytes(source), as: UTF8.self).contains("demo10"), standing(lab, folder))
}

/// The two groups the review set beside the blocker, made the same way: the manifest of the
/// new version is only in the cloud (the record stays until it reads, as it did for the fifth
/// review), and nothing is (the first pass finishes the write). Both go on to the same third
/// version, once.
func writeRecordWithAManifestInTheCloudAndWithNothingEvicted() throws {
    let all = ["demo0", "UNIQUE_NEW_TURN", "demo10"]
    // The manifest is only in the cloud.
    do {
        let made = try interruptedWrite()
        let lab = made.lab, folder = made.folder
        defer { try? manager.removeItem(at: lab.root) }
        let pointer = folder.appendingPathComponent("current.json")
        let versions = folder.appendingPathComponent("versions")
        let index = folder.appendingPathComponent("versions/00000002/manifest.json"), data = bytes(index)
        try evict(index)
        let waiting = lab.pass(plain())
        check("对照，新版本的清单还只是云占位：记录保留，指针不动，不移、不删",
              lab.state.loadCommits().count == 1 && bytes(pointer) == made.base && waiting.stagedVersions == 0 && waiting.deletedVersions == 0
              && entries(versions) == ["00000001", "00000002"], standing(lab, folder) + " \(waiting.failedSessions)")
        try restore(data, to: index)
        let finished = lab.pass(plain())
        check("对照，清单回来：按记录补上指针，第 1 版移入，记录关闭",
              (try? decode(Pointer.self, bytes(pointer)))?.version == 2 && lab.state.loadCommits().isEmpty && finished.stagedVersions == 1
              && finished.failedSessions.isEmpty, standing(lab, folder) + " \(finished.failedSessions)")
        try appended(made.source, 10)
        let next = lab.run(plain())
        check("对照，清单占位：来源扫描写出第 3 版，三句都在；再扫一次没有新版本",
              next.updatedThisRun == 1 && next.failedSessions.isEmpty && words(lab, folder) == all
              && lab.run(plain()).updatedThisRun == 0 && entries(versions) == ["00000003"], standing(lab, folder) + " \(next.failedSessions)")
    }
    // Nothing is in the cloud.
    do {
        let made = try interruptedWrite()
        let lab = made.lab, folder = made.folder
        defer { try? manager.removeItem(at: lab.root) }
        let versions = folder.appendingPathComponent("versions")
        let finished = lab.pass(plain())
        check("对照，没有占位：第一次维护就按记录补上指针，第 1 版移入，记录关闭",
              lab.state.loadCommits().isEmpty && finished.stagedVersions == 1 && finished.failedSessions.isEmpty && entries(versions) == ["00000002"],
              standing(lab, folder) + " \(finished.failedSessions)")
        try appended(made.source, 10)
        let next = lab.run(plain())
        check("对照，没有占位：来源扫描写出第 3 版，三句都在；再扫一次没有新版本",
              next.updatedThisRun == 1 && next.failedSessions.isEmpty && words(lab, folder) == all
              && lab.run(plain()).updatedThisRun == 0 && entries(versions) == ["00000003"], standing(lab, folder) + " \(next.failedSessions)")
    }
}

// MARK: - What keeps a record, and what ends it

/// The pointer the record began from cannot be read and compared, each way it can not be: the
/// fault that stopped the write still in place, the pointer gone with no placeholder for it,
/// the pointer there but not as a pointer, and a pointer that reads but cannot be written over.
/// In each the record stays and nothing is taken from the folder; once the pointer is the old
/// one again and can be written, the write is finished. A pointer that names another commit is
/// the one thing that ends a record: it is dropped, and the pointer and the version are left.
func aRecordIsKeptWhileThePointerCannotBeRead() throws {
    func kept(_ label: String, _ lab: Lab, _ session: Session, _ result: ImportProgress, _ pointer: Data? = nil) {
        check(label, lab.state.loadCommits().count == 1 && result.stagedVersions == 0 && result.deletedVersions == 0
              && session.numbers == [1, 2, 3, 4] && (pointer.map { bytes(session.pointer) == $0 } ?? true),
              "\(result.cleanupNotes) \(result.cleanupDetails) \(result.failedSessions)")
    }
    func finished(_ label: String, _ lab: Lab, _ session: Session, _ fresh: Data, _ result: ImportProgress) {
        check(label, bytes(session.pointer) == fresh && lab.state.loadCommits().isEmpty && result.stagedVersions == 3
              && result.deletedVersions == 0 && session.numbers == [4] && session.cursor?.version == 4 && result.failedSessions.isEmpty,
              "\(result.cleanupNotes) \(result.failedSessions)")
    }
    // The fault that stopped the write is still in place: the pointer's path is taken.
    do {
        let made = try uncommitted()
        let lab = made.lab, session = made.session
        defer { try? manager.removeItem(at: lab.root) }
        let saved = lab.root.appendingPathComponent("pointer.saved")
        try manager.moveItem(at: session.pointer, to: saved)
        try manager.createDirectory(at: session.pointer, withIntermediateDirectories: false)
        kept("挡住写指针的故障还在（指针的路径被占）：记录保留，不移、不删", lab, session, lab.pass(plain()))
        try manager.removeItem(at: session.pointer)
        try manager.moveItem(at: saved, to: session.pointer)
        finished("故障解除：按记录补上指针，三个旧版本移入，记录关闭", lab, session, made.fresh, lab.pass(plain()))
    }
    // The pointer is gone, and there is no placeholder for it.
    do {
        let made = try uncommitted()
        let lab = made.lab, session = made.session
        defer { try? manager.removeItem(at: lab.root) }
        try manager.removeItem(at: session.pointer)
        kept("指针暂缺，也没有占位：记录保留，不移、不删", lab, session, lab.pass(plain()))
        try write(made.old, to: session.pointer)
        finished("指针回来：按记录补上指针，三个旧版本移入，记录关闭", lab, session, made.fresh, lab.pass(plain()))
    }
    // The pointer is there, but does not read as one.
    do {
        let made = try uncommitted()
        let lab = made.lab, session = made.session
        defer { try? manager.removeItem(at: lab.root) }
        let stray = Data("not a pointer".utf8)
        try write(stray, to: session.pointer)
        kept("指针在，但读不成指针：记录保留，字节不动，不移、不删", lab, session, lab.pass(plain()), stray)
        try write(made.old, to: session.pointer)
        finished("指针恢复：按记录补上指针，三个旧版本移入，记录关闭", lab, session, made.fresh, lab.pass(plain()))
    }
    // The pointer reads, but the folder will not take the write.
    do {
        let made = try uncommitted()
        let lab = made.lab, session = made.session
        defer { try? manager.removeItem(at: lab.root) }
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: session.folder.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: session.folder.path) }
        kept("指针读得出、却写不进（目录只读）：记录保留，指针原样，不移、不删", lab, session, lab.pass(plain()), made.old)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: session.folder.path)
        finished("可以写了：按记录补上指针，三个旧版本移入，记录关闭", lab, session, made.fresh, lab.pass(plain()))
    }
    // Another commit: the same version number, another digest.
    do {
        let made = try uncommitted()
        let lab = made.lab, session = made.session
        defer { try? manager.removeItem(at: lab.root) }
        let other = try json(Pointer(version: 4, digest: SHA256Hex.hash(data: Data("另一份提交".utf8)), title: ""))
        try write(other, to: session.pointer)
        let fourth = snapshot(session.directory(4))
        let rival = lab.pass(plain())
        check("指针指向同版号的另一份提交（已证实的冲突）：记录剔除，指针和第 4 版原样，不移、不删、不写",
              lab.state.loadCommits().isEmpty && bytes(session.pointer) == other && snapshot(session.directory(4)) == fourth
              && rival.stagedVersions == 0 && rival.deletedVersions == 0 && session.numbers == [1, 2, 3, 4],
              "\(rival.cleanupNotes) \(rival.cleanupDetails) \(rival.failedSessions)")
        check("再一轮不再提起这条记录，指针仍原样", lab.pass(plain()).stagedVersions == 0 && bytes(session.pointer) == other, "")
    }
    // Another commit: the pointer names another version.
    do {
        let made = try uncommitted()
        let lab = made.lab, session = made.session
        defer { try? manager.removeItem(at: lab.root) }
        let other = try pointer(2, of: session.folder)
        try write(other, to: session.pointer)
        let rival = lab.pass(plain())
        check("指针改指第 2 版（已证实的冲突）：记录剔除，指针原样，不移、不删",
              lab.state.loadCommits().isEmpty && bytes(session.pointer) == other && rival.stagedVersions == 0 && rival.deletedVersions == 0
              && session.numbers == [1, 2, 3, 4], "\(rival.cleanupNotes) \(rival.cleanupDetails) \(rival.failedSessions)")
    }
}

/// The first version of a session, whose write stopped before any pointer was written: the
/// record has no base. It is written where there is no pointer at all, as before; a pointer
/// that is only in the cloud is not written over, unknown as it is, and the record stays; a
/// pointer that reads and names another version is another commit's, and ends the record.
func aFirstVersionRecordIsWrittenOnlyWhereThereIsNoPointer() throws {
    // No pointer at all.
    do {
        let (lab, session) = try prepared(2, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        try manager.removeItem(at: session.pointer)
        try lab.state.saveCommits([CommitRecord(agent: agent, folder: session.folder.lastPathComponent, version: 2,
                                                 digest: SHA256Hex.hash(data: bytes(session.file(2, "manifest.json"))), base: nil)])
        let result = lab.pass(plain())
        check("首版的写入中断后一直没有指针：按记录补上，摘要与第 2 版的清单一致，记录关闭",
              (try? decode(Pointer.self, bytes(session.pointer)))?.version == 2
              && (try? decode(Pointer.self, bytes(session.pointer)))?.digest == SHA256Hex.hash(data: bytes(session.file(2, "manifest.json")))
              && lab.state.loadCommits().isEmpty && result.deletedVersions == 0, "\(result.cleanupNotes) \(result.failedSessions)")
    }
    // Only in the cloud.
    do {
        let (lab, session) = try prepared(2, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        try lab.state.saveCommits([CommitRecord(agent: agent, folder: session.folder.lastPathComponent, version: 2,
                                                 digest: SHA256Hex.hash(data: bytes(session.file(2, "manifest.json"))), base: nil)])
        try evict(session.pointer)
        let result = lab.pass(plain())
        check("首版的写入中断后指针是云占位：不明指针不覆盖，记录保留，不移、不删",
              lab.state.loadCommits().count == 1 && onlyInCloud(session.folder) && result.stagedVersions == 0 && result.deletedVersions == 0
              && session.numbers == [1, 2], "\(result.cleanupNotes) \(result.failedSessions)")
    }
    // Another version's.
    do {
        let (lab, session) = try prepared(2, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        try lab.state.saveCommits([CommitRecord(agent: agent, folder: session.folder.lastPathComponent, version: 2,
                                                 digest: SHA256Hex.hash(data: bytes(session.file(2, "manifest.json"))), base: nil)])
        let other = try pointer(1, of: session.folder)
        try write(other, to: session.pointer)
        let result = lab.pass(plain())
        check("首版的写入中断后指针读得出、指的是第 1 版：那是另一份提交的，记录剔除，指针原样",
              lab.state.loadCommits().isEmpty && bytes(session.pointer) == other && session.numbers == [1, 2] && result.stagedVersions == 0,
              "\(result.cleanupNotes) \(result.cleanupDetails) \(result.failedSessions)")
    }
}
