import Foundation

extension SessionBuilder {
    mutating func consumeWorkBuddy(_ type: String, _ root: JSONValue) {
        let provider = root["providerData"]
        let parent = root["parentId"].stringValue
        switch type {
        case "session-meta":
            session.createdAt = session.createdAt ?? timestamp
            if session.title == nil, let title = root["meta"]["codebuddy.ai/sessionTitle"].arrayValue?.last?["aiTitle"].stringValue {
                session.title = redactor.redact(title).text
            }
            if root["isBackgroundAutomation"].boolValue == true || root["is_background_automation"].boolValue == true {
                session.isAutomation = true
            }
            if let related = root["parentSessionId"].stringValue, !related.isEmpty {
                session.isSubagent = true
                session.parentSessionID = "workbuddy:" + redactor.redact(related).text
            }
        case "ai-title":
            if let title = root["aiTitle"].stringValue, !title.isEmpty {
                let clean = redactor.redact(title).text
                if session.title == nil { session.title = clean }
                emit(.titleChanged(title: clean, at: timestamp))
            }
        case "message":
            guard let role = MessageRole(rawValue: root["role"].stringValue ?? "") else { return }
            // A context compaction is marked structurally by the client, never guessed from
            // the text and never by a word in it: the two booleans the client sets are the
            // whole test. The message is archived as it was, in its place, only flagged so the
            // reader shows it as a program action instead of a reply or a question.
            let compaction = provider["isCompactInternal"].boolValue == true || provider["isCompacted"].boolValue == true
            message(role: role, content: root["content"], channel: "workbuddy",
                    phase: compaction ? .compaction : nil, parent: parent)
            if compaction { emit(.turnMarker(kind: "context_compacted", at: timestamp)) }
            if role == .assistant {
                model(provider["requestModelName"].stringValue ?? provider["model"].stringValue)
                usage(provider["usage"])
            }
        case "function_call":
            call(root["callId"].stringValue, name: root["name"].stringValue, arguments: root["arguments"], parent: parent)
            usage(root["message"]["usage"])
        case "function_call_result":
            result(root["callId"].stringValue, name: root["name"].stringValue, output: root["output"], status: root["status"].stringValue)
        case "acp-terminal-state":
            let reason = redactor.redact(root["stopReason"].stringValue ?? "unknown").text
            emit(.turnMarker(kind: root["error"].isNull ? "acp-terminal:" + reason : "acp-error", at: timestamp))
            for file in provider["turnFileChanges"].arrayValue ?? [] {
                if let path = file["path"].stringValue { change(path, operation: file["operation"].stringValue) }
            }
        case "file-history-snapshot":
            if root["snapshot"]["trackedFileBackups"].objectValue?.isEmpty == false {
                emit(.turnMarker(kind: "file-history-snapshot", at: timestamp))
            }
        case "context-usage":
            let ordered = (root["usageByCategory"].objectValue ?? [:]).sorted { $0.key < $1.key }
            var categories: [String: Int] = [:]
            for (index, entry) in ordered.enumerated() { categories["category\(index + 1)"] = entry.value.intValue }
            let sample = Usage(contextTokens: root["contextTokens"].intValue, byCategory: categories, recordedAt: timestamp)
            if !sample.isEmpty { emit(.usage(sample)) }
        default: break
        }
    }
}
