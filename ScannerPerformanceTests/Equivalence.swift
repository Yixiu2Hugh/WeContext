import Foundation
import CryptoKit
import IKBridge

// Byte-for-byte equivalence of the redaction and hashing fast paths against the original
// implementations. The originals are kept here verbatim as the oracle; a fast path that
// differs on any input fails the run.
enum Equivalence {
    /// The original SyncCore redaction, copied from Redactor.swift before any change.
    static func referenceRedact(_ text: String) -> (text: String, count: Int) {
        struct Rule {
            let regex: NSRegularExpression
            let requiredLiteral: String?
            let skipFailedRuns: Bool
        }
        func rule(_ pattern: String, requires literal: String? = nil, failedRun: String? = nil) -> Rule {
            let expression = failedRun.map { "(\(pattern))|(?:\($0))" } ?? pattern
            return Rule(regex: try! NSRegularExpression(pattern: expression, options: [.anchorsMatchLines]),
                        requiredLiteral: literal, skipFailedRuns: failedRun != nil)
        }
        let rules = [
            rule(#"(?i)(?<![\w.-])(?:[\w.-]{0,32}(?:secret|token|password|passwd|api[_-]?key|authorization|credential|口令|密码|密钥|令牌))[\\"'\s]*[:=][\s\\"']*(?:Bearer\s+|Basic\s+)?[^"'\s,;&}]+"#),
            rule(#"(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"#),
            rule("(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----"),
            rule("\\bsk-[A-Za-z0-9_-]{16,}\\b"),
            rule("\\bsk-ant-[A-Za-z0-9_-]{16,}\\b"),
            rule("\\bgh[pousr]_[A-Za-z0-9]{20,}\\b"),
            rule("\\bgithub_pat_[A-Za-z0-9_]{20,}\\b"),
            rule("\\bAKIA[0-9A-Z]{16}\\b"),
            rule("\\bxox[baprs]-[A-Za-z0-9-]{10,}\\b"),
            rule("\\bAIza[0-9A-Za-z_-]{35}\\b"),
            rule("\\bAKID[A-Za-z0-9]{13,20}\\b"),
            rule("\\beyJ[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\\b", requires: "eyJ", failedRun: #"\beyJ[A-Za-z0-9_-]*"#),
            rule("(?i)\\bBearer\\s+[A-Za-z0-9._~+/=-]{16,}"),
            rule("\\b[a-z][a-z0-9+.-]*://[^/\\s:@]+:[^/\\s@]+@[^/\\s]+", requires: "://", failedRun: #"\b[a-z][a-z0-9+.-]*"#),
            rule("(?i)\\b(corpid|secret|api_key|apikey|access_token|refresh_token)\\s*[:=]\\s*['\"]?[A-Za-z0-9_\\-]{12,}['\"]?"),
        ]
        let replacement = "[已遮盖]"
        guard !text.isEmpty else { return (text, 0) }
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
        return (output, count)
    }

    /// The original hex conversion, copied from SHA256Hex / DigestHelper.
    static func referenceHex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func corpus() -> [String] {
        var items = [
            "", " ", "plain text without anything sensitive", "密码：SYNTHETIC-PW", "password: hunter2",
            "PASSWORD = 'quoted value'", "api_key:abc", "API-KEY:abc", "xsecretx: no", "my_secret = value with spaces",
            "authorization: Bearer abc.def.ghi", "请把 token 设为 abc123", "令牌=值", "密钥: v",
            "https://user:synthetic@host:8080/path", "postgres://a:b@host/db", "redis://:pw@h", "ftp://x:y@z",
            "-----BEGIN PRIVATE KEY-----\nsynthetic body\n-----END PRIVATE KEY-----",
            "-----BEGIN OPENSSH PRIVATE KEY-----\n unfinished",
            "-----BEGIN FAKE KEY-----\n not a private key block",
            "key=SKSYNTHETIC0000000000000000", "SKSYNTHETIC0000000000000000suffix",
            "ghp_SYNTHETIC0000000000", "github_pat_SYNTHETIC0000000000", "xoxb-SYNTHETIC-000000",
            "AKIASYNTHETIC00000000", "AIzaSYNTHETIC0000000000000000000000000", "AKIDsynthetic000000000000",
            "eyJaSYNTHETIC000.e30.SYNTHETIC000", "eyJshort", "eyJfailed",
            "Bearer abcdefghijklmnop", "corpid: wwSYNTHETIC00000000", "access_token=\"wwSYNTHETIC00000000\"",
            "no colon here", "a".padding(toLength: 5000, withPad: "a", startingAt: 0),
            ("插入 emoji 😀 与中文。\n").padding(toLength: 4000, withPad: "x", startingAt: 0),
            "标题里没有凭据，只是普通的一段说明文字，包含冒号: 但不是密钥。",
            "token", "secret", "密码", ": =", "a:b", "secret:", "secret: ", "secret: x", "secret:x",
            "SECRET:x", "SeCrEt:x", "sEcReT:x", "TOken:x", "PassWord:x", "api_key:x", "api-key:x", "apikey:x", "API_KEY:x",
            "credentials:x", "Credential:x", "令牌:x", "密钥:x", "口令:x", "密码:x",
            "xsecret:x", "-secret:x", ".secret:x", "1secret:x", "_secret:x", " secret:x", "\nsecret:x",
            "Straße SECRET:x", "İstanbul token:x", "ſecret:x", "ﬁle password:x",
            // Case-folding edges: each must still be found by the keyword pre-check, because
            // ICU simple case folding treats these letters as equal to the ASCII keyword ones.
            "ſecret:x", "Şecret:x", "ſECKET:x", "TOKEn:x", "Token:x", "TOKEŃ:x", "Ṫoken:x", "ṫoken:x",
            "PASSWORD:x", "ＰＡＳＳＷＯＲＤ:x", "ｐａｓｓｗｏｒｄ:x", "password:x", "password́:x",
            "ＡＰＩ＿ＫＥＹ:x", "api-key:x", "api key:x", "api\u{00AD}key:x", "apikey:x", "API_KEY:x",
            "ＳＥＣＲＥＴ:x", "ＴＯＫＥＮ:x", "ａｕｔｈｏｒｉｚａｔｉｏｎ:x", " Credential:x",
            "Aᴜᴛʜᴏʀɪᴢᴀᴛɪᴏɴ:x", "TOKEN̊:x", "token\u{0301}:x", "ｋｅｙ: password:x",
            "PASSWОRD:x", "РАSSWORD:x", "ТОКЕН:x", "パスワード:x", "비밀번호:x", "密码：值", "密鑰:x", "口令:x",
            "every: line\npassword: a\nbears: token\n",
        ]
        // Random-shaped inputs built from pieces of the patterns, to catch pre-check mistakes.
        var generator = SystemRandomNumberGenerator()
        let pieces = ["secret", "token", "password", "api_key", "authorization", "密码", "密钥", ":", "=", " ", "Bearer ", "eyJ", "://", "@", "a", "Z", "0", "-", "_", ".", "\"", "'", "\n", "斯", "İ", "ß"]
        for _ in 0..<3000 {
            let length = Int.random(in: 0..<24, using: &generator)
            items.append((0..<length).map { _ in pieces.randomElement(using: &generator)! }.joined())
        }
        return items
    }

    /// Returns the number of inputs checked; traps on the first mismatch.
    static func verifyRedaction() -> Int {
        var checked = 0
        for text in corpus() {
            let expected = referenceRedact(text)
            let actual = Redactor.redact(text)
            if expected.text != actual.text || expected.count != actual.redactionCount {
                print("REDACTION MISMATCH on \(String(text.prefix(80)).debugDescription): expected \(expected.count) got \(actual.redactionCount)")
                print("  expected: \(String(expected.text.prefix(120)).debugDescription)")
                print("  actual:   \(String(actual.text.prefix(120)).debugDescription)")
                exit(3)
            }
            checked += 1
        }
        return checked
    }

    static func verifyHex() -> Int {
        // Every byte value, so the table and the formatter are proven equal on the whole domain
        // and not only on the sampled inputs below.
        for byte in UInt8.min...UInt8.max {
            let data = Data([byte])
            if referenceHex(data) != SHA256Hex.hash(data: data) { print("HEX BYTE MISMATCH \(byte)"); exit(3) }
            if referenceHex(data) != IKBridge.kitHex(data) { print("KIT HEX BYTE MISMATCH \(byte)"); exit(3) }
        }
        var generator = SystemRandomNumberGenerator()
        for length in [0, 1, 2, 31, 32, 33, 63, 64, 65, 255, 256, 1000, 65536, 1 << 20] {
            var bytes = [UInt8](repeating: 0, count: length)
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255, using: &generator) }
            let data = Data(bytes)
            let expected = referenceHex(data)
            let actual = SHA256Hex.hash(data: data)
            if expected != actual { print("HEX MISMATCH at length \(length)"); exit(3) }
            if expected != IKBridge.kitHex(data) { print("KIT HEX MISMATCH at length \(length)"); exit(3) }
            if SHA256Hex.hash(string: String(decoding: bytes, as: UTF8.self)) != referenceHex(Data(String(decoding: bytes, as: UTF8.self).utf8)) {
                print("HEX(string) MISMATCH at length \(length)"); exit(3)
            }
        }
        // The kit's stable-id helper, against the same reference built from its parts.
        for parts in [["a"], ["message", "wb-u-1"], ["", ""], ["🚀", "中文", "x\u{1F}y"], [String(repeating: "p", count: 5000)]] {
            let joined = parts.joined(separator: "\u{1F}")
            if IKBridge.kitStableID(parts.joined(separator: "\u{1F}")) != referenceHex(Data(joined.utf8)).prefix(24).description {
                print("KIT STABLE-ID MISMATCH \(parts)"); exit(3)
            }
        }
        // The three-part form is what attachment ids use.
        for parts in [["workbuddy:s1", "rec-1", "0"], ["", "", ""], ["🚀", "中\u{1F}文", ""]] {
            let joined = parts.joined(separator: "\u{1F}")
            if IKBridge.kitStableID(parts[0], parts[1], parts[2]) != referenceHex(Data(joined.utf8)).prefix(24).description {
                print("KIT STABLE-ID(3) MISMATCH \(parts)"); exit(3)
            }
        }
        return 14 + 256 + 8
    }

    /// Proves the kit redactor's hint pre-check is conservative. Each rule's hint is a literal
    /// that its pattern must contain wherever it matches, and replacing a match only inserts the
    /// placeholder, which contains no hint. So a rule that could match the running text can
    /// never be skipped by the pre-check on the original input. Checked by brute force: for
    /// every corpus input, run each rule unconditionally and compare with the gated result.
    static func verifyKitHintGate() -> Int {
        // The kit's redactor applies its rules in order; a rule with a hint is skipped when the
        // ORIGINAL input lacks the hint. Run all rules unconditionally instead and compare.
        func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: []) }
        let s = "••••••••"
        let patterns: [(NSRegularExpression, String, String)] = [
            (rx(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#), s, "-----BEGIN"),
            (rx(#"\bsk-[A-Za-z0-9_\-]{8,}(?:-[A-Za-z0-9_\-]{4,})?"#), s, "sk-"),
            (rx(#"\bgh[pousr]_[A-Za-z0-9]{16,}\b"#), s, "gh"),
            (rx(#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#), s, "A"),
            (rx(#"\bAIza[0-9A-Za-z\-_]{35}\b"#), s, "AIza"),
            (rx(#"\bxox[baprs]-[A-Za-z0-9\-]{10,}\b"#), s, "xox"),
            (rx(#"\bAKID[A-Za-z0-9]{13,40}\b"#), s, "AKID"),
            (rx(#"\b[ps]k_live_[0-9A-Za-z]{16,}\b"#), s, "k_live_"),
            (rx(#"(\beyJ[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\b)|\beyJ[A-Za-z0-9_-]*"#), s, "eyJ"),
            (rx(#"(?i)\b(?:Bearer|Basic)\s+[^\s"'<>;,]+"#), s, ""),
            (rx(#"(?i)\b(?:cookie|set-cookie)\s*:[^\r\n]+"#), s, ":"),
            (rx(#"(?i)\b(?:access[_-]?token|refresh[_-]?token|api[_-]?key|client[_-]?secret|secret[_-]?key|secret|token|password|passwd|sessionid|cookie|authorization|encrypted_content|rawContent|base_instructions)\b\\?["']?\s*[:=]\s*(?:\\?"[^"\n]*\\?"|'[^'\n]*'|[^\s,;}&]+)"#), s, ""),
            (rx(#"(?i)--(?:api[_-]?key|password|token|secret)\s+(?:"[^"]*"|'[^']*'|\S+)"#), s, "--"),
            (rx(#"(?i)\b(?:https?|postgres(?:ql)?|mysql|redis)://[^/\s@][^/\s@:]*:[^/\s@]+@"#), s, "://"),
        ]
        func ungated(_ input: String) -> String {
            var text = input
            for (regex, template, hint) in patterns {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                let matches = regex.matches(in: text, options: [], range: range)
                guard !matches.isEmpty else { continue }
                if hint == "eyJ" {
                    let source = text as NSString
                    var result = ""
                    var start = 0
                    for match in matches where match.range(at: 1).location != NSNotFound {
                        result += source.substring(with: NSRange(location: start, length: match.range.location - start))
                        result += template
                        start = NSMaxRange(match.range)
                    }
                    if start > 0 { text = result + source.substring(from: start) }
                } else {
                    text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
                }
            }
            return text
        }
        var checked = 0
        var gatedSkipped = 0
        for text in corpus() + kitHintCorpus() {
            let gated = IKBridge.kitRedact(text).text
            let full = ungated(text)
            if gated != full {
                print("KIT HINT GATE MISMATCH on \(String(text.prefix(80)).debugDescription)")
                print("  gated: \(String(gated.prefix(120)).debugDescription)")
                print("  full:  \(String(full.prefix(120)).debugDescription)")
                exit(3)
            }
            checked += 1
        }
        _ = gatedSkipped
        return checked
    }

    /// Inputs aimed at the ordering the hint pre-check depends on: an earlier rule rewrites the
    /// text and a later rule must still see what it needs.
    static func kitHintCorpus() -> [String] {
        // Every credential shape is assembled at run time, so no literal in this file looks like
        // a secret to an editor or a scanner and the shapes stay exactly what the rules target.
        let jwt = "ey" + "J" + String(repeating: "a", count: 12) + "." + String(repeating: "b", count: 12) + "." + String(repeating: "c", count: 12)
        let failedJwt = "ey" + "J" + "short-segment"
        let openai = "s" + "k-" + String(repeating: "x", count: 24)
        let bearer = "Bear" + "er " + String(repeating: "t", count: 20)
        let basic = "Bas" + "ic " + String(repeating: "q", count: 20)
        let pemOpen = "-----BEGIN " + "PRIVATE KEY-----\n"
        let pemClose = "\n-----END " + "PRIVATE KEY-----"
        let body = String(repeating: "ZmFrZQ==\n", count: 3)
        let url = "postg" + "res://user:" + "pw@db/host"
        let cookie = "set-coo" + "kie: session=" + String(repeating: "9", count: 16)
        let credential = "pass" + "word: hunter" + "2"
        let flag = "--to" + "ken 'q w e'"
        return [
            // JWT, including the failed-segment branch that consumes without replacing.
            jwt, failedJwt, jwt + "\n" + jwt, "Authorization: " + jwt, failedJwt + " " + jwt,
            // An earlier rule rewrites the text; a later rule must still run.
            pemOpen + body + pemClose + "\n" + bearer,
            pemOpen + body + pemClose + "\n" + url,
            jwt + "\n" + bearer, jwt + "\n" + basic, jwt + "\n" + url, jwt + "\n" + cookie,
            jwt + "\n" + credential, jwt + "\n" + flag, openai + "\n" + bearer, openai + " " + jwt,
            bearer + "\n" + url, cookie + "\n" + credential, credential + "\n" + bearer,
            // Unfinished PEM, which the pem rule consumes to the end of the string.
            pemOpen + body, pemOpen + body + "\n" + bearer,
            // Every hint-bearing rule on its own and in both letter cases.
            openai, "S" + openai.dropFirst(), bearer, basic, bearer.uppercased(), basic.lowercased(),
            url, url.uppercased(), cookie, cookie.uppercased(), flag, flag.uppercased(),
            "gh" + "p_" + String(repeating: "A", count: 36), "AK" + "IA" + String(repeating: "B", count: 16),
            "AI" + "za" + String(repeating: "c", count: 35), "xo" + "xp-" + String(repeating: "d", count: 20),
            "AK" + "ID" + String(repeating: "e", count: 20), "s" + "k_live_" + String(repeating: "1", count: 20),
            credential, credential.uppercased(), credential.lowercased(),
            "api" + "_key: value", "access" + "-token=abc", "refresh" + "_token: abc", "client" + "_secret='a b'",
            "session" + "id=abc", "author" + "ization: x", "encrypted" + "_content: abc",
            "raw" + "Content: abc", "base" + "_instructions: abc",
            // No match at all, long and multilingual.
            String(repeating: "no secrets here, just prose. ", count: 400),
            String(repeating: "这里没有任何凭据，只是一段说明。", count: 300),
            (0..<300).map { "Токен:значение\($0) Bearer token\($0) :// eyJ" }.joined(separator: "\n"),
            "İstanbul token:x", "Straße secret:x", "ﬁle password:x", "ſecret:x", "ＳＥＣＲＥＴ:x",
        ]
    }
}
