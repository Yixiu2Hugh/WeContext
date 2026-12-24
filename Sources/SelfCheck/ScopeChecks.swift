import Foundation
import ImporterKit
import SQLite3
import SyncCore

func checkScope(at root: URL) throws {
    let home = root.appendingPathComponent("scope")
    let library = root.appendingPathComponent("scope-library")
    let state = LocalStateStore(directory: home.appendingPathComponent("preferences"))
    let reader = ArchiveReader(layout: LibraryLayout(root: library))
    let dates = SyntheticFixture.fixedDates
    let manager = FileManager.default
    let work = home.appendingPathComponent(".workbuddy/projects/demo")
    let codex = home.appendingPathComponent(".codex/sessions")
    let children = work.appendingPathComponent("normal/subagents")
    for folder in [children, codex] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
    let legacy = Data(#"{"settings":{"historyRange":"week","includeAttachments":false}}"#.utf8)
    var prefs = try JSONDecoder().decode(LibraryPreferences.self, from: legacy)
    let defaults = prefs.settings
    try check("旧设置保留七天和附件选择，自动化与子 Agent 默认关闭",
              defaults.historyRange == .week && !defaults.includeAttachments && !defaults.includeSubagents && !defaults.includeAutomations)
    func run(_ options: LocalSettings, now: Date = dates.now) -> ImportProgress {
        let task = ImportCoordinator(libraryRoot: library, home: home, device: DeviceIdentity(id: "scope", name: "scope"),
                                     settings: options, state: state) { _ in }
        return task.run(now: now)
    }
    var database: OpaquePointer?
    guard sqlite3_open(work.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("workbuddy.db").path, &database) == SQLITE_OK else {
        throw Failure(message: "模拟元数据创建失败")
    }
    let sql = "CREATE TABLE sessions (id TEXT, deleted_at INTEGER, is_background_automation INTEGER); INSERT INTO sessions VALUES ('scheduled',NULL,1);"
    let status = sqlite3_exec(database, sql, nil, nil, nil)
    sqlite3_close(database)
    try check("模拟 WorkBuddy 元数据", status == SQLITE_OK)
    let message = try SyntheticFixture.make(.workbuddy, id: "message", text: "合成消息", date: dates.yesterday)
    for file in ["normal", "scheduled"] { try message.write(to: work.appendingPathComponent(file + ".jsonl")) }
    try message.write(to: children.appendingPathComponent("agent-child.jsonl"))
    func addCodex(_ metadata: [String: Any], text: String = "合成对话", date: Date = dates.yesterday) throws {
        let url = codex.appendingPathComponent("rollout-2026-12-19T12-00-00-" + UUID().uuidString + ".jsonl")
        var data = try JSONSerialization.data(withJSONObject: ["type":"session_meta", "payload":metadata]) + Data([10])
        data += try SyntheticFixture.make(.codex, id: "message", text: text, date: date)
        try data.write(to: url)
    }
    try addCodex(["source":["subagent":["thread_spawn":["parent_thread_id":"main"]]]])
    try addCodex(["thread_source":"automation"])
    try addCodex(["source":"vscode"], text: "Automation: 合成测试\nAutomation ID: demo")
    try addCodex(["source":"vscode"], text: "You are working inside Orca, a multi-agent IDE. You are a dispatched worker.\nYour task ID is: demo")
    try addCodex(["forked_from_id":"main"], date: defaults.historyRange.earliestDate(at: dates.now))
    try addCodex([:], date: defaults.historyRange.earliestDate(at: dates.now).addingTimeInterval(-1))
    let initial = run(defaults)
    try check("扫描总数、范围命中和新增分开统计，保留用户分支",
              initial.totalSessions == 9 && initial.completedSessions == 9 && initial.skippedByType == 6
              && initial.matchedByAgent == [.workbuddy: 1, .codex: 1] && initial.importedThisRun == 2 && reader.summaries().count == 2)
    let cached = run(defaults)
    try check("缓存重扫仍展示范围内命中，新增为零", cached.matchedSessions == 2 && cached.skippedByType == 6 && cached.importedThisRun == 0)
    let expired = run(defaults, now: dates.now.addingTimeInterval(1))
    try check("滚动七天过期，旧档保留", expired.matchedSessions == 1 && reader.summaries().count == 2)
    prefs.settings.includeAutomations = true
    try state.savePreferences(prefs)
    let automation = run(state.loadPreferences().settings)
    try check("仅开启后台自动化", automation.skippedByType == 3 && automation.matchedSessions == 5 && automation.importedThisRun == 3)
    prefs.settings.includeAutomations = false
    prefs.settings.includeSubagents = true
    try state.savePreferences(prefs)
    let subagent = run(state.loadPreferences().settings)
    try check("仅开启子 Agent", subagent.skippedByType == 3 && subagent.matchedSessions == 5 && subagent.importedThisRun == 3)
    let extra = try SyntheticFixture.make(.workbuddy, id: "extra", text: "关闭后新增", date: dates.now)
    try (message + extra).write(to: work.appendingPathComponent("scheduled.jsonl"))
    let disabled = run(defaults)
    try check("关闭后不追加，不删除既有档案", disabled.matchedSessions == 2 && disabled.updatedThisRun == 0 && reader.summaries().count == 8)
}
