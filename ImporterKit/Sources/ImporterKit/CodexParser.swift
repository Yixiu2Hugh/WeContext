import Foundation

extension SessionBuilder {
    mutating func consumeCodex(_ type: String, _ payload: JSONValue) {
        switch type {
        case "session_meta":
            let source = payload["source"]
            let kind = payload["thread_source"].stringValue ?? source.stringValue
            if !source["subagent"].isNull || kind == "subagent" || kind == "guardian_review" {
                session.isSubagent = true
            }
            if !source["automation"].isNull || kind == "automation" || kind == "background_automation"
                || payload["automation_id"].stringValue?.isEmpty == false {
                session.isAutomation = true
            }
            setProject(payload["cwd"].stringValue)
            session.createdAt = payload["timestamp"].dateValue ?? timestamp
            session.cliVersion = payload["cli_version"].stringValue.map { redactor.redact($0).text }
            let parent = payload["history_base"]["thread_id"].stringValue ?? payload["forked_from_id"].stringValue
                ?? payload["source"]["subagent"]["thread_spawn"]["parent_thread_id"].stringValue
            session.parentSessionID = parent.map { "codex:" + redactor.redact($0).text }
        case "turn_context":
            state.turnID = payload["turn_id"].stringValue.map { redactor.redact($0).text }
            model(payload["model"].stringValue)
        case "response_item":
            switch payload["type"].stringValue {
            case "message":
                guard let role = MessageRole(rawValue: payload["role"].stringValue ?? "") else { return }
                // The phase word on an ordinary message says commentary or final, nothing
                // else: a message is never a compaction because of the word it carries.
                message(role: role, content: payload["content"], channel: "response", phase: SessionBuilder.recordedPhase(payload["phase"].stringValue))
            case "function_call", "custom_tool_call":
                let args = payload["arguments"].isNull ? payload["input"] : payload["arguments"]
                call(payload["call_id"].stringValue, name: payload["name"].stringValue, arguments: args)
            case "function_call_output", "custom_tool_call_output":
                result(payload["call_id"].stringValue, name: payload["name"].stringValue, output: payload["output"], status: payload["status"].stringValue)
            default: break
            }
        case "event_msg":
            consumeEvent(payload)
        case "compacted":
            // A context compaction: the client replaced the conversation it keeps with a
            // summary. It is a program action, not a reply, so it is archived as one marker
            // plus the summary text the client kept, in the order it happened. Nothing in the
            // replacement history is archived: that is the rebuilt context, not the conversation.
            // Only this event makes a compaction; a phase word on another record never does.
            emit(.turnMarker(kind: "context_compacted", at: timestamp))
            message(role: .assistant, content: payload["message"], channel: "compaction", phase: .compaction)
        default: break
        }
    }

    private mutating func consumeEvent(_ payload: JSONValue) {
        let type = payload["type"].stringValue ?? ""
        switch type {
        case "item_completed":
            let item = payload["item"]
            switch item["type"].stringValue {
            case "UserMessage", "AgentMessage":
                let user = item["type"].stringValue == "UserMessage"
                message(role: user ? .user : .assistant, content: item["content"], channel: "item", phase: SessionBuilder.recordedPhase(item["phase"].stringValue))
            case "CommandExecution":
                let args = redactor.redact(item["command"].anyText ?? "")
                let output = redactor.redact(item["aggregated_output"].stringValue ?? "")
                let status = item["status"].stringValue
                let failed = status == "failed" || (item["exit_code"].intValue ?? 0) != 0
                let start = payload["started_at_ms"].doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) }
                let end = payload["completed_at_ms"].doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) }
                emit(.toolCall(ToolCall(id: recordID, callID: recordID, name: "shell", arguments: args.text,
                                        output: output.text, outputText: output.text,
                                        status: failed ? .error : (status == "completed" ? .success : .unknown),
                                        startedAt: start ?? timestamp, completedAt: end ?? timestamp,
                                        turnID: state.turnID, redactionCount: args.count + output.count)))
            case "FileChange":
                for (path, detail) in (item["changes"].objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                    change(path, operation: detail["type"].stringValue, detail: detail)
                }
            case "FunctionCallOutput":
                result(item["call_id"].stringValue, name: item["name"].stringValue, output: item["output"], status: item["status"].stringValue)
            default: break
            }
        case "user_message", "agent_message":
            let images = (payload["local_images"].arrayValue ?? []) + (payload["images"].arrayValue ?? [])
            let refs = images.enumerated().map { attachment($0.element.stringValue, index: $0.offset) }
            message(role: type == "user_message" ? .user : .assistant, content: payload["message"],
                    channel: "event", phase: SessionBuilder.recordedPhase(payload["phase"].stringValue), extra: refs)
        case "token_count":
            let info = payload["info"]
            usage(info["total_token_usage"].isNull ? info["last_token_usage"] : info["total_token_usage"],
                  window: info["model_context_window"].intValue)
        case "task_started", "task_complete", "turn_aborted":
            if type == "task_started" {
                state.turnID = payload["turn_id"].stringValue.map { redactor.redact($0).text }
                state.previousMessage = nil
            }
            let label = type == "task_complete" && !payload["error"].isNull ? "task_failed" : type
            emit(.turnMarker(kind: label, at: timestamp))
        default: break
        }
    }
}
