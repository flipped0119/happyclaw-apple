import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

// MARK: - Message Row (Bot isFromMe == true -> Assistant Left; User isFromMe == false -> Right Bubble)

struct ChatMessageRow: View {
    @Environment(\.hcPalette) private var palette
    let message: ChatMessage
    @State private var expandSteps = false

    private var isAssistant: Bool { message.isFromMe }
    private var hasText: Bool { !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        if isAssistant {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    HCBrandMark(size: 22)
                    Text(message.senderName.isEmpty ? "HappyClaw" : message.senderName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                }

                if let steps = message.steps, !steps.isEmpty {
                    StepsTraceDisclosure(steps: steps, isExpanded: $expandSteps)
                }

                if let workflows = message.workflowRuns, !workflows.isEmpty {
                    WorkflowSubagentRunsView(runs: workflows)
                }

                if let attachments = message.attachments, !attachments.isEmpty {
                    MessageAttachmentsView(attachments: attachments, alignTrailing: false)
                }

                if hasText {
                    MarkdownProseText(content: message.content)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.trailing, 12)
        } else {
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 6) {
                    if let attachments = message.attachments, !attachments.isEmpty {
                        MessageAttachmentsView(attachments: attachments, alignTrailing: true)
                    }
                    if hasText {
                        Text(message.content)
                            .font(.body)
                            .foregroundStyle(palette.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(palette.userBubble)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            .strokeBorder(palette.border.opacity(0.7), lineWidth: 0.6)
                                    )
                            )
                    }
                }
            }
        }
    }
}

struct StreamingTurnRow: View {
    @Environment(\.hcPalette) private var palette
    let reducer: StreamTurnReducer
    @State private var expandSteps = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HCBrandMark(size: 22)
                Text("HappyClaw")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                HCStatusBadge("生成中", tone: .accent, showDot: true)
            }

            if !reducer.steps.isEmpty {
                StepsTraceDisclosure(steps: reducer.steps, isExpanded: $expandSteps)
            }

            if !reducer.partialText.isEmpty {
                MarkdownProseText(content: reducer.partialText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 12)
    }
}

private struct StepsTraceDisclosure: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let steps: [StreamingStep]
    @Binding var isExpanded: Bool

    private var taskSteps: [StreamingStep] {
        steps.filter { $0.kind == .task }
    }

    private var questionSteps: [StepQuestion] {
        steps.compactMap(\.questions).flatMap { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        Text("已执行 \(steps.count) 步推理与工具调用")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.textMuted)
                    }
                }
                .buttonStyle(.plain)

                if isExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(steps.filter { $0.kind != .task }) { step in
                            let stepTitle = step.title ?? step.toolName ?? step.skillName ?? (step.kind == .thinking ? "思考过程" : "工具执行")
                            let stepDetail = step.summary ?? step.text ?? step.resultPreview
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: step.kind == .thinking ? "brain" : "wrench.and.screwdriver")
                                    .font(.caption2)
                                    .foregroundStyle(step.status == .running ? palette.accent : palette.textMuted)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(stepTitle)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    if let detail = stepDetail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption2)
                                            .foregroundStyle(palette.textMuted)
                                            .lineLimit(3)
                                    }
                                }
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
                        return HCTaskItem(
                            id: step.id,
                            title: step.title ?? "子代理任务 #\(idx + 1)",
                            subtitle: step.summary,
                            footnote: step.taskId,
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
                let badge: String? = run.agentCount.map { "\($0) 子代理" }
                return HCTaskItem(
                    id: run.id,
                    title: run.workflowName ?? "Subagent Workflow",
                    subtitle: run.summary,
                    badge: badge,
                    status: status,
                    details: details
                )
            }
        )
    }
}

private struct MarkdownProseText: View {
    @Environment(\.hcPalette) private var palette
    let content: String

    private enum MarkdownBlock: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case bullet(id: Int, text: String)
        case numbered(id: Int, index: String, text: String)
        case codeBlock(id: Int, language: String, code: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .bullet(let id, _),
                 .numbered(let id, _, _),
                 .codeBlock(let id, _, _),
                 .paragraph(let id, _):
                return id
            }
        }
    }

    private var blocks: [MarkdownBlock] {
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

            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed[..<dotIdx].allSatisfy(\.isNumber),
               trimmed.index(after: dotIdx) < trimmed.endIndex,
               trimmed[trimmed.index(after: dotIdx)] == " " {
                let num = String(trimmed[..<dotIdx])
                let rest = String(trimmed[trimmed.index(dotIdx, offsetBy: 2)...])
                result.append(.numbered(id: nextId, index: num, text: rest))
                nextId += 1
                i += 1
                continue
            }

            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let peek = lines[i].trimmingCharacters(in: .whitespaces)
                if peek.isEmpty || peek.hasPrefix("# ") || peek.hasPrefix("## ") || peek.hasPrefix("### ") ||
                    peek.hasPrefix("- ") || peek.hasPrefix("* ") || peek.hasPrefix("• ") || peek.hasPrefix("```") {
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
                case .codeBlock(_, let language, let code):
                    VStack(alignment: .leading, spacing: 6) {
                        if !language.isEmpty {
                            Text(language)
                                .font(.caption2.weight(.semibold).monospaced())
                                .foregroundStyle(palette.textMuted)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(palette.textPrimary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.7)
                            )
                    )
                case .paragraph(_, let text):
                    inlineText(text)
                        .font(palette.proseFont(size: 16))
                        .foregroundStyle(palette.textPrimary)
                        .lineSpacing(4.5)
                }
            }
        }
        .textSelection(.enabled)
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

// MARK: - Floating Liquid Glass Composer Dock

struct GlassChatComposer: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    @State private var showModelPicker = false
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    #if os(iOS)
    @State private var showCameraPicker = false
    #endif

    private var activeModelLabel: String {
        if let selection = store.activeModelSelection {
            let title = selection.triggerLabel
            return title.count > 16 ? String(title.prefix(15)) + "…" : title
        }
        let raw = store.activeModelSummary.model
        if raw.isEmpty { return "自动模型" }
        if let match = store.activeModelOptions.first(where: { $0.model == raw }) {
            let title = match.displayName
            return title.count > 16 ? String(title.prefix(15)) + "…" : title
        }
        let cleaned = raw.components(separatedBy: "/").last ?? raw
        return cleaned.count > 16 ? String(cleaned.prefix(15)) + "…" : cleaned
    }

    private var remainingImageSlots: Int {
        max(1, 10 - store.composerAttachments.count)
    }

    var body: some View {
        @Bindable var bindableStore = store
        let streaming = store.activeReducer.isStreaming
        let hasText = !store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !store.composerAttachments.isEmpty
        let canSend = hasText || hasAttachments

        VStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 8) {
                ComposerAttachmentPreviewStrip(
                    attachments: store.composerAttachments,
                    onRemove: { id in
                        withAnimation(.easeInOut(duration: 0.18)) {
                            store.removeComposerAttachment(id: id)
                        }
                    }
                )

                TextField("给 HappyClaw 发消息…", text: $bindableStore.composerText, axis: .vertical)
                    .lineLimit(1 ... 5)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 16)
                    .padding(.top, hasAttachments ? 4 : 13)

                HStack(spacing: 8) {
                    // Model Selector Pill -> Opens 1:1 Web ModelPickerSheet
                    Button {
                        showModelPicker = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                                .font(.caption2.weight(.semibold))
                            Text(activeModelLabel)
                                .lineLimit(1)
                            if let effort = store.activeModelSelection?.effectiveEffort, !effort.isEmpty {
                                Text("· \(ModelEffortLabels.display(for: effort))")
                                    .font(.caption2.weight(.medium))
                                    .opacity(0.85)
                            }
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .opacity(0.75)
                        }
                        .hcGlassPillToggle(isActive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("选择模型")

                    // Only show follow-up mode picker while streaming; defaults to `.queue` and resets after send.
                    if streaming {
                        Menu {
                            Button {
                                store.composerFollowUpMode = .queue
                            } label: {
                                Label("排队发送（默认 · 当前轮结束后执行）", systemImage: "text.line.last.and.arrowtriangle.forward")
                            }
                            Button {
                                store.composerFollowUpMode = .steer
                            } label: {
                                Label("本次插队引导（立即中断并切入）", systemImage: "bolt.fill")
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: store.composerFollowUpMode == .steer ? "bolt.fill" : "text.line.last.and.arrowtriangle.forward")
                                    .font(.caption2.weight(.semibold))
                                Text(store.composerFollowUpMode == .steer ? "本次插队" : "排队")
                                    .lineLimit(1)
                            }
                            .hcGlassPillToggle(isActive: store.composerFollowUpMode == .steer)
                        }
                        .accessibilityLabel("切换流式追问方式")
                    }

                    Spacer(minLength: 4)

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
                        #endif

                        Divider()

                        Button {
                            showFileImporter = true
                        } label: {
                            Label("上传文件到工作区", systemImage: "doc.badge.plus")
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
                    .accessibilityLabel("添加图片或上传文件")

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
                                .background(Circle().fill(palette.danger))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("停止生成")
                    }

                    if !streaming || canSend {
                        Button {
                            Task { await store.sendCurrentDraft() }
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(canSend ? palette.onAccent : palette.textMuted)
                                .frame(width: 34, height: 34)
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
                        .buttonStyle(.plain)
                        .disabled(!canSend || store.isSending)
                        .accessibilityLabel(streaming ? "发送追问消息" : "发送消息")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 11)
            }
            // Keep container non-interactive so typing inside TextField never triggers Liquid Glass press-bounce distortion.
            .hcConcentricLiquidGlass(radius: .composer, interactive: false)

            Text("回答由 HappyClaw AI 生成，仅供参考")
                .font(.caption2)
                .foregroundStyle(palette.textMuted.opacity(0.75))
        }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: remainingImageSlots,
            matching: .images
        )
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
                            mimeType: mimeType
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
}

// MARK: - Adaptive Session Inspector (Trailing Column on Regular Width / Sheet on Compact Width)

struct SessionInspectorView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var showModelPicker = false
    @State private var showResetConfirm = false

    private var showsDismissButton: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Context Usage
                    VStack(alignment: .leading, spacing: 10) {
                        HCSectionHeader("上下文窗口", trailing: usagePercentText)
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: min(1.0, max(0.0, (store.activeContextUsage?.percentage ?? 0) / 100.0)))
                                .tint(palette.accent)
                            HStack {
                                Text("已使用 \(store.activeContextUsage?.usedTokens ?? 0) tokens")
                                Spacer()
                                Text("上限 \(store.activeContextUsage?.contextWindow ?? 200_000)")
                            }
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                        }
                        .padding(14)
                        .hcPaperCard()
                    }

                    // Model & Reasoning Effort
                    VStack(alignment: .leading, spacing: 10) {
                        HCSectionHeader(
                            "模型与推理强度",
                            trailing: store.activeModelSelection?.effectiveEffort.map { ModelEffortLabels.display(for: $0) }
                        )

                        Button {
                            showModelPicker = true
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(store.activeModelSelection?.triggerLabel ?? store.activeModelSummary.model)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    Text(
                                        store.activeModelSelection?.isCustomSelection == true
                                            ? (store.activeModelSelection?.activeConnection?.name ?? store.activeModelSummary.connectionName ?? "自定义连接")
                                            : (store.activeModelSelection?.defaultDescription ?? "跟随工作区默认模型")
                                    )
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                                    .lineLimit(2)
                                }
                                Spacer()
                                Text("切换")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accent)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.textMuted)
                            }
                            .padding(13)
                            .hcPaperCard(cornerRadius: 14)
                        }
                        .buttonStyle(.plain)

                        if let selection = store.activeModelSelection, !selection.availableEfforts.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(selection.availableEfforts, id: \.self) { effort in
                                    let isSelected = selection.effectiveEffort == effort
                                    Button {
                                        Task { await store.selectEffort(effort) }
                                    } label: {
                                        Text(ModelEffortLabels.display(for: effort))
                                            .font(.caption.weight(isSelected ? .semibold : .medium))
                                            .foregroundStyle(isSelected ? palette.onAccent : palette.textPrimary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 7)
                                            .background(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .fill(isSelected ? palette.accent : palette.elevated)
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                            .strokeBorder(
                                                                isSelected ? Color.clear : palette.border.opacity(0.75),
                                                                lineWidth: 0.7
                                                            )
                                                    )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // Workspace Files
                    VStack(alignment: .leading, spacing: 10) {
                        HCSectionHeader("工作区文件", trailing: "\(store.activeFiles.count) 项")
                        VStack(spacing: 0) {
                            if store.activeFiles.isEmpty {
                                Text("工作区暂无文件，可在对话输入框点击 + 上传")
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(14)
                            } else {
                                ForEach(store.activeFiles) { file in
                                    HStack(spacing: 10) {
                                        Image(systemName: file.isDirectory ? "folder.fill" : "doc.text")
                                            .foregroundStyle(file.isDirectory ? palette.accent : palette.textSecondary)
                                        Text(file.name)
                                            .font(.subheadline)
                                            .foregroundStyle(palette.textPrimary)
                                        Spacer()
                                        if let size = file.size {
                                            Text("\(size) B")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(palette.textMuted)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    if file.id != store.activeFiles.last?.id {
                                        Divider().padding(.leading, 40)
                                    }
                                }
                            }
                        }
                        .hcPaperCard()
                    }

                    // Session Maintenance Actions
                    VStack(alignment: .leading, spacing: 10) {
                        HCSectionHeader("会话维护")
                        Button(role: .destructive) {
                            showResetConfirm = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.counterclockwise.circle")
                                    .foregroundStyle(palette.danger)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("重置当前会话上下文")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(palette.danger)
                                    Text("清空当前对话历史与模型上下文，不会删除工作区文件与记忆")
                                        .font(.caption2)
                                        .foregroundStyle(palette.textMuted)
                                }
                                Spacer()
                            }
                            .padding(13)
                            .hcPaperCard(cornerRadius: 14)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("会话检查器")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if showsDismissButton {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            store.inspectorPresented = false
                            dismiss()
                        }
                    }
                }
            }
            .sheet(isPresented: $showModelPicker) {
                ModelPickerSheet()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .alert("重置当前会话上下文？", isPresented: $showResetConfirm) {
                Button("取消", role: .cancel) {}
                Button("重置上下文", role: .destructive) {
                    Task { await store.clearActiveHistory() }
                }
            } message: {
                Text("将清空当前会话的对话消息与模型上下文。工作区文件和持久记忆会保留。")
            }
        }
    }

    private var usagePercentText: String {
        guard let pct = store.activeContextUsage?.percentage else { return "—" }
        return String(format: "%.1f%%", pct)
    }
}
