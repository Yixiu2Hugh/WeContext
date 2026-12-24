// The cases of what does not go as planned: a pass that stopped (by hand, and by a real kill
// from without), a version the session keeps that does not read whole here, a pending item
// that is not as it was recorded, a pointer that is late, and the writer's open commit
// records. Fixtures and the suite's list are in main.swift.
//
// This file has no top-level code of its own: it is built with main.swift, as one module.

import Foundation
import Darwin

// MARK: - A pass that stopped

/// A pass stopped at each point it can stop at, built by hand from the states a pass passes
/// through. What is on disk decides what the next pass does; nothing else is kept of it.
func interruptedPassesRecover() throws {
    let settings = clearing(input: true, output: true)
    func standby() throws -> (Lab, Session, [String: Data]) {
        let (lab, session) = try prepared(4, settings: settings)
        return (lab, session, snapshot(session.folder))
    }
    // After the clean snapshot and before anything was recorded or moved.
    do {
        let (lab, session, _) = try standby()
        defer { try? manager.removeItem(at: lab.root) }
        _ = lab.pass(settings)
        for n in 1...4 { try manager.moveItem(at: lab.slot(session, n), to: session.directory(n)) }
        try? manager.removeItem(at: lab.aside(session))
        try lab.state.savePending([])
        try? manager.removeItem(at: lab.state.directory.appendingPathComponent("retention-v1.json"))
        let again = lab.pass(settings)
        check("停在清副本之后、移入之前：不再多写一版，四个旧版本照常移入，本轮不删；下一轮删除，再下一轮无事可做",
              again.removedCopies == 0 && session.current == 5 && again.stagedVersions == 4 && again.deletedVersions == 0
              && lab.pass(settings).deletedVersions == 4 && idle(lab.pass(settings)) && readsWhole(lab, session, 4), "\(again.cleanupNotes) \(again.failedSessions)")
    }
    // After the record, before the first move: every version is still in its session folder.
    do {
        let (lab, session, before) = try standby()
        defer { try? manager.removeItem(at: lab.root) }
        try lab.state.savePending([entry(session, items(before, [1, 2, 3, 4]))])
        let again = lab.pass(settings)
        check("停在记录之后、移入之前：记录里的版本不在待清理目录，按已不在销掉；副本照常清、四个旧版本照常移入，记录重新逐项写对",
              again.removedCopies == 2 && again.stagedVersions == 4 && again.deletedVersions == 0 && session.current == 5
              && lab.record() == [entry(session, items(before, [1, 2, 3, 4]))] && again.failedSessions.isEmpty
              && lab.pass(settings).deletedVersions == 4 && idle(lab.pass(settings)), "\(again.cleanupNotes) \(again.failedSessions)")
    }
    // Between two moves.
    do {
        let (lab, session, before) = try standby()
        defer { try? manager.removeItem(at: lab.root) }
        try manager.createDirectory(at: lab.aside(session), withIntermediateDirectories: true)
        for n in [1, 2] { try manager.moveItem(at: session.directory(n), to: lab.slot(session, n)) }
        try lab.state.savePending([entry(session, items(before, [1, 2, 3, 4]))])
        let again = lab.pass(settings)
        let gone = total(part(before, 1)) + total(part(before, 2))
        check("停在移入到一半：上一轮已移入的两个这一轮删除，释放的是它们的字节；其余两个旧版本连同带副本的上一版本轮移入、不删，记录逐项对得上",
              again.deletedVersions == 2 && again.freedBytes == gone && again.stagedVersions == 2 && again.removedCopies == 2
              && lab.record() == [entry(session, items(before, [3, 4]))] && session.numbers == [5] && again.failedSessions.isEmpty
              && (1...2).allSatisfy { !manager.fileExists(atPath: lab.slot(session, $0).path) }, "\(again.cleanupNotes) \(lab.record()) \(again.failedSessions)")
        check("下一轮删除这两个，再下一轮无事可做", lab.pass(settings).deletedVersions == 2 && idle(lab.pass(settings)) && readsWhole(lab, session, 4), "")
    }
    // Inside the deletion: one item without some of its files, one emptied to its folders, one taken away.
    do {
        let (lab, session, before) = try standby()
        defer { try? manager.removeItem(at: lab.root) }
        _ = lab.pass(settings)
        let clean = snapshot(session.directory(5))
        let body = (before[prefix(1) + "conversation.md"] ?? Data()).count + (before[prefix(1) + "HANDOFF.md"] ?? Data()).count
        try manager.removeItem(at: lab.slot(session, 1).appendingPathComponent("conversation.md"))
        try manager.removeItem(at: lab.slot(session, 1).appendingPathComponent("HANDOFF.md"))
        try empty(lab.slot(session, 2))
        try manager.removeItem(at: lab.slot(session, 3))
        let again = lab.pass(settings)
        check("停在删除到一半：还剩文件的删掉剩下的，只剩文件夹的收走，已不在的销掉记录；释放的是这一轮实际删掉的字节，干净的一版一字节不动",
              again.deletedVersions == 3 && again.freedBytes == total(part(before, 1)) - body + total(part(before, 4))
              && lab.record().isEmpty && snapshot(session.directory(5)) == clean && !manager.fileExists(atPath: lab.aside(session).path)
              && again.failedSessions.isEmpty && idle(lab.pass(settings)), "\(again.cleanupNotes) \(again.failedSessions)")
    }
    // An expiry that stopped after its pointer.
    do {
        let expiry = clearing(expiry: true)
        let (lab, session) = try prepared(3, settings: expiry, old: true)
        defer { try? manager.removeItem(at: lab.root) }
        try write(try json(Pointer(version: 0, digest: "expired:3", title: "")), to: session.pointer)
        let again = lab.pass(expiry)
        check("过期停在作废指针之后：下一轮把三个版本整体移入待清理，本轮不删；再下一轮删除，然后无事可做",
              again.stagedVersions == 3 && again.deletedVersions == 0 && again.expiredCount == 0 && session.numbers.isEmpty
              && lab.record().count == 1 && lab.pass(expiry).deletedVersions == 3 && lab.record().isEmpty && idle(lab.pass(expiry)), "\(again.cleanupNotes)")
    }
    // The record is gone: what sits in the pending directory is nobody's to delete.
    do {
        let (lab, session) = try prepared(4, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        _ = lab.pass(plain())
        try require("三个旧版本已在待清理目录", lab.pending(session) == [1, 2, 3], "")
        let aside = lab.aside(session)
        try manager.createDirectory(at: aside.appendingPathComponent("00000009"), withIntermediateDirectories: true)
        try write(Data("多出来的".utf8), to:aside.appendingPathComponent("00000008/notes.txt"))
        let kept = snapshot(aside)
        try manager.removeItem(at: lab.state.directory.appendingPathComponent("cleanup-pending-v1.json"))
        let again = lab.pass(plain())
        let named = again.cleanupDetails.filter { $0.contains("不在移入时的记录里") }
        check("记录丢了：待清理目录里的东西一项不删、一字节不动，逐项点名；不在任何记录里的空文件夹收走",
              again.deletedVersions == 0 && again.freedBytes == 0 && again.keptVersions == 4 && named.count == 4
              && named.contains { $0.contains("「" + agent.displayName + "/" + session.folder.lastPathComponent + "/00000008」") }
              && lab.pending(session) == [1, 2, 3, 8] && snapshot(aside) == kept && again.failedSessions.isEmpty
              && readsWhole(lab, session, 4), "\(again.cleanupNotes) \(again.cleanupDetails)")
        check("再维护一次：仍原样保留，不反复处理，也不挡别的", lab.pass(plain()).deletedVersions == 0 && snapshot(aside) == kept, "")
    }
    // The session folder is gone from the library; its pending items stay and are said.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        let before = snapshot(session.folder)
        _ = lab.pass(plain())
        let kept = snapshot(lab.aside(session))
        try manager.removeItem(at: session.folder)
        let again = lab.pass(plain())
        check("会话目录已不在资料库：它的待清理项保留、记录保留，如实说明",
              again.deletedVersions == 0 && again.freedBytes == 0 && snapshot(lab.aside(session)) == kept && again.keptVersions == 1
              && lab.record() == [entry(session, items(before, [1, 2]))]
              && again.failedSessions.contains { $0.contains("会话目录已不在资料库，其待清理项已保留") }, "\(again.cleanupNotes) \(again.failedSessions)")
    }
}

/// A lab with one session of `turns` versions, its cursor vouching and `settings` saved. The
/// session of the expiring mode started 400 days ago.
func built(_ settings: LocalSettings, _ turns: Int, copies: Bool) throws -> (Lab, Session) {
    try prepared(turns, copies: copies, settings: settings, old: settings.rollingRetention == true)
}

/// Whether version `n` of `session` is still exactly what it was, in its session folder or in
/// the pending directory.
func intact(_ lab: Lab, _ session: Session, _ n: Int, _ before: [String: Data]) -> Bool {
    if manager.fileExists(atPath: session.directory(n).path) { return snapshot(session.directory(n)) == part(before, n) }
    return manager.fileExists(atPath: lab.slot(session, n).path) && snapshot(lab.slot(session, n)) == part(before, n)
}

/// Whether what is left of version `n` in the pending directory is its own files with their own
/// bytes, which is all a deletion that stopped inside the item can leave.
func onlyLacking(_ lab: Lab, _ session: Session, _ before: [String: Data], _ n: Int) -> Bool {
    let whole = part(before, n)
    return snapshot(lab.slot(session, n)).allSatisfy { whole[$0.key] == $0.value }
}

/// Passes until one has nothing left to do, at most eight, and says how many it took. Nothing
/// outside the pass brings anything up to date: not the cursor, were a killed pass cut between
/// its clean snapshot and the progress it saves. The pass makes do with what is on disk.
func recover(_ lab: Lab, _ settings: LocalSettings) -> Int {
    var count = 0
    while true {
        count += 1
        let result = lab.pass(settings)
        if idle(result) || count >= 8 { return count }
    }
}

/// Runs one pass of `mode` on the lab at its root in a child process, kills it without
/// warning `after` seconds in, and waits for it. False when the child was not running the
/// pass by then: that is no kill inside a pass.
func cutInside(_ lab: Lab, _ mode: String, after seconds: Double) throws -> Bool {
    let child = Process()
    child.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--pass", lab.root.path, mode]
    let started = lab.root.appendingPathComponent("started")
    try? manager.removeItem(at: started)
    try child.run()
    let limit = Date().addingTimeInterval(30)
    while !manager.fileExists(atPath: started.path), child.isRunning, Date() < limit { usleep(2_000) }
    guard child.isRunning, manager.fileExists(atPath: started.path) else { child.terminate(); child.waitUntilExit(); return false }
    usleep(useconds_t(max(0, seconds) * 1_000_000))
    let inside = child.isRunning
    kill(child.processIdentifier, SIGKILL)
    child.waitUntilExit()
    return inside
}

/// The app is killed without warning while the pass runs: before, inside and after the moves,
/// and before, inside and after the deletions. Afterwards the version the pointer names reads
/// whole, nothing is lost, and the passes that follow converge, with nothing deleted twice.
func forceQuitsRecover() throws {
    let turns = 40
    var cuts = 0, runs = 0
    for mode in ["plain", "clear", "expire"] {
        let settings = modeSettings(mode)
        // How long a pass of this kind takes to move and to delete, to cut inside each.
        let (twin, _) = try built(settings, turns, copies: mode != "expire")
        let started = Date()
        _ = twin.pass(settings)
        let moving = Date().timeIntervalSince(started)
        let again = Date()
        _ = twin.pass(settings)
        let deleting = Date().timeIntervalSince(again)
        try? manager.removeItem(at: twin.root)
        for step in 0..<6 {
            let fraction = 0.08 + 0.84 * Double(step) / 5
            let tag = "强退（\(mode)，\(Int(fraction * 100))%）"
            let (lab, first) = try built(settings, turns, copies: mode != "expire")
            defer { try? manager.removeItem(at: lab.root) }
            let before = snapshot(first.folder)
            runs += 1
            let cut = try cutInside(lab, mode, after: fraction * moving)
            cuts += cut ? 1 : 0
            let live = (try? cold(lab).loadOriginal(sessionFolder: first.folder)).map { !$0.fallback && $0.session.messages.count == turns } ?? false
            check("\(tag) 移入阶段被强退：指针没作废时它所指的版本完整可读，一句不少", mode == "expire" || live, "")
            check("\(tag) 移入阶段被强退：一版也没丢，每一版都原样在会话目录或待清理目录里",
                  (1...turns).allSatisfy { intact(lab, first, $0, before) }, "")
            check("\(tag) 移入阶段被强退：待清理目录里的每一项都在记录里",
                  lab.pending(first).allSatisfy { Set(lab.record(first).map(\.version)).contains($0) }, "\(lab.pending(first)) 对 \(lab.record(first).map(\.version))")
            let done = recover(lab, settings)
            check("\(tag) 移入阶段被强退：之后 \(done) 次维护收敛，再维护零重复删除",
                  idle(lab.pass(settings)) && lab.record().isEmpty && !manager.fileExists(atPath: lab.aside(first).path)
                  && (mode == "expire" ? first.numbers.isEmpty : first.numbers.count == 1 && readsWhole(lab, first, turns)),
                  "\(first.numbers.count) 个版本，记录 \(lab.record()) \(first.current)")
            if mode == "expire" { continue }
            let second = try Session(lab, id: "00000000-0000-4000-8000-0000000000c2", title: "清空阶段", copies: true)
            for _ in 1...turns { _ = try second.turn() }
            second.vouch()
            let earlier = snapshot(second.folder)
            _ = lab.pass(settings)
            try require("\(tag) 清空阶段：先移入 \(lab.record(second).count) 个旧版本", lab.record(second).count >= turns - 1, "")
            runs += 1
            let cutAgain = try cutInside(lab, mode, after: fraction * deleting)
            cuts += cutAgain ? 1 : 0
            check("\(tag) 清空阶段被强退：留存版完整可读；待清理项只可能少了文件，剩下的都是原来的字节",
                  readsWhole(lab, second, turns) && readsWhole(lab, first, turns) && (1...turns).allSatisfy { onlyLacking(lab, second, earlier, $0) }, "")
            check("\(tag) 清空阶段被强退：待清理目录里的每一项都在记录里",
                  lab.pending(second).allSatisfy { Set(lab.record(second).map(\.version)).contains($0) }, "\(lab.pending(second)) 对 \(lab.record(second).map(\.version))")
            let finished = recover(lab, settings)
            let settled = lab.pass(settings)
            check("\(tag) 清空阶段被强退：之后 \(finished) 次维护收敛，再维护零重复删除",
                  idle(settled) && lab.record().isEmpty && !manager.fileExists(atPath: lab.aside(second).path)
                  && second.numbers.count == 1 && readsWhole(lab, second, turns) && readsWhole(lab, first, turns),
                  fails(["再无事可做", idle(settled)], ["无记录", lab.record().isEmpty], ["无待清理目录", !manager.fileExists(atPath: lab.aside(second).path)],
                        ["只剩一版", second.numbers.count == 1], ["留存版完整", readsWhole(lab, second, turns)], ["前一会话完整", readsWhole(lab, first, turns)])
                  + " \(settled.cleanupNotes) \(settled.cleanupDetails) \(second.numbers.count) 个版本，记录 \(lab.record()) 目录 \(lab.pending(second))")
        }
    }
    check("强退检查的每一次都是在维护进行中杀掉的（至少一半）", cuts * 2 >= runs, "\(cuts)/\(runs)")
}

// MARK: - The version the session keeps, and the items, as they are now

/// Nothing leaves or is deleted on the strength of an earlier pass. A version the session
/// keeps that is not whole here holds everything, and a reader without a cache gets a definite
/// answer about it.
func abnormalRetainedVersionKeepsPending() throws {
    let settings = clearing(input: true, output: true)
    // An optional file of the version the session keeps is only in the cloud.
    do {
        let (lab, session) = try prepared(3)
        defer { try? manager.removeItem(at: lab.root) }
        let picture = session.file(3, "attachments/" + plainName), data = bytes(picture)
        try evict(picture)
        let result = lab.pass(settings)
        let live = try? cold(lab).load(sessionFolder: session.folder)
        check("留存版有文件尚未下载：不移入、不删除、不清副本，说明原因",
              result.unreadable == 1 && result.stagedVersions == 0 && result.deletedVersions == 0 && result.removedCopies == 0
              && session.numbers == [1, 2, 3] && session.current == 3 && !manager.fileExists(atPath: lab.aside(session).path)
              && result.cleanupNotes == ["1 个会话的当前版本未完整读取，其旧版本和待清理项已保留。"], "\(result.cleanupNotes) \(session.numbers)")
        check("无缓存读取给出确定结果：正文读得出，那个文件标为尚未下载",
              live?.version == 3 && live?.fallback == false && live?.fileVerification("attachments/" + plainName) == .evicted
              && live?.session.messages.count == 3, "v\(live?.version ?? 0) \(String(describing: live?.fileVerification("attachments/" + plainName)))")
        try restore(data, to: picture)
        check("文件回来后照常完成", lab.pass(settings).stagedVersions == 3 && session.current == 4 && lab.pass(settings).deletedVersions == 3
              && idle(lab.pass(settings)) && readsWhole(lab, session, 3), "")
    }
    // The body of the version the session keeps is changed.
    do {
        let (lab, session) = try prepared(3)
        defer { try? manager.removeItem(at: lab.root) }
        let body = session.file(3, "events/session.json")
        try write(bytes(body) + Data([32]), to: body)
        let result = lab.pass(settings)
        let live = try? cold(lab).load(sessionFolder: session.folder)
        check("留存版正文被改：指针、清单和正文对不上，整个会话一动不动（不移、不删、不清副本），如实说明已保留",
              result.stagedVersions == 0 && result.deletedVersions == 0 && result.removedCopies == 0 && session.numbers == [1, 2, 3]
              && result.keptVersions == 0 && result.keptForGood == 0 && result.deferredCleanup == 1
              && result.failedSessions == ["WorkBuddy · 归档目录与其中记录的身份不一致，已保留该会话及其文件副本。"]
              && result.cleanupNotes == ["1 个会话本次未能完整读取，其文件副本暂未清理，下次归档时再处理。"], "\(result.cleanupNotes) \(result.failedSessions)")
        check("无缓存读取给出确定结果：这一版读不成，退回上一版并说明是退回", live?.fallback == true && live?.version == 2
              && live?.session.messages.count == 2, "v\(live?.version ?? 0)")
    }
    // Items are waiting, and an optional file of the version the session keeps is changed: no
    // version below the pointer is left to fall back on.
    do {
        let (lab, session) = try prepared(4)
        defer { try? manager.removeItem(at: lab.root) }
        _ = lab.pass(settings)
        try require("旧版本已移入待清理", session.numbers == [5] && lab.record(session).count == 4, "")
        let aside = snapshot(lab.aside(session))
        let picture = session.file(5, "attachments/" + plainName), data = bytes(picture)
        try write(data + Data([1]), to: picture)
        let result = lab.pass(settings)
        check("待清理项在等、留存版的文件被改：一项也不删、不计释放，逐项点名保留",
              result.deletedVersions == 0 && result.freedBytes == 0 && result.unreadable == 1 && snapshot(lab.aside(session)) == aside
              && lab.record(session).count == 4 && result.cleanupDetails.contains { $0.contains("待清理的第 1、2、3、4 版未能核对一致") }
              && result.cleanupNotes.contains("1 个会话的当前版本未完整读取，其旧版本和待清理项已保留。"), "\(result.cleanupNotes) \(result.cleanupDetails)")
        check("无缓存读取给出确定结果：留存版读不成完整的，目录里也没有更早的版本可退",
              (try? cold(lab).load(sessionFolder: session.folder)) == nil, "")
        try restore(data, to: picture)
        check("文件恢复后照常删除四个旧版本，然后无事可做", lab.pass(settings).deletedVersions == 4 && idle(lab.pass(settings)) && readsWhole(lab, session, 4), "")
    }
}

/// A pending item is read again before anything of it goes, against its record and against
/// the version the session keeps now. One that is not as recorded stays whole and is named;
/// the others go.
func pendingItemsAreCheckedBeforeTheyGo() throws {
    let settings = clearing(input: true, output: true)
    // In the cloud's library: a file of one item is still only in the cloud.
    do {
        let (lab, session) = try prepared(4)
        defer { try? manager.removeItem(at: lab.root) }
        let sky = Sky()
        let cloud = sky.provider as CloudSync.Provider?
        _ = lab.pass(settings)
        sky.confirm(session.folder)
        sky.confirm(lab.aside(session))
        try require("四个旧版本已移入待清理，留存版已确认上传", session.numbers == [5] && lab.record(session).count == 4, "")
        let before = snapshot(lab.aside(session))
        let evicted = lab.slot(session, 2).appendingPathComponent("files/" + inputName), data = bytes(evicted)
        try evict(evicted)
        let aside = snapshot(lab.aside(session))
        let held = lab.pass(settings, cloud: cloud)
        check("云占位（尚未下载）的文件不删：它所在的待清理项整项保留、一字节不动，不计释放，并请求下载；其余三项照常删除，释放的是它们的字节",
              held.deletedVersions == 3 && held.freedBytes == [1, 3, 4].reduce(0) { $0 + total(item(before, $1)) } && held.keptVersions == 1
              && sky.asked.contains { $0.lastPathComponent == inputName }
              && held.cleanupDetails.contains { $0.contains("待清理的第 2 版未能核对一致") } && held.failedSessions.isEmpty
              && lab.record(session).map(\.version) == [2] && snapshot(lab.slot(session, 2)) == item(aside, 2)
              && !manager.fileExists(atPath: lab.slot(session, 1).path) && !manager.fileExists(atPath: lab.slot(session, 3).path)
              && !manager.fileExists(atPath: lab.slot(session, 4).path),
              "\(held.cleanupNotes) \(held.cleanupDetails)")
        try restore(data, to: evicted)
        let rest = item(before, 2)
        let last = lab.pass(settings, cloud: cloud)
        check("文件下载回来后删除它，释放的是它的字节，然后无事可做",
              last.deletedVersions == 1 && last.freedBytes == total(rest) && idle(lab.pass(settings, cloud: cloud))
              && !manager.fileExists(atPath: lab.aside(session).path) && readsWhole(lab, session, 4), "\(last.cleanupNotes)")
    }
    // Not as the record has it: a manifest replaced, a file changed, a file that is not in the manifest.
    do {
        let (lab, session) = try prepared(5)
        defer { try? manager.removeItem(at: lab.root) }
        _ = lab.pass(settings)
        try require("五个旧版本已移入待清理", session.numbers == [6] && lab.record(session).count == 5, "")
        let aside = lab.aside(session)
        let whole = [4, 5].reduce(0) { $0 + total(snapshot(lab.slot(session, $1))) }
        var replaced = try JSONSerialization.jsonObject(with: bytes(lab.slot(session, 1).appendingPathComponent("manifest.json"))) as! [String: Any]
        replaced["title"] = "被换过的清单"
        try write(try JSONSerialization.data(withJSONObject: replaced, options: .sortedKeys), to: lab.slot(session, 1).appendingPathComponent("manifest.json"))
        try write(bytes(lab.slot(session, 2).appendingPathComponent("conversation.md")) + Data([32]), to: lab.slot(session, 2).appendingPathComponent("conversation.md"))
        try write(Data("多出来的".utf8), to:lab.slot(session, 3).appendingPathComponent("extra.txt"))
        let touched = snapshot(aside)
        let result = lab.pass(settings)
        let kept = ["00000001/", "00000002/", "00000003/"]
        check("与移入时的记录不一致的三项（清单被换、文件被改、多出文件）整项保留、一字节不动并点名；一致的两项删除；不挡别的",
              result.deletedVersions == 2 && result.freedBytes == whole
              && lab.record(session).map(\.version) == [1, 2, 3] && result.keptVersions == 3
              && result.cleanupDetails.contains { $0.contains("待清理的第 1、2、3 版未能核对一致") } && result.failedSessions.isEmpty
              && kept.allSatisfy { prefix in touched.filter { $0.key.hasPrefix(prefix) } == snapshot(aside).filter { $0.key.hasPrefix(prefix) } },
              "\(result.cleanupNotes) \(result.cleanupDetails)")
        let again = lab.pass(settings)
        check("再维护一次：三项仍原样保留，不反复删除，也不计入释放", again.deletedVersions == 0 && again.freedBytes == 0 && again.keptVersions == 3
              && kept.allSatisfy { prefix in touched.filter { $0.key.hasPrefix(prefix) } == snapshot(aside).filter { $0.key.hasPrefix(prefix) } }, "\(again.cleanupNotes)")
    }
    // The record of this folder names another session. Its items are then not known to be
    // older versions of the session that is here: they stay, named, and the record is left as
    // it was found, until a record says whose they are.
    do {
        let (lab, session) = try prepared(3)
        defer { try? manager.removeItem(at: lab.root) }
        _ = lab.pass(settings)
        try require("三个旧版本已移入待清理", session.numbers == [4] && lab.record(session).count == 3, "")
        let aside = snapshot(lab.aside(session))
        let stranger = PendingSession(agent: agent, folder: session.folder.lastPathComponent,
                                      sessionID: "00000000-0000-4000-8000-0000000000c9", versions: lab.record(session))
        try lab.state.savePending([stranger])
        let held = lab.pass(settings)
        check("记录写的是别的会话：三项一项不删、一字节不动、不计释放，逐项点名，记录原样保留；留存版照常可读",
              held.deletedVersions == 0 && held.freedBytes == 0 && lab.record() == [stranger]
              && snapshot(lab.aside(session)) == aside && held.keptVersions == 3
              && held.cleanupDetails.contains { $0.contains("待清理的第 1、2、3 版未能核对一致") }
              && held.failedSessions.isEmpty && !held.cleanupNotes.contains { $0.contains("已删除") } && readsWhole(lab, session, 3),
              "\(held.cleanupNotes) \(held.cleanupDetails)")
        try lab.state.savePending([entry(session, lab.record(session))])
        let done = lab.pass(settings)
        check("记录改回本会话之后照常删除三项，释放的是它们的字节，记录清空，然后无事可做",
              done.deletedVersions == 3 && done.freedBytes == total(aside) && lab.record().isEmpty && idle(lab.pass(settings)), "\(done.cleanupNotes)")
    }
    // The version the session keeps is not the one the items were moved beside: a pointer came
    // that names a version without a turn of one of them. Each item is asked again against the
    // version kept now.
    do {
        let (lab, session) = try prepared(2, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        let at = dates.yesterday.addingTimeInterval(600)
        _ = try session.publish(session.oneMore(Message(id: "m3", role: .assistant, sentAt: at, text: "只在第三版里的一句")))
        session.vouch()
        _ = lab.pass(plain())
        try require("两个旧版本已移入待清理，留存版是第 3 版", session.numbers == [3] && lab.pending(session) == [1, 2], "\(session.numbers)")
        let aside = snapshot(lab.aside(session))
        // Another copy of the app archived a fourth version from the first turn alone.
        var forked = session.body
        forked.messages = [forked.messages[0]]
        forked.order = [forked.order[0]]
        _ = try session.publish(session.following(forked, with: Message(id: "m4", role: .user, sentAt: at.addingTimeInterval(60), text: "第四版的另一句")))
        session.vouch()
        let held = lab.pass(plain())
        check("留存版换成没有第 2 版那一句的第 4 版：待清理的第 2 版整项保留、一字节不动、点名；第 1 版照常删除，释放的是它的字节；目录里的第 3 版同样保留",
              held.deletedVersions == 1 && held.freedBytes == total(item(aside, 1)) && lab.pending(session) == [2]
              && snapshot(lab.slot(session, 2)) == item(aside, 2) && session.numbers == [3, 4]
              && held.cleanupDetails.contains { $0.contains("待清理的第 2 版未能核对一致") }
              && held.cleanupDetails.contains { $0.contains("第 3 版有当前版本没有的内容，已保留") } && held.failedSessions.isEmpty,
              "\(held.cleanupNotes) \(held.cleanupDetails)")
        let again = lab.pass(plain())
        check("再维护一次：第 2 版仍保留，不重删、不计释放", again.deletedVersions == 0 && again.freedBytes == 0 && lab.pending(session) == [2], "\(again.cleanupNotes)")
    }
}

// MARK: - A pointer that is late

/// A version directory above the pointer is never taken for the latest version: not by the
/// cleanup, which leaves everything where it is until a pointer reaches it, and not by the
/// writer, which refuses to build over it, an ordinary archive as much as a clean snapshot.
func latePointer() throws {
    let settings = plain()
    // The pointer arrives: the passes that follow converge on the version it names.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        let old = bytes(session.pointer)
        _ = try session.turn("新一版")
        let fresh = bytes(session.pointer)
        try write(old, to: session.pointer)
        session.vouch()
        let before = snapshot(session.folder)
        var refused: Error?
        do { _ = try session.publish(session.oneMore(Message(id: "m5", role: .user, sentAt: dates.yesterday.addingTimeInterval(600), text: "再一句"))) }
        catch { refused = error }
        check("有比指针新的版本目录时：写入器不提交（普通归档同样适用），指针和目录原样不动",
              (refused as? StorageError) == .ahead && bytes(session.pointer) == old && session.numbers == [1, 2, 3, 4], "\(String(describing: refused))")
        let result = lab.pass(settings)
        let live = try? cold(lab).loadOriginal(sessionFolder: session.folder)
        check("清理不把它当最新版：一个旧版本也不移、不删，全部保留并说明；读者读的仍是指针所指的第 3 版",
              result.stagedVersions == 0 && result.deletedVersions == 0 && result.removedCopies == 0 && snapshot(session.folder) == before
              && result.cleanupDetails.contains { $0.contains("有比当前指针新的版本目录（第 4 版）") }
              && live?.version == 3 && live?.session.messages.count == 3, "\(result.cleanupNotes) \(result.cleanupDetails)")
        try write(fresh, to: session.pointer)
        session.vouch()
        let arrived = lab.pass(settings)
        check("指针到达后：下一次维护照常移入三个旧版本，再下一轮删除，再下一轮无事可做",
              arrived.stagedVersions == 3 && session.numbers == [4] && lab.pass(settings).deletedVersions == 3 && idle(lab.pass(settings))
              && readsWhole(lab, session, 4), "\(arrived.cleanupNotes)")
    }
    // The pointer that arrives names a version that does not carry everything of an older one.
    do {
        let (lab, session) = try prepared(2, copies: false, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        let at = dates.yesterday.addingTimeInterval(600)
        _ = try session.publish(session.oneMore(Message(id: "m3", role: .assistant, sentAt: at, text: "只在第三版里的一句")))
        let third = bytes(session.pointer)
        var fourth = session.body
        fourth.messages.removeLast()
        fourth.order.removeLast()
        _ = try session.publish(session.following(fourth, with: Message(id: "m4", role: .user, sentAt: at.addingTimeInterval(60), text: "第四版的另一句")))
        try write(third, to: session.pointer)
        session.vouch()
        _ = lab.pass(settings)
        try require("指针迟到时一个旧版本也没移", session.numbers == [1, 2, 3, 4] && lab.record().isEmpty, "\(session.numbers)")
        try write(try pointer(4, of: session.folder), to: session.pointer)
        session.vouch()
        let result = lab.pass(settings)
        check("迟到的新版没有承接旧版的全部内容：那一版保留并点名，其余照常移入，再下一轮删除",
              result.stagedVersions == 2 && session.numbers == [3, 4] && lab.record(session).map(\.version) == [1, 2]
              && result.cleanupDetails.contains { $0.contains("第 3 版有当前版本没有的内容，已保留") }
              && lab.pass(settings).deletedVersions == 2 && session.numbers == [3, 4], "\(result.cleanupNotes) \(result.cleanupDetails)")
    }
}

/// What the writer keeps of a write it did not finish: a version directory already in the
/// session folder whose pointer was not written is finished by the next pass, from its
/// record; a record whose directory never came is dropped.
func commitRecords() throws {
    // A record whose directory never arrived.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        try lab.state.saveCommits([CommitRecord(agent: agent, folder: session.folder.lastPathComponent, version: 9, digest: String(repeating: "0", count: 64), base: nil)])
        let result = lab.pass(plain())
        check("只写了记录、目录没到位：记录作废，不留后患；清理照常", lab.state.loadCommits().isEmpty && result.stagedVersions == 2
              && session.numbers == [3] && result.failedSessions.isEmpty, "\(result.cleanupNotes) \(result.failedSessions)")
    }
    // The directory arrived, the pointer was not written.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        let old = bytes(session.pointer)
        _ = try session.turn("写到一半")
        let fresh = bytes(session.pointer)
        try write(old, to: session.pointer)
        try lab.state.saveCommits([CommitRecord(agent: agent, folder: session.folder.lastPathComponent, version: 4,
                                                digest: SHA256Hex.hash(data: bytes(session.file(4, "manifest.json"))), base: old)])
        let result = lab.pass(plain())
        let live = try? cold(lab).loadOriginal(sessionFolder: session.folder)
        check("目录已移入、指针还没写：下一次维护先把指针补上，光标凭这条写入记录跟上，读到的就是写完的那一版；旧版本这一轮移入、不删",
              bytes(session.pointer) == fresh && live?.version == 4 && live?.fallback == false && live?.session.messages.count == 4
              && lab.state.loadCommits().isEmpty && result.stagedVersions == 3 && result.deletedVersions == 0 && session.numbers == [4]
              && session.cursor?.version == 4 && result.failedSessions.isEmpty, "v\(live?.version ?? 0) \(result.cleanupNotes) \(result.failedSessions)")
        check("下一轮删除三个，再下一轮无事可做", lab.pass(plain()).deletedVersions == 3 && idle(lab.pass(plain())), "")
    }
    // Retired, and a directory above arrived.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        try manager.copyItem(at: session.directory(3), to: session.directory(4))
        try write(try json(Pointer(version: 0, digest: "expired:3", title: "")), to: session.pointer)
        var refused: Error?
        do { _ = try lab.writer.write(session.oneMore(Message(id: "m4", role: .user, sentAt: dates.yesterday.addingTimeInterval(240), text: "再一句")), folder: session.folder, prior: nil) }
        catch { refused = error }
        let result = lab.pass(plain())
        check("已作废的会话上出现多出来的版本目录：重新归档同样不提交；清理一个也不动",
              (refused as? StorageError) == .ahead && session.numbers == [1, 2, 3, 4] && result.stagedVersions == 0 && result.deletedVersions == 0
              && lab.record().isEmpty, "\(String(describing: refused)) \(result.cleanupNotes)")
    }
}
