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
        HCPerf.measure(.wsFrame) { parseFrameUnmeasured(raw) }
    }

    private static func parseFrameUnmeasured(_ raw: String) -> HappyClawSocketEvent? {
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
        func decodeResilientArray<T: Decodable>(_ object: Any?, as _: T.Type, context: String) -> ResilientArray<T>? {
            guard let rawArray = object as? [Any],
                  JSONSerialization.isValidJSONObject(rawArray),
                  let bytes = try? JSONSerialization.data(withJSONObject: rawArray),
                  let decoded = try? JSONDecoder().decode(ResilientArray<T>.self, from: bytes) else {
                return nil
            }
            decoded.logDroppedIfNeeded(category: .websocket, context: context)
            return decoded
        }
        switch type {
        case "fleet_snapshot":
            guard let frame = FleetSnapshotWireFrame.decode(from: data) else { return nil }
            return .fleetSnapshot(frame)
        case "usage_limit_wait":
            guard !rawChatJid.isEmpty else { return nil }
            return .usageLimitWait(UsageLimitWait(chatJid: rawChatJid, agentId: agentId, resumeAt: json["resumeAt"] as? String, waitCount: json["waitCount"] as? Int))
        case "work_item_updated":
            guard let item = decode(json["item"], as: WorkItem.self) else { return nil }
            return .workItemUpdated(item)
        case "agent_status":
            let address = SessionAddress.split(rawChatJid)
            let id = agentId.flatMap { $0.isEmpty ? nil : $0 }
                ?? (json["agent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? address.sessionId
            guard !address.workspaceJid.isEmpty, let id, !id.isEmpty,
                  let status = json["status"] as? String, !status.isEmpty else { return nil }

            let patch: OptionalPatchValue<String>
            switch json["sourceKind"] ?? json["source_kind"] {
            case is NSNull: patch = .clear
            case let value as String: patch = value.isEmpty ? .clear : .set(value)
            default: patch = .unchanged
            }
            return .agentStatus(AgentStatusEvent(
                workspaceJid: address.workspaceJid, agentId: id, status: status,
                name: json["name"] as? String, kind: json["kind"] as? String,
                prompt: json["prompt"] as? String,
                resultSummary: (json["resultSummary"] ?? json["result_summary"]) as? String,
                titleGenerating: (json["titleGenerating"] ?? json["title_generating"]) as? Bool,
                spawnedFromJid: (json["spawnedFromJid"] ?? json["spawned_from_jid"]) as? String,
                sourceKindPatch: patch
            ))
        case "background_tasks_updated":
            let splitRaw = SessionAddress.split(rawChatJid)
            let resolvedWorkspaceJid = splitRaw.workspaceJid
            let resolvedAgentId = (agentId?.isEmpty == false ? agentId : nil)
                ?? (json["agent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? splitRaw.sessionId
            guard !resolvedWorkspaceJid.isEmpty,
                  let resolvedAgentId, !resolvedAgentId.isEmpty,
                  let rawTasks = json["tasks"] as? [Any],
                  let decoded = decodeResilientArray(
                      rawTasks,
                      as: SessionBackgroundTask.self,
                      context: "WS background_tasks_updated.tasks"
                  ) else {
                return nil
            }
            if !rawTasks.isEmpty && decoded.elements.isEmpty {
                return nil
            }
            return .backgroundTasksUpdated(
                chatJid: resolvedWorkspaceJid,
                agentId: resolvedAgentId,
                tasks: decoded.elements
            )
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
            guard let msg = decode(json["message"], as: ChatMessage.self) else { return nil }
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
            let runId = (json["runId"] as? String) ?? (json["run_id"] as? String)
            return .agentReply(chatJid: chatJid, text: text, runId: runId)

        case "stream_event":
            guard let event = json["event"] as? [String: Any],
                  let eventType = (event["eventType"] as? String) ?? (event["event_type"] as? String) else {
                return nil
            }
            let questions = parseQuestions(from: event["toolInput"])
            let permissionDict = event["permissionDenied"] as? [String: Any]
            let permissionReason = (permissionDict?["reason"] as? String)
                ?? (permissionDict?["message"] as? String)
                ?? (event["permissionDeniedReason"] as? String)
            let resolvedToolUseId = (event["toolUseId"] as? String)
                ?? (event["tool_use_id"] as? String)
                ?? (permissionDict?["toolUseId"] as? String)
            let resolvedToolName = (event["toolName"] as? String)
                ?? (permissionDict?["toolName"] as? String)
            let resolvedPreview = (event["toolResultPreview"] as? String)
                ?? (event["toolResult"] as? String)
            let resolvedSummary = (event["summary"] as? String)
                ?? (event["taskSummary"] as? String)
                ?? (event["task_summary"] as? String)
            let resultFacts = decode(
                Self.firstNonNullValue(in: event, keys: "toolResultFacts", "resultFacts"),
                as: StepResultFacts.self
            )
            let todos = decodeResilientArray(event["todos"], as: TodoItem.self, context: "WS stream_event.todos")?.elements
            let outerTaskId = (event["taskId"] as? String) ?? (event["task_id"] as? String)
            let workflowRunRaw = Self.backfillWorkflowRunTaskId(
                Self.firstNonNullValue(in: event, keys: "workflowRun", "workflow_run"),
                fallbackTaskId: outerTaskId ?? resolvedToolUseId
            )
            let workflowRun = decode(workflowRunRaw, as: WorkflowRunSnapshot.self)
            let taskPatch = decode(
                Self.firstNonNullValue(in: event, keys: "taskPatch", "task_patch"),
                as: StreamTaskPatch.self
            )
            let sdkTaskUsage = decode(
                Self.firstNonNullValue(in: event, keys: "sdkTaskUsage", "sdk_task_usage"),
                as: SDKTaskUsage.self
            )
            let parentToolUseId = (event["parentToolUseId"] as? String) ?? (event["parent_tool_use_id"] as? String)
            let isNested = (event["isNested"] as? Bool) ?? (event["is_nested"] as? Bool)
            let isNestedEvent = (isNested == true) || !(parentToolUseId?.isEmpty ?? true)
            let payload = StreamEventPayload(
                eventType: eventType,
                text: event["text"] as? String,
                thinkingDurationMs: event["thinkingDurationMs"] as? Int,
                toolUseId: resolvedToolUseId,
                toolInput: Self.formatToolInput(event["toolInput"]),
                toolName: resolvedToolName,
                skillName: event["skillName"] as? String,
                toolInputSummary: event["toolInputSummary"] as? String,
                toolResultPreview: resolvedPreview,
                resultFacts: resultFacts,
                permissionDeniedReason: permissionReason,
                isError: event["isError"] as? Bool,
                taskId: (event["taskId"] as? String) ?? (event["task_id"] as? String),
                taskDescription: (event["taskDescription"] as? String) ?? (event["task_description"] as? String),
                taskStatus: (event["taskStatus"] as? String) ?? (event["task_status"] as? String),
                summary: resolvedSummary,
                statusText: (event["statusText"] as? String) ?? (event["status_text"] as? String),
                progress: event["progress"] as? Bool,
                questions: questions,
                todos: todos,
                parentToolUseId: parentToolUseId,
                isNested: isNested,
                runId: (json["runId"] as? String)
                    ?? (json["run_id"] as? String)
                    ?? (isNestedEvent ? nil : ((event["runId"] as? String) ?? (event["run_id"] as? String))),
                elapsedSeconds: (event["elapsedSeconds"] as? Double) ?? (event["elapsedSeconds"] as? Int).map(Double.init),
                subagentType: (event["subagentType"] as? String) ?? (event["subagent_type"] as? String),
                taskResult: (event["taskResult"] as? String) ?? (event["task_result"] as? String),
                taskType: (event["taskType"] as? String) ?? (event["task_type"] as? String),
                workflowName: (event["workflowName"] as? String) ?? (event["workflow_name"] as? String),
                workflowRun: workflowRun,
                taskPatch: taskPatch,
                lastToolName: (event["lastToolName"] as? String) ?? (event["last_tool_name"] as? String),
                sdkTaskUsage: sdkTaskUsage
            )
            return .streamEvent(chatJid: chatJid, payload: payload)

        case "active_run_snapshot":
            var runs: [ActiveRunEntry] = []
            var droppedRuns = 0
            if let rawRuns = json["runs"] as? [Any] {
                for raw in rawRuns {
                    guard let entry = raw as? [String: Any],
                          let jid = entry["chatJid"] as? String,
                          let runId = entry["runId"] as? String else {
                        droppedRuns += 1
                        continue
                    }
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
            if droppedRuns > 0 {
                HCDiagnosticSink.record(
                    category: .websocket,
                    level: .warning,
                    title: "WS active_run_snapshot.runs: skipped \(droppedRuns) malformed element(s)"
                )
            }
            let queued = json["queuedChatJids"] as? [String] ?? []
            let waits = decodeResilientArray(
                json["usageLimitWaits"],
                as: UsageLimitWait.self,
                context: "WS active_run_snapshot.usageLimitWaits"
            )?.elements ?? []
            return .activeRunSnapshot(runs: runs, queuedChatJids: queued, usageLimitWaits: waits)

        case "stream_snapshot":
            guard !chatJid.isEmpty,
                  let snap = json["snapshot"] as? [String: Any] else {
                return nil
            }
            let runId = (json["runId"] as? String) ?? (json["run_id"] as? String)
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
                todos: decodeResilientArray(snap["todos"], as: TodoItem.self, context: "WS stream_snapshot.todos")?.elements ?? [],
                progress: progressEntries,
                taskStates: Self.parseSnapshotTaskStates(from: snap)
            )
            return .streamSnapshot(chatJid: chatJid, runId: runId, snapshot: payload)

        case "follow_up_update":
            guard !chatJid.isEmpty else { return nil }
            guard let rawItems = json["items"] as? [Any],
                  let decoded = decodeResilientArray(rawItems, as: QueuedFollowUp.self, context: "WS follow_up_update.items") else {
                // Never replace existing follow-up state with an empty list on a malformed payload (R0-4.11).
                HCDiagnosticSink.record(
                    category: .websocket,
                    level: .warning,
                    title: "WS follow_up_update ignored: items missing or not an array",
                    detail: chatJid
                )
                return nil
            }
            if !rawItems.isEmpty && decoded.elements.isEmpty {
                // Every element in a non-empty list failed decoding; preserve existing state.
                return nil
            }
            let transition = decode(json["transition"], as: FollowUpTransition.self)
            return .followUpUpdate(chatJid: chatJid, items: decoded.elements, transition: transition)

        case "run_started":
            return .runStarted(chatJid: chatJid, runId: (json["runId"] as? String) ?? (json["run_id"] as? String))

        case "run_finished":
            return .runFinished(chatJid: chatJid, runId: (json["runId"] as? String) ?? (json["run_id"] as? String))

        case "agent_error":
            let message = (json["error"] as? String) ?? (json["message"] as? String) ?? "运行失败"
            let runId = (json["runId"] as? String) ?? (json["run_id"] as? String)
            return .agentError(chatJid: chatJid, message: message, runId: runId)

        default:
            return nil
        }
    }

    private static func firstNonNullValue(in dict: [String: Any], keys: String...) -> Any? {
        for key in keys {
            if let value = dict[key], !(value is NSNull) {
                return value
            }
        }
        return nil
    }

    private static func parseSnapshotTaskStates(from snap: [String: Any]) -> [StreamSnapshotTaskState]? {
        guard let raw = firstNonNullValue(in: snap, keys: "taskStates", "task_states") else {
            return nil
        }
        if let dict = raw as? [String: Any] {
            var decoded: [StreamSnapshotTaskState] = []
            decoded.reserveCapacity(dict.count)
            var dropped = 0
            for (key, value) in dict {
                guard var entry = value as? [String: Any] else {
                    dropped += 1
                    continue
                }
                let explicitId = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedEntryId: String
                if let explicitId, !explicitId.isEmpty {
                    resolvedEntryId = explicitId
                } else {
                    resolvedEntryId = key
                    entry["id"] = key
                }
                if let rawRun = entry["workflowRun"] {
                    entry["workflowRun"] = Self.backfillWorkflowRunTaskId(rawRun, fallbackTaskId: resolvedEntryId)
                }
                if let rawRun = entry["workflow_run"] {
                    entry["workflow_run"] = Self.backfillWorkflowRunTaskId(rawRun, fallbackTaskId: resolvedEntryId)
                }
                guard JSONSerialization.isValidJSONObject(entry),
                      let bytes = try? JSONSerialization.data(withJSONObject: entry),
                      let state = try? JSONDecoder().decode(StreamSnapshotTaskState.self, from: bytes) else {
                    dropped += 1
                    continue
                }
                decoded.append(state)
            }
            if dropped > 0 {
                HCDiagnosticSink.record(
                    category: .websocket,
                    level: .warning,
                    title: "WS stream_snapshot.taskStates: skipped \(dropped) malformed entry/entries"
                )
            }
            decoded.sort { lhs, rhs in
                let ltRaw = lhs.workflowRun?.startTime ?? lhs.updatedAt
                let rtRaw = rhs.workflowRun?.startTime ?? rhs.updatedAt
                let lt = ltRaw.map(WorkflowRunSnapshot.normalizedEpochSeconds) ?? Double.greatestFiniteMagnitude
                let rt = rtRaw.map(WorkflowRunSnapshot.normalizedEpochSeconds) ?? Double.greatestFiniteMagnitude
                if lt != rt { return lt < rt }
                return lhs.id < rhs.id
            }
            return decoded
        }
        if let rawArray = raw as? [Any] {
            let normalizedArray: [Any] = rawArray.map { element in
                guard var entry = element as? [String: Any] else { return element }
                let outerId = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let outerId, !outerId.isEmpty {
                    if let rawRun = entry["workflowRun"] {
                        entry["workflowRun"] = Self.backfillWorkflowRunTaskId(rawRun, fallbackTaskId: outerId)
                    }
                    if let rawRun = entry["workflow_run"] {
                        entry["workflow_run"] = Self.backfillWorkflowRunTaskId(rawRun, fallbackTaskId: outerId)
                    }
                }
                return entry
            }
            if JSONSerialization.isValidJSONObject(normalizedArray),
               let bytes = try? JSONSerialization.data(withJSONObject: normalizedArray),
               let decoded = try? JSONDecoder().decode(ResilientArray<StreamSnapshotTaskState>.self, from: bytes) {
                decoded.logDroppedIfNeeded(category: .websocket, context: "WS stream_snapshot.taskStates")
                return decoded.elements
            }
        }
        HCDiagnosticSink.record(
            category: .websocket,
            level: .warning,
            title: "WS stream_snapshot.taskStates ignored: expected object or array"
        )
        return nil
    }

    private static func backfillWorkflowRunTaskId(_ raw: Any?, fallbackTaskId: String?) -> Any? {
        guard var dict = raw as? [String: Any],
              let fallback = fallbackTaskId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fallback.isEmpty else {
            return raw
        }
        let camelId = (dict["taskId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let snakeId = (dict["task_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (camelId?.isEmpty ?? true) && (snakeId?.isEmpty ?? true) {
            dict["taskId"] = fallback
        }
        return dict
    }

    private static func formatToolInput(_ value: Any?) -> String? {
        guard let object = value as? [String: Any],
              JSONSerialization.isValidJSONObject(object),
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
