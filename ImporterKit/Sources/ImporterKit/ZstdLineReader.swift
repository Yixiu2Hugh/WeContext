import Foundation
import CZstd

/// Streams a `.zst` file as lines without ever writing decompressed bytes to disk.
///
/// Memory stays bounded by `chunkBytes` rather than the uncompressed file size.
/// Decoding failures surface as `ZstdError` and are never swallowed: a caller
/// turns them into a per-session warning plus a partial-completeness marker.
public struct ZstdLineReader {
    public enum ZstdError: Error, LocalizedError, Equatable {
        case notZstd
        case corrupt(String)
        case truncated
        case tooLarge(limit: Int)

        public var errorDescription: String? {
            switch self {
            case .notZstd: return "Not a zstd frame"
            case .corrupt(let reason): return "Corrupt zstd stream: \(reason)"
            case .truncated: return "Truncated zstd stream"
            case .tooLarge(let limit): return "Decompressed output exceeds \(limit) bytes"
            }
        }
    }

    private let url: URL
    private let chunkBytes: Int
    private let maxDecompressedBytes: Int
    private let maxLineBytes: Int

    public init(
        url: URL,
        chunkBytes: Int = 1 << 20,
        maxDecompressedBytes: Int = 512 << 20,
        maxLineBytes: Int = 256 << 20
    ) {
        self.url = url
        self.chunkBytes = max(64 << 10, min(chunkBytes, 8 << 20))
        self.maxDecompressedBytes = maxDecompressedBytes
        self.maxLineBytes = maxLineBytes
    }

    /// Decompresses the whole stream and returns it. Memory is bounded by
    /// `maxDecompressedBytes`; the result is never written to disk.
    public func readData() throws -> Data {
        var out = Data()
        try readChunks { out.append($0) }
        return out
    }

    /// Calls `body` for every complete `\n`-terminated line. A final line with no
    /// trailing newline is delivered with `partial == true` so the caller can defer it.
    public func readLines(_ body: (Data, Bool) throws -> Void) throws {
        var splitter = LineSplitter(limit: maxLineBytes)
        func deliver(_ data: Data, _ partial: Bool, _ oversized: Int?) throws {
            guard oversized == nil else { throw ZstdError.tooLarge(limit: maxLineBytes) }
            try body(data, partial)
        }
        try readChunks { chunk in try splitter.feed(chunk, deliver) }
        try splitter.finish(deliver)
    }

    func readChunks(_ body: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        guard let stream = ZSTD_createDStream() else { throw ZstdError.corrupt("cannot create DStream") }
        defer { ZSTD_freeDStream(stream) }
        guard ZSTD_isError(ZSTD_initDStream(stream)) == 0,
              ZSTD_isError(ZSTD_DCtx_setParameter(stream, ZSTD_d_windowLogMax, 27)) == 0 else {
            throw ZstdError.corrupt("decoder initialization")
        }

        let inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkBytes)
        let outputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkBytes)
        defer { inputBuffer.deallocate(); outputBuffer.deallocate() }

        var produced = 0
        var reachedEOF = false
        // Bytes of the current input chunk not yet handed to the decoder.
        var input = ZSTD_inBuffer(src: inputBuffer, size: 0, pos: 0)

        while true {
            // Refill when the decoder has drained the current chunk.
            if input.pos >= input.size && !reachedEOF {
                let chunk = try handle.read(upToCount: chunkBytes) ?? Data()
                if chunk.isEmpty {
                    reachedEOF = true
                } else {
                    chunk.copyBytes(to: inputBuffer, count: chunk.count)
                    input = ZSTD_inBuffer(src: inputBuffer, size: chunk.count, pos: 0)
                }
            }

            var output = ZSTD_outBuffer(dst: outputBuffer, size: chunkBytes, pos: 0)
            let remaining = ZSTD_decompressStream(stream, &output, &input)
            if ZSTD_isError(remaining) != 0 {
                throw ZstdError.corrupt(String(cString: ZSTD_getErrorName(remaining)))
            }

            if output.pos > 0 {
                produced += Int(output.pos)
                if produced > maxDecompressedBytes {
                    throw ZstdError.tooLarge(limit: maxDecompressedBytes)
                }
                try body(Data(bytes: outputBuffer, count: Int(output.pos)))
            }

            if remaining == 0 {
                // The current frame is fully decoded.
                if input.pos >= input.size {
                    // Drain the file to find out whether another frame follows.
                    if reachedEOF { break }
                    let chunk = try handle.read(upToCount: chunkBytes) ?? Data()
                    if chunk.isEmpty { break }
                    chunk.copyBytes(to: inputBuffer, count: chunk.count)
                    input = ZSTD_inBuffer(src: inputBuffer, size: chunk.count, pos: 0)
                }
                // Another frame follows in the same file; start a fresh decoder.
                continue
            }

            // Frame not finished yet: it needs more input.
            if reachedEOF && input.pos >= input.size {
                throw ZstdError.truncated
            }
        }

    }
}
