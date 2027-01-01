import Foundation
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

// MARK: - WorkflowRunCardView (120Hz Equatable Leaf)

/// High-density Persona/Alma-inspired native card for a single multi-agent workflow run,
/// powered by `HappyClawCore.HCWorkflowProjection`.
///
/// Implements `Equatable` over pure value inputs (`run` + `expandedOverride`) so streaming
/// `text_delta` updates in `StreamingTurnRow` skip re-evaluating unchanged workflow cards.
public struct WorkflowRunCardView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowPin) private var rowPin

    public let run: WorkflowRunSnapshot
    public let lastActivityAt: TimeInterval?
    public let expandedOverride: Bool?
    private let onToggleExpanded: ((Bool) -> Void)?
    private let onOpenDetail: ((WorkflowRunSnapshot) -> Void)?
    @State private var localExpandedOverride: Bool?

    public init(
        run: WorkflowRunSnapshot,
        lastActivityAt: TimeInterval? = nil,
        expandedOverride: Bool? = nil,
        onToggleExpanded: ((Bool) -> Void)? = nil,
        onOpenDetail: ((WorkflowRunSnapshot) -> Void)? = nil
    ) {
        self.run = run
        self.lastActivityAt = lastActivityAt
        self.expandedOverride = expandedOverride
        self.onToggleExpanded = onToggleExpanded
        self.onOpenDetail = onOpenDetail
    }

    public init(
        run: WorkflowRunSnapshot,
        lastActivityAt: TimeInterval? = nil,
        expandedOverride: Binding<Bool?>,
        onOpenDetail: ((WorkflowRunSnapshot) -> Void)? = nil
    ) {
        self.run = run
        self.lastActivityAt = lastActivityAt
        self.expandedOverride = expandedOverride.wrappedValue
        self.onToggleExpanded = { expandedOverride.wrappedValue = $0 }
        self.onOpenDetail = onOpenDetail
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.run == rhs.run
            && lhs.lastActivityAt == rhs.lastActivityAt
            && lhs.expandedOverride == rhs.expandedOverride
    }

    private var effectiveOverride: Bool? {
        onToggleExpanded != nil ? expandedOverride : localExpandedOverride
    }

    public var body: some View {
        WorkflowLiveClockScope(run: run, lastActivityAt: lastActivityAt) { now in
            let presentation = WorkflowRunPresentation.make(from: run, updatedAt: lastActivityAt, now: now)
            let model = presentation.model
            let isExpanded = WorkflowCardDisclosurePolicy.isExpanded(for: model, userOverride: effectiveOverride)

            VStack(alignment: .leading, spacing: 0) {
                headerButton(presentation: presentation, isExpanded: isExpanded)
                if isExpanded {
                    expandedContent(presentation: presentation)
                        .transition(.opacity)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: HappyClawRadius.lg.value, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: HappyClawRadius.lg.value, style: .continuous)
                            .strokeBorder(
                                cardBorderColor(for: model.outcome),
                                lineWidth: 0.5
                            )
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: HappyClawRadius.lg.value, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workflow.card.\(model.id)")
        }
    }

    private func cardBorderColor(for outcome: HCWorkflowOutcome) -> Color {
        switch outcome {
        case .failed: palette.danger.opacity(palette.isDark ? 0.30 : 0.22)
        case .stalled: palette.warning.opacity(palette.isDark ? 0.30 : 0.22)
        case .running, .completed, .stopped: palette.border.opacity(palette.isDark ? 0.45 : 0.65)
        }
    }

    private func headerButton(presentation: WorkflowRunPresentation, isExpanded: Bool) -> some View {
        let model = presentation.model
        let outcomeTint = model.outcome.tint(in: palette)
        let badgeForeground: Color = switch model.outcome {
        case .failed: palette.danger
        case .stalled: palette.warning
        case .running, .completed, .stopped: palette.textSecondary
        }

        return Button {
            HCHaptics.selection()
            rowPin?.hold()
            let next = WorkflowCardDisclosurePolicy.nextOverride(
                isRunning: model.isRunning, currentOverride: effectiveOverride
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
                    if let progressText = model.progressText {
                        Text(progressText)
                            .hcFont(.micro, weight: .semibold)
                            .monospacedDigit()
                            .hcNumericTransition()
                            .foregroundStyle(badgeForeground)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(outcomeTint.opacity(palette.isDark ? 0.11 : 0.065)))
                            .fixedSize()
                    } else {
                        Text(model.outcome.displayLabel)
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(badgeForeground)
                            .fixedSize()
                    }
                    if let durationLabel = model.durationLabel {
                        Text(durationLabel)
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
                if let subline = presentation.subline {
                    Text(subline)
                        .hcFont(.caption)
                        .foregroundStyle(sublineColor(for: model))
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
        .buttonStyle(.borderless)
        .accessibilityLabel(model.spokenSummary)
        .accessibilityHint(isExpanded ? "收起工作流详情" : "展开工作流阶段与代理进度")
    }

    private func sublineColor(for model: HCWorkflowRunCardModel) -> Color {
        if model.outcome == .failed { return palette.danger }
        if model.outcome == .stalled { return palette.warning }
        return palette.textSecondary
    }

    @ViewBuilder
    private func expandedContent(presentation: WorkflowRunPresentation) -> some View {
        let model = presentation.model
        VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
            Divider().overlay { palette.border.opacity(0.5) }

            if let errorHeadline = model.errorHeadline {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .hcFont(.micro, weight: .semibold)
                        .foregroundStyle(palette.danger)
                        .padding(.top, 2)
                    Text(errorHeadline)
                        .hcFont(.caption)
                        .foregroundStyle(palette.danger)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: HappyClawRadius.sm.value, style: .continuous)
                        .fill(palette.danger.opacity(palette.isDark ? 0.11 : 0.055))
                        .overlay(
                            RoundedRectangle(cornerRadius: HappyClawRadius.sm.value, style: .continuous)
                                .strokeBorder(palette.danger.opacity(0.20), lineWidth: 0.5)
                        )
                )
            }

            if presentation.tally.hasProgressBar {
                WorkflowProgressBarView(
                    tally: presentation.tally,
                    outcome: model.outcome,
                    totalTokensLabel: model.totalTokensLabel,
                    totalToolCalls: model.totalToolCalls
                )
                .equatable()
            }
            if model.phases.count > 1 {
                WorkflowPhaseTrackView(presentation: presentation).equatable()
            }
            if !model.phases.isEmpty {
                VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
                    ForEach(model.phases) { phase in
                        WorkflowPhaseSectionView(
                            phase: phase,
                            displayTitle: presentation.displayTitle(for: phase),
                            countLabel: presentation.phaseCountLabel(for: phase),
                            compactSlice: presentation.compactAgents(for: phase),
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
                            Text(presentation.allAgents.isEmpty ? "查看运行详情" : "查看全部 \(presentation.allAgents.count) 个代理与详情")
                                .hcFont(.caption, weight: .medium)
                            Image(systemName: "arrow.up.right.square")
                                .hcFont(.micro, weight: .semibold)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .tint(palette.accent)
                }
            }
        }
        .padding(.horizontal, HappyClawSpacing.md.value)
        .padding(.bottom, HappyClawSpacing.md.value)
    }

    @ViewBuilder
    private func statusGlyph(for outcome: HCWorkflowOutcome) -> some View {
        if outcome.isRunning {
            HCLivePulseDot(color: palette.accent, size: 7).frame(width: 16, height: 16)
        } else {
            Image(systemName: outcome.symbolName)
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(outcome.tint(in: palette))
                .frame(width: 16, height: 16)
        }
    }
}

// MARK: - Compact Phase Track, Phase Section & Compact Agent Row

private struct WorkflowPhaseTrackView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    let presentation: WorkflowRunPresentation

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.presentation.model.phases == rhs.presentation.model.phases
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(presentation.model.phases) { phase in
                    HStack(spacing: 4) {
                        phaseIcon(for: phase)
                        Text(presentation.displayTitle(for: phase))
                            .hcFont(.micro, weight: phase.isActive ? .semibold : .medium)
                            .foregroundStyle(phase.isActive ? palette.textPrimary : palette.textSecondary)
                            .lineLimit(1)
                        if let count = presentation.phaseCountLabel(for: phase) {
                            Text(count).hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(phase.isActive ? palette.accent.opacity(palette.isDark ? 0.12 : 0.065) : palette.canvas.opacity(0.5))
                            .overlay(Capsule().strokeBorder(phaseBorderColor(for: phase), lineWidth: 0.5))
                    )
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func phaseIcon(for phase: HCWorkflowPhaseBlock) -> some View {
        if phase.isActive || phase.runningCount > 0 {
            Image(systemName: "sparkle")
                .hcScaledFont(size: 10, weight: .semibold)
                .foregroundStyle(palette.accent)
                .hcSymbolPulse(isActive: true)
        } else {
            switch phase.outcome {
            case .completed:
                Image(systemName: "checkmark.circle.fill").hcScaledFont(size: 10, weight: .semibold).foregroundStyle(palette.success)
            case .failed:
                Image(systemName: "xmark.circle.fill").hcScaledFont(size: 10, weight: .semibold).foregroundStyle(palette.danger)
            case .stopped:
                Image(systemName: "stop.circle.fill").hcScaledFont(size: 10, weight: .semibold).foregroundStyle(palette.textMuted)
            case .stalled:
                Image(systemName: "clock.badge.exclamationmark.fill").hcScaledFont(size: 10, weight: .semibold).foregroundStyle(palette.warning)
            case .running:
                Image(systemName: "circle.dotted").hcScaledFont(size: 10, weight: .medium).foregroundStyle(palette.textMuted)
            }
        }
    }

    private func phaseBorderColor(for phase: HCWorkflowPhaseBlock) -> Color {
        if phase.isActive { return palette.accent.opacity(0.28) }
        switch phase.outcome {
        case .failed: return palette.danger.opacity(0.26)
        case .stalled: return palette.warning.opacity(0.26)
        case .completed, .running, .stopped: return palette.border.opacity(0.45)
        }
    }
}

private struct WorkflowPhaseSectionView: View, Equatable {
    @Environment(\.hcPalette) private var palette
    let phase: HCWorkflowPhaseBlock
    let displayTitle: String
    let countLabel: String?
    let compactSlice: (visible: [HCWorkflowAgentRow], hiddenCount: Int)
    let onOpenDetail: (() -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.phase == rhs.phase
            && lhs.displayTitle == rhs.displayTitle
            && lhs.countLabel == rhs.countLabel
            && lhs.compactSlice.hiddenCount == rhs.compactSlice.hiddenCount
            && lhs.compactSlice.visible == rhs.compactSlice.visible
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                phaseMark
                Text(displayTitle)
                    .hcFont(.caption, weight: phase.isActive ? .semibold : .medium)
                    .foregroundStyle(phase.isActive ? palette.textPrimary : (phase.totalCount == 0 && phase.outcome == .running ? palette.textMuted : palette.textSecondary))
                    .lineLimit(1)
                if phase.failedCount > 0 {
                    Text("\(phase.failedCount) 失败").hcFont(.micro, weight: .medium).foregroundStyle(palette.danger).fixedSize()
                }
                Spacer(minLength: 4)
                if let countLabel {
                    Text(countLabel).hcFont(.micro).monospacedDigit().foregroundStyle(palette.textMuted).fixedSize()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: HappyClawRadius.sm.value, style: .continuous)
                    .fill(phase.isActive ? palette.accent.opacity(palette.isDark ? 0.10 : 0.055) : palette.canvas.opacity(0.4))
            )

            if let detail = phase.detail {
                Text(detail).hcFont(.micro).foregroundStyle(palette.textMuted).lineLimit(1).padding(.leading, 22)
            }

            if !compactSlice.visible.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(compactSlice.visible) { agent in
                        WorkflowCompactAgentRow(agent: agent, onTap: onOpenDetail).equatable()
                    }
                    if compactSlice.hiddenCount > 0, let onOpenDetail {
                        Button {
                            HCHaptics.selection()
                            onOpenDetail()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "ellipsis.circle").hcFont(.micro)
                                Text("查看全部 \(phase.agents.count) 个代理").hcFont(.micro, weight: .medium)
                            }
                            .padding(.leading, 22)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .tint(palette.accent)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var phaseMark: some View {
        if phase.isActive || phase.runningCount > 0 {
            HCLivePulseDot(color: palette.accent, size: 6).frame(width: 14, height: 14)
        } else {
            switch phase.outcome {
            case .completed:
                Image(systemName: "checkmark.circle.fill").hcScaledFont(size: 11, weight: .semibold).foregroundStyle(palette.success).frame(width: 14, height: 14)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").hcScaledFont(size: 11, weight: .semibold).foregroundStyle(palette.danger).frame(width: 14, height: 14)
            case .stopped:
                Image(systemName: "stop.fill").hcScaledFont(size: 9, weight: .semibold).foregroundStyle(palette.textMuted).frame(width: 14, height: 14)
            case .stalled:
                Image(systemName: "clock.badge.exclamationmark.fill").hcScaledFont(size: 11, weight: .semibold).foregroundStyle(palette.warning).frame(width: 14, height: 14)
            case .running:
                Circle().strokeBorder(palette.border, lineWidth: 1.2).frame(width: 9, height: 9).frame(width: 14, height: 14)
            }
        }
    }
}

private struct WorkflowCompactAgentRow: View, Equatable {
    @Environment(\.hcPalette) private var palette
    let agent: HCWorkflowAgentRow
    let onTap: (() -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.agent == rhs.agent }

    var body: some View {
        let rowContent = HStack(spacing: 6) {
            Circle().fill(agent.state.tint(in: palette)).frame(width: 6, height: 6).frame(width: 14, height: 14)
            Text(agent.label)
                .hcFont(.caption, weight: agent.state == .running ? .medium : .regular)
                .foregroundStyle(agent.state == .running ? palette.textPrimary : palette.textSecondary)
                .lineLimit(1)
                .layoutPriority(1)
            if let attempt = agent.attempt, attempt > 1 {
                Text("#\(attempt)")
                    .hcFont(.micro, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(palette.warning)
                    .fixedSize()
            }
            if let modelBadge = agent.modelBadge {
                Text(modelBadge)
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.tagForeground)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(palette.tagBackground))
                    .lineLimit(1)
            }
            if let subtitle = agent.subtitle {
                Text(subtitle)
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
        .frame(minHeight: onTap == nil ? nil : 44, alignment: .leading)
        .contentShape(Rectangle())

        if let onTap {
            Button {
                HCHaptics.selection()
                onTap()
            } label: { rowContent }
            .buttonStyle(.borderless)
        } else {
            rowContent
        }
    }

    private var trailingMeta: String? {
        if let duration = agent.durationLabel { return duration }
        if agent.toolCallsCount > 0 { return "\(agent.toolCallsCount) 工具" }
        return nil
    }
}
