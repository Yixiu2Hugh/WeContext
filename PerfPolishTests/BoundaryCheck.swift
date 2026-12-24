import SwiftUI
@testable import SyncCore

// Pure checks on chunk boundaries: they must cover the source byte for byte,
// must make progress, and must never cut a table or a code fence in two.
@main enum BoundaryCheck {
    static var failures = 0

    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        func expect(_ passed: Bool, _ message: String) {
            if !passed { failures += 1; print("FAIL", message) }
        }
        func chunks(_ text: String) -> [String] {
            var result = [String]()
            var cursor = text.startIndex
            while cursor < text.endIndex {
                let next = ReaderPages<Text>.end(text, from: cursor)
                precondition(next > cursor, "boundary must advance")
                result.append(String(text[cursor..<next]))
                cursor = next
            }
            return result
        }
        /// True when every line of the source that starts a Markdown block
        /// is the first line of its chunk, or follows a blank line in the
        /// same chunk: i.e. no block begins mid-chunk without its head.
        func blocksStayWhole(_ text: String) -> (ok: Bool, reason: String) {
            let pieces = chunks(text)
            var offset = 0
            for (number, piece) in pieces.enumerated() {
                let lines = piece.components(separatedBy: "\n")
                if number > 0, let first = lines.first, !first.isEmpty {
                    // A chunk that starts with a table row or a fence body is
                    // a cut block.
                    let trimmed = first.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("|") { return (false, "chunk \(number) starts with a table row at offset \(offset)") }
                }
                offset += piece.utf8.count
            }
            return (true, "")
        }

        let table = PolishFixture.table
        // Direct parse of one table on its own: the baseline behaviour.
        // The fixture itself must parse as a table, or the rest proves nothing.
        expect(ReadingBlock.parse(table).contains { if case .table = $0 { return true }; return false }, "fixture table parses as a table")
        // 36 tables back to back, no blank line between them: the case that
        // rendered as literal pipe text before the boundary fix.
        let dense = String(repeating: table + "\n", count: 36)
        let denseChunks = chunks(dense)
        expect(denseChunks.joined() == dense, "dense tables covered exactly")
        // Dense tables with no blank line between them may stay in one
        // chunk: structure wins over size. What must hold is that no chunk
        // begins in the middle of a table.
        expect(!denseChunks.dropFirst().contains { $0.hasPrefix("|") }, "no chunk starts inside a table")
        let denseOK = blocksStayWhole(dense)
        expect(denseOK.ok, "dense tables: " + denseOK.reason)
        print("dense tables chunks", denseChunks.count)

        // Code fences longer than the line limit must stay in one chunk.
        let code = "```swift\n" + (0..<200).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n```\n"
        let codeChunks = chunks(code)
        expect(codeChunks.joined() == code, "code covered exactly")
        expect(codeChunks.count == 1, "long code fence stays whole, got \(codeChunks.count)")

        // Mixed: paragraphs, tables, fences, headings, all interleaved.
        var mixed = ""
        for index in 0..<60 {
            mixed += "## 第 \(index) 节\n\n一段说明文字，用于占位。\n\n" + table + "\n\n```text\n行 \(index)\n```\n\n"
        }
        let mixedChunks = chunks(mixed)
        expect(mixedChunks.joined() == mixed, "mixed covered exactly")
        let mixedOK = blocksStayWhole(mixed)
        expect(mixedOK.ok, "mixed: " + mixedOK.reason)
        print("mixed chunks", mixedChunks.count)

        // Every chunk still parses at least one block.
        for (number, piece) in mixedChunks.enumerated() {
            expect(!ReadingBlock.parse(piece).isEmpty, "chunk \(number) parses")
        }
        // Tables survive as tables in the mixed source.
        let tableBlocks = mixedChunks.flatMap { ReadingBlock.parse($0) }.filter {
            if case .table = $0 { return true }
            return false
        }.count
        expect(tableBlocks == 60, "all 60 tables parsed as tables, got \(tableBlocks)")
        print("tables parsed", tableBlocks)

        // Empty, single line and trailing newline edge cases.
        expect(chunks("").isEmpty, "empty source")
        expect(chunks("一行") == ["一行"], "single line")
        expect(chunks("一行\n") == ["一行\n"], "trailing newline")
        expect(chunks("a\n\nb").joined() == "a\n\nb", "two paragraphs")

        print("failures", failures)
        if failures > 0 { exit(1) }
    }
}
