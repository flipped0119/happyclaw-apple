import Foundation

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

    static func reviveInferredAgents(_ agents: [WorkflowAgentSnapshot]) -> [WorkflowAgentSnapshot] {
        agents.map { agent in
            guard agent.inferredTerminalState else { return agent }
            return WorkflowAgentSnapshot(
                index: agent.index, label: agent.label, phaseIndex: agent.phaseIndex, phaseTitle: agent.phaseTitle,
                agentId: agent.agentId, model: agent.model, fallbackModel: agent.fallbackModel, state: "running",
                queuedAt: agent.queuedAt, startedAt: agent.startedAt, completedAt: nil, attempt: agent.attempt,
                lastToolName: agent.lastToolName, lastToolSummary: agent.lastToolSummary,
                promptPreview: agent.promptPreview, resultPreview: agent.resultPreview,
                tokens: agent.tokens, toolCalls: agent.toolCalls, durationMs: agent.durationMs,
                hasExplicitIndex: agent.hasExplicitIndex, inferredTerminalState: false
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
            isSyntheticallySettled: synthetic,
            isStartTimeSynthesized: isStartTimeSynthesized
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
            agents: resolvedAgents,
            isSyntheticallySettled: incoming.isSyntheticallySettled,
            isStartTimeSynthesized: incoming.startTime == nil || incoming.isStartTimeSynthesized
        )
    }

    static func isOlderDistinctExecution(
        existing: WorkflowRunSnapshot,
        incoming: WorkflowRunSnapshot
    ) -> Bool {
        guard let existingRunId = nonBlank(existing.runId),
              let incomingRunId = nonBlank(incoming.runId),
              existingRunId != incomingRunId,
              let existingStart = existing.authoritativeStartTime, existingStart.isFinite,
              let incomingStart = incoming.authoritativeStartTime, incomingStart.isFinite else {
            return false
        }
        return normalizedEpochSeconds(incomingStart) < normalizedEpochSeconds(existingStart)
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
        if isOlderDistinctExecution(existing: existing, incoming: incoming) {
            return existing
        }
        let isDistinctExecution: Bool = {
            guard let existingRunId = nonBlank(existing.runId),
                  let incomingRunId = nonBlank(incoming.runId) else {
                return false
            }
            return existingRunId != incomingRunId
        }()
        let resolvedToolAliasForPromotion = nonBlank(existing.toolUseId)
            ?? nonBlank(incoming.toolUseId)
            ?? nonBlank(fallbackToolUseId)
        if isDistinctExecution {
            return enrichNew(
                incoming,
                fallbackTaskId: promotedTaskId(
                    existingTaskId: existing.taskId,
                    existingToolUseId: resolvedToolAliasForPromotion,
                    incomingTaskId: resolvedIncomingTaskId
                ),
                fallbackWorkflowName: nonBlank(fallbackWorkflowName) ?? existing.workflowName,
                fallbackToolUseId: nonBlank(fallbackToolUseId),
                defaultStartTime: nowMs
            )
        }

        let incomingStatus = incoming.status.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingIsTerminal = isTerminalStatus(existing.status) && !existing.isSyntheticallySettled
        let incomingIsTerminal = isTerminalStatus(incomingStatus)
        let incomingIsAuthoritativeTerminal = incomingIsTerminal && !incoming.isSyntheticallySettled
        let preserveTerminalAuthority = existingIsTerminal && !incomingIsAuthoritativeTerminal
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

        let resolvedStart: (time: TimeInterval?, synthesized: Bool) = {
            let existingRunId = nonBlank(existing.runId)
            let incomingRunId = nonBlank(incoming.runId)
            let existingAuth = existing.authoritativeStartTime
            let incomingAuth = incoming.authoritativeStartTime
            if existingRunId != nil && incomingRunId == nil {
                if let auth = existingAuth ?? incomingAuth {
                    return (auth, false)
                }
                return (existing.startTime ?? incoming.startTime, existing.startTime != nil ? existing.isStartTimeSynthesized : incoming.isStartTimeSynthesized)
            }
            if existingRunId == nil && incomingRunId != nil {
                if let auth = incomingAuth ?? existingAuth {
                    return (auth, false)
                }
                return (incoming.startTime ?? existing.startTime, incoming.startTime != nil ? incoming.isStartTimeSynthesized : existing.isStartTimeSynthesized)
            }
            if existingAuth != nil || incomingAuth != nil {
                return (earliestTimestamp(existingAuth, incomingAuth), false)
            }
            return (earliestTimestamp(existing.startTime, incoming.startTime), existing.isStartTimeSynthesized || incoming.isStartTimeSynthesized)
        }()
        let resolvedStartTime = resolvedStart.time

        let resolvedTaskId = promotedTaskId(
            existingTaskId: existing.taskId,
            existingToolUseId: resolvedToolAliasForPromotion,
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
        let resolvedSyntheticallySettled = isTerminalStatus(resolvedStatus)
            && !existingIsTerminal
            && !incomingIsAuthoritativeTerminal
            && (existing.isSyntheticallySettled || incoming.isSyntheticallySettled)
        let resolvedIsAuthoritativeTerminal = isTerminalStatus(resolvedStatus) && !resolvedSyntheticallySettled
        let mergedAgents = reconcileAgents(
            existing: existing.agents,
            incoming: incoming.agents,
            authoritativeCompletedAt: resolvedIsAuthoritativeTerminal ? resolvedCompletedAt : nil
        )
        let settledAgents: [WorkflowAgentSnapshot]
        if isTerminalStatus(resolvedStatus) {
            settledAgents = settleAgents(
                mergedAgents,
                terminalAgentState: terminalAgentState(forWorkflowStatus: resolvedStatus),
                at: resolvedCompletedAt ?? nowMs,
                inferred: resolvedSyntheticallySettled,
                replaceInferred: resolvedIsAuthoritativeTerminal
            )
        } else if revivingSynthetic {
            settledAgents = reviveInferredAgents(mergedAgents)
        } else {
            settledAgents = mergedAgents
        }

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
            isSyntheticallySettled: resolvedSyntheticallySettled,
            isStartTimeSynthesized: resolvedStart.synthesized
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
        incoming: [WorkflowAgentSnapshot],
        authoritativeCompletedAt: TimeInterval? = nil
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
                let merged = mergeAgent(
                    existing: result[idx],
                    incoming: update,
                    authoritativeCompletedAt: authoritativeCompletedAt
                )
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
        incoming: WorkflowAgentSnapshot,
        authoritativeCompletedAt: TimeInterval? = nil
    ) -> WorkflowAgentSnapshot {
        let baseExistingRank = agentStateRank(existing.state)
        let baseIncomingRank = agentStateRank(incoming.state)
        let existingRank = baseExistingRank == 3 ? (existing.inferredTerminalState ? 3 : 4) : baseExistingRank
        let incomingRank = baseIncomingRank == 3 ? (incoming.inferredTerminalState ? 3 : 4) : baseIncomingRank
        let revivingExistingInferred = existing.inferredTerminalState && isActiveAgentState(incoming.state)
        let incomingWinsState = revivingExistingInferred || (incomingRank >= existingRank && incomingRank > 0)
        let resolvedState = incomingWinsState ? incoming.state : existing.state
        let resolvedInferred = incomingWinsState ? incoming.inferredTerminalState : existing.inferredTerminalState
        let resolvedAgentCompletedAt: TimeInterval?
        if revivingExistingInferred {
            resolvedAgentCompletedAt = incoming.completedAt
        } else if incomingWinsState {
            if existing.inferredTerminalState && !incoming.inferredTerminalState {
                resolvedAgentCompletedAt = incoming.completedAt ?? authoritativeCompletedAt
            } else {
                resolvedAgentCompletedAt = incoming.completedAt ?? existing.completedAt
            }
        } else {
            if incoming.inferredTerminalState && !existing.inferredTerminalState {
                resolvedAgentCompletedAt = existing.completedAt ?? authoritativeCompletedAt
            } else {
                resolvedAgentCompletedAt = existing.completedAt ?? incoming.completedAt
            }
        }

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
                agents: resolvedAgents,
                isSyntheticallySettled: run.isSyntheticallySettled,
                isStartTimeSynthesized: run.isStartTimeSynthesized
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
