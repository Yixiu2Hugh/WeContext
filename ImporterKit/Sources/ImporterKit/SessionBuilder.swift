import Foundation

struct SessionBuilder {
    var contextText: ((String) -> String)?
    var session: ParsedSession
    var state: ResumeState
    var attachmentLimit: Int
    var indices: [String: Int] = [:]
    var line = 0
    var timestamp: Date?
    var recordID = ""
    var nativeID: String?
    private var sawUserMessage = false
    let redactor = Redactor()

    init(_ snapshot: SourceSnapshot, state: ResumeState, limit: Int) {
        self.state = state
        self.attachmentLimit = max(0, limit)
        self.session = ParsedSession(
            source: snapshot.source, sessionID: snapshot.sessionID, parentSessionID: snapshot.parentSessionID,
            title: snapshot.title, projectPath: snapshot.projectPath, projectName: snapshot.projectName,
            model: snapshot.model, createdAt: snapshot.createdAt, updatedAt: snapshot.updatedAt,
            isDeleted: snapshot.isDeleted, status: snapshot.status, cwd: snapshot.projectPath,
            sourceFiles: snapshot.transcriptURLs
        )
    }

    mutating func warn(_ reason: String, at number: Int? = nil) {
        session.completeness = .partial
        session.warnings.append(ImportWarning(line: number, reason: reason))
    }

    mutating func consume(_ data: Data, number: Int) {
        if data.isEmpty || data.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) { return }
        line = number
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let type = root["type"].stringValue else {
            warn("JSON 行损坏或缺少事件类型", at: line)
            return
        }
        let codex = session.source == .codex
        let payload = codex ? root["payload"] : root
        let item = payload["type"].stringValue == "item_completed" ? payload["item"] : payload
        nativeID = item["id"].stringValue.flatMap { $0.isEmpty ? nil : $0 }
        timestamp = root["timestamp"].dateValue
        recordID = nativeID.map { redactor.redact($0).text } ?? DigestHelper.hex(data)
        if codex {
            consumeCodex(type, payload)
        } else {
            if session.cwd == nil { setProject(root["cwd"].stringValue) }
            consumeWorkBuddy(type, root)
        }
    }

    mutating func setProject(_ path: String?) {
        guard let path, !path.isEmpty else { return }
        let safe = redactor.redact(path).text
        session.cwd = safe
        session.projectPath = safe
        session.projectName = (safe as NSString).lastPathComponent
    }

    mutating func emit(_ event: ParsedEvent, update: Bool = false) {
        let key = DigestHelper.stableID(event.id)
        let fresh = state.seen.insert(key).inserted
        guard fresh || update else { return }
        if let index = indices[key] {
            session.events[index] = event
        } else {
            indices[key] = session.events.count
            session.events.append(event)
        }
    }

    mutating func model(_ value: String?) {
        guard let value, !value.isEmpty else { return }
        let name = redactor.redact(value).text
        guard name != state.model else { return }
        state.model = name
        session.model = name
        session.modelSwitches.append(ModelSwitch(model: name, at: timestamp))
        emit(.modelChanged(model: name, at: timestamp))
    }

    /// The phase a raw record carries, as the archive stores it. A record that says
    /// "commentary" is an interim update; any other phase word is a final answer, and a record
    /// with no phase word is not marked. The phase word is never "compaction": that phase is
    /// set only by a structured compaction event, never by a word on an ordinary message.
    static func recordedPhase(_ raw: String?) -> MessagePhase? {
        guard let raw else { return nil }
        return raw == "commentary" ? .commentary : .final
    }

    /// Whether a record on one channel repeats the one before it on another.
    ///
    /// Two copies of one final answer are one record, whether both carry the word
    /// `final_answer` or one of them carries no phase word at all (the event stream writes a
    /// final answer without one, the stored item with it). Two copies with the same explicit
    /// word are one record, whatever the word is. Anything else is two records: a compaction
    /// summary is never a reply, and an interim update (`commentary`) and a final answer are
    /// different things even when their text is the same, so neither swallows the other.
    static func sameReplyRecorded(_ previous: MessagePhase?, _ current: MessagePhase?) -> Bool {
        switch (previous, current) {
        case (.compaction, _), (_, .compaction):
            return false
        case (.commentary, .commentary):
            return true
        case (.commentary, _), (_, .commentary):
            return false
        default:
            return true
        }
    }

    mutating func message(role: MessageRole, content: JSONValue, channel: String,
                          phase: MessagePhase? = nil, parent: String? = nil, extra: [Attachment] = []) {
        var segments: [TextSegment] = []
        var attachments = extra
        var count = 0
        for (index, part) in (content.arrayValue ?? [content]).enumerated() {
            switch part["type"].stringValue ?? "text" {
            case "text", "input_text", "output_text":
                guard var text = part.stringValue ?? part["text"].stringValue else { continue }
                if role == .user && isContext(text) {
                    guard let visible = contextText?(text), !visible.isEmpty else { continue }
                    text = visible
                }
                let clean = redactor.redact(text)
                count += clean.count
                segments.append(TextSegment(text: clean.text))
            case "image_blob_ref", "input_image", "local_image", "image", "file", "input_file", "file_blob_ref":
                let image = part["image"].objectValue == nil ? part : part["image"]
                let path = image["blob_path"].stringValue ?? image["path"].stringValue
                    ?? part["image_url"].stringValue ?? part["image_url"]["url"].stringValue
                    ?? image["url"].stringValue ?? image.stringValue
                attachments.append(attachment(path, index: index, info: image, label: part["original_filename"].stringValue))
            default: continue
            }
        }
        let text = segments.map(\.text).joined(separator: "\n")
        guard !text.isEmpty || !attachments.isEmpty else { return }
        if role == .user && !sawUserMessage {
            sawUserMessage = true
            if text.hasPrefix("Automation: "), text.contains("\nAutomation ID: ") {
                session.isAutomation = true
            }
            if text.hasPrefix("You are working inside Orca, a multi-agent IDE. You are a dispatched worker."),
               text.contains("Your task ID is:") {
                session.isSubagent = true
            }
        }
        let fingerprint = DigestHelper.stableID(role.rawValue, text, attachments.map(\.name).joined())
        // The same text arriving on another channel is the same reply recorded twice, and the
        // second copy is dropped, as it always was. A compaction is not a reply: the summary a
        // client keeps can be worded exactly like the final answer that follows it, and
        // neither may swallow the other, so a compaction is never the same record as anything
        // else. Nor is an interim update the same record as a final answer, however alike
        // their wording: the client marks one "commentary" and the other "final_answer", and
        // both are kept. What is one reply recorded twice is an answer with no phase word on
        // the event stream and the same answer as the stored item marked "final_answer": the
        // phase words nil and final are the two ways one final answer is written down.
        if session.source == .codex, state.previousMessage == fingerprint, state.channel != channel,
           Self.sameReplyRecorded(state.previousPhase, phase) {
            state.previousMessage = nil
            return
        }
        state.previousMessage = fingerprint
        state.channel = channel
        state.previousPhase = phase
        let id = "message:" + recordID
        for index in attachments.indices {
            attachments[index].messageID = id
            if attachments[index].origin != .presented {
                attachments[index].origin = role == .user ? .userMessage : .assistantMessage
            }
        }
        let value = Message(id: id, role: role, sentAt: timestamp, text: text, segments: segments,
                            phase: phase,
                            attachments: attachments, turnID: state.turnID,
                            parentMessageID: parent.map { redactor.redact($0).text }, redactionCount: count)
        emit(.message(value))
    }

    private func isContext(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["# AGENTS.md instructions", "<environment_context>", "<permissions instructions>",
                "<INSTRUCTIONS>", "<turn_aborted>", "<subagent_notification>", "<system-reminder>", "<developer_instructions>",
                "<collaboration_mode>", "<user_instructions>", "<skills_instructions>"].contains { trimmed.hasPrefix($0) }
    }

    func attachment(_ path: String?, index: Int, info: JSONValue = .null, label: String? = nil) -> Attachment {
        let name = info["original_filename"].stringValue ?? label ?? info["name"].stringValue
        let blob = info["blob_id"].stringValue
        var value = Attachment(id: DigestHelper.stableID(session.sessionID, recordID, String(index)),
                               name: redactor.redact(name ?? "attachment-\(index + 1)").text,
                               kind: blob == nil ? .file : .blob, mime: info["mime"].stringValue,
                               size: info["size"].intValue, blobID: blob.map { redactor.redact($0).text }, availability: .missing)
        guard let path else { return value }
        if path.hasPrefix("data:") {
            value.kind = .image
            guard let comma = path.firstIndex(of: ","), path[..<comma].hasSuffix(";base64") else { return value }
            let mime = String(path[..<comma].dropFirst(5).dropLast(7))
            guard ["image/png","image/jpeg","image/webp","image/gif","image/heic"].contains(mime) else {
                value.availability = .unsafe
                return value
            }
            value.mime = mime
            if name == nil { value.name = "image-\(index + 1)." + mime.dropFirst(6) }
            let encoded = path[path.index(after: comma)...]
            guard encoded.utf8.count / 4 * 3 <= attachmentLimit + 2 else {
                value.availability = .tooLarge
                return value
            }
            guard let bytes = Data(base64Encoded: String(encoded)), !bytes.isEmpty else { return value }
            value.size = bytes.count
            value.availability = bytes.count > attachmentLimit ? .tooLarge : .embedded
            if value.availability == .embedded { value.embeddedData = bytes }
            return value
        }
        let location = path.hasPrefix("file://") ? URL(string: path)?.path ?? "" : path
        guard location.hasPrefix("/") else { return value }
        let local = URL(fileURLWithPath: location).standardizedFileURL.path
        if name == nil { value.name = redactor.redact((local as NSString).lastPathComponent).text }
        if value.mime?.hasPrefix("image/") == true { value.kind = .image }
        guard !SensitivePath.isUnsafe(path: local), !SensitivePath.isUnsafe(path: value.name),
              redactor.redact(local).count == 0 else {
            value.availability = .unsafe
            return value
        }
        value.sourcePath = local
        let manager = FileManager.default
        guard let attrs = try? manager.attributesOfItem(atPath: local) else { return value }
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              !SensitivePath.isUnsafe(path: URL(fileURLWithPath: local).resolvingSymlinksInPath().path) else {
            value.availability = .unsafe
            value.sourcePath = nil
            return value
        }
        value.size = (attrs[.size] as? NSNumber)?.intValue ?? value.size
        guard manager.isReadableFile(atPath: local) else { return value }
        value.availability = (value.size ?? 0) > attachmentLimit ? .tooLarge : .present
        return value
    }

    mutating func call(_ rawID: String?, name: String?, arguments: JSONValue, parent: String? = nil) {
        let key = redactor.redact(rawID ?? recordID).text
        let args = redactor.redact(arguments.anyText ?? "")
        let tool = ToolCall(id: key, callID: key, name: redactor.redact(name ?? "unknown").text,
                            arguments: args.text, startedAt: timestamp, parentMessageID: parent.map { redactor.redact($0).text },
                            turnID: state.turnID, redactionCount: args.count)
        guard !state.seen.contains(DigestHelper.stableID(ParsedEvent.toolCall(tool).id)) else { return }
        state.pending[key] = tool
        emit(.toolCall(tool))
        if name == "present_files" {
            let params = arguments.stringValue.map { JSONValue(data: Data($0.utf8)) } ?? arguments
            let files = params["files"].arrayValue ?? []
            let references = files.enumerated().map { index, file -> Attachment in
                var path = file.stringValue ?? file["path"].stringValue
                if let relative = path, !relative.hasPrefix("/"), !relative.contains(":"), let cwd = params["cwd"].stringValue ?? session.cwd,
                   cwd.hasPrefix("/") { path = (cwd as NSString).appendingPathComponent(relative) }
                return attachment(path, index: index, info: file)
            }
            if !references.isEmpty {
                var presented = references
                for index in presented.indices { presented[index].origin = .presented; presented[index].isPresented = true }
                message(role: .assistant, content: .null, channel: "present_files", parent: parent, extra: presented)
            }
        }
    }

    mutating func result(_ rawID: String?, name: String?, output: JSONValue, status: String?) {
        let key = redactor.redact(rawID ?? recordID).text
        let pending = state.pending.removeValue(forKey: key)
        var tool = pending ?? ToolCall(id: key, callID: key, name: redactor.redact(name ?? "unknown").text)
        let text = (output.arrayValue ?? [output]).compactMap { part -> String? in
            guard ["text", "input_text", "output_text"].contains(part["type"].stringValue ?? "text") else { return nil }
            return part.stringValue ?? part["text"].stringValue
        }.joined(separator: "\n")
        let clean = redactor.redact(text)
        tool.outputText = clean.text
        tool.output = clean.text
        tool.redactionCount += clean.count
        tool.completedAt = timestamp
        switch status?.lowercased() {
        case "error","failed","incomplete","cancelled","aborted","terminated","interrupted": tool.status = .error
        case "success","completed","succeeded": tool.status = .success
        default: tool.status = .unknown
        }
        emit(.toolCall(tool), update: pending != nil)
    }

    mutating func change(_ path: String, operation: String?, detail: JSONValue = .null) {
        let kind: FileChangeKind
        switch operation?.lowercased() {
        case "create", "add", "added": kind = .add
        case "delete", "remove", "deleted": kind = .delete
        case "move", "rename": kind = .move
        default: kind = detail["move_path"].stringValue == nil ? .update : .move
        }
        let move = detail["move_path"].stringValue
        let sensitive = SensitivePath.isUnsafe(path: path) || move.map(SensitivePath.isUnsafe) == true
        let diff = detail["unified_diff"].stringValue ?? detail["diff"].stringValue
        let safeDiff = redactor.redact(diff ?? "")
        let safeContent = redactor.redact(detail["content"].stringValue ?? "")
        session.redactionCount += safeDiff.count + safeContent.count
        let event = ParsedEvent.fileChange(FileChange(id: DigestHelper.stableID(recordID, path), path: redactor.redact(path).text,
                                                      kind: kind, diff: sensitive || diff == nil ? nil : safeDiff.text,
                                                      content: sensitive || safeContent.text.isEmpty ? nil : safeContent.text,
                                                      movePath: move.map { redactor.redact($0).text }, changedAt: timestamp))
        // One record can list the same path more than once (create then delete in the same
        // terminal state). Both share the event id, so without `update` the second one would be
        // dropped as a duplicate and the archive would keep showing a deleted file as present.
        // Updating replaces it in place: the position stays, the latest change wins.
        emit(event, update: state.seen.contains(DigestHelper.stableID(event.id)))
    }

    mutating func usage(_ data: JSONValue, window: Int? = nil) {
        var sample = Usage(recordedAt: timestamp)
        sample.inputTokens = data["inputTokens"].intValue ?? data["input_tokens"].intValue
        sample.outputTokens = data["outputTokens"].intValue ?? data["output_tokens"].intValue
        sample.totalTokens = data["totalTokens"].intValue ?? data["total_tokens"].intValue
        sample.cachedTokens = data["cached_input_tokens"].intValue ?? data["cache_read_input_tokens"].intValue
            ?? data["inputTokensDetails"][0]["cached_tokens"].intValue
        sample.reasoningTokens = data["reasoning_output_tokens"].intValue ?? data["outputTokensDetails"][0]["reasoning_tokens"].intValue
        sample.contextWindow = window
        if !sample.isEmpty { emit(.usage(sample)) }
    }
}
