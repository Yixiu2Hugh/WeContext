import Foundation
import CSQLite

public struct SearchHit: Sendable, Hashable, Identifiable {
    public var id: String { "\(sessionID)#\(messageID)" }
    public var sessionID: String
    public var messageID: String
    public var deviceID: String
    public var agent: AgentKind
    public var title: String
    public var snippet: String
    public var sentAt: Date?
    public var isBodyAvailable: Bool
    public var folderPath: String
}

public struct SearchQuery: Sendable, Hashable {
    public var text: String
    public var deviceID: String?
    public var agent: AgentKind?
    public var project: String?
    public var from: Date?
    public var to: Date?

    public init(text: String, deviceID: String? = nil, agent: AgentKind? = nil, project: String? = nil,
                from: Date? = nil, to: Date? = nil) {
        self.text = text
        self.deviceID = deviceID
        self.agent = agent
        self.project = project
        self.from = from
        self.to = to
    }
}

public final class SearchIndex: @unchecked Sendable {
    private var db: OpaquePointer?
    private var readDB: OpaquePointer?
    private let reads = DispatchQueue(label: "com.wshoto.ai-conversation-sync.search.read")
    private let queue = DispatchQueue(label: "com.wshoto.ai-conversation-sync.search")
    let fileURL: URL

    public init(url: URL) throws {
        self.fileURL = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let handle { sqlite3_close(handle) }
            throw SearchIndexError.openFailed(message)
        }
        db = handle
        sqlite3_busy_timeout(handle, 3000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=NORMAL")
        try execute("""
            CREATE TABLE IF NOT EXISTS docs (
                session_id TEXT NOT NULL,
                message_id TEXT NOT NULL,
                device_id TEXT NOT NULL,
                agent TEXT NOT NULL,
                title TEXT NOT NULL,
                project TEXT,
                body TEXT NOT NULL,
                sent_at REAL,
                folder_path TEXT NOT NULL,
                PRIMARY KEY (folder_path, message_id)
            )
            """)
        try execute("CREATE TABLE IF NOT EXISTS indexed_paths(path TEXT PRIMARY KEY, stamp TEXT NOT NULL)")
        try execute("CREATE INDEX IF NOT EXISTS docs_device ON docs(device_id)")
        try execute("CREATE INDEX IF NOT EXISTS docs_agent ON docs(agent)")
        try execute("CREATE INDEX IF NOT EXISTS docs_sent ON docs(sent_at)")
        try execute("CREATE VIRTUAL TABLE IF NOT EXISTS docs_fts USING fts5(body, title, project, content='docs', content_rowid='rowid', tokenize='trigram')")
        try execute("CREATE TRIGGER IF NOT EXISTS docs_ai AFTER INSERT ON docs BEGIN INSERT INTO docs_fts(rowid, body, title, project) VALUES (new.rowid, new.body, new.title, new.project); END")
        try execute("CREATE TRIGGER IF NOT EXISTS docs_ad AFTER DELETE ON docs BEGIN INSERT INTO docs_fts(docs_fts, rowid, body, title, project) VALUES('delete', old.rowid, old.body, old.title, old.project); END")
        try execute("CREATE TRIGGER IF NOT EXISTS docs_au AFTER UPDATE ON docs BEGIN INSERT INTO docs_fts(docs_fts, rowid, body, title, project) VALUES('delete', old.rowid, old.body, old.title, old.project); INSERT INTO docs_fts(rowid, body, title, project) VALUES (new.rowid, new.body, new.title, new.project); END")
        guard sqlite3_open_v2(url.path, &readDB, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw SearchIndexError.openFailed("无法打开只读连接")
        }
    }

    deinit {
        if let readDB { sqlite3_close(readDB) }
        if let db { sqlite3_close(db) }
    }

    public func replace(session original: ArchivedSession, deviceID: String, folderPath: String) throws {
        try replaceVisible(TranscriptVisibility.filtered(original), deviceID: deviceID, folderPath: folderPath, stamp: "")
    }

    func stamps() throws -> [String:String] {
        try reads.sync {
            var result = [String:String]()
            try query("SELECT path,stamp FROM indexed_paths", []) { row in
                if let path = row[0], let stamp = row[1] { result[path] = stamp }
            }
            return result
        }
    }

    func replaceVisible(_ session: ArchivedSession, deviceID: String, folderPath: String, stamp: String) throws {
        try queue.sync { () -> Void in
            try execute("BEGIN")
            do {
                try execute("DELETE FROM docs WHERE folder_path = ?1", [.text(folderPath)])
                // One statement per replacement. Every column is rebound on each iteration.
                let insert = try prepare("INSERT INTO docs(session_id, message_id, device_id, agent, title, project, body, sent_at, folder_path) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)")
                defer { sqlite3_finalize(insert) }
                let projectText = session.projectName ?? session.originProjectPath ?? ""
                for (position, message) in session.messages.enumerated() {
                    let body = message.attachments.isEmpty ? message.text
                        : ([message.text] + message.attachments.map(\.name)).joined(separator: "\n")
                    let sentAtValue: SQLiteValue = message.sentAt.map { .real($0.timeIntervalSince1970) } ?? .real(-1)
                    let row: [SQLiteValue] = [
                        .text(session.id), .text(message.id), .text(deviceID), .text(session.source.rawValue),
                        .text(position == 0 ? session.title : ""), .text(position == 0 ? projectText : ""), .text(body), sentAtValue, .text(folderPath),
                    ]
                    try bind(row, to: insert)
                    guard sqlite3_step(insert) == SQLITE_DONE, sqlite3_reset(insert) == SQLITE_OK else {
                        throw SearchIndexError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                    }
                }
                try execute("INSERT OR REPLACE INTO indexed_paths VALUES(?,?)", [.text(folderPath), .text(stamp)])
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    func removeFolder(_ path: String) throws {
        try queue.sync {
            try execute("DELETE FROM docs WHERE folder_path = ?1", [.text(path)])
            try execute("DELETE FROM indexed_paths WHERE path = ?1", [.text(path)])
        }
    }

    public func remove(sessionID: String) throws {
        let statement = "DELETE FROM docs WHERE session_id = ?1"
        let params: [SQLiteValue] = [.text(sessionID)]
        try queue.sync { () -> Void in
            try execute("DELETE FROM indexed_paths WHERE path IN (SELECT folder_path FROM docs WHERE session_id = ?1)", params)
            try execute(statement, params)
        }
    }

    public func search(_ query: SearchQuery, limit: Int = 200) throws -> [SearchHit] {
        try search(query, limit: limit, cancellation: nil)
    }

    /// The operation only cancels its own read. Never interrupt the writer or a later query.
    public func search(_ query: SearchQuery, limit: Int, cancellation: Operation?) throws -> [SearchHit] {
        try reads.sync { () -> [SearchHit] in
            if cancellation?.isCancelled == true { throw CancellationError() }
            guard LocalStateStore.readable(fileURL.deletingLastPathComponent()) else { throw StorageError.libraryChanged }
            let trimmed = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Only rows published by the filtered writer in the same transaction are searchable.
            var clauses = ["folder_path IN (SELECT path FROM indexed_paths)"]
            var params: [SQLiteValue] = []
            if trimmed.count >= 3 {
                clauses.append("docs.rowid IN (SELECT rowid FROM docs_fts WHERE docs_fts MATCH ?)")
                params.append(.text(Self.escapeFTS(trimmed)))
            } else if !trimmed.isEmpty {
                clauses.append("(body || ' ' || title || ' ' || project) LIKE ? ESCAPE '\\'")
                params.append(.text("%" + Self.escapeLike(trimmed) + "%"))
            }
            if let deviceID = query.deviceID { clauses.append("device_id = ?"); params.append(.text(deviceID)) }
            if let agent = query.agent { clauses.append("agent = ?"); params.append(.text(agent.rawValue)) }
            if let project = query.project { clauses.append("project = ?"); params.append(.text(project)) }
            if let from = query.from { clauses.append("sent_at >= ?"); params.append(.real(from.timeIntervalSince1970)) }
            if let to = query.to { clauses.append("sent_at <= ?"); params.append(.real(to.timeIntervalSince1970)) }
            let sql = "SELECT session_id, message_id, device_id, agent, title, body, sent_at, folder_path FROM docs"
                + (clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND "))
                + " ORDER BY sent_at DESC LIMIT \(max(1, min(limit, 1000)))"
            // Build snippets as we step. Holding up to 1,000 full bodies at once is expensive.
            var hits = [SearchHit]()
            try self.query(sql, params, cancellation: cancellation) { row in
                hits.append(SearchHit(
                    sessionID: row[0] ?? "",
                    messageID: row[1] ?? "",
                    deviceID: row[2] ?? "",
                    agent: AgentKind(rawValue: row[3] ?? "") ?? .codex,
                    title: row[4] ?? "",
                    snippet: Self.snippet(of: row[5] ?? "", around: trimmed),
                    sentAt: row[6].flatMap(Double.init).flatMap { $0 < 0 ? nil : Date(timeIntervalSince1970: $0) },
                    isBodyAvailable: true,
                    folderPath: row[7] ?? ""
                ))
            }
            guard LocalStateStore.readable(fileURL.deletingLastPathComponent()) else { throw StorageError.libraryChanged }
            return hits
        }
    }

    // MARK: SQLite plumbing

    private enum SQLiteValue: ExpressibleByStringLiteral {
        case text(String)
        case real(Double)

        init(stringLiteral value: String) { self = .text(value) }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SearchIndexError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        return statement
    }

    private func execute(_ sql: String, _ params: [SQLiteValue] = []) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(params, to: statement)
        let rc = sqlite3_step(statement)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw SearchIndexError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // Called only on reads. A LIKE scan can run to completion without returning a single row.
    private func query(_ sql: String, _ params: [SQLiteValue], cancellation: Operation? = nil,
                       consume: ([String?]) -> Void) throws {
        let db = readDB
        if let cancellation {
            sqlite3_progress_handler(db, 4096, { context in
                guard let context else { return 1 }
                return Unmanaged<Operation>.fromOpaque(context).takeUnretainedValue().isCancelled ? 1 : 0
            }, Unmanaged.passUnretained(cancellation).toOpaque())
        }
        defer {
            if let cancellation {
                sqlite3_progress_handler(db, 0, nil, nil)
                withExtendedLifetime(cancellation) {}
            }
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SearchIndexError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        try bind(params, to: statement)
        let count = Int(sqlite3_column_count(statement))
        while true {
            let rc = sqlite3_step(statement)
            if cancellation?.isCancelled == true { throw CancellationError() }
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SearchIndexError.sqlFailed(String(cString: sqlite3_errmsg(db))) }
            var row: [String?] = []
            for column in 0..<count {
                if sqlite3_column_type(statement, Int32(column)) == SQLITE_NULL {
                    row.append(nil)
                } else if let text = sqlite3_column_text(statement, Int32(column)) {
                    row.append(String(cString: text))
                } else {
                    row.append(nil)
                }
            }
            consume(row)
        }
    }

    private func bind(_ params: [SQLiteValue], to statement: OpaquePointer?) throws {
        for (index, value) in params.enumerated() {
            let position = Int32(index + 1)
            let rc: Int32
            switch value {
            case .text(let text):
                rc = sqlite3_bind_text(statement, position, text, -1, Self.sqliteTransient)
            case .real(let number):
                rc = sqlite3_bind_double(statement, position, number)
            }
            guard rc == SQLITE_OK else {
                throw SearchIndexError.sqlFailed(String(cString: sqlite3_errstr(rc)))
            }
        }
    }

    /// `SQLITE_TRANSIENT` is a C cast macro that Swift cannot import; this is the same constant.
    private static var sqliteTransient: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    private static func escapeFTS(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func escapeLike(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func snippet(of body: String, around needle: String, radius: Int = 60) -> String {
        let flattened = body.replacingOccurrences(of: "\n", with: " ")
        guard let range = flattened.range(of: needle, options: .caseInsensitive) else {
            return String(flattened.prefix(radius * 2))
        }
        let start = flattened.index(range.lowerBound, offsetBy: -radius, limitedBy: flattened.startIndex) ?? flattened.startIndex
        let end = flattened.index(range.upperBound, offsetBy: radius, limitedBy: flattened.endIndex) ?? flattened.endIndex
        return (start > flattened.startIndex ? "…" : "") + flattened[start..<end] + (end < flattened.endIndex ? "…" : "")
    }
}

public enum SearchIndexError: Error, LocalizedError {
    case openFailed(String)
    case sqlFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let reason): return "无法打开搜索索引：\(reason)"
        case .sqlFailed(let reason): return "搜索失败：\(reason)"
        }
    }
}
