import Foundation
import HappyClawKit

// MARK: - Live / Settled Snapshot Merge

extension HCWorkflowProjection {
    /// Deduplicates and merges live streaming snapshots with settled persisted snapshots while
    /// preserving stable order, retaining richer details, and preventing terminal-to-running flicker.
    public static func merge(
        live: [WorkflowRunSnapshot],
        settled: [WorkflowRunSnapshot]
    ) -> [WorkflowRunSnapshot] {
        let dedupedSettled = deduplicate(settled)
        let dedupedLive = deduplicate(live)

        var merged = dedupedSettled
        var indexByTaskId: [String: Int] = [:]
        var indexByRunId: [String: Int] = [:]

        for idx in merged.indices {
            let entry = merged[idx]
            indexByTaskId[entry.taskId] = idx
            if let runId = nonBlank(entry.runId) {
                indexByRunId[runId] = idx
            }
        }

        for liveRun in dedupedLive {
            let liveRunId = nonBlank(liveRun.runId)
            let existingIdx = indexByTaskId[liveRun.taskId] ?? liveRunId.flatMap { indexByRunId[$0] }
            if let existingIdx, merged.indices.contains(existingIdx) {
                let existing = merged[existingIdx]
                let combined = mergePair(older: existing, newer: liveRun, preferOlderOnBothTerminal: true)
                merged[existingIdx] = combined
                indexByTaskId[existing.taskId] = existingIdx
                indexByTaskId[liveRun.taskId] = existingIdx
                indexByTaskId[combined.taskId] = existingIdx
                if let combinedRunId = nonBlank(combined.runId) {
                    indexByRunId[combinedRunId] = existingIdx
                }
            } else {
                let newIdx = merged.count
                merged.append(liveRun)
                indexByTaskId[liveRun.taskId] = newIdx
                if let liveRunId {
                    indexByRunId[liveRunId] = newIdx
                }
            }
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
            return incomingRuns
        case let (existingRuns?, _) where !existingRuns.isEmpty:
            return existingRuns
        default:
            return incoming ?? existing
        }
    }

    // MARK: Private Merge Helpers

    private static func deduplicate(_ runs: [WorkflowRunSnapshot]) -> [WorkflowRunSnapshot] {
        var result: [WorkflowRunSnapshot] = []
        var indexByTaskId: [String: Int] = [:]
        var indexByRunId: [String: Int] = [:]

        for run in runs {
            let runId = nonBlank(run.runId)
            let existingIdx = indexByTaskId[run.taskId] ?? runId.flatMap { indexByRunId[$0] }
            if let existingIdx, result.indices.contains(existingIdx) {
                let existing = result[existingIdx]
                let combined = mergePair(older: existing, newer: run, preferOlderOnBothTerminal: false)
                result[existingIdx] = combined
                indexByTaskId[existing.taskId] = existingIdx
                indexByTaskId[run.taskId] = existingIdx
                indexByTaskId[combined.taskId] = existingIdx
                if let combinedRunId = nonBlank(combined.runId) {
                    indexByRunId[combinedRunId] = existingIdx
                }
            } else {
                let newIdx = result.count
                result.append(run)
                indexByTaskId[run.taskId] = newIdx
                if let runId {
                    indexByRunId[runId] = newIdx
                }
            }
        }
        return result
    }

    private static func mergePair(
        older: WorkflowRunSnapshot,
        newer: WorkflowRunSnapshot,
        preferOlderOnBothTerminal: Bool
    ) -> WorkflowRunSnapshot {
        let olderRank = runStatusRank(older.status)
        let newerRank = runStatusRank(newer.status)

        let olderWins: Bool
        if olderRank != newerRank {
            olderWins = olderRank > newerRank
        } else if olderRank == 2 {
            olderWins = preferOlderOnBothTerminal
        } else {
            olderWins = false
        }

        let primary = olderWins ? older : newer
        let secondary = olderWins ? newer : older

        return WorkflowRunSnapshot(
            taskId: nonBlank(primary.taskId) ?? secondary.taskId,
            runId: nonBlank(primary.runId) ?? nonBlank(secondary.runId),
            workflowName: nonBlank(primary.workflowName) ?? nonBlank(secondary.workflowName),
            summary: nonBlank(primary.summary) ?? nonBlank(secondary.summary) ?? "",
            status: runStatusRank(primary.status) > 0 ? primary.status : secondary.status,
            startTime: minOptionalTime(older.startTime, newer.startTime),
            completedAt: primary.completedAt ?? secondary.completedAt,
            durationMs: positiveOrNil(primary.durationMs)
                ?? positiveOrNil(secondary.durationMs)
                ?? primary.durationMs
                ?? secondary.durationMs,
            agentCount: maxOptional(older.agentCount, newer.agentCount),
            totalTokens: maxOptional(older.totalTokens, newer.totalTokens),
            totalToolCalls: maxOptional(older.totalToolCalls, newer.totalToolCalls),
            error: nonBlank(primary.error) ?? nonBlank(secondary.error),
            toolUseId: nonBlank(primary.toolUseId) ?? nonBlank(secondary.toolUseId),
            phases: mergePhases(primary: primary.phases, secondary: secondary.phases),
            agents: mergeAgents(primary: primary.agents, secondary: secondary.agents)
        )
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
        secondary: [WorkflowAgentSnapshot]
    ) -> [WorkflowAgentSnapshot] {
        if primary.isEmpty { return secondary }
        if secondary.isEmpty { return primary }

        var secondaryByKey: [String: WorkflowAgentSnapshot] = [:]
        for agent in secondary {
            secondaryByKey[agentMergeKey(agent)] = agent
        }

        var result: [WorkflowAgentSnapshot] = []
        var seenKeys: Set<String> = []
        result.reserveCapacity(max(primary.count, secondary.count))

        for agent in primary {
            let key = agentMergeKey(agent)
            guard seenKeys.insert(key).inserted else { continue }
            if let fallback = secondaryByKey[key] {
                result.append(mergeAgentPair(primary: agent, secondary: fallback))
            } else {
                result.append(agent)
            }
        }

        for agent in secondary {
            let key = agentMergeKey(agent)
            guard seenKeys.insert(key).inserted else { continue }
            result.append(agent)
        }

        return result
    }

    private static func mergeAgentPair(
        primary: WorkflowAgentSnapshot,
        secondary: WorkflowAgentSnapshot
    ) -> WorkflowAgentSnapshot {
        let primaryRank = agentStateRank(primary.state)
        let secondaryRank = agentStateRank(secondary.state)
        let winner = secondaryRank > primaryRank ? secondary : primary
        let loser = secondaryRank > primaryRank ? primary : secondary

        return WorkflowAgentSnapshot(
            index: primary.index,
            label: nonBlank(primary.label) ?? nonBlank(secondary.label) ?? primary.label,
            phaseIndex: primary.phaseIndex ?? secondary.phaseIndex,
            phaseTitle: nonBlank(primary.phaseTitle) ?? nonBlank(secondary.phaseTitle),
            agentId: nonBlank(primary.agentId) ?? nonBlank(secondary.agentId),
            model: nonBlank(primary.model) ?? nonBlank(secondary.model),
            fallbackModel: nonBlank(primary.fallbackModel) ?? nonBlank(secondary.fallbackModel),
            state: agentStateRank(winner.state) > 0 ? winner.state : loser.state,
            queuedAt: minOptionalTime(primary.queuedAt, secondary.queuedAt),
            startedAt: minOptionalTime(primary.startedAt, secondary.startedAt),
            completedAt: winner.completedAt ?? loser.completedAt,
            attempt: maxOptional(primary.attempt, secondary.attempt),
            lastToolName: nonBlank(winner.lastToolName) ?? nonBlank(loser.lastToolName),
            lastToolSummary: nonBlank(winner.lastToolSummary) ?? nonBlank(loser.lastToolSummary),
            promptPreview: nonBlank(primary.promptPreview) ?? nonBlank(secondary.promptPreview),
            resultPreview: nonBlank(winner.resultPreview) ?? nonBlank(loser.resultPreview),
            tokens: maxOptional(primary.tokens, secondary.tokens),
            toolCalls: maxOptional(primary.toolCalls, secondary.toolCalls),
            durationMs: maxOptional(primary.durationMs, secondary.durationMs)
        )
    }

    private static func minOptionalTime(_ lhs: TimeInterval?, _ rhs: TimeInterval?) -> TimeInterval? {
        let validL = lhs.flatMap { $0.isFinite ? $0 : nil }
        let validR = rhs.flatMap { $0.isFinite ? $0 : nil }
        switch (validL, validR) {
        case let (l?, r?): return min(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }

    private static func runStatusRank(_ raw: String) -> Int {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "unknown":
            return 0
        case "running", "in_progress", "in-progress", "active", "working", "queued", "pending", "started", "starting":
            return 1
        default:
            return 2
        }
    }

    private static func agentStateRank(_ raw: String) -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "unknown" { return 0 }
        switch HCWorkflowAgentState.normalize(trimmed) {
        case .queued: return 1
        case .running: return 2
        case .done, .failed, .skipped: return 3
        }
    }

    private static func phaseMergeKey(_ phase: WorkflowPhaseSnapshot) -> String {
        if let title = collapseToSingleLine(phase.title) {
            return "t:\(title.lowercased())"
        }
        return "i:\(phase.index)"
    }

    private static func agentMergeKey(_ agent: WorkflowAgentSnapshot) -> String {
        if let id = nonBlank(agent.agentId) {
            return "id:\(id)"
        }
        return "pos:\(agent.index):\(agent.label.trimmingCharacters(in: .whitespacesAndNewlines))"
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
