import Foundation

// Frame and cursor parsing for `HappyClawWebSocketClient`. Kept out of the client file so the
// connection state machine stays under the 800-line limit; nothing here touches actor state.
extension HappyClawWebSocketClient {
    /// Applies one inbound frame to the resume cursor.
    ///
    /// The server keeps an in-memory, per-user sequence that restarts at 1 whenever the
    /// server process restarts. Its `ws_resume_ack.latestSeq` is authoritative: when it is
    /// lower than the client's cursor (including `0`), the cursor rewinds to it so that the
    /// following live frames (`seq` 1, 2, …) advance it again instead of being ignored and
    /// every later reconnect asking for an `afterSeq` the server will never reach.
    /// `regressed` marks such a rewind; the frames sent before the restart are lost.
    static func advanceCursor(_ current: Int, with raw: String) -> (seq: Int, regressed: Bool) {
        let next = advanceCursor(current, streamId: nil, with: raw)
        return (next.seq, next.regressed)
    }

    /// Stream-aware variant. A server that tags `ws_resume_ack` with `streamId` names the
    /// sequence space the cursor belongs to; a different `streamId` than the one the client
    /// last saw means the old sequence is meaningless (a restart or a new stream), so the
    /// cursor rewinds to the ack's `latestSeq` and the frame counts as `regressed` (a gap)
    /// even when the sequence numbers happen to line up. A missing `streamId` (older
    /// servers) keeps the previous one and falls back to the `latestSeq` comparison.
    static func advanceCursor(
        _ current: Int,
        streamId: String?,
        with raw: String
    ) -> (seq: Int, regressed: Bool, streamId: String?) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (current, false, streamId)
        }
        if (json["type"] as? String) == "ws_resume_ack",
           let latest = json["latestSeq"] as? Int, latest >= 0 {
            let ackStream = (json["streamId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let streamChanged = ackStream != nil && streamId != nil && ackStream != streamId
            return (latest, latest < current || streamChanged, ackStream ?? streamId)
        }
        if let seq = json["seq"] as? Int, seq > current {
            return (seq, false, streamId)
        }
        return (current, false, streamId)
    }

    static func extractSequence(from raw: String) -> Int? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let seq = json["seq"] as? Int, seq > 0 {
            return seq
        }
        if (json["type"] as? String) == "ws_resume_ack",
           let latest = json["latestSeq"] as? Int, latest > 0 {
            return latest
        }
        return nil
    }

    public static func parseFrame(_ raw: String) -> HappyClawSocketEvent? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return nil
        }

        let rawChatJid = (json["chatJid"] as? String)
            ?? (json["chat_jid"] as? String)
            ?? ""
        let agentId = json["agentId"] as? String
        let chatJid: String
        if let agentId, !agentId.isEmpty, !rawChatJid.isEmpty, !rawChatJid.contains("#agent:") {
            chatJid = SessionAddress.runtimeJid(workspaceJid: rawChatJid, sessionId: agentId)
        } else {
            chatJid = rawChatJid
        }

        func decode<T: Decodable>(_ object: Any?, as: T.Type) -> T? {
            guard let object, JSONSerialization.isValidJSONObject(object),
                  let bytes = try? JSONSerialization.data(withJSONObject: object) else { return nil }
            return try? JSONDecoder().decode(T.self, from: bytes)
        }
        switch type {
        case "usage_limit_wait":
            guard !rawChatJid.isEmpty else { return nil }
            return .usageLimitWait(UsageLimitWait(chatJid: rawChatJid, agentId: agentId, resumeAt: json["resumeAt"] as? String, waitCount: json["waitCount"] as? Int))
        case "work_item_updated":
            guard let item = decode(json["item"], as: WorkItem.self) else { return nil }
            return .workItemUpdated(item)
        case "automation_changed":
            guard let id = json["automationId"] as? String, !id.isEmpty else { return nil }
            return .automationChanged(id: id, deleted: json["deleted"] as? Bool ?? false)
        case "automation_run_updated":
            guard let id = json["automationId"] as? String, let run = decode(json["run"], as: AutomationRunRecord.self) else { return nil }
            return .automationRunUpdated(id: id, run: run)
        case "channel_account_status":
            guard let accountId = (json["accountId"] as? String) ?? (json["account_id"] as? String),
                  !accountId.isEmpty,
                  let transportStatus = (json["transportStatus"] as? String) ?? (json["transport_status"] as? String),
                  !transportStatus.isEmpty else { return nil }
            let lastError: OptionalPatchValue<String>
            let rawErrorKey: String? = json.keys.contains("lastError")
                ? "lastError"
                : (json.keys.contains("last_error") ? "last_error" : nil)
            if let key = rawErrorKey {
                if let text = json[key] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    lastError = trimmed.isEmpty ? .clear : .set(trimmed)
                } else {
                    lastError = .clear
                }
            } else {
                lastError = .unchanged
            }
            let connectedAt = (json["connectedAt"] as? String) ?? (json["connected_at"] as? String)
            return .channelAccountStatus(
                accountId: accountId,
                transportStatus: transportStatus,
                lastError: lastError,
                connectedAt: connectedAt
            )
        case "context_usage":
            guard !chatJid.isEmpty, let usage = decode(json, as: ContextUsage.self) else { return nil }
            return .contextUsage(chatJid: chatJid, usage: usage)
        case "runner_state":
            guard !chatJid.isEmpty, let state = json["state"] as? String, ["idle", "running"].contains(state) else { return nil }
            return .runnerState(chatJid: chatJid, state: state)
        case "ws_resume_ack":
            let replayed = (json["replayed"] as? Int) ?? 0
            let gap = (json["gap"] as? Bool) ?? false
            return .resumed(replayed: replayed, gap: gap)

        case "new_message":
            guard let msgObj = json["message"],
                  let msgData = try? JSONSerialization.data(withJSONObject: msgObj),
                  let msg = try? JSONDecoder().decode(ChatMessage.self, from: msgData) else {
                return nil
            }
            let effectiveJid: String
            if chatJid.contains("#agent:") {
                effectiveJid = chatJid
            } else if msg.chatJid.contains("#agent:") {
                effectiveJid = msg.chatJid
            } else if !chatJid.isEmpty {
                effectiveJid = chatJid
            } else if let agentId, !agentId.isEmpty {
                effectiveJid = SessionAddress.runtimeJid(workspaceJid: msg.chatJid, sessionId: agentId)
            } else {
                effectiveJid = msg.chatJid
            }
            guard !effectiveJid.isEmpty else { return nil }
            let resolvedMsg: ChatMessage
            if msg.chatJid.isEmpty {
                resolvedMsg = msg.with { $0.chatJid = effectiveJid }
            } else {
                resolvedMsg = msg
            }
            return .newMessage(chatJid: effectiveJid, message: resolvedMsg)

        case "message_deleted":
            guard let messageId = json["messageId"] as? String, !messageId.isEmpty else {
                return nil
            }
            let msgChatJid = (json["messageChatJid"] as? String) ?? ""
            let effectiveJid = msgChatJid.contains("#agent:") ? msgChatJid : (chatJid.isEmpty ? msgChatJid : chatJid)
            guard !effectiveJid.isEmpty else { return nil }
            return .messageDeleted(chatJid: effectiveJid, messageId: messageId)

        case "message_trace":
            guard let messageId = json["messageId"] as? String,
                  !messageId.isEmpty,
                  let turnId = json["turnId"] as? String,
                  !turnId.isEmpty else {
                return nil
            }
            let msgChatJid = (json["messageChatJid"] as? String) ?? ""
            let effectiveJid = msgChatJid.contains("#agent:") ? msgChatJid : (chatJid.isEmpty ? msgChatJid : chatJid)
            guard !effectiveJid.isEmpty else { return nil }
            return .messageTrace(chatJid: effectiveJid, messageId: messageId, turnId: turnId)

        case "agent_reply":
            let text = (json["text"] as? String) ?? ""
            let runId = json["runId"] as? String
            return .agentReply(chatJid: chatJid, text: text, runId: runId)

        case "stream_event":
            guard let event = json["event"] as? [String: Any],
                  let eventType = event["eventType"] as? String else {
                return nil
            }
            let questions = parseQuestions(from: event["toolInput"])
            let payload = StreamEventPayload(
                eventType: eventType,
                text: event["text"] as? String,
                thinkingDurationMs: event["thinkingDurationMs"] as? Int,
                toolUseId: event["toolUseId"] as? String,
                toolInput: Self.formatToolInput(event["toolInput"]),
                toolName: event["toolName"] as? String,
                skillName: event["skillName"] as? String,
                toolInputSummary: event["toolInputSummary"] as? String,
                toolResultPreview: event["toolResultPreview"] as? String,
                isError: event["isError"] as? Bool,
                taskId: event["taskId"] as? String,
                taskDescription: event["taskDescription"] as? String,
                taskStatus: event["taskStatus"] as? String,
                summary: event["summary"] as? String,
                statusText: event["statusText"] as? String,
                progress: event["progress"] as? Bool,
                questions: questions,
                todos: decode(event["todos"], as: [TodoItem].self),
                parentToolUseId: event["parentToolUseId"] as? String,
                isNested: event["isNested"] as? Bool,
                runId: json["runId"] as? String
            )
            return .streamEvent(chatJid: chatJid, payload: payload)

        case "active_run_snapshot":
            var runs: [ActiveRunEntry] = []
            if let rawRuns = json["runs"] as? [[String: Any]] {
                for entry in rawRuns {
                    guard let jid = entry["chatJid"] as? String,
                          let runId = entry["runId"] as? String else { continue }
                    runs.append(
                        ActiveRunEntry(
                            chatJid: jid,
                            runId: runId,
                            startedAt: entry["startedAt"] as? String,
                            phase: entry["phase"] as? String
                        )
                    )
                }
            }
            let queued = json["queuedChatJids"] as? [String] ?? []
            return .activeRunSnapshot(runs: runs, queuedChatJids: queued, usageLimitWaits: decode(json["usageLimitWaits"], as: [UsageLimitWait].self) ?? [])

        case "stream_snapshot":
            guard !chatJid.isEmpty,
                  let snap = json["snapshot"] as? [String: Any] else {
                return nil
            }
            let runId = json["runId"] as? String
            var tools: [StreamSnapshotActiveTool] = []
            if let rawTools = snap["activeTools"] as? [[String: Any]] {
                for item in rawTools {
                    guard let toolName = item["toolName"] as? String else { continue }
                    let toolUseId = (item["toolUseId"] as? String) ?? toolName
                    tools.append(
                        StreamSnapshotActiveTool(
                            toolUseId: toolUseId,
                            toolName: toolName,
                            toolInput: Self.formatToolInput(item["toolInput"]),
                            skillName: item["skillName"] as? String,
                            toolInputSummary: item["toolInputSummary"] as? String,
                            isNested: (item["isNested"] as? Bool) ?? false
                        )
                    )
                }
            }
            var progressEntries: [String] = []
            if let rawProgress = snap["progress"] as? [[String: Any]] {
                for item in rawProgress {
                    if let text = item["text"] as? String, !text.isEmpty {
                        progressEntries.append(text)
                    }
                }
            }
            let thinkingStartedAt: TimeInterval?
            if let num = snap["thinkingStartedAt"] as? Double {
                thinkingStartedAt = num
            } else if let num = snap["thinkingStartedAt"] as? Int {
                thinkingStartedAt = Double(num)
            } else {
                thinkingStartedAt = nil
            }
            let payload = StreamSnapshotPayload(
                partialText: (snap["partialText"] as? String) ?? "",
                thinkingText: (snap["thinkingText"] as? String) ?? "",
                thinkingDurationMs: snap["thinkingDurationMs"] as? Int,
                thinkingStartedAt: thinkingStartedAt,
                isThinking: (snap["isThinking"] as? Bool) ?? false,
                awaitingModel: (snap["awaitingModel"] as? Bool) ?? false,
                activeTools: tools,
                systemStatus: snap["systemStatus"] as? String,
                turnId: snap["turnId"] as? String,
                todos: decode(snap["todos"], as: [TodoItem].self) ?? [],
                progress: progressEntries
            )
            return .streamSnapshot(chatJid: chatJid, runId: runId, snapshot: payload)

        case "follow_up_update":
            guard !chatJid.isEmpty else { return nil }
            let items: [QueuedFollowUp]
            if let rawItems = json["items"],
               let itemsData = try? JSONSerialization.data(withJSONObject: rawItems),
               let decoded = try? JSONDecoder().decode([QueuedFollowUp].self, from: itemsData) {
                items = decoded
            } else {
                items = []
            }
            let transition: FollowUpTransition?
            if let rawTransition = json["transition"],
               !(rawTransition is NSNull),
               let tData = try? JSONSerialization.data(withJSONObject: rawTransition),
               let decoded = try? JSONDecoder().decode(FollowUpTransition.self, from: tData) {
                transition = decoded
            } else {
                transition = nil
            }
            return .followUpUpdate(chatJid: chatJid, items: items, transition: transition)

        case "run_started":
            return .runStarted(chatJid: chatJid, runId: json["runId"] as? String)

        case "run_finished":
            return .runFinished(chatJid: chatJid, runId: json["runId"] as? String)

        case "agent_error":
            let message = (json["error"] as? String) ?? (json["message"] as? String) ?? "运行失败"
            return .agentError(chatJid: chatJid, message: message)

        default:
            return nil
        }
    }

    private static func formatToolInput(_ value: Any?) -> String? {
        guard let object = value as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func parseQuestions(from raw: Any?) -> [StepQuestion]? {
        guard let dict = raw as? [String: Any] else { return nil }
        let items: [[String: Any]]
        if let list = dict["questions"] as? [[String: Any]] {
            items = list
        } else if dict["question"] is String {
            items = [dict]
        } else {
            return nil
        }

        let parsed: [StepQuestion] = items.prefix(4).compactMap { entry in
            guard let question = (entry["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !question.isEmpty else {
                return nil
            }
            let multi = (entry["multiSelect"] as? Bool) ?? false
            var options: [String] = []
            var descriptions: [String] = []
            if let rawOptions = entry["options"] as? [Any] {
                for item in rawOptions.prefix(10) {
                    if let optDict = item as? [String: Any],
                       let label = (optDict["label"] as? String) ?? (optDict["value"] as? String) {
                        options.append(label)
                        descriptions.append((optDict["description"] as? String) ?? "")
                    } else if let str = item as? String {
                        options.append(str)
                        descriptions.append("")
                    }
                }
            }
            guard !options.isEmpty else { return nil }
            return StepQuestion(
                question: question,
                multiSelect: multi,
                options: options,
                descriptions: descriptions
            )
        }
        return parsed.isEmpty ? nil : parsed
    }
}
