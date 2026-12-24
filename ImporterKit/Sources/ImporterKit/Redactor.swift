import Foundation

/// Masks common credential patterns in message and tool-output text before it is
/// handed to the archive layer. Automatic detection is best-effort; callers
/// should still tell users it can miss things.
public struct Redactor: Sendable {
    public init() {}

    private static let placeholder = "••••••••"

    private static let patterns: [(NSRegularExpression, String, String)] = {
        func rx(_ p: String) -> NSRegularExpression {
            guard let r = try? NSRegularExpression(pattern: p, options: []) else {
                preconditionFailure("invalid redaction pattern")
            }
            return r
        }
        let s = placeholder
        let list: [(NSRegularExpression, String, String)] = [
            // Private key blocks (PEM): OPENSSH, RSA, EC, PKCS#8, encrypted.
            (rx(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#), s, "-----BEGIN"),
            // OpenAI-style sk- keys (with optional project/org segment).
            (rx(#"\bsk-[A-Za-z0-9_\-]{8,}(?:-[A-Za-z0-9_\-]{4,})?"#), s, "sk-"),
            // GitHub tokens (classic, fine-grained, app, refresh).
            (rx(#"\bgh[pousr]_[A-Za-z0-9]{16,}\b"#), s, "gh"),
            // AWS access key ids.
            (rx(#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#), s, "A"),
            // Google API keys.
            (rx(#"\bAIza[0-9A-Za-z\-_]{35}\b"#), s, "AIza"),
            // Slack tokens.
            (rx(#"\bxox[baprs]-[A-Za-z0-9\-]{10,}\b"#), s, "xox"),
            // Tencent Cloud SecretId (AKID...).
            (rx(#"\bAKID[A-Za-z0-9]{13,40}\b"#), s, "AKID"),
            // Stripe keys.
            (rx(#"\b[ps]k_live_[0-9A-Za-z]{16,}\b"#), s, "k_live_"),
            // JWT (three base64url segments).
            (rx(#"(\beyJ[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\b)|\beyJ[A-Za-z0-9_-]*"#), s, "eyJ"),
            (rx(#"(?i)\b(?:Bearer|Basic)\s+[^\s"'<>;,]+"#), s, ""),
            (rx(#"(?i)\b(?:cookie|set-cookie)\s*:[^\r\n]+"#), s, ":"),
            (rx(#"(?i)\b(?:access[_-]?token|refresh[_-]?token|api[_-]?key|client[_-]?secret|secret[_-]?key|secret|token|password|passwd|sessionid|cookie|authorization|encrypted_content|rawContent|base_instructions)\b\\?["']?\s*[:=]\s*(?:\\?"[^"\n]*\\?"|'[^'\n]*'|[^\s,;}&]+)"#), s, ""),
            (rx(#"(?i)--(?:api[_-]?key|password|token|secret)\s+(?:"[^"]*"|'[^']*'|\S+)"#), s, "--"),
            (rx(#"(?i)\b(?:https?|postgres(?:ql)?|mysql|redis)://[^/\s@][^/\s@:]*:[^/\s@]+@"#), s, "://"),
        ]
        return list
    }()

    public func redact(_ input: String) -> (text: String, count: Int) {
        var text = input
        var count = 0
        for (regex, template, hint) in Self.patterns {
            // Cheap pre-check: a regex only runs when its literal hint is present.
            guard hint.isEmpty || input.contains(hint) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            let matches = regex.matches(in: text, options: [], range: range)
            guard !matches.isEmpty else { continue }
            if hint == "eyJ" {
                // Only group 1 is sensitive. The other branch consumes a failed
                // first segment once, so nested prefixes cannot rescan its tail.
                let source = text as NSString
                var result = ""
                var start = 0
                for match in matches where match.range(at: 1).location != NSNotFound {
                    result += source.substring(with: NSRange(location: start, length: match.range.location - start))
                    result += template
                    start = NSMaxRange(match.range)
                    count += 1
                }
                if start > 0 { text = result + source.substring(from: start) }
                continue
            }
            count += matches.count
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
        }
        return (text, count)
    }
}

/// True when a file name or path looks like a credential store that must never be archived.
public enum SensitivePath {
    private static let names: Set<String> = [
        "auth.json", "credentials", "credentials.json", ".env", ".env.local", ".env.production",
        ".netrc", ".npmrc", ".pypirc", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
        ".git-credentials", ".htpasswd", "secrets.yaml", "secrets.yml", "secrets.json",
        "token.json", "tokens.json", "access_token.json", "refresh_token.json",
        ".neodata_token", "config.toml", "settings.json", "keychain", ".ssh",
    ]
    private static let extensions: Set<String> = ["pem", "key", "p12", "pfx", "keystore", "jks"]

    public static func isUnsafe(path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let lowerName = url.lastPathComponent.lowercased()
        if lowerName.hasPrefix(".env.") || names.contains(lowerName) { return true }
        let ext = url.pathExtension.lowercased()
        if extensions.contains(ext) { return true }
        let lower = path.lowercased()
        return lower.contains("/.ssh/") || lower.contains("/.secrets/") || lower.contains("/credentials/")
            || lower.contains("/.aws/") || lower.contains("/.gnupg/") || lower.contains("/keychain/") || lower.contains("/auth/")
    }
}
