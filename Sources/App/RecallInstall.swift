import Foundation
import Darwin
import CryptoKit
import SyncCore

enum RecallError: Error, Equatable {
    case unsafe, conflict, rollback, tomlSyntax(Int), mcpConflict, tomlEncoding, customHome
}

/// Only fixed user-level targets. All mutations are relative to pinned, checked directories.
struct RecallInstall {
    let client: AgentKind
    private let home = FileManager.default.homeDirectoryForCurrentUser
    var local: Bool { client == .codex || client == .workbuddy }
    var config: String { client == .codex ? ".codex/config.toml" : ".workbuddy/mcp.json" }
    var skill: String { (client == .codex ? ".agents" : ".workbuddy") + "/skills/wecontext-recall/SKILL.md" }
    func path(_ relative: String) -> String { home.appendingPathComponent(relative).path }

    private final class Target {
        var dir: Int32 = -1
        let name: String
        let directory: String
        private var created = [(Int32, String)]()
        private static let tag = "com.wshoto.wecontext.v2"
        struct Snapshot: Equatable {
            let data: Data
            let receipt: String
            let inode: ino_t
        }

        init(_ home: URL, _ relative: String, create: Bool) throws {
            var parts = relative.components(separatedBy: "/")
            name = parts.removeLast()
            directory = home.path + "/" + parts.joined(separator: "/")
            let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            dir = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            try validate()
            for part in parts {
                var next = openat(dir, part, flags)
                if next < 0 && errno == ENOENT && create {
                    guard mkdirat(dir, part, 0o700) == 0 else { throw RecallError.unsafe }
                    created.append((dup(dir), part))
                    next = openat(dir, part, flags)
                }
                close(dir)
                dir = next
                try validate()
            }
        }

        deinit {
            close(dir)
            for (parent, part) in created.reversed() {
                unlinkat(parent, part, AT_REMOVEDIR)
                close(parent)
            }
        }

        private func validate() throws {
            var s = stat()
            guard dir >= 0, fstat(dir, &s) == 0, s.st_uid == geteuid(),
                  s.st_mode & 0o022 == 0 else { throw RecallError.unsafe }
        }

        func checkSkillDirectory() throws {
            guard let stream = fdopendir(dup(dir)) else { throw RecallError.unsafe }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw RecallError.unsafe }
                    break
                }
                let filename = withUnsafePointer(to: &entry.pointee.d_name) {
                    String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                guard [".", "..", name].contains(filename) else { throw RecallError.conflict }
            }
        }

        func read() throws -> Snapshot? {
            let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 && errno == ENOENT { return nil }
            guard fd >= 0 else { throw RecallError.unsafe }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var s = stat()
            guard fstat(fd, &s) == 0, s.st_uid == geteuid(), s.st_nlink == 1,
                  s.st_mode & S_IFMT == S_IFREG, s.st_mode & 0o7022 == 0, s.st_mode & 0o600 == 0o600,
                  s.st_size <= 524288 else { throw RecallError.unsafe }
            let data = try file.read(upToCount: 524289) ?? Data()
            guard data.count == s.st_size else { throw RecallError.unsafe }
            var bytes = [UInt8](repeating: 0, count: 160)
            let n = fgetxattr(fd, Self.tag, &bytes, bytes.count, 0, 0)
            let receipt = n > 0 ? String(decoding: bytes.prefix(n), as: UTF8.self) : ""
            return Snapshot(data: data, receipt: receipt, inode: s.st_ino)
        }

        func replace(_ data: Data?, receipt: String = "", expected: Snapshot?) throws {
            let tmp = ".wecontext-" + UUID().uuidString
            if let data {
                let fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw RecallError.unsafe }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                do {
                    try file.write(contentsOf: data)
                    if !receipt.isEmpty {
                        guard fsetxattr(fd, Self.tag, receipt, receipt.utf8.count, 0, 0) == 0 else { throw RecallError.unsafe }
                    }
                    try file.synchronize()
                    try file.close()
                } catch {
                    unlinkat(dir, tmp, 0)
                    throw error
                }
            }
            defer { if data != nil { unlinkat(dir, tmp, 0) } }
            let fresh = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY)
            defer { close(fresh) }
            var a = stat(), b = stat()
            try validate()
            guard fresh >= 0, fstat(fresh, &a) == 0, fstat(dir, &b) == 0,
                  a.st_dev == b.st_dev, a.st_ino == b.st_ino, try read() == expected else { throw RecallError.conflict }
            let result = data == nil ? unlinkat(dir, name, 0)
                : renameatx_np(dir, tmp, dir, name, expected == nil ? UInt32(RENAME_EXCL) : 0)
            guard result == 0 else { throw RecallError.unsafe }
        }
    }

    private func digest(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    func installed() -> Bool {
        guard local, let file = try? Target(home, skill, create: false).read() else { return false }
        return file.data == RecallPayload.markdown
    }

    private func checkConfig() throws {
        guard local else { throw RecallError.unsafe }
        if client == .codex, let value = ProcessInfo.processInfo.environment["CODEX_HOME"],
           !value.isEmpty && value != path(".codex") { throw RecallError.customHome }
    }

    /// Preflight both files before asking for a new credential. Publish config last.
    /// Resolve the endpoint after grant so preflight does not need to start a listener.
    func install(endpoint: @autoclosure () -> String, grant: (() throws -> String)?) throws {
        guard local else { throw RecallError.unsafe }
        let target = try Target(home, skill, create: true)
        try target.checkSkillDirectory()
        let existing = try target.read()
        guard existing == nil || existing?.data == RecallPayload.markdown else { throw RecallError.conflict }
        var configTarget: Target?
        var old: Target.Snapshot?
        var insertion: Insertion?
        if grant != nil {
            try checkConfig()
            let file = try Target(home, config, create: true)
            old = try file.read()
            guard old?.receipt.isEmpty != false else { throw RecallError.conflict }
            insertion = try plan(old?.data)
            configTarget = file
        }
        let md = RecallPayload.markdown
        if existing == nil { try target.replace(md, receipt: digest(md), expected: nil) }
        do {
            if let grant, let file = configTarget, let plan = insertion {
                let token = try grant()
                var entry = try plan.field.value(endpoint: endpoint(), token: token)
                if plan.field == .json && old != nil { entry = String(entry.dropFirst().dropLast()) }
                let original = old?.data ?? Data()
                var data = original
                let chunk = Data((plan.prefix + entry).utf8)
                data.insert(contentsOf: chunk, at: plan.offset)
                guard data.count <= 524288, try target.read()?.data == md else { throw RecallError.conflict }
                let receipt = "\(digest(data)):\(plan.offset):\(chunk.count):\(old == nil ? 1 : 0)"
                try file.replace(data, receipt: receipt, expected: old)
            }
        } catch {
            if existing == nil {
                do { try remove(skillOnly: true) } catch { throw RecallError.rollback }
            }
            throw error
        }
    }

    func remove(skillOnly: Bool) throws {
        guard local else { throw RecallError.unsafe }
        if !skillOnly { try checkConfig() }
        let file = try Target(home, skillOnly ? skill : config, create: false)
        guard let old = try file.read() else { throw RecallError.conflict }
        if skillOnly {
            guard old.data == RecallPayload.markdown, old.receipt == digest(old.data) else { throw RecallError.conflict }
            try file.replace(nil, expected: old)
        } else {
            let fields = old.receipt.components(separatedBy: ":")
            guard fields.count == 4, fields[0] == digest(old.data),
                  let offset = Int(fields[1]), let count = Int(fields[2]), offset >= 0,
                  offset <= old.data.count, count > 0, count <= old.data.count - offset else { throw RecallError.conflict }
            var restored = old.data
            restored.removeSubrange(offset..<(offset + count))
            try file.replace(fields[3] == "1" ? nil : restored, expected: old)
        }
    }

    private struct Insertion {
        let field: MemoryField
        let offset: Int
        let prefix: String
    }

    // Accept a conservative subset. Never reserialize any user-authored bytes.
    private func plan(_ source: Data?) throws -> Insertion {
        guard let source else { return Insertion(field: client == .codex ? .toml : .json, offset: 0, prefix: "") }
        guard let text = String(data: source, encoding: .utf8) else {
            throw client == .codex ? RecallError.tomlEncoding : RecallError.conflict
        }
        if client == .codex {
            var config = CodexConfig(text)
            try config.validate()
            return Insertion(field: .toml, offset: source.count, prefix: "\n")
        }
        if text.range(of: #"^[ \t\r\n]*\{[ \t\r\n]*\}[ \t\r\n]*$"#, options: .regularExpression) != nil,
           let close = text.firstIndex(of: "}") {
            return Insertion(field: .json, offset: text[..<close].utf8.count, prefix: "")
        }
        guard let root = try JSONSerialization.jsonObject(with: source) as? [String: Any],
              root.count == 1, let servers = root["mcpServers"] as? [String: Any],
              !servers.keys.contains(where: { $0.lowercased() == "wecontext" }),
              let start = text.range(of: #"^\s*\{\s*"mcpServers"\s*:\s*\{"#, options: .regularExpression)
        else { throw RecallError.conflict }
        // Foundation tolerates duplicate keys and trailing commas. Reject both.
        let scanner = try NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*"\s*:?|[{}]|,\s*[\]}]"#)
        var stack = [Set<String>]()
        for match in scanner.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { throw RecallError.conflict }
            let token = text[range]
            if token == "{" { stack.append([]) }
            else if token == "}" { guard stack.popLast() != nil else { throw RecallError.conflict } }
            else if token.first == "," { throw RecallError.conflict }
            else if token.last == ":" {
                guard !stack.isEmpty, !token.contains("\\"),
                      stack[stack.count - 1].insert(String(token.dropFirst().prefix { $0 != "\"" })).inserted
                else { throw RecallError.conflict }
            }
        }
        guard stack.isEmpty, let end = text.lastIndex(of: "}"),
              let close = text[..<end].lastIndex(of: "}"), close >= start.upperBound else { throw RecallError.conflict }
        return Insertion(field: .entry, offset: text[..<close].utf8.count, prefix: servers.isEmpty ? "" : ",")
    }
}

/// Read-only TOML subset. Track definitions by decoded component, never by
/// joining strings (dots inside quoted keys are data). No user text in errors.
private struct CodexConfig {
    private final class Node {
        enum Kind { case implicit, table, dotted, value, sequence }
        var kind: Kind
        var children = [String: Node]()
        init(_ kind: Kind) { self.kind = kind }
    }
    private let root = Node(.table)
    private let bytes: [UInt8]
    private var i = 0
    private var line = 1
    private var invalid: RecallError { .tomlSyntax(line) }
    init(_ source: String) {
        bytes = Array(source.replacingOccurrences(of: "\r\n", with: "\n").utf8)
    }
    private var current: UInt8? { i < bytes.count ? bytes[i] : nil }
    private mutating func eat(_ byte: UInt8) -> Bool {
        guard current == byte else { return false }
        i += 1
        if byte == 10 { line += 1 }
        return true
    }
    private mutating func space() {
        while eat(32) || eat(9) {}
    }
    private mutating func trivia() {
        repeat {
            space()
            if eat(35) { while current != nil && current != 10 { i += 1 } }
        } while eat(10)
    }
    private mutating func quoted() throws -> String {
        let start = i
        guard let q = current, q == 34 || q == 39 else { throw invalid }
        i += 1
        while let b = current, b != 10 {
            if eat(q) { return String(decoding: bytes[(start + 1)..<(i - 1)], as: UTF8.self) }
            if q == 34 && eat(92) {
                guard let code = current else { throw invalid }
                if code == 117 || code == 85 {
                    let end = i + (code == 117 ? 5 : 9)
                    guard end <= bytes.count,
                          bytes[(i+1)..<end].allSatisfy({ $0.isHexDigitASCII }),
                          let n = UInt32(String(decoding: bytes[(i+1)..<end], as: UTF8.self), radix: 16),
                          Unicode.Scalar(n) != nil else { throw invalid }
                    i = end
                    continue
                }
                guard [34,92,98,102,110,114,116].contains(code) else { throw invalid }
            }
            i += 1
        }
        throw invalid
    }
    private mutating func key() throws -> [String] {
        var parts = [String]()
        repeat {
            space()
            let part: String
            if current == 34 || current == 39 {
                part = try quoted()
                // Refuse escaped aliases in keys, even in unrelated tables.
                guard !part.contains("\\") else { throw invalid }
            } else {
                let start = i
                while let b = current, (48...57).contains(b) || (65...90).contains(b)
                        || (97...122).contains(b) || b == 45 || b == 95 { i += 1 }
                guard i > start else { throw invalid }
                part = String(decoding: bytes[start..<i], as: UTF8.self)
            }
            guard parts.count < 64 else { throw invalid }
            parts.append(part)
            space()
        } while eat(46)
        return parts
    }

    private func define(_ parts: [String], in parent: Node, as kind: Node.Kind) throws -> Node {
        var node = parent
        for (index, name) in parts.enumerated() {
            let last = index == parts.count - 1
            let wanted: Node.Kind = last ? kind : (kind == .value ? .dotted : .implicit)
            if node === root && name.lowercased() == "mcp_servers" {
                guard name == "mcp_servers", wanted != .value, wanted != .sequence else { throw RecallError.mcpConflict }
            }
            if node === root.children["mcp_servers"], name.lowercased().hasPrefix("wecontext") {
                throw RecallError.mcpConflict
            }
            if let existing = node.children[name] {
                if last {
                    if kind == .sequence && existing.kind == .sequence {
                        existing.children.removeAll()
                    } else if kind == .table && existing.kind == .implicit {
                        existing.kind = .table
                    } else { throw invalid }
                } else {
                    guard existing.kind != .value else { throw invalid }
                    if wanted == .dotted {
                        guard existing.kind == .implicit || existing.kind == .dotted else { throw invalid }
                        existing.kind = .dotted
                    }
                }
                node = existing
            } else {
                let child = Node(wanted)
                node.children[name] = child
                node = child
            }
        }
        return node
    }

    private mutating func assignment(_ table: Node, depth: Int) throws {
        let parts = try key()
        guard eat(61) else { throw invalid }
        _ = try define(parts, in: table, as: .value)
        try value(depth)
    }
    private mutating func value(_ depth: Int) throws {
        guard depth < 48 else { throw invalid }
        space()
        if current == 34 || current == 39 {
            _ = try quoted()
        } else if eat(91) {
            trivia()
            while !eat(93) {
                try value(depth + 1)
                trivia()
                if eat(93) { return }
                guard eat(44) else { throw invalid }
                trivia()
            }
        } else if eat(123) {
            let inline = Node(.table)
            space()
            if eat(125) { return }
            repeat {
                try assignment(inline, depth: depth + 1)
                space()
            } while eat(44)
            guard eat(125) else { throw invalid }
        } else {
            let start = i
            while let b = current, ![9,10,32,35,44,93,125].contains(b) { i += 1 }
            let token = String(decoding: bytes[start..<i], as: UTF8.self)
            if token == "true" || token == "false" { return }
            guard token.range(of: #"^[+-]?(0|[1-9][0-9]*)\z"#, options: .regularExpression) != nil,
                  Int64(token) != nil else { throw invalid }
        }
    }
    mutating func validate() throws {
        guard !bytes.contains(where: { ($0 < 32 && $0 != 9 && $0 != 10) || $0 == 127 })
        else { throw RecallError.tomlEncoding }
        var table = root
        trivia()
        while current != nil {
            if eat(91) {
                let array = eat(91)
                let parts = try key()
                guard eat(93), !array || (eat(93) && parts == ["skills", "config"]) else { throw invalid }
                if parts.first == "projects" && parts.count > 1 {
                    guard parts.count == 2, parts[1].hasPrefix("/"),
                          !parts[1].split(separator: "/").contains("..") else { throw invalid }
                }
                table = try define(parts, in: root, as: array ? .sequence : .table)
            } else {
                try assignment(table, depth: 0)
            }
            space()
            guard current == nil || current == 10 || current == 35 else { throw invalid }
            trivia()
        }
    }
}

private extension UInt8 {
    var isHexDigitASCII: Bool { (48...57).contains(self) || (65...70).contains(self) || (97...102).contains(self) }
}
