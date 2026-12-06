import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Message Row (Bot isFromMe == true -> Assistant Left; User isFromMe == false -> Right Bubble)

struct ChatMessageRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: ChatMessage
    @State private var copied = false
    @State private var showSelectableText = false
    @State private var showShareCard = false
    @State private var isUserBubbleExpanded = false

    private var isAssistant: Bool { message.isFromMe }
    private var hasText: Bool { !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var hasTraceAvailable: Bool {
        if let steps = message.steps, !steps.isEmpty { return true }
        return (message.hasTrace == true) && !(message.turnId?.isEmpty ?? true)
    }

    var body: some View {
        if isAssistant {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    HCBrandMark(size: 22)
                    Text(message.senderName.isEmpty ? "HappyClaw" : message.senderName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    Spacer(minLength: 4)
                    if hasText {
                        Button {
                            #if os(iOS)
                            UIPasteboard.general.string = message.content
                            #elseif os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message.content, forType: .string)
                            #endif
                            HCHaptics.success()
                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                copied = true
                            }
                            Task {
                                try? await Task.sleep(for: .seconds(1.6))
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    copied = false
                                }
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(copied ? palette.success : palette.textMuted)
                                .frame(width: 28, height: 24)
                                .contentShape(Rectangle())
                                .hcSymbolReplace()
                                .hcSymbolBounce(value: copied)
                        }
                        .buttonStyle(.plain)
                        .sensoryFeedback(.impact(weight: .light), trigger: copied)
                        .accessibilityLabel(copied ? "已复制" : "复制回复内容")
                    }
                }

                if hasTraceAvailable {
                    MessageTurnTraceDisclosure(message: message)
                }

                if let workflows = message.workflowRuns, !workflows.isEmpty {
                    WorkflowSubagentRunsView(runs: workflows)
                }

                if let attachments = message.attachments, !attachments.isEmpty {
                    MessageAttachmentsView(
                        chatJid: message.chatJid,
                        messageId: message.id,
                        attachments: attachments,
                        alignTrailing: false
                    )
                }

                if hasText {
                    MarkdownProseText(content: message.content)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contextMenu {
                            Button {
                                copyMessageText(message.content)
                            } label: {
                                Label("复制全文", systemImage: "doc.on.doc")
                            }
                            Button {
                                HCHaptics.light()
                                showSelectableText = true
                            } label: {
                                Label("自由选择文本", systemImage: "text.cursor")
                            }
                            Button {
                                HCHaptics.light()
                                showShareCard = true
                            } label: {
                                Label("分享为图片", systemImage: "photo.on.rectangle.angled")
                            }
                            Button {
                                quoteMessageIntoComposer(message.content)
                            } label: {
                                Label("引用并追问", systemImage: "quote.bubble")
                            }
                        } preview: {
                            // Opaque, height-capped Telegram-style preview card prevents iOS from lifting
                            // a giant transparent MarkdownProseText over live streaming turns underneath.
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    HCBrandMark(size: 18)
                                    Text(message.senderName.isEmpty ? "HappyClaw" : message.senderName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textSecondary)
                                    Spacer()
                                    Text("\(message.content.count) 字")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(palette.textMuted)
                                }
                                Text(message.content)
                                    .font(palette.proseFont(size: 15))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(10)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(14)
                            .frame(minWidth: 260, idealWidth: 320, maxWidth: 360, alignment: .leading)
                            .background(palette.elevated)
                        }
                }
            }
            .padding(.trailing, 12)
            .sheet(isPresented: $showSelectableText) {
                HCSelectableTextSheet(title: "自由选择文本", text: message.content)
            }
            .sheet(isPresented: $showShareCard) {
                HCMessageShareCardSheet(
                    message: message,
                    workspaceName: store.selectedWorkspace?.name ?? "HappyClaw",
                    modelName: store.activeModelSummary.model.isEmpty ? nil : store.activeModelSummary.model
                )
            }
        } else {
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 6) {
                    if let attachments = message.attachments, !attachments.isEmpty {
                        MessageAttachmentsView(
                            chatJid: message.chatJid,
                            messageId: message.id,
                            attachments: attachments,
                            alignTrailing: true
                        )
                    }
                    if hasText {
                        let foldable = HCUserBubbleFoldPolicy.shouldFold(message.content)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(message.content)
                                .font(.body)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(foldable && !isUserBubbleExpanded ? HCUserBubbleFoldPolicy.foldedLineLimit : nil)

                            if foldable {
                                Button {
                                    HCHaptics.light()
                                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                        isUserBubbleExpanded.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(isUserBubbleExpanded ? "收起" : "展开全部（\(message.content.count) 字）")
                                            .font(.caption.weight(.semibold))
                                        Image(systemName: isUserBubbleExpanded ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 10, weight: .bold))
                                    }
                                    .foregroundStyle(palette.accent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: palette.bubbleCornerRadius, style: .continuous)
                                .fill(palette.userBubble)
                                .overlay(
                                    RoundedRectangle(cornerRadius: palette.bubbleCornerRadius, style: .continuous)
                                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.65)
                                )
                        )
                        .contextMenu {
                            Button {
                                copyMessageText(message.content)
                            } label: {
                                Label("复制消息", systemImage: "doc.on.doc")
                            }
                            Button {
                                HCHaptics.light()
                                showSelectableText = true
                            } label: {
                                Label("自由选择文本", systemImage: "text.cursor")
                            }
                            Button {
                                HCHaptics.light()
                                showShareCard = true
                            } label: {
                                Label("分享为图片", systemImage: "photo.on.rectangle.angled")
                            }
                            Button {
                                quoteMessageIntoComposer(message.content)
                            } label: {
                                Label("引用并追问", systemImage: "quote.bubble")
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showSelectableText) {
                HCSelectableTextSheet(title: "自由选择文本", text: message.content)
            }
            .sheet(isPresented: $showShareCard) {
                HCMessageShareCardSheet(
                    message: message,
                    workspaceName: store.selectedWorkspace?.name ?? "HappyClaw",
                    modelName: nil
                )
            }
        }
    }

    private func copyMessageText(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        HCHaptics.success()
        store.showToast("已复制到剪贴板")
    }

    private func quoteMessageIntoComposer(_ text: String) {
        HCHaptics.selection()
        store.replyingToMessage = message
    }
}

/// Floating RunStatusBar pill matching Web's live phase + elapsed timer badge above the composer.
struct RunStatusBar: View {
    @Environment(\.hcPalette) private var palette
    let reducer: StreamTurnReducer

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let elapsedSeconds: Int = {
                guard let start = reducer.runStartedAt else { return 0 }
                return max(0, Int(context.date.timeIntervalSince(start)))
            }()
            HStack(spacing: 7) {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 7, height: 7)
                Text(reducer.phaseLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Text(formatElapsed(elapsedSeconds))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .hcLiquidGlass(in: Capsule(), interactive: false)
        }
    }

    private func formatElapsed(_ seconds: Int) -> String {
        let mins = seconds / 60
        let secs = seconds % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

/// Isolated 1Hz elapsed-time label so `TimelineView` invalidates ONLY this tiny timer text
/// instead of re-evaluating the entire `StreamingTurnRow` and its tool steps every second.
private struct HCElapsedTimerLabel: View {
    @Environment(\.hcPalette) private var palette
    let startedAt: Date
    var prefix: String? = nil

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
            let sec = max(0, Int(ctx.date.timeIntervalSince(startedAt)))
            let text = prefix.map { p in
                sec > 0 ? "\(p) · \(sec)s" : p
            } ?? String(format: "%d:%02d", sec / 60, sec % 60)
            Text(text)
                .font(prefix != nil ? .caption.weight(.semibold).monospacedDigit() : .caption2.monospacedDigit())
                .foregroundStyle(prefix != nil ? palette.textPrimary : palette.textMuted)
        }
    }
}

/// Pure helper resolving SwiftUI `TextField(..., axis: .vertical)` Return-key behavior on iOS:
/// SwiftUI vertical TextFields insert `"\n"` instead of firing `.onSubmit` even with `.submitLabel(.send)`.
/// Detects a single trailing newline keystroke on non-empty text (while preserving multi-line pastes and
/// mid-text newline edits) so tapping the keyboard's blue Send key actually sends the message.
enum HCComposerReturnPolicy {
    static func extractSendPayload(oldText: String, newText: String, hasAttachments: Bool) -> String? {
        guard newText.count == oldText.count + 1,
              newText.hasSuffix("\n"),
              newText.dropLast() == oldText[...] else {
            return nil
        }
        let trimmed = oldText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || hasAttachments else { return nil }
        return oldText
    }
}

struct StreamingTurnRow: View {
    @Environment(\.hcPalette) private var palette
    let reducer: StreamTurnReducer
    @State private var expandFullThinking = false
    @State private var expandTools = true

    private var nonThinkingSteps: [StreamingStep] {
        reducer.steps.filter { $0.kind != .thinking }
    }

    private var activeThinkingStep: StreamingStep? {
        reducer.steps.last(where: { $0.kind == .thinking })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HCLiveAgentOrb(size: 22, isActive: reducer.isStreaming)
                Text("HappyClaw")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .hcSymbolPulse(isActive: reducer.isStreaming)
                    HCStatusBadge(reducer.phaseLabel, tone: .accent, showDot: true)
                    if let start = reducer.runStartedAt {
                        HCElapsedTimerLabel(startedAt: start)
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
                MarkdownProseText(content: reducer.partialText, allowSelection: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 12)
    }

    private var liveThinkingCard: some View {
        let thinkingText = reducer.combinedThinkingText
        let isRunning = reducer.isThinkingActive
        let summaryTitle = reducer.latestThinkingTitle

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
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
                        .font(.system(size: 10, weight: .semibold))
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

/// Historical & inline turn trace disclosure on assistant messages.
/// Lazily fetches `GET /api/groups/:jid/turn-traces/:turnId` on first expand when `has_trace == true`.
private struct MessageTurnTraceDisclosure: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let message: ChatMessage
    @State private var isExpanded = false

    private var remoteTrace: TurnTraceData? {
        store.turnTrace(for: message)
    }

    private var isLoading: Bool {
        store.isLoadingTurnTrace(for: message)
    }

    private var didFail: Bool {
        store.didFailTurnTrace(for: message)
    }

    private var resolvedSteps: [StreamingStep] {
        if let trace = remoteTrace {
            let traceSteps = trace.resolvedSteps
            if !traceSteps.isEmpty { return traceSteps }
        }
        return message.steps ?? []
    }

    private var headerLabel: String {
        let steps = resolvedSteps
        let thinkingSteps = steps.filter { $0.kind == .thinking }
        let otherCount = steps.count - thinkingSteps.count
        let totalThinkingMs = remoteTrace?.thinkingDurationMs
            ?? thinkingSteps.compactMap(\.durationMs).reduce(0, +)

        if !steps.isEmpty {
            var parts: [String] = []
            if !thinkingSteps.isEmpty {
                if totalThinkingMs > 0 {
                    parts.append("思考 \(formatDuration(totalThinkingMs))")
                } else {
                    parts.append("思考过程")
                }
            }
            if otherCount > 0 {
                parts.append("\(otherCount) 步工具执行")
            }
            return parts.joined(separator: " · ")
        }
        return "查看思考与执行过程"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                let willExpand = !isExpanded
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded = willExpand
                }
                if willExpand, message.hasTrace == true, remoteTrace == nil {
                    Task { await store.loadTurnTrace(for: message) }
                }
            } label: {
                HStack(spacing: 6) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                    Text(isLoading ? "正在加载思考过程…" : headerLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.textMuted)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                if isLoading && resolvedSteps.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取历史推理与工具轨迹…")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                    }
                    .padding(.top, 2)
                } else if didFail && resolvedSteps.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.caption2)
                            .foregroundStyle(palette.warning)
                        Text("思考记录加载失败")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                        Spacer()
                        Button("重试") {
                            Task { await store.loadTurnTrace(for: message, force: true) }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)
                } else if resolvedSteps.isEmpty {
                    Text("该轮对话未记录可展示的推理步骤")
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                        .padding(.top, 2)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(resolvedSteps) { step in
                            stepRow(step)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.7)
                )
        )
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
            return step.title ?? step.toolName ?? (step.kind == .text ? "进展说明" : "工具执行")
        }()
        let stepDetail: String? = isThinking
            ? step.text
            : (step.summary ?? step.text ?? step.resultPreview)

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName(for: step))
                .font(.caption2)
                .foregroundStyle(iconColor(for: step))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(stepTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                if let detail = stepDetail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(detail)
                        .font(.caption2)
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
            if step.status == .error { return "exclamationmark.circle.fill" }
            let raw = (step.toolName ?? step.skillName ?? step.title ?? "").lowercased()
            if raw.contains("bash") || raw.contains("shell") || raw.contains("terminal") || raw.contains("exec") {
                return "terminal.fill"
            }
            if raw.contains("read") || raw.contains("grep") || raw.contains("glob") || raw.contains("search") {
                return "doc.text.magnifyingglass"
            }
            if raw.contains("edit") || raw.contains("write") || raw.contains("patch") {
                return "pencil.and.outline"
            }
            if raw.contains("web") || raw.contains("fetch") || raw.contains("browser") {
                return "globe"
            }
            if raw.contains("agent") || raw.contains("workflow") || raw.contains("task") {
                return "sparkles.rectangle.stack"
            }
            if raw.contains("mcp") {
                return "puzzlepiece.extension.fill"
            }
            return "wrench.and.screwdriver"
        case .task: return "checklist"
        case .text: return "text.bubble"
        }
    }

    private func iconColor(for step: StreamingStep) -> Color {
        if step.status == .error { return palette.danger }
        if step.status == .running { return palette.accent }
        switch step.kind {
        case .thinking: return palette.accent
        case .task: return .purple
        case .text: return palette.textSecondary
        case .tool:
            let raw = (step.toolName ?? step.skillName ?? step.title ?? "").lowercased()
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

private struct StepsTraceDisclosure: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let steps: [StreamingStep]
    var title: String? = nil
    @Binding var isExpanded: Bool
    @State private var showAllSteps = false

    private let defaultVisibleTailCount = 5

    private var nonTaskSteps: [StreamingStep] {
        steps.filter { $0.kind != .task }
    }

    private var taskSteps: [StreamingStep] {
        steps.filter { $0.kind == .task }
    }

    private var questionSteps: [StepQuestion] {
        steps.compactMap(\.questions).flatMap { $0 }
    }

    var body: some View {
        let allVisibleCandidates = nonTaskSteps
        let hiddenOlderCount = (!showAllSteps && allVisibleCandidates.count > defaultVisibleTailCount)
            ? (allVisibleCandidates.count - defaultVisibleTailCount)
            : 0
        let displayedSteps = hiddenOlderCount > 0
            ? Array(allVisibleCandidates.suffix(defaultVisibleTailCount))
            : allVisibleCandidates

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    HCHaptics.selection()
                    withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        Text(title ?? "已执行 \(steps.count) 步推理与工具调用")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.textMuted)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    }
                }
                .buttonStyle(.plain)

                if isExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        if hiddenOlderCount > 0 {
                            Button {
                                HCHaptics.selection()
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    showAllSteps = true
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.caption2)
                                    Text("展开较早的 \(hiddenOlderCount) 步执行记录")
                                        .font(.caption2.weight(.medium))
                                }
                                .foregroundStyle(palette.accent)
                                .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                        } else if showAllSteps && allVisibleCandidates.count > defaultVisibleTailCount {
                            Button {
                                HCHaptics.selection()
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    showAllSteps = false
                                }
                            } label: {
                                Text("只显示最新 \(defaultVisibleTailCount) 步")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(palette.textMuted)
                                    .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(displayedSteps) { step in
                            let stepTitle = step.skillName.map { "技能 · \($0)" }
                                ?? step.title
                                ?? step.toolName
                                ?? (step.kind == .thinking ? "思考过程" : "工具执行")
                            let stepDetail = step.summary ?? step.text ?? step.resultPreview
                            HStack(alignment: .top, spacing: 8) {
                                Group {
                                    if step.status == .running {
                                        Image(systemName: "circle.dotted")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.accent)
                                            .symbolEffect(.rotate, isActive: !reduceMotion)
                                    } else {
                                        Image(systemName: step.kind == .thinking ? "brain" : (step.status == .error ? "exclamationmark.circle" : "checkmark.circle"))
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(step.status == .error ? palette.danger : palette.textMuted)
                                    }
                                }
                                .frame(width: 14, height: 14, alignment: .center)
                                .padding(.top, 1)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(stepTitle)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    if let detail = stepDetail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption2)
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
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.7)
                    )
            )

            // Persona-adapted Subagent / Task progress capsules
            if !taskSteps.isEmpty {
                HCTaskRows(
                    taskSteps.enumerated().map { idx, step in
                        let status: HCTaskItem.Status
                        switch step.status {
                        case .running: status = .running(step: idx + 1)
                        case .done: status = .completed
                        case .error: status = .failed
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
                            title: step.title ?? "子代理任务 #\(idx + 1)",
                            subtitle: step.summary,
                            footnote: visibleFootnote,
                            status: status,
                            details: details
                        )
                    }
                )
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
                    Task { await store.sendCurrentDraft(overrideText: answer, mode: .queue) }
                }
            }
        }
    }
}

private struct WorkflowSubagentRunsView: View {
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

struct MarkdownProseText: View {
    @Environment(\.hcPalette) private var palette
    let content: String
    var allowSelection: Bool = true

    enum MarkdownBlock: Identifiable, Equatable {
        case heading(id: Int, level: Int, text: String)
        case bullet(id: Int, text: String)
        case numbered(id: Int, index: String, text: String)
        case blockquote(id: Int, text: String)
        case table(id: Int, headers: [String], rows: [[String]])
        case codeBlock(id: Int, language: String, code: String)
        case mathBlock(id: Int, latex: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .bullet(let id, _),
                 .numbered(let id, _, _),
                 .blockquote(let id, _),
                 .table(let id, _, _),
                 .codeBlock(let id, _, _),
                 .mathBlock(let id, _),
                 .paragraph(let id, _):
                return id
            }
        }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed.split(separator: "|", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private var blocks: [MarkdownBlock] {
        Self.parseBlocks(content)
    }

    static func parseNumberedListLine(_ trimmed: String) -> (index: String, text: String)? {
        guard let dotIdx = trimmed.firstIndex(of: "."),
              dotIdx > trimmed.startIndex,
              trimmed[..<dotIdx].allSatisfy(\.isNumber) else {
            return nil
        }
        let spaceIdx = trimmed.index(after: dotIdx)
        guard spaceIdx < trimmed.endIndex, trimmed[spaceIdx] == " " else {
            return nil
        }
        let num = String(trimmed[..<dotIdx])
        let contentStart = trimmed.index(after: spaceIdx)
        let rest = contentStart < trimmed.endIndex ? String(trimmed[contentStart...]) : ""
        return (num, rest)
    }

    static func parseBlocks(_ content: String) -> [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        let lines = content.components(separatedBy: .newlines)
        var i = 0
        var nextId = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            if trimmed.hasPrefix("$$") {
                if trimmed.count > 4 && trimmed.hasSuffix("$$") {
                    let body = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                    result.append(.mathBlock(id: nextId, latex: body))
                    nextId += 1
                    i += 1
                    continue
                }
                var mathLines: [String] = []
                let rest = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { mathLines.append(rest) }
                i += 1
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if t.hasSuffix("$$") {
                        let head = String(t.dropLast(2)).trimmingCharacters(in: .whitespaces)
                        if !head.isEmpty { mathLines.append(head) }
                        i += 1
                        break
                    }
                    mathLines.append(lines[i])
                    i += 1
                }
                result.append(.mathBlock(id: nextId, latex: mathLines.joined(separator: "\n")))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                result.append(.codeBlock(id: nextId, language: lang, code: codeLines.joined(separator: "\n")))
                nextId += 1
                continue
            }

            // Markdown table: header row + separator row + 0..N body rows
            if trimmed.contains("|"), i + 1 < lines.count, Self.isTableSeparator(lines[i + 1]) {
                let headers = Self.splitTableRow(trimmed)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowLine = lines[i].trimmingCharacters(in: .whitespaces)
                    if rowLine.isEmpty || !rowLine.contains("|") { break }
                    rows.append(Self.splitTableRow(rowLine))
                    i += 1
                }
                result.append(.table(id: nextId, headers: headers, rows: rows))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qLine = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qLine.hasPrefix(">") else { break }
                    var stripped = String(qLine.dropFirst())
                    if stripped.hasPrefix(" ") { stripped.removeFirst() }
                    quoteLines.append(stripped)
                    i += 1
                }
                result.append(.blockquote(id: nextId, text: quoteLines.joined(separator: "\n")))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix("### ") {
                result.append(.heading(id: nextId, level: 3, text: String(trimmed.dropFirst(4))))
                nextId += 1
                i += 1
                continue
            }
            if trimmed.hasPrefix("## ") {
                result.append(.heading(id: nextId, level: 2, text: String(trimmed.dropFirst(3))))
                nextId += 1
                i += 1
                continue
            }
            if trimmed.hasPrefix("# ") {
                result.append(.heading(id: nextId, level: 1, text: String(trimmed.dropFirst(2))))
                nextId += 1
                i += 1
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                result.append(.bullet(id: nextId, text: String(trimmed.dropFirst(2))))
                nextId += 1
                i += 1
                continue
            }

            if let numbered = Self.parseNumberedListLine(trimmed) {
                result.append(.numbered(id: nextId, index: numbered.index, text: numbered.text))
                nextId += 1
                i += 1
                continue
            }

            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let peek = lines[i].trimmingCharacters(in: .whitespaces)
                if peek.isEmpty || peek.hasPrefix("# ") || peek.hasPrefix("## ") || peek.hasPrefix("### ") ||
                    peek.hasPrefix("- ") || peek.hasPrefix("* ") || peek.hasPrefix("• ") ||
                    peek.hasPrefix("```") || peek.hasPrefix(">") ||
                    Self.parseNumberedListLine(peek) != nil ||
                    (peek.contains("|") && i + 1 < lines.count && Self.isTableSeparator(lines[i + 1])) {
                    break
                }
                paraLines.append(lines[i])
                i += 1
            }
            result.append(.paragraph(id: nextId, text: paraLines.joined(separator: "\n")))
            nextId += 1
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let text):
                    inlineText(text)
                        .font(level == 1 ? .title3.weight(.bold) : (level == 2 ? .headline.weight(.bold) : .subheadline.weight(.semibold)))
                        .foregroundStyle(palette.textPrimary)
                        .padding(.top, level == 1 ? 6 : 4)
                case .bullet(_, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text("•")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        inlineText(text)
                            .font(palette.proseFont(size: 16))
                            .foregroundStyle(palette.textPrimary)
                            .lineSpacing(4.5)
                    }
                    .padding(.leading, 2)
                case .numbered(_, let index, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index).")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                        inlineText(text)
                            .font(palette.proseFont(size: 16))
                            .foregroundStyle(palette.textPrimary)
                            .lineSpacing(4.5)
                    }
                    .padding(.leading, 2)
                case .blockquote(_, let text):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(palette.accent.opacity(0.75))
                            .frame(width: 3)
                        inlineText(text)
                            .font(palette.proseFont(size: 15))
                            .foregroundStyle(palette.textSecondary)
                            .lineSpacing(4)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 4), style: .continuous)
                            .fill(palette.surface.opacity(0.6))
                    )
                case .table(_, let headers, let rows):
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 0) {
                                ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                                    inlineText(h)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .frame(minWidth: 88, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                }
                            }
                            .background(palette.surface.opacity(0.85))
                            Divider().overlay(palette.border.opacity(0.7))
                            ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                                HStack(spacing: 0) {
                                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                        inlineText(cell)
                                            .font(.caption)
                                            .foregroundStyle(palette.textSecondary)
                                            .frame(minWidth: 88, alignment: .leading)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                    }
                                }
                                .background(rIdx.isMultiple(of: 2) ? Color.clear : palette.surface.opacity(0.32))
                                if rIdx < rows.count - 1 {
                                    Divider().overlay(palette.border.opacity(0.35))
                                }
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 3), style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 3), style: .continuous)
                            .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                    )
                case .codeBlock(_, let language, let code):
                    if language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "mermaid" {
                        HCMermaidDiagramCard(source: code)
                    } else {
                        MarkdownCodeBlockView(language: language, code: code, deferHighlighting: !allowSelection)
                    }
                case .mathBlock(_, let latex):
                    HCLaTeXBlockView(latex: latex)
                case .paragraph(_, let text):
                    inlineText(text)
                        .font(palette.proseFont(size: 16))
                        .foregroundStyle(palette.textPrimary)
                        .lineSpacing(4.5)
                }
            }
        }
        .modifier(HCConditionalTextSelection(enabled: allowSelection))
    }

    @ViewBuilder
    private func inlineText(_ raw: String) -> some View {
        if let attributed = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attributed)
        } else {
            Text(raw)
        }
    }
}

private struct HCConditionalTextSelection: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}

/// Code block with language header bar, theme code font size, line-wrap toggle support,
/// Diff red/green syntax highlighting (Hermex `MarkdownDiffCodeBlock` parity), and one-tap copy.
private struct MarkdownCodeBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let language: String
    let code: String
    var deferHighlighting: Bool = false
    @State private var copied = false
    @State private var cachedHighlighted: AttributedString?
    @State private var cachedHighlightKey: String = ""

    private var isDiffBlock: Bool {
        let lower = language.lowercased()
        return lower == "diff" || lower == "patch"
    }

    var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.weight(.semibold).monospaced())
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Button {
                    #if os(iOS)
                    UIPasteboard.general.string = code
                    #elseif os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    #endif
                    HCHaptics.success()
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        copied = true
                    }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            copied = false
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .hcSymbolReplace()
                        Text(copied ? "已复制" : "复制")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(copied ? palette.success : palette.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HCTactileButtonStyle(.capsule))
                .accessibilityLabel(copied ? "代码已复制" : "复制代码块")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.surface.opacity(0.65))

            Divider()
                .overlay(palette.border.opacity(0.6))

            if palette.wrapsCodeLines {
                codeBodyView
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    codeBodyView
                        .padding(12)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(palette.codeBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    @ViewBuilder
    private var codeBodyView: some View {
        if isDiffBlock {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(code.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, line in
                    diffLineRow(line)
                }
            }
            .textSelection(.enabled)
        } else {
            let highlightKey = "\(language)|\(palette.isDark)|\(code.hashValue)|\(code.utf8.count)"
            let displayText: AttributedString = {
                if deferHighlighting { return AttributedString(code) }
                if let cachedHighlighted, cachedHighlightKey == highlightKey {
                    return cachedHighlighted
                }
                return AttributedString(code)
            }()
            Text(displayText)
                .font(palette.codeFont)
                .foregroundStyle(palette.textPrimary)
                .textSelection(.enabled)
                .task(id: deferHighlighting ? "streaming" : highlightKey) {
                    guard !deferHighlighting else { return }
                    let rendered = HCSyntaxHighlighter.highlight(code, language: language, isDark: palette.isDark)
                    cachedHighlightKey = highlightKey
                    cachedHighlighted = rendered
                }
        }
    }

    @ViewBuilder
    private func diffLineRow(_ line: String) -> some View {
        let isAdd = line.hasPrefix("+") && !line.hasPrefix("+++")
        let isRemove = line.hasPrefix("-") && !line.hasPrefix("---")
        let isHunk = line.hasPrefix("@@")
        let fg: Color = isAdd
            ? palette.success
            : (isRemove ? palette.danger : (isHunk ? palette.accent : palette.textPrimary))
        let bg: Color = isAdd
            ? palette.success.opacity(palette.isDark ? 0.16 : 0.12)
            : (isRemove ? palette.danger.opacity(palette.isDark ? 0.16 : 0.12) : (isHunk ? palette.accentSoft : .clear))

        Text(line.isEmpty ? " " : line)
            .font(palette.codeFont)
            .foregroundStyle(fg)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(bg))
    }
}

// MARK: - Fused Queued Follow-Ups Panel (1:1 Web `QueuedFollowUpsPanel` Inside Top of Composer)

private struct QueuedFollowUpsPanel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let items: [QueuedFollowUp]

    @State private var isCollapsed = false
    @State private var expandedIds: Set<String> = []
    @State private var editingId: String?
    @State private var editingDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row: "N 条消息已排队，将合并为下一轮" · "收起/展开"
            HStack(spacing: 8) {
                Image(systemName: "text.line.last.and.arrowtriangle.forward")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accent)

                Text("\(items.count) 条消息已排队，将合并为下一轮")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isCollapsed.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(isCollapsed ? "展开" : "收起")
                            .font(.caption2.weight(.medium))
                        Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, isCollapsed ? 9 : 7)

            if !isCollapsed {
                VStack(spacing: 6) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        queuedRow(index: index, item: item)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)

                Text("所有排队消息将在当前回复结束后合并发送")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 9)
            }
        }
        .background(palette.isDark ? Color.white.opacity(0.035) : palette.surface.opacity(0.55))
        .onChange(of: items.map(\.id)) { _, ids in
            if let editingId, !ids.contains(editingId) {
                self.editingId = nil
                editingDraft = ""
            }
        }
    }

    @ViewBuilder
    private func queuedRow(index: Int, item: QueuedFollowUp) -> some View {
        let isActing = store.actingFollowUpIds.contains(item.id)
        let isPromoting = item.deliveryStatus == "promoting"
        let isEditing = editingId == item.id
        let isExpanded = expandedIds.contains(item.id)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                // Numbered index badge
                Text("\(index + 1)")
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .foregroundStyle(palette.accent)
                    .frame(width: 20, height: 20)
                    .background(
                        Circle().fill(palette.accent.opacity(palette.isDark ? 0.22 : 0.14))
                    )
                    .padding(.top, 1)

                if isEditing {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("编辑排队消息…", text: $editingDraft, axis: .vertical)
                            .font(.subheadline)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1 ... 5)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(palette.elevated)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(palette.accent.opacity(0.55), lineWidth: 1)
                                    )
                            )

                        HStack(spacing: 8) {
                            Spacer()
                            Button("取消") {
                                editingId = nil
                                editingDraft = ""
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .buttonStyle(.plain)

                            Button {
                                let nextText = editingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !nextText.isEmpty else { return }
                                editingId = nil
                                editingDraft = ""
                                Task {
                                    _ = await store.actOnFollowUp(
                                        messageId: item.id,
                                        action: .edit,
                                        content: nextText
                                    )
                                }
                            } label: {
                                Text("保存")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.onAccent)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(palette.accent))
                            }
                            .buttonStyle(.plain)
                            .disabled(editingDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isActing)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        if !item.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(item.content)
                                .font(.subheadline)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(isExpanded ? nil : 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        if isExpanded {
                                            expandedIds.remove(item.id)
                                        } else {
                                            expandedIds.insert(item.id)
                                        }
                                    }
                                }
                        }

                        if let attachments = item.attachments, !attachments.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: "photo")
                                    .font(.system(size: 10))
                                Text("\(attachments.count) 张图片")
                                    .font(.caption2)
                            }
                            .foregroundStyle(palette.textMuted)
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        // Immediate Steer pill: "↩ 立即发送"
                        Button {
                            Task {
                                _ = await store.actOnFollowUp(messageId: item.id, action: .steer)
                            }
                        } label: {
                            HStack(spacing: 3) {
                                if isActing || isPromoting {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.uturn.left")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                Text(isPromoting ? "发送中" : "立即发送")
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(palette.accent.opacity(palette.isDark ? 0.18 : 0.12))
                                    .overlay(
                                        Capsule().strokeBorder(palette.accent.opacity(0.35), lineWidth: 0.7)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isActing || isPromoting)
                        .fixedSize(horizontal: true, vertical: false)

                        // Overflow actions menu ("···"): 上移 / 下移 / 编辑 / 删除
                        Menu {
                            Button {
                                Task { _ = await store.actOnFollowUp(messageId: item.id, action: .moveUp) }
                            } label: {
                                Label("上移", systemImage: "arrow.up")
                            }
                            .disabled(index == 0 || isActing || isPromoting)

                            Button {
                                Task { _ = await store.actOnFollowUp(messageId: item.id, action: .moveDown) }
                            } label: {
                                Label("下移", systemImage: "arrow.down")
                            }
                            .disabled(index >= items.count - 1 || isActing || isPromoting)

                            Button {
                                editingDraft = item.content
                                editingId = item.id
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .disabled(isActing || isPromoting)

                            Divider()

                            Button(role: .destructive) {
                                Task { _ = await store.actOnFollowUp(messageId: item.id, action: .cancel) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .disabled(isActing || isPromoting)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: 26, height: 26)
                                .background(
                                    Circle().fill(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                                )
                        }
                        .disabled(isActing || isPromoting)
                        .accessibilityLabel("排队消息操作")
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.isDark ? Color.white.opacity(0.06) : palette.elevated.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.65)
                )
        )
    }
}

// MARK: - Floating Liquid Glass Composer Dock

struct GlassChatComposer: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    var isComposerFocused: FocusState<Bool>.Binding
    var isKeyboardActive: Bool

    @Namespace private var composerActionNS
    @State private var showModelPicker = false
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var sendTapCount = 0
    @State private var voiceDictation = ComposerVoiceDictation()
    #if os(iOS)
    @State private var showCameraPicker = false
    #endif

    private var activeModelLabel: String {
        if let selection = store.activeModelSelection {
            return selection.triggerLabel
        }
        let raw = store.activeModelSummary.model
        if raw.isEmpty { return "自动模型" }
        if let match = store.activeModelOptions.first(where: { $0.model == raw }) {
            return match.displayName
        }
        return raw.components(separatedBy: "/").last ?? raw
    }

    private var remainingImageSlots: Int {
        max(1, 10 - store.composerAttachments.count)
    }

    var body: some View {
        @Bindable var bindableStore = store
        let streaming = store.activeReducer.isStreaming
        let queuedItems = store.activeFollowUps
        let hasText = !store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !store.composerAttachments.isEmpty
        let canSend = hasText || hasAttachments

        let autocompleteTrigger = ComposerAutocompleteTrigger.detect(in: store.composerText)

        VStack(spacing: isKeyboardActive ? 0 : 6) {
            if let replying = store.replyingToMessage {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(palette.accent)
                        .frame(width: 3, height: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(replying.isFromMe ? "引用助手回复" : "引用我的消息")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        Text(replying.content.replacingOccurrences(of: "\n", with: " "))
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button {
                        HCHaptics.light()
                        store.replyingToMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消引用")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                        )
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if voiceDictation.state != .idle {
                HStack(spacing: 10) {
                    if voiceDictation.isRecording {
                        HCLiveAudioWaveform(level: voiceDictation.audioLevel, color: palette.danger)
                        Text("正在录音 · \(voiceDictation.elapsedSeconds)s")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(palette.danger)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(palette.accent)
                        Text("正在转写…")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }

                    if !voiceDictation.activeEngineBadge.isEmpty {
                        Text(voiceDictation.activeEngineBadge)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(palette.surface))
                    }

                    Spacer()

                    Button("取消") {
                        HCHaptics.light()
                        voiceDictation.cancel()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(palette.elevated)
                        .overlay(
                            Capsule().strokeBorder(
                                (voiceDictation.isRecording ? palette.danger : palette.accent).opacity(0.35),
                                lineWidth: 0.8
                            )
                        )
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let autocompleteTrigger {
                ComposerAutocompleteOverlay(trigger: autocompleteTrigger) { replacement, range in
                    var updated = store.composerText
                    if range.lowerBound >= updated.startIndex && range.upperBound <= updated.endIndex {
                        updated.replaceSubrange(range, with: replacement)
                        store.composerText = updated
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(alignment: .leading, spacing: 0) {
                if !queuedItems.isEmpty {
                    QueuedFollowUpsPanel(items: queuedItems)
                    Divider()
                        .overlay(palette.border.opacity(0.45))
                }

                VStack(alignment: .leading, spacing: 8) {
                    ComposerAttachmentPreviewStrip(
                        attachments: store.composerAttachments,
                        onRemove: { id in
                            withAnimation(.easeInOut(duration: 0.18)) {
                                store.removeComposerAttachment(id: id)
                            }
                        }
                    )

                    TextField(
                        streaming ? "输入追问，将加入排队或插队引导…" : "给 HappyClaw 发消息…",
                        text: $bindableStore.composerText,
                        axis: .vertical
                    )
                    .focused(isComposerFocused)
                    .lineLimit(1 ... 5)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .submitLabel(store.appearance.returnKeySendsMessage ? .send : .return)
                    .onSubmit {
                        guard store.appearance.returnKeySendsMessage, canSend && !store.isSending else { return }
                        sendTapCount += 1
                        Task { await store.sendCurrentDraft() }
                    }
                    #if os(iOS)
                    .onChange(of: store.composerText) { oldVal, newVal in
                        // Respect the user's configurable "Return / Send key sends message" preference.
                        // On iOS, vertical TextField turns the keyboard Send button into a trailing "\n"
                        // instead of invoking `.onSubmit`. Intercept a single trailing newline keystroke
                        // (without disturbing multi-line pastes or mid-text edits) when enabled.
                        guard store.appearance.returnKeySendsMessage,
                              !store.isSending,
                              let payload = HCComposerReturnPolicy.extractSendPayload(
                                oldText: oldVal,
                                newText: newVal,
                                hasAttachments: hasAttachments
                              ) else {
                            return
                        }
                        store.composerText = payload
                        sendTapCount += 1
                        Task { await store.sendCurrentDraft() }
                    }
                    #elseif os(macOS)
                    .onKeyPress(.return, phases: .down) { press in
                        // Respect CJK/IME composition (marked text) and Shift/Option/newline preference by yielding
                        // straight to AppKit's native text system so newlines insert at the caret position.
                        if let textInput = NSApp.keyWindow?.firstResponder as? NSTextInputClient,
                           textInput.hasMarkedText() {
                            return .ignored
                        }
                        let isNewlineShortcut = press.modifiers.contains(.shift) || press.modifiers.contains(.option)
                        guard store.appearance.returnKeySendsMessage,
                              !isNewlineShortcut,
                              canSend && !store.isSending else {
                            return .ignored
                        }
                        sendTapCount += 1
                        Task { await store.sendCurrentDraft() }
                        return .handled
                    }
                    #endif
                    .padding(.horizontal, 16)
                    .padding(.top, hasAttachments ? 4 : (queuedItems.isEmpty ? 13 : 10))

                    HStack(spacing: 6) {
                        // Model Selector Liquid Glass Pill -> Maximizes width for full model display name
                        Button {
                            HCHaptics.light()
                            isComposerFocused.wrappedValue = false
                            showModelPicker = true
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.accent)
                                Text(activeModelLabel)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(palette.textMuted)
                            }
                            .padding(.horizontal, toolbarVerticalEdge != nil ? 8 : 10)
                            .padding(.vertical, 7)
                            .background(
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: [
                                                palette.accent.opacity(palette.isDark ? 0.20 : 0.11),
                                                palette.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.65),
                                            ],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            LinearGradient(
                                                colors: [
                                                    Color.white.opacity(palette.isDark ? 0.26 : 0.85),
                                                    palette.accent.opacity(palette.isDark ? 0.42 : 0.30),
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            ),
                                            lineWidth: 0.8
                                        )
                                    )
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(HCTactileButtonStyle(.capsule))
                        .layoutPriority(1)
                        .accessibilityLabel("选择模型：\(activeModelLabel)")

                        if let selection = store.activeModelSelection, !selection.effortSwitchTargets.isEmpty {
                            effortSelectorControl(selection: selection)
                        }

                        Spacer(minLength: 4)

                        HCGlassEffectGroup(spacing: 7) {
                            HStack(spacing: 7) {
                                // Compact Icon-Only Follow-up Mode Menu (Queue vs Steer) to save horizontal space for model name
                                Menu {
                                    Button {
                                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                            store.composerFollowUpMode = .queue
                                        }
                                    } label: {
                                        Label(
                                            store.composerFollowUpMode == .queue ? "排队发送（当前）" : "排队发送",
                                            systemImage: store.composerFollowUpMode == .queue ? "checkmark" : "text.line.last.and.arrowtriangle.forward"
                                        )
                                    }

                                    Button {
                                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                            store.composerFollowUpMode = .steer
                                        }
                                    } label: {
                                        Label(
                                            store.composerFollowUpMode == .steer ? "插队引导（当前）" : "插队引导",
                                            systemImage: store.composerFollowUpMode == .steer ? "checkmark" : "bolt.fill"
                                        )
                                    }
                                } label: {
                                    let isSteer = store.composerFollowUpMode == .steer
                                    Image(systemName: isSteer ? "bolt.fill" : "text.line.last.and.arrowtriangle.forward")
                                        .font(.system(size: 13, weight: .semibold))
                                        .hcSymbolReplace()
                                        .foregroundStyle(isSteer ? palette.accent : palette.textSecondary)
                                        .frame(width: 34, height: 34)
                                        .contentShape(Circle())
                                        .background(
                                            Circle()
                                                .fill(
                                                    isSteer
                                                        ? palette.accent.opacity(palette.isDark ? 0.22 : 0.14)
                                                        : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                                                )
                                                .overlay(
                                                    Circle().strokeBorder(
                                                        isSteer
                                                            ? palette.accent.opacity(0.45)
                                                            : (palette.isDark ? Color.white.opacity(0.18) : palette.border.opacity(0.85)),
                                                        lineWidth: 0.75
                                                    )
                                                )
                                        )
                                }
                                .sensoryFeedback(.selection, trigger: store.composerFollowUpMode)
                                .accessibilityLabel(store.composerFollowUpMode == .steer ? "发送模式：插队引导" : "发送模式：排队发送")

                                // Attachment & File Upload Menu (+)
                                Menu {
                                    Button {
                                        showPhotoPicker = true
                                    } label: {
                                        Label("从相册选择图片", systemImage: "photo.on.rectangle.angled")
                                    }
                                    .disabled(store.composerAttachments.count >= 10)

                                    #if os(iOS)
                                    if CameraImagePickerSheet.isCameraAvailable {
                                        Button {
                                            showCameraPicker = true
                                        } label: {
                                            Label("拍照添加图片", systemImage: "camera")
                                        }
                                        .disabled(store.composerAttachments.count >= 10)
                                    }

                                    if UIPasteboard.general.hasImages {
                                        Button {
                                            if let img = UIPasteboard.general.image,
                                               let data = img.jpegData(compressionQuality: 0.85),
                                               let attachment = ChatImageCodec.makeOutgoingAttachment(from: data, fileName: "clipboard.jpg") {
                                                withAnimation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion)) {
                                                    store.addComposerAttachment(attachment)
                                                }
                                                store.showToast("已粘贴剪贴板图片")
                                            }
                                        } label: {
                                            Label("粘贴剪贴板图片", systemImage: "doc.on.clipboard")
                                        }
                                        .disabled(store.composerAttachments.count >= 10)
                                    }
                                    #endif

                                    #if os(macOS)
                                    Button {
                                        pasteImageFromMacPasteboard()
                                    } label: {
                                        Label("粘贴剪贴板截图/图片", systemImage: "doc.on.clipboard")
                                    }
                                    .disabled(store.composerAttachments.count >= 10)
                                    #endif

                                    Divider()

                                    Button {
                                        showFileImporter = true
                                    } label: {
                                        Label("上传文件到工作区并引用", systemImage: "doc.badge.plus")
                                    }
                                } label: {
                                    Group {
                                        if store.isUploadingFile {
                                            ProgressView()
                                                .controlSize(.small)
                                        } else {
                                            Image(systemName: "plus")
                                                .font(.system(size: 15, weight: .semibold))
                                                .foregroundStyle(palette.textPrimary)
                                        }
                                    }
                                    .frame(width: 34, height: 34)
                                    .contentShape(Circle())
                                    .background(
                                        Circle()
                                            .fill(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                                            .overlay(
                                                Circle().strokeBorder(
                                                    palette.isDark ? Color.white.opacity(0.18) : palette.border.opacity(0.85),
                                                    lineWidth: 0.75
                                                )
                                            )
                                    )
                                }
                                .hcGlassMorphID("composer-plus", in: composerActionNS)
                                .accessibilityLabel("添加图片或上传文件")

                                if !canSend && !streaming || voiceDictation.state != .idle {
                                    Button {
                                        HCHaptics.medium()
                                        voiceDictation.toggle(store: store, currentText: store.composerText) { nextText in
                                            store.composerText = nextText
                                        }
                                    } label: {
                                        Group {
                                            if voiceDictation.isTranscribing {
                                                ProgressView()
                                                    .controlSize(.small)
                                                    .tint(palette.accent)
                                            } else {
                                                Image(systemName: voiceDictation.isRecording ? "stop.fill" : "mic.fill")
                                                    .font(.system(size: voiceDictation.isRecording ? 11 : 14, weight: .semibold))
                                                    .foregroundStyle(voiceDictation.isRecording ? .white : palette.textPrimary)
                                                    .hcSymbolPulse(isActive: voiceDictation.isRecording)
                                            }
                                        }
                                        .frame(width: 34, height: 34)
                                        .contentShape(Circle())
                                        .background(
                                            Circle()
                                                .fill(voiceDictation.isRecording ? palette.danger : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
                                                .overlay(
                                                    Circle().strokeBorder(
                                                        voiceDictation.isRecording ? Color.clear : (palette.isDark ? Color.white.opacity(0.16) : palette.border.opacity(0.8)),
                                                        lineWidth: 0.75
                                                    )
                                                )
                                        )
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .contextMenu {
                                        Section("切换语音识别引擎") {
                                            ForEach(HCVoiceEngine.allCases) { engine in
                                                Button {
                                                    HCHaptics.selection()
                                                    store.voicePreferences.engine = engine
                                                    store.showToast("已切换语音引擎：\(engine.displayName)")
                                                } label: {
                                                    if store.voicePreferences.engine == engine {
                                                        Label(engine.displayName, systemImage: "checkmark")
                                                    } else {
                                                        Label(engine.displayName, systemImage: engine.systemImage)
                                                    }
                                                }
                                            }
                                        }
                                        Divider()
                                        Button {
                                            store.openPlatformDestination(.voiceInput)
                                        } label: {
                                            Label("语音设置与离线模型下载…", systemImage: "slider.horizontal.3")
                                        }
                                    }
                                    .hcGlassMorphID("composer-mic", in: composerActionNS)
                                    .accessibilityLabel(voiceDictation.isRecording ? "停止并转写语音" : "语音输入（长按切换引擎）")
                                }

                                // Primary Action Buttons:
                                // Always allow sending when user has typed text or attached images, even while streaming.
                                if streaming {
                                    Button {
                                        Task { await store.stopActiveSession() }
                                    } label: {
                                        Image(systemName: "stop.fill")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.white)
                                            .frame(width: 34, height: 34)
                                            .contentShape(Circle())
                                            .background(Circle().fill(palette.danger))
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .hcGlassMorphID("composer-stop", in: composerActionNS)
                                    .transition(.scale(scale: 0.78).combined(with: .opacity))
                                    .accessibilityLabel("停止生成")
                                }

                                if !streaming || canSend {
                                    Button {
                                        HCHaptics.medium()
                                        sendTapCount += 1
                                        Task { await store.sendCurrentDraft() }
                                    } label: {
                                        Group {
                                            if store.isSending {
                                                ProgressView()
                                                    .controlSize(.small)
                                                    .tint(palette.onAccent)
                                            } else {
                                                Image(systemName: "arrow.up")
                                                    .font(.system(size: 15, weight: .bold))
                                                    .foregroundStyle(canSend ? palette.onAccent : palette.textMuted)
                                                    .hcSymbolReplace()
                                            }
                                        }
                                        .frame(width: 38, height: 38)
                                        .contentShape(Circle())
                                        .background(
                                            Circle()
                                                .fill(canSend ? palette.accent : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
                                                .overlay(
                                                    Circle().strokeBorder(
                                                        canSend ? Color.clear : (palette.isDark ? Color.white.opacity(0.16) : palette.border.opacity(0.8)),
                                                        lineWidth: 0.75
                                                    )
                                                )
                                        )
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .disabled(!canSend || store.isSending)
                                    #if os(macOS)
                                    .keyboardShortcut(.return, modifiers: .command)
                                    .help("发送消息（⌘↩）")
                                    #endif
                                    .hcGlassMorphID("composer-send", in: composerActionNS)
                                    .transition(.scale(scale: 0.82).combined(with: .opacity))
                                    .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.75), trigger: sendTapCount)
                                    .accessibilityLabel(streaming ? "发送追问消息" : "发送消息")
                                }
                            }
                            .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: streaming)
                            .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: canSend)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 11)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            // Keep container non-interactive so typing inside TextField never triggers Liquid Glass press-bounce distortion.
            .hcConcentricLiquidGlass(radius: .composer, interactive: false)
            #if os(macOS)
            .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
                handleMacImageDrop(providers)
            }
            #endif
            .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: store.composerAttachments.count)
        }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet()
                .presentationDetents([.fraction(0.82), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(32)
                .presentationBackground(.ultraThinMaterial)
                .hcAdaptiveSheetFrame(minWidth: 500, idealWidth: 560, minHeight: 500, idealHeight: 620)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: remainingImageSlots,
            matching: .images
        )
        .onChange(of: voiceDictation.errorMessage) { _, err in
            if let err, !err.isEmpty {
                store.showToast(err)
            }
        }
        .onDisappear {
            voiceDictation.cancel()
        }
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            selectedPhotoItems = []
            Task {
                for item in picked {
                    if let rawData = try? await item.loadTransferable(type: Data.self),
                       let attachment = ChatImageCodec.makeOutgoingAttachment(from: rawData) {
                        store.addComposerAttachment(attachment)
                    }
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showCameraPicker) {
            CameraImagePickerSheet { rawData in
                if let attachment = ChatImageCodec.makeOutgoingAttachment(from: rawData, fileName: "camera.jpg") {
                    store.addComposerAttachment(attachment)
                }
            }
            .ignoresSafeArea()
        }
        #endif
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                Task { @MainActor in
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        let data = try Data(contentsOf: url)
                        let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                        await store.uploadFileToActiveWorkspace(
                            fileName: url.lastPathComponent,
                            data: data,
                            mimeType: mimeType,
                            insertReference: true
                        )
                    } catch {
                        store.chatError = "读取文件失败：\(error.localizedDescription)"
                    }
                }
            case let .failure(error):
                let message = error.localizedDescription
                Task { @MainActor in
                    store.chatError = "选择文件失败：\(message)"
                }
            }
        }
    }

    @ViewBuilder
    private func effortSelectorControl(selection: SessionModelSelectionState) -> some View {
        let targets = selection.effortSwitchTargets
        let currentEffort = targets.first(where: \.isCurrent)?.effort
            ?? selection.effectiveEffort
            ?? targets.first?.effort
            ?? "medium"

        if targets.count > 1 {
            Menu {
                Section("推理思考强度") {
                    ForEach(targets) { target in
                        Button {
                            HCHaptics.selection()
                            Task {
                                await store.applyEffortTarget(target, in: selection)
                            }
                        } label: {
                            if target.isCurrent {
                                Label(ModelEffortLabels.display(for: target.effort), systemImage: "checkmark")
                            } else {
                                Text(ModelEffortLabels.display(for: target.effort))
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    Text(ModelEffortLabels.display(for: currentEffort))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.accent.opacity(0.75))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(palette.accent.opacity(palette.isDark ? 0.22 : 0.13))
                        .overlay(
                            Capsule().strokeBorder(palette.accent.opacity(0.32), lineWidth: 0.75)
                        )
                )
                .contentShape(Capsule())
            }
            .accessibilityLabel("切换思考强度：\(ModelEffortLabels.display(for: currentEffort))")
        } else {
            HStack(spacing: 3) {
                Image(systemName: "brain.head.profile")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                Text(ModelEffortLabels.display(for: currentEffort))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(palette.surface.opacity(0.85))
                    .overlay(
                        Capsule().strokeBorder(palette.border.opacity(0.6), lineWidth: 0.65)
                    )
            )
            .accessibilityLabel("当前模型固定思考强度：\(ModelEffortLabels.display(for: currentEffort))")
        }
    }

    #if os(macOS)
    private func pasteImageFromMacPasteboard() {
        let pb = NSPasteboard.general
        let rawData: Data? = pb.data(forType: .png)
            ?? pb.data(forType: .tiff)
            ?? (pb.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage)?.tiffRepresentation
        guard let rawData,
              let attachment = ChatImageCodec.makeOutgoingAttachment(from: rawData, fileName: "clipboard.png") else {
            store.showToast("剪贴板中没有可用图片")
            return
        }
        withAnimation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion)) {
            store.addComposerAttachment(attachment)
        }
        store.showToast("已粘贴剪贴板图片")
    }

    private func handleMacImageDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    let fileData = try? Data(contentsOf: url)
                    let fileName = url.lastPathComponent
                    Task { @MainActor in
                        guard let fileData,
                              let attachment = ChatImageCodec.makeOutgoingAttachment(from: fileData, fileName: fileName) else { return }
                        store.addComposerAttachment(attachment)
                        store.showToast("已添加拖入图片 \(fileName)")
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        guard let attachment = ChatImageCodec.makeOutgoingAttachment(from: data, fileName: "dropped.png") else { return }
                        store.addComposerAttachment(attachment)
                        store.showToast("已添加拖入图片")
                    }
                }
            }
        }
        return accepted
    }
    #endif
}

// MARK: - Native Adaptive Session Inspector (Trailing Column on iPhone Duo Unfolded / Sheet on Compact)

struct SessionInspectorView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var showModelPicker = false
    @State private var showResetConfirm = false
    @State private var showFileImporter = false
    @State private var fileSearchText = ""

    private var showsDismissButton: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private var currentSubpath: String {
        guard let wsJid = store.selectedWorkspaceJid else { return "" }
        return store.currentFilesSubpath(for: wsJid)
    }

    private var filteredFiles: [WorkspaceFileEntry] {
        let q = fileSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.activeFiles }
        return store.activeFiles.filter {
            $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("上下文窗口") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("当前占用")
                                .font(.subheadline)
                            Spacer()
                            Text(usagePercentText)
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palette.accent)
                        }
                        ProgressView(value: min(1.0, max(0.0, (store.activeContextUsage?.percentage ?? 0) / 100.0)))
                            .tint(palette.accent)
                        HStack {
                            Text("已用 \((store.activeContextUsage?.usedTokens ?? 0).formatted())")
                            Spacer()
                            Text("上限 \((store.activeContextUsage?.contextWindow ?? 200_000).formatted())")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                Section("模型与推理强度") {
                    Button {
                        showModelPicker = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.activeModelSelection?.triggerLabel ?? store.activeModelSummary.model)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                Text(
                                    store.activeModelSelection?.isCustomSelection == true
                                        ? (store.activeModelSelection?.activeConnection?.name ?? store.activeModelSummary.connectionName ?? "自定义连接")
                                        : (store.activeModelSelection?.defaultDescription ?? "跟随工作区默认模型")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            }
                            Spacer()
                            Text("切换")
                                .font(.subheadline)
                                .foregroundStyle(palette.accent)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    if let selection = store.activeModelSelection, !selection.availableEfforts.isEmpty {
                        Picker("推理强度", selection: inspectorEffortBinding(for: selection)) {
                            ForEach(selection.availableEfforts, id: \.self) { effort in
                                Text(ModelEffortLabels.display(for: effort)).tag(effort)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section {
                    if !currentSubpath.isEmpty {
                        Button {
                            let parent = (currentSubpath as NSString).deletingLastPathComponent
                            let target = (parent == "." || parent == "/") ? "" : parent
                            Task { await store.browseWorkspaceFiles(subpath: target) }
                        } label: {
                            Label("返回上级（/\(currentSubpath)）", systemImage: "arrow.turn.up.left")
                                .font(.subheadline)
                                .foregroundStyle(palette.accent)
                        }
                    }

                    if store.isLoadingFiles {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在读取工作区文件…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if filteredFiles.isEmpty {
                        Text(fileSearchText.isEmpty ? "当前目录暂无文件" : "没有匹配「\(fileSearchText)」的文件")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredFiles) { file in
                            fileRow(file)
                        }
                    }

                    Button {
                        showFileImporter = true
                    } label: {
                        Label(
                            store.isUploadingFile ? "正在上传文件…" : "上传文件到当前目录",
                            systemImage: "doc.badge.plus"
                        )
                    }
                    .disabled(store.isUploadingFile)
                } header: {
                    HStack {
                        Text("工作区文件（\(filteredFiles.count)）")
                        Spacer()
                        Button {
                            Task { await store.browseWorkspaceFiles(subpath: currentSubpath) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("刷新文件列表")
                    }
                    .textCase(nil)
                }

                WorkspaceGitReviewSection()

                Section("会话维护与导出") {
                    if !store.activeMessages.isEmpty {
                        ShareLink(
                            item: HCConversationMarkdownExport(
                                title: store.selectedSession?.name ?? "HappyClaw 对话",
                                workspaceName: store.selectedWorkspace?.name ?? "HappyClaw",
                                messages: store.activeMessages
                            ),
                            preview: SharePreview("\(store.selectedSession?.name ?? "HappyClaw 对话").md")
                        ) {
                            Label("导出完整会话为 Markdown", systemImage: "square.and.arrow.up")
                        }
                    }

                    Button(role: .destructive) {
                        showResetConfirm = true
                    } label: {
                        Label("重置当前会话上下文", systemImage: "arrow.counterclockwise")
                    }
                }
            }
            .hcGroupedListStyle()
            .searchable(text: $fileSearchText, prompt: "筛选当前目录文件")
            .navigationTitle("会话检查器")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if showsDismissButton {
                    HCSheetClose {
                        store.inspectorPresented = false
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showModelPicker) {
                ModelPickerSheet()
                    .presentationDetents([.fraction(0.82), .large])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(32)
                    .presentationBackground(.ultraThinMaterial)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                guard case let .success(urls) = result, let fileURL = urls.first else { return }
                let refreshDir = currentSubpath
                Task {
                    let granted = fileURL.startAccessingSecurityScopedResource()
                    defer { if granted { fileURL.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: fileURL) {
                        await store.uploadFileToActiveWorkspace(
                            fileName: fileURL.lastPathComponent,
                            data: data
                        )
                        await store.browseWorkspaceFiles(subpath: refreshDir)
                    }
                }
            }
            .confirmationDialog(
                "重置当前会话上下文？",
                isPresented: $showResetConfirm,
                titleVisibility: .visible
            ) {
                Button("重置上下文", role: .destructive) {
                    Task { await store.clearActiveHistory() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清空当前会话的对话消息与模型上下文。工作区文件和持久记忆会保留。")
            }
        }
    }

    private func fileRow(_ file: WorkspaceFileEntry) -> some View {
        Button {
            if file.isDirectory {
                Task { await store.browseWorkspaceFiles(subpath: file.path) }
            } else {
                store.insertFileReferenceToComposer(file.path)
                if showsDismissButton {
                    store.inspectorPresented = false
                    dismiss()
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: file.isDirectory ? "folder.fill" : "doc.text")
                    .foregroundStyle(file.isDirectory ? palette.accent : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .font(.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let size = file.size, !file.isDirectory {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if file.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                } else {
                    Image(systemName: "at")
                        .font(.caption2)
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !file.isDirectory {
                Button {
                    store.insertFileReferenceToComposer(file.path)
                } label: {
                    Label("引用到对话", systemImage: "at")
                }
                .tint(palette.accent)
            }
        }
        .contextMenu {
            if !file.isDirectory {
                Button {
                    store.insertFileReferenceToComposer(file.path)
                } label: {
                    Label("插入 @\"\(file.path)\" 到输入框", systemImage: "at")
                }
            }
            Button {
                #if os(iOS)
                UIPasteboard.general.string = file.path
                #endif
                store.showToast("已复制路径 \(file.path)")
            } label: {
                Label("复制路径", systemImage: "doc.on.doc")
            }
        }
    }

    private func inspectorEffortBinding(for selection: SessionModelSelectionState) -> Binding<String> {
        let fallback = selection.availableEfforts.first ?? "medium"
        return Binding<String>(
            get: { selection.effectiveEffort ?? fallback },
            set: { next in Task { await store.selectEffort(next) } }
        )
    }

    private var usagePercentText: String {
        guard let pct = store.activeContextUsage?.percentage else { return "—" }
        return String(format: "%.1f%%", pct)
    }
}
