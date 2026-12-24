import Foundation
@testable import SyncCore

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
precondition(root.path.hasPrefix("/Users/Shared/wecontext-it.") && root.lastPathComponent == "fixtures")
let clients: [AgentKind] = [.workbuddy, .codex, .doubao, .doubaoWork]

func populate(_ name: String) throws -> URL {
    let library = root.appendingPathComponent(name)
    let layout = LibraryLayout(root: library.appendingPathComponent("archive"))
    let directory = library.appendingPathComponent("local")
    for number in 1...2 {
        let device = DeviceIdentity(id: "device-\(number)", name: "同名 Mac")
        let writer = ArchiveWriter(layout: layout, device: device, home: root, approvals: [])
        try writer.register()
        for (index, client) in clients.enumerated() {
            let label = "\(name)-\(number)-\(client.rawValue)"
            let date = Date(timeIntervalSince1970: Double(1700000000 + number * 100 + index * 10))
            let attachment = AttachmentRef(id: "same", name: "预算清单-\(label).txt", kind: "file",
                                           embeddedData: Data("FILE_BYTES".utf8), availability: .embedded)
            var messages = [
                Message(id: "before", role: .user, sentAt: date, text: "开始 \(label)\nBearer PRIVATE_MARKER\n12/20 确认采用年付方案 示例版 20人/40人 套餐按年计费 99 元/月，客户选了专业版 10000000000 qa@example.org /Users/SyntheticUser/private https://example.org/a/b?x=1 0123456789abcdef0123456789abcdef Token 用量 1200\n{\"access_token\":\"PRIVATE_MARKER words\"}，核对后文"),
                Message(id: "anchor", role: .assistant, sentAt: date.addingTimeInterval(1.125),
                        text: "联合检索 \(label)", attachments: [attachment]),
                Message(id: "after", role: .user, sentAt: date.addingTimeInterval(2),
                        text: "结束 \(label)\n/Users/SyntheticUser/private\napi_key=PRIVATE_MARKER，价格不变\nhttps://user:PRIVATE_MARKER@example.org/a\nCookie: sid=PRIVATE_MARKER; id=PRIVATE_MARKER")
            ]
            if client == .workbuddy {
                messages.append(Message(id: "revision", role: .user, sentAt: date.addingTimeInterval(3),
                                        text: number == 1 ? "改用 V2" : "改用 V3"))
            }
            if client == .codex {
                let text = "开篇🌙" + String(repeating: "前", count: 1600)
                    + "\n密钥：PRIVATE_MARKER\n中文长文核对\(label)\nCookie: PRIVATE_MARKER\n"
                    + String(repeating: "尾", count: 1400)
                messages.append(Message(id: "long", role: .assistant, sentAt: nil, text: text))
            }
            let session = ArchivedSession(id: "same", source: client, originSessionID: "same", title: "同名会话 api_key=PRIVATE_MARKER", projectName: number == 1 ? "银河计划" : "海岸计划", originProjectPath: "/Users/INTERNAL_PROJECT",
                                          messages: messages, toolCalls: [
                                            ToolCall(id: "hidden", callID: "hidden", name: "internal",
                                                     output: "TOOL_PRIVATE", status: .success)
                                          ])
            // Filed under the naming an earlier release gave (S<sequence>-<24 upper hex>), which
            // the reader accepts by the identity chain alone: this fixture carries the same id on
            // every device and source on purpose (the "same names" case), not a derived one.
            let folder = layout.sessionDirectory(deviceID: device.id, deviceName: device.name,
                                                 agent: client, folderName: "S001-" + String(repeating: "A", count: 24))
            _ = try writer.write(session, folder: folder, prior: nil)
        }
    }
    let cache = try LibraryCache(directory: directory)
    let index = try SearchIndex(url: directory.appendingPathComponent("index-visible-102.sqlite"))
    try cache.refresh(reader: ArchiveReader(layout: layout), index: index) { _ in }
    let rows = try cache.snapshot()
    precondition(rows.count == 8)
    return directory
}

let first = try populate("alpha")
let second = try populate("beta")

/// The modern positive case, beside the "same names" fixture above: a session filed by the
/// rule this release files by, through the real writer, so the reader's ownership check takes
/// the whole chain again. Its own library, so the eight same-ID sessions above keep their
/// counts; it must load in full and transcript-first, be cached and indexed by the real cache,
/// and be searchable through the server.
func populateModern(_ name: String) throws -> URL {
    let library = root.appendingPathComponent(name)
    let layout = LibraryLayout(root: library.appendingPathComponent("archive"))
    let directory = library.appendingPathComponent("local")
    let device = DeviceIdentity(id: "device-modern", name: "现代 Mac")
    let writer = ArchiveWriter(layout: layout, device: device, home: root, approvals: [])
    try writer.register()
    let origin = "01986f3c-5b2f-7cc1-9f3e-2f6f4f8f1a11"
    let agent = AgentKind.workbuddy
    let id = ArchiveIdentity.sessionID(device: device.id, agent: agent, clientSessionID: origin)
    precondition(id == device.id + "/" + agent.rawValue + "/" + SHA256Hex.hash(string: origin), "the id is the device, the source and the hash of the origin")
    let folder = layout.sessionDirectory(deviceID: device.id, deviceName: device.name, agent: agent,
                                         folderName: ArchiveIdentity.folderName(device: device.id, agent: agent, clientSessionID: origin))
    precondition(folder.lastPathComponent == "S-" + SHA256Hex.hash(string: device.id + "|workbuddy|" + origin).prefix(32), "the folder is the start of the progress key")
    let date = Date(timeIntervalSince1970: 1_700_000_500)
    let messages = [
        Message(id: "before", role: .user, sentAt: date, text: "现代正例起点"),
        Message(id: "anchor", role: .assistant, sentAt: date.addingTimeInterval(1), text: "现代派生目录读回"),
        Message(id: "after", role: .user, sentAt: date.addingTimeInterval(2), text: "现代正例结束"),
    ]
    let session = ArchivedSession(id: id, source: agent, originSessionID: origin, title: "现代主题", messages: messages, completeness: .complete, isOriginDeleted: false)
    _ = try writer.write(session, folder: folder, prior: nil)
    let reader = ArchiveReader(layout: layout)
    let full = try reader.load(sessionFolder: folder)
    let transcript = try reader.loadTranscriptFirst(sessionFolder: folder)
    precondition(full.version == 1 && transcript.version == 1 && full.session.id == id && transcript.session.id == id, "the modern archive loads both ways")
    let cache = try LibraryCache(directory: directory)
    let index = try SearchIndex(url: directory.appendingPathComponent("index-visible-102.sqlite"))
    try cache.refresh(reader: reader, index: index) { _ in }
    let rows = try cache.snapshot()
    let cached = try cache.load(rows[0])
    let found = try index.search(SearchQuery(text: "现代派生目录读回"), limit: 10)
    precondition(rows.count == 1 && rows[0].folder == folder && cached.session.id == id, "the real cache lists and hands back the modern session")
    precondition(found.count == 1, "the real index finds the modern session")
    return directory
}

let modern = try populateModern("gamma")
let server = MemoryServer(stateDirectory: root.appendingPathComponent("auth"), port: 0)
try server.start(localDirectory: first)
defer { server.stop() }

func emit(_ object: Any) throws {
    let bytes = try JSONSerialization.data(withJSONObject: object)
    print(String(decoding: bytes, as: UTF8.self))
    fflush(stdout)
}

try emit(["endpoint": server.endpoint])
while let line = readLine() {
    let command = line.split(separator: " ")
    switch command.first {
    case "install":
        let client = clients[Int(command[1])!]
        let target = RecallInstall(client: client)
        precondition(FileManager.default.homeDirectoryForCurrentUser.path == root.deletingLastPathComponent().appendingPathComponent("home").path)
        try target.install(endpoint: server.endpoint) { try server.grant(client) }
        try target.install(endpoint: server.endpoint, grant: nil)
        precondition(target.installed())
        try emit([target.path(target.config)])
    case "grant":
        let client = clients[Int(command[1])!]
        let token = try server.grant(client)
        let fields = try MemoryField.copyOptions(for: client).map { try $0.value(endpoint: server.endpoint, token: token) }
        try emit(fields)
    case "revoke":
        try server.revoke(clients[Int(command[1])!])
        try emit([String]())
    case "switch":
        try server.start(localDirectory: second)
        try emit(["endpoint": server.endpoint])
    case "modern":
        try server.start(localDirectory: modern)
        try emit(["endpoint": server.endpoint])
    case "connected":
        try emit(server.connected.map(\.rawValue).sorted())
    default: fatalError("Unexpected test command")
    }
}
