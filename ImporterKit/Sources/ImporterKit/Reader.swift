import Foundation
import Darwin

extension FileStamp {
    static func read(_ url: URL) throws -> FileStamp {
        var info = stat()
        guard ImporterKit.isLocal(url), lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw ImportError.fileMissing(url)
        }
        func date(_ time: timespec) -> Date {
            Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        }
        return FileStamp(size: Int(info.st_size), modified: date(info.st_mtimespec),
                         identity: info.st_ino, changed: date(info.st_ctimespec))
    }
}

extension ImporterKit {
    private enum Stop: Error { case batch }

    public static func readSession(_ snapshot: SourceSnapshot, options: ScanOptions = ScanOptions(),
                                   contextText: ((String) -> String)? = nil, eventFilter: ((ParsedEvent) -> Bool)? = nil) throws -> ParsedSession {
        var full = options
        full.batchLines = nil
        return read(snapshot, previous: nil, options: full, contextText: contextText, filter: eventFilter).0
    }

    public static func readIncremental(_ snapshot: SourceSnapshot, from cursor: ByteCursor? = nil,
                                       options: ScanOptions = ScanOptions(),
                                       eventFilter: ((ParsedEvent) -> Bool)? = nil) -> IncrementalResult {
        read(snapshot, previous: cursor, options: options, filter: eventFilter).1
    }

    public static func applyEventDatePrefilter(_ snapshots: [SourceSnapshot], earliest: Date,
                                               parsed: [String: ParsedSession]) -> (kept: [SourceSnapshot], skipped: [SourceSnapshot]) {
        var kept: [SourceSnapshot] = []
        var skipped: [SourceSnapshot] = []
        for snapshot in snapshots {
            if let session = parsed[snapshot.sessionID], session.sessionID == snapshot.sessionID,
               session.sourceFiles == snapshot.transcriptURLs, session.completeness == .complete,
               let stamps = session.segmentEvidence ?? session.evidence.map({ [$0] }),
               stamps.reduce(0, { $0 + $1.size }) == snapshot.byteCount,
               (try? snapshot.transcriptURLs.map(FileStamp.read)) == stamps,
               session.undatedEventCount == 0, let latest = session.eventTimeRange.1, latest < earliest {
                skipped.append(snapshot)
            } else {
                kept.append(snapshot)
            }
        }
        return (kept, skipped)
    }

    private static func digest(_ url: URL, offset: Int) throws -> String {
        guard offset > 0 else { return "" }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = min(offset, 64)
        try handle.seek(toOffset: UInt64(offset - length))
        guard let data = try handle.read(upToCount: length), data.count == length else {
            throw ImportError.unreadable(url, "读取时文件发生变化")
        }
        return DigestHelper.hex(data)
    }

    private static func restart(_ prior: ByteCursor, _ file: FileStamp, _ snapshot: SourceSnapshot) throws -> Bool {
        if prior.segmentStamps != nil { return true }
        guard let stamp = prior.stamp else { return prior.byteOffset != 0 }
        guard prior.session == snapshot.sessionID, prior.compressed == snapshot.isCompressed,
              prior.byteOffset >= 0, prior.byteOffset <= file.size, prior.lineCount >= 0,
              stamp.identity == file.identity, stamp.size <= file.size,
              (stamp.modified ?? .distantPast) <= (file.modified ?? .distantPast) else { return true }
        if stamp != file && (snapshot.isCompressed || file.size == stamp.size) { return true }
        return try digest(snapshot.fileURL, offset: prior.byteOffset) != prior.tailDigest
    }

    private static func merged(_ snapshot: SourceSnapshot, options: ScanOptions, cursor: inout ByteCursor,
                               builder: inout SessionBuilder, reset: inout Bool, allowEvidence: Bool) throws {
        let urls = snapshot.segments
        let before = urls.map { try? FileStamp.read($0) }
        if cursor.session == snapshot.sessionID, cursor.segmentURLs == urls,
           let stamps = cursor.segmentStamps, stamps.count == urls.count, stamps == before.compactMap({ $0 }) { return }
        reset = cursor.session != nil
        var number = 0
        for (index, url) in urls.enumerated() {
            do {
                guard before[index] != nil else { throw ImportError.fileMissing(url) }
                let reader = TranscriptLineReader(url: url, maxDecompressedBytes: options.maxDecompressedBytes, maxLineBytes: options.maxLineBytes)
                try reader.readLines { line in
                    try Task.checkCancellation()
                    if line.isPartial {
                        builder.warn("第 \(index + 1) 段末行未写完", at: line.number)
                    } else if line.oversizedBytes != nil {
                        builder.warn("单行超过读取上限，已跳过", at: line.number)
                    } else {
                        number += 1
                        autoreleasepool { builder.consume(line.data, number: line.number) }
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let reason = (error as? ZstdLineReader.ZstdError)?.localizedDescription ?? "会话段不可读或超限"
                builder.warn("第 \(index + 1) 段：" + reason)
            }
        }
        guard builder.session.completeness == .complete else { return }
        let after = try urls.map(FileStamp.read)
        guard after == before.compactMap({ $0 }) else { throw ImportError.unreadable(snapshot.fileURL, "分段读取期间会话被改写") }
        if allowEvidence { builder.session.segmentEvidence = after }
        let size = after.reduce(0) { $0 + $1.size }
        cursor = ByteCursor(byteOffset: size, lineCount: number, fileSize: size,
                            modifiedAt: after.compactMap(\.modified).max(), tailDigest: "")
        cursor.segmentStamps = after
        cursor.segmentURLs = urls
        cursor.session = snapshot.sessionID
    }

    private static func read(_ snapshot: SourceSnapshot, previous: ByteCursor?, options: ScanOptions,
                             contextText: ((String) -> String)? = nil, filter: ((ParsedEvent) -> Bool)?) -> (ParsedSession, IncrementalResult) {
        let url = snapshot.fileURL
        let empty = ByteCursor.initial(fileSize: 0, modifiedAt: nil)
        var cursor = previous ?? empty
        var reset = false
        var more = false
        var builder = SessionBuilder(snapshot, state: ResumeState(), limit: min(512 << 20, options.maxAttachmentBytes))
        builder.contextText = contextText
        do {
            if snapshot.source == .doubao || snapshot.source == .doubaoWork {
                try readTask(snapshot, options, &builder, &cursor, &reset)
            } else if !snapshot.segments.isEmpty {
                try merged(snapshot, options: options, cursor: &cursor, builder: &builder, reset: &reset,
                           allowEvidence: filter == nil && previous == nil)
            } else {
                let stamp = try FileStamp.read(url)
                reset = try restart(cursor, stamp, snapshot)
                if reset { cursor = empty }
                builder.state = cursor.state ?? ResumeState()
                if let warning = snapshot.metadataWarning {
                    builder.warn(warning)
                    if !options.includeDeleted { throw ImportError.unreadable(url, "无法确认删除状态，等待重试") }
                }
                let reader = TranscriptLineReader(url: url, maxDecompressedBytes: max(0, options.maxDecompressedBytes), maxLineBytes: options.maxLineBytes)
                var offset = snapshot.isCompressed ? 0 : cursor.byteOffset
                var number = snapshot.isCompressed ? 0 : cursor.lineCount
                let skip = snapshot.isCompressed && cursor.stamp == stamp && cursor.byteOffset == stamp.size
                if !skip {
                    do {
                        try reader.readLines(from: offset) { line in
                            if line.isPartial {
                                builder.warn("末行未写完，等待后续重试", at: number + 1)
                                return
                            }
                            if !snapshot.isCompressed, let limit = options.batchLines, number - cursor.lineCount >= max(1, limit) {
                                throw Stop.batch
                            }
                            number += 1
                            offset += (line.oversizedBytes ?? line.data.count) + 1
                            if line.oversizedBytes != nil {
                                builder.warn("单行超过读取上限，已跳过", at: number)
                                return
                            }
                            try autoreleasepool { () throws -> Void in
                                try Task.checkCancellation()
                                builder.consume(line.data, number: number)
                            }
                        }
                    } catch Stop.batch {
                        more = true
                    }
                    let after = try FileStamp.read(url)
                    guard stamp.identity == after.identity, stamp.size <= after.size,
                          stamp == after || (!snapshot.isCompressed && stamp.size < after.size) else {
                        throw ImportError.unreadable(url, "读取期间会话被改写")
                    }
                    if previous == nil && filter == nil && !more && stamp == after && builder.session.completeness == .complete {
                        builder.session.evidence = stamp
                    }
                    if snapshot.isCompressed { offset = builder.session.completeness == .complete ? stamp.size : 0 }
                    cursor = ByteCursor(byteOffset: offset, lineCount: number, fileSize: after.size, modifiedAt: after.modified,
                                        tailDigest: try digest(url, offset: offset))
                    cursor.stamp = after
                    cursor.state = builder.state
                    cursor.compressed = snapshot.isCompressed
                    cursor.session = snapshot.sessionID
                }
            }
        } catch {
            let detail: String
            switch error {
            case let failure as ZstdLineReader.ZstdError: detail = failure.localizedDescription
            case let failure as ImportError: detail = failure.localizedDescription
            case is CancellationError: detail = "已取消读取"
            default: detail = "读取会话失败（错误码 \((error as NSError).code)）"
            }
            builder.warn(detail)
            cursor = previous ?? empty
        }
        var session = builder.session
        if let filter { session.events = session.events.filter(filter) }
        session.lastMessageAt = session.messages.compactMap(\.sentAt).max()
        for event in session.events {
            switch event {
            case .message(let message): session.redactionCount += message.redactionCount
            case .toolCall(let tool): session.redactionCount += tool.redactionCount
            case .usage(let sample):
                if sample.totalTokens != nil || session.usage == nil { session.usage = sample }
                if let context = sample.contextTokens { session.usage?.contextTokens = context }
            default: break
            }
        }
        var result = IncrementalResult(events: session.events, newCursor: cursor, completeness: session.completeness,
                                       warnings: session.warnings, reset: reset)
        result.hasMore = more
        return (session, result)
    }
}
