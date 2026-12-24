import Foundation
import Darwin

extension ImporterKit {
    public static func doubaoRoots(home: URL) -> [URL] {
        ["Doubao", "DoubaoWork"].map {
            home.appendingPathComponent("Library/Application Support/\($0)/Default/.\($0.lowercased())/agent_mode/workspace/.sessions", isDirectory: true)
        }
    }

    // Open the entire path without following links, including ancestor components.
    private static func children(_ url: URL) -> [URL] {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        guard let dir = fdopendir(fd) else { close(fd); return [] }
        defer { closedir(dir) }
        var result = [URL]()
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if let name, !name.hasPrefix(".") {
                result.append(url.appendingPathComponent(name, isDirectory: true))
            }
        }
        return result
    }

    private static func taskFile(_ url: URL) -> (FileHandle, FileStamp)? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { return nil }
        func date(_ t: timespec) -> Date {
            Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1e9)
        }
        return (handle, FileStamp(size: Int(st.st_size), modified: date(st.st_mtimespec),
                                  identity: st.st_ino, changed: date(st.st_ctimespec)))
    }

    private static func pair(_ system: URL) -> [URL] {
        ["assignment.md", "trajectory.jsonl"].map { system.appendingPathComponent($0, isDirectory: false) }
    }

    static func scanDoubao(home: URL) -> [SourceSnapshot] {
        var result = [SourceSnapshot]()
        for (source, root) in zip([AgentSource.doubao, .doubaoWork], doubaoRoots(home: home)) {
            for session in children(root) {
                for agent in children(session.appendingPathComponent("agents", isDirectory: true))
                    where agent.lastPathComponent.hasPrefix("m_") {
                    let urls = pair(agent.appendingPathComponent("system", isDirectory: true))
                    let stamps = urls.map { taskFile($0)?.1 }
                    let found = stamps.compactMap { $0 }
                    guard !found.isEmpty else { continue }
                    let id = source.rawValue + ":" + DigestHelper.stableID(session.lastPathComponent, agent.lastPathComponent)
                    var item = SourceSnapshot(source: source, sessionID: id, fileURL: urls[0], isCompressed: false,
                        byteCount: found.reduce(0) { $0 + $1.size }, modifiedAt: found.compactMap(\.modified).max(),
                        archived: false, status: "未标时间的回复按提问时间归组")
                    item.segments = urls
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .sortedKeys
                    item.pairFingerprint = try? DigestHelper.hex(encoder.encode(stamps))
                    result.append(item)
                }
            }
        }
        return result
    }

    static func taskInventory(_ tasks: [SourceSnapshot], _ source: AgentSource) -> AgentInventory {
        let items = tasks.filter { $0.source == source }
        let files = items.flatMap(\.segments).filter { taskFile($0) != nil }
        return AgentInventory(fileCount: files.count, totalBytes: items.reduce(0) { $0 + $1.byteCount },
            estimatedSessionCount: items.count, jsonlCount: files.filter { $0.pathExtension == "jsonl" }.count, zstdCount: 0)
    }

    static func readTask(_ item: SourceSnapshot, _ options: ScanOptions, _ builder: inout SessionBuilder,
                         _ cursor: inout ByteCursor, _ reset: inout Bool) throws {
        let system = item.fileURL.deletingLastPathComponent()
        let agent = system.deletingLastPathComponent()
        let agents = agent.deletingLastPathComponent()
        let root = agents.deletingLastPathComponent().deletingLastPathComponent()
        let suffix = doubaoRoots(home: URL(fileURLWithPath: "/"))[item.source == .doubao ? 0 : 1].path
        guard root.path.hasSuffix(suffix), agents.lastPathComponent == "agents",
              agent.lastPathComponent.hasPrefix("m_"), system.lastPathComponent == "system",
              item.segments == pair(system), item.fileURL == item.segments.first,
              !item.fileURL.pathComponents.contains("..") else { builder.warn("任务目录不匹配"); return }
        let files = item.segments.map(taskFile)
        let stamps = files.compactMap { $0?.1 }
        if cursor.session == item.sessionID, cursor.segmentURLs == item.segments,
           stamps.count == 2, cursor.segmentStamps == stamps { return }
        var bodies = [Data]()
        for file in files {
            guard let (handle, stamp) = file, stamp.size <= min(options.maxDecompressedBytes, 128 << 20),
                  let data = try handle.read(upToCount: stamp.size + 1), data.count == stamp.size else {
                builder.warn("任务文件缺失、为空或过大")
                bodies.append(Data())
                continue
            }
            bodies.append(data)
        }
        guard files.map({ $0?.1 }) == item.segments.map({ taskFile($0)?.1 }) else {
            builder.warn("任务读取期间发生变化"); return
        }
        try parseTask(bodies, options, &builder)
        guard builder.session.completeness == .complete else {
            if cursor.session != nil { builder.session.events.removeAll() }
            return
        }
        reset = cursor.session != nil
        let size = stamps.reduce(0) { $0 + $1.size }
        cursor = ByteCursor(byteOffset: size, lineCount: builder.session.events.count, fileSize: size,
                            modifiedAt: stamps.compactMap(\.modified).max(), tailDigest: "")
        cursor.segmentStamps = stamps
        cursor.segmentURLs = item.segments
        cursor.session = item.sessionID
        builder.session.segmentEvidence = stamps
    }
}
