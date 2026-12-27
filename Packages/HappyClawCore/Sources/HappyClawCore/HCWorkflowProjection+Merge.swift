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
        var groups: [CoalesceGroup] = []
        groups.reserveCapacity(settled.count + live.count)
        for run in settled {
            coalesce(run, into: &groups, preferOlderOnBothTerminal: false)
        }
        for run in live {
            coalesce(run, into: &groups, preferOlderOnBothTerminal: true)
        }
        return groups.compactMap(resolveGroup)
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

    private struct CoalesceEntry {
        let run: WorkflowRunSnapshot
        let preferOlder: Bool
    }

    private struct CoalesceGroup {
        var entries: [CoalesceEntry]
        var aliases: Set<String>
    }

    public static func deduplicate(_ runs: [WorkflowRunSnapshot]) -> [WorkflowRunSnapshot] {
        var groups: [CoalesceGroup] = []
        groups.reserveCapacity(runs.count)
        for run in runs {
            coalesce(run, into: &groups, preferOlderOnBothTerminal: false)
        }
        return groups.compactMap(resolveGroup)
    }

    private static func identityAliases(for run: WorkflowRunSnapshot) -> Set<String> {
        var set: Set<String> = []
        if let t = nonBlank(run.taskId) { set.insert(t) }
        if let r = nonBlank(run.runId) { set.insert(r) }
        if let u = nonBlank(run.toolUseId) { set.insert(u) }
        return set
    }

    /// Order-independent equivalence-class coalescing: each group retains every normalized record and
    /// the union of all `taskId`/`runId`/`toolUseId` aliases ever seen in that class before resolving
    /// execution winners once, guaranteeing identical results across all input permutations.
    private static func coalesce(
        _ rawIncoming: WorkflowRunSnapshot,
        into groups: inout [CoalesceGroup],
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
                    isSyntheticallySettled: rawIncoming.isSyntheticallySettled,
                    isStartTimeSynthesized: rawIncoming.isStartTimeSynthesized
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
                isSyntheticallySettled: rawIncoming.isSyntheticallySettled,
                isStartTimeSynthesized: rawIncoming.isStartTimeSynthesized
            )
        } else {
            return
        }

        let incomingAliases = identityAliases(for: incoming)
        let matchedIndices = groups.indices.filter { !groups[$0].aliases.isDisjoint(with: incomingAliases) }
        let entry = CoalesceEntry(run: incoming, preferOlder: preferOlderOnBothTerminal)
        guard let keepIdx = matchedIndices.first else {
            groups.append(CoalesceGroup(entries: [entry], aliases: incomingAliases))
            return
        }

        var combinedEntries = groups[keepIdx].entries
        var combinedAliases = groups[keepIdx].aliases.union(incomingAliases)
        for extraIdx in matchedIndices.dropFirst() {
            combinedEntries.append(contentsOf: groups[extraIdx].entries)
            combinedAliases.formUnion(groups[extraIdx].aliases)
        }
        combinedEntries.append(entry)
        groups[keepIdx] = CoalesceGroup(entries: combinedEntries, aliases: combinedAliases)
        for extraIdx in matchedIndices.dropFirst().reversed() {
            groups.remove(at: extraIdx)
        }
    }

    private static func resolveGroup(_ group: CoalesceGroup) -> WorkflowRunSnapshot? {
        guard let first = group.entries.first else { return nil }
        var orderedRunIds: [String] = []
        var byRunId: [String: [CoalesceEntry]] = [:]
        var unattributed: [CoalesceEntry] = []

        for entry in group.entries {
            if let rId = nonBlank(entry.run.runId) {
                if byRunId[rId] == nil {
                    orderedRunIds.append(rId)
                }
                byRunId[rId, default: []].append(entry)
            } else {
                unattributed.append(entry)
            }
        }

        if orderedRunIds.count <= 1 {
            var acc = first.run
            for entry in group.entries.dropFirst() {
                acc = mergePair(older: acc, newer: entry.run, preferOlderOnBothTerminal: entry.preferOlder)
            }
            return acc
        }

        // Fold each distinct execution ID into one reconciled snapshot first.
        var buckets: [(runId: String, run: WorkflowRunSnapshot, preferOlder: Bool, aliases: Set<String>)] = orderedRunIds.compactMap { rId in
            guard let items = byRunId[rId], let head = items.first else { return nil }
            var merged = head.run
            var aliases = identityAliases(for: head.run)
            var allPreferOlder = head.preferOlder
            for item in items.dropFirst() {
                merged = mergePair(older: merged, newer: item.run, preferOlderOnBothTerminal: item.preferOlder)
                aliases.formUnion(identityAliases(for: item.run))
                allPreferOlder = allPreferOlder && item.preferOlder
            }
            return (runId: rId, run: merged, preferOlder: allPreferOlder, aliases: aliases)
        }

        // Reconcile unattributed linking snapshots into timestamp-less provisional executions BEFORE
        // comparing distinct executions so an authoritative linking startTime participates in ordering.
        var consumedUnattributed = Set<Int>()
        for (uIdx, uEntry) in unattributed.enumerated() {
            guard uEntry.run.authoritativeStartTime != nil else { continue }
            let linkToolId = nonBlank(uEntry.run.toolUseId)
            let linkTaskId = nonBlank(uEntry.run.taskId)
            let toolMatches = linkToolId.map { toolId in
                buckets.indices.filter { buckets[$0].aliases.contains(toolId) }
            } ?? []
            let targetIdx: Int?
            if toolMatches.count == 1, buckets[toolMatches[0]].run.authoritativeStartTime == nil {
                targetIdx = toolMatches[0]
            } else if let linkTaskId {
                let taskMatches = buckets.indices.filter {
                    buckets[$0].aliases.contains(linkTaskId) && buckets[$0].run.authoritativeStartTime == nil
                }
                targetIdx = taskMatches.count == 1 ? taskMatches[0] : nil
            } else {
                targetIdx = nil
            }
            if let idx = targetIdx {
                let b = buckets[idx]
                let reconciled = mergePair(older: b.run, newer: uEntry.run, preferOlderOnBothTerminal: uEntry.preferOlder)
                buckets[idx] = (runId: b.runId, run: reconciled, preferOlder: b.preferOlder, aliases: b.aliases.union(identityAliases(for: uEntry.run)))
                consumedUnattributed.insert(uIdx)
            }
        }

        guard var winner = buckets.first else { return first.run }
        for candidate in buckets.dropFirst() {
            let chosen = pickDistinctExecution(older: winner.run, newer: candidate.run, preferOlderOnTie: candidate.preferOlder)
            if nonBlank(chosen.runId) == candidate.runId {
                winner = candidate
            }
        }

        var result = winner.run
        for (uIdx, uEntry) in unattributed.enumerated() where !consumedUnattributed.contains(uIdx) {
            let uAliases = identityAliases(for: uEntry.run)
            if !winner.aliases.isDisjoint(with: uAliases) {
                result = mergePair(older: result, newer: uEntry.run, preferOlderOnBothTerminal: uEntry.preferOlder)
            }
        }
        return result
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
        let olderStart = normalizeEpochSeconds(older.authoritativeStartTime)
        let newerStart = normalizeEpochSeconds(newer.authoritativeStartTime)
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

        let resolvedStart: (time: TimeInterval?, synthesized: Bool) = {
            let olderRunId = nonBlank(older.runId)
            let newerRunId = nonBlank(newer.runId)
            let olderAuth = older.authoritativeStartTime
            let newerAuth = newer.authoritativeStartTime
            if olderRunId != nil && newerRunId == nil {
                if let auth = olderAuth ?? newerAuth {
                    return (auth, false)
                }
                return (older.startTime ?? newer.startTime, older.startTime != nil ? older.isStartTimeSynthesized : newer.isStartTimeSynthesized)
            }
            if olderRunId == nil && newerRunId != nil {
                if let auth = newerAuth ?? olderAuth {
                    return (auth, false)
                }
                return (newer.startTime ?? older.startTime, newer.startTime != nil ? newer.isStartTimeSynthesized : older.isStartTimeSynthesized)
            }
            if olderAuth != nil || newerAuth != nil {
                return (minOptionalTime(olderAuth, newerAuth), false)
            }
            return (minOptionalTime(older.startTime, newer.startTime), older.isStartTimeSynthesized || newer.isStartTimeSynthesized)
        }()

        return WorkflowRunSnapshot(
            taskId: resolvedTaskId,
            runId: nonBlank(primary.runId) ?? nonBlank(secondary.runId),
            workflowName: nonBlank(primary.workflowName) ?? nonBlank(secondary.workflowName),
            summary: nonBlank(primary.summary) ?? nonBlank(secondary.summary) ?? "",
            status: resolvedStatus,
            startTime: resolvedStart.time,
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
            isSyntheticallySettled: resolvedSynthetic,
            isStartTimeSynthesized: resolvedStart.synthesized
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
