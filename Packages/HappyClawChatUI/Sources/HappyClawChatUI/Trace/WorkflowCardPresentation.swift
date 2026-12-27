import Foundation
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

// MARK: - SwiftUI Visual Mappings for Core Workflow Projections

public extension HCWorkflowOutcome {
    var symbolName: String {
        switch self {
        case .running: "sparkles.rectangle.stack"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .stopped: "stop.circle.fill"
        case .stalled: "clock.badge.exclamationmark.fill"
        }
    }

    var statusTone: HCStatusTone {
        switch self {
        case .running: .accent
        case .completed: .success
        case .failed: .danger
        case .stopped: .neutral
        case .stalled: .warning
        }
    }

    func tint(in palette: HappyClawPalette) -> Color {
        switch self {
        case .running: palette.accent
        case .completed: palette.success
        case .failed: palette.danger
        case .stopped: palette.textSecondary
        case .stalled: palette.warning
        }
    }
}

public extension HCWorkflowAgentState {
    var displayLabel: String {
        switch self {
        case .queued: "排队中"
        case .running: "运行中"
        case .done: "已完成"
        case .failed: "失败"
        case .skipped: "已停止"
        }
    }

    func tint(in palette: HappyClawPalette) -> Color {
        switch self {
        case .running: palette.accent
        case .done: palette.success
        case .failed: palette.danger
        case .queued, .skipped: palette.textMuted
        }
    }
}

// MARK: - Disclosure Policy & Quick Filters

/// Persona-aligned workflow card disclosure wrapper backed by `HCWorkflowProjection.defaultExpanded`.
public enum WorkflowCardDisclosurePolicy {
    public static func isExpanded(for model: HCWorkflowRunCardModel, userOverride: Bool?) -> Bool {
        HCWorkflowProjection.defaultExpanded(for: model, userOverride: userOverride)
    }

    public static func isExpanded(isRunning: Bool, userOverride: Bool?) -> Bool {
        userOverride ?? isRunning
    }

    public static func nextOverride(isRunning: Bool, currentOverride: Bool?) -> Bool {
        !isExpanded(isRunning: isRunning, userOverride: currentOverride)
    }
}

/// Quick filter options for `WorkflowRunDetailSheet`.
public enum WorkflowAgentFilter: String, CaseIterable, Identifiable, Equatable, Sendable {
    case all, running, failed, completed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "全部"
        case .running: "运行中"
        case .failed: "失败"
        case .completed: "已完成"
        }
    }

    public func matches(_ state: HCWorkflowAgentState) -> Bool {
        switch self {
        case .all: true
        case .running: state == .running
        case .failed: state == .failed
        case .completed: state == .done
        }
    }
}

// MARK: - Segmented Progress Tally & UI Presentation Wrapper

/// Aggregated agent counts and segmented bar fractions derived from `HCWorkflowRunCardModel`.
public struct WorkflowRunTally: Equatable, Sendable {
    public let done: Int
    public let running: Int
    public let queued: Int
    public let failed: Int
    public let stopped: Int
    public let total: Int
    public let doneFraction: Double
    public let failedFraction: Double
    public let runningFraction: Double
    public let stoppedFraction: Double

    public var hasProgressBar: Bool {
        total > 0 || doneFraction > 0 || failedFraction > 0 || runningFraction > 0 || stoppedFraction > 0
    }

    public static func make(from model: HCWorkflowRunCardModel, explicitAgentCount: Int? = nil) -> Self {
        let allAgents = model.phases.flatMap(\.agents)
        let explicitTotal = max(0, explicitAgentCount ?? 0)
        if !allAgents.isEmpty {
            let done = model.phases.reduce(0) { $0 + $1.doneCount }
            let running = model.runningAgentCount
            let queued = model.phases.reduce(0) { $0 + $1.queuedCount }
            let failed = model.failedAgentCount
            let stopped = model.phases.reduce(0) { $0 + $1.skippedCount }
            let total = max(allAgents.count, explicitTotal)
            let denom = Double(max(1, total))
            return WorkflowRunTally(
                done: done, running: running, queued: queued, failed: failed, stopped: stopped, total: total,
                doneFraction: clamp(Double(done) / denom),
                failedFraction: clamp(Double(failed) / denom),
                runningFraction: clamp(Double(running) / denom),
                stoppedFraction: clamp(Double(stopped) / denom)
            )
        }
        if explicitTotal > 0 {
            return WorkflowRunTally(
                done: model.outcome == .completed ? explicitTotal : 0,
                running: model.isRunning ? explicitTotal : 0,
                queued: 0,
                failed: 0,
                stopped: 0,
                total: explicitTotal,
                doneFraction: model.outcome == .completed ? 1 : 0,
                failedFraction: model.outcome == .failed ? 1 : 0,
                runningFraction: model.isRunning ? 1 : 0,
                stoppedFraction: model.outcome == .stopped ? 1 : 0
            )
        }
        if !model.phases.isEmpty {
            let denom = Double(model.phases.count)
            let doneP = model.phases.filter { $0.outcome == .completed }.count
            let failedP = model.phases.filter { $0.outcome == .failed }.count
            let runningP = model.phases.filter { $0.outcome == .running || $0.isActive }.count
            return WorkflowRunTally(
                done: 0, running: 0, queued: 0, failed: 0, stopped: 0, total: 0,
                doneFraction: model.outcome == .completed ? 1.0 : clamp(Double(doneP) / denom),
                failedFraction: clamp(Double(failedP) / denom),
                runningFraction: clamp(Double(runningP) / denom),
                stoppedFraction: 0
            )
        }
        return WorkflowRunTally(
            done: 0, running: 0, queued: 0, failed: 0, stopped: 0, total: 0,
            doneFraction: model.outcome == .completed ? 1 : 0,
            failedFraction: model.outcome == .failed ? 1 : 0,
            runningFraction: model.isRunning ? 0.25 : 0,
            stoppedFraction: model.outcome == .stopped ? 1 : 0
        )
    }

    private static func clamp(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
}

/// Compact UI presentation built strictly from `HappyClawCore.HCWorkflowProjection`.
public struct WorkflowRunPresentation: Equatable, Sendable {
    public static let compactAgentLimit = 4

    public let model: HCWorkflowRunCardModel
    public let tally: WorkflowRunTally
    public let allAgents: [HCWorkflowAgentRow]
    public let subline: String?

    public var hasNamedPhases: Bool {
        model.phases.contains { !$0.isUnphased }
    }

    public static func make(
        from run: WorkflowRunSnapshot,
        updatedAt: TimeInterval? = nil,
        now: TimeInterval? = nil
    ) -> Self {
        let model = HCWorkflowProjection.project(
            run,
            extras: HCWorkflowRunExtras(updatedAt: updatedAt),
            now: now
        )
        let tally = WorkflowRunTally.make(from: model, explicitAgentCount: run.agentCount)
        let allAgents = model.phases.flatMap(\.agents)
        let subline = buildSubline(model: model, allAgents: allAgents)
        return WorkflowRunPresentation(model: model, tally: tally, allAgents: allAgents, subline: subline)
    }

    public func displayTitle(for phase: HCWorkflowPhaseBlock) -> String {
        if !phase.isUnphased { return phase.title }
        return hasNamedPhases ? "其他阶段" : "子代理"
    }

    public func phaseCountLabel(for phase: HCWorkflowPhaseBlock) -> String? {
        guard phase.totalCount > 0 else { return nil }
        return phase.runningCount > 0 ? "\(phase.doneCount)/\(phase.totalCount)+" : "\(phase.doneCount)/\(phase.totalCount)"
    }

    public func compactAgents(for phase: HCWorkflowPhaseBlock, limit: Int = compactAgentLimit) -> (visible: [HCWorkflowAgentRow], hiddenCount: Int) {
        let visible = Self.selectCompactAgents(phase.agents, limit: limit)
        return (visible, max(0, phase.agents.count - visible.count))
    }

    public func agentCount(for filter: WorkflowAgentFilter) -> Int {
        switch filter {
        case .all: allAgents.count
        case .running, .failed, .completed:
            allAgents.filter { filter.matches($0.state) }.count
        }
    }

    public func filteredPhases(for filter: WorkflowAgentFilter) -> [HCWorkflowPhaseBlock] {
        guard filter != .all else { return model.phases }
        return model.phases.compactMap { phase in
            let matched = phase.agents.filter { filter.matches($0.state) }
            guard !matched.isEmpty else { return nil }
            let doneCount = matched.filter { $0.state == .done }.count
            let runningCount = matched.filter { $0.state == .running }.count
            let failedCount = matched.filter { $0.state == .failed }.count
            let queuedCount = matched.filter { $0.state == .queued }.count
            let fraction = matched.isEmpty ? 0 : Double(doneCount) / Double(matched.count)
            return HCWorkflowPhaseBlock(
                id: phase.id, index: phase.index, title: phase.title, detail: phase.detail,
                isActive: phase.isActive, outcome: phase.outcome,
                doneCount: doneCount, runningCount: runningCount, failedCount: failedCount,
                queuedCount: queuedCount, totalCount: matched.count,
                agents: matched, progressFraction: fraction
            )
        }
    }

    private static func selectCompactAgents(_ agents: [HCWorkflowAgentRow], limit: Int) -> [HCWorkflowAgentRow] {
        guard agents.count > limit, limit > 0 else { return agents }
        var picked: [Int] = []
        var used: Set<Int> = []
        func take(where match: (HCWorkflowAgentRow) -> Bool, reversed: Bool = false) {
            let indices = reversed ? Array(agents.indices.reversed()) : Array(agents.indices)
            for idx in indices {
                if picked.count >= limit { break }
                if !used.contains(idx), match(agents[idx]) {
                    used.insert(idx)
                    picked.append(idx)
                }
            }
        }
        take(where: { $0.state == .running })
        take(where: { $0.state == .failed })
        take(where: { $0.state == .queued })
        take(where: { $0.state != .running && $0.state != .failed && $0.state != .queued }, reversed: true)
        return picked.sorted().map { agents[$0] }
    }

    private static func buildSubline(model: HCWorkflowRunCardModel, allAgents: [HCWorkflowAgentRow]) -> String? {
        if model.isRunning {
            if let activePhase = model.phases.last(where: \.isActive) {
                let phaseTitle = activePhase.isUnphased ? "子代理" : activePhase.title
                if let activeAgent = activePhase.agents.first(where: { $0.state == .running }) {
                    return "当前 \(phaseTitle)：\(activeAgent.label)"
                }
                return "当前阶段：\(phaseTitle)"
            }
            if let activeAgent = allAgents.first(where: { $0.state == .running }) {
                return "正在执行：\(activeAgent.label)"
            }
        }
        if model.outcome != .completed, let errorHeadline = model.errorHeadline {
            return errorHeadline
        }
        if let summary = model.summary, !summary.isEmpty, summary != model.title {
            return summary
        }
        if model.failedAgentCount > 0 {
            return "\(model.failedAgentCount) 个子代理执行失败"
        }
        return nil
    }
}

// MARK: - Shared Segmented Progress Bar

/// Segmented progress bar shared by `WorkflowRunCardView` and `WorkflowRunDetailSheet`.
struct WorkflowProgressBarView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tally: WorkflowRunTally
    let outcome: HCWorkflowOutcome
    let totalTokensLabel: String?
    let totalToolCalls: Int

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tally == rhs.tally && lhs.outcome == rhs.outcome
            && lhs.totalTokensLabel == rhs.totalTokensLabel && lhs.totalToolCalls == rhs.totalToolCalls
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                let w = max(0, proxy.size.width)
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.border.opacity(0.35))
                    HStack(spacing: 0) {
                        if tally.doneFraction > 0 { Rectangle().fill(palette.success).frame(width: w * tally.doneFraction) }
                        if tally.failedFraction > 0 { Rectangle().fill(palette.danger).frame(width: w * tally.failedFraction) }
                        if tally.runningFraction > 0 { Rectangle().fill(palette.accent).frame(width: w * tally.runningFraction) }
                        if tally.stoppedFraction > 0 { Rectangle().fill(palette.textMuted.opacity(0.5)).frame(width: w * tally.stoppedFraction) }
                    }
                    .clipShape(Capsule())
                    .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: tally)
                }
            }
            .frame(height: 4.5)

            HStack(spacing: 10) {
                if tally.done > 0 { legendDot(color: palette.success, text: "\(tally.done) 完成") }
                if tally.running > 0 { legendDot(color: palette.accent, text: "\(tally.running) 运行中") }
                if tally.queued > 0 { legendDot(color: palette.textMuted, text: "\(tally.queued) 排队") }
                if tally.failed > 0 { legendDot(color: palette.danger, text: "\(tally.failed) 失败") }
                if tally.stopped > 0 { legendDot(color: palette.textMuted, text: "\(tally.stopped) 停止") }
                Spacer(minLength: 4)
                if totalToolCalls > 0 {
                    Text("\(totalToolCalls) 工具").hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted)
                }
                if let totalTokensLabel {
                    Text("\(totalTokensLabel) tok").hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted)
                }
            }
            .lineLimit(1)
        }
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5.5, height: 5.5)
            Text(text).hcFont(.micro).monospacedDigit().foregroundStyle(palette.textSecondary)
        }
        .fixedSize()
    }
}

// MARK: - Narrow Active-Card Clock Scope

/// Narrowly scoped periodic clock mounted ONLY for actively running workflow cards that carry
/// timestamps, enabling live elapsed duration and stalled-threshold projection while keeping
/// settled cards and parent streaming rows completely outside any timer invalidation scope.
struct WorkflowLiveClockScope<Content: View>: View {
    let run: WorkflowRunSnapshot
    let lastActivityAt: TimeInterval?
    @ViewBuilder let content: (TimeInterval?) -> Content

    private var clockInterval: TimeInterval? {
        guard HCWorkflowOutcome.normalize(run.status) == .running,
              run.completedAt == nil else {
            return nil
        }
        let hasAnyTimestamp = run.startTime != nil
            || lastActivityAt != nil
            || run.agents.contains { $0.queuedAt != nil || $0.startedAt != nil || $0.completedAt != nil }
        guard hasAnyTimestamp else { return nil }
        let needsLiveElapsed = (run.durationMs == nil && run.startTime != nil)
            || run.agents.contains { $0.durationMs == nil && $0.startedAt != nil && $0.completedAt == nil }
        return needsLiveElapsed ? 1.0 : 30.0
    }

    var body: some View {
        if let interval = clockInterval {
            TimelineView(.periodic(from: .now, by: interval)) { context in
                content(context.date.timeIntervalSince1970)
            }
        } else {
            content(nil)
        }
    }
}
