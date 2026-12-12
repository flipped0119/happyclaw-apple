import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit


struct StreamingTurnRow: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowPin) private var rowPin
    let reducer: StreamTurnReducer
    var isStopping: Bool = false
    @State private var expandFullThinking = false
    @State private var expandTools = true

    private var isActivelyGenerating: Bool {
        reducer.isActivelyRunning && !isStopping
    }

    private var statusBadgeText: String {
        if isStopping { return "正在停止…" }
        return reducer.phaseLabel
    }

    private var statusBadgeTone: HCStatusTone {
        if isStopping { return .warning }
        if reducer.isInterrupted { return .neutral }
        return .accent
    }

    private var nonThinkingSteps: [StreamingStep] {
        reducer.steps.filter { $0.kind != .thinking }
    }

    private var activeThinkingStep: StreamingStep? {
        reducer.steps.last(where: { $0.kind == .thinking })
    }

    @ViewBuilder
    private var streamingIdentityHeader: some View {
        HStack(spacing: 8) {
            HCLiveAgentOrb(size: 22, isActive: isActivelyGenerating)
            Text("HappyClaw")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private var streamingSparkleIcon: some View {
        Image(systemName: reducer.isInterrupted ? "stop.circle" : "sparkles")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isStopping ? palette.warning : (reducer.isInterrupted ? palette.textMuted : palette.accent))
            .hcSymbolPulse(isActive: isActivelyGenerating)
    }

    @ViewBuilder
    private var streamingElapsedTimer: some View {
        if let start = reducer.runStartedAt {
            Group {
                if let frozenAt = reducer.interruptedAt {
                    let sec = max(0, Int(frozenAt.timeIntervalSince(start)))
                    streamingElapsedTimerPill(seconds: sec)
                } else {
                    HCElapsedTimerLabel(startedAt: start)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Adaptively stay on one row for short phase labels ("思考中" / "回复中" / "已停止") and
            // flow the status pill onto a clean second line when a long status message
            // (e.g. background-task progress) would otherwise crush the "HappyClaw" label.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    streamingIdentityHeader
                    streamingSparkleIcon
                    HCStatusBadge(statusBadgeText, tone: statusBadgeTone, showDot: !reducer.isInterrupted)
                    Spacer(minLength: 6)
                    streamingElapsedTimer
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        streamingIdentityHeader
                        Spacer(minLength: 8)
                        streamingElapsedTimer
                    }
                    HStack(alignment: .top, spacing: 6) {
                        streamingSparkleIcon
                            .padding(.top, 5)
                        HCStatusBadge(statusBadgeText, tone: statusBadgeTone, showDot: !reducer.isInterrupted, maxLines: 2)
                    }
                }
            }

            // Live Thinking Card (stable across deltas and tool calls; never flickers away)
            if reducer.isThinkingActive || !reducer.combinedThinkingText.isEmpty {
                liveThinkingCard
            }

            // Live Tool / Task / Commentary Steps
            if !nonThinkingSteps.isEmpty {
                StepsTraceDisclosure(
                    steps: nonThinkingSteps,
                    title: "执行过程 · \(nonThinkingSteps.count) 步",
                    isExpanded: $expandTools
                )
            }

            if !reducer.partialText.isEmpty {
                StreamRevealText(text: reducer.partialText, isStreaming: reducer.isActivelyRunning)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 12)
    }

    @ViewBuilder
    private func streamingElapsedTimerPill(seconds: Int) -> some View {
        Text(HCStreamingElapsedFormatter.format(seconds: seconds))
            .font(.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(palette.textMuted)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(palette.surface.opacity(palette.isDark ? 0.85 : 0.95))
                    .overlay(
                        Capsule()
                            .strokeBorder(palette.border.opacity(0.6), lineWidth: 0.5)
                    )
            )
    }

    private var liveThinkingCard: some View {
        let thinkingText = reducer.combinedThinkingText
        let isRunning = reducer.isThinkingActive
        let summaryTitle = reducer.latestThinkingTitle

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                rowPin?.hold()
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    expandFullThinking.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "brain.head.profile")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    if isRunning {
                        let startDate: Date = {
                            if let atMs = activeThinkingStep?.at {
                                return Date(timeIntervalSince1970: atMs / 1000.0)
                            }
                            return reducer.runStartedAt ?? Date()
                        }()
                        HCElapsedTimerLabel(startedAt: startDate, prefix: "思考中")
                    } else if let ms = reducer.totalThinkingDurationMs, ms > 0 {
                        Text("已思考 \(formatDuration(ms))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                    } else {
                        Text("思考过程")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                    }

                    if let title = summaryTitle, !expandFullThinking {
                        Text("· \(title)")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if !thinkingText.isEmpty {
                        Text(expandFullThinking ? "收起" : "查看全部")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                    }
                    Image(systemName: expandFullThinking ? "chevron.up" : "chevron.down")
                        .hcScaledFont(size: 10, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                }
            }
            .buttonStyle(.plain)

            if !thinkingText.isEmpty {
                Text(thinkingText)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineSpacing(3.5)
                    .lineLimit(expandFullThinking ? nil : 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surface.opacity(palette.isDark ? 0.9 : 0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            isRunning ? palette.accent.opacity(0.45) : palette.border.opacity(0.75),
                            lineWidth: isRunning ? 1.0 : 0.7
                        )
                )
        )
    }

    private func formatDuration(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1000.0
        if seconds < 60 {
            return String(format: "%.1fs", seconds)
        }
        let mins = Int(seconds) / 60
        let rem = Int(seconds) % 60
        return "\(mins)m \(rem)s"
    }
}
