import Foundation
import HappyClawKit

// MARK: - Pure Projection, Disclosure & Formatting Engine

/// Pure, platform-independent projection, streaming/settled merge, disclosure policy,
/// and compact formatting engine for Claude Code multi-agent workflows.
public enum HCWorkflowProjection {
    private static let maxSingleLineSubtitleChars = 240

    // MARK: Public Projection API

    public static func project(
        _ run: WorkflowRunSnapshot,
        metadata: HCWorkflowRunMetadata,
        now: TimeInterval? = nil
    ) -> HCWorkflowRunCardModel {
        project(run, extras: metadata.extras, agentExtrasById: metadata.agentExtras, now: now)
    }

    public static func project(
        _ run: WorkflowRunSnapshot,
        extras: HCWorkflowRunExtras = .init(),
        agentExtrasById: [String: HCWorkflowAgentExtras] = [:],
        now: TimeInterval? = nil
    ) -> HCWorkflowRunCardModel {
        let normalizedNow = normalizeEpochSeconds(now)
        let resolvedExtras = resolveRunExtras(for: run, overrides: extras)
        let outcome = resolveRunOutcome(
            rawStatus: run.status, extras: resolvedExtras,
            agents: run.agents, agentExtrasById: agentExtrasById, now: normalizedNow
        )
        let isRunning = outcome.isRunning
        let title = collapseToSingleLine(run.workflowName) ?? collapseToSingleLine(run.summary) ?? "Workflow"
        let summary = nonBlank(run.summary)
        let runId = nonBlank(run.runId)
        let toolUseId = nonBlank(resolvedExtras.toolUseId)
        let errorHeadline = firstNonBlankLine(resolvedExtras.error)

        let projectedAgents = projectAgents(
            run.agents,
            agentExtrasById: agentExtrasById,
            runRawStatus: run.status,
            runOutcome: outcome,
            now: normalizedNow
        )
        let phaseGrouping = buildPhaseBlocks(declaredPhases: run.phases, projectedAgents: projectedAgents, runOutcome: outcome)

        let doneCount = projectedAgents.reduce(into: 0) { if $1.row.state == .done { $0 += 1 } }
        let failedAgentCount = projectedAgents.reduce(into: 0) { if $1.row.state == .failed { $0 += 1 } }
        let runningAgentCount = isRunning
            ? projectedAgents.reduce(into: 0) { if $1.row.state == .running { $0 += 1 } }
            : 0

        let startedTotal = max(max(0, run.agentCount ?? 0), projectedAgents.count)
        let progressText: String?
        let progressFraction: Double
        if !projectedAgents.isEmpty, startedTotal > 0 {
            progressText = "\(doneCount)/\(startedTotal)\(isRunning ? "+" : "")"
            progressFraction = min(1.0, max(0.0, Double(doneCount) / Double(startedTotal)))
        } else if startedTotal > 0 {
            switch outcome {
            case .completed:
                progressText = "\(startedTotal)/\(startedTotal)"
                progressFraction = 1.0
            case .running:
                progressText = "0/\(startedTotal)+"
                progressFraction = 0.0
            case .failed, .stopped, .stalled:
                progressText = nil
                progressFraction = 0.0
            }
        } else {
            progressText = nil
            progressFraction = outcome == .completed ? 1.0 : 0.0
        }

        let summedTokens = run.agents.reduce(into: 0) {
            if let t = $1.tokens, t > 0 { $0 = saturatingAdd($0, t) }
        }
        let resolvedTokens = max(max(0, run.totalTokens ?? 0), summedTokens)
        let totalTokensLabel = resolvedTokens > 0 ? formatTokenCount(resolvedTokens) : nil

        let summedToolCalls = run.agents.reduce(into: 0) {
            if let c = $1.toolCalls, c > 0 { $0 = saturatingAdd($0, c) }
        }
        let totalToolCalls = max(max(0, run.totalToolCalls ?? 0), summedToolCalls)

        let durationLabel = resolveRunDurationLabel(durationMs: run.durationMs, extras: resolvedExtras, isRunning: isRunning, now: normalizedNow)
        let spokenSummary = buildSpokenSummary(
            title: title, outcome: outcome, activePhaseTitle: phaseGrouping.activePhaseTitle,
            progressText: progressText, runningAgentCount: runningAgentCount,
            failedAgentCount: failedAgentCount, durationLabel: durationLabel, errorHeadline: errorHeadline
        )

        return HCWorkflowRunCardModel(
            id: run.taskId, runId: runId, title: title, summary: summary,
            outcome: outcome, isRunning: isRunning,
            progressText: progressText, progressFraction: progressFraction,
            activePhaseTitle: phaseGrouping.activePhaseTitle,
            runningAgentCount: runningAgentCount, failedAgentCount: failedAgentCount,
            totalTokensLabel: totalTokensLabel, totalToolCalls: totalToolCalls,
            durationLabel: durationLabel, errorHeadline: errorHeadline, toolUseId: toolUseId,
            phases: phaseGrouping.blocks, disclosureKey: "workflow-\(run.taskId)",
            spokenSummary: spokenSummary
        )
    }

    // MARK: Disclosure Policy

    /// Explicit whitelist of authoritative terminal workflow status strings (excludes active states
    /// and unrecognized future strings such as `"paused"` that only fall back to `.completed` in UI).
    public static let authoritativeTerminalStatuses: Set<String> = [
        "completed", "done", "succeeded", "success", "finished",
        "failed", "error", "errored", "timeout", "timed_out",
        "stopped", "killed", "cancelled", "canceled", "aborted", "interrupted",
        "stalled",
    ]

    /// True only when `raw` names an explicitly whitelisted terminal workflow status.
    public static func hasAuthoritativeTerminalStatus(_ raw: String) -> Bool {
        authoritativeTerminalStatuses.contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Persona-aligned disclosure rule: open while running, collapsed once ended,
    /// while always respecting an explicit user toggle.
    public static func defaultExpanded(for model: HCWorkflowRunCardModel, userOverride: Bool?) -> Bool {
        userOverride ?? model.isRunning
    }

    // MARK: Compact Formatters

    /// Formats token counts compactly without locale-dependent decimal separators:
    /// `0` -> `"0"`, `999` -> `"999"`, `1_000` -> `"1.0k"`, `15_400` -> `"15.4k"`, `1_250_000` -> `"1.3M"`.
    public static func formatTokenCount(_ count: Int) -> String {
        let clamped = max(0, count)
        if clamped < 1_000 { return "\(clamped)" }
        if clamped < 1_000_000 {
            let tenths = clamped / 100 + ((clamped % 100) >= 50 ? 1 : 0)
            if tenths >= 10_000 { return "1.0M" }
            return "\(tenths / 10).\(tenths % 10)k"
        }
        let tenths = clamped / 100_000 + ((clamped % 100_000) >= 50_000 ? 1 : 0)
        return "\(tenths / 10).\(tenths % 10)M"
    }

    /// Formats elapsed milliseconds compactly without locale-dependent decimal separators:
    /// `500` -> `"500ms"`, `4_200` -> `"4.2s"`, `65_000` -> `"1m 5s"`, `3_665_000` -> `"1h 1m"`.
    public static func formatDurationMs(_ durationMs: Int) -> String {
        let clamped = max(0, durationMs)
        if clamped < 1_000 { return "\(clamped)ms" }
        if clamped < 59_950 {
            let tenths = clamped / 100 + ((clamped % 100) >= 50 ? 1 : 0)
            return "\(tenths / 10).\(tenths % 10)s"
        }
        let totalSeconds = clamped / 1_000 + ((clamped % 1_000) >= 500 ? 1 : 0)
        if totalSeconds < 3_600 {
            return "\(totalSeconds / 60)m \(totalSeconds % 60)s"
        }
        return "\(totalSeconds / 3_600)h \((totalSeconds % 3_600) / 60)m"
    }

    // MARK: Internal Shared String Helpers

    static func nonBlank(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func collapseToSingleLine(_ value: String?, limit: Int? = nil) -> String? {
        guard let value else { return nil }
        let components = value.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard !components.isEmpty else { return nil }
        let joined = components.joined(separator: " ")
        if let limit, limit > 1, joined.count > limit {
            return String(joined.prefix(limit - 1)) + "…"
        }
        return joined
    }

    // MARK: Private Projection Helpers

    private struct ProjectedAgentEntry {
        let snapshot: WorkflowAgentSnapshot
        let row: HCWorkflowAgentRow
    }

    private struct PhaseBucket {
        let id: String
        let title: String
        let detail: String?
        var rows: [HCWorkflowAgentRow]
    }

    private static func resolveRunOutcome(
        rawStatus: String,
        extras: HCWorkflowRunExtras,
        agents: [WorkflowAgentSnapshot],
        agentExtrasById: [String: HCWorkflowAgentExtras],
        now: TimeInterval?
    ) -> HCWorkflowOutcome {
        let normalized = HCWorkflowOutcome.normalize(rawStatus)
        guard normalized == .running,
              extras.completedAt == nil,
              let now, now.isFinite,
              extras.stalledThresholdSeconds.isFinite, extras.stalledThresholdSeconds > 0 else {
            return normalized
        }
        guard let lastActivity = latestActivityTimestamp(extras: extras, agents: agents, agentExtrasById: agentExtrasById) else {
            return .running
        }
        return (now - lastActivity) >= extras.stalledThresholdSeconds ? .stalled : .running
    }

    static func normalizeEpochSeconds(_ value: TimeInterval?) -> TimeInterval? {
        guard let value, value.isFinite else { return nil }
        return abs(value) >= 1e11 ? value / 1_000.0 : value
    }

    private static func resolveRunExtras(
        for run: WorkflowRunSnapshot,
        overrides: HCWorkflowRunExtras
    ) -> HCWorkflowRunExtras {
        HCWorkflowRunExtras(
            startTime: normalizeEpochSeconds(overrides.startTime) ?? normalizeEpochSeconds(run.startTime),
            completedAt: normalizeEpochSeconds(overrides.completedAt) ?? normalizeEpochSeconds(run.completedAt),
            updatedAt: normalizeEpochSeconds(overrides.updatedAt),
            error: nonBlank(overrides.error) ?? nonBlank(run.error),
            toolUseId: nonBlank(overrides.toolUseId) ?? nonBlank(run.toolUseId),
            stalledThresholdSeconds: overrides.stalledThresholdSeconds
        )
    }

    private static func resolveAgentExtras(
        for agent: WorkflowAgentSnapshot,
        in map: [String: HCWorkflowAgentExtras]
    ) -> HCWorkflowAgentExtras {
        let override = lookupAgentExtras(for: agent, in: map)
        return HCWorkflowAgentExtras(
            fallbackModel: nonBlank(override?.fallbackModel) ?? nonBlank(agent.fallbackModel),
            attempt: override?.attempt ?? agent.attempt,
            promptPreview: nonBlank(override?.promptPreview) ?? nonBlank(agent.promptPreview),
            queuedAt: normalizeEpochSeconds(override?.queuedAt) ?? normalizeEpochSeconds(agent.queuedAt),
            startedAt: normalizeEpochSeconds(override?.startedAt) ?? normalizeEpochSeconds(agent.startedAt),
            completedAt: normalizeEpochSeconds(override?.completedAt) ?? normalizeEpochSeconds(agent.completedAt)
        )
    }

    private static func latestActivityTimestamp(
        extras: HCWorkflowRunExtras,
        agents: [WorkflowAgentSnapshot],
        agentExtrasById: [String: HCWorkflowAgentExtras]
    ) -> TimeInterval? {
        var latest: TimeInterval?
        func consider(_ ts: TimeInterval?) {
            guard let ts, ts.isFinite else { return }
            if let current = latest {
                if ts > current { latest = ts }
            } else {
                latest = ts
            }
        }
        consider(extras.startTime)
        consider(extras.updatedAt)
        for agent in agents {
            let agentExtras = resolveAgentExtras(for: agent, in: agentExtrasById)
            consider(agentExtras.queuedAt)
            consider(agentExtras.startedAt)
            consider(agentExtras.completedAt)
        }
        return latest
    }

    private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }

    private static func projectAgents(
        _ agents: [WorkflowAgentSnapshot],
        agentExtrasById: [String: HCWorkflowAgentExtras],
        runRawStatus: String,
        runOutcome: HCWorkflowOutcome,
        now: TimeInterval?
    ) -> [ProjectedAgentEntry] {
        let runIsRunning = runOutcome.isRunning
        let isExplicitPersistedStalled = runRawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "stalled"
        let settleActiveForTerminalRun = hasAuthoritativeTerminalStatus(runRawStatus)
            && (runOutcome == .completed || runOutcome == .stopped || runOutcome == .failed || isExplicitPersistedStalled)
        var seenIds: Set<String> = []
        var projected: [ProjectedAgentEntry] = []
        projected.reserveCapacity(agents.count)

        for (position, agent) in agents.enumerated() {
            let extras = resolveAgentExtras(for: agent, in: agentExtrasById)
            let rawState = HCWorkflowAgentState.normalize(agent.state)
            let state: HCWorkflowAgentState
            if settleActiveForTerminalRun, rawState.isActive {
                switch runOutcome {
                case .completed: state = .done
                case .stopped: state = .skipped
                case .failed, .stalled: state = .failed
                case .running: state = rawState
                }
            } else {
                state = rawState
            }
            let fallbackNumber = (agent.index >= 0 && agent.index < Int.max) ? (agent.index + 1) : (position + 1)
            let label = collapseToSingleLine(agent.label) ?? nonBlank(agent.agentId) ?? "Agent \(fallbackNumber)"
            let baseId = nonBlank(agent.agentId) ?? "\(agent.index)-\(label)"
            let uniqueId: String
            if seenIds.insert(baseId).inserted {
                uniqueId = baseId
            } else {
                var candidate = "\(baseId)#\(position)"
                var suffix = 2
                while !seenIds.insert(candidate).inserted {
                    candidate = "\(baseId)#\(position)-\(suffix)"
                    suffix += 1
                }
                uniqueId = candidate
            }

            let lastToolName = collapseToSingleLine(agent.lastToolName)
            let lastToolSummary = collapseToSingleLine(agent.lastToolSummary, limit: maxSingleLineSubtitleChars)
            let subtitle = lastToolSummary
                ?? lastToolName
                ?? collapseToSingleLine(agent.resultPreview, limit: maxSingleLineSubtitleChars)

            let row = HCWorkflowAgentRow(
                id: uniqueId,
                index: agent.index,
                label: label,
                state: state,
                modelBadge: formatModelBadge(primary: agent.model, fallback: extras.fallbackModel),
                attempt: extras.attempt.flatMap { $0 > 0 ? $0 : nil },
                lastToolName: lastToolName,
                lastToolSummary: lastToolSummary,
                subtitle: subtitle,
                resultPreview: nonBlank(agent.resultPreview),
                promptPreview: nonBlank(extras.promptPreview),
                tokensLabel: agent.tokens.flatMap { $0 > 0 ? formatTokenCount($0) : nil },
                toolCallsCount: max(0, agent.toolCalls ?? 0),
                durationLabel: resolveAgentDurationLabel(
                    durationMs: agent.durationMs, extras: extras, state: state, runIsRunning: runIsRunning, now: now
                )
            )
            projected.append(ProjectedAgentEntry(snapshot: agent, row: row))
        }
        return projected
    }

    private static func buildPhaseBlocks(
        declaredPhases: [WorkflowPhaseSnapshot],
        projectedAgents: [ProjectedAgentEntry],
        runOutcome: HCWorkflowOutcome
    ) -> (blocks: [HCWorkflowPhaseBlock], activePhaseTitle: String?) {
        var buckets: [PhaseBucket] = []
        var exactTitleToBucket: [String: Int] = [:]
        var lowerTitleToBucket: [String: Int] = [:]
        var declaredIndexToBucket: [Int: Int] = [:]

        // 1. Seed declared phases strictly in declared order.
        for phase in declaredPhases {
            guard let title = collapseToSingleLine(phase.title) else { continue }
            let lower = title.lowercased()
            if exactTitleToBucket[title] != nil || lowerTitleToBucket[lower] != nil { continue }
            let bucketIdx = buckets.count
            buckets.append(PhaseBucket(id: "phase-\(bucketIdx)-\(title)", title: title, detail: nonBlank(phase.detail), rows: []))
            exactTitleToBucket[title] = bucketIdx
            lowerTitleToBucket[lower] = bucketIdx
            if declaredIndexToBucket[phase.index] == nil { declaredIndexToBucket[phase.index] = bucketIdx }
        }

        let declaredCount = buckets.count
        var unphasedRows: [HCWorkflowAgentRow] = []

        // 2. Route agents into declared phases, appended undeclared phases, or trailing unphased bucket.
        for entry in projectedAgents {
            if let title = collapseToSingleLine(entry.snapshot.phaseTitle) {
                let lower = title.lowercased()
                if let idx = exactTitleToBucket[title] ?? lowerTitleToBucket[lower], buckets.indices.contains(idx) {
                    buckets[idx].rows.append(entry.row)
                } else {
                    let bucketIdx = buckets.count
                    buckets.append(PhaseBucket(id: "phase-\(bucketIdx)-\(title)", title: title, detail: nil, rows: [entry.row]))
                    exactTitleToBucket[title] = bucketIdx
                    lowerTitleToBucket[lower] = bucketIdx
                }
            } else if let phaseIndex = entry.snapshot.phaseIndex {
                if let idx = declaredIndexToBucket[phaseIndex], buckets.indices.contains(idx) {
                    buckets[idx].rows.append(entry.row)
                } else if phaseIndex >= 0, phaseIndex < declaredCount, buckets.indices.contains(phaseIndex) {
                    buckets[phaseIndex].rows.append(entry.row)
                } else {
                    unphasedRows.append(entry.row)
                }
            } else {
                unphasedRows.append(entry.row)
            }
        }

        // 3. Append unphased bucket last only when unphased agents exist.
        if !unphasedRows.isEmpty {
            buckets.append(PhaseBucket(id: HCWorkflowPhaseBlock.unphasedID, title: "", detail: nil, rows: unphasedRows))
        }
        guard !buckets.isEmpty else { return ([], nil) }

        // 4. Identify active phase(s) while running.
        let isRunning = runOutcome.isRunning
        var runningIndices: [Int] = []
        var firstQueuedIndex: Int?
        var latestStartedIndex: Int?

        for (idx, bucket) in buckets.enumerated() {
            if isRunning && bucket.rows.contains(where: { $0.state == .running }) { runningIndices.append(idx) }
            if firstQueuedIndex == nil, bucket.rows.contains(where: { $0.state == .queued }) { firstQueuedIndex = idx }
            if !bucket.rows.isEmpty { latestStartedIndex = idx }
        }

        let fallbackActiveIndex: Int?
        if isRunning && runningIndices.isEmpty {
            if let queuedIdx = firstQueuedIndex {
                fallbackActiveIndex = queuedIdx
            } else if let startedIdx = latestStartedIndex,
                      buckets.indices.contains(startedIdx),
                      buckets[startedIdx].rows.allSatisfy({ $0.state.isTerminal }),
                      startedIdx + 1 < buckets.count {
                fallbackActiveIndex = startedIdx + 1
            } else {
                fallbackActiveIndex = latestStartedIndex ?? 0
            }
        } else {
            fallbackActiveIndex = nil
        }

        let leadActiveIndex: Int? = isRunning ? (runningIndices.last ?? fallbackActiveIndex) : nil

        // 5. Materialize phase blocks.
        var blocks: [HCWorkflowPhaseBlock] = []
        blocks.reserveCapacity(buckets.count)

        for (idx, bucket) in buckets.enumerated() {
            let doneCount = bucket.rows.reduce(into: 0) { if $1.state == .done { $0 += 1 } }
            let failedCount = bucket.rows.reduce(into: 0) { if $1.state == .failed { $0 += 1 } }
            let skippedCount = bucket.rows.reduce(into: 0) { if $1.state == .skipped { $0 += 1 } }
            let runningCount = isRunning ? bucket.rows.reduce(into: 0) { if $1.state == .running { $0 += 1 } } : 0
            let queuedCount = bucket.rows.reduce(into: 0) { if $1.state == .queued { $0 += 1 } }
            let totalCount = bucket.rows.count
            let isActive = isRunning && (runningCount > 0 || fallbackActiveIndex == idx)

            let phaseOutcome = resolvePhaseOutcome(
                runOutcome: runOutcome, blockIndex: idx, leadActiveIndex: leadActiveIndex,
                isActive: isActive, doneCount: doneCount, runningCount: runningCount,
                failedCount: failedCount, skippedCount: skippedCount, queuedCount: queuedCount, totalCount: totalCount
            )
            let progressFraction: Double
            if totalCount > 0 {
                progressFraction = min(1.0, max(0.0, Double(doneCount) / Double(totalCount)))
            } else {
                progressFraction = phaseOutcome == .completed ? 1.0 : 0.0
            }

            blocks.append(HCWorkflowPhaseBlock(
                id: bucket.id, index: idx, title: bucket.title, detail: bucket.detail,
                isActive: isActive, outcome: phaseOutcome,
                doneCount: doneCount, runningCount: runningCount, failedCount: failedCount,
                queuedCount: queuedCount, totalCount: totalCount,
                agents: bucket.rows, progressFraction: progressFraction
            ))
        }

        let activePhaseTitle: String? = {
            guard isRunning else { return nil }
            if let lead = leadActiveIndex, blocks.indices.contains(lead), !blocks[lead].title.isEmpty {
                return blocks[lead].title
            }
            return blocks.last(where: { $0.isActive && !$0.title.isEmpty })?.title
        }()
        return (blocks, activePhaseTitle)
    }

    private static func resolvePhaseOutcome(
        runOutcome: HCWorkflowOutcome, blockIndex: Int, leadActiveIndex: Int?, isActive: Bool,
        doneCount: Int, runningCount: Int, failedCount: Int, skippedCount: Int, queuedCount: Int, totalCount: Int
    ) -> HCWorkflowOutcome {
        if runOutcome.isRunning {
            if isActive || runningCount > 0 { return .running }
            if totalCount == 0 {
                if let leadActiveIndex, blockIndex < leadActiveIndex { return .completed }
                return .running
            }
            if queuedCount > 0 { return .running }
            if failedCount > 0 { return .failed }
            if skippedCount == totalCount { return .stopped }
            return .completed
        }
        if totalCount == 0 {
            switch runOutcome {
            case .completed: return .completed
            case .stalled: return .stalled
            case .failed, .stopped, .running: return .stopped
            }
        }
        if failedCount > 0 { return .failed }
        if doneCount == totalCount { return .completed }
        if skippedCount == totalCount { return .stopped }
        if doneCount + skippedCount == totalCount { return runOutcome == .stopped ? .stopped : .completed }
        return runOutcome
    }

    private static func buildSpokenSummary(
        title: String, outcome: HCWorkflowOutcome, activePhaseTitle: String?, progressText: String?,
        runningAgentCount: Int, failedAgentCount: Int, durationLabel: String?, errorHeadline: String?
    ) -> String {
        var parts: [String] = ["工作流 \(title)", outcome.displayLabel]
        if outcome.isRunning, let activePhaseTitle, !activePhaseTitle.isEmpty { parts.append("当前阶段 \(activePhaseTitle)") }
        if let progressText, !progressText.isEmpty { parts.append("进度 \(progressText)") }
        if outcome.isRunning, runningAgentCount > 0 { parts.append("\(runningAgentCount) 个运行中") }
        if failedAgentCount > 0 { parts.append("\(failedAgentCount) 个失败") }
        if let durationLabel, !durationLabel.isEmpty { parts.append("耗时 \(durationLabel)") }
        if outcome != .running && outcome != .completed, let errorHeadline, !errorHeadline.isEmpty {
            parts.append(errorHeadline)
        }
        return parts.joined(separator: "，")
    }

    private static func lookupAgentExtras(
        for agent: WorkflowAgentSnapshot,
        in map: [String: HCWorkflowAgentExtras]
    ) -> HCWorkflowAgentExtras? {
        guard !map.isEmpty else { return nil }
        if let agentId = nonBlank(agent.agentId), let found = map[agentId] { return found }
        return map[agent.id]
    }

    private static func formatModelBadge(primary: String?, fallback: String?) -> String? {
        let p = collapseToSingleLine(primary)
        let f = collapseToSingleLine(fallback)
        switch (p, f) {
        case let (p?, f?): return p.caseInsensitiveCompare(f) == .orderedSame ? p : "\(p) → \(f)"
        case let (p?, nil): return p
        case let (nil, f?): return "fallback: \(f)"
        case (nil, nil): return nil
        }
    }

    private static func resolveRunDurationLabel(
        durationMs: Int?, extras: HCWorkflowRunExtras, isRunning: Bool, now: TimeInterval?
    ) -> String? {
        if let ms = durationMs, ms > 0 { return formatDurationMs(ms) }
        if let start = extras.startTime, start.isFinite {
            let end = extras.completedAt ?? (isRunning ? now : (extras.updatedAt ?? now))
            if let end, let elapsedMs = elapsedMilliseconds(from: start, to: end) { return formatDurationMs(elapsedMs) }
        }
        return nil
    }

    private static func resolveAgentDurationLabel(
        durationMs: Int?, extras: HCWorkflowAgentExtras?, state: HCWorkflowAgentState, runIsRunning: Bool, now: TimeInterval?
    ) -> String? {
        if let ms = durationMs, ms > 0 { return formatDurationMs(ms) }
        if let start = extras?.startedAt, start.isFinite {
            let end: TimeInterval?
            if let completed = extras?.completedAt {
                end = completed
            } else if state == .running && runIsRunning {
                end = now
            } else {
                end = nil
            }
            if let end, let elapsedMs = elapsedMilliseconds(from: start, to: end) { return formatDurationMs(elapsedMs) }
        }
        return nil
    }

    private static func elapsedMilliseconds(from start: TimeInterval, to end: TimeInterval) -> Int? {
        guard start.isFinite, end.isFinite else { return nil }
        let deltaMs = max(0.0, (end - start) * 1_000.0)
        let upperBound = Double(Int.max / 2)
        guard deltaMs <= upperBound else { return Int.max / 2 }
        return Int(deltaMs.rounded())
    }

    private static func firstNonBlankLine(_ value: String?) -> String? {
        guard let value else { return nil }
        for line in value.components(separatedBy: .newlines) {
            if let cleaned = collapseToSingleLine(line) { return cleaned }
        }
        return nil
    }
}
