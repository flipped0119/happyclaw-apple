import Foundation
import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

// MARK: - Normalized Presentation Models

/// Normalized execution state for a single workflow subagent.
public enum WorkflowAgentState: String, Equatable, Hashable, Sendable {
    case running, completed, failed, stopped, unknown

    public var label: String {
        switch self {
        case .running: "运行中"
        case .completed: "已完成"
        case .failed: "失败"
        case .stopped: "已停止"
        case .unknown: "待定"
        }
    }

    public static func parse(_ rawState: String) -> Self {
        switch rawState.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "in_progress", "active", "working", "pending", "queued", "starting": .running
        case "completed", "done", "success", "succeeded", "ok": .completed
        case "failed", "error", "errored": .failed
        case "stopped", "cancelled", "canceled", "killed", "interrupted", "aborted": .stopped
        default: .unknown
        }
    }
}

/// Normalized execution state for a phase block.
public enum WorkflowPhaseState: String, Equatable, Hashable, Sendable {
    case running, completed, failed, stopped, pending
}

/// Default expansion and manual-override disclosure rule (Persona convention:
/// auto-expanded while running, auto-collapsed once ended, user tap always wins).
public enum WorkflowCardDisclosurePolicy {
    public static func isExpanded(isRunning: Bool, userOverride: Bool?) -> Bool {
        userOverride ?? isRunning
    }

    public static func nextOverride(isRunning: Bool, currentOverride: Bool?) -> Bool {
        !isExpanded(isRunning: isRunning, userOverride: currentOverride)
    }
}

/// Aggregated agent counts and segmented bar fractions for a workflow run.
public struct WorkflowRunTally: Equatable, Sendable {
    public let done: Int, running: Int, failed: Int, stopped: Int, total: Int
    public let doneFraction: Double, failedFraction: Double, runningFraction: Double, stoppedFraction: Double

    public var hasProgressBar: Bool {
        total > 0 || doneFraction > 0 || failedFraction > 0 || runningFraction > 0 || stoppedFraction > 0
    }

    public func countLabel(isRunning: Bool) -> String? {
        guard total > 0 else { return nil }
        return isRunning ? "\(done)/\(total)+" : "\(done)/\(total)"
    }
}

/// Compact view-ready agent entry inside a phase block or detail sheet.
public struct WorkflowAgentCardItem: Identifiable, Equatable, Sendable {
    public let id: String, index: Int, label: String
    public let model: String?, state: WorkflowAgentState
    public let lastToolName: String?, lastToolSummary: String?, resultPreview: String?
    public let tokens: Int?, toolCalls: Int?, durationMs: Int?

    public var activityText: String? {
        let toolSummary = lastToolSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolName = lastToolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let toolSummary, !toolSummary.isEmpty {
            if let toolName, !toolName.isEmpty, !toolSummary.localizedCaseInsensitiveContains(toolName) {
                return "\(toolName) · \(toolSummary)"
            }
            return toolSummary
        }
        if let toolName, !toolName.isEmpty { return toolName }
        if let preview = resultPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return preview.replacingOccurrences(of: "\n", with: " ")
        }
        return nil
    }
}

/// Grouped phase block ordered by declared `phases`, followed by undeclared phases.
public struct WorkflowPhaseGroup: Identifiable, Equatable, Sendable {
    public static let compactAgentLimit = 4

    public let id: String, index: Int?, title: String, detail: String?
    public let state: WorkflowPhaseState, isCurrent: Bool
    public let agents: [WorkflowAgentCardItem], visibleAgents: [WorkflowAgentCardItem]
    public let hiddenAgentCount: Int
    public let doneCount: Int, runningCount: Int, failedCount: Int, stoppedCount: Int

    public var countLabel: String? {
        guard !agents.isEmpty else { return nil }
        return runningCount > 0 ? "\(doneCount)/\(agents.count)+" : "\(doneCount)/\(agents.count)"
    }
}

/// Pure value presentation snapshot for `WorkflowRunCardView` and `WorkflowRunDetailSheet`.
public struct WorkflowRunCardModel: Equatable, Sendable {
    public let id: String, runId: String?, title: String, summary: String?, subline: String?
    public let outcome: WorkflowRunOutcome
    public let durationMs: Int?, totalTokens: Int?, totalToolCalls: Int?
    public let tally: WorkflowRunTally
    public let phases: [WorkflowPhaseGroup]
    public let allAgents: [WorkflowAgentCardItem]

    public var countLabel: String? { tally.countLabel(isRunning: outcome.isRunning) }

    public static func make(from run: WorkflowRunSnapshot) -> Self {
        WorkflowSnapshotAdapter.adapt(run)
    }
}

// MARK: - Stage 1 Snapshot Adapter

// Stage 2: swap adapter to HCWorkflowProjection
fileprivate enum WorkflowSnapshotAdapter {
    static func adapt(_ run: WorkflowRunSnapshot) -> WorkflowRunCardModel {
        let trimmedName = run.workflowName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedSummary = run.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = !trimmedName.isEmpty ? trimmedName : (!trimmedSummary.isEmpty ? trimmedSummary : "Workflow")
        let summaryText = trimmedSummary.isEmpty ? nil : trimmedSummary

        let agentItems: [WorkflowAgentCardItem] = run.agents.enumerated().map { offset, agent in
            let trimmedLabel = agent.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = trimmedLabel.isEmpty ? "Agent #\(agent.index + 1)" : trimmedLabel
            let trimmedId = agent.agentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let stableID = trimmedId.isEmpty ? "agent-\(offset)-\(agent.index)-\(label)" : "\(trimmedId)-\(offset)"
            return WorkflowAgentCardItem(
                id: stableID, index: agent.index, label: label,
                model: agent.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                state: WorkflowAgentState.parse(agent.state),
                lastToolName: agent.lastToolName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                lastToolSummary: agent.lastToolSummary?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                resultPreview: agent.resultPreview?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                tokens: agent.tokens, toolCalls: agent.toolCalls, durationMs: agent.durationMs
            )
        }

        let parsedOutcome = WorkflowRunOutcome.parse(run.status)
        let outcome: WorkflowRunOutcome = {
            if parsedOutcome != .unknown { return parsedOutcome }
            if agentItems.contains(where: { $0.state == .running }) { return .running }
            if agentItems.contains(where: { $0.state == .failed }) { return .failed }
            if !agentItems.isEmpty && agentItems.allSatisfy({ $0.state == .completed }) { return .completed }
            return .unknown
        }()

        let phases = buildPhaseGroups(run: run, agentItems: agentItems, outcome: outcome)
        let tally = buildTally(run: run, agentItems: agentItems, phases: phases, outcome: outcome)
        let subline = buildSubline(title: title, summary: summaryText, outcome: outcome, phases: phases, tally: tally)

        let tokenSum = agentItems.compactMap(\.tokens).reduce(0, +)
        let toolSum = agentItems.compactMap(\.toolCalls).reduce(0, +)
        let derivedTokens = (run.totalTokens ?? 0) > 0 ? run.totalTokens : (tokenSum > 0 ? tokenSum : nil)
        let derivedToolCalls = (run.totalToolCalls ?? 0) > 0 ? run.totalToolCalls : (toolSum > 0 ? toolSum : nil)

        return WorkflowRunCardModel(
            id: run.id,
            runId: run.runId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            title: title, summary: summaryText, subline: subline, outcome: outcome,
            durationMs: run.durationMs, totalTokens: derivedTokens, totalToolCalls: derivedToolCalls,
            tally: tally, phases: phases, allAgents: agentItems
        )
    }

    private static func buildPhaseGroups(
        run: WorkflowRunSnapshot, agentItems: [WorkflowAgentCardItem], outcome: WorkflowRunOutcome
    ) -> [WorkflowPhaseGroup] {
        let sortedDeclared = run.phases.enumerated().sorted {
            $0.element.index != $1.element.index ? $0.element.index < $1.element.index : $0.offset < $1.offset
        }
        var declaredBuckets = Array(repeating: [WorkflowAgentCardItem](), count: sortedDeclared.count)
        var extraTitles: [String] = []
        var extraIndices: [String: Int] = [:]
        var extraBuckets: [String: [WorkflowAgentCardItem]] = [:]

        for (agentOffset, rawAgent) in run.agents.enumerated() {
            let item = agentItems[agentOffset]
            var matchedSlot: Int?
            if let phaseIdx = rawAgent.phaseIndex {
                matchedSlot = sortedDeclared.firstIndex { $0.element.index == phaseIdx }
            }
            if matchedSlot == nil, let rawTitle = rawAgent.phaseTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
                matchedSlot = sortedDeclared.firstIndex { $0.element.title.trimmingCharacters(in: .whitespacesAndNewlines) == rawTitle }
            }
            if let slot = matchedSlot {
                declaredBuckets[slot].append(item)
            } else {
                let rawTitle = rawAgent.phaseTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let extraTitle = !rawTitle.isEmpty
                    ? rawTitle
                    : (rawAgent.phaseIndex.map { "阶段 \($0 + 1)" } ?? (sortedDeclared.isEmpty ? "子代理" : "其他阶段"))
                if extraBuckets[extraTitle] == nil {
                    extraTitles.append(extraTitle)
                    if let phaseIdx = rawAgent.phaseIndex {
                        extraIndices[extraTitle] = phaseIdx
                    }
                }
                extraBuckets[extraTitle, default: []].append(item)
            }
        }

        struct RawGroup { let id: String; let index: Int?; let title: String; let detail: String?; let agents: [WorkflowAgentCardItem] }
        var rawGroups: [RawGroup] = sortedDeclared.enumerated().map { slot, entry in
            let phase = entry.element
            let cleanTitle = phase.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return RawGroup(
                id: "declared-\(slot)-\(phase.index)", index: phase.index,
                title: cleanTitle.isEmpty ? "阶段 \(slot + 1)" : cleanTitle,
                detail: phase.detail?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                agents: declaredBuckets[slot]
            )
        }
        for (offset, extraTitle) in extraTitles.enumerated() {
            rawGroups.append(RawGroup(
                id: "extra-\(offset)-\(extraTitle)", index: extraIndices[extraTitle],
                title: extraTitle, detail: nil, agents: extraBuckets[extraTitle] ?? []
            ))
        }

        let activeGroupIndex: Int? = outcome.isRunning
            ? (rawGroups.firstIndex { $0.agents.contains { $0.state == .running } }
                ?? rawGroups.firstIndex { $0.agents.isEmpty || $0.agents.contains { $0.state != .completed } })
            : nil

        return rawGroups.enumerated().map { offset, group in
            let done = group.agents.filter { $0.state == .completed }.count
            let running = group.agents.filter { $0.state == .running }.count
            let failed = group.agents.filter { $0.state == .failed }.count
            let stopped = group.agents.filter { $0.state == .stopped }.count
            let state: WorkflowPhaseState = {
                if running > 0 { return .running }
                if failed > 0 { return .failed }
                if stopped > 0 && done + stopped == group.agents.count { return .stopped }
                if !group.agents.isEmpty && done == group.agents.count { return .completed }
                if group.agents.isEmpty && outcome == .completed { return .completed }
                if group.agents.isEmpty && outcome == .stopped { return .stopped }
                return .pending
            }()
            let visible = selectCompactAgents(group.agents, limit: WorkflowPhaseGroup.compactAgentLimit)
            return WorkflowPhaseGroup(
                id: group.id, index: group.index, title: group.title, detail: group.detail,
                state: state, isCurrent: activeGroupIndex == offset,
                agents: group.agents, visibleAgents: visible,
                hiddenAgentCount: max(0, group.agents.count - visible.count),
                doneCount: done, runningCount: running, failedCount: failed, stoppedCount: stopped
            )
        }
    }

    private static func selectCompactAgents(_ agents: [WorkflowAgentCardItem], limit: Int) -> [WorkflowAgentCardItem] {
        guard agents.count > limit else { return agents }
        var picked: [Int] = [], used: Set<Int> = []
        func take(where match: (WorkflowAgentCardItem) -> Bool, reversed: Bool = false) {
            for idx in (reversed ? Array(agents.indices.reversed()) : Array(agents.indices)) {
                if picked.count >= limit { break }
                if !used.contains(idx), match(agents[idx]) { used.insert(idx); picked.append(idx) }
            }
        }
        take(where: { $0.state == .running })
        take(where: { $0.state == .failed })
        take(where: { $0.state != .running && $0.state != .failed }, reversed: true)
        return picked.sorted().map { agents[$0] }
    }

    private static func buildTally(
        run: WorkflowRunSnapshot, agentItems: [WorkflowAgentCardItem],
        phases: [WorkflowPhaseGroup], outcome: WorkflowRunOutcome
    ) -> WorkflowRunTally {
        let explicitTotal = max(0, run.agentCount ?? 0)
        if !agentItems.isEmpty {
            let done = agentItems.filter { $0.state == .completed }.count
            let running = agentItems.filter { $0.state == .running }.count
            let failed = agentItems.filter { $0.state == .failed }.count
            let stopped = agentItems.filter { $0.state == .stopped }.count
            let total = max(agentItems.count, explicitTotal)
            let denom = Double(max(1, total))
            return WorkflowRunTally(
                done: done, running: running, failed: failed, stopped: stopped, total: total,
                doneFraction: clamp(Double(done) / denom), failedFraction: clamp(Double(failed) / denom),
                runningFraction: clamp(Double(running) / denom), stoppedFraction: clamp(Double(stopped) / denom)
            )
        }
        if explicitTotal > 0 {
            return WorkflowRunTally(
                done: outcome == .completed ? explicitTotal : 0,
                running: outcome.isRunning ? explicitTotal : 0,
                failed: outcome == .failed ? explicitTotal : 0,
                stopped: outcome == .stopped ? explicitTotal : 0,
                total: explicitTotal,
                doneFraction: outcome == .completed ? 1 : 0, failedFraction: outcome == .failed ? 1 : 0,
                runningFraction: outcome.isRunning ? 1 : 0, stoppedFraction: outcome == .stopped ? 1 : 0
            )
        }
        if !phases.isEmpty {
            let denom = Double(phases.count)
            let doneP = phases.filter { $0.state == .completed }.count
            let failedP = phases.filter { $0.state == .failed }.count
            let runningP = phases.filter { $0.state == .running || $0.isCurrent }.count
            return WorkflowRunTally(
                done: 0, running: 0, failed: 0, stopped: 0, total: 0,
                doneFraction: outcome == .completed ? 1.0 : clamp(Double(doneP) / denom),
                failedFraction: clamp(Double(failedP) / denom),
                runningFraction: clamp(Double(runningP) / denom), stoppedFraction: 0
            )
        }
        return WorkflowRunTally(
            done: 0, running: 0, failed: 0, stopped: 0, total: 0,
            doneFraction: outcome == .completed ? 1 : 0, failedFraction: outcome == .failed ? 1 : 0,
            runningFraction: outcome.isRunning ? 0.25 : 0, stoppedFraction: outcome == .stopped ? 1 : 0
        )
    }

    private static func buildSubline(
        title: String, summary: String?, outcome: WorkflowRunOutcome,
        phases: [WorkflowPhaseGroup], tally: WorkflowRunTally
    ) -> String? {
        if outcome.isRunning {
            if let current = phases.first(where: \.isCurrent) {
                if let active = current.agents.first(where: { $0.state == .running }) {
                    return "当前 \(current.title)：\(active.label)"
                }
                return "当前阶段：\(current.title)"
            }
            if let active = phases.flatMap(\.agents).first(where: { $0.state == .running }) {
                return "正在执行：\(active.label)"
            }
        }
        if let summary, !summary.isEmpty, summary != title { return summary }
        if tally.failed > 0 { return "\(tally.failed) 个子代理执行失败" }
        return nil
    }

    private static func clamp(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - WorkflowRunCardView (120Hz Equatable Leaf)

/// High-density Persona/Alma-inspired native card for a single multi-agent workflow run.
///
/// Implements `Equatable` over pure value inputs (`run` + `expandedOverride`) so streaming
/// `text_delta` updates in `StreamingTurnRow` skip re-evaluating unchanged workflow cards.
public struct WorkflowRunCardView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowPin) private var rowPin

    public let run: WorkflowRunSnapshot
    public let expandedOverride: Bool?
    private let onToggleExpanded: ((Bool) -> Void)?
    private let onOpenDetail: ((WorkflowRunSnapshot) -> Void)?
    @State private var localExpandedOverride: Bool?

    public init(
        run: WorkflowRunSnapshot,
        expandedOverride: Bool? = nil,
        onToggleExpanded: ((Bool) -> Void)? = nil,
        onOpenDetail: ((WorkflowRunSnapshot) -> Void)? = nil
    ) {
        self.run = run
        self.expandedOverride = expandedOverride
        self.onToggleExpanded = onToggleExpanded
        self.onOpenDetail = onOpenDetail
    }

    public init(
        run: WorkflowRunSnapshot,
        expandedOverride: Binding<Bool?>,
        onOpenDetail: ((WorkflowRunSnapshot) -> Void)? = nil
    ) {
        self.run = run
        self.expandedOverride = expandedOverride.wrappedValue
        self.onToggleExpanded = { expandedOverride.wrappedValue = $0 }
        self.onOpenDetail = onOpenDetail
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.run == rhs.run && lhs.expandedOverride == rhs.expandedOverride
    }

    private var effectiveOverride: Bool? {
        onToggleExpanded != nil ? expandedOverride : localExpandedOverride
    }

    public var body: some View {
        let model = WorkflowRunCardModel.make(from: run)
        let isExpanded = WorkflowCardDisclosurePolicy.isExpanded(
            isRunning: model.outcome.isRunning, userOverride: effectiveOverride
        )

        VStack(alignment: .leading, spacing: 0) {
            headerButton(model: model, isExpanded: isExpanded)
            if isExpanded {
                expandedContent(model: model)
                    .transition(.opacity)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: HappyClawRadius.lg.value, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: HappyClawRadius.lg.value, style: .continuous)
                        .strokeBorder(
                            model.outcome.isRunning
                                ? palette.accent.opacity(palette.isDark ? 0.45 : 0.35)
                                : palette.border.opacity(0.75),
                            lineWidth: model.outcome.isRunning ? 1.0 : 0.7
                        )
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: HappyClawRadius.lg.value, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workflow.card.\(model.id)")
    }

    private func headerButton(model: WorkflowRunCardModel, isExpanded: Bool) -> some View {
        Button {
            HCHaptics.selection()
            rowPin?.hold()
            let next = WorkflowCardDisclosurePolicy.nextOverride(
                isRunning: model.outcome.isRunning, currentOverride: effectiveOverride
            )
            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                if let onToggleExpanded { onToggleExpanded(next) } else { localExpandedOverride = next }
            }
        } label: {
            VStack(alignment: .leading, spacing: HappyClawSpacing.xs.value) {
                HStack(spacing: HappyClawSpacing.sm.value) {
                    statusGlyph(for: model.outcome)
                    Text(model.title)
                        .hcFont(.section, weight: .semibold)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let countLabel = model.countLabel {
                        Text(countLabel)
                            .hcFont(.micro, weight: .semibold)
                            .monospacedDigit()
                            .hcNumericTransition()
                            .foregroundStyle(tint(for: model.outcome))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(tint(for: model.outcome).opacity(palette.isDark ? 0.20 : 0.12)))
                            .fixedSize()
                    } else {
                        Text(model.outcome.label)
                            .hcFont(.micro, weight: .semibold)
                            .foregroundStyle(tint(for: model.outcome))
                            .fixedSize()
                    }
                    if let durationText = WorkflowFormatters.duration(ms: model.durationMs) {
                        Text(durationText)
                            .hcFont(.caption)
                            .monospacedDigit()
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.right")
                        .hcFont(.micro, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                if let subline = model.subline {
                    Text(subline)
                        .hcFont(.caption)
                        .foregroundStyle(model.outcome == .failed ? palette.danger : palette.textSecondary)
                        .lineLimit(isExpanded ? 2 : 1)
                        .truncationMode(.tail)
                        .padding(.leading, 22)
                }
            }
            .padding(.horizontal, HappyClawSpacing.md.value)
            .padding(.vertical, 10)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(model.title)，\(model.outcome.label)")
        .accessibilityHint(isExpanded ? "收起工作流详情" : "展开工作流阶段与代理进度")
    }

    @ViewBuilder
    private func expandedContent(model: WorkflowRunCardModel) -> some View {
        VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
            Divider().overlay(palette.border.opacity(0.5))
            if model.tally.hasProgressBar {
                WorkflowProgressBarView(
                    tally: model.tally, outcome: model.outcome,
                    totalTokens: model.totalTokens, totalToolCalls: model.totalToolCalls
                )
                .equatable()
            }
            if model.phases.count > 1 {
                WorkflowPhaseTrackView(phases: model.phases).equatable()
            }
            if !model.phases.isEmpty {
                VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
                    ForEach(model.phases) { group in
                        WorkflowPhaseSectionView(
                            group: group,
                            onOpenDetail: onOpenDetail.map { handler in { handler(run) } }
                        )
                        .equatable()
                    }
                }
            }
            if let onOpenDetail {
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        HCHaptics.selection()
                        onOpenDetail(run)
                    } label: {
                        HStack(spacing: 4) {
                            Text(model.allAgents.isEmpty ? "查看运行详情" : "查看全部 \(model.allAgents.count) 个代理与详情")
                                .hcFont(.caption, weight: .medium)
                            Image(systemName: "arrow.up.right.square")
                                .hcFont(.micro, weight: .semibold)
                        }
                        .foregroundStyle(palette.accent)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, HappyClawSpacing.md.value)
        .padding(.bottom, HappyClawSpacing.md.value)
    }

    @ViewBuilder
    private func statusGlyph(for outcome: WorkflowRunOutcome) -> some View {
        if outcome.isRunning {
            HCLivePulseDot(color: palette.accent, size: 7).frame(width: 16, height: 16)
        } else {
            Image(systemName: outcome.symbolName)
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(tint(for: outcome))
                .frame(width: 16, height: 16)
        }
    }

    private func tint(for outcome: WorkflowRunOutcome) -> Color {
        switch outcome {
        case .running: palette.accent
        case .completed: palette.success
        case .failed: palette.danger
        case .stopped: palette.textSecondary
        case .stalled: palette.warning
        case .unknown: palette.textMuted
        }
    }
}

// MARK: - Compact Phase Track, Phase Section & Compact Agent Row

private struct WorkflowPhaseTrackView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    let phases: [WorkflowPhaseGroup]

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.phases == rhs.phases }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(phases) { phase in
                    HStack(spacing: 4) {
                        phaseIcon(for: phase)
                        Text(phase.title)
                            .hcFont(.micro, weight: phase.isCurrent ? .semibold : .medium)
                            .foregroundStyle(phase.isCurrent ? palette.textPrimary : palette.textSecondary)
                            .lineLimit(1)
                        if let count = phase.countLabel {
                            Text(count).hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(phase.isCurrent ? palette.accentSoft : palette.canvas.opacity(0.6))
                            .overlay(Capsule().strokeBorder(phaseBorderColor(for: phase), lineWidth: phase.isCurrent ? 0.9 : 0.6))
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func phaseIcon(for phase: WorkflowPhaseGroup) -> some View {
        switch phase.state {
        case .completed: Image(systemName: "checkmark.circle.fill").hcScaledFont(size: 10, weight: .semibold).foregroundStyle(palette.success)
        case .failed: Image(systemName: "xmark.circle.fill").hcScaledFont(size: 10, weight: .semibold).foregroundStyle(palette.danger)
        case .running: Image(systemName: "sparkle").hcScaledFont(size: 10, weight: .semibold).foregroundStyle(palette.accent).hcSymbolPulse(isActive: true)
        case .stopped: Image(systemName: "stop.circle.fill").hcScaledFont(size: 10, weight: .semibold).foregroundStyle(palette.textMuted)
        case .pending: Image(systemName: "circle.dotted").hcScaledFont(size: 10, weight: .medium).foregroundStyle(palette.textMuted)
        }
    }

    private func phaseBorderColor(for phase: WorkflowPhaseGroup) -> Color {
        if phase.isCurrent { return palette.accent.opacity(0.5) }
        switch phase.state {
        case .failed: return palette.danger.opacity(0.4)
        case .completed: return palette.success.opacity(0.3)
        default: return palette.border.opacity(0.5)
        }
    }
}

private struct WorkflowPhaseSectionView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    let group: WorkflowPhaseGroup
    let onOpenDetail: (() -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.group == rhs.group }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                phaseMark
                Text(group.title)
                    .hcFont(.caption, weight: group.isCurrent ? .semibold : .medium)
                    .foregroundStyle(group.isCurrent ? palette.accent : (group.state == .pending ? palette.textMuted : palette.textPrimary))
                    .lineLimit(1)
                if group.failedCount > 0 {
                    Text("\(group.failedCount) 失败").hcFont(.micro, weight: .medium).foregroundStyle(palette.danger).fixedSize()
                }
                Spacer(minLength: 4)
                if let countLabel = group.countLabel {
                    Text(countLabel).hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted).fixedSize()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: HappyClawRadius.sm.value, style: .continuous)
                    .fill(group.isCurrent ? palette.accentSoft : palette.canvas.opacity(0.45))
            )

            if let detail = group.detail {
                Text(detail).hcFont(.micro).foregroundStyle(palette.textMuted).lineLimit(1).padding(.leading, 22)
            }

            if !group.visibleAgents.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(group.visibleAgents) { agent in
                        WorkflowCompactAgentRow(agent: agent, onTap: onOpenDetail).equatable()
                    }
                    if group.hiddenAgentCount > 0, let onOpenDetail {
                        Button {
                            HCHaptics.selection()
                            onOpenDetail()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "ellipsis.circle").hcFont(.micro)
                                Text("查看全部 \(group.agents.count) 个代理").hcFont(.micro, weight: .medium)
                            }
                            .foregroundStyle(palette.accent)
                            .padding(.leading, 22)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var phaseMark: some View {
        switch group.state {
        case .completed:
            Image(systemName: "checkmark.circle.fill").hcScaledFont(size: 11, weight: .semibold).foregroundStyle(palette.success).frame(width: 14, height: 14)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").hcScaledFont(size: 11, weight: .semibold).foregroundStyle(palette.danger).frame(width: 14, height: 14)
        case .running:
            HCLivePulseDot(color: palette.accent, size: 6).frame(width: 14, height: 14)
        case .stopped:
            Image(systemName: "stop.fill").hcScaledFont(size: 9, weight: .semibold).foregroundStyle(palette.textMuted).frame(width: 14, height: 14)
        case .pending:
            Circle().strokeBorder(palette.border, lineWidth: 1.2).frame(width: 9, height: 9).frame(width: 14, height: 14)
        }
    }
}

private struct WorkflowCompactAgentRow: View, Equatable {
    @Environment(\.hcPalette) private var palette
    let agent: WorkflowAgentCardItem
    let onTap: (() -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.agent == rhs.agent }

    var body: some View {
        let rowContent = HStack(spacing: 6) {
            Circle().fill(dotColor).frame(width: 6, height: 6).frame(width: 14, height: 14)
            Text(agent.label)
                .hcFont(.caption, weight: agent.state == .running ? .medium : .regular)
                .foregroundStyle(agent.state == .running ? palette.textPrimary : palette.textSecondary)
                .lineLimit(1)
                .layoutPriority(1)
            if let activity = agent.activityText {
                Text(activity)
                    .hcFont(.micro)
                    .foregroundStyle(agent.state == .failed ? palette.danger : palette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if let meta = trailingMeta {
                Text(meta).hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted).lineLimit(1).fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .contentShape(Rectangle())

        if let onTap {
            Button {
                HCHaptics.selection()
                onTap()
            } label: { rowContent }
            .buttonStyle(.plain)
        } else {
            rowContent
        }
    }

    private var dotColor: Color {
        switch agent.state {
        case .running: palette.accent
        case .completed: palette.success
        case .failed: palette.danger
        case .stopped, .unknown: palette.textMuted
        }
    }

    private var trailingMeta: String? {
        if let duration = WorkflowFormatters.duration(ms: agent.durationMs) { return duration }
        if let tools = agent.toolCalls, tools > 0 { return "\(tools) 工具" }
        return nil
    }
}
