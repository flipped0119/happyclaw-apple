import Foundation
import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

/// Normalized lifecycle outcome for a workflow run card and detail sheet.
public enum WorkflowRunOutcome: String, Equatable, Hashable, Sendable {
    case running, completed, failed, stopped, stalled, unknown

    public var isRunning: Bool { self == .running }

    public var label: String {
        switch self {
        case .running: "运行中"
        case .completed: "已完成"
        case .failed: "失败"
        case .stopped: "已停止"
        case .stalled: "停滞"
        case .unknown: "未知"
        }
    }

    public var symbolName: String {
        switch self {
        case .running: "sparkles.rectangle.stack"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .stopped: "stop.circle.fill"
        case .stalled: "clock.badge.exclamationmark.fill"
        case .unknown: "sparkles.rectangle.stack"
        }
    }

    public var statusTone: HCStatusTone {
        switch self {
        case .running: .accent
        case .completed: .success
        case .failed: .danger
        case .stopped: .neutral
        case .stalled: .warning
        case .unknown: .neutral
        }
    }

    public static func parse(_ rawStatus: String) -> Self {
        switch rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "in_progress", "active", "working", "pending", "queued", "starting": .running
        case "completed", "done", "success", "succeeded", "ok": .completed
        case "failed", "error", "errored": .failed
        case "stopped", "cancelled", "canceled", "killed", "interrupted", "aborted": .stopped
        case "stalled", "timeout", "timed_out": .stalled
        default: .unknown
        }
    }
}

/// Pure formatting helpers for durations and token counts across workflow cards and sheets.
public enum WorkflowFormatters {
    public static func duration(ms: Int?) -> String? {
        guard let ms, ms >= 0 else { return nil }
        if ms < 1_000 { return "\(ms)ms" }
        let totalSeconds = Double(ms) / 1_000.0
        if totalSeconds < 60 { return String(format: "%.1fs", totalSeconds) }
        let wholeSeconds = Int(totalSeconds)
        if wholeSeconds < 3_600 {
            let mins = wholeSeconds / 60, secs = wholeSeconds % 60
            return secs == 0 ? "\(mins)m" : "\(mins)m \(secs)s"
        }
        let hours = wholeSeconds / 3_600, mins = (wholeSeconds % 3_600) / 60
        return mins == 0 ? "\(hours)h" : "\(hours)h \(mins)m"
    }

    public static func tokens(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        if count < 1_000 { return "\(count)" }
        if count < 100_000 { return String(format: "%.1fk", Double(count) / 1_000.0) }
        if count < 1_000_000 { return "\(count / 1_000)k" }
        return String(format: "%.1fM", Double(count) / 1_000_000.0)
    }
}

/// Segmented progress bar shared by `WorkflowRunCardView` and `WorkflowRunDetailSheet`.
struct WorkflowProgressBarView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tally: WorkflowRunTally, outcome: WorkflowRunOutcome
    let totalTokens: Int?, totalToolCalls: Int?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tally == rhs.tally && lhs.outcome == rhs.outcome
            && lhs.totalTokens == rhs.totalTokens && lhs.totalToolCalls == rhs.totalToolCalls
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
                if tally.failed > 0 { legendDot(color: palette.danger, text: "\(tally.failed) 失败") }
                if tally.stopped > 0 { legendDot(color: palette.textMuted, text: "\(tally.stopped) 停止") }
                Spacer(minLength: 4)
                if let tools = totalToolCalls, tools > 0 {
                    Text("\(tools) 工具").hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted)
                }
                if let tokenText = WorkflowFormatters.tokens(totalTokens) {
                    Text("\(tokenText) tok").hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted)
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

    public func matches(_ state: WorkflowAgentState) -> Bool {
        switch self {
        case .all: true
        case .running: state == .running
        case .failed: state == .failed
        case .completed: state == .completed
        }
    }
}

public extension WorkflowRunCardModel {
    func agentCount(for filter: WorkflowAgentFilter) -> Int {
        switch filter {
        case .all: allAgents.count
        case .running: tally.running
        case .failed: tally.failed
        case .completed: tally.done
        }
    }

    func filteredPhases(for filter: WorkflowAgentFilter) -> [WorkflowPhaseGroup] {
        guard filter != .all else { return phases }
        return phases.compactMap { group in
            let matched = group.agents.filter { filter.matches($0.state) }
            guard !matched.isEmpty else { return nil }
            return WorkflowPhaseGroup(
                id: group.id, index: group.index, title: group.title, detail: group.detail,
                state: group.state, isCurrent: group.isCurrent,
                agents: matched, visibleAgents: matched, hiddenAgentCount: 0,
                doneCount: matched.filter { $0.state == .completed }.count,
                runningCount: matched.filter { $0.state == .running }.count,
                failedCount: matched.filter { $0.state == .failed }.count,
                stoppedCount: matched.filter { $0.state == .stopped }.count
            )
        }
    }
}

/// Native detail sheet for inspecting a multi-agent workflow run:
/// overview metrics, quick status filter capsules, full phase tree,
/// per-agent model/tool/token telemetry, and expandable copyable result previews.
public struct WorkflowRunDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let run: WorkflowRunSnapshot

    @State private var selectedFilter: WorkflowAgentFilter
    @State private var expandedAgentIDs: Set<String> = []
    @State private var copiedAgentID: String?
    @State private var copiedOverview = false

    public init(
        run: WorkflowRunSnapshot,
        initialFilter: WorkflowAgentFilter = .all
    ) {
        self.run = run
        self._selectedFilter = State(initialValue: initialFilter)
    }

    public var body: some View {
        let model = WorkflowRunCardModel.make(from: run)
        let filteredPhases = model.filteredPhases(for: selectedFilter)

        sheetContainer {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: HappyClawSpacing.lg.value) {
                        overviewSection(model: model)
                        metricsGrid(model: model)
                        if !model.allAgents.isEmpty {
                            filterStrip(model: model)
                        }
                        phasesSection(model: model, phases: filteredPhases)
                    }
                    .padding(HappyClawSpacing.lg.value)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(palette.canvas.ignoresSafeArea())
                .navigationTitle(model.title)
                #if canImport(UIKit)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    HCSheetClose(doneOnMac: true) { dismiss() }
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            copyRunSummary(model: model)
                        } label: {
                            Label(
                                copiedOverview ? "已复制" : "复制摘要",
                                systemImage: copiedOverview ? "checkmark" : "doc.on.doc"
                            )
                            .hcFont(.caption, weight: .medium)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sheetContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        content()
            .frame(minWidth: 560, idealWidth: 660, minHeight: 480, idealHeight: 620)
        #elseif canImport(UIKit)
        content()
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        #else
        content()
        #endif
    }

    // MARK: - Overview Header

    private func overviewSection(model: WorkflowRunCardModel) -> some View {
        VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
            HStack(spacing: HappyClawSpacing.sm.value) {
                HCStatusBadge(
                    model.outcome.label,
                    tone: model.outcome.statusTone,
                    showDot: true
                )

                if let countLabel = model.countLabel {
                    Text("\(countLabel) 代理")
                        .hcFont(.caption, weight: .medium)
                        .monospacedDigit()
                        .foregroundStyle(palette.textSecondary)
                }

                Spacer(minLength: 4)

                if let runId = model.runId {
                    Text(runId)
                        .hcFont(.micro, design: .monospaced)
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 140, alignment: .trailing)
                }
            }

            if let summary = model.summary, !summary.isEmpty {
                Text(summary)
                    .hcFont(.meta)
                    .foregroundStyle(palette.textSecondary)
                    .textSelection(.enabled)
            }

            if model.tally.hasProgressBar {
                WorkflowProgressBarView(
                    tally: model.tally,
                    outcome: model.outcome,
                    totalTokens: model.totalTokens,
                    totalToolCalls: model.totalToolCalls
                )
                .equatable()
                .padding(.top, 2)
            }
        }
        .padding(HappyClawSpacing.md.value)
        .background(
            RoundedRectangle(cornerRadius: HappyClawRadius.lg.value, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: HappyClawRadius.lg.value, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.7), lineWidth: 0.7)
                )
        )
    }

    // MARK: - Overview Metrics

    private func metricsGrid(model: WorkflowRunCardModel) -> some View {
        let columns = [
            GridItem(.adaptive(minimum: 136), spacing: HappyClawSpacing.sm.value),
        ]
        let progressValue = model.countLabel ?? "\(model.allAgents.count)"
        let progressSubtitle: String = {
            var parts: [String] = []
            if model.tally.running > 0 { parts.append("\(model.tally.running) 运行中") }
            if model.tally.failed > 0 { parts.append("\(model.tally.failed) 失败") }
            if model.tally.stopped > 0 { parts.append("\(model.tally.stopped) 停止") }
            return parts.isEmpty ? "\(model.phases.count) 个阶段" : parts.joined(separator: " · ")
        }()
        let durationValue = WorkflowFormatters.duration(ms: model.durationMs)
            ?? (model.outcome.isRunning ? "进行中" : "—")
        let toolsValue = model.totalToolCalls.map { "\($0)" } ?? "—"
        let tokensValue = WorkflowFormatters.tokens(model.totalTokens) ?? "—"

        return LazyVGrid(columns: columns, spacing: HappyClawSpacing.sm.value) {
            metricCard(title: "代理进度", value: progressValue, subtitle: progressSubtitle, icon: "person.2")
            metricCard(title: "总耗时", value: durationValue, subtitle: model.outcome.label, icon: "clock")
            metricCard(title: "工具调用", value: toolsValue, subtitle: "累计调用", icon: "wrench.and.screwdriver")
            metricCard(title: "Token", value: tokensValue, subtitle: "累计消耗", icon: "gauge.with.dots.needle.50percent")
        }
    }

    private func metricCard(title: String, value: String, subtitle: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .hcFont(.micro, weight: .semibold)
                    .foregroundStyle(palette.accent)
                Text(title)
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.textMuted)
                Spacer(minLength: 0)
            }
            Text(value)
                .hcFont(.title, weight: .bold)
                .monospacedDigit()
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(subtitle)
                .hcFont(.micro)
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
        }
        .padding(HappyClawSpacing.md.value)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                )
        )
    }

    // MARK: - Quick Filter Strip

    private func filterStrip(model: WorkflowRunCardModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: HappyClawSpacing.sm.value) {
                ForEach(WorkflowAgentFilter.allCases) { filter in
                    let count = model.agentCount(for: filter)
                    let selected = selectedFilter == filter
                    Button {
                        HCHaptics.selection()
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            selectedFilter = filter
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(filter.title)
                                .hcFont(.caption, weight: selected ? .semibold : .medium)
                            Text("\(count)")
                                .hcFont(.micro, weight: .semibold)
                                .monospacedDigit()
                                .foregroundStyle(selected ? palette.onAccent.opacity(0.9) : palette.textMuted)
                        }
                        .foregroundStyle(selected ? palette.onAccent : palette.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            Capsule()
                                .fill(selected ? palette.accent : palette.surface)
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            selected ? Color.clear : palette.border.opacity(0.7),
                                            lineWidth: 0.7
                                        )
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("workflow.detail.filter.\(filter.rawValue)")
                }
            }
        }
    }

    // MARK: - Phase Tree & Subagent Cards

    @ViewBuilder
    private func phasesSection(model: WorkflowRunCardModel, phases: [WorkflowPhaseGroup]) -> some View {
        if phases.isEmpty {
            VStack(spacing: HappyClawSpacing.sm.value) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .hcFont(.title)
                    .foregroundStyle(palette.textMuted)
                Text(model.allAgents.isEmpty ? "暂无子代理执行记录" : "当前筛选条件下暂无子代理")
                    .hcFont(.meta)
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, HappyClawSpacing.xl.value)
        } else {
            VStack(alignment: .leading, spacing: HappyClawSpacing.md.value) {
                ForEach(phases) { phase in
                    VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
                        phaseHeader(phase)

                        if phase.agents.isEmpty {
                            Text("该阶段尚未启动子代理")
                                .hcFont(.caption)
                                .foregroundStyle(palette.textMuted)
                                .padding(.horizontal, HappyClawSpacing.sm.value)
                                .padding(.vertical, 6)
                        } else {
                            VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
                                ForEach(phase.agents) { agent in
                                    agentDetailCard(agent)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func phaseHeader(_ phase: WorkflowPhaseGroup) -> some View {
        HStack(spacing: HappyClawSpacing.sm.value) {
            phaseStatusIcon(phase.state)
            VStack(alignment: .leading, spacing: 2) {
                Text(phase.title)
                    .hcFont(.section, weight: .semibold)
                    .foregroundStyle(phase.isCurrent ? palette.accent : palette.textPrimary)
                if let detail = phase.detail {
                    Text(detail)
                        .hcFont(.caption)
                        .foregroundStyle(palette.textMuted)
                }
            }
            Spacer(minLength: 4)
            if let countLabel = phase.countLabel {
                Text(countLabel)
                    .hcFont(.caption, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary)
            }
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func phaseStatusIcon(_ state: WorkflowPhaseState) -> some View {
        switch state {
        case .running:
            HCLivePulseDot(color: palette.accent, size: 7)
                .frame(width: 16, height: 16)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.success)
                .frame(width: 16, height: 16)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.danger)
                .frame(width: 16, height: 16)
        case .stopped:
            Image(systemName: "stop.circle.fill")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.textMuted)
                .frame(width: 16, height: 16)
        case .pending:
            Image(systemName: "circle.dotted")
                .hcFont(.caption, weight: .medium)
                .foregroundStyle(palette.textMuted)
                .frame(width: 16, height: 16)
        }
    }

    private func agentDetailCard(_ agent: WorkflowAgentCardItem) -> some View {
        let isExpanded = expandedAgentIDs.contains(agent.id)
        let hasPreview = agent.resultPreview != nil

        return VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
            Button {
                guard hasPreview else { return }
                HCHaptics.selection()
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    if isExpanded {
                        expandedAgentIDs.remove(agent.id)
                    } else {
                        expandedAgentIDs.insert(agent.id)
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: HappyClawSpacing.sm.value) {
                        Circle()
                            .fill(agentColor(for: agent.state))
                            .frame(width: 7, height: 7)

                        Text(agent.label)
                            .hcFont(.meta, weight: .semibold)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if let modelName = agent.model {
                            Text(modelName)
                                .hcFont(.micro, weight: .medium)
                                .foregroundStyle(palette.tagForeground)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.tagBackground))
                                .lineLimit(1)
                        }

                        if hasPreview {
                            Image(systemName: "chevron.right")
                                .hcFont(.micro, weight: .semibold)
                                .foregroundStyle(palette.textMuted)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }

                    if agent.lastToolName != nil || agent.lastToolSummary != nil {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "wrench.and.screwdriver")
                                .hcFont(.micro)
                                .foregroundStyle(palette.textMuted)
                            if let toolName = agent.lastToolName {
                                Text(toolName)
                                    .hcFont(.caption, weight: .medium, design: .monospaced)
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                            }
                            if let toolSummary = agent.lastToolSummary {
                                Text(toolSummary)
                                    .hcFont(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(isExpanded ? nil : 2)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Text(agent.state.label)
                            .hcFont(.micro, weight: .semibold)
                            .foregroundStyle(agentColor(for: agent.state))

                        if let tools = agent.toolCalls, tools > 0 {
                            Text("\(tools) 次工具")
                                .hcFont(.micro)
                                .monospacedDigit()
                                .foregroundStyle(palette.textMuted)
                        }
                        if let tokenText = WorkflowFormatters.tokens(agent.tokens) {
                            Text("\(tokenText) tok")
                                .hcFont(.micro)
                                .monospacedDigit()
                                .foregroundStyle(palette.textMuted)
                        }
                        if let duration = WorkflowFormatters.duration(ms: agent.durationMs) {
                            Text(duration)
                                .hcFont(.micro)
                                .monospacedDigit()
                                .foregroundStyle(palette.textMuted)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let preview = agent.resultPreview {
                VStack(alignment: .leading, spacing: 6) {
                    Divider()
                        .overlay(palette.border.opacity(0.45))

                    Text(preview)
                        .hcFont(.caption, design: .monospaced)
                        .foregroundStyle(agent.state == .failed ? palette.danger : palette.textSecondary)
                        .lineLimit(isExpanded ? nil : 3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: HappyClawSpacing.md.value) {
                        Button {
                            HCHaptics.selection()
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                                if isExpanded {
                                    expandedAgentIDs.remove(agent.id)
                                } else {
                                    expandedAgentIDs.insert(agent.id)
                                }
                            }
                        } label: {
                            Text(isExpanded ? "收起结果" : "展开完整结果")
                                .hcFont(.micro, weight: .medium)
                                .foregroundStyle(palette.accent)
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 0)

                        Button {
                            HCClipboard.copy(preview)
                            HCHaptics.success()
                            copiedAgentID = agent.id
                        } label: {
                            Label(
                                copiedAgentID == agent.id ? "已复制" : "复制结果",
                                systemImage: copiedAgentID == agent.id ? "checkmark" : "doc.on.doc"
                            )
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(palette.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(HappyClawSpacing.md.value)
        .background(
            RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous)
                        .strokeBorder(
                            agent.state == .failed
                                ? palette.danger.opacity(0.4)
                                : palette.border.opacity(0.65),
                            lineWidth: 0.7
                        )
                )
        )
    }

    private func agentColor(for state: WorkflowAgentState) -> Color {
        switch state {
        case .running: return palette.accent
        case .completed: return palette.success
        case .failed: return palette.danger
        case .stopped, .unknown: return palette.textMuted
        }
    }

    private func copyRunSummary(model: WorkflowRunCardModel) {
        var lines: [String] = ["\(model.title) [\(model.outcome.label)]"]
        if let count = model.countLabel {
            lines.append("进度: \(count)")
        }
        if let duration = WorkflowFormatters.duration(ms: model.durationMs) {
            lines.append("耗时: \(duration)")
        }
        if let summary = model.summary, !summary.isEmpty {
            lines.append(summary)
        }
        for phase in model.phases {
            let countPart = phase.countLabel.map { " (\($0))" } ?? ""
            lines.append("\n## \(phase.title)\(countPart)")
            for agent in phase.agents {
                var meta: [String] = [agent.state.label]
                if let modelName = agent.model { meta.append(modelName) }
                if let duration = WorkflowFormatters.duration(ms: agent.durationMs) { meta.append(duration) }
                lines.append("- \(agent.label) [\(meta.joined(separator: " · "))]")
                if let preview = agent.resultPreview {
                    lines.append("  \(preview)")
                }
            }
        }
        HCClipboard.copy(lines.joined(separator: "\n"))
        HCHaptics.success()
        copiedOverview = true
    }
}
