import PhotosUI
import HappyClawChatUI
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
    @Environment(\.chatRowUIState) private var rowUI
    let reducer: StreamTurnReducer
    let isStopping: Bool
    let sessionKey: String?
    let workflowRuns: [WorkflowRunSnapshot]
    let workflowExclusionIds: Set<String>
    let workflowLastActivityByTaskId: [String: TimeInterval]
    @State private var localToolsCollapsed = false

    init(
        reducer: StreamTurnReducer,
        isStopping: Bool = false,
        sessionKey: String? = nil,
        workflowRuns: [WorkflowRunSnapshot]? = nil,
        workflowExclusionIds: Set<String>? = nil,
        workflowLastActivityByTaskId: [String: TimeInterval]? = nil
    ) {
        self.reducer = reducer
        self.isStopping = isStopping
        self.sessionKey = sessionKey
        let resolvedRuns = workflowRuns ?? reducer.workflowRuns
        self.workflowRuns = resolvedRuns
        self.workflowExclusionIds = workflowExclusionIds ?? Self.workflowTaskIDs(for: resolvedRuns)
        self.workflowLastActivityByTaskId = workflowLastActivityByTaskId ?? reducer.workflowLastActivityByTaskId
    }

    private var liveTurnScope: String? {
        StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: sessionKey, startedAt: reducer.runStartedAt)
    }

    private var expandToolsBinding: Binding<Bool> {
        let collapsed = ChatRowUIStateStore.binding(
            rowUI,
            scope: liveTurnScope,
            part: "streamingToolsCollapsed",
            fallback: $localToolsCollapsed
        )
        return Binding(
            get: { !collapsed.wrappedValue },
            set: { collapsed.wrappedValue = !$0 }
        )
    }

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
        Self.visibleNonThinkingSteps(
            from: reducer.steps,
            excludedWorkflowTaskIds: workflowExclusionIds
        )
    }

    /// Collects all task/tool IDs represented by native `WorkflowRunCardView` cards so generic `.task`
    /// rows do not duplicate running or settled workflow cards.
    static func workflowTaskIDs(
        for runs: [WorkflowRunSnapshot],
        extraIds: Set<String> = []
    ) -> Set<String> {
        guard !runs.isEmpty || !extraIds.isEmpty else { return [] }
        var ids = extraIds
        for run in runs {
            let trimmedTaskId = run.taskId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTaskId.isEmpty { ids.insert(trimmedTaskId) }
            if let toolUseId = run.toolUseId?.trimmingCharacters(in: .whitespacesAndNewlines), !toolUseId.isEmpty {
                ids.insert(toolUseId)
            }
        }
        return ids
    }

    private static func isWorkflowDuplicateTask(_ step: StreamingStep, excludedIds: Set<String>) -> Bool {
        guard step.kind == .task, !excludedIds.isEmpty else { return false }
        if let taskId = step.taskId, excludedIds.contains(taskId) { return true }
        if let toolUseId = step.toolUseId, excludedIds.contains(toolUseId) { return true }
        return excludedIds.contains(step.id)
    }

    /// Filters `.task` steps that are already rendered as first-class Workflow cards while preserving
    /// regular subagent `.task` steps, `.tool` steps, and `.text` steps.
    static func filteringWorkflowDuplicateTasks(
        from steps: [StreamingStep],
        workflowRuns: [WorkflowRunSnapshot],
        workflowRunTaskIds: Set<String> = []
    ) -> [StreamingStep] {
        let excludedIds = workflowTaskIDs(for: workflowRuns, extraIds: workflowRunTaskIds)
        guard !excludedIds.isEmpty else { return steps }
        return steps.filter { !isWorkflowDuplicateTask($0, excludedIds: excludedIds) }
    }

    /// Single-pass hot-path filter used by `StreamingTurnRow` with precomputed exclusion IDs.
    static func visibleNonThinkingSteps(
        from steps: [StreamingStep],
        excludedWorkflowTaskIds: Set<String>
    ) -> [StreamingStep] {
        steps.filter { step in
            guard step.kind != .thinking else { return false }
            return !isWorkflowDuplicateTask(step, excludedIds: excludedWorkflowTaskIds)
        }
    }

    static func visibleNonThinkingSteps(
        from steps: [StreamingStep],
        workflowRuns: [WorkflowRunSnapshot],
        workflowRunTaskIds: Set<String> = []
    ) -> [StreamingStep] {
        let excludedIds = workflowTaskIDs(for: workflowRuns, extraIds: workflowRunTaskIds)
        return visibleNonThinkingSteps(from: steps, excludedWorkflowTaskIds: excludedIds)
    }

    private var activeThinkingStep: StreamingStep? {
        reducer.steps.last(where: { $0.kind == .thinking })
    }

    @ViewBuilder
    private var streamingIdentityHeader: some View {
        HStack(spacing: 8) {
            HCLiveAgentOrb(size: 22, isActive: isActivelyGenerating)
            Text("HappyClaw")
                .font(ChatTraceStyle.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private var streamingSparkleIcon: some View {
        Image(systemName: reducer.isInterrupted ? "stop.circle" : "sparkles")
            .font(ChatTraceStyle.caption2.weight(.semibold))
            .foregroundStyle(isStopping ? palette.warning : (reducer.isInterrupted ? palette.textMuted : palette.accent))
            .fixedSize()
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

    @State private var headerTwoLines = false
    @State private var headerAvailableWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Adaptively stay on one row for short phase labels ("思考中" / "回复中" / "已停止") and
            // flow the status pill onto a clean second line when a long status message
            // (e.g. background-task progress) would otherwise crush the "HappyClaw" label.
            // One line while it fits; once the status needs two lines it stays two for the rest
            // of the turn. Avoid storing `headerIdealWidth` in `@State` so the 1 Hz elapsed timer
            // never invalidates the whole `StreamingTurnRow` body every second.
            Group {
                if headerTwoLines || statusBadgeText.contains(where: \.isNewline) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            streamingIdentityHeader
                            Spacer(minLength: 8)
                            streamingElapsedTimer
                        }
                        HStack(alignment: .top, spacing: 6) {
                            streamingSparkleIcon
                                .padding(.top, 5)
                            HCStatusBadge(statusBadgeText, tone: statusBadgeTone, showDot: !reducer.isInterrupted, maxLines: .max)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(minHeight: 22)
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        streamingIdentityHeader
                        streamingSparkleIcon
                            .padding(.top, 5)
                        HCStatusBadge(statusBadgeText, tone: statusBadgeTone, showDot: !reducer.isInterrupted, maxLines: .max)
                            .layoutPriority(-1)
                        Spacer(minLength: 6)
                        streamingElapsedTimer
                            .padding(.top, 2)
                    }
                }
            }
            .background(alignment: .topLeading) {
                if !headerTwoLines {
                    // Measure ideal one-line header width using static placeholders (no second
                    // PhaseAnimator orb, no second pulsing symbol, and no second 1Hz TimelineView).
                    HStack(spacing: 8) {
                        HStack(spacing: 8) {
                            Color.clear.frame(width: 30, height: 1)
                            Text("HappyClaw")
                                .font(ChatTraceStyle.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        Image(systemName: reducer.isInterrupted ? "stop.circle" : "sparkles")
                            .font(ChatTraceStyle.caption2.weight(.semibold))
                        HCStatusBadge(statusBadgeText, tone: statusBadgeTone, showDot: !reducer.isInterrupted)
                        Spacer(minLength: 6)
                        if reducer.runStartedAt != nil {
                            streamingElapsedTimerPill(seconds: 3600)
                        }
                    }
                    .fixedSize()
                    .hidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onGeometryChange(for: Bool.self) { proxy in
                        headerAvailableWidth > 0 && proxy.size.width > headerAvailableWidth + 0.5
                    } action: { overflows in
                        if overflows {
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) { headerTwoLines = true }
                        }
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                guard let width = HCMarkdownTablePolicy.sanitizedWidth(width) else { return }
                if abs(width - headerAvailableWidth) > 0.5 {
                    headerAvailableWidth = width
                }
            }

            // Live Thinking Card (stable across deltas and tool calls; never flickers away).
            // Equatable leaf skips body re-evaluation when collapsed preview and header metadata are unchanged.
            let isThinkingActive = reducer.isThinkingActive
            let hasThinkingText = reducer.hasThinkingText
            if isThinkingActive || hasThinkingText {
                let collapsedText = hasThinkingText
                    ? reducer.collapsedThinkingText(
                        maxLines: ChatTraceStyle.collapsedThinkingLines,
                        maxCharacters: ChatTraceStyle.collapsedThinkingMaxCharacters
                    )
                    : ""
                StreamingThinkingCard(
                    isRunning: isThinkingActive,
                    totalDurationMs: reducer.totalThinkingDurationMs,
                    activeThinkingStartedAt: activeThinkingStep.map { Date(timeIntervalSince1970: $0.at / 1000.0) } ?? reducer.runStartedAt,
                    summaryTitle: reducer.latestThinkingTitle,
                    collapsedText: collapsedText,
                    hasText: hasThinkingText,
                    sessionKey: sessionKey
                )
                .equatable()
            }

            // Live Tool / Task / Commentary Steps — Equatable leaf skips body re-evaluation on
            // every text_delta token when the steps array itself has not changed.
            let toolSteps = nonThinkingSteps
            if !toolSteps.isEmpty {
                EquatableStepsTraceLeaf(
                    steps: toolSteps,
                    title: "执行过程 · \(toolSteps.count) 步",
                    stateScope: liveTurnScope,
                    isExpanded: expandToolsBinding.wrappedValue,
                    setExpanded: { expandToolsBinding.wrappedValue = $0 }
                )
                .equatable()
            }

            // Live Workflow runs — Equatable leaf skips body re-evaluation on every text_delta
            // token when the workflow snapshots themselves have not changed.
            if !workflowRuns.isEmpty {
                EquatableWorkflowRunsLeaf(
                    runs: workflowRuns,
                    lastActivityByTaskId: workflowLastActivityByTaskId,
                    stateScope: liveTurnScope
                )
                .equatable()
            }

            if !reducer.partialText.isEmpty {
                StreamRevealText(text: reducer.displayText, isStreaming: reducer.isActivelyRunning)
                    .environment(\.markdownImageSessionKey, sessionKey)
                    .transaction { $0.animation = nil }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func streamingElapsedTimerPill(seconds: Int) -> some View {
        Text(HCStreamingElapsedFormatter.format(seconds: seconds))
            .font(ChatTraceStyle.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(palette.textMuted)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            // Mac: plain muted digits beside the header, no capsule.
            .padding(.horizontal, HCPlatform.isMac ? 0 : 7)
            .padding(.vertical, HCPlatform.isMac ? 0 : 3)
            .background(
                Capsule()
                    .fill(palette.surface.opacity(palette.isDark ? 0.85 : 0.95))
                    .overlay(
                        Capsule()
                            .strokeBorder(palette.border.opacity(0.6), lineWidth: 0.5)
                    )
                    .opacity(HCPlatform.isMac ? 0 : 1)
            )
    }
}

/// Equatable wrapper around `StepsTraceDisclosure` so `text_delta` updates in `StreamingTurnRow`
/// skip re-evaluating unchanged tool/task step lists (Alma PM-449 / PM-372).
private struct EquatableStepsTraceLeaf: View, Equatable {
    let steps: [StreamingStep]
    let title: String
    let stateScope: String?
    let isExpanded: Bool
    let setExpanded: (Bool) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.steps == rhs.steps
            && lhs.title == rhs.title
            && lhs.stateScope == rhs.stateScope
            && lhs.isExpanded == rhs.isExpanded
    }

    var body: some View {
        StepsTraceDisclosure(
            steps: steps,
            title: title,
            stateScope: stateScope,
            isExpanded: Binding(get: { isExpanded }, set: { setExpanded($0) })
        )
    }
}

/// Equatable wrapper around `WorkflowSubagentRunsView` so `text_delta` updates in `StreamingTurnRow`
/// skip re-evaluating unchanged workflow cards at 120Hz.
private struct EquatableWorkflowRunsLeaf: View, Equatable {
    let runs: [WorkflowRunSnapshot]
    let lastActivityByTaskId: [String: TimeInterval]
    let stateScope: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.runs == rhs.runs
            && lhs.lastActivityByTaskId == rhs.lastActivityByTaskId
            && lhs.stateScope == rhs.stateScope
    }

    var body: some View {
        WorkflowSubagentRunsView(
            runs: runs,
            lastActivityByTaskId: lastActivityByTaskId,
            stateScope: stateScope
        )
    }
}

/// Equatable live thinking card.
///
/// While collapsed, only receives a bounded preview (`collapsedThinkingText`), so once the preview
/// fills `collapsedThinkingLines` later `thinking_delta` chunks produce identical props and skip
/// `body` (and CoreText re-layout) completely. While expanded, `StreamingThinkingExpandedText`
/// reads the full text directly from the active session's `LiveTurnCell`.
private struct StreamingThinkingCard: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowPin) private var rowPin
    @State private var expandFullThinking = false

    let isRunning: Bool
    let totalDurationMs: Int?
    let activeThinkingStartedAt: Date?
    let summaryTitle: String?
    let collapsedText: String
    let hasText: Bool
    let sessionKey: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isRunning == rhs.isRunning
            && lhs.totalDurationMs == rhs.totalDurationMs
            && lhs.activeThinkingStartedAt == rhs.activeThinkingStartedAt
            && lhs.summaryTitle == rhs.summaryTitle
            && lhs.collapsedText == rhs.collapsedText
            && lhs.hasText == rhs.hasText
            && lhs.sessionKey == rhs.sessionKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                rowPin?.hold()
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    expandFullThinking.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "brain.head.profile")
                        .font(ChatTraceStyle.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    if isRunning {
                        HCElapsedTimerLabel(startedAt: activeThinkingStartedAt ?? Date(), prefix: "思考中")
                    } else if let ms = totalDurationMs, ms > 0 {
                        Text("已思考 \(formatDuration(ms))")
                            .font(ChatTraceStyle.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                    } else {
                        Text("思考过程")
                            .font(ChatTraceStyle.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                    }

                    if let title = summaryTitle, !expandFullThinking {
                        Text("· \(title)")
                            .font(ChatTraceStyle.caption2)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if hasText {
                        Text(expandFullThinking ? "收起" : "查看全部")
                            .font(ChatTraceStyle.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                    }
                    Image(systemName: expandFullThinking ? "chevron.up" : "chevron.down")
                        .hcScaledFont(size: 10, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                }
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
            }
            .buttonStyle(.plain)

            if hasText {
                if expandFullThinking {
                    StreamingThinkingExpandedText(sessionKey: sessionKey, fallbackText: collapsedText)
                } else {
                    Text(collapsedText)
                        .font(ChatTraceStyle.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineSpacing(3.5)
                        .lineLimit(ChatTraceStyle.collapsedThinkingLines)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transaction { $0.animation = nil }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatTraceContainer(highlighted: isRunning, translucent: true)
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

/// Reads full thinking text from the session's `LiveTurnCell` only while the thinking card is expanded.
private struct StreamingThinkingExpandedText: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let sessionKey: String?
    let fallbackText: String

    var body: some View {
        let fullText: String = {
            if let key = sessionKey {
                return scene.store.sharedData.liveTurnCell(for: key).reducer.combinedThinkingText
            }
            return fallbackText
        }()
        Text(fullText)
            .font(ChatTraceStyle.caption)
            .foregroundStyle(palette.textSecondary)
            .lineSpacing(3.5)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
