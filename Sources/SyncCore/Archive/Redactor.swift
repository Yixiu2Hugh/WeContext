import Foundation

/// Detects common credential shapes in visible text and tool output before anything is written to the library.
/// ImporterKit already applies its own pass; this is a second, independent safety net that also covers
/// text we generate ourselves (HANDOFF quotes, search index).
public enum Redactor {
    private struct Rule {
        let label: String
        let regex: NSRegularExpression
        let requiredLiteral: String?
        let skipFailedRuns: Bool
    }

    private static let rules: [Rule] = {
        func rule(_ label: String, _ pattern: String, requires literal: String? = nil, failedRun: String? = nil) -> Rule {
            // A later start within the same scheme or JWT first segment can only
            // shorten it, never change the delimiter or repair its suffix. Consume
            // a failed run once, without replacing it. Keep the next segment eligible.
            let expression = failedRun.map { "(\(pattern))|(?:\($0))" } ?? pattern
            return Rule(label: label, regex: try! NSRegularExpression(pattern: expression, options: [.anchorsMatchLines]),
                        requiredLiteral: literal, skipFailedRuns: failedRun != nil)
        }
        return [
            rule("credentials", #"(?i)(?<![\w.-])(?:[\w.-]{0,32}(?:secret|token|password|passwd|api[_-]?key|authorization|credential|口令|密码|密钥|令牌))[\\"'\s]*[:=][\s\\"']*(?:Bearer\s+|Basic\s+)?[^"'\s,;&}]+"#),
            rule("pem", #"(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"#),
            rule("private-key", "(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----"),
            rule("openai-key", "\\bsk-[A-Za-z0-9_-]{16,}\\b"),
            rule("anthropic-key", "\\bsk-ant-[A-Za-z0-9_-]{16,}\\b"),
            rule("github-token", "\\bgh[pousr]_[A-Za-z0-9]{20,}\\b"),
            rule("github-pat", "\\bgithub_pat_[A-Za-z0-9_]{20,}\\b"),
            rule("aws-access-key", "\\bAKIA[0-9A-Z]{16}\\b"),
            rule("slack-token", "\\bxox[baprs]-[A-Za-z0-9-]{10,}\\b"),
            rule("google-api-key", "\\bAIza[0-9A-Za-z_-]{35}\\b"),
            rule("tencent-secret-id", "\\bAKID[A-Za-z0-9]{13,20}\\b"),
            rule("jwt", "\\beyJ[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\\b", requires: "eyJ", failedRun: #"\beyJ[A-Za-z0-9_-]*"#),
            rule("bearer", "(?i)\\bBearer\\s+[A-Za-z0-9._~+/=-]{16,}"),
            rule("basic-auth-url", "\\b[a-z][a-z0-9+.-]*://[^/\\s:@]+:[^/\\s@]+@[^/\\s]+", requires: "://", failedRun: #"\b[a-z][a-z0-9+.-]*"#),
            rule("wecom-api-key", "(?i)\\b(corpid|secret|api_key|apikey|access_token|refresh_token)\\s*[:=]\\s*['\"]?[A-Za-z0-9_\\-]{12,}['\"]?"),
        ]
    }()

    public struct Result: Sendable, Hashable {
        public var text: String
        public var redactionCount: Int
    }

    /// The text the redactor puts in place of what it masks. The archive layer tells a
    /// redaction mark an archive keeps as its origin from any other text by it. Internal to
    /// the module: no production code outside SyncCore reads it, and a release shows nothing
    /// of what a redaction mark looks like.
    static let replacement = "[已遮盖]"

    public static func redact(_ text: String) -> Result {
        guard !text.isEmpty else { return Result(text: text, redactionCount: 0) }
        var output = text
        var count = 0
        for rule in rules {
            if let literal = rule.requiredLiteral, output.range(of: literal, options: .literal) == nil { continue }
            let range = NSRange(location: 0, length: output.utf16.count)
            var matches = [NSTextCheckingResult]()
            rule.regex.enumerateMatches(in: output, range: range) { match, _, _ in
                guard let match, !rule.skipFailedRuns || match.range(at: 1).location != NSNotFound else { return }
                matches.append(match)
            }
            guard !matches.isEmpty else { continue }
            var mutable = output
            for match in matches.reversed() {
                guard let swiftRange = Range(match.range, in: mutable) else { continue }
                mutable.replaceSubrange(swiftRange, with: replacement)
                count += 1
            }
            output = mutable
        }
        return Result(text: output, redactionCount: count)
    }

    /// File-name heuristics for attachments that should wait for explicit confirmation.
    public static func isSensitiveAttachmentName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        let sensitiveNames = [".db", ".sqlite", ".p8", ".cer", ".env", "credentials", "credential", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
                              ".pem", ".p12", ".pfx", ".key", ".keystore", "secrets", "token", "auth.json",
                              "config.toml", ".netrc", ".npmrc", ".htpasswd", "wallet", "private"]
        if lowered == ".env" || lowered.hasPrefix(".env.") || lowered.hasSuffix("/.env") { return true }
        return sensitiveNames.contains { lowered.contains($0) }
    }

    public static func isSensitivePath(_ path: String) -> Bool {
        let lowered = path.lowercased()
        let name = (lowered as NSString).lastPathComponent
        return isSensitiveAttachmentName(name)
    }
}
