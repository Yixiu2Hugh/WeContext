import Foundation

/// Only table cells interpret serialized breaks. Keep the conversation source untouched.
enum ReadingTable {
    // Earlier alternatives shield literal ranges from both pipe and break handling.
    private static let tokens = try! NSRegularExpression(pattern: [
        #"(?<!\x60)(\x60++)[^\n]*?(?<!\x60)\1(?!\x60)"#,
        #"(?i:(?<![a-z0-9+.-])[a-z][a-z0-9+.-]*://[^\s|<>()\x60]+)"#,
        #"(?:[A-Za-z]:\\|\\\\|\.\.?\\|~\\)[^\s|<\x60]*"#,
        #"\\[|\x60]"#,
        #"\|"#,
        #"(?i:(?:<|&(?:amp;)?(?:lt|#0*60|#x0*3c);)\s*br\s*/?\s*(?:>|&(?:amp;)?(?:gt|#0*62|#x0*3e);))"#,
        #"&(?:#0*10|#[xX]0*[aA]|NewLine);"#,
        #"\\(?:r\\)?n"#
    ].joined(separator: "|"))

    // Markdown consumes escaped backslashes. Quote those pairs for display only,
    // leaving code spans and the parsed cell value intact.
    static func markdown(_ cell: String) -> String {
        guard cell.contains(#"\\"#) else { return cell }
        let source = cell as NSString
        var result = ""
        var start = 0
        for match in tokens.matches(in: cell, range: NSRange(location: 0, length: source.length)) {
            guard match.range(at: 1).location == NSNotFound else { continue }
            let value = source.substring(with: match.range)
            guard value.contains(#"\\"#) else { continue }
            result += source.substring(with: NSRange(location: start, length: match.range.location - start))
            result += value.replacingOccurrences(of: #"\\"#, with: #"\\\\"#)
            start = NSMaxRange(match.range)
        }
        return result + source.substring(from: start)
    }

    struct Row {
        var cells: [String] = []
        var leading = false
        var trailing = false
        var pipes = 0

        init(_ source: String) {
            let line = source.trimmingCharacters(in: .whitespaces) as NSString
            var start = 0
            var cell = ""
            for match in tokens.matches(in: line as String, range: NSRange(location: 0, length: line.length)) {
                let range = match.range
                cell += line.substring(with: NSRange(location: start, length: range.location - start))
                start = NSMaxRange(range)
                let token = line.substring(with: range)
                if token == "|" {
                    pipes += 1
                    if range.location == 0 { leading = true }
                    else { cells.append(cell.trimmingCharacters(in: .whitespaces)) }
                    trailing = start == line.length
                    cell = ""
                } else if token == #"\|"# {
                    cell += "|"
                } else if token == #"\n"# || token == #"\r\n"# || token.hasPrefix("<") || token.hasPrefix("&") {
                    cell += "\n"
                } else {
                    cell += token
                }
            }
            if start < line.length || !trailing {
                cell += line.substring(from: start)
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                trailing = false
            }
        }
    }

    static func parse(_ lines: [String], header: String, index: inout Int) -> [[String]]? {
        guard header.contains("|"), index < lines.count, lines[index].contains("|") else { return nil }
        let divider = Row(lines[index])
        guard divider.pipes > 0, !divider.cells.isEmpty,
              divider.cells.allSatisfy({ $0.range(of: "^:?-+:?$", options: .regularExpression) != nil }) else { return nil }
        let first = Row(header)
        let count = divider.cells.count
        guard first.pipes > 0, first.cells.count == count else { return nil }
        var rows = [first.cells]
        index += 1
        while index < lines.count, lines[index].contains("|") {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("~~~"), !line.hasPrefix("```") else { break }
            var row = Row(line)
            guard row.pipes > 0, row.leading == first.leading else { break }
            var end = index
            // Speculate only inside a framed row. Commit once the closing border
            // and exact column count agree, never consume a new row or block.
            if first.leading && first.trailing && !row.trailing && row.cells.count <= count {
                var candidate = row.cells
                var next = index + 1
                while next < lines.count {
                    let part = lines[next].trimmingCharacters(in: .whitespaces)
                    guard !part.isEmpty, !part.hasPrefix("|"),
                          part.range(of: #"^(?:[#>]|~~~|```|[-*+] |\d+[.)] |---|___|\*\*\*)"#, options: .regularExpression) == nil else { break }
                    let fragment = Row(part)
                    guard let head = fragment.cells.first else { break }
                    candidate[candidate.count - 1] += "\n" + head
                    candidate.append(contentsOf: fragment.cells.dropFirst())
                    if fragment.trailing || candidate.count > count {
                        if fragment.trailing && candidate.count == count {
                            row.cells = candidate
                            end = next
                        }
                        break
                    }
                    next += 1
                }
            }
            guard row.cells.count == count else { break }
            rows.append(row.cells)
            index = end + 1
        }
        return rows
    }
}
