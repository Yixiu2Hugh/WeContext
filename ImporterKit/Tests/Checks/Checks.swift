import Foundation
import ImporterKit

public enum ImporterChecks {
    private static func frame(_ data: Data) -> Data {
        var bytes = Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0])
        for shift in [0,8,16,24] { bytes.append(UInt8(truncatingIfNeeded: data.count >> shift)) }
        for offset in stride(from: 0, to: data.count, by: 65536) {
            let end = min(data.count, offset + 65536)
            let header = (end - offset) * 8 + (end == data.count ? 1 : 0)
            for shift in [0,8,16] { bytes.append(UInt8(truncatingIfNeeded: header >> shift)) }
            bytes.append(data[offset..<end])
        }
        return bytes
    }

    private static func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    public static func run() -> [(name: String, passed: Bool)] {
        var checks: [(String, Bool)] = []
        func check(_ name: String, _ condition: Bool) { checks.append((name, condition)) }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        do {
            try checkTasks(check)
            let files = try SyntheticFixture.makeSyntheticLibrary(at: home)
            let snapshots = ImporterKit.scanSources(home: home)
            let inventory = ImporterKit.sourceInventory(home: home)
            check("inventory", inventory.totalFileCount == 4 && snapshots.count == 4 && inventory.totalBytes > 0)
            let dates = SyntheticFixture.fixedDates
            let cutoff = dates.now.addingTimeInterval(-30 * 86400)
            for snapshot in snapshots {
                let agent = snapshot.source.rawValue + (snapshot.sessionID.hasSuffix(SyntheticFixture.oldID) ? "-old" : "")
                let session = try ImporterKit.readSession(snapshot)
                let replay = try ImporterKit.readSession(snapshot)
                check(agent + "-same-input", session == replay && session.title == "合成会话")
                let decoded = try JSONDecoder().decode(ParsedSession.self, from: JSONEncoder().encode(session))
                check(agent + "-codable", decoded == session)
                let parsed = [snapshot.sessionID: session]
                let prefilter = ImporterKit.applyEventDatePrefilter([snapshot], earliest: cutoff, parsed: parsed)
                if snapshot.sessionID.hasSuffix(SyntheticFixture.oldID) {
                    check(agent + "-proven-stale", prefilter.skipped.count == 1)
                    try append(SyntheticFixture.make(snapshot.source, id:"added",text:"追加",date:dates.yesterday), to:snapshot.fileURL)
                    let fresh = ImporterKit.scanSources(home: home).filter { $0.sessionID == snapshot.sessionID }
                    check(agent + "-changed-keep", ImporterKit.applyEventDatePrefilter(fresh, earliest: cutoff, parsed: parsed).kept.count == 1)
                    continue
                }
                check(agent + "-timestamp", session.eventTimeRange.1 == dates.yesterday && session.undatedEventCount == 1)
                check(agent + "-old-last-line", session.messages.last?.sentAt == dates.twoMonthsAgo && prefilter.kept.count == 1)
                var knownOnly = session
                knownOnly.events.removeAll { $0.eventDate == nil }
                check(agent + "-maximum-not-last", ImporterKit.applyEventDatePrefilter([snapshot], earliest: cutoff,
                      parsed:[snapshot.sessionID:knownOnly]).kept.count == 1)
                let annual = try ImporterKit.readSession(snapshot) { ($0.eventDate ?? .distantPast) >= dates.oneYearAgo }
                check(agent + "-year", annual.messages.count == 4 && annual.messages.first?.sentAt == dates.oneYearAgo &&
                      !annual.messages.contains { $0.sentAt == nil || $0.sentAt == dates.beforeYear })
                let monthly = try ImporterKit.readSession(snapshot) { ($0.eventDate ?? .distantPast) >= cutoff }
                check(agent + "-recent-append", monthly.messages.map(\.text) == ["昨天追加","合成回复"])
                let filtered = try ImporterKit.readSession(snapshot) { ($0.eventDate ?? .distantFuture) < cutoff }
                check(agent + "-filtered-never-proof", ImporterKit.applyEventDatePrefilter([snapshot], earliest:cutoff,
                      parsed:[snapshot.sessionID:filtered]).kept.count == 1)
                var options = ScanOptions()
                options.batchLines = 2
                var cursor: ByteCursor?
                var events: [ParsedEvent] = []
                for _ in 0..<10 {
                    let part = ImporterKit.readIncremental(snapshot, from: cursor, options: options)
                    events += part.events
                    cursor = part.newCursor
                    if !part.hasMore { break }
                }
                check(agent + "-batch", events == session.events && cursor?.byteOffset == snapshot.byteCount)
                let noop = ImporterKit.readIncremental(snapshot, from: cursor)
                check(agent + "-no-replay", noop.events.isEmpty && noop.newCursor == cursor && !noop.reset)
                let new = try SyntheticFixture.make(snapshot.source,id:"next",text:"下一轮",date:dates.now)
                let tail = try SyntheticFixture.make(snapshot.source,id:"tail",text:"尾行",date:dates.now)
                try append(new + tail.dropLast(), to:snapshot.fileURL)
                let part = ImporterKit.readIncremental(snapshot, from: cursor)
                let again = ImporterKit.readIncremental(snapshot, from: cursor)
                check(agent + "-partial", part == again && part.completeness == .partial && !part.reset &&
                      part.events.count == 1 && part.newCursor.byteOffset == snapshot.byteCount + new.count)
                try append(Data([10]) + new, to:snapshot.fileURL)
                let done = ImporterKit.readIncremental(snapshot, from:part.newCursor)
                check(agent + "-retry", done.events.count == 1 && done.completeness == .complete && !done.reset)
                try new.write(to:snapshot.fileURL, options:.atomic)
                let reset = ImporterKit.readIncremental(snapshot, from:done.newCursor)
                check(agent + "-replacement", reset.reset && reset.events.count == 1)
                try FileManager.default.setAttributes([.modificationDate:dates.beforeYear], ofItemAtPath:snapshot.fileURL.path)
                check(agent + "-rollback", ImporterKit.readIncremental(snapshot, from:reset.newCursor).reset)
            }
            guard let wb = snapshots.first(where: { $0.source == .workbuddy }),
                  let codex = snapshots.first(where: { $0.source == .codex }) else { throw CocoaError(.fileReadUnknown) }
            let link = wb.fileURL.deletingLastPathComponent().appendingPathComponent("linked.jsonl")
            try FileManager.default.createSymbolicLink(at:link,withDestinationURL:codex.fileURL)
            check("ignore-symlink", ImporterKit.scanSources(home:home).count == 4)
            let output = home.appendingPathComponent("report.txt")
            try Data("demo".utf8).write(to:output)
            let args = try JSONSerialization.data(withJSONObject: ["files":[output.path, output.path + ".pem",output.path + ".absent"]])
            let wbCall = try JSONSerialization.data(withJSONObject:["type":"function_call","name":"present_files","id":"a",
                       "callId":"pair","timestamp":1797652800000,"arguments":String(decoding:args,as:UTF8.self)])
            try (wbCall + Data([10])).write(to:wb.fileURL)
            let first = ImporterKit.readIncremental(wb)
            let wbRows = [
                #"{"type":"function_call_result","callId":"pair","timestamp":1797652801000,"output":{"type":"text","text":"demo"},"status":"completed"}"#,
                #"{"type":"message","role":"user","id":"withimage","content":[{"type":"image_blob_ref","blob_id":"image","blob_path":"\#(output.path)","mime":"image/png"}]}"#,
                #"{"type":"reasoning","rawContent":"PRIVATE_CONTENT"}"#,
                #"{"type":"file-history-snapshot","snapshot":{"trackedFileBackups":{"x":"PRIVATE_CONTENT"}}}"#,
                #"{"type":"context-usage","contextTokens":12,"usageByCategory":{"PRIVATE_CONTENT":12}}"#,
                #"{"type":"acp-terminal-state","stopReason":"done","providerData":{"secret":"PRIVATE_CONTENT","turnFileChanges":[{"operation":"create","path":"demo"}]}}"#
            ]
            try append(Data((wbRows.joined(separator:"\n") + "\n").utf8), to:wb.fileURL)
            let roundTrip = try JSONDecoder().decode(ByteCursor.self, from:JSONEncoder().encode(first.newCursor))
            let paired = ImporterKit.readIncremental(wb, from:roundTrip)
            if case .toolCall(let tool) = paired.events.first {
                check("tool-across-cursor", tool.startedAt == dates.now && tool.completedAt == dates.now.addingTimeInterval(1)
                      && tool.name == "present_files" && tool.output == "demo" && tool.status == .success)
            } else { check("tool-across-cursor", false) }
            let buddy = try ImporterKit.readSession(wb)
            check("delivery-blob", buddy.attachments.map(\.availability) == [.present,.unsafe,.missing,.present] && buddy.fileChanges.count == 1)
            let afterDelivery = try ImporterKit.readSession(wb) { ($0.eventDate ?? .distantPast) > dates.now }
            check("delivery-not-leaked",afterDelivery.attachments.isEmpty)
            check("delivery-time", buddy.messages.first?.sentAt == dates.now && buddy.attachments.first?.sourcePath == output.path)
            var small = ScanOptions()
            small.maxAttachmentBytes = 1
            let limited = try ImporterKit.readSession(wb,options:small)
            check("large-attachment", limited.attachments.first?.availability == .tooLarge)
            check("wb-private", !String(decoding:try JSONEncoder().encode(buddy),as:UTF8.self).contains("PRIVATE_CONTENT"))
            let rows = [
                #"{"type":"session_meta","payload":{"cwd":"/demo","base_instructions":"PRIVATE_CONTENT","history_base":{"thread_id":"parent"}}}"#,
                #"{"type":"turn_context","payload":{"model":"demo","turn_id":"turn","summary":"PRIVATE_CONTENT"}}"#,
                #"{"type":"response_item","payload":{"type":"message","id":"m","role":"user","content":[{"type":"input_text","text":"问"},{"type":"input_image","image_url":"data:image/png;base64,QUJD"}]}}"#,
                #"{"type":"response_item","payload":{"type":"message","id":"m","role":"user","content":[{"type":"input_text","text":"问"}]}}"#,
                #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Reasoning","summary_text":"PRIVATE_CONTENT"}}}"#,
                #"{"type":"response_item","payload":{"type":"reasoning","encrypted_content":"PRIVATE_CONTENT","summary":[{"text":"PRIVATE_CONTENT"}]}}"#,
                #"{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"text","text":"PRIVATE_CONTENT"}]}}"#,
                #"{"type":"response_item","payload":{"type":"function_call","name":"demo","call_id":"call","arguments":"password=PRIVATE_CONTENT"}}"#,
                #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call","output":"Bearer PRIVATE_CONTENT"}}"#,
                #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange","changes":{"file":{"type":"update","unified_diff":"-red\n+blue"}}}}}"#,
                #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":17}}}}"#,
                #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"output","content":[{"type":"text","text":"答"}]}}}"#,
                #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"答"}]}}"#
            ]
            let data = Data((rows.joined(separator:"\n") + "\n").utf8)
            try data.write(to:codex.fileURL)
            let session = try ImporterKit.readSession(codex)
            let filtered = try ImporterKit.readSession(codex) { $0.eventDate != nil }
            check("unknown-images-excluded", filtered.attachments.isEmpty)
            let repeated = try SyntheticFixture.make(.codex,id:"same-1",text:"重复",date:dates.now)
            let repeatAgain = try SyntheticFixture.make(.codex,id:"same-2",text:"重复",date:dates.now)
            try (repeated + repeatAgain + repeated).write(to:codex.fileURL)
            let original = try ImporterKit.readSession(codex)
            check("repeat-intent",original.messages.count == 2)
            check("codex-visibility", session.messages.map(\.text) == ["问","答"] && session.model == "demo" && session.projectPath == "/demo")
            check("codex-file-usage", session.fileChanges.first?.diff == "-red\n+blue" && session.usage?.totalTokens == 17)
            check("codex-image", session.attachments.first?.embeddedData == Data("ABC".utf8))
            check("codex-tool",session.toolCalls.count == 1 && session.toolCalls.first?.name == "demo")
            check("codex-private", !String(decoding:try JSONEncoder().encode(session),as:UTF8.self).contains("PRIVATE_CONTENT"))
            let secrets = ["sk-" + String(repeating:"q",count:20), "AKID" + String(repeating:"z",count:16),
                           "Bearer " + String(repeating:"T",count:13), "-----BEGIN PRIVATE KEY-----\nhidden\n-----END PRIVATE KEY-----",
                           "access_token=hidden", #"{"password":"hidden"}"#, "token=hidden"]
            check("redaction",secrets.allSatisfy { let clean = Redactor().redact($0); return clean.count > 0 && !clean.text.contains("hidden") && clean.text != $0 })
            var short = ScanOptions()
            short.maxLineBytes = 512
            let last = try SyntheticFixture.make(.codex,id:"after",text:"after",date:dates.now)
            try (Data(repeating:65,count:1024000) + Data([10]) + last).write(to:codex.fileURL)
            let oversized = ImporterKit.readIncremental(codex, options:short)
            check("oversized-line-continue", oversized.events.count == 1 && oversized.warnings.first?.line == 1 &&
                  oversized.newCursor.byteOffset == 1024001 + last.count)
            try (Data("broken\n".utf8) + data).write(to:codex.fileURL)
            let broken = try ImporterKit.readSession(codex)
            check("broken-line", broken.completeness == .partial && broken.warnings.first?.line == 1 && broken.messages.count == 2)
            for folder in ["archives","archived_sessions"] {
                let dir = home.appendingPathComponent(".codex/" + folder)
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                let suffix = folder == "archives" ? "9" : "8"
                let url = dir.appendingPathComponent("rollout-2026-01-01T01-01-01-00000000-0000-4000-8000-00000000000" + suffix + ".jsonl.zst")
                let padding = Data(repeating:32,count:1100000)
                let compressed = frame(padding) + frame(data)
                try compressed.write(to:url)
                let raw = try ImporterKit.decodeZstd(url)
                check(folder + "-multi-frame",raw == padding + data)
                guard let ref = ImporterKit.scanSources(home:home).first(where:{ $0.archived && $0.fileURL.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path }) else {
                    check(folder + "-discovery",false)
                    continue
                }
                let initial = ImporterKit.readIncremental(ref)
                let decompressed = try ImporterKit.readSession(ref)
                check(folder + "-initial", initial.events == decompressed.events && initial.completeness == .complete &&
                      decompressed.messages.map(\.text) == session.messages.map(\.text))
                let replay = ImporterKit.readIncremental(ref,from:initial.newCursor)
                check(folder + "-no-replay", replay.events.isEmpty && !replay.reset)
                small.maxDecompressedBytes = 256
                let over = try ImporterKit.readSession(ref, options:small)
                check(folder + "-limit", over.completeness == .partial && !over.warnings.isEmpty)
                try compressed.dropLast(3).write(to:url)
                let truncated = ImporterKit.readIncremental(ref,from:initial.newCursor)
                check(folder + "-truncated", truncated.reset && truncated.completeness == .partial && !truncated.warnings.isEmpty)
                try Data("invalid".utf8).write(to:url)
                let corrupt = try ImporterKit.readSession(ref)
                check(folder + "-corrupt", corrupt.completeness == .partial && !corrupt.warnings.isEmpty)
            }
            let segment = codex.fileURL.deletingLastPathComponent()
                .appendingPathComponent(codex.fileURL.deletingPathExtension().lastPathComponent + "_" + SyntheticFixture.oldID + ".jsonl")
            try data.write(to: codex.fileURL)
            let update = try SyntheticFixture.make(.codex, id:"new", text:"第二段", date:dates.now)
            try (data + update).write(to:segment)
            guard let merged = ImporterKit.scanSources(home:home).first(where: { $0.sessionID == codex.sessionID }) else {
                throw CocoaError(.fileReadUnknown)
            }
            let multi = try ImporterKit.readSession(merged)
            check("multiple-segments", merged.segments.count == 2 && multi.messages.map(\.text) == ["问","答","第二段"])
            let multiCursor = ImporterKit.readIncremental(merged)
            check("multiple-unchanged", ImporterKit.readIncremental(merged,from:multiCursor.newCursor).events.isEmpty)
            try Data("broken\n".utf8).write(to:codex.fileURL)
            let multiRetry = ImporterKit.readIncremental(merged,from:multiCursor.newCursor)
            check("multiple-fault", multiRetry.reset && multiRetry.completeness == .partial && !multiRetry.events.isEmpty)
            check("synthetic-only",files.count == 4)
        } catch {
            check("unexpected-error-" + String((error as NSError).code),false)
        }
        return checks
    }
}
