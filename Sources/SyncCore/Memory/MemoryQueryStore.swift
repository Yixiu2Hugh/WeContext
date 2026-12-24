import Foundation
import CSQLite
import Darwin

final class MemoryQueryStore {
    struct Entry: Decodable {
        let row: SessionSummary
        let stamp: String?
        let bodyStamp: String?
    }

    struct Body: Decodable {
        let version: Int
        let session: ArchivedSession
    }

    static let stale = MemoryToolError("index_stale", "索引与可见缓存不一致，请刷新资料库。")
    static let pending = MemoryToolError("not_synced", "会话尚未同步到本机。")
    static let old = MemoryToolError("old_cache", "仅有旧缓存，请同步后重试。")
    static let budget = MemoryToolError("read_limit", "达到安全读取上限，请缩小检索条件。")
    let catalog: [String: Entry]
    let directory: URL
    let snapshot: String
    let db: OpaquePointer
    var remaining = 32 << 20

    static func read(_ url: URL, stamp: String, limit: Int) throws -> Data {
        guard fileStamp(url) == stamp else { throw stale }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw stale }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size <= limit else { throw budget }
        guard let data = try handle.read(upToCount: limit + 1), data.count == info.st_size,
              fileStamp(url) == stamp else { throw stale }
        return data
    }

    init(_ local: URL) throws {
        let manager = FileManager.default
        guard local.isFileURL, manager.fileExists(atPath: local.path),
              local.standardizedFileURL.path == local.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw MemoryToolError("library_not_ready", "请先选择资料库。")
        }
        let index = local.appendingPathComponent("index-visible-102.sqlite")
        guard fileStamp(index) != nil else { throw MemoryToolError("index_missing", "本机索引缺失，请先完成扫描。") }
        directory = local.appendingPathComponent("visible-102", isDirectory: true)
        let url = directory.appendingPathComponent("catalog.json")
        guard directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path,
              let stamp = fileStamp(url) else { throw Self.pending }
        snapshot = stamp
        let entries = try decode([Entry].self, Self.read(url, stamp: stamp, limit: 16 << 20))
        guard !entries.isEmpty else { throw Self.pending }
        catalog = Dictionary(entries.map { ($0.row.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard catalog.count == entries.count else { throw Self.stale }
        var present = Set<String>()
        for suffix in ["", "-wal", "-shm", "-journal"] {
            var info = stat()
            if lstat(index.path + suffix, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Self.stale }
                present.insert(suffix)
            }
        }
        guard !present.contains("-journal"), present.contains("-wal") == present.contains("-shm") else { throw Self.stale }
        let uri = index.absoluteString + (present.contains("-wal") ? "?mode=ro" : "?mode=ro&immutable=1")
        var handle: OpaquePointer?
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let handle, sqlite3_db_readonly(handle, "main") == 1,
              sqlite3_exec(handle, "PRAGMA query_only=ON; PRAGMA temp_store=MEMORY; BEGIN", nil, nil, nil) == SQLITE_OK else {
            if let handle { sqlite3_close(handle) }
            throw Self.stale
        }
        db = handle
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 16 << 20)
        sqlite3_busy_timeout(db, 300)
        sqlite3_progress_handler(db, 5000, { pointer in
            guard let pointer else { return 1 }
            let store = Unmanaged<MemoryQueryStore>.fromOpaque(pointer).takeUnretainedValue()
            store.steps -= 1
            return store.steps <= 0 ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private var steps = 4000

    deinit {
        sqlite3_progress_handler(db, 0, nil, nil)
        sqlite3_close(db)
    }

    func query(_ sql: String, _ params: [String]) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Self.stale }
        defer { sqlite3_finalize(statement) }
        for (index, value) in params.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw Self.stale }
        }
        var results = [[String]]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return results
            case SQLITE_INTERRUPT, SQLITE_TOOBIG: throw Self.budget
            case SQLITE_ROW:
                var row = [String]()
                for column in 0..<sqlite3_column_count(statement) {
                    guard sqlite3_column_bytes(statement, column) <= 8192,
                          let value = sqlite3_column_text(statement, column) else { throw Self.stale }
                    row.append(String(cString: value))
                }
                results.append(row)
            default: throw Self.stale
            }
        }
    }

    func candidates(_ request: MemoryArguments) throws -> [[String]] {
        var filters = ["1"]
        var params = [String]()
        let long = request.terms.filter { $0.unicodeScalars.count >= 3 }
        var source = "docs"
        var order = "docs.sent_at DESC, docs.rowid DESC"
        if !long.isEmpty {
            source += " JOIN docs_fts ON docs_fts.rowid=docs.rowid"
            filters.append("docs_fts MATCH ?")
            params.append(long.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND "))
            if request.order == .relevant { order = "docs_fts.rank, " + order }
        }
        for term in request.terms where term.unicodeScalars.count < 3 {
            filters.append("instr(lower(docs.body || ' ' || docs.title || ' ' || coalesce(docs.project,'')),lower(?))>0")
            params.append(term)
        }
        if let agent = request.agent { filters.append("agent=?"); params.append(agent.rawValue) }
        if let project = request.project {
            filters.append("folder_path IN (SELECT folder_path FROM docs WHERE instr(lower(project),lower(?))>0)")
            params.append(project)
        }
        if let device = request.device {
            let ids = Set(catalog.values.filter { MemoryRedactor.clean($0.row.deviceName).localizedCaseInsensitiveContains(device) }.map(\.row.deviceID))
            if ids.isEmpty { return [] }
            filters.append("device_id IN (SELECT value FROM json_each(?))")
            params.append(MemoryQueryEngine.encode(Array(ids)))
        }
        if let from = request.from { filters.append("sent_at>=?"); params.append(String(from.timeIntervalSince1970)) }
        if let to = request.to {
            filters.append(request.exclusiveEnd ? "sent_at>=0 AND sent_at<?" : "sent_at>=0 AND sent_at<=?")
            params.append(String(to.timeIntervalSince1970))
        }
        return try query("SELECT folder_path,message_id FROM \(source) WHERE \(filters.joined(separator: " AND ")) ORDER BY \(order) LIMIT 513", params)
    }

    func load(_ entry: Entry) throws -> ArchivedSession {
        let row = entry.row
        guard row.status != "本机缓存" else { throw Self.old }
        guard let stamp = entry.bodyStamp, let published = entry.stamp, row.version > 0 else { throw Self.pending }
        guard try query("SELECT stamp FROM indexed_paths WHERE path=?", [row.id]) == [[published]] else { throw Self.stale }
        let file = directory.appendingPathComponent(SHA256Hex.hash(string: row.id) + ".json")
        let data = try Self.read(file, stamp: stamp, limit: min(remaining, 12 << 20))
        remaining -= data.count
        let body = try decode(Body.self, data)
        guard body.version == row.version, body.session.source == row.agent, body.session.title == row.title,
              body.session.messages.count <= 50000 else { throw Self.stale }
        return TranscriptVisibility.filtered(body.session)
    }

    func verify(_ message: Message, session: ArchivedSession, row: SessionSummary, position: Int) throws {
        let body = ([message.text] + message.attachments.map(\.name)).joined(separator: "\n")
        let project = session.projectName ?? session.originProjectPath ?? ""
        let values = [row.id, message.id, session.id, row.deviceID, row.agent.rawValue, body,
                      String(message.sentAt?.timeIntervalSince1970 ?? -1), position == 0 ? session.title : "", position == 0 ? project : ""]
        guard try query("""
            SELECT 1 FROM docs WHERE folder_path=? AND message_id=? AND session_id=? AND device_id=? AND agent=?
            AND body=? AND abs(sent_at-?)<0.00001 AND title=? AND project=?
            """, values) == [["1"]] else { throw Self.stale }
    }
}
