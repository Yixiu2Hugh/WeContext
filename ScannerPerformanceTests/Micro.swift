import Foundation
import ImporterKit
import CryptoKit
import IKBridge

// Inner costs of the parse and convert stages, measured on the same synthetic sources the
// scenario run uses. Run with SCANNER_PERF_MICRO=1.
//
// The kit's redactor and digest helpers are internal, so they are reached through IKBridge
// (a separate @testable module). A - B1 also holds the builder's own work (ids, emit, attachment
// checks); section `inner` splits that further.
enum Micro {
    static var totals = [String: Double]()
    static var counts = [String: Int]()

    static func time<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let start = DispatchTime.now()
        defer {
            totals[name, default: 0] += Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
            counts[name, default: 0] += 1
        }
        return try body()
    }

    static func hexSlow(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hexFast(_ data: Data) -> String {
        let table: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8](); out.reserveCapacity(64)
        for byte in SHA256.hash(data: data) { out.append(table[Int(byte >> 4)]); out.append(table[Int(byte & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }

    static func run(home: URL) throws {
        let list = ImporterKit.scanSources(home: home, options: ScanOptions(includeDeleted: true, includeBackgroundAutomations: true))
        if ProcessInfo.processInfo.environment["SCANNER_PERF_MICRO_SECTION"] == "inner" { try inner(home: home, list: list); return }
        var parsedAll = [ParsedSession]()
        for item in list {
            let parsed = try time("A  parse.total") {
                try ImporterKit.readSession(item, contextText: TranscriptVisibility.userText)
            }
            parsedAll.append(parsed)
            // Reading the file and building the JSON tree, with none of the builder's work.
            if !item.segments.isEmpty {
                for url in item.segments where url.pathExtension == "jsonl" {
                    let data = try Data(contentsOf: url)
                    try time("B1 read+decode (doubao)") {
                        for bytes in data.split(separator: 10) where bytes.last != 10 { _ = try? JSONDecoder().decode(JSONValue.self, from: bytes) }
                    }
                }
            } else {
                try time("B1 read+decode (jsonl)") {
                    try TranscriptLineReader(url: item.fileURL).readLines { line in
                        if !line.isPartial { _ = try? JSONDecoder().decode(JSONValue.self, from: line.data) }
                    }
                }
            }
        }
        for parsed in parsedAll {
            for event in parsed.events {
                switch event {
                case .message(let message):
                    let text = message.text
                    _ = time("C1 userText") { TranscriptVisibility.userText(text) }
                    _ = time("C3 redact SyncCore") { Redactor.redact(text) }
                case .toolCall(let tool):
                    _ = time("C4 redact SyncCore (tools)") { Redactor.redact(tool.arguments ?? ""); Redactor.redact(tool.output ?? "") }
                case .fileChange(let change):
                    _ = time("C5 redact SyncCore (changes)") { Redactor.redact(change.diff ?? ""); Redactor.redact(change.content ?? "") }
                default: break
                }
            }
            _ = time("D1 event-id sha256 (format hex)") { for event in parsed.events { _ = hexSlow(Data(event.id.utf8)) } }
            _ = time("D2 event-id sha256 (table hex)") { for event in parsed.events { _ = hexFast(Data(event.id.utf8)) } }
        }
        // Copies of the SyncCore rule patterns (read-only measurement; the source is untouched).
        let sample = parsedAll.flatMap { $0.events.flatMap { event -> [String] in
            switch event {
            case .message(let message): return [message.text]
            case .toolCall(let tool): return [tool.arguments ?? "", tool.output ?? ""]
            default: return []
            }
        } }.joined(separator: "\n")
        let rules: [(String, String, String?)] = [
            ("credentials", #"(?i)(?<![\w.-])(?:[\w.-]{0,32}(?:secret|token|password|passwd|api[_-]?key|authorization|credential|口令|密码|密钥|令牌))[\\"'\s]*[:=][\s\\"']*(?:Bearer\s+|Basic\s+)?[^"'\s,;&}]+"#, nil),
            ("pem", #"(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"#, nil),
            ("openai-key", #"\bsk-[A-Za-z0-9_-]{16,}\b"#, nil),
            ("jwt", #"\beyJ[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\b"#, "eyJ"),
            ("bearer", #"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{16,}"#, nil),
            ("basic-auth-url", #"\b[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s@]+@[^/\s]+"#, "://"),
            ("wecom-api-key", #"(?i)\b(corpid|secret|api_key|apikey|access_token|refresh_token)\s*[:=]\s*['\"]?[A-Za-z0-9_\-]{12,}['\"]?"#, nil),
        ]
        for (name, pattern, literal) in rules {
            let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            _ = time("E  rule " + name) {
                if let literal, !sample.contains(literal) { return 0 }
                return regex.matches(in: sample, range: NSRange(sample.startIndex..., in: sample)).count
            }
        }
        print("MICRO sessions=\(list.count) events=\(parsedAll.reduce(0) { $0 + $1.events.count }) chars=\(sample.count)")
        let total = totals["A  parse.total"] ?? 1
        for name in totals.keys.sorted() {
            let padded = name.padding(toLength: max(name.count, 30), withPad: " ", startingAt: 0)
            print("  " + padded + String(format: " %8.3fs  %5.1f%% of parse  calls=%d", totals[name]!, totals[name]! / total * 100, counts[name] ?? 0))
        }
    }

    /// Costs inside ImporterKit's own builder, on the same lines the scenario run reads. The
    /// kit's redactor and digest helpers are internal, so they are reached through IKBridge
    /// (a separate module compiled with @testable); the kit source is untouched.
    static func inner(home: URL, list: [SourceSnapshot]) throws {
        var textChars = 0, textCount = 0
        var recordIDs = 0
        var lines = 0
        var sampleTexts = [String]()
        for item in list {
            let reader = TranscriptLineReader(url: item.fileURL)
            try reader.readLines { line in
                lines += 1
                guard let root = try? JSONDecoder().decode(JSONValue.self, from: line.data) else { return }
                let codex = item.source == .codex
                let payload = codex ? root["payload"] : root
                let native = (payload["type"].stringValue == "item_completed" ? payload["item"] : payload)["id"].stringValue
                if native == nil { recordIDs += 1 }
                if !codex, root["type"].stringValue == "message" {
                    for part in root["content"].arrayValue ?? [] where part["type"].stringValue == "input_text" || part["type"].stringValue == "output_text" {
                        if let text = part.stringValue ?? part["text"].stringValue { sampleTexts.append(text) }
                    }
                }
            }
        }
        for text in sampleTexts { textChars += text.utf16.count; textCount += 1 }
        // A copy of the kit's pattern list (verified against the source), timed rule by rule the
        // way `redact` runs them. The total is cross-checked against the real kit redactor.
        func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: []) }
        let s = "••••••••"
        let patterns: [(NSRegularExpression, String, String, String)] = [
            (rx(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#), s, "-----BEGIN", "pem"),
            (rx(#"\bsk-[A-Za-z0-9_\-]{8,}(?:-[A-Za-z0-9_\-]{4,})?"#), s, "sk-", "openai"),
            (rx(#"\bgh[pousr]_[A-Za-z0-9]{16,}\b"#), s, "gh", "github"),
            (rx(#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#), s, "A", "aws"),
            (rx(#"\bAIza[0-9A-Za-z\-_]{35}\b"#), s, "AIza", "google"),
            (rx(#"\bxox[baprs]-[A-Za-z0-9\-]{10,}\b"#), s, "xox", "slack"),
            (rx(#"\bAKID[A-Za-z0-9]{13,40}\b"#), s, "AKID", "tencent"),
            (rx(#"\b[ps]k_live_[0-9A-Za-z]{16,}\b"#), s, "k_live_", "stripe"),
            (rx(#"(\beyJ[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\b)|\beyJ[A-Za-z0-9_-]*"#), s, "eyJ", "jwt"),
            (rx(#"(?i)\b(?:Bearer|Basic)\s+[^\s"'<>;,]+"#), s, "", "bearer/basic"),
            (rx(#"(?i)\b(?:cookie|set-cookie)\s*:[^\r\n]+"#), s, ":", "cookie"),
            (rx(#"(?i)\b(?:access[_-]?token|refresh[_-]?token|api[_-]?key|client[_-]?secret|secret[_-]?key|secret|token|password|passwd|sessionid|cookie|authorization|encrypted_content|rawContent|base_instructions)\b\\?["']?\s*[:=]\s*(?:\\?"[^"\n]*\\?"|'[^'\n]*'|[^\s,;}&]+)"#), s, "", "credentials"),
            (rx(#"(?i)--(?:api[_-]?key|password|token|secret)\s+(?:"[^"]*"|'[^']*'|\S+)"#), s, "--", "cli-flag"),
            (rx(#"(?i)\b(?:https?|postgres(?:ql)?|mysql|redis)://[^/\s@][^/\s@:]*:[^/\s@]+@"#), s, "://", "basic-url"),
        ]
        for (regex, template, hint, name) in patterns {
            var candidates = 0
            _ = time("F  IK rule " + name) {
                for text in sampleTexts {
                    guard hint.isEmpty || text.contains(hint) else { continue }
                    candidates += 1
                    let range = NSRange(text.startIndex..<text.endIndex, in: text)
                    let matches = regex.matches(in: text, options: [], range: range)
                    if !matches.isEmpty, hint != "eyJ" { _ = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template) }
                }
            }
            counts["F  IK rule " + name] = candidates
        }
        _ = time("F0 IK redact whole (real kit, via bridge)") { for text in sampleTexts { _ = IKBridge.kitRedact(text) } }
        var isoStamps = [String]()
        for item in list {
            let reader = TranscriptLineReader(url: item.fileURL)
            try reader.readLines { line in
                if let root = try? JSONDecoder().decode(JSONValue.self, from: line.data),
                   let stamp = root["timestamp"].stringValue { isoStamps.append(stamp) }
            }
        }
        func tableHex(_ data: Data) -> String {
            let table: [UInt8] = Array("0123456789abcdef".utf8)
            var out = [UInt8](); out.reserveCapacity(64)
            for byte in SHA256.hash(data: data) { out.append(table[Int(byte >> 4)]); out.append(table[Int(byte & 15)]) }
            return String(decoding: out, as: UTF8.self)
        }
        var lineData = [Data]()
        for item in list.prefix(50) {
            try TranscriptLineReader(url: item.fileURL).readLines { line in if !line.isPartial { lineData.append(line.data) } }
        }
        let repeats = max(1, list.count / 50)
        _ = time("G1 recordID hex(whole line), kit DigestHelper.hex") {
            for _ in 0..<repeats { for data in lineData { _ = IKBridge.kitHex(data) } }
        }
        _ = time("G2 recordID hex(whole line), table hex") {
            for _ in 0..<repeats { for data in lineData { _ = tableHex(data) } }
        }
        let plain = "message:wb-u-1"
        _ = time("G3 stableID(event.id), kit DigestHelper.stableID") {
            for _ in 0..<(lines * 2) { _ = IKBridge.kitStableID(plain) }
        }
        _ = time("G4 stableID(event.id) table hex") {
            for _ in 0..<(lines * 2) { _ = tableHex(Data(plain.utf8)) }
        }
        let perCall: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
        _ = time("H  ISO8601.date(from:) fresh formatter") {
            for stamp in isoStamps { _ = perCall.date(from: stamp) }
        }
        let fractional: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
        let plainFormatter: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f }()
        _ = time("H2 ISO8601.date(from:) shared formatters") {
            for stamp in isoStamps { _ = fractional.date(from: stamp) ?? plainFormatter.date(from: stamp) }
        }
        let sharedDecoder = JSONDecoder()
        _ = try time("J  JSONValue decode, fresh JSONDecoder per line") {
            for item in list {
                try TranscriptLineReader(url: item.fileURL).readLines { line in
                    if !line.isPartial { _ = try? JSONDecoder().decode(JSONValue.self, from: line.data) }
                }
            }
        }
        _ = try time("J2 JSONValue decode, one shared decoder") {
            for item in list {
                try TranscriptLineReader(url: item.fileURL).readLines { line in
                    if !line.isPartial { _ = try? sharedDecoder.decode(JSONValue.self, from: line.data) }
                }
            }
        }
        _ = try time("J3 JSONDecoder() construction only, per line") {
            for _ in 0..<lines { _ = JSONDecoder() }
        }
        _ = try time("K  JSONDecoder -> [String: Any] bridge (JSONSerialization)") {
            for item in list {
                try TranscriptLineReader(url: item.fileURL).readLines { line in
                    if !line.isPartial { _ = try? JSONSerialization.jsonObject(with: line.data) }
                }
            }
        }
        print("INNER sessions=\(list.count) lines=\(lines) textMsgs=\(textCount) textUTF16Chars=\(textChars) recordIDLines=\(recordIDs)")
        let total = totals["J  JSONValue decode, fresh JSONDecoder per line"] ?? 1
        for name in totals.keys.sorted() {
            let padded = name.padding(toLength: max(name.count, 44), withPad: " ", startingAt: 0)
            print("  " + padded + String(format: " %8.3fs  calls=%d", totals[name]!, counts[name] ?? 0))
        }
        print("  (J = \(String(format: "%.3f", total))s is the shared read+decode reference)")
    }
}
