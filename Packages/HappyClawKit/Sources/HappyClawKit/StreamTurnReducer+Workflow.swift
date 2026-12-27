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

    /// Epoch-second timestamp of the latest observed live update per workflow `taskId`,
    /// used by UI projection so active progress keeps resetting the stall clock.
    public var workflowLastActivityByTaskId: [String: TimeInterval] {
        var result: [String: TimeInterval] = [:]
        result.reserveCapacity(workflowLastLiveWriteAt.count)
        for (taskId, date) in workflowLastLiveWriteAt {
            result[taskId] = date.timeIntervalSince1970
        }
        return result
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
    /// `src/web.ts` `updateSnapshotTask` semantics).
    mutating func mergeWorkflowEvent(
        _ event: StreamEventPayload,
        nowMs: TimeInterval,
        recordLiveWrite: Bool = true
    ) {
        let resolvedTaskId = WorkflowRunSnapshot.nonBlank(event.workflowRun?.taskId)
            ?? WorkflowRunSnapshot.nonBlank(event.taskId)
            ?? WorkflowRunSnapshot.nonBlank(event.toolUseId)
        guard let resolvedTaskId else { return }

        let resolvedToolUseId = WorkflowRunSnapshot.nonBlank(event.workflowRun?.toolUseId)
            ?? WorkflowRunSnapshot.nonBlank(event.toolUseId)
        var existingIndex = findWorkflowRunIndex(taskId: resolvedTaskId, toolUseId: resolvedToolUseId)

        let isWorkflowEvent = event.workflowRun != nil
            || event.taskType == "local_workflow"
            || existingIndex != nil
        guard isWorkflowEvent else {
            bufferPendingTaskEventIfNeeded(event, taskId: resolvedTaskId, nowMs: nowMs)
            return
        }

        // When this live event first identifies a workflow, drain buffered sparse task events
        // in chronological order: older updates apply BEFORE this event; newer ones apply AFTER.
        var deferredLaterEvents: [PendingWorkflowTaskEvent] = []
        if existingIndex == nil {
            let buffered = takePendingEvents(forTaskId: resolvedTaskId, toolUseId: resolvedToolUseId)
            if !buffered.isEmpty {
                let earlier = buffered.filter { $0.nowMs <= nowMs }
                deferredLaterEvents = buffered.filter { $0.nowMs > nowMs }
                if !earlier.isEmpty {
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
                    for pending in earlier {
                        mergeWorkflowEvent(pending.event, nowMs: pending.nowMs, recordLiveWrite: true)
                    }
                    existingIndex = findWorkflowRunIndex(taskId: resolvedTaskId, toolUseId: resolvedToolUseId)
                }
            }
        }

        let previousTaskId = existingIndex.map { workflowRuns[$0].taskId }
        let baseRun: WorkflowRunSnapshot
        if let incomingRun = event.workflowRun {
            if let idx = existingIndex {
                baseRun = WorkflowRunSnapshot.merge(
                    existing: workflowRuns[idx],
                    incoming: incomingRun,
                    fallbackWorkflowName: event.workflowName,
                    fallbackToolUseId: resolvedToolUseId,
                    nowMs: nowMs
                )
            } else {
                baseRun = WorkflowRunSnapshot.enrichNew(
                    incomingRun,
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
                agents: existing.agents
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

        if let usage = event.sdkTaskUsage {
            let isNotification = event.eventType == "task_notification"
            if !isNotification || event.workflowRun?.totalTokens == nil,
               usage.totalTokens > 0 || totalTokens == nil {
                totalTokens = usage.totalTokens
            }
            if !isNotification || event.workflowRun?.totalToolCalls == nil,
               usage.toolUses > 0 || totalToolCalls == nil {
                totalToolCalls = usage.toolUses
            }
            if !isNotification || event.workflowRun?.durationMs == nil,
               usage.durationMs > 0 || durationMs == nil {
                durationMs = usage.durationMs
            }
        }

        if let patch = event.taskPatch {
            if let mapped = WorkflowRunSnapshot.status(fromPatchStatus: patch.status),
               !(WorkflowRunSnapshot.isTerminalStatus(status) && !WorkflowRunSnapshot.isTerminalStatus(mapped)) {
                status = mapped
            }
            if let endTime = patch.endTime {
                completedAt = endTime
            }
            if let patchError = WorkflowRunSnapshot.nonBlank(patch.error) {
                error = patchError
            }
            if WorkflowRunSnapshot.nonBlank(event.workflowRun?.summary) == nil,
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
            if summary.isEmpty,
               let fallback = WorkflowRunSnapshot.nonBlank(event.summary)
                ?? WorkflowRunSnapshot.nonBlank(event.taskDescription) {
                summary = fallback
            }

        case "task_progress":
            if WorkflowRunSnapshot.nonBlank(event.workflowRun?.summary) == nil,
               let progressSummary = WorkflowRunSnapshot.nonBlank(event.summary)
                ?? WorkflowRunSnapshot.nonBlank(event.taskDescription) {
                summary = progressSummary
            }
            let incomingStatus = event.workflowRun?.status ?? ""
            if event.taskPatch?.status == nil
                && !WorkflowRunSnapshot.isTerminalStatus(status)
                && !WorkflowRunSnapshot.isTerminalStatus(incomingStatus) {
                status = "running"
            }

        case "task_updated":
            if event.taskPatch == nil,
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
            completedAt = completedAt ?? nowMs
            if WorkflowRunSnapshot.nonBlank(event.workflowRun?.summary) == nil,
               let notifySummary = WorkflowRunSnapshot.nonBlank(event.summary) {
                summary = notifySummary
            }

        default:
            break
        }

        let resolvedAgents = WorkflowRunSnapshot.isTerminalStatus(status)
            ? WorkflowRunSnapshot.settleAgents(
                baseRun.agents,
                terminalAgentState: WorkflowRunSnapshot.terminalAgentState(forWorkflowStatus: status),
                at: completedAt ?? nowMs
            )
            : baseRun.agents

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
            agents: resolvedAgents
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
            if let idx = findWorkflowRunIndex(taskId: incoming.taskId, toolUseId: incoming.toolUseId) {
                let previousTaskId = workflowRuns[idx].taskId
                let workflowHasNewerLiveWrite = requestedAt.flatMap { req in
                    workflowLastLiveWriteAt[previousTaskId].map { $0 > req }
                } ?? false
                let merged: WorkflowRunSnapshot
                if workflowHasNewerLiveWrite {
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
                workflowRuns[idx] = merged
                if previousTaskId != merged.taskId {
                    migrateWorkflowLiveWriteFence(from: previousTaskId, to: merged.taskId)
                }
            } else {
                workflowRuns.append(incoming)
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
            workflowRuns[idx] = run.settled(terminalStatus: "stopped", terminalAgentState: "stopped", at: nowMs)
        }
    }

    mutating func settleWorkflowRunsForFinish(at nowMs: TimeInterval) {
        for idx in workflowRuns.indices {
            let run = workflowRuns[idx]
            guard WorkflowRunSnapshot.isActiveStatus(run.status) else { continue }
            workflowRuns[idx] = run.settled(terminalStatus: "completed", terminalAgentState: "done", at: nowMs)
        }
    }

    mutating func settleWorkflowRunsForFailure(at nowMs: TimeInterval) {
        for idx in workflowRuns.indices {
            let run = workflowRuns[idx]
            let normalized = run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard WorkflowRunSnapshot.isActiveStatus(run.status) || normalized.isEmpty || normalized == "unknown" else {
                continue
            }
            workflowRuns[idx] = run.settled(terminalStatus: "failed", terminalAgentState: "failed", at: nowMs)
        }
    }

    // MARK: - Private Helpers

    private mutating func recordWorkflowLiveWrite(taskId: String, nowMs: TimeInterval) {
        let writeDate = Date(timeIntervalSince1970: nowMs / 1000)
        if let prev = workflowLastLiveWriteAt[taskId], prev >= writeDate { return }
        workflowLastLiveWriteAt[taskId] = writeDate
    }

    private mutating func migrateWorkflowLiveWriteFence(from oldTaskId: String, to newTaskId: String) {
        guard let oldDate = workflowLastLiveWriteAt.removeValue(forKey: oldTaskId) else { return }
        if let existing = workflowLastLiveWriteAt[newTaskId] {
            workflowLastLiveWriteAt[newTaskId] = max(existing, oldDate)
        } else {
            workflowLastLiveWriteAt[newTaskId] = oldDate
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

    private func findWorkflowRunIndex(taskId: String, toolUseId: String?) -> Int? {
        if let idx = workflowRuns.firstIndex(where: { $0.taskId == taskId }) {
            return idx
        }
        if let toolUseId, !toolUseId.isEmpty {
            return workflowRuns.firstIndex(where: { $0.taskId == toolUseId || $0.toolUseId == toolUseId })
        }
        return nil
    }
}
