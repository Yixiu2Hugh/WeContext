import Foundation

struct MemoryQueryEngine {
    typealias Object = [String: Any]
    let localDirectory: URL

    static func encode(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    func run(_ tool: MemoryToolDefinition, arguments: Object) throws -> Object {
        let request = try MemoryArguments(tool: tool, arguments: arguments)
        guard LocalStateStore.readable(localDirectory) else { throw MemoryQueryStore.stale }
        let store = try MemoryQueryStore(localDirectory)
        var output = try request.reference.map { try context($0, request, store) } ?? search(request, store)
        guard LocalStateStore.readable(localDirectory), fileStamp(store.directory.appendingPathComponent("catalog.json")) == store.snapshot else { throw MemoryQueryStore.stale }
        output["notice"] = MemoryTools.clientNotice
        output["ok"] = true
        return ["content": [["type": "text", "text": Self.encode(output)]], "isError": false]
    }

    private func key(_ row: SessionSummary) -> String {
        SHA256Hex.hash(string: Self.encode([localDirectory.path, row.id, row.agent.rawValue, row.deviceID]))
    }

    private struct Timeline {
        let session: ArchivedSession
        let positions: [String: Int]
        let sequence: [Int]
        let numbers: [Int]
        let turns: [Int]

        init(_ source: ArchivedSession) {
            session = source
            let indices = source.messages.indices
            let lookup = Dictionary(indices.map { (source.messages[$0].id, $0) }, uniquingKeysWith: { _, last in last })
            var ordered = [Int]()
            var numbers = Array(repeating: 0, count: indices.count)
            var turns = numbers
            var previous: Message?
            var turn = 0
            var seen = Set<String>()
            for id in source.order + source.messages.map(\.id) where seen.insert(id).inserted {
                guard let index = lookup[id] else { previous = nil; continue }
                let message = source.messages[index]
                if let last = previous, last.role == message.role, last.sentAt != nil, last.sentAt == message.sentAt,
                   last.phase == message.phase, last.text == message.text, last.attachments == message.attachments {
                    numbers[index] = ordered.count
                    turns[index] = turn
                    continue
                }
                previous = message
                if message.role == .user { turn += 1 }
                ordered.append(index)
                numbers[index] = ordered.count
                turns[index] = turn
            }
            positions = lookup
            sequence = ordered
            self.numbers = numbers
            self.turns = turns
        }
    }

    private func reference(_ entry: MemoryQueryStore.Entry, _ session: ArchivedSession, _ position: Int, offset: Int? = nil) -> String {
        let prefix = "wm1.\(key(entry.row)).\(position)" + (offset.map { ".\($0)" } ?? "")
        let proof = Self.encode([prefix, session.id, String(entry.row.version), entry.bodyStamp ?? "", session.messages[position].id])
        return prefix + "." + SHA256Hex.hash(string: proof)
    }

    private func metadata(_ entry: MemoryQueryStore.Entry, _ timeline: Timeline, _ position: Int) -> Object {
        let session = timeline.session
        let row = entry.row
        let message = session.messages[position]
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = MemoryArguments.beijing
        formatter.formatOptions.insert(.withFractionalSeconds)
        return [
            "reference": reference(entry, session, position),
            "device": MemoryRedactor.clip(MemoryRedactor.clean(row.deviceName), 64),
            "deviceKey": String(SHA256Hex.hash(string: row.deviceID).prefix(12)),
            "agent": row.agent.rawValue, "version": row.version, "turn": timeline.turns[position],
            "messageNumber": timeline.numbers[position],
            "title": MemoryRedactor.clip(MemoryRedactor.clean(session.title), 100),
            "project": MemoryRedactor.clip(MemoryRedactor.clean(session.projectName ?? ""), 80),
            "role": message.role.rawValue, "sentAt": message.sentAt.map(formatter.string) as Any? ?? NSNull(),
            "syncStatus": ["已上传", "本地可读", "待上传", "待同步"].contains(row.status) ? row.status : "本机快照"
        ]
    }

    private func attachments(_ message: Message) -> [Object] {
        message.attachments.prefix(32).compactMap { file -> Object? in
            guard !file.needsConfirmation, file.availability != .sensitivePending,
                  !Redactor.isSensitiveAttachmentName(file.name), !file.name.contains("/"), !file.name.contains("\\") else { return nil }
            return ["name": MemoryRedactor.clip(MemoryRedactor.clean(file.name), 120),
                    "kind": ["image","file","audio","video"].contains(file.kind) ? file.kind : "file",
                    "size": file.size as Any? ?? NSNull(), "availability": file.availability.rawValue]
        }
    }

    private func context(_ raw: String, _ request: MemoryArguments, _ store: MemoryQueryStore) throws -> Object {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard (4...5).contains(parts.count), parts[0] == "wm1", let position = Int(parts[2]), position >= 0 else {
            throw MemoryToolError.invalidParameters("请传入有效的 reference。")
        }
        let expired = MemoryToolError("reference_stale", "引用已失效或属于其他资料库，请重新检索。")
        guard let entry = store.catalog.values.first(where: { key($0.row) == parts[1] }) else { throw expired }
        let session = try store.load(entry)
        let offset = parts.count == 5 ? Int(parts[3]) : nil
        guard session.messages.indices.contains(position), raw == reference(entry, session, position, offset: offset) else { throw expired }
        let timeline = Timeline(session)
        let anchor = timeline.numbers[position] - 1
        guard timeline.sequence.indices.contains(anchor) else { throw expired }
        var items = [Object]()
        for number in max(0, anchor - request.before)..<min(timeline.sequence.count, anchor + request.after + 1) {
            let index = number == anchor ? position : timeline.sequence[number]
            let message = session.messages[index]
            try store.verify(message, session: session, row: entry.row, position: index)
            var item = metadata(entry, timeline, index)
            let clean = MemoryRedactor.clean(message.text)
            let focus = index == position ? offset : nil
            let length = clean.unicodeScalars.count
            if let focus, !(0..<length).contains(focus) { throw expired }
            let start = min(max(0, (focus ?? 0) - 350), max(0, length - 1200))
            let end = min(length, start + 1200)
            let excerpt = String(clean.unicodeScalars.dropFirst(start).prefix(end - start))
            item["anchor"] = position == index
            if position == index { item["reference"] = raw }
            item["text"] = (start > 0 ? "…" : "") + excerpt + (end < length ? "…" : "")
            item["truncated"] = start > 0 || end < length || message.text.utf8.count > 262144
            item["truncatedBefore"] = start > 0
            item["truncatedAfter"] = end < length
            item["attachments"] = Array(attachments(message).prefix(3))
            items.append(item)
        }
        return ["reference": raw, "messages": items, "anchor": anchor + 1]
    }

    private func search(_ request: MemoryArguments, _ store: MemoryQueryStore) throws -> Object {
        let rows = try store.candidates(request)
        var results = [Object]()
        var sessions = [String: Timeline]()
        var warnings = Set<String>()
        for entry in store.catalog.values {
            if entry.row.status == "本机缓存" { warnings.insert("old_cache") }
            else if entry.bodyStamp == nil || entry.row.status == "待同步" { warnings.insert("not_synced") }
        }
        var truncated = rows.count > 512
        var rejected = Set<String>()
        var issue: MemoryToolError?
        let terms = request.terms
        for pair in rows.prefix(512) {
            if results.count >= request.limit { truncated = true; break }
            let path = pair[0]
            if rejected.contains(path) { continue }
            do {
                guard let entry = store.catalog[path] else { throw MemoryQueryStore.stale }
                if sessions[path] == nil {
                    guard sessions.count + rejected.count < 64 else { truncated = true; break }
                    sessions[path] = Timeline(try store.load(entry))
                }
                guard let timeline = sessions[path], let position = timeline.positions[pair[1]] else {
                    throw MemoryQueryStore.stale
                }
                let session = timeline.session
                let message = session.messages[position]
                if let role = request.role, message.role != role { continue }
                if let project = request.project, !MemoryRedactor.clean(session.projectName ?? "").localizedCaseInsensitiveContains(project) { continue }
                try store.verify(message, session: session, row: entry.row, position: position)
                var item = metadata(entry, timeline, position)
                let files = attachments(message)
                if request.tool == .searchArtifacts {
                    for file in files {
                        guard let name = file["name"] as? String, terms.allSatisfy({ name.localizedCaseInsensitiveContains($0) }) else { continue }
                        if results.count == request.limit { truncated = true; break }
                        results.append(item.merging(file) { _, value in value })
                    }
                } else {
                    let text = MemoryRedactor.clean(message.text)
                    let fields = [text] + files.compactMap { $0["name"] as? String } +
                        (position == 0 ? [item["title"], item["project"]].compactMap { $0 as? String } : [])
                    guard terms.allSatisfy({ term in fields.contains { $0.localizedCaseInsensitiveContains(term) } }) else { continue }
                    let term = terms.first { text.range(of: $0, options: .caseInsensitive) != nil }
                    if let term, let match = text.range(of: term, options: .caseInsensitive) {
                        let offset = text.unicodeScalars.distance(from: text.startIndex, to: match.lowerBound)
                        item["reference"] = reference(entry, session, position, offset: offset)
                    }
                    item["snippet"] = MemoryRedactor.clip(text, 240, around: term)
                    item["attachments"] = Array(files.prefix(3))
                    results.append(item)
                }
            } catch let error as MemoryToolError {
                warnings.insert(error.code)
                rejected.insert(path)
                issue = error
            }
        }
        if results.isEmpty {
            if let issue { throw issue }
            if store.catalog.values.allSatisfy({ $0.row.status == "本机缓存" }) { throw MemoryQueryStore.old }
            if store.catalog.values.allSatisfy({ $0.bodyStamp == nil }) { throw MemoryQueryStore.pending }
            let stamps = try store.query("SELECT path,stamp FROM indexed_paths LIMIT 20001", [])
            guard stamps.count <= 20000 else { throw MemoryQueryStore.budget }
            let published = Dictionary(stamps.map { ($0[0], $0[1]) }, uniquingKeysWith: { first, _ in first })
            if store.catalog.values.contains(where: { entry in
                guard let stamp = entry.stamp else { return false }
                return stamp != published[entry.row.id]
            }) { throw MemoryQueryStore.stale }
            if try store.query("SELECT 1 FROM docs LIMIT 1", []).isEmpty { throw MemoryQueryStore.stale }
        }
        return ["results": results, "matches": results.count, "truncated": truncated, "warnings": warnings.sorted()]
    }
}
