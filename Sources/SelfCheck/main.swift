import Foundation
import SyncCore
import ImporterKit

struct Failure: Error { let message: String }
var passed = 0
func check(_ label: String, _ value: Bool) throws {
    guard value else { throw Failure(message: label) }
    passed += 1
    print("PASS", label)
}

func run() throws {
    let manager = FileManager.default
    let root = URL(fileURLWithPath: manager.currentDirectoryPath).resolvingSymlinksInPath().appendingPathComponent(".scratch/" + UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    try checkScope(at: root)
    try checkTaskSources(root)
    let legacy = try JSONDecoder().decode(LibraryPreferences.self, from: Data(#"{"settings":{"historyRange":"week","includeSubagents":true}}"#.utf8))
    try check("旧偏好保持七天", legacy.settings.historyRange == .week && legacy.settings.includeSubagents)
    // Long tool output, valid matches after false starts, and multi-colon passwords.
    let longPrefix = String(repeating: "a.", count: 100_000) + " " + String(repeating: "eyJ-", count: 200_000)
    let suffix = " https://a:b:c@host/path eyJabcdefgh.abcdefgh.abcdefgh"
    let masked = SyncCore.Redactor.redact(longPrefix + suffix)
    try check("长输出末尾两处遮盖且保留前文", masked.redactionCount == 2 && masked.text == longPrefix + " [已遮盖]/path [已遮盖]")
    try checkImporterRedaction(prefix: longPrefix, suffix: suffix)
    let dates = SyntheticFixture.fixedDates
    let homes = [root.appendingPathComponent("Mac A"), root.appendingPathComponent("Mac B")]
    let library = root.appendingPathComponent("中文 空格 #&%+?= 库")
    let reader = ArchiveReader(layout: LibraryLayout(root: library))
    var devices = ["same0000","second0000"].map { DeviceIdentity(id: $0, name: "同名 Mac") }
    let stateURLs = homes.map { $0.appendingPathComponent("本地") }
    let states = stateURLs.map(LocalStateStore.init)
    var sources = [[URL]]()
    for home in homes { sources.append(try SyntheticFixture.makeSyntheticLibrary(at: home)) }
    func task(_ index: Int, _ range: HistoryRange, callback: @escaping @Sendable (ImportProgress) -> Void = { _ in }) -> ImportCoordinator {
        ImportCoordinator(libraryRoot: library, home: homes[index], device: devices[index], settings: LocalSettings(historyRange: range), state: states[index], onProgress: callback)
    }
    func read(_ row: SessionSummary) throws -> LoadedSession { try reader.load(sessionFolder: row.folder) }
    func inspect(_ index: Int, _ range: HistoryRange) throws -> ImportProgress {
        let result = task(index, range).run(now: dates.now)
        if result.phase != .completed || !result.failedSessions.isEmpty { throw Failure(message: "导入失败 " + result.failedSessions.joined()) }
        return result
    }
    let prefs = states[0].loadPreferences()
    try check("五档，默认一个月", HistoryRange.allCases.count == 5 && prefs.settings.historyRange == .month)
    var saved = prefs
    saved.settings.historyRange = .year
    try states[0].savePreferences(saved)
    try check("重启恢复且各机独立", LocalStateStore(directory: stateURLs[0]).loadPreferences().settings.historyRange == .year && states[1].loadPreferences().settings.historyRange == .month)
    for raw in ["all","bad","forever"] {
        let bytes = try JSONSerialization.data(withJSONObject: ["settings":["historyRange":raw]])
        try bytes.write(to: stateURLs[0].appendingPathComponent("settings.json"))
        try check("非法设置回退 " + raw, states[0].loadPreferences().settings.historyRange == .month)
    }
    let input = task(0, .month).preview(now: dates.now)
    try check("预览不写库", input.candidateSessions >= 4 && !manager.fileExists(atPath: library.path))
    let paused = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    let job = task(0, .month) { if $0.phase == .paused { paused.signal() } }
    job.pause()
    DispatchQueue.global().async { _ = job.run(now: dates.now); done.signal() }
    try check("暂停", paused.wait(timeout: .now() + 8) == .success)
    job.resume()
    try check("原位恢复", done.wait(timeout: .now() + 15) == .success)
    let cancel = task(1,.month)
    cancel.cancel()
    try check("取消不导入", cancel.run(now: dates.now).phase == .cancelled && reader.summaries().count == 2)
    let initial = try inspect(1,.month)
    try check("取消后重扫与无时间记录计数", initial.skippedUnknownTime >= 2)
    let rows = reader.summaries()
    try check("两机同名且设备尾号相同，四组来源独立", rows.count == 4 && Set(rows.map(\.deviceID)).count == 2)
    for row in rows {
        let value = try read(row)
        let transcript = try String(contentsOf: value.directory.appendingPathComponent("conversation.md"), encoding: .utf8)
        let handoff = try String(contentsOf: value.handoffURL, encoding: .utf8)
        let data = try String(contentsOf: value.directory.appendingPathComponent("events/session.json"), encoding: .utf8)
        try check(row.agent.rawValue + " 跨月、乱序与未知时间", transcript.contains("昨天追加") && !["早一秒","一年边界","未知时间","较早的末行","合成会话"].contains(where: (transcript + handoff + data).contains))
    }
    for index in homes.indices {
        for _ in 0..<3 {
            let again = try inspect(index,.month)
            try check("重扫无重复版本", again.importedThisRun == 0 && again.updatedThisRun == 0)
        }
    }
    let database = try SearchIndex(url: root.appendingPathComponent("搜索.sqlite"))
    for row in rows { try database.replace(session: read(row).session, deviceID: row.deviceID, folderPath: row.id) }
    for word in ["昨天","昨天追加"] {
        let hits = try database.search(SearchQuery(text: word))
        let scoped = try database.search(SearchQuery(text: word, deviceID: devices[0].id, agent: .codex))
        print("search", word, "hits", hits.count, "scoped", scoped.count)
        try check("中文搜索与筛选 " + word, hits.count == 4 && scoped.count == 1)
    }
    devices[0].name = "改名"
    _ = try inspect(0,.year)
    try check("设备改名与补扫", reader.summaries().count == 6 && reader.summaries().filter { $0.deviceName == "改名" }.count == 4)
    for row in rows where row.deviceID == devices[0].id {
        let messages = try read(row).session.messages.map(\.text)
        try check(row.agent.rawValue + " 一年前含边界、早一秒拒绝", messages.contains("一年边界") && !messages.contains("早一秒") && !messages.contains("未知时间") && messages.filter { $0 == "昨天追加" }.count == 1)
    }
    for path in sources[0] where path.lastPathComponent.contains(SyntheticFixture.mixedID) {
        let agent: AgentSource = path.path.contains(".codex") ? .codex : .workbuddy
        var data = try Data(contentsOf: path)
        data += try SyntheticFixture.make(agent, id: "hidden", text: "缩短后旧内容", date: dates.twoMonthsAgo)
        data += try SyntheticFixture.make(agent, id: "fresh", text: "新增记录", date: dates.yesterday)
        data += Data("broken\n{\"partial\":".utf8)
        try data.write(to: path)
    }
    _ = try inspect(0, .week)
    for row in rows where row.deviceID == devices[0].id {
        let value = try read(row)
        let texts = value.session.messages.map(\.text)
        try check(row.agent.rawValue + " 缩短保留旧版本，损坏行和末行不混入", texts.contains("一年边界") && !texts.contains("缩短后旧内容") && texts.contains("新增记录") && value.session.completeness == .partial)
        let file = value.directory.appendingPathComponent("conversation.md")
        let original = try Data(contentsOf: file)
        try manager.removeItem(at: file)
        let previous = try read(row)
        try check("缺文件回退", previous.fallback && previous.version < value.version)
        try Data("损坏".utf8).write(to: file)
        try check("文件哈希校验", try read(row).fallback)
        try original.write(to: file)
        try check("恢复后重试", try read(row).version == value.version)
    }
    let importHome = homes[0]
    let blobs = importHome.appendingPathComponent(".workbuddy/blobs")
    try manager.createDirectory(at: blobs, withIntermediateDirectories: true)
    let file = blobs.appendingPathComponent("说明.txt")
    let local = importHome.appendingPathComponent("交付.txt")
    let sensitive = blobs.appendingPathComponent("private.key")
    let sentinel = "SHOULD_NEVER_SYNC"
    try Data("示例文件正文".utf8).write(to: file)
    try Data("已确认交付".utf8).write(to: local)
    try Data(sentinel.utf8).write(to: sensitive)
    let fixture = importHome.appendingPathComponent(".workbuddy/projects/demo/extra.jsonl")
    let stamp = Int64(dates.yesterday.timeIntervalSince1970 * 1000)
    let reference: [[String:Any]] = [
        ["type":"message","role":"user","id":"extra","content":[["type":"input_text","text":"附件示例 password=" + sentinel],["type":"file","path":file.path],["type":"file","path":sensitive.path]]],
        ["type":"function_call","callId":"one","name":"present_files","arguments":["files":[local.path]]],
        ["type":"function_call_result","callId":"one","name":"present_files","status":"completed","output":["text":"合成结果","type":"text"]],
        ["type":"reasoning","content":sentinel],
        ["type":"acp-terminal-state","stopReason":"aborted","providerData":["turnFileChanges":[["path":"demo.swift","operation":"update"]]]]
    ]
    var payload = Data()
    for var row in reference {
        row["timestamp"] = stamp
        payload += try JSONSerialization.data(withJSONObject: row) + Data([10])
    }
    try payload.write(to: fixture)
    _ = try inspect(0,.week)
    guard let extra = reader.summaries().first(where: { $0.title.contains("附件示例") }) else { throw Failure(message: "附件样本") }
    let archive = try read(extra)
    let refs = archive.session.messages.flatMap(\.attachments)
    try check("安全附件与敏感隔离", refs.contains { $0.availability == .archived } && refs.contains { $0.availability == .sensitivePending })
    for name in ["conversation.md","HANDOFF.md","events/session.json","manifest.json"] {
        let text = try String(contentsOf: archive.directory.appendingPathComponent(name), encoding: .utf8)
        try check("排除隐藏推理与凭据 " + name, !text.contains(sentinel))
    }
    try check("调用输出、状态与文件变化", archive.session.toolCalls.first?.output == "合成结果" && !archive.session.markers.isEmpty && archive.session.fileChanges.count == 1)
    guard let pending = refs.first(where: { $0.name == local.lastPathComponent }) else { throw Failure(message: "交付物引用") }
    try states[0].approve(pending, at: local)
    _ = try inspect(0,.week)
    let approved = try read(extra)
    try check("确认后收录指定文件", approved.session.messages.flatMap(\.attachments).contains { $0.name == pending.name && $0.availability == .archived })
    try check("来源保持原样", try Data(contentsOf: fixture) == payload)
    let suite = "com.wshoto.selfcheck." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let target = Destination(defaults: defaults)
    for source in AgentKind.allCases { try check("默认跟随 " + source.rawValue, target.resolve(source) == (AgentKind.continuationTargets.contains(source) ? source : .workbuddy)) }
    let receiver = root.appendingPathComponent("另一台电脑 # + & ? % =")
    try manager.copyItem(at: library, to: receiver)
    let receiving = ArchiveReader(layout: LibraryLayout(root: receiver))
    for agent in AgentKind.continuationTargets {
        target.select(agent)
        let restarted = Destination(defaults: UserDefaults(suiteName: suite)!)
        for row in receiving.summaries() where row.deviceID == devices[1].id {
            let local = try receiving.load(sessionFolder: row.folder)
            let route = restarted.resolve(row.agent)
            let prompt = HandoffComposer.prompt(for: local, agent: route)
            let expected = agent
            try check(row.agent.rawValue + " → " + agent.rawValue, route == expected && prompt.text.contains(receiver.path) && !prompt.text.contains(library.path))
            let expectedText = "请先阅读以下文件夹中的 HANDOFF.md，结合本次任务需求按需查看 conversation.md 和相关附件，了解历史对话背景，然后处理我本次提出的需求。\n\n" + local.directory.path + "/\n\n本次想继续的内容："
            try check("续聊逐字核对", prompt.text.utf8.elementsEqual(expectedText.utf8))
            let lines = prompt.text.split(separator: "\n", omittingEmptySubsequences: false)
            try check("续聊说明逐字与结构 " + row.agent.rawValue, lines.count == 5 && lines[0] == HandoffComposer.readingInstruction && lines[1].isEmpty
                && lines[2] == HandoffComposer.folderLine(local.directory) && local.directory.path.hasPrefix(receiver.path)
                && lines[3].isEmpty && lines[4] == HandoffComposer.continuationMarker
                && HandoffComposer.endsAtContinuationMarker(prompt.text) && HandoffComposer.insertionIndex(in: prompt.text) == prompt.text.endIndex
                && !prompt.text.contains("…") && !prompt.text.contains("..."))
            if route == .codex {
                let link = HandoffComposer.codexURL(for: prompt)!
                try check("中文与特殊字符往返，无工作区参数", HandoffComposer.decodedPrompt(from: link) == prompt.text && link.absoluteString.contains("%2B") && !link.absoluteString.contains("path="))
            }
            let status = HandoffComposer.readiness(for: local, agent: route, installedAgents: [])
            try check("未安装保留选择", status == .notInstalled(agent: route) && restarted.choice == expected)
        }
    }
    try check("拒绝旧草稿和未知焦点", HandoffComposer.workBuddyDecision(targetVerifiedBlank: true, composerEmpty: false) == .refusedDraftPresent && HandoffComposer.workBuddyDecision(targetVerifiedBlank: false, composerEmpty: true) == .refusedUnverifiedTarget)
    try check("本机索引和设置不进入共享目录", !manager.fileExists(atPath: library.appendingPathComponent(".local").path))
}

do {
    try run()
    print("passed=\(passed) failed=0")
} catch {
    print("FAIL", error)
    exit(1)
}
