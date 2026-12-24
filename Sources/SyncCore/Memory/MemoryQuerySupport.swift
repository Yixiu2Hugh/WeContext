import Foundation
import CoreFoundation

struct MemoryArguments {
    enum Order: String { case recent, relevant }

    let tool: MemoryToolDefinition
    var query = ""
    var limit = 20
    var agent: AgentKind?
    var device: String?
    var project: String?
    var role: MessageRole?
    var from: Date?
    var to: Date?
    private(set) var exclusiveEnd = false
    static let beijing = TimeZone(secondsFromGMT: 8 * 3600)!
    var order = Order.recent
    var reference: String?
    var before = 2
    var after = 2

    static let maxQueryLength = 500
    static let maxLimit = 50

    init(tool: MemoryToolDefinition, arguments: [String: Any]) throws {
        self.tool = tool
        let allowed: Set<String>
        switch tool {
        case .searchConversations: allowed = ["query", "limit", "agent", "device", "project", "role", "from", "to", "order"]
        case .getContext: allowed = ["reference", "before", "after"]
        case .recentActivity: allowed = ["query", "limit", "agent", "device", "project", "role", "from", "to"]
        case .searchArtifacts: allowed = ["query", "limit", "agent", "device", "project", "from", "to"]
        }
        for case let value as String in arguments.values {
            guard value.utf8.count <= 2000, !value.contains("\0") else { throw Self.typeError("string") }
        }
        for key in arguments.keys where !allowed.contains(key) {
            throw MemoryToolError.invalidParameters("参数 \(key) 不受支持。")
        }
        if let value = arguments["query"] {
            guard let text = value as? String else { throw MemoryToolError.invalidParameters("query 必须是字符串。") }
            query = text
        }
        if tool == .searchConversations || tool == .searchArtifacts || arguments["query"] != nil {
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MemoryToolError.invalidParameters("query 不能为空。")
            }
        }
        guard !query.contains("\0"), query.utf8.count <= 2000, query.unicodeScalars.count <= Self.maxQueryLength, terms.count <= 16 else {
            throw MemoryToolError.invalidParameters("query 过长，最多 \(Self.maxQueryLength) 个字符。")
        }
        if let value = arguments["limit"] {
            guard let number = Self.integer(value) else { throw Self.typeError("limit") }
            guard (1...Self.maxLimit).contains(number) else { throw MemoryToolError.invalidParameters("limit 须在 1 到 \(Self.maxLimit) 之间。") }
            limit = number
        }
        if let value = arguments["agent"] {
            guard let text = value as? String, let kind = AgentKind(rawValue: text) else { throw Self.typeError("agent") }
            agent = kind
        }
        if let value = arguments["role"] {
            guard let text = value as? String, let kind = MessageRole(rawValue: text) else { throw Self.typeError("role") }
            role = kind
        }
        if let value = arguments["order"] {
            guard let text = value as? String, let kind = Order(rawValue: text) else { throw Self.typeError("order") }
            order = kind
        }
        if let value = arguments["device"] {
            guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.unicodeScalars.count <= 120 else { throw Self.typeError("device") }
            device = text
        }
        if let value = arguments["project"] {
            guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.unicodeScalars.count <= 200 else { throw Self.typeError("project") }
            project = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let value = arguments["from"] { from = try Self.date(value, "from") }
        if let value = arguments["to"] {
            to = try Self.date(value, "to")
            exclusiveEnd = (value as? String)?.count == 10
        }
        if let from, let to, from > to || (exclusiveEnd && from == to) { throw MemoryToolError.invalidParameters("from 不能晚于 to。") }
        if let value = arguments["reference"] {
            guard let text = value as? String, !text.isEmpty, text.count <= 400 else { throw Self.typeError("reference") }
            reference = text
        }
        if tool == .getContext {
            guard let reference, reference.range(of: #"\Awm1\.[0-9a-f]{64}\.[0-9]{1,5}\.(?:[0-9]{1,6}\.)?[0-9a-f]{64}\z"#, options: .regularExpression) != nil else { throw MemoryToolError.invalidParameters("引用格式无效。") }
        }
        for name in ["before", "after"] {
            if let value = arguments[name] {
                guard let number = Self.integer(value), (0...10).contains(number) else { throw Self.typeError(name) }
                if name == "before" { before = number } else { after = number }
            }
        }
    }


    var terms: [String] {
        let parts = query.components(separatedBy: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "，、；,;")))
            .filter { !$0.isEmpty }
        return parts.isEmpty && !query.isEmpty ? [query] : parts
    }

    private static func integer(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              "sSiIlLqQ".contains(String(cString: number.objCType)) else { return nil }
        return Int(number.stringValue)
    }

    private static func typeError(_ name: String) -> MemoryToolError {
        .invalidParameters("参数 \(name) 类型或取值无效。")
    }

    private static func date(_ value: Any, _ name: String) throws -> Date {
        guard let text = value as? String, text.count <= 40, text.range(of: #"\A\d{4}-\d\d-\d\d(?:T\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d))?\z"#, options: .regularExpression) != nil else { throw typeError(name) }
        if text.count == 10 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = Self.beijing
            formatter.calendar = calendar
            formatter.timeZone = Self.beijing
            formatter.dateFormat = "yyyy-MM-dd"
            guard let day = formatter.date(from: text), formatter.string(from: day) == text else { throw typeError(name) }
            if name == "to" {
                guard let end = calendar.date(byAdding: .day, value: 1, to: day) else { throw typeError(name) }
                return end
            }
            return day
        }
        let formatter = ISO8601DateFormatter()
        if text.contains(".") { formatter.formatOptions.insert(.withFractionalSeconds) }
        guard let date = formatter.date(from: text) else { throw typeError(name) }
        return date
    }
}

enum MemoryRedactor {
    // Match complete credentials before computing snippet windows or reference offsets.
    private static let quoted = #"(?:"(?:\\.|[^"\\])*+(?:"|\z)|'(?:\\.|[^'\\])*+(?:'|\z)|\x60[^\x60]*+(?:\x60|\z))"#
    private static let atom = #"[^\s"'\x60,;，；。！？、<>}\]]+"#
    private static let field = #"(?<![a-z0-9])(?:(?:api|private|auth|access|secret|signing|encryption)[ _-]?key(?:[ _-]?id)?|(?:(?:app|client|api|access[ _-]?key)[ _-]?)?secret|(?:(?:access|refresh|auth|id|session|api)[ _-]?)?token|password|passwd|pwd|credentials?|session[ _-]?id|authorization|(?:set-)?cookie)|口令|密码|密钥|秘钥|令牌|凭据|验证码|私钥"#
    private static let separator = #"["'\x60]?\h*(?:[:=：]|是|为)\s*"#
    private static let value = #"(?:\#(quoted)|\#(atom))"#
    private static let cookiePair = #"[\w.-]+=\#(value)?"#
    private static let rules = [
        #"(?s)<(?:system[_-]?[a-z]*|developer[_-]?[a-z]*|environment_context|instructions|tool|function_call|permissions instructions|skills_instructions|user_instructions|subagent_notification)\b.*"#,
        #"(?s)-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----.*?(?:-----END \1-----|\z)"#,
        #"(?<=://)[^/\s?#@]+@"#,
        // Query parameters end at &, while ordinary passwords may contain it.
        #"(?<=[?&])(?:\#(field)|key|sig|signature)=[^&\s#"'，；。]+"#,
        #"(?:\#(field))\\"\h*:\h*\\".*?(?:\\"|$)"#,
        #"(?<![a-z0-9])(?:set-)?cookie\#(separator)(?:\#(cookiePair)(?:;\h*\#(cookiePair))*|\#(value))"#,
        #"(?<![a-z0-9])authorization\#(separator)(?:basic|bearer|token)\h+\#(value)"#,
        #"(?<![a-z0-9])basic\h+(?:[a-z0-9+/]{6,}={1,2}|[a-z0-9+/]{12,})"#,
        #"(?<![a-z0-9])bearer(?:\h+|\#(separator))\#(value)"#,
        #"(?:\#(field))\#(separator)\#(value)"#,
        #"(?<![a-z0-9])(?:api[ _-]?key|password|passwd|access[ _-]?token|client[ _-]?secret|--token|--secret|口令|密码|密钥|秘钥|令牌|私钥)\h+(?:\#(quoted)|[a-z0-9_./+=~-]{6,})"#,
        #"(?<![a-z0-9])(?:sk-|ASIA(?=[A-Z0-9]{16})|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|AKID|AIza|eyJ|glpat-|sk_live_|sk_test_|npm_)[a-z0-9_+=.~/-]{4,}"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    static func clean(_ text: String) -> String {
        guard text.utf8.count <= 262144 else { return "[超长内容已省略]" }
        let normalized = text.replacingOccurrences(of: #"[\x{200B}-\x{200F}\x{FEFF}]"#, with: "", options: .regularExpression)
        return rules.reduce(normalized) { value, rule in
            rule.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "[已遮盖]")
        }
    }

    static func clip(_ text: String, _ limit: Int, around term: String? = nil) -> String {
        let scalars = text.unicodeScalars
        let hit = term.flatMap { text.range(of: $0, options: .caseInsensitive)?.lowerBound } ?? text.startIndex
        let start = scalars.index(hit, offsetBy: -60, limitedBy: scalars.startIndex) ?? scalars.startIndex
        let end = scalars.index(start, offsetBy: limit, limitedBy: scalars.endIndex) ?? scalars.endIndex
        return (start == scalars.startIndex ? "" : "…") + String(scalars[start..<end]) + (end == scalars.endIndex ? "" : "…")
    }
}
