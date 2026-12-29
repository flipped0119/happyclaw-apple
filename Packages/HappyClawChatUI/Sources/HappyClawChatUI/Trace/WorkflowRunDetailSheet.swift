import Foundation
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

/// Native detail sheet for inspecting a multi-agent workflow run:
/// overview metrics, error headline banner, quick status filter capsules, full phase tree,
/// per-agent model/fallback/attempt/tool/token telemetry, prompt previews, and copyable results.
public struct WorkflowRunDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let run: WorkflowRunSnapshot
    public let lastActivityAt: TimeInterval?

    @State private var selectedFilter: WorkflowAgentFilter
    @State private var expandedAgentIDs: Set<String> = []
    @State private var copiedAgentID: String?
    @State private var copiedOverview = false

    public init(
        run: WorkflowRunSnapshot,
        lastActivityAt: TimeInterval? = nil,
        initialFilter: WorkflowAgentFilter = .all
    ) {
        self.run = run
        self.lastActivityAt = lastActivityAt
        self._selectedFilter = State(initialValue: initialFilter)
    }

    public var body: some View {
        WorkflowLiveClockScope(run: run, lastActivityAt: lastActivityAt) { now in
            let presentation = WorkflowRunPresentation.make(from: run, updatedAt: lastActivityAt, now: now)
            let model = presentation.model
            let filteredPhases = presentation.filteredPhases(for: selectedFilter)

            sheetContainer {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: HappyClawSpacing.lg.value) {
                            overviewSection(presentation: presentation)
                            metricsGrid(presentation: presentation)
                            if !presentation.allAgents.isEmpty {
                                filterStrip(presentation: presentation)
                            }
                            phasesSection(presentation: presentation, phases: filteredPhases)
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
                                copyRunSummary(presentation: presentation)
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

    private func overviewSection(presentation: WorkflowRunPresentation) -> some View {
        let model = presentation.model
        return VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
            HStack(spacing: HappyClawSpacing.sm.value) {
                HCStatusBadge(
                    model.outcome.displayLabel,
                    tone: model.outcome.statusTone,
                    showDot: true
                )

                if let progressText = model.progressText {
                    Text("\(progressText) 代理")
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

            if let errorHeadline = model.errorHeadline {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .hcFont(.caption, weight: .semibold)
                        .foregroundStyle(palette.danger)
                        .padding(.top, 2)
                    Text(errorHeadline)
                        .hcFont(.meta)
                        .foregroundStyle(palette.danger)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(HappyClawSpacing.sm.value)
                .background(
                    RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous)
                        .fill(palette.danger.opacity(palette.isDark ? 0.16 : 0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous)
                                .strokeBorder(palette.danger.opacity(0.3), lineWidth: 0.7)
                        )
                )
            }

            if let summary = model.summary, !summary.isEmpty {
                Text(summary)
                    .hcFont(.meta)
                    .foregroundStyle(palette.textSecondary)
                    .textSelection(.enabled)
            }

            if presentation.tally.hasProgressBar {
                WorkflowProgressBarView(
                    tally: presentation.tally,
                    outcome: model.outcome,
                    totalTokensLabel: model.totalTokensLabel,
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

    private func metricsGrid(presentation: WorkflowRunPresentation) -> some View {
        let model = presentation.model
        let tally = presentation.tally
        let columns = [
            GridItem(.adaptive(minimum: 136), spacing: HappyClawSpacing.sm.value),
        ]
        let progressValue = model.progressText ?? "\(presentation.allAgents.count)"
        let progressSubtitle: String = {
            var parts: [String] = []
            if tally.running > 0 { parts.append("\(tally.running) 运行中") }
            if tally.queued > 0 { parts.append("\(tally.queued) 排队") }
            if tally.failed > 0 { parts.append("\(tally.failed) 失败") }
            if tally.stopped > 0 { parts.append("\(tally.stopped) 停止") }
            return parts.isEmpty ? "\(model.phases.count) 个阶段" : parts.joined(separator: " · ")
        }()
        let durationValue = model.durationLabel ?? (model.isRunning ? "进行中" : "—")
        let toolsValue = model.totalToolCalls > 0 ? "\(model.totalToolCalls)" : "—"
        let tokensValue = model.totalTokensLabel ?? "—"

        return LazyVGrid(columns: columns, spacing: HappyClawSpacing.sm.value) {
            metricCard(title: "代理进度", value: progressValue, subtitle: progressSubtitle, icon: "person.2")
            metricCard(title: "总耗时", value: durationValue, subtitle: model.outcome.displayLabel, icon: "clock")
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

    private func filterStrip(presentation: WorkflowRunPresentation) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: HappyClawSpacing.sm.value) {
                ForEach(WorkflowAgentFilter.allCases) { filter in
                    let count = presentation.agentCount(for: filter)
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
        .scrollIndicators(.hidden)
    }

    // MARK: - Phase Tree & Subagent Cards

    @ViewBuilder
    private func phasesSection(presentation: WorkflowRunPresentation, phases: [HCWorkflowPhaseBlock]) -> some View {
        if phases.isEmpty {
            VStack(spacing: HappyClawSpacing.sm.value) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .hcFont(.title)
                    .foregroundStyle(palette.textMuted)
                Text(presentation.allAgents.isEmpty ? "暂无子代理执行记录" : "当前筛选条件下暂无子代理")
                    .hcFont(.meta)
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, HappyClawSpacing.xl.value)
        } else {
            VStack(alignment: .leading, spacing: HappyClawSpacing.md.value) {
                ForEach(phases) { phase in
                    VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
                        phaseHeader(phase, presentation: presentation)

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

    private func phaseHeader(_ phase: HCWorkflowPhaseBlock, presentation: WorkflowRunPresentation) -> some View {
        HStack(spacing: HappyClawSpacing.sm.value) {
            phaseStatusIcon(phase)
            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.displayTitle(for: phase))
                    .hcFont(.section, weight: .semibold)
                    .foregroundStyle(phase.isActive ? palette.accent : palette.textPrimary)
                if let detail = phase.detail {
                    Text(detail)
                        .hcFont(.caption)
                        .foregroundStyle(palette.textMuted)
                }
            }
            Spacer(minLength: 4)
            if let countLabel = presentation.phaseCountLabel(for: phase) {
                Text(countLabel)
                    .hcFont(.caption, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary)
            }
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func phaseStatusIcon(_ phase: HCWorkflowPhaseBlock) -> some View {
        if phase.isActive || phase.runningCount > 0 {
            HCLivePulseDot(color: palette.accent, size: 7)
                .frame(width: 16, height: 16)
        } else {
            switch phase.outcome {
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
            case .stalled:
                Image(systemName: "clock.badge.exclamationmark.fill")
                    .hcFont(.caption, weight: .semibold)
                    .foregroundStyle(palette.warning)
                    .frame(width: 16, height: 16)
            case .running:
                Image(systemName: "circle.dotted")
                    .hcFont(.caption, weight: .medium)
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 16, height: 16)
            }
        }
    }

    private func agentDetailCard(_ agent: HCWorkflowAgentRow) -> some View {
        let isExpanded = expandedAgentIDs.contains(agent.id)
        let hasExpandableDetail = agent.resultPreview != nil || agent.promptPreview != nil

        return VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
            Button {
                guard hasExpandableDetail else { return }
                toggleAgentExpansion(agent.id, isExpanded: isExpanded)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: HappyClawSpacing.sm.value) {
                        Circle()
                            .fill(agent.state.tint(in: palette))
                            .frame(width: 7, height: 7)

                        Text(agent.label)
                            .hcFont(.meta, weight: .semibold)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if let attempt = agent.attempt, attempt > 1 {
                            Text("第 \(attempt) 次")
                                .hcFont(.micro, weight: .semibold)
                                .monospacedDigit()
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.warning.opacity(palette.isDark ? 0.2 : 0.12)))
                                .fixedSize()
                        }

                        if let modelBadge = agent.modelBadge {
                            Text(modelBadge)
                                .hcFont(.micro, weight: .medium)
                                .foregroundStyle(palette.tagForeground)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.tagBackground))
                                .lineLimit(1)
                        }

                        if hasExpandableDetail {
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
                        Text(agent.state.displayLabel)
                            .hcFont(.micro, weight: .semibold)
                            .foregroundStyle(agent.state.tint(in: palette))

                        if agent.toolCallsCount > 0 {
                            Text("\(agent.toolCallsCount) 次工具")
                                .hcFont(.micro)
                                .monospacedDigit()
                                .foregroundStyle(palette.textMuted)
                        }
                        if let tokensLabel = agent.tokensLabel {
                            Text("\(tokensLabel) tok")
                                .hcFont(.micro)
                                .monospacedDigit()
                                .foregroundStyle(palette.textMuted)
                        }
                        if let durationLabel = agent.durationLabel {
                            Text(durationLabel)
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

            if let promptPreview = agent.promptPreview {
                VStack(alignment: .leading, spacing: 4) {
                    Divider()
                        .overlay { palette.border.opacity(0.45) }

                    Label("任务提示", systemImage: "text.quote")
                        .hcFont(.micro, weight: .medium)
                        .foregroundStyle(palette.textMuted)

                    Text(promptPreview)
                        .hcFont(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(isExpanded ? nil : 2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if let preview = agent.resultPreview {
                VStack(alignment: .leading, spacing: 6) {
                    Divider()
                        .overlay { palette.border.opacity(0.45) }

                    Text(preview)
                        .hcFont(.caption, design: .monospaced)
                        .foregroundStyle(agent.state == .failed ? palette.danger : palette.textSecondary)
                        .lineLimit(isExpanded ? nil : 3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: HappyClawSpacing.md.value) {
                        Button {
                            toggleAgentExpansion(agent.id, isExpanded: isExpanded)
                        } label: {
                            Text(isExpanded ? "收起详情" : "展开完整详情")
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

    private func toggleAgentExpansion(_ agentId: String, isExpanded: Bool) {
        HCHaptics.selection()
        withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
            if isExpanded {
                expandedAgentIDs.remove(agentId)
            } else {
                expandedAgentIDs.insert(agentId)
            }
        }
    }

    private func copyRunSummary(presentation: WorkflowRunPresentation) {
        let model = presentation.model
        var lines: [String] = ["\(model.title) [\(model.outcome.displayLabel)]"]
        if let progressText = model.progressText {
            lines.append("进度: \(progressText)")
        }
        if let durationLabel = model.durationLabel {
            lines.append("耗时: \(durationLabel)")
        }
        if let errorHeadline = model.errorHeadline {
            lines.append("错误: \(errorHeadline)")
        }
        if let summary = model.summary, !summary.isEmpty {
            lines.append(summary)
        }
        for phase in model.phases {
            let title = presentation.displayTitle(for: phase)
            let countPart = presentation.phaseCountLabel(for: phase).map { " (\($0))" } ?? ""
            lines.append("\n## \(title)\(countPart)")
            for agent in phase.agents {
                var meta: [String] = [agent.state.displayLabel]
                if let modelBadge = agent.modelBadge { meta.append(modelBadge) }
                if let attempt = agent.attempt, attempt > 1 { meta.append("第 \(attempt) 次") }
                if let duration = agent.durationLabel { meta.append(duration) }
                lines.append("- \(agent.label) [\(meta.joined(separator: " · "))]")
                if let promptPreview = agent.promptPreview {
                    lines.append("  提示: \(promptPreview)")
                }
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
