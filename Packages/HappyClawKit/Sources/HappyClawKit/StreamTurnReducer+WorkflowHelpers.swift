import Foundation

extension StreamTurnReducer {
    private static let maxPendingWorkflowTaskIds = 64
    private static let maxPendingEventsPerTaskId = 8

    // MARK: - Private Helpers

    mutating func recordWorkflowLiveWrite(taskId: String, nowMs: TimeInterval) {
        let seconds = WorkflowRunSnapshot.normalizedEpochSeconds(nowMs)
        let writeDate = Date(timeIntervalSince1970: seconds)
        if let prev = workflowLastLiveWriteAt[taskId], prev >= writeDate {
            recordWorkflowActivity(taskId: taskId, epochSeconds: seconds)
            return
        }
        workflowLastLiveWriteAt[taskId] = writeDate
        recordWorkflowActivity(taskId: taskId, epochSeconds: seconds)
    }

    mutating func recordWorkflowActivity(taskId: String, epochSeconds: TimeInterval) {
        guard epochSeconds.isFinite else { return }
        if let prev = workflowActivityAt[taskId], prev >= epochSeconds { return }
        workflowActivityAt[taskId] = epochSeconds
    }

    mutating func migrateWorkflowLiveWriteFence(from oldTaskId: String, to newTaskId: String) {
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

    mutating func bufferPendingTaskEventIfNeeded(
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

    mutating func takePendingEvents(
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
    mutating func coalesceProvisionalAndCanonicalRunsIfNeeded(
        taskId: String,
        toolUseId: String?,
        incomingRun: WorkflowRunSnapshot? = nil,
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
        let incRun = WorkflowRunSnapshot.nonBlank(incomingRun?.runId)

        // When canonical belongs to execution A while incoming/provisional belong to a distinct
        // execution B (or three-way A/B/C), resolve order-independently by execution age so the
        // newest execution always survives and losing distinct runIds/aliases are retired cleanly.
        if let cRun,
           (pRun != nil && pRun != cRun) || (incRun != nil && incRun != cRun) {
            let effectiveNewRun = incRun.flatMap { $0 != cRun ? $0 : nil } ?? pRun ?? cRun
            if let pRun, let incRun, pRun != incRun {
                // When incoming carries the canonical execution's runId, reconcile both records'
                // startTime (taking the earlier finite value) so an authoritative execution start
                // overrides any later locally-synthesized arrival timestamp on canonical.
                let canonicalForCompare: WorkflowRunSnapshot = {
                    guard incRun == cRun else { return canonical }
                    let cSec = canonical.startTime.flatMap { $0.isFinite ? WorkflowRunSnapshot.normalizedEpochSeconds($0) : nil }
                    let iSec = incomingRun?.startTime.flatMap { $0.isFinite ? WorkflowRunSnapshot.normalizedEpochSeconds($0) : nil }
                    let resolvedStart: TimeInterval?
                    switch (cSec, iSec) {
                    case let (c?, i?): resolvedStart = min(c, i)
                    case let (c?, nil): resolvedStart = c
                    case let (nil, i?): resolvedStart = i
                    case (nil, nil): resolvedStart = nil
                    }
                    guard resolvedStart != canonical.startTime else { return canonical }
                    return WorkflowRunSnapshot(
                        taskId: canonical.taskId, runId: canonical.runId, workflowName: canonical.workflowName,
                        summary: canonical.summary, status: canonical.status, startTime: resolvedStart,
                        completedAt: canonical.completedAt, durationMs: canonical.durationMs,
                        agentCount: canonical.agentCount, totalTokens: canonical.totalTokens,
                        totalToolCalls: canonical.totalToolCalls, error: canonical.error,
                        toolUseId: canonical.toolUseId, phases: canonical.phases, agents: canonical.agents,
                        isSyntheticallySettled: canonical.isSyntheticallySettled
                    )
                }()
                let incOlderThanProv: Bool = {
                    if incRun == cRun {
                        return WorkflowRunSnapshot.isOlderDistinctExecution(existing: provisional, incoming: canonicalForCompare)
                    }
                    return incomingRun.map {
                        WorkflowRunSnapshot.isOlderDistinctExecution(existing: provisional, incoming: $0)
                    } ?? false
                }()
                let incOlderThanCanon = incomingRun.map {
                    WorkflowRunSnapshot.isOlderDistinctExecution(existing: canonicalForCompare, incoming: $0)
                } ?? false
                let provOlderThanCanon = WorkflowRunSnapshot.isOlderDistinctExecution(existing: canonicalForCompare, incoming: provisional)

                if incOlderThanProv && !provOlderThanCanon {
                    // Provisional B is newest: promote B to canonical taskId and retire both A and C.
                    retireWorkflowRunId(cRun, unlessMatching: pRun, startTime: canonicalForCompare.startTime)
                    retireWorkflowRunId(incRun, unlessMatching: pRun, startTime: incomingRun?.startTime ?? canonicalForCompare.startTime)
                    let promotedB = WorkflowRunSnapshot(
                        taskId: taskId, runId: pRun, workflowName: provisional.workflowName,
                        summary: provisional.summary, status: provisional.status, startTime: provisional.startTime,
                        completedAt: provisional.completedAt, durationMs: provisional.durationMs,
                        agentCount: provisional.agentCount, totalTokens: provisional.totalTokens,
                        totalToolCalls: provisional.totalToolCalls, error: provisional.error,
                        toolUseId: toolUseId, phases: provisional.phases, agents: provisional.agents,
                        isSyntheticallySettled: provisional.isSyntheticallySettled
                    )
                    let keepIdx = min(canonicalIdx, provisionalIdx)
                    let dropIdx = max(canonicalIdx, provisionalIdx)
                    workflowRuns[keepIdx] = promotedB
                    workflowRuns.remove(at: dropIdx)
                    retireWorkflowAlias(canonical.toolUseId, unlessMatching: toolUseId, retiredStartTime: canonicalForCompare.startTime, retiredRunId: cRun)
                    if provisional.taskId != taskId {
                        migrateWorkflowLiveWriteFence(from: provisional.taskId, to: taskId)
                    }
                    return false
                }
                if incOlderThanCanon && provOlderThanCanon {
                    // Canonical A is newest: drop rejected provisional B before retiring B & C and their aliases.
                    let canonicalToolId = WorkflowRunSnapshot.nonBlank(canonical.toolUseId)
                    workflowRuns.remove(at: provisionalIdx)
                    retireWorkflowRunId(pRun, unlessMatching: cRun, startTime: provisional.startTime)
                    retireWorkflowRunId(incRun, unlessMatching: cRun, startTime: incomingRun?.startTime)
                    retireWorkflowAlias(provisional.toolUseId, unlessMatching: canonicalToolId, retiredStartTime: provisional.startTime, retiredRunId: pRun)
                    retireWorkflowAlias(toolUseId, unlessMatching: canonicalToolId, retiredStartTime: incomingRun?.startTime ?? provisional.startTime, retiredRunId: incRun)
                    return false
                }
                // Incoming (C or newer canonical A) is newest: remove provisional B and retire B; caller applies incoming.
                workflowRuns.remove(at: provisionalIdx)
                retireWorkflowRunId(pRun, unlessMatching: incRun, startTime: provisional.startTime)
                retireWorkflowAlias(provisional.toolUseId, unlessMatching: toolUseId, retiredStartTime: provisional.startTime, retiredRunId: pRun)
                return true
            }
            let incomingIsOlderThanCanon = incomingRun.map {
                WorkflowRunSnapshot.isOlderDistinctExecution(existing: canonical, incoming: $0)
            } ?? false
            if WorkflowRunSnapshot.isOlderDistinctExecution(existing: canonical, incoming: provisional)
                || incomingIsOlderThanCanon {
                let canonicalToolId = WorkflowRunSnapshot.nonBlank(canonical.toolUseId)
                let staleStartTime = incomingRun?.startTime ?? provisional.startTime
                workflowRuns.remove(at: provisionalIdx)
                retireWorkflowRunId(provisional.runId, unlessMatching: canonical.runId, startTime: staleStartTime)
                retireWorkflowRunId(incomingRun?.runId, unlessMatching: canonical.runId, startTime: staleStartTime)
                retireWorkflowAlias(provisional.toolUseId, unlessMatching: canonicalToolId, retiredStartTime: staleStartTime, retiredRunId: provisional.runId ?? incomingRun?.runId)
                retireWorkflowAlias(toolUseId, unlessMatching: canonicalToolId, retiredStartTime: staleStartTime, retiredRunId: incomingRun?.runId ?? provisional.runId)
                return false
            }
            retireWorkflowRunId(canonical.runId, unlessMatching: effectiveNewRun, startTime: canonical.startTime)
            retireWorkflowAlias(canonical.toolUseId, unlessMatching: toolUseId, retiredStartTime: canonical.startTime, retiredRunId: canonical.runId)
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
        retireWorkflowRunId(cRun, unlessMatching: merged.runId, startTime: canonical.startTime)
        retireWorkflowRunId(pRun, unlessMatching: merged.runId, startTime: provisional.startTime)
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

    mutating func retireWorkflowRunId(
        _ runId: String?,
        unlessMatching activeRunId: String?,
        startTime: TimeInterval? = nil
    ) {
        guard let runId = WorkflowRunSnapshot.nonBlank(runId),
              runId != WorkflowRunSnapshot.nonBlank(activeRunId) else {
            return
        }
        let knownSec = startTime.flatMap { $0.isFinite ? WorkflowRunSnapshot.normalizedEpochSeconds($0) : nil }
        if let knownSec {
            if let existing = retiredWorkflowRunIds[runId],
               existing.isFinite, existing < Double.greatestFiniteMagnitude {
                retiredWorkflowRunIds[runId] = max(existing, knownSec)
            } else {
                retiredWorkflowRunIds[runId] = knownSec
            }
        } else if retiredWorkflowRunIds[runId] == nil {
            retiredWorkflowRunIds[runId] = Double.greatestFiniteMagnitude
        }
    }

    /// Returns `true` when `alias` is retired and `incomingRun` is NOT a demonstrably newer
    /// distinct execution reclaiming it (if demonstrably newer, unretires the alias and returns `false`).
    mutating func isAliasBlockedByRetirement(
        _ alias: String,
        incomingRun: WorkflowRunSnapshot?
    ) -> Bool {
        guard let retiredSec = retiredWorkflowToolUseIds[alias] else { return false }
        if let incomingRun,
           let incomingRunId = WorkflowRunSnapshot.nonBlank(incomingRun.runId),
           retiredWorkflowRunIds[incomingRunId] == nil,
           let incomingStart = incomingRun.startTime, incomingStart.isFinite,
           WorkflowRunSnapshot.normalizedEpochSeconds(incomingStart) > retiredSec {
            retiredWorkflowToolUseIds.removeValue(forKey: alias)
            pendingWorkflowTaskEvents.removeValue(forKey: alias)
            return false
        }
        return true
    }

    mutating func retireWorkflowAlias(
        _ alias: String?,
        unlessMatching activeToolId: String?,
        retiredStartTime: TimeInterval? = nil,
        retiredRunId: String? = nil,
        removingProvisionalKeepingTaskId keepingTaskId: String? = nil
    ) {
        guard let alias = WorkflowRunSnapshot.nonBlank(alias),
              alias != WorkflowRunSnapshot.nonBlank(activeToolId) else {
            return
        }
        let normalizedRetiredRunId = WorkflowRunSnapshot.nonBlank(retiredRunId)
        let explicitSec = retiredStartTime.flatMap { $0.isFinite ? WorkflowRunSnapshot.normalizedEpochSeconds($0) : nil }
        let rememberedSec = normalizedRetiredRunId.flatMap { retiredWorkflowRunIds[$0] }
        let retiredSec = explicitSec ?? rememberedSec ?? Double.greatestFiniteMagnitude
        // Never retire or delete an alias currently owned by a distinct non-retired execution
        // (either strictly newer than retiredSec or carrying a distinct non-retired runId).
        if workflowRuns.contains(where: { run in
            guard run.taskId == alias || WorkflowRunSnapshot.nonBlank(run.toolUseId) == alias else { return false }
            let ownerRunId = WorkflowRunSnapshot.nonBlank(run.runId)
            if let ownerRunId, retiredWorkflowRunIds[ownerRunId] != nil {
                return false
            }
            if let ownerRunId, let normalizedRetiredRunId, ownerRunId != normalizedRetiredRunId {
                return true
            }
            guard retiredSec.isFinite, retiredSec < Double.greatestFiniteMagnitude,
                  let runStart = run.startTime, runStart.isFinite else {
                return false
            }
            return WorkflowRunSnapshot.normalizedEpochSeconds(runStart) > retiredSec
        }) {
            return
        }
        if let existing = retiredWorkflowToolUseIds[alias] {
            retiredWorkflowToolUseIds[alias] = max(existing, retiredSec)
        } else {
            retiredWorkflowToolUseIds[alias] = retiredSec
        }
        steps.removeAll { step in
            step.kind == .task && (step.taskId == alias || step.toolUseId == alias || step.id == alias)
        }
        pendingWorkflowTaskEvents.removeValue(forKey: alias)
        if let keepingTaskId {
            workflowRuns.removeAll { run in
                run.taskId == alias && run.taskId != keepingTaskId
            }
        }
    }

    func findWorkflowRunIndex(taskId: String, toolUseId: String?) -> Int? {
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
