import Foundation
import SQLite3

public struct WorkBuddyMetadataStore: Sendable {
    public struct Row: Sendable, Equatable {
        public var id: String
        public var cwd: String?
        public var title: String?
        public var customTitle: String?
        public var status: String?
        public var createdAt: Date?
        public var updatedAt: Date?
        public var deletedAt: Date?
        public var model: String?
        public var isBackgroundAutomation: Bool
        public var sourceMode: String?
        public var projectID: String?
    }

    private let databaseURL: URL

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    public static func defaultURL(home: URL) -> URL {
        home.appendingPathComponent(".workbuddy/workbuddy.db", isDirectory: false)
    }

    public func loadSessions() throws -> [String: Row] {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [:] }
        guard ImporterKit.isLocal(databaseURL) else { throw ImportError.fileMissing(databaseURL) }
        let wal = URL(fileURLWithPath: databaseURL.path + "-wal")
        guard FileManager.default.fileExists(atPath: wal.path) else {
            return try openAndRead(url: databaseURL, immutable: true)
        }
        guard ImporterKit.isLocal(wal) else { throw ImportError.fileMissing(wal) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("importerkit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let copy = tempDir.appendingPathComponent("workbuddy.db")
        try FileManager.default.copyItem(at: databaseURL, to: copy)
        try FileManager.default.copyItem(at: wal, to: URL(fileURLWithPath: copy.path + "-wal"))
        return try openAndRead(url: copy, immutable: false)
    }

    private func openAndRead(url: URL, immutable: Bool) throws -> [String: Row] {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        var uri = url.absoluteString + "?mode=ro"
        if immutable { uri += "&immutable=1" }
        let rc = sqlite3_open_v2(uri, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db)
            throw ImportError.unreadable(url, message)
        }
        defer { sqlite3_close(db) }

        var schema: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(sessions)", -1, &schema, nil) == SQLITE_OK else {
            throw ImportError.unreadable(url, "读取元数据结构失败")
        }
        defer { sqlite3_finalize(schema) }
        var columns = Set<String>()
        while sqlite3_step(schema) == SQLITE_ROW {
            if let name = sqlite3_column_text(schema, 1) { columns.insert(String(cString: name)) }
        }
        guard columns.contains("id"), columns.contains("deleted_at") else {
            throw ImportError.unreadable(url, "无法判定会话或删除状态")
        }
        let wanted = ["id", "cwd", "title", "custom_title", "status", "created_at", "updated_at", "deleted_at",
                      "model", "is_background_automation", "source_mode", "project_id"]
        let sql = "SELECT " + wanted.map { columns.contains($0) ? $0 : "NULL" }.joined(separator: ",") + " FROM sessions"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ImportError.unreadable(url, String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }

        var rows: [String: Row] = [:]
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw ImportError.unreadable(url, "SQLite step \(step)") }
            func text(_ i: Int32) -> String? {
                guard let c = sqlite3_column_text(statement, i) else { return nil }
                return String(cString: c)
            }
            func date(_ i: Int32) -> Date? {
                guard sqlite3_column_type(statement, i) != SQLITE_NULL else { return nil }
                let ms = sqlite3_column_int64(statement, i)
                return Date(timeIntervalSince1970: Double(ms) / 1000)
            }
            guard let id = text(0) else { continue }
            rows[id] = Row(
                id: id,
                cwd: text(1),
                title: text(2),
                customTitle: text(3),
                status: text(4),
                createdAt: date(5),
                updatedAt: date(6),
                deletedAt: date(7),
                model: text(8),
                isBackgroundAutomation: sqlite3_column_int(statement, 9) == 1,
                sourceMode: text(10),
                projectID: text(11)
            )
        }
        return rows
    }
}
