import Foundation

// Public entry points. All of them are read-only with respect to the source
// directories: ImporterKit never writes under ~/.workbuddy or ~/.codex and never
// decompresses an archive to disk.

public enum ImporterKit {
    public static let version = "0.1.0"
    public static let zstdDecoderKind = "vendored-c-zstd-1.5.7"

    // MARK: - Inventory

    /// Enumerates the fixed source subpaths under `home` without reading any body.
    /// Includes both official Doubao task roots.
    public static func sourceInventory(home: URL) -> SourceInventory {
        let fm = FileManager.default
        let wbRoot = home.appendingPathComponent(".workbuddy/projects", isDirectory: true)
        let codexRoot = home.appendingPathComponent(".codex", isDirectory: true)
        var warnings: [ImportWarning] = []
        func inventory(_ roots: [URL], source: AgentSource) -> AgentInventory {
            var ids = Set<String>()
            var counts = AgentInventory(fileCount: 0, totalBytes: 0, estimatedSessionCount: 0, jsonlCount: 0, zstdCount: 0)
            for root in roots {
                for file in transcriptFiles(in: root, issue: { warnings.append($0) }) {
                    let id = source == .workbuddy ? file.deletingPathExtension().lastPathComponent : codexSessionID(from: file)
                    guard let id else { continue }
                    do {
                        let stamp = try FileStamp.read(file)
                        counts.fileCount += 1
                        counts.totalBytes += stamp.size
                        if file.pathExtension == "zst" { counts.zstdCount += 1 } else { counts.jsonlCount += 1 }
                        ids.insert(id)
                    } catch { warnings.append(ImportWarning(line: nil, reason: "来源文件属性不可读")) }
                }
            }
            counts.estimatedSessionCount = ids.count
            return counts
        }
        let wb = inventory([wbRoot], source: .workbuddy)
        let codex = inventory(["sessions", "archived_sessions", "archives"].map {
            codexRoot.appendingPathComponent($0, isDirectory: true)
        }, source: .codex)
        let tasks = scanDoubao(home: home)
        return SourceInventory(
            home: home,
            workbuddy: wb,
            codex: codex,
            doubao: taskInventory(tasks, .doubao),
            doubaoWork: taskInventory(tasks, .doubaoWork),
            warnings: warnings,
            zstdDecoderAvailable: true,
            decoderKind: zstdDecoderKind,
            workbuddyDatabasePresent: fm.fileExists(atPath: WorkBuddyMetadataStore.defaultURL(home: home).path),
            codexSessionIndexPresent: fm.fileExists(atPath: codexRoot.appendingPathComponent("session_index.jsonl").path)
        )
    }

    // MARK: - Scan

    /// Lists transcript files under `home`. Bodies are not read; metadata comes from
    /// `workbuddy.db` (titles, deletion marks, model) and `session_index.jsonl` (titles).
    public static func scanSources(home: URL, options: ScanOptions = ScanOptions(), parsed: [String: ParsedSession] = [:], onWarning: @escaping (ImportWarning) -> Void = { _ in }) -> [SourceSnapshot] {
        var snapshots: [SourceSnapshot] = []
        snapshots += scanWorkBuddy(home: home, options: options, onWarning: onWarning)
        snapshots += scanCodex(home: home, issue: onWarning)
        snapshots += scanDoubao(home: home)
        let combined = Dictionary(grouping: snapshots, by: \.sessionID).values.compactMap { parts -> SourceSnapshot? in
            let ordered = parts.sorted {
                let left = $0.fileURL.lastPathComponent
                let right = $1.fileURL.lastPathComponent
                return left == right ? $0.fileURL.path < $1.fileURL.path : left < right
            }
            guard var first = ordered.first else { return nil }
            if parts.count > 1 {
                first.segments = ordered.map(\.fileURL)
                first.byteCount = parts.reduce(0) { $0 + $1.byteCount }
                first.modifiedAt = parts.compactMap(\.modifiedAt).max()
                first.archived = parts.allSatisfy(\.archived)
                first.isCompressed = parts.contains(where: \.isCompressed)
            }
            return first
        }
        let ordered = combined.sorted {
            let first = $0.modifiedAt ?? $0.updatedAt ?? .distantPast
            let second = $1.modifiedAt ?? $1.updatedAt ?? .distantPast
            return first == second ? $0.fileURL.path < $1.fileURL.path : first > second
        }
        if let earliest = options.earliestEventDate, !parsed.isEmpty {
            return applyEventDatePrefilter(ordered, earliest: earliest, parsed: parsed).kept
        }
        return ordered
    }

    private static func scanWorkBuddy(home: URL, options: ScanOptions, onWarning: @escaping (ImportWarning) -> Void) -> [SourceSnapshot] {
        let root = home.appendingPathComponent(".workbuddy/projects", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let rows: [String: WorkBuddyMetadataStore.Row]
        var issue: String?
        do {
            rows = try WorkBuddyMetadataStore(databaseURL: WorkBuddyMetadataStore.defaultURL(home: home)).loadSessions()
        } catch {
            rows = [:]
            issue = "WorkBuddy 元数据不可读，删除状态未知"
            onWarning(ImportWarning(line: nil, reason: "WorkBuddy 元数据读取失败"))
        }
        var out: [SourceSnapshot] = []
        let files = transcriptFiles(in: root, issue: onWarning)
        for file in files {
            guard file.pathExtension == "jsonl" else { continue }
            let sessionID = file.deletingPathExtension().lastPathComponent
            let folder = file.deletingLastPathComponent()
            let parent = folder.lastPathComponent == "subagents" ? folder.deletingLastPathComponent().lastPathComponent : nil
            let row = rows[sessionID] ?? parent.flatMap { rows[$0] }
            let deleted = row?.deletedAt != nil
            if deleted && !options.includeDeleted { continue }
            if row?.isBackgroundAutomation == true && !options.includeBackgroundAutomations { continue }
            let projectPath = row?.cwd.map { Redactor().redact($0).text }
            let projectName = projectPath.map { URL(fileURLWithPath: $0).lastPathComponent }
            let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
            out.append(SourceSnapshot(
                source: .workbuddy,
                sessionID: "workbuddy:" + sessionID,
                fileURL: file,
                isCompressed: false,
                byteCount: (attrs?[.size] as? NSNumber)?.intValue ?? 0,
                modifiedAt: attrs?[.modificationDate] as? Date,
                archived: false,
                projectPath: projectPath,
                projectName: projectName,
                title: (row?.customTitle ?? row?.title).map { Redactor().redact($0).text },
                status: row?.status.map { Redactor().redact($0).text },
                model: row?.model.map { Redactor().redact($0).text },
                isDeleted: deleted,
                isBackgroundAutomation: row?.isBackgroundAutomation ?? false,
                createdAt: row?.createdAt,
                updatedAt: row?.updatedAt
            ))
            out[out.count - 1].metadataWarning = issue
            out[out.count - 1].parentSessionID = parent.map { "workbuddy:" + $0 }
        }
        return out
    }

    private static func scanCodex(home: URL, issue: @escaping (ImportWarning) -> Void) -> [SourceSnapshot] {
        let codexRoot = home.appendingPathComponent(".codex", isDirectory: true)
        let titles = codexTitles(home: codexRoot, issue: issue)
        var out: [SourceSnapshot] = []
        for (root, archived) in [(codexRoot.appendingPathComponent("sessions", isDirectory: true), false),
                                 (codexRoot.appendingPathComponent("archived_sessions", isDirectory: true), true),
                                 (codexRoot.appendingPathComponent("archives", isDirectory: true), true)] {
            for file in transcriptFiles(in: root, issue: issue) {
                guard let id = codexSessionID(from: file) else { continue }
                let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
                out.append(SourceSnapshot(
                    source: .codex,
                    sessionID: "codex:" + id,
                    fileURL: file,
                    isCompressed: file.pathExtension.lowercased() == "zst",
                    byteCount: (attrs?[.size] as? NSNumber)?.intValue ?? 0,
                    modifiedAt: attrs?[.modificationDate] as? Date,
                    archived: archived,
                    title: titles[id]?.threadName.map { Redactor().redact($0).text },
                    createdAt: nil,
                    updatedAt: titles[id]?.updatedAt
                ))
            }
        }
        return out
    }

    private static func transcriptFiles(in root: URL, issue: @escaping (ImportWarning) -> Void = { _ in }) -> [URL] {
        guard isLocal(root), FileManager.default.fileExists(atPath: root.path) else { return [] }
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles], errorHandler: { _, failure in
            issue(ImportWarning(line: nil, reason: "无法枚举来源子目录（错误码 \((failure as NSError).code)）"))
            return true
        }) else {
            issue(ImportWarning(line: nil, reason: "无法打开来源目录"))
            return []
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            if root.lastPathComponent == "projects" {
                let folder = url.deletingLastPathComponent()
                let isSubagent = folder.lastPathComponent == "subagents" && url.lastPathComponent.hasPrefix("agent-")
                let project = isSubagent ? folder.deletingLastPathComponent().deletingLastPathComponent() : folder
                guard project.deletingLastPathComponent().lastPathComponent == "projects" else { continue }
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            if (ext == "jsonl" || url.lastPathComponent.hasSuffix(".jsonl.zst")), isLocal(url) { files.append(url) }
        }
        return files
    }

    /// `rollout-2026-05-18T09-42-38-<uuid>.jsonl[.zst]` -> uuid.
    static func codexSessionID(from url: URL) -> String? {
        var name = url.lastPathComponent
        if name.hasSuffix(".jsonl.zst") { name.removeLast(".jsonl.zst".count) }
        else if name.hasSuffix(".jsonl") { name.removeLast(".jsonl".count) }
        else if name.hasSuffix(".zst") { name.removeLast(".zst".count) }
        guard name.hasPrefix("rollout-") else { return nil }
        let parts = name.prefix { $0 != "_" }.split(separator: "-")
        // rollout-YYYY-MM-DDTHH-MM-SS-<uuid 8-4-4-4-12> => the uuid is the last 5 segments.
        guard parts.count >= 8 else { return nil }
        let uuid = parts.suffix(5).joined(separator: "-")
        return UUID(uuidString: uuid) != nil ? uuid : nil
    }

    private static func codexTitles(home: URL, issue: (ImportWarning) -> Void) -> [String: (threadName: String?, updatedAt: Date?)] {
        struct Entry: Decodable { var id: String; var thread_name: String?; var updated_at: String? }
        let url = home.appendingPathComponent("session_index.jsonl")
        guard isLocal(url), FileManager.default.fileExists(atPath: url.path) else { return [:] }
        var out: [String: (String?, Date?)] = [:]
        do {
            try TranscriptLineReader(url: url).readLines { line in
                guard !line.isPartial, let entry = try? JSONDecoder().decode(Entry.self, from: line.data) else {
                    issue(ImportWarning(line: line.number, reason: "标题索引行损坏或未写完"))
                    return
                }
                out[entry.id] = (entry.thread_name, entry.updated_at.flatMap(ISO8601.date(from:)))
            }
        } catch {
            issue(ImportWarning(line: nil, reason: "标题索引读取失败"))
        }
        return out
    }

    static func isLocal(_ url: URL) -> Bool {
        var path = url.standardizedFileURL
        for _ in 0..<2 {
            if (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { return false }
            path.deleteLastPathComponent()
        }
        return true
    }

    public static func decodeZstd(_ url: URL, maxBytes: Int = 512 << 20) throws -> Data {
        try ZstdLineReader(url: url, maxDecompressedBytes: maxBytes).readData()
    }
}
