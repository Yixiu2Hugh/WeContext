// The cases the fifth review left, under the rules of this release. Each is one of the
// phenomena that review's probe showed on the candidate before (evidence/probe/before.log):
// a pointer that changes while versions leave, a commit of the same version number and
// another digest, a tool output only the old version has, a write record lost on a manifest
// the cloud evicted, a file beside its iCloud placeholder, and pending items deleted under a
// version directory above the pointer. What each case asserts is the outcome through the
// official maintenance entry (or, where a change can only be met in between by a direct call,
// the pass itself with that change put in by its own hooks), read back by a reader without
// cache and compared by content.
//
// This file has no top-level code of its own: it is built with main.swift, as one module.

import Foundation
import Darwin

private let both = clearing(input: true, output: true)

/// The pointer of `session` naming version `n` by the digest on record for it: for a version
/// that is in the pending directory, which the folder's own pointer helper cannot read.
private func recorded(_ lab: Lab, _ session: Session, _ n: Int) throws -> Data {
    guard let item = lab.record(session).first(where: { $0.version == n }) else { throw Unsatisfied(label: "第 \(n) 版在记录里") }
    return try json(Pointer(version: n, digest: item.digest, title: session.title))
}

/// The text of the last message a reader without cache reads in `folder`, or "none".
private func lastWord(_ lab: Lab, _ folder: URL) -> String {
    guard let live = try? cold(lab).loadOriginal(sessionFolder: folder), !live.fallback else { return "none" }
    return live.session.messages.last?.text ?? "none"
}

// MARK: - A file beside its iCloud placeholder (fifth review, 5)

/// A pending item that holds a file and iCloud's placeholder for it is of a state the pass
/// cannot tell: it is kept, once, by name, nothing is freed for it, and it is not reported as
/// anything else's. Once the placeholder is gone it goes as any other.
func mixedPlaceholderKeepsTheItem() throws {
    let (lab, session) = try prepared(1, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    _ = lab.pass(both)
    try require("旧版本已移入待清理", lab.pending(session) == [1], "\(lab.pending(session))")
    let original = lab.slot(session, 1).appendingPathComponent("files/" + inputName)
    let held = snapshot(lab.slot(session, 1))
    try write(Data("cloud".utf8), to: shadow(original))
    let mixed = lab.pass(both)
    let said = mixed.cleanupNotes.joined() + mixed.cleanupDetails.joined()
    check("文件与它的占位并存：不移入、不删除、不释放，记录不丢",
          mixed.stagedVersions == 0 && mixed.deletedVersions == 0 && mixed.freedBytes == 0 && mixed.removedCopies == 0
          && lab.pending(session) == [1] && lab.record(session).map(\.version) == [1], "\(said)")
    check("只按一项保留来说，不报失去归属，不报已删除；原文件还在",
          mixed.keptVersions == 1 && said.contains("待清理的第 1 版未能核对一致") && !said.contains("失去归属")
          && !said.contains("已删除") && !said.contains("释放") && manager.fileExists(atPath: original.path), "\(said)")
    var now = snapshot(lab.slot(session, 1))
    now["files/." + inputName + ".icloud"] = nil
    check("待清理项自己的文件逐字节未变", now == held, difference(now, held))
    try manager.removeItem(at: shadow(original))
    let gone = lab.pass(both)
    check("占位不在了：下一轮删除这一项，记录随之清空", gone.deletedVersions == 1 && lab.pending(session).isEmpty && lab.record(session).isEmpty
          && session.numbers == [2] && readsWhole(lab, session), "\(gone.cleanupNotes)")
}

// MARK: - A version directory above the pointer (fifth review, 6)

/// A pending item of which something cannot be removed: its own files go and their bytes are
/// counted, but the item is not one that was deleted. It stays on record, is said so, is not
/// reported as anything else's, and no later pass counts it or its bytes again.
func undeletableLeftoverIsNotCountedAsDeleted() throws {
    let (lab, session) = try prepared(2, copies: false, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    _ = lab.pass(both)
    try require("旧版本已移入待清理", lab.pending(session) == [1], "\(lab.pending(session))")
    let item = lab.slot(session, 1)
    let stuck = item.appendingPathComponent(".DS_Store")
    try write(Data("Finder".utf8), to: stuck)
    guard chflags(stuck.path, UInt32(UF_IMMUTABLE)) == 0 else { throw Unsatisfied(label: "给文件加上不可改标记") }
    defer { _ = chflags(stuck.path, 0) }
    let expected = total(snapshot(item)) - 6
    let pass = lab.pass(both)
    let said = pass.cleanupNotes.joined() + pass.cleanupDetails.joined()
    check("待清理项里有删不掉的文件：它自己的文件照删、字节照计，目录还在就不算已删除",
          pass.freedBytes == expected && pass.deletedVersions == 0 && entries(item) == [".DS_Store"] && manager.fileExists(atPath: item.path),
          "\(pass.freedBytes) \(expected) \(pass.deletedVersions) \(entries(item))")
    check("记录保留这一项，按保留来说，不报已删除，不报失去归属",
          lab.record(session).map(\.version) == [1] && pass.keptVersions == 1 && said.contains("待清理的第 1 版未能核对一致")
          && !said.contains("已删除") && !said.contains("失去归属"), "\(said)")
    let again = lab.pass(both)
    check("下一轮不重复计字节，不重复计数，仍不报失去归属",
          again.freedBytes == 0 && again.deletedVersions == 0 && again.stagedVersions == 0 && lab.pending(session) == [1]
          && !(again.cleanupNotes.joined() + again.cleanupDetails.joined()).contains("失去归属"), "\(again.cleanupNotes) \(again.cleanupDetails)")
}

/// The same state in the version the session keeps: nothing is taken from the folder until it
/// is settled, and the pass says so; once the placeholder is gone the pending item goes.
func placeholderInKeptVersionStopsTheFolder() throws {
    let (lab, session) = try prepared(2, copies: false, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    _ = lab.pass(both)
    try require("旧版本已移入待清理", lab.pending(session) == [1], "\(lab.pending(session))")
    let held = snapshot(lab.slot(session, 1))
    let extra = shadow(session.file(2, "events/session.json"))
    try write(Data(), to: extra)
    let mixed = lab.pass(both)
    check("当前版本里有文件与它的占位并存：不删、不移、不释放，待清理项逐字节还在",
          mixed.deletedVersions == 0 && mixed.stagedVersions == 0 && mixed.freedBytes == 0 && lab.pending(session) == [1]
          && snapshot(lab.slot(session, 1)) == held && mixed.cleanupDetails.contains { $0.contains("文件与它的 iCloud 占位并存") },
          "\(mixed.cleanupNotes) \(mixed.cleanupDetails)")
    try manager.removeItem(at: extra)
    check("占位不在了：下一轮删除这一项", lab.pass(both).deletedVersions == 1 && lab.pending(session).isEmpty && session.numbers == [2], "")
}

/// With a version directory above the pointer, the folder is looked at whole before anything
/// is taken: the pending items stay, each byte of them, and what the pass says is that it kept
/// everything, not that it deleted anything.
func aheadDirectoryStopsBeforeDeleting() throws {
    let (lab, session) = try prepared(3, copies: false, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    _ = lab.pass(both)
    try require("两个旧版本已移入待清理", lab.pending(session) == [1, 2], "\(lab.pending(session))")
    let held = [1, 2].map { snapshot(lab.slot(session, $0)) }
    let old = bytes(session.pointer)
    try session.turn("late")
    try write(old, to: session.pointer)
    session.vouch()
    let ahead = lab.pass(both)
    let said = ahead.cleanupNotes.joined() + ahead.cleanupDetails.joined()
    check("有比指针新的版本目录：不删、不移、不释放，两个待清理项逐字节还在，记录未动",
          ahead.deletedVersions == 0 && ahead.stagedVersions == 0 && ahead.freedBytes == 0 && lab.pending(session) == [1, 2]
          && lab.record(session).map(\.version) == [1, 2] && [1, 2].map({ snapshot(lab.slot(session, $0)) }) == held, "\(said)")
    check("说明写的是已保留全部旧版本，没有写已删除或已释放", said.contains("已保留全部旧版本") && !said.contains("已删除") && !said.contains("释放"), "\(said)")
    check("会话目录原封不动，当前版本读得完整",
          session.numbers == [3, 4] && session.current == 3 && bytes(session.pointer) == old && readsWhole(lab, session), "\(session.numbers)")
    check("再一轮仍是什么都不动", lab.pass(both).deletedVersions == 0 && lab.pass(both).stagedVersions == 0 && lab.pending(session) == [1, 2], "")
}

// MARK: - The write record of a commit whose manifest is not on this Mac (fifth review, 4)

/// A write stopped between its version directory and its pointer, and the manifest of that
/// version is evicted. The record of the write is what completes the pointer and lets the one
/// that follows be written: it stays for as long as the version cannot be read, and the
/// versions are moved only once the pointer names the commit.
func writeRecordSurvivesAnEvictedManifest() throws {
    let (lab, session) = try prepared(3, copies: false, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    let base = bytes(session.pointer)
    try session.turn("v4")
    let index = session.file(4, "manifest.json"), data = bytes(index)
    try write(base, to: session.pointer)
    session.vouch()
    try lab.state.saveCommits([CommitRecord(agent: agent, folder: session.folder.lastPathComponent, version: 4,
                                             digest: SHA256Hex.hash(data: data), base: base)])
    try evict(index)
    let waiting = lab.pass(both)
    check("清单被云逐出：写入记录还在，指针不动，一个版本也不移",
          lab.state.loadCommits().count == 1 && bytes(session.pointer) == base && waiting.stagedVersions == 0
          && session.numbers == [1, 2, 3, 4], "\(waiting.cleanupNotes) \(waiting.cleanupDetails)")
    try restore(data, to: index)
    let finished = lab.pass(both)
    check("清单回来：按记录补上指针，三个旧版本移入待清理，记录随之关闭",
          session.current == 4 && finished.stagedVersions == 3 && lab.pending(session) == [1, 2, 3] && lab.state.loadCommits().isEmpty
          && finished.failedSessions.isEmpty, "\(finished.cleanupNotes) \(finished.cleanupDetails)")
    check("下一轮删除三个旧版本，再下一轮无事可做",
          lab.pass(both).deletedVersions == 3 && idle(lab.pass(both)) && session.numbers == [4] && readsWhole(lab, session, 4), "")
    do {
        try session.turn()
        check("其后本机接着写得出新一版", session.current == 5 && session.numbers == [4, 5], "\(session.numbers)")
    } catch { check("其后本机接着写得出新一版", false, "\(error)") }
}

// MARK: - A pointer that came to name a version in the pending directory

/// The pointer of a session folder names a version this Mac itself moved into the pending
/// directory (what a sync delivers when a pointer of another copy of this Mac lands late).
/// The official entry puts that version back first, by the same rename, and only whole; one
/// that cannot be read whole stays where it is and is said so.
func pointedPendingVersionGoesBack() throws {
    let (lab, session) = try prepared(3, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    _ = lab.pass(both)
    try require("三个旧版本已移入待清理，留存版是第 4 版", lab.pending(session) == [1, 2, 3] && session.current == 4, "\(lab.pending(session))")
    let held = snapshot(lab.slot(session, 2))
    try recorded(lab, session, 2).write(to: session.pointer, options: .atomic)
    session.vouch()
    let back = lab.pass(both)
    check("指针指向待清理里的第 2 版：移回归档目录，其余两项照旧待清理，本轮不删任何东西",
          session.current == 2 && session.numbers == [2, 4] && lab.pending(session) == [1, 3] && lab.record(session).map(\.version) == [1, 3]
          && back.deletedVersions == 0 && back.freedBytes == 0 && back.stagedVersions == 0
          && back.cleanupDetails.contains { $0.contains("指针指向已移入待清理的第 2 版，已移回归档目录，已保留") }, "\(back.cleanupNotes) \(back.cleanupDetails)")
    let live = try? cold(lab).loadOriginal(sessionFolder: session.folder)
    check("移回的那一版逐字节未变，无缓存的读者读到的就是它，没有回退",
          snapshot(session.directory(2)) == held && live?.version == 2 && live?.fallback == false, "\(String(describing: live?.version))")
    // Whole or not at all, by each way it can fail to be: a file missing, a file changed, a
    // file the manifest does not list, or not the commit the pointer names. What is not put
    // back is not touched, said once, and goes back once it is whole again.
    let item = lab.slot(session, 1)
    let whole = snapshot(item)
    let said = "第 1 版，它未能核对完整，未移回，已保留"
    func staysPut(_ result: ImportProgress, _ body: Data) -> Bool {
        session.numbers == [2, 4] && lab.pending(session) == [1, 3] && result.stagedVersions == 0 && result.deletedVersions == 0
            && result.freedBytes == 0 && result.keptVersions == 1 && result.cleanupDetails.filter { $0.contains(said) }.count == 1
            && snapshot(item)["conversation.md"] == body
    }
    try manager.removeItem(at: item.appendingPathComponent("events/session.json"))
    try recorded(lab, session, 1).write(to: session.pointer, options: .atomic)
    session.vouch()
    let refused = lab.pass(both)
    check("指针指向的那一项缺了文件：不移回，待清理的三项都在，只说一次，并说明", staysPut(refused, whole["conversation.md"] ?? Data()),
          "\(refused.cleanupNotes) \(refused.cleanupDetails) kept=\(refused.keptVersions)")
    // The missing file back, and another one of the item changed.
    let changed = (whole["conversation.md"] ?? Data()) + Data([0x0a])
    try write(whole["events/session.json"] ?? Data(), to: item.appendingPathComponent("events/session.json"))
    try write(changed, to: item.appendingPathComponent("conversation.md"))
    let altered = lab.pass(both)
    check("指针指向的那一项有一个文件被改过：不移回，这一项一字节不动，只说一次，并说明", staysPut(altered, changed),
          "\(altered.cleanupNotes) \(altered.cleanupDetails) kept=\(altered.keptVersions)")
    // That file back, and one the manifest does not list beside it.
    let stray = Data("sync conflict copy".utf8)
    try write(whole["conversation.md"] ?? Data(), to: item.appendingPathComponent("conversation.md"))
    try write(stray, to: item.appendingPathComponent("conversation 2.md"))
    let crowded = lab.pass(both)
    check("指针指向的那一项多出清单之外的文件：不移回，这一项一字节不动，只说一次，并说明",
          staysPut(crowded, whole["conversation.md"] ?? Data()) && snapshot(item)["conversation 2.md"] == stray,
          "\(crowded.cleanupNotes) \(crowded.cleanupDetails) kept=\(crowded.keptVersions)")
    // The pointer naming another pending version by the digest of a different one: the same
    // version number by another digest is another commit, and not one that is here.
    guard let other = lab.record(session).first(where: { $0.version == 1 })?.digest else { throw Unsatisfied(label: "第 1 版在记录里") }
    let third = snapshot(lab.slot(session, 3))
    try json(Pointer(version: 3, digest: other, title: session.title)).write(to: session.pointer, options: .atomic)
    session.vouch()
    let another = lab.pass(both)
    check("指针按第 1 版的摘要指向待清理里的第 3 版：同版号异摘要不是这里的那一份，不移回，这一项一字节不动，只说一次，并说明",
          session.current == 3 && session.numbers == [2, 4] && lab.pending(session) == [1, 3] && another.stagedVersions == 0
          && another.deletedVersions == 0 && another.freedBytes == 0 && another.keptVersions == 1
          && another.cleanupDetails.filter { $0.contains("第 3 版，它未能核对完整，未移回，已保留") }.count == 1
          && snapshot(lab.slot(session, 3)) == third,
          "\(another.cleanupNotes) \(another.cleanupDetails) kept=\(another.keptVersions)")
    // Item 1 whole again, and the pointer naming it as it is: back it goes.
    try manager.removeItem(at: item.appendingPathComponent("conversation 2.md"))
    try recorded(lab, session, 1).write(to: session.pointer, options: .atomic)
    session.vouch()
    let again = lab.pass(both)
    let back2 = try? cold(lab).loadOriginal(sessionFolder: session.folder)
    check("这一项原样恢复之后：下一轮把它移回，逐字节未变，无缓存的读者读到的就是它，记录里只剩第 3 版",
          session.current == 1 && session.numbers == [1, 2, 4] && lab.pending(session) == [3] && lab.record(session).map(\.version) == [3]
          && again.stagedVersions == 0 && again.deletedVersions == 0 && again.keptVersions == 1
          && snapshot(session.directory(1)) == whole && back2?.version == 1 && back2?.fallback == false
          && again.cleanupDetails.filter { $0.contains("指针指向已移入待清理的第 1 版，已移回归档目录，已保留") }.count == 1,
          "\(again.cleanupNotes) \(again.cleanupDetails) kept=\(again.keptVersions)")
}

// MARK: - A record of items the pending directory does not have

/// A pass wrote its record and stopped before its first move. The record names two versions
/// that never left the folder: the next pass does not count them as pending, and clears the
/// record of them, without touching the versions.
func recordWithoutItemsIsCleared() throws {
    let (lab, session) = try prepared(3, copies: false, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    let old = try pointer(2, of: session.folder)
    var recorded = false, switched = false
    let policy = ArchiveRetention(reader: lab.reader, device: lab.device, settings: both, cutoff: both.historyRange.earliestDate(at: dates.now), cloud: .system)
    var lock: CommitLock? = try CommitLock.take(lab.writer.layout.stagingDirectory.appendingPathComponent("retention.lock"))
    defer { lock?.release() }
    let (out, left) = try policy.apply(session.folder, agent: agent, recorded: nil, retire: true, record: { entry in
        try lab.state.savePending([entry])
        recorded = true
    }, commit: { _, _ in fatalError("这一轮没有副本可清") }, cancelled: {
        if recorded && !switched {
            try! old.write(to: session.pointer, options: .atomic)
            switched = true
        }
        return false
    })
    lock?.release()
    lock = nil
    check("记录写下之后、第一次移入之前指针变了：一个版本也没移",
          switched && out.staged == 0 && left.isEmpty && lab.pending(session).isEmpty && session.numbers == [1, 2, 3], "\(out.kept)")
    try require("记录里却写着两个版本", lab.record(session).map(\.version) == [1, 2], "\(lab.record(session).map(\.version))")
    _ = lab.pass(both)
    check("正式入口把待清理目录里没有的记录项剔除：记录为空，三个版本都还在，指针所指的第 2 版读得完整",
          lab.record(session).isEmpty && session.numbers == [1, 2, 3] && session.current == 2 && readsWhole(lab, session), "\(lab.record(session).map(\.version))")
}

// MARK: - A tool output only the old version has (fifth review, 3)

/// An older version holds a tool call's output that the current version does not: the call is
/// still pending there and its output is gone. The current version carries every turn, but
/// not that output: the old version stays in the library, is named, and is deleted by no pass.
func toolOutputOnlyTheOldVersionHas() throws {
    let (lab, session) = try prepared(1, copies: false, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    var before = session.body
    before.toolCalls = [ToolCall(id: "e", callID: "c", name: "run", arguments: "cmd", output: "SOLE_RESULT", status: .success,
                                  startedAt: dates.yesterday, completedAt: dates.yesterday)]
    before.order.append("e")
    try session.publish(before)
    var after = before
    after.toolCalls[0].output = nil
    after.toolCalls[0].status = .pending
    after.toolCalls[0].completedAt = nil
    try session.publish(after)
    session.vouch()
    let sole = Data("SOLE_RESULT".utf8)
    try require("旧版里有工具返回值，当前版里没有",
                session.current == 3 && bytes(session.file(2, "events/session.json")).range(of: sole) != nil
                && bytes(session.file(3, "events/session.json")).range(of: sole) == nil, "\(session.current)")
    let stage = lab.pass(both)
    check("第 2 版有当前版本没有的工具返回值：不移入；第 1 版照旧移入；说明保留了什么",
          stage.stagedVersions == 1 && lab.pending(session) == [1] && session.numbers == [2, 3] && stage.deletedVersions == 0
          && stage.cleanupDetails.contains { $0.contains("第 2 版有当前版本没有的内容，已保留（工具返回值）") }, "\(stage.cleanupNotes) \(stage.cleanupDetails)")
    let again = lab.pass(both)
    check("下一轮只删除待清理的第 1 版，第 2 版还在库里，返回值也还在",
          again.deletedVersions == 1 && lab.pending(session).isEmpty && session.numbers == [2, 3]
          && snapshot(lab.library).values.contains { $0.range(of: sole) != nil } && readsWhole(lab, session), "\(again.cleanupNotes)")
    let third = lab.pass(both)
    check("再一轮不重复计数，不重复删除，说的仍是同一件事",
          third.deletedVersions == 0 && third.stagedVersions == 0 && third.removedCopies == 0 && session.numbers == [2, 3]
          && third.cleanupDetails.filter { $0.contains("工具返回值") }.count == 1, "\(third.cleanupNotes) \(third.cleanupDetails)")
}

/// The same through the importer: a source whose tool result was replaced between two scans.
/// What the second scan archived does not carry the first result; the first version is kept.
func importerKeepsAReplacedToolOutput() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    try lab.adopt(both)
    let source = lab.root.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-0000000000e6.jsonl")
    func scan(_ result: String) throws -> ImportProgress {
        let tm = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
        let rows: [[String: Any]] = [
            ["type": "message", "role": "user", "id": "u1", "timestamp": tm, "content": [["type": "input_text", "text": "demo"]]],
            ["type": "function_call", "name": "query", "id": "call1", "callId": "pair", "timestamp": tm + 1000, "arguments": "{}"],
            ["type": "function_call_result", "callId": "pair", "timestamp": tm + 2000, "output": [["type": "text", "text": result, "status": "completed"]]],
        ]
        var data = Data()
        for row in rows { data += try JSONSerialization.data(withJSONObject: row); data.append(10) }
        try write(data, to: source)
        return lab.run(both)
    }
    _ = try scan("SOLE_TOOL_RESULT")
    let first = try scan("DIFFERENT_REPLACEMENT")
    guard let folder = lab.reader.summaries().first?.folder else { throw Unsatisfied(label: "会话已归档") }
    try require("两次扫描归成两版", first.failedSessions.isEmpty && entries(folder.appendingPathComponent("versions")) == ["00000001", "00000002"],
                "\(first.cleanupNotes) \(first.failedSessions)")
    let sole = Data("SOLE_TOOL_RESULT".utf8)
    let deletion = lab.pass(both)
    check("经导入器：旧结果没有被新结果承接，第 1 版不移入、不删除，并说明",
          deletion.stagedVersions == 0 && deletion.deletedVersions == 0 && entries(folder.appendingPathComponent("versions")) == ["00000001", "00000002"]
          && deletion.cleanupDetails.contains { $0.contains("工具返回值") }, "\(deletion.cleanupNotes) \(deletion.cleanupDetails)")
    let live = try cold(lab).loadOriginal(sessionFolder: folder)
    check("旧结果仍在库里；无缓存的读者读到的是新结果，没有回退",
          snapshot(lab.library).values.contains { $0.range(of: sole) != nil } && live.version == 2 && !live.fallback
          && live.session.toolCalls.map(\.output) == ["DIFFERENT_REPLACEMENT"], "\(live.version) \(live.session.toolCalls.map(\.output))")
}

// MARK: - Another commit at the same version number (fifth review, 2)

/// The pass is told to download while it looks at a pending item, and in that moment the
/// pointer and the current version are replaced by another commit of the same version number.
/// The pass commits nothing over it, moves nothing, counts nothing, and says it did not finish.
func pointerSwappedDuringTheDownload() throws {
    let (lab, session) = try prepared(3, settings: both)
    let (other, twin) = try prepared(2, settings: both)
    defer { try? manager.removeItem(at: lab.root); try? manager.removeItem(at: other.root) }
    try twin.turn("UNIQUE_LATE")
    try evict(session.file(1, "manifest.json"))
    let sky = Sky()
    sky.confirmsAll = true
    var switched = false
    sky.onDownload = { _ in
        guard !switched, manager.fileExists(atPath: twin.directory(3).path) else { return }
        try? manager.moveItem(at: session.directory(3), to: lab.root.appendingPathComponent("backup"))
        try? manager.moveItem(at: twin.directory(3), to: session.directory(3))
        try? bytes(twin.pointer).write(to: session.pointer, options: .atomic)
        switched = true
    }
    let pass = lab.pass(both, cloud: sky.provider)
    check("下载期间指针被另一份同版号的提交换掉：原验证失效即停——不清副本、不提交、不移入、不删除",
          switched && pass.removedCopies == 0 && pass.stagedVersions == 0 && pass.deletedVersions == 0 && pass.freedBytes == 0
          && session.numbers == [1, 2, 3] && lab.pending(session).isEmpty && lab.record(session).isEmpty, "\(pass.cleanupNotes) \(pass.cleanupDetails) \(switched)")
    check("并照实说明目录变了，没有把另一份提交算成自己的", pass.cleanupDetails.contains { $0.contains("清理期间归档发生变化，本次未清除副本") },
          "\(pass.cleanupNotes) \(pass.cleanupDetails) \(pass.failedSessions)")
    check("另一份提交原样在位：指针是它的，无缓存的读者读到它的最后一句",
          bytes(session.pointer) == bytes(twin.pointer) && lastWord(lab, session.folder) == "UNIQUE_LATE 第 3 句", lastWord(lab, session.folder))
    let next = lab.pass(both, cloud: sky.provider)
    check("下一轮：归档目录变过，先不改光标，仍不移入、不删除", next.stagedVersions == 0 && next.deletedVersions == 0 && next.removedCopies == 0
          && session.numbers == [1, 2, 3] && bytes(session.pointer) == bytes(twin.pointer), "\(next.cleanupNotes)")
}

/// While the pass is deleting one pending item and is told to download, the pointer comes to
/// name another that is still in the pending directory. The pass stops at once, and has that
/// version back in the session folder before it says anything: the pointer never keeps naming
/// a version in the pending directory once the pass that saw it is over.
func pointerNamesAPendingVersionDuringDeletion() throws {
    let (lab, session) = try prepared(3, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    _ = lab.pass(both)
    try require("三个旧版本已移入待清理", lab.pending(session) == [1, 2, 3] && session.current == 4, "\(lab.pending(session))")
    let held = snapshot(lab.slot(session, 2))
    try evict(lab.slot(session, 1).appendingPathComponent("manifest.json"))
    let sky = Sky()
    sky.confirmsAll = true
    var switched = false
    let named = try recorded(lab, session, 2)
    sky.onDownload = { _ in
        guard !switched else { return }
        try? named.write(to: session.pointer, options: .atomic)
        switched = true
    }
    let pass = lab.pass(both, cloud: sky.provider)
    check("删除期间指针改指待清理里的第 2 版：删除即停，第 2 版随即移回归档目录，其余两项照旧待清理",
          switched && pass.deletedVersions == 0 && pass.freedBytes == 0 && pass.stagedVersions == 0 && session.current == 2
          && session.numbers == [2, 4] && lab.pending(session) == [1, 3] && lab.record(session).map(\.version) == [1, 3]
          && pass.cleanupDetails.contains { $0.contains("清理期间指针改指已移入待清理的第 2 版，已把它移回归档目录，已保留") },
          "\(pass.cleanupNotes) \(pass.cleanupDetails)")
    let live = try cold(lab).loadOriginal(sessionFolder: session.folder)
    check("移回的那一版逐字节未变，无缓存的读者读到的就是它，没有回退",
          snapshot(session.directory(2)) == held && live.version == 2 && !live.fallback, "\(live.version)")
    let next = lab.pass(both, cloud: sky.provider)
    check("下一轮：归档目录变过，先不改光标，不移不删", next.stagedVersions == 0 && next.deletedVersions == 0 && lab.pending(session) == [1, 3], "\(next.cleanupNotes)")
}

/// The clean snapshot is committed and, before the first older version leaves, another commit
/// takes its place: the same version number, another digest. The copies this pass cleared are
/// not cleared by the commit on disk any more, so they count for nothing; no version leaves.
func displacedCommitCountsForNothing() throws {
    let (lab, session) = try prepared(3, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    let base = bytes(session.pointer)
    try session.turn("BRANCH")
    let other = lab.root.appendingPathComponent("other-v4", isDirectory: true)
    let pointer = bytes(session.pointer)
    try manager.moveItem(at: session.directory(4), to: other)
    try write(base, to: session.pointer)
    session.vouch()
    var swapped = false
    let policy = ArchiveRetention(reader: lab.reader, device: lab.device, settings: both, cutoff: both.historyRange.earliestDate(at: dates.now), cloud: .system)
    var lock: CommitLock? = try CommitLock.take(lab.writer.layout.stagingDirectory.appendingPathComponent("retention.lock"))
    defer { lock?.release() }
    var opened: CommitRecord?
    let (out, left) = try policy.apply(session.folder, agent: agent, recorded: nil, retire: true, record: { entry in
        // Another commit of this session takes the place of the one just written.
        try lab.state.savePending([entry])
        try manager.moveItem(at: session.directory(4), to: lab.root.appendingPathComponent("own-v4", isDirectory: true))
        try manager.moveItem(at: other, to: session.directory(4))
        try write(pointer, to: session.pointer)
        swapped = true
    }, commit: { next, prior in
        let clean = try lab.writer.write(next, folder: session.folder, prior: prior, holding: lock,
                                         journal: ArchiveJournal(open: { record in opened = record }, close: { _ in }))
        return Committed(read: clean, record: opened!)
    }, cancelled: { false })
    lock?.release()
    lock = nil
    check("提交之后、移入之前被另一份同版号的提交取代：不计清除的副本，不移入任何版本",
          swapped && out.struck == 0 && out.committed == nil && out.staged == 0 && left.isEmpty && lab.pending(session).isEmpty
          && session.numbers == [1, 2, 3, 4] && out.kept.contains { $0.contains("已被另一份提交取代，未计清除的副本") }, "\(out.kept)")
    check("指针和目录是另一份提交的：无缓存的读者读到它，它带着自己的两份副本",
          bytes(session.pointer) == pointer && lastWord(lab, session.folder) == "BRANCH 第 4 句"
          && entries(session.directory(4).appendingPathComponent("files")).count == 2, lastWord(lab, session.folder))
}

/// The writer builds a version on what its caller read before. What it is given must be the
/// commit the pointer names, as it is on disk: another commit of the same version number, a
/// version a reader could only fall back from, or a manifest that is not the pointer's, and
/// the write is refused with the pointer left as it is.
func aWriteRefusesAPriorThatIsNotTheCommit() throws {
    let (lab, session) = try prepared(3, copies: false, settings: plain())
    defer { try? manager.removeItem(at: lab.root) }
    let folder = session.folder
    let own = bytes(session.pointer)
    let prior = try lab.reader.loadOriginal(sessionFolder: folder)
    let n = session.body.messages.count
    let message = Message(id: "m\(n + 1)", role: n % 2 == 0 ? .user : .assistant, sentAt: dates.yesterday.addingTimeInterval(60 * 60), text: "再一句", attachments: [])
    func refused(_ prior: LoadedSession?) -> Bool {
        do { try lab.writer.write(session.oneMore(message), folder: folder, prior: prior, readableChanges: []); return false } catch { return true }
    }
    let fork = try json(Pointer(version: 3, digest: SHA256Hex.hash(data: Data("另一份提交".utf8)), title: ""))
    try write(fork, to: session.pointer)
    check("先前读到的提交已被同版号、异摘要的另一份占掉：拒绝写入，指针和目录原样",
          refused(prior) && bytes(session.pointer) == fork && session.numbers == [1, 2, 3], "")
    try write(own, to: session.pointer)
    let index = session.file(3, "manifest.json"), data = bytes(index)
    try evict(index)
    let fallback = try? lab.reader.loadOriginal(sessionFolder: folder)
    check("指针所指的版本读不出来（读者回退到别的版本）：回退的结果不可当作当前提交，拒绝写入",
          refused(fallback) && bytes(session.pointer) == own && session.numbers == [1, 2, 3], "\(String(describing: fallback?.version)) \(String(describing: fallback?.fallback))")
    try restore(data, to: index)
    let stale = try lab.reader.loadOriginal(sessionFolder: folder)
    try write(data + Data([32]), to: index)
    check("清单与指针的摘要对不上：拒绝写入", refused(stale) && session.numbers == [1, 2, 3], "")
    try restore(data, to: index)
    let whole = try lab.reader.loadOriginal(sessionFolder: folder)
    check("指针所指的版本完整在位：照常写成第 4 版", !refused(whole) && session.current == 4, "")
}

// MARK: - A pointer that changes while versions leave (fifth review, 1)

/// The pass itself, with the pointer coming to name a version it is moving out, put in at the
/// one moment no entry can be met from without: right after the rename. The version goes back
/// by the same rename before the pass says anything, counts as nothing moved, and reads whole.
/// And with the pointer changing between two moves, the next version does not leave.
func movedVersionNamedByThePointerGoesBack() throws {
    // One version to move, and the pointer names it the moment it is in the pending directory.
    do {
        let (lab, session) = try prepared(2, copies: false, settings: both)
        defer { try? manager.removeItem(at: lab.root) }
        let held = snapshot(session.directory(1))
        let named = try pointer(1, of: session.folder)
        var asks = 0, switched = false
        let out = try direct(lab, session) { entry in try lab.state.savePending([entry]) } cancelled: {
            asks += 1
            // Asked once before the record, once before the move, once right after it.
            if asks == 3 { try! named.write(to: session.pointer, options: .atomic); switched = true }
            return false
        }
        check("指针在移入的那一瞬改指刚移走的版本：随即移回归档目录，不算移入，并说明",
              switched && out.outcome.restored == 1 && out.outcome.staged == 0 && out.left.isEmpty && session.numbers == [1, 2] && session.current == 1
              && lab.pending(session).isEmpty && out.outcome.kept.contains { $0.contains("清理期间指针改指已移入待清理的第 1 版，已把它移回归档目录，已保留") }, "\(out.outcome.kept)")
        let live = try cold(lab).loadOriginal(sessionFolder: session.folder)
        check("移回的那一版逐字节未变，无缓存的读者读到的就是它，没有回退",
              snapshot(session.directory(1)) == held && live.version == 1 && !live.fallback && live.session.messages.count == 1, "\(live.version)")
        _ = lab.pass(both)
        check("正式入口接着看：记录里那一项已没有对应的目录，剔除；两个版本都还在", lab.record(session).isEmpty && session.numbers == [1, 2], "\(lab.record(session).map(\.version))")
    }
    // Three versions, and the pointer changes after the first has left: the second does not.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: both)
        defer { try? manager.removeItem(at: lab.root) }
        let named = try pointer(1, of: session.folder)
        var asks = 0, switched = false
        let out = try direct(lab, session) { entry in try lab.state.savePending([entry]) } cancelled: {
            asks += 1
            // Before the record, before the first move, after it, and before the second.
            if asks == 4 { try! named.write(to: session.pointer, options: .atomic); switched = true }
            return false
        }
        check("两次移入之间指针改指已移走的版本：第二个版本不再移出，第一个移回，不算移入",
              switched && out.outcome.restored == 1 && out.outcome.staged == 0 && out.left.isEmpty && session.numbers == [1, 2, 3] && lab.pending(session).isEmpty,
              "\(out.outcome.kept) \(session.numbers)")
    }
    // The pass itself on a folder whose pointer names a version an earlier pass moved out.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: both)
        defer { try? manager.removeItem(at: lab.root) }
        _ = lab.pass(both)
        try require("两个旧版本在待清理目录", lab.pending(session) == [1, 2], "\(lab.pending(session))")
        let held = snapshot(lab.slot(session, 1))
        try recorded(lab, session, 1).write(to: session.pointer, options: .atomic)
        let entry = PendingSession(agent: agent, folder: session.folder.lastPathComponent, sessionID: session.body.id, versions: lab.record(session))
        // A pass that ends on an error instead of an answer is the failure of this check, and
        // is said as it.
        let out: (outcome: RetentionOutcome, left: [PendingVersion])
        do { out = try direct(lab, session, recorded: entry, record: { entry in try lab.state.savePending([entry]) }, cancelled: { false }) }
        catch { check("一轮开始时指针指向待清理里的第 1 版：先把它移回，这一轮照常把第 2 版留在待清理", false, "stopped: \(error)"); return }
        check("一轮开始时指针指向待清理里的第 1 版：先把它移回，这一轮照常把第 2 版留在待清理",
              out.outcome.restored == 1 && out.left.map(\.version) == [2] && session.numbers == [1, 3] && lab.pending(session) == [2]
              && snapshot(session.directory(1)) == held && out.outcome.deleted == 0, "\(out.outcome.kept) \(session.numbers)")
    }
}

/// The pass on one folder, as the official entry runs it but under the case's lock and with the
/// case's own hooks: no copy to clear.
private func direct(_ lab: Lab, _ session: Session, recorded: PendingSession? = nil, record: @escaping (PendingSession) throws -> Void,
                    cancelled: @escaping () -> Bool) throws -> (outcome: RetentionOutcome, left: [PendingVersion]) {
    let policy = ArchiveRetention(reader: lab.reader, device: lab.device, settings: both, cutoff: both.historyRange.earliestDate(at: dates.now), cloud: .system)
    var lock: CommitLock? = try CommitLock.take(lab.writer.layout.stagingDirectory.appendingPathComponent("retention.lock"))
    defer { lock?.release() }
    let out = try policy.apply(session.folder, agent: agent, recorded: recorded, retire: true, record: record, commit: { _, _ in fatalError("这一轮没有副本可清") }, cancelled: cancelled)
    lock?.release()
    lock = nil
    return out
}

/// Sixty versions leave one by one through the official entry, and in the instant the first
/// is in the pending directory the pointer comes to name the fifty-ninth. The version the
/// pointer names never leaves the folder, is read whole by a reader without cache and by a
/// cache that never saw the library, and the next pass takes nothing more from the folder.
func pointerChangesWhileVersionsLeave() throws {
    let (lab, session) = try prepared(60, copies: false, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    let body = bytes(session.file(59, "events/session.json"))
    let named = try pointer(59, of: session.folder)
    let first = lab.slot(session, 1).path
    let flag = DispatchGroup()
    var switched = false
    flag.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        defer { flag.leave() }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if access(first, F_OK) == 0, access(session.directory(59).path, F_OK) == 0 {
                try? named.write(to: session.pointer, options: .atomic)
                switched = true
                return
            }
            usleep(80)
        }
    }
    let pass = lab.pass(both)
    flag.wait()
    let left = lab.pending(session)
    try require("指针在第一个版本移入待清理之后改指第 59 版", switched && session.current == 59 && !left.isEmpty, "\(switched) \(session.current)")
    check("指针所指的第 59 版没有被移走；已移入的是前面的连续几版，记录与目录一致，说明变了就停",
          !left.contains(59) && left == Array(1...left.count) && lab.record(session).map(\.version) == left
          && session.numbers == Array(left.count + 1...60) && pass.stagedVersions == left.count && pass.deletedVersions == 0
          && pass.cleanupDetails.contains { $0.contains("清理期间归档发生变化") }, "\(left) \(pass.cleanupNotes) \(pass.cleanupDetails)")
    let live = try cold(lab).loadOriginal(sessionFolder: session.folder)
    check("第 59 版逐字节未变，无缓存的读者读到的就是它，没有回退",
          bytes(session.file(59, "events/session.json")) == body && live.version == 59 && !live.fallback, "\(live.version)")
    let rows = try coldRows(lab, "pointer-changed")
    check("从未见过这个资料库的缓存读到的也是第 59 版", rows.versions == [59] && rows.body?.version == 59, "\(rows.versions)")
    let retry = lab.pass(both)
    check("下一轮：指针变过的目录先不再动，待清理的几项原样受保护", retry.stagedVersions == 0 && retry.deletedVersions == 0 && lab.pending(session) == left && lab.record(session).map(\.version) == left,
          "\(retry.cleanupNotes)")
}

/// The clean snapshot is written and another commit takes its place before an older version
/// leaves: through the official entry, met as a sync delivers it. Nothing is counted, nothing
/// leaves that should not, the other commit is read whole, and once the cursor has seen the
/// folder again the session converges.
func anotherCommitAtTheSameVersion() throws {
    let (lab, session) = try prepared(3, settings: both)
    defer { try? manager.removeItem(at: lab.root) }
    let saved = bytes(session.pointer)
    try session.turn("BRANCH")
    let next = lab.root.appendingPathComponent("branch-v4", isDirectory: true)
    let new = bytes(session.pointer)
    try manager.moveItem(at: session.directory(4), to: next)
    try saved.write(to: session.pointer, options: .atomic)
    session.vouch()
    let own = lab.root.appendingPathComponent("own-v4", isDirectory: true)
    let flag = DispatchGroup()
    var st = stat()
    lstat(session.pointer.path, &st)
    let inode = st.st_ino
    var switched = false
    flag.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        defer { flag.leave() }
        let limit = Date().addingTimeInterval(20)
        var now = stat()
        while Date() < limit {
            if lstat(session.pointer.path, &now) == 0, now.st_ino != inode {
                usleep(1900)
                guard rename(session.directory(4).path, own.path) == 0 else { return }
                precondition(rename(next.path, session.directory(4).path) == 0)
                try! new.write(to: session.pointer, options: .atomic)
                switched = true
                return
            }
            usleep(50)
        }
    }
    let pass = lab.pass(both)
    flag.wait()
    let left = lab.pending(session)
    try require("提交被另一份同版号的提交取代", switched && bytes(session.pointer) == new, "\(switched)")
    // Whether the other commit landed before the write's read-back (the pass refuses its own commit
    // and says it did not finish) or after it (it goes on to the older versions and stops at once),
    // is a matter of microseconds; what must hold is the same.
    check("不计清除的副本，不删除；移入待清理的只是前面的连续几版，记录与目录一致，并说明",
          pass.removedCopies == 0 && pass.deletedVersions == 0 && (left.isEmpty || left == Array(1...left.count)) && left.count <= 3
          && lab.record(session).map(\.version) == left && session.numbers == Array(left.count + 1...4)
          && (pass.cleanupDetails.contains { $0.contains("已被另一份提交取代") } || pass.failedSessions.contains { $0.contains("归档清理未完成") }),
          "\(left) \(pass.cleanupNotes) \(pass.cleanupDetails) \(pass.failedSessions)")
    check("另一份提交读得完整，带着它自己的两份副本", lastWord(lab, session.folder) == "BRANCH 第 4 句" && entries(session.directory(4).appendingPathComponent("files")).count == 2,
          lastWord(lab, session.folder))
    let next1 = lab.pass(both), next2 = lab.pass(both)
    check("其后两轮都不再动这个目录，也不重复计数", next1.stagedVersions == 0 && next1.deletedVersions == 0 && next1.removedCopies == 0
          && next2.stagedVersions == 0 && next2.deletedVersions == 0 && next2.removedCopies == 0 && lab.pending(session) == left, "\(next1.cleanupNotes)")
    session.vouch()
    _ = lab.pass(both)
    _ = lab.pass(both)
    check("光标重新见到这个目录之后：清掉副本写成第 5 版，旧版本删尽，第三轮全零",
          session.current == 5 && session.numbers == [5] && session.currentCopies().isEmpty && idle(lab.pass(both)), "\(session.numbers) \(session.currentCopies())")
}

// MARK: - What is damaged between two phases

/// Between the pass that moved a version and the one that would delete it, the current
/// version's body is changed. The pass that finds it protects what is pending and says so;
/// it keeps protecting it after a byte-for-byte repair, until the source is scanned again
/// (changed or not): the cursor follows the folder and the session converges.
func damageBetweenPhasesRecoversOnRescan() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    try lab.adopt(both)
    let source = try Source(lab, tag: "e6")
    for id in ["a", "b", "c"] { try source.append(id, "第 " + id + " 句") }
    _ = lab.run(both)
    let folder = try Source.folder(lab)
    let versions = folder.appendingPathComponent("versions", isDirectory: true)
    try require("来源的三句归成一版", entries(versions) == ["00000001"], "\(entries(versions))")
    // Each scan publishes the next version; the cleanup that follows deletes what the scan before
    // moved and moves the version the new one replaces.
    for id in ["d", "e"] { try source.append(id, "第 " + id + " 句"); _ = lab.run(both) }
    let aside = Source.aside(lab, folder)
    func pending() -> [Int] { ((try? manager.contentsOfDirectory(atPath: aside.path)) ?? []).compactMap(Int.init).sorted() }
    try require("连续更新到第 3 版，第 2 版已移入待清理、尚未删除", entries(versions) == ["00000003"] && pending() == [2], "\(entries(versions)) \(pending())")
    let held = snapshot(Source.moved(lab, folder, 2))
    let body = folder.appendingPathComponent("versions/00000003/events/session.json")
    let whole = bytes(body)
    try write(whole + Data([32]), to: body)
    let broken = lab.pass(both)
    check("当前版本被改动：不删、不移、不释放，待清理的第 2 版逐字节受保护，并照实说明",
          broken.deletedVersions == 0 && broken.stagedVersions == 0 && broken.freedBytes == 0 && pending() == [2]
          && snapshot(Source.moved(lab, folder, 2)) == held && !broken.failedSessions.isEmpty, "\(broken.cleanupNotes) \(broken.failedSessions)")
    try write(whole, to: body)
    let repaired = lab.pass(both)
    func sentences() -> Int { (try? cold(lab).loadOriginal(sessionFolder: folder))?.session.messages.count ?? -1 }
    check("逐字节修好之后：光标还没重新见过这个目录，仍不删，待清理项照旧受保护",
          repaired.deletedVersions == 0 && repaired.stagedVersions == 0 && pending() == [2] && sentences() == 5, "\(repaired.cleanupNotes) \(pending()) \(sentences())")
    // The source is scanned again and has not changed: the scan reads the folder, finds it the
    // session it vouches for, and the cursor follows; the cleanup that follows converges.
    let rescanned = lab.run(both)
    check("来源原样再扫描一遍：光标重新跟上这个目录，待清理的第 2 版随之删除，说明里没有失败",
          rescanned.failedSessions.isEmpty && rescanned.importedThisRun == 0 && rescanned.updatedThisRun == 0
          && entries(versions) == ["00000003"] && pending().isEmpty && rescanned.deletedVersions == 1 && rescanned.stagedVersions == 0,
          "\(rescanned.cleanupNotes) \(rescanned.cleanupDetails) \(rescanned.failedSessions)")
    try source.append("f", "第 f 句")
    let updated = lab.run(both)
    check("来源有了新的一句：归档到第 4 版，第 3 版移入待清理",
          updated.failedSessions.isEmpty && entries(versions) == ["00000004"] && pending() == [3]
          && updated.stagedVersions == 1 && updated.deletedVersions == 0, "\(updated.cleanupNotes) \(updated.failedSessions)")
    let last = lab.pass(both)
    check("下一轮删除第 3 版，再一轮全零",
          last.deletedVersions == 1 && pending().isEmpty && idle(lab.pass(both)) && entries(versions) == ["00000004"], "\(last.cleanupNotes)")
    let live = try cold(lab).loadOriginal(sessionFolder: folder)
    check("无缓存的读者读到第 4 版的六句，没有回退", live.session.messages.count == 6 && live.version == 4 && !live.fallback, "\(live.version)")
}

