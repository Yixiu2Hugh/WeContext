import Foundation

extension ImporterKit {
    private struct Turn {
        let key: String
        let date: Date
        var lines = [String]()
        var question: String { lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func questions(_ data: Data, _ builder: inout SessionBuilder) -> [Turn] {
        guard let text = String(data: data, encoding: .utf8) else { builder.warn("需求编码异常"); return [] }
        var turns = [Turn]()
        var fence: String?
        var comment = false
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let delimiter = fence {
                if trimmed.hasPrefix(delimiter), trimmed.allSatisfy({ $0 == delimiter.first }) { fence = nil }
            } else if comment || trimmed.hasPrefix("<!--") {
                comment = !trimmed.contains("-->")
                continue
            } else if trimmed.hasPrefix("~~~") || trimmed.hasPrefix("```") {
                fence = String(trimmed.prefix { $0 == trimmed.first })
            } else if line.hasPrefix("## ["), trimmed.hasSuffix("] 需求") {
                let key = String(trimmed.dropFirst(4).dropLast("] 需求".count))
                guard key.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{1,9}Z$"#, options: .regularExpression) != nil,
                      let date = ISO8601.date(from: key), turns.last.map({ $0.date <= date && $0.key != key }) ?? true
                else { builder.warn("需求时间异常"); return turns }
                turns.append(Turn(key: key, date: date))
                continue
            }
            if !turns.isEmpty { turns[turns.count - 1].lines.append(line) }
        }
        if turns.isEmpty || turns.contains(where: { $0.question.isEmpty }) { builder.warn("需求不完整") }
        return turns
    }

    private struct Row: Decodable {
        struct Call: Decodable {
            struct Function: Decodable { let name: String }
            let id: String
            let function: Function
        }
        let role: String
        let content: String?
        let tool_calls: [Call]?
        let tool_call_id: String?
        let is_error: Bool?
    }

    static func parseTask(_ data: [Data], _ options: ScanOptions, _ builder: inout SessionBuilder) throws {
        let turns = questions(data[0], &builder)
        guard !turns.isEmpty else { return }
        var groups = [[Row]]()
        let decoder = JSONDecoder()
        var reliable = builder.session.completeness == .complete
        for bytes in data[1].split(separator: 10) {
            if bytes.endIndex == data[1].endIndex {
                builder.warn("任务末行未写完")
                break
            }
            try Task.checkCancellation()
            guard bytes.count <= options.maxLineBytes, let row = try? decoder.decode(Row.self, from: bytes) else {
                builder.warn("任务记录损坏或未写完")
                break
            }
            if row.role == "system" || row.role == "developer" { continue }
            guard ["assistant", "tool", "user"].contains(row.role) else { builder.warn("未知任务记录"); break }
            if groups.isEmpty || row.role == "user" { groups.append([]) }
            groups[groups.count - 1].append(row)
        }
        // Only an implicit first question is allowed. Never align from the tail.
        reliable = reliable && groups.count == turns.count && zip(groups, turns).allSatisfy { group, turn in
            guard let first = group.first else { return false }
            return first.role == "user" ? first.content?.trimmingCharacters(in: .whitespacesAndNewlines) == turn.question : first.role == "assistant"
        }
        if !reliable { builder.warn("无法确认回复对应的需求，仅保留提问") }
        for (i, turn) in turns.enumerated() where !turn.question.isEmpty {
            let tid = DigestHelper.stableID(builder.session.sessionID, turn.key)
            func message(_ raw: String, _ role: MessageRole, _ index: Int, _ b: inout SessionBuilder) {
                let visible = raw.replacingOccurrences(of: #"(?is)<(think|thinking|reasoning|system|analysis)\b[^>]*>.*?(?:</\1>|\z)|(?m)^(?:密码|口令|密钥|令牌)\s*[:：=].*$"#, with: "", options: .regularExpression)
                let safe = b.redactor.redact(visible)
                guard !safe.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { b.warn("正文为空"); return }
                b.emit(.message(Message(id: DigestHelper.stableID(tid, role.rawValue, String(index)), role: role,
                    sentAt: turn.date, text: safe.text, segments: [TextSegment(text: safe.text)],
                    phase: role == .assistant ? .final : nil, turnID: tid, redactionCount: safe.count)))
            }
            message(turn.question, .user, 0, &builder)
            guard reliable else { continue }
            var pending = [String: Int]()
            var answered = false
            for (n, row) in groups[i].enumerated() {
                if row.role == "tool" {
                    guard let id = row.tool_call_id, let position = pending.removeValue(forKey: id),
                          case .toolCall(var tool) = builder.session.events[position] else { builder.warn("工具结果未匹配"); continue }
                    tool.status = row.is_error.map { $0 ? .error : .success } ?? .unknown
                    builder.session.events[position] = .toolCall(tool)
                } else if row.role == "assistant" {
                    if let body = row.content, !body.isEmpty {
                        message(body, .assistant, n, &builder)
                        answered = true
                    }
                    if row.tool_calls?.isEmpty == false { answered = false }
                    for (k, call) in (row.tool_calls ?? []).enumerated() {
                        let raw = call.function.name
                        let name = raw.range(of: #"^[A-Za-z][A-Za-z0-9_.-]{0,63}$"#, options: .regularExpression) != nil && builder.redactor.redact(raw).count == 0 ? raw : "工具"
                        pending[call.id] = builder.session.events.count
                        builder.emit(.toolCall(ToolCall(id: DigestHelper.stableID(tid, String(n), String(k)),
                            callID: nil, name: name, startedAt: turn.date, turnID: tid)))
                    }
                }
            }
            if !answered || !pending.isEmpty { builder.warn("任务回复尚不完整") }
        }
    }
}
