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
                    HStack(alignment: .center, spacing: 8) {
                        streamingIdentityHeader
                        streamingSparkleIcon
                        HCStatusBadge(statusBadgeText, tone: statusBadgeTone, showDot: !reducer.isInterrupted, maxLines: .max)
                            .layoutPriority(-1)
                        Spacer(minLength: 6)
                        streamingElapsedTimer
                    }
                }
            }
            .background(alignment: .topLeading) {
                if !headerTwoLines {
                    // Measure ideal one-line header width using static placeholders (no second
                    // PhaseAnimator orb, no second pulsing symbol, and no second 1Hz TimelineView).
                    HStack(spacing: 8) {
                        HStack(spacing: 8) {
                            Color.clear.frame(width: 22, height: 1)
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

            // Live Thinking + Tool/Task Steps disclosures: grouped with non-overlapping 44pt hit targets.
            let isThinkingActive = reducer.isThinkingActive
            let hasThinkingText = reducer.hasThinkingText
            let showsThinking = isThinkingActive || hasThinkingText
            let toolSteps = nonThinkingSteps
            if showsThinking || !toolSteps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if showsThinking {
                        let collapsedText = hasThinkingText
                            ? reducer.collapsedThinkingText(
                                maxLines: ChatTraceStyle.collapsedThinkingLines,
                                maxCharacters: ChatTraceStyle.collapsedThinkingMaxCharacters
                            )
                            : ""
                        StreamingThinkingCard(
                            isRunning: isThinkingActive,
                            hasAnswerText: !reducer.partialText.isEmpty,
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
                }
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

/// Equatable live thinking disclosure.
///
/// While thinking is active and no answer text has begun (and the reader has not manually toggled),
/// shows a faint 2–3 line top-faded live tail preview beneath the frameless `思考中 · Ns ⌄` header,
/// smoothly paced by `StreamRevealDriver` + `HCStreamPacer`. Once answer text starts or thinking
/// settles, it automatically folds back to a single frameless line (`思考了 Ns ⌄`).
private struct StreamingThinkingCard: View, Equatable {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowPin) private var rowPin
    @State private var manualOverride: HCThinkingManualOverride? = nil

    let isRunning: Bool
    let hasAnswerText: Bool
    let totalDurationMs: Int?
    let activeThinkingStartedAt: Date?
    let summaryTitle: String?
    let collapsedText: String
    let hasText: Bool
    let sessionKey: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isRunning == rhs.isRunning
            && lhs.hasAnswerText == rhs.hasAnswerText
            && lhs.totalDurationMs == rhs.totalDurationMs
            && lhs.activeThinkingStartedAt == rhs.activeThinkingStartedAt
            && lhs.summaryTitle == rhs.summaryTitle
            && lhs.collapsedText == rhs.collapsedText
            && lhs.hasText == rhs.hasText
            && lhs.sessionKey == rhs.sessionKey
    }

    private var displayMode: HCThinkingDisplayMode {
        HCThinkingDisclosurePolicy.resolveMode(
            isThinkingActive: isRunning,
            hasThinkingText: hasText,
            hasAnswerText: hasAnswerText,
            manualOverride: manualOverride
        )
    }

    private func toggleDisclosure() {
        rowPin?.hold()
        withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
            manualOverride = HCThinkingDisclosurePolicy.nextOverride(afterTapping: displayMode)
        }
    }

    var body: some View {
        let mode = displayMode
        let isExpanded = mode == .expanded
        VStack(alignment: .leading, spacing: 0) {
            Button {
                toggleDisclosure()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain.head.profile")
                        .font(ChatTraceStyle.caption2.weight(.medium))
                        .foregroundStyle(isRunning ? palette.accent : palette.textMuted)
                    if isRunning {
                        HCElapsedTimerLabel(startedAt: activeThinkingStartedAt ?? Date(), prefix: "思考中")
                    } else if let ms = totalDurationMs, ms > 0 {
                        Text("思考了 \(formatDuration(ms))")
                            .font(ChatTraceStyle.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                    } else {
                        Text("思考过程")
                            .font(ChatTraceStyle.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                    }

                    if let title = summaryTitle, !isExpanded {
                        Text("· \(title)")
                            .font(ChatTraceStyle.caption2)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }

                    if hasText {
                        Image(systemName: "chevron.down")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(palette.textMuted)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            switch mode {
            case .collapsed:
                EmptyView()
            case .tailPreview:
                StreamingThinkingLiveBody(
                    sessionKey: sessionKey,
                    fallbackText: collapsedText,
                    isRunning: isRunning,
                    isTailPreview: true
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    toggleDisclosure()
                }
                .transition(.opacity)
            case .expanded:
                StreamingThinkingLiveBody(
                    sessionKey: sessionKey,
                    fallbackText: collapsedText,
                    isRunning: isRunning,
                    isTailPreview: false
                )
                .chatTraceQuoteBar(highlighted: isRunning)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: mode)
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

/// Reads full thinking text from the session's `LiveTurnCell` only while in tail-preview or
/// expanded mode, pacing updates smoothly through `StreamRevealDriver` + `HCStreamPacer`.
private struct StreamingThinkingLiveBody: View {
    @Environment(SceneSession.self) private var scene: SceneSession?
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let sessionKey: String?
    let fallbackText: String
    let isRunning: Bool
    let isTailPreview: Bool
    @State private var driver = StreamRevealDriver()
    @State private var hasSyncedDriver = false

    private var sourceText: String {
        if let key = sessionKey, let scene {
            return scene.store.sharedData.liveTurnCell(for: key).reducer.combinedThinkingText
        }
        return fallbackText
    }

    var body: some View {
        let fullText = sourceText
        let revealed = hasSyncedDriver ? driver.shown : fullText
        Group {
            if isTailPreview {
                let tail = HCThinkingDisclosurePolicy.tailPreviewText(from: revealed)
                if !tail.isEmpty {
                    Text(tail)
                        .font(ChatTraceStyle.caption2)
                        .foregroundStyle(palette.textMuted.opacity(0.74))
                        .lineSpacing(2.5)
                        .lineLimit(HCThinkingDisclosurePolicy.tailPreviewMaxLines)
                        .truncationMode(.head)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 18)
                        .padding(.bottom, 4)
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .black.opacity(0.22), location: 0.0),
                                    .init(color: .black, location: 0.38),
                                    .init(color: .black, location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
            } else {
                Text(revealed)
                    .font(ChatTraceStyle.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineSpacing(3.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onChange(of: fullText, initial: true) { _, newValue in
            hasSyncedDriver = true
            driver.receive(newValue, revealing: isRunning && !reduceMotion)
        }
        .onChange(of: isRunning) { _, running in
            if !running { driver.finish() }
        }
        .onChange(of: reduceMotion) { _, reduce in
            if reduce { driver.finish() }
        }
        .onDisappear {
            driver.stop()
        }
    }
}
