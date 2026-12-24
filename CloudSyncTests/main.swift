// From project root, compile and run in an isolated scratch directory. The archive sources
// are one module with the importer adapter (which names one type by its module), so that one
// reference is rewritten, the same way FileArtifactTests/run.zsh does it:
// scratch=$(mktemp -d) && mkdir "$scratch/src" && cp Sources/SyncCore/Domain/*.swift Sources/SyncCore/Archive/*.swift Sources/SyncCore/Search/*.swift "$scratch/src/" && sed 's/SyncCore\.ToolCall\.ToolStatus/ToolCall.ToolStatus/' Sources/SyncCore/Importer/ImporterAdapter.swift > "$scratch/src/" && cp CloudSyncTests/main.swift "$scratch/src/" && swiftc -I ImporterKit/.build/arm64-apple-macosx/debug/Modules -Xcc "-fmodule-map-file=ImporterKit/.build/arm64-apple-macosx/debug/CZstd.build/module.modulemap" -Xcc "-fmodule-map-file=Sources/CSQLite/module.modulemap" "$scratch"/src/*.swift ImporterKit/.build/arm64-apple-macosx/debug/ImporterKit.build/*.o ImporterKit/.build/arm64-apple-macosx/debug/CZstd.build/{common,decompress}/*.o -lsqlite3 -o "$scratch/check" && "$scratch/check"
import Foundation

let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
try files.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? files.removeItem(at: root) }
let layout = LibraryLayout(root: root)
// A session as the importer files it: its id is the device, the source and the hash of the
// client's session id, and its folder is the start of the key hashed from the device, the
// source and that same client's session id.
// This test compiles as its own module, so the rule is written here as the importer writes
// it: the id is the device, the source and the hash of the client's session id; the folder is
// the start of the key hashed from the device, the importer's name for the source ("codex")
// and that same id.
func sessionID(device: String, origin: String) -> String { device + "/" + AgentKind.codex.rawValue + "/" + SHA256Hex.hash(string: origin) }
func folderName(device: String, origin: String) -> String {
    "S-" + SHA256Hex.hash(string: device + "|codex|" + origin).prefix(32)
}
func publish(_ id: String, origin: String) throws -> URL {
    let writer = ArchiveWriter(layout: layout, device: DeviceIdentity(id: id, name: "Mac " + id), home: root, approvals: [])
    try writer.register()
    let folder = layout.sessionDirectory(deviceID: id, deviceName: "", agent: .codex, folderName: folderName(device: id, origin: origin))
    var session = ArchivedSession(id: sessionID(device: id, origin: origin), source: .codex, originSessionID: origin, title: "old")
    let first = try writer.write(session, folder: folder, prior: nil)
    session.title = "new"
    _ = try writer.write(session, folder: folder, prior: first)
    return folder
}
let localOrigin = "cloud-sync-fixture-local", remoteOrigin = "cloud-sync-fixture-remote"
let local = try publish("a", origin: localOrigin)
let remote = try publish("b", origin: remoteOrigin)
let remoteID = sessionID(device: "b", origin: remoteOrigin)
let record = layout.deviceRecordFile(deviceID: "b")
let pointer = remote.appendingPathComponent("current.json")
let version = remote.appendingPathComponent("versions/00000002")
let manifest = version.appendingPathComponent("manifest.json")
let body = version.appendingPathComponent("events/session.json")
let handoff = version.appendingPathComponent("HANDOFF.md")
let conversation = version.appendingPathComponent("conversation.md")
let bytes = Data("attachment".utf8)
let hash = SHA256Hex.hash(data: bytes)
let relative = "attachments/" + hash + ".txt"
let attachment = version.appendingPathComponent(relative)
try bytes.write(to: attachment)
func update(_ extra: String? = nil) throws {
    var hashes = [relative: hash]
    for name in ["conversation.md", "HANDOFF.md", "events/session.json"] {
        hashes[name] = SHA256Hex.hash(data: try Data(contentsOf: version.appendingPathComponent(name)))
    }
    if let extra { hashes[extra] = hash }
    let data = try json(Manifest(sessionID: remoteID, originSessionID: remoteOrigin, deviceID: "b", source: .codex, title: "new",
                                 preview: "", project: nil, model: nil, lastMessageAt: nil, version: 2, messageCount: 0, files: hashes))
    try data.write(to: manifest, options: .atomic)
    try json(Pointer(version: 2, digest: SHA256Hex.hash(data: data), title: "new")).write(to: pointer, options: .atomic)
}
try update()
let date = Date(timeIntervalSince1970: 1234567)
try files.setAttributes([.modificationDate: date], ofItemAtPath: pointer.path)
let unpublished = remote.deletingLastPathComponent().appendingPathComponent("S-" + String(repeating: "a", count: 32))
try files.createDirectory(at: unpublished.appendingPathComponent("versions/00000001"), withIntermediateDirectories: true)
try bytes.write(to: layout.devicesDirectory.appendingPathComponent(".temp.json"))
let report = CloudSync().check(root: root, deviceID: "a", requestDownloads: false, cancelled: { false })
precondition(report.isCloud == false && report.devices.count == 2 && report.errors.isEmpty && report.unknown == 0, "\(report)")
precondition(report.devices.last?.latestArchive == date)

var states = [String: CloudSync.State]()
var calls = [String]()
var fail = false
var now = Date()
var cloud: Bool? = true
let provider = CloudSync.Provider(cloud: { _ in cloud }, state: { url in
    precondition(!url.path.contains("00000001") && !url.path.contains(".staging"))
    return states[url.path] ?? CloudSync.State()
}, download: { url in
    calls.append(url.path)
    if fail { throw CocoaError(.fileReadNoPermission) }
}, now: { now })
let sync = CloudSync(provider: provider, limit: 2)
func check(_ enabled: Bool = true) -> CloudReport {
    calls.removeAll()
    return sync.check(root: root, deviceID: "a", requestDownloads: enabled, cancelled: { false })
}
let pending = CloudSync.State(current: false)
for url in [record, pointer, manifest, body, handoff, conversation, attachment] { states[url.path] = pending }
precondition(check(false).pendingDownloads == 1 && calls.isEmpty)
for url in [record, pointer, manifest] {
    let r = check()
    precondition(r.requestedDownloads == 1 && r.pendingDownloads == 1 && calls == [url.path], "\(r)")
    states[url.path] = CloudSync.State(current: false, downloading: true)
    precondition(check().requestedDownloads == 0)
    states[url.path] = pending
    precondition(check().requestedDownloads == 0)
    states[url.path] = nil
}
fail = true
let failure = check()
precondition(failure.pendingDownloads == 4 && failure.requestedDownloads == 0 && calls.count == 2 && !failure.errors.isEmpty)
let failed = Set(calls)
fail = false
now.addTimeInterval(90)
precondition(check().requestedDownloads == 2 && failed.isDisjoint(with: calls) && calls.contains(attachment.path))
precondition(check().requestedDownloads == 2 && Set(calls) == failed)
states.removeAll()
states[body.path] = CloudSync.State(uploaded: false)
states[conversation.path] = CloudSync.State(current: nil)
states[handoff.path] = CloudSync.State(current: false, downloading: true)
states[pointer.path] = CloudSync.State(current: false, conflict: true)
precondition(!check().errors.isEmpty && calls.isEmpty)
states[pointer.path] = nil
let mixed = check()
precondition(mixed.pendingDownloads == 1 && mixed.pendingUploads == 1 && mixed.unknown == 1 && calls.isEmpty)
states.removeAll()
precondition(check().errors.isEmpty)
try update("attachments/../../outside.txt")
precondition(!check().errors.isEmpty && calls.isEmpty)
try update()
try bytes.write(to: manifest)
precondition(!check().errors.isEmpty)
try update()
try files.removeItem(at: handoff)
precondition(check().unknown == 1)
try files.createSymbolicLink(at: handoff, withDestinationURL: record)
states[handoff.path] = pending
precondition(!check().errors.isEmpty && calls.isEmpty)
try files.removeItem(at: handoff)
try bytes.write(to: handoff)
states.removeAll()
let marker = record.deletingLastPathComponent().appendingPathComponent(".b.json.icloud")
try files.moveItem(at: record, to: marker)
precondition(check().pendingDownloads == 1 && calls == [record.path])
try files.moveItem(at: marker, to: record)
precondition(check().errors.isEmpty)
cloud = nil
precondition(check().isCloud == nil && !check().errors.isEmpty && calls.isEmpty)
cloud = true
precondition(!sync.check(root: root, deviceID: "a", requestDownloads: true, cancelled: { true }).errors.isEmpty)
if CommandLine.arguments.contains("--benchmark") {
    for i in 1...500 {
        let name = "S-" + SHA256Hex.hash(string: "copy-\(i)").prefix(32)
        try files.copyItem(at: local, to: local.deletingLastPathComponent().appendingPathComponent(name))
    }
    for _ in 0..<2 {
        let start = Date()
        let result = check(false)
        precondition(result.errors.isEmpty && result.unknown == 0)
        print("502 sessions, simulated metadata", Date().timeIntervalSince(start))
    }
}
print("CloudSyncTests passed")
