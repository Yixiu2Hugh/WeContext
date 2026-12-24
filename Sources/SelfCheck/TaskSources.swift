import Foundation
import SyncCore
import ImporterKit

func checkTaskSources(_ root: URL) throws {
    let home = root.appendingPathComponent("tasks")
    let library = root.appendingPathComponent("taskLibrary")
    let reader = ArchiveReader(layout: LibraryLayout(root: library))
    let device = DeviceIdentity(id: "fixture140", name: "Fixture")
    let sync = ImportCoordinator(libraryRoot: library, home: home, device: device, settings: LocalSettings(historyRange: .week), state: LocalStateStore(directory: home.appendingPathComponent("state")), onProgress: { _ in })
    let now = ISO8601DateFormatter().date(from: "2026-12-19T14:00:00Z")!
    let dirs = ImporterKit.doubaoRoots(home: home).map { $0.appendingPathComponent("same/agents/m_same/system") }
    func fixture(_ dir: URL, _ answer: String) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "## [2026-12-19T13:48:14.011794201Z] 需求\nfixturequestion\n".write(to: dir.appendingPathComponent("assignment.md"), atomically: true, encoding: .utf8)
        try ("{\"role\":\"assistant\",\"content\":\"" + answer + "\"}\n").write(to: dir.appendingPathComponent("trajectory.jsonl"), atomically: true, encoding: .utf8)
    }
    for dir in dirs { try fixture(dir, "fixtureanswer") }
    try check("双来源预览", sync.preview(now: now).candidateSessions == 2)
    try check("双来源首次归档", sync.run(now: now).importedThisRun == 2)
    try check("双来源增量跳过", sync.run(now: now).skippedUnchanged == 2)
    try fixture(dirs[0], "changedanswer")
    try check("同一任务替换", sync.run(now: now).updatedThisRun == 1)
    let rows = reader.summaries()
    try check("同名任务隔离", Set(rows.map(\.agent)) == [.doubao, .doubaoWork] && rows.count == 2)
    let index = try SearchIndex(url: home.appendingPathComponent("test.sqlite"))
    for row in rows {
        let session = try reader.load(sessionFolder: row.folder).session
        let answer = row.agent == .doubao ? "changedanswer" : "fixtureanswer"
        try check("正文和顺序", session.messages.map(\.text) == ["fixturequestion",answer])
        try index.replace(session: session, deviceID: device.id, folderPath: row.folder.path)
        try check("按设备和来源搜索", try !index.search(SearchQuery(text: answer, deviceID: device.id, agent: row.agent)).isEmpty)
    }
    let assignment = dirs[0].appendingPathComponent("assignment.md")
    let trajectory = dirs[0].appendingPathComponent("trajectory.jsonl")
    let added = try String(contentsOf: assignment) + "## [2026-12-19T13:59:14.011794201Z] 需求\nnewquestion\n"
    try added.write(to: assignment, atomically: true, encoding: .utf8)
    try check("提问先到保留已归档回复", sync.run(now: now).updatedThisRun == 0)
    let folder = rows.first { $0.agent == .doubao }!.folder
    try check("旧回复仍可读", try reader.load(sessionFolder: folder).session.messages.last?.text == "changedanswer")
    let appended = try String(contentsOf: trajectory) + "{\"role\":\"user\",\"content\":\"newquestion\"}\n{\"role\":\"assistant\",\"content\":\"newanswer\"}\n"
    try appended.write(to: trajectory, atomically: true, encoding: .utf8)
    try check("回复随后到达仅更新一次", sync.run(now: now).updatedThisRun == 1)
    try check("两轮不重不漏", try reader.load(sessionFolder: folder).session.messages.map(\.text) == ["fixturequestion","changedanswer","newquestion","newanswer"])
    let old = dirs[1].appendingPathComponent("assignment.md")
    try "## [2026-12-01T13:48:14.011794201Z] 需求\nexpiredquestion\n".write(to: old, atomically: true, encoding: .utf8)
    try check("新修改时间不带入过期消息", sync.run(now: now).updatedThisRun == 0)
}
