import Foundation

// MARK: - Live Workflow & Task Streaming Models (Mirrors shared/stream-event.ts & src/web.ts)

/// Cumulative SDK task telemetry attached to `task_progress` / `task_notification` events
/// and `stream_snapshot.taskStates[id].usage`.
public struct SDKTaskUsage: Codable, Sendable, Equatable {
    public let totalTokens: Int
    public let toolUses: Int
    public let durationMs: Int

    public init(totalTokens: Int = 0, toolUses: Int = 0, durationMs: Int = 0) {
        self.totalTokens = totalTokens
        self.toolUses = toolUses
        self.durationMs = durationMs
    }

    private enum CodingKeys: String, CodingKey {
        case totalTokens
        case toolUses
        case durationMs
    }

    private enum SnakeKeys: String, CodingKey {
        case total_tokens
        case tool_uses
        case duration_ms
    }

    public init(from decoder: Decoder) throws {
        let camel = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeKeys.self)
        let decodedTokens = camel.decodeLossyInt(forKey: .totalTokens)
            ?? snake.decodeLossyInt(forKey: .total_tokens)
        let decodedToolUses = camel.decodeLossyInt(forKey: .toolUses)
            ?? snake.decodeLossyInt(forKey: .tool_uses)
        let decodedDuration = camel.decodeLossyInt(forKey: .durationMs)
            ?? snake.decodeLossyInt(forKey: .duration_ms)
        guard decodedTokens != nil || decodedToolUses != nil || decodedDuration != nil else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "SDKTaskUsage contains no recognized numeric usage fields"
                )
            )
        }
        totalTokens = decodedTokens ?? 0
        toolUses = decodedToolUses ?? 0
        durationMs = decodedDuration ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(totalTokens, forKey: .totalTokens)
        try container.encode(toolUses, forKey: .toolUses)
        try container.encode(durationMs, forKey: .durationMs)
    }
}

/// Incremental state patch emitted by SDK `task_updated` events (`shared/stream-event.ts`).
public struct StreamTaskPatch: Codable, Sendable, Equatable {
    public let status: String?
    public let description: String?
    public let endTime: TimeInterval?
    public let totalPausedMs: Int?
    public let error: String?
    public let isBackgrounded: Bool?

    public init(
        status: String? = nil,
        description: String? = nil,
        endTime: TimeInterval? = nil,
        totalPausedMs: Int? = nil,
        error: String? = nil,
        isBackgrounded: Bool? = nil
    ) {
        self.status = status
        self.description = description
        self.endTime = endTime
        self.totalPausedMs = totalPausedMs
        self.error = error
        self.isBackgrounded = isBackgrounded
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case description
        case endTime = "end_time"
        case totalPausedMs = "total_paused_ms"
        case error
        case isBackgrounded = "is_backgrounded"
    }

    private enum CamelKeys: String, CodingKey {
        case endTime
        case totalPausedMs
        case isBackgrounded
    }

    public init(from decoder: Decoder) throws {
        let snake = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: CamelKeys.self)
        status = try? snake.decodeIfPresent(String.self, forKey: .status)
        description = try? snake.decodeIfPresent(String.self, forKey: .description)
        endTime = snake.decodeLossyTimeInterval(forKey: .endTime)
            ?? camel.decodeLossyTimeInterval(forKey: .endTime)
        totalPausedMs = snake.decodeLossyInt(forKey: .totalPausedMs)
            ?? camel.decodeLossyInt(forKey: .totalPausedMs)
        error = try? snake.decodeIfPresent(String.self, forKey: .error)
        isBackgrounded = (try? snake.decodeIfPresent(Bool.self, forKey: .isBackgrounded))
            ?? (try? camel.decodeIfPresent(Bool.self, forKey: .isBackgrounded))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(endTime, forKey: .endTime)
        try container.encodeIfPresent(totalPausedMs, forKey: .totalPausedMs)
        try container.encodeIfPresent(error, forKey: .error)
        try container.encodeIfPresent(isBackgrounded, forKey: .isBackgrounded)
    }
}

/// One task entry restored from server `stream_snapshot.snapshot.taskStates` (`src/web.ts`).
public struct StreamSnapshotTaskState: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let status: String
    public let subagentType: String?
    public let taskType: String?
    public let workflowName: String?
    public let workflowRun: WorkflowRunSnapshot?
    public let usage: SDKTaskUsage?
    public let latestSummary: String?
    public let lastToolName: String?
    public let updatedAt: TimeInterval?

    public init(
        id: String,
        title: String = "",
        status: String = "running",
        subagentType: String? = nil,
        taskType: String? = nil,
        workflowName: String? = nil,
        workflowRun: WorkflowRunSnapshot? = nil,
        usage: SDKTaskUsage? = nil,
        latestSummary: String? = nil,
        lastToolName: String? = nil,
        updatedAt: TimeInterval? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.subagentType = subagentType
        self.taskType = taskType
        self.workflowName = workflowName
        self.workflowRun = workflowRun
        self.usage = usage
        self.latestSummary = latestSummary
        self.lastToolName = lastToolName
        self.updatedAt = updatedAt
    }

    /// True when this task represents a dynamic Claude Code Workflow run.
    public var isWorkflowTask: Bool {
        workflowRun != nil || taskType == "local_workflow"
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case status
        case subagentType
        case taskType
        case workflowName
        case workflowRun
        case usage
        case latestSummary
        case lastToolName
        case updatedAt
    }

    private enum AltKeys: String, CodingKey {
        case subagent_type
        case task_type
        case workflow_name
        case workflow_run
        case sdkTaskUsage
        case sdk_task_usage
        case latest_summary
        case last_tool_name
        case updated_at
    }

    public init(from decoder: Decoder) throws {
        let camel = try decoder.container(keyedBy: CodingKeys.self)
        let alt = try decoder.container(keyedBy: AltKeys.self)

        let decodedWorkflowRun = (try? camel.decodeIfPresent(WorkflowRunSnapshot.self, forKey: .workflowRun))
            ?? (try? alt.decodeIfPresent(WorkflowRunSnapshot.self, forKey: .workflow_run))
        let explicitId = (try? camel.decodeIfPresent(String.self, forKey: .id))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedId: String
        if let explicitId, !explicitId.isEmpty {
            resolvedId = explicitId
        } else if let runId = decodedWorkflowRun?.taskId.trimmingCharacters(in: .whitespacesAndNewlines), !runId.isEmpty {
            resolvedId = runId
        } else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "StreamSnapshotTaskState requires a non-empty id"
                )
            )
        }

        let decodedWorkflowName = (try? camel.decodeIfPresent(String.self, forKey: .workflowName))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .workflow_name))

        id = resolvedId
        workflowRun = decodedWorkflowRun
        workflowName = decodedWorkflowName
        title = (try? camel.decodeIfPresent(String.self, forKey: .title))
            ?? decodedWorkflowName
            ?? decodedWorkflowRun?.summary
            ?? ""
        status = (try? camel.decodeIfPresent(String.self, forKey: .status))
            ?? decodedWorkflowRun?.status
            ?? "unknown"
        subagentType = (try? camel.decodeIfPresent(String.self, forKey: .subagentType))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .subagent_type))
        taskType = (try? camel.decodeIfPresent(String.self, forKey: .taskType))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .task_type))
        usage = (try? camel.decodeIfPresent(SDKTaskUsage.self, forKey: .usage))
            ?? (try? alt.decodeIfPresent(SDKTaskUsage.self, forKey: .sdkTaskUsage))
            ?? (try? alt.decodeIfPresent(SDKTaskUsage.self, forKey: .sdk_task_usage))
        latestSummary = (try? camel.decodeIfPresent(String.self, forKey: .latestSummary))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .latest_summary))
        lastToolName = (try? camel.decodeIfPresent(String.self, forKey: .lastToolName))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .last_tool_name))
        updatedAt = camel.decodeLossyTimeInterval(forKey: .updatedAt)
            ?? alt.decodeLossyTimeInterval(forKey: .updated_at)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(subagentType, forKey: .subagentType)
        try container.encodeIfPresent(taskType, forKey: .taskType)
        try container.encodeIfPresent(workflowName, forKey: .workflowName)
        try container.encodeIfPresent(workflowRun, forKey: .workflowRun)
        try container.encodeIfPresent(usage, forKey: .usage)
        try container.encodeIfPresent(latestSummary, forKey: .latestSummary)
        try container.encodeIfPresent(lastToolName, forKey: .lastToolName)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}

// MARK: - Workflow Snapshot Merge & Settlement Pure Helpers

extension WorkflowRunSnapshot {
    static func nonBlank(_ value: String?) -> String? {
        guard let value else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }

    static func isTerminalStatus(_ status: String) -> Bool {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "completed", "done", "succeeded", "success", "finished",
             "failed", "error", "errored", "timeout", "timed_out",
             "stopped", "killed", "cancelled", "canceled", "aborted", "interrupted",
             "stalled":
            return true
        default:
            return false
        }
    }

    static func isActiveStatus(_ status: String) -> Bool {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "in_progress", "in-progress", "active", "working",
             "queued", "pending", "started", "starting", "backgrounded":
            return true
        default:
            return false
        }
    }

    static func isActiveAgentState(_ state: String) -> Bool {
        switch state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "in_progress", "in-progress", "active", "working",
             "queued", "pending", "waiting", "scheduled", "created", "started", "starting":
            return true
        default:
            return false
        }
    }

    static func normalizedEpochSeconds(_ value: TimeInterval) -> TimeInterval {
        abs(value) >= 1e11 ? value / 1_000.0 : value
    }

    static func earliestTimestamp(_ lhs: TimeInterval?, _ rhs: TimeInterval?) -> TimeInterval? {
        let validL = lhs.flatMap { $0.isFinite ? $0 : nil }
        let validR = rhs.flatMap { $0.isFinite ? $0 : nil }
        switch (validL, validR) {
        case let (a?, b?):
            return normalizedEpochSeconds(a) <= normalizedEpochSeconds(b) ? a : b
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return nil
        }
    }

    static func normalizedTerminalStatus(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "completed", "done", "succeeded", "success", "finished":
            return "completed"
        case "stopped", "killed", "cancelled", "canceled", "aborted", "interrupted":
            return "stopped"
        case "failed", "error", "errored", "timeout", "timed_out":
            return "failed"
        case "stalled":
            return "stalled"
        default:
            return nil
        }
    }

    static func status(fromPatchStatus raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if let terminal = normalizedTerminalStatus(raw) { return terminal }
        if isActiveStatus(raw) { return "running" }
        return nil
    }

    static func status(fromNotificationStatus raw: String) -> String {
        normalizedTerminalStatus(raw) ?? "failed"
    }

    static func status(fromSnapshotTaskStatus raw: String) -> String {
        if let terminal = normalizedTerminalStatus(raw) { return terminal }
        if isActiveStatus(raw) { return "running" }
        return "unknown"
    }

    static func terminalAgentState(forWorkflowStatus status: String) -> String {
        switch normalizedTerminalStatus(status) {
        case "completed": return "done"
        case "stopped": return "stopped"
        default: return "failed"
        }
    }

    static func promotedTaskId(
        existingTaskId: String,
        existingToolUseId: String?,
        incomingTaskId: String
    ) -> String {
        let trimmedIncoming = incomingTaskId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIncoming.isEmpty, trimmedIncoming != existingTaskId else {
            return existingTaskId
        }
        // Promote a provisional toolUseId-only key once a canonical taskId arrives.
        if let existingToolUseId, existingTaskId == existingToolUseId, trimmedIncoming != existingToolUseId {
            return trimmedIncoming
        }
        return existingTaskId
    }

    static func settleAgents(
        _ agents: [WorkflowAgentSnapshot],
        terminalAgentState: String,
        at nowMs: TimeInterval,
        inferred: Bool = false,
        replaceInferred: Bool = false
    ) -> [WorkflowAgentSnapshot] {
        agents.map { agent -> WorkflowAgentSnapshot in
            let normalized = agent.state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let shouldSettle = isActiveAgentState(agent.state)
                || normalized.isEmpty
                || normalized == "unknown"
                || (replaceInferred && agent.inferredTerminalState)
            guard shouldSettle else {
                return agent
            }
            let resolvedCompletedAt = (replaceInferred && agent.inferredTerminalState)
                ? nowMs
                : (agent.completedAt ?? nowMs)
            return WorkflowAgentSnapshot(
                index: agent.index,
                label: agent.label,
                phaseIndex: agent.phaseIndex,
                phaseTitle: agent.phaseTitle,
                agentId: agent.agentId,
                model: agent.model,
                fallbackModel: agent.fallbackModel,
                state: terminalAgentState,
                queuedAt: agent.queuedAt,
                startedAt: agent.startedAt,
                completedAt: resolvedCompletedAt,
                attempt: agent.attempt,
                lastToolName: agent.lastToolName,
                lastToolSummary: agent.lastToolSummary,
                promptPreview: agent.promptPreview,
                resultPreview: agent.resultPreview,
                tokens: agent.tokens,
                toolCalls: agent.toolCalls,
                durationMs: agent.durationMs,
                hasExplicitIndex: agent.hasExplicitIndex,
                inferredTerminalState: inferred
            )
        }
    }

    func settled(
        terminalStatus: String,
        terminalAgentState: String,
        at nowMs: TimeInterval,
        synthetic: Bool = false
    ) -> WorkflowRunSnapshot {
        let resolvedCompletedAt = completedAt ?? nowMs
        return WorkflowRunSnapshot(
            taskId: taskId,
            runId: runId,
            workflowName: workflowName,
            summary: summary,
            status: terminalStatus,
            startTime: startTime,
            completedAt: resolvedCompletedAt,
            durationMs: durationMs,
            agentCount: agentCount,
            totalTokens: totalTokens,
            totalToolCalls: totalToolCalls,
            error: error,
            toolUseId: toolUseId,
            phases: phases,
            agents: Self.settleAgents(agents, terminalAgentState: terminalAgentState, at: resolvedCompletedAt, inferred: synthetic),
            isSyntheticallySettled: synthetic
        )
    }

    static func enrichNew(
        _ incoming: WorkflowRunSnapshot,
        fallbackTaskId: String? = nil,
        fallbackWorkflowName: String?,
        fallbackToolUseId: String?,
        defaultStartTime: TimeInterval
    ) -> WorkflowRunSnapshot {
        let resolvedTaskId = nonBlank(incoming.taskId) ?? nonBlank(fallbackTaskId) ?? incoming.taskId
        let resolvedCompletedAt = incoming.completedAt
            ?? (isTerminalStatus(incoming.status) ? defaultStartTime : nil)
        let resolvedAgents = isTerminalStatus(incoming.status)
            ? settleAgents(
                incoming.agents,
                terminalAgentState: terminalAgentState(forWorkflowStatus: incoming.status),
                at: resolvedCompletedAt ?? defaultStartTime
            )
            : incoming.agents
        return WorkflowRunSnapshot(
            taskId: resolvedTaskId,
            runId: nonBlank(incoming.runId),
            workflowName: nonBlank(incoming.workflowName) ?? nonBlank(fallbackWorkflowName),
            summary: incoming.summary,
            status: incoming.status,
            startTime: incoming.startTime ?? defaultStartTime,
            completedAt: resolvedCompletedAt,
            durationMs: incoming.durationMs,
            agentCount: incoming.agentCount,
            totalTokens: incoming.totalTokens,
            totalToolCalls: incoming.totalToolCalls,
            error: nonBlank(incoming.error),
            toolUseId: nonBlank(incoming.toolUseId) ?? nonBlank(fallbackToolUseId),
            phases: incoming.phases,
            agents: resolvedAgents
        )
    }

    static func merge(
        existing: WorkflowRunSnapshot,
        incoming: WorkflowRunSnapshot,
        fallbackTaskId: String? = nil,
        fallbackWorkflowName: String?,
        fallbackToolUseId: String?,
        nowMs: TimeInterval
    ) -> WorkflowRunSnapshot {
        let resolvedIncomingTaskId = nonBlank(incoming.taskId) ?? nonBlank(fallbackTaskId) ?? incoming.taskId
        let isDistinctExecution: Bool = {
            guard let existingRunId = nonBlank(existing.runId),
                  let incomingRunId = nonBlank(incoming.runId) else {
                return false
            }
            return existingRunId != incomingRunId
        }()
        if isDistinctExecution {
            return enrichNew(
                incoming,
                fallbackTaskId: promotedTaskId(
                    existingTaskId: existing.taskId,
                    existingToolUseId: existing.toolUseId,
                    incomingTaskId: resolvedIncomingTaskId
                ),
                fallbackWorkflowName: nonBlank(fallbackWorkflowName) ?? existing.workflowName,
                fallbackToolUseId: nonBlank(fallbackToolUseId) ?? existing.toolUseId,
                defaultStartTime: nowMs
            )
        }

        let incomingStatus = incoming.status.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingIsTerminal = isTerminalStatus(existing.status) && !existing.isSyntheticallySettled
        let incomingIsTerminal = isTerminalStatus(incomingStatus)
        let preserveTerminalAuthority = existingIsTerminal && !incomingIsTerminal
        let revivingSynthetic = existing.isSyntheticallySettled && isActiveStatus(incomingStatus)

        let resolvedSummary = preserveTerminalAuthority
            ? (nonBlank(existing.summary) ?? nonBlank(incoming.summary) ?? existing.summary)
            : (nonBlank(incoming.summary) ?? existing.summary)

        let resolvedStatus: String
        if preserveTerminalAuthority {
            resolvedStatus = existing.status
        } else if !incomingStatus.isEmpty && incomingStatus != "unknown" {
            resolvedStatus = incomingStatus
        } else if !existing.status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedStatus = existing.status
        } else {
            resolvedStatus = "unknown"
        }

        let resolvedStartTime = earliestTimestamp(existing.startTime, incoming.startTime)

        let resolvedTaskId = promotedTaskId(
            existingTaskId: existing.taskId,
            existingToolUseId: existing.toolUseId,
            incomingTaskId: resolvedIncomingTaskId
        )
        let resolvedCompletedAt: TimeInterval?
        if revivingSynthetic {
            resolvedCompletedAt = incoming.completedAt
        } else if existing.isSyntheticallySettled && incomingIsTerminal {
            resolvedCompletedAt = incoming.completedAt ?? nowMs
        } else if preserveTerminalAuthority {
            resolvedCompletedAt = existing.completedAt ?? incoming.completedAt
        } else {
            resolvedCompletedAt = incoming.completedAt ?? existing.completedAt
        }
        let resolvedDurationMs = preserveTerminalAuthority
            ? (existing.durationMs ?? incoming.durationMs)
            : (incoming.durationMs ?? existing.durationMs)
        let resolvedAgentCount = preserveTerminalAuthority
            ? maxOptionalInt(existing.agentCount, incoming.agentCount)
            : (incoming.agentCount ?? existing.agentCount)
        let resolvedTotalTokens = preserveTerminalAuthority
            ? maxOptionalInt(existing.totalTokens, incoming.totalTokens)
            : (incoming.totalTokens ?? existing.totalTokens)
        let resolvedTotalToolCalls = preserveTerminalAuthority
            ? maxOptionalInt(existing.totalToolCalls, incoming.totalToolCalls)
            : (incoming.totalToolCalls ?? existing.totalToolCalls)
        let resolvedError = preserveTerminalAuthority
            ? (nonBlank(existing.error) ?? nonBlank(incoming.error))
            : (nonBlank(incoming.error) ?? existing.error)
        let mergedAgents = reconcileAgents(existing: existing.agents, incoming: incoming.agents)
        let settledAgents = isTerminalStatus(resolvedStatus)
            ? settleAgents(
                mergedAgents,
                terminalAgentState: terminalAgentState(forWorkflowStatus: resolvedStatus),
                at: resolvedCompletedAt ?? nowMs,
                inferred: false,
                replaceInferred: incomingIsTerminal
            )
            : mergedAgents

        return WorkflowRunSnapshot(
            taskId: resolvedTaskId,
            runId: nonBlank(incoming.runId) ?? existing.runId,
            workflowName: nonBlank(incoming.workflowName) ?? nonBlank(fallbackWorkflowName) ?? existing.workflowName,
            summary: resolvedSummary,
            status: resolvedStatus,
            startTime: resolvedStartTime,
            completedAt: resolvedCompletedAt,
            durationMs: resolvedDurationMs,
            agentCount: resolvedAgentCount,
            totalTokens: resolvedTotalTokens,
            totalToolCalls: resolvedTotalToolCalls,
            error: resolvedError,
            toolUseId: nonBlank(incoming.toolUseId) ?? nonBlank(fallbackToolUseId) ?? existing.toolUseId,
            phases: !incoming.phases.isEmpty ? incoming.phases : existing.phases,
            agents: settledAgents,
            isSyntheticallySettled: existing.isSyntheticallySettled && !incomingIsTerminal && !revivingSynthetic
        )
    }

    private static func agentStateRank(_ raw: String) -> Int {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "unknown": return 0
        case "queued", "pending", "waiting", "scheduled", "created": return 1
        case "running", "in_progress", "in-progress", "active", "working", "started", "starting": return 2
        default: return 3
        }
    }

    private static func maxOptionalInt(_ lhs: Int?, _ rhs: Int?) -> Int? {
        switch (lhs, rhs) {
        case let (l?, r?): return max(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }

    private static func agentPositionalKey(_ agent: WorkflowAgentSnapshot) -> String {
        "\(agent.index):\(agent.label.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    private static func reconcileAgents(
        existing: [WorkflowAgentSnapshot],
        incoming: [WorkflowAgentSnapshot]
    ) -> [WorkflowAgentSnapshot] {
        if incoming.isEmpty { return existing }
        if existing.isEmpty { return incoming }

        var result = existing
        var indexByAgentId: [String: Int] = [:]
        var indicesByPosKey: [String: [Int]] = [:]
        for (idx, agent) in result.enumerated() {
            if let agentId = nonBlank(agent.agentId) {
                indexByAgentId[agentId] = idx
            }
            indicesByPosKey[agentPositionalKey(agent), default: []].append(idx)
        }

        for update in incoming {
            let updateAgentId = nonBlank(update.agentId)
            let posKey = agentPositionalKey(update)
            var matchedIndex: Int?
            if let updateAgentId, let idx = indexByAgentId[updateAgentId] {
                matchedIndex = idx
            } else if let candidates = indicesByPosKey[posKey], candidates.count == 1, let only = candidates.first {
                let existingId = nonBlank(result[only].agentId)
                if updateAgentId == nil || existingId == nil || existingId == updateAgentId {
                    matchedIndex = only
                }
            }

            if let idx = matchedIndex, result.indices.contains(idx) {
                let merged = mergeAgent(existing: result[idx], incoming: update)
                result[idx] = merged
                if let mergedId = nonBlank(merged.agentId) {
                    indexByAgentId[mergedId] = idx
                }
            } else {
                let newIdx = result.count
                result.append(update)
                if let updateAgentId {
                    indexByAgentId[updateAgentId] = newIdx
                }
                indicesByPosKey[posKey, default: []].append(newIdx)
            }
        }
        return result
    }

    private static func mergeAgent(
        existing: WorkflowAgentSnapshot,
        incoming: WorkflowAgentSnapshot
    ) -> WorkflowAgentSnapshot {
        let baseExistingRank = agentStateRank(existing.state)
        let baseIncomingRank = agentStateRank(incoming.state)
        let existingRank = baseExistingRank == 3 ? (existing.inferredTerminalState ? 3 : 4) : baseExistingRank
        let incomingRank = baseIncomingRank == 3 ? (incoming.inferredTerminalState ? 3 : 4) : baseIncomingRank
        let revivingExistingInferred = existing.inferredTerminalState && isActiveAgentState(incoming.state)
        let incomingWinsState = revivingExistingInferred || (incomingRank >= existingRank && incomingRank > 0)
        let resolvedState = incomingWinsState ? incoming.state : existing.state
        let resolvedInferred = incomingWinsState ? incoming.inferredTerminalState : existing.inferredTerminalState
        let resolvedAgentCompletedAt = revivingExistingInferred
            ? incoming.completedAt
            : (incomingWinsState ? (incoming.completedAt ?? existing.completedAt) : (existing.completedAt ?? incoming.completedAt))

        return WorkflowAgentSnapshot(
            index: incoming.hasExplicitIndex ? incoming.index : existing.index,
            label: nonBlank(incoming.label) ?? existing.label,
            phaseIndex: incoming.phaseIndex ?? existing.phaseIndex,
            phaseTitle: nonBlank(incoming.phaseTitle) ?? nonBlank(existing.phaseTitle),
            agentId: nonBlank(incoming.agentId) ?? nonBlank(existing.agentId),
            model: nonBlank(incoming.model) ?? nonBlank(existing.model),
            fallbackModel: nonBlank(incoming.fallbackModel) ?? nonBlank(existing.fallbackModel),
            state: resolvedState,
            queuedAt: earliestTimestamp(existing.queuedAt, incoming.queuedAt),
            startedAt: earliestTimestamp(existing.startedAt, incoming.startedAt),
            completedAt: resolvedAgentCompletedAt,
            attempt: maxOptionalInt(existing.attempt, incoming.attempt),
            lastToolName: nonBlank(incoming.lastToolName) ?? nonBlank(existing.lastToolName),
            lastToolSummary: nonBlank(incoming.lastToolSummary) ?? nonBlank(existing.lastToolSummary),
            promptPreview: nonBlank(incoming.promptPreview) ?? nonBlank(existing.promptPreview),
            resultPreview: nonBlank(incoming.resultPreview) ?? nonBlank(existing.resultPreview),
            tokens: maxOptionalInt(existing.tokens, incoming.tokens),
            toolCalls: maxOptionalInt(existing.toolCalls, incoming.toolCalls),
            durationMs: maxOptionalInt(existing.durationMs, incoming.durationMs),
            hasExplicitIndex: incoming.hasExplicitIndex || existing.hasExplicitIndex,
            inferredTerminalState: resolvedInferred
        )
    }

    static func from(taskState: StreamSnapshotTaskState, nowMs: TimeInterval) -> WorkflowRunSnapshot {
        if let run = taskState.workflowRun {
            let runStatus = run.status.trimmingCharacters(in: .whitespacesAndNewlines)
            let outerStatus = status(fromSnapshotTaskStatus: taskState.status)
            let promotedToTerminal = isTerminalStatus(outerStatus) && !isTerminalStatus(runStatus)
            let resolvedStatus: String
            if promotedToTerminal {
                resolvedStatus = outerStatus
            } else if !runStatus.isEmpty && runStatus != "unknown" {
                resolvedStatus = runStatus
            } else {
                resolvedStatus = outerStatus
            }

            let resolvedSummary = nonBlank(taskState.latestSummary) ?? nonBlank(run.summary) ?? taskState.title
            let resolvedCompletedAt = run.completedAt
                ?? (isTerminalStatus(resolvedStatus) ? (taskState.updatedAt ?? nowMs) : nil)
            let resolvedAgents = isTerminalStatus(resolvedStatus)
                ? settleAgents(
                    run.agents,
                    terminalAgentState: terminalAgentState(forWorkflowStatus: resolvedStatus),
                    at: resolvedCompletedAt ?? nowMs,
                    inferred: true
                )
                : run.agents

            let hasAuthoritativeFinalMetrics: Bool = {
                guard isTerminalStatus(runStatus),
                      let nestedTokens = run.totalTokens,
                      let nestedToolCalls = run.totalToolCalls,
                      run.durationMs != nil else {
                    return false
                }
                if let usage = taskState.usage,
                   usage.totalTokens > nestedTokens || usage.toolUses > nestedToolCalls {
                    return false
                }
                return true
            }()

            func reconciled(_ nested: Int?, _ outer: Int?) -> Int? {
                switch (nested, outer) {
                case let (a?, b?): return b > a ? b : a
                case let (a?, nil): return a
                case let (nil, b?): return b
                case (nil, nil): return nil
                }
            }

            return WorkflowRunSnapshot(
                taskId: nonBlank(run.taskId) ?? taskState.id,
                runId: nonBlank(run.runId),
                workflowName: nonBlank(run.workflowName) ?? nonBlank(taskState.workflowName),
                summary: resolvedSummary,
                status: resolvedStatus,
                startTime: run.startTime,
                completedAt: resolvedCompletedAt,
                durationMs: hasAuthoritativeFinalMetrics ? run.durationMs : reconciled(run.durationMs, taskState.usage?.durationMs),
                agentCount: run.agentCount,
                totalTokens: hasAuthoritativeFinalMetrics ? run.totalTokens : reconciled(run.totalTokens, taskState.usage?.totalTokens),
                totalToolCalls: hasAuthoritativeFinalMetrics ? run.totalToolCalls : reconciled(run.totalToolCalls, taskState.usage?.toolUses),
                error: nonBlank(run.error),
                toolUseId: nonBlank(run.toolUseId),
                phases: run.phases,
                agents: resolvedAgents
            )
        }
        let outerStatus = status(fromSnapshotTaskStatus: taskState.status)
        return WorkflowRunSnapshot(
            taskId: taskState.id,
            runId: nil,
            workflowName: nonBlank(taskState.workflowName),
            summary: nonBlank(taskState.latestSummary) ?? taskState.title,
            status: outerStatus,
            startTime: nil,
            completedAt: isTerminalStatus(outerStatus) ? (taskState.updatedAt ?? nowMs) : nil,
            durationMs: taskState.usage?.durationMs,
            agentCount: nil,
            totalTokens: taskState.usage?.totalTokens,
            totalToolCalls: taskState.usage?.toolUses,
            error: nil,
            toolUseId: nil,
            phases: [],
            agents: []
        )
    }
}
