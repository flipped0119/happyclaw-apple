import PhotosUI
import HappyClawChatUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit


/// Historical & inline turn trace disclosure on assistant messages.
/// Lazily fetches `GET /api/groups/:jid/turn-traces/:turnId` on first expand when `has_trace == true`.
struct MessageTurnTraceDisclosure: View {
    @State private var detailStep: StreamingStep?
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene: SceneSession?
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowStateScope
    let message: ChatMessage
    @State private var localExpanded = false

    private var traceSessionKey: String? {
        if let active = scene?.activeSessionKey, !active.isEmpty { return active }
        return message.chatJid.isEmpty ? nil : message.chatJid
    }

    /// Kept at list scope by stable `rowStateScope` (`sendKey`), so synthetic → server replacement
    /// and cell recycling reopen with the trace fold state intact.
    private var expandedBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: rowStateScope ?? message.sendKey, part: "turnTrace", fallback: $localExpanded)
    }
    private var isExpanded: Bool { expandedBinding.wrappedValue }

    private var remoteTrace: TurnTraceData? {
        store.turnTrace(for: message, sessionKey: traceSessionKey)
    }

    private var isLoading: Bool {
        store.isLoadingTurnTrace(for: message, sessionKey: traceSessionKey)
    }

    private var didFail: Bool {
        store.didFailTurnTrace(for: message, sessionKey: traceSessionKey)
    }

    private var resolvedSteps: [StreamingStep] {
        if let trace = remoteTrace {
            let traceSteps = trace.resolvedSteps
            if !traceSteps.isEmpty { return traceSteps }
        }
        return message.steps ?? []
    }

    private var traceSummary: HCToolTraceSummaryPolicy.Summary {
        HCToolTraceSummaryPolicy.summarize(
            steps: resolvedSteps,
            thinkingDurationMs: remoteTrace?.thinkingDurationMs,
            isStreaming: false
        )
    }

    var body: some View {
        let summary = traceSummary
        let isCompactCollapsed = summary.isCompactPill && !isExpanded

        VStack(alignment: .leading, spacing: 0) {
            Button {
                let willExpand = !isExpanded
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    expandedBinding.wrappedValue = willExpand
                }
                if willExpand, message.hasTrace == true, remoteTrace == nil {
                    Task { await store.loadTurnTrace(for: message, sessionKey: traceSessionKey) }
                }
            } label: {
                HStack(spacing: 6) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: summary.isCompactPill ? "wrench.and.screwdriver" : "sparkles")
                            .font(ChatTraceStyle.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .frame(width: 14, height: 14)
                    }
                    Text(isLoading ? "正在加载思考过程…" : summary.label)
                        .font(ChatTraceStyle.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    if !isCompactCollapsed {
                        Spacer(minLength: 4)
                    }
                    Image(systemName: "chevron.right")
                        .hcFont(.micro, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                // The card padding belongs to the header's hit area: the label alone was 14 pt tall.
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                if isLoading && resolvedSteps.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取历史推理与工具轨迹…")
                            .font(ChatTraceStyle.caption2)
                            .foregroundStyle(palette.textMuted)
                    }
                    .padding(.top, 2)
                } else if didFail && resolvedSteps.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(ChatTraceStyle.caption2)
                            .foregroundStyle(palette.warning)
                        Text("思考记录加载失败")
                            .font(ChatTraceStyle.caption2)
                            .foregroundStyle(palette.textMuted)
                        Spacer()
                        Button("重试") {
                            Task { await store.loadTurnTrace(for: message, sessionKey: traceSessionKey, force: true) }
                        }
                        .font(ChatTraceStyle.caption2.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .buttonStyle(.plain)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .padding(.top, 2)
                } else if resolvedSteps.isEmpty {
                    Text("该轮对话未记录可展示的推理步骤")
                        .font(ChatTraceStyle.caption2)
                        .foregroundStyle(palette.textMuted)
                        .padding(.top, 2)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(resolvedSteps) { step in
                            Button { detailStep = step } label: { stepRow(step) }
                                .buttonStyle(HCTactileButtonStyle(.capsule))
                                .accessibilityLabel("查看步骤完整详情")
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .sheet(item: $detailStep) { ToolStepDetail(step: $0) }
        .task(id: isExpanded) {
            // A row rebuilt while expanded refetches a trace the store no longer holds.
            if isExpanded, message.hasTrace == true, remoteTrace == nil, !isLoading, !didFail {
                await store.loadTurnTrace(for: message, sessionKey: traceSessionKey)
            }
        }
        .chatTraceContainer(top: 0, bottom: isExpanded ? 11 : 0)
    }

    @ViewBuilder
    private func stepRow(_ step: StreamingStep) -> some View {
        let isThinking = step.kind == .thinking
        let stepTitle: String = {
            if isThinking {
                if let ms = step.durationMs, ms > 0 {
                    return "思考过程 · \(formatDuration(ms))"
                }
                return step.title ?? "思考过程"
            }
            if let skill = step.skillName, !skill.isEmpty { return "技能 · \(skill)" }
            return step.title ?? HCToolActivityDescriber.toolDisplayTitle(for: step.toolName) ?? step.toolName ?? (step.kind == .text ? "进展说明" : "工具执行")
        }()
        let stepDetail: String? = isThinking
            ? step.text
            : (step.summary ?? step.text ?? step.resultPreview)

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName(for: step))
                .font(ChatTraceStyle.caption2)
                .foregroundStyle(iconColor(for: step))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(stepTitle)
                    .font(ChatTraceStyle.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                if let detail = stepDetail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(detail)
                        .font(ChatTraceStyle.caption2)
                        .foregroundStyle(isThinking ? palette.textSecondary : palette.textMuted)
                        .lineSpacing(isThinking ? 3.0 : 1.5)
                        .lineLimit(isThinking ? nil : 4)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func iconName(for step: StreamingStep) -> String {
        switch step.kind {
        case .thinking: return "brain.head.profile"
        case .tool:
            if step.outcome == .stopped { return "stop.circle.fill" }
            if step.outcome == .denied { return "hand.raised.fill" }
            if step.status == .error { return "exclamationmark.circle.fill" }
            let raw = (step.toolName ?? step.skillName ?? step.title ?? "").lowercased()
            if HCToolActivityDescriber.isPlanTool(step.toolName) { return "checklist" }
            if raw.contains("bash") || raw.contains("shell") || raw.contains("terminal") || raw.contains("exec") { return "terminal.fill" }
            if raw.contains("read") || raw.contains("grep") || raw.contains("glob") || raw.contains("search") { return "doc.text.magnifyingglass" }
            if raw.contains("edit") || raw.contains("write") || raw.contains("patch") { return "pencil.and.outline" }
            if raw.contains("web") || raw.contains("fetch") || raw.contains("browser") { return "globe" }
            if raw.contains("agent") || raw.contains("workflow") || raw.contains("task") { return "sparkles.rectangle.stack" }
            if raw.contains("mcp") { return "puzzlepiece.extension.fill" }
            return "wrench.and.screwdriver"
        case .task:
            return step.outcome == .stopped ? "stop.circle.fill" : "checklist"
        case .text: return "text.bubble"
        }
    }

    private func iconColor(for step: StreamingStep) -> Color {
        if step.outcome == .stopped { return palette.textMuted }
        if step.outcome == .denied { return .orange }
        if step.status == .error { return palette.danger }
        if step.status == .running { return palette.accent }
        switch step.kind {
        case .thinking: return palette.accent
        case .task: return .purple
        case .text: return palette.textSecondary
        case .tool:
            let raw = (step.toolName ?? step.skillName ?? step.title ?? "").lowercased()
            if HCToolActivityDescriber.isPlanTool(step.toolName) { return palette.accent }
            if raw.contains("bash") || raw.contains("shell") || raw.contains("terminal") { return .orange }
            if raw.contains("edit") || raw.contains("write") { return palette.accent }
            if raw.contains("read") || raw.contains("grep") || raw.contains("glob") { return .blue }
            if raw.contains("web") || raw.contains("fetch") || raw.contains("browser") { return .teal }
            if raw.contains("agent") || raw.contains("workflow") { return .purple }
            if raw.contains("mcp") { return palette.success }
            return palette.textMuted
        }
    }

    private func formatDuration(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1000.0
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let mins = Int(seconds) / 60
        let rem = Int(seconds) % 60
        return "\(mins)m \(rem)s"
    }
}

struct StepsTraceDisclosure: View {
    @State private var detailStep: StreamingStep?
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowPin) private var rowPin
    @Environment(\.chatRowUIState) private var rowUI
    let steps: [StreamingStep]
    var title: String? = nil
    var stateScope: String? = nil
    @Binding var isExpanded: Bool
    @State private var localShowAllSteps = false
    @State private var localShowAllTasks = false

    private var showAllStepsBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: stateScope, part: "streamingShowAllSteps", fallback: $localShowAllSteps)
    }

    private var showAllTasksBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: stateScope, part: "streamingShowAllTasks", fallback: $localShowAllTasks)
    }

    private var questionSteps: [StepQuestion] {
        steps.compactMap(\.questions).flatMap { $0 }
    }

    var body: some View {
        let showAllSteps = showAllStepsBinding.wrappedValue
        let showAllTasks = showAllTasksBinding.wrappedValue
        let slice = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: isExpanded,
            showAllSteps: showAllSteps,
            showAllTasks: showAllTasks
        )
        let showsRegularBody = isExpanded && !slice.visibleSteps.isEmpty

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    HCHaptics.selection()
                    rowPin?.hold()
                    withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(ChatTraceStyle.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        Text(title ?? HCToolActivityDescriber.describe(steps) ?? "已执行 \(steps.count) 步推理与工具调用")
                            .font(ChatTraceStyle.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(ChatTraceStyle.caption2.weight(.semibold))
                            .foregroundStyle(palette.textMuted)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    }
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showsRegularBody {
                    VStack(alignment: .leading, spacing: 6) {
                        if slice.hiddenOlderStepCount > 0 {
                            Button {
                                HCHaptics.selection()
                                rowPin?.hold()
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    showAllStepsBinding.wrappedValue = true
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "ellipsis.circle")
                                        .font(ChatTraceStyle.caption2)
                                    Text("展开较早的 \(slice.hiddenOlderStepCount) 步执行记录")
                                        .font(ChatTraceStyle.caption2.weight(.medium))
                                }
                                .foregroundStyle(palette.accent)
                                .padding(.vertical, 6)
                                .frame(minHeight: 36, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else if showAllSteps && slice.totalStepCount > StepsTraceDisclosurePolicy.defaultVisibleStepCount {
                            Button {
                                HCHaptics.selection()
                                rowPin?.hold()
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    showAllStepsBinding.wrappedValue = false
                                }
                            } label: {
                                Text("只显示最新 \(StepsTraceDisclosurePolicy.defaultVisibleStepCount) 步")
                                    .font(ChatTraceStyle.caption2.weight(.medium))
                                    .foregroundStyle(palette.textMuted)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 36, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(slice.visibleSteps) { step in
                            let stepTitle = step.skillName.map { "技能 · \($0)" }
                                ?? step.title
                                ?? HCToolActivityDescriber.toolDisplayTitle(for: step.toolName)
                                ?? step.toolName
                                ?? (step.kind == .thinking ? "思考过程" : "工具执行")
                            let stepDetail = step.summary ?? step.text ?? step.resultPreview
                            HStack(alignment: .top, spacing: 8) {
                                Group {
                                    if step.status == .running {
                                        Image(systemName: "circle.dotted")
                                            .hcFont(.micro, weight: .semibold)
                                            .foregroundStyle(palette.accent)
                                            .symbolEffect(.rotate, isActive: !reduceMotion)
                                    } else {
                                        Image(systemName: step.kind == .thinking ? "brain" : (step.status == .error ? "exclamationmark.circle" : "checkmark.circle"))
                                            .hcFont(.micro, weight: .medium)
                                            .foregroundStyle(step.status == .error ? palette.danger : palette.textMuted)
                                    }
                                }
                                .frame(width: 14, height: 14, alignment: .center)
                                .padding(.top, 1)

                                VStack(alignment: .leading, spacing: 2) {
                                    Button { detailStep = step } label: {
                                        Label(stepTitle, systemImage: "arrow.up.right.square")
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.capsule))
                                    .accessibilityLabel("查看步骤完整详情")
                                    .font(ChatTraceStyle.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    if let detail = stepDetail, !detail.isEmpty {
                                        Text(detail)
                                            .font(ChatTraceStyle.caption2)
                                            .foregroundStyle(palette.textMuted)
                                            .lineLimit(2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .sheet(item: $detailStep) { ToolStepDetail(step: $0) }
            .chatTraceContainer(top: 0, bottom: showsRegularBody ? 11 : 0)

            // Persona-adapted Subagent / Task progress list (collapses with the trace disclosure)
            if isExpanded && !slice.visibleTasks.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if slice.hiddenOlderTaskCount > 0 {
                        Button {
                            HCHaptics.selection()
                            rowPin?.hold()
                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                showAllTasksBinding.wrappedValue = true
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "ellipsis.circle")
                                    .font(ChatTraceStyle.caption2)
                                Text("展开较早的 \(slice.hiddenOlderTaskCount) 个后台任务")
                                    .font(ChatTraceStyle.caption2.weight(.medium))
                            }
                            .foregroundStyle(palette.accent)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 4)
                            .frame(minHeight: 36, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if slice.canCollapseTasks {
                        Button {
                            HCHaptics.selection()
                            rowPin?.hold()
                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                showAllTasksBinding.wrappedValue = false
                            }
                        } label: {
                            Text("收起较早的后台任务")
                                .font(ChatTraceStyle.caption2.weight(.medium))
                                .foregroundStyle(palette.textMuted)
                                .padding(.vertical, 6)
                                .padding(.horizontal, 4)
                                .frame(minHeight: 36, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    HCTaskRows(
                        slice.visibleTasks.map { item in
                            let step = item.step
                            let displayOrder = item.originalIndex + 1
                            let status: HCTaskItem.Status
                            switch step.status {
                            case .running: status = .running(step: displayOrder)
                            case .done: status = .completed
                            case .error: status = .failed
                            case .unknown: status = .pending(step: displayOrder)
                            }
                            var details: [HCTaskItem.Detail] = []
                            if let preview = step.resultPreview, !preview.isEmpty {
                                details.append(.init(preview, meta: "结果"))
                            }
                            // Never expose opaque internal tool call IDs (e.g. `call_1675908...` / `toolu_...`) in user UI.
                            let visibleFootnote: String? = {
                                guard let raw = step.taskId?.trimmingCharacters(in: .whitespacesAndNewlines),
                                      !raw.isEmpty,
                                      !raw.hasPrefix("call_"),
                                      !raw.hasPrefix("toolu_"),
                                      !raw.hasPrefix("srvtoolu_"),
                                      raw.count <= 24 else {
                                    return nil
                                }
                                return raw
                            }()
                            return HCTaskItem(
                                id: step.id,
                                title: step.title ?? "子代理任务 #\(displayOrder)",
                                subtitle: step.summary,
                                footnote: visibleFootnote,
                                status: status,
                                details: details
                            )
                        }
                    )
                }
            }

            // Persona-adapted Approval / Question card (single/multi-choice + free-text fallback)
            if !questionSteps.isEmpty {
                HCApprovalCard(
                    questions: questionSteps.map { q in
                        HCApprovalQuestion(
                            id: q.id,
                            prompt: q.question,
                            kind: q.multiSelect ? .multiple : .single,
                            choices: q.options.enumerated().map { idx, label in
                                let desc = idx < q.descriptions.count ? q.descriptions[idx] : nil
                                return HCApprovalQuestion.Choice(label, detail: desc?.isEmpty == true ? nil : desc)
                            },
                            eyebrow: "Agent 提问"
                        )
                    }
                ) { answer in
                    await scene.sendCurrentDraft(overrideText: answer, mode: .queue)
                }
            }
        }
    }
}

struct WorkflowSubagentRunsView: View {
    let runs: [WorkflowRunSnapshot]

    var body: some View {
        HCTaskRows(
            runs.enumerated().map { idx, run in
                let status: HCTaskItem.Status
                switch run.status {
                case "running": status = .running(step: idx + 1)
                case "completed": status = .completed
                case "failed", "stopped": status = .failed
                default: status = .pending(step: idx + 1)
                }
                let phases = run.phases.map { phase -> HCTaskItem.Phase in
                    let phaseAgents = run.agents.filter { $0.phaseIndex == phase.index || $0.phaseTitle == phase.title }
                    let derivedState: String
                    if run.status == "completed" {
                        derivedState = "completed"
                    } else if phaseAgents.contains(where: { $0.state == "failed" || $0.state == "error" }) {
                        derivedState = "failed"
                    } else if phaseAgents.contains(where: { $0.state == "running" }) {
                        derivedState = "running"
                    } else if !phaseAgents.isEmpty && phaseAgents.allSatisfy({ $0.state == "completed" || $0.state == "done" }) {
                        derivedState = "completed"
                    } else {
                        derivedState = "pending"
                    }
                    return HCTaskItem.Phase(title: phase.title, detail: phase.detail, state: derivedState)
                }
                let details = run.agents.map { agent -> HCTaskItem.Detail in
                    var metaParts: [String] = [agent.state]
                    if let tools = agent.toolCalls, tools > 0 {
                        metaParts.append("\(tools) 工具")
                    }
                    if let tokens = agent.tokens, tokens > 0 {
                        metaParts.append("\(tokens) tok")
                    }
                    return HCTaskItem.Detail(agent.label, meta: metaParts.joined(separator: " · "))
                }
                let progress: Double? = {
                    if run.status == "completed" { return 1.0 }
                    if !phases.isEmpty {
                        let done = phases.filter { $0.state == "completed" }.count
                        return Double(done) / Double(phases.count)
                    }
                    if !run.agents.isEmpty {
                        let done = run.agents.filter { $0.state == "completed" || $0.state == "done" }.count
                        return Double(done) / Double(run.agents.count)
                    }
                    return nil
                }()
                let badge: String? = run.agentCount.map { "\($0) 子代理" }
                return HCTaskItem(
                    id: run.id,
                    title: run.workflowName ?? "Subagent Workflow",
                    subtitle: run.summary,
                    badge: badge,
                    status: status,
                    progress: progress,
                    phases: phases,
                    details: details
                )
            }
        )
    }
}
