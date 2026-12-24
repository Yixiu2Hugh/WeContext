// Opt-in input/output file sync. Synthetic temporary libraries and homes only: no real
// source, clipboard, configuration, profile or iCloud location is touched.
//
// From the project root, compiled as one module with the archive sources (so the internal
// manifest types can be built for the legacy-compatibility case, same as CloudSyncTests):
//   d=$(mktemp -d /private/tmp/ws-file-artifact.XXXXXX)
//   swift build --scratch-path "$d" --package-path ImporterKit -c release
//   b="$ImporterKit/.build/release"
//   swiftc -O -I "$b/Modules" -Xcc "-fmodule-map-file=$b/CZstd.build/module.modulemap" \
//     Sources/SyncCore/Domain/*.swift Sources/SyncCore/Archive/*.swift \
//     Sources/SyncCore/Import/ImportCoordinator.swift Sources/SyncCore/Importer/ImporterAdapter.swift \
//     FileArtifactTests/main.swift "$b"/ImporterKit.build/*.o "$b"/CZstd.build/{common,decompress}/*.o -o "$d/files"
//   "$d/files"
//
// (See run.zsh next to this file for the exact working invocation.)
import Foundation
import ImporterKit
import Darwin

setbuf(stdout, nil)
var passed = 0, failed = 0
func check(_ label: String, _ condition: Bool, _ detail: String = "") {
    if condition { passed += 1; print("PASS", label) }
    else { failed += 1; print("FAIL", label, detail) }
}

let manager = FileManager.default
let dates = SyntheticFixture.fixedDates
let png = Data([137,80,78,71,13,10,26,10, 1,2,3,4,5,6,7,8])

// MARK: - Fixtures

struct Fixture {
    let home: URL
    let library: URL
    let state: LocalStateStore
    let project: URL
    let reader: ArchiveReader
    func run(_ settings: LocalSettings, now: Date = dates.now) -> ImportProgress {
        ImportCoordinator(libraryRoot: library, home: home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                          settings: settings, state: state, onProgress: { _ in }).run(now: now)
    }
    func loaded() -> LoadedSession? {
        guard let row = reader.summaries().first else { return nil }
        return try? reader.load(sessionFolder: row.folder)
    }
    func attachments() -> [AttachmentRef] { loaded()?.session.messages.flatMap(\.attachments) ?? [] }
    func changes() -> [FileChange] { loaded()?.session.fileChanges ?? [] }
    func versions() -> Int {
        guard let row = reader.summaries().first else { return 0 }
        return (try? manager.contentsOfDirectory(atPath: row.folder.appendingPathComponent("versions").path).count) ?? 0
    }
    func files() -> [String] {
        guard let row = reader.summaries().first else { return [] }
        let dir = row.folder.appendingPathComponent(String(format: "versions/%08d/files", row.version))
        return ((try? manager.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }
    func versionDirectory() -> URL? {
        guard let row = reader.summaries().first else { return nil }
        return row.folder.appendingPathComponent(String(format: "versions/%08d", row.version))
    }
    func text(_ name: String) -> String {
        (try? String(contentsOf: versionDirectory()?.appendingPathComponent(name) ?? URL(fileURLWithPath: "/"), encoding: .utf8)) ?? ""
    }
}

/// A synthetic home with a WorkBuddy project, a blob store and a session transcript.
/// `settings(_:_:)` is pre-migrated unless told otherwise.
func settings(_ input: Bool = false, _ output: Bool = false, migrated: Bool = true, attachments: Bool = true) -> LocalSettings {
    LocalSettings(historyRange: .year, includeAttachments: attachments, syncInputFiles: input, syncOutputFiles: output,
                  fileSyncMigrated: migrated ? true : nil)
}

enum Source {
    /// The real path on disk. resolvingSymlinksInPath() does not always expand /var on macOS,
    /// while contentsOfDirectory does; the archive reader requires both to agree.
    static func newHome() -> URL {
        // /private/tmp has no symlink in any component. temporaryDirectory is under /var,
        // which is a symlink to /private/var; standardizedFileURL folds it back, so the
        // archive reader and the source scanner would disagree about the same directory.
        return scratch("ws-artifact-")
    }

    static func newLibrary() -> URL { scratch("ws-artifact-lib-") }

    /// A scratch directory with no symlink in any component. /tmp, /private/tmp and /var are
    /// all symlinked or folded by standardizedFileURL, and the archive reader's checked() needs
    /// a root that resolves to itself, so the fixtures live under the user's home instead.
    static func scratch(_ prefix: String) -> URL {
        let base = manager.homeDirectoryForCurrentUser.appendingPathComponent(".cache/ws-file-artifact-tests", isDirectory: true)
        try! manager.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try! manager.createDirectory(at: url, withIntermediateDirectories: true)
        registered.append(url)
        return url
    }
    static var registered: [URL] = []

    static func workbuddy(_ lines: [Data], home passed: URL? = nil) throws -> Fixture {
        let home = passed ?? newHome()
        let folder = home.appendingPathComponent(".workbuddy/projects/demo", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("00000000-0000-4000-8000-000000000009.jsonl")
        try lines.reduce(into: Data()) { $0 += $1 }.write(to: source)
        let library = newLibrary()
        return Fixture(home: home, library: library, state: LocalStateStore(directory: home.appendingPathComponent("state")),
                       project: home.appendingPathComponent("project"), reader: ArchiveReader(layout: LibraryLayout(root: library)))
    }

    static func codex(_ lines: [Data], home passed: URL? = nil) throws -> Fixture {
        let home = passed ?? newHome()
        let folder = home.appendingPathComponent(".codex/sessions/2026/12/19", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("rollout-2026-12-19T11-59-59-00000000-0000-4000-8000-000000000009.jsonl")
        try lines.reduce(into: Data()) { $0 += $1 }.write(to: source)
        let library = newLibrary()
        return Fixture(home: home, library: library, state: LocalStateStore(directory: home.appendingPathComponent("state")),
                       project: home.appendingPathComponent("project"), reader: ArchiveReader(layout: LibraryLayout(root: library)))
    }

    static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object) + Data([10])
    }

    /// WorkBuddy user message with a blob-store image, the shape real transcripts use.
    static func userImage(_ id: String, _ text: String, blob: URL, name: String) throws -> Data {
        try json(["type": "message", "role": "user", "id": id, "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000),
                  "content": [["type": "image_blob_ref", "blob_id": "b", "blob_path": blob.path, "mime": "image/png", "original_filename": name],
                              ["type": "input_text", "text": text]]])
    }

    static func userText(_ id: String, _ text: String) throws -> Data {
        try json(["type": "message", "role": "user", "id": id, "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000),
                  "content": [["type": "input_text", "text": text]]])
    }

    /// WorkBuddy `present_files`: the assistant publishing delivered files.
    static func present(_ paths: [String], id: String = "present") throws -> Data {
        try json(["type": "function_call", "name": "present_files", "id": id, "callId": id,
                  "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000 + 1000),
                  "arguments": String(decoding: try JSONSerialization.data(withJSONObject: ["files": paths]), as: UTF8.self)])
    }

    /// WorkBuddy `turnFileChanges`, one per call.
    static func wbChange(_ op: String, _ path: String) throws -> Data {
        try json(["type": "acp-terminal-state", "stopReason": "done",
                  "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000 + 2000),
                  "providerData": ["turnFileChanges": [["operation": op, "path": path]]]])
    }

    /// Codex FileChange item.
    static func codexChange(_ kind: String, _ path: String) throws -> Data {
        try json(["type": "event_msg", "timestamp": "2026-12-18T04:00:01Z", "payload": [
            "type": "item_completed", "item": ["type": "FileChange", "changes": [path: ["type": kind, "content": "inline"]]]]])
    }

    static func codexUser(_ id: String, _ text: String, images: [String] = []) throws -> Data {
        var content: [[String: Any]] = [["type": "input_text", "text": text]]
        for path in images { content.append(["type": "input_image", "image_url": ["url": path]]) }
        return try json(["type": "response_item", "timestamp": "2026-12-18T04:00:00Z",
                         "payload": ["type": "message", "role": "user", "id": id, "content": content]])
    }

    static func codexMeta(_ cwd: URL) throws -> Data {
        try json(["type": "session_meta", "timestamp": "2026-12-18T03:00:00Z",
                  "payload": ["id": "00000000-0000-4000-8000-000000000009", "cwd": cwd.path]])
    }
}

func write(_ name: String, _ data: Data, in folder: URL) throws -> URL {
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

func blobStore(_ home: URL) throws -> URL {
    let folder = home.appendingPathComponent(".workbuddy/blobs")
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    return try write("blob-1", png, in: folder)
}

func remove(_ fixture: Fixture) { try? manager.removeItem(at: fixture.home) }

/// What is really in events/session.json of the current version (not the in-memory object).
func persisted(_ session: Fixture) -> [AttachmentRef] {
    guard let dir = session.versionDirectory(),
          let data = try? Data(contentsOf: dir.appendingPathComponent("events/session.json")) else { return [] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .millisecondsSince1970
    return ((try? decoder.decode(ArchivedSession.self, from: data))?.messages.flatMap(\.attachments)) ?? []
}
func report(_ label: String, _ session: Fixture) {
    print("  persisted[\(label)] v\(session.versions()):", persisted(session).map { "\($0.name)=\($0.category ?? "-")/\($0.syncStatus ?? "-")/\($0.archivedRelativePath ?? "-")" })
}

func status(_ items: [AttachmentRef], _ name: String) -> String? { items.first { $0.name == name }?.syncStatus }
func category(_ items: [AttachmentRef], _ name: String) -> String? { items.first { $0.name == name }?.category }

// MARK: - Settings migration

func legacySettingsDecodeAsOff() throws {
    let dir = Source.scratch("ws-prefs-")
    try manager.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: dir) }
    let url = dir.appendingPathComponent("settings.json")
    let store = LocalStateStore(directory: dir)

    // Written by a build that knew nothing of file sync: both boxes absent.
    try JSONSerialization.data(withJSONObject: ["settings": ["historyRange": "week", "includeAttachments": true]]).write(to: url)
    let prefs = store.loadPreferences()
    check("旧设置缺字段：两项都按关闭解释", !prefs.settings.syncInputFiles && !prefs.settings.syncOutputFiles && !prefs.settings.fileSync.isEnabled)
    check("旧设置缺字段：迁移标记为 nil", prefs.settings.fileSyncMigrated == nil)
    check("旧设置缺字段：includeAttachments 保持 true", prefs.settings.includeAttachments)
    check("旧设置缺字段：includeAttachments 与文件开关互相独立", prefs.settings.includeAttachments && !prefs.settings.fileSync.isEnabled)

    // Flags true on disk but never migrated: still off, so a partial or hand-edited file
    // cannot switch copying on behind the user's back.
    try JSONSerialization.data(withJSONObject: ["settings": ["historyRange": "week", "includeAttachments": true,
                                                              "syncInputFiles": true, "syncOutputFiles": true]]).write(to: url, options: .atomic)
    let unconfirmed = store.loadPreferences().settings
    check("开关为 true 但未迁移：读出 true 但执行按关闭", unconfirmed.syncInputFiles && !unconfirmed.fileSync.isEnabled)

    // A stored non-boolean migration value is old data too.
    try JSONSerialization.data(withJSONObject: ["settings": ["syncInputFiles": true, "fileSyncMigrated": "yes"]]).write(to: url, options: .atomic)
    check("迁移标记类型不对：按未迁移处理", store.loadPreferences().settings.fileSyncMigrated == nil)

    // Explicit migration round-trips and survives a save/load cycle.
    try? store.savePreferences(LibraryPreferences(settings: settings(true, false), deviceNameOverride: nil))
    let saved = store.loadPreferences().settings
    check("迁移后保存再读取：输入开、产物关", saved.fileSyncMigrated == true && saved.fileSync.input && !saved.fileSync.output)
}

func rollingFreshAttachments() throws {
    let base = try Source.workbuddy([])
    try manager.createDirectory(at: base.project, withIntermediateDirectories: true)
    let blob = try blobStore(base.home)
    let f = try Source.workbuddy([try Source.userImage("fresh-image", "新资料库图片", blob: blob, name: "新图片.png")], home: base.home)
    defer { remove(f) }
    var cfg = settings(false, false)
    cfg.historyRange = .year
    cfg.rollingRetention = true
    cfg.fileSyncMigrated = true
    try f.state.savePreferences(LibraryPreferences(settings: cfg, deviceNameOverride: nil))
    _ = f.run(cfg)
    let attachments = f.attachments()
    check("新库滚动清理不阻止普通图片归档", attachments.contains { $0.name == "新图片.png" && $0.availability == .archived && $0.category == nil && $0.syncStatus == nil }, "\(attachments.map { "\($0.name):\($0.availability):\($0.category ?? "nil")" })")
    check("新库普通图片真实副本可读", attachments.contains { f.loaded()?.attachmentURL($0) != nil })
}

// MARK: - Opt-in matrix

func optInMatrix() throws {
    let fixture = try Source.workbuddy([])
    let project = fixture.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let blob = try blobStore(fixture.home)
    let output = try write("输出.html", Data("<h1>产物</h1>".utf8), in: project)
    let lines = [
        try Source.userImage("u1", "请看图", blob: blob, name: "输入 图.png"),
        try Source.present([output.path]),
    ]
    let session = try Source.workbuddy(lines, home: fixture.home)
    defer { remove(session) }

    // Neither box: the pre-existing behaviour. Nothing new is copied and nothing is classified.
    _ = session.run(settings(false, false))
    report("都不选", session)
    check("都不选：没有文件被同步到 files/", session.files().isEmpty, "\(session.files())")
    check("都不选：附件保持 category 与 syncStatus 为 nil", session.attachments().allSatisfy { $0.category == nil && $0.syncStatus == nil })
    check("都不选：图片仍按原附件链路归档到 attachments/", session.attachments().contains { $0.name == "输入 图.png" && $0.availability == .archived && $0.archivedRelativePath?.hasPrefix("attachments/") != true })
    check("都不选：原附件 attachmentURL 仍可用", session.attachments().contains { session.loaded()?.attachmentURL($0) != nil })

    // Input only.
    _ = session.run(settings(true, false))
    let inputOnly = session.attachments()
    report("仅输入", session)
    check("仅输入：用户图片归为 input 且已同步", category(inputOnly, "输入 图.png") == "input" && status(inputOnly, "输入 图.png") == "synced", "\(inputOnly.map { "\($0.name):\($0.category):\($0.syncStatus)" })")
    check("仅输入：助手 present_files 不归类", category(inputOnly, "输出.html") == nil)
    check("仅输入：FileChange 不出产物状态", session.changes().allSatisfy { $0.artifactStatus == nil })
    let inputItem = inputOnly.first { $0.category == "input" }
    check("仅输入：已同步的输入仍用原 attachments/ 副本，不重复落 files/", (inputItem?.archivedRelativePath?.contains("/") == false) && session.files().isEmpty, "\(String(describing: inputItem?.archivedRelativePath)) \(session.files())")
    check("仅输入：输入图片真实路径在 attachments/ 下", inputItem.flatMap { session.loaded()?.attachmentURL($0) }?.path.hasSuffix("/attachments/" + (inputItem?.archivedRelativePath ?? "")) == true)
    check("仅输入：fileURL 给出可打开的真实路径", session.loaded()?.fileURL(inputItem?.archivedRelativePath ?? "") != nil)

    // Output only.
    _ = session.run(settings(false, true))
    let outputOnly = session.attachments()
    report("仅产物", session)
    check("仅产物：present_files 归为 output 且已同步", category(outputOnly, "输出.html") == "output" && status(outputOnly, "输出.html") == "synced", "\(outputOnly.map { "\($0.name):\($0.category):\($0.syncStatus)" })")
    check("仅产物：已同步输入保留分类", category(outputOnly, "输入 图.png") == "input" && status(outputOnly, "输入 图.png") == "synced")
    check("仅产物：只复制了产物，一个文件", session.files().count == 1, "\(session.files())")

    // Both.
    _ = session.run(settings(true, true))
    let both = session.attachments()
    report("两者", session)
    check("两者：输入与产物各自归类", category(both, "输入 图.png") == "input" && category(both, "输出.html") == "output")
    check("两者：都已同步", status(both, "输入 图.png") == "synced" && status(both, "输出.html") == "synced")

    // Turning both off again stops new classification. The already archived copies stay on disk
    // and retain their original reading metadata.
    let before = session.files()
    let off = session.run(settings(false, false))
    report("取消勾选", session)
    check("取消勾选后已归档分类和状态原样保留", session.attachments() == both, "\(session.attachments().map { "\($0.name):\($0.category ?? "-")" })")
    check("取消勾选后旧副本仍保留在 files/，未被删除", session.files() == before && !session.files().isEmpty, "\(session.files())")
    check("取消勾选后旧副本仍可读出字节", session.attachments().compactMap { $0.archivedRelativePath }.allSatisfy { session.loaded()?.fileURL($0) != nil })
    check("取消勾选后已归档副本不重写", off.importedThisRun == 0 && off.updatedThisRun == 0, "\(off)")

    // Unmigrated settings with both flags on: behaves exactly like "neither".
    _ = session.run(settings(true, true, migrated: false))
    check("未迁移时也保留既有副本的阅读信息", session.attachments() == both, "\(session.attachments().map { "\($0.name):\($0.category ?? "-")" })")
}

// MARK: - Security boundaries

func securityBoundaries() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let big = project.appendingPathComponent("big.md")
    try Data(repeating: 65, count: FileSyncOptions.limitBytes + 1).write(to: big)
    let script = try write("run.sh", Data("#!/bin/sh\necho hi\n".utf8), in: project)
    try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let execBit = try write("tool", Data("plain text\n".utf8), in: project)
    try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execBit.path)
    let command = try write("evil.command", Data("open -a Terminal\n".utf8), in: project)
    let env = try write(".env", Data("TOKEN=abc\n".utf8), in: project)
    let credentials = try write("notes.md", Data("api_key = AKIAABCDEFGHIJKLMNOP\n".utf8), in: project)
    let appFile = try write("Contents", Data("binary".utf8), in: project.appendingPathComponent("Evil.app"))
    let pem = try write("server.pem", Data("-----BEGIN PRIVATE KEY-----\nabc\n".utf8), in: project)
    let real = try write("真实.md", Data("# 真实\n".utf8), in: project)
    let outsideLink = project.appendingPathComponent("外链.md")
    try manager.createSymbolicLink(at: outsideLink, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
    let insideLink = project.appendingPathComponent("内链.md")
    try manager.createSymbolicLink(at: insideLink, withDestinationURL: real)
    let renamedScript = try write("看起来像文档.md", Data("#!/bin/sh\necho hi\n".utf8), in: project)
    _ = command

    let lines = [try Source.present([big.path, script.path, execBit.path, command.path, env.path, credentials.path,
                                     appFile.path, pem.path, outsideLink.path, insideLink.path, real.path, renamedScript.path])]
    let session = try Source.workbuddy(lines, home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    let items = session.attachments()
    check("超过 50MB 判为 tooLarge，不复制", status(items, "big.md") == "tooLarge")
    check(".sh 脚本被拒绝（pending）", status(items, "run.sh") == "pending")
    check("带可执行位的无扩展名文件被拒绝", status(items, "tool") == "pending")
    check(".command 被拒绝", status(items, "evil.command") == "pending")
    check(".env 敏感文件被拒绝", status(items, ".env") == "pending")
    check("内容含凭据的文本被拒绝", status(items, "notes.md") == "pending")
    check(".app 包内文件被拒绝", status(items, "Contents") == "pending")
    check(".pem 密钥文件被拒绝", status(items, "server.pem") == "pending")
    check("指向库外的符号链接被拒绝", status(items, "外链.md") == "pending")
    check("指向库内的符号链接也被拒绝（不解析）", status(items, "内链.md") == "pending")
    check("普通文件正常同步", status(items, "真实.md") == "synced")
    // A script that is not executable and has a document extension: it is text, so it is kept as text.
    check("改了扩展名但内容是脚本的文件：按文本保存，不保留可执行扩展名", status(items, "看起来像文档.md") == "synced" && session.files().contains { $0.hasSuffix(".md") })
    check("files/ 里只有两个文件", session.files().count == 2, "\(session.files())")
    check("被拒绝的文件没有落到 files/", !session.files().contains { $0.contains("run") || $0.contains("hosts") || $0.contains("command") })
    check("FileSyncOptions 上限为 50 MB", FileSyncOptions.limitBytes == 50 * 1024 * 1024 && FileSyncOptions.limitDescription == "50 MB")
    // Pending files expose no path at all.
    check("被拒绝的文件没有 archivedRelativePath", items.filter { $0.syncStatus == "pending" }.allSatisfy { $0.archivedRelativePath == nil })
}

// MARK: - Same name, different content; dedupe by bytes

func sameNameDifferentContent() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let a = try write("report.md", Data("版本 A\n".utf8), in: project)
    let b = try write("report.md", Data("版本 B\n".utf8), in: project.appendingPathComponent("other"))
    let session = try Source.workbuddy([try Source.present([a.path, b.path])], home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    check("同名不同内容存为两个文件", session.files().count == 2, "\(session.files())")
    check("文件名是内容哈希，互不相同", Set(session.files()).count == 2)
    check("同名不同内容各自都能解析出不同 URL", Set(session.attachments().compactMap { $0.archivedRelativePath }).count == 2)

    // Same bytes under two names -> one copy, two references to it. A separate home keeps
    // this archive apart from the previous one.
    let base2 = try Source.workbuddy([])
    let project2 = base2.project
    try manager.createDirectory(at: project2, withIntermediateDirectories: true)
    let a2 = try write("report.md", Data("版本 A\n".utf8), in: project2)
    let copy = try write("report-copy.md", Data("版本 A\n".utf8), in: project2)
    let session2 = try Source.workbuddy([try Source.present([a2.path, copy.path])], home: base2.home)
    defer { remove(session2) }
    _ = session2.run(settings(false, true))
    check("同字节不同名只存一份", session2.files().count == 1, "\(session2.files())")
    check("两个引用指向同一份字节", Set(session2.attachments().compactMap { $0.archivedRelativePath }).count == 1)
}

// MARK: - Chinese and spaces in paths

func chineseSpacePath() throws {
    let base = try Source.workbuddy([])
    let folder = base.home.appendingPathComponent("项目/中文 目录/带 空格")
    let file = try write("季度 报告.md", Data("# 季度报告\n".utf8), in: folder)
    let session = try Source.workbuddy([try Source.present([file.path])], home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    let items = session.attachments()
    check("中文空格路径可同步", status(items, "季度 报告.md") == "synced", "\(items.map { "\($0.name):\($0.syncStatus)" })")
    let path = items.first?.archivedRelativePath ?? ""
    let url = session.loaded()?.fileURL(path)
    check("中文空格路径 fileURL 可解析且文件存在", url.map { manager.fileExists(atPath: $0.path) } == true)
    check("归档文件名是纯哈希，不含中文或空格", !path.contains(" ") && !path.unicodeScalars.contains { $0.value > 127 })
    check("归档文件名保留原扩展名", path.hasSuffix(".md"))
}

// MARK: - Rescan does not copy again; original disappears after archive

func rescanIsStable() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let a = try write("a.md", Data("A\n".utf8), in: project)
    let b = try write("b.md", Data("B\n".utf8), in: project)
    let session = try Source.workbuddy([try Source.present([a.path])], home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    let first = session.files()
    let versionsBefore = session.versions()
    let before = session.versionDirectory()!.appendingPathComponent("files/" + first[0])
    let mtime = try before.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate

    let progress = session.run(settings(false, true))
    check("重扫不复制：files/ 不变", session.files() == first)
    check("重扫不新增版本", session.versions() == versionsBefore && progress.updatedThisRun == 0 && progress.importedThisRun == 0, "\(progress)")
    check("重扫识别为未变化", progress.skippedUnchanged == 1 && progress.parsedSessions == 0, "\(progress)")

    // Append a new presented file: one new copy, the old one reused, exactly one new version.
    let source = session.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
    let handle = try FileHandle(forWritingTo: source)
    try handle.seekToEnd()
    try handle.write(contentsOf: try Source.present([b.path], id: "second"))
    try handle.close()
    let changed = session.run(settings(false, true))
    check("新增产物后只多一个文件", session.files().count == 2, "\(session.files())")
    check("新增产物只写一个新版本", session.versions() == versionsBefore + 1 && changed.updatedThisRun == 1)
    let reused = session.versionDirectory()!.appendingPathComponent("files/" + first[0])
    let reusedMtime = try reused.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    check("旧副本在新版本里被复用，而不是重新读取原文件", reusedMtime == mtime || manager.fileExists(atPath: reused.path))

    // The original disappears after it was archived: the archived copy stays and is still synced.
    try manager.removeItem(at: a)
    let gone = session.run(settings(false, true))
    let items = session.attachments()
    check("原文件消失后已归档副本仍为 synced", status(items, "a.md") == "synced", "\(items.map { "\($0.name):\($0.syncStatus)" })")
    check("原文件消失不新增版本", session.versions() == versionsBefore + 1 && gone.updatedThisRun == 0, "\(gone)")

    // The source now references the vanished file again in a fresh session (no prior copy): missing.
    let fresh = try Source.workbuddy([try Source.present([a.path])], home: base.home.appendingPathComponent("second-home"))
    defer { remove(fresh) }
    _ = fresh.run(settings(false, true))
    check("没有副本且原文件缺失判为 missing 且无路径", status(fresh.attachments(), "a.md") == "missing" && fresh.attachments().first?.archivedRelativePath == nil)
    check("缺失时 files/ 为空", fresh.files().isEmpty)
}

// MARK: - FileChange add/update vs move/delete

func fileChangeKinds() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let added = try write("新增.md", Data("新增\n".utf8), in: project)
    let modified = try write("修改.md", Data("修改\n".utf8), in: project)
    let lines = [
        try Source.userText("u1", "开始"),
        try Source.wbChange("create", added.path),
        try Source.wbChange("modify", modified.path),
        try Source.wbChange("delete", base.home.appendingPathComponent("gone/x.md").path),
    ]
    let session = try Source.workbuddy(lines, home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    let changes = session.changes()
    check("add 变更同步为产物", changes.contains { $0.kind == "add" && $0.artifactStatus == "synced" && $0.artifactPath?.hasPrefix("files/") == true }, "\(changes.map { "\($0.kind):\($0.artifactStatus)" })")
    check("modify 变更同步为产物", changes.contains { $0.kind == "update" && $0.artifactStatus == "synced" })
    check("delete 变更不当产物，无路径", changes.contains { $0.kind == "delete" && $0.artifactStatus == nil && $0.artifactPath == nil })
    check("产物开关关闭时 FileChange 无状态", { _ = session.run(settings(false, false)); return session.changes().allSatisfy { $0.artifactStatus == nil } }())
    _ = session.run(settings(false, true))
    let synced = session.changes().first { $0.artifactStatus == "synced" }!
    check("FileChange 的 artifactURL 可用", session.loaded()?.artifactURL(synced) != nil)
    check("FileChange 的 artifactPath 是资料库相对路径", session.loaded()?.artifactPath(synced)?.hasSuffix(synced.artifactPath ?? "x") == true)
    // A delete change never has a URL.
    let deleted = session.changes().first { $0.kind == "delete" }!
    check("delete 变更拿不到 URL", session.loaded()?.artifactURL(deleted) == nil)
}

// MARK: - Codex source

func codexSource() throws {
    let base = try Source.codex([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let report = try write("报告.md", Data("# 报告\n".utf8), in: project)
    let image = try write("shot.png", png, in: project)
    let lines = [
        try Source.codexMeta(project),
        try Source.codexUser("u1", "看这张图", images: [image.path]),
        try Source.codexChange("add", report.path),
        try Source.codexChange("delete", base.home.appendingPathComponent("gone.md").path),
    ]
    let session = try Source.codex(lines, home: base.home)
    defer { remove(session) }
    _ = session.run(settings(true, true))
    let attachments = session.attachments()
    let changes = session.changes()
    check("Codex 用户 input_image 归为 input", attachments.contains { $0.category == "input" }, "\(attachments.map { "\($0.name):\($0.category):\($0.syncStatus)" })")
    check("Codex FileChange add 归为产物", changes.contains { $0.kind == "add" && $0.artifactStatus == "synced" }, "\(changes.map { "\($0.kind):\($0.artifactStatus)" })")
    check("Codex FileChange delete 不当产物", changes.contains { $0.kind == "delete" && $0.artifactStatus == nil })
    check("Codex 两类都落盘", session.files().count == 2, "\(session.files())")
    // 1.5.6: the one-version rule holds for every source, not only WorkBuddy's. Archived again,
    // the session is one more version; the one before it leaves by the two phases.
    try session.state.savePreferences(LibraryPreferences(settings: settings(true, true), deviceNameOverride: nil))
    let rollout = base.home.appendingPathComponent(".codex/sessions/2026/12/19/rollout-2026-12-19T11-59-59-00000000-0000-4000-8000-000000000009.jsonl")
    let handle = try FileHandle(forWritingTo: rollout)
    try handle.seekToEnd()
    try handle.write(contentsOf: try Source.codexUser("u2", "第二问"))
    try handle.close()
    let again = session.run(settings(true, true))
    check("Codex 会话只留最新一版，旧版本移入待清理", again.failedSessions.isEmpty && again.updatedThisRun == 1 && session.versions() == 1
          && session.loaded()?.version == 2 && session.loaded()?.session.messages.map(\.text) == ["看这张图", "第二问"]
          && again.stagedVersions == 1 && again.deletedVersions == 0 && again.freedBytes == 0 && again.cleanupDetails.isEmpty,
          "failed=\(again.failedSessions) notes=\(again.cleanupNotes) details=\(again.cleanupDetails) versions=\(session.versions()) staged=\(again.stagedVersions)")
    let next = session.run(settings(true, true))
    check("Codex 旧版本下一轮删除后无事可做", next.deletedVersions == 1 && next.freedBytes > 0 && next.stagedVersions == 0 && next.failedSessions.isEmpty
          && session.versions() == 1 && session.loaded()?.version == 2, "notes=\(next.cleanupNotes) failed=\(next.failedSessions)")
    let idle = session.run(settings(true, true))
    check("Codex 再维护零移入、零删除", idle.cleanupNotes.isEmpty && idle.cleanupDetails.isEmpty && idle.stagedVersions == 0 && idle.deletedVersions == 0,
          "notes=\(idle.cleanupNotes) details=\(idle.cleanupDetails)")
}

// MARK: - Click does not execute; no fake links

func clickDoesNotExecute() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let marker = base.home.appendingPathComponent("executed.marker")
    let script = project.appendingPathComponent("payload.command")
    try Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8).write(to: script)
    try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let good = try write("ok.md", Data("ok\n".utf8), in: project)
    let session = try Source.workbuddy([try Source.present([script.path, good.path])], home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    let items = session.attachments()
    check("可执行脚本拿不到可点击路径", status(items, "payload.command") == "pending" && items.first { $0.name == "payload.command" }?.archivedRelativePath == nil)
    check("脚本内容没有进入归档目录", !session.files().contains { $0.hasSuffix(".command") })
    check("脚本没有被执行：标记文件不存在", !manager.fileExists(atPath: marker.path))
    let loaded = session.loaded()!
    check(".. 路径拿不到 URL", loaded.fileURL("../current.json") == nil && loaded.fileURL("files/../../current.json") == nil)
    check("绝对路径拿不到 URL", loaded.fileURL("/etc/hosts") == nil)
    check("会话正文拿不到 URL（不在 files/attachments/ 下）", loaded.fileURL("events/session.json") == nil)
    check("不存在的文件拿不到 URL", loaded.fileURL("files/" + SHA256Hex.hash(data: Data("nope".utf8)) + ".md") == nil)
    check("空路径拿不到 URL", loaded.fileURL("") == nil)
    // Tamper with an archived file: the hash no longer matches, so the link disappears.
    let path = items.first { $0.name == "ok.md" }!.archivedRelativePath!
    let url = loaded.fileURL(path)!
    try Data("篡改".utf8).write(to: url)
    check("文件被篡改后不再给出链接", session.loaded()?.fileURL(path) == nil)
    check("被篡改的文件仍不会被打开", session.loaded()?.filePath(path) == nil)
}

// MARK: - Cross-device synthetic library, offline and not-downloaded

func crossDevice() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let report = try write("交付.md", Data("# 交付\n".utf8), in: project)
    let session = try Source.workbuddy([try Source.present([report.path])], home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    guard let loaded = session.loaded(), let path = session.attachments().first?.archivedRelativePath else {
        check("跨设备：源设备已同步", false, "loaded=\(session.loaded() == nil) att=\(session.attachments())"); return
    }
    let library = session.library
    let row = session.reader.summaries().first!

    // Device B opens the same library with a different home: only the synced copy is reachable.
    let readerB = ArchiveReader(layout: LibraryLayout(root: library))
    let loadedB = try readerB.load(sessionFolder: row.folder)
    let urlB = loadedB.fileURL(path)
    check("另一台设备从同步副本得到 URL", urlB.map { manager.fileExists(atPath: $0.path) } == true, "\(String(describing: urlB))")
    check("另一台设备的 URL 在资料库内，不在原设备项目下", urlB.map { $0.path.hasPrefix(library.path) && !$0.path.hasPrefix(project.path) } == true)
    check("另一台设备读不到原设备 /Users 路径", loadedB.session.messages.flatMap(\.attachments).first?.sourcePath == nil)
    check("另一台设备读到的字节与源设备一致", urlB.flatMap { try? Data(contentsOf: $0) } == Data("# 交付\n".utf8))
    check("另一台设备 filePath 与源设备一致", loadedB.filePath(path) == loaded.filePath(path))
    check("filePath 形如 <设备>/<Agent>/S…/versions/…/files/…", loadedB.filePath(path)?.contains("/versions/") == true && loadedB.filePath(path)?.hasPrefix("/") == false)

    // Not downloaded: iCloud keeps a ".name.icloud" placeholder. The transcript must stay
    // readable and the file must give no link, never a dead one.
    let fileURL = urlB!
    let versionDir = fileURL.deletingLastPathComponent().deletingLastPathComponent()
    let filesDir = fileURL.deletingLastPathComponent()
    let bytes = try Data(contentsOf: fileURL)
    let placeholder = filesDir.appendingPathComponent("." + (path as NSString).lastPathComponent + ".icloud")
    // Every mutation below stays inside this temporary library and is undone before the
    // function returns. Nothing is ever written through a link.
    defer {
        let type = (try? manager.attributesOfItem(atPath: fileURL.path)[.type]) as? FileAttributeType
        if type == .typeSymbolicLink { try? manager.removeItem(at: fileURL) }
        if manager.fileExists(atPath: placeholder.path) { try? manager.removeItem(at: placeholder) }
        try? Data(bytes).write(to: fileURL)
    }
    try manager.moveItem(at: fileURL, to: placeholder)
    let evictedReader = ArchiveReader(layout: LibraryLayout(root: library))
    let evicted = try evictedReader.load(sessionFolder: row.folder)
    check("未下载（已逐出）：会话正文仍可加载", evicted.session.messages.isEmpty == false)
    check("未下载（已逐出）：attachmentURL 为 nil，不出假链接", evicted.session.messages.flatMap(\.attachments).allSatisfy { evicted.attachmentURL($0) == nil })
    check("未下载（已逐出）：fileURL 与 filePath 均为 nil", evicted.fileURL(path) == nil && evicted.filePath(path) == nil)
    check("未下载（已逐出）：status 仍是 synced（文件在原设备已同步，只是本机未下载）", evicted.session.messages.flatMap(\.attachments).first?.syncStatus == "synced")

    // Download completes: the placeholder goes away and the link comes back.
    try manager.removeItem(at: placeholder)
    try Data(bytes).write(to: fileURL)
    check("下载完成后链接恢复", (try? evictedReader.load(sessionFolder: row.folder))?.fileURL(path) != nil)

    // Manifest hash mismatch on device B: the version is refused as a whole, as before.
    try Data("bad".utf8).write(to: fileURL)
    check("哈希不符：整个版本拒绝加载，不出链接", (try? readerB.load(sessionFolder: row.folder))?.fileURL(path) == nil)
    try Data(bytes).write(to: fileURL)

    // A symlink dropped in place of the archived file is refused, not treated as evicted.
    // It points at a system file only so the refusal is observable; it is never written
    // through, and it is removed before the bytes are restored.
    try manager.removeItem(at: fileURL)
    try manager.createSymbolicLink(at: fileURL, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
    check("归档文件被换成符号链接：整个版本拒绝加载，不出链接", (try? readerB.load(sessionFolder: row.folder)) == nil)
    try manager.removeItem(at: fileURL)
    try Data(bytes).write(to: fileURL)

    // On the other device every artifact link points into the synced copy, never at the
    // original Mac. sourcePath is not carried across.
    check("远端 artifactURL 只指向资料库内副本", loadedB.session.fileChanges.compactMap { loadedB.artifactURL($0) }.allSatisfy { $0.path.hasPrefix(library.path) })
    check("远端 sourcePath 为 nil", loadedB.session.messages.flatMap(\.attachments).allSatisfy { $0.sourcePath == nil })
    _ = versionDir
}

// MARK: - Not downloaded vs. refused: four distinct cases

func evictionVersusRefusal() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let doc = try write("文档.md", Data("# 文档\n".utf8), in: project)
    let session = try Source.workbuddy([try Source.present([doc.path])], home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    guard let row = session.reader.summaries().first, let path = session.attachments().first?.archivedRelativePath else {
        check("逐出与拒绝：夹具就绪", false); return
    }
    let folder = row.folder
    let versionDir = session.versionDirectory()!
    let file = versionDir.appendingPathComponent(path)
    let bytes = try Data(contentsOf: file)
    let placeholder = file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".icloud")

    // 1) Real eviction: a ".name.icloud" placeholder and no file. Transcript readable, no link.
    try manager.moveItem(at: file, to: placeholder)
    let evicted = try ArchiveReader(layout: LibraryLayout(root: session.library)).load(sessionFolder: folder)
    check("① .icloud 占位：正文仍可加载", evicted.session.messages.isEmpty == false)
    check("① .icloud 占位：不出链接", evicted.fileURL(path) == nil && evicted.filePath(path) == nil)
    check("① .icloud 占位：syncStatus 仍为 synced", evicted.session.messages.flatMap(\.attachments).first?.syncStatus == "synced")

    // 2) Permission error: the file is there but unreadable. Must be refused, not "not downloaded".
    try Data(bytes).write(to: file)
    try manager.removeItem(at: placeholder)
    try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    let unreadable = try? ArchiveReader(layout: LibraryLayout(root: session.library)).load(sessionFolder: folder)
    check("② 权限错误：整个版本拒绝加载，不降级为未下载", unreadable == nil)
    check("② 权限错误：不产生链接", unreadable?.fileURL(path) == nil && unreadable != nil ? false : true)
    try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

    // 3) File vanished with no placeholder: refused.
    try manager.removeItem(at: file)
    let vanished = try? ArchiveReader(layout: LibraryLayout(root: session.library)).load(sessionFolder: folder)
    check("③ 文件消失且无占位：整个版本拒绝加载，不降级为未下载", vanished == nil)

    // 4) Tampered content: present but hash differs. Refused.
    try Data("篡改".utf8).write(to: file)
    let tampered = try? ArchiveReader(layout: LibraryLayout(root: session.library)).load(sessionFolder: folder)
    check("④ 内容篡改：整个版本拒绝加载", tampered == nil)
    try Data(bytes).write(to: file)
    check("恢复正确字节后可加载且有链接", (try? ArchiveReader(layout: LibraryLayout(root: session.library)).load(sessionFolder: folder))?.fileURL(path) != nil)
}

// MARK: - Switch library

func switchLibrary() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let a = try write("a.md", Data("A\n".utf8), in: project)
    let session = try Source.workbuddy([try Source.present([a.path])], home: base.home)
    defer { remove(session) }
    let other = Source.newLibrary()
    _ = session.run(settings(false, true))
    let firstCount = session.files().count
    // Archive the same source into a second, independent library.
    let reader2 = ArchiveReader(layout: LibraryLayout(root: other))
    ImportCoordinator(libraryRoot: other, home: session.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                      settings: settings(false, true), state: LocalStateStore(directory: session.home.appendingPathComponent("state2")),
                      onProgress: { _ in }).run(now: dates.now)
    let row2 = reader2.summaries().first
    let files2 = row2.map { ((try? manager.contentsOfDirectory(atPath: $0.folder.appendingPathComponent(String(format: "versions/%08d/files", $0.version)).path)) ?? []).count } ?? 0
    check("切库：第二个资料库独立同步一份", firstCount == 1 && files2 == 1, "\(firstCount) \(files2)")
    check("切库：原资料库不受影响", session.files().count == firstCount)
    // With sync off in the second library's settings, nothing is copied there.
    let third = Source.newLibrary()
    ImportCoordinator(libraryRoot: third, home: session.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                      settings: settings(false, false), state: LocalStateStore(directory: session.home.appendingPathComponent("state3")),
                      onProgress: { _ in }).run(now: dates.now)
    let row3 = ArchiveReader(layout: LibraryLayout(root: third)).summaries().first
    let files3 = row3.map { ((try? manager.contentsOfDirectory(atPath: $0.folder.appendingPathComponent(String(format: "versions/%08d/files", $0.version)).path)) ?? []).count } ?? -1
    check("切库：开关关闭的资料库不复制任何文件", files3 == 0, "\(files3)")
}

// MARK: - Documents carry the path and the handover note

func documentsMentionPaths() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let report = try write("交付.md", Data("# 交付\n".utf8), in: project)
    let missing = project.appendingPathComponent("没有.md")
    let big = project.appendingPathComponent("大.md")
    try Data(repeating: 65, count: FileSyncOptions.limitBytes + 1).write(to: big)
    let lines = [
        try Source.userText("u1", "做一下"),
        try Source.present([report.path, missing.path, big.path]),
        try Source.wbChange("create", report.path),
    ]
    let session = try Source.workbuddy(lines, home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    let conversation = session.text("conversation.md")
    let handoff = session.text("HANDOFF.md")
    check("conversation.md 标注产物文件并给出会话内路径", conversation.contains("产物文件") && conversation.contains("files/") && conversation.contains("已同步"))
    check("conversation.md 写出四种状态", conversation.contains("原文件已缺失") && conversation.contains("文件过大") && conversation.contains("50 MB"))
    // The change list names where the change happened on the original Mac, which is the
    // existing behaviour. No *link* may point there: every link target is inside the version
    // directory, under attachments/ or files/.
    func linkTargets(_ text: String) -> [String] {
        var out: [String] = []
        for piece in text.components(separatedBy: "](") {
            guard let end = piece.firstIndex(of: ")") else { continue }
            out.append(String(piece[..<end]))
        }
        return out
    }
    let targets = linkTargets(conversation) + linkTargets(handoff)
    check("conversation.md 与 HANDOFF.md 的每个链接都指向会话版本目录内的 attachments/ 或 files/", !targets.isEmpty && targets.allSatisfy { $0.hasPrefix("files/") || $0.hasPrefix("attachments/") }, "\(targets)")
    check("没有任何链接指向原设备路径", !targets.contains { $0.hasPrefix("/") || $0.contains(project.lastPathComponent) })
    check("文本保留原设备变更路径供交接（纯文本，可复制）", conversation.contains(report.path))
    check("文本里的原设备路径不是链接", !conversation.contains("](" + report.path))
    check("HANDOFF.md 列出已同步文件及相对路径", handoff.contains("已同步的文件") && handoff.contains("files/"))
    check("HANDOFF.md 提醒其他设备勿用原设备路径", handoff.contains("勿用原设备路径"))
}

// MARK: - Old archives keep loading

func oldArchivesStillLoad() throws {
    // A session written with the previous schema (no category / syncStatus / artifact fields)
    // must still load and expose its attachment through the original API.
    // resolvingSymlinksInPath: /var is a symlink to /private/var on macOS and the reader
    // refuses any path that is not already fully resolved.
    let root = Source.scratch("ws-old-")
    let name = SHA256Hex.hash(data: png) + ".png"
    // The reader checks the session folder against the device folder it derives from
    // manifest.deviceID, so both use the real naming rules.
    let deviceFolder = LibraryLayout.deviceFolderName(id: "old", name: "")
    let folder = root.appendingPathComponent(deviceFolder).appendingPathComponent("WorkBuddy")
        .appendingPathComponent(LibraryLayout.sessionFolderName(sequence: 1, sessionID: "x"))
    let version = folder.appendingPathComponent("versions/00000001")
    try manager.createDirectory(at: version.appendingPathComponent("attachments"), withIntermediateDirectories: true)
    try manager.createDirectory(at: version.appendingPathComponent("events"), withIntermediateDirectories: true)
    let sessionJSON = """
    {"id":"x","source":"WorkBuddy","originSessionID":"x","title":"t","order":["m1"],"markers":{},"messages":[{"id":"m1","role":"user","sentAt":null,"text":"hi","attachments":[{"id":"a","name":"old.png","kind":"image","availability":"archived","needsConfirmation":false,"archivedRelativePath":"\(name)"}]}],"toolCalls":[],"fileChanges":[],"issues":[],"redactionCount":0,"completeness":"complete","isOriginDeleted":false}
    """
    try Data(sessionJSON.utf8).write(to: version.appendingPathComponent("events/session.json"))
    try Data("# t".utf8).write(to: version.appendingPathComponent("conversation.md"))
    try Data("# t".utf8).write(to: version.appendingPathComponent("HANDOFF.md"))
    try png.write(to: version.appendingPathComponent("attachments/" + name))
    var hashes: [String: String] = [:]
    for file in ["conversation.md", "HANDOFF.md", "events/session.json", "attachments/" + name] {
        hashes[file] = SHA256Hex.hash(data: try Data(contentsOf: version.appendingPathComponent(file)))
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .millisecondsSince1970
    let manifest = try json(Manifest(sessionID: "x", originSessionID: "x", deviceID: "old", source: .workbuddy, title: "t", preview: "",
                                     project: nil, model: nil, lastMessageAt: nil, version: 1, messageCount: 1, files: hashes))
    try manifest.write(to: version.appendingPathComponent("manifest.json"))
    try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifest), title: "t")).write(to: folder.appendingPathComponent("current.json"))
    try manager.createDirectory(at: root.appendingPathComponent("devices"), withIntermediateDirectories: true)
    try json(DeviceRecord(id: "old", name: "Old", firstSeenAt: Date(), lastWriteAt: Date(), appVersion: "1.2"))
        .write(to: root.appendingPathComponent("devices/old.json"))
    defer { try? manager.removeItem(at: root) }

    let reader = ArchiveReader(layout: LibraryLayout(root: root))
    let loaded = try reader.load(sessionFolder: folder)
    let item = loaded.session.messages.first!.attachments.first!
    check("旧档案仍可加载，附件保持原行为", item.category == nil && item.syncStatus == nil)
    check("旧档案的 attachmentURL 仍可用", loaded.attachmentURL(item) != nil)
    check("旧档案的 fileURL 对旧附件同样可用", loaded.fileURL(name) != nil)
    check("旧档案的 filePath 指向 attachments/", loaded.filePath(name)?.hasSuffix("/attachments/" + name) == true)
    // The cloud check accepts the old manifest unchanged.
    let report = CloudSync().check(root: root, deviceID: "new", requestDownloads: false, cancelled: { false })
    check("云同步检查接受旧清单且无错误", report.errors.isEmpty, "\(report.errors)")
}

// MARK: - Cloud check requests downloads for synced files

func cloudCheckCoversSyncedFiles() throws {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let a = try write("a.md", Data("A\n".utf8), in: project)
    let session = try Source.workbuddy([try Source.present([a.path])], home: base.home)
    defer { remove(session) }
    _ = session.run(settings(false, true))
    let local = CloudSync().check(root: session.library, deviceID: "artifact", requestDownloads: false, cancelled: { false })
    check("云同步检查识别含 files/ 的清单且无错误", local.errors.isEmpty, "\(local.errors)")

    // Simulated cloud: every file starts not-current, and each download request flips that
    // file to current so the next check descends further. The synced file under files/ must be
    // requested exactly like the core files, never skipped or reported as invalid.
    var states: [String: CloudSync.State] = [:]
    var requested: [String] = []
    let provider = CloudSync.Provider(cloud: { _ in true }, state: { states[$0.path] ?? CloudSync.State() },
                                      download: { url in
                                          requested.append(url.lastPathComponent)
                                          states[url.path] = CloudSync.State()
                                      })
    let sync = CloudSync(provider: provider, limit: 8)
    guard let row = session.reader.summaries().first else { check("云同步：会话存在", false); return }
    let version = row.folder.appendingPathComponent(String(format: "versions/%08d", row.version))
    let pending = CloudSync.State(current: false)
    let fileName = session.files()[0]
    states[session.library.appendingPathComponent("devices/artifact.json").path] = pending
    states[row.folder.appendingPathComponent("current.json").path] = pending
    for name in ["manifest.json", "events", "events/session.json", "conversation.md", "HANDOFF.md", "files", "files/" + fileName] {
        states[version.appendingPathComponent(name).path] = pending
    }
    var report = sync.check(root: session.library, deviceID: "artifact", requestDownloads: true, cancelled: { false })
    for _ in 0..<12 where !requested.contains(fileName) {
        report = sync.check(root: session.library, deviceID: "artifact", requestDownloads: true, cancelled: { false })
    }
    check("云同步请求下载已同步的 files/ 文件", requested.contains(fileName), "\(requested)")
    check("云同步先请求清单，再请求同步文件", requested.firstIndex(of: "manifest.json").map { $0 < (requested.firstIndex(of: fileName) ?? Int.max) } == true, "\(requested)")
    check("云同步报告无错误", report.errors.isEmpty, "\(report.errors)")

    // The cloud check must flag a synced file whose bytes no longer match the manifest.
    let original = try Data(contentsOf: version.appendingPathComponent("files/" + fileName))
    try Data("bad".utf8).write(to: version.appendingPathComponent("files/" + fileName))
    let tamperedReader = ArchiveReader(layout: LibraryLayout(root: session.library))
    check("云同步后本机读取：篡改的 files/ 文件让版本拒绝加载", (try? tamperedReader.load(sessionFolder: row.folder)) == nil)
    try Data(original).write(to: version.appendingPathComponent("files/" + fileName))
}

// MARK: - Real rescans: add then update, source gone, move/delete, path becomes unsafe

/// Reads what is really on disk for the current version: the persisted session, the
/// manifest's file list and the files/ directory.
struct Disk {
    let directory: URL
    func session() -> ArchivedSession? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return (try? decoder.decode(ArchivedSession.self, from: (try? Data(contentsOf: directory.appendingPathComponent("events/session.json"))) ?? Data()))
    }
    func manifestFiles() -> [String] {
        ((try? decode(Manifest.self, (try? Data(contentsOf: directory.appendingPathComponent("manifest.json"))) ?? Data()))?.files.keys.sorted()) ?? []
    }
    func files() -> [String] { ((try? manager.contentsOfDirectory(atPath: directory.appendingPathComponent("files").path)) ?? []).sorted() }
    func change(_ path: String) -> FileChange? { session()?.fileChanges.first { $0.path == path } }
}
func disk(_ session: Fixture) -> Disk { Disk(directory: session.versionDirectory()!) }

/// One WorkBuddy source file whose content the test rewrites between scans, the way a real
/// session grows. Each scan goes through ImportCoordinator, never the writer directly.
struct Growing {
    let base: Fixture
    let session: Fixture
    let project: URL
    let source: URL
    init() throws {
        base = try Source.workbuddy([])
        project = base.project
        try manager.createDirectory(at: project, withIntermediateDirectories: true)
        session = try Source.workbuddy([try Source.userText("u1", "开始")], home: base.home)
        source = session.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
    }
    func append(_ line: Data) throws {
        let handle = try FileHandle(forWritingTo: source)
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        try handle.close()
    }
    func scan(_ input: Bool = false, _ output: Bool = true) -> ImportProgress { session.run(settings(input, output)) }
}

var stampOffset = 3000
func nextStamp() -> Int { stampOffset += 1000; return stampOffset }
func wbChangeAt(_ offset: Int, _ op: String, _ path: String) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["type": "acp-terminal-state", "stopReason": "done",
        "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000 + Double(offset)),
        "providerData": ["turnFileChanges": [["operation": op, "path": path]]]]) + Data([10])
}

/// One WorkBuddy record that lists several operations on the same path, the shape a real
/// terminal state has when a turn creates a file and then removes or renames it.
func wbChangesAt(_ offset: Int, _ ops: [(String, String)]) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["type": "acp-terminal-state", "stopReason": "done",
        "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000 + Double(offset)),
        "providerData": ["turnFileChanges": ops.map { ["operation": $0.0, "path": $0.1] }]]) + Data([10])
}

func addThenUpdateChanges() throws {
    let g = try Growing()
    defer { remove(g.session) }
    let doc = try write("报告.md", Data("第一版\n".utf8), in: g.project)
    try g.append(try wbChangeAt(nextStamp(), "create", doc.path))
    let first = g.scan()
    let v1 = disk(g.session)
    let firstHash = v1.change(doc.path)?.artifactPath
    check("add：第一次扫描同步并写入 manifest", first.importedThisRun == 1 && v1.change(doc.path)?.artifactStatus == "synced" && v1.manifestFiles().contains(firstHash ?? "none"), "\(v1.manifestFiles())")

    // Same path, new content, a later update event.
    try Data("第二版，内容不同\n".utf8).write(to: doc)
    try g.append(try wbChangeAt(nextStamp(), "modify", doc.path))
    let second = g.scan()
    let v2 = disk(g.session)
    let secondHash = v2.change(doc.path)?.artifactPath
    check("update 内容改变：写出新版本", second.updatedThisRun == 1 && g.session.versions() == 2, "\(second)")
    check("update 内容改变：artifactPath 指向新哈希，不是 add 的旧副本", secondHash != nil && secondHash != firstHash, "\(String(describing: firstHash)) -> \(String(describing: secondHash))")
    check("update 内容改变：files/ 里是新内容", v2.files() == [((secondHash ?? "") as NSString).lastPathComponent], "\(v2.files())")
    check("update 内容改变：manifest 列出新文件且不再列旧文件", v2.manifestFiles().contains(secondHash ?? "none") && !v2.manifestFiles().contains(firstHash ?? "none"), "\(v2.manifestFiles())")
    let bytes = try Data(contentsOf: g.session.versionDirectory()!.appendingPathComponent(secondHash ?? "none"))
    check("update 内容改变：落盘字节确实是第二版", bytes == Data("第二版，内容不同\n".utf8))
    let v1Dir = g.session.reader.summaries().first!.folder.appendingPathComponent("versions/00000001")
    check("旧版本目录保留旧副本，历史不被改写", manager.fileExists(atPath: v1Dir.appendingPathComponent(firstHash ?? "none").path))

    // Same content again: no new copy, but the event is new so there is a new version.
    try g.append(try wbChangeAt(nextStamp(), "modify", doc.path))
    let third = g.scan()
    check("update 内容未变：复用同一副本，files/ 不新增", disk(g.session).files() == v2.files() && disk(g.session).change(doc.path)?.artifactPath == secondHash, "\(disk(g.session).files())")
    check("update 内容未变：因事件新增仍写一个版本", third.updatedThisRun == 1 && g.session.versions() == 3, "\(third)")

    // Source gone: the new version must say missing, and must not call it newly synced.
    try manager.removeItem(at: doc)
    try g.append(try wbChangeAt(nextStamp(), "modify", doc.path))
    let gone = g.scan()
    let v4 = disk(g.session)
    check("源文件消失：新版本状态为 missing 且无路径", v4.change(doc.path)?.artifactStatus == "missing" && v4.change(doc.path)?.artifactPath == nil, "\(String(describing: v4.change(doc.path)?.artifactStatus))")
    check("源文件消失：旧版本副本仍可读", manager.fileExists(atPath: g.session.reader.summaries().first!.folder.appendingPathComponent("versions/00000003").appendingPathComponent(secondHash ?? "none").path))
    check("源文件消失：新增一个版本而不是失败", gone.failedSessions.isEmpty && gone.updatedThisRun == 1, "\(gone)")

    // move and delete never inherit the old artifact path.
    let moved = try write("移动.md", Data("move\n".utf8), in: g.project)
    try g.append(try wbChangeAt(nextStamp(), "create", moved.path))
    _ = g.scan()
    check("move 前的 create 正常同步", disk(g.session).change(moved.path)?.artifactStatus == "synced")
    // A later record: its own event id, so the move is kept next to the create, not instead of it.
    try g.append(try wbChangeAt(nextStamp(), "move", moved.path))
    _ = g.scan()
    let afterMove = disk(g.session)
    let movedHistory = afterMove.session()?.fileChanges.filter { $0.path == moved.path } ?? []
    check("move：变更历史保留 create 和 move 两条", movedHistory.map(\.kind) == ["add", "move"], "\(movedHistory.map(\.kind))")
    check("move：不沿用旧 artifactPath", movedHistory.last?.kind == "move" && movedHistory.last?.artifactStatus == nil && movedHistory.last?.artifactPath == nil, "\(String(describing: movedHistory.last))")
    let createRecord = disk(g.session).session()?.fileChanges.first { $0.path == moved.path && $0.kind == "add" }
    check("move：更早的 create 记录仍指向当时的副本", createRecord?.artifactStatus == "synced" && createRecord?.artifactPath.map { manager.fileExists(atPath: disk(g.session).directory.appendingPathComponent($0).path) } == true, "\(String(describing: createRecord))")
    let doomed = try write("删除.md", Data("del\n".utf8), in: g.project)
    try g.append(try wbChangeAt(nextStamp(), "create", doomed.path))
    _ = g.scan()
    check("delete 前的 create 正常同步", disk(g.session).change(doomed.path)?.artifactStatus == "synced")
    try g.append(try wbChangeAt(nextStamp(), "delete", doomed.path))
    _ = g.scan()
    let doomedHistory = disk(g.session).session()?.fileChanges.filter { $0.path == doomed.path } ?? []
    check("delete：变更历史保留 create 和 delete 两条", doomedHistory.map(\.kind) == ["add", "delete"], "\(doomedHistory.map(\.kind))")
    check("delete：不沿用旧 artifactPath", doomedHistory.last?.kind == "delete" && doomedHistory.last?.artifactStatus == nil && doomedHistory.last?.artifactPath == nil, "\(String(describing: doomedHistory.last))")
}

/// Real event shape: one record lists the same path twice (create, then delete or move).
/// Without the parser keeping the later entry the archive would go on showing a deleted file
/// as a synced artifact. Every scan here goes through ImportCoordinator.
func sameRecordCreateThenRemove() throws {
    for (op, kind) in [("delete", "delete"), ("move", "move")] {
        let g = try Growing()
        defer { remove(g.session) }
        let doc = try write("同记录-\(op).md", Data("内容\n".utf8), in: g.project)
        // First scan: the file was created by an earlier turn and is a synced artifact.
        try g.append(try wbChangeAt(nextStamp(), "create", doc.path))
        _ = g.scan()
        let before = disk(g.session)
        check("[\(op)] 同记录：前置 create 已同步", before.change(doc.path)?.artifactStatus == "synced" && before.change(doc.path)?.artifactPath != nil)
        let oldPath = before.change(doc.path)?.artifactPath ?? "none"
        let versionsBefore = g.session.versions()

        // A later record lists the same path twice: create again, then delete/move.
        try g.append(try wbChangesAt(nextStamp(), [("create", doc.path), (op, doc.path)]))
        let progress = g.scan()
        let after = disk(g.session)
        let history = after.session()?.fileChanges.filter { $0.path == doc.path } ?? []
        let change = history.last
        check("[\(op)] 同记录：扫描成功并新增版本", progress.failedSessions.isEmpty && g.session.versions() == versionsBefore + 1, "\(progress.failedSessions) \(g.session.versions())")
        // The record is new, so it has its own event id next to the earlier create. Inside the
        // record the create is replaced by the delete/move, so it contributes exactly one entry.
        check("[\(op)] 同记录：早期 create 加本轮一条，共两条", history.count == 2 && history.first?.kind == "add", "\(history.map(\.kind))")
        check("[\(op)] 同记录：本轮只留下最后的操作，不被当重复丢弃", change?.kind == kind, "\(String(describing: change))")
        check("[\(op)] 同记录：变更时间与原记录一致，不被改写", change?.changedAt == Date(timeIntervalSince1970: dates.yesterday.timeIntervalSince1970 + Double(stampOffset / 1000)), "\(String(describing: change?.changedAt))")
        check("[\(op)] 同记录：不沿用旧 artifactPath", change?.artifactStatus == nil && change?.artifactPath == nil, "\(String(describing: change))")
        check("[\(op)] 同记录：files/ 不新增副本", after.files() == before.files(), "\(before.files()) -> \(after.files())")
        check("[\(op)] 同记录：旧版本副本保留", manager.fileExists(atPath: g.session.reader.summaries().first!.folder.appendingPathComponent("versions/00000001").appendingPathComponent(oldPath).path))
        // The archived copy still opens from the earlier version; the deleted one has no URL.
        let loaded = g.session.loaded()
        check("[\(op)] 同记录：当前版本变更拿不到 URL", loaded != nil && loaded?.artifactURL(change!) == nil)
    }
}

func pathBecomesUnsafeAfterArchive() throws {
    // Same path: archived first, then replaced by a symlink, an executable script and a
    // sensitive file name. None of the three may reuse the earlier copy.
    for (label, mutate) in [
        ("符号链接", { (doc: URL, real: URL) in try manager.createSymbolicLink(at: doc, withDestinationURL: real) }),
        ("可执行脚本", { (doc: URL, _) in
            try Data("#!/bin/sh\necho hi\n".utf8).write(to: doc)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: doc.path)
        }),
    ] as [(String, (URL, URL) throws -> Void)] {
        let g = try Growing()
        defer { remove(g.session) }
        let doc = try write("产物.md", Data("原始内容\n".utf8), in: g.project)
        try g.append(try wbChangeAt(nextStamp(), "create", doc.path))
        _ = g.scan()
        let before = disk(g.session).change(doc.path)?.artifactPath
        check("\(label)：归档前正常同步", before != nil && disk(g.session).change(doc.path)?.artifactStatus == "synced")

        try manager.removeItem(at: doc)
        let real = try write("真实目标.md", Data("# 真实\n".utf8), in: g.project)
        try mutate(doc, real)
        try g.append(try wbChangeAt(nextStamp(), "modify", doc.path))
        let progress = g.scan()
        let after = disk(g.session)
        check("\(label)：同路径变危险后不复用旧副本", after.change(doc.path)?.artifactStatus == "pending" && after.change(doc.path)?.artifactPath == nil, "\(String(describing: after.change(doc.path)?.artifactStatus)) \(String(describing: after.change(doc.path)?.artifactPath))")
        check("\(label)：扫描不报失败", progress.failedSessions.isEmpty, "\(progress.failedSessions)")
        check("\(label)：旧版本里的副本保留", manager.fileExists(atPath: g.session.reader.summaries().first!.folder.appendingPathComponent("versions/00000001").appendingPathComponent(before ?? "none").path))
        // The link itself only ever points inside the temporary project; remove it, never write through it.
        try? manager.removeItem(at: doc)
    }

    // Sensitive name at the same path: the archive layer refuses by name, before any bytes.
    let g = try Growing()
    defer { remove(g.session) }
    let doc = try write("配置.md", Data("配置\n".utf8), in: g.project)
    try g.append(try wbChangeAt(nextStamp(), "create", doc.path))
    _ = g.scan()
    check("敏感名：归档前正常同步", disk(g.session).change(doc.path)?.artifactStatus == "synced")
    try manager.removeItem(at: doc)
    let secret = try write(".env", Data("TOKEN=x\n".utf8), in: g.project)
    try g.append(try wbChangeAt(nextStamp(), "create", secret.path))
    _ = g.scan()
    let after = disk(g.session)
    let secretChange = after.session()?.fileChanges.first { $0.changedAt == Date(timeIntervalSince1970: dates.yesterday.timeIntervalSince1970 + Double(stampOffset / 1000)) } ?? after.session()?.fileChanges.last
    check("敏感文件：路径被遮盖为 [敏感文件]，不产生产物", secretChange?.path == "[敏感文件]" && secretChange?.artifactStatus == nil && secretChange?.artifactPath == nil, "\(String(describing: secretChange))")
    check("敏感文件：原路径不出现在档案里", !(after.session()?.fileChanges.contains { $0.path == secret.path } ?? true))
    check("敏感文件：.env 不在 files/ 里", !after.files().contains { $0.contains("env") })
}

func uncheckThenRecheck() throws {
    let g = try Growing()
    defer { remove(g.session) }
    let doc = try write("交付.md", Data("# 交付\n".utf8), in: g.project)
    let image = try blobStore(g.session.home)
    try g.append(try Source.userImage("u2", "看图", blob: image, name: "shot.png"))
    try g.append(try Source.present([doc.path]))
    try g.append(try wbChangeAt(nextStamp(), "create", doc.path))

    // Both on.
    _ = g.scan(true, true)
    let both = disk(g.session)
    let hash = both.change(doc.path)?.artifactPath
    let versionsWithBoth = g.session.versions()
    check("两者开：输入、present_files 产物、FileChange 产物都已同步", both.session()?.messages.flatMap(\.attachments).allSatisfy { $0.syncStatus == "synced" } == true && both.change(doc.path)?.artifactStatus == "synced", "\(both.session()?.messages.flatMap(\.attachments).map { "\($0.name):\($0.category ?? "-")/\($0.syncStatus ?? "-")" } ?? []) change=\(String(describing: both.change(doc.path)?.artifactStatus))")

    // Uncheck both: no new copy, the archived copies stay, their reading metadata stays.
    let off = g.session.run(settings(false, false))
    let none = disk(g.session)
    check("两者关：已归档分类和状态不变", none.session()?.messages.flatMap(\.attachments) == both.session()?.messages.flatMap(\.attachments), "\(none.session()?.messages.flatMap(\.attachments).map { "\($0.name):\($0.category ?? "-")" } ?? [])")
    check("两者关：旧副本仍在 files/，未删除", none.files() == both.files() && !none.files().isEmpty, "\(none.files())")
    check("两者关：FileChange 无产物状态但旧副本仍在", none.change(doc.path)?.artifactStatus == nil && none.files().contains(((hash ?? "") as NSString).lastPathComponent))
    check("两者关：原地址仍能核验原字节", none.change(doc.path)?.historicalArtifactPath == hash &&
          hash.flatMap { g.session.loaded()?.fileURL($0) }.flatMap { try? Data(contentsOf: $0) } == Data("# 交付\n".utf8))
    check("两者关：写入一个新版本（FileChange 状态变化）", off.updatedThisRun == 1 && g.session.versions() == versionsWithBoth + 1, "\(off)")

    // Re-check both: the same copy is reused, nothing new is written.
    let on = g.session.run(settings(true, true))
    let again = disk(g.session)
    check("重新勾选：复用原副本，files/ 不新增", again.files() == none.files(), "\(again.files()) \(none.files())")
    check("重新勾选：分类与状态恢复", again.session()?.messages.flatMap(\.attachments).allSatisfy { $0.category != nil && $0.syncStatus == "synced" } == true && again.change(doc.path)?.artifactStatus == "synced" && again.change(doc.path)?.artifactPath == hash)
    check("重新勾选：会新增一个版本（设置是归档指纹的一部分）", on.updatedThisRun == 1 && g.session.versions() == versionsWithBoth + 2, "\(on)")
    check("重新勾选后重扫：未变化，不再新增版本", g.session.run(settings(true, true)).updatedThisRun == 0 && g.session.versions() == versionsWithBoth + 2)

    // The four final states, each read back from the persisted session after a real scan.
    for (label, input, output) in [("仅输入开", true, false), ("仅产物开", false, true), ("两者开", true, true), ("两者关", false, false)] {
        _ = g.session.run(settings(input, output))
        let state = disk(g.session)
        let items = state.session()?.messages.flatMap(\.attachments) ?? []
        let shot = items.first { $0.name == "shot.png" }
        let delivered = items.first { $0.name == "交付.md" }
        let change = state.change(doc.path)
        let copyCount = state.files().count
        check("\(label)：输入图片分类正确", shot?.category == "input" && shot?.syncStatus == "synced", "\(String(describing: shot?.category)) \(String(describing: shot?.syncStatus))")
        check("\(label)：present_files 产物分类正确", delivered?.category == "output" && delivered?.syncStatus == "synced", "\(String(describing: delivered?.category))")
        check("\(label)：FileChange 产物状态正确", change?.artifactStatus == (output ? "synced" : nil), "\(String(describing: change?.artifactStatus))")
        check("\(label)：无论开关如何，已归档副本都保留可读", copyCount == both.files().count && items.compactMap { $0.archivedRelativePath }.allSatisfy { g.session.loaded()?.fileURL($0) != nil })
    }
}

func commonProductTypes() throws {
    // Documents, code, images, PDF, archive, Office, with a Chinese name that has a space.
    let g = try Growing()
    defer { remove(g.session) }
    let folder = g.project.appendingPathComponent("交付 目录")
    let files: [(String, Data)] = [
        ("说明 文档.md", Data("# 标题\n".utf8)),
        ("数据.csv", Data("a,b\n1,2\n".utf8)),
        ("配置.json", Data("{\"a\":1}\n".utf8)),
        ("页面.html", Data("<p>hi</p>".utf8)),
        ("工具.py", Data("print(1)\n".utf8)),
        ("视图.swift", Data("let x = 1\n".utf8)),
        ("脚本.js", Data("const x = 1;\n".utf8)),
        ("截图.png", png),
        ("照片.jpg", Data([255,216,255, 1,2,3])),
        ("手册.pdf", Data("%PDF-1.4\n%%EOF".utf8)),
        ("打包.zip", Data([80,75, 5,6, 7,8])),
        ("表格.xlsx", Data([80,75, 3,4, 5,6])),
    ]
    var paths: [String] = []
    for (name, data) in files { paths.append(try write(name, data, in: folder).path) }
    try g.append(try Source.present(paths))
    _ = g.scan()
    let items = disk(g.session).session()?.messages.flatMap(\.attachments) ?? []
    check("常见产物类型全部同步", items.count == files.count && items.allSatisfy { $0.syncStatus == "synced" }, "\(items.map { "\($0.name):\($0.syncStatus ?? "-")" })")
    check("每个文件都有可解析的 URL", items.compactMap { $0.archivedRelativePath }.allSatisfy { g.session.loaded()?.fileURL($0) != nil })
    check("扩展名按真实内容保留", Set(items.compactMap { $0.archivedRelativePath.map { ($0 as NSString).pathExtension } }) == ["md", "csv", "json", "html", "py", "swift", "js", "png", "jpg", "pdf", "zip", "xlsx"], "\(items.compactMap { $0.archivedRelativePath.map { ($0 as NSString).pathExtension } })")
    check("内容寻址：文件名都是 64 位哈希", items.compactMap { $0.archivedRelativePath.map { ($0 as NSString).lastPathComponent } }.allSatisfy { $0.split(separator: ".").first.map { $0.count == 64 } == true })
    check("manifest 列出全部 12 个文件", disk(g.session).manifestFiles().filter { $0.hasPrefix("files/") }.count == 12)
    // A renamed script is stored as text and never with an executable extension.
    try g.append(try Source.present([try write("伪装.md", Data("#!/bin/sh\necho pwned\n".utf8), in: folder).path], id: "second"))
    _ = g.scan()
    let renamed = disk(g.session).session()?.messages.flatMap(\.attachments).first { $0.name == "伪装.md" }
    check("改了扩展名的脚本按文本保存，不保留可执行扩展名", renamed?.syncStatus == "synced" && renamed?.archivedRelativePath?.hasSuffix(".md") == true)
    check("伪装脚本不会被当成可执行文件", renamed?.archivedRelativePath?.hasSuffix(".sh") == false && renamed?.archivedRelativePath?.hasSuffix(".command") == false)
}

// MARK: - Background verification of optional files

/// A session with one synced text artifact that is small, so the checks below are about
/// state and not timing. Every scan goes through ImportCoordinator.
func verifiedSession(_ name: String = "校验产物.txt", _ text: String = "内容\n") throws -> (Fixture, URL, String) {
    let base = try Source.workbuddy([])
    let session = try Source.workbuddy([try Source.userText("u1", "开始")], home: base.home)
    try manager.createDirectory(at: base.project, withIntermediateDirectories: true)
    let doc = try write(name, Data(text.utf8), in: base.project)
    let source = session.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
    let handle = try FileHandle(forWritingTo: source)
    try handle.seekToEnd()
    try handle.write(contentsOf: try wbChangeAt(3100, "create", doc.path))
    try handle.close()
    _ = session.run(settings(false, true))
    guard let row = session.reader.summaries().first else { throw StorageError.unavailable }
    let path = disk(session).change(doc.path)?.artifactPath ?? ""
    return (session, row.folder, path)
}

/// Everything under one version directory, as (relative path, bytes), for a before/after
/// comparison that proves a failed check never touches the archive.
func archiveBytes(_ directory: URL) -> [String: Data] {
    var result = [String: Data]()
    guard let walker = manager.enumerator(at: directory, includingPropertiesForKeys: nil) else { return result }
    for case let url as URL in walker where (try? url.checkResourceIsReachable()) == true {
        if let data = try? Data(contentsOf: url) { result[String(url.path.dropFirst(directory.path.count + 1))] = data }
    }
    return result
}

/// A latch for the main-queue callbacks of SessionFileVerifier. The test thread is not the
/// main thread, so the main queue is drained by the run loop while the latch waits.
final class Latch {
    private let lock = NSCondition()
    private var fired = false
    private(set) var count = 0
    func fire() { lock.lock(); fired = true; count += 1; lock.broadcast(); lock.unlock() }
    func bump() { lock.lock(); count += 1; lock.unlock() }
    /// Returns false on timeout.
    func wait(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while !fired {
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return false }
            // The verifier publishes on the main queue. On a non-main thread the main queue is
            // not being drained, so give it a turn between waits.
            lock.unlock()
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            lock.lock()
        }
        return true
    }
}

/// Drains the main queue for a moment so callbacks already queued can run.
func drainMain(_ seconds: TimeInterval = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

func transcriptFirstLoadsFast() throws {
    let (session, folder, artifact) = try verifiedSession()
    defer { remove(session) }
    // The complete default still checks everything and offers the link at once.
    let complete = try session.reader.load(sessionFolder: folder)
    check("完整校验：load 默认仍验证可选文件", complete.fileVerification(artifact) == .verified && complete.fileURL(artifact) != nil)
    // The opt-in path reads no optional file.
    let fast = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    check("正文先可用：可选文件未读，状态为 unverified", fast.fileVerification(artifact) == .unverified)
    check("正文先可用：正文完整可读", fast.session.messages.count == 1 && fast.session.fileChanges.count == 1)
    check("未验证前不得被当作可打开：fileURL 为 nil", fast.fileURL(artifact) == nil && fast.artifactURL(fast.session.fileChanges[0]) == nil)
    check("未验证前 filePath 也为 nil", fast.filePath(artifact) == nil)
    check("verifiableFiles 只列可链接的可选文件", fast.verifiableFiles == [artifact])
}

func backgroundVerificationPublishes() throws {
    let (session, folder, artifact) = try verifiedSession()
    defer { remove(session) }
    let fast = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    check("后台验证前：unverified", fast.fileVerification(artifact) == .unverified)
    let verifier = SessionFileVerifier()
    let done = Latch()
    var published: [FileVerificationState] = []
    var outcomes: [FileVerificationOutcome?] = []
    var generations: [Int] = []
    verifier.verify(fast, generation: 7) { snapshot, generation, outcome in
        generations.append(generation)
        published.append(snapshot.fileVerification(artifact))
        outcomes.append(outcome)
        if outcome != nil { done.fire() }
    }
    check("后台验证：收到终态回调", done.wait(timeout: 10))
    check("后台验证：每文件回调一次，结束后再回调一次", published.count == outcomes.count && outcomes.count >= 2 && outcomes.last == .completed, "\(outcomes)")
    check("后台验证：回调代次原样带回", generations.allSatisfy { $0 == 7 })
    check("后台验证：文件变为 verified", published.last == .verified, "\(published)")
    check("后台验证：验证后 fileURL 可用", fast.applying(FileVerification(path: artifact, state: .verified)).fileURL(artifact) != nil)
}

func tamperAfterVerificationIsRefused() throws {
    let (session, folder, artifact) = try verifiedSession()
    defer { remove(session) }
    let loaded = try session.reader.load(sessionFolder: folder)
    check("篡改前：verified", loaded.fileVerification(artifact) == .verified)
    let file = loaded.directory.appendingPathComponent(artifact)
    let before = archiveBytes(loaded.directory)
    // Tamper: same size, different bytes, so a size check alone would pass.
    try Data("篡改\n".utf8).write(to: file)
    check("点击复核：篡改被判 failed", loaded.reverifyFile(artifact) == .failed)
    check("点击复核：原快照不被改写", loaded.fileVerification(artifact) == .verified)
    check("点击复核：篡改后的文件不可打开", loaded.applying(FileVerification(path: artifact, state: loaded.reverifyFile(artifact))).fileURL(artifact) == nil)
    // The failed state lives only in that value; a fresh read sees the tamper too.
    let fresh = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    check("重新打开会话：未验证前仍不可打开", fresh.fileURL(artifact) == nil && fresh.reverifyFile(artifact) == .failed)
    // Restore the original bytes: a retry recovers, nothing was cached as failed.
    try before[artifact]?.write(to: file)
    check("重试：恢复后重新校验通过", fresh.reverifyFile(artifact) == .verified)
    // Full load refuses a tampered optional file as a whole version.
    try Data("篡改\n".utf8).write(to: file)
    check("完整校验：篡改的可选文件让整版失败", (try? session.reader.load(sessionFolder: folder)) == nil)
    try before[artifact]?.write(to: file)
}

func failureNeverChangesTheArchive() throws {
    let (session, folder, artifact) = try verifiedSession()
    defer { remove(session) }
    let loaded = try session.reader.load(sessionFolder: folder)
    let file = loaded.directory.appendingPathComponent(artifact)
    try Data("篡改\n".utf8).write(to: file)
    let tampered = archiveBytes(loaded.directory)
    _ = loaded.reverifyFile(artifact)
    let verifier = SessionFileVerifier()
    let done = Latch()
    let fast = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    verifier.verify(fast, generation: 1) { _, _, outcome in if outcome != nil { done.fire() } }
    check("失败后仍收到终态回调", done.wait(timeout: 10))
    check("验证失败不改写资料库：字节逐一不变", archiveBytes(loaded.directory) == tampered)
    check("验证失败不删除也不改名文件", manager.fileExists(atPath: file.path))
}

func cancelAlwaysClosesTheRequest() throws {
    let (session, folder, _) = try verifiedSession()
    defer { remove(session) }
    let fast = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    let verifier = SessionFileVerifier()
    let done = Latch()
    var outcomes: [FileVerificationOutcome?] = []
    verifier.verify(fast, generation: 3) { _, generation, outcome in
        outcomes.append(outcome)
        if outcome != nil { done.fire() }
    }
    verifier.cancel()
    check("取消：必收到一次终态回调", done.wait(timeout: 10))
    check("取消：终态是 cancelled 而非永久验证中", outcomes.last == .cancelled, "\(outcomes)")
    // A second cancel with nothing running is a no-op and does not crash.
    verifier.cancel()
    drainMain()
    check("取消：终态只回调一次", outcomes.filter { $0 != nil }.count == 1, "\(outcomes)")
}

func staleGenerationIsDropped() throws {
    let (session, folder, artifact) = try verifiedSession()
    defer { remove(session) }
    let fast = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    let verifier = SessionFileVerifier()
    let second = Latch()
    let staleCalls = Latch()
    verifier.verify(fast, generation: 1) { _, _, _ in staleCalls.bump() }
    // Replace the running request at once with another one before the first can finish.
    verifier.verify(fast, generation: 2) { _, generation, outcome in
        second.bump()
        if outcome != nil { second.fire() }
    }
    check("代次保护：新请求收到终态回调", second.wait(timeout: 10))
    drainMain()
    check("代次保护：新请求每文件回调并正常完成", second.count >= 2, "calls=\(second.count)")
    check("代次保护：被替代的旧请求不再回调", staleCalls.count == 0, "stale calls=\(staleCalls.count)")
}

/// One session with several optional files of very different sizes, so a request over it is
/// still running when the next request is submitted.
func mixedSizeSession() throws -> (Fixture, URL, [String]) {
    let base = try Source.workbuddy([])
    let session = try Source.workbuddy([try Source.userText("u1", "开始")], home: base.home)
    try manager.createDirectory(at: base.project, withIntermediateDirectories: true)
    let small = try write("小文件.txt", Data("小\n".utf8), in: base.project)
    let unit = Data("同步管家性能测量样本行，用于占位。0123456789 ABCDEFGHIJ\n".utf8)
    var big = Data()
    while big.count < 24 * 1024 * 1024 { big.append(unit) }
    let large = try write("大文件.txt", big, in: base.project)
    let source = session.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
    let handle = try FileHandle(forWritingTo: source)
    try handle.seekToEnd()
    try handle.write(contentsOf: try wbChangeAt(3100, "create", small.path))
    try handle.write(contentsOf: try wbChangeAt(3200, "create", large.path))
    try handle.close()
    _ = session.run(settings(false, true))
    guard let row = session.reader.summaries().first else { throw StorageError.unavailable }
    let smallPath = disk(session).change(small.path)?.artifactPath ?? ""
    let largePath = disk(session).change(large.path)?.artifactPath ?? ""
    return (session, row.folder, [smallPath, largePath])
}

/// `cancel()` followed at once by a new `verify`. The old request's `.cancelled` is queued
/// on the main queue before the new request starts, so if it is delivered unconditionally it
/// lands after the new request's first progress. The main queue is not drained between the
/// three calls, which makes the order deterministic.
func cancelThenNewVerifyNeverInterleaves() throws {
    let (session, folder, paths) = try mixedSizeSession()
    defer { remove(session) }
    let fast = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    check("交错夹具：两个可选文件", fast.verifiableFiles.count == paths.count, "\(fast.verifiableFiles.count)")
    let verifier = SessionFileVerifier()
    // Every callback is recorded with the generation it names, in arrival order.
    var log: [(generation: Int, outcome: FileVerificationOutcome?)] = []
    let logLock = NSLock()
    func record(_ generation: Int, _ outcome: FileVerificationOutcome?) {
        logLock.lock(); log.append((generation, outcome)); logLock.unlock()
    }
    let bDone = Latch()
    verifier.verify(fast, generation: 1) { _, generation, outcome in
        record(generation, outcome)
    }
    verifier.cancel()
    verifier.verify(fast, generation: 2) { _, generation, outcome in
        record(generation, outcome)
        if outcome != nil { bDone.fire() }
    }
    check("交错：新请求 B 收到终态", bDone.wait(timeout: 30))
    drainMain(0.3)
    logLock.lock(); defer { logLock.unlock() }
    let bStart = log.firstIndex { $0.generation == 2 }
    let lateA = log.enumerated().filter { $0.element.generation == 1 && ($0.offset > (bStart ?? Int.max)) }.map { $0.element }
    // The old request was cancelled before B began, so nothing of A may arrive once B has
    // started, whatever its outcome.
    check("交错：B 开始后不再收到 A 的任何回调", lateA.isEmpty, "\(log.map { "\($0.generation):\($0.outcome?.rawValue ?? "progress")" })")
    // Why that holds, pinned down as an ordering fact rather than left to reasoning: `cancel()`
    // queues the old request's `.cancelled` on the main queue before it returns, and the new
    // request's progress is only queued once its background work has produced a file. The main
    // queue is FIFO, so the cancel message is always the first thing to arrive.
    check("交错：A 的 cancelled 是第一个到达的回调", log.first?.generation == 1 && log.first?.outcome == .cancelled, "\(log.map { "\($0.generation):\($0.outcome?.rawValue ?? "progress")" })")
    check("交错：A 的 cancelled 只到达一次", log.filter { $0.generation == 1 }.count == 1, "\(log.filter { $0.generation == 1 }.count)")
    check("交错：B 的回调全部以 completed 收尾", log.last?.generation == 2 && log.last?.outcome == .completed, "\(log.map { "\($0.generation):\($0.outcome?.rawValue ?? "progress")" })")
}

/// The standing contract of `cancel()` on its own: exactly one `.cancelled`, and it arrives.
func cancelAloneStillDeliversCancelled() throws {
    let (session, folder, _) = try verifiedSession()
    defer { remove(session) }
    let fast = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    let verifier = SessionFileVerifier()
    let done = Latch()
    var outcomes: [FileVerificationOutcome?] = []
    verifier.verify(fast, generation: 5) { _, generation, outcome in
        outcomes.append(outcome)
        if outcome != nil { done.fire() }
    }
    verifier.cancel()
    check("单独取消：必回调一次 .cancelled", done.wait(timeout: 10) && outcomes.filter { $0 == .cancelled }.count == 1, "\(outcomes)")
    drainMain()
    check("单独取消：之后不再有任何回调", outcomes.filter { $0 != nil }.count == 1, "\(outcomes)")
}

/// A has already produced a file and queued that progress when it is cancelled and replaced.
/// The queued progress was published while A was still the running request, so only the
/// token check on the main queue can stop it from arriving after B has started.
func queuedProgressOfReplacedRequestIsDropped() throws {
    let (session, folder, paths) = try mixedSizeSession()
    defer { remove(session) }
    let fast = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    let verifier = SessionFileVerifier()
    var log: [(generation: Int, outcome: FileVerificationOutcome?)] = []
    let logLock = NSLock()
    func record(_ generation: Int, _ outcome: FileVerificationOutcome?) {
        logLock.lock(); log.append((generation, outcome)); logLock.unlock()
    }
    let firstAProgress = Latch()
    var aSawProgress = false
    verifier.verify(fast, generation: 1) { _, generation, outcome in
        record(generation, outcome)
        // Stop draining right after A's first progress so its second one stays queued.
        if outcome == nil && !aSawProgress { aSawProgress = true; firstAProgress.fire() }
    }
    check("排队夹具：A 已发布第一个文件", firstAProgress.wait(timeout: 30))
    // A is still hashing the large file. Replace it; whatever it publishes from here on is
    // queued while it is no longer the running request.
    verifier.verify(fast, generation: 2) { _, generation, outcome in
        record(generation, outcome)
        if outcome != nil { firstAProgress.fire() }
    }
    verifier.cancel()
    verifier.verify(fast, generation: 3) { _, generation, outcome in
        record(generation, outcome)
        if outcome != nil { firstAProgress.fire() }
    }
    drainMain(0.6)
    logLock.lock(); defer { logLock.unlock() }
    let thirdStart = log.firstIndex { $0.generation == 3 }
    let late = log.enumerated().filter { $0.element.generation != 3 && $0.offset > (thirdStart ?? Int.max) }.map { $0.element }
    check("排队进度：最新请求开始后不再收到旧请求的任何回调", late.isEmpty, "\(log.map { "\($0.generation):\($0.outcome?.rawValue ?? "progress")" })")
    check("排队进度：最新请求正常收尾", log.last?.generation == 3 && log.last?.outcome == .completed, "\(log.map { "\($0.generation):\($0.outcome?.rawValue ?? "progress")" })")
    check("排队进度：夹具确实有多个可选文件", paths.count == 2)
}

func cachePathVersionMismatchIsFailed() throws {
    let (session, folder, artifact) = try verifiedSession()
    defer { remove(session) }
    // A cache-backed snapshot has no manifest of its own: verifiedFiles is nil.
    let cached = LoadedSession(session: (try session.reader.load(sessionFolder: folder)).session,
                               directory: (try session.reader.load(sessionFolder: folder)).directory, version: 99, fallback: false, verifiedFiles: nil)
    check("缓存路径：manifest 版本与快照不一致判 failed", cached.reverifyFile(artifact) == .failed)
    let same = LoadedSession(session: cached.session, directory: cached.directory, version: (try session.reader.load(sessionFolder: folder)).version,
                             fallback: false, verifiedFiles: nil)
    check("缓存路径：版本一致时按 manifest 校验通过", same.reverifyFile(artifact) == .verified)
}

/// The same 50.0 MB synthetic artifact as the baseline run (file-verify-perf-before.log).
/// Reports four points separately; it is not a claim that "total work got faster".
func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let rc = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
    }
    return rc == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
}

func largeFileVerificationPoints() throws {
    let base = try Source.workbuddy([])
    let session = try Source.workbuddy([try Source.userText("u1", "生成大文件")], home: base.home)
    defer { remove(session) }
    let unit = Data("同步管家性能测量样本行，用于占位。0123456789 ABCDEFGHIJ\n".utf8)
    var big = Data(capacity: FileSyncOptions.limitBytes + unit.count)
    while big.count + unit.count <= FileSyncOptions.limitBytes { big.append(unit) }
    let doc = try write("大产物.txt", big, in: base.project)
    let source = session.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
    let handle = try FileHandle(forWritingTo: source)
    try handle.seekToEnd()
    try handle.write(contentsOf: try wbChangeAt(3100, "create", doc.path))
    try handle.close()
    _ = session.run(settings(false, true))
    guard let row = session.reader.summaries().first else { throw StorageError.unavailable }
    let artifact = disk(session).change(doc.path)?.artifactPath ?? ""
    let size = (try? manager.attributesOfItem(atPath: row.folder.appendingPathComponent(String(format: "versions/%08d/", row.version) + artifact).path)[.size] as? Int) ?? 0
    // Filled on whole lines, so it sits just under the ceiling rather than exactly on it.
    check("50MB 夹具：产物按完整大小同步且不超过上限", size == big.count && size > FileSyncOptions.limitBytes - unit.count && size <= FileSyncOptions.limitBytes, "size=\(size)")
    func ms(_ body: () throws -> Void) throws -> Double {
        let start = DispatchTime.now()
        try body()
        return Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
    }
    // Warm the disk cache once so both paths measure hashing, not first disk spin-up.
    _ = try? Data(contentsOf: row.folder.appendingPathComponent(String(format: "versions/%08d/", row.version) + artifact))

    var complete: [Double] = []
    var fast: [Double] = []
    for _ in 0..<5 {
        complete.append(try ms { _ = try session.reader.load(sessionFolder: row.folder) })
        fast.append(try ms { _ = try session.reader.loadTranscriptFirst(sessionFolder: row.folder) })
    }
    let loaded = try session.reader.loadTranscriptFirst(sessionFolder: row.folder)
    var bodyReads: [Double] = []
    for _ in 0..<5 { bodyReads.append(try ms { _ = loaded.fileVerification(artifact) }) }
    let verified = try session.reader.load(sessionFolder: row.folder)
    var click: [Double] = []
    for _ in 0..<3 { click.append(try ms { _ = verified.reverifyFile(artifact) }) }

    let report = String(format: "complete=%.1fms transcriptFirst=%.1fms bodyRead=%.3fms clickRecheck=%.1fms",
                        complete.min()!, fast.min()!, bodyReads.min()!, click.min()!)
    print("  perf[\(size) bytes] \(report)")
    // Point 1: the transcript is readable without hashing the large file.
    check("正文可读耗时：不随 50MB 文件哈希", fast.min()! < complete.min()! / 4, report)
    check("正文可读：正文内容完整", loaded.session.messages.count == 1 && loaded.session.fileChanges.count == 1)
    // Point 2: the background pass reads and hashes every existing file exactly once.
    let verifier = SessionFileVerifier()
    let done = Latch()
    var published: [FileVerificationState] = []
    let idleBefore = residentMB()
    let backgroundStart = DispatchTime.now()
    verifier.verify(loaded, generation: 1) { snapshot, _, outcome in
        published.append(snapshot.fileVerification(artifact))
        if outcome != nil { done.fire() }
    }
    check("可选文件校验完成：收到终态", done.wait(timeout: 30))
    let backgroundMS = Double(DispatchTime.now().uptimeNanoseconds - backgroundStart.uptimeNanoseconds) / 1e6
    print(String(format: "  perf[background verify] %.1fms states=%@", backgroundMS, published.map(\.rawValue).joined(separator: ",")))
    check("可选文件校验完成：已存在文件最终为 verified", published.last == .verified, "\(published)")
    // Point 3: memory. The verifier is serial, so one file is held at a time. The resident
    // size once the pass is done is compared with the idle size before it: the file's bytes
    // are released with each step, not accumulated.
    let idleAfter = residentMB()
    print(String(format: "  perf[memory] idleBefore=%.0fMB idleAfter=%.0fMB delta=%.0fMB", idleBefore, idleAfter, idleAfter - idleBefore))
    check("峰值内存：串行校验后驻留不累积", idleAfter - idleBefore < 64, "delta=\(idleAfter - idleBefore)MB")
    // Point 4: the click re-check reads and hashes the whole file again.
    check("点击复核：完整读盘哈希，耗时与完整校验同量级", click.min()! > complete.min()! / 2, report)
    check("点击复核：结果为 verified", verified.reverifyFile(artifact) == .verified)
}

// MARK: - Runner

func disabledHistory(preScan: Bool) throws {
    let g = try Growing()
    defer { remove(g.session) }
    let doc = try write("past.md", Data("first".utf8), in: g.project)
    try g.append(try wbChangeAt(-30 * 86400000, "create", doc.path))
    _ = g.scan()
    let before = disk(g.session).change(doc.path)
    var off = settings(false, false)
    off.historyRange = .week
    if preScan { _ = g.session.run(off) }
    check("关闭前后起始版本为 1", g.session.versions() == 1 && before?.artifactStatus == "synced")
    try Data("after-off".utf8).write(to: doc)
    try g.append(try Source.userText("u2", "after"))
    let end = g.session.run(off)
    let after = disk(g.session)
    guard let path = after.change(doc.path)?.artifactPath else { throw StorageError.unavailable }
    let bytes = try Data(contentsOf: after.directory.appendingPathComponent(path))
    check("关闭后只保留原副本", path == before?.artifactPath && bytes == Data("first".utf8))
    check("新增文字只生成第二版且清单无新文件", end.skippedOutOfRange > 0 && end.updatedThisRun == 1 &&
          g.session.versions() == 2 && after.manifestFiles().filter { $0.hasPrefix("files/") } == [path])
    var week = settings(false, true)
    week.historyRange = .week
    try g.append(try Source.userText("u3", "week"))
    _ = g.session.run(week)
    let third = disk(g.session)
    check("重新开启但仍超范围不读新字节", g.session.versions() == 3 && third.change(doc.path)?.artifactPath == path &&
          (try? Data(contentsOf: third.directory.appendingPathComponent(path))) == bytes)
    _ = g.scan()
    let fourth = disk(g.session)
    guard let newPath = fourth.change(doc.path)?.artifactPath else { throw StorageError.unavailable }
    check("重新授权且恢复范围才读新字节", g.session.versions() == 4 && newPath != path &&
          (try? Data(contentsOf: fourth.directory.appendingPathComponent(newPath))) == Data("after-off".utf8))
}

func retainedOnly() throws {
    for mode in ["archived", "pending", "missing"] {
        let g = try Growing()
        defer { remove(g.session) }
        let doc = g.project.appendingPathComponent("gone.md")
        let old = Data("original".utf8)
        if mode != "missing" { try old.write(to: doc) }
        if mode == "pending" { try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: doc.path) }
        let original = try Data(contentsOf: g.source)
        try g.append(try wbChangeAt(nextStamp(), "create", doc.path))
        _ = g.scan()
        let before = disk(g.session).change(doc.path)
        check("\(mode) 初始状态", before?.artifactStatus == (mode == "archived" ? "synced" : mode))
        if mode != "missing" { try manager.removeItem(at: doc) }
        try Data("replacement".utf8).write(to: doc)
        try original.write(to: g.source)
        try g.append(try Source.userText("after", "event removed"))
        let result = g.scan()
        let after = disk(g.session)
        check("\(mode) 消失事件不读同路径替换文件", result.updatedThisRun == 1 && g.session.versions() == 2 &&
              after.change(doc.path) == before && after.files().count == (mode == "archived" ? 1 : 0))
        if let path = before?.artifactPath {
            check("原字节和清单匹配", after.manifestFiles().contains(path) &&
                  (try? Data(contentsOf: after.directory.appendingPathComponent(path))) == old)
        }
    }
}

func archivedAttachmentBytes() throws {
    let g = try Growing()
    defer { remove(g.session) }
    let image = try blobStore(g.session.home)
    let bytes = Data("delivery".utf8)
    let doc = try write("delivery.md", bytes, in: g.project)
    try g.append(try Source.userImage("img", "image", blob: image, name: "shot.png"))
    try g.append(try Source.present([doc.path]))
    _ = g.scan(true, true)
    let refs = g.session.attachments()
    try manager.removeItem(at: image)
    try Data("replacement".utf8).write(to: doc, options: .atomic)
    for (i, flags) in [(false, true), (true, false), (false, false), (true, true), (false, false)].enumerated() {
        try g.append(try Source.userText("more\(i)", "more \(i)"))
        let result = g.scan(flags.0, flags.1)
        guard let loaded = g.session.loaded() else { throw StorageError.unavailable }
        check("附件开关 \(i) 版本和阅读信息", result.updatedThisRun == 1 && g.session.versions() == i + 2 &&
              refs.count == 2 && g.session.attachments() == refs)
        for (category, expected) in [("input", png), ("output", bytes)] {
            guard let item = refs.first(where: { $0.category == category }), let url = loaded.attachmentURL(item)
            else { throw StorageError.unavailable }
            check("\(category) 原字节可读", item.syncStatus == "synced" && (try? Data(contentsOf: url)) == expected)
        }
    }
    guard let prior = g.session.loaded(), let folder = g.session.reader.summaries().first?.folder else {
        throw StorageError.unavailable
    }
    let writer = ArchiveWriter(layout: LibraryLayout(root: g.session.library), device: DeviceIdentity(id: "artifact", name: "Artifact"),
                               home: g.session.home, approvals: [])
    for item in refs {
        guard let file = prior.attachmentURL(item) else { throw StorageError.unavailable }
        let original = try Data(contentsOf: file)
        try Data("tampered".utf8).write(to: file)
        var changed = prior.session
        changed.title += " changed"
        do {
            _ = try writer.write(changed, folder: folder, prior: prior)
            check("篡改后必须拒绝发布", false)
        } catch StorageError.conflict {
            check("校验后篡改不带入新版本", g.session.versions() == 6)
        }
        try original.write(to: file)
    }
}

func retiredPaths() throws {
    for mode in ["move", "delete", "disabled"] {
        let g = try Growing()
        defer { remove(g.session) }
        let original = Data("old".utf8)
        let doc = try write("retired.md", original, in: g.project)
        try g.append(try wbChangeAt(nextStamp(), "create", doc.path))
        _ = g.scan()
        guard let path = disk(g.session).change(doc.path)?.artifactPath else { throw StorageError.unavailable }
        try manager.removeItem(at: doc)
        if mode == "disabled" {
            let draft = try write("draft.md", Data("draft".utf8), in: g.project)
            try g.append(try wbChangeAt(nextStamp(), "modify", draft.path))
            try g.append(try Source.userText("extra", "disabled"))
        } else {
            try g.append(try wbChangeAt(nextStamp(), mode, doc.path))
        }
        try Data("replacement".utf8).write(to: doc)
        _ = g.scan(false, mode != "disabled")
        let after = disk(g.session)
        check("\(mode) 原路径被替换后只保留原字节", g.session.versions() == 2 &&
              after.manifestFiles().filter { $0.hasPrefix("files/") } == [path] &&
              (try? Data(contentsOf: after.directory.appendingPathComponent(path))) == original)
        guard let prior = g.session.loaded(), let folder = g.session.reader.summaries().first?.folder else {
            throw StorageError.unavailable
        }
        if mode == "disabled" {
            let draft = prior.session.fileChanges.last
            check("关闭后新变更未归档", draft?.kind == "update" && draft?.artifactPath == nil && draft?.artifactStatus == nil)
            check("关闭后追加文字仍可校验历史副本", prior.session.messages.contains { $0.text == "disabled" } &&
                  prior.session.fileChanges.first?.artifactPath == path &&
                  prior.fileURL(path).flatMap { try? Data(contentsOf: $0) } == original)
            for name in ["conversation.md", "HANDOFF.md"] {
                let text = g.session.text(name)
                check("关闭后 \(name) 标明历史副本及地址", text.contains("历史副本") && text.contains(path))
            }
            check("关闭后再次扫描不增版本", g.scan(false, false).updatedThisRun == 0 && g.session.versions() == 2)
        }
        try Data("tampered".utf8).write(to: prior.directory.appendingPathComponent(path))
        let writer = ArchiveWriter(layout: LibraryLayout(root: g.session.library), device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                   home: g.session.home, approvals: [])
        var changed = prior.session
        changed.title += " changed"
        do {
            _ = try writer.write(changed, folder: folder, prior: prior)
            check("变更副本篡改后必须拒绝发布", false)
        } catch StorageError.conflict {
            check("变更副本篡改未发布第三版", g.session.versions() == 2)
        }
        if mode == "disabled" {
            try original.write(to: prior.directory.appendingPathComponent(path))
            _ = g.scan()
            let current = disk(g.session).change(doc.path)
            check("重新授权后才读替换内容，旧版保留", current?.artifactStatus == "synced" &&
                  current?.artifactPath != path &&
                  current?.artifactPath.flatMap { g.session.loaded()?.fileURL($0) }.flatMap { try? Data(contentsOf: $0) } == Data("replacement".utf8) &&
                  (try? Data(contentsOf: prior.directory.appendingPathComponent(path))) == original)
            check("重新开启后重扫不增版本", g.scan().updatedThisRun == 0 && g.session.versions() == 3)
        }
    }
}

func reviewCancel() throws {
    let (session, folder, _) = try verifiedSession()
    defer { remove(session) }
    let input = try session.reader.loadTranscriptFirst(sessionFolder: folder)
    let queue = DispatchQueue(label: "test.verifier")
    let verifier = SessionFileVerifier(queue: queue)
    for cancelFirst in [false, true] {
        let completed = Latch(), cancelled = Latch()
        verifier.verify(input, generation: 1) { _, _, outcome in
            if let outcome {
                (outcome == .completed ? completed : cancelled).bump()
                verifier.cancel()
            }
        }
        queue.sync {} // All publications are queued; the main queue has not drained yet.
        if cancelFirst { verifier.cancel() }
        drainMain()
        verifier.cancel()
        drainMain()
        check("终态互斥 cancelFirst=\(cancelFirst)", completed.count == (cancelFirst ? 0 : 1) && cancelled.count == (cancelFirst ? 1 : 0))
    }
}

func rollingCrossDevice() throws {
    let (f,folder,path) = try verifiedSession()
    defer { remove(f) }
    var choice = settings(false,true)
    choice.historyRange = .week
    choice.rollingRetention = true
    choice.autoScanOnLaunch = false
    let other = ImportCoordinator(libraryRoot: f.library, home: f.home, device: DeviceIdentity(id:"second",name:"Second"),
                                  settings:settings(false,true),state:LocalStateStore(directory:f.home.appendingPathComponent("other")),onProgress:{_ in})
    _ = other.run(now: dates.now)
    let otherRow = f.reader.summaries().first { $0.deviceID == "second" }!
    let otherPointer = otherRow.folder.appendingPathComponent("current.json")
    let bytes = try Data(contentsOf: otherPointer)
    let cache = try LibraryCache(directory:f.home)
    let index = try SearchIndex(url:f.home.appendingPathComponent("remote.sqlite"))
    try cache.refresh(reader:f.reader,index:index) { _ in }
    func cleanup(_ when: Date, cancel: Bool = false) throws -> ImportProgress {
        try f.state.savePreferences(LibraryPreferences(settings:choice, deviceNameOverride:nil))
        let task = ImportCoordinator(libraryRoot:f.library,home:f.home,device:DeviceIdentity(id:"artifact",name:"Artifact"),settings:choice,state:f.state,onProgress:{_ in})
        if cancel { task.cancel() }
        return task.maintainOnly(now:when)
    }
    let loaded = try f.reader.load(sessionFolder:folder)
    let last = loaded.session.lastActivity!
    let boundary = Calendar.current.date(byAdding:.day,value:7,to:last)!
    check("恰好七天保留", try cleanup(boundary).expiredCount == 0)
    let old = loaded.directory.appendingPathComponent(path)
    choice.syncOutputFiles = false
    check("手动模式关闭默认保留",try cleanup(boundary).removedCopies == 0 && manager.fileExists(atPath:old.path))
    choice.clearOutputCopies = true
    check("手动模式授权后产物自动移除",try cleanup(boundary).removedCopies == 1 && !manager.fileExists(atPath:old.path))
    let later = boundary.addingTimeInterval(1)
    check("取消不清理",try cleanup(later,cancel:true).expiredCount == 0 && f.reader.summaries().count == 2)
    check("时间推进一秒自动清理",try cleanup(later).expiredCount == 1)
    try cache.refresh(reader:f.reader,index:index) { _ in }
    let report = CloudSync().check(root: f.library, deviceID: "second", requestDownloads: false, cancelled: { false })
    check("清理标记不报损坏",report.errors.isEmpty && report.devices.allSatisfy { $0.errors.isEmpty }, "\(report.errors)")
    check("第二设备原始指针不变",try Data(contentsOf:otherPointer) == bytes)
    check("只剩第二设备",try cache.snapshot().map(\.deviceID) == ["second"] && f.reader.summaries().map(\.deviceID) == ["second"])
    check("另一台同源会话仍可检索",try Set(index.stamps().keys) == [otherRow.id])
    check("再次执行不重复删除",try cleanup(later).expiredCount == 0)
}

func retentionGuards() throws {
    let (f,folder,path) = try verifiedSession()
    defer { remove(f) }
    var cfg = settings(false,true)
    cfg.rollingRetention = true
    func apply(_ now: Date) throws -> ImportProgress {
        try f.state.savePreferences(LibraryPreferences(settings: cfg, deviceNameOverride: nil))
        return ImportCoordinator(libraryRoot:f.library, home:f.home, device:DeviceIdentity(id:"artifact",name:"Artifact"),
                                 settings:cfg,state:f.state,onProgress:{_ in}).maintainOnly(now:now)
    }
    let first = try f.reader.load(sessionFolder:folder)
    let time = first.session.lastActivity!
    for (range,months) in [(HistoryRange.year,12),(.halfYear,6),(.quarter,3),(.month,1)] {
        cfg.historyRange = range
        let limit = Calendar.current.date(byAdding:.month,value:months,to:time)!
        check("自然月边界保留 " + range.title,try apply(limit).expiredCount == 0 && f.loaded() != nil)
    }
    let tomorrow = time.addingTimeInterval(40 * 86400)
    let dataFile = first.directory.appendingPathComponent(path)
    let saved = try Data(contentsOf:dataFile)
    try Data("user edit".utf8).write(to:dataFile)
    // 1.5.6: a version that does not read whole is kept, with its whole session, and said so.
    // Nothing of it is failed, moved or deleted, and the folder is not stamped as seen to.
    func keptUnreadable(_ pass: ImportProgress) -> Bool {
        pass.unreadable == 1 && pass.cleanupNotes == ["1 个会话的当前版本未完整读取，其旧版本和待清理项已保留。"]
            && pass.failedSessions.isEmpty && pass.stagedVersions == 0 && pass.deletedVersions == 0 && pass.removedCopies == 0
            && pass.expiredCount == 0 && f.versions() == 1
    }
    let tampered = try apply(tomorrow)
    check("篡改跳过，保留修改", keptUnreadable(tampered) && (try? Data(contentsOf:dataFile)) == Data("user edit".utf8),
          "notes=\(tampered.cleanupNotes) failed=\(tampered.failedSessions)")
    let source = f.home.appendingPathComponent("targetfile")
    try saved.write(to:source)
    try manager.removeItem(at:dataFile)
    try manager.createSymbolicLink(at:dataFile, withDestinationURL:source)
    let linked = try apply(tomorrow)
    check("链接拒绝，原件不动", keptUnreadable(linked) && (try? Data(contentsOf:source)) == saved, "notes=\(linked.cleanupNotes) failed=\(linked.failedSessions)")
    try manager.removeItem(at:dataFile)
    try saved.write(to:dataFile)
    let transcript = f.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
    let h = try FileHandle(forWritingTo:transcript)
    try h.seekToEnd()
    let newLine = try Source.json(["type":"message","role":"user","id":"later","timestamp":Int64(tomorrow.timeIntervalSince1970*1000),"content":"recent"])
    try h.write(contentsOf:newLine)
    try h.close()
    _ = f.run(cfg,now:tomorrow)
    check("旧会话重新活跃保留上下文", (f.loaded()?.session.messages.count ?? 0) >= 2)
    cfg.syncOutputFiles = false
    cfg.rollingRetention = nil
    // 1.5.6: a session keeps one version. The copy turned off but not marked for clearing is
    // the one in the version the session keeps now; the version before it left when the run
    // above published the new one, and was deleted by the pass after that.
    func keptCopy() -> URL { f.versionDirectory()!.appendingPathComponent(path) }
    let keep = try apply(tomorrow)
    check("仅关闭不移除历史产物", keep.removedCopies == 0 && keep.stagedVersions == 0 && manager.fileExists(atPath: keptCopy().path),
          "removed=\(keep.removedCopies) staged=\(keep.stagedVersions) deleted=\(keep.deletedVersions)")
    cfg.clearOutputCopies = true
    let clear = try apply(tomorrow)
    // removedCopies counts distinct files removed, not references: every version pointed at the
    // same content-hashed copy. The copy must be gone from every version left, which since
    // 1.5.6 is the current one alone, and the transcript must survive the rewrite.
    let versionFolders = ((try? manager.contentsOfDirectory(atPath: folder.appendingPathComponent("versions").path)) ?? []).sorted()
    let filesPerVersion = versionFolders.map { ($0, ((try? manager.contentsOfDirectory(atPath: folder.appendingPathComponent("versions/" + $0 + "/files").path)) ?? []).count) }
    check("跨版本移除产物且保留正文",clear.removedCopies == 1 && f.loaded()?.session.messages.count == 2 && !manager.fileExists(atPath: keptCopy().path)
          && clear.failedSessions.isEmpty && clear.stagedVersions == 1 && clear.deletedVersions == 0 && versionFolders.count == 1 && filesPerVersion.allSatisfy { $0.1 == 0 },
          "removedCopies=\(clear.removedCopies) staged=\(clear.stagedVersions) versions=\(filesPerVersion) failed=\(clear.failedSessions)")
    // The copy's bytes left the session folder in the version that pass moved into the pending
    // directory. The next pass deletes that version, and the one after has nothing left to do.
    let drained = try apply(tomorrow)
    check("清除的副本随旧版本下一轮才删除", drained.deletedVersions == 1 && drained.freedBytes > 0 && drained.removedCopies == 0 && drained.stagedVersions == 0
          && f.loaded()?.session.messages.count == 2 && drained.failedSessions.isEmpty, "notes=\(drained.cleanupNotes)")
    let idle = try apply(tomorrow)
    check("删完再维护无事可做", idle.cleanupNotes.isEmpty && idle.cleanupDetails.isEmpty && idle.stagedVersions == 0 && idle.deletedVersions == 0
          && f.loaded()?.session.messages.count == 2, "notes=\(idle.cleanupNotes) details=\(idle.cleanupDetails)")
}

func rollingRetention() throws {
    let base = try Source.workbuddy([])
    try manager.createDirectory(at: base.project, withIntermediateDirectories: true)
    let blob = try blobStore(base.home)
    let output = try write("case.html", Data("keep-original".utf8), in: base.project)
    let f = try Source.workbuddy([try Source.userImage("u", "orchard", blob: blob, name: "in.png"),
                                 try Source.present([output.path])], home: base.home)
    defer { remove(f) }
    var choice = settings(true,true)
    _ = f.run(choice)
    guard let row = f.reader.summaries().first, let loaded = f.loaded() else { throw StorageError.unavailable }
    let cache = try LibraryCache(directory: f.home)
    let index = try SearchIndex(url: f.home.appendingPathComponent("test.sqlite"))
    try cache.refresh(reader: f.reader, index: index) { _ in }
    check("初始两份", loaded.verifiableFiles.count == 2)
    let later = dates.now.addingTimeInterval(12 * 86400)
    choice.historyRange = .week
    choice.rollingRetention = true
    func save() throws {
        try f.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    }
    _ = f.run(choice, now: later)
    check("未落盘不清理", f.loaded() != nil)
    choice.syncInputFiles = false
    try save()
    let kept = f.run(choice)
    check("滚动开启，关闭输入默认保留", kept.removedCopies == 0 && f.loaded()?.verifiableFiles.count == 2)
    check("旧偏好无清除授权", !f.state.loadPreferences().settings.copyCleanup.isEnabled)
    choice.clearInputCopies = true
    check("清除选择未保存不执行", f.run(choice).removedCopies == 0 && f.loaded()?.verifiableFiles.count == 2)
    try save()
    check("输入清除授权独立保存", f.state.loadPreferences().settings.copyCleanup == FileSyncOptions(input:true))
    let off = f.run(choice)
    print("retention",off.failedSessions,off.removedCopies)
    check("只清理输入",off.removedCopies > 0 && f.loaded()?.verifiableFiles.count == 1 && f.attachments().contains { $0.category == "output" && $0.archivedRelativePath != nil })
    check("旧版输入副本已删除", !manager.fileExists(atPath:loaded.directory.appendingPathComponent(loaded.verifiableFiles.first!).path))
    choice.syncOutputFiles = false
    try save()
    check("已选清除输入，关闭产物仍保留", f.run(choice).removedCopies == 0 && f.loaded()?.verifiableFiles.count == 1)
    choice.clearOutputCopies = true
    try save()
    let second = f.run(choice)
    check("明确清除产物", second.removedCopies > 0 && f.loaded()?.verifiableFiles.isEmpty == true)
    check("保留原文件", (try? String(contentsOf: output, encoding: .utf8)) == "keep-original")
    check("相同策略幂等", f.run(choice).removedCopies == 0)
    choice.syncInputFiles = true
    choice.syncOutputFiles = true
    try save()
    _ = f.run(choice)
    check("重新开启可补齐", f.loaded()?.verifiableFiles.count == 2)
    check("重新开启重置两类清除授权", choice.clearInputCopies == nil && choice.clearOutputCopies == nil)
    choice.syncInputFiles = false
    choice.syncOutputFiles = false
    try save()
    check("再次关闭不沿用清除授权", f.run(choice).removedCopies == 0 && f.loaded()?.verifiableFiles.count == 2)
    choice.syncInputFiles = true
    choice.syncOutputFiles = true
    try save()
    let oldNumber = f.loaded()?.version ?? 0
    let result = f.run(choice, now: later)
    print("expiry",result.expiredCount,result.failedSessions)
    check("无修改自然过期", result.expiredCount == 1 && result.stagedVersions == 1 && f.reader.summaries().isEmpty)
    // 1.5.6: the versions leave the folder by rename, so the folder that held them stays, empty.
    check("全部版本清理", ((try? manager.contentsOfDirectory(atPath: row.folder.appendingPathComponent("versions").path)) ?? []).isEmpty)
    // What the pass moved out is deleted by the next one, and only then counts as freed.
    let drained = f.run(choice, now: later)
    check("过期会话的旧版本下一轮删除", drained.deletedVersions == 1 && drained.freedBytes > 0 && drained.cleanupNotes.count == 1
          && drained.stagedVersions == 0 && f.reader.summaries().isEmpty, "notes=\(drained.cleanupNotes)")
    try cache.refresh(reader: f.reader, index: index) { _ in }
    check("缓存清理",try cache.snapshot().isEmpty && (try? cache.load(row)) == nil)
    check("检索清理",try index.stamps().isEmpty)
    choice.historyRange = .year
    try save()
    _ = f.run(choice, now: later)
    check("扩展期限后可重新归档", (f.loaded()?.version ?? 0) > oldNumber)
    let foreign = row.folder.appendingPathComponent("keep.txt")
    try Data("unowned".utf8).write(to: foreign)
    choice.historyRange = .week
    try save()
    let guarded = f.run(choice, now: later)
    // 1.5.6: nothing in a session folder is ever deleted there; only its version directories
    // are moved out. A file no manifest lists stays where it is, is named, and holds back
    // neither the expiry of the session nor anything else. It is never counted as deleted.
    check("未知文件拒绝删除", (try? String(contentsOf: foreign, encoding: .utf8)) == "unowned"
          && guarded.cleanupDetails.contains { $0.contains("归档目录里多出「keep.txt」，与当前版本不一致，已保留") }
          && guarded.failedSessions.isEmpty && guarded.removedCopies == 0 && guarded.expiredCount == 1 && guarded.stagedVersions == 1,
          "details=\(guarded.cleanupDetails) failed=\(guarded.failedSessions)")
}

/// Cleanup after a run is not held back by sources this run could not read completely.
/// Two archived sessions share one library and each has a delivered file copied into it.
/// `intact` is unchanged; `appended` ends in a half-written line, the way a session being
/// appended to does, and already has an archived version. Only `appended` keeps its copy.
/// A third source with nothing but a half-written line is archived nowhere and has no copy.
/// This function uses only what the released code already has, so the same test compiles
/// against the main tree and fails there.
func cleanupNotHeldByUnreadSources() throws {
    let base = try Source.workbuddy([])
    defer { remove(base) }
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let demo = base.home.appendingPathComponent(".workbuddy/projects/demo")
    let intact = "00000000-0000-4000-8000-000000000009"
    let appended = "00000000-0000-4000-8000-00000000000a"
    let nowhere = "00000000-0000-4000-8000-00000000000b"
    var documents = [String: URL]()
    for (index, id) in [intact, appended].enumerated() {
        documents[id] = try write("清理-\(index).txt", Data("内容\n".utf8), in: project)
        var lines = try Source.userText("u", "开始")
        lines += try wbChangeAt(3100 + index, "create", documents[id]!.path)
        try lines.write(to: demo.appendingPathComponent(id + ".jsonl"))
    }
    // Nothing eligible in range and no trailing newline: read as partial, archived nowhere.
    try Data("{\"type\":\"message\",\"role\":\"user\",\"id\":\"half\"".utf8).write(to: demo.appendingPathComponent(nowhere + ".jsonl"))
    func folder(_ id: String) -> URL {
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + id)
        return LibraryLayout(root: base.library).sessionDirectory(deviceID: "artifact", deviceName: "Artifact", agent: .workbuddy, folderName: "S-" + key.prefix(32))
    }
    func copies(_ id: String) -> [String] {
        let versions = folder(id).appendingPathComponent("versions")
        return ((try? manager.contentsOfDirectory(atPath: versions.path)) ?? []).sorted().flatMap { version in
            ((try? manager.contentsOfDirectory(atPath: versions.appendingPathComponent(version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
        }
    }
    let first = base.run(settings(false, true))
    check("两段完整来源各自归档", first.importedThisRun == 2 && base.reader.summaries().count == 2, "imported=\(first.importedThisRun) summaries=\(base.reader.summaries().count)")
    check("归档目录按预期位置找到", manager.fileExists(atPath: folder(intact).appendingPathComponent("current.json").path) && manager.fileExists(atPath: folder(appended).appendingPathComponent("current.json").path))
    check("归档前两段各有一份副本", copies(intact).count == 1 && copies(appended).count == 1, "intact=\(copies(intact)) appended=\(copies(appended))")
    check("只有半行的来源没有归档", !manager.fileExists(atPath: folder(nowhere).path))
    let progress = base.state.loadProgress()
    check("只有半行的来源记为待重试且无版本", progress.values.filter { $0.version == 0 && $0.retry }.count == 1, "\(progress.values.filter { $0.version == 0 }.count)")
    let appendedSource = demo.appendingPathComponent(appended + ".jsonl")
    let handle = try FileHandle(forWritingTo: appendedSource)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("{\"type\":\"message\",\"role\":\"user\",\"id\":\"half\"".utf8))
    try handle.close()
    var choice = settings(false, false)
    choice.clearOutputCopies = true
    try base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let second = base.run(choice)
    check("追加中的来源本轮记为未读完", second.needsRescan, "\(second)")
    // The one line that fails on the main tree: there any retried source skipped the whole
    // pass, so the intact session kept its copy too.
    check("未受影响的会话照常清理副本", second.removedCopies == 1 && copies(intact).isEmpty, "removedCopies=\(second.removedCopies) intact=\(copies(intact))")
    // The appended source is archived again as a new version that points at the same copy, so
    // both versions still have it: neither was cleaned.
    check("追加中的会话每个版本都保留副本", !copies(appended).isEmpty, "appended=\(copies(appended))")
    let ledgerPath = base.state.directory.appendingPathComponent("retention-v1.json")
    let ledger = (try? Data(contentsOf: ledgerPath)).flatMap { try? decode([String: RetentionStamp].self, $0) } ?? [:]
    check("账本只记已清理的会话", ledger.count == 1 && ledger.keys.allSatisfy { $0.hasSuffix(folder(intact).lastPathComponent) }, "\(ledger.keys)")
    // Once the source is whole again the next run cleans it and nothing is left.
    var fixed = try Data(contentsOf: appendedSource)
    fixed += Data(",\"timestamp\":\(Int64(dates.yesterday.timeIntervalSince1970 * 1000)),\"content\":\"补完\"}\n".utf8)
    try fixed.write(to: appendedSource)
    let third = base.run(choice)
    check("来源补完后下次归档清理其副本", third.removedCopies == 1 && copies(appended).isEmpty, "removed=\(third.removedCopies) appended=\(copies(appended))")
    let versions = ((try? manager.contentsOfDirectory(atPath: folder(appended).appendingPathComponent("versions").path)) ?? []).sorted()
    // 1.5.6: a session keeps one version, so the chain of three the runs wrote is now the
    // version the pointer names, and that pointer is the one on disk.
    check("版本链仍然完整", (try? base.reader.load(sessionFolder: folder(appended)))?.version == Int(versions.last ?? "") && versions.count == 1, "versions=\(versions) pointer=\((try? base.reader.load(sessionFolder: folder(appended)))?.version ?? -1)")
    let fourth = base.run(choice)
    check("相同策略幂等", fourth.removedCopies == 0 && copies(intact).isEmpty && copies(appended).isEmpty, "removed=\(fourth.removedCopies)")
}

/// The pause scope of the cleanup after a run, pinned key by key. The case seen on a real
/// Mac: twenty-two sources still being appended to (version 0, retry) kept every finished
/// session's copies from being cleaned. Only the keys this run found blocked are skipped;
/// every other session is cleaned under the full retention checks, and a blocked key that
/// has an archived version keeps its copy and stays out of the ledger.
func cleanupBlockedKeysPrecisely() throws {
    let base = try Source.workbuddy([])
    defer { remove(base) }
    let demo = base.home.appendingPathComponent(".workbuddy/projects/demo")
    try manager.createDirectory(at: demo, withIntermediateDirectories: true)
    let intact = (0..<2).map { String(format: "00000000-0000-4000-8000-%012x", 0x100 + $0) }
    let appending = (0..<22).map { String(format: "00000000-0000-4000-8000-%012x", 0x200 + $0) }
    for (index, id) in intact.enumerated() {
        let document = try write("完整-\(index).txt", Data("内容\n".utf8), in: base.project)
        var lines = try Source.userText("u\(index)", "开始")
        lines += try wbChangeAt(3100 + index, "create", document.path)
        try lines.write(to: demo.appendingPathComponent(id + ".jsonl"))
    }
    for id in appending {
        // Nothing eligible in range and no trailing newline: read as partial, archived nowhere.
        try Data("{\"type\":\"message\",\"role\":\"user\",\"id\":\"half\"".utf8).write(to: demo.appendingPathComponent(id + ".jsonl"))
    }
    func folder(_ id: String) -> URL {
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + id)
        return LibraryLayout(root: base.library).sessionDirectory(deviceID: "artifact", deviceName: "Artifact", agent: .workbuddy, folderName: "S-" + key.prefix(32))
    }
    func copies(_ id: String) -> [String] {
        let versions = folder(id).appendingPathComponent("versions")
        return ((try? manager.contentsOfDirectory(atPath: versions.path)) ?? []).sorted().flatMap { version in
            ((try? manager.contentsOfDirectory(atPath: versions.appendingPathComponent(version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
        }
    }
    func ledger() -> [String: RetentionStamp] {
        let data = (try? Data(contentsOf: base.state.directory.appendingPathComponent("retention-v1.json"))) ?? Data()
        return (try? decode([String: RetentionStamp].self, data)) ?? [:]
    }
    let first = base.run(settings(false, true))
    precondition(first.importedThisRun == 2 && intact.allSatisfy { copies($0).count == 1 })
    precondition(ledger().isEmpty)
    var choice = settings(false, false)
    choice.clearOutputCopies = true
    try base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))

    // A. Twenty-two appended sources with no version: the two finished sessions are cleaned.
    let blocked = base.run(choice)
    let afterA = ledger()
    check("二十二条追加中来源不阻止其他会话清理", blocked.removedCopies == 2 && intact.allSatisfy { copies($0).isEmpty } && appending.allSatisfy { !manager.fileExists(atPath: folder($0).path) },
          "removed=\(blocked.removedCopies) intact=\(intact.flatMap(copies)) versions0=\(base.state.loadProgress().values.filter { $0.version == 0 && $0.retry }.count)")
    check("账本只记已清理的两个会话", afterA.count == 2 && afterA.keys.allSatisfy { key in intact.contains { key.hasSuffix(folder($0).lastPathComponent) } }, "\(afterA.keys.sorted())")
    check("受阻来源的进度条目保持待重试且版本为零", base.state.loadProgress().values.filter { $0.version == 0 && $0.retry }.count == 22, "\(base.state.loadProgress().values.filter { $0.retry }.count)")
    let idempotent = base.run(choice)
    check("相同策略幂等", idempotent.removedCopies == 0 && intact.allSatisfy { copies($0).isEmpty }, "removed=\(idempotent.removedCopies)")
}

// candidate-only: begin
/// The rest of the key-by-key pins, on what the candidate adds: a blocked key with an
/// archived version (unreadable, future-dated) keeps its copy and stays out of the ledger,
/// a cancelled pass cleans nothing, and the notes say what happened.
func cleanupBlockedKeysWithVersions() throws {
    let base = try Source.workbuddy([])
    defer { remove(base) }
    let demo = base.home.appendingPathComponent(".workbuddy/projects/demo")
    try manager.createDirectory(at: demo, withIntermediateDirectories: true)
    let unreadable = String(format: "00000000-0000-4000-8000-%012x", 0x300)
    let future = String(format: "00000000-0000-4000-8000-%012x", 0x301)
    func folder(_ id: String) -> URL {
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + id)
        return LibraryLayout(root: base.library).sessionDirectory(deviceID: "artifact", deviceName: "Artifact", agent: .workbuddy, folderName: "S-" + key.prefix(32))
    }
    func copies(_ id: String) -> [String] {
        let versions = folder(id).appendingPathComponent("versions")
        return ((try? manager.contentsOfDirectory(atPath: versions.path)) ?? []).sorted().flatMap { version in
            ((try? manager.contentsOfDirectory(atPath: versions.appendingPathComponent(version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
        }
    }
    func ledger() -> [String: RetentionStamp] {
        let data = (try? Data(contentsOf: base.state.directory.appendingPathComponent("retention-v1.json"))) ?? Data()
        return (try? decode([String: RetentionStamp].self, data)) ?? [:]
    }
    var choice = settings(false, false)
    choice.clearOutputCopies = true
    // B. A source that cannot be read, with an archived version: skipped, copy kept, no ledger entry.
    let unreadableDocument = try write("不可读.txt", Data("内容\n".utf8), in: base.project)
    var unreadableLines = try Source.userText("u", "开始")
    unreadableLines += try wbChangeAt(3200, "create", unreadableDocument.path)
    try unreadableLines.write(to: demo.appendingPathComponent(unreadable + ".jsonl"))
    _ = base.run(settings(false, true))
    precondition(copies(unreadable).count == 1, "the unreadable case needs an archived copy")
    try base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let beforeB = archiveBytes(folder(unreadable)), ledgerB = ledger(), beforeCopies = copies(unreadable)
    try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: demo.appendingPathComponent(unreadable + ".jsonl").path)
    let failedRead = base.run(choice)
    // A source that cannot be read is neither re-archived nor failed: it is left as it was,
    // its copy is kept and it is counted as deferred.
    check("读取失败且有归档版本时跳过并保留副本", failedRead.removedCopies == 0 && failedRead.deferredCleanup >= 1 && copies(unreadable) == beforeCopies,
          "removed=\(failedRead.removedCopies) failed=\(failedRead.failedSessions) deferred=\(failedRead.deferredCleanup) copies=\(copies(unreadable))")
    check("读取失败的会话不写账本且归档一字节不变", ledger().keys.sorted() == ledgerB.keys.sorted() && versionsKept(beforeB, archiveBytes(folder(unreadable)), folder: folder(unreadable)), "\(ledger().keys.sorted()) vs \(ledgerB.keys.sorted())")
    try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: demo.appendingPathComponent(unreadable + ".jsonl").path)
    let retried = base.run(choice)
    check("恢复可读后重试继续清理", retried.removedCopies >= 1 && copies(unreadable).isEmpty, "removed=\(retried.removedCopies) copies=\(copies(unreadable))")

    // C. A source with an event in the future, with an archived version: skipped like a retry.
    let futureDocument = try write("未来.txt", Data("内容\n".utf8), in: base.project)
    var lines = try Source.userText("u", "开始")
    lines += try wbChangeAt(3300, "create", futureDocument.path)
    lines += try Source.json(["type": "message", "role": "user", "id": "later", "timestamp": Int64((dates.now.addingTimeInterval(3600)).timeIntervalSince1970 * 1000),
                              "content": [["type": "input_text", "text": "还没发生"]]])
    try lines.write(to: demo.appendingPathComponent(future + ".jsonl"))
    _ = base.run(settings(false, true))
    precondition(!copies(future).isEmpty, "the future case needs an archived copy")
    try base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let ledgerC = ledger()
    let firstVersion = ((try? manager.contentsOfDirectory(atPath: folder(future).appendingPathComponent("versions").path)) ?? []).sorted().first!
    let futureRun = base.run(choice)
    // The run archives the session again as a new version; both versions keep their copies,
    // the key is counted as deferred and nothing of it reaches the ledger.
    let firstCopies = ((try? manager.contentsOfDirectory(atPath: folder(future).appendingPathComponent("versions/" + firstVersion + "/files").path)) ?? []).count
    check("未来时间且有归档版本时跳过并保留副本", futureRun.needsRescan && firstCopies == 1 && futureRun.deferredCleanup >= 1,
          "needsRescan=\(futureRun.needsRescan) v\(firstVersion) copies=\(firstCopies) deferred=\(futureRun.deferredCleanup)")
    check("未来时间的会话不写账本", ledger().keys.sorted() == ledgerC.keys.sorted(), "\(ledger().count) vs \(ledgerC.count)")

    // D. Cancelled before the pass: nothing cleaned, ledger untouched.
    let ledgerD = ledger()
    let copiesBefore = copies(future)
    let task = ImportCoordinator(libraryRoot: base.library, home: base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                 settings: choice, state: base.state, onProgress: { _ in })
    task.cancel()
    let cancelled = task.maintainOnly()
    check("取消时维护不清理、不写账本且提示未清理完", cancelled.phase == .cancelled && cancelled.removedCopies == 0 && cancelled.expiredCount == 0
          && cancelled.cleanupNotes == ["清理已停止，本次未清理完，下次归档时继续。"] && ledger().keys.sorted() == ledgerD.keys.sorted() && copies(future) == copiesBefore,
          "phase=\(cancelled.phase) notes=\(cancelled.cleanupNotes)")

    // E. Only this Mac's device: a folder another device archived in the same library, with a
    // copy, is not walked by this Mac's pass even when its own sessions are cleaned.
    let otherDevice = DeviceIdentity(id: "second", name: "Second")
    let otherState = LocalStateStore(directory: base.home.appendingPathComponent("other-state"))
    let otherDocument = try write("他机.txt", Data("内容\n".utf8), in: base.project)
    let otherSource = String(format: "00000000-0000-4000-8000-%012x", 0x400)
    var otherLines = try Source.userText("u", "开始")
    otherLines += try wbChangeAt(3400, "create", otherDocument.path)
    try otherLines.write(to: demo.appendingPathComponent(otherSource + ".jsonl"))
    let otherCoordinator = ImportCoordinator(libraryRoot: base.library, home: base.home, device: otherDevice, settings: settings(false, true), state: otherState, onProgress: { _ in })
    _ = otherCoordinator.run()
    let otherKey = SHA256Hex.hash(string: "second|workbuddy|workbuddy:" + otherSource)
    let otherFolder = LibraryLayout(root: base.library).sessionDirectory(deviceID: "second", deviceName: "Second", agent: .workbuddy, folderName: "S-" + otherKey.prefix(32))
    let otherCopy = ((try? manager.contentsOfDirectory(atPath: otherFolder.appendingPathComponent("versions").path)) ?? []).sorted().flatMap { version in
        ((try? manager.contentsOfDirectory(atPath: otherFolder.appendingPathComponent("versions/" + version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
    }
    precondition(!otherCopy.isEmpty, "the other device's session needs a copy")
    // The other Mac's pass, with its own preference, cleans nothing here; this Mac's pass leaves the other Mac's folder alone.
    try base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let mine = base.run(choice)
    let otherAfter = ((try? manager.contentsOfDirectory(atPath: otherFolder.appendingPathComponent("versions").path)) ?? []).sorted().flatMap { version in
        ((try? manager.contentsOfDirectory(atPath: otherFolder.appendingPathComponent("versions/" + version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
    }
    check("本机维护不碰其他设备的会话副本", mine.failedSessions.isEmpty && otherAfter == otherCopy && !ledger().keys.contains { $0.hasPrefix("workbuddy/" + otherFolder.lastPathComponent) },
          "failed=\(mine.failedSessions) other=\(otherAfter) ledger=\(ledger().keys.sorted())")
}
// candidate-only: end
/// A source whose record is damaged is left alone with its archived version, and nothing of
/// it reaches the ledger. Uses only what the released code already has.
func cleanupSkipsDamagedWithVersion() throws {
    let (session, _, path) = try verifiedSession()
    defer { remove(session) }
    var choice = settings(false, false)
    choice.clearOutputCopies = true
    try session.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let source = session.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
    let folder = session.reader.summaries().first!.folder
    let before = archiveBytes(folder)
    let copy = session.versionDirectory()!.appendingPathComponent(path)
    let handle = try FileHandle(forWritingTo: source)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("not json at all\n".utf8))
    try handle.close()
    check("前置：已归档版本带副本", manager.fileExists(atPath: copy.path) && session.versions() == 1, "copy=\(path) versions=\(session.versions())")
    let damaged = session.run(choice)
    // The one line that fails on the main tree is not here: both leave the copy. What this
    // pins is that a damaged record is never cleaned and never enters the ledger.
    check("记录损坏时副本保留且不报清理", damaged.removedCopies == 0 && manager.fileExists(atPath: copy.path), "removed=\(damaged.removedCopies)")
    let after = archiveBytes(folder)
    check("受损会话的已有版本一字节不变", versionsKept(before, after, folder: folder), "")
    let ledgerPath = session.state.directory.appendingPathComponent("retention-v1.json")
    let ledger = (try? Data(contentsOf: ledgerPath)).flatMap { try? decode([String: RetentionStamp].self, $0) } ?? [:]
    check("受损会话不写账本", ledger.isEmpty, "ledger=\(ledger.keys)")
}

/// Every file of every version that existed before is byte-identical after.
func versionsKept(_ before: [String: Data], _ after: [String: Data], folder: URL) -> Bool {
    let versions = Set(before.keys.filter { $0.hasPrefix("versions/") })
    return !versions.isEmpty && versions.allSatisfy { after[$0] == before[$0] }
}

// candidate-only: begin
/// The count and the notes the candidate adds: how many archived sessions were left for a
/// later run, and what the panel says about cleanup in each outcome. Nothing here claims
/// the rest was cleaned unless copies were actually removed and the pass ran to the end.
func cleanupNotesMatchWhatHappened() throws {
    var progress = ImportProgress(phase: .completed)
    check("零清理不提清理", progress.cleanupNotes.isEmpty, "\(progress.cleanupNotes)")
    progress.removedCopies = 3
    check("成功清理报实际数量", progress.cleanupNotes == ["文件副本：已从当前版本清除 3 份"], "\(progress.cleanupNotes)")
    // 1.5.6: what was moved into the pending directory, what was deleted from it and how much
    // that freed, and what stayed and why, are said apart; a move frees nothing.
    progress.stagedVersions = 2
    progress.deletedVersions = 1
    progress.freedBytes = 5000
    check("已移入、已删除与释放分开报", progress.cleanupNotes == ["文件副本：已从当前版本清除 3 份", "旧版本归档：已移入待清理 2 个", "待清理的旧版本：已删除 1 个 · 释放约 5 KB"], "\(progress.cleanupNotes)")
    progress = ImportProgress(phase: .completed)
    progress.waitingUpload = 2
    progress.unreadable = 1
    progress.keptVersions = 1
    check("保留及原因各有其说", progress.cleanupNotes == ["2 个会话等待当前版本上传 iCloud，本次未移入、未删除。", "1 个会话的当前版本未完整读取，其旧版本和待清理项已保留。", "1 项已保留，原因见清理明细。"], "\(progress.cleanupNotes)")
    progress = ImportProgress(phase: .completed)
    progress.deferredCleanup = 2
    check("只有跳过时不说其余已清理", progress.cleanupNotes == ["2 个会话本次未能完整读取，其文件副本暂未清理，下次归档时再处理。"], "\(progress.cleanupNotes)")
    progress.removedCopies = 1
    check("部分受阻时报两项", progress.cleanupNotes.count == 2 && !progress.cleanupNotes.contains { $0.contains("其余") }, "\(progress.cleanupNotes)")
    progress = ImportProgress(phase: .cancelled)
    progress.deferredCleanup = 1
    check("取消时不声称已清理", !progress.cleanupNotes.contains { $0.hasPrefix("清理过期会话") }, "\(progress.cleanupNotes)")
    progress.removedCopies = 2
    check("取消前已清理的数量也不报成完成", progress.cleanupNotes == ["清理已停止，本次未清理完，下次归档时继续。", "1 个会话本次未能完整读取，其文件副本暂未清理，下次归档时再处理。"], "\(progress.cleanupNotes)")
    progress = ImportProgress(phase: .completed)
    progress.removedCopies = 2
    progress.cleanupInterrupted = true
    check("设置变化中断时如实提示且不报数量", progress.cleanupNotes == ["归档设置在清理期间已更改，清理未完成，下次归档时按新设置继续。"], "\(progress.cleanupNotes)")
    progress = ImportProgress()
    check("空闲时无清理提示", progress.cleanupNotes.isEmpty, "\(progress.cleanupNotes)")
    // The run itself: the intact session is cleaned, the appended one is counted as deferred.
    let (base, _, _) = try unreadPair()
    defer { remove(base) }
    let second = base.run(clearChoice())
    check("运行后计入未清理的会话数", second.deferredCleanup == 1 && second.cleanupNotes.last?.contains("1 个会话本次未能完整读取") == true, "\(second.deferredCleanup) \(second.cleanupNotes)")
    // 1.5.6: the old versions of the session cleaned are moved into the pending directory in
    // the same run, each as its own line, before the line that says what was left.
    let deferredNote = "1 个会话本次未能完整读取，其文件副本暂未清理，下次归档时再处理。"
    check("运行后的提示先报实际清理再报跳过", second.cleanupNotes.first == "文件副本：已从当前版本清除 1 份" && second.cleanupNotes.count == 3
          && second.cleanupNotes.last == deferredNote && second.stagedVersions == 2, "\(second.cleanupNotes)")
    // The source is still half-written, so the next run says the same thing again, after the
    // line for the old versions the run before moved, which it deletes now.
    let again = base.run(clearChoice())
    check("来源仍未写完时再次运行如实重复", again.deferredCleanup == 1 && again.cleanupNotes.count == 2 && again.cleanupNotes.last == deferredNote
          && again.cleanupNotes.first?.hasPrefix("待清理的旧版本：已删除 2 个 · 释放约 ") == true && again.deletedVersions == 2, "\(again.cleanupNotes)")
    // Whole again: nothing is left to defer, and the note does not appear.
    let source = base.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-00000000000a.jsonl")
    var fixed = try Data(contentsOf: source)
    fixed += Data(",\"timestamp\":\(Int64(dates.yesterday.timeIntervalSince1970 * 1000)),\"content\":\"补完\"}\n".utf8)
    try fixed.write(to: source)
    let third = base.run(clearChoice())
    check("来源补完后不再提示跳过", third.deferredCleanup == 0 && !third.cleanupNotes.contains { $0.contains("暂未清理") }, "\(third.cleanupNotes)")
}

/// The same two sessions as cleanupNotHeldByUnreadSources, after the appended one was
/// re-archived with its half-written line: one intact, one retried.
func unreadPair() throws -> (Fixture, String, String) {
    let base = try Source.workbuddy([])
    let project = base.project
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    let demo = base.home.appendingPathComponent(".workbuddy/projects/demo")
    let intact = "00000000-0000-4000-8000-000000000009"
    let appended = "00000000-0000-4000-8000-00000000000a"
    for (index, id) in [intact, appended].enumerated() {
        let doc = try write("配对-\(index).txt", Data("内容\n".utf8), in: project)
        var lines = try Source.userText("u", "开始")
        lines += try wbChangeAt(3100 + index, "create", doc.path)
        try lines.write(to: demo.appendingPathComponent(id + ".jsonl"))
    }
    _ = base.run(settings(false, true))
    let handle = try FileHandle(forWritingTo: demo.appendingPathComponent(appended + ".jsonl"))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("{\"type\":\"message\",\"role\":\"user\",\"id\":\"half\"".utf8))
    try handle.close()
    let choice = clearChoice()
    try base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    return (base, intact, appended)
}

func clearChoice() -> LocalSettings {
    var choice = settings(false, false)
    choice.clearOutputCopies = true
    return choice
}
// candidate-only: end

// candidate-only: begin
/// A small library of WorkBuddy sessions, each with one delivered file copied into it, for
/// the cleanup-protection pins. `folder`, `copies`, `ledger` and `bytes` read the archive
/// and the ledger exactly as the reader would.
struct CleanupLibrary {
    let base: Fixture
    let demo: URL
    let project: URL
    static func make() throws -> CleanupLibrary {
        let base = try Source.workbuddy([])
        let demo = base.home.appendingPathComponent(".workbuddy/projects/demo")
        try manager.createDirectory(at: demo, withIntermediateDirectories: true)
        try manager.createDirectory(at: base.project, withIntermediateDirectories: true)
        return CleanupLibrary(base: base, demo: demo, project: base.project)
    }
    /// One session whose one delivered file is `name`; returns its source id.
    @discardableResult
    func add(_ id: String, _ name: String, meta: [String: Any] = [:]) throws -> String {
        let document = try write(name, Data("内容\n".utf8), in: project)
        var lines = Data()
        if !meta.isEmpty {
            var record: [String: Any] = ["type": "session-meta", "timestamp": Int64(dates.yesterday.timeIntervalSince1970 * 1000)]
            for (key, value) in meta { record[key] = value }
            lines += try Source.json(record)
        }
        lines += try Source.userText("u-" + id, "开始")
        lines += try wbChangeAt(3200, "create", document.path)
        try lines.write(to: demo.appendingPathComponent(id + ".jsonl"))
        return id
    }
    func folder(_ id: String) -> URL {
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + id)
        return LibraryLayout(root: base.library).sessionDirectory(deviceID: "artifact", deviceName: "Artifact", agent: .workbuddy, folderName: "S-" + key.prefix(32))
    }
    func source(_ id: String) -> URL { demo.appendingPathComponent(id + ".jsonl") }
    func copies(_ id: String) -> [String] {
        let versions = folder(id).appendingPathComponent("versions")
        return ((try? manager.contentsOfDirectory(atPath: versions.path)) ?? []).sorted().flatMap { version in
            ((try? manager.contentsOfDirectory(atPath: versions.appendingPathComponent(version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
        }
    }
    func ledger() -> [String: RetentionStamp] {
        let data = (try? Data(contentsOf: base.state.directory.appendingPathComponent("retention-v1.json"))) ?? Data()
        return (try? decode([String: RetentionStamp].self, data)) ?? [:]
    }
    func bytes(_ id: String) -> [String: Data] { archiveBytes(folder(id)) }
    func versions(_ id: String) -> [String] {
        ((try? manager.contentsOfDirectory(atPath: folder(id).appendingPathComponent("versions").path)) ?? []).sorted()
    }
    /// Everything under every version of `id`, before and after, must be byte-identical.
    func kept(_ before: [String: Data], _ id: String) -> Bool {
        let after = bytes(id)
        let names = Set(before.keys.filter { $0.hasPrefix("versions/") })
        return !names.isEmpty && names.allSatisfy { after[$0] == before[$0] }
    }
}

/// Review counterexample 1. A session with an archived copy; progress.json is gone; the
/// source cannot be read and disappears before the first record is processed. The run
/// reports the source as unavailable. Nothing proves the copy on disk is complete, so the
/// pass must keep it, keep every version byte for byte, and write no ledger entry.
func cleanupKeepsCopyWhenProgressIsMissing() throws {
    let lib = try CleanupLibrary.make()
    defer { remove(lib.base) }
    let unreadable = "00000000-0000-4000-8000-00000000030a"
    let intact = "00000000-0000-4000-8000-00000000030b"
    try lib.add(unreadable, "不可读.txt")
    try lib.add(intact, "完整.txt")
    _ = lib.base.run(settings(false, true))
    precondition(lib.copies(unreadable).count == 1 && lib.copies(intact).count == 1, "both cases need an archived copy")
    let choice = clearChoice()
    try lib.base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let before = lib.bytes(unreadable), ledgerBefore = lib.ledger()
    // The source is unreadable, and progress is gone: the next run has no cursor for it.
    try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lib.source(unreadable).path)
    lib.base.state.saveProgress([:])
    let url = lib.source(unreadable)
    let failed = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                   settings: choice, state: lib.base.state, onProgress: { progress in
        if progress.phase == .importing && progress.completedSessions == 0 { try? manager.removeItem(at: url) }
    }).run(now: dates.now)
    check("缺进度且来源不可读：运行报告来源不可用", failed.failedSessions.contains { $0.contains("来源文件不可用") }, "\(failed.failedSessions)")
    // The intact session is cleaned in this pass, so the run does report one removal; what
    // matters is that it is not this session's.
    check("缺进度且来源不可读：不移除副本", lib.copies(unreadable).count == 1 && lib.copies(intact).isEmpty,
          "removed=\(failed.removedCopies) copies=\(lib.copies(unreadable)) intact=\(lib.copies(intact))")
    check("缺进度且来源不可读：受阻会话计入跳过", failed.deferredCleanup >= 1, "deferred=\(failed.deferredCleanup)")
    check("缺进度且来源不可读：所有历史版本字节不变", lib.kept(before, unreadable), "")
    check("缺进度且来源不可读：不写账本", !lib.ledger().keys.contains { $0.hasSuffix(lib.folder(unreadable).lastPathComponent) } && lib.ledger().count == ledgerBefore.count + 1,
          "\(lib.ledger().keys.sorted())")
    // The standalone pass, which has no source scan at all, keeps it too.
    let alone = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: lib.base.state, onProgress: { _ in }).maintainOnly(now: dates.now)
    // The ledger now holds the intact session the run cleaned; the unreadable one is in neither.
    check("缺进度且来源不可读：独立维护同样不移除",
          alone.removedCopies == 0 && lib.copies(unreadable).count == 1
            && !lib.ledger().keys.contains { $0.hasSuffix(lib.folder(unreadable).lastPathComponent) },
          "removed=\(alone.removedCopies) copies=\(lib.copies(unreadable)) ledger=\(lib.ledger().keys.sorted())")
}

/// Review counterexample 2. A source with an archived version is damaged: the run skips it
/// and keeps its copy. The standalone pass that follows, before the source is fixed, must
/// not clean what the run just protected. Once the source is whole again the next run reads
/// it completely and the copy is cleaned exactly once.
func cleanupKeepsBlockedAcrossStandalonePass() throws {
    let lib = try CleanupLibrary.make()
    defer { remove(lib.base) }
    let damaged = "00000000-0000-4000-8000-00000000030c"
    try lib.add(damaged, "受损.txt")
    _ = lib.base.run(settings(false, true))
    precondition(lib.copies(damaged).count == 1, "the damaged case needs an archived copy")
    let choice = clearChoice()
    try lib.base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let source = lib.source(damaged)
    let whole = try Data(contentsOf: source)
    let handle = try FileHandle(forWritingTo: source)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("not json at all\n".utf8))
    try handle.close()
    let before = lib.bytes(damaged)
    let first = lib.base.run(choice)
    // The run archives the partial read as a new version that carries the same copy, so every
    // version keeps its copy and the run removes nothing.
    check("受损且有版本：运行不移除副本", first.removedCopies == 0 && lib.versions(damaged).allSatisfy { version in
        !((try? manager.contentsOfDirectory(atPath: lib.folder(damaged).appendingPathComponent("versions/" + version + "/files").path)) ?? []).isEmpty
    }, "removed=\(first.removedCopies) copies=\(lib.copies(damaged))")
    check("受损且有版本：运行计入跳过", first.deferredCleanup >= 1, "deferred=\(first.deferredCleanup) notes=\(first.cleanupNotes)")
    let alone = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: lib.base.state, onProgress: { _ in }).maintainOnly(now: dates.now)
    let afterRun = lib.copies(damaged)
    check("受损且有版本：紧接着的独立维护不移除", alone.removedCopies == 0 && lib.copies(damaged) == afterRun,
          "removed=\(alone.removedCopies) copies=\(lib.copies(damaged)) ledger=\(lib.ledger().keys.sorted())")
    check("受损且有版本：独立维护计入跳过", alone.deferredCleanup >= 1, "deferred=\(alone.deferredCleanup) notes=\(alone.cleanupNotes)")
    check("受损且有版本：历史版本字节不变", lib.kept(before, damaged), "")
    check("受损且有版本：账本仍为空", lib.ledger().isEmpty, "\(lib.ledger().keys.sorted())")
    // Whole again: the next run reads it completely and cleans the copy, once.
    try whole.write(to: source)
    let second = lib.base.run(choice)
    check("来源补完后运行清理副本", second.removedCopies == 1 && lib.copies(damaged).isEmpty, "removed=\(second.removedCopies) copies=\(lib.copies(damaged))")
    check("来源补完后不再计入跳过", second.deferredCleanup == 0, "deferred=\(second.deferredCleanup)")
    let third = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: lib.base.state, onProgress: { _ in }).maintainOnly(now: dates.now)
    check("清理后重试只清一次", third.removedCopies == 0 && lib.copies(damaged).isEmpty, "removed=\(third.removedCopies)")
    check("账本只记这一个会话", lib.ledger().count == 1, "\(lib.ledger().keys.sorted())")
}

/// A session skipped by type after parsing (an automation the user turned off) has an
/// archived version with a copy. The run records the skip; the cleanup must leave the copy.
func cleanupKeepsByTypeSkipWithVersion() throws {
    let lib = try CleanupLibrary.make()
    defer { remove(lib.base) }
    let automation = "00000000-0000-4000-8000-00000000030d"
    try lib.add(automation, "自动化.txt", meta: ["isBackgroundAutomation": true])
    var withAutomations = settings(false, true)
    withAutomations.includeAutomations = true
    let first = lib.base.run(withAutomations)
    precondition(first.importedThisRun == 1 && lib.copies(automation).count == 1, "the automation case needs an archived copy: \(first)")
    var choice = clearChoice()
    choice.includeAutomations = false
    try lib.base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let before = lib.bytes(automation)
    let second = lib.base.run(choice)
    check("按类型跳过：运行计入跳过类型", second.skippedByType == 1, "skippedByType=\(second.skippedByType)")
    check("按类型跳过：不移除副本", second.removedCopies == 0 && lib.copies(automation).count == 1, "removed=\(second.removedCopies) copies=\(lib.copies(automation))")
    check("按类型跳过：计入受阻跳过", second.deferredCleanup >= 1, "deferred=\(second.deferredCleanup)")
    check("按类型跳过：历史版本字节不变", lib.kept(before, automation), "")
    check("按类型跳过：不写账本", lib.ledger().isEmpty, "\(lib.ledger().keys.sorted())")
    let alone = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: lib.base.state, onProgress: { _ in }).maintainOnly(now: dates.now)
    check("按类型跳过：独立维护同样不移除", alone.removedCopies == 0 && lib.copies(automation).count == 1, "removed=\(alone.removedCopies)")
}

/// A cancelled standalone pass and a settings change under it both save what they committed
/// before stopping: the ledger entry and cursor of the session already cleaned, and nothing
/// for the one not reached. A retry cleans the rest once. Two sessions with large copies make
/// the pass long enough to be interrupted after the first one is committed.
func cleanupInterruptedSavesCommittedWork() throws {
    let lib = try CleanupLibrary.make()
    defer { remove(lib.base) }
    let first = "00000000-0000-4000-8000-00000000030e"
    let second = "00000000-0000-4000-8000-00000000030f"
    for (id, name) in [(first, "甲.txt"), (second, "乙.txt")] {
        let document = try write(name, Data(repeating: 0x5a, count: 24 << 20), in: lib.project)
        var lines = try Source.userText("u-" + id, "开始")
        lines += try wbChangeAt(3200, "create", document.path)
        try lines.write(to: lib.source(id))
    }
    _ = lib.base.run(settings(false, true))
    guard lib.copies(first).count == 1, lib.copies(second).count == 1 else {
        check("维护中断：夹具前置，两个会话各有一份归档副本", false, "\(lib.copies(first)) \(lib.copies(second))")
        return
    }
    let choice = clearChoice()
    try lib.base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    // Interrupt by a settings change, once either copy is gone: that session is committed.
    let stop = DispatchSemaphore(value: 0)
    let watcher = DispatchQueue(label: "cleanup-interrupt")
    watcher.async {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if !manager.fileExists(atPath: lib.folder(first).appendingPathComponent("versions/00000001/files").path)
                || !manager.fileExists(atPath: lib.folder(second).appendingPathComponent("versions/00000001/files").path) {
                var other = choice
                other.clearOutputCopies = false
                try? lib.base.state.savePreferences(LibraryPreferences(settings: other, deviceNameOverride: nil))
                break
            }
            usleep(2000)
        }
        stop.signal()
    }
    let task = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                 settings: choice, state: lib.base.state, onProgress: { _ in })
    let interrupted = task.maintainOnly(now: dates.now)
    stop.wait()
    let cleaned = [first, second].filter { lib.copies($0).isEmpty }
    let kept = [first, second].filter { !lib.copies($0).isEmpty }
    check("设置变化中断：只清理已提交的会话", cleaned.count == 1 && kept.count == 1 && interrupted.removedCopies == 1,
          "cleaned=\(cleaned) kept=\(kept) removed=\(interrupted.removedCopies) failed=\(interrupted.failedSessions)")
    check("设置变化中断：如实报告中断且不报完整性问题",
          interrupted.cleanupInterrupted && !interrupted.failedSessions.contains { $0.contains("完整性") } && !interrupted.cleanupNotes.contains { $0.hasPrefix("清理过期会话") },
          "interrupted=\(interrupted.cleanupInterrupted) failed=\(interrupted.failedSessions) notes=\(interrupted.cleanupNotes)")
    // The rest of this test needs exactly one committed and one untouched session; on a
    // build where the interruption did not hold, say so and stop here.
    guard cleaned.count == 1, kept.count == 1 else {
        check("设置变化中断：后续断言需要恰好一个已提交会话", false, "cleaned=\(cleaned) kept=\(kept)")
        return
    }
    // The committed session is in the ledger and its cursor names the promoted version; the
    // other is in neither.
    let ledger = lib.ledger()
    let progress = lib.base.state.loadProgress()
    func cursor(_ id: String) -> SessionProgress? {
        progress.values.first { $0.folderName == lib.folder(id).lastPathComponent }
    }
    let committed = cleaned[0], untouched = kept[0]
    let committedKey = AgentKind.workbuddy.rawValue + "/" + lib.folder(committed).lastPathComponent
    check("设置变化中断：已提交的会话写入账本", ledger[committedKey] != nil && ledger.count == 1, "\(ledger.keys.sorted())")
    check("设置变化中断：已提交会话的进度指向提升后的版本",
          cursor(committed)?.version == Int(lib.versions(committed).last ?? "") && (try? lib.base.reader.load(sessionFolder: lib.folder(committed)))?.version == cursor(committed)?.version,
          "progress=\(cursor(committed)?.version ?? -1) versions=\(lib.versions(committed))")
    check("设置变化中断：未处理的会话进度与头一致",
          cursor(untouched)?.version == Int(lib.versions(untouched).last ?? ""), "progress=\(cursor(untouched)?.version ?? -1) versions=\(lib.versions(untouched))")
    // Retry under the original settings: only the untouched session is cleaned, once. Since
    // 1.5.6 the pass also deletes the old version the interrupted pass moved out of the other
    // session, and moves the one of the session it cleans now: three lines, none of them a count
    // of the session cleaned before.
    try lib.base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let retry = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: lib.base.state, onProgress: { _ in }).maintainOnly(now: dates.now)
    check("重试只清剩余会话一次", retry.removedCopies == 1 && lib.copies(first).isEmpty && lib.copies(second).isEmpty && retry.stagedVersions == 1 && retry.deletedVersions == 1
          && retry.cleanupNotes == ["文件副本：已从当前版本清除 1 份", "旧版本归档：已移入待清理 1 个", "待清理的旧版本：已删除 1 个 · 释放约 25.2 MB"],
          "removed=\(retry.removedCopies) notes=\(retry.cleanupNotes)")
    check("重试后账本两条", lib.ledger().count == 2, "\(lib.ledger().keys.sorted())")
    let again = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: lib.base.state, onProgress: { _ in }).maintainOnly(now: dates.now)
    check("再次执行不重复清理", again.removedCopies == 0 && lib.ledger().count == 2, "removed=\(again.removedCopies)")
}

/// The standalone pass keeps a session that is whole but whose cursor does not vouch for the
/// version on disk: the archive was published after the cursor was written. Nothing is
/// cleaned and the mismatch is counted, not reported as cleaned.
func cleanupKeepsWhenCursorDoesNotMatch() throws {
    let lib = try CleanupLibrary.make()
    defer { remove(lib.base) }
    let id = "00000000-0000-4000-8000-000000000310"
    try lib.add(id, "错位.txt")
    _ = lib.base.run(settings(false, true))
    precondition(lib.copies(id).count == 1, "the case needs an archived copy")
    let choice = clearChoice()
    try lib.base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    // Point the cursor at a version that is not the one on disk.
    var progress = lib.base.state.loadProgress()
    for (key, value) in progress { progress[key] = SessionProgress(sessionID: value.sessionID, source: value.source, folderName: value.folderName, version: value.version + 7,
                                                                   fingerprint: value.fingerprint, skippedUnknownTimeCount: value.skippedUnknownTimeCount, skippedOld: value.skippedOld,
                                                                   retry: value.retry, latestEligibleTime: value.latestEligibleTime, skippedByType: value.skippedByType,
                                                                   sourceStamp: value.sourceStamp, publishedStamp: "stale") }
    lib.base.state.saveProgress(progress)
    let before = lib.bytes(id)
    let alone = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: lib.base.state, onProgress: { _ in }).maintainOnly(now: dates.now)
    check("进度与归档不一致时独立维护不移除", alone.removedCopies == 0 && lib.copies(id).count == 1, "removed=\(alone.removedCopies) copies=\(lib.copies(id))")
    check("进度与归档不一致时计入跳过", alone.deferredCleanup >= 1, "deferred=\(alone.deferredCleanup)")
    check("进度与归档不一致时历史版本字节不变", lib.kept(before, id), "")
    check("进度与归档不一致时不写账本", lib.ledger().isEmpty, "\(lib.ledger().keys.sorted())")
}

/// Second review, A1. The scan itself knows a record is an automation (the WorkBuddy
/// metadata database says so) or a subagent (it sits under parent/subagents), so the run
/// skips it before reading it. Both branches must still record the session as unreadable
/// by device, source and folder, and its cursor must say the same, so that neither the
/// cleanup after the run nor the standalone pass removes its copies or expires the whole
/// session before a run with the type allowed has read it completely.
func cleanupKeepsScanLevelTypeSkips() throws {
    for mode in ["automation", "subagent", "automation+500days", "subagent+500days"] {
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        let id = (mode.hasPrefix("subagent") ? "agent-" : "") + "00000000-0000-4000-8000-000000000788"
        try lib.add(id, "类型跳过.txt")
        if mode.hasPrefix("subagent") {
            let dest = lib.demo.appendingPathComponent("parent/subagents")
            try manager.createDirectory(at: dest, withIntermediateDirectories: true)
            try manager.moveItem(at: lib.source(id), to: dest.appendingPathComponent(id + ".jsonl"))
        } else {
            // The automation flag comes from the real metadata store, the way a real scan reads it.
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            task.arguments = [lib.base.home.appendingPathComponent(".workbuddy/workbuddy.db").path,
                              "CREATE TABLE sessions (id TEXT, deleted_at INTEGER, is_background_automation INTEGER); INSERT INTO sessions VALUES ('" + id + "',NULL,1);"]
            try task.run(); task.waitUntilExit()
            precondition(task.terminationStatus == 0, "sqlite fixture")
        }
        var withTypes = settings(false, true)
        withTypes.includeAutomations = true
        withTypes.includeSubagents = true
        let archived = lib.base.run(withTypes)
        let scanned = ImportCoordinator.importableSources(home: lib.base.home)
        let seenByScan = scanned.first { $0.sessionID.hasSuffix(id) }
        precondition(archived.importedThisRun == 1 && lib.copies(id).count == 1, "\(mode): the case needs an archived copy: \(archived)")
        // The real scan must know the type, or this is not the branch under test.
        precondition(mode.hasPrefix("subagent") ? seenByScan?.parentSessionID != nil : seenByScan?.isBackgroundAutomation == true,
                     "\(mode): the scan does not see the type: \(String(describing: seenByScan))")
        var choice = clearChoice()
        choice.rollingRetention = true
        choice.includeAutomations = false
        choice.includeSubagents = false
        let state = lib.base.state
        try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
        let now = mode.hasSuffix("500days") ? dates.now.addingTimeInterval(500 * 86400) : dates.now
        let before = lib.bytes(id), ledgerBefore = lib.ledger().count
        // A real run: no list is injected, the coordinator scans for itself.
        let run = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                    settings: choice, state: state, onProgress: { _ in })
        let first = run.run(now: now)
        let label = "扫描级类型跳过(\(mode))"
        check("\(label)：运行计入类型跳过", first.skippedByType == 1, "skippedByType=\(first.skippedByType)")
        check("\(label)：运行不移除副本也不过期", first.removedCopies == 0 && first.expiredCount == 0 && lib.copies(id).count == 1,
              "removed=\(first.removedCopies) expired=\(first.expiredCount) copies=\(lib.copies(id))")
        check("\(label)：受阻记录按设备、来源、目录登记",
              state.loadBlocked()[ "artifact/WorkBuddy/" + lib.folder(id).lastPathComponent]?.sessionID == SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + id),
              "\(state.loadBlocked())")
        check("\(label)：游标同时标记受阻", state.loadProgress().values.first { $0.folderName == lib.folder(id).lastPathComponent }?.retry == true
              && state.loadProgress().values.first { $0.folderName == lib.folder(id).lastPathComponent }?.skippedByType == true, "\(state.loadProgress())")
        check("\(label)：历史版本字节不变", lib.kept(before, id), "")
        check("\(label)：不写成功账本", lib.ledger().count == ledgerBefore && !lib.ledger().keys.contains { $0.hasSuffix(lib.folder(id).lastPathComponent) },
              "\(lib.ledger().keys.sorted())")
        // The standalone pass, which has no scan at all, keeps it too.
        let alone = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                      settings: choice, state: state, onProgress: { _ in }).maintainOnly(now: now)
        check("\(label)：独立维护不移除也不过期", alone.removedCopies == 0 && alone.expiredCount == 0 && lib.copies(id).count == 1 && lib.kept(before, id),
              "removed=\(alone.removedCopies) expired=\(alone.expiredCount)")
        check("\(label)：独立维护计入跳过且不写账本", alone.deferredCleanup >= 1 && !lib.ledger().keys.contains { $0.hasSuffix(lib.folder(id).lastPathComponent) },
              "deferred=\(alone.deferredCleanup) ledger=\(lib.ledger().keys.sorted())")
        // The type is allowed again: the run reads the session completely and the protection lifts.
        var allowed = choice
        allowed.includeAutomations = true
        allowed.includeSubagents = true
        try state.savePreferences(LibraryPreferences(settings: allowed, deviceNameOverride: nil))
        let nowAllowed = mode.hasSuffix("500days") ? dates.now.addingTimeInterval(501 * 86400) : dates.now
        let third = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                      settings: allowed, state: state, onProgress: { _ in }).run(now: nowAllowed)
        let cursor = state.loadProgress().values.first { $0.folderName == lib.folder(id).lastPathComponent }
        check("\(label)：重新允许该类型后完整读取并解除受阻", cursor?.retry != true && state.loadBlocked()["artifact/WorkBuddy/" + lib.folder(id).lastPathComponent] == nil
              && third.skippedByType == 0, "cursor=\(String(describing: cursor?.retry)) blocked=\(state.loadBlocked().keys.sorted()) skippedByType=\(third.skippedByType)")
        // Now the copy is cleaned, exactly once, under the same retention checks.
        let cleaned = lib.ledger().keys.contains { $0.hasSuffix(lib.folder(id).lastPathComponent) }
        check("\(label)：解除后副本被清理一次", third.removedCopies + third.expiredCount == 1 && (lib.copies(id).isEmpty || cleaned == false),
              "removed=\(third.removedCopies) expired=\(third.expiredCount) copies=\(lib.copies(id)) ledger=\(lib.ledger().keys.sorted())")
        let fourth = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                       settings: allowed, state: state, onProgress: { _ in }).maintainOnly(now: nowAllowed)
        check("\(label)：再次维护不重复清理", fourth.removedCopies == 0 && fourth.expiredCount == 0, "removed=\(fourth.removedCopies) expired=\(fourth.expiredCount)")
    }
}

/// Second review, A2. A cursor that names a folder but whose key is not the key of the
/// session archived there (only the sessionID was changed) must not get its copies cleaned
/// by the standalone pass, nor by the cleanup after a run whose source cannot be read. The
/// pass proves the key from the archive's own manifest; a key that is not proven is kept
/// and reported. An old-style folder name is proven the same way, not refused.
func cleanupKeepsWhenCursorKeyIsNotTheFolders() throws {
    for mode in ["run", "alone", "old-folder-name"] {
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        let id = "00000000-0000-4000-8000-000000000789"
        try lib.add(id, "错键.txt")
        _ = lib.base.run(settings(false, true))
        precondition(lib.copies(id).count == 1, "the case needs an archived copy")
        var choice = clearChoice()
        choice.rollingRetention = true
        let state = lib.base.state
        try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
        var folder = lib.folder(id)
        var entry = state.loadProgress().values.first { $0.version > 0 }!
        if mode == "old-folder-name" {
            // Old libraries name folders differently; the cursor follows the folder, and the
            // archive still proves the key.
            entry.folderName = "S007-" + String(repeating: "A", count: 24)
            let other = folder.deletingLastPathComponent().appendingPathComponent(entry.folderName)
            try manager.moveItem(at: folder, to: other)
            folder = other
            entry.publishedStamp = archiveStamp(folder, version: entry.version)
        }
        // Only the key changes; folder, version and published stamp stay as published.
        let realKey = entry.sessionID
        entry.sessionID = String(repeating: "b", count: 64)
        state.saveProgress([entry.sessionID: entry])
        precondition(!state.loadProgress().keys.contains(realKey), "the real key is gone")
        let before = archiveBytes(folder)
        // Copies are read under the folder the archive really has, whichever naming it uses.
        func copiesHere() -> [String] {
            let versions = folder.appendingPathComponent("versions")
            return ((try? manager.contentsOfDirectory(atPath: versions.path)) ?? []).sorted().flatMap { version in
                ((try? manager.contentsOfDirectory(atPath: versions.appendingPathComponent(version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
            }
        }
        precondition(copiesHere().count == 1, "the case needs a copy under the folder")
        let label = "进度键不属于归档目录(\(mode))"
        if mode == "alone" {
            let alone = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                          settings: choice, state: state, onProgress: { _ in }).maintainOnly(now: dates.now)
            check("\(label)：独立维护不移除", alone.removedCopies == 0 && alone.expiredCount == 0 && copiesHere().count == 1,
                  "removed=\(alone.removedCopies) expired=\(alone.expiredCount) copies=\(copiesHere())")
            // An old-style folder is held for its name before the key is even asked (fourth
            // review); any other folder is held for the key. Either way it is kept and said.
            check("\(label)：计入跳过并如实报告", alone.deferredCleanup >= 1 && (alone.failedSessions.contains { $0.contains("进度记录与归档目录不对应") }
                  || (mode == "old-folder-name" && alone.failedSessions.contains { $0.contains("旧版命名") })),
                  "deferred=\(alone.deferredCleanup) failed=\(alone.failedSessions)")
            check("\(label)：历史版本字节不变且不写账本", before == archiveBytes(folder) && !lib.ledger().keys.contains { $0.hasSuffix(folder.lastPathComponent) },
                  "\(lib.ledger().keys.sorted())")
        } else {
            // The scan sees the source, and it is gone before the run reads it: the run has
            // nothing to prove the key with either.
            let url = lib.source(id)
            let run = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                        settings: choice, state: state, onProgress: { progress in
                if progress.phase == .importing && progress.completedSessions == 0 { try? manager.removeItem(at: url) }
            })
            let first = run.run(now: dates.now)
            check("\(label)：运行不移除也不过期", first.removedCopies == 0 && first.expiredCount == 0 && copiesHere().count == 1,
                  "removed=\(first.removedCopies) expired=\(first.expiredCount) copies=\(copiesHere())")
            check("\(label)：运行后历史版本字节不变且不写账本", before == archiveBytes(folder) && !lib.ledger().keys.contains { $0.hasSuffix(folder.lastPathComponent) },
                  "\(lib.ledger().keys.sorted())")
            let alone = run.maintainOnly(now: dates.now)
            check("\(label)：随后的独立维护同样不移除", alone.removedCopies == 0 && alone.expiredCount == 0 && copiesHere().count == 1,
                  "removed=\(alone.removedCopies) expired=\(alone.expiredCount)")
        }
        if mode == "old-folder-name" {
            // With its real key back, the wrong-key protection lifts; the old-style name is
            // then what keeps the folder (fourth review): it is read as ever, but authorises no
            // deletion, and the pass says that is why.
            entry.sessionID = realKey
            state.saveProgress([realKey: entry])
            let alone = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                          settings: choice, state: state, onProgress: { _ in }).maintainOnly(now: dates.now)
            check("旧命名目录在键被证实后仍不授权删除", alone.removedCopies == 0 && copiesHere().count == 1 && !lib.ledger().keys.contains { $0.hasSuffix(folder.lastPathComponent) }
                  && alone.failedSessions.contains { $0.contains("旧版命名") },
                  "removed=\(alone.removedCopies) copies=\(copiesHere()) ledger=\(lib.ledger().keys.sorted()) failed=\(alone.failedSessions)")
        }
    }
}

// candidate-only: begin
/// Third review, A1 and A2. Two ways a folder can look like a session it is not, each of
/// which the cleanup used to trust:
///
/// - `misfiled`: the folder is renamed to `S-` and 32 lower-case f, a name of the current
///   shape but not this session's, and the cursor's folderName is changed to follow it. The
///   key, the version, the published stamp and the bytes are all left as they were, so the
///   cursor's key still hashes to the manifest's origin: nothing but the folder's own name
///   says the archive is not where it belongs.
/// - `origin`: the manifest's originSessionID is edited to another session's, and the
///   pointer's digest, the cursor's key and its published stamp are all recomputed to match,
///   so pointer, manifest and cursor agree with each other. Only the body still names the
///   first session.
///
/// In both, the run-time cleanup and the standalone pass, now and 500 days on (when rolling
/// retention would expire the whole session), must keep every copy and the session, leave
/// every version byte for byte, write no ledger entry, and say what it kept. A folder in the
/// current naming under its own key is still cleaned once, so the protection does not stop
/// the cleanup of whole sessions. An old-style folder (`legacy`, same rename, key untouched)
/// is kept since the fourth review: its name cannot be proven again, so it reads as ever but
/// authorises no deletion.
func cleanupKeepsMisfiledAndEditedOrigin() throws {
    func copiesUnder(_ folder: URL) -> [String] {
        let versions = folder.appendingPathComponent("versions")
        return ((try? manager.contentsOfDirectory(atPath: versions.path)) ?? []).sorted().flatMap { version in
            ((try? manager.contentsOfDirectory(atPath: versions.appendingPathComponent(version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
        }
    }
    for mode in ["normal", "legacy", "misfiled", "origin", "missing", "replaced"] {
        for expire in [false, true] {
            for standalone in [true, false] {
                let lib = try CleanupLibrary.make()
                defer { remove(lib.base) }
                let id = "00000000-0000-4000-8000-000000000790"
                try lib.add(id, "归属.txt")
                _ = lib.base.run(settings(false, true))
                precondition(lib.copies(id).count == 1, "the case needs an archived copy")
                var choice = clearChoice()
                choice.rollingRetention = true
                let state = lib.base.state
                try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
                var entry = state.loadProgress().values.first { $0.version > 0 }!
                let realKey = entry.sessionID
                var folder = lib.folder(id)
                if mode == "legacy" || mode == "misfiled" {
                    entry.folderName = mode == "legacy" ? "S007-" + String(repeating: "A", count: 24) : "S-" + String(repeating: "f", count: 32)
                    let other = folder.deletingLastPathComponent().appendingPathComponent(entry.folderName)
                    try manager.moveItem(at: folder, to: other)
                    folder = other
                    precondition(entry.publishedStamp == archiveStamp(folder, version: entry.version))
                    state.saveProgress([realKey: entry])
                }
                let manifestURL = folder.appendingPathComponent("versions/00000001/manifest.json")
                if mode == "missing" { try manager.removeItem(at: manifestURL) }
                if mode == "replaced" || mode == "origin" {
                    var object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
                    object["originSessionID"] = "workbuddy:another"
                    let data = try JSONSerialization.data(withJSONObject: object)
                    try data.write(to: manifestURL)
                    if mode == "origin" {
                        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: data), title: "")).write(to: folder.appendingPathComponent("current.json"))
                        entry.sessionID = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:another")
                        entry.publishedStamp = archiveStamp(folder, version: 1)
                        state.saveProgress([entry.sessionID: entry])
                    }
                }
                // The source is gone before the scan: only the archive is left to prove itself.
                try manager.removeItem(at: lib.source(id))
                let before = archiveBytes(folder)
                let now = expire ? dates.now.addingTimeInterval(500 * 86400) : dates.now
                let runner = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                               settings: choice, state: state, onProgress: { _ in })
                let first = standalone ? runner.maintainOnly(now: now) : runner.run(now: now)
                let second = runner.maintainOnly(now: now)
                let label = "归档归属(\(mode)\(expire ? "+500天" : "")\(standalone ? "/独立维护" : "/运行"))"
                let kept = mode == "misfiled" || mode == "legacy" || mode == "origin" || mode == "missing" || mode == "replaced"
                let copies = copiesUnder(folder).count
                if kept {
                    check("\(label)：不移除副本也不过期", first.removedCopies == 0 && first.expiredCount == 0 && copies == 1,
                          "removed=\(first.removedCopies) expired=\(first.expiredCount) copies=\(copies)")
                    check("\(label)：历史版本字节不变且不写成功账本", before == archiveBytes(folder) && !lib.ledger().keys.contains { $0.hasSuffix(folder.lastPathComponent) },
                          "ledger=\(lib.ledger().keys.sorted())")
                    // An old-named folder is kept for good: nothing a later pass does makes its
                    // name provable, so it is counted apart from the sessions that could not be
                    // read this time and that the next archive looks at again. The other kept
                    // modes (misfiled, edited origin, missing, replaced) are still those.
                    if mode == "legacy" {
                        check("\(label)：计入长期保留并说明旧命名", first.keptForGood >= 1 && first.deferredCleanup == 0 && first.failedSessions.contains { $0.contains("旧版命名") },
                              "kept=\(first.keptForGood) deferred=\(first.deferredCleanup) failed=\(first.failedSessions)")
                    } else {
                        check("\(label)：计入跳过并如实提示", first.deferredCleanup >= 1 && first.keptForGood == 0 && !first.failedSessions.isEmpty,
                              "deferred=\(first.deferredCleanup) kept=\(first.keptForGood) failed=\(first.failedSessions)")
                    }
                    check("\(label)：随后的独立维护同样保留", second.removedCopies == 0 && second.expiredCount == 0 && copiesUnder(folder).count == 1,
                          "removed=\(second.removedCopies) expired=\(second.expiredCount)")
                } else {
                    // A folder under its own key: cleaned once, recorded once, and nothing
                    // left to do the second time but delete what the first pass moved out.
                    let removed = first.removedCopies + first.expiredCount + second.removedCopies + second.expiredCount
                    check("\(label)：合法目录照常清理一次", removed == 1 && (expire || copiesUnder(folder).isEmpty),
                          "first=\(first.removedCopies)/\(first.expiredCount) second=\(second.removedCopies)/\(second.expiredCount) copies=\(copiesUnder(folder))")
                    check("\(label)：旧版本先移入、下一轮才删除", first.stagedVersions == 1 && first.deletedVersions == 0 && first.freedBytes == 0
                          && second.stagedVersions == 0 && second.deletedVersions == 1 && second.freedBytes > 0,
                          "first=\(first.stagedVersions)/\(first.deletedVersions)/\(first.freedBytes) second=\(second.stagedVersions)/\(second.deletedVersions)/\(second.freedBytes)")
                    // The ledger stamps a folder that keeps one version, so the pass need not
                    // read it again; a folder that expired has nothing left to stamp.
                    let entries = lib.ledger().keys.filter { $0.hasSuffix(folder.lastPathComponent) }.count
                    check("\(label)：只记一次账", entries == (expire ? 0 : 1), "ledger=\(lib.ledger().keys.sorted())")
                }
            }
        }
    }
}
// candidate-only: end

/// Second review, A3. The blocked set cannot be persisted: its path is taken by a folder,
/// or the file cannot be written. A run that records a session as unreadable then has no
/// durable record of it, so the cleanup after the run and the standalone pass must both keep
/// every copy and every session, and say that maintenance is limited; no ledger entry is
/// written. Another session that is whole and proven is still cleaned on its own.
func cleanupKeepsWhenBlockedSetCannotBeStored() throws {
    for mode in ["path-taken", "unreadable-file"] {
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        let unreadable = "00000000-0000-4000-8000-00000000078a"
        let intact = "00000000-0000-4000-8000-00000000078b"
        try lib.add(unreadable, "不可读.txt")
        try lib.add(intact, "完整.txt")
        _ = lib.base.run(settings(false, true))
        precondition(lib.copies(unreadable).count == 1 && lib.copies(intact).count == 1, "both cases need an archived copy")
        var choice = clearChoice()
        choice.rollingRetention = true
        let state = lib.base.state
        try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
        let blockedURL = state.directory.appendingPathComponent("blocked-v1.json")
        if mode == "path-taken" {
            try manager.createDirectory(at: blockedURL, withIntermediateDirectories: true)
        } else {
            try manager.createDirectory(at: state.directory, withIntermediateDirectories: true)
            try Data("not json".utf8).write(to: blockedURL)
        }
        // The scan sees the source, and it is gone before the run reads it: the run records
        // the session as unreadable, and the record cannot be stored.
        let url = lib.source(unreadable)
        let before = lib.bytes(unreadable), ledgerBefore = lib.ledger().count
        let run = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                    settings: choice, state: state, onProgress: { progress in
            if progress.phase == .importing && progress.completedSessions == 0 { try? manager.removeItem(at: url) }
        })
        let first = run.run(now: dates.now)
        let label = "受阻记录无法持久化(\(mode))"
        check("\(label)：运行报告来源不可用", first.failedSessions.contains { $0.contains("来源文件不可用") }, "failed=\(first.failedSessions)")
        check("\(label)：运行报告维护受限", first.failedSessions.contains { $0.contains("受阻会话记录无法") && $0.contains("未清理文件副本") },
              "failed=\(first.failedSessions)")
        check("\(label)：运行不移除受阻会话也不过期", first.removedCopies == 0 && first.expiredCount == 0 && lib.copies(unreadable).count == 1,
              "removed=\(first.removedCopies) expired=\(first.expiredCount) unreadable=\(lib.copies(unreadable))")
        check("\(label)：受阻会话历史版本字节不变", lib.kept(before, unreadable), "")
        check("\(label)：受阻会话不写账本", !lib.ledger().keys.contains { $0.hasSuffix(lib.folder(unreadable).lastPathComponent) },
              "\(lib.ledger().keys.sorted())")
        let intactAfterRun = lib.copies(intact).count
        if intactAfterRun == 0 {
            check("\(label)：运行后完整会话的副本仍在（运行不得在受阻集不可用时维护）", false, "intact=\(lib.copies(intact))")
            continue
        }
        let alone = run.maintainOnly(now: dates.now)
        // With the path taken by a folder the set can neither be read nor written, so the
        // standalone pass refuses and keeps everything. With a damaged file the run could
        // not read the set but wrote back what it recorded, so the pass reads that set: it
        // keeps the unreadable session and may clean the whole one, which is what the set
        // says. Either way the unreadable session keeps its copies and its history.
        let pathTaken = mode == "path-taken"
        check("\(label)：随后的独立维护保留受阻会话", lib.copies(unreadable).count == 1 && alone.expiredCount == 0,
              "removed=\(alone.removedCopies) unreadable=\(lib.copies(unreadable))")
        check("\(label)：独立维护的回执与实际一致",
              pathTaken ? (alone.removedCopies == 0 && lib.copies(intact).count == intactAfterRun
                           && alone.failedSessions.contains { $0.contains("受阻会话记录无法读取") })
                        : (lib.copies(intact).isEmpty == (alone.removedCopies > 0) && !alone.failedSessions.contains { $0.contains("受阻会话记录无法读取") }),
              "removed=\(alone.removedCopies) intact=\(lib.copies(intact)) failed=\(alone.failedSessions)")
        check("\(label)：独立维护后受阻历史仍不变且无账本", lib.kept(before, unreadable)
              && !lib.ledger().keys.contains { $0.hasSuffix(lib.folder(unreadable).lastPathComponent) }, "\(lib.ledger().keys.sorted())")
        // The path is released. With the path taken, the set on disk holds nothing about the
        // unreadable session (it could not be written), so its cursor, which the run marked
        // as not to be trusted, is what keeps it; the whole session is cleaned on its own.
        try manager.removeItem(at: blockedURL)
        let cursor = state.loadProgress().values.first { $0.folderName == lib.folder(unreadable).lastPathComponent }
        check("\(label)：游标已标记为不可信，阻塞解除后仍保护受阻会话", cursor?.retry == true,
              "cursor=\(String(describing: cursor?.retry))")
        let second = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                       settings: choice, state: state, onProgress: { _ in }).maintainOnly(now: dates.now)
        check("\(label)：阻塞解除后完整会话照常清理而受阻会话保留",
              (pathTaken ? second.removedCopies >= 1 : second.removedCopies == 0) && lib.copies(intact).isEmpty
              && lib.copies(unreadable).count == 1 && lib.kept(before, unreadable),
              "removed=\(second.removedCopies) intact=\(lib.copies(intact)) unreadable=\(lib.copies(unreadable))")
        check("\(label)：只有被清理的会话入账", !lib.ledger().keys.contains { $0.hasSuffix(lib.folder(unreadable).lastPathComponent) }
              && lib.ledger().keys.contains { $0.hasSuffix(lib.folder(intact).lastPathComponent) },
              "\(lib.ledger().keys.sorted())")
    }
}

/// Second review, A3. The retention ledger cannot be written: its path is taken by a
/// folder. A pass that cleaned a session then cannot record it, and says so instead of
/// leaving the cleanup unrecorded; the copies on disk are what the pass committed, and the
/// standalone pass reports the same limitation.
func cleanupReportsWhenLedgerCannotBeWritten() throws {
    let lib = try CleanupLibrary.make()
    defer { remove(lib.base) }
    let id = "00000000-0000-4000-8000-00000000078c"
    try lib.add(id, "账本.txt")
    _ = lib.base.run(settings(false, true))
    precondition(lib.copies(id).count == 1, "the case needs an archived copy")
    let choice = clearChoice()
    let state = lib.base.state
    try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    let ledgerURL = state.directory.appendingPathComponent("retention-v1.json")
    try manager.createDirectory(at: state.directory, withIntermediateDirectories: true)
    try manager.createDirectory(at: ledgerURL, withIntermediateDirectories: true)
    let first = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: state, onProgress: { _ in }).maintainOnly(now: dates.now)
    check("账本无法写入：报告限制", first.failedSessions.contains { $0.contains("清理账本无法写入") }, "failed=\(first.failedSessions)")
    check("账本无法写入：副本已按提交清理", first.removedCopies == 1 && lib.copies(id).isEmpty, "removed=\(first.removedCopies) copies=\(lib.copies(id))")
    check("账本无法写入：路径仍被占用，未虚记账本", manager.fileExists(atPath: ledgerURL.path, isDirectory: nil) == true, "")
    try manager.removeItem(at: ledgerURL)
    let second = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                   settings: choice, state: state, onProgress: { _ in }).maintainOnly(now: dates.now)
    check("账本可写后再次维护不重复清理也不重复报告", second.removedCopies == 0 && !second.failedSessions.contains { $0.contains("清理账本无法写入") },
          "removed=\(second.removedCopies) failed=\(second.failedSessions)")
    check("账本可写后记下这一个会话", lib.ledger().count == 1, "\(lib.ledger().keys.sorted())")
}
// candidate-only: end

// candidate-only: begin
/// A library an older release wrote, from sources that carry a context compaction, is
/// brought up to date by an ordinary rescan: nothing is cleared, every cursor stays, and the
/// sources are parsed again because the import rules are part of their fingerprint. The
/// rescan archives a new version with the summary and the marker, the search index and the
/// handoff follow, and the second rescan finds nothing to do. The old library is built once
/// by probes/run-legacy-lib.zsh against the main tree; its paths arrive in the environment.
func compactionRuleUpgrade() throws {
    // Two libraries written by the build before context compaction existed: one with a
    // complete progress file, one whose progress rows lack sourceStamp and publishedStamp
    // (the shape a still older release left behind).
    let full = ProcessInfo.processInfo.environment["WECONTEXT_LEGACY_HOME"].flatMap { home in
        ProcessInfo.processInfo.environment["WECONTEXT_LEGACY_LIBRARY"].map { (label: "进度完整", home: home, library: $0) } }
    let older = ProcessInfo.processInfo.environment["WECONTEXT_OLDPROGRESS_HOME"].flatMap { home in
        ProcessInfo.processInfo.environment["WECONTEXT_OLDPROGRESS_LIBRARY"].map { (label: "旧进度缺字段", home: home, library: $0) } }
    let cases = [full, older].compactMap { $0 }
    if cases.isEmpty {
        print("SKIP 旧库升级：未提供旧库夹具（WECONTEXT_LEGACY_HOME / WECONTEXT_LEGACY_LIBRARY）")
        return
    }
    for fixture in cases { try compactionRuleUpgradeOn(fixture.label, home: fixture.home, library: fixture.library) }
}

func compactionRuleUpgradeOn(_ label: String, home homePath: String, library libraryPath: String) throws {
    let home = URL(fileURLWithPath: homePath, isDirectory: true), library = URL(fileURLWithPath: libraryPath, isDirectory: true)
    let state = LocalStateStore(directory: home.appendingPathComponent("state", isDirectory: true))
    let reader = ArchiveReader(layout: LibraryLayout(root: library))
    let settings = LocalSettings(historyRange: .year, includeAttachments: false, syncInputFiles: false, syncOutputFiles: false, fileSyncMigrated: true)
    let device = DeviceIdentity(id: "upgrade", name: "Upgrade")
    func run() -> ImportProgress {
        ImportCoordinator(libraryRoot: library, home: home, device: device, settings: settings, state: state, onProgress: { _ in }).run(now: dates.now)
    }
    let summaryText = "旧库压缩摘要：已核对江南店与湖畔店的线索分配，下一步确认北岸商贸的试用开通。"
    let needle = "线索分配"
    func loaded(_ agent: AgentKind) -> LoadedSession? {
        reader.summaries().first { $0.agent == agent }.flatMap { try? reader.load(sessionFolder: $0.folder) }
    }
    func versions(_ agent: AgentKind) -> [String] {
        guard let row = reader.summaries().first(where: { $0.agent == agent }) else { return [] }
        return ((try? manager.contentsOfDirectory(atPath: row.folder.appendingPathComponent("versions").path)) ?? []).sorted()
    }
    func compaction(_ agent: AgentKind) -> (count: Int, markers: Int, version: Int) {
        guard let session = loaded(agent)?.session else { return (-1, -1, -1) }
        return (session.messages.filter { $0.phase == "compaction" }.count, session.markers.values.filter { $0 == "context_compacted" }.count, loaded(agent)?.version ?? -1)
    }
    func handoff(_ agent: AgentKind) -> (handoff: String, conversation: String) {
        guard let row = reader.summaries().first(where: { $0.agent == agent }) else { return ("", "") }
        let folder = row.folder.appendingPathComponent("versions/00000002")
        return ((try? String(contentsOf: folder.appendingPathComponent("HANDOFF.md"), encoding: .utf8)) ?? "",
                (try? String(contentsOf: folder.appendingPathComponent("conversation.md"), encoding: .utf8)) ?? "")
    }
    let before = (codex: compaction(.codex), workbuddy: compaction(.workbuddy))
    let progressBefore = state.loadProgress()
    let progressBytesBefore = try Data(contentsOf: home.appendingPathComponent("state/progress.json"))
    check("[\(label)] 旧库夹具：重扫前没有压缩标记", before.codex.count == 0 && before.codex.markers == 0 && before.workbuddy.count == 0 && before.workbuddy.markers == 0 && before.codex.version == 1 && before.workbuddy.version == 1,
          "codex=\(before.codex) workbuddy=\(before.workbuddy)")
    let oldBytes = [AgentKind.codex, .workbuddy].map { agent in
        (agent, (try? Data(contentsOf: reader.summaries().first { $0.agent == agent }!.folder.appendingPathComponent("versions/00000001/events/session.json"))) ?? Data())
    }
    let first = run()
    let after = (codex: compaction(.codex), workbuddy: compaction(.workbuddy))
    check("[\(label)] 旧库常规重扫重新解析两个来源", first.parsedSessions == 2 && first.skippedUnchanged == 0 && first.failedSessions.isEmpty, "\(first.parsedSessions) \(first.skippedUnchanged) \(first.failedSessions)")
    check("[\(label)] 旧库重扫生成新版本", after.codex.version == 2 && after.workbuddy.version == 2 && versions(.codex) == ["00000001", "00000002"] && versions(.workbuddy) == ["00000001", "00000002"],
          "codex=\(versions(.codex)) workbuddy=\(versions(.workbuddy))")
    check("[\(label)] 旧库重扫后 Codex 有摘要与标记", after.codex.count == 1 && after.codex.markers == 1 && loaded(.codex)?.session.messages.contains { $0.text == summaryText } == true, "\(after.codex)")
    check("[\(label)] 旧库重扫后 WorkBuddy 有摘要与标记", after.workbuddy.count == 1 && after.workbuddy.markers == 1, "\(after.workbuddy)")
    // The old version is kept byte for byte, so a reference to it still resolves. The main
    // tree dropped Codex compacted events, so that old version never had the summary;
    // WorkBuddy archived it as an ordinary assistant message.
    for (agent, bytes) in oldBytes {
        guard let row = reader.summaries().first(where: { $0.agent == agent }) else { continue }
        let now = try Data(contentsOf: row.folder.appendingPathComponent("versions/00000001/events/session.json"))
        let session = try? decode(ArchivedSession.self, now)
        let oldHasSummary = session?.messages.contains { $0.text == summaryText } == true
        check("[\(label)] 旧版本 \(agent.rawValue) 字节不变且无压缩标记", now == bytes && bytes.count > 0 && session != nil && session?.markers.values.contains("context_compacted") == false && oldHasSummary == (agent == .workbuddy),
              "sameBytes=\(now == bytes) bytes=\(bytes.count) hasSummary=\(oldHasSummary)")
    }
    // Every cursor is still there: nothing was cleared, and the two moved to version 2.
    let progressAfter = state.loadProgress()
    check("[\(label)] 旧库重扫不清空进度", progressAfter.count == progressBefore.count && progressAfter.count == 2 && progressBytesBefore.count > 0, "\(progressBefore.count) → \(progressAfter.count)")
    check("[\(label)] 旧库重扫后进度指向新版本", progressAfter.values.allSatisfy { $0.version == 2 && $0.publishedStamp != nil && $0.sourceStamp != nil }, "\(progressAfter.values.map { "\($0.version)" })")
    let settingsAfter = state.loadPreferences()
    check("[\(label)] 旧库重扫保留设置", settingsAfter.settings.historyRange == .year && settingsAfter.settings.includeAttachments == false && settingsAfter.settings.fileSyncMigrated == true, "\(settingsAfter.settings)")
    check("[\(label)] 旧库重扫保留设备", !reader.summaries().isEmpty && reader.summaries().allSatisfy { $0.folder.path.contains("Mac-7fef9479c8bc5a3c86891cb8") }, "\(reader.summaries().map { $0.folder.lastPathComponent })")
    // The second rescan is idempotent.
    let second = run()
    let final = (codex: compaction(.codex), workbuddy: compaction(.workbuddy))
    check("[\(label)] 旧库第二次重扫幂等", second.parsedSessions == 0 && second.skippedUnchanged == 2 && final.codex.version == 2 && final.workbuddy.version == 2 && versions(.codex).count == 2 && versions(.workbuddy).count == 2,
          "parsed=\(second.parsedSessions) skipped=\(second.skippedUnchanged) versions=\(versions(.codex)) \(versions(.workbuddy))")
    // The search index and the handoff both see the summary and its reference.
    let local = home.appendingPathComponent("upgrade-local-" + UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: local, withIntermediateDirectories: true)
    let index = try SearchIndex(url: local.appendingPathComponent("index-visible-102.sqlite"))
    let cache = try LibraryCache(directory: local)
    try cache.refresh(reader: reader, index: index) { _ in }
    let hits = try index.search(SearchQuery(text: needle), limit: 100)
    check("[\(label)] 旧库重扫后搜索索引命中两份摘要", hits.count == 2 && Set(hits.map(\.folderPath)).count == 2, "\(hits.map { $0.folderPath.split(separator: "/").last ?? "" })")
    for agent in [AgentKind.codex, .workbuddy] {
        guard let row = reader.summaries().first(where: { $0.agent == agent }), let session = loaded(agent)?.session else { continue }
        let hit = hits.first { $0.folderPath == row.folder.path }
        check("[\(label)] 旧库重扫后 \(agent.rawValue) 的命中指向压缩消息", hit != nil && hit?.messageID == session.messages.first { $0.text == summaryText }?.id, "\(String(describing: hit?.messageID))")
        let documents = handoff(agent)
        let positions = Dictionary(uniqueKeysWithValues: session.order.enumerated().map { ($0.element, $0.offset + 1) })
        let reference = positions[session.messages.first { $0.text == summaryText }?.id ?? ""] ?? -1
        check("[\(label)] 旧库重扫后 \(agent.rawValue) 交接编号对应压缩摘要", reference > 0 && documents.conversation.contains("**[\(reference)]**") && documents.conversation.contains(summaryText) && !documents.handoff.contains(summaryText),
              "ref=\(reference) handoffHasSummary=\(documents.handoff.contains(summaryText))")
    }
    // (The MCP tools are checked by probes/LegacyUpgradeProbe.swift: they live in SyncCore's
    // Memory module, which this entry does not compile in.)
}

/// Fourth review. An archive the current release filed under its own key is renamed to the
/// shape an earlier release used (`S<digits>-<24 upper hex>`) and only the cursor's
/// folderName follows it: session id, origin, device, source, version, published stamp,
/// current.json, the manifest and the body all stay as they were, and the source is gone.
///
/// The name of an old-style folder hashed the client's session id by a rule that is not kept
/// anywhere in the archive, so nothing on disk can prove that this folder is where that
/// session was filed: a modern archive renamed into that shape and a real old one look the
/// same. So an old-style name is read, searched and handed off as ever, but authorises no
/// deletion: the run-time cleanup and the standalone pass keep every copy and the whole
/// session, now and 500 days on, leave every version byte for byte, write no ledger entry,
/// and say why they kept it. A folder in the current naming under its own key is still
/// cleaned exactly once.
func cleanupKeepsModernArchiveRenamedToLegacyShape() throws {
    func copiesUnder(_ folder: URL) -> [String] {
        let versions = folder.appendingPathComponent("versions")
        return ((try? manager.contentsOfDirectory(atPath: versions.path)) ?? []).sorted().flatMap { version in
            ((try? manager.contentsOfDirectory(atPath: versions.appendingPathComponent(version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
        }
    }
    for expire in [false, true] {
        for standalone in [true, false] {
            let lib = try CleanupLibrary.make()
            defer { remove(lib.base) }
            let id = "00000000-0000-4000-8000-000000000791"
            try lib.add(id, "旧形状.txt")
            _ = lib.base.run(settings(false, true))
            precondition(lib.copies(id).count == 1, "the case needs an archived copy")
            var choice = clearChoice()
            choice.rollingRetention = true
            let state = lib.base.state
            try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
            var entry = state.loadProgress().values.first { $0.version > 0 }!
            let key = entry.sessionID
            var folder = lib.folder(id)
            // Filed by this release under the start of its own key.
            precondition(folder.lastPathComponent == "S-" + key.prefix(32), "the case needs a modern folder under its own key")
            // Renamed to the old shape; only the cursor's folderName follows.
            entry.folderName = "S007-" + String(repeating: "A", count: 24)
            let other = folder.deletingLastPathComponent().appendingPathComponent(entry.folderName)
            try manager.moveItem(at: folder, to: other)
            folder = other
            state.saveProgress([key: entry])
            precondition(entry.publishedStamp == archiveStamp(folder, version: entry.version), "the published stamp still matches")
            // The source is gone before the scan: only the archive is left to prove itself.
            try manager.removeItem(at: lib.source(id))
            let before = archiveBytes(folder)
            let now = expire ? dates.now.addingTimeInterval(500 * 86400) : dates.now
            let runner = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                           settings: choice, state: state, onProgress: { _ in })
            let first = standalone ? runner.maintainOnly(now: now) : runner.run(now: now)
            let second = runner.maintainOnly(now: now)
            let label = "现代目录改名旧形状(\(expire ? "+500天" : "")\(standalone ? "/独立维护" : "/运行"))"
            check("\(label)：不移除副本也不过期", first.removedCopies == 0 && first.expiredCount == 0 && copiesUnder(folder).count == 1,
                  "removed=\(first.removedCopies) expired=\(first.expiredCount) copies=\(copiesUnder(folder))")
            check("\(label)：历史版本字节不变且不写成功账本", before == archiveBytes(folder) && !lib.ledger().keys.contains { $0.hasSuffix(folder.lastPathComponent) },
                  "ledger=\(lib.ledger().keys.sorted())")
            // A modern folder renamed to the old shape reads as a legacy-named one: kept for
            // good, and counted apart from the sessions that could not be read this time.
            check("\(label)：计入长期保留并说明旧命名", first.keptForGood >= 1 && first.deferredCleanup == 0 && first.failedSessions.contains { $0.contains("旧版命名") },
                  "kept=\(first.keptForGood) deferred=\(first.deferredCleanup) failed=\(first.failedSessions)")
            check("\(label)：随后的独立维护同样保留", second.removedCopies == 0 && second.expiredCount == 0 && copiesUnder(folder).count == 1,
                  "removed=\(second.removedCopies) expired=\(second.expiredCount)")
            precondition(folder.path.hasSuffix("/" + entry.folderName), "the folder is the renamed one")
        }
    }
    // The current naming under its own key is still cleaned once, by both entries.
    for standalone in [true, false] {
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        let id = "00000000-0000-4000-8000-000000000792"
        try lib.add(id, "现代.txt")
        _ = lib.base.run(settings(false, true))
        precondition(lib.copies(id).count == 1, "the case needs an archived copy")
        var choice = clearChoice()
        choice.rollingRetention = true
        let state = lib.base.state
        try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
        try manager.removeItem(at: lib.source(id))
        let runner = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                       settings: choice, state: state, onProgress: { _ in })
        let first = standalone ? runner.maintainOnly(now: dates.now) : runner.run(now: dates.now)
        let second = runner.maintainOnly(now: dates.now)
        let label = "现代合法目录\(standalone ? "/独立维护" : "/运行")"
        check("\(label)：照常清理一次", first.removedCopies == 1 && second.removedCopies == 0 && lib.copies(id).isEmpty,
              "first=\(first.removedCopies) second=\(second.removedCopies) copies=\(lib.copies(id))")
        check("\(label)：只记一次账", lib.ledger().keys.filter { $0.hasSuffix(lib.folder(id).lastPathComponent) }.count == 1,
              "ledger=\(lib.ledger().keys.sorted())")
    }
}

/// Fourth review, follow-up. Where a session's identity comes from, read off a real archive
/// the importer wrote, for a client's session id the redactor changes (it looks like a
/// credential) and for one it keeps:
///
/// - `identifier` (the session's id) is the device, the source and the hash of the client's
///   session id as the scan read it;
/// - `originSessionID` in the archive is the redactor's text for that same id;
/// - the progress key is the hash of the device, the source and that same id;
/// - the folder is the start of that key.
///
/// So when the redactor keeps the id, the origin is the id and the archive reproduces the
/// identifier, the key and the folder name; the ownership check passes and the session is
/// cleaned once. When the redactor changes it, the archive holds the redaction mark, not the
/// id, and from the mark neither the identifier nor the key can be taken again: the folder
/// cannot be proven to be where the importer filed this session. Such a session is kept (its
/// copies and the whole session), now and when it would expire, with no ledger entry, and
/// still reads; the pass says why. This gives up the cleanup of those few archives in exchange
/// for never cleaning one that cannot be proven.
///
/// Nothing here prints the client's id: only whether the redactor changed it.
func cleanupDerivesOwnershipFromTheArchive() throws {
    let redacting = "sk-abcdefghijklmnopqrstuvwx"
    let keeping = "01986f3c-5b2f-7cc1-9f3e-2f6f4f8f1a01"
    // Fixture conditions, reported and not crashed on: the case needs one id the redactor
    // changes and one it keeps.
    let fixtureRedacts = Redactor.redact(redacting).redactionCount > 0, fixtureKeeps = Redactor.redact(keeping).redactionCount == 0
    check("夹具：两个来源编号一个被脱敏一个保留", fixtureRedacts && fixtureKeeps, "redacts=\(fixtureRedacts) keeps=\(fixtureKeeps)")
    guard fixtureRedacts && fixtureKeeps else { return }
    for (shape, client) in [("redacted", redacting), ("kept", keeping)] {
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        let id = "derive-" + client
        try lib.add(id, "派生.txt")
        _ = lib.base.run(settings(false, true))
        let state = lib.base.state
        guard let entry = state.loadProgress().values.first(where: { $0.version > 0 }) else { check("派生(\(shape))：会话已归档", false, "no progress entry"); continue }
        let manifestURL = lib.folder(id).appendingPathComponent("versions/00000001/manifest.json")
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = (try? JSONSerialization.jsonObject(with: manifestData)) as? [String: Any],
              let storedOrigin = manifest["originSessionID"] as? String, let storedID = manifest["sessionID"] as? String,
              lib.copies(id).count == 1 else {
            check("夹具(\(shape))：归档带有清单与一份副本", false, "copies=\(lib.copies(id).count) manifestReadable=\(FileManager.default.fileExists(atPath: manifestURL.path))")
            continue
        }
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + id)
        let redactedOnce = Redactor.redact("workbuddy:" + id).text
        // What the importer did, read off the archive.
        check("派生(\(shape))：进度键是原始来源编号的哈希", entry.sessionID == key && lib.folder(id).lastPathComponent == "S-" + key.prefix(32))
        check("派生(\(shape))：会话编号是原始来源编号的哈希", storedID == "artifact/WorkBuddy/" + SHA256Hex.hash(string: "workbuddy:" + id))
        check("派生(\(shape))：归档里的来源编号是脱敏结果", storedOrigin == redactedOnce && Redactor.redact(storedOrigin).text == storedOrigin)
        var choice = clearChoice()
        choice.rollingRetention = true
        try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
        try manager.removeItem(at: lib.source(id))
        // From the stored origin alone: can the identifier and the key be taken again?
        let originRederives = storedID == "artifact/WorkBuddy/" + SHA256Hex.hash(string: storedOrigin)
            && key == SHA256Hex.hash(string: "artifact|workbuddy|" + storedOrigin)
        check("派生(\(shape))：归档内的来源编号能否重算会话编号与进度键", originRederives == (shape == "kept"),
              "redacted=\(shape == "redacted") rederives=\(originRederives)")
        for expire in [false, true] {
            for standalone in [true, false] {
                let lib = try CleanupLibrary.make()
                defer { remove(lib.base) }
                try lib.add(id, "派生.txt")
                _ = lib.base.run(settings(false, true))
                guard lib.copies(id).count == 1 else {
                    check("夹具(\(shape))：会话带一份已归档副本", false, "copies=\(lib.copies(id).count)")
                    continue
                }
                var choice = clearChoice()
                choice.rollingRetention = true
                let state = lib.base.state
                try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
                try manager.removeItem(at: lib.source(id))
                let now = expire ? dates.now.addingTimeInterval(500 * 86400) : dates.now
                let runner = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                               settings: choice, state: state, onProgress: { _ in })
                let first = standalone ? runner.maintainOnly(now: now) : runner.run(now: now)
                let second = runner.maintainOnly(now: now)
                let label = "来源编号\(shape == "redacted" ? "被脱敏" : "未脱敏")的会话\(expire ? "+500天" : "")\(standalone ? "/独立维护" : "/运行"))"
                if shape == "kept" {
                    check("\(label)：照常清理一次", first.removedCopies + first.expiredCount == 1 && (expire || lib.copies(id).isEmpty),
                          "first=\(first.removedCopies)/\(first.expiredCount) deferred=\(first.deferredCleanup) failed=\(first.failedSessions)")
                    check("\(label)：再次维护不重复", second.removedCopies == 0 && second.expiredCount == 0)
                    // 1.5.6: the ledger stamps a folder that keeps one version; one that
                    // expired has nothing left to stamp.
                    check("\(label)：写入成功账本", lib.ledger().keys.contains { $0.hasSuffix(lib.folder(id).lastPathComponent) } == !expire,
                          "ledger=\(lib.ledger().keys.sorted())")
                } else {
                    check("\(label)：不移除副本也不过期", first.removedCopies == 0 && first.expiredCount == 0 && lib.copies(id).count == 1,
                          "first=\(first.removedCopies)/\(first.expiredCount) deferred=\(first.deferredCleanup) failed=\(first.failedSessions)")
                    check("\(label)：历史版本字节不变且不写成功账本", !lib.ledger().keys.contains { $0.hasSuffix(lib.folder(id).lastPathComponent) },
                          "ledger=\(lib.ledger().keys.sorted())")
                    // The redacted origin is kept for good, apart from the sessions that could
                    // not be read this time, and the pass says the origin was redacted.
                    check("\(label)：计入长期保留并说明来源编号已脱敏", first.keptForGood >= 1 && first.deferredCleanup == 0 && first.failedSessions.contains { $0.contains("来源编号已脱敏") },
                          "kept=\(first.keptForGood) deferred=\(first.deferredCleanup) failed=\(first.failedSessions)")
                    check("\(label)：随后的独立维护同样保留", second.removedCopies == 0 && second.expiredCount == 0 && lib.copies(id).count == 1)
                }
            }
        }
    }
}
/// Fourth review, follow-up. What a run does with a modern archive that was renamed to the old
/// shape, once its source is back and the session is read completely again.
///
/// The run files a session under the name its cursor already has, so the archive is written
/// where the cursor says, under the old-style name, and no second folder is made. The name
/// still cannot be proven, so the cleanup stays paused for that session: the pass keeps its
/// copies and the session and says why. Nothing is renamed, moved, merged or deleted to make
/// it so; this records that the pause does not lift by re-archiving, which is why the pass
/// makes no promise about it.
func cleanupStaysPausedAfterLegacyNamedArchiveIsRearchived() throws {
    let lib = try CleanupLibrary.make()
    defer { remove(lib.base) }
    let id = "00000000-0000-4000-8000-000000000793"
    try lib.add(id, "重扫.txt")
    _ = lib.base.run(settings(false, true))
    guard lib.copies(id).count == 1 else { check("夹具：会话带一份已归档副本", false, "copies=\(lib.copies(id).count)"); return }
    var choice = clearChoice()
    choice.rollingRetention = true
    let state = lib.base.state
    try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
    var entry = state.loadProgress().values.first { $0.version > 0 }!
    let key = entry.sessionID
    let modernName = lib.folder(id).lastPathComponent
    precondition(modernName == "S-" + key.prefix(32), "the case needs a modern folder")
    // Renamed to the old shape; only the cursor's folderName follows; the source goes away.
    let legacyName = "S007-" + String(repeating: "A", count: 24)
    entry.folderName = legacyName
    let renamed = lib.folder(id).deletingLastPathComponent().appendingPathComponent(legacyName)
    try manager.moveItem(at: lib.folder(id), to: renamed)
    state.saveProgress([key: entry])
    let source = lib.source(id)
    let hidden = source.deletingLastPathComponent().appendingPathComponent("away-" + source.lastPathComponent)
    try manager.moveItem(at: source, to: hidden)
    let agentFolder = renamed.deletingLastPathComponent()
    func foldersHere() -> [String] { ((try? manager.contentsOfDirectory(atPath: agentFolder.path)) ?? []).filter { $0.hasPrefix("S") }.sorted() }
    check("改名旧形状：归档目录下只有一个会话目录", foldersHere() == [legacyName], "folders=\(foldersHere())")
    // The source is back and has changed (one more user line), so the run reads the session
    // completely and archives it again.
    try manager.moveItem(at: hidden, to: source)
    _ = try lib.add(id, "重扫.txt")
    let before = (try? Data(contentsOf: source)) ?? Data()
    try (before + Source.userText("u-" + id + "-later", "继续")).write(to: source)
    let rerun = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                   settings: choice, state: state, onProgress: { _ in }).run(now: dates.now)
    let after = state.loadProgress()[key]
    let folders = foldersHere()
    check("来源恢复并完整重扫：沿用进度里的旧目录名，不重复建库", folders == [legacyName] && after?.folderName == legacyName && rerun.skippedByType == 0,
          "folders=\(folders) cursorFolder=\(String(describing: after?.folderName)) parsed=\(rerun.parsedSessions) skippedByType=\(rerun.skippedByType)")
    check("来源恢复并完整重扫：写入旧命名目录的新版本", (after?.version ?? 0) >= 2 && manager.fileExists(atPath: renamed.appendingPathComponent(String(format: "versions/%08d", after?.version ?? 0)).path),
          "version=\(String(describing: after?.version))")
    // The name is still the old shape, so the pause holds on both entries.
    let alone = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                  settings: choice, state: state, onProgress: { _ in }).maintainOnly(now: dates.now)
    let copies = ((try? manager.contentsOfDirectory(atPath: renamed.appendingPathComponent("versions").path)) ?? []).sorted().flatMap { version in
        ((try? manager.contentsOfDirectory(atPath: renamed.appendingPathComponent("versions/" + version + "/files").path)) ?? []).sorted().map { version + "/" + $0 }
    }
    check("重扫后独立维护仍保留副本", alone.removedCopies == 0 && !copies.isEmpty && alone.failedSessions.contains { $0.contains("旧版命名") },
          "removed=\(alone.removedCopies) copies=\(copies.count) failed=\(alone.failedSessions)")
    check("重扫后不写成功账本", !lib.ledger().keys.contains { $0.hasSuffix(legacyName) }, "ledger=\(lib.ledger().keys.sorted())")
    // The reader still opens it, under either naming.
    let reader = ArchiveReader(layout: LibraryLayout(root: lib.base.library))
    let summaries = reader.summaries()
    check("旧命名归档仍被读取", summaries.contains { $0.folder.lastPathComponent == legacyName }, "folders=\(summaries.map { $0.folder.lastPathComponent })")
}
/// Fourth review, blocking item 1. A session whose client's session id the redactor changes
/// is archived by the real importer under the modern naming, from the original id; the
/// archive keeps only the redaction mark as its origin. Reading and deletion are two
/// different questions about that folder, and this is the reading half: through the real
/// ArchiveReader (full and transcript-first), the real LibraryCache and SearchIndex, the
/// handoff file and the click-time re-check, the archived session must open like any other,
/// because the pointer, the manifest and the body agree down to the origin and the folder is
/// where the importer filed it. Nothing of the client's id is recovered: the archive's own
/// stored origin is what every check reads. A control with an unredacted id is read the same
/// way, and the UUID, path, e-mail and telephone shapes are each covered, so the fix is not
/// tied to one kind of id. The deletion half stays paused for the redacted id only: both
/// entries keep the copy and the whole session now and 500 days on, write no ledger entry,
/// and count it as kept for good, not as unreadable this time.
func redactedOriginArchiveStillReads() throws {
    // A path is a shape neither redactor changes (the fourth review found the same), so a
    // path-shaped id is an unredacted one: it goes through the whole chain as the uuid, the
    // e-mail and the telephone do below, and is archived under its own key. A WorkBuddy source
    // names its session after its file and a file name cannot hold a slash, so the path shape
    // is covered on the redactor alone, as the fourth review covered it.
    let pathOrigin = "workbuddy:derive-/Users/example/mock/015"
    let pathStored = Redactor.redact(pathOrigin).text
    precondition(pathStored == pathOrigin, "neither redactor changes a path-shaped id: \(pathStored)")
    check("path：路径形状的编号不被脱敏，走未脱敏链路", pathStored == pathOrigin, "")
    for (tag, id) in [("uuid", "01986f3c-5b2f-7cc1-9f3e-2f6f4f8f1a31"),
                      ("mail", "sample@example.invalid"), ("phone", "13800000000"), ("masked", "sk-" + String(repeating: "Z", count: 42))] {
        let raw = "workbuddy:derive-" + id
        precondition(raw == "workbuddy:" + "derive-" + id && !id.contains("/"), "fixture \(tag): the source file name is the client's session id")
        let stored = Redactor.redact(raw).text
        let redacted = stored != raw
        precondition(tag == "masked" ? redacted : !redacted, "fixture \(tag): the redactor \(redacted ? "changes" : "keeps") this id")
        precondition(stored == Redactor.redact(stored).text, "fixture \(tag): the stored origin is stable under the redactor")
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        let sid = "derive-" + id
        try lib.add(sid, "审计.txt")
        let first = lib.base.run(settings(false, true))
        precondition(first.importedThisRun == 1 && lib.copies(sid).count == 1, "fixture \(tag): the session is archived with one copy")
        let folder = lib.folder(sid)
        precondition(folder.lastPathComponent == "S-" + SHA256Hex.hash(string: "artifact|workbuddy|" + raw).prefix(32), "fixture \(tag): filed under the modern naming from the original id")
        let manifest = try decode(Manifest.self, Data(contentsOf: folder.appendingPathComponent("versions/00000001/manifest.json")))
        precondition(manifest.originSessionID == stored && manifest.sessionID == "artifact/WorkBuddy/" + SHA256Hex.hash(string: raw),
                     "fixture \(tag): the manifest keeps the redactor's text as origin and the hash of the original as id")
        // The reading half, with an empty cache and a fresh index.
        let reader = lib.base.reader
        let dir = Source.scratch("redacted-read-")
        let full = try reader.load(sessionFolder: folder)
        let transcript = try reader.loadTranscriptFirst(sessionFolder: folder)
        check("\(tag)：完整加载读回归档", full.version == 1 && full.session.id == manifest.sessionID && full.session.originSessionID == stored, "\(full.version) \(full.session.id)")
        check("\(tag)：正文优先加载读回归档", transcript.version == 1 && transcript.session.id == manifest.sessionID, "\(transcript.version)")
        let index = try SearchIndex(url: dir.appendingPathComponent("audit.sqlite"))
        let cache = try LibraryCache(directory: dir)
        try cache.refresh(reader: reader, index: index) { _ in }
        let rows = try cache.snapshot()
        let hits = try index.search(SearchQuery(text: "开始"), limit: 20)
        let cached = try cache.load(rows[0])
        check("\(tag)：真实缓存列出并读回", rows.count == 1 && rows[0].folder == folder && cached.session.id == manifest.sessionID && cached.version == 1, "rows=\(rows.count)")
        check("\(tag)：真实索引搜索命中正文", hits.count == 1 && hits[0].folderPath == folder.path, "hits=\(hits.count)")
        let handoff = try Data(contentsOf: full.handoffURL)
        let writtenHandoff = try Data(contentsOf: folder.appendingPathComponent("versions/00000001/HANDOFF.md"))
        check("\(tag)：交接文件可读", handoff.count > 0 && handoff == writtenHandoff, "bytes=\(handoff.count)")
        let file = full.verifiableFiles.first
        precondition(file != nil, "fixture \(tag): the archived copy is a verifiable file")
        check("\(tag)：点击复核通过", full.reverifyFile(file!) == .verified, "\(full.reverifyFile(file!))")
        var terminal = false, batchURL = false, batchState = FileVerificationState.unverified
        let verifier = SessionFileVerifier()
        verifier.verify(cached, generation: 3) { snapshot, generation, outcome in
            if generation != 3 { return }
            if outcome != nil { batchURL = snapshot.fileURL(file!) != nil; batchState = snapshot.fileVerification(file!); terminal = true }
        }
        let deadline = Date().addingTimeInterval(20)
        while !terminal && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        check("\(tag)：缓存快照批量校验通过并提供链接", terminal && batchURL && batchState == .verified, "state=\(batchState)")
        check("\(tag)：缓存快照点击复核通过", cached.reverifyFile(file!) == .verified, "\(cached.reverifyFile(file!))")
        try? manager.removeItem(at: dir)
        // The deletion half, on both entries, now and 500 days on. The unredacted id is
        // cleaned once as ever; the redacted one is kept for good, and said so.
        var choice = clearChoice()
        choice.rollingRetention = true
        try lib.base.state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
        try manager.removeItem(at: lib.source(sid))
        let before = archiveBytes(folder)
        var struck = 0
        for standalone in [true, false] {
            for days in [0, 500] {
                let runner = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                               settings: choice, state: lib.base.state, onProgress: { _ in })
                let now = dates.now.addingTimeInterval(Double(days * 86400))
                let result = standalone ? runner.maintainOnly(now: now) : runner.run(now: now)
                struck += result.removedCopies
                let label = "\(tag)\(standalone ? "/独立维护" : "/运行")\(days == 500 ? "+500天" : "")"
                if redacted {
                    check("\(label)：不移除副本也不过期", result.removedCopies == 0 && result.expiredCount == 0 && lib.copies(sid).count == 1,
                          "removed=\(result.removedCopies) expired=\(result.expiredCount) copies=\(lib.copies(sid).count)")
                    check("\(label)：历史字节不变且不写成功账本", before == archiveBytes(folder) && !lib.ledger().keys.contains { $0.hasSuffix(folder.lastPathComponent) },
                          "same=\(before == archiveBytes(folder)) ledger=\(lib.ledger().keys.sorted())")
                    check("\(label)：计入长期保留而非暂时受阻", result.keptForGood >= 1 && result.deferredCleanup == 0 && result.failedSessions.contains { $0.contains("来源编号已脱敏") } && !result.failedSessions.contains { $0.contains("身份不一致") },
                          "kept=\(result.keptForGood) deferred=\(result.deferredCleanup) failed=\(result.failedSessions)")
                    let keptNote = String(result.keptForGood) + " 个会话无法核实归档归属，已长期保留"
                    check("\(label)：清理提示区分长期保留与暂时受阻", result.cleanupNotes.contains { $0.hasPrefix(keptNote) } && !result.cleanupNotes.contains { $0.contains("本次未能完整读取") },
                          "notes=\(result.cleanupNotes)")
                } else if standalone && days == 0 {
                    // The unredacted id is cleaned once, as ever, and recorded once.
                    check("\(label)：未脱敏的编号照常清理一次", result.removedCopies == 1 && result.keptForGood == 0 && result.deferredCleanup == 0, "removed=\(result.removedCopies) kept=\(result.keptForGood) deferred=\(result.deferredCleanup) failed=\(result.failedSessions)")
                } else if !standalone && days == 0 {
                    // The standalone entry, run first above, has already cleaned the one copy
                    // this session had, and then expired it 500 days on. The run entry finds
                    // nothing left to remove or to expire, and has no ledger entry to write: a
                    // folder that expired has nothing left to stamp. Across both entries it is
                    // cleaned exactly once, and never counted as kept for good.
                    let suffix = folder.lastPathComponent
                    let entries = lib.ledger().keys.filter { $0.hasSuffix(suffix) }.count
                    let remaining = lib.copies(sid).count
                    check("\(label)：未脱敏的编号照常清理一次（两入口合计）", struck == 1 && result.removedCopies == 0 && result.expiredCount == 0
                          && remaining == 0 && entries == 0 && result.keptForGood == 0, "struck=\(struck) removed=\(result.removedCopies) expired=\(result.expiredCount) copies=\(remaining) ledger=\(entries) kept=\(result.keptForGood) failed=\(result.failedSessions)")
                }
            }
        }
    }
}
// candidate-only: end

/// Fifth review, blocking item 1. Two sessions' bodies must never be merged into one archive.
/// A redacted session A is archived by the real importer under the modern naming, then its
/// folder is moved whole to the directory B's key files B under, A's source goes away, and B's
/// source appears. The folder still reads (the redactor changed A's id, so the chain alone
/// vouches for it and its name cannot be proven its own), which in the fifth round let B's
/// body be appended to A's under A's id, with B's cursor advanced to a success. Now, before
/// any of the stored body, attachments or changes is reused, the id this source derives is
/// compared with the one the archive stores; a mismatch is refused: nothing is written, every
/// byte of A's archive stays as it was, B is reported, B's cursor says the session is to be
/// read again (version 0, retry), and the cleanup keeps away from the folder on both entries.
/// The same holds when B's id is redacted too, so both stored origins are masked. A modern
/// archive of an unredacted A moved to B's directory is refused as before, and a redacted A
/// appended in place, from its own source, still goes to a second version with both bodies.
func crossSessionWriteIntoRedactedArchiveIsRefused() throws {
    let redactedA = "derive-sk-" + String(repeating: "Z", count: 42)
    let redactedB = "derive-sk-" + String(repeating: "Y", count: 42)
    for (mode, a, b, moves) in [("unredacted-moved", "case-A", "case-B", true), ("redacted-moved", redactedA, "case-B", true),
                                ("both-redacted-moved", redactedA, redactedB, true), ("redacted-in-place", redactedA, redactedA, false)] {
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        try lib.add(a, "A.txt")
        try (try Source.userText("qa", "Only Alpha")).write(to: lib.source(a))
        let initial = lib.base.run(settings(false, true))
        let old: LoadedSession? = try? lib.base.reader.load(sessionFolder: lib.folder(a))
        precondition(initial.importedThisRun == 1 && old != nil, "\(mode): A is archived and reads back")
        precondition(old!.session.messages.map(\.text) == ["Only Alpha"], "\(mode): A holds Alpha alone")
        try manager.removeItem(at: lib.source(a))
        if moves { try manager.moveItem(at: lib.folder(a), to: lib.folder(b)) }
        let before = lib.bytes(b)
        let folder = lib.folder(b)
        let state = lib.base.state
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + b)
        try (try Source.userText("qb", "Only Beta")).write(to: lib.source(b))
        let result = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                       settings: settings(false, true), state: state, onProgress: { _ in }).run(now: dates.now)
        let fresh = try? lib.base.reader.load(sessionFolder: folder)
        let idB = "artifact/WorkBuddy/" + SHA256Hex.hash(string: "workbuddy:" + b)
        if moves {
            // Refused: nothing of A's archive changed, B's body is nowhere in it, and B's
            // cursor records no success. An unredacted A is refused as it always was (its
            // folder no longer reads under B's name, so the prior version fails to load and
            // the write is refused before any identity is compared): the folder does not
            // read back and B has no cursor at all. A redacted A reads back as A, since the
            // chain alone vouches for it, and the identity comparison is what refuses the
            // write; B's cursor then says the session is to be read again.
            let redactedMove = a != "case-A"
            check("\(mode)：拒绝合并，不写入新版本", result.importedThisRun == 0 && result.updatedThisRun == 0 && lib.versions(b) == ["00000001"],
                  "imported=\(result.importedThisRun) updated=\(result.updatedThisRun) versions=\(lib.versions(b))")
            check("\(mode)：原归档逐字节不变", before == lib.bytes(b), "same=\(before == lib.bytes(b))")
            check("\(mode)：磁盘上只有 A 的正文，仍是 A 的编号", redactedMove
                  ? (fresh?.session.id == old?.session.id && fresh?.session.id != idB && fresh?.session.messages.map(\.text) == ["Only Alpha"])
                  : (fresh == nil && String(decoding: lib.bytes(b)["versions/00000001/events/session.json"] ?? Data(), as: UTF8.self).contains("Only Alpha")
                     && !String(decoding: lib.bytes(b)["versions/00000001/events/session.json"] ?? Data(), as: UTF8.self).contains("Only Beta")),
                  "id=\(String(describing: fresh?.session.id)) messages=\(String(describing: fresh?.session.messages.map(\.text)))")
            check("\(mode)：报告冲突而非成功", !result.failedSessions.isEmpty && result.failedSessions.contains { $0.contains("已保留原档案") },
                  "failed=\(result.failedSessions)")
            let entry = state.loadProgress()[key]
            check("\(mode)：B 不记成功进度且保留重试", (entry?.version ?? 0) == 0 && (redactedMove ? entry?.retry == true : entry == nil),
                  "version=\(String(describing: entry?.version)) retry=\(String(describing: entry?.retry))")
            // The cleanup keeps away from the folder on both entries: nothing removed, no
            // success ledger entry, every version byte for byte.
            var choice = clearChoice()
            choice.rollingRetention = true
            try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
            let kept = archiveBytes(folder)
            for standalone in [true, false] {
                let runner = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                               settings: choice, state: state, onProgress: { _ in })
                let pass = standalone ? runner.maintainOnly(now: dates.now) : runner.run(now: dates.now)
                let label = "\(mode)\(standalone ? "/独立维护" : "/运行")"
                check("\(label)：不清理、不过期、不写成功账本", pass.removedCopies == 0 && pass.expiredCount == 0 && kept == archiveBytes(folder) && !lib.ledger().keys.contains { $0.hasSuffix(folder.lastPathComponent) },
                      "removed=\(pass.removedCopies) expired=\(pass.expiredCount) same=\(kept == archiveBytes(folder)) ledger=\(lib.ledger().keys.sorted())")
            }
        } else {
            // In place, from its own source: the second version carries both bodies under the
            // same id, and the cursor advances as for any session.
            check("\(mode)：原位追加写入第二版且编号不变", result.updatedThisRun == 1 && result.failedSessions.isEmpty && lib.versions(b) == ["00000001", "00000002"]
                  && fresh?.session.id == old?.session.id && fresh?.session.id == idB && fresh?.session.messages.map(\.text) == ["Only Alpha", "Only Beta"],
                  "updated=\(result.updatedThisRun) failed=\(result.failedSessions) versions=\(lib.versions(b)) id=\(String(describing: fresh?.session.id)) messages=\(String(describing: fresh?.session.messages.map(\.text)))")
            let entry = state.loadProgress()[key]
            check("\(mode)：进度推进到第二版", entry?.version == 2 && entry?.retry == false, "version=\(String(describing: entry?.version)) retry=\(String(describing: entry?.retry))")
        }
    }
}

/// The same refusal when the receiving session already has a cursor of its own. B is archived
/// once (so its cursor names version 1), then A's folder replaces B's whole. B's source grows
/// and the run reads it: the folder holds A, so the id this source derives is not the one the
/// archive stores, and the write is refused. B's cursor is not advanced; it is kept at the
/// version it really published and made to say the session is to be read again. The fifth
/// round merged A's body into B's here too, and marked B a success.
func crossSessionWriteOntoCursorIsRefused() throws {
    let redactedA = "derive-sk-" + String(repeating: "Z", count: 42)
    for (mode, a) in [("redacted", redactedA), ("unredacted", "case-A")] {
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        let b = "case-B"
        try lib.add(b, "B.txt")
        try (try Source.userText("qb0", "Only Beta zero")).write(to: lib.source(b))
        _ = lib.base.run(settings(false, true))
        let state = lib.base.state
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + b)
        precondition(state.loadProgress()[key]?.version == 1 && lib.versions(b) == ["00000001"], "\(mode): B is archived once")
        try lib.add(a, "A.txt")
        try (try Source.userText("qa", "Only Alpha")).write(to: lib.source(a))
        _ = lib.base.run(settings(false, true))
        precondition((try? lib.base.reader.load(sessionFolder: lib.folder(a))) != nil, "\(mode): A is archived")
        try manager.removeItem(at: lib.source(a))
        try manager.removeItem(at: lib.folder(b))
        try manager.moveItem(at: lib.folder(a), to: lib.folder(b))
        let before = lib.bytes(b)
        try (try Source.userText("qb1", "Only Beta one")).write(to: lib.source(b))
        let result = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                       settings: settings(false, true), state: state, onProgress: { _ in }).run(now: dates.now)
        let fresh = try? lib.base.reader.load(sessionFolder: lib.folder(b))
        check("已有进度(\(mode))：拒绝合并，不写入新版本", result.importedThisRun == 0 && result.updatedThisRun == 0 && lib.versions(b) == ["00000001"],
              "imported=\(result.importedThisRun) updated=\(result.updatedThisRun) versions=\(lib.versions(b))")
        check("已有进度(\(mode))：原归档逐字节不变", before == lib.bytes(b), "same=\(before == lib.bytes(b))")
        check("已有进度(\(mode))：磁盘上只有 A 的正文", (fresh == nil && mode == "unredacted") || (fresh?.session.messages.map(\.text) == ["Only Alpha"]),
              "loaded=\(fresh != nil) messages=\(String(describing: fresh?.session.messages.map(\.text)))")
        check("已有进度(\(mode))：报告冲突而非成功", result.failedSessions.contains { $0.contains("已保留原档案") }, "failed=\(result.failedSessions)")
        let entry = state.loadProgress()[key]
        check("已有进度(\(mode))：B 的进度停在上次真正发布的版本并保留重试", entry?.version == 1 && entry?.retry == true,
              "version=\(String(describing: entry?.version)) retry=\(String(describing: entry?.retry))")
    }
}

/// Sixth review, the one release blocker. The refusal above was asked of the current naming
/// only. Under an older release's name an archive still reads (`ArchiveOwnership.readable`
/// holds it to the identity chain alone), so when B's old-named folder was replaced whole by
/// A's, the conversion's own filter declined to build on A's body, and the writer then
/// published B's body as the next version of A's folder: one directory holding A's and B's
/// versions, B's cursor advanced to a success, nothing reported. The identity is now asked
/// of the archive before any conversion, for every naming alike.
///
/// Eight groups. B is archived to v1, then (half the groups) migrated to the older naming
/// exactly as the old-named rescan test migrates it, and publishes v2 from there. A is
/// archived to v2 beside it, A's source goes away, and A's folder replaces B's whole. B's
/// source grows and the run reads it. In place, from B's own source, the folder is built on
/// as ever: v3 carries the three Beta messages. Replaced by A, ordinary, redacted, or with B
/// redacted too, the write is refused under either naming: the directory keeps every byte,
/// the conflict is reported, B's cursor stays at v2 and says the session is to be read
/// again, the blocked record names the folder, and neither cleanup entry removes, expires or
/// writes a success ledger entry for it.
func crossSessionWriteOntoLegacyNamedFolderIsRefused() throws {
    let redactedA = "derive-sk-" + String(repeating: "Z", count: 42)
    let redactedB = "derive-sk-" + String(repeating: "Y", count: 42)
    for legacy in [false, true] {
        for (mode, a, b) in [("own", "", "case-B"), ("ordinary", "case-A", "case-B"),
                             ("redacted", redactedA, "case-B"), ("both-redacted", redactedA, redactedB)] {
            let lib = try CleanupLibrary.make()
            defer { remove(lib.base) }
            let state = lib.base.state
            let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + b)
            let label = (legacy ? "旧命名/" : "现代/") + mode
            try lib.add(b, "B0.txt")
            let b0 = try Source.userText("qb0", "Only Beta zero")
            try b0.write(to: lib.source(b))
            _ = lib.base.run(settings(false, true))
            let idB = try lib.base.reader.load(sessionFolder: lib.folder(b)).session.id
            var target = lib.folder(b)
            if legacy {
                var progress = state.loadProgress()
                let name = LibraryLayout.sessionFolderName(sequence: 1, sessionID: "workbuddy:" + b)
                target = target.deletingLastPathComponent().appendingPathComponent(name)
                try manager.moveItem(at: lib.folder(b), to: target)
                progress[key]!.folderName = name
                state.saveProgress(progress)
            }
            // B publishes v2 from where its cursor says: no body, manifest or pointer is
            // edited to misplace anything.
            let b1 = try b0 + Data([10]) + Source.userText("qb1", "Only Beta one")
            try b1.write(to: lib.source(b))
            _ = lib.base.run(settings(false, true))
            let published = state.loadProgress()[key]!
            let publishedSession = try lib.base.reader.load(sessionFolder: target)
            precondition(published.version == 2 && !published.retry && published.publishedStamp == archiveStamp(target, version: 2)
                         && publishedSession.session.id == idB, "\(label): B published v2 from its own folder")
            if mode != "own" {
                try lib.add(a, "A.txt")
                let a0 = try Source.userText("qa0", "Only Alpha zero")
                try a0.write(to: lib.source(a))
                _ = lib.base.run(settings(false, true))
                try (a0 + Data([10]) + Source.userText("qa1", "Only Alpha one")).write(to: lib.source(a))
                _ = lib.base.run(settings(false, true))
                let archivedA = try lib.base.reader.load(sessionFolder: lib.folder(a))
                precondition(archivedA.version == 2, "\(label): A is archived to v2")
                try manager.removeItem(at: lib.source(a))
                // A's folder replaces B's whole; B's own folder is kept outside the library.
                try manager.moveItem(at: target, to: lib.base.home.appendingPathComponent("backup-B"))
                try manager.moveItem(at: lib.folder(a), to: target)
            }
            let before = archiveBytes(target)
            if mode != "own" {
                // The directory is A's now, and the cursor still says B published v2 here. A
                // redacted A reads back as A under B's name (the chain alone vouches for it);
                // an unredacted A under the current naming does not read at all, since its
                // name is not where its own key files it, while under the older naming it
                // reads as A as ever. Whichever way, the refusal is asked of what the run
                // finds, not of what reads.
                let other = try? lib.base.reader.load(sessionFolder: target)
                precondition((other == nil && !legacy && mode == "ordinary")
                             || (other?.version == 2 && other?.session.id != idB && other?.session.messages.map(\.text) == ["Only Alpha zero", "Only Alpha one"]),
                             "\(label): the target is A's v2 or, under the current naming, an unredacted A that does not read")
            }
            try (b1 + Data([10]) + Source.userText("qb2", "Only Beta two")).write(to: lib.source(b))
            let result = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                           settings: settings(false, true), state: state, onProgress: { _ in }).run(now: dates.now)
            let after = state.loadProgress()[key]!
            let fresh = try? lib.base.reader.load(sessionFolder: target)
            let blocked = (try? state.readBlocked()) ?? [:]
            let versions = ((try? manager.contentsOfDirectory(atPath: target.appendingPathComponent("versions").path)) ?? []).sorted()
            let recorded = blocked.values.contains { $0.deviceID == "artifact" && $0.source == .workbuddy && $0.folderName == target.lastPathComponent && $0.sessionID == key }
            if mode == "own" {
                // In place, from B's own source: built on as ever, under either naming.
                check("\(label)：原位追加写入第三版", result.updatedThisRun == 1 && result.failedSessions.isEmpty && versions == ["00000001", "00000002", "00000003"]
                      && fresh?.session.id == idB && fresh?.session.messages.map(\.text) == ["Only Beta zero", "Only Beta one", "Only Beta two"],
                      "updated=\(result.updatedThisRun) failed=\(result.failedSessions) versions=\(versions) id=\(String(describing: fresh?.session.id)) messages=\(String(describing: fresh?.session.messages.map(\.text)))")
                check("\(label)：进度推进到第三版，无受阻记录", after.version == 3 && after.retry == false && publishedStamp(after, folder: target, version: 3) && !recorded,
                      "version=\(after.version) retry=\(after.retry) blocked=\(blocked.count)")
            } else {
                check("\(label)：拒绝写入，目录全部字节不变", before == archiveBytes(target) && result.importedThisRun == 0 && result.updatedThisRun == 0 && versions == ["00000001", "00000002"],
                      "same=\(before == archiveBytes(target)) imported=\(result.importedThisRun) updated=\(result.updatedThisRun) versions=\(versions)")
                check("\(label)：当前正文仍是 A 的两条，或不可读", (fresh == nil && !legacy && mode == "ordinary")
                      || (fresh?.session.id != idB && fresh?.session.messages.map(\.text) == ["Only Alpha zero", "Only Alpha one"]),
                      "id=\(String(describing: fresh?.session.id)) messages=\(String(describing: fresh?.session.messages.map(\.text)))")
                check("\(label)：报告冲突而非成功", result.failedSessions.contains { $0.contains("已保留原档案") }, "failed=\(result.failedSessions)")
                check("\(label)：B 的进度停在上次真正发布的版本并保留重试", after.version == 2 && after.retry == true && after.publishedStamp == published.publishedStamp,
                      "version=\(after.version) retry=\(after.retry) stamp=\(String(describing: after.publishedStamp))")
                check("\(label)：受阻记录指向该目录", recorded, "blocked=\(blocked.values.map { $0.archiveID }.sorted())")
                // Neither cleanup entry removes, expires or writes a success ledger entry for
                // the folder, and the directory keeps its bytes through both.
                var choice = clearChoice()
                choice.rollingRetention = true
                try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
                for standalone in [true, false] {
                    let runner = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                                   settings: choice, state: state, onProgress: { _ in })
                    let pass = standalone ? runner.maintainOnly(now: dates.now) : runner.run(now: dates.now)
                    let entry = "\(label)\(standalone ? "/独立维护" : "/运行")"
                    check("\(entry)：不删除、不过期、不写成功账本、原字节不变", pass.removedCopies == 0 && pass.expiredCount == 0 && before == archiveBytes(target)
                          && !lib.ledger().keys.contains { $0.hasSuffix(target.lastPathComponent) },
                          "removed=\(pass.removedCopies) expired=\(pass.expiredCount) same=\(before == archiveBytes(target)) ledger=\(lib.ledger().keys.sorted())")
                }
                // The later run, with the cleanup on, met the same folder and refused again.
                check("\(label)：带清理的运行同样拒绝并保留重试", state.loadProgress()[key]?.version == 2 && state.loadProgress()[key]?.retry == true,
                      "version=\(String(describing: state.loadProgress()[key]?.version)) retry=\(String(describing: state.loadProgress()[key]?.retry))")
            }
        }
    }
}

/// Eighth round, blocking item. A session an earlier release filed under the older naming
/// with a bare word for its id (`x`) and the client's id with its source prefix for the
/// origin (`workbuddy:x`) is the very session this source derives, and the seventh round
/// let the write through on that evidence (`sameSession`). But the conversion still asked
/// for id equality before it carried anything on, so the new version was built from
/// nothing: the first message, outside the range, and its archived attachment were in no
/// event this scan parsed, so they were gone from the current version while every earlier
/// version kept them byte for byte, and the run said success.
///
/// Now the identity is upgraded and the body carried on as two separate steps. Each case
/// starts from the same hand-built v1 (one message 400 days back with an archived image, one
/// tool call and one file change under ids an earlier release gave, both with their archived
/// copy) and a real cursor, and checks the current body, conversation.md, HANDOFF.md, the
/// attachment link, the cursor, the blocked record, the folder count and the old version's
/// bytes. The ids in the archive are deliberately not the ones the current rule gives, so
/// nothing is matched by id: what keeps the first message from appearing twice beside its
/// re-derived copy is `ImporterAdapter.sameRecord`.
func shortIDMigrationCarriesHistory() throws {
    struct Old {
        let lib: CleanupLibrary
        let folder: URL
        let key: String
        let name: String
        let image: String
        let document: String
        let modernID: String
    }
    func make(_ modern: Bool, cursor: Bool = true) throws -> Old {
        let lib = try CleanupLibrary.make()
        let root = lib.base.library
        let deviceFolder = LibraryLayout.deviceFolderName(id: "artifact", name: "")
        let legacyName = LibraryLayout.sessionFolderName(sequence: 7, sessionID: "workbuddy:x")
        let folder = root.appendingPathComponent(deviceFolder).appendingPathComponent("WorkBuddy").appendingPathComponent(legacyName)
        let version = folder.appendingPathComponent("versions/00000001")
        try manager.createDirectory(at: version.appendingPathComponent("attachments"), withIntermediateDirectories: true)
        try manager.createDirectory(at: version.appendingPathComponent("files"), withIntermediateDirectories: true)
        try manager.createDirectory(at: version.appendingPathComponent("events"), withIntermediateDirectories: true)
        let image = SHA256Hex.hash(data: png) + ".png"
        let documentBytes = Data("历史产物\n".utf8)
        let document = "files/" + SHA256Hex.hash(data: documentBytes) + ".txt"
        try png.write(to: version.appendingPathComponent("attachments/" + image))
        try documentBytes.write(to: version.appendingPathComponent(document))
        let modernID = "artifact/WorkBuddy/" + SHA256Hex.hash(string: "workbuddy:x")
        let id = modern ? modernID : "x"
        let old = dates.now.addingTimeInterval(-400 * 86400)
        let stamp = Int64(old.timeIntervalSince1970 * 1000)
        let sessionJSON = """
        {"id":"\(id)","source":"WorkBuddy","originSessionID":"workbuddy:x","title":"historyAlpha","order":["m-old","t-old","f-old"],"markers":{"turn-old":"acp-terminal:done"},"messages":[{"id":"m-old","role":"user","sentAt":\(stamp),"text":"historyAlpha","attachments":[{"id":"a-old","name":"old.png","kind":"image","availability":"archived","needsConfirmation":false,"archivedRelativePath":"\(image)"}]}],"toolCalls":[{"id":"t-old","callID":"call-old","name":"read_file","arguments":"{}","output":"旧工具输出","status":"success","startedAt":\(stamp),"completedAt":\(stamp)}],"fileChanges":[{"id":"f-old","path":"/demo/历史产物.txt","kind":"add","diff":null,"content":null,"changedAt":\(stamp),"artifactPath":"\(document)","artifactStatus":"synced"}],"issues":[],"redactionCount":0,"completeness":"complete","isOriginDeleted":false}
        """
        try Data(sessionJSON.utf8).write(to: version.appendingPathComponent("events/session.json"))
        try Data("# historyAlpha\n\n旧工具输出\n".utf8).write(to: version.appendingPathComponent("conversation.md"))
        try Data("# historyAlpha\n\n## 任务目标\n\n> [1] historyAlpha\n".utf8).write(to: version.appendingPathComponent("HANDOFF.md"))
        var hashes: [String: String] = [:]
        for file in ["conversation.md", "HANDOFF.md", "events/session.json", "attachments/" + image, document] {
            hashes[file] = SHA256Hex.hash(data: try Data(contentsOf: version.appendingPathComponent(file)))
        }
        let manifest = try json(Manifest(sessionID: id, originSessionID: "workbuddy:x", deviceID: "artifact", source: .workbuddy, title: "historyAlpha",
                                         preview: "", project: nil, model: nil, lastMessageAt: old, version: 1, messageCount: 1, files: hashes))
        try manifest.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifest), title: "historyAlpha")).write(to: folder.appendingPathComponent("current.json"))
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:x")
        if cursor {
            var progress = lib.base.state.loadProgress()
            progress[key] = SessionProgress(sessionID: key, source: .workbuddy, folderName: legacyName, version: 1, fingerprint: "",
                                            skippedUnknownTimeCount: 0, skippedOld: 0, retry: false, sourceStamp: nil, publishedStamp: nil)
            lib.base.state.saveProgress(progress)
        }
        return Old(lib: lib, folder: folder, key: key, name: legacyName, image: image, document: document, modernID: modernID)
    }
    /// The source as the client holds it: Alpha is 400 days back (outside a year), the rest is
    /// yesterday. `lines` is written whole, so a case can drop or append records.
    func source(_ lines: [Data], home: URL) throws { try lines.reduce(into: Data()) { $0 += $1 }.write(to: home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")) }
    let alpha = try SyntheticFixture.make(.workbuddy, id: "m-old", text: "historyAlpha", date: dates.now.addingTimeInterval(-400 * 86400))
    let beta = try Source.userText("m-beta", "newBeta")
    let gamma = try Source.json(["type": "message", "role": "user", "id": "m-gamma", "timestamp": Int64(dates.now.timeIntervalSince1970 * 1000 - 60000),
                                 "content": [["type": "input_text", "text": "latestGamma"]]])
    func run(_ old: Old, _ settings: LocalSettings = settings(false, true), now: Date = dates.now) -> ImportProgress {
        ImportCoordinator(libraryRoot: old.lib.base.library, home: old.lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                          settings: settings, state: old.lib.base.state, onProgress: { _ in }).run(now: now)
    }
    func agentFolders(_ old: Old) -> [String] {
        let parent = old.folder.deletingLastPathComponent()
        return ((try? manager.contentsOfDirectory(atPath: parent.path)) ?? []).filter { $0.hasPrefix("S") }.sorted()
    }
    func texts(_ old: Old) -> [String] { (try? old.lib.base.reader.load(sessionFolder: old.folder))?.session.messages.map(\.text) ?? [] }
    /// Everything the current version must still show for a carried-on session.
    func carried(_ old: Old, version: Int, messages: [String], label: String) throws {
        let loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
        let directory = old.folder.appendingPathComponent(String(format: "versions/%08d", version))
        let conversation = try String(contentsOf: directory.appendingPathComponent("conversation.md"), encoding: .utf8)
        let handoff = try String(contentsOf: directory.appendingPathComponent("HANDOFF.md"), encoding: .utf8)
        let persisted = try decode(ArchivedSession.self, Data(contentsOf: directory.appendingPathComponent("events/session.json")))
        check("\(label)：当前正文保留全部消息，顺序不变", loaded.version == version && loaded.session.messages.map(\.text) == messages,
              "v=\(loaded.version) messages=\(loaded.session.messages.map(\.text))")
        check("\(label)：身份升级为派生的现代编号", loaded.session.id == old.modernID && loaded.session.originSessionID == "workbuddy:x",
              "id=\(loaded.session.id) origin=\(loaded.session.originSessionID)")
        check("\(label)：旧附件链接仍可打开", loaded.fileURL(old.image) != nil, "link=\(String(describing: loaded.fileURL(old.image)))")
        // Tenth round, blocking item 2. A copy handed on across ids was kept under the id the
        // earlier release gave it, so the next scan, finding the message under its own id,
        // did not find the copy under the id it derives and built a second reference beside
        // it: one image shown twice from the second rescan on. One source attachment is one
        // reference and one link, however many rescans follow, and the reference carries the
        // id this release derives (a 64-hex one), so the next scan finds it again.
        let imageRefs = loaded.session.messages.flatMap { $0.attachments.filter { $0.archivedRelativePath == old.image } }
        .map { ref in (ref: ref, message: loaded.session.messages.first { message in message.attachments.contains(ref) }!) }
        // A record the source still offers (inside the range) was matched across ids and its
        // copy re-issued under the derived id; one the source rotated out (outside the range)
        // is retained as the earlier release wrote it, under its old id, which is also one
        // reference and one link.
        let inRange = dates.now.addingTimeInterval(-365 * 86400)
        check("\(label)：旧附件只有一个引用和一个链接，范围内记录的引用编号为现行派生", imageRefs.count == 1
              && imageRefs.allSatisfy { pair in
                  let outside = pair.message.sentAt.map { $0 < inRange } ?? false
                  return outside || ImporterAdapter.isDerivedID(pair.ref.id)
              }
              && conversation.components(separatedBy: "attachments/" + old.image).count - 1 == 1,
              "refs=\(imageRefs.map { "\($0.ref.id)@\($0.message.sentAt.map { "\($0)" } ?? "nil")" }) links=\(conversation.components(separatedBy: "attachments/" + old.image).count - 1)")
        check("\(label)：工具调用与文件变更保留", persisted.toolCalls.map(\.output) == ["旧工具输出"] && persisted.fileChanges.count == 1
              && persisted.fileChanges.first?.artifactStatus == "synced" && loaded.fileURL(old.document) != nil,
              "tools=\(persisted.toolCalls.map(\.output)) changes=\(persisted.fileChanges.map { "\($0.path):\($0.artifactStatus ?? "-")" }) doc=\(String(describing: loaded.fileURL(old.document)))")
        check("\(label)：conversation.md 与 HANDOFF.md 含旧正文", conversation.contains("historyAlpha") && conversation.contains("旧工具输出") && handoff.contains("historyAlpha"),
              "conversation=\(conversation.prefix(80)) handoff=\(handoff.prefix(80))")
    }
    // ---- 1. Source unchanged: the rule stamp alone makes the scan parse again. ----
    do {
        let old = try make(false)
        defer { remove(old.lib.base) }
        try source([alpha, beta], home: old.lib.base.home)
        let before = archiveBytes(old.folder.appendingPathComponent("versions/00000001"))
        let first = run(old)
        let entry = old.lib.base.state.loadProgress()[old.key]
        try carried(old, version: 2, messages: ["historyAlpha", "newBeta"], label: "来源无变化")
        check("来源无变化：报告更新且无受阻记录", first.updatedThisRun == 1 && first.failedSessions.isEmpty && ((try? old.lib.base.state.readBlocked()) ?? [:]).isEmpty,
              "updated=\(first.updatedThisRun) failed=\(first.failedSessions) blocked=\((try? old.lib.base.state.readBlocked())?.count ?? -1)")
        check("来源无变化：游标指向 v2 且 publishedStamp 匹配", entry?.version == 2 && entry?.retry == false && entry?.publishedStamp == archiveStamp(old.folder, version: 2),
              "version=\(String(describing: entry?.version)) retry=\(String(describing: entry?.retry)) stamp=\(String(describing: entry?.publishedStamp))")
        check("来源无变化：只有一个目录一条列表记录，v1 字节不变", agentFolders(old) == [old.name] && old.lib.base.reader.summaries().count == 1
              && before == archiveBytes(old.folder.appendingPathComponent("versions/00000001")), "folders=\(agentFolders(old)) rows=\(old.lib.base.reader.summaries().count)")
        // ---- 5. A repeated rescan of an unchanged source changes nothing. ----
        let second = run(old)
        let again = try old.lib.base.reader.load(sessionFolder: old.folder)
        let v2 = archiveBytes(old.folder.appendingPathComponent("versions/00000002"))
        // (The fixture's own empty transcript is a second unchanged source; it counts too.)
        check("重复重扫：幂等，不再写版本", second.updatedThisRun == 0 && second.skippedUnchanged >= 1 && again.version == 2
              && v2 == archiveBytes(old.folder.appendingPathComponent("versions/00000002")) && agentFolders(old) == [old.name],
              "updated=\(second.updatedThisRun) skipped=\(second.skippedUnchanged) v=\(again.version)")
    }
    // ---- 2. Append only. ----
    do {
        let old = try make(false)
        defer { remove(old.lib.base) }
        try source([alpha, beta], home: old.lib.base.home)
        _ = run(old)
        let v2 = archiveBytes(old.folder.appendingPathComponent("versions/00000002"))
        try source([alpha, beta, gamma], home: old.lib.base.home)
        let result = run(old)
        try carried(old, version: 3, messages: ["historyAlpha", "newBeta", "latestGamma"], label: "纯追加")
        check("纯追加：v3、游标与受阻记录", result.updatedThisRun == 1 && result.failedSessions.isEmpty
              && old.lib.base.state.loadProgress()[old.key]?.version == 3 && old.lib.base.state.loadProgress()[old.key]?.retry == false
              && ((try? old.lib.base.state.readBlocked()) ?? [:]).isEmpty && v2 == archiveBytes(old.folder.appendingPathComponent("versions/00000002")),
              "updated=\(result.updatedThisRun) failed=\(result.failedSessions) entry=\(String(describing: old.lib.base.state.loadProgress()[old.key]))")
    }
    // ---- 3. The source rotated: only the new record is left. ----
    do {
        let old = try make(false)
        defer { remove(old.lib.base) }
        try source([beta], home: old.lib.base.home)
        _ = run(old)
        try carried(old, version: 2, messages: ["historyAlpha", "newBeta"], label: "来源轮转")
    }
    // ---- 4. The range narrowed: only the 400-day-old record is left, nothing in range,
    //         nothing written, nothing lost. ----
    do {
        let old = try make(false)
        defer { remove(old.lib.base) }
        try source([alpha], home: old.lib.base.home)
        var week = settings(false, true)
        week.historyRange = .week
        let before = archiveBytes(old.folder)
        let result = run(old, week)
        let loaded = try? old.lib.base.reader.load(sessionFolder: old.folder)
        check("范围改变：全部超期时不写新版本，当前仍是 v1", result.updatedThisRun == 0 && result.importedThisRun == 0 && result.skippedOutOfRange == 1
              && loaded?.version == 1
              && texts(old) == ["historyAlpha"] && before == archiveBytes(old.folder) && agentFolders(old) == [old.name],
              "updated=\(result.updatedThisRun) out=\(result.skippedOutOfRange) v=\(String(describing: loaded?.version)) messages=\(texts(old)) folders=\(agentFolders(old))")
        check("范围改变：游标仍在 v1 且不冒认成功", old.lib.base.state.loadProgress()[old.key]?.version == 1
              && old.lib.base.state.loadProgress()[old.key]?.retry == false, "entry=\(String(describing: old.lib.base.state.loadProgress()[old.key]))")
        // Widened back with the source unchanged: the carried-on body is whole again.
        try source([alpha, beta], home: old.lib.base.home)
        _ = run(old)
        try carried(old, version: 2, messages: ["historyAlpha", "newBeta"], label: "范围恢复")
    }
    // ---- 6. No cursor: continued in the old folder, not a second one. ----
    do {
        let old = try make(false, cursor: false)
        defer { remove(old.lib.base) }
        try source([beta], home: old.lib.base.home)
        let result = run(old)
        try carried(old, version: 2, messages: ["historyAlpha", "newBeta"], label: "缺游标")
        let entry = old.lib.base.state.loadProgress()[old.key]
        check("缺游标：一个目录一条记录，游标落在旧目录", result.importedThisRun == 0 && result.updatedThisRun == 1 && agentFolders(old) == [old.name]
              && old.lib.base.reader.summaries().count == 1 && entry?.folderName == old.name && entry?.version == 2 && entry?.retry == false,
              "imported=\(result.importedThisRun) updated=\(result.updatedThisRun) folders=\(agentFolders(old)) rows=\(old.lib.base.reader.summaries().count) entry=\(String(describing: entry))")
        let again = run(old)
        check("缺游标：重扫幂等", again.updatedThisRun == 0 && agentFolders(old) == [old.name], "updated=\(again.updatedThisRun) folders=\(agentFolders(old))")
    }
    // ---- 6b. No cursor and an origin that cannot be confirmed: refused, no second folder. ----
    do {
        let old = try make(false, cursor: false)
        defer { remove(old.lib.base) }
        // The old fixture shape: a bare word for the origin, which nothing the importer
        // derives can match.
        let version = old.folder.appendingPathComponent("versions/00000001")
        var body = try decode(ArchivedSession.self, Data(contentsOf: version.appendingPathComponent("events/session.json")))
        body.originSessionID = "x"
        let bodyData = try json(body)
        try bodyData.write(to: version.appendingPathComponent("events/session.json"))
        let previous = try decode(Manifest.self, Data(contentsOf: version.appendingPathComponent("manifest.json")))
        var files = previous.files
        files["events/session.json"] = SHA256Hex.hash(data: bodyData)
        let manifest = try json(Manifest(sessionID: "x", originSessionID: "x", deviceID: "artifact", source: .workbuddy, title: "historyAlpha", preview: "", project: nil, model: nil,
                                         lastMessageAt: nil, version: 1, messageCount: 1, files: files))
        try manifest.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifest), title: "historyAlpha")).write(to: old.folder.appendingPathComponent("current.json"))
        try source([beta], home: old.lib.base.home)
        let before = archiveBytes(old.folder)
        let result = run(old)
        let blocked = (try? old.lib.base.state.readBlocked()) ?? [:]
        check("缺游标·裸 origin：拒绝，不建第二个目录", result.importedThisRun == 0 && result.updatedThisRun == 0 && agentFolders(old) == [old.name]
              && old.lib.base.reader.summaries().count == 1 && before == archiveBytes(old.folder) && texts(old) == ["historyAlpha"],
              "imported=\(result.importedThisRun) updated=\(result.updatedThisRun) folders=\(agentFolders(old)) rows=\(old.lib.base.reader.summaries().count) messages=\(texts(old))")
        check("缺游标·裸 origin：提示说明无法确认同一会话", result.failedSessions.contains { $0.contains("无法确认为同一会话") } && !result.failedSessions.contains { $0.contains("尚未完整到达") },
              "failed=\(result.failedSessions)")
        check("缺游标·裸 origin：受阻记录指向旧目录，游标保留重试", blocked.values.contains { $0.folderName == old.name && $0.deviceID == "artifact" && $0.source == .workbuddy && $0.sessionID == old.key }
              && old.lib.base.state.loadProgress()[old.key]?.retry == true && old.lib.base.state.loadProgress()[old.key]?.version == 0,
              "blocked=\(blocked.values.map { "\($0.folderName)" }) entry=\(String(describing: old.lib.base.state.loadProgress()[old.key]))")
        let again = run(old)
        check("缺游标·裸 origin：重扫仍拒绝且不建目录", again.updatedThisRun == 0 && agentFolders(old) == [old.name] && before == archiveBytes(old.folder),
              "updated=\(again.updatedThisRun) folders=\(agentFolders(old))")
    }
    // ---- 7. The same archive under the current id and naming: unchanged behaviour. ----
    for (label, lines, cursor) in [("现代对照·有游标", [alpha, beta], true), ("现代对照·无游标", [alpha, beta], false)] {
        let old = try make(true, cursor: cursor)
        defer { remove(old.lib.base) }
        // Under the current naming the folder is where the key files it.
        let modernFolder = old.folder.deletingLastPathComponent().appendingPathComponent("S-" + old.key.prefix(32))
        if !cursor { try manager.moveItem(at: old.folder, to: modernFolder) }
        let folder = cursor ? old.folder : modernFolder
        try source(lines, home: old.lib.base.home)
        let result = ImportCoordinator(libraryRoot: old.lib.base.library, home: old.lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                       settings: settings(false, true), state: old.lib.base.state, onProgress: { _ in }).run(now: dates.now)
        let loaded = try old.lib.base.reader.load(sessionFolder: folder)
        let entry = old.lib.base.state.loadProgress()[old.key]
        check("\(label)：正文与附件完整", result.failedSessions.isEmpty && loaded.session.messages.map(\.text) == ["historyAlpha", "newBeta"]
              && loaded.fileURL(old.image) != nil && loaded.fileURL(old.document) != nil && loaded.session.id == old.modernID,
              "failed=\(result.failedSessions) messages=\(loaded.session.messages.map(\.text)) link=\(String(describing: loaded.fileURL(old.image)))")
        check("\(label)：一个目录一条记录", agentFolders(old).count == 1 && old.lib.base.reader.summaries().count == 1 && entry?.retry == false,
              "folders=\(agentFolders(old)) rows=\(old.lib.base.reader.summaries().count) entry=\(String(describing: entry))")
    }
    // ---- 8. Tenth round, blocking item 2. The archived record is one the source still
    //      offers (inside the range), under an id an earlier release gave: it is matched
    //      across ids, and its copy is re-issued under the id this release derives, so the
    //      next scan finds the copy again and shows the image once, not twice. The source
    //      offers the same image again (the ninth round's crossSame), so the copy is matched
    //      by its bytes; a forced rescan that finds the message under its own id must not
    //      build a second reference beside it, which is what the ninth round showed.
    do {
        let old = try make(false)
        defer { remove(old.lib.base) }
        // Move the archived record inside the range: yesterday, the time the source gives it.
        let stamp = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
        let version = old.folder.appendingPathComponent("versions/00000001")
        let oldStamp = Int64(dates.now.addingTimeInterval(-400 * 86400).timeIntervalSince1970 * 1000)
        let original = try String(contentsOf: version.appendingPathComponent("events/session.json"), encoding: .utf8)
        // The record's times are bare numbers in the wire format; all of them move together.
        precondition(original.contains("\(oldStamp)"))
        let body = original.replacingOccurrences(of: "\(oldStamp)", with: "\(stamp)")
        try Data(body.utf8).write(to: version.appendingPathComponent("events/session.json"))
        var manifest = try decode(Manifest.self, Data(contentsOf: version.appendingPathComponent("manifest.json")))
        manifest.files["events/session.json"] = SHA256Hex.hash(data: Data(body.utf8))
        let manifestBytes = try json(manifest)
        try manifestBytes.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifestBytes), title: "historyAlpha")).write(to: old.folder.appendingPathComponent("current.json"))
        let image = try blobStore(old.lib.base.home)
        let inRangeAlpha = try Source.userImage("m-old", "historyAlpha", blob: image, name: "old.png")
        try source([inRangeAlpha, beta], home: old.lib.base.home)
        let first = run(old)
        try carried(old, version: 2, messages: ["historyAlpha", "newBeta"], label: "范围内旧记录")
        var loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
        let refs = loaded.session.messages.flatMap { $0.attachments.filter { $0.archivedRelativePath == old.image } }
        check("范围内旧记录：首次跨编号迁移后引用编号为现行派生，无失败", first.failedSessions.isEmpty && refs.count == 1 && ImporterAdapter.isDerivedID(refs[0].id),
              "refs=\(refs.map { $0.id }) failed=\(first.failedSessions)")
        // Every later rescan is forced to parse again (only a blank line is added) and shows
        // the image once, under the one reference, with the link still opening.
        for pass in 1...3 {
            let src = old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")
            try (Data(contentsOf: src) + Data([10])).write(to: src)
            let result = run(old)
            loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
            let markdown = try String(contentsOf: old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version)).appendingPathComponent("conversation.md"), encoding: .utf8)
            let links = markdown.components(separatedBy: "attachments/" + old.image).count - 1
            let after = loaded.session.messages.flatMap { $0.attachments.filter { $0.archivedRelativePath == old.image } }
            check("范围内旧记录：第 \(pass) 次空行重扫仍是一个引用一个链接，链接可打开", result.failedSessions.isEmpty
                  && after.count == 1 && after[0].id == refs[0].id && links == 1 && loaded.fileURL(old.image) != nil,
                  "refs=\(after.map { $0.id }) links=\(links) failed=\(result.failedSessions)")
        }
    }
    // ---- 9. Tenth round's review, blocking item 1. The same in-range record, but the
    //      image is missing from the blob store when the record is first migrated. The copy
    //      the archive holds is kept as the one attachment's (one working link), and it was
    //      handed on without its bytes ever having been seen. The tenth round then passed
    //      that copy off as whatever the source offered later: a file restored at the same
    //      path with other content was silently never archived, three forced rescans running,
    //      with no error and retry false. The copy is compared with the bytes the moment
    //      there are any: the same bytes keep one link, other bytes are a second file and
    //      get a link of their own beside the first.
    for (label, restoredBytes, expectedLinks) in [("延迟恢复·同字节", png, 1), ("延迟恢复·异字节", png + Data([22]), 2)] {
        let old = try make(false)
        defer { remove(old.lib.base) }
        let stamp = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
        let version = old.folder.appendingPathComponent("versions/00000001")
        let oldStamp = Int64(dates.now.addingTimeInterval(-400 * 86400).timeIntervalSince1970 * 1000)
        let original = try String(contentsOf: version.appendingPathComponent("events/session.json"), encoding: .utf8)
        precondition(original.contains("\(oldStamp)"))
        let body = original.replacingOccurrences(of: "\(oldStamp)", with: "\(stamp)")
        try Data(body.utf8).write(to: version.appendingPathComponent("events/session.json"))
        var manifest = try decode(Manifest.self, Data(contentsOf: version.appendingPathComponent("manifest.json")))
        manifest.files["events/session.json"] = SHA256Hex.hash(data: Data(body.utf8))
        let manifestBytes = try json(manifest)
        try manifestBytes.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifestBytes), title: "historyAlpha")).write(to: old.folder.appendingPathComponent("current.json"))
        // The blob store holds the image's path but not its bytes when the record arrives.
        let store = old.lib.base.home.appendingPathComponent(".workbuddy/blobs", isDirectory: true)
        let blob = store.appendingPathComponent("blob-1")
        try manager.createDirectory(at: store, withIntermediateDirectories: true)
        let inRangeAlpha = try Source.userImage("m-old", "historyAlpha", blob: blob, name: "old.png")
        try source([inRangeAlpha, beta], home: old.lib.base.home)
        let first = run(old)
        var loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
        var markdown = try String(contentsOf: old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version)).appendingPathComponent("conversation.md"), encoding: .utf8)
        var imageLinks = markdown.components(separatedBy: "attachments/").count - 1
        check("\(label)：缺图时迁移，旧图仍是一个可用链接，无失败", first.failedSessions.isEmpty && loaded.version == 2
              && loaded.session.messages.map(\.text) == ["historyAlpha", "newBeta"] && loaded.fileURL(old.image) != nil && imageLinks == 1,
              "v=\(loaded.version) links=\(imageLinks) failed=\(first.failedSessions)")
        let waiting = loaded.session.messages[0]
        check("\(label) 首次缺图待定且旧图可读", waiting.pendingSource?.archivedRelativePath == nil
              && waiting.pendingSource?.name == "old.png" && waiting.attachments.map(\.id) == ["a-old"]
              && waiting.attachments[0].archivedRelativePath == old.image
              && loaded.fileURL(old.image).flatMap { try? Data(contentsOf: $0) } == png)
        // An unchanged rescan and a forced one while the bytes are still missing.
        for pass in 1...2 {
            if pass == 2 { try (Data(contentsOf: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")) + Data([10])).write(to: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")) }
            let result = run(old)
            loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
            markdown = try String(contentsOf: old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version)).appendingPathComponent("conversation.md"), encoding: .utf8)
            imageLinks = markdown.components(separatedBy: "attachments/").count - 1
            check("\(label)：缺图期第 \(pass) 次扫描不改变版本与链接", result.failedSessions.isEmpty && loaded.version == 2 && imageLinks == 1
                  && (pass == 1 ? result.updatedThisRun == 0 : true),
                  "v=\(loaded.version) links=\(imageLinks) updated=\(result.updatedThisRun) failed=\(result.failedSessions)")
        }
        // The file comes back at the same path.
        try restoredBytes.write(to: blob)
        let restoredName = SHA256Hex.hash(data: restoredBytes) + ".png"
        let beforeRestore = loaded.version
        var stableBytes: [Data]?
        for pass in 1...3 {
            try (Data(contentsOf: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")) + Data([10])).write(to: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl"))
            let result = run(old)
            loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
            let directory = old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version))
            let files = try ["conversation.md", "HANDOFF.md"].map { try Data(contentsOf: directory.appendingPathComponent($0)) }
            markdown = try String(contentsOf: directory.appendingPathComponent("conversation.md"), encoding: .utf8)
            let links = [old.image, restoredName].map { markdown.components(separatedBy: "attachments/" + $0).count - 1 }
            imageLinks = markdown.components(separatedBy: "attachments/").count - 1
            let refs = loaded.session.messages.flatMap { $0.attachments }
            let openable = [old.image, restoredName].map { loaded.fileURL($0) != nil }
            check("\(label)：恢复后第 \(pass) 次强制重扫，每个文件一个可用链接，无失败、无重试", result.failedSessions.isEmpty
                  && old.lib.base.state.loadProgress()[old.key]?.retry == false
                  && refs.count == expectedLinks && imageLinks == expectedLinks
                  && links[0] == 1 && (restoredBytes == png ? openable == [true, true] && links[1] == 1 : links[1] == 1 && openable == [true, true]),
                  "v=\(loaded.version) refs=\(refs.count) links=\(links) openable=\(openable) failed=\(result.failedSessions)")
            // Resolving the pending slot changes the stored identity exactly once.
            let settled = beforeRestore + 1
            let actual = loaded.session.messages[0]
            let wanted = SHA256Hex.hash(string: SHA256Hex.hash(string: "message:message:m-old")
                + String(SHA256Hex.hash(string: "workbuddy:x\u{1f}m-old\u{1f}0").prefix(24)))
            check("\(label) 待定解除 \(pass)", actual.pendingSource == nil && actual.attachments.first?.id == wanted
                  && actual.attachments.first?.archivedRelativePath == restoredName
                  && (restoredBytes == png ? refs.map(\.id) == [wanted] :
                      refs.map(\.id) == [wanted, "a-old"] && refs.last?.archivedRelativePath == old.image && restoredName != old.image)
                  && loaded.fileURL(old.image).flatMap { try? Data(contentsOf: $0) } == png
                  && loaded.fileURL(restoredName).flatMap { try? Data(contentsOf: $0) } == restoredBytes)
            let known = Set(loaded.session.messages.map(\.id)).union(loaded.session.toolCalls.map(\.id))
                .union(loaded.session.fileChanges.map(\.id)).union(loaded.session.markers.keys)
            check("\(label)：恢复后第 \(pass) 次重扫版本 settle 在 \(settled)，正文仍只有一份 historyAlpha，order 无悬空",
                  loaded.version == settled && loaded.session.messages.filter { $0.text == "historyAlpha" }.count == 1
                  && loaded.session.messages.allSatisfy { loaded.session.order.contains($0.id) }
                  && loaded.session.order.allSatisfy { known.contains($0) } && Set(loaded.session.order).count == loaded.session.order.count,
                  "v=\(loaded.version) want=\(settled) messages=\(loaded.session.messages.map(\.text)) order=\(loaded.session.order)")
            if pass > 1 {
                check("\(label)：恢复后第 \(pass) 次重扫正文与交接字节不变", stableBytes == files, "same=\(stableBytes == files)")
            }
            stableBytes = files
        }
    }
    // ---- 9b. The same record, the file going missing, then A, then B, then back to A.
    //      Each time the bytes are had they are compared with what the archive holds: the
    //      copy of B is kept beside the reference when A comes back, and the copy of A the
    //      archive kept from before is the reference's again, so A is not shown twice. At
    //      the end exactly two files are linked, A and B, each once, and one historyAlpha.
    do {
        let old = try make(false)
        defer { remove(old.lib.base) }
        let stamp = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
        let version = old.folder.appendingPathComponent("versions/00000001")
        let oldStamp = Int64(dates.now.addingTimeInterval(-400 * 86400).timeIntervalSince1970 * 1000)
        let original = try String(contentsOf: version.appendingPathComponent("events/session.json"), encoding: .utf8)
        precondition(original.contains("\(oldStamp)"))
        let body = original.replacingOccurrences(of: "\(oldStamp)", with: "\(stamp)")
        try Data(body.utf8).write(to: version.appendingPathComponent("events/session.json"))
        var manifest = try decode(Manifest.self, Data(contentsOf: version.appendingPathComponent("manifest.json")))
        manifest.files["events/session.json"] = SHA256Hex.hash(data: Data(body.utf8))
        let manifestBytes = try json(manifest)
        try manifestBytes.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifestBytes), title: "historyAlpha")).write(to: old.folder.appendingPathComponent("current.json"))
        let store = old.lib.base.home.appendingPathComponent(".workbuddy/blobs", isDirectory: true)
        let blob = store.appendingPathComponent("blob-1")
        try manager.createDirectory(at: store, withIntermediateDirectories: true)
        let src = old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")
        let inRangeAlpha = try Source.userImage("m-old", "historyAlpha", blob: blob, name: "old.png")
        try source([inRangeAlpha, beta], home: old.lib.base.home)
        let bytesB = png + Data([22])
        let nameA = old.image, nameB = SHA256Hex.hash(data: bytesB) + ".png"
        func rescan() throws -> (LoadedSession, [Int], Int, Int) {
            try (Data(contentsOf: src) + Data([10])).write(to: src)
            let result = run(old)
            let loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
            let markdown = try String(contentsOf: old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version)).appendingPathComponent("conversation.md"), encoding: .utf8)
            let links = [nameA, nameB].map { markdown.components(separatedBy: "attachments/" + $0).count - 1 }
            let other = markdown.components(separatedBy: "attachments/").count - 1 - links.reduce(0, +)
            return (loaded, links, other, result.failedSessions.count)
        }
        _ = run(old)
        // The file is unchanged, but its ownership is now established.
        try png.write(to: blob)
        var (loaded, links, other, failures) = try rescan()
        let restored = loaded.session.messages.flatMap(\.attachments)
        check("缺图→A：同字节恢复后仍是一个链接", failures == 0 && links == [1, 0] && other == 0 && loaded.version == 3
              && restored.count == 1 && ImporterAdapter.isDerivedID(restored[0].id)
              && restored[0].archivedRelativePath == nameA && loaded.fileURL(nameA).flatMap { try? Data(contentsOf: $0) } == png,
              "v=\(loaded.version) links=\(links) other=\(other) failed=\(failures)")
        // B replaces A at the same path: B is another file, kept beside A.
        try bytesB.write(to: blob)
        (loaded, links, other, failures) = try rescan()
        check("缺图→A→B：两个文件各一个链接", failures == 0 && links == [1, 1] && other == 0 && loaded.fileURL(nameA) != nil && loaded.fileURL(nameB) != nil,
              "v=\(loaded.version) links=\(links) other=\(other) failed=\(failures)")
        // A comes back again: the copy of A the archive kept is the reference's once more,
        // B stays beside it, and A is not linked a second time.
        try png.write(to: blob)
        var settled: [Data]?
        for pass in 1...3 {
            (loaded, links, other, failures) = try rescan()
            let directory = old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version))
            let files = try ["conversation.md", "HANDOFF.md"].map { try Data(contentsOf: directory.appendingPathComponent($0)) }
            check("缺图→A→B→A：第 \(pass) 次重扫 A、B 各一个链接，A 不重复，historyAlpha 一份，无失败", failures == 0 && links == [1, 1] && other == 0
                  && loaded.session.messages.filter { $0.text == "historyAlpha" }.count == 1
                  && loaded.session.messages.flatMap { $0.attachments }.filter { $0.archivedRelativePath == nameA }.count == 1
                  && (pass == 1 || settled == files),
                  "v=\(loaded.version) links=\(links) other=\(other) same=\(settled == files) failed=\(failures)")
            settled = files
        }
    }
    // ---- 9c. A record the source offers with two attachments, of which the first is
    //      missing when it is first migrated and the second is there. Nothing is handed
    //      on without its bytes where there is more than one attachment: the archived
    //      copy of the first stays as it is, the second is archived, and when the first
    //      comes back it is archived too, once, with the old copy kept and nothing doubled.
    do {
        let old = try make(false)
        defer { remove(old.lib.base) }
        let stamp = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
        let version = old.folder.appendingPathComponent("versions/00000001")
        let oldStamp = Int64(dates.now.addingTimeInterval(-400 * 86400).timeIntervalSince1970 * 1000)
        let original = try String(contentsOf: version.appendingPathComponent("events/session.json"), encoding: .utf8)
        precondition(original.contains("\(oldStamp)"))
        let body = original.replacingOccurrences(of: "\(oldStamp)", with: "\(stamp)")
        try Data(body.utf8).write(to: version.appendingPathComponent("events/session.json"))
        var manifest = try decode(Manifest.self, Data(contentsOf: version.appendingPathComponent("manifest.json")))
        manifest.files["events/session.json"] = SHA256Hex.hash(data: Data(body.utf8))
        let manifestBytes = try json(manifest)
        try manifestBytes.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifestBytes), title: "historyAlpha")).write(to: old.folder.appendingPathComponent("current.json"))
        let store = old.lib.base.home.appendingPathComponent(".workbuddy/blobs", isDirectory: true)
        let first = store.appendingPathComponent("blob-1"), second = store.appendingPathComponent("blob-2")
        try manager.createDirectory(at: store, withIntermediateDirectories: true)
        let bytesB = png + Data([22]), bytesC = png + Data([23])
        try bytesB.write(to: second)
        let nameA = old.image, nameB = SHA256Hex.hash(data: bytesB) + ".png", nameC = SHA256Hex.hash(data: bytesC) + ".png"
        func line(_ path: URL, _ name: String) throws -> Data {
            try Source.json(["type": "message", "role": "user", "id": "m-old", "timestamp": stamp,
                             "content": [["type": "image_blob_ref", "blob_id": "b1", "blob_path": path.path, "mime": "image/png", "original_filename": name],
                                         ["type": "image_blob_ref", "blob_id": "b2", "blob_path": second.path, "mime": "image/png", "original_filename": "second.png"],
                                         ["type": "input_text", "text": "historyAlpha"]]])
        }
        let src = old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")
        try source([try line(first, "old.png"), beta], home: old.lib.base.home)
        func rescan() throws -> (LoadedSession, [Int], Int) {
            try (Data(contentsOf: src) + Data([10])).write(to: src)
            let result = run(old)
            let loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
            let markdown = try String(contentsOf: old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version)).appendingPathComponent("conversation.md"), encoding: .utf8)
            let links = [nameA, nameB, nameC].map { markdown.components(separatedBy: "attachments/" + $0).count - 1 }
            let other = markdown.components(separatedBy: "attachments/").count - 1 - links.reduce(0, +)
            return (loaded, links + [other], result.failedSessions.count)
        }
        _ = run(old)
        var (loaded, links, failures) = try rescan()
        check("双附件·首图缺：旧图保留，次图已归档，无失败", failures == 0 && links[0] == 1 && links[1] == 1 && links[3] == 0
              && loaded.session.messages.filter { $0.text == "historyAlpha" }.count == 1 && loaded.fileURL(nameA) != nil && loaded.fileURL(nameB) != nil,
              "v=\(loaded.version) links(A,B,C,other)=\(links) failed=\(failures)")
        try bytesC.write(to: first)
        var settled: [Data]?
        for pass in 1...3 {
            (loaded, links, failures) = try rescan()
            let directory = old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version))
            let files = try ["conversation.md", "HANDOFF.md"].map { try Data(contentsOf: directory.appendingPathComponent($0)) }
            check("双附件·首图恢复为异字节：第 \(pass) 次重扫 A、B、C 各一个链接，无重复，无失败", failures == 0 && links == [1, 1, 1, 0]
                  && [nameA, nameB, nameC].allSatisfy { loaded.fileURL($0) != nil } && (pass == 1 || settled == files),
                  "v=\(loaded.version) links(A,B,C,other)=\(links) same=\(settled == files) failed=\(failures)")
            settled = files
        }
        //      Eleventh round's review: the first image goes back to A, then to B again. Every
        //      version of it the archive holds is one link, however many times it changes:
        //      the copy kept when the bytes changed is the reference's again when those bytes
        //      come back, for a record with two attachments as for one, and the copy the old
        //      record left under its short id is not a second link to the same bytes.
        let initialRefs = loaded.session.messages.flatMap { $0.attachments }
        let currentIDs = initialRefs.prefix(2).map(\.id)
        precondition(currentIDs.count == 2)
        check("9d 首次异图保留独立 A", initialRefs.map(\.id) == currentIDs + ["a-old"]
              && initialRefs.compactMap(\.archivedRelativePath) == [nameC,nameB,nameA]
              && currentIDs.allSatisfy(ImporterAdapter.isDerivedID)
              && loaded.fileURL(nameA).flatMap { try? Data(contentsOf: $0) } == png)
        var ids = Set(currentIDs)
        var historyIDs = [String: String]()
        var settledA: [Data]?
        for (pass, bytes) in [png, bytesC, png, bytesC].enumerated() {
            try bytes.write(to: first)
            (loaded, links, failures) = try rescan()
            let refs = loaded.session.messages.flatMap { $0.attachments }
            let directory = old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version))
            let files = try ["conversation.md", "HANDOFF.md"].map { try Data(contentsOf: directory.appendingPathComponent($0)) }
            // First post-adoption C has exactly one presentation change.
            if pass == 1, let prior = settled {
                let md = String(decoding: prior[0], as: UTF8.self)
                let prefix = "单列旧副本 · 附件  [old.png](attachments/" + nameA + ")"
                check("9d 仅一处单列标记消失", md.components(separatedBy: prefix).count == 2)
                settled = [Data(md.replacingOccurrences(of: prefix, with: "附件  [old.png](attachments/" + nameA + ")").utf8), prior[1]]
            }
            let asBefore = pass == 0 || files == (pass % 2 == 1 ? settled : settledA)
            if pass == 0 { settledA = files }
            if pass == 1 { settled = files }
            check("双附件·首图回转 \(pass % 2 == 0 ? "A" : "B")：第 \(pass + 1) 次重扫 A、B、C 各一个链接，引用 ID 唯一，无失败", failures == 0 && links == [1, 1, 1, 0]
                  && refs.count == Set(refs.map(\.id)).count && refs.count == 3
                  && [nameA, nameB, nameC].allSatisfy { loaded.fileURL($0) != nil }
                  && loaded.session.messages.filter { $0.text == "historyAlpha" }.count == 1 && asBefore,
                  "v=\(loaded.version) links(A,B,C,other)=\(links) refs=\(refs.count) distinct=\(Set(refs.map(\.id)).count) asBefore=\(asBefore) failed=\(failures)")
            let now = pass % 2 == 0 ? nameA : nameC
            let other = pass % 2 == 0 ? nameC : nameA
            let saved = refs.last?.id ?? ""
            check("9d 回转 \(pass) 现行位置与历史编号", refs.count == 3 && refs.prefix(2).map(\.id) == currentIDs
                  && refs.map(\.name) == ["old.png", "second.png", "old.png"]
                  && refs.compactMap(\.archivedRelativePath) == [now, nameB, other]
                  && ImporterAdapter.isDerivedID(saved) && (historyIDs[other] ?? saved) == saved)
            historyIDs[other] = saved
            ids.formUnion(refs.map(\.id))
        }
        check("双附件·首图回转：两个现行 ID 与首图两个稳定历史 ID，短 ID 旧副本不再另列",
              ids.count == 4 && ids.allSatisfy(ImporterAdapter.isDerivedID)
              && Set(historyIDs.keys) == Set([nameA, nameC]) && ids == Set(currentIDs + Array(historyIDs.values)))
    }
    // ---- 10. Tenth round's review, blocking item 2. A reference to a file outside the
    //      permitted folders that the user neither selected nor approved the bytes of. The
    //      writer never opens such a file; the adapter, matching the record to its stored
    //      copy, read it before it asked. Nothing may be read: the access time of the file
    //      is set to a fixed past moment first and must still be that moment after a scan.
    do {
        let old = try make(false)
        defer { remove(old.lib.base) }
        let stamp = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
        let version = old.folder.appendingPathComponent("versions/00000001")
        let oldStamp = Int64(dates.now.addingTimeInterval(-400 * 86400).timeIntervalSince1970 * 1000)
        let original = try String(contentsOf: version.appendingPathComponent("events/session.json"), encoding: .utf8)
        precondition(original.contains("\(oldStamp)"))
        let body = original.replacingOccurrences(of: "\(oldStamp)", with: "\(stamp)")
        try Data(body.utf8).write(to: version.appendingPathComponent("events/session.json"))
        var manifest = try decode(Manifest.self, Data(contentsOf: version.appendingPathComponent("manifest.json")))
        manifest.files["events/session.json"] = SHA256Hex.hash(data: Data(body.utf8))
        let manifestBytes = try json(manifest)
        try manifestBytes.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifestBytes), title: "historyAlpha")).write(to: old.folder.appendingPathComponent("current.json"))
        // Inside the synthetic home (so the test needs nothing outside it) but outside the
        // three folders the writer reads from.
        let external = old.lib.base.home.appendingPathComponent("external.png")
        try (png + Data([22])).write(to: external)
        func accessSecond() -> Int {
            var st = stat()
            precondition(lstat(external.path, &st) == 0)
            return Int(st.st_atimespec.tv_sec)
        }
        var st = stat()
        precondition(lstat(external.path, &st) == 0)
        var times = [timeval(tv_sec: 946684800, tv_usec: 0), timeval(tv_sec: st.st_mtimespec.tv_sec, tv_usec: Int32(st.st_mtimespec.tv_nsec / 1000))]
        precondition(utimes(external.path, &times) == 0 && accessSecond() == 946684800)
        let inRangeAlpha = try Source.userImage("m-old", "historyAlpha", blob: external, name: "old.png")
        try source([inRangeAlpha, beta], home: old.lib.base.home)
        let first = run(old)
        let afterFirst = accessSecond()
        let loaded = try old.lib.base.reader.load(sessionFolder: old.folder)
        let markdown = try String(contentsOf: old.folder.appendingPathComponent(String(format: "versions/%08d", loaded.version)).appendingPathComponent("conversation.md"), encoding: .utf8)
        let externalName = SHA256Hex.hash(data: png + Data([22])) + ".png"
        check("未授权路径：迁移不读取目录外的文件，旧图仍是一个可用链接", first.failedSessions.isEmpty && afterFirst == 946684800
              && loaded.session.messages.map(\.text) == ["historyAlpha", "newBeta"] && loaded.fileURL(old.image) != nil
              && markdown.components(separatedBy: "attachments/" + externalName).count - 1 == 0
              && markdown.components(separatedBy: "attachments/").count - 1 == 1,
              "atime=\(afterFirst) failed=\(first.failedSessions) link=\(String(describing: loaded.fileURL(old.image)))")
        precondition(utimes(external.path, &times) == 0 && accessSecond() == 946684800)
        try (Data(contentsOf: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")) + Data([10])).write(to: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl"))
        let second = run(old)
        let afterSecond = accessSecond()
        let reloaded = try old.lib.base.reader.load(sessionFolder: old.folder)
        check("未授权路径：空行强制重扫同样不读取，且不重复引用", second.failedSessions.isEmpty && afterSecond == 946684800 && reloaded.version == loaded.version
              && reloaded.session.messages.flatMap { $0.attachments }.count == loaded.session.messages.flatMap { $0.attachments }.count,
              "atime=\(afterSecond) v=\(reloaded.version) failed=\(second.failedSessions)")
    }
}

/// Ninth round, blocking item 1. Two records of one session that share a role, a time and a
/// text are two records, and the eighth round's cross-id matching (`sameRecord`) took the
/// second one for the first one's re-derived copy: the first was dropped from the body while
/// the order still named it, so the reader showed one line where the source had two, and a
/// same-named attachment of the first was never archived. The same matching let a compaction
/// summary and a final answer with the same wording stand in for each other, so the archived
/// answer changed from one forced rescan to the next.
///
/// Now only an entry the archive held before the scan is ever matched across ids, each such
/// entry is offered once, an entry found under its own id is claimed first, the phase is part
/// of what tells records apart, and an attachment is handed on across ids by its bytes alone.
/// Every case here is a fresh WorkBuddy or Codex session with no archive to carry on, where
/// nothing should ever be matched across ids; the real cross-id cases stay in
/// `shortIDMigrationCarriesHistory`.
func distinctRecordsAreNotMerged() throws {
    let t = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
    let first = try Source.userText("m1", "alpha")
    let second = try Source.userText("m2", "alpha")
    let compaction = try Source.json(["type": "message", "role": "user", "id": "m2", "timestamp": t, "content": [["type": "input_text", "text": "alpha"]],
                                      "providerData": ["isCompacted": true]])
    let later = try Source.json(["type": "message", "role": "user", "id": "m2", "timestamp": t + 1, "content": [["type": "input_text", "text": "alpha"]]])
    let third = try Source.userText("m3", "alpha")
    let other = try Source.userText("m2", "beta")
    /// `append`: the source holds only the first record for the first run, then both.
    func scenario(_ label: String, _ lines: [Data], append: Bool = false, blobs: (URL, URL)? = nil, userSurvives: Bool = false, home passed: URL? = nil) throws {
        let f = try Source.workbuddy(append ? [lines[0]] : lines, home: passed)
        defer { remove(f) }
        let src = f.home.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
        if append {
            let seed = f.run(settings())
            precondition(seed.failedSessions.isEmpty && f.loaded()?.session.messages.count == 1)
            try lines.reduce(into: Data()) { $0 += $1 }.write(to: src)
        }
        for step in 1...3 {
            // The third run is forced to parse again: only a blank line is added.
            if step == 3 { try (Data(contentsOf: src) + Data([10])).write(to: src) }
            let run = f.run(settings())
            guard let loaded = f.loaded(), let row = f.reader.summaries().first else {
                check("\(label) \(step)：归档可读", false, "unreadable \(run.failedSessions)"); continue
            }
            let messages = loaded.session.messages
            let raw = try JSONSerialization.jsonObject(with: Data(f.text("events/session.json").utf8)) as! [String: Any]
            let wire = raw["messages"] as! [[String: Any]]
            let cursor = f.state.loadProgress().values.first { $0.folderName == row.folder.lastPathComponent }
            // Every id the order names is an entry the body still holds (a message, a tool
            // call, a file change or a marker), and every message is in the order: nothing
            // dangles and nothing is held beside the order.
            let known = Set(messages.map(\.id)).union(loaded.session.toolCalls.map(\.id)).union(loaded.session.fileChanges.map(\.id)).union(loaded.session.markers.keys)
            check("\(label) \(step)：不同编号的记录各自保留，order 无悬空", messages.count == lines.count && wire.count == lines.count
                  && Set(messages.map(\.id)).count == lines.count && Set(loaded.session.order).count == loaded.session.order.count
                  && loaded.session.order.allSatisfy { known.contains($0) } && messages.allSatisfy { loaded.session.order.contains($0.id) },
                  "wire=\(wire.count) reader=\(messages.count) order=\(loaded.session.order.count) ids=\(Set(messages.map(\.id)).count) dangling=\(loaded.session.order.filter { !known.contains($0) })")
            check("\(label) \(step)：正文与交接含全部记录", f.text("conversation.md").components(separatedBy: "alpha").count - 1 >= lines.count
                  && f.text("HANDOFF.md").components(separatedBy: "alpha").count - 1 >= lines.count,
                  "md=\(f.text("conversation.md").components(separatedBy: "alpha").count - 1) handoff=\(f.text("HANDOFF.md").components(separatedBy: "alpha").count - 1)")
            check("\(label) \(step)：无失败、无受阻、游标准确", run.failedSessions.isEmpty && f.state.loadBlocked().count == 0
                  && cursor?.retry == false && cursor?.publishedStamp == archiveStamp(row.folder, version: loaded.version),
                  "failed=\(run.failedSessions) blocked=\(f.state.loadBlocked().count) retry=\(String(describing: cursor?.retry))")
            if let (blob1, blob2) = blobs {
                let paths = messages.flatMap { $0.attachments.compactMap(\.archivedRelativePath) }
                let archived1 = SHA256Hex.hash(data: try Data(contentsOf: blob1)) + ".png"
                let archived2 = SHA256Hex.hash(data: try Data(contentsOf: blob2)) + ".png"
                check("\(label) \(step)：同名不同字节的两份图片各自归档", paths.count == 2 && Set(paths) == [archived1, archived2]
                      && messages[0].attachments.compactMap(\.archivedRelativePath) == [archived1]
                      && messages[1].attachments.compactMap(\.archivedRelativePath) == [archived2]
                      && messages.allSatisfy { $0.attachments.allSatisfy { loaded.attachmentURL($0) != nil } },
                      "paths=\(paths) want=\([archived1, archived2])")
            }
            if userSurvives {
                check("\(label) \(step)：普通用户消息与压缩记录各保留一条", messages.filter { $0.phase == nil }.count == 1
                      && messages.filter { $0.phase == "compaction" }.count == 1 && f.text("HANDOFF.md").contains("> [1] alpha"),
                      "phases=\(messages.map { $0.phase ?? "-" })}")
            }
            // An unchanged rescan and a forced one write no new version: the body is already what the source says.
            if step > 1 { check("\(label) \(step)：重扫不新增版本", run.updatedThisRun == 0 && loaded.version == (append ? 2 : 1), "updated=\(run.updatedThisRun) v=\(loaded.version)") }
        }
    }
    do {
        let h = Source.newHome()
        let blob1 = try blobStore(h)
        let blob2 = try write("blob-2", png + Data([123]), in: blob1.deletingLastPathComponent())
        let lines = [try Source.userImage("m1", "alpha", blob: blob1, name: "a.png"), try Source.userImage("m2", "alpha", blob: blob2, name: "a.png")]
        try scenario("同名图片", lines, blobs: (blob1, blob2), home: h)
    }
    try scenario("两条同文同时", [first, second])
    try scenario("先一条再追加", [first, second], append: true)
    try scenario("普通消息后接同文同时的压缩记录", [first, compaction], userSurvives: true)
    try scenario("相差 1ms", [first, later])
    try scenario("正文不同", [first, other])
    try scenario("三条同文同时", [first, second, third])
    // ---- Codex: a compaction summary, an interim update and a final answer that share a
    //      wording and a time are three records; only a true repeat of one reply is one. ----
    do {
        // The fourth round's phase fixture with an interim update and a final answer that
        // share a wording: the parser keeps both (`SessionBuilder.sameReplyRecorded`), and
        // the archive must keep both as well, through however many forced rescans.
        var lines = Data()
        func add(_ type: String, _ payload: [String: Any]) throws {
            lines += try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": "2026-12-18T12:00:00Z", "payload": payload]) + Data([10])
        }
        try add("session_meta", ["id": "codex-phase"])
        for phase in ["missing", "final_answer", "commentary", "mixed"] {
            try add("response_item", ["role": "user", "type": "message", "content": "question " + phase])
            var item: [String: Any] = ["type": "agent_message", "message": "same " + phase]
            if phase != "missing" { item["phase"] = phase == "mixed" ? "commentary" : phase }
            try add("event_msg", item)
            try add("response_item", ["role": "assistant", "type": "message", "phase": phase == "commentary" ? "commentary" : "final_answer",
                                     "content": [["type": "output_text", "text": "same " + phase]]])
        }
        try add("compacted", ["message": "same compacted"])
        try add("response_item", ["type": "message", "role": "assistant", "phase": "final_answer", "content": [["type": "output_text", "text": "same compacted"]]])
        let home = Source.newHome()
        let folder = home.appendingPathComponent(".codex/sessions/2026/12/18")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("rollout-2026-12-18T11-59-59-00000000-0000-4000-8000-000000000022.jsonl")
        try lines.write(to: source)
        let library = Source.newLibrary()
        let f = Fixture(home: home, library: library, state: LocalStateStore(directory: home.appendingPathComponent("state")),
                        project: home.appendingPathComponent("project"), reader: ArchiveReader(layout: LibraryLayout(root: library)))
        defer { remove(f) }
        let parsed = try ImporterKit.readSession(ImporterKit.scanSources(home: home).first!, contextText: TranscriptVisibility.userText)
        let parsedTexts = parsed.events.compactMap { event -> String? in if case .message(let m) = event { return m.text }; return nil }
        check("Codex 阶段：解析器区分 commentary、compaction 与 final", parsedTexts.filter { $0 == "same mixed" }.count == 2 && parsedTexts.filter { $0 == "same compacted" }.count == 2,
              "parsed=\(parsedTexts)")
        var last: [Message] = []
        for round in 1...4 {
            // Every round after the first is forced to parse again: only a blank line is added.
            if round > 1 { try (Data(contentsOf: source) + Data([10])).write(to: source) }
            let run = f.run(settings())
            guard let loaded = f.loaded() else { check("Codex 阶段 \(round)：归档可读", false, "\(run.failedSessions)"); continue }
            let messages = loaded.session.messages
            let raw = try JSONSerialization.jsonObject(with: Data(f.text("events/session.json").utf8)) as! [String: Any]
            let wire = raw["messages"] as! [[String: Any]]
            let phases = messages.filter { $0.text == "same mixed" }.compactMap(\.phase).sorted()
            let compacted = messages.filter { $0.text == "same compacted" }.compactMap(\.phase).sorted()
            check("Codex 阶段 \(round)：同文的 commentary 与 final 都保留", phases == ["commentary", "final"], "phases=\(phases)")
            check("Codex 阶段 \(round)：同文的压缩摘要与 final 都保留", compacted == ["compaction", "final"], "phases=\(compacted)")
            check("Codex 阶段 \(round)：缺 phase 与 final、同阶段双通道只保留一次",
                  ["same missing", "same final_answer", "same commentary"].allSatisfy { word in messages.filter { $0.text == word }.count == 1 },
                  "counts=\(["same missing", "same final_answer", "same commentary"].map { word in messages.filter { $0.text == word }.count })")
            let known = Set(messages.map(\.id)).union(loaded.session.toolCalls.map(\.id)).union(loaded.session.fileChanges.map(\.id)).union(loaded.session.markers.keys)
            check("Codex 阶段 \(round)：wire 与阅读器一致，order 无悬空", wire.count == messages.count && Set(loaded.session.order).count == loaded.session.order.count
                  && loaded.session.order.allSatisfy { known.contains($0) } && messages.allSatisfy { loaded.session.order.contains($0.id) },
                  "wire=\(wire.count) reader=\(messages.count) order=\(loaded.session.order.count) dangling=\(loaded.session.order.filter { !known.contains($0) })")
            // The transcript shows both records; the handoff, which excerpts the latest replies,
            // shows the final answer of each pair and never loses it from one rescan to the next.
            check("Codex 阶段 \(round)：conversation.md 含两份，HANDOFF 含最终答复",
                  f.text("conversation.md").components(separatedBy: "same mixed").count - 1 >= 2
                  && f.text("conversation.md").components(separatedBy: "same compacted").count - 1 >= 2
                  && f.text("HANDOFF.md").components(separatedBy: "same mixed").count - 1 >= 1
                  && f.text("HANDOFF.md").components(separatedBy: "same compacted").count - 1 >= 1,
                  "mdMixed=\(f.text("conversation.md").components(separatedBy: "same mixed").count - 1) mdCompacted=\(f.text("conversation.md").components(separatedBy: "same compacted").count - 1) handoffMixed=\(f.text("HANDOFF.md").components(separatedBy: "same mixed").count - 1) handoffCompacted=\(f.text("HANDOFF.md").components(separatedBy: "same compacted").count - 1)")
            // The same wording under two phases tells nothing about which record a reference
            // points at (the ninth round's review): the number must be checked. Each pair
            // has exactly one final answer, and the handoff's reference to the wording is
            // that record's position in the order, never the commentary or compaction one.
            // The body holds each wording exactly twice, no more.
            let positions = Dictionary(uniqueKeysWithValues: loaded.session.order.enumerated().map { ($0.element, $0.offset + 1) })
            for word in ["same mixed", "same compacted"] {
                let pair = messages.filter { $0.text == word }
                let finals = pair.filter { $0.phase == "final" }.compactMap { positions[$0.id] }
                let nonFinals = pair.filter { $0.phase != "final" }.compactMap { positions[$0.id] }
                let handoffText = f.text("HANDOFF.md")
                let referenced = pair.compactMap { message in
                    positions[message.id].flatMap { handoffText.contains("> [\($0)] \(word)") ? $0 : nil }
                }
                // The body is counted where it is written, not in the reader's model: each
                // record opens a block of its own, numbered by its place in the order
                // ("**[n]**", then the heading, then the text). The tenth round's review
                // showed a body carrying the wording a third time passing a count of the
                // records alone, so the blocks whose text is this wording are counted, and
                // must be exactly the pair's, each once.
                let body = f.text("conversation.md")
                let blocks = body.components(separatedBy: "**[").dropFirst().map { block -> (number: Int, text: String) in
                    let parts = block.components(separatedBy: "\n\n")
                    // "**[n]**", then the heading line, then the record's text.
                    return (number: Int(parts[0].prefix { $0.isNumber }) ?? 0, text: parts.count > 2 ? parts[2] : "")
                }
                let spoken = blocks.filter { $0.text == word }.map(\.number).sorted()
                check("Codex 阶段 \(round)：「\(word)」正文恰好两份，HANDOFF 只引用 final 的编号",
                      messages.filter { $0.text == word }.count == 2 && spoken == (finals + nonFinals).sorted() && finals.count == 1 && referenced == finals
                          && !nonFinals.contains(where: { referenced.contains($0) }),
                      "finals=\(finals) nonFinals=\(nonFinals) spoken=\(spoken) referenced=\(referenced) md=\(f.text("conversation.md").components(separatedBy: word).count - 1)")
            }
            check("Codex 阶段 \(round)：无失败、无受阻", run.failedSessions.isEmpty && f.state.loadBlocked().count == 0, "failed=\(run.failedSessions)")
            if round > 1 { check("Codex 阶段 \(round)：强制重解析不改变有效内容", messages.map { $0.text + "|" + ($0.phase ?? "-") } == last.map { $0.text + "|" + ($0.phase ?? "-") } && run.updatedThisRun == 0,
                                 "before=\(last.map { $0.text + "|" + ($0.phase ?? "-") }) after=\(messages.map { $0.text + "|" + ($0.phase ?? "-") }) updated=\(run.updatedThisRun)") }
            last = messages
        }
    }
}

/// Tenth round, blocking item 1. The ninth round indexed every archived entry for a match
/// across ids and claimed an entry under its own id only when the loop reached it, so the
/// order of the batch decided: with m1 archived and a second record m2 of the same role,
/// time and text parsed ahead of it (inserted before it in the source), m2 took m1's entry
/// across ids, and m1, matched under its own id later in the batch, was still retired as
/// superseded. The reader showed one line where the source had two, the order named the
/// missing record, a same-named image of m1 hung on m2, and a source that had rotated m1
/// out lost it for good. Nothing was reported.
///
/// Now the stable ids of the whole batch are reserved before any match across ids, and an
/// entry whose id has the shape this release derives is never offered across ids at all:
/// two derived ids are two records. Each case writes m1 alone first, then changes the source
/// (a record inserted before it, the source rotated down to the new record alone, two
/// same-named images of different bytes, a plain append), rescans once and then twice more
/// with only a blank line added. Every run must show both events where the source has both,
/// and the one the source rotated out but the archive still holds, an order without a
/// dangling id, each image under its own record, and a handoff that does not change from
/// one forced rescan to the next.
func stableIDsReservedAcrossABatch() throws {
    let first = try Source.userText("m1", "alpha")
    let second = try Source.userText("m2", "alpha")
    for kind in ["prepend", "rotated", "images", "append"] {
        let h = Source.newHome()
        let blob1 = try blobStore(h)
        let blob2 = try write("blob-2", png + Data([123]), in: blob1.deletingLastPathComponent())
        let a = kind == "images" ? try Source.userImage("m1", "alpha", blob: blob1, name: "a.png") : first
        let b = kind == "images" ? try Source.userImage("m2", "alpha", blob: blob2, name: "a.png") : second
        let f = try Source.workbuddy([a], home: h)
        defer { remove(f) }
        let src = h.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
        let data = kind == "append" ? a + b : (kind == "rotated" ? b : b + a)
        // The archive holds m1 after the first run; the rotated case keeps it although the
        // source no longer offers it, so the expected body is two records in every case.
        let expected = 2
        var handoff: String?
        var heldIDs = Set<String>()
        var attachments: [[String]] = []
        for step in 0...4 {
            if step == 1 { try data.write(to: src) }
            if step > 2 { try (Data(contentsOf: src) + Data([10])).write(to: src) }
            let parsed = try ImporterKit.readSession(ImporterKit.scanSources(home: h).first!, contextText: TranscriptVisibility.userText)
            let run = f.run(settings())
            guard let loaded = f.loaded(), let row = f.reader.summaries().first else {
                check("\(kind) \(step)：归档可读", false, "unreadable \(run.failedSessions)"); continue
            }
            let messages = loaded.session.messages
            let ids = messages.map(\.id)
            let known = Set(ids).union(loaded.session.toolCalls.map(\.id)).union(loaded.session.fileChanges.map(\.id)).union(loaded.session.markers.keys)
            let cursor = f.state.loadProgress().values.first { $0.folderName == row.folder.lastPathComponent }
            let parsedIDs = parsed.events.map(\.id)
            let expectedParsed = step == 0 ? 1 : (kind == "rotated" ? 1 : 2)
            let expectedBody = step == 0 ? 1 : expected
            // The id m1 was archived under at step 0 stays in the body in every later step:
            // a record inserted before it, or the source rotating it out, never takes its place.
            let keptFirst = step == 0 || ids.contains(heldIDs.first ?? "")
            check("\(kind) \(step)：解析与归档各保留独立事件，原 m1 编号不丢，order 无悬空", parsedIDs.count == expectedParsed && messages.count == expectedBody
                  && Set(ids).count == expectedBody && keptFirst && loaded.session.order.count == known.count
                  && loaded.session.order.allSatisfy { known.contains($0) } && messages.allSatisfy { loaded.session.order.contains($0.id) },
                  "parsed=\(parsedIDs) ids=\(ids) order=\(loaded.session.order) dangling=\(loaded.session.order.filter { !known.contains($0) })")
            check("\(kind) \(step)：无失败、无受阻、游标准确", run.failedSessions.isEmpty && f.state.loadBlocked().count == 0
                  && cursor?.retry == false && cursor?.publishedStamp == archiveStamp(row.folder, version: loaded.version),
                  "failed=\(run.failedSessions) retry=\(String(describing: cursor?.retry))")
            let md = f.text("conversation.md")
            // The fallback title is the first message's text, so the heading carries the
            // wording once more than the records do.
            check("\(kind) \(step)：conversation.md 正文份数与归档一致", md.components(separatedBy: "alpha").count - 1 == expectedBody + 1,
                  "md=\(md.components(separatedBy: "alpha").count - 1) want=\(expectedBody + 1)")
            if kind == "images" && step >= 1 {
                let archived1 = SHA256Hex.hash(data: try Data(contentsOf: blob1)) + ".png"
                let archived2 = SHA256Hex.hash(data: try Data(contentsOf: blob2)) + ".png"
                // The record parsed first (m2) owns the second blob, the record parsed second
                // (m1) the first: each image under its own record, none under both.
                attachments = messages.map { $0.attachments.compactMap(\.archivedRelativePath) }
                check("\(kind) \(step)：两张同名图片各归原主", attachments == [[archived2], [archived1]]
                      && messages.allSatisfy { $0.attachments.allSatisfy { loaded.attachmentURL($0) != nil } },
                      "paths=\(attachments) want=\([[archived2], [archived1]])")
            }
            let current = SHA256Hex.hash(string: f.text("HANDOFF.md"))
            // From the first run that sees the whole source on, a forced rescan (only a blank
            // line) changes neither the handoff nor the attachments, and writes no version.
            if step >= 2, let before = handoff {
                check("\(kind) \(step)：不变扫描与空行重扫不改变交接与附件归属", current == before && run.updatedThisRun == 0
                      && (kind != "images" || attachments == messages.map { $0.attachments.compactMap(\.archivedRelativePath) }),
                      "handoff \(before) -> \(current) updated=\(run.updatedThisRun)")
            }
            handoff = current
            if step == 0 { heldIDs = Set(ids) }
        }
    }
    // The tenth round's review widened the two-record cases to five records of one role,
    // one time and one text, each with a same-named image of its own bytes. The source first
    // offers 0, 1, 2; a record inserted before them makes it 4, 3, 0, 1, 2 (all five are
    // kept), and a rotation makes it 3 alone (the archive still holds 0, 1, 2 beside it, so
    // four are kept). Every record keeps the id derived for it at the first scan and the one
    // image that is its own, and a forced rescan changes neither file.
    for kind in ["fivePrepend", "fourRotate"] {
        let h = Source.newHome()
        let blob = try blobStore(h)
        let f = try Source.workbuddy([], home: h)
        defer { remove(f) }
        let src = h.appendingPathComponent(".workbuddy/projects/demo/00000000-0000-4000-8000-000000000009.jsonl")
        var lines = [Data](), paths = [String](), keys = [String]()
        for index in 0..<5 {
            let bytes = png + Data([UInt8(index)])
            let url = try write("img\(index)", bytes, in: blob.deletingLastPathComponent())
            let line = try Source.userImage("msg\(index)", "alpha", blob: url, name: "same.png")
            try line.write(to: src)
            let event = try ImporterKit.readSession(ImporterKit.scanSources(home: h).first!, contextText: TranscriptVisibility.userText).events.first!
            lines.append(line)
            paths.append(SHA256Hex.hash(data: bytes) + ".png")
            keys.append(SHA256Hex.hash(string: event.id))
        }
        var prior: [Data]?
        for step in 0...4 {
            if step < 2 {
                let indices = step == 0 ? [0, 1, 2] : (kind == "fivePrepend" ? [4, 3, 0, 1, 2] : [3])
                try indices.map { lines[$0] }.reduce(into: Data()) { $0 += $1 }.write(to: src)
            } else if step > 2 { try (Data(contentsOf: src) + Data([10])).write(to: src) }
            let run = f.run(settings())
            let expected = step == 0 ? 3 : (kind == "fivePrepend" ? 5 : 4)
            guard let loaded = f.loaded() else {
                check("\(kind) \(step)：归档可读", false, "unreadable \(run.failedSessions)"); continue
            }
            let messages = loaded.session.messages
            let ids = messages.map(\.id)
            let files = try ["conversation.md", "HANDOFF.md"].map { try Data(contentsOf: f.loaded()!.directory.appendingPathComponent($0)) }
            check("\(kind) \(step)：编号与 order 是源里那几条，无悬空，无失败",
                  ids.count == expected && Set(ids) == Set(keys.prefix(expected)) && Set(loaded.session.order) == Set(ids)
                  && loaded.session.order.count == expected && run.failedSessions.isEmpty,
                  "expected=\(Array(keys.prefix(expected))) ids=\(ids) order=\(loaded.session.order) failed=\(run.failedSessions)")
            check("\(kind) \(step)：每条记录只挂自己的那张图，且可打开",
                  messages.allSatisfy { message in
                      guard let index = keys.firstIndex(of: message.id) else { return false }
                      return message.attachments.count == 1 && message.attachments[0].archivedRelativePath == paths[index] && loaded.fileURL(paths[index]) != nil
                  }, "paths=\(messages.map { $0.attachments.compactMap(\.archivedRelativePath) }) want=\(Array(paths.prefix(expected)))")
            if step >= 2 {
                check("\(kind) \(step)：不变扫描与空行重扫不改变正文与交接", files == prior && run.updatedThisRun == 0,
                      "same=\(files == prior) updated=\(run.updatedThisRun)")
            }
            prior = files
        }
    }
}

/// Ninth round, blocking item 2. Without a cursor, a session whose earlier release's folder
/// (the older naming) reads by its body and identity but whose attachment is missing or does
/// not hash to its manifest was passed over by the lookup, and the run silently filed the
/// session under a second folder: one session, two folders, two list rows, Alpha in one and
/// Beta in the other, nothing reported. Restoring the file did not bring them together.
///
/// Now the folder is recognised by what vouches for the session (its body and identity, read
/// by the transcript alone) and only then verified whole. When it is not whole, nothing is
/// written and no second folder is opened: the run says which folder and what is wrong with
/// it, the cursor names that folder at version 0 with a retry, the folder's bytes are left as
/// they are and the cleanup keeps away from it. Once the file reads again the next run
/// continues the session in place, from the version it really has.
func incompletePriorFilingIsNotDuplicated() throws {
    struct Old {
        let lib: CleanupLibrary
        let folder: URL
        let key: String
        let name: String
        let image: String
    }
    /// The eighth round's fixture: a v1 under the older naming, id `x`, origin
    /// `workbuddy:x`, one 400-day-old message with an archived image, and no cursor.
    func make() throws -> Old {
        let lib = try CleanupLibrary.make()
        let legacyName = LibraryLayout.sessionFolderName(sequence: 1, sessionID: "workbuddy:x")
        let folder = lib.base.library.appendingPathComponent(LibraryLayout.deviceFolderName(id: "artifact", name: "")).appendingPathComponent("WorkBuddy").appendingPathComponent(legacyName)
        let version = folder.appendingPathComponent("versions/00000001")
        try manager.createDirectory(at: version.appendingPathComponent("attachments"), withIntermediateDirectories: true)
        try manager.createDirectory(at: version.appendingPathComponent("events"), withIntermediateDirectories: true)
        let image = SHA256Hex.hash(data: png) + ".png"
        try png.write(to: version.appendingPathComponent("attachments/" + image))
        let old = dates.now.addingTimeInterval(-400 * 86400)
        let stamp = Int64(old.timeIntervalSince1970 * 1000)
        let sessionJSON = """
        {"id":"x","source":"WorkBuddy","originSessionID":"workbuddy:x","title":"historyAlpha","order":["m1"],"markers":{},"messages":[{"id":"m1","role":"user","sentAt":\(stamp),"text":"historyAlpha","attachments":[{"id":"a","name":"old.png","kind":"image","availability":"archived","needsConfirmation":false,"archivedRelativePath":"\(image)"}]}],"toolCalls":[],"fileChanges":[],"issues":[],"redactionCount":0,"completeness":"complete","isOriginDeleted":false}
        """
        try Data(sessionJSON.utf8).write(to: version.appendingPathComponent("events/session.json"))
        for file in ["conversation.md", "HANDOFF.md"] { try Data("# historyAlpha".utf8).write(to: version.appendingPathComponent(file)) }
        var hashes: [String: String] = [:]
        for file in ["conversation.md", "HANDOFF.md", "events/session.json", "attachments/" + image] {
            hashes[file] = SHA256Hex.hash(data: try Data(contentsOf: version.appendingPathComponent(file)))
        }
        let manifest = try json(Manifest(sessionID: "x", originSessionID: "workbuddy:x", deviceID: "artifact", source: .workbuddy, title: "historyAlpha", preview: "", project: nil, model: nil, lastMessageAt: old, version: 1, messageCount: 1, files: hashes))
        try manifest.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifest), title: "historyAlpha")).write(to: folder.appendingPathComponent("current.json"))
        return Old(lib: lib, folder: folder, key: SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:x"), name: legacyName, image: image)
    }
    func run(_ old: Old) -> ImportProgress {
        ImportCoordinator(libraryRoot: old.lib.base.library, home: old.lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                          settings: settings(), state: old.lib.base.state, onProgress: { _ in }).run(now: dates.now)
    }
    func folders(_ old: Old) -> [String] {
        ((try? manager.contentsOfDirectory(atPath: old.folder.deletingLastPathComponent().path)) ?? []).filter { $0.hasPrefix("S") }.sorted()
    }
    func texts(_ old: Old) -> [String] { (try? old.lib.base.reader.load(sessionFolder: old.folder))?.session.messages.map(\.text) ?? [] }
    let beta = try Source.userText("m2", "newBeta")
    for mode in ["missing", "damaged", "intact"] {
        let old = try make()
        defer { remove(old.lib.base) }
        // The source rotated: only the new record is left.
        try beta.write(to: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl"))
        let blob = old.folder.appendingPathComponent("versions/00000001/attachments/" + old.image)
        if mode == "missing" { try manager.removeItem(at: blob) }
        if mode == "damaged" { try Data([0]).write(to: blob) }
        let before = archiveBytes(old.folder)
        let first = run(old)
        let entry = old.lib.base.state.loadProgress()[old.key]
        let blocked = (try? old.lib.base.state.readBlocked()) ?? [:]
        if mode == "intact" {
            check("附件完整：原位续写，一个目录一条记录", folders(old) == [old.name] && old.lib.base.reader.summaries().count == 1 && texts(old) == ["historyAlpha", "newBeta"]
                  && entry?.folderName == old.name && entry?.version == 2 && entry?.retry == false && blocked.isEmpty && first.failedSessions.isEmpty,
                  "folders=\(folders(old)) rows=\(old.lib.base.reader.summaries().count) texts=\(texts(old)) entry=\(String(describing: entry))")
            continue
        }
        check("\(mode)：不另建目录，一条列表记录", folders(old) == [old.name] && old.lib.base.reader.summaries().count == 1 && first.importedThisRun == 0 && first.updatedThisRun == 0,
              "folders=\(folders(old)) rows=\(old.lib.base.reader.summaries().count) imported=\(first.importedThisRun) updated=\(first.updatedThisRun)")
        check("\(mode)：旧目录字节不变", before == archiveBytes(old.folder), "same=\(before == archiveBytes(old.folder))")
        check("\(mode)：明确提示附件缺失或校验失败", first.failedSessions.count == 1 && first.failedSessions[0].contains("附件缺失或校验失败")
              && first.failedSessions[0].contains("已保留原档案") && !first.failedSessions[0].contains("尚未完整到达") && !first.failedSessions[0].contains("无法确认为同一会话"),
              "failed=\(first.failedSessions)")
        check("\(mode)：游标指向旧目录、版本 0、保留重试，不登记成功", entry?.folderName == old.name && entry?.version == 0 && entry?.retry == true
              && entry?.publishedStamp == nil && entry?.sourceStamp != nil, "entry=\(String(describing: entry))")
        check("\(mode)：受阻记录指向旧目录，保护其不被清理", blocked.count == 1 && blocked.values.first?.folderName == old.name
              && blocked.values.first?.sessionID == old.key && blocked.values.first?.deviceID == "artifact" && blocked.values.first?.source == .workbuddy,
              "blocked=\(blocked.values.map { "\($0.folderName)" })")
        // Still not whole: the run keeps saying so, writes nothing, opens nothing.
        let again = run(old)
        check("\(mode)：未恢复时重扫仍拒绝且字节不变", again.updatedThisRun == 0 && again.failedSessions.count == 1 && again.failedSessions[0].contains("附件缺失或校验失败")
              && folders(old) == [old.name] && before == archiveBytes(old.folder) && old.lib.base.state.loadProgress()[old.key]?.retry == true,
              "updated=\(again.updatedThisRun) failed=\(again.failedSessions) folders=\(folders(old))")
        // Restored: continued in place, one session, one Alpha, one Beta, the link opens, the
        // retry is cleared, the old version keeps its bytes.
        let v1 = old.folder.appendingPathComponent("versions/00000001")
        let v1Bytes = mode == "missing" ? nil : archiveBytes(v1)
        try png.write(to: blob)
        let v1Before = archiveBytes(v1)
        let restored = run(old)
        let loaded = try? old.lib.base.reader.load(sessionFolder: old.folder)
        let after = old.lib.base.state.loadProgress()[old.key]
        check("\(mode)：恢复后原位续写 v2，Alpha 与 Beta 各一份，附件可用", restored.failedSessions.isEmpty && restored.updatedThisRun == 1
              && loaded?.version == 2 && loaded?.session.messages.map(\.text) == ["historyAlpha", "newBeta"] && loaded?.fileURL(old.image) != nil
              && loaded?.session.messages.allSatisfy { $0.attachments.allSatisfy { loaded?.attachmentURL($0) != nil } } == true,
              "failed=\(restored.failedSessions) updated=\(restored.updatedThisRun) v=\(String(describing: loaded?.version)) texts=\(String(describing: loaded?.session.messages.map(\.text))) link=\(String(describing: loaded?.fileURL(old.image)))")
        check("\(mode)：游标指向旧目录 v2、publishedStamp 匹配、不再重试、受阻清空", folders(old) == [old.name]
              && after?.folderName == old.name && after?.version == 2 && after?.retry == false && after?.publishedStamp == archiveStamp(old.folder, version: 2)
              && ((try? old.lib.base.state.readBlocked()) ?? [:]).isEmpty, "folders=\(folders(old)) entry=\(String(describing: after)) blocked=\(((try? old.lib.base.state.readBlocked()) ?? [:]).count)")
        check("\(mode)：v1 字节不变", v1Before == archiveBytes(v1) && v1Bytes.map { $0["events/session.json"] == v1Before["events/session.json"] } != false,
              "same=\(v1Before == archiveBytes(v1))")
        let markdown = try String(contentsOf: old.folder.appendingPathComponent("versions/00000002/conversation.md"), encoding: .utf8)
        let handoff = try String(contentsOf: old.folder.appendingPathComponent("versions/00000002/HANDOFF.md"), encoding: .utf8)
        check("\(mode)：v2 的 conversation.md 与 HANDOFF.md 含 Alpha 与 Beta", markdown.contains("historyAlpha") && markdown.contains("newBeta") && handoff.contains("historyAlpha") && handoff.contains("newBeta"))
        let last = run(old)
        check("\(mode)：再扫幂等", last.updatedThisRun == 0 && folders(old) == [old.name] && (try? old.lib.base.reader.load(sessionFolder: old.folder))?.version == 2,
              "updated=\(last.updatedThisRun) folders=\(folders(old))")
        _ = v1Bytes
    }
    // ---- A damaged older folder that is not this session does not block the source. ----
    do {
        let old = try make()
        defer { remove(old.lib.base) }
        // A second older folder, unreadable even by its transcript, of some other session.
        let other = old.folder.deletingLastPathComponent().appendingPathComponent(LibraryLayout.sessionFolderName(sequence: 2, sessionID: "workbuddy:other"))
        try manager.createDirectory(at: other.appendingPathComponent("versions/00000001"), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: other.appendingPathComponent("current.json"))
        try beta.write(to: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl"))
        let result = run(old)
        check("无关的损坏旧目录不阻塞本来源", result.failedSessions.isEmpty && texts(old) == ["historyAlpha", "newBeta"]
              && old.lib.base.state.loadProgress()[old.key]?.folderName == old.name && old.lib.base.state.loadProgress()[old.key]?.version == 2,
              "failed=\(result.failedSessions) texts=\(texts(old))")
        check("无关的损坏旧目录原样保留", (try? String(contentsOf: other.appendingPathComponent("current.json"), encoding: .utf8)) == "not json")
    }
}

/// Ninth round, non-blocking item. A run without a cursor that finds two older folders both
/// vouching for the session refuses and records the session under the derived current name,
/// which is no folder at all: the refusal has no folder of its own to name. When one of the
/// two is later withdrawn and the session is continued in the other, that placeholder used
/// to stay in the blocked set for good, under a name nothing would ever clear. Now a
/// successful write clears every record the session left under a name that is not a folder
/// on disk, and a record of another session under the folder written is left alone.
func ambiguousPlaceholderIsClearedOnRecovery() throws {
    struct Old {
        let lib: CleanupLibrary
        let folder: URL
        let copy: URL
        let key: String
        let name: String
    }
    func make() throws -> Old {
        let lib = try CleanupLibrary.make()
        let parent = lib.base.library.appendingPathComponent(LibraryLayout.deviceFolderName(id: "artifact", name: "")).appendingPathComponent("WorkBuddy")
        let name = LibraryLayout.sessionFolderName(sequence: 1, sessionID: "workbuddy:x")
        let folder = parent.appendingPathComponent(name)
        let version = folder.appendingPathComponent("versions/00000001")
        try manager.createDirectory(at: version.appendingPathComponent("attachments"), withIntermediateDirectories: true)
        try manager.createDirectory(at: version.appendingPathComponent("events"), withIntermediateDirectories: true)
        let old = dates.now.addingTimeInterval(-400 * 86400)
        let stamp = Int64(old.timeIntervalSince1970 * 1000)
        let sessionJSON = """
        {"id":"x","source":"WorkBuddy","originSessionID":"workbuddy:x","title":"historyAlpha","order":["m1"],"markers":{},"messages":[{"id":"m1","role":"user","sentAt":\(stamp),"text":"historyAlpha","attachments":[]}],"toolCalls":[],"fileChanges":[],"issues":[],"redactionCount":0,"completeness":"complete","isOriginDeleted":false}
        """
        try Data(sessionJSON.utf8).write(to: version.appendingPathComponent("events/session.json"))
        for file in ["conversation.md", "HANDOFF.md"] { try Data("# historyAlpha".utf8).write(to: version.appendingPathComponent(file)) }
        var hashes: [String: String] = [:]
        for file in ["conversation.md", "HANDOFF.md", "events/session.json"] {
            hashes[file] = SHA256Hex.hash(data: try Data(contentsOf: version.appendingPathComponent(file)))
        }
        let manifest = try json(Manifest(sessionID: "x", originSessionID: "workbuddy:x", deviceID: "artifact", source: .workbuddy, title: "historyAlpha", preview: "", project: nil, model: nil, lastMessageAt: old, version: 1, messageCount: 1, files: hashes))
        try manifest.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifest), title: "historyAlpha")).write(to: folder.appendingPathComponent("current.json"))
        let copy = parent.appendingPathComponent(LibraryLayout.sessionFolderName(sequence: 2, sessionID: "workbuddy:x"))
        try manager.copyItem(at: folder, to: copy)
        return Old(lib: lib, folder: folder, copy: copy, key: SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:x"), name: name)
    }
    func run(_ old: Old) -> ImportProgress {
        ImportCoordinator(libraryRoot: old.lib.base.library, home: old.lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                          settings: settings(), state: old.lib.base.state, onProgress: { _ in }).run(now: dates.now)
    }
    func folders(_ old: Old) -> [String] {
        ((try? manager.contentsOfDirectory(atPath: old.folder.deletingLastPathComponent().path)) ?? []).filter { $0.hasPrefix("S") }.sorted()
    }
    let old = try make()
    defer { remove(old.lib.base) }
    try Source.userText("m2", "newBeta").write(to: old.lib.base.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl"))
    let derived = "S-" + old.key.prefix(32)
    for pass in 1...2 {
        let result = run(old)
        let blocked = (try? old.lib.base.state.readBlocked()) ?? [:]
        check("多处记录 \(pass)：两处都拒绝，不写、不建目录，受阻记在派生现代名下", result.failedSessions.count == 1 && result.failedSessions[0].contains("多处记录")
              && folders(old).count == 2 && !folders(old).contains(derived) && old.lib.base.state.loadProgress()[old.key] == nil
              && blocked.count == 1 && blocked.values.first?.folderName == derived && blocked.values.first?.sessionID == old.key,
              "failed=\(result.failedSessions) folders=\(folders(old)) blocked=\(blocked.values.map { "\($0.folderName)" })")
    }
    // One withdrawn: the session is continued in the other, in place.
    try manager.moveItem(at: old.copy, to: old.lib.base.home.appendingPathComponent("withdrawn"))
    let result = run(old)
    let loaded = try? old.lib.base.reader.load(sessionFolder: old.folder)
    let blocked = (try? old.lib.base.state.readBlocked()) ?? [:]
    check("撤回一处后：在另一处原位续写", result.failedSessions.isEmpty && loaded?.version == 2 && loaded?.session.messages.map(\.text) == ["historyAlpha", "newBeta"]
          && old.lib.base.state.loadProgress()[old.key]?.folderName == old.name && folders(old) == [old.name],
          "failed=\(result.failedSessions) v=\(String(describing: loaded?.version)) texts=\(String(describing: loaded?.session.messages.map(\.text))) folders=\(folders(old))")
    check("撤回一处后：派生现代名下的受阻占位记录被清除", blocked.isEmpty, "blocked=\(blocked.values.map { "\($0.folderName)" })")
    let again = run(old)
    check("撤回一处后：重扫幂等且受阻仍为空", again.updatedThisRun == 0 && ((try? old.lib.base.state.readBlocked()) ?? [:]).isEmpty, "updated=\(again.updatedThisRun)")
}

/// The published stamp of `version` in `folder`, read as the coordinator reads it.
func publishedStamp(_ entry: SessionProgress, folder: URL, version: Int) -> Bool {
    entry.publishedStamp != nil && entry.publishedStamp == archiveStamp(folder, version: version)
}

/// Fifth review, blocking item 2. A legitimate archive of an earlier release, filed under the
/// older naming and with a bare word for its session id, must have its attachment verified
/// again on a click and in the background batch, from every way a session is loaded. The
/// fifth round accepted the folder on load but required the modern `device/source/` prefix
/// of the id when re-checking a file, so every such file came out `failed` with no link.
/// The modern shape rule now applies to modern folders only; the older folder is still held
/// to version, session id, source, device and client's session id against the snapshot, and
/// to the pointer, the manifest hashes and the file's own bytes. The refusals that share
/// this path are pinned beside it: a wrong version, a replaced session, a file struck from
/// the manifest, a symlink and tampered bytes are all still refused, asked of the snapshots
/// that loaded while the archive was intact (a damaged archive does not load, so a re-load
/// would wait on a batch that never starts), on a click and in the batch alike.
func legacyAttachmentReverifies() throws {
    let root = Source.scratch("ws-old-reverify-")
    let name = SHA256Hex.hash(data: png) + ".png"
    let deviceFolder = LibraryLayout.deviceFolderName(id: "old", name: "")
    let folder = root.appendingPathComponent(deviceFolder).appendingPathComponent("WorkBuddy")
        .appendingPathComponent(LibraryLayout.sessionFolderName(sequence: 1, sessionID: "x"))
    let version = folder.appendingPathComponent("versions/00000001")
    try manager.createDirectory(at: version.appendingPathComponent("attachments"), withIntermediateDirectories: true)
    try manager.createDirectory(at: version.appendingPathComponent("events"), withIntermediateDirectories: true)
    let sessionJSON = """
    {"id":"x","source":"WorkBuddy","originSessionID":"x","title":"t","order":["m1"],"markers":{},"messages":[{"id":"m1","role":"user","sentAt":null,"text":"hi","attachments":[{"id":"a","name":"old.png","kind":"image","availability":"archived","needsConfirmation":false,"archivedRelativePath":"\(name)"}]}],"toolCalls":[],"fileChanges":[],"issues":[],"redactionCount":0,"completeness":"complete","isOriginDeleted":false}
    """
    try Data(sessionJSON.utf8).write(to: version.appendingPathComponent("events/session.json"))
    try Data("# t".utf8).write(to: version.appendingPathComponent("conversation.md"))
    try Data("# t".utf8).write(to: version.appendingPathComponent("HANDOFF.md"))
    try png.write(to: version.appendingPathComponent("attachments/" + name))
    func hashes() throws -> [String: String] {
        var hashes: [String: String] = [:]
        for file in ["conversation.md", "HANDOFF.md", "events/session.json", "attachments/" + name] {
            hashes[file] = SHA256Hex.hash(data: try Data(contentsOf: version.appendingPathComponent(file)))
        }
        return hashes
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .millisecondsSince1970
    func writeManifest(_ files: [String: String], version number: Int = 1) throws {
        let manifest = try json(Manifest(sessionID: "x", originSessionID: "x", deviceID: "old", source: .workbuddy, title: "t", preview: "",
                                         project: nil, model: nil, lastMessageAt: nil, version: number, messageCount: 1, files: files))
        try manifest.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifest), title: "t")).write(to: folder.appendingPathComponent("current.json"))
    }
    try writeManifest(try hashes())
    try manager.createDirectory(at: root.appendingPathComponent("devices"), withIntermediateDirectories: true)
    try json(DeviceRecord(id: "old", name: "Old", firstSeenAt: Date(), lastWriteAt: Date(), appVersion: "1.2"))
        .write(to: root.appendingPathComponent("devices/old.json"))
    defer { try? manager.removeItem(at: root) }
    let reader = ArchiveReader(layout: LibraryLayout(root: root))
    // Three ways a session is loaded: in full, transcript-first, and from the real cache.
    let full = try reader.load(sessionFolder: folder)
    let transcript = try reader.loadTranscriptFirst(sessionFolder: folder)
    let local = Source.scratch("legacy-reverify-cache-")
    defer { try? manager.removeItem(at: local) }
    let cache = try LibraryCache(directory: local)
    let index = try SearchIndex(url: local.appendingPathComponent("idx.sqlite"))
    try cache.refresh(reader: reader, index: index) { _ in }
    let cached = try cache.load(try cache.snapshot()[0])
    let verifier = SessionFileVerifier(queue: DispatchQueue(label: "legacy-reverify"))
    for (label, value) in [("full", full), ("transcript", transcript), ("cache", cached)] {
        precondition(value.session.id == "x" && value.verifiableFiles == ["attachments/" + name], "\(label): the old archive is loaded with its one attachment")
        // Only a full load hashes the attachment while loading; transcript-first and the cache
        // leave it to the click and the batch, as for any session.
        check("旧附件(\(label))：初始链接状态与加载方式一致", (value.attachmentURL(value.session.messages[0].attachments[0]) != nil) == (label == "full"),
              "\(String(describing: value.fileVerification(name)))")
        check("旧附件(\(label))：点击复核通过", value.reverifyFile(name) == .verified, "\(value.reverifyFile(name))")
        let latch = Latch()
        var batchState = FileVerificationState.unverified
        var batchURL: URL?
        var outcome: FileVerificationOutcome?
        verifier.verify(value, generation: 1) { snapshot, generation, terminal in
            guard generation == 1 else { return }
            if let terminal {
                batchState = snapshot.fileVerification(name)
                batchURL = snapshot.fileURL(name)
                outcome = terminal
                latch.fire()
            }
        }
        check("旧附件(\(label))：批量复核通过并提供链接", latch.wait(timeout: 20) && outcome == .completed && batchState == .verified && batchURL != nil,
              "outcome=\(String(describing: outcome)) state=\(batchState) url=\(String(describing: batchURL))")
    }
    // The actual preview location the app opens for it is the same file the link names.
    let shown = full.attachmentURL(full.session.messages[0].attachments[0])!
    check("旧附件：预览位置就是归档里的那份文件", shown == version.appendingPathComponent("attachments/" + name) && (try? Data(contentsOf: shown)) == png, "\(shown.path)")
    // Refusals that share this path are kept.
    func refused(_ label: String, _ body: () throws -> Void) throws {
        let original = try archiveBytes(folder)
        try body()
        // The refusal is asked of the snapshots that loaded while the archive was intact, the
        // three ways a session is loaded, and not of a fresh load: a damaged archive does
        // not load at all, so a re-load would show nothing of the click and the batch, and
        // waiting on a batch that was never started would be an empty wait. A click and a
        // batch on an intact snapshot read the disk as it is now and must both refuse.
        var generation = 1
        for (loaded, snapshot) in [("full", full), ("transcript", transcript), ("cache", cached)] {
            let click = snapshot.reverifyFile(name)
            check("旧附件仍拒绝(\(label)/\(loaded))：原快照点击失败", click == .failed, "click=\(click)")
            generation += 1
            let current = generation
            var batchState = FileVerificationState.unverified
            var batchURL: URL?
            var outcome: FileVerificationOutcome?
            let latch = Latch()
            verifier.verify(snapshot, generation: current) { published, gen, terminal in
                guard gen == current else { return }
                if let terminal { batchState = published.fileVerification(name); batchURL = published.fileURL(name); outcome = terminal; latch.fire() }
            }
            let waited = latch.wait(timeout: 20)
            check("旧附件仍拒绝(\(label)/\(loaded))：原快照批量复核完成且失败、不给链接", waited && outcome == .completed && batchState == .failed && batchURL == nil,
                  "waited=\(waited) outcome=\(String(describing: outcome)) state=\(batchState) url=\(String(describing: batchURL))")
        }
        // The archive as it is now does not load either: a fresh load offers nothing.
        let reloaded = try? reader.load(sessionFolder: folder)
        check("旧附件仍拒绝(\(label))：重新加载也不给链接", reloaded == nil || reloaded?.fileURL(name) == nil, "loaded=\(reloaded != nil) url=\(String(describing: reloaded?.fileURL(name)))")
        // Put the archive back byte for byte for the next case. A symlink is taken away
        // first, so the restore writes a regular file in its place and not through it.
        for (path, data) in original {
            let url = folder.appendingPathComponent(path)
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { try manager.removeItem(at: url) }
            try data.write(to: url)
        }
    }
    // The manifest says version 2 while it sits in versions/00000001 and the pointer's digest
    // names it: the version does not line up, so the snapshot is not this manifest's caller.
    try refused("清单版本号被改") {
        try writeManifest(try hashes(), version: 2)
    }
    try refused("附件从清单移除") {
        var files = try hashes()
        files.removeValue(forKey: "attachments/" + name)
        try writeManifest(files)
    }
    try refused("附件字节被篡改") {
        try Data("tampered".utf8).write(to: version.appendingPathComponent("attachments/" + name))
    }
    try refused("附件换成符号链接") {
        let elsewhere = Source.scratch("legacy-reverify-target-")
        defer { try? manager.removeItem(at: elsewhere) }
        try png.write(to: elsewhere.appendingPathComponent(name))
        try manager.removeItem(at: version.appendingPathComponent("attachments/" + name))
        try manager.createSymbolicLink(at: version.appendingPathComponent("attachments/" + name), withDestinationURL: elsewhere.appendingPathComponent(name))
    }
    try refused("会话被整体替换") {
        let other = sessionJSON.replacingOccurrences(of: "\"id\":\"x\",\"source\":\"WorkBuddy\",\"originSessionID\":\"x\"", with: "\"id\":\"y\",\"source\":\"WorkBuddy\",\"originSessionID\":\"y\"")
        try Data(other.utf8).write(to: version.appendingPathComponent("events/session.json"))
        try writeManifest(try hashes())
    }
    check("旧附件：拒绝用例之后归档恢复原字节并可再次复核", (try? reader.load(sessionFolder: folder))?.reverifyFile(name) == .verified, "")
}

/// Fifth review, blocking item 3. A kept-for-good archive whose source is unreadable this
/// time is not a "try again next time" case. Three archives are built by the real importer:
/// a modern one, a redacted modern one and one renamed to the older naming. The source is
/// moved away while the run is importing, so the run reports it unreadable, and the
/// standalone pass runs after. Nothing is deleted in any case. The modern session is merely
/// unreadable this time and is deferred, as before. The redacted and the old-named archive
/// would be kept for good even were the source to come back and read completely, so both
/// entries count them as kept for good and say so, and never promise a later cleanup.
func keptForGoodIsNotPromisedToALaterPass() throws {
    let redacted = "derive-sk-" + String(repeating: "Z", count: 42)
    for (mode, id, legacy) in [("modern", "test-mixed", false), ("masked", redacted, false), ("legacy", "test-mixed", true)] {
        let lib = try CleanupLibrary.make()
        defer { remove(lib.base) }
        try lib.add(id, "stored.txt")
        precondition(lib.base.run(settings(false, true)).importedThisRun == 1, "\(mode): archived once")
        let state = lib.base.state
        let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:" + id)
        var progress = state.loadProgress()
        var entry = progress[key]!
        var folder = lib.folder(id)
        if legacy {
            entry.folderName = LibraryLayout.sessionFolderName(sequence: 1, sessionID: "workbuddy:" + id)
            let dest = folder.deletingLastPathComponent().appendingPathComponent(entry.folderName)
            try manager.moveItem(at: folder, to: dest)
            folder = dest
            progress[key] = entry
            state.saveProgress(progress)
        }
        let before = archiveBytes(folder)
        let url = lib.source(id)
        let choice = clearChoice()
        try state.savePreferences(LibraryPreferences(settings: choice, deviceNameOverride: nil))
        let first = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                      settings: choice, state: state, onProgress: { progress in
            if progress.phase == .importing && progress.completedSessions == 0 { try? manager.removeItem(at: url) }
        }).run(now: dates.now)
        let second = ImportCoordinator(libraryRoot: lib.base.library, home: lib.base.home, device: DeviceIdentity(id: "artifact", name: "Artifact"),
                                       settings: choice, state: state, onProgress: { _ in }).maintainOnly(now: dates.now)
        for (label, pass) in [("run", first), ("standalone", second)] {
            let name = "\(mode)/\(label)"
            // Nothing is deleted, whatever the folder is.
            check("\(name)：不删除、不过期、不写成功账本、原字节不变", pass.removedCopies == 0 && pass.expiredCount == 0 && lib.ledger().isEmpty && archiveBytes(folder) == before,
                  "removed=\(pass.removedCopies) expired=\(pass.expiredCount) ledger=\(lib.ledger().count) same=\(archiveBytes(folder) == before)")
            if legacy || mode == "masked" {
                let why = legacy ? "旧版命名" : "来源编号已脱敏"
                check("\(name)：计入长期保留而非暂缓", pass.keptForGood == 1 && pass.deferredCleanup == 0 && pass.failedSessions.contains { $0.contains(why) },
                      "kept=\(pass.keptForGood) deferred=\(pass.deferredCleanup) failed=\(pass.failedSessions)")
                check("\(name)：提示长期保留，不承诺下次清理", pass.cleanupNotes.contains { $0.hasPrefix("1 个会话无法核实归档归属，已长期保留") } && !pass.cleanupNotes.contains { $0.contains("下次归档时再处理") },
                      "notes=\(pass.cleanupNotes)")
                // The source's own failure, when a run met it, is reported apart.
                if label == "run" {
                    check("\(name)：来源读取失败单列", first.failedSessions.contains { $0.contains("来源文件不可用") }, "failed=\(first.failedSessions)")
                }
            } else {
                check("\(name)：普通现代归档继续暂缓", pass.keptForGood == 0 && pass.deferredCleanup == 1, "kept=\(pass.keptForGood) deferred=\(pass.deferredCleanup)")
            }
        }
    }
}

// R13 ownership checks. Use the source parser for current ids. Learn historical
// ids by (slot, bytes) and require the same id on every subsequent return.
func attachmentOwnership() throws {
    let bytes = [png, png + Data([22]), png + Data([23])]
    let names = ["old.png", "other.png"]
    let paths = bytes.map { SHA256Hex.hash(data: $0) + ".png" }
    let key = SHA256Hex.hash(string: "artifact|workbuddy|workbuddy:x")
    let stamp = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
    func seed(_ f: Fixture, _ initial: [Int], orphans: [String]? = nil) throws {
        let origin = "workbuddy:x"
        let legacy = LibraryLayout.sessionFolderName(sequence: 1, sessionID: origin)
        let device = LibraryLayout.deviceFolderName(id: "artifact", name: "")
        let folder = f.library.appendingPathComponent("\(device)/WorkBuddy/\(legacy)")
        let version = folder.appendingPathComponent("versions/00000001")
        for dir in ["attachments", "events"] {
            try manager.createDirectory(at: version.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        var hashes = [String: String]()
        func store(_ data: Data, _ file: String) throws {
            try data.write(to: version.appendingPathComponent(file))
            hashes[file] = SHA256Hex.hash(data: data)
        }
        var refs = [AttachmentRef]()
        for (i, value) in initial.enumerated() {
            try store(bytes[value], "attachments/" + paths[value])
            refs.append(AttachmentRef(id: orphans?[i] ?? (i == 0 ? "a" : "b"),
                                      name: orphans == nil ? names[i] : "old.png", kind: "image",
                                      archivedRelativePath: paths[value], availability: .archived))
        }
        let encoded = String(decoding: try json(refs), as: UTF8.self)
        let body = """
        {"id":"x","source":"WorkBuddy","originSessionID":"workbuddy:x","title":"t","order":["m1"],"markers":{},"messages":[{"id":"m1","role":"user","sentAt":\(stamp),"text":"historyAlpha","attachments":\(encoded)}],"toolCalls":[],"fileChanges":[],"issues":[],"redactionCount":0,"completeness":"complete","isOriginDeleted":false}
        """
        try store(Data(body.utf8), "events/session.json")
        for file in ["conversation.md", "HANDOFF.md"] { try store(Data("# historyAlpha".utf8), file) }
        let manifest = try json(Manifest(sessionID: "x", originSessionID: origin, deviceID: "artifact", source: .workbuddy,
                                         title: "t", preview: "", project: nil, model: nil, lastMessageAt: dates.yesterday,
                                         version: 1, messageCount: 1, files: hashes))
        try manifest.write(to: version.appendingPathComponent("manifest.json"))
        try json(Pointer(version: 1, digest: SHA256Hex.hash(data: manifest), title: "t")).write(to: folder.appendingPathComponent("current.json"))
        try manager.createDirectory(at: f.library.appendingPathComponent("devices"), withIntermediateDirectories: true)
        let record = DeviceRecord(id: "artifact", name: "Artifact", firstSeenAt: dates.yesterday, lastWriteAt: dates.yesterday, appVersion: "1.2")
        try json(record).write(to: f.library.appendingPathComponent("devices/artifact.json"))
        f.state.saveProgress([key: SessionProgress(sessionID: key, source: .workbuddy, folderName: legacy, version: 1,
                                                   fingerprint: "", skippedUnknownTimeCount: 0, skippedOld: 0,
                                                   retry: false, sourceStamp: nil, publishedStamp: nil)])
        let loaded = try f.reader.load(sessionFolder: folder)
        precondition(loaded.session.messages.first?.attachments == refs)
    }
    let cases: [(String, [Int], [[Int]])] = [
        ("13.1 switchOwner", [0,2], [[-1,2],[1,2],[1,0],[1,0],[0,0],[0,0]]),
        ("13.2 switchLate", [0,2], [[-1,2],[-1,0],[-1,0],[1,0],[1,0]]),
        ("13.3 doubleOld", [0,0], [[-1,-1],[1,2],[1,2],[0,0],[0,0],[1,2],[1,2]]),
        ("13.4 newSecond", [], [[0,-1],[1,-1],[1,0],[1,0],[0,0],[0,0]])
    ]
    for (label, initial, steps) in cases {
        let f = try Source.workbuddy([])
        defer { remove(f) }
        if !initial.isEmpty { try seed(f, initial) }
        let dir = f.home.appendingPathComponent(".workbuddy/blobs")
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = f.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")
        let parts = names.enumerated().map { i, name in
            ["type": "image_blob_ref", "blob_id": String(i+1), "blob_path": dir.appendingPathComponent(name).path,
             "mime": "image/png", "original_filename": name]
        } + [["type": "input_text", "text": "historyAlpha"]]
        let line = try Source.json(["type": "message", "role": "user", "id": "m1", "timestamp": stamp, "content": parts])
        // No missing first observation can attest a current path. In these
        // four inputs first-step offers either match exactly or are absent.
        var current = [-1,-1]
        var seen = [Set<Int>(), Set<Int>()]
        let separate = initial.indices.filter { steps[0][$0] < 0 }
        var history = [String: String]()
        var prior = [Data]()
        var version = 0
        for (step, pair) in steps.enumerated() {
            for (i, value) in pair.enumerated() {
                let url = dir.appendingPathComponent(names[i])
                if value >= 0 {
                    try bytes[value].write(to: url)
                    current[i] = value
                    seen[i].insert(value)
                } else if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
            }
            try (line + Data(repeating: 10, count: step)).write(to: src)
            let snapshot = ImporterKit.scanSources(home: f.home).first { $0.sessionID == "workbuddy:x" }!
            let parsed = try ImporterKit.readSession(snapshot, contextText: TranscriptVisibility.userText)
            guard case .message(let msg) = parsed.events.first else { throw CocoaError(.fileReadCorruptFile) }
            let messageID = SHA256Hex.hash(string: parsed.events[0].id)
            let ids = msg.attachments.map { SHA256Hex.hash(string: messageID + $0.id) }
            let result = f.run(settings())
            let tag = "\(label) step \(step)"
            guard let loaded = f.loaded() else { check(tag, false, "unreadable"); continue }
            let refs = loaded.session.messages.flatMap(\.attachments)
            let files = try ["conversation.md", "HANDOFF.md"].map { try Data(contentsOf: loaded.directory.appendingPathComponent($0)) }
            let md = String(decoding: files[0], as: UTF8.self)
            let stable = step > 0 && steps[step-1] == pair
            let links = separate.count + seen.reduce(0) { $0 + $1.count }
            check(tag + " 引用与版本", result.failedSessions.isEmpty && f.state.loadProgress()[key]?.retry == false
                  && loaded.session.messages.map(\.id) == [messageID] && Set(refs.map(\.id)).count == refs.count
                  && refs.count == links + current.filter { $0 < 0 }.count && md.components(separatedBy: "attachments/").count == links + 1
                  && (!stable || (files == prior && version == loaded.version)))
            for i in names.indices {
                let name = names[i]
                let path = current[i] < 0 ? nil : paths[current[i]]
                check(tag + " 现行 \(i)", refs.count > i && ids.count > i && refs[i].id == ids[i]
                      && refs[i].name == name && refs[i].archivedRelativePath == path
                      && (path != nil || refs[i].availability != .archived))
                let oldID = i == 0 ? "a" : "b"
                let lone = separate.contains(i)
                if lone {
                    let file = paths[initial[i]]
                    let old = refs.filter { $0.id == oldID }
                    let marker = "单列旧副本 · 附件  [\(name)](attachments/\(file))"
                    check(tag + " 独立旧图 \(i)", old.count == 1 && old[0].name == name && old[0].archivedRelativePath == file
                          && loaded.fileURL(file).flatMap { try? Data(contentsOf: $0) } == bytes[initial[i]]
                          && md.components(separatedBy: marker).count == 2)
                }
                for value in seen[i].sorted() {
                    let file = paths[value]
                    let matches = refs.filter { $0.id != oldID && $0.name == name && $0.archivedRelativePath == file }
                    let actual = loaded.fileURL(file).flatMap { try? Data(contentsOf: $0) }
                    let link = "[\(name)](attachments/\(file))"
                    var identity = matches.first?.id == ids[i]
                    if value != current[i], let id = matches.first?.id {
                        identity = !ids.contains(id) && ImporterAdapter.isDerivedID(id) && (history[link] ?? id) == id
                        history[link] = id
                    }
                    let extra = lone && initial[i] == value ? 1 : 0
                    check(tag + " 位置 \(i) 内容 \(value)", matches.count == 1 && identity && actual == bytes[value]
                          && md.components(separatedBy: link).count == 2 + extra, "ids=\(matches.map(\.id))")
                }
            }
            prior = files
            version = loaded.version
        }
    }
    // An ambiguous legacy link is independent of every slot, even when a
    // slot later acquires its name and/or data. Learn history IDs on first
    // observation, without assuming how the adapter encodes them.
    let adoption: [(String, [String], [Int], [[Int]])] = [
        ("14.1 reuseLive", ["a"], [0], [[1],[1,0],[1,0],[1,0],[1,2],[0,2],[0,2]]),
        ("14.2 reuseMissing", ["a"], [0], [[1],[1,-1],[1,-1],[1,2],[0,2],[0,2]]),
        ("14.3 reversed", ["b","a"], [2,0], [[0,2],[0,2],[-1,2],[1,2],[0,2],[0,2]]),
        ("14.4 tail", ["a","a-old"], [0,2], [[0,-1],[0,-1],[0,1],[0,1]])
    ]
    for (label, legacyIDs, initial, steps) in adoption {
        let f = try Source.workbuddy([])
        defer { remove(f) }
        try seed(f, initial, orphans: legacyIDs)
        let dir = f.home.appendingPathComponent(".workbuddy/blobs")
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = f.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")
        var current = [-1,-1], seen = [Set<Int>(), Set<Int>()]
        var established = [Int: String](), history = [String: String]()
        var prior = [Data](), previousLabels = [String](), version = 0
        for (step, values) in steps.enumerated() {
            var labels = Array(repeating: "old.png", count: values.count)
            if legacyIDs.count == 1 { labels[0] = "renamed.png" }
            if label.hasSuffix("reuseLive") && step == 1 { labels[1] = "other.png" }
            var parts = [[String: String]]()
            for (i, value) in values.enumerated() {
                let url = dir.appendingPathComponent(names[i])
                if value >= 0 {
                    try bytes[value].write(to: url)
                    current[i] = value
                    seen[i].insert(value)
                } else if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
                parts.append(["type": "image_blob_ref", "blob_id": String(i+1), "blob_path": url.path,
                              "mime": "image/png", "original_filename": labels[i]])
            }
            parts.append(["type": "input_text", "text": "historyAlpha"])
            let line = try Source.json(["type": "message", "role": "user", "id": "m1", "timestamp": stamp, "content": parts])
            try (line + Data(repeating: 10, count: step)).write(to: src)
            let snapshot = ImporterKit.scanSources(home: f.home).first { $0.sessionID == "workbuddy:x" }!
            let parsed = try ImporterKit.readSession(snapshot, contextText: TranscriptVisibility.userText)
            guard case .message(let msg) = parsed.events.first else { throw CocoaError(.fileReadCorruptFile) }
            let messageID = SHA256Hex.hash(string: parsed.events[0].id)
            let ids = msg.attachments.map { SHA256Hex.hash(string: messageID + $0.id) }
            let result = f.run(settings())
            let tag = "\(label) step \(step)"
            guard let loaded = f.loaded() else { check(tag, false, "unreadable"); continue }
            let refs = loaded.session.messages.flatMap(\.attachments)
            let files = try ["conversation.md", "HANDOFF.md"].map { try Data(contentsOf: loaded.directory.appendingPathComponent($0)) }
            let md = String(decoding: files[0], as: UTF8.self)
            let stable = step > 0 && steps[step-1] == values && labels == previousLabels
            let count = initial.count + seen.reduce(0) { $0 + $1.count }
            check(tag + " 引用与版本", result.failedSessions.isEmpty && f.state.loadProgress()[key]?.retry == false
                  && loaded.session.messages.map(\.id) == [messageID] && Set(refs.map(\.id)).count == refs.count
                  && refs.count == count + values.indices.filter { current[$0] < 0 }.count
                  && md.components(separatedBy: "attachments/").count == count + 1
                  && (!stable || (prior == files && version == loaded.version)))
            var links = [String: Int]()
            func expect(_ name: String, _ value: Int) -> Bool {
                let path = paths[value]
                links["[\(name)](attachments/\(path))", default: 0] += 1
                return loaded.fileURL(path).flatMap { try? Data(contentsOf: $0) } == bytes[value]
            }
            for (i, id) in legacyIDs.enumerated() {
                let matches = refs.filter { $0.id == id }
                let valid = expect("old.png", initial[i])
                check(tag + " 孤儿 \(id)", valid && matches.count == 1 && matches[0].name == "old.png"
                      && matches[0].archivedRelativePath == paths[initial[i]])
            }
            let extra = refs.dropFirst(values.count).filter { !legacyIDs.contains($0.id) }
            for i in values.indices {
                let value = current[i]
                let valid = value < 0 || expect(labels[i], value)
                check(tag + " 现行 \(i)", valid && refs.count > i && ids.count > i && refs[i].id == ids[i]
                      && (established[i] ?? ids[i]) == ids[i] && refs[i].name == labels[i]
                      && refs[i].archivedRelativePath == (value < 0 ? nil : paths[value])
                      && (value >= 0 || refs[i].availability != .archived))
                if ids.count > i { established[i] = ids[i] }
                for old in seen[i].sorted() where old != value {
                    let slot = "\(i)/\(paths[old])"
                    let valid = expect(labels[i], old)
                    let found = extra.filter { $0.name == labels[i] && $0.archivedRelativePath == paths[old] }
                    let id = found.first?.id ?? ""
                    check(tag + " 历史 \(slot)", valid && found.count == 1 && id.count == 64 && !ids.contains(id)
                          && (history[slot] ?? id) == id && !history.contains { $0.key != slot && $0.value == id })
                    history[slot] = id
                }
            }
            for (link, n) in links.sorted(by: { $0.key < $1.key }) {
                check(tag + " 链接 \(link)", md.components(separatedBy: link).count == n + 1)
            }
            previousLabels = labels
            prior = files
            version = loaded.version
        }
    }
    // Explicit postconditions for the four first-adoption regressions. None
    // of these sources changes the bytes of an already filled position.
    let firstScans: [(String, [Int], [String], [[Int]], [String: Int])] = [
        ("15.1 firstMissing", [0], ["renamed.png","old.png"], [[0,-1],[0,-1],[0,2],[0,2]], [:]),
        ("15.2 tailUnique", [0,2], names, [[0,-1],[0,-1],[0,1],[0,1]], ["b":2]),
        ("15.3 swapUnique", [0,2], [names[1],names[0]], [[0,2],[0,2],[0,-1],[0,2]], [:]),
        ("15.4 thirdUnique", [0], ["other.png","other.png","old.png"], [[0,2,-1],[0,2,-1],[0,2,1]], ["a":0])
    ]
    for (label, initial, labels, steps, standalone) in firstScans {
        let f = try Source.workbuddy([])
        defer { remove(f) }
        try seed(f, initial)
        let dir = f.home.appendingPathComponent(".workbuddy/blobs")
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = f.home.appendingPathComponent(".workbuddy/projects/demo/x.jsonl")
        var current = Array(repeating: -1, count: labels.count)
        var established = [String](), prior = [Data](), version = 0
        for (step, values) in steps.enumerated() {
            var parts = [[String: String]]()
            for (i, value) in values.enumerated() {
                let url = dir.appendingPathComponent("blob-\(i).png")
                if value >= 0 {
                    try bytes[value].write(to: url)
                    current[i] = value
                } else if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
                parts.append(["type":"image_blob_ref", "blob_id":String(i+1), "blob_path":url.path,
                              "mime":"image/png", "original_filename":labels[i]])
            }
            parts.append(["type":"input_text","text":"historyAlpha"])
            let line = try Source.json(["type":"message","role":"user","id":"m1","timestamp":stamp,"content":parts])
            try (line + Data(repeating: 10, count: step)).write(to: src)
            let snapshot = ImporterKit.scanSources(home: f.home).first { $0.sessionID == "workbuddy:x" }!
            let parsed = try ImporterKit.readSession(snapshot, contextText: TranscriptVisibility.userText)
            guard case .message(let msg) = parsed.events.first else { throw CocoaError(.fileReadCorruptFile) }
            let mid = SHA256Hex.hash(string: parsed.events[0].id)
            let ids = msg.attachments.map { SHA256Hex.hash(string: mid + $0.id) }
            if step == 0 { established = ids }
            let run = f.run(settings())
            let tag = "\(label) step \(step)"
            guard let l = f.loaded() else { check(tag, false, "unreadable"); continue }
            let refs = l.session.messages.flatMap(\.attachments)
            let files = try ["conversation.md","HANDOFF.md"].map { try Data(contentsOf: l.directory.appendingPathComponent($0)) }
            let md = String(decoding: files[0], as: UTF8.self)
            let stable = step > 0 && steps[step-1] == values
            check(tag + " 现行编号与无虚假历史", run.failedSessions.isEmpty && f.state.loadProgress()[key]?.retry == false
                  && l.session.messages.map(\.id) == [mid] && ids == established && ids.count == labels.count
                  && refs.prefix(ids.count).map(\.id) == ids && Set(refs.map(\.id)).count == refs.count
                  && Set(refs.dropFirst(ids.count).map(\.id)) == Set(standalone.keys)
                  && (!stable || (files == prior && l.version == version)))
            var links = [String: Int]()
            func verify(_ ref: AttachmentRef, _ name: String, _ value: Int) -> Bool {
                guard ref.name == name else { return false }
                if value < 0 { return ref.archivedRelativePath == nil && ref.availability != .archived }
                let path = paths[value]
                links["[\(name)](attachments/\(path))", default: 0] += 1
                return ref.archivedRelativePath == path && ref.availability == .archived
                    && l.fileURL(path).flatMap { try? Data(contentsOf: $0) } == bytes[value]
            }
            for i in labels.indices {
                check(tag + " 位置 \(i) 摘要 \(current[i])", refs.count > i && ids.count > i && refs[i].id == ids[i]
                      && verify(refs[i], labels[i], current[i]))
            }
            for (id, value) in standalone {
                check(tag + " 单列 \(id)", refs.first { $0.id == id }.map { verify($0, names[id == "a" ? 0 : 1], value) } == true)
            }
            check(tag + " 逐链计数", md.components(separatedBy: "attachments/").count == 1 + current.filter { $0 >= 0 }.count + standalone.count
                  && links.allSatisfy { md.components(separatedBy: $0.key).count == $0.value + 1 })
            prior = files
            version = l.version
        }
    }

}

let suite: [(String, () throws -> Void)] = [
    ("13 附件归属", attachmentOwnership),
    ("安全边界", retentionGuards),
    ("跨设备保留", rollingCrossDevice),
    ("滚动保留", rollingRetention),
    ("清理不受未读来源阻塞", cleanupNotHeldByUnreadSources),
    ("清理跳过受损且有版本的会话", cleanupSkipsDamagedWithVersion),
    ("清理只跳过受阻键", cleanupBlockedKeysPrecisely),
    // candidate-only: begin
    ("清理提示与实际一致", cleanupNotesMatchWhatHappened),
    ("受阻键有归档版本时保留", cleanupBlockedKeysWithVersions),
    ("缺进度且来源不可读时保留副本", cleanupKeepsCopyWhenProgressIsMissing),
    ("受阻状态延续到独立维护", cleanupKeepsBlockedAcrossStandalonePass),
    ("按类型跳过且有版本时保留副本", cleanupKeepsByTypeSkipWithVersion),
    ("维护中断保存已提交的进度与账本", cleanupInterruptedSavesCommittedWork),
    ("进度与归档不一致时保留副本", cleanupKeepsWhenCursorDoesNotMatch),
    ("扫描级类型跳过仍登记受阻", cleanupKeepsScanLevelTypeSkips),
    ("进度键不属于归档目录时保留", cleanupKeepsWhenCursorKeyIsNotTheFolders),
    ("归档归属不确定时保留", cleanupKeepsMisfiledAndEditedOrigin),
    ("现代目录改名旧形状时保留", cleanupKeepsModernArchiveRenamedToLegacyShape),
    ("归属从归档派生", cleanupDerivesOwnershipFromTheArchive),
    ("脱敏来源编号的归档可读且暂停删除", redactedOriginArchiveStillReads),
    ("跨会话续写脱敏归档时拒绝", crossSessionWriteIntoRedactedArchiveIsRefused),
    ("跨会话续写到已有进度的会话时拒绝", crossSessionWriteOntoCursorIsRefused),
    ("跨会话续写到旧命名目录时拒绝", crossSessionWriteOntoLegacyNamedFolderIsRefused),
    ("短 ID 旧会话升级保留历史正文与附件", shortIDMigrationCarriesHistory),
    ("不同记录不被跨编号合并", distinctRecordsAreNotMerged),
    ("整批稳定编号先留位再跨编号匹配", stableIDsReservedAcrossABatch),
    ("旧附件不全时不另建目录", incompletePriorFilingIsNotDuplicated),
    ("多处记录解除后清掉派生名下的受阻记录", ambiguousPlaceholderIsClearedOnRecovery),
    ("旧附件点击与批量复核", legacyAttachmentReverifies),
    ("长期保留叠加来源不可读时不承诺下次清理", keptForGoodIsNotPromisedToALaterPass),
    ("旧命名重扫后仍保留", cleanupStaysPausedAfterLegacyNamedArchiveIsRearchived),
    ("受阻记录无法持久化时保留", cleanupKeepsWhenBlockedSetCannotBeStored),
    ("账本无法写入时如实报告", cleanupReportsWhenLedgerCannotBeWritten),
    ("旧库重扫补齐压缩内容", compactionRuleUpgrade),
    // candidate-only: end
    ("新库滚动附件", rollingFreshAttachments),
    ("先关闭再改写", { try disabledHistory(preScan: true) }),
    ("完成与取消互斥", reviewCancel),
    ("改写后关闭", { try disabledHistory(preScan: false) }),
    ("消失事件与无副本", retainedOnly),
    ("路径失效和副本篡改", retiredPaths),
    ("附件阅读信息与校验", archivedAttachmentBytes),
    ("旧设置迁移", legacySettingsDecodeAsOff),
    ("开关矩阵", optInMatrix),
    ("安全边界", securityBoundaries),
    ("同名不同内容", sameNameDifferentContent),
    ("中文空格路径", chineseSpacePath),
    ("重扫稳定与原文件消失", rescanIsStable),
    ("FileChange 类型", fileChangeKinds),
    ("Codex 来源", codexSource),
    ("点击不执行", clickDoesNotExecute),
    ("跨设备", crossDevice),
    ("逐出与拒绝四态", evictionVersusRefusal),
    ("切库", switchLibrary),
    ("文档写路径", documentsMentionPaths),
    ("旧档案兼容", oldArchivesStillLoad),
    ("云同步覆盖", cloudCheckCoversSyncedFiles),
    ("add 后 update 与源文件消失", addThenUpdateChanges),
    ("同一记录内 create 后 delete/move", sameRecordCreateThenRemove),
    ("同路径变危险后不复用", pathBecomesUnsafeAfterArchive),
    ("取消再勾选与四种最终态", uncheckThenRecheck),
    ("常见产物类型", commonProductTypes),
    ("正文先可用与后台校验", transcriptFirstLoadsFast),
    ("后台校验增量发布", backgroundVerificationPublishes),
    ("篡改后点击复核拒绝", tamperAfterVerificationIsRefused),
    ("校验失败不改写资料库", failureNeverChangesTheArchive),
    ("取消必收尾", cancelAlwaysClosesTheRequest),
    ("代次保护", staleGenerationIsDropped),
    ("取消后新请求不交错", cancelThenNewVerifyNeverInterleaves),
    ("单独取消仍回调 cancelled", cancelAloneStillDeliversCancelled),
    ("被替代请求的排队进度被丢弃", queuedProgressOfReplacedRequestIsDropped),
    ("缓存路径版本变更", cachePathVersionMismatchIsFailed),
    ("50MB 四时间点", largeFileVerificationPoints),
]

for (name, test) in suite {
    print("\n== \(name) ==")
    do { try test() } catch { failed += 1; print("FAIL", name, "threw", error, (error as NSError).domain, (error as NSError).code, (error as NSError).userInfo["NSFilePathErrorString"] ?? "") }
}
for url in Source.registered { try? manager.removeItem(at: url) }
print("\npassed=\(passed) failed=\(failed)")
exit(failed == 0 ? 0 : 1)
