import Foundation
import CryptoKit

public enum ImportError: Error, LocalizedError, Equatable {
    case fileMissing(URL)
    case unreadable(URL, String)
    case tooLarge(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .fileMissing(let url): return "Source file is missing: \(url.lastPathComponent)"
        case .unreadable(let url, let reason): return "Cannot read \(url.lastPathComponent): \(reason)"
        case .tooLarge(let limit): return "File exceeds \(limit) bytes"
        }
    }
}

public struct TranscriptLine: Sendable, Equatable {
    public var number: Int
    public var data: Data
    /// True only for a final line that has no trailing newline.
    public var isPartial: Bool
    var oversizedBytes: Int?
}

/// Reads newline-delimited JSON from either a plain `.jsonl` file or a `.zst`
/// archive. Compressed input is decoded in memory; nothing is written to disk.
public struct TranscriptLineReader: Sendable {
    public let url: URL
    public let maxDecompressedBytes: Int
    let maxLineBytes: Int

    public init(url: URL, maxDecompressedBytes: Int = 512 << 20, maxLineBytes: Int = 256 << 20) {
        self.url = url
        self.maxLineBytes = max(1, maxLineBytes)
        self.maxDecompressedBytes = maxDecompressedBytes
    }

    public var isCompressed: Bool { url.pathExtension.lowercased() == "zst" }

    public static func isCompressed(_ url: URL) -> Bool { url.pathExtension.lowercased() == "zst" }

    public func size() throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let n = attributes[.size] as? NSNumber else { return 0 }
        return n.intValue
    }

    public func modifiedAt() throws -> Date? {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return attributes[.modificationDate] as? Date
    }

    /// Reads every line. `body` receives `isPartial == true` for a trailing line
    /// that is not newline-terminated; the caller decides whether to defer it.
    public func readLines(
        from offset: Int = 0,
        _ body: (TranscriptLine) throws -> Void
    ) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ImportError.fileMissing(url) }
        var splitter = LineSplitter(limit: maxLineBytes)
        var count = 0
        func deliver(_ data: Data, _ partial: Bool, _ oversized: Int?) throws {
            count += 1
            try body(TranscriptLine(number: count, data: data, isPartial: partial, oversizedBytes: oversized))
        }
        if isCompressed {
            let reader = ZstdLineReader(url: url, maxDecompressedBytes: maxDecompressedBytes)
            try reader.readChunks { try splitter.feed($0, deliver) }
        } else {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            if offset > 0 { try handle.seek(toOffset: UInt64(offset)) }
            while let chunk = try handle.read(upToCount: 256 << 10), !chunk.isEmpty {
                try splitter.feed(chunk, deliver)
            }
        }
        try splitter.finish(deliver)
    }
}

struct LineSplitter {
    var limit: Int
    var pending = Data()
    var oversized: Int?

    mutating func feed(_ chunk: Data, _ body: (Data, Bool, Int?) throws -> Void) throws {
        var start = chunk.startIndex
        while start < chunk.endIndex {
            let end = chunk[start...].firstIndex(of: 10) ?? chunk.endIndex
            let length = (oversized ?? pending.count) + end - start
            if length > limit {
                pending = Data()
                oversized = length
            } else {
                pending.append(chunk[start..<end])
            }
            if end == chunk.endIndex { return }
            try body(pending, false, oversized)
            oversized = nil
            pending = Data()
            start = end + 1
        }
    }

    func finish(_ body: (Data, Bool, Int?) throws -> Void) throws {
        if !pending.isEmpty || oversized != nil { try body(pending, true, oversized) }
    }
}

enum DigestHelper {
    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Stable fallback identity for records that carry no native id.
    static func stableID(_ parts: String...) -> String {
        let joined = parts.joined(separator: "\u{1F}")
        return hex(Data(joined.utf8)).prefix(24).description
    }
}
