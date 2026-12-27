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
        var optionalStamp: String?
        var summary: SessionSummary {
            var visible = row
            visible.cacheRevision = bodyStamp
            return visible
        }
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

    private func checkBinding() throws {
        guard LocalStateStore.readable(root.deletingLastPathComponent()) else { throw StorageError.libraryChanged }
    }

    public func snapshot() throws -> [SessionSummary] {
        try checkBinding()
        return try entries().map(\.summary)
    }

    // Optional copies can be evicted without changing the transcript or
    // pointer. Directory changes require a status check, not a new index.
    private func optionalStamp(_ row: SessionSummary) -> String {
        let base = row.folder.appendingPathComponent(String(format: "versions/%08d", row.version))
        return ["attachments", "files"].map { name in
            var s = stat()
            guard lstat(base.appendingPathComponent(name).path, &s) == 0 else { return "-" }
            return "\(s.st_ino):\(s.st_ctimespec.tv_sec):\(s.st_ctimespec.tv_nsec)"
        }.joined(separator: "/")
    }

    public func load(_ row: SessionSummary) throws -> LoadedSession {
        try checkBinding()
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
        let local = root.deletingLastPathComponent()
        guard let identity = LibraryLayout.stamp(root: reader.layout.root),
              reader.layout.writes.stamp.map({ $0 == identity }) ?? true else { throw StorageError.libraryChanged }
        let indexLocal = index.fileURL.deletingLastPathComponent()
        if LocalStateStore.isScoped(local) || LocalStateStore.isScoped(indexLocal) {
            guard local.path == indexLocal.path, identity.directory.path == local.deletingLastPathComponent().path
            else { throw StorageError.libraryChanged }
        }
        try LocalStateStore(directory: local).bind(identity)
        try checkBinding()
        func validate() throws {
            guard identity.status == .current else { throw StorageError.libraryChanged }
        }
        let previous = try entries()
        var map = Dictionary(previous.map { ($0.row.id, $0) }, uniquingKeysWith: { _, b in b })
        let stamps = try index.stamps()
        var pending = [SessionSummary]()
        var dirty = false
        func publish() throws {
            try validate()
            let sorted = map.values.sorted {
                if $0.row.lastMessageAt == $1.row.lastMessageAt { return $0.row.id < $1.row.id }
                return ($0.row.lastMessageAt ?? .distantPast) > ($1.row.lastMessageAt ?? .distantPast)
            }
            if dirty { try json(sorted).write(to: catalog, options: .atomic); dirty = false }
            update(sorted.map(\.summary))
        }
        func remove(_ id: String) throws {
            try validate()
            if stamps[id] != nil { try index.removeFolder(id) }
            if map.removeValue(forKey: id) != nil { dirty = true }
            let url = root.appendingPathComponent(SHA256Hex.hash(string: id) + ".json")
            if fileStamp(url) != nil { try files.removeItem(at: url) }
        }
        var next = Date()
        let inventory = reader.inventory()
        var unseen = Set(map.keys).union(stamps.keys)
        for item in inventory.rows {
            let id = item.folder.path
            unseen.remove(id)
            if let old = map[id], let stamp = old.stamp, stamps[id] == stamp,
               old.row.deviceName == item.device.name, old.row.status != "待上传", old.row.status != "待同步",
               old.optionalStamp == nil || old.optionalStamp == optionalStamp(old.row),
               archiveStamp(item.folder, version: old.row.version) == stamp,
               old.bodyStamp != nil, fileStamp(body(old.row)) == old.bodyStamp { continue }
            if reader.retiredVersion(item.folder) != nil {
                try remove(id)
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
                try validate()
                let stamp = archiveStamp(row.folder, version: row.version)
                let old = map[row.id]
                if let stamp, old?.stamp == stamp,
                   let prior = old?.bodyStamp, fileStamp(body(row)) == prior, let cached = old?.row {
                    if stamps[row.id] != stamp {
                        do { try index.replaceVisible(load(cached).session, deviceID: row.deviceID, folderPath: row.id, stamp: stamp) }
                        catch { failure = error }
                    }
                    let value = Entry(row: row.display(cached.title, cached.preview, version: row.version, status: row.status), stamp: stamp, bodyStamp: prior,
                                      optionalStamp: old?.optionalStamp == nil ? nil : optionalStamp(row))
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
                try validate()
                try json(Body(version: loaded.version, session: session)).write(to: url, options: .atomic)
                let valid = loaded.fallback ? nil : stamp
                map[row.id] = Entry(row: visible, stamp: valid, bodyStamp: fileStamp(url),
                                    optionalStamp: loaded.verifiedFiles?.keys.contains(where: ArchiveReader.isOptional) == true ? optionalStamp(row) : nil)
                dirty = true
                do { try index.replaceVisible(session, deviceID: row.deviceID, folderPath: row.id, stamp: valid ?? "") }
                catch { failure = error }
            }
            if dirty && Date() >= next {
                try publish()
                next = Date().addingTimeInterval(0.35)
            }
        }
        if failure == nil && inventory.complete {
            for id in unseen {
                let folder = URL(fileURLWithPath: id)
                guard inventory.parents.contains(folder.deletingLastPathComponent().standardizedFileURL.path),
                      reader.confirmedMissing(folder, enumerated: true) else { continue }
                try remove(id)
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
