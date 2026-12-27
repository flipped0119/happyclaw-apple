import Foundation
import HappyClawKit

// MARK: - Live / Settled Snapshot Merge

extension HCWorkflowProjection {
    /// Deduplicates and merges live streaming snapshots with settled persisted snapshots while
    /// preserving stable order, matching provisional `toolUseId` runs to canonical `taskId` runs,
    /// retaining richer details, and preventing terminal-to-running flicker.
    public static func merge(
        live: [WorkflowRunSnapshot],
        settled: [WorkflowRunSnapshot]
    ) -> [WorkflowRunSnapshot] {
        let dedupedSettled = deduplicate(settled)
        let dedupedLive = deduplicate(live)

        var merged = dedupedSettled
        for liveRun in dedupedLive {
            coalesce(liveRun, into: &merged, preferOlderOnBothTerminal: true)
        }
        return merged
    }

    /// Merges optional existing (live/synthetic) and incoming (settled/server) workflow run lists
    /// without dropping richer live metadata or allowing stale running snapshots to regress terminal state.
    public static func mergeWorkflowRuns(
        existing: [WorkflowRunSnapshot]?,
        incoming: [WorkflowRunSnapshot]?
    ) -> [WorkflowRunSnapshot]? {
        switch (existing, incoming) {
        case let (existingRuns?, incomingRuns?) where !existingRuns.isEmpty && !incomingRuns.isEmpty:
            return merge(live: existingRuns, settled: incomingRuns)
        case let (_, incomingRuns?) where !incomingRuns.isEmpty:
            return deduplicate(incomingRuns)
        case let (existingRuns?, _) where !existingRuns.isEmpty:
            return deduplicate(existingRuns)
        default:
            return incoming ?? existing
        }
    }

    /// True when two workflow lists share at least one execution-compatible workflow identity
    /// (`taskId`, `runId`, or provisional `toolUseId` cross-match without conflicting non-blank `runId`s).
    public static func hasCompatibleWorkflowMatch(
        _ lhs: [WorkflowRunSnapshot],
        _ rhs: [WorkflowRunSnapshot]
    ) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        for a in lhs {
            let aTask = nonBlank(a.taskId)
            let aRun = nonBlank(a.runId)
            let aTool = nonBlank(a.toolUseId)
            for b in rhs {
                if hasConflictingRunId(a, b) { continue }
                let bTask = nonBlank(b.taskId)
                let bRun = nonBlank(b.runId)
                let bTool = nonBlank(b.toolUseId)
                if let aTask, aTask == bTask { return true }
                if let aRun, aRun == bRun { return true }
                if let aTool, aTool == bTool || aTool == bTask { return true }
                if let bTool, bTool == aTask { return true }
            }
        }
        return false
    }

    /// True when both workflow lists are non-empty and share zero compatible workflow identities,
    /// indicating they belong to different executions even when reply text happens to match.
    public static func hasConflictingWorkflowIdentities(
        _ lhs: [WorkflowRunSnapshot]?,
        _ rhs: [WorkflowRunSnapshot]?
    ) -> Bool {
        guard let lhs, !lhs.isEmpty, let rhs, !rhs.isEmpty else { return false }
        return !hasCompatibleWorkflowMatch(lhs, rhs)
    }

    // MARK: Private Merge Helpers

    public static func deduplicate(_ runs: [WorkflowRunSnapshot]) -> [WorkflowRunSnapshot] {
        var result: [WorkflowRunSnapshot] = []
        result.reserveCapacity(runs.count)
        for run in runs {
            coalesce(run, into: &result, preferOlderOnBothTerminal: false)
        }
        return result
    }

    private static func matchesIdentity(_ lhs: WorkflowRunSnapshot, _ rhs: WorkflowRunSnapshot) -> Bool {
        let lTask = nonBlank(lhs.taskId)
        let lRun = nonBlank(lhs.runId)
        let lTool = nonBlank(lhs.toolUseId)
        let rTask = nonBlank(rhs.taskId)
        let rRun = nonBlank(rhs.runId)
        let rTool = nonBlank(rhs.toolUseId)
        if let lTask, lTask == rTask { return true }
        if let lRun, lRun == rRun { return true }
        if let lTool, lTool == rTool || lTool == rTask { return true }
        if let rTool, rTool == lTask { return true }
        return false
    }

    /// Coalesces `incoming` against all matching entries in `runs`, collapsing separate provisional
    /// and canonical entries into a single entry and guaranteeing unique non-blank `taskId`s across `runs`.
    private static func coalesce(
        _ rawIncoming: WorkflowRunSnapshot,
        into runs: inout [WorkflowRunSnapshot],
        preferOlderOnBothTerminal: Bool
    ) {
        let incoming: WorkflowRunSnapshot
        if let validTaskId = nonBlank(rawIncoming.taskId) {
            if validTaskId == rawIncoming.taskId {
                incoming = rawIncoming
            } else {
                incoming = WorkflowRunSnapshot(
                    taskId: validTaskId, runId: rawIncoming.runId, workflowName: rawIncoming.workflowName,
                    summary: rawIncoming.summary, status: rawIncoming.status, startTime: rawIncoming.startTime,
                    completedAt: rawIncoming.completedAt, durationMs: rawIncoming.durationMs,
                    agentCount: rawIncoming.agentCount, totalTokens: rawIncoming.totalTokens,
                    totalToolCalls: rawIncoming.totalToolCalls, error: rawIncoming.error,
                    toolUseId: rawIncoming.toolUseId, phases: rawIncoming.phases, agents: rawIncoming.agents,
                    isSyntheticallySettled: rawIncoming.isSyntheticallySettled
                )
            }
        } else if let fallbackId = nonBlank(rawIncoming.runId) ?? nonBlank(rawIncoming.toolUseId) {
            incoming = WorkflowRunSnapshot(
                taskId: fallbackId, runId: rawIncoming.runId, workflowName: rawIncoming.workflowName,
                summary: rawIncoming.summary, status: rawIncoming.status, startTime: rawIncoming.startTime,
                completedAt: rawIncoming.completedAt, durationMs: rawIncoming.durationMs,
                agentCount: rawIncoming.agentCount, totalTokens: rawIncoming.totalTokens,
                totalToolCalls: rawIncoming.totalToolCalls, error: rawIncoming.error,
                toolUseId: rawIncoming.toolUseId, phases: rawIncoming.phases, agents: rawIncoming.agents,
                isSyntheticallySettled: rawIncoming.isSyntheticallySettled
            )
        } else {
            // Drop completely unidentifiable malformed snapshots (blank taskId, runId, and toolUseId).
            return
        }

        let matchedIndices = runs.indices.filter { matchesIdentity(runs[$0], incoming) }
        guard !matchedIndices.isEmpty else {
            runs.append(incoming)
            return
        }
        let compatibleIndices = matchedIndices.filter { !hasConflictingRunId(runs[$0], incoming) }
        guard let keepIdx = compatibleIndices.first else {
            // All matched entries belong to conflicting runIds; fold all matched slots by
            // execution-age selection so the result is independent of input order.
            let slot = matchedIndices[0]
            var winner = mergePair(older: runs[slot], newer: incoming, preferOlderOnBothTerminal: preferOlderOnBothTerminal)
            for extraIdx in matchedIndices.dropFirst() {
                winner = mergePair(older: runs[extraIdx], newer: winner, preferOlderOnBothTerminal: preferOlderOnBothTerminal)
            }
            runs[slot] = winner
            for extraIdx in matchedIndices.dropFirst().reversed() {
                runs.remove(at: extraIdx)
            }
            resolveTaskIdCollisions(around: slot, in: &runs, preferOlderOnBothTerminal: preferOlderOnBothTerminal)
            return
        }
        var combined = runs[keepIdx]
        var removedIndices: [Int] = []
        for extraIdx in compatibleIndices.dropFirst() {
            if !hasConflictingRunId(combined, runs[extraIdx]) {
                combined = mergePair(older: combined, newer: runs[extraIdx], preferOlderOnBothTerminal: preferOlderOnBothTerminal)
                removedIndices.append(extraIdx)
            }
        }
        runs[keepIdx] = mergePair(older: combined, newer: incoming, preferOlderOnBothTerminal: preferOlderOnBothTerminal)
        for extraIdx in removedIndices.reversed() {
            runs.remove(at: extraIdx)
        }
        resolveTaskIdCollisions(around: keepIdx, in: &runs, preferOlderOnBothTerminal: preferOlderOnBothTerminal)
    }

    private static func resolveTaskIdCollisions(
        around keepIdx: Int,
        in runs: inout [WorkflowRunSnapshot],
        preferOlderOnBothTerminal: Bool
    ) {
        guard runs.indices.contains(keepIdx),
              let finalTaskId = nonBlank(runs[keepIdx].taskId) else {
            return
        }
        var currentIdx = keepIdx
        var scanIdx = 0
        while scanIdx < runs.count {
            if scanIdx != currentIdx, nonBlank(runs[scanIdx].taskId) == finalTaskId {
                let winner = mergePair(
                    older: runs[scanIdx],
                    newer: runs[currentIdx],
                    preferOlderOnBothTerminal: preferOlderOnBothTerminal
                )
                let survivor = min(currentIdx, scanIdx)
                let drop = max(currentIdx, scanIdx)
                runs[survivor] = winner
                runs.remove(at: drop)
                currentIdx = survivor
            } else {
                scanIdx += 1
            }
        }
    }

    private static func isProvisionalTaskId(_ run: WorkflowRunSnapshot, resolvedToolUseId: String?) -> Bool {
        guard let taskId = nonBlank(run.taskId) else { return true }
        if let toolId = nonBlank(run.toolUseId) ?? resolvedToolUseId, taskId == toolId {
            return true
        }
        if let runId = nonBlank(run.runId), taskId == runId {
            return true
        }
        return false
    }

    private static func hasConflictingRunId(_ lhs: WorkflowRunSnapshot, _ rhs: WorkflowRunSnapshot) -> Bool {
        guard let lRun = nonBlank(lhs.runId), let rRun = nonBlank(rhs.runId) else {
            return false
        }
        return lRun != rRun
    }

    private static func pickDistinctExecution(
        older: WorkflowRunSnapshot,
        newer: WorkflowRunSnapshot,
        preferOlderOnTie: Bool
    ) -> WorkflowRunSnapshot {
        let olderStart = normalizeEpochSeconds(older.startTime)
        let newerStart = normalizeEpochSeconds(newer.startTime)
        switch (olderStart, newerStart) {
        case let (o?, n?) where o != n:
            return n > o ? newer : older
        default:
            return preferOlderOnTie ? older : newer
        }
    }

    private static func mergePair(
        older: WorkflowRunSnapshot,
        newer: WorkflowRunSnapshot,
        preferOlderOnBothTerminal: Bool
    ) -> WorkflowRunSnapshot {
        if hasConflictingRunId(older, newer) {
            return pickDistinctExecution(older: older, newer: newer, preferOlderOnTie: preferOlderOnBothTerminal)
        }
        let olderRank = runStatusRank(older)
        let newerRank = runStatusRank(newer)

        let olderWins: Bool
        if olderRank != newerRank {
            olderWins = olderRank > newerRank
        } else if olderRank >= 2 {
            olderWins = preferOlderOnBothTerminal
        } else {
            olderWins = false
        }

        let primary = olderWins ? older : newer
        let secondary = olderWins ? newer : older
        let primaryRank = runStatusRank(primary)
        let resolvedSynthetic = primaryRank == 2

        let resolvedToolUseId = nonBlank(primary.toolUseId) ?? nonBlank(secondary.toolUseId)
        let primaryTaskId = nonBlank(primary.taskId)
        let secondaryTaskId = nonBlank(secondary.taskId)
        let resolvedTaskId: String
        if let primaryTaskId, !isProvisionalTaskId(primary, resolvedToolUseId: resolvedToolUseId) {
            resolvedTaskId = primaryTaskId
        } else if let secondaryTaskId, !isProvisionalTaskId(secondary, resolvedToolUseId: resolvedToolUseId) {
            resolvedTaskId = secondaryTaskId
        } else {
            resolvedTaskId = primaryTaskId ?? secondaryTaskId ?? primary.taskId
        }

        let resolvedStatus = primaryRank > 0 ? primary.status : secondary.status
        let authoritativeRunCompletedAt: TimeInterval? = primaryRank == 3
            ? (primary.completedAt ?? (secondary.isSyntheticallySettled ? nil : secondary.completedAt))
            : nil
        let resolvedCompletedAt: TimeInterval? = primaryRank == 3
            ? authoritativeRunCompletedAt
            : (primary.completedAt ?? secondary.completedAt)
        let combinedAgents = mergeAgents(
            primary: primary.agents,
            secondary: secondary.agents,
            authoritativeCompletedAt: authoritativeRunCompletedAt
        )
        let settledAgents: [WorkflowAgentSnapshot]
        if primaryRank == 3 {
            // Authoritative server terminal outcome settles both active agents AND synthetically
            // inferred agents while leaving genuinely completed/failed/stopped agents untouched.
            settledAgents = settleAgents(
                combinedAgents,
                forTerminalStatus: resolvedStatus,
                completedAt: resolvedCompletedAt,
                replaceInferred: true,
                markInferred: false
            )
        } else if primaryRank == 2 {
            settledAgents = settleAgents(
                combinedAgents,
                forTerminalStatus: resolvedStatus,
                completedAt: resolvedCompletedAt,
                replaceInferred: false,
                markInferred: true
            )
        } else {
            settledAgents = combinedAgents
        }

        return WorkflowRunSnapshot(
            taskId: resolvedTaskId,
            runId: nonBlank(primary.runId) ?? nonBlank(secondary.runId),
            workflowName: nonBlank(primary.workflowName) ?? nonBlank(secondary.workflowName),
            summary: nonBlank(primary.summary) ?? nonBlank(secondary.summary) ?? "",
            status: resolvedStatus,
            startTime: minOptionalTime(older.startTime, newer.startTime),
            completedAt: resolvedCompletedAt,
            durationMs: positiveOrNil(primary.durationMs)
                ?? positiveOrNil(secondary.durationMs)
                ?? primary.durationMs
                ?? secondary.durationMs,
            agentCount: maxOptional(older.agentCount, newer.agentCount),
            totalTokens: maxOptional(older.totalTokens, newer.totalTokens),
            totalToolCalls: maxOptional(older.totalToolCalls, newer.totalToolCalls),
            error: nonBlank(primary.error) ?? nonBlank(secondary.error),
            toolUseId: resolvedToolUseId,
            phases: mergePhases(primary: primary.phases, secondary: secondary.phases),
            agents: settledAgents,
            isSyntheticallySettled: resolvedSynthetic
        )
    }

    private static func settleAgents(
        _ agents: [WorkflowAgentSnapshot],
        forTerminalStatus status: String,
        completedAt: TimeInterval?,
        replaceInferred: Bool,
        markInferred: Bool
    ) -> [WorkflowAgentSnapshot] {
        let outcome = HCWorkflowOutcome.normalize(status)
        let terminalState: String
        switch outcome {
        case .completed: terminalState = "done"
        case .stopped: terminalState = "stopped"
        case .failed, .stalled, .running: terminalState = "failed"
        }
        return agents.map { agent in
            let shouldSettle = HCWorkflowAgentState.normalize(agent.state).isActive
                || (replaceInferred && agent.inferredTerminalState)
            guard shouldSettle else { return agent }
            let resolvedCompletedAt = (replaceInferred && agent.inferredTerminalState)
                ? (completedAt ?? agent.completedAt)
                : (agent.completedAt ?? completedAt)
            return WorkflowAgentSnapshot(
                index: agent.index,
                label: agent.label,
                phaseIndex: agent.phaseIndex,
                phaseTitle: agent.phaseTitle,
                agentId: agent.agentId,
                model: agent.model,
                fallbackModel: agent.fallbackModel,
                state: terminalState,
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
                inferredTerminalState: markInferred
            )
        }
    }

    private static func mergePhases(
        primary: [WorkflowPhaseSnapshot],
        secondary: [WorkflowPhaseSnapshot]
    ) -> [WorkflowPhaseSnapshot] {
        if primary.isEmpty { return secondary }
        if secondary.isEmpty { return primary }

        var secondaryByKey: [String: WorkflowPhaseSnapshot] = [:]
        for phase in secondary {
            secondaryByKey[phaseMergeKey(phase)] = phase
        }

        var result: [WorkflowPhaseSnapshot] = []
        var seenKeys: Set<String> = []
        result.reserveCapacity(max(primary.count, secondary.count))

        for phase in primary {
            let key = phaseMergeKey(phase)
            guard seenKeys.insert(key).inserted else { continue }
            let fallback = secondaryByKey[key]
            result.append(WorkflowPhaseSnapshot(
                index: phase.index,
                title: nonBlank(phase.title) ?? fallback?.title ?? phase.title,
                detail: nonBlank(phase.detail) ?? nonBlank(fallback?.detail)
            ))
        }

        for phase in secondary {
            let key = phaseMergeKey(phase)
            guard seenKeys.insert(key).inserted else { continue }
            result.append(phase)
        }

        return result
    }

    private static func mergeAgents(
        primary: [WorkflowAgentSnapshot],
        secondary: [WorkflowAgentSnapshot],
        authoritativeCompletedAt: TimeInterval? = nil
    ) -> [WorkflowAgentSnapshot] {
        if primary.isEmpty { return secondary }
        if secondary.isEmpty { return primary }

        var secondaryById: [String: Int] = [:]
        var secondaryByPos: [String: [Int]] = [:]
        for (idx, agent) in secondary.enumerated() {
            if let id = nonBlank(agent.agentId) {
                secondaryById[id] = idx
            }
            secondaryByPos[agentPositionalKey(agent), default: []].append(idx)
        }

        var usedSecondary: Set<Int> = []
        var result: [WorkflowAgentSnapshot] = []
        var seenPrimaryIds: Set<String> = []
        result.reserveCapacity(max(primary.count, secondary.count))

        for agent in primary {
            let primaryId = nonBlank(agent.agentId)
            if let primaryId, !seenPrimaryIds.insert(primaryId).inserted {
                continue
            }

            var matchedSecondaryIdx: Int?
            if let primaryId, let idx = secondaryById[primaryId], !usedSecondary.contains(idx) {
                matchedSecondaryIdx = idx
            } else {
                let posKey = agentPositionalKey(agent)
                if let candidates = secondaryByPos[posKey] {
                    let available = candidates.filter { idx in
                        guard !usedSecondary.contains(idx) else { return false }
                        let secId = nonBlank(secondary[idx].agentId)
                        return primaryId == nil || secId == nil || primaryId == secId
                    }
                    if available.count == 1 {
                        matchedSecondaryIdx = available[0]
                    }
                }
            }

            if let idx = matchedSecondaryIdx {
                usedSecondary.insert(idx)
                let merged = mergeAgentPair(
                    primary: agent,
                    secondary: secondary[idx],
                    authoritativeCompletedAt: authoritativeCompletedAt
                )
                if let mergedId = nonBlank(merged.agentId) {
                    seenPrimaryIds.insert(mergedId)
                }
                result.append(merged)
            } else {
                result.append(agent)
            }
        }

        for (idx, agent) in secondary.enumerated() where !usedSecondary.contains(idx) {
            if let secId = nonBlank(agent.agentId), !seenPrimaryIds.insert(secId).inserted {
                continue
            }
            result.append(agent)
        }

        return result
    }

    private static func mergeAgentPair(
        primary: WorkflowAgentSnapshot,
        secondary: WorkflowAgentSnapshot,
        authoritativeCompletedAt: TimeInterval? = nil
    ) -> WorkflowAgentSnapshot {
        let primaryRank = agentStateRank(primary)
        let secondaryRank = agentStateRank(secondary)
        let winner = secondaryRank > primaryRank ? secondary : primary
        let loser = secondaryRank > primaryRank ? primary : secondary

        let resolvedIndex = primary.hasExplicitIndex
            ? primary.index
            : (secondary.hasExplicitIndex ? secondary.index : primary.index)
        let winnerHasState = agentStateRank(winner) > 0
        let resolvedCompletedAt: TimeInterval?
        if loser.inferredTerminalState && !winner.inferredTerminalState && winnerHasState {
            resolvedCompletedAt = winner.completedAt ?? authoritativeCompletedAt
        } else {
            resolvedCompletedAt = winner.completedAt ?? loser.completedAt
        }
        return WorkflowAgentSnapshot(
            index: resolvedIndex,
            label: nonBlank(primary.label) ?? nonBlank(secondary.label) ?? primary.label,
            phaseIndex: primary.phaseIndex ?? secondary.phaseIndex,
            phaseTitle: nonBlank(primary.phaseTitle) ?? nonBlank(secondary.phaseTitle),
            agentId: nonBlank(primary.agentId) ?? nonBlank(secondary.agentId),
            model: nonBlank(primary.model) ?? nonBlank(secondary.model),
            fallbackModel: nonBlank(primary.fallbackModel) ?? nonBlank(secondary.fallbackModel),
            state: winnerHasState ? winner.state : loser.state,
            queuedAt: minOptionalTime(primary.queuedAt, secondary.queuedAt),
            startedAt: minOptionalTime(primary.startedAt, secondary.startedAt),
            completedAt: resolvedCompletedAt,
            attempt: maxOptional(primary.attempt, secondary.attempt),
            lastToolName: nonBlank(winner.lastToolName) ?? nonBlank(loser.lastToolName),
            lastToolSummary: nonBlank(winner.lastToolSummary) ?? nonBlank(loser.lastToolSummary),
            promptPreview: nonBlank(primary.promptPreview) ?? nonBlank(secondary.promptPreview),
            resultPreview: nonBlank(winner.resultPreview) ?? nonBlank(loser.resultPreview),
            tokens: maxOptional(primary.tokens, secondary.tokens),
            toolCalls: maxOptional(primary.toolCalls, secondary.toolCalls),
            durationMs: maxOptional(primary.durationMs, secondary.durationMs),
            hasExplicitIndex: primary.hasExplicitIndex || secondary.hasExplicitIndex,
            inferredTerminalState: winnerHasState ? winner.inferredTerminalState : loser.inferredTerminalState
        )
    }

    private static func minOptionalTime(_ lhs: TimeInterval?, _ rhs: TimeInterval?) -> TimeInterval? {
        let validL = lhs.flatMap { $0.isFinite ? $0 : nil }
        let validR = rhs.flatMap { $0.isFinite ? $0 : nil }
        switch (validL, validR) {
        case let (l?, r?):
            let normL = normalizeEpochSeconds(l) ?? l
            let normR = normalizeEpochSeconds(r) ?? r
            return normL <= normR ? l : r
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }

    private static func runStatusRank(_ run: WorkflowRunSnapshot) -> Int {
        let trimmed = run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if HCWorkflowProjection.authoritativeTerminalStatuses.contains(trimmed) {
            return run.isSyntheticallySettled ? 2 : 3
        }
        switch trimmed {
        case "running", "in_progress", "in-progress", "active", "working", "queued", "pending", "started", "starting", "backgrounded":
            return 1
        default:
            return 0
        }
    }

    private static func agentStateRank(_ agent: WorkflowAgentSnapshot) -> Int {
        let trimmed = agent.state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "unknown" { return 0 }
        switch HCWorkflowAgentState.normalize(trimmed) {
        case .queued: return 1
        case .running: return 2
        case .done, .failed, .skipped: return agent.inferredTerminalState ? 3 : 4
        }
    }

    private static func phaseMergeKey(_ phase: WorkflowPhaseSnapshot) -> String {
        if let title = collapseToSingleLine(phase.title) {
            return "t:\(title.lowercased())"
        }
        return "i:\(phase.index)"
    }

    private static func agentPositionalKey(_ agent: WorkflowAgentSnapshot) -> String {
        "pos:\(agent.index):\(agent.label.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    private static func positiveOrNil(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    private static func maxOptional(_ lhs: Int?, _ rhs: Int?) -> Int? {
        switch (lhs, rhs) {
        case let (l?, r?): return max(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }
}
