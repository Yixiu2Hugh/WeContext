import Foundation

// File identity and nanosecond change time catch replacements, including same-size edits
// and multi-segment changes whose newest modification date didn't move.
func fileStamp(_ url: URL) -> String? {
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    return "\(info.st_ino):\(info.st_size):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
}

func archiveStamp(_ folder: URL, version: Int) -> String? {
    guard version > 0, version <= 99999999 else { return nil }
    let dir = String(format: "versions/%08d/", version)
    var result = ""
    for name in ["current.json", dir+"manifest.json", dir+"events/session.json", dir+"conversation.md", dir+"HANDOFF.md"] {
        guard let stamp = fileStamp(folder.appendingPathComponent(name)) else { return nil }
        result += "/" + stamp
    }
    return result
}

/// One instance per local library/device directory. Readers use atomic snapshots and
/// per-session files, never the refresh lock. No archive files are modified here.
public final class LibraryCache: @unchecked Sendable {
    private struct Body: Codable {
        let version: Int
        let session: ArchivedSession
    }
    private struct Entry: Codable, Equatable {
        let row: SessionSummary
        let stamp: String?
        let bodyStamp: String?
    }
    private let root: URL
    private let writer = NSLock()
    private var catalog: URL { root.appendingPathComponent("catalog.json") }
    public init(directory: URL) throws {
        root = directory.appendingPathComponent("visible-102", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func body(_ row: SessionSummary) -> URL {
        root.appendingPathComponent(SHA256Hex.hash(string: row.id) + ".json")
    }

    private func entries() throws -> [Entry] {
        do { return try decode([Entry].self, Data(contentsOf: catalog)) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        catch is DecodingError { return [] }
    }

    public func snapshot() throws -> [SessionSummary] { try entries().map(\.row) }

    public func load(_ row: SessionSummary) throws -> LoadedSession {
        let cached = try decode(Body.self, Data(contentsOf: body(row)))
        let session = cached.session
        guard session.source == row.agent else { throw StorageError.unavailable }
        return LoadedSession(session: TranscriptVisibility.filtered(session),
                             directory: row.folder.appendingPathComponent(String(format: "versions/%08d", cached.version)),
                             version: cached.version, fallback: cached.version != row.version || row.status == "本机缓存")
    }

    public func refresh(reader: ArchiveReader, index: SearchIndex, update: @escaping ([SessionSummary]) -> Void) throws {
        guard writer.try() else { return }
        defer { writer.unlock() }
        let previous = try entries()
        var map = Dictionary(previous.map { ($0.row.id, $0) }, uniquingKeysWith: { _, b in b })
        let stamps = try index.stamps()
        var pending = [SessionSummary]()
        var dirty = false
        func publish() throws {
            let sorted = map.values.sorted {
                if $0.row.lastMessageAt == $1.row.lastMessageAt { return $0.row.id < $1.row.id }
                return ($0.row.lastMessageAt ?? .distantPast) > ($1.row.lastMessageAt ?? .distantPast)
            }
            if dirty { try json(sorted).write(to: catalog, options: .atomic); dirty = false }
            update(sorted.map(\.row))
        }
        var next = Date()
        for item in reader.candidates() {
            let id = item.folder.path
            if let old = map[id], let stamp = old.stamp, stamps[id] == stamp,
               old.row.deviceName == item.device.name, old.row.status != "待上传",
               archiveStamp(item.folder, version: old.row.version) == stamp,
               old.bodyStamp != nil, fileStamp(body(old.row)) == old.bodyStamp { continue }
            if reader.retiredVersion(item.folder) != nil {
                if stamps[id] != nil || map[id] != nil { try index.removeFolder(id) }
                let url = root.appendingPathComponent(SHA256Hex.hash(string: id) + ".json")
                if fileStamp(url) != nil { try files.removeItem(at: url) }
                if map.removeValue(forKey: id) != nil { dirty = true }
                continue
            }
            let row = autoreleasepool { reader.summary(item) }
            pending.append(row)
            if map[id]?.bodyStamp == nil {
                map[id] = Entry(row: row, stamp: nil, bodyStamp: nil)
                dirty = true
            }
            if dirty && (pending.count == 8 || Date() >= next && pending.count >= 32) {
                try publish()
                next = Date().addingTimeInterval(0.35)
            }
        }
        if dirty { try publish() }
        next = Date().addingTimeInterval(0.35)
        var failure: Error?
        for row in pending.sorted(by: { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) }) {
            try autoreleasepool {
                let stamp = archiveStamp(row.folder, version: row.version)
                let old = map[row.id]
                if let stamp, old?.stamp == stamp,
                   let prior = old?.bodyStamp, fileStamp(body(row)) == prior, let cached = old?.row {
                    if stamps[row.id] != stamp {
                        do { try index.replaceVisible(load(cached).session, deviceID: row.deviceID, folderPath: row.id, stamp: stamp) }
                        catch { failure = error }
                    }
                    let value = Entry(row: row.display(cached.title, cached.preview, version: row.version, status: row.status), stamp: stamp, bodyStamp: prior)
                    if value != old { map[row.id] = value; dirty = true }
                    return
                }
                guard let loaded = try? reader.load(sessionFolder: row.folder),
                      !loaded.fallback || old?.bodyStamp == nil,
                      loaded.fallback || (loaded.version == row.version && stamp != nil && archiveStamp(row.folder, version: row.version) == stamp) else {
                    if let old, old.bodyStamp != nil, old.row.status != "本机缓存" {
                        map[row.id] = Entry(row: old.row.display(old.row.title, old.row.preview, version: old.row.version, status: "本机缓存"), stamp: nil, bodyStamp: old.bodyStamp)
                        dirty = true
                    }
                    return
                }
                let session = loaded.session
                let visible = row.display(session.title, String((session.messages.last?.text ?? "").prefix(120)),
                                          version: loaded.version, status: loaded.fallback ? "本机缓存" : row.status)
                let url = body(row)
                try json(Body(version: loaded.version, session: session)).write(to: url, options: .atomic)
                let valid = loaded.fallback ? nil : stamp
                map[row.id] = Entry(row: visible, stamp: valid, bodyStamp: fileStamp(url))
                dirty = true
                do { try index.replaceVisible(session, deviceID: row.deviceID, folderPath: row.id, stamp: valid ?? "") }
                catch { failure = error }
            }
            if dirty && Date() >= next {
                try publish()
                next = Date().addingTimeInterval(0.35)
            }
        }
        try publish()
        if let failure { throw failure }
    }
}

private extension SessionSummary {
    func display(_ title: String, _ preview: String, version: Int, status: String) -> SessionSummary {
        SessionSummary(folder: folder, deviceID: deviceID, deviceName: deviceName, agent: agent,
                       title: title, preview: preview, lastMessageAt: lastMessageAt, version: version, project: project, status: status)
    }
}
