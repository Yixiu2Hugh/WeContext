// The cases of the complete flow: a session comes to one whole version, copies leave by a new
// version, what waits for the cloud waits, what is not this Mac's or not this app's stays, and
// the pass says what it did. Fixtures and the suite's list are in main.swift.
//
// This file has no top-level code of its own: it is built with main.swift, as one module.

import Foundation
import Darwin

// MARK: - One version per session

/// The session the task names: 287 versions of one conversation, every turn archived as its
/// own version. The first pass leaves the version the pointer names, byte for byte, and moves
/// the rest into the pending directory; the second deletes them and says how much that freed;
/// a third has nothing to do; a reader and a cache that never saw the library read it whole.
func longSessionConverges() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    let session = try Session(lab, title: "287 轮长会话")
    for _ in 1...287 { _ = try session.turn() }
    session.vouch()
    let settings = plain()
    try lab.adopt(settings)
    try require("长会话：归档了 287 个版本，指针指向最新一版", session.numbers == Array(1...287) && session.current == 287,
                "\(session.numbers.count) 个 v\(session.current)")
    let before = snapshot(session.folder)
    let kept = before.filter { $0.key.hasPrefix(prefix(287)) || $0.key == "current.json" }
    let gone = total(before.filter { !kept.keys.contains($0.key) })
    let first = lab.pass(settings)
    check("第一次维护：286 个旧版本移入待清理，一个也没删，不计释放",
          first.stagedVersions == 286 && first.deletedVersions == 0 && first.freedBytes == 0 && session.numbers == [287] && session.current == 287,
          "移入 \(first.stagedVersions) 删除 \(first.deletedVersions) 剩 \(session.numbers.count) 个 v\(first.freedBytes)")
    let moved = (1...286).map { snapshot(lab.slot(session, $0)) }
    check("移入待清理的旧版本一字节不变",
          moved == (1...286).map { part(before, $0) } && lab.pending(session) == Array(1...286),
          "\(moved.filter { !$0.isEmpty }.count) 项")
    check("记录逐项写明移入的版本和清单摘要", lab.record() == [entry(session, items(before, Array(1...286)))], "\(lab.record().count) 条")
    check("报告只说已移入", first.cleanupNotes == ["旧版本归档：已移入待清理 286 个"] && first.failedSessions.isEmpty, "\(first.cleanupNotes)")
    check("留下的版本与指针一字节不变，目录里没有别的东西", snapshot(session.folder) == kept, difference(snapshot(session.folder), kept))
    let second = lab.pass(settings)
    check("第二次维护：待清理的 286 个全部删除，记录清空",
          second.deletedVersions == 286 && second.stagedVersions == 0 && lab.record().isEmpty && !manager.fileExists(atPath: lab.aside(session).path),
          "删除 \(second.deletedVersions) 移入 \(second.stagedVersions)")
    check("释放字节数就是实际删掉的文件字节", second.freedBytes == gone, "\(second.freedBytes) 对 \(gone)")
    check("报告说已删除多少、释放多少",
          second.cleanupNotes == ["待清理的旧版本：已删除 286 个 · 释放约 " + ByteCountFormatter.string(fromByteCount: Int64(gone), countStyle: .file)],
          "\(second.cleanupNotes)")
    check("第三次维护：零移入、零删除，磁盘不变", idle(lab.pass(settings)) && snapshot(session.folder) == kept, "")
    let whole = try cold(lab).loadOriginal(sessionFolder: session.folder)
    check("全新读者冷读：第 287 版完整，一句不少", whole.version == 287 && !whole.fallback && whole.session.messages.count == 287
          && cold(lab).summaries().map(\.version) == [287], "v\(whole.version) \(whole.session.messages.count) 句")
    let rows = try coldRows(lab, "long")
    check("全新缓存冷读同样完整", rows.versions == [287] && rows.body?.version == 287 && rows.body?.fallback == false
          && rows.body?.session.messages.count == 287, "\(rows.versions)")
}

/// Copies leave by a new version: built by the archive writer from the version that reads
/// whole, committed by the writer's own pointer, carrying the whole conversation and every
/// file that is not a selected copy. The versions before it are moved intact and deleted by
/// the next pass; the originals in the workspace are not touched.
func copiesLeaveByANewVersion() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    let session = try Session(lab, title: "带副本的会话", copies: true)
    for _ in 1...4 { _ = try session.turn() }
    session.vouch()
    let settings = clearing(input: true, output: true)
    try lab.adopt(settings)
    try require("四个版本各带输入副本、产物副本和一张普通图片", session.numbers == [1, 2, 3, 4] && session.copies().count == 8
                && session.currentAttachments() == [plainName], "\(session.numbers) \(session.copies()) \(session.currentAttachments())")
    let before = snapshot(session.folder)
    let first = lab.pass(settings)
    check("清副本：提交干净的新一版，旧版本整版移入待清理，不移除任何文件",
          first.removedCopies == 2 && first.stagedVersions == 4 && first.deletedVersions == 0 && first.freedBytes == 0
          && session.current == 5 && session.numbers == [5], "\(first.cleanupNotes) v\(session.current) \(session.numbers)")
    check("新版本没有副本，普通图片还在", session.currentCopies().isEmpty && session.currentAttachments() == [plainName],
          "\(session.currentCopies()) \(session.currentAttachments())")
    try session.reload()
    let shown = session.body.messages[0].attachments
    let change = session.body.fileChanges[0]
    check("新一版承接全部对话：四句都在；引用说的是副本已清除，不是原文件丢了",
          session.body.messages.count == 4 && shown.count == 2
          && shown.contains { $0.id == "in-1" && $0.category == "input" && $0.syncStatus == "disabled" && $0.archivedRelativePath == nil && $0.sourcePath == nil }
          && shown.contains { $0.id == "plain-1" && $0.archivedRelativePath == plainName && $0.category == nil }
          && change.artifactPath == nil && change.artifactStatus == nil, "\(shown) \(change.artifactPath ?? "nil")")
    let whole = try cold(lab).loadOriginal(sessionFolder: session.folder)
    check("新一版独立可读：不靠旧版本，图片核验通过，每个文件都是自己的",
          whole.version == 5 && !whole.fallback && whole.verifiableFiles == ["attachments/" + plainName]
          && whole.fileVerification("attachments/" + plainName) == .verified
          && snapshot(session.directory(5)).keys.allSatisfy { links(session.file(5, $0)) == 1 }, "\(whole.verifiableFiles)")
    check("光标跟着新一版：版本号和印记都对得上", session.cursor?.version == 5
          && session.cursor?.publishedStamp == archiveStamp(session.folder, version: 5), "v\(session.cursor?.version ?? 0)")
    check("移入待清理的四个版本一字节不变（副本还在里面）", (1...4).map { snapshot(lab.slot(session, $0)) } == (1...4).map { part(before, $0) }, "")
    check("记录逐项一致", lab.record() == [entry(session, items(before, [1, 2, 3, 4]))], "")
    check("报告分开说：清了几份、移入几个",
          first.cleanupNotes == ["文件副本：已从当前版本清除 2 份", "旧版本归档：已移入待清理 4 个"] && first.failedSessions.isEmpty, "\(first.cleanupNotes)")

    // A pending item is a whole version: moved back and named by the pointer, it reads as that
    // version again, copies included.
    let item = lab.slot(session, 4), pointerNow = bytes(session.pointer)
    try manager.moveItem(at: item, to: session.directory(4))
    try write(try pointer(4, of: session.folder), to: session.pointer)
    let back = try? cold(lab).loadOriginal(sessionFolder: session.folder)
    check("待清理项是完整的一版：移回并指回去，就能整版读出（副本也在）",
          back?.version == 4 && back?.fallback == false && back?.session.messages.count == 4 && session.currentCopies().count == 2, "v\(back?.version ?? 0)")
    try manager.moveItem(at: session.directory(4), to: item)
    try write(pointerNow, to: session.pointer)
    // The pointer file is another file now; the next archive run would bring the cursor up to
    // date with it, as that run does for any session it finds unchanged.
    session.vouch()

    let lost = (1...4).reduce(0) { $0 + total(part(before, $1)) }
    let clean = snapshot(session.directory(5))
    let second = lab.pass(settings)
    check("下一次维护：四个旧版本全部删除，释放的就是它们的字节，干净的一版一字节不动",
          second.deletedVersions == 4 && second.stagedVersions == 0 && second.removedCopies == 0 && second.freedBytes == lost
          && snapshot(session.directory(5)) == clean && lab.record().isEmpty && !manager.fileExists(atPath: lab.aside(session).path),
          "\(second.cleanupNotes) \(second.freedBytes) 对 \(lost)")
    check("第三次维护无事可做", idle(lab.pass(settings)), "")
    let rows = try coldRows(lab, "copies")
    check("全新读者与缓存冷读：只剩干净的一版，四句都在；缓存里的正文核一核，图片文件是好的",
          session.numbers == [5] && rows.versions == [5] && rows.body?.session.messages.count == 4 && rows.body?.fallback == false
          && rows.body?.reverifyFile("attachments/" + plainName) == .verified, "\(rows.versions) \(String(describing: rows.body?.reverifyFile("attachments/" + plainName)))")
    check("工作区里的原件一字节不动", bytes(session.project.appendingPathComponent("需求.txt")) == Data("需求正文\n".utf8)
          && bytes(session.project.appendingPathComponent("交付.txt")) == Data("交付正文\n".utf8), "")
}

/// The two boxes mean what they say: the input box clears the input copy only, the output box
/// the output copy only, and with neither checked nothing is cleared, though the session still
/// comes to one version.
func independentChoices() throws {
    struct Choice {
        let name: String
        let settings: LocalSettings
        let struck: Int
        let inputStays: Bool
        let outputStays: Bool
        let notes: [String]
    }
    let struck = ["文件副本：已从当前版本清除 1 份", "旧版本归档：已移入待清理 3 个"]
    let choices = [
        Choice(name: "只勾输入", settings: clearing(input: true), struck: 1, inputStays: false, outputStays: true, notes: struck),
        Choice(name: "只勾产物", settings: clearing(output: true), struck: 1, inputStays: true, outputStays: false, notes: struck),
        Choice(name: "两个都不勾", settings: plain(), struck: 0, inputStays: true, outputStays: true, notes: ["旧版本归档：已移入待清理 2 个"]),
    ]
    for choice in choices {
        let lab = try Lab()
        defer { try? manager.removeItem(at: lab.root) }
        let session = try Session(lab, title: choice.name, copies: true)
        for _ in 1...3 { _ = try session.turn() }
        session.vouch()
        try lab.adopt(choice.settings)
        let result = lab.pass(choice.settings)
        try session.reload()
        let shown = session.body.messages[0].attachments.first { $0.id == "in-1" }
        let current = choice.struck == 0 ? 3 : 4
        check("\(choice.name)：只清勾选的那一类，没勾的副本和普通图片留下",
              result.removedCopies == choice.struck && session.current == current && session.numbers == [current]
              && session.currentCopies() == (choice.inputStays ? [inputName] : []) + (choice.outputStays ? [outputName] : [])
              && session.currentAttachments() == [plainName]
              && shown?.archivedRelativePath == (choice.inputStays ? "files/" + inputName : nil)
              && (choice.inputStays ? shown?.syncStatus == "synced" : shown?.syncStatus == "disabled" && shown?.category == "input")
              && session.body.fileChanges[0].artifactPath == (choice.outputStays ? "files/" + outputName : nil)
              && result.cleanupNotes == choice.notes && result.failedSessions.isEmpty,
              "\(result.cleanupNotes) v\(session.current) \(session.currentCopies()) \(String(describing: shown?.archivedRelativePath))")
        check("\(choice.name)：旧版本整体移入，下一轮删除，再下一轮无事可做",
              result.stagedVersions == current - 1 && lab.record(session).count == current - 1
              && lab.pass(choice.settings).deletedVersions == current - 1 && idle(lab.pass(choice.settings)), "")
    }
}

/// The same picture is an input copy by one reference and an ordinary attachment by another.
/// Both are stored as one file; clearing input copies takes the reference, never the file.
func sharedPictureStays() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    let session = try Session(lab, title: "同一张图", attachments: [
        AttachmentRef(id: "plain-1", name: "截图.png", kind: "image", embeddedData: png, availability: .embedded),
        AttachmentRef(id: "in-1", name: "同一张.png", kind: "image", embeddedData: png, availability: .embedded, category: "input", syncStatus: "pending"),
    ])
    for _ in 1...2 { _ = try session.turn() }
    session.vouch()
    try require("两条引用共用一个文件", session.currentAttachments() == [plainName]
                && session.body.messages[0].attachments.allSatisfy { $0.archivedRelativePath == plainName }, "\(session.currentAttachments())")
    let settings = clearing(input: true)
    try lab.adopt(settings)
    let result = lab.pass(settings)
    try session.reload()
    let shown = session.body.messages[0].attachments
    let whole = try cold(lab).loadOriginal(sessionFolder: session.folder)
    check("清输入副本只收走副本那条引用；普通附件还在，文件还在，核验通过",
          result.removedCopies == 1 && session.current == 3 && session.currentAttachments() == [plainName]
          && shown.first { $0.id == "in-1" }?.syncStatus == "disabled" && shown.first { $0.id == "in-1" }?.archivedRelativePath == nil
          && shown.first { $0.id == "plain-1" }?.archivedRelativePath == plainName
          && whole.fileVerification("attachments/" + plainName) == .verified && result.failedSessions.isEmpty, "\(result.cleanupNotes) \(shown)")
    check("再维护两次后只剩一版，图片文件仍在，能读出原来的字节",
          result.stagedVersions == 2 && lab.pass(settings).deletedVersions == 2 && idle(lab.pass(settings))
          && session.numbers == [3] && bytes(session.file(3, "attachments/" + plainName)) == png, "")
}

/// Finder opened the session folder at every level, iCloud keeps the placeholder of one of its
/// files, and a conflict copy of the pointer names a digest no version has. None of it holds
/// the session or its neighbour back; what is not this app's stays and is named.
func conflictFilesArePassedOver() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    let a = try Session(lab, id: "00000000-0000-4000-8000-0000000000d1", title: "有冲突文件的会话", copies: true)
    for _ in 1...3 { _ = try a.turn() }
    a.vouch()
    let b = try Session(lab, id: "00000000-0000-4000-8000-0000000000d2", title: "旁边的会话", copies: true)
    for _ in 1...3 { _ = try b.turn() }
    b.vouch()
    let finder = try finderFiles(in: a.folder)
    try evict(finder[2])
    let conflict = a.folder.appendingPathComponent("current 2.json"), written = try pointer(4, digestOf: 3, of: a.folder)
    try write(written, to: conflict)
    let settings = clearing(input: true, output: true)
    try lab.adopt(settings)
    let first = lab.pass(settings)
    check("Finder 文件（含被卸下的）和摘要不符的冲突副本不挡清理：两个会话都只剩干净的一版",
          a.numbers == [4] && b.numbers == [4] && a.currentCopies().isEmpty && b.currentCopies().isEmpty
          && first.stagedVersions == 6 && first.removedCopies == 4 && first.freedBytes == 0 && first.failedSessions.isEmpty, "\(a.numbers) \(b.numbers) \(first.cleanupNotes)")
    check("冲突项原样保留并点名，不算失败，也不挡本会话",
          bytes(conflict) == written && first.failedSessions.isEmpty && first.cleanupDetails.contains { $0.contains("「current 2.json」") }
          && first.cleanupNotes.last == "1 项已保留，原因见清理明细。", "\(first.cleanupDetails) \(first.failedSessions)")
    check("会话根目录与 versions 里的 Finder 文件原样保留", finder.prefix(2).allSatisfy { manager.fileExists(atPath: $0.path) }
          && !first.cleanupDetails.contains { $0.contains(".DS_Store") }, "\(first.cleanupDetails)")
    let second = lab.pass(settings)
    check("下一次维护删掉移入的六个；冲突副本和 Finder 文件仍在，不再算失败",
          second.deletedVersions == 6 && second.freedBytes > 0 && second.stagedVersions == 0 && second.removedCopies == 0 && bytes(conflict) == written
          && second.failedSessions.isEmpty && second.cleanupNotes == ["待清理的旧版本：已删除 6 个 · 释放约 " + ByteCountFormatter.string(fromByteCount: Int64(second.freedBytes), countStyle: .file), "1 项已保留，原因见清理明细。"]
          && finder.prefix(2).allSatisfy { manager.fileExists(atPath: $0.path) } && !manager.fileExists(atPath: lab.aside(a).path), "\(second.cleanupNotes)")
}

/// In a library that is in the cloud nothing leaves until the version the session keeps is
/// confirmed uploaded. A pass that waits moves nothing and deletes nothing, and says so; a
/// cloud that cannot say waits as one that has not; once the upload is confirmed the passes
/// that follow finish the job.
func waitsForUpload() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    let session = try Session(lab, title: "iCloud 里的会话", copies: true)
    for _ in 1...3 { _ = try session.turn() }
    session.vouch()
    let settings = clearing(input: true, output: true)
    try lab.adopt(settings)
    let sky = Sky()
    let cloud = sky.provider as CloudSync.Provider?
    let waiting = "1 个会话等待当前版本上传 iCloud，本次未移入、未删除。"
    let before = snapshot(session.folder)
    let first = lab.pass(settings, cloud: cloud)
    check("上传未确认：干净的新一版照常提交（副本已清 2 份），旧版本一个不移、一个不删",
          first.removedCopies == 2 && session.current == 4 && first.stagedVersions == 0 && first.deletedVersions == 0 && first.freedBytes == 0
          && session.numbers == [1, 2, 3, 4] && first.cleanupNotes == ["文件副本：已从当前版本清除 2 份", waiting]
          && (1...3).allSatisfy { part(snapshot(session.folder), $0) == part(before, $0) } && !manager.fileExists(atPath: lab.aside(session).path),
          "\(first.cleanupNotes) \(session.numbers)")
    let again = lab.pass(settings, cloud: cloud)
    check("仍未确认：还是不移、不删，也不再多写一版", again.stagedVersions == 0 && again.deletedVersions == 0 && again.removedCopies == 0
          && session.current == 4 && again.cleanupNotes == [waiting], "\(again.cleanupNotes)")
    sky.confirm(session.pointer)
    sky.confirm(session.directory(1))
    sky.confirm(session.directory(3))
    let other = lab.pass(settings, cloud: cloud)
    check("确认的是别的版本，不是留存的那一版：照旧等", other.stagedVersions == 0 && other.cleanupNotes == [waiting], "\(other.cleanupNotes)")
    sky.confirm(session.directory(4))
    let moved = lab.pass(settings, cloud: cloud)
    check("留存版上传确认：旧版本移入待清理；本轮刚移入的不删", moved.stagedVersions == 3 && moved.deletedVersions == 0 && moved.freedBytes == 0
          && session.numbers == [4] && lab.record(session).map(\.version) == [1, 2, 3], "\(moved.cleanupNotes)")
    sky.silent = true
    let silent = lab.pass(settings, cloud: cloud)
    check("云端状态说不清时按未确认处理：不删", silent.deletedVersions == 0 && silent.freedBytes == 0 && silent.cleanupNotes == [waiting]
          && lab.record(session).count == 3, "\(silent.cleanupNotes)")
    sky.silent = false
    let lost = (1...3).reduce(0) { $0 + total(part(before, $1)) }
    let deleted = lab.pass(settings, cloud: cloud)
    check("上传确认后的下一次维护：三个旧版本全部删除，释放的就是它们的字节",
          deleted.deletedVersions == 3 && deleted.stagedVersions == 0 && deleted.freedBytes == lost
          && deleted.cleanupNotes == ["待清理的旧版本：已删除 3 个 · 释放约 " + ByteCountFormatter.string(fromByteCount: Int64(lost), countStyle: .file)]
          && lab.record().isEmpty && readsWhole(lab, session, 3), "\(deleted.cleanupNotes) \(deleted.freedBytes) 对 \(lost)")
    check("再维护一次无事可做", idle(lab.pass(settings, cloud: cloud)), "")
}

/// Another Mac's sessions, with every version they still hold, and what that Mac moved into
/// its own pending directory, are not this Mac's to touch.
func otherMacsAreUntouched() throws {
    let (lab, session) = try prepared(3)
    defer { try? manager.removeItem(at: lab.root) }
    let other = DeviceIdentity(id: "other-mac", name: "Other")
    let theirs = try Session(lab, id: "00000000-0000-4000-8000-0000000000e7", title: "另一台 Mac 的会话", copies: true, device: other)
    for _ in 1...3 { _ = try theirs.turn() }
    try write(Data("另一台 Mac 移入待清理的版本".utf8), to: lab.library.appendingPathComponent(".cleanup/" + other.id + "/workbuddy/S-other/00000001/manifest.json"))
    let home = session.folder.deletingLastPathComponent().deletingLastPathComponent()
    let before = snapshot(home.deletingLastPathComponent()).filter { !$0.key.hasPrefix(home.lastPathComponent + "/") }
    let pending = snapshot(lab.library.appendingPathComponent(".cleanup/" + other.id))
    let settings = clearing(input: true, output: true)
    _ = lab.pass(settings)
    _ = lab.pass(settings)
    let after = snapshot(home.deletingLastPathComponent()).filter { !$0.key.hasPrefix(home.lastPathComponent + "/") }
    check("他机的会话目录和版本一个不动", after == before && theirs.numbers == [1, 2, 3], difference(after, before))
    check("他机的待清理目录原样不动，不代收尾、不接管", snapshot(lab.library.appendingPathComponent(".cleanup/" + other.id)) == pending, "")
    check("本机的会话照常收敛到一版", session.numbers.count == 1 && lab.record().isEmpty && !manager.fileExists(atPath: lab.aside(session).path), "")
}

/// An expired session is retired whole: every version is recorded, the pointer is retired
/// first so nothing reads a half-moved folder as a session, the versions leave by one rename
/// each, and a later pass deletes them.
func expiryRetiresThenDeletes() throws {
    let settings = clearing(expiry: true)
    let (lab, session) = try prepared(3, title: "过期会话", settings: settings, old: true)
    defer { try? manager.removeItem(at: lab.root) }
    let before = snapshot(session.folder)
    let gone = total(before.filter { $0.key.hasPrefix("versions/") })
    let first = lab.pass(settings)
    check("过期会话：指针先作废，三个版本整体移入待清理，副本不单独清",
          first.expiredCount == 1 && first.stagedVersions == 3 && first.deletedVersions == 0 && first.freedBytes == 0 && first.removedCopies == 0
          && session.numbers.isEmpty && lab.reader.retiredVersion(session.folder) == 3 && lab.record() == [entry(session, items(before, [1, 2, 3]))]
          && first.cleanupNotes == ["清理过期会话 1 条", "旧版本归档：已移入待清理 3 个"], "\(first.cleanupNotes) \(lab.record())")
    let second = lab.pass(settings)
    check("下一次维护全部删除，释放的就是它们的字节；会话列表里不再有它",
          second.deletedVersions == 3 && second.freedBytes == gone && lab.record().isEmpty
          && second.cleanupNotes == ["待清理的旧版本：已删除 3 个 · 释放约 " + ByteCountFormatter.string(fromByteCount: Int64(gone), countStyle: .file)]
          && cold(lab).summaries().isEmpty, "\(second.cleanupNotes)")
    check("再维护一次无事可做", idle(lab.pass(settings)), "")
}

/// A session that keeps growing: what an earlier pass moved is deleted on the next pass, as
/// soon as the version the session keeps carries it; the new turns do not reset that wait.
func newTurnsDoNotReset() throws {
    let (lab, session) = try prepared(3, copies: false, settings: plain())
    defer { try? manager.removeItem(at: lab.root) }
    let settings = plain()
    let before = snapshot(session.folder)
    try require("先移入两个旧版本", lab.pass(settings).stagedVersions == 2 && lab.record(session) == items(before, [1, 2]), "")
    for text in ["后来的一句", "再后来的一句"] { _ = try session.turn(text) }
    session.vouch()
    let second = lab.pass(settings)
    check("会话又长了两版：上一轮移入的照常删除，没有被新轮次重置等待；现在多出来的两个旧版本本轮移入、不删",
          second.deletedVersions == 2 && second.freedBytes == total(part(before, 1)) + total(part(before, 2)) && second.stagedVersions == 2
          && session.numbers == [5] && lab.record(session).map(\.version) == [3, 4], "\(second.cleanupNotes) \(lab.record(session).map(\.version))")
    check("再下一轮删掉它们，然后无事可做", lab.pass(settings).deletedVersions == 2 && idle(lab.pass(settings)) && readsWhole(lab, session, 5), "")
}

/// An older version with a turn the version the session keeps does not have stays, and is
/// named, on every pass; the others go.
func uniqueOldVersionStays() throws {
    let (lab, session) = try prepared(2, copies: false, settings: plain())
    defer { try? manager.removeItem(at: lab.root) }
    let settings = plain()
    let at = dates.yesterday.addingTimeInterval(600)
    _ = try session.publish(session.oneMore(Message(id: "m3", role: .assistant, sentAt: at, text: "只在第三版里的一句")))
    var fourth = session.body
    fourth.messages.removeLast()
    fourth.order.removeLast()
    _ = try session.publish(session.following(fourth, with: Message(id: "m4", role: .user, sentAt: at.addingTimeInterval(60), text: "第四版的另一句")))
    session.vouch()
    try require("四个版本：第 3 版有一句第 4 版没有的", session.numbers == [1, 2, 3, 4], "")
    let first = lab.pass(settings)
    check("有当前版本没有的内容的旧版本保留并点名，其余照常移入",
          first.stagedVersions == 2 && session.numbers == [3, 4] && lab.record(session).map(\.version) == [1, 2]
          && first.cleanupDetails.contains { $0.contains("第 3 版有当前版本没有的内容，已保留") }
          && first.cleanupNotes == ["旧版本归档：已移入待清理 2 个", "1 项已保留，原因见清理明细。"] && first.failedSessions.isEmpty,
          "\(first.cleanupNotes) \(first.cleanupDetails) numbers=\(session.numbers) record=\(lab.record(session).map(\.version))")
    let second = lab.pass(settings)
    check("下一次维护删掉移入的两个；第 3 版一直在，不反复处理", second.deletedVersions == 2 && session.numbers == [3, 4]
          && second.stagedVersions == 0 && second.cleanupNotes == ["待清理的旧版本：已删除 2 个 · 释放约 " + ByteCountFormatter.string(fromByteCount: Int64(second.freedBytes), countStyle: .file),
                                                                   "1 项已保留，原因见清理明细。"], "\(second.cleanupNotes)")
    let third = lab.pass(settings)
    check("再维护一次：不移入、不删除，只仍说明那一版保留", third.stagedVersions == 0 && third.deletedVersions == 0 && session.numbers == [3, 4]
          && third.cleanupNotes == ["1 项已保留，原因见清理明细。"], "\(third.cleanupNotes)")
}

/// What an earlier release left in the ledger says the copies of a folder were seen to, under
/// the same settings. It does not say the folder was brought to one version, so it is not
/// taken for that: the folder is looked at again.
func ledgerOfEarlierRelease() throws {
    let (lab, session) = try prepared(3)
    defer { try? manager.removeItem(at: lab.root) }
    let id = agent.rawValue + "/" + session.folder.lastPathComponent
    let earlier: [String: Any] = [id: ["stamp": fileStamp(session.pointer) ?? "", "cleanup": ["input": true, "output": true],
                                      "activity": dates.now.timeIntervalSince1970 * 1000]]
    try write(try JSONSerialization.data(withJSONObject: earlier), to: lab.state.directory.appendingPathComponent("retention-v1.json"))
    let settings = clearing(input: true, output: true)
    let result = lab.pass(settings)
    let ledger = try? decode([String: RetentionStamp].self, bytes(lab.state.directory.appendingPathComponent("retention-v1.json")))
    check("旧版留下的账本条目不算数：升级后照样清副本、收敛到一个版本",
          result.removedCopies == 2 && session.numbers == [4] && result.stagedVersions == 3 && result.failedSessions.isEmpty, "\(result.cleanupNotes) \(session.numbers)")
    check("新账本记的是这一版的结论，印记包含目录里现有的名字", ledger?[id]?.single == true && ledger?[id]?.stamp == lab.stamp(settings, of: session.folder), "")
}

/// Another copy of the app holds the library's lock: the pass does nothing and says so.
func lockHeldElsewhere() throws {
    let (lab, session) = try prepared(3, copies: false, settings: plain())
    defer { try? manager.removeItem(at: lab.root) }
    let settings = plain()
    let lock = try CommitLock.take(lab.writer.layout.stagingDirectory.appendingPathComponent("retention.lock"))
    try require("另一处持有资料库写锁", lock != nil, "")
    let before = snapshot(session.folder)
    let blocked = lab.pass(settings)
    check("锁被别处持有：不移入、不删除，如实说明，下次再试",
          blocked.stagedVersions == 0 && blocked.deletedVersions == 0 && snapshot(session.folder) == before
          && blocked.failedSessions == ["资料库正被另一处写入或清理，本次未移入、未删除，下次自动重试。"], "\(blocked.failedSessions)")
    lock?.release()
    check("锁放开后照常收敛", lab.pass(settings).stagedVersions == 2 && lab.pass(settings).deletedVersions == 2 && idle(lab.pass(settings)), "")
}

// MARK: - Through a real import

/// A synthetic source archived by the importer itself: a picture filed as an input copy while input
/// syncing was on, then a different picture in the same slot after it was turned off. Clearing
/// input copies takes the first and only the first, and the blob in the workspace is not read
/// again, let alone changed.
func realImportClearsOnlyTheCopy() throws {
    let lab = try Lab()
    defer { try? manager.removeItem(at: lab.root) }
    let first = SHA256Hex.hash(data: png) + ".png", second = SHA256Hex.hash(data: png + Data([11])) + ".png"
    let blob = lab.root.appendingPathComponent(".workbuddy/blobs/blob-1")
    let source = lab.root.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-0000000000e1.jsonl")
    let record: [String: Any] = ["type": "message", "role": "user", "id": "u1", "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000),
                                 "content": [["type": "image_blob_ref", "blob_id": "b", "blob_path": blob.path, "mime": "image/png", "original_filename": "same.png"],
                                             ["type": "input_text", "text": "demo"]]]
    let line = try JSONSerialization.data(withJSONObject: record) + Data([10])
    try write(line, to: source)
    try write(png, to: blob)
    func scan(_ settings: LocalSettings) throws -> ImportProgress {
        try lab.adopt(settings)
        return lab.run(settings)
    }
    /// What the version on disk calls its pictures: their category, and the file each is stored as ("nil" for none).
    func pictures() throws -> [String] {
        guard let folder = lab.reader.summaries().first?.folder else { return [] }
        return try lab.reader.loadOriginal(sessionFolder: folder).session.messages[0].attachments.map {
            ($0.category ?? "ordinary") + " " + ($0.archivedRelativePath ?? "nil")
        }.sorted()
    }
    func folder() throws -> URL {
        guard let folder = lab.reader.summaries().first?.folder else { throw Unsatisfied(label: "会话已归档") }
        return folder
    }
    var syncing = plain()
    syncing.syncInputFiles = true
    let archived = try scan(syncing)
    try require("真实导入链：开着输入同步归档，图片记为输入副本",
                try pictures() == ["input \(first)"] && archived.failedSessions.isEmpty && entries(try folder().appendingPathComponent("versions")) == ["00000001"],
                "\(try pictures()) \(archived.failedSessions)")
    try write(png + Data([11]), to: blob)
    try write(line + Data([10]), to: source)
    let replaced = try scan(plain())
    check("关掉输入同步后同一槽位换成另一张图：新版本把新图记为普通附件、原图另记为输入副本；旧版本随本次归档移入待清理",
          try pictures() == ["input \(first)", "ordinary \(second)"] && replaced.failedSessions.isEmpty
          && entries(try folder().appendingPathComponent("versions")) == ["00000002"]
          && replaced.stagedVersions == 1 && replaced.deletedVersions == 0 && replaced.freedBytes == 0, "\(try pictures()) \(replaced.cleanupNotes)")
    let clearingInput = clearing(input: true)
    try lab.adopt(clearingInput)
    let result = lab.pass(clearingInput)
    check("只清输入副本那一张，普通图片留下；上一轮移入的这一轮删除，这一轮移入的不删",
          try pictures() == ["input nil", "ordinary \(second)"] && entries(try folder().appendingPathComponent("versions")) == ["00000003"]
          && entries(try folder().appendingPathComponent("versions/00000003/attachments")) == [second]
          && result.failedSessions.isEmpty && result.removedCopies == 1 && result.stagedVersions == 1 && result.deletedVersions == 1
          && result.cleanupNotes == ["文件副本：已从当前版本清除 1 份", "旧版本归档：已移入待清理 1 个",
                                     "待清理的旧版本：已删除 1 个 · 释放约 " + ByteCountFormatter.string(fromByteCount: Int64(result.freedBytes), countStyle: .file)],
          "\(try pictures()) \(result.cleanupNotes) \(result.failedSessions)")
    check("工作区里的图片原件一字节不动", bytes(blob) == png + Data([11]), "")
    let next = lab.pass(clearingInput)
    let settled = try pictures()
    check("下一次维护删掉移入的那一版，然后无事可做", next.deletedVersions == 1 && next.stagedVersions == 0 && idle(lab.pass(clearingInput))
          && settled == ["input nil", "ordinary \(second)"], "\(next.cleanupNotes)")
}

/// The importer's own picture copy, as the reviews' case had it: a picture filed as an input
/// copy while input syncing was on. Once cleared it stays cleared on every later archive of a
/// source that did not change: no version is written again for it, and the session comes to
/// the one clean version, in a local library at once and in a cloud library once the clean
/// version is confirmed uploaded.
func clearedPictureKeepsItsClearedState() throws {
    for lag in [false, true] {
        let lab = try Lab()
        defer { try? manager.removeItem(at: lab.root) }
        let what = lag ? "云资料库" : "本地资料库"
        let sky = Sky()
        let cloud: CloudSync.Provider? = lag ? sky.provider : nil
        let blob = lab.root.appendingPathComponent(".workbuddy/blobs/blob-1")
        let source = lab.root.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-0000000000e1.jsonl")
        try write(png, to: blob)
        try write(try JSONSerialization.data(withJSONObject: [
            "type": "message", "role": "user", "id": "u1", "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000),
            "content": [["type": "image_blob_ref", "blob_id": "b", "blob_path": blob.path, "mime": "image/png", "original_filename": "same.png"],
                        ["type": "input_text", "text": "demo"]]]) + Data([10]), to: source)
        func run(_ settings: LocalSettings) -> ImportProgress {
            try! lab.adopt(settings)
            return lab.run(settings, cloud: cloud)
        }
        // What the version on disk holds: the picture's sync status, the files stored beside
        // the transcript, how many messages, which version, and which versions the folder has.
        func held() -> (status: String?, files: [String], messages: Int?, version: Int?, versions: [String]) {
            guard let folder = lab.reader.summaries().first?.folder,
                  let live = try? lab.reader.loadOriginal(sessionFolder: folder) else { return (nil, [], nil, nil, []) }
            return (live.session.messages.first?.attachments.first?.syncStatus, entries(live.directory.appendingPathComponent("attachments")),
                    live.session.messages.count, live.version, entries(folder.appendingPathComponent("versions")))
        }
        var syncing = plain()
        syncing.syncInputFiles = true
        let filed = run(syncing)
        var now = held()
        try require("\(what)：图片作为输入副本归档", filed.failedSessions.isEmpty && now.version == 1 && now.files == [plainName] && now.status == "synced"
                    && now.versions == ["00000001"], "\(now) \(filed.failedSessions)")
        let clearingInput = clearing(input: true)
        let cleared = run(clearingInput)
        now = held()
        check("\(what)、勾上清除输入副本：这一份从干净的新一版清出，引用说副本已清除；归档本身不新写版本，原件一字节不动",
              cleared.importedThisRun == 0 && cleared.updatedThisRun == 0 && cleared.removedCopies == 1 && cleared.failedSessions.isEmpty
              && now.version == 2 && now.files.isEmpty && now.status == "disabled" && now.messages == 1 && bytes(blob) == png,
              "\(now) \(cleared.cleanupNotes) \(cleared.failedSessions)")
        if lag {
            check("\(what)：干净的新一版尚未确认上传，旧版本不移入、不删除",
                  cleared.stagedVersions == 0 && cleared.deletedVersions == 0 && cleared.waitingUpload == 1 && now.versions == ["00000001", "00000002"],
                  "\(cleared.cleanupNotes) \(now.versions)")
            let waiting = run(clearingInput)
            check("\(what)、再归档一次（来源没变）：不新写版本，不再清一次，仍在等",
                  waiting.importedThisRun == 0 && waiting.updatedThisRun == 0 && waiting.removedCopies == 0 && waiting.stagedVersions == 0
                  && waiting.deletedVersions == 0 && waiting.waitingUpload == 1 && held().version == 2, "\(waiting.cleanupNotes)")
            guard let folder = lab.reader.summaries().first?.folder else { check("\(what)：会话已归档", false, ""); continue }
            sky.confirm(folder)
            let moved = run(clearingInput)
            check("\(what)、上传确认后：旧版本移入待清理，本轮不删", moved.stagedVersions == 1 && moved.deletedVersions == 0 && moved.waitingUpload == 0
                  && moved.removedCopies == 0, "\(moved.cleanupNotes)")
        }
        let deleted = run(clearingInput)
        now = held()
        check("\(what)、再归档一次：旧版本删除，只剩干净的一版，引用仍说副本已清除",
              deleted.importedThisRun == 0 && deleted.updatedThisRun == 0 && deleted.removedCopies == 0 && deleted.stagedVersions == 0
              && deleted.deletedVersions == 1 && deleted.freedBytes > 0 && deleted.failedSessions.isEmpty
              && now.version == 2 && now.files.isEmpty && now.status == "disabled" && now.messages == 1 && now.versions == ["00000002"] && bytes(blob) == png,
              "\(now) \(deleted.cleanupNotes) \(deleted.failedSessions)")
        let last = run(clearingInput)
        check("\(what)、之后的归档：无事可做", idle(last) && held().status == "disabled" && held().versions == ["00000002"], "\(last.cleanupNotes)")
    }
}
