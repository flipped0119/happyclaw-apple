import Foundation

struct PendingWorkflowTaskEvent: Sendable, Equatable {
    let event: StreamEventPayload
    let nowMs: TimeInterval
}

extension StreamTurnReducer {
    private static let maxPendingWorkflowTaskIds = 64
    private static let maxPendingEventsPerTaskId = 8

    /// Task IDs currently projected as first-class `WorkflowRunSnapshot` cards in this turn.
    public var workflowRunTaskIds: Set<String> {
        Set(workflowRuns.map(\.taskId))
    }

    /// True when at least one live Workflow run in this turn is still actively executing.
    public var hasActiveWorkflowRuns: Bool {
        workflowRuns.contains { WorkflowRunSnapshot.isActiveStatus($0.status) }
    }

    /// Epoch-second timestamp of the latest observed live or snapshot activity per workflow `taskId`,
    /// used by UI projection so ongoing progress keeps resetting the stall clock.
    public var workflowLastActivityByTaskId: [String: TimeInterval] {
        workflowActivityAt
    }

    /// Finite, range-checked millisecond delta conversion so malformed snapshot timestamps never trap.
    static func safeElapsedMs(from startMs: TimeInterval, to endMs: TimeInterval) -> Int {
        guard startMs.isFinite, endMs.isFinite else { return 0 }
        let delta = endMs - startMs
        guard delta.isFinite, delta > 0 else { return 0 }
        let upperBound = Double(Int.max / 2)
        guard delta <= upperBound else { return Int.max / 2 }
        return Int(delta)
    }

    /// Settles an active turn terminated by an unexpected runner/provider `agent_error`:
    /// preserves already-terminal workflow runs while marking unfinished workflows/agents `.failed`.
    public mutating func fail(at nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000) {
        for idx in steps.indices where steps[idx].status == .running {
            steps[idx].endedAt = nowMs
            switch steps[idx].kind {
            case .tool, .task:
                steps[idx].status = .error
            case .thinking:
                steps[idx].status = .done
                if steps[idx].durationMs == nil {
                    steps[idx].durationMs = Self.safeElapsedMs(from: steps[idx].at, to: nowMs)
                }
            case .text:
                steps[idx].status = .done
            }
        }
        settleWorkflowRunsForFailure(at: nowMs)
        statusText = nil
        awaitingModel = false
        isStreaming = false
        isInterrupted = false
        interruptedAt = nil
    }

    /// Keeps `.task` steps consistent with `task_progress` and terminal `task_updated` patches.
    mutating func applyTaskUpdateToStep(at idx: Int, event: StreamEventPayload, nowMs: TimeInterval) {
        if let summary = WorkflowRunSnapshot.nonBlank(event.summary)
            ?? WorkflowRunSnapshot.nonBlank(event.taskPatch?.description)
            ?? WorkflowRunSnapshot.nonBlank(event.taskPatch?.error)
            ?? WorkflowRunSnapshot.nonBlank(event.workflowRun?.summary) {
            steps[idx].summary = summary
        }
        guard let patch = event.taskPatch,
              let mapped = WorkflowRunSnapshot.status(fromPatchStatus: patch.status) else {
            return
        }
        switch mapped {
        case "completed":
            steps[idx].status = .done
            steps[idx].endedAt = patch.endTime ?? nowMs
        case "stopped":
            steps[idx].status = .error
            steps[idx].outcome = .stopped
            steps[idx].endedAt = patch.endTime ?? nowMs
        case "failed":
            steps[idx].status = .error
            steps[idx].endedAt = patch.endTime ?? nowMs
        default:
            break
        }
    }

    /// Merges one task lifecycle `StreamEventPayload` into `workflowRuns` (1:1 with server
    /// `src/web.ts` `updateSnapshotTask` semantics). Returns `false` when the event was rejected as a
    /// stale or retired workflow execution so callers do not append ghost `.task` steps.
    @discardableResult
    mutating func mergeWorkflowEvent(
        _ event: StreamEventPayload,
        nowMs: TimeInterval,
        recordLiveWrite: Bool = true
    ) -> Bool {
        let resolvedTaskId = WorkflowRunSnapshot.nonBlank(event.workflowRun?.taskId)
            ?? WorkflowRunSnapshot.nonBlank(event.taskId)
            ?? WorkflowRunSnapshot.nonBlank(event.toolUseId)
        guard let resolvedTaskId else { return true }

        let resolvedToolUseId = WorkflowRunSnapshot.nonBlank(event.workflowRun?.toolUseId)
            ?? WorkflowRunSnapshot.nonBlank(event.toolUseId)
        if retiredWorkflowToolUseIds.contains(resolvedTaskId)
            || (resolvedToolUseId.map { retiredWorkflowToolUseIds.contains($0) } == true) {
            return false
        }
        if let incomingRun = event.workflowRun,
           let preCheckIdx = findWorkflowRunIndex(taskId: resolvedTaskId, toolUseId: resolvedToolUseId),
           WorkflowRunSnapshot.isOlderDistinctExecution(existing: workflowRuns[preCheckIdx], incoming: incomingRun) {
            // Retire any newly observed stale alias from the older execution and remove its ghost
            // provisional card before rejecting, without touching the active execution.
            retireWorkflowAlias(
                resolvedToolUseId,
                unlessMatching: workflowRuns[preCheckIdx].toolUseId,
                removingProvisionalKeepingTaskId: workflowRuns[preCheckIdx].taskId
            )
            return false
        }
        guard coalesceProvisionalAndCanonicalRunsIfNeeded(
            taskId: resolvedTaskId,
            toolUseId: resolvedToolUseId,
            incomingRunId: event.workflowRun?.runId,
            nowMs: nowMs
        ) else {
            return false
        }
        var existingIndex = findWorkflowRunIndex(taskId: resolvedTaskId, toolUseId: resolvedToolUseId)

        let isWorkflowEvent = event.workflowRun != nil
            || event.taskType == "local_workflow"
            || existingIndex != nil
        guard isWorkflowEvent else {
            bufferPendingTaskEventIfNeeded(event, taskId: resolvedTaskId, nowMs: nowMs)
            return true
        }

        // Drain any buffered sparse task events for this taskId/toolUseId both on first identification
        // AND when a provisional toolUseId run is linked to a canonical taskId.
        var deferredLaterEvents: [PendingWorkflowTaskEvent] = []
        let buffered = takePendingEvents(forTaskId: resolvedTaskId, toolUseId: resolvedToolUseId)
        if !buffered.isEmpty {
            let earlier = buffered.filter { $0.nowMs <= nowMs }
            deferredLaterEvents = buffered.filter { $0.nowMs > nowMs }
            if !earlier.isEmpty {
                if let idx = existingIndex {
                    let existing = workflowRuns[idx]
                    let promoted = WorkflowRunSnapshot.promotedTaskId(
                        existingTaskId: existing.taskId,
                        existingToolUseId: existing.toolUseId ?? resolvedToolUseId,
                        incomingTaskId: resolvedTaskId
                    )
                    if promoted != existing.taskId || (existing.toolUseId == nil && resolvedToolUseId != nil) {
                        workflowRuns[idx] = WorkflowRunSnapshot(
                            taskId: promoted,
                            runId: existing.runId,
                            workflowName: existing.workflowName,
                            summary: existing.summary,
                            status: existing.status,
                            startTime: existing.startTime,
                            completedAt: existing.completedAt,
                            durationMs: existing.durationMs,
                            agentCount: existing.agentCount,
                            totalTokens: existing.totalTokens,
                            totalToolCalls: existing.totalToolCalls,
                            error: existing.error,
                            toolUseId: existing.toolUseId ?? resolvedToolUseId,
                            phases: existing.phases,
                            agents: existing.agents,
                            isSyntheticallySettled: existing.isSyntheticallySettled
                        )
                        if promoted != existing.taskId {
                            migrateWorkflowLiveWriteFence(from: existing.taskId, to: promoted)
                        }
                    }
                } else {
                    let seed = WorkflowRunSnapshot(
                        taskId: resolvedTaskId,
                        workflowName: WorkflowRunSnapshot.nonBlank(event.workflowRun?.workflowName)
                            ?? WorkflowRunSnapshot.nonBlank(event.workflowName),
                        summary: "",
                        status: "running",
                        startTime: earlier.first?.nowMs ?? nowMs,
                        toolUseId: resolvedToolUseId
                    )
                    workflowRuns.append(seed)
                    existingIndex = workflowRuns.count - 1
                }
                for pending in earlier {
                    mergeWorkflowEvent(pending.event, nowMs: pending.nowMs, recordLiveWrite: true)
                }
                existingIndex = findWorkflowRunIndex(taskId: resolvedTaskId, toolUseId: resolvedToolUseId)
            }
        }

        if let idx = existingIndex,
           let incomingRun = event.workflowRun,
           WorkflowRunSnapshot.isOlderDistinctExecution(existing: workflowRuns[idx], incoming: incomingRun) {
            // Ignore delayed events belonging to an explicitly older distinct execution of the same taskId.
            return false
        }
        let previousTaskId = existingIndex.map { workflowRuns[$0].taskId }
        let existingWasTerminal = existingIndex.map {
            WorkflowRunSnapshot.isTerminalStatus(workflowRuns[$0].status) && !workflowRuns[$0].isSyntheticallySettled
        } ?? false
        let isDistinctExecution: Bool = {
            guard let idx = existingIndex,
                  let existingRunId = WorkflowRunSnapshot.nonBlank(workflowRuns[idx].runId),
                  let incomingRunId = WorkflowRunSnapshot.nonBlank(event.workflowRun?.runId) else {
                return false
            }
            return existingRunId != incomingRunId
        }()
        let baseRun: WorkflowRunSnapshot
        if let incomingRun = event.workflowRun {
            if let idx = existingIndex {
                if isDistinctExecution {
                    retireWorkflowAlias(workflowRuns[idx].toolUseId, unlessMatching: resolvedToolUseId)
                }
                baseRun = WorkflowRunSnapshot.merge(
                    existing: workflowRuns[idx],
                    incoming: incomingRun,
                    fallbackTaskId: resolvedTaskId,
                    fallbackWorkflowName: event.workflowName,
                    fallbackToolUseId: resolvedToolUseId,
                    nowMs: nowMs
                )
            } else {
                baseRun = WorkflowRunSnapshot.enrichNew(
                    incomingRun,
                    fallbackTaskId: resolvedTaskId,
                    fallbackWorkflowName: event.workflowName,
                    fallbackToolUseId: resolvedToolUseId,
                    defaultStartTime: nowMs
                )
            }
        } else if let idx = existingIndex {
            let existing = workflowRuns[idx]
            let promotedTaskId = WorkflowRunSnapshot.promotedTaskId(
                existingTaskId: existing.taskId,
                existingToolUseId: existing.toolUseId,
                incomingTaskId: resolvedTaskId
            )
            baseRun = WorkflowRunSnapshot(
                taskId: promotedTaskId,
                runId: existing.runId,
                workflowName: existing.workflowName ?? WorkflowRunSnapshot.nonBlank(event.workflowName),
                summary: existing.summary,
                status: existing.status,
                startTime: existing.startTime,
                completedAt: existing.completedAt,
                durationMs: existing.durationMs,
                agentCount: existing.agentCount,
                totalTokens: existing.totalTokens,
                totalToolCalls: existing.totalToolCalls,
                error: existing.error,
                toolUseId: existing.toolUseId ?? resolvedToolUseId,
                phases: existing.phases,
                agents: existing.agents,
                isSyntheticallySettled: existing.isSyntheticallySettled
            )
        } else {
            let initialSummary = WorkflowRunSnapshot.nonBlank(event.summary)
                ?? WorkflowRunSnapshot.nonBlank(event.taskDescription)
                ?? WorkflowRunSnapshot.nonBlank(event.workflowName)
                ?? ""
            baseRun = WorkflowRunSnapshot(
                taskId: resolvedTaskId,
                workflowName: WorkflowRunSnapshot.nonBlank(event.workflowName),
                summary: initialSummary,
                status: "running",
                startTime: nowMs,
                toolUseId: resolvedToolUseId
            )
        }

        var status = baseRun.status
        var summary = baseRun.summary
        var completedAt = baseRun.completedAt
        var durationMs = baseRun.durationMs
        var totalTokens = baseRun.totalTokens
        var totalToolCalls = baseRun.totalToolCalls
        var error = baseRun.error

        let isNotification = event.eventType == "task_notification"
        let isTerminalEvent = isNotification
            || (event.taskPatch?.status.flatMap { WorkflowRunSnapshot.status(fromPatchStatus: $0) }.map(WorkflowRunSnapshot.isTerminalStatus) == true)
            || (event.workflowRun.map { WorkflowRunSnapshot.isTerminalStatus($0.status) } == true)
        let preserveTerminalData = existingWasTerminal && !isDistinctExecution && !isTerminalEvent

        if let usage = event.sdkTaskUsage {
            if !isNotification || event.workflowRun?.totalTokens == nil {
                if preserveTerminalData {
                    if totalTokens == nil, usage.totalTokens > 0 { totalTokens = usage.totalTokens }
                } else if usage.totalTokens > 0 || totalTokens == nil {
                    totalTokens = usage.totalTokens
                }
            }
            if !isNotification || event.workflowRun?.totalToolCalls == nil {
                if preserveTerminalData {
                    if totalToolCalls == nil, usage.toolUses > 0 { totalToolCalls = usage.toolUses }
                } else if usage.toolUses > 0 || totalToolCalls == nil {
                    totalToolCalls = usage.toolUses
                }
            }
            if !isNotification || event.workflowRun?.durationMs == nil {
                if preserveTerminalData {
                    if durationMs == nil, usage.durationMs > 0 { durationMs = usage.durationMs }
                } else if usage.durationMs > 0 || durationMs == nil {
                    durationMs = usage.durationMs
                }
            }
        }

        let baseRunIsAuthoritativeTerminal = WorkflowRunSnapshot.isTerminalStatus(baseRun.status)
            && !baseRun.isSyntheticallySettled
        let baseRunIsFrozenSynthetic = isInterrupted && baseRun.isSyntheticallySettled
        if let patch = event.taskPatch {
            if let mapped = WorkflowRunSnapshot.status(fromPatchStatus: patch.status),
               !(((existingWasTerminal && !isDistinctExecution) || baseRunIsAuthoritativeTerminal || baseRunIsFrozenSynthetic)
                    && !WorkflowRunSnapshot.isTerminalStatus(mapped)) {
                if !isInterrupted && baseRun.isSyntheticallySettled && WorkflowRunSnapshot.isActiveStatus(mapped) {
                    completedAt = nil
                } else if baseRun.isSyntheticallySettled && WorkflowRunSnapshot.isTerminalStatus(mapped) && patch.endTime == nil {
                    completedAt = nowMs
                }
                status = mapped
            }
            if let endTime = patch.endTime, (!preserveTerminalData || completedAt == nil) {
                completedAt = endTime
            }
            if let patchError = WorkflowRunSnapshot.nonBlank(patch.error), (!preserveTerminalData || error == nil) {
                error = patchError
            }
            if (!preserveTerminalData || WorkflowRunSnapshot.nonBlank(summary) == nil),
               WorkflowRunSnapshot.nonBlank(event.workflowRun?.summary) == nil,
               let patchSummary = WorkflowRunSnapshot.nonBlank(event.summary)
                ?? WorkflowRunSnapshot.nonBlank(patch.description)
                ?? WorkflowRunSnapshot.nonBlank(patch.error) {
                summary = patchSummary
            }
            if WorkflowRunSnapshot.isTerminalStatus(status), completedAt == nil {
                completedAt = nowMs
            }
        }

        switch event.eventType {
        case "task_start", "task_started":
            let trimmedStartStatus = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmedStartStatus.isEmpty || trimmedStartStatus == "unknown" {
                status = "running"
            }
            if summary.isEmpty,
               let fallback = WorkflowRunSnapshot.nonBlank(event.summary)
                ?? WorkflowRunSnapshot.nonBlank(event.taskDescription) {
                summary = fallback
            }

        case "task_progress":
            if (!preserveTerminalData || WorkflowRunSnapshot.nonBlank(summary) == nil),
               WorkflowRunSnapshot.nonBlank(event.workflowRun?.summary) == nil,
               let progressSummary = WorkflowRunSnapshot.nonBlank(event.summary)
                ?? WorkflowRunSnapshot.nonBlank(event.taskDescription) {
                summary = progressSummary
            }
            let incomingStatus = event.workflowRun?.status ?? ""
            if event.taskPatch?.status == nil
                && (!WorkflowRunSnapshot.isTerminalStatus(status) || (!isInterrupted && baseRun.isSyntheticallySettled))
                && !WorkflowRunSnapshot.isTerminalStatus(incomingStatus) {
                if !isInterrupted && baseRun.isSyntheticallySettled {
                    completedAt = nil
                }
                status = "running"
            }

        case "task_updated":
            if !preserveTerminalData || WorkflowRunSnapshot.nonBlank(summary) == nil,
               event.taskPatch == nil,
               WorkflowRunSnapshot.nonBlank(event.workflowRun?.summary) == nil,
               let updatedSummary = WorkflowRunSnapshot.nonBlank(event.summary) {
                summary = updatedSummary
            }

        case "task_notification":
            if let rawTaskStatus = WorkflowRunSnapshot.nonBlank(event.taskStatus) {
                status = WorkflowRunSnapshot.status(fromNotificationStatus: rawTaskStatus)
            } else if !WorkflowRunSnapshot.isTerminalStatus(status) {
                status = "failed"
            }
            completedAt = (baseRun.isSyntheticallySettled && event.workflowRun?.completedAt == nil)
                ? nowMs
                : (completedAt ?? nowMs)
            if WorkflowRunSnapshot.nonBlank(event.workflowRun?.summary) == nil,
               let notifySummary = WorkflowRunSnapshot.nonBlank(event.summary) {
                summary = notifySummary
            }

        default:
            break
        }

        let resolvedSyntheticallySettled = WorkflowRunSnapshot.isTerminalStatus(status)
            && !isTerminalEvent
            && baseRun.isSyntheticallySettled
        let resolvedAgents: [WorkflowAgentSnapshot]
        if WorkflowRunSnapshot.isTerminalStatus(status) {
            resolvedAgents = WorkflowRunSnapshot.settleAgents(
                baseRun.agents,
                terminalAgentState: WorkflowRunSnapshot.terminalAgentState(forWorkflowStatus: status),
                at: completedAt ?? nowMs,
                inferred: resolvedSyntheticallySettled,
                replaceInferred: isTerminalEvent
            )
        } else if baseRun.isSyntheticallySettled && WorkflowRunSnapshot.isActiveStatus(status) {
            resolvedAgents = WorkflowRunSnapshot.reviveInferredAgents(baseRun.agents)
        } else {
            resolvedAgents = baseRun.agents
        }

        let updated = WorkflowRunSnapshot(
            taskId: baseRun.taskId,
            runId: baseRun.runId,
            workflowName: baseRun.workflowName,
            summary: summary,
            status: status,
            startTime: baseRun.startTime,
            completedAt: completedAt,
            durationMs: durationMs,
            agentCount: baseRun.agentCount,
            totalTokens: totalTokens,
            totalToolCalls: totalToolCalls,
            error: error,
            toolUseId: baseRun.toolUseId,
            phases: baseRun.phases,
            agents: resolvedAgents,
            isSyntheticallySettled: resolvedSyntheticallySettled
        )

        if let idx = existingIndex {
            workflowRuns[idx] = updated
        } else {
            workflowRuns.append(updated)
        }

        if let previousTaskId, previousTaskId != updated.taskId {
            migrateWorkflowLiveWriteFence(from: previousTaskId, to: updated.taskId)
        }
        if recordLiveWrite {
            recordWorkflowLiveWrite(taskId: updated.taskId, nowMs: nowMs)
        }

        for pending in deferredLaterEvents {
            mergeWorkflowEvent(pending.event, nowMs: pending.nowMs, recordLiveWrite: true)
        }
        return true
    }

    /// Rehydrates and merges workflow runs from server `stream_snapshot.snapshot.taskStates`.
    mutating func mergeWorkflowRunsFromSnapshot(
        _ taskStates: [StreamSnapshotTaskState]?,
        requestedAt: Date?,
        nowMs: TimeInterval
    ) {
        guard let taskStates, !taskStates.isEmpty else { return }
        for taskState in taskStates where taskState.isWorkflowTask {
            let incoming = WorkflowRunSnapshot.from(taskState: taskState, nowMs: nowMs)
            if retiredWorkflowToolUseIds.contains(incoming.taskId)
                || (WorkflowRunSnapshot.nonBlank(incoming.toolUseId).map { retiredWorkflowToolUseIds.contains($0) } == true) {
                continue
            }
            if let preCheckIdx = findWorkflowRunIndex(taskId: incoming.taskId, toolUseId: incoming.toolUseId),
               WorkflowRunSnapshot.isOlderDistinctExecution(existing: workflowRuns[preCheckIdx], incoming: incoming) {
                retireWorkflowAlias(
                    incoming.toolUseId,
                    unlessMatching: workflowRuns[preCheckIdx].toolUseId,
                    removingProvisionalKeepingTaskId: workflowRuns[preCheckIdx].taskId
                )
                continue
            }
            guard coalesceProvisionalAndCanonicalRunsIfNeeded(
                taskId: incoming.taskId,
                toolUseId: incoming.toolUseId,
                incomingRunId: incoming.runId,
                nowMs: nowMs
            ) else {
                continue
            }
            if let idx = findWorkflowRunIndex(taskId: incoming.taskId, toolUseId: incoming.toolUseId) {
                let previousTaskId = workflowRuns[idx].taskId
                let workflowHasNewerLiveWrite = requestedAt.flatMap { req in
                    workflowLastLiveWriteAt[previousTaskId].map { $0 > req }
                } ?? false
                if isInterrupted
                    && workflowRuns[idx].isSyntheticallySettled
                    && WorkflowRunSnapshot.isActiveStatus(incoming.status) {
                    // Never let an active reconnect snapshot revive a frozen interrupted workflow
                    // regardless of per-workflow live-write timing, while keeping synthetic provenance
                    // intact so a subsequent authoritative terminal snapshot can still settle it.
                    continue
                }
                let merged: WorkflowRunSnapshot
                let existingIsOverridableSynthetic = workflowRuns[idx].isSyntheticallySettled
                    && (WorkflowRunSnapshot.isTerminalStatus(incoming.status)
                        || (!isInterrupted && WorkflowRunSnapshot.isActiveStatus(incoming.status)))
                if workflowHasNewerLiveWrite && !existingIsOverridableSynthetic {
                    merged = WorkflowRunSnapshot.merge(
                        existing: incoming,
                        incoming: workflowRuns[idx],
                        fallbackWorkflowName: nil,
                        fallbackToolUseId: nil,
                        nowMs: nowMs
                    )
                } else {
                    merged = WorkflowRunSnapshot.merge(
                        existing: workflowRuns[idx],
                        incoming: incoming,
                        fallbackWorkflowName: nil,
                        fallbackToolUseId: nil,
                        nowMs: nowMs
                    )
                }
                if let prevRunId = WorkflowRunSnapshot.nonBlank(workflowRuns[idx].runId),
                   let nextRunId = WorkflowRunSnapshot.nonBlank(merged.runId),
                   prevRunId != nextRunId {
                    retireWorkflowAlias(workflowRuns[idx].toolUseId, unlessMatching: merged.toolUseId)
                }
                workflowRuns[idx] = merged
                if previousTaskId != merged.taskId {
                    migrateWorkflowLiveWriteFence(from: previousTaskId, to: merged.taskId)
                }
                if let snapshotUpdatedAt = taskState.updatedAt, snapshotUpdatedAt.isFinite {
                    recordWorkflowActivity(
                        taskId: merged.taskId,
                        epochSeconds: WorkflowRunSnapshot.normalizedEpochSeconds(snapshotUpdatedAt)
                    )
                }
            } else {
                let appended: WorkflowRunSnapshot
                if isInterrupted && !WorkflowRunSnapshot.isTerminalStatus(incoming.status) {
                    appended = incoming.settled(
                        terminalStatus: "stopped",
                        terminalAgentState: "stopped",
                        at: interruptedAt.map { $0.timeIntervalSince1970 * 1_000 } ?? nowMs,
                        synthetic: true
                    )
                } else {
                    appended = incoming
                }
                workflowRuns.append(appended)
                if let snapshotUpdatedAt = taskState.updatedAt, snapshotUpdatedAt.isFinite {
                    recordWorkflowActivity(
                        taskId: appended.taskId,
                        epochSeconds: WorkflowRunSnapshot.normalizedEpochSeconds(snapshotUpdatedAt)
                    )
                }
            }
            let pending = takePendingEvents(forTaskId: incoming.taskId, toolUseId: incoming.toolUseId)
            for item in pending {
                if let requestedAt {
                    let itemDate = Date(timeIntervalSince1970: item.nowMs / 1000)
                    guard itemDate >= requestedAt else { continue }
                }
                mergeWorkflowEvent(item.event, nowMs: item.nowMs, recordLiveWrite: true)
            }
        }
    }

    mutating func settleWorkflowRunsForInterrupt(at nowMs: TimeInterval) {
        for idx in workflowRuns.indices {
            let run = workflowRuns[idx]
            let normalized = run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard WorkflowRunSnapshot.isActiveStatus(run.status) || normalized.isEmpty || normalized == "unknown" else {
                continue
            }
            workflowRuns[idx] = run.settled(terminalStatus: "stopped", terminalAgentState: "stopped", at: nowMs, synthetic: true)
        }
    }

    mutating func settleWorkflowRunsForFinish(at nowMs: TimeInterval) {
        for idx in workflowRuns.indices {
            let run = workflowRuns[idx]
            let normalized = run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard WorkflowRunSnapshot.isActiveStatus(run.status) || normalized.isEmpty || normalized == "unknown" else {
                continue
            }
            workflowRuns[idx] = run.settled(terminalStatus: "completed", terminalAgentState: "done", at: nowMs, synthetic: true)
        }
    }

    mutating func settleWorkflowRunsForFailure(at nowMs: TimeInterval) {
        for idx in workflowRuns.indices {
            let run = workflowRuns[idx]
            let normalized = run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard WorkflowRunSnapshot.isActiveStatus(run.status) || normalized.isEmpty || normalized == "unknown" else {
                continue
            }
            workflowRuns[idx] = run.settled(terminalStatus: "failed", terminalAgentState: "failed", at: nowMs, synthetic: true)
        }
    }

    // MARK: - Private Helpers

    private mutating func recordWorkflowLiveWrite(taskId: String, nowMs: TimeInterval) {
        let seconds = WorkflowRunSnapshot.normalizedEpochSeconds(nowMs)
        let writeDate = Date(timeIntervalSince1970: seconds)
        if let prev = workflowLastLiveWriteAt[taskId], prev >= writeDate {
            recordWorkflowActivity(taskId: taskId, epochSeconds: seconds)
            return
        }
        workflowLastLiveWriteAt[taskId] = writeDate
        recordWorkflowActivity(taskId: taskId, epochSeconds: seconds)
    }

    private mutating func recordWorkflowActivity(taskId: String, epochSeconds: TimeInterval) {
        guard epochSeconds.isFinite else { return }
        if let prev = workflowActivityAt[taskId], prev >= epochSeconds { return }
        workflowActivityAt[taskId] = epochSeconds
    }

    private mutating func migrateWorkflowLiveWriteFence(from oldTaskId: String, to newTaskId: String) {
        if let oldDate = workflowLastLiveWriteAt.removeValue(forKey: oldTaskId) {
            if let existing = workflowLastLiveWriteAt[newTaskId] {
                workflowLastLiveWriteAt[newTaskId] = max(existing, oldDate)
            } else {
                workflowLastLiveWriteAt[newTaskId] = oldDate
            }
        }
        if let oldActivity = workflowActivityAt.removeValue(forKey: oldTaskId) {
            recordWorkflowActivity(taskId: newTaskId, epochSeconds: oldActivity)
        }
    }

    private mutating func bufferPendingTaskEventIfNeeded(
        _ event: StreamEventPayload,
        taskId: String,
        nowMs: TimeInterval
    ) {
        guard event.eventType == "task_progress"
            || event.eventType == "task_updated"
            || event.eventType == "task_notification" else {
            return
        }
        let hasPayload = event.taskStatus != nil
            || event.taskPatch != nil
            || event.sdkTaskUsage != nil
            || WorkflowRunSnapshot.nonBlank(event.summary) != nil
        guard hasPayload else { return }

        if pendingWorkflowTaskEvents[taskId] == nil,
           pendingWorkflowTaskEvents.count >= Self.maxPendingWorkflowTaskIds,
           let oldestKey = pendingWorkflowTaskEvents.min(by: { lhs, rhs in
               (lhs.value.last?.nowMs ?? 0) < (rhs.value.last?.nowMs ?? 0)
           })?.key {
            pendingWorkflowTaskEvents.removeValue(forKey: oldestKey)
        }
        var bucket = pendingWorkflowTaskEvents[taskId] ?? []
        bucket.append(PendingWorkflowTaskEvent(event: event, nowMs: nowMs))
        if bucket.count > Self.maxPendingEventsPerTaskId {
            bucket.removeFirst(bucket.count - Self.maxPendingEventsPerTaskId)
        }
        pendingWorkflowTaskEvents[taskId] = bucket
    }

    private mutating func takePendingEvents(
        forTaskId taskId: String,
        toolUseId: String?
    ) -> [PendingWorkflowTaskEvent] {
        var buffered = pendingWorkflowTaskEvents.removeValue(forKey: taskId) ?? []
        if let toolUseId, toolUseId != taskId,
           let extra = pendingWorkflowTaskEvents.removeValue(forKey: toolUseId) {
            buffered.append(contentsOf: extra)
        }
        if buffered.count > 1 {
            buffered.sort { $0.nowMs < $1.nowMs }
        }
        return buffered
    }

    /// Returns `false` if the linking event references an older provisional execution that must be rejected.
    @discardableResult
    private mutating func coalesceProvisionalAndCanonicalRunsIfNeeded(
        taskId: String,
        toolUseId: String?,
        incomingRunId: String? = nil,
        nowMs: TimeInterval
    ) -> Bool {
        guard let toolUseId, !toolUseId.isEmpty, toolUseId != taskId,
              let canonicalIdx = workflowRuns.firstIndex(where: { $0.taskId == taskId }),
              let provisionalIdx = workflowRuns.firstIndex(where: { $0.taskId == toolUseId || $0.toolUseId == toolUseId }),
              canonicalIdx != provisionalIdx else {
            return true
        }
        let canonical = workflowRuns[canonicalIdx]
        let provisional = workflowRuns[provisionalIdx]
        let cRun = WorkflowRunSnapshot.nonBlank(canonical.runId)
        let pRun = WorkflowRunSnapshot.nonBlank(provisional.runId)
        let incRun = WorkflowRunSnapshot.nonBlank(incomingRunId)

        // When canonical belongs to execution A while incoming/provisional belong to a distinct
        // execution B, verify execution age first: reject an older provisional execution instead
        // of letting it drop the newer canonical run.
        if let cRun, let effectiveNewRun = incRun ?? pRun, cRun != effectiveNewRun {
            if let pRun, let incRun, pRun != incRun { return true }
            if WorkflowRunSnapshot.isOlderDistinctExecution(existing: canonical, incoming: provisional) {
                let canonicalToolId = WorkflowRunSnapshot.nonBlank(canonical.toolUseId)
                retireWorkflowAlias(provisional.toolUseId, unlessMatching: canonicalToolId)
                retireWorkflowAlias(toolUseId, unlessMatching: canonicalToolId)
                workflowRuns.remove(at: provisionalIdx)
                return false
            }
            retireWorkflowAlias(canonical.toolUseId, unlessMatching: toolUseId)
            let promotedProvisional = WorkflowRunSnapshot(
                taskId: taskId,
                runId: pRun ?? incRun,
                workflowName: provisional.workflowName,
                summary: provisional.summary,
                status: provisional.status,
                startTime: provisional.startTime,
                completedAt: provisional.completedAt,
                durationMs: provisional.durationMs,
                agentCount: provisional.agentCount,
                totalTokens: provisional.totalTokens,
                totalToolCalls: provisional.totalToolCalls,
                error: provisional.error,
                toolUseId: toolUseId,
                phases: provisional.phases,
                agents: provisional.agents,
                isSyntheticallySettled: provisional.isSyntheticallySettled
            )
            let keepIdx = min(canonicalIdx, provisionalIdx)
            let dropIdx = max(canonicalIdx, provisionalIdx)
            workflowRuns[keepIdx] = promotedProvisional
            workflowRuns.remove(at: dropIdx)
            if provisional.taskId != taskId {
                migrateWorkflowLiveWriteFence(from: provisional.taskId, to: taskId)
            }
            return true
        }

        let merged = WorkflowRunSnapshot.merge(
            existing: provisional,
            incoming: canonical,
            fallbackTaskId: taskId,
            fallbackWorkflowName: provisional.workflowName,
            fallbackToolUseId: toolUseId,
            nowMs: nowMs
        )
        let keepIdx = min(canonicalIdx, provisionalIdx)
        let dropIdx = max(canonicalIdx, provisionalIdx)
        workflowRuns[keepIdx] = merged
        workflowRuns.remove(at: dropIdx)
        if provisional.taskId != merged.taskId {
            migrateWorkflowLiveWriteFence(from: provisional.taskId, to: merged.taskId)
        }
        if canonical.taskId != merged.taskId {
            migrateWorkflowLiveWriteFence(from: canonical.taskId, to: merged.taskId)
        }
        return true
    }

    private mutating func retireWorkflowAlias(
        _ alias: String?,
        unlessMatching activeToolId: String?,
        removingProvisionalKeepingTaskId keepingTaskId: String? = nil
    ) {
        guard let alias = WorkflowRunSnapshot.nonBlank(alias),
              alias != WorkflowRunSnapshot.nonBlank(activeToolId) else {
            return
        }
        retiredWorkflowToolUseIds.insert(alias)
        steps.removeAll { step in
            step.kind == .task && (step.taskId == alias || step.toolUseId == alias || step.id == alias)
        }
        if let keepingTaskId {
            workflowRuns.removeAll { run in
                run.taskId == alias && run.taskId != keepingTaskId
            }
        }
    }

    private func findWorkflowRunIndex(taskId: String, toolUseId: String?) -> Int? {
        if let idx = workflowRuns.firstIndex(where: { $0.taskId == taskId }) {
            return idx
        }
        if let toolUseId, !toolUseId.isEmpty,
           let idx = workflowRuns.firstIndex(where: { $0.taskId == toolUseId || $0.toolUseId == toolUseId }) {
            return idx
        }
        if let idx = workflowRuns.firstIndex(where: { $0.toolUseId == taskId }) {
            return idx
        }
        return nil
    }
}
