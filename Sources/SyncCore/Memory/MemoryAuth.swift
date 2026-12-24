import Foundation
import CryptoKit
import Darwin

enum MemoryFailure: String, LocalizedError {
    case storage = "本机授权记录不安全、损坏或无法保存。服务已关闭，请检查权限并确认撤销成功后再启用。"
    case occupied = "本机 MCP 端口已被占用。"
    case socket = "无法启动本机 MCP 监听。"
    case directory = "本机缓存目录不可用。"
    var errorDescription: String? { rawValue }
}

struct MemoryAuth {
    typealias Records = [AgentKind: Data]
    let root: URL
    private let file = "grants.v1"

    static func issue() -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
            .base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func digest(_ token: String) -> Data {
        Data(SHA256.hash(data: Data(token.utf8)))
    }

    private func directory(create: Bool) throws -> Int32 {
        guard root.isFileURL, root.host?.isEmpty != false, root.path.hasPrefix("/"),
              !root.path.utf8.contains(0), root.pathComponents.count > 1 else { throw MemoryFailure.storage }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = open("/", flags)
        guard parent >= 0 else { throw MemoryFailure.storage }
        do {
            for part in root.pathComponents.dropFirst() {
                guard part != ".", part != "..", !part.contains("/") else { throw MemoryFailure.storage }
                var next = openat(parent, part, flags)
                if next < 0 && errno == ENOENT {
                    if !create { close(parent); return -1 }
                    guard mkdirat(parent, part, 0o700) == 0 || errno == EEXIST else { throw MemoryFailure.storage }
                    next = openat(parent, part, flags)
                }
                guard next >= 0 else { throw MemoryFailure.storage }
                close(parent)
                parent = next
                var info = stat()
                guard fstat(parent, &info) == 0, info.st_uid == geteuid() || info.st_uid == 0,
                      info.st_mode & 0o022 == 0 || info.st_mode & 0o1000 != 0 else { throw MemoryFailure.storage }
            }
            var info = stat()
            guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700,
                  flock(parent, (create ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else { throw MemoryFailure.storage }
            return parent
        } catch {
            close(parent)
            throw error
        }
    }

    private func encoded(_ records: Records) -> Data {
        var data = Data("MCP1".utf8)
        for client in [AgentKind.workbuddy, .codex, .doubao, .doubaoWork] {
            data.append(records[client] ?? Data(count: 32))
        }
        data.append(contentsOf: SHA256.hash(data: data))
        return data
    }

    func load() throws -> Records {
        let parent = try directory(create: false)
        if parent < 0 { return [:] }
        defer { close(parent) }
        return try readRecords(parent)
    }

    private func readRecords(_ parent: Int32) throws -> Records {
        let handle = openat(parent, file, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if handle < 0 && errno == ENOENT { return [:] }
        guard handle >= 0 else { throw MemoryFailure.storage }
        defer { close(handle) }
        var info = stat()
        var bytes = Data(count: 164)
        guard fstat(handle, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600,
              info.st_size == bytes.count,
              bytes.withUnsafeMutableBytes({ read(handle, $0.baseAddress, $0.count) }) == 164 else {
            throw MemoryFailure.storage
        }
        var records = Records()
        for (index, client) in [AgentKind.workbuddy, .codex, .doubao, .doubaoWork].enumerated() {
            let start = 4 + index * 32
            let hash = bytes.subdata(in: start..<(start + 32))
            if hash != Data(count: 32) { records[client] = hash }
        }
        guard Set(records.values).count == records.count, encoded(records) == bytes else { throw MemoryFailure.storage }
        return records
    }

    func save(_ records: Records, replacing previous: Records) throws {
        let parent = try directory(create: true)
        defer { close(parent) }
        guard try readRecords(parent) == previous else { throw MemoryFailure.storage }
        let name = UUID().uuidString
        let handle = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard handle >= 0 else { throw MemoryFailure.storage }
        defer { close(handle); unlinkat(parent, name, 0) }
        let bytes = encoded(records)
        guard bytes.withUnsafeBytes({ write(handle, $0.baseAddress, $0.count) }) == bytes.count,
              fsync(handle) == 0, renameat(parent, name, parent, file) == 0,
              try readRecords(parent) == records else { throw MemoryFailure.storage }
    }
}
