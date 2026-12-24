import Foundation
import ImporterKit
@testable import SyncCore

typealias Object = [String: Any]
let scratch = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
precondition(scratch.path.hasPrefix("/Users/Shared/ws-memory-query."))
let layout = LibraryLayout(root: scratch.appendingPathComponent("synthetic"))
let local = scratch.appendingPathComponent("state")
let search = "search_conversations"
let context = "get_conversation_context"
let recent = "get_recent_activity"
let artifacts = "search_artifacts"
let time = Date(timeIntervalSince1970: 1700000000)
let business = "12/20 确认采用年付方案 示例版 20人/40人 套餐按年计费 99 元/月，客户选了专业版 10000000000 qa@example.org /Users/SyntheticUser/private https://example.org/a/b?x=1 0123456789abcdef0123456789abcdef Token 用量 1200"
let manager = FileManager.default

func check(_ label: String, _ condition: Bool) {
    precondition(condition, label)
    print("PASS", label)
}

func call(_ tool: String, _ args: Object, at directory: URL = local) throws -> Object {
    let response = try MemoryTools.call(tool, arguments: args, localDirectory: directory)
    let text = (response["content"] as! [Object])[0]["text"] as! String
    let decoded = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! Object
    for forbidden in ["HIDDEN", "originProjectPath", "星河项目内部路径", "embeddedData", "folder_path", "LOG_ONLY", "FILE_BYTES"] {
        precondition(!text.contains(forbidden), "sensitive output")
    }
    return decoded
}

func error(_ output: Object) -> String { (output["error"] as? Object)?["code"] as? String ?? "" }
func hits(_ output: Object) -> [Object] { output["results"] as? [Object] ?? [] }

func write(_ source: AgentKind, _ number: Int, update: Bool = false) throws {
    let device = DeviceIdentity(id: "device-\(number)", name: "同名 Mac")
    let writer = ArchiveWriter(layout: layout, device: device, home: scratch, approvals: [])
    try writer.register()
    // A session folder under a name an earlier release gave (S<sequence>-<24 upper hex>): the
    // reader accepts a session filed under that naming by its identity chain alone, which is
    // what this fixture is (the same id on two devices, to tell them apart by device).
    let folder = layout.sessionDirectory(deviceID: device.id, deviceName: device.name, agent: source, folderName: "S001-" + String(repeating: "A", count: 24))
    let prior = update ? try ArchiveReader(layout: layout).load(sessionFolder: folder) : nil
    let attachment = AttachmentRef(id: "same", name: "预算说明.txt", kind: "file",
                                   embeddedData: Data("FILE_BYTES".utf8), availability: .embedded)
    let secret = String(repeating: "边", count: 235) + " 密钥：HIDDEN\n口令=HIDDEN\nBearer HIDDEN\nCookie: sid=HIDDEN; z=HIDDEN\n手机号10000000000\n/Users/SyntheticUser/x\napi_key=HIDDEN"
    let long = "开篇\n" + secret + "\n" + String(repeating: "🧭段", count: 950)
        + "\n密钥：HIDDEN\n中文核对句设备\(number)\nCookie: HIDDEN\n" + String(repeating: "尾", count: 1400)
    let messages = [
        Message(id: "hidden", role: .user, sentAt: nil, text: "<system>HIDDEN</system>"),
        Message(id: "first", role: .user, sentAt: Date(timeIntervalSince1970: number == 1 ? 1699977600 : 1699977599.999), text: "起点 \(number)\n" + business + "\n" + secret),
        Message(id: "second", role: .assistant, sentAt: time.addingTimeInterval(Double(number)), text: "跨端检索 预算 100%_ \"a+b\" 设备\(number)", attachments: [attachment]),
        Message(id: "third", role: .user, sentAt: nil, text: "无时间"),
        Message(id: "follow", role: .assistant, sentAt: nil, text: long),
        Message(id: "fourth", role: .assistant, sentAt: nil, text: String(repeating: "超", count: 100000) + "HIDDEN")
    ]
    var session = ArchivedSession(id: "same", source: source, originSessionID: "same", title: "主题 \(update)",
        projectName: "星河项目", originProjectPath: "/Users/SyntheticUser/星河项目内部路径", messages: messages,
        toolCalls: [ToolCall(id: "tool", callID: "call", name: "test", output: "LOG_ONLY", status: .success)])
    session.order = ["first","second","follow","third","fourth"]
    _ = try writer.write(session, folder: folder, prior: prior)
}

func snapshot() throws -> [String: String] {
    var result = [String: String]()
    for case let url as URL in manager.enumerator(at: local, includingPropertiesForKeys: nil)! where fileStamp(url) != nil {
        if url.path.hasSuffix("-shm") { continue }
        result[url.path] = SHA256Hex.hash(data: try Data(contentsOf: url))
    }
    return result
}

/// A session filed the way this release files one, through the real writer: the client's
/// session id is the origin, the archived id is its hash under the device and the source,
/// and the folder is the start of the key hashed from the device, the importer's source name
/// and that origin. The "same names" fixture above is deliberately the older naming (the
/// same id on two devices); this is the modern positive case, in a library of its own so the
/// counts of the main fixture are untouched. It must load in full and transcript-first, be
/// cached and indexed by the real cache, be searched, and hand back its context.
func writeModern(_ source: AgentSource, _ number: Int, origin: String, text: String) throws -> (layout: LibraryLayout, folder: URL, id: String) {
    let layout = LibraryLayout(root: scratch.appendingPathComponent("modern-\(number)"))
    let device = DeviceIdentity(id: "device-\(number)", name: "现代 Mac")
    let writer = ArchiveWriter(layout: layout, device: device, home: scratch, approvals: [])
    try writer.register()
    let agent = source.archiveKind
    let id = ArchiveIdentity.sessionID(device: device.id, agent: agent, clientSessionID: origin)
    precondition(id == device.id + "/" + agent.rawValue + "/" + SHA256Hex.hash(string: origin), "the id is the device, the source and the hash of the origin")
    let folderName = ArchiveIdentity.folderName(device: device.id, agent: agent, clientSessionID: origin)
    precondition(folderName == "S-" + SHA256Hex.hash(string: device.id + "|" + source.rawValue + "|" + origin).prefix(32), "the folder is the start of the progress key")
    let folder = layout.sessionDirectory(deviceID: device.id, deviceName: device.name, agent: agent, folderName: folderName)
    let messages = [
        Message(id: "first", role: .user, sentAt: time.addingTimeInterval(Double(number)), text: "现代正例 \(number) " + text),
        Message(id: "second", role: .assistant, sentAt: time.addingTimeInterval(Double(number) + 1), text: "现代答复 \(number)"),
    ]
    var session = ArchivedSession(id: id, source: agent, originSessionID: Redactor.redact(origin).text, title: "现代主题 \(number)",
                                  messages: messages, completeness: .complete, isOriginDeleted: false)
    session.order = ["first", "second"]
    _ = try writer.write(session, folder: folder, prior: nil)
    return (layout, folder, id)
}

do {
    let (modernLayout, modernFolder, modernID) = try writeModern(.workbuddy, 7, origin: "01986f3c-5b2f-7cc1-9f3e-2f6f4f8f1a07", text: "现代派生目录读回")
    let reader = ArchiveReader(layout: modernLayout)
    let full = try reader.load(sessionFolder: modernFolder)
    check("现代正例：完整加载", full.version == 1 && full.session.id == modernID)
    let transcript = try reader.loadTranscriptFirst(sessionFolder: modernFolder)
    check("现代正例：正文优先加载", transcript.version == 1 && transcript.session.id == modernID)
    precondition(modernFolder.lastPathComponent == "S-" + SHA256Hex.hash(string: "device-7|workbuddy|01986f3c-5b2f-7cc1-9f3e-2f6f4f8f1a07").prefix(32), "the folder is derived")
    let modernCache = try LibraryCache(directory: scratch.appendingPathComponent("modern-state-7"))
    // The index file is named the way the app names it under the local state folder, which is
    // the name the MCP query store opens beside the cache's catalog.
    let modernIndex = try SearchIndex(url: scratch.appendingPathComponent("modern-state-7/index-visible-102.sqlite"))
    try modernCache.refresh(reader: reader, index: modernIndex) { _ in }
    let rows = try modernCache.snapshot()
    let modernCached = try modernCache.load(rows[0])
    check("现代正例：真实缓存列出并读回", rows.count == 1 && rows[0].folder == modernFolder && modernCached.session.id == modernID && modernCached.version == 1)
    let found = try modernIndex.search(SearchQuery(text: "现代派生目录读回"), limit: 10)
    check("现代正例：真实索引可搜索", found.count == 1 && found[0].folderPath == modernFolder.path && found[0].sessionID == modernID)
    let toolHits = try hits(call(search, ["query": "现代派生目录读回"], at: scratch.appendingPathComponent("modern-state-7")))
    check("现代正例：MCP 搜索命中", toolHits.count == 1 && (toolHits[0]["snippet"] as? String)?.contains("现代派生目录读回") == true)
    let reference = toolHits[0]["reference"] as! String
    let context = try call(context, ["reference": reference], at: scratch.appendingPathComponent("modern-state-7"))
    check("现代正例：上下文读回正文", (context["messages"] as! [Object]).contains { ($0["text"] as? String)?.contains("现代派生目录读回") == true })
}

setbuf(stdout, nil)
for marker in ["口令是", "Cookie: ", "Bearer ", "密钥：", "password=", "token = ", "API key: ", "secret=", "密码为", "access_token: "] {
    let value = String(repeating: "前", count: 230) + marker + "HIDDEN"
    check("redaction before clipping", !MemoryRedactor.clean(value).contains("HIDDEN"))
}
check("ordinary business text unchanged", MemoryRedactor.clean(business) == business)
check("URL credentials only", MemoryRedactor.clean("https://user:HIDDEN@example.org/a?token=HIDDEN&plan=60") ==
      "https://[已遮盖]example.org/a?[已遮盖]&plan=60")
for sample in [#"{\"api_key\":\"HIDDEN words\"}"#, "访问口令 HIDDEN", "Basic dXNlcjpISURERU4=",
               "Cookie: sid=\"HIDDEN\"; z=HIDDEN", "password=a&HIDDEN", "https://HIDDEN@host/path",
               #"{"api_key":"HIDDEN with spaces","ok":true}"#, "密码='HIDDEN value'",
               "https://user:HIDDEN@example.org/path?access_token=HIDDEN&ok=1",
               "Authorization: Basic HIDDEN", "Cookie: sid=HIDDEN; session=HIDDEN",
               "-----BEGIN RSA PRIVATE KEY-----\nHIDDEN\n-----END RSA PRIVATE KEY-----",
               "sk-proj-HIDDEN", "ghp_HIDDEN", "Bearer HIDDEN", "client_secret=\"HIDDEN\""] {
    let source = String(repeating: "前", count: 235) + " " + sample + "，保留后文"
    let clean = MemoryRedactor.clean(source)
    check("credentials across clip boundary", clean.contains("[已遮盖]") && !clean.contains("HIDDEN") && clean.hasSuffix("，保留后文") &&
          !MemoryRedactor.clip(clean, 240).contains("HIDDEN"))
}
check("oversize fail closed", MemoryRedactor.clean(String(repeating: "超", count: 100000) + "HIDDEN") == "[超长内容已省略]")
check("schemas", MemoryTools.definitions.count == 4 && JSONSerialization.isValidJSONObject(MemoryTools.definitions))
print("Host time zone", TimeZone.current.identifier)
let day = try MemoryArguments(tool: .recentActivity, arguments: ["from":"2023-11-15","to":"2023-11-15"])
check("Beijing midnight through exclusive next midnight", day.from?.timeIntervalSince1970 == 1699977600 &&
      day.to?.timeIntervalSince1970 == 1700064000 && day.exclusiveEnd)
for args: Object in [["query":"a","from":"2023-11-15T16:00:00Z","to":"2023-11-15"],
                     ["query":"a","from":"2023-02-29"], [:], ["query":" "], ["query":true], ["query":"a","limit":true], ["query":"a","limit":1.2],
                     ["query":"a","sql":"1"], ["query":"a","path":".."], ["query":String(repeating:"x", count:501)]] {
    do { _ = try call(search, args); fatalError("invalid parameters") } catch {}
}
check("invalid arguments throw", true)
check("library unavailable", try error(call(recent, [:])) == "library_not_ready")
let cache = try LibraryCache(directory: local)
let indexURL = local.appendingPathComponent("index-visible-102.sqlite")
check("index missing", try error(call(recent, [:])) == "index_missing")
var index: SearchIndex? = try SearchIndex(url: indexURL)
check("unsynced", try error(call(recent, [:])) == "not_synced")
for agent in AgentKind.allCases { try write(agent, 1) }
try write(.codex, 2)
func refresh() throws { try cache.refresh(reader: ArchiveReader(layout: layout), index: index!) { _ in } }
try refresh()
let before = try snapshot()
let rows = try hits(call(search, ["query":"跨端检索，预算", "project":"星河", "role":"assistant", "order":"relevant"]))
check("FTS + short words + project + role", rows.count == 5)
check("same names unique references", Set(rows.map { $0["reference"] as! String }).count == 5)
for row in rows {
    let ref = row["reference"] as! String
    let result = try call(context, ["reference":ref])
    let messages = result["messages"] as! [Object]
    check("anchor, adjacent messages, role and nil time", messages.count == 4 && messages[1]["anchor"] as? Bool == true &&
        messages[1]["reference"] as? String == ref && messages[2]["sentAt"] is NSNull && messages.compactMap { $0["turn"] as? Int } == [1,1,1,2] && messages.compactMap { $0["messageNumber"] as? Int } == [1,2,3,4] &&
        messages[1]["text"] as? String == row["snippet"] as? String && messages[0]["role"] as? String == "user")
}
for term in ["%_", "\"a+b\"", "预算", "端", "100%_"] {
    check("literal \(term)", try hits(call(search, ["query":term])).count == 5)
}
for term in business.components(separatedBy: " ") {
    let matches = try hits(call(search, ["query":term]))
    check("business lookup \(term)", matches.count >= 5 && matches.contains { ($0["snippet"] as? String)?.contains(term) == true })
}
let filesFound = try call(artifacts, ["query":"预算说明.txt"])
check("attachment metadata only", hits(filesFound).count == 5)
let suppressed = try call(search, ["query":"HIDDEN"])
check("secret lookup suppressed", suppressed["ok"] as? Bool == true && hits(suppressed).isEmpty)
let latest = try hits(call(recent, ["limit":1, "agent":"Codex","from":"2023-11-14T22:13:22Z"]))
check("original date and order", (latest.first?["snippet"] as? String)?.contains("设备2") == true)
for (tool, term) in [(search,"跨端检索"), (recent,"跨端检索"), (artifacts,"预算说明.txt")] {
    let today = try hits(call(tool, ["query":term,"from":"2023-11-15","to":"2023-11-15"]))
    let yesterday = try hits(call(tool, ["query":term,"to":"2023-11-14"]))
    check(tool + " Beijing date across UTC midnight", today.count == 5 && yesterday.isEmpty)
}
let midnightRows = try hits(call(search, ["query":"起点","from":"2023-11-15","to":"2023-11-15"]))
let previousRows = try hits(call(search, ["query":"起点","from":"2023-11-14","to":"2023-11-14"]))
check("Beijing 00:00:00.000 included only on new date", midnightRows.count == AgentKind.allCases.count &&
      midnightRows.allSatisfy { $0["sentAt"] as? String == "2023-11-15T00:00:00.000+08:00" })
check("Beijing 23:59:59.999 included only on previous date", previousRows.count == 1 &&
      previousRows.first?["sentAt"] as? String == "2023-11-14T23:59:59.999+08:00")
let exact = try hits(call(recent, ["from":"2023-11-14T17:13:22-05:00","to":"2023-11-15T06:13:22.000+08:00"]))
check("inclusive absolute instant", !exact.isEmpty && exact.allSatisfy { $0["sentAt"] as? String == "2023-11-15T06:13:22.000+08:00" })
let deep = try hits(call(search, ["query":"中文核对句", "agent":"Codex"]))
check("same ID different devices", deep.count == 2 && deep[0]["deviceKey"] as? String != deep[1]["deviceKey"] as? String)
var deepRef = ""
for row in deep {
    let raw = row["reference"] as! String
    let result = try call(context, ["reference":raw])
    let window = result["messages"] as! [Object]
    let anchor = window[2]
    let text = anchor["text"] as! String
    let device = row["deviceKey"] as? String == latest[0]["deviceKey"] as? String ? 2 : 1
    if device == 2 { deepRef = raw }
    check("late Chinese hit and bounded redacted context", text.contains("中文核对句设备\(device)") &&
          text.unicodeScalars.count <= 1202 && anchor["reference"] as? String == raw &&
          anchor["truncatedBefore"] as? Bool == true && anchor["truncatedAfter"] as? Bool == true &&
          anchor["truncated"] as? Bool == true && anchor["turn"] as? Int == 1 && anchor["messageNumber"] as? Int == 3 &&
          window[3]["turn"] as? Int == 2 && window[4]["turn"] as? Int == 2)
    var fields = raw.components(separatedBy: ".")
    check("redacted scalar offset", fields.count == 5 && Int(fields[3])! > 1200)
    for change in ["0","999999"] {
        fields[3] = change
        check("offset rejected", try error(call(context, ["reference":fields.joined(separator:".")])) == "reference_stale")
    }
}
let recentRows = try hits(call(recent, ["agent":"Codex"]))
let plain = recentRows.first { $0["messageNumber"] as? Int == 3 }!["reference"] as! String
let plainWindow = try call(context, ["reference":plain,"before":0,"after":0])["messages"] as! [Object]
check("legacy recent starts at beginning", plain.split(separator:".").count == 4 &&
      (plainWindow[0]["text"] as! String).hasPrefix("开篇") && plainWindow[0]["truncated"] as? Bool == true)
let ref = latest[0]["reference"] as! String
check("tamper rejected", try error(call(context, ["reference":String(ref.dropLast()) + (ref.last == "a" ? "b" : "a")])) == "reference_stale")
check("live WAL unchanged", try snapshot() == before)
try write(.codex, 2, update: true)
try refresh()
check("late hit version expired", try error(call(context, ["reference":deepRef])) == "reference_stale")
check("version expired", try error(call(context, ["reference":ref])) == "reference_stale")
index = nil
let closed = try snapshot()
let next = try hits(call(recent, ["limit":1]))[0]["reference"] as! String
check("closed DB unchanged including sidecars", try snapshot() == closed)
let other = scratch.appendingPathComponent("other")
try manager.copyItem(at: local, to: other)
let currentHit = try hits(call(search, ["query":"中文核对句设备2"]))[0]["reference"] as! String
check("late hit library switched", try error(call(context, ["reference":currentHit], at: other)) == "reference_stale")
check("library switched", try error(call(context, ["reference":next], at: other)) == "reference_stale")
let catalog = local.appendingPathComponent("visible-102/catalog.json")
var entries = try JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as! [Object]
let saved = entries
for index in entries.indices { entries[index]["stamp"] = "invalid" }
try JSONSerialization.data(withJSONObject: entries).write(to: catalog, options: .atomic)
check("stale stamp", try error(call(search, ["query":"跨端检索"])) == "index_stale")
entries = saved
for index in entries.indices {
    var row = entries[index]["row"] as! Object
    row["status"] = "本机缓存"
    entries[index]["row"] = row
}
try JSONSerialization.data(withJSONObject: entries).write(to: catalog, options: .atomic)
check("old cache", try error(call(context, ["reference":next])) == "old_cache")
try Data("[]".utf8).write(to: catalog, options: .atomic)
check("removed catalog", try error(call(context, ["reference":next])) == "not_synced")
print("PASS all synthetic contracts")
