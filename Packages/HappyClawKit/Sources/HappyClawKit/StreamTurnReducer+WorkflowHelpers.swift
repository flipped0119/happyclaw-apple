import Foundation

extension StreamTurnReducer {
    private static let maxPendingWorkflowTaskIds = 64
    private static let maxPendingEventsPerTaskId = 8

    // MARK: - Private Helpers

    mutating func recordWorkflowLiveWrite(taskId: String, nowMs: TimeInterval) {
        let seconds = nowMs / 1_000.0
        let writeDate = Date(timeIntervalSince1970: seconds)
        if let prev = workflowLastLiveWriteAt[taskId],
           prev.timeIntervalSinceReferenceDate >= writeDate.timeIntervalSinceReferenceDate {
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

    private static func minFiniteEpochSeconds(_ lhs: TimeInterval?, _ rhs: TimeInterval?) -> TimeInterval? {
        let a = lhs.flatMap { $0.isFinite ? WorkflowRunSnapshot.normalizedEpochSeconds($0) : nil }
        let b = rhs.flatMap { $0.isFinite ? WorkflowRunSnapshot.normalizedEpochSeconds($0) : nil }
        switch (a, b) {
        case let (x?, y?): return min(x, y)
        case let (x?, nil): return x
        case let (nil, y?): return y
        case (nil, nil): return nil
        }
    }

    private static func withReconciledStartTime(
        _ run: WorkflowRunSnapshot,
        startTime: TimeInterval?,
        isSynthesized: Bool = false
    ) -> WorkflowRunSnapshot {
        guard startTime != run.startTime || isSynthesized != run.isStartTimeSynthesized else { return run }
        return WorkflowRunSnapshot(
            taskId: run.taskId, runId: run.runId, workflowName: run.workflowName,
            summary: run.summary, status: run.status, startTime: startTime,
            completedAt: run.completedAt, durationMs: run.durationMs,
            agentCount: run.agentCount, totalTokens: run.totalTokens,
            totalToolCalls: run.totalToolCalls, error: run.error,
            toolUseId: run.toolUseId, phases: run.phases, agents: run.agents,
            isSyntheticallySettled: run.isSyntheticallySettled,
            isStartTimeSynthesized: isSynthesized
        )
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
        // execution B (or three-way A/B/C), first reconcile any two records sharing the same runId
        // (taking the earlier finite startTime) so each distinct execution has one consistent age
        // and no surviving execution is ever retired.
        if let cRun,
           (pRun != nil && pRun != cRun) || (incRun != nil && incRun != cRun) {
            // Case 1: canonical & provisional are BOTH execution A while incoming is distinct C.
            // Coalesce A first with its earliest authoritative startTime; let caller compare A vs C.
            if pRun == cRun {
                let authA = Self.minFiniteEpochSeconds(canonical.authoritativeStartTime, provisional.authoritativeStartTime)
                let mergedBase = WorkflowRunSnapshot.merge(
                    existing: provisional,
                    incoming: canonical,
                    fallbackTaskId: taskId,
                    fallbackWorkflowName: provisional.workflowName,
                    fallbackToolUseId: toolUseId,
                    nowMs: nowMs
                )
                let mergedA = Self.withReconciledStartTime(
                    mergedBase,
                    startTime: authA ?? mergedBase.startTime,
                    isSynthesized: authA == nil && mergedBase.isStartTimeSynthesized
                )
                let keepIdx = min(canonicalIdx, provisionalIdx)
                let dropIdx = max(canonicalIdx, provisionalIdx)
                workflowRuns[keepIdx] = mergedA
                workflowRuns.remove(at: dropIdx)
                if provisional.taskId != mergedA.taskId {
                    migrateWorkflowLiveWriteFence(from: provisional.taskId, to: mergedA.taskId)
                }
                return true
            }

            // Case 2: provisional (B) and incoming have distinct runIds (either 2-way inc==A vs B, or 3-way A/B/C).
            if let pRun, let incRun, pRun != incRun {
                let aStart = (incRun == cRun)
                    ? Self.minFiniteEpochSeconds(canonical.authoritativeStartTime, incomingRun?.authoritativeStartTime)
                    : canonical.authoritativeStartTime
                let canonicalForCompare = Self.withReconciledStartTime(
                    canonical,
                    startTime: aStart ?? canonical.startTime,
                    isSynthesized: aStart == nil && canonical.isStartTimeSynthesized
                )
                let incOlderThanProv: Bool = {
                    if incRun == cRun {
                        return WorkflowRunSnapshot.isOlderDistinctExecution(existing: provisional, incoming: canonicalForCompare)
                    }
                    return incomingRun.map {
                        WorkflowRunSnapshot.isOlderDistinctExecution(existing: provisional, incoming: $0)
                    } ?? false
                }()
                let incOlderThanCanon = (incRun != cRun) && (incomingRun.map {
                    WorkflowRunSnapshot.isOlderDistinctExecution(existing: canonicalForCompare, incoming: $0)
                } ?? false)
                let provOlderThanCanon = WorkflowRunSnapshot.isOlderDistinctExecution(existing: canonicalForCompare, incoming: provisional)

                if incOlderThanProv && !provOlderThanCanon {
                    // Provisional B is newest: promote B to canonical taskId and retire losing distinct run(s) once.
                    retireWorkflowRunId(cRun, unlessMatching: pRun, startTime: aStart)
                    if incRun != cRun {
                        retireWorkflowRunId(incRun, unlessMatching: pRun, startTime: incomingRun?.authoritativeStartTime)
                    }
                    let promotedB = WorkflowRunSnapshot(
                        taskId: taskId, runId: pRun, workflowName: provisional.workflowName,
                        summary: provisional.summary, status: provisional.status, startTime: provisional.startTime,
                        completedAt: provisional.completedAt, durationMs: provisional.durationMs,
                        agentCount: provisional.agentCount, totalTokens: provisional.totalTokens,
                        totalToolCalls: provisional.totalToolCalls, error: provisional.error,
                        toolUseId: toolUseId, phases: provisional.phases, agents: provisional.agents,
                        isSyntheticallySettled: provisional.isSyntheticallySettled,
                        isStartTimeSynthesized: provisional.isStartTimeSynthesized
                    )
                    let keepIdx = min(canonicalIdx, provisionalIdx)
                    let dropIdx = max(canonicalIdx, provisionalIdx)
                    workflowRuns[keepIdx] = promotedB
                    workflowRuns.remove(at: dropIdx)
                    retireWorkflowAlias(canonical.toolUseId, unlessMatching: toolUseId, retiredStartTime: aStart, retiredRunId: cRun)
                    if provisional.taskId != taskId {
                        migrateWorkflowLiveWriteFence(from: provisional.taskId, to: taskId)
                    }
                    return false
                }
                if incOlderThanCanon && provOlderThanCanon {
                    // Canonical A is newest (3-way A > B and A > C): drop rejected provisional B before retiring B & C.
                    let canonicalToolId = WorkflowRunSnapshot.nonBlank(canonical.toolUseId)
                    workflowRuns.remove(at: provisionalIdx)
                    retireWorkflowRunId(pRun, unlessMatching: cRun, startTime: provisional.authoritativeStartTime)
                    retireWorkflowRunId(incRun, unlessMatching: cRun, startTime: incomingRun?.authoritativeStartTime)
                    retireWorkflowAlias(provisional.toolUseId, unlessMatching: canonicalToolId, retiredStartTime: provisional.authoritativeStartTime, retiredRunId: pRun)
                    retireWorkflowAlias(toolUseId, unlessMatching: canonicalToolId, retiredStartTime: incomingRun?.authoritativeStartTime ?? provisional.authoritativeStartTime, retiredRunId: incRun)
                    return false
                }
                // Incoming (C or newer canonical A) wins: remove provisional B and retire B; caller applies incoming.
                workflowRuns.remove(at: provisionalIdx)
                retireWorkflowRunId(pRun, unlessMatching: incRun, startTime: provisional.authoritativeStartTime)
                retireWorkflowAlias(provisional.toolUseId, unlessMatching: toolUseId, retiredStartTime: provisional.authoritativeStartTime, retiredRunId: pRun)
                return true
            }

            // Case 3: 2-way canonical A vs provisional/incoming B (pRun == nil, incRun == nil, or pRun == incRun).
            let effectiveNewRun = incRun.flatMap { $0 != cRun ? $0 : nil } ?? pRun ?? cRun
            let bStart: TimeInterval? = {
                if pRun != nil && pRun == incRun {
                    return Self.minFiniteEpochSeconds(provisional.authoritativeStartTime, incomingRun?.authoritativeStartTime)
                }
                if pRun != nil && incRun == nil {
                    return provisional.authoritativeStartTime ?? incomingRun?.authoritativeStartTime
                }
                return incomingRun?.authoritativeStartTime ?? provisional.authoritativeStartTime
            }()
            let bForCompare = WorkflowRunSnapshot(
                taskId: taskId,
                runId: effectiveNewRun,
                summary: provisional.summary,
                status: provisional.status,
                startTime: bStart
            )
            if WorkflowRunSnapshot.isOlderDistinctExecution(existing: canonical, incoming: bForCompare) {
                let canonicalToolId = WorkflowRunSnapshot.nonBlank(canonical.toolUseId)
                workflowRuns.remove(at: provisionalIdx)
                retireWorkflowRunId(effectiveNewRun, unlessMatching: cRun, startTime: bStart)
                retireWorkflowAlias(provisional.toolUseId, unlessMatching: canonicalToolId, retiredStartTime: bStart, retiredRunId: effectiveNewRun)
                retireWorkflowAlias(toolUseId, unlessMatching: canonicalToolId, retiredStartTime: bStart, retiredRunId: effectiveNewRun)
                return false
            }
            retireWorkflowRunId(canonical.runId, unlessMatching: effectiveNewRun, startTime: canonical.authoritativeStartTime)
            let promotedProvisional = WorkflowRunSnapshot(
                taskId: taskId,
                runId: pRun ?? incRun,
                workflowName: provisional.workflowName,
                summary: provisional.summary,
                status: provisional.status,
                startTime: bStart ?? provisional.startTime,
                completedAt: provisional.completedAt,
                durationMs: provisional.durationMs,
                agentCount: provisional.agentCount,
                totalTokens: provisional.totalTokens,
                totalToolCalls: provisional.totalToolCalls,
                error: provisional.error,
                toolUseId: toolUseId,
                phases: provisional.phases,
                agents: provisional.agents,
                isSyntheticallySettled: provisional.isSyntheticallySettled,
                isStartTimeSynthesized: bStart == nil && provisional.isStartTimeSynthesized
            )
            let keepIdx = min(canonicalIdx, provisionalIdx)
            let dropIdx = max(canonicalIdx, provisionalIdx)
            workflowRuns[keepIdx] = promotedProvisional
            workflowRuns.remove(at: dropIdx)
            retireWorkflowAlias(canonical.toolUseId, unlessMatching: toolUseId, retiredStartTime: canonical.authoritativeStartTime, retiredRunId: canonical.runId)
            if provisional.taskId != taskId {
                migrateWorkflowLiveWriteFence(from: provisional.taskId, to: taskId)
            }
            return true
        } else if let pRun, let incRun, pRun != incRun {
            // Canonical has no runId, while provisional (B) and incoming (C) have distinct runIds:
            // compare B vs C directly before merging the unattributed canonical record so canonical's
            // startTime cannot invert B vs C ordering.
            let incOlderThanProv = incomingRun.map {
                WorkflowRunSnapshot.isOlderDistinctExecution(existing: provisional, incoming: $0)
            } ?? false
            if incOlderThanProv {
                retireWorkflowRunId(incRun, unlessMatching: pRun, startTime: incomingRun?.authoritativeStartTime)
                let promotedB = WorkflowRunSnapshot(
                    taskId: taskId, runId: pRun, workflowName: provisional.workflowName ?? canonical.workflowName,
                    summary: provisional.summary, status: provisional.status, startTime: provisional.startTime,
                    completedAt: provisional.completedAt, durationMs: provisional.durationMs,
                    agentCount: provisional.agentCount, totalTokens: provisional.totalTokens,
                    totalToolCalls: provisional.totalToolCalls, error: provisional.error,
                    toolUseId: toolUseId, phases: provisional.phases, agents: provisional.agents,
                    isSyntheticallySettled: provisional.isSyntheticallySettled,
                    isStartTimeSynthesized: provisional.isStartTimeSynthesized
                )
                let keepIdx = min(canonicalIdx, provisionalIdx)
                let dropIdx = max(canonicalIdx, provisionalIdx)
                workflowRuns[keepIdx] = promotedB
                workflowRuns.remove(at: dropIdx)
                retireWorkflowAlias(canonical.toolUseId, unlessMatching: toolUseId, retiredStartTime: incomingRun?.authoritativeStartTime, retiredRunId: incRun)
                if provisional.taskId != taskId {
                    migrateWorkflowLiveWriteFence(from: provisional.taskId, to: taskId)
                }
                return false
            }
            workflowRuns.remove(at: provisionalIdx)
            retireWorkflowRunId(pRun, unlessMatching: incRun, startTime: provisional.authoritativeStartTime)
            retireWorkflowAlias(provisional.toolUseId, unlessMatching: toolUseId, retiredStartTime: provisional.authoritativeStartTime, retiredRunId: pRun)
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
        retireWorkflowRunId(cRun, unlessMatching: merged.runId, startTime: canonical.authoritativeStartTime)
        retireWorkflowRunId(pRun, unlessMatching: merged.runId, startTime: provisional.authoritativeStartTime)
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
                retiredWorkflowRunIds[runId] = min(existing, knownSec)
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
           let incomingStart = incomingRun.authoritativeStartTime, incomingStart.isFinite,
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
        let rememberedSec = normalizedRetiredRunId.flatMap {
            retiredWorkflowRunIds[$0].flatMap { ($0.isFinite && $0 < Double.greatestFiniteMagnitude) ? $0 : nil }
        }
        let retiredSec = Self.minFiniteEpochSeconds(explicitSec, rememberedSec) ?? Double.greatestFiniteMagnitude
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
                  let runStart = run.authoritativeStartTime, runStart.isFinite else {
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
