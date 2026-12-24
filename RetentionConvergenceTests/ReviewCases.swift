// The cases the independent reviews left, each under the rules of this release: what arrives
// out of order, what changes while the pass works, what the cloud has not confirmed, what
// cannot be read, what is not this pass's to touch, and what the ledger may stand for. The
// probes of the reviews (candidate 4's RetentionConvergenceTests among them) were written for
// the staging state machine this release does not have; what each of them was protecting is
// asserted here by its outcome. Fixtures and the suite's list are in main.swift.
//
// This file has no top-level code of its own: it is built with main.swift, as one module.

import Foundation
import Darwin

// MARK: - Fixtures of these cases

/// Puts `data` where the file at `url` was, as another file: a new inode, the way a sync or an
/// editor that saves whole files does it.
@discardableResult
func swap(_ data: Data, to url: URL) throws -> URL {
    let other = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".incoming")
    try data.write(to: other)
    guard rename(other.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return url
}

/// Sets what may be done with `url`: 0 takes every access away, 0o644 and 0o755 give a file's
/// and a folder's back.
func permit(_ url: URL, _ mode: mode_t) { _ = chmod(url.path, mode) }

/// A lab whose one session had `turns` versions with copies: one pass committed the clean one
/// and, once the cloud had it, another moved the rest into the pending directory. The state a
/// deleting pass starts from, and what the pending directory held then.
func loaded(_ turns: Int = 4) throws -> (Lab, Session, Sky, [String: Data]) {
    let settings = clearing(input: true, output: true)
    let (lab, session) = try prepared(turns, settings: settings)
    let sky = Sky()
    _ = lab.pass(settings, cloud: sky.provider)
    sky.confirm(lab.library)
    _ = lab.pass(settings, cloud: sky.provider)
    try require("旧版本已移入待清理，留存版已确认上传", session.current == turns + 1 && lab.record(session).count == turns,
                "\(session.current) \(lab.record(session).map(\.version))")
    return (lab, session, sky, snapshot(lab.aside(session)))
}

/// A source of the importer's own under the lab's home: one JSONL, a line to a message, and
/// the one blob every picture of it shows.
final class Source {
    let lab: Lab
    let file: URL
    let blob: URL
    private var lines = [Data]()

    init(_ lab: Lab, tag: String) throws {
        self.lab = lab
        file = lab.root.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-0000000000" + tag + ".jsonl")
        blob = lab.root.appendingPathComponent(".workbuddy/blobs/blob-" + tag)
        try write(png, to: blob)
    }

    /// Adds a message showing `pictures` copies of the picture, which are all the one blob. Each
    /// message is a minute after the one before it.
    func append(_ id: String, _ text: String, pictures: Int = 0) throws {
        var content: [[String: Any]] = (0..<pictures).map {
            ["type": "image_blob_ref", "blob_id": id + "-\($0)", "blob_path": blob.path, "mime": "image/png", "original_filename": "same.png"]
        }
        content.append(["type": "input_text", "text": text])
        let at = dates.yesterday.addingTimeInterval(Double(lines.count) * 60)
        lines.append(try JSONSerialization.data(withJSONObject: ["type": "message", "role": "user", "id": id,
                                                                "timestamp": Int64(at.timeIntervalSince1970 * 1000), "content": content]) + Data([10]))
        try write(lines.reduce(into: Data()) { $0.append($1) }, to: file)
    }

    /// The one session the source was archived as.
    static func folder(_ lab: Lab) throws -> URL {
        guard let folder = lab.reader.summaries().first?.folder else { throw Unsatisfied(label: "会话已归档") }
        return folder
    }

    /// This Mac's pending directory of that session, and what sits in it under version `n`.
    static func aside(_ lab: Lab, _ folder: URL) -> URL {
        lab.library.appendingPathComponent(".cleanup/" + lab.device.id + "/WorkBuddy/" + folder.lastPathComponent, isDirectory: true)
    }
    static func moved(_ lab: Lab, _ folder: URL, _ n: Int) -> URL {
        aside(lab, folder).appendingPathComponent(String(format: "%08d", n), isDirectory: true)
    }

    /// What the version on disk holds for every picture, over all messages: its category
    /// ("ordinary" for none) and the file it is stored as ("nil" for none).
    func pictures() throws -> [String] {
        let live = try lab.reader.loadOriginal(sessionFolder: try Self.folder(lab))
        return live.session.messages.flatMap(\.attachments).map { ($0.category ?? "ordinary") + " " + ($0.archivedRelativePath ?? "nil") }.sorted()
    }
}

/// The names at the root of the folder a snapshot was taken of: what listing that folder gives,
/// folders included.
func tops(_ snapshot: [String: Data]) -> [String] {
    Set(snapshot.keys.map { String($0.split(separator: "/").first ?? "") }).sorted()
}

/// What the ledger on disk says, by folder.
func ledger(_ lab: Lab) throws -> [String: RetentionStamp] {
    try decode([String: RetentionStamp].self, bytes(lab.state.directory.appendingPathComponent("retention-v1.json")))
}

// MARK: - What arrives out of order

/// A version directory that is here before the pointer that names it is never taken for the
/// latest version: no archive is built over it, the cleanup's clean snapshot as little as an
/// ordinary archive, and nothing leaves the folder. When its pointer comes, the passes that
/// follow converge.
func outOfOrderArrivals() throws {
    let settings = clearing(input: true, output: true)
    // The directory of a later version arrived, its pointer did not.
    do {
        let (lab, session) = try prepared(1, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        _ = try session.turn("只在第二版里的一句")
        let due = bytes(session.pointer)
        try write(try pointer(1, of: session.folder), to: session.pointer)
        session.vouch()
        let before = snapshot(session.folder)
        let held = lab.pass(settings)
        check("只到了目录、没到指针：清副本不另写一版，一个旧版本不移、不删，原样保留并点名",
              held.removedCopies == 0 && held.stagedVersions == 0 && held.deletedVersions == 0 && session.numbers == [1, 2] && session.current == 1
              && snapshot(session.folder) == before && held.cleanupDetails.contains { $0.contains("有比当前指针新的版本目录（第 2 版）") },
              "\(held.cleanupNotes) \(held.cleanupDetails)")
        var refused: Error?
        do { _ = try session.publish(session.oneMore(Message(id: "m9", role: .user, sentAt: dates.now, text: "本机的一句"))) } catch { refused = error }
        check("指针到达之前，普通归档同样不提交", (refused as? StorageError) == .ahead && session.numbers == [1, 2] && session.current == 1,
              "\(String(describing: refused))")
        try write(due, to: session.pointer)
        session.vouch()
        let arrived = lab.pass(settings)
        check("指针到达后照常：清副本、旧版本移入，下一轮删除，再下一轮无事可做",
              arrived.removedCopies == 2 && session.numbers == [3] && arrived.stagedVersions == 2 && lab.pass(settings).deletedVersions == 2
              && idle(lab.pass(settings)) && readsWhole(lab, session, 2), "\(arrived.cleanupNotes)")
    }
    // The same event with another text, archived by another copy of this app. Its pointer names
    // that version; this Mac's own, with the other text, is above it.
    do {
        let (lab, session) = try prepared(1, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        let at = dates.yesterday.addingTimeInterval(600)
        _ = try session.publish(session.oneMore(Message(id: "m2", role: .assistant, sentAt: at, text: "另一处写的第 2 句")))
        let theirs = bytes(session.pointer)
        var base = session.body
        base.messages.removeLast()
        base.order.removeLast()
        _ = try session.publish(session.following(base, with: Message(id: "m2", role: .assistant, sentAt: at, text: "本机写的第 2 句")))
        try write(theirs, to: session.pointer)
        session.vouch()
        let before = snapshot(session.folder)
        let held = lab.pass(plain())
        let live = try? cold(lab).loadOriginal(sessionFolder: session.folder)
        check("同一事件、不同正文：指针落在第 2 版，本机写的第 3 版在它之上。一个版本不移、不删，读得到的是第 2 版自己的那句",
              held.stagedVersions == 0 && held.deletedVersions == 0 && session.numbers == [1, 2, 3] && snapshot(session.folder) == before
              && held.cleanupDetails.contains { $0.contains("有比当前指针新的版本目录（第 3 版）") }
              && live?.version == 2 && live?.fallback == false && live?.session.messages.last?.text == "另一处写的第 2 句",
              "\(held.cleanupNotes) v\(live?.version ?? 0)")
    }
    // Through the importer itself.
    do {
        let lab = try Lab()
        defer { try? manager.removeItem(at: lab.root) }
        try lab.adopt(plain())
        let source = try Source(lab, tag: "e3")
        try source.append("u1", "第一句")
        try require("第一句已归档", lab.run(plain()).failedSessions.isEmpty && entries(try Source.folder(lab).appendingPathComponent("versions")) == ["00000001"], "")
        try source.append("u2", "另一处写的第 2 句")
        let filed = lab.run(plain())
        let folder = try Source.folder(lab)
        let versions = folder.appendingPathComponent("versions"), head = folder.appendingPathComponent("current.json")
        try require("两句话已归档为两版，第一版已移入待清理", filed.failedSessions.isEmpty && filed.stagedVersions == 1
                    && entries(versions) == ["00000002"], "\(filed.failedSessions) \(filed.cleanupNotes) \(entries(versions))")
        // The library as a sync leaves it for a moment: the directory of the second version is
        // here, the pointer that names it and the first version's removal are not. (Put back by
        // hand: the importer of this Mac writes the directory and its pointer together.)
        try manager.moveItem(at: Source.moved(lab, folder, 1), to: versions.appendingPathComponent("00000001"))
        try lab.state.savePending([])
        let due = bytes(head)
        try write(try pointer(1, of: folder), to: head)
        let second = bytes(folder.appendingPathComponent("versions/00000002/manifest.json"))
        try source.append("u3", "本机后来的第 3 句")
        let refused = lab.run(plain())
        check("真实导入链：来源有新内容，目录里却到了指针还没到的版本。归档不提交并报出原因；清理不移、不删，第 2 版原样在",
              (try? decode(Pointer.self, bytes(head)))?.version == 1 && entries(versions) == ["00000001", "00000002"]
              && bytes(folder.appendingPathComponent("versions/00000002/manifest.json")) == second
              && refused.stagedVersions == 0 && refused.deletedVersions == 0 && refused.removedCopies == 0 && refused.failedSessions.count == 1
              && refused.failedSessions[0].contains(StorageError.ahead.rawValue) && refused.cleanupDetails.isEmpty,
              "\(refused.failedSessions) \(refused.cleanupNotes) \(refused.cleanupDetails)")
        try write(due, to: head)
        let arrived = lab.run(plain())
        let live = try? cold(lab).loadOriginal(sessionFolder: folder)
        let texts = live?.session.messages.map(\.text) ?? []
        check("指针到达后的下一次归档：在它之上写出新一版，两边的句子都在；旧版本移入，下一次删除，再下一次无事可做",
              arrived.failedSessions.isEmpty && live?.version == 3 && live?.fallback == false
              && texts.contains("另一处写的第 2 句") && texts.contains("本机后来的第 3 句") && arrived.stagedVersions == 2
              && lab.run(plain()).deletedVersions == 2 && idle(lab.run(plain())), "\(arrived.failedSessions) \(arrived.cleanupNotes) \(arrived.cleanupDetails) v\(live?.version ?? 0) \(texts)")
    }
    // A session already retired, and a version directory of another copy of this app arrives
    // under it: with the same turn, with another text, with the same turn and another picture.
    for kind in 0..<3 {
        let (lab, session) = try prepared(1, copies: false, settings: plain(), old: true)
        defer { try? manager.removeItem(at: lab.root) }
        let at = dates.now.addingTimeInterval(-400 * 86_400 + 600)
        func version(_ text: String, _ picture: Data?) -> ArchivedSession {
            session.following(session.body, with: Message(id: "m2", role: .assistant, sentAt: at, text: text, attachments: picture.map {
                [AttachmentRef(id: "plain-2", name: "图.png", kind: "image", embeddedData: $0, availability: .embedded)]
            } ?? []))
        }
        let (mine, theirs) = kind == 0 ? (version("同一句", nil), version("同一句", nil))
            : kind == 1 ? (version("本机的一句", nil), version("另一处的一句", nil)) : (version("同一句", png), version("同一句", png + Data([11])))
        _ = try session.publish(theirs)
        let retired = try json(Pointer(version: 0, digest: "expired:1", title: ""))
        try write(retired, to: session.pointer)
        let before = snapshot(session.folder)
        var refused: Error?
        do { _ = try lab.writer.write(mine, folder: session.folder, prior: nil) } catch { refused = error }
        let held = lab.pass(plain())
        check("已作废的会话上到了别的副本写的版本目录（\(kind == 0 ? "同一句" : kind == 1 ? "异文" : "同一句不同附件")）：重新归档不提交，清理一个不动，会话目录一字不变",
              (refused as? StorageError) == .ahead && session.numbers == [1, 2] && bytes(session.pointer) == retired
              && held.stagedVersions == 0 && held.deletedVersions == 0 && lab.record().isEmpty && snapshot(session.folder) == before,
              "\(String(describing: refused)) \(held.cleanupNotes)")
    }
}

// MARK: - What changes while the pass works

/// The pass reads the session, asks the cloud about it and then takes, item by item. Whatever
/// changes in the session folder in between is met: nothing more is deleted, what is left stays
/// whole and is said. An older version, a file, that comes in while the pass works is neither
/// acted on nor stamped as seen to; what is the user's own never leaves the session folder.
func changesDuringThePass() throws {
    let settings = clearing(input: true, output: true)
    // A change in the session folder as the pass asks the cloud about the version it read.
    for which in 0..<3 {
        let (lab, session, sky, aside) = try loaded()
        defer { try? manager.removeItem(at: lab.root) }
        let number = session.current
        let kept = session.directory(number)
        let transcript = kept.appendingPathComponent("conversation.md"), whole = bytes(transcript)
        let late = kept.appendingPathComponent("late-user.txt")
        let change = which == 0 ? "留存版的正文被整个换掉" : which == 1 ? "留存版目录里多出文件" : "指针被换回第 1 版"
        sky.onAsk = { n in
            guard n == 1 else { return }
            if which == 0 { try? swap(whole + Data([32]), to: transcript) }
            else if which == 1 { try? write(Data("late".utf8), to: late) }
            else { try? write(try! pointer(1, of: session.folder), to: session.pointer) }
        }
        sky.asks = 0
        let held = lab.pass(settings, cloud: sky.provider)
        check("查上传时\(change)：待清理项一个不删、不计释放，四项原样保留并说明",
              held.deletedVersions == 0 && held.freedBytes == 0 && lab.record(session).count == 4 && snapshot(lab.aside(session)) == aside
              && held.cleanupDetails.contains { $0.contains("清理期间归档发生变化，其余待清理项已保留") } && held.failedSessions.isEmpty,
              fails(["未删除", held.deletedVersions == 0], ["未计释放", held.freedBytes == 0], ["四项仍在记录里", lab.record(session).count == 4],
                    ["待清理目录原样", snapshot(lab.aside(session)) == aside], ["说明了", held.cleanupDetails.contains { $0.contains("清理期间归档发生变化，其余待清理项已保留") }],
                    ["不算失败", held.failedSessions.isEmpty]) + " \(held.cleanupNotes) \(held.cleanupDetails)")
        let again = lab.pass(settings, cloud: sky.provider)
        if which == 1 {
            // A file the manifest does not list, beside the manifest's own, leaves the version
            // the whole of the session: the next pass reads the folder as it is and goes on.
            check("留存版目录里多出的文件不让留存版少读一个字：下一轮四个旧版本照常删除，释放的是它们的字节；多出的文件不是清理的对象，原样在",
                  again.deletedVersions == 4 && again.freedBytes == [1, 2, 3, 4].reduce(0) { $0 + total(item(aside, $1)) }
                  && bytes(late) == Data("late".utf8) && lab.record().isEmpty && idle(lab.pass(settings, cloud: sky.provider)),
                  "\(again.cleanupNotes) \(again.cleanupDetails)")
            continue
        }
        check("下一次维护什么也没修好：还是不删", again.deletedVersions == 0 && lab.record(session).count == 4, "\(again.cleanupNotes)")
        if which == 0 { try swap(whole, to: transcript) } else { try write(try pointer(number, of: session.folder), to: session.pointer) }
        session.vouch()
        check("修好之后照常删除四个旧版本，然后无事可做", lab.pass(settings, cloud: sky.provider).deletedVersions == 4
              && idle(lab.pass(settings, cloud: sky.provider)) && readsWhole(lab, session, 4), "")
    }
    // A change in the session folder while items are being deleted one by one: met as the pass
    // asks for the download of a file of the second item.
    do {
        let (lab, session, sky, aside) = try loaded()
        defer { try? manager.removeItem(at: lab.root) }
        let kept = session.directory(session.current)
        let transcript = kept.appendingPathComponent("conversation.md"), whole = bytes(transcript)
        let shadowed = lab.slot(session, 2).appendingPathComponent("conversation.md")
        try evict(shadowed)
        sky.onDownload = { url in
            guard url.lastPathComponent == "conversation.md", url.path.hasPrefix(lab.library.path + "/.cleanup/") else { return }
            try? swap(whole + Data([32]), to: transcript)
        }
        let held = lab.pass(settings, cloud: sky.provider)
        check("删到一半时留存版的正文被整个换掉：已删的只算第一个；其余三项整项保留并说明，不计释放",
              held.deletedVersions == 1 && held.freedBytes == total(item(aside, 1)) && lab.record(session).map(\.version) == [2, 3, 4]
              && held.cleanupDetails.contains { $0.contains("清理期间归档发生变化，其余待清理项已保留") }
              && !held.cleanupDetails.contains { $0.contains("未能核对一致") } && held.failedSessions.isEmpty
              && [3, 4].allSatisfy { snapshot(lab.slot(session, $0)) == item(aside, $0) }
              && snapshot(lab.slot(session, 2)).filter { $0.key != ".conversation.md.icloud" } == item(aside, 2).filter { $0.key != "conversation.md" },
              "\(held.cleanupNotes) \(held.cleanupDetails)")
        check("正文还是坏的：下一轮一项不删", lab.pass(settings, cloud: sky.provider).deletedVersions == 0 && lab.record(session).count == 3, "")
        try swap(whole, to: transcript)
        try restore(item(aside, 2)["conversation.md"] ?? Data(), to: shadowed)
        // And the cursor as the next archive leaves it.
        session.vouch()
        check("都修好之后删除剩下三项，然后无事可做", lab.pass(settings, cloud: sky.provider).deletedVersions == 3
              && idle(lab.pass(settings, cloud: sky.provider)) && readsWhole(lab, session, 4), "")
    }
    // A pending item gains a file while the pass works.
    do {
        let (lab, session, sky, aside) = try loaded()
        defer { try? manager.removeItem(at: lab.root) }
        let late = lab.slot(session, 2).appendingPathComponent("late.txt")
        sky.onAsk = { _ in try? write(Data("多出来的".utf8), to: late) }
        let held = lab.pass(settings, cloud: sky.provider)
        sky.onAsk = nil
        check("删除进行中，待清理项里多出文件：这一项连同多出的文件整项保留并点名，不计释放；其余照常删除，释放的是它们的字节",
              held.deletedVersions == 3 && held.freedBytes == [1, 3, 4].reduce(0) { $0 + total(item(aside, $1)) }
              && lab.record(session).map(\.version) == [2] && held.cleanupDetails.contains { $0.contains("待清理的第 2 版未能核对一致") }
              && held.failedSessions.isEmpty && bytes(late) == Data("多出来的".utf8)
              && snapshot(lab.slot(session, 2)).filter { $0.key != "late.txt" } == item(aside, 2), "\(held.cleanupNotes) \(held.cleanupDetails)")
        try manager.removeItem(at: late)
        check("多出的文件被拿走后删除它，释放的是它的字节，然后无事可做",
              lab.pass(settings, cloud: sky.provider).deletedVersions == 1 && idle(lab.pass(settings, cloud: sky.provider)), "")
    }
    // A second pointer file, a conflict copy naming the kept version by another digest, comes
    // into the session folder as the pass asks the cloud about it. The kept version is whole
    // and confirmed, so what is pending still goes; the folder is not stamped as seen to, and
    // the copy is named by the next pass for as long as it is there.
    do {
        let (lab, session, sky, aside) = try loaded()
        defer { try? manager.removeItem(at: lab.root) }
        let conflict = session.folder.appendingPathComponent("current 2.json")
        let theirs = try json(Pointer(version: session.current, digest: SHA256Hex.hash(data: Data("另一份提交".utf8)), title: ""))
        sky.onAsk = { n in
            guard n == 1 else { return }
            try? write(theirs, to: conflict)
        }
        sky.asks = 0
        let held = lab.pass(settings, cloud: sky.provider)
        sky.onAsk = nil
        let id = "WorkBuddy/" + session.folder.lastPathComponent
        // Whether the ledger still spares the folder: its stamp is the folder's as it stands.
        func spared() -> Bool { (try? ledger(lab))?[id]?.stamp == lab.stamp(settings, of: session.folder) }
        check("查上传时目录里到了同版异摘要的冲突副本：留存版完整且已确认，四个旧版本照常删除，释放的是它们的字节；副本当轮就点名保留，目录不再记成已处理",
              held.deletedVersions == 4 && held.freedBytes == [1, 2, 3, 4].reduce(0) { $0 + total(item(aside, $1)) } && lab.record().isEmpty
              && held.cleanupDetails == ["WorkBuddy · 会话 · 归档目录里多出「current 2.json」，与当前版本不一致，已保留"]
              && held.cleanupNotes == ["待清理的旧版本：已删除 4 个 · 释放约 " + ByteCountFormatter.string(fromByteCount: Int64(held.freedBytes), countStyle: .file), "1 项已保留，原因见清理明细。"]
              && held.failedSessions.isEmpty && !spared() && bytes(conflict) == theirs,
              fails(["删除 4", held.deletedVersions == 4], ["释放是它们的字节", held.freedBytes == [1, 2, 3, 4].reduce(0) { $0 + total(item(aside, $1)) }],
                    ["记录清空", lab.record().isEmpty], ["当轮点名", held.cleanupDetails.contains { $0.contains("「current 2.json」") }],
                    ["不算失败", held.failedSessions.isEmpty], ["不再记成已处理", !spared()], ["副本原样", bytes(conflict) == theirs])
              + " \(held.cleanupNotes) \(held.cleanupDetails)")
        let again = lab.pass(settings, cloud: sky.provider)
        check("冲突副本还在：每轮点名它，不再多删也不重删，不算失败", again.cleanupDetails == held.cleanupDetails && again.failedSessions.isEmpty
              && again.deletedVersions == 0 && again.freedBytes == 0 && !spared(), "\(again.cleanupNotes) \(again.cleanupDetails)")
        try manager.removeItem(at: conflict)
        let cleared = lab.pass(settings, cloud: sky.provider)
        check("冲突副本拿走之后不再提，无事可做，目录记成已处理", idle(cleared) && spared() && readsWhole(lab, session, 4), "\(cleared.cleanupNotes) \(cleared.cleanupDetails)")
    }
    // A file comes into the version that is to leave after the pass looked that version over,
    // as it asks the cloud about the clean one. The rename needs nothing of it: it leaves with
    // its version, and is kept there when that item's turn to be deleted comes.
    do {
        let (lab, session) = try prepared(2, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        let sky = Sky()
        sky.confirmsAll = true
        let late = lab.slot(session, 2).appendingPathComponent("late-user.txt")
        sky.onAsk = { n in if n == 1 { try? write(Data("late".utf8), to: session.directory(2).appendingPathComponent("late-user.txt")) } }
        sky.asks = 0
        let first = lab.pass(settings, cloud: sky.provider)
        sky.onAsk = nil
        let aside = snapshot(lab.aside(session))
        check("干净的一版提交之后、移入之前，要移走的那一版里多出文件：副本照清、两个旧版本照常移入，多出的文件随它的版本一起走，一字不动",
              first.removedCopies == 2 && first.stagedVersions == 2 && session.numbers == [3] && first.failedSessions.isEmpty
              && bytes(late) == Data("late".utf8) && lab.record(session).map(\.version) == [1, 2], "\(first.cleanupNotes) \(first.cleanupDetails)")
        let second = lab.pass(settings, cloud: sky.provider)
        check("到删除的时候：多出文件的那一项整项保留、一字节不删、点名；另一项照常删除，释放的是它的字节",
              second.deletedVersions == 1 && second.freedBytes == total(item(aside, 1)) && lab.record(session).map(\.version) == [2]
              && second.cleanupDetails.contains { $0.contains("待清理的第 2 版未能核对一致") } && bytes(late) == Data("late".utf8)
              && second.failedSessions.isEmpty, "\(second.cleanupNotes) \(second.cleanupDetails)")
        try manager.removeItem(at: late)
        let last = lab.pass(settings, cloud: sky.provider)
        check("多出的文件被拿走后删除它，释放的是它的字节，然后无事可做", last.deletedVersions == 1 && last.freedBytes == total(item(aside, 2).filter { $0.key != "late-user.txt" })
              && lab.record().isEmpty && idle(lab.pass(settings, cloud: sky.provider)), "\(last.freedBytes) \(last.cleanupNotes)")
    }
    // An expiring session: what is the user's own, in the session folder and among its
    // versions, stays whether it was there before the pass or came while the pass worked.
    do {
        let expiry = clearing(expiry: true)
        let (lab, session) = try prepared(3, settings: expiry, old: true)
        defer { try? manager.removeItem(at: lab.root) }
        let versions = (1...3).reduce(0) { $0 + total(snapshot(session.directory($1))) }
        let own = session.folder.appendingPathComponent("personal.txt"), backup = session.versions.appendingPathComponent("backup/notes.txt")
        let late = session.folder.appendingPathComponent("personal-2.txt")
        try write(Data("用户自己的".utf8), to: own)
        try write(Data("x".utf8), to: backup)
        let sky = Sky()
        sky.onAsk = { _ in
            try? write(Data("清理途中才到的".utf8), to: late)
            sky.confirmed.insert(session.pointer.path)
        }
        let first = lab.pass(expiry, cloud: sky.provider)
        check("过期会话：目录里的无关文件（之前就在的和清理途中才到的）、版本目录里多出的文件夹，一个不动；会话照常作废，版本照常移入",
              first.expiredCount == 1 && first.stagedVersions == 3 && first.deletedVersions == 0 && bytes(own) == Data("用户自己的".utf8)
              && bytes(late) == Data("清理途中才到的".utf8) && bytes(backup) == Data("x".utf8) && lab.reader.retiredVersion(session.folder) == 3
              && lab.record().count == 1, "\(first.cleanupNotes) \(first.cleanupDetails)")
        let second = lab.pass(expiry, cloud: sky.provider)
        check("下一轮删除三个版本，释放的就是它们的字节；无关文件仍在，逐项点名保留",
              second.deletedVersions == 3 && second.freedBytes == versions && bytes(own) == Data("用户自己的".utf8)
              && bytes(late) == Data("清理途中才到的".utf8) && bytes(backup) == Data("x".utf8) && lab.record().isEmpty
              && second.cleanupDetails.contains { $0.contains("「personal.txt」") } && second.cleanupDetails.contains { $0.contains("「personal-2.txt」") }
              && second.cleanupDetails.contains { $0.contains("版本目录里多出「backup」") }, "\(second.cleanupNotes) \(second.cleanupDetails)")
    }
}

// MARK: - What the cloud has not confirmed

/// The pointer, the manifest and every file of the manifest are each asked, for the moving and
/// again for the deleting, and until each of them is in the cloud nothing is moved and nothing
/// deleted. There is no term to the wait.
func uploadEvidence() throws {
    let settings = clearing(input: true, output: true)
    let (lab, session) = try prepared(3, settings: settings)
    defer { try? manager.removeItem(at: lab.root) }
    let sky = Sky()
    _ = lab.pass(settings, cloud: sky.provider)
    try require("干净的新一版已提交，旧版本在等", session.current == 4 && lab.record().isEmpty, "")
    sky.confirm(lab.library)
    let names = ["current.json", "manifest.json", "events/session.json", "conversation.md", "HANDOFF.md", "attachments/" + plainName]
    let waiting = "1 个会话等待当前版本上传 iCloud，本次未移入、未删除。"
    func file(_ name: String) -> URL { name == "current.json" ? session.pointer : session.file(4, name) }
    for name in names {
        sky.confirmed.remove(file(name).path)
        let held = lab.pass(settings, cloud: sky.provider)
        check("移入之前，\(name) 没有确认上传：旧版本一个不移", held.stagedVersions == 0 && held.deletedVersions == 0
              && held.cleanupNotes == [waiting] && lab.record().isEmpty && session.numbers == [1, 2, 3, 4], "\(held.cleanupNotes)")
        sky.confirm(file(name))
    }
    let moved = lab.pass(settings, cloud: sky.provider)
    try require("全部确认后旧版本移入待清理", moved.stagedVersions == 3 && lab.record(session).count == 3, "\(moved.cleanupNotes)")
    for name in names {
        sky.confirmed.remove(file(name).path)
        let held = lab.pass(settings, cloud: sky.provider)
        check("删除之前，\(name) 没有确认上传：待清理项一个不删、不计释放", held.deletedVersions == 0 && held.freedBytes == 0
              && held.cleanupNotes == [waiting] && lab.record(session).count == 3, "\(held.cleanupNotes)")
        sky.confirm(file(name))
    }
    let late = lab.pass(settings, at: dates.now.addingTimeInterval(100 * 86_400), cloud: sky.provider)
    check("没有等待的期限：一百天后条件齐了才删除，释放的是实际删掉的字节；再维护无事可做",
          late.deletedVersions == 3 && late.freedBytes > 0 && idle(lab.pass(settings, cloud: sky.provider)), "\(late.cleanupNotes)")
}

// MARK: - What cannot be read

/// Older versions that cannot be vouched for, beside ones that can: a file whose read
/// permission was taken away, a transcript edited on its own, a body that is another device's,
/// a file the manifest does not list, a file the manifest lists that is gone, a link, a manifest
/// or a picture that is still only in the cloud. What is whole on disk but will not verify
/// (the first two, and the picture) is moved (a rename needs no bytes) and kept in the pending
/// directory, named, when its turn to be deleted comes; the others stay where they are, named
/// too. Not one byte of any of them goes, and none holds another back.
func unreadableOldVersionsAreKept() throws {
    let settings = plain()
    let (lab, session) = try prepared(9, copies: true, settings: settings)
    defer { try? manager.removeItem(at: lab.root) }
    let shut = session.file(1, "files/" + inputName)
    // Read while it can be: its bytes go when it is deleted, and no snapshot taken now has them.
    let shutBytes = bytes(shut).count
    defer { permit(shut, 0o644); permit(lab.slot(session, 1).appendingPathComponent("files/" + inputName), 0o644) }
    permit(shut, 0)
    try write(bytes(session.file(2, "conversation.md")) + Data([32]), to: session.file(2, "conversation.md"))
    let stranger = try Session(lab, id: "00000000-0000-4000-8000-0000000000c9", device: DeviceIdentity(id: "other-mac", name: "Other"))
    _ = try stranger.turn()
    try write(bytes(stranger.file(1, "events/session.json")), to: session.file(3, "events/session.json"))
    try write(Data("多出来的".utf8), to: session.file(4, "late-user.txt"))
    try manager.removeItem(at: session.file(5, "HANDOFF.md"))
    try manager.createSymbolicLink(atPath: session.file(6, "files/link.txt").path, withDestinationPath: inputName)
    let index = session.file(7, "manifest.json")
    try evict(index)
    let picture = session.file(8, "attachments/" + plainName), whole = bytes(picture)
    try evict(picture)
    let sky = Sky()
    sky.confirm(lab.library)
    let before = snapshot(session.folder)
    let first = lab.pass(settings, cloud: sky.provider)
    let named = first.cleanupDetails.filter { $0.contains("版未能完整读取、缺文件或多出文件") }
    check("读不出、多出文件、缺文件、带链接、清单尚未下载的旧版本（第 3 至 7 版）留在原地，一字节不动，逐项点名，并请求下载；磁盘上齐全的第 1、2、8 版移入待清理，到删除时再核对；它们都不挡别的",
          session.numbers == [3, 4, 5, 6, 7, 9] && first.stagedVersions == 3 && lab.pending(session) == [1, 2, 8] && named.count == 5
          && [3, 4, 5, 6, 7].allSatisfy { n in named.contains { $0.contains("第 \(n) 版") } }
          && (3...7).allSatisfy { snapshot(session.directory($0)) == part(before, $0) } && first.failedSessions.isEmpty
              && sky.asked.contains { $0.path == session.directory(7).path }, "\(first.cleanupNotes) \(first.cleanupDetails)")
    sky.asked = []
    let second = lab.pass(settings, cloud: sky.provider)
    check("待清理项逐个核对：权限被收走的文件、被改过的正文、尚未下载的图片，三项都整项保留并点名，请求下载；不计释放，不报已删除",
          second.deletedVersions == 0 && second.freedBytes == 0 && lab.record(session).count == 3 && second.failedSessions.isEmpty
          && second.cleanupDetails.contains { $0.contains("待清理的第 1、2、8 版未能核对一致") } && sky.asked.contains { $0.lastPathComponent == plainName }
              && !second.cleanupNotes.contains { $0.contains("已删除") } && snapshot(lab.slot(session, 2)) == part(before, 2),
          fails(["未删除", second.deletedVersions == 0], ["未计释放", second.freedBytes == 0], ["三项仍在记录里", lab.record(session).count == 3],
                ["不算失败", second.failedSessions.isEmpty], ["三项点名", second.cleanupDetails.contains { $0.contains("待清理的第 1、2、8 版未能核对一致") }],
                ["请求了下载", sky.asked.contains { $0.lastPathComponent == plainName }], ["未报已删除", !second.cleanupNotes.contains { $0.contains("已删除") }],
                ["第 2 项原样", snapshot(lab.slot(session, 2)) == part(before, 2)])
          + " 删 \(second.deletedVersions) 释放 \(second.freedBytes) 记录 \(lab.record(session).count) 失败 \(second.failedSessions) 请求 \(sky.asked.map(\.lastPathComponent)) 第 2 项 \(difference(snapshot(lab.slot(session, 2)), part(before, 2)))"
          + " \(second.cleanupNotes) \(second.cleanupDetails)")
    permit(lab.slot(session, 1).appendingPathComponent("files/" + inputName), 0o644)
    try restore(whole, to: lab.slot(session, 8).appendingPathComponent("attachments/" + plainName))
    let third = lab.pass(settings, cloud: sky.provider)
    check("权限和图片回来后这两项删除，释放的是它们的字节；被改过的那一项一直保留并点名",
          third.deletedVersions == 2 && third.freedBytes == total(part(before, 1)) + shutBytes + total(part(before, 8)) + png.count
          && lab.record(session).map(\.version) == [2] && snapshot(lab.slot(session, 2)) == part(before, 2),
          fails(["删除 2 项", third.deletedVersions == 2], ["释放是它们的字节", third.freedBytes == total(part(before, 1)) + shutBytes + total(part(before, 8)) + png.count],
                ["记录", lab.record(session).map(\.version) == [2]], ["第 2 项原样", snapshot(lab.slot(session, 2)) == part(before, 2)])
          + " \(third.freedBytes) 对 \(total(part(before, 1)) + shutBytes + total(part(before, 8)) + png.count) \(third.cleanupNotes) \(third.cleanupDetails)")
    check("全新读者读留存版完整，一句不少", readsWhole(lab, session, 9), "")
}

/// Pending items that cannot be deleted as they stand: one holds a file nobody can read, one a
/// folder nobody can list, and one was being deleted when the app was killed and gained a file
/// since. Each stays whole and is named, and none is counted as deleted or as freed; the whole
/// one goes. Once each is seen to, it goes too.
func pendingItemsWithObstacles() throws {
    let settings = clearing(input: true, output: true)
    let (lab, session) = try prepared(4, settings: settings)
    defer { try? manager.removeItem(at: lab.root) }
    _ = lab.pass(settings)
    let aside = snapshot(lab.aside(session))
    try require("四个旧版本已移入待清理", lab.pending(session) == [1, 2, 3, 4], "")
    let first = lab.slot(session, 1), second = lab.slot(session, 2), third = lab.slot(session, 3)
    let shut = first.appendingPathComponent("files/" + inputName), closed = second.appendingPathComponent("files")
    permit(shut, 0)
    permit(closed, 0)
    defer { permit(shut, 0o644); permit(closed, 0o755) }
    for name in ["conversation.md", "HANDOFF.md", "files/" + inputName, "files/" + outputName, "attachments/" + plainName] {
        try manager.removeItem(at: third.appendingPathComponent(name))
    }
    try write(Data("多出来的".utf8), to: third.appendingPathComponent("late.txt"))
    let was = item(aside, 3)
    func outside(_ item: [String: Data]) -> [String: Data] { item.filter { !$0.key.hasPrefix("files/") } }
    let result = lab.pass(settings)
    // Each kept item as it stands against what it was when it was moved in.
    let keptFirst = snapshot(first).filter { !$0.key.hasPrefix("files/") } == outside(item(aside, 1))
        && entries(first.appendingPathComponent("files")) == item(aside, 1).keys.filter { $0.hasPrefix("files/") }.map { String($0.dropFirst(6)) }.sorted()
    let keptSecond = snapshot(second).filter { !$0.key.hasPrefix("files/") } == outside(item(aside, 2)) && entries(second) == tops(item(aside, 2))
    let keptThird = entries(third) == ["attachments", "events", "files", "late.txt", "manifest.json"]
        && bytes(third.appendingPathComponent("late.txt")) == Data("多出来的".utf8)
        && bytes(third.appendingPathComponent("manifest.json")) == was["manifest.json"] && bytes(third.appendingPathComponent("events/session.json")) == was["events/session.json"]
    let deleted = result.cleanupNotes.filter { $0.contains("已删除") }
    // What the pass came to, each part named: the check is that none is amiss.
    let verdict = fails(["删除 1 项", result.deletedVersions == 1], ["释放是它的字节", result.freedBytes == total(item(aside, 4))],
                        ["记录", lab.record(session).map(\.version) == [1, 2, 3]], ["点名", result.cleanupDetails.contains { $0.contains("待清理的第 1、2、3 版未能核对一致") }],
                        ["不算失败", result.failedSessions.isEmpty],
                        ["只报一条已删除", deleted == ["待清理的旧版本：已删除 1 个 · 释放约 " + ByteCountFormatter.string(fromByteCount: Int64(total(item(aside, 4))), countStyle: .file)]],
                        ["第 1 项", keptFirst], ["第 2 项", keptSecond], ["第 3 项", keptThird])
    check("读不了的（权限被收走的文件、列不出的文件夹）和删到一半后又多出文件的待清理项：整项保留、一字节不动，逐项点名；完好的一项照常删除，释放的是它的字节；都不算失败",
          verdict.isEmpty, verdict + " 第 1 项 \(entries(first.appendingPathComponent("files")))"
          + " 第 2 项 \(entries(second)) 对 \(tops(item(aside, 2))) 第 3 项 \(entries(third))"
          + " \(result.cleanupNotes) \(result.cleanupDetails)")
    let again = lab.pass(settings)
    check("再维护一次：三项仍原样保留，不反复处理，也不计入释放", again.deletedVersions == 0 && again.freedBytes == 0 && lab.record(session).count == 3, "\(again.cleanupNotes)")
    permit(shut, 0o644)
    permit(closed, 0o755)
    try manager.removeItem(at: third.appendingPathComponent("late.txt"))
    let left = (item(aside, 3)["manifest.json"] ?? Data()).count + (item(aside, 3)["events/session.json"] ?? Data()).count
    let last = lab.pass(settings)
    check("都恢复之后三项全部删除：前两项释放各自的字节，第三项释放它剩下的清单和正文；然后无事可做",
          last.deletedVersions == 3 && last.freedBytes == total(item(aside, 1)) + total(item(aside, 2)) + left && lab.record().isEmpty && idle(lab.pass(settings)),
          "\(last.cleanupNotes) \(last.freedBytes)")
}

/// A file of the version the session keeps is still only in the cloud: the session is one this
/// pass could not read whole, not one whose identity is in doubt. Nothing is moved, deleted or
/// cleared, its pending items stay, and it is counted and said as unreadable.
func evictedRetainedVersion() throws {
    let settings = clearing(input: true, output: true)
    let unreadable = "1 个会话的当前版本未完整读取，其旧版本和待清理项已保留。"
    // Before anything moved.
    do {
        let (lab, session) = try prepared(3, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        let index = session.file(3, "manifest.json"), whole = bytes(index)
        try evict(index)
        let before = snapshot(session.folder)
        let held = lab.pass(settings)
        check("留存版的清单尚未下载：不移入、不删除、不清副本，按“未完整读取”说明，不报身份不一致",
              held.unreadable == 1 && held.stagedVersions == 0 && held.deletedVersions == 0 && held.removedCopies == 0 && session.numbers == [1, 2, 3]
              && snapshot(session.folder) == before && !manager.fileExists(atPath: lab.aside(session).path) && held.failedSessions.isEmpty
              && held.cleanupNotes == [unreadable], "\(held.cleanupNotes) \(held.failedSessions)")
        try restore(whole, to: index)
        // The cursor as the next archive leaves it: it reads the files as they are now.
        session.vouch()
        check("清单回来、下一次归档之后照常收敛", lab.pass(settings).stagedVersions == 3 && lab.pass(settings).deletedVersions == 3 && idle(lab.pass(settings)), "")
    }
    // With items waiting.
    do {
        let (lab, session, sky, aside) = try loaded()
        defer { try? manager.removeItem(at: lab.root) }
        let index = session.file(5, "manifest.json"), whole = bytes(index)
        try evict(index)
        let held = lab.pass(settings, cloud: sky.provider)
        check("待清理项在等、留存版的清单被卸下：一项不删、不计释放，四项都在，不算身份不符、不算失败",
              held.unreadable == 1 && held.deletedVersions == 0 && held.freedBytes == 0 && held.removedCopies == 0 && lab.record(session).count == 4
              && snapshot(lab.aside(session)) == aside && held.failedSessions.isEmpty && held.keptForGood == 0 && held.deferredCleanup == 0
              && held.cleanupNotes == [unreadable], "\(held.cleanupNotes) \(held.failedSessions)")
        try restore(whole, to: index)
        session.vouch()
        check("清单回来后照常删除四个旧版本", lab.pass(settings, cloud: sky.provider).deletedVersions == 4 && idle(lab.pass(settings, cloud: sky.provider)), "")
    }
    // The pointer itself.
    do {
        let (lab, session) = try prepared(3, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        let whole = bytes(session.pointer)
        try evict(session.pointer)
        let before = snapshot(session.folder)
        let held = lab.pass(settings)
        check("指针尚未下载：同样什么也不做，请求下载，不报身份不一致", held.unreadable == 1 && held.stagedVersions == 0 && held.removedCopies == 0
              && held.failedSessions.isEmpty && snapshot(session.folder) == before && held.cleanupNotes == [unreadable], "\(held.cleanupNotes)")
        try restore(whole, to: session.pointer)
        session.vouch()
        check("指针回来、下一次归档之后照常收敛", lab.pass(settings).stagedVersions == 3 && lab.pass(settings).deletedVersions == 3 && idle(lab.pass(settings)), "")
    }
}

// MARK: - Expiry

/// A session is retired whole, as an earlier release retired it: only when every one of its
/// versions is read and every one of them is past the cutoff. In a library that is in the cloud
/// the pointer is retired first and the versions wait until that pointer is uploaded.
func expiryIsWhole() throws {
    let expiry = clearing(expiry: true)
    // An older version shows activity as recent as the cutoff.
    do {
        let (lab, session) = try prepared(1, copies: false, settings: expiry, old: true)
        defer { try? manager.removeItem(at: lab.root) }
        let first = session.body
        _ = try session.publish(session.following(first, with: Message(id: "m2", role: .user, sentAt: dates.now.addingTimeInterval(-3600), text: "最近的一句")))
        _ = try session.publish(session.following(first, with: Message(id: "m3", role: .assistant, sentAt: dates.now.addingTimeInterval(-400 * 86_400 + 120), text: "还是很久以前的一句")))
        session.vouch()
        let held = lab.pass(expiry)
        check("有一版里有截止时间之后的活动：会话不过期；那一版保留并点名，其余照常移入",
              held.expiredCount == 0 && session.numbers == [2, 3] && held.stagedVersions == 1 && lab.record(session).map(\.version) == [1]
              && held.cleanupDetails.contains { $0.contains("第 2 版有当前版本没有的内容") }, "\(held.cleanupNotes) \(held.cleanupDetails)")
    }
    // An older version cannot be read.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: expiry, old: true)
        defer { try? manager.removeItem(at: lab.root) }
        let edited = session.file(2, "events/session.json")
        try write(bytes(edited) + Data([32]), to: edited)
        let held = lab.pass(expiry)
        check("有一版读不出来：会话不过期，那一版留在原地并点名；读得出的旧版本照常移入",
              held.expiredCount == 0 && session.numbers == [2, 3] && held.stagedVersions == 1 && snapshot(session.directory(2))["events/session.json"] == bytes(edited)
              && held.cleanupDetails.contains { $0.contains("第 2 版未能完整读取") }, "\(held.cleanupNotes) \(held.cleanupDetails)")
    }
    // In the cloud.
    do {
        let (lab, session) = try prepared(3, settings: expiry, old: true)
        defer { try? manager.removeItem(at: lab.root) }
        let versions = (1...3).reduce(0) { $0 + total(snapshot(session.directory($1))) }
        let sky = Sky()
        let first = lab.pass(expiry, cloud: sky.provider)
        check("云资料库里的过期会话：先把指针作废；作废的指针上传确认之前版本一个不移",
              first.expiredCount == 1 && first.stagedVersions == 0 && first.deletedVersions == 0 && first.waitingUpload == 1
              && lab.reader.retiredVersion(session.folder) == 3 && session.numbers == [1, 2, 3] && lab.record().isEmpty,
              fails(["作废 1", first.expiredCount == 1], ["未移入", first.stagedVersions == 0], ["未删除", first.deletedVersions == 0], ["在等上传", first.waitingUpload == 1],
                    ["指针已作废", lab.reader.retiredVersion(session.folder) == 3], ["三版都还在", session.numbers == [1, 2, 3]], ["无记录", lab.record().isEmpty])
              + " \(first.cleanupNotes) \(lab.record())")
        let still = lab.pass(expiry, cloud: sky.provider)
        check("仍未确认：还是不移、不删", still.stagedVersions == 0 && still.deletedVersions == 0 && session.numbers == [1, 2, 3], "\(still.cleanupNotes)")
        sky.confirm(lab.library)
        check("确认后：下一轮移入三个版本，再下一轮删除，然后无事可做",
              lab.pass(expiry, cloud: sky.provider).stagedVersions == 3 && session.numbers.isEmpty
              && lab.pass(expiry, cloud: sky.provider).freedBytes == versions && idle(lab.pass(expiry, cloud: sky.provider)), "")
    }
    // Past the cutoff with expiry off: once it is at one version it is not read again by every
    // pass; the first pass after expiry is turned on reads it and judges it.
    do {
        let (lab, session) = try prepared(3, copies: false, settings: plain(), old: true)
        defer { try? manager.removeItem(at: lab.root) }
        let first = lab.pass(plain())
        try require("先收敛到一版", first.stagedVersions == 2 && lab.pass(plain()).deletedVersions == 2 && session.numbers == [3] && idle(lab.pass(plain())),
                    "\(first.cleanupNotes)")
        // A file of the version it keeps gone missing after that: not noticed while the folder is
        // spared, as it would be by every pass that read it.
        let index = session.file(3, "manifest.json"), whole = bytes(index)
        try evict(index)
        let spared = lab.pass(plain())
        check("已过截止时间而过期开关关着：收敛之后不再每轮重读，也无事可说", spared.unreadable == 0 && idle(spared), "\(spared.cleanupNotes) \(spared.cleanupDetails)")
        let expiry = clearing(expiry: true)
        try lab.adopt(expiry)
        let onHold = lab.pass(expiry)
        check("打开过期开关：下一次维护重新读它；留存版读不完整就不过期，按“未完整读取”说明，一个不移",
              onHold.expiredCount == 0 && onHold.stagedVersions == 0 && onHold.unreadable == 1 && onHold.cleanupNotes == ["1 个会话的当前版本未完整读取，其旧版本和待清理项已保留。"],
              "\(onHold.cleanupNotes) \(onHold.cleanupDetails)")
        try restore(whole, to: index)
        session.vouch()
        let aged = lab.pass(expiry)
        check("清单回来后照常作废、移入、删除，然后无事可做", aged.expiredCount == 1 && aged.stagedVersions == 1 && session.numbers.isEmpty
              && lab.pass(expiry).deletedVersions == 1 && idle(lab.pass(expiry)), "\(aged.cleanupNotes)")
    }
}

// MARK: - The boxes change while a session waits

/// The user clears one kind of copy, the clean version waits for the cloud, and the user
/// changes the choice. What was cleared stays cleared; the newly chosen kind is cleared by
/// another clean version; the session converges to the one version. Nothing is cleared that
/// neither choice asked for.
func selectionChangesWhileWaiting() throws {
    // Text copies.
    do {
        let (lab, session) = try prepared(2, settings: clearing(input: true))
        defer { try? manager.removeItem(at: lab.root) }
        let sky = Sky()
        let first = lab.pass(clearing(input: true), cloud: sky.provider)
        try require("输入副本已清、在等上传", first.removedCopies == 1 && session.current == 3 && first.waitingUpload == 1, "\(first.cleanupNotes)")
        try lab.adopt(clearing(output: true))
        sky.confirm(lab.library)
        let second = lab.pass(clearing(output: true), cloud: sky.provider)
        try session.reload()
        let shown = session.body.messages[0].attachments.first { $0.id == "in-1" }
        check("等上传时改选只清产物：原先清掉的输入副本保持已清，这次只清产物副本，写成新一版；新一版也要等上传",
              second.removedCopies == 1 && session.current == 4 && second.stagedVersions == 0 && second.waitingUpload == 1
              && session.currentCopies().isEmpty && shown?.syncStatus == "disabled" && shown?.archivedRelativePath == nil
              && session.body.fileChanges[0].artifactPath == nil && session.currentAttachments() == [plainName] && second.failedSessions.isEmpty,
              "\(second.cleanupNotes)")
        sky.confirm(lab.library)
        check("上传确认后三个旧版本一并移入，再下一轮删除，然后无事可做；普通图片和原件都在",
              lab.pass(clearing(output: true), cloud: sky.provider).stagedVersions == 3 && session.numbers == [4]
              && lab.pass(clearing(output: true), cloud: sky.provider).deletedVersions == 3 && idle(lab.pass(clearing(output: true), cloud: sky.provider))
              && bytes(session.file(4, "attachments/" + plainName)) == png
              && bytes(session.project.appendingPathComponent("需求.txt")) == Data("需求正文\n".utf8), "")
    }
    // A picture, through the importer itself.
    do {
        let lab = try Lab()
        defer { try? manager.removeItem(at: lab.root) }
        let source = try Source(lab, tag: "e4")
        try source.append("u1", "first", pictures: 1)
        var syncing = plain()
        syncing.syncInputFiles = true
        try lab.adopt(syncing)
        let filed = lab.run(syncing)
        let folder = try Source.folder(lab)
        let first = try source.pictures()
        try require("图片作为输入副本归档", filed.failedSessions.isEmpty && entries(folder.appendingPathComponent("versions")) == ["00000001"]
                    && first == ["input " + plainName], "\(filed.failedSessions) \(first)")
        let sky = Sky()
        try lab.adopt(clearing(input: true))
        let cleared = lab.run(clearing(input: true), cloud: sky.provider)
        let struck = try source.pictures()
        try require("输入副本已清，旧版本在等上传", cleared.removedCopies == 1 && cleared.waitingUpload == 1 && struck == ["input nil"],
                    "\(cleared.cleanupNotes) \(struck)")
        try lab.adopt(clearing(output: true))
        sky.confirm(lab.library)
        let switched = lab.run(clearing(output: true), cloud: sky.provider)
        let afterSwitch = try source.pictures()
        check("图片的输入副本清了、还在等上传时改选只清产物：图片保持已清，不另写一版，旧版本移入待清理",
              switched.removedCopies == 0 && switched.stagedVersions == 1 && switched.failedSessions.isEmpty && afterSwitch == ["input nil"]
              && entries(folder.appendingPathComponent("versions")) == ["00000002"], "\(switched.cleanupNotes) \(afterSwitch)")
        let gone = lab.run(clearing(output: true), cloud: sky.provider)
        let afterGone = try source.pictures()
        check("再归档一次：旧版本删除，只剩干净的一版；之后无事可做；工作区里的图片原件一字不动",
              gone.deletedVersions == 1 && idle(lab.run(clearing(output: true), cloud: sky.provider))
              && afterGone == ["input nil"] && bytes(source.blob) == png, "\(gone.cleanupNotes)")
    }
}

// MARK: - What the panel is told about a session folder

/// What is said of a file beside the pointer follows the file: said while it is there, naming
/// what it is, and not once it is gone. A copy of the pointer under another name says nothing
/// new. Each file is one item.
func conflictNoticesFollowTheFiles() throws {
    let settings = clearing(input: true, output: true)
    let (lab, session) = try prepared(3, settings: settings)
    defer { try? manager.removeItem(at: lab.root) }
    _ = lab.pass(settings)
    try require("旧版本已移入", lab.pass(settings).deletedVersions == 3, "")
    try require("会话已收敛，无事可说", idle(lab.pass(settings)), "")
    let conflict = session.folder.appendingPathComponent("current 2.json")
    try write(try pointer(4, digestOf: 3, of: session.folder), to: conflict)
    let wrong = lab.pass(settings)
    check("摘要不符的指针副本：保留并点名，会话列表里只此一件", wrong.cleanupDetails.contains { $0.contains("「current 2.json」") }
          && wrong.cleanupNotes == ["1 项已保留，原因见清理明细。"] && wrong.failedSessions.isEmpty, "\(wrong.cleanupNotes) \(wrong.cleanupDetails)")
    try manager.removeItem(at: conflict)
    check("删掉它：不再提示", idle(lab.pass(settings)), "")
    try write(bytes(session.pointer), to: conflict)
    check("换成与当前指针一字不差的副本：不提示", idle(lab.pass(settings)), "")
    let notes = session.folder.appendingPathComponent("notes.txt"), extra = session.folder.appendingPathComponent("personal 2.txt")
    try write(Data("x".utf8), to: notes)
    try write(Data("y".utf8), to: extra)
    let named = lab.pass(settings)
    check("两个无关文件：原样保留，各点一次名", bytes(notes) == Data("x".utf8) && bytes(extra) == Data("y".utf8)
          && named.cleanupDetails.contains { $0.contains("「notes.txt」") } && named.cleanupDetails.contains { $0.contains("「personal 2.txt」") }
          && named.cleanupNotes == ["2 项已保留，原因见清理明细。"], "\(named.cleanupNotes) \(named.cleanupDetails)")
    try manager.removeItem(at: notes)
    try manager.removeItem(at: extra)
    try manager.removeItem(at: conflict)
    check("都拿走之后：无事可说", idle(lab.pass(settings)), "")
}

// MARK: - What the ledger may stand for

/// The ledger spares a folder another look only while the folder is as the pass left it. An
/// older version, or a file, that comes in late is seen and dealt with; what comes in while the
/// pass works is not stamped as seen to.
func whatComesLateIsSeen() throws {
    let settings = clearing(input: true, output: true)
    // An older version's directory arrives after the session came to one version.
    do {
        let (lab, session) = try prepared(3, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        let before = snapshot(session.folder)
        _ = lab.pass(settings)
        try require("旧版本已删除，会话只剩一版", lab.pass(settings).deletedVersions == 3 && idle(lab.pass(settings)), "")
        for (path, data) in part(before, 2) { try write(data, to: session.file(2, path)) }
        let late = lab.pass(settings)
        check("收敛之后才到的一个旧版本目录：下一次维护看到它，照常移入并记录；再下一轮删除，然后无事可做",
              late.stagedVersions == 1 && session.numbers == [4] && lab.record(session).map(\.version) == [2] && late.failedSessions.isEmpty
              && lab.pass(settings).deletedVersions == 1 && idle(lab.pass(settings)) && readsWhole(lab, session, 3), "\(late.cleanupNotes)")
    }
    // An older version's directory comes in while the pass works.
    do {
        let (lab, session) = try prepared(4, copies: false, settings: plain())
        defer { try? manager.removeItem(at: lab.root) }
        let outside = lab.root.appendingPathComponent("not-yet-arrived/00000001", isDirectory: true)
        try manager.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: session.directory(1), to: outside)
        let sky = Sky()
        sky.confirm(lab.library)
        var arrived: String?
        sky.onAsk = { n in
            guard n == 1 else { return }
            do { try manager.moveItem(at: outside, to: session.directory(1)) } catch { arrived = "\(error)" }
        }
        let first = lab.pass(plain(), cloud: sky.provider)
        let id = agent.rawValue + "/" + session.folder.lastPathComponent
        check("维护进行中才到的旧版本目录：这一轮不动它，也不把会话记成已处理；说目录在清理期间有变化",
              first.stagedVersions == 2 && session.numbers == [1, 4] && lab.record(session).map(\.version) == [2, 3]
              && first.cleanupDetails.contains { $0.contains("清理期间归档目录有变化") } && (try? ledger(lab))?[id] == nil,
              fails(["移入 2", first.stagedVersions == 2], ["目录 [1, 4]", session.numbers == [1, 4]], ["记录 [2, 3]", lab.record(session).map(\.version) == [2, 3]],
                    ["说了", first.cleanupDetails.contains { $0.contains("清理期间归档目录有变化") }], ["未记账", (try? ledger(lab))?[id] == nil])
              + " \(first.cleanupNotes) \(first.cleanupDetails) 到达 \(arrived.map { $0 } ?? "无") 问 \(sky.asks)")
        let second = lab.pass(plain(), cloud: sky.provider)
        check("下一轮照常移入它、删除先前移入的两个；再下一轮删除它，然后无事可做",
              second.stagedVersions == 1 && second.deletedVersions == 2 && session.numbers == [4] && lab.pass(plain(), cloud: sky.provider).deletedVersions == 1
              && idle(lab.pass(plain(), cloud: sky.provider)), "\(second.cleanupNotes)")
    }
    // A library with nothing in it.
    do {
        let lab = try Lab()
        defer { try? manager.removeItem(at: lab.root) }
        try lab.adopt(plain())
        let none = lab.pass(plain())
        check("库里没有会话：无事可做，也不报失败", idle(none), "\(none.cleanupNotes)")
    }
}

// MARK: - What is not this pass's to touch

/// Folders the pass must leave alone: one this Mac has no cursor for, one under the naming of
/// an earlier release, another Mac's session, and what that Mac moved into its own pending
/// directory. Not a byte of them changes; the first two are said, each for what it is.
func foldersOutsideThisPassAreUntouched() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    let settings = plain()
    let session = try Session(lab, title: "有游标的会话")
    for _ in 1...3 { _ = try session.turn() }
    session.vouch()
    // No cursor for this one.
    let stranger = try Session(lab, id: "00000000-0000-4000-8000-0000000000b2", title: "没有游标的会话")
    for _ in 1...3 { _ = try stranger.turn() }
    // Filed under the naming of an earlier release: the same archive under that name.
    let legacy = session.folder.deletingLastPathComponent().appendingPathComponent("S001-ABCDEF012345678901234567")
    try manager.copyItem(at: session.folder, to: legacy)
    // Another Mac's session, and what that Mac moved into its own pending directory.
    let other = DeviceIdentity(id: "other-mac", name: "Other")
    let theirs = try Session(lab, id: "00000000-0000-4000-8000-0000000000b3", title: "另一台 Mac 的会话", device: other)
    for _ in 1...3 { _ = try theirs.turn() }
    let aside = lab.library.appendingPathComponent(".cleanup/" + other.id, isDirectory: true)
    try write(Data("另一台 Mac 移入的".utf8), to: aside.appendingPathComponent("WorkBuddy/S-other/00000001/manifest.json"))
    let untouchable = [stranger.folder, legacy, theirs.folder, aside]
    let before = untouchable.map { snapshot($0) }
    try lab.adopt(settings)
    let result = lab.pass(settings)
    let after = untouchable.map { snapshot($0) }
    check("没有游标的会话、旧版命名的目录、他机的会话和他机的待清理目录：一字节不动；本机的会话照常收敛；前两者各说明一次",
          before == after && session.numbers == [3] && result.stagedVersions == 2 && result.deletedVersions == 0
          && result.failedSessions == ["WorkBuddy · 归档目录使用旧版命名，无法核实归属，已保留该会话及其文件副本。"]
          && result.keptForGood == 1 && result.deferredCleanup == 1 && result.keptVersions == 0,
          zip(before, after).map { difference($0, $1) }.joined(separator: "；") + " \(result.cleanupNotes) \(result.failedSessions)")
}

// MARK: - The same picture by two references

/// Through the importer itself: a picture filed as an input copy while input syncing was on,
/// and shown again by a later message as an ordinary attachment, the same file. The old version
/// waits for the cloud; once the cloud has it, clearing input copies takes the copy's reference
/// and leaves the ordinary one, the file and the original.
func ordinaryPictureInAnotherMessage() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    let source = try Source(lab, tag: "e5")
    try source.append("u1", "first", pictures: 1)
    var syncing = plain()
    syncing.syncInputFiles = true
    try lab.adopt(syncing)
    let filed = lab.run(syncing)
    let filedPictures = try source.pictures()
    try require("图片作为输入副本归档", filed.failedSessions.isEmpty && filedPictures == ["input " + plainName], "\(filed.failedSessions) \(filedPictures)")
    try source.append("u2", "second", pictures: 1)
    // The user turned input syncing off before the second message: saved, as the app saves it.
    try lab.adopt(plain())
    let second = lab.run(plain())
    let folder = try Source.folder(lab)
    let versions = folder.appendingPathComponent("versions")
    let shared = try source.pictures()
    try require("关掉输入同步后第二条消息再引用同一张图：一条输入副本、一条普通附件，共用一个文件；第一版照常移入待清理",
                second.failedSessions.isEmpty && shared == ["input " + plainName, "ordinary " + plainName]
                && second.stagedVersions == 1 && entries(versions) == ["00000002"], "\(second.failedSessions) \(second.cleanupNotes) \(shared)")
    let sky = Sky()
    let settings = clearing(input: true)
    try lab.adopt(settings)
    // Both versions that are to go, as they stand: the first in the pending directory, the
    // second in the session folder.
    let gone = snapshot(Source.moved(lab, folder, 1)), older = snapshot(folder)
    let waiting = lab.run(settings, cloud: sky.provider)
    try require("清输入副本：干净的新一版已提交；第 2 版和先前移入的第 1 版都在等上传，一个不删",
                waiting.removedCopies == 1 && waiting.waitingUpload == 1 && waiting.deletedVersions == 0 && waiting.freedBytes == 0
                && entries(versions) == ["00000002", "00000003"], "\(waiting.cleanupNotes)")
    sky.confirm(lab.library)
    let moved = lab.run(settings, cloud: sky.provider)
    let live = try cold(lab).loadOriginal(sessionFolder: folder)
    let afterMove = try source.pictures()
    check("上传确认后：两条引用里只收走输入副本那一条，普通附件还在，文件还在；先前移入的第 1 版删除，释放的是它的字节；第 2 版移入待清理",
          moved.stagedVersions == 1 && moved.deletedVersions == 1 && moved.freedBytes == total(gone) && moved.removedCopies == 0
          && moved.failedSessions.isEmpty && afterMove == ["input nil", "ordinary " + plainName]
          && live.version == 3 && !live.fallback && live.session.messages.count == 2 && entries(versions) == ["00000003"]
              && bytes(folder.appendingPathComponent("versions/00000003/attachments/" + plainName)) == png, "\(moved.cleanupNotes) \(afterMove)")
    let deleted = lab.run(settings, cloud: sky.provider)
    let afterDelete = try source.pictures()
    check("再归档一次：第 2 版删除，只剩干净的一版，释放的是它的字节；之后无事可做；原图一字不动",
          deleted.deletedVersions == 1 && deleted.freedBytes == total(part(older, 2)) && idle(lab.run(settings, cloud: sky.provider))
          && afterDelete == ["input nil", "ordinary " + plainName] && bytes(source.blob) == png, "\(deleted.cleanupNotes)")
}

/// A copy is known by what its own reference says: its category in the version that holds it or,
/// where that version says nothing, what an older version classified for the very same
/// reference (the same message, the same attachment, the same bytes). Never by the slot the
/// reference sits in, and never for another reference that shares the bytes.
func copyIsKnownByItsOwnReference() throws {
    let settings = clearing(input: true)
    for kind in 0..<3 {
        let lab = try Lab()
        defer { try? manager.removeItem(at: lab.root) }
        // The importer's own folder for the plain attachments, the one place the writer reads
        // a plain attachment from without the user's approval.
        let blobs = lab.root.appendingPathComponent(".workbuddy/blobs", isDirectory: true)
        let stored = try write(Data("需求正文\n".utf8), to: blobs.appendingPathComponent("need.txt"))
        let session = try Session(lab, attachments: [AttachmentRef(id: "in-1", name: "需求.txt", kind: "file", sourcePath: stored.path, availability: .missing,
                                                                   category: "input", syncStatus: "pending")])
        _ = try session.turn()
        var next = session.body
        if kind == 0 {
            // The same reference, the same file, no category written.
            next.messages[0].attachments[0].category = nil
        } else if kind == 1 {
            // The same slot, other bytes.
            let other = try write(Data("另一份正文\n".utf8), to: blobs.appendingPathComponent("other.txt"))
            next.messages[0].attachments[0] = AttachmentRef(id: "in-1", name: "另一份.txt", kind: "file", sourcePath: other.path, availability: .missing)
        } else {
            // The same bytes by another reference, of another message.
            next.messages[0].attachments.removeLast()
            _ = try session.publish(next)
            next = session.following(session.body, with: Message(id: "m2", role: .assistant, sentAt: dates.yesterday.addingTimeInterval(120), text: "第二句",
                                                                 attachments: [AttachmentRef(id: "plain-9", name: "需求.txt", kind: "file", sourcePath: stored.path, availability: .missing)]))
        }
        _ = try session.publish(next)
        session.vouch()
        try lab.adopt(settings)
        let result = lab.pass(settings)
        try session.reload()
        let kept = session.body.messages.flatMap(\.attachments).filter { $0.archivedRelativePath != nil }
        // The versions each leaves behind: two for the first (a clean one over two), one for
        // the second, two for the third.
        let retired = kind == 1 ? 1 : 2
        let line = kind == 0 ? "当前版本没写分类，更早的版本对同一条消息的同一个引用、同样的字节记了输入副本：按它清，计 1 份"
            : kind == 1 ? "同一个位置换了一份别的内容：不按位置套用旧分类，作为普通附件保留" : "同样的字节、另一条消息的另一条引用：不算副本，保留"
        check(line, result.failedSessions.isEmpty && session.current == (kind == 1 ? 2 : 3) && result.removedCopies == (kind == 0 ? 1 : 0)
              && kept.count == (kind == 0 ? 0 : 1) && kept.allSatisfy { $0.category == nil }
              && (kind != 0 || session.body.messages[0].attachments[0].syncStatus == "disabled")
              && result.stagedVersions == retired && lab.pass(settings).deletedVersions == retired && idle(lab.pass(settings)),
              fails(["未失败", result.failedSessions.isEmpty], ["留存版号", session.current == (kind == 1 ? 2 : 3)], ["清除份数", result.removedCopies == (kind == 0 ? 1 : 0)],
                    ["留存的引用", kept.count == (kind == 0 ? 0 : 1)], ["引用无分类", kept.allSatisfy { $0.category == nil }],
                    ["已清状态", kind != 0 || session.body.messages[0].attachments[0].syncStatus == "disabled"], ["移入", result.stagedVersions == retired],
                    ["删除", lab.pass(settings).deletedVersions == retired], ["再无事可做", idle(lab.pass(settings))])
              + " \(result.cleanupNotes) \(kept.map { ($0.category ?? "ordinary") + " " + $0.archivedRelativePath! })")
    }
}

// MARK: - The cursor and the writer's record

/// The pass that wrote a clean version was killed after the pointer named it and before the
/// cursor followed, and the session's source is not there to be archived again. The writer's
/// record of that write is: from it the cursor follows, and the session converges.
func cursorFollowsTheRecord() throws {
    let settings = clearing(input: true, output: true)
    let (lab, session) = try prepared(3, settings: settings)
    defer { try? manager.removeItem(at: lab.root) }
    let base = bytes(session.pointer)
    _ = lab.pass(settings)
    try require("干净的新一版已提交", session.current == 4, "")
    // Put back by hand what a process killed right after the pointer was written leaves: the
    // versions where they were, the record of the write still open, the cursor one behind.
    for n in 1...3 { try manager.moveItem(at: lab.slot(session, n), to: session.directory(n)) }
    try manager.removeItem(at: lab.aside(session))
    try lab.state.savePending([])
    let digest = SHA256Hex.hash(data: bytes(session.file(4, "manifest.json")))
    try lab.state.saveCommits([CommitRecord(agent: agent, folder: session.folder.lastPathComponent, version: 4, digest: digest, base: base)])
    var progress = lab.state.loadProgress()
    progress[session.key] = SessionProgress(sessionID: session.key, source: agent, folderName: session.folder.lastPathComponent, version: 3,
                                            fingerprint: "fingerprint", skippedUnknownTimeCount: 0, skippedOld: 0, retry: false,
                                            latestEligibleTime: nil, skippedByType: false, sourceStamp: nil, publishedStamp: archiveStamp(session.folder, version: 3))
    lab.state.saveProgress(progress)
    let first = lab.pass(settings)
    check("指针已写、光标没跟上、来源不在：凭写入记录跟上，旧版本移入；不再清一次副本，也不再写一版",
          session.cursor?.version == 4 && session.cursor?.publishedStamp == archiveStamp(session.folder, version: 4) && lab.state.loadCommits().isEmpty
          && first.stagedVersions == 3 && first.removedCopies == 0 && session.numbers == [4] && first.failedSessions.isEmpty, "\(first.cleanupNotes) \(first.failedSessions)")
    check("下一轮删除三个旧版本，然后无事可做", lab.pass(settings).deletedVersions == 3 && idle(lab.pass(settings)) && readsWhole(lab, session, 3), "")
    // A record that names no version on disk vouches for nothing.
    let (other, late) = try prepared(3, copies: false, settings: plain())
    defer { try? manager.removeItem(at: other.root) }
    try other.state.saveCommits([CommitRecord(agent: agent, folder: late.folder.lastPathComponent, version: 9,
                                               digest: SHA256Hex.hash(data: bytes(late.file(3, "manifest.json"))), base: bytes(late.pointer))])
    var behind = other.state.loadProgress()
    behind[late.key]?.version = 2
    other.state.saveProgress(behind)
    let refused = other.pass(plain())
    check("记录所指的版本不在盘上：光标不跟，会话保留，记录作废", late.cursor?.version == 2 && refused.stagedVersions == 0 && refused.deferredCleanup == 1
          && other.state.loadCommits().isEmpty && late.numbers == [1, 2, 3], "\(refused.cleanupNotes) \(refused.failedSessions)")
}

/// A write of this Mac is bound to its record by version and digest, and the record to what is
/// on disk: it completes a pointer that still names the version before, vouches for a pointer
/// that names its own commit, and is dropped for a pointer that names anything else, the same
/// version by another digest or a later one. The cleanup's clean snapshot is built on a commit
/// only while the pointer on disk is its record's (the coordinator refuses the pass otherwise).
func aCommitIsBoundToItsRecord() throws {
    let (lab, session) = try prepared(3, copies: false, settings: plain())
    defer { try? manager.removeItem(at: lab.root) }
    let folder = session.folder
    let own = try json(Pointer(version: 3, digest: SHA256Hex.hash(data: bytes(session.file(3, "manifest.json"))), title: "会话"))
    let before = try pointer(2, of: folder)
    let ours = CommitRecord(agent: agent, folder: folder.lastPathComponent, version: 3, digest: SHA256Hex.hash(data: bytes(session.file(3, "manifest.json"))), base: before)
    let fork = CommitRecord(agent: agent, folder: folder.lastPathComponent, version: 3, digest: SHA256Hex.hash(data: Data("另一份提交".utf8)), base: before)
    func head() -> (version: Int, digest: String)? { (try? decode(Pointer.self, bytes(session.pointer))).map { ($0.version, $0.digest) } }
    func named(_ record: CommitRecord) -> Bool { head().map { $0.version == record.version && $0.digest == record.digest } ?? false }
    try require("本机写的第 3 版在盘上：指针对得上它的记录", lab.writer.names(ours, in: folder) && named(ours), "")
    check("同一版号、另一份摘要：不是这一份提交，也不替它作保", !lab.writer.names(fork, in: folder)
          && lab.writer.settle([fork]) == ([], []) && named(ours), "\(String(describing: head()))")
    // The write stopped between its directory and its pointer: the pointer is still the one before.
    try write(before, to: session.pointer)
    let completed = lab.writer.settle([ours])
    check("指针还停在上一版：按记录把指针补上，算已提交", completed.open.isEmpty && completed.committed == [ours] && named(ours) && session.current == 3, "")
    // A pointer and a manifest of another commit, the same version by another digest, in their place.
    let theirs = try json(Pointer(version: 3, digest: fork.digest, title: ""))
    try write(theirs, to: session.pointer)
    let displaced = lab.writer.settle([ours, fork])
    check("指针被另一份提交占着（同版号、异摘要）：两份记录都不补指针、都不作保，一并作废；指针原样不动",
          displaced.open.isEmpty && displaced.committed.isEmpty && named(fork) && bytes(session.pointer) == theirs, "")
    // A later pointer arrived.
    try write(try json(Pointer(version: 4, digest: SHA256Hex.hash(data: Data("后来的".utf8)), title: "")), to: session.pointer)
    let superseded = lab.writer.settle([ours])
    check("指针已到更新的版本：记录作废，不动指针", superseded.open.isEmpty && superseded.committed.isEmpty && head()?.version == 4, "")
    // Written to the end.
    try write(own, to: session.pointer)
    let written = lab.writer.settle([ours])
    check("指针就是这份提交：算已提交（只剩光标要跟上）", written.open.isEmpty && written.committed == [ours] && bytes(session.pointer) == own, "")
}

// MARK: - What fails leaves everything

/// A pass that cannot write the clean version changes nothing, leaves nothing of its own behind,
/// and says it failed, naming the session. Once it can, it succeeds.
func failuresLeaveEverything() throws {
    let settings = clearing(input: true, output: true)
    let failure = "WorkBuddy · 会话 · 归档清理未完成，请检查同步状态和文件完整性。"
    // The writer cannot build the clean version: its staging place cannot be written to.
    do {
        let (lab, session) = try prepared(3, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        let before = snapshot(session.folder)
        let taken = lab.writer.layout.stagingDirectory.appendingPathComponent(lab.device.id)
        permit(taken, 0o555)
        defer { permit(taken, 0o755) }
        let failed = lab.pass(settings)
        check("写不出干净的新一版：会话目录一字节不动，不留记录，不算已清；报出是哪个会话",
              failed.failedSessions == [failure] && snapshot(session.folder) == before && failed.removedCopies == 0 && failed.stagedVersions == 0
              && lab.record().isEmpty && !manager.fileExists(atPath: lab.aside(session).path),
              fails(["报出会话", failed.failedSessions == [failure]], ["会话目录一字不变", snapshot(session.folder) == before], ["未清", failed.removedCopies == 0],
                    ["未移入", failed.stagedVersions == 0], ["无记录", lab.record().isEmpty], ["无待清理目录", !manager.fileExists(atPath: lab.aside(session).path)])
              + " \(failed.cleanupNotes) \(failed.failedSessions)")
        permit(taken, 0o755)
        check("障碍移开后照常完成", lab.pass(settings).removedCopies == 2 && lab.pass(settings).deletedVersions == 3 && idle(lab.pass(settings)), "")
    }
    // The new version cannot be filed: the session folder is read-only.
    do {
        let (lab, session) = try prepared(3, settings: settings)
        defer { try? manager.removeItem(at: lab.root) }
        defer { permit(session.versions, 0o755); permit(session.folder, 0o755) }
        let before = snapshot(session.folder)
        permit(session.versions, 0o555)
        permit(session.folder, 0o555)
        let failed = lab.pass(settings)
        check("新一版放不进会话目录：会话目录一字节不动，不留记录；报出是哪个会话",
              failed.failedSessions == [failure] && snapshot(session.folder) == before && failed.removedCopies == 0 && failed.stagedVersions == 0
              && lab.record().isEmpty, "\(failed.cleanupNotes) \(failed.failedSessions)")
        permit(session.folder, 0o755)
        permit(session.versions, 0o755)
        check("能写之后照常完成", lab.pass(settings).removedCopies == 2 && lab.pass(settings).deletedVersions == 3 && idle(lab.pass(settings)), "")
    }
}

// MARK: - Finder's files, in place or evicted

/// Finder's file wherever it lies (at the root, under versions, in the version the session
/// keeps and in its subfolders), and iCloud's placeholder for one it evicted since: passed over
/// every time, never a reason to hold a session back or to say anything.
func evictedFinderFilesArePassedOver() throws {
    let settings = clearing(input: true, output: true)
    let (lab, session) = try prepared(3, settings: settings)
    defer { try? manager.removeItem(at: lab.root) }
    let finder = try finderFiles(in: session.folder)
    for url in finder.prefix(4) { try evict(url) }
    for name in ["attachments/.DS_Store.icloud", "files/.DS_Store.icloud", "events/.DS_Store.icloud"] { try write(Data(), to: session.file(3, name)) }
    let first = lab.pass(settings)
    let placeholders = finder.prefix(2).map(shadow)
    check("Finder 的文件和它被卸下后的占位，在哪一层都不挡清理，也不必说：副本照清、旧版本照常移入",
          first.removedCopies == 2 && first.stagedVersions == 3 && first.cleanupDetails.isEmpty && first.failedSessions.isEmpty
          && first.cleanupNotes == ["文件副本：已从当前版本清除 2 份", "旧版本归档：已移入待清理 3 个"] && placeholders.allSatisfy { manager.fileExists(atPath: $0.path) }
              && ["attachments", "files", "events"].allSatisfy { manager.fileExists(atPath: lab.slot(session, 3).appendingPathComponent($0 + "/.DS_Store.icloud").path) }
              && [1, 2].allSatisfy { manager.fileExists(atPath: shadow(lab.slot(session, $0).appendingPathComponent(".DS_Store")).path) },
          fails(["清除 2 份", first.removedCopies == 2], ["移入 3", first.stagedVersions == 3], ["无明细", first.cleanupDetails.isEmpty], ["不算失败", first.failedSessions.isEmpty],
                ["说明", first.cleanupNotes == ["文件副本：已从当前版本清除 2 份", "旧版本归档：已移入待清理 3 个"]],
                ["根目录的占位", manager.fileExists(atPath: shadow(finder[0]).path)], ["versions 的占位", manager.fileExists(atPath: shadow(finder[1]).path)],
                ["旧版本里的占位跟着走", [1, 2].allSatisfy { manager.fileExists(atPath: shadow(lab.slot(session, $0).appendingPathComponent(".DS_Store")).path) }],
                ["留存版子目录的占位", ["attachments", "files", "events"].allSatisfy { manager.fileExists(atPath: lab.slot(session, 3).appendingPathComponent($0 + "/.DS_Store.icloud").path) }])
          + " \(first.cleanupNotes) \(first.cleanupDetails)")
    let second = lab.pass(settings)
    check("下一轮删除三个旧版本（占位随目录一起走）；根目录和 versions 里的占位原样在", second.deletedVersions == 3 && second.failedSessions.isEmpty
          && placeholders.allSatisfy { manager.fileExists(atPath: $0.path) } && !manager.fileExists(atPath: lab.aside(session).path)
          && readsWhole(lab, session, 3), "\(second.cleanupNotes)")
    let expiry = clearing(expiry: true)
    let (old, aged) = try prepared(3, settings: expiry, old: true)
    defer { try? manager.removeItem(at: old.root) }
    let oldFinder = try finderFiles(in: aged.folder)
    for url in oldFinder.prefix(2) { try evict(url) }
    try write(Data(), to: aged.file(3, "attachments/.DS_Store.icloud"))
    let retired = old.pass(expiry)
    check("过期会话同样：照常作废、移入、删除，不说什么；根目录和 versions 里的占位原样在", retired.expiredCount == 1 && retired.stagedVersions == 3
          && retired.cleanupDetails.isEmpty && old.pass(expiry).deletedVersions == 3 && idle(old.pass(expiry)) && cold(old).summaries().isEmpty
          && oldFinder.prefix(2).map(shadow).allSatisfy { manager.fileExists(atPath: $0.path) },
          fails(["作废", retired.expiredCount == 1], ["移入 3", retired.stagedVersions == 3], ["无明细", retired.cleanupDetails.isEmpty],
                ["删除 3", old.pass(expiry).deletedVersions == 3], ["再无事可做", idle(old.pass(expiry))], ["列表为空", cold(old).summaries().isEmpty],
                ["占位原样在", oldFinder.prefix(2).map(shadow).allSatisfy { manager.fileExists(atPath: $0.path) }]) + " \(retired.cleanupNotes) \(retired.cleanupDetails)")
}
