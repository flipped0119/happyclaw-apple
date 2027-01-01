import PhotosUI
import HappyClawChatUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport


// MARK: - Message Row (Bot isFromMe == true -> Assistant Left; User isFromMe == false -> Right Bubble)

struct ChatMessageRow: View {
    @Environment(\.openURL) private var openURLEnv
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene: SceneSession?
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowPin) private var rowPin
    #if DEBUG
    @Environment(\.renderProbeScope) private var probeScope
    #endif
    let message: ChatMessage
    /// Store-derived values this row shows; the store itself is read only by actions.
    let state: ChatMessageRowState
    /// Set when a long reply is drawn as several rows; this row draws only its part.
    var part: ChatMessageTextPart? = nil
    /// Stable view/state identity across optimistic → server replacement (`ChatRowKeys`).
    var rowKey: String? = nil
    @Environment(\.chatRowActionHandler) private var actionHandler
    @Environment(\.chatRowUIState) private var rowUI
    @State private var copied = false
    @State private var localUserBubbleExpanded = false
    @State private var isHovered = false

    private var resolvedRowScope: String { rowKey ?? message.sendKey }

    /// Kept at list scope by stable `rowKey` (`sendKey`), so optimistic → server replacement
    /// and cell recycling preserve the bubble's fold state and measured height.
    private var userBubbleExpanded: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: resolvedRowScope, part: "userBubble", fallback: $localUserBubbleExpanded)
    }

    private var strippedMessageContent: String {
        HCMessageImagePlaceholderStripper.displayContent(for: message)
    }

    private var bodyPresentation: BodyPresentation {
        Self.bodyPresentation(
            strippedMessageContent: strippedMessageContent,
            attachments: message.attachments,
            part: part
        )
    }

    private var renderedBodyText: String { bodyPresentation.renderedBodyText }

    private var presentedText: String {
        let base = strippedMessageContent
        guard message.isWorkItemInputReport else { return base }
        let body = HCWorkItemReportCardPolicy.extractMetadataAndBody(from: base).body
        return body.contains { !$0.isWhitespace } ? body : base
    }

    private var presentedMessage: ChatMessage {
        let text = presentedText
        guard text != message.content else { return message }
        return message.with { $0.content = text }
    }

    private func request(_ kind: ChatRowAction.Kind) {
        let payload: ChatMessage = switch kind {
        case .selectText, .shareCard: presentedMessage
        default: message
        }
        actionHandler?.perform(ChatRowAction(message: payload, kind: kind))
    }

    private func preview(_ target: WorkspaceReviewTarget?) {
        if let target { request(.previewFile(target)) }
    }

    /// macOS shows the per-message action strip on hover only (#189); touch platforms keep it.
    private var showsHoverActions: Bool {
        HCMessageActionVisibility.isVisible(hoverOnly: HCMessageActionVisibility.hoverOnlyPlatform, isHovered: isHovered, isFeedbackActive: copied)
    }

    private var isAssistant: Bool { message.isFromMe }
    /// The reply's header (badges, trace, attachments) goes on its first row only.
    private var showsHeader: Bool { part?.isFirst ?? true }
    /// The action strip goes on its last row only.
    private var showsFooter: Bool { part?.isLast ?? true }
    private var hasFileAttachments: Bool { message.attachments?.contains(where: \.isFile) == true }
    private var hasVisibleText: Bool { bodyPresentation.hasVisibleMessageText }
    private var hasTraceAvailable: Bool {
        if let steps = message.steps, !steps.isEmpty {
            let visibleSteps = StreamingTurnRow.filteringWorkflowDuplicateTasks(
                from: steps,
                workflowRuns: message.workflowRuns ?? []
            )
            if !visibleSteps.isEmpty { return true }
        }
        return (message.hasTrace == true) && !(message.turnId?.isEmpty ?? true)
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.chatMessageRow, scope: probeScope)
        #endif
        VStack(spacing: 12) {
            if showsHeader, let dayLabel = state.dayDividerLabel {
                Text(dayLabel)
                    .hcFont(.micro, weight: .semibold)
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(palette.surface.opacity(palette.isDark ? 0.72 : 0.85))
                            .overlay(Capsule().strokeBorder(palette.border.opacity(0.45), lineWidth: 0.5))
                    )
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("chat-day-divider-\(dayLabel)")
            }
            messageContent
        }
            .onHover { hovering in
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) { isHovered = hovering }
            }
            #if os(iOS)
            .hcSwipeLeftToQuote(enabled: hasVisibleText) {
                quoteMessageIntoComposer()
            }
            #endif
            .environment(\.openURL, OpenURLAction { url in
                switch WorkspacePath.linkTarget(url, root: (scene?.selectedWorkspace ?? store.selectedWorkspace)?.customCwd) {
                case .workspace(let path):
                    preview(scene?.reviewTarget(path: path) ?? store.reviewTarget(path: path))
                    return .handled
                case .unmapped:
                    store.showToast("App 只能打开工作区内的文件，这个链接是宿主机上的绝对路径")
                    return .handled
                case nil:
                    return openWebLink(url)
                }
            })
            .environment(\.chatRowStateScope, resolvedRowScope)
    }

    private var moreMenu: some View {
        Menu { messageActions } label: {
            Image(systemName: "ellipsis")
                .hcFont(.caption, weight: .medium)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                .foregroundStyle(palette.textMuted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("消息更多操作")
    }
    @ViewBuilder private var messageActions: some View {
        if hasVisibleText {
            Button("分享回复", systemImage: "square.and.arrow.up") { request(.shareCard(MessageShareCardContext(store: store, scene: scene))) }
            Button("复制全文", systemImage: "doc.on.doc") { copyMessageText(presentedText) }
            Button("自由选择文本", systemImage: "selection.pin.in.out") { request(.selectText) }
            Button("引用并追问", systemImage: "quote.bubble") { quoteMessageIntoComposer() }
            let menuMeta = ChatMessageMenuMetadataCache.shared.metadata(for: presentedText) {
                Self.menuFileReferences(in: $0)
            }
            if !menuMeta.webLinks.isEmpty {
                Section("链接") {
                    ForEach(menuMeta.webLinks, id: \.absoluteString) { url in
                        Menu(HCLinkPolicy.shortTitle(url)) {
                            Button("打开", systemImage: "safari") { openLinkFromMenu(url) }
                            Button("在浏览器中打开", systemImage: "arrow.up.forward.app") { openURLOutside(url) }
                            Button("复制链接", systemImage: "link") { copyMessageText(url.absoluteString) }
                            ShareLink(item: url) { Label("分享链接", systemImage: "square.and.arrow.up") }
                        }
                    }
                }
            }
            if !menuMeta.fileRefs.isEmpty {
                Section("文件") {
                    ForEach(menuMeta.fileRefs, id: \.self) { path in
                        Button {
                            preview(scene?.reviewTarget(path: path) ?? store.reviewTarget(path: path))
                        } label: {
                            Label(path, systemImage: "doc.text.magnifyingglass")
                        }
                    }
                }
            }
        }
        if state.canDelete {
            Button("删除消息", systemImage: "trash", role: .destructive) { request(.confirmDelete) }
                .disabled(state.deleteBusy)
        }
    }

    @ViewBuilder private var messageContent: some View {
        if let systemDisplay = message.systemMessagePresentation {
            systemMarkerView(systemDisplay)
        } else if isAssistant {
            // Claude / ChatGPT minimalist prose layout: zero repetitive avatar header bar,
            // generous readable typography, and a quiet subtle micro-action row underneath.
            VStack(alignment: .leading, spacing: 8) {
                if showsHeader {
                    if message.isInterruptedPartial && state.interruptedError == nil {
                        HCStatusBadge("已中断", tone: .warning)
                    }
                    if let error = state.interruptedError {
                        VStack(alignment: .leading) {
                            Label("已中断 / 出错：\(error)", systemImage: "exclamationmark.circle")
                                .font(.caption).foregroundStyle(palette.danger)
                            Button("重试上一条消息") { Task { if let scene { await scene.retryInterruptedReply(message) } else { await store.retryInterruptedReply(message) } } }
                                .frame(minHeight: 44).disabled(state.retryDisabled)
                        }
                    }
                    if hasTraceAvailable {
                        MessageTurnTraceDisclosure(message: message)
                    }

                    if let workflows = message.workflowRuns, !workflows.isEmpty {
                        WorkflowSubagentRunsView(runs: workflows)
                    }

                    if let attachments = message.attachments {
                        if attachments.contains(where: \.isImage) {
                            MessageAttachmentsView(chatJid: message.chatJid, messageId: message.id, attachments: attachments, alignTrailing: false)
                        }
                        if hasFileAttachments {
                            MessageFileAttachmentsView(message: message, attachments: attachments, alignTrailing: false)
                        }
                        if (attachments.contains(where: \.isImage) || hasFileAttachments), !hasVisibleText, state.canDelete {
                            HStack { moreMenu; Spacer(minLength: 0) }.padding(.leading, -12)
                        }
                    }
                }

                if bodyPresentation.showsCodeChunk, let codeChunk = part?.part.code {
                    ChatCodeChunkView(messageId: message.id, content: strippedMessageContent, chunk: codeChunk, code: renderedBodyText)
                        .environment(\.hcNativeProseRow, true)
                        .contextMenu { messageActions }
                }
                if bodyPresentation.showsProseBody {
                    assistantProseView
                }
                // Subtle Claude/ChatGPT-style quiet action strip under settled assistant replies (44pt hit targets)
                if hasVisibleText, showsFooter {
                        HStack(spacing: 0) {
                            Button {
                                copyMessageText(presentedText)
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    copied = true
                                }
                                store.taskScope.spawn {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    guard !Task.isCancelled else { return }
                                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                        copied = false
                                    }
                                }
                            } label: {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                    .hcFont(.caption, weight: .medium)
                                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                                    .foregroundStyle(copied ? palette.success : palette.textMuted)
                                    .hcSymbolReplace()
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(copied ? "已复制" : "复制回复")

                            Button {
                                HCHaptics.light()
                                request(.selectText)
                            } label: {
                                Image(systemName: "text.cursor")
                                    .hcFont(.caption, weight: .medium)
                                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                                    .foregroundStyle(palette.textMuted)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("自由选择文本")

                            Button {
                                HCHaptics.light()
                                request(.shareCard(MessageShareCardContext(store: store, scene: scene)))
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .hcFont(.caption, weight: .medium)
                                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                                    .foregroundStyle(palette.textMuted)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("分享为图片卡片")

                            Button {
                                quoteMessageIntoComposer()
                            } label: {
                                Image(systemName: "arrowshape.turn.up.left")
                                    .hcFont(.caption, weight: .medium)
                                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                                    .foregroundStyle(palette.textMuted)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("引用并追问")

                            moreMenu

                            Spacer(minLength: 0)
                        }
                        // 44 pt hit areas without growing the row: glyphs stay where the 36x32 frames had them.
                        .padding(.vertical, -6)
                        .padding(.leading, -12)
                        .opacity(showsHoverActions ? 1 : 0)
                        .allowsHitTesting(showsHoverActions)
                        .accessibilityHidden(!showsHoverActions)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Part rows sit one block gap below the previous part (the list spaces rows by 16 pt,
            // a reply's blocks by 10 pt); a code chunk continuing a block closes the gap entirely.
            .padding(.top, ChatMessageRow.partTopInset(part))
        } else if message.isWorkItemInputReport {
            workItemReportRow
        } else {
            // The menu sits beside the bubble's last line instead of floating above it, where it
            // read as a stray typing indicator and pushed every user message 50 pt down.
            HStack(alignment: .bottom, spacing: 0) {
                Spacer(minLength: 0)
                moreMenu
                    .opacity(showsHoverActions ? 1 : 0)
                    .allowsHitTesting(showsHoverActions)
                    .accessibilityHidden(!showsHoverActions)
                VStack(alignment: .trailing, spacing: 6) {
                    if let pending = state.pending {
                        HStack {
                            switch pending {
                            case .sending:
                                DelayedSendingIndicator()
                            case .blocked(let headID):
                                Label("被前面的失败消息阻塞", systemImage: "pause.circle").foregroundStyle(palette.warning)
                                Button("重试队首") { Task { if let scene { await scene.retryPendingMessage(headID) } else { await store.retryPendingMessage(headID) } } }
                                    .disabled(state.retryDisabled).frame(minHeight: 44)
                                Button("删除队首") { store.discardPendingMessage(headID) }.frame(minHeight: 44)
                                Button("取消") { store.discardPendingMessage(message.id) }.frame(minHeight: 44)
                            case .waitingAutoRetry:
                                ProgressView().controlSize(.small)
                                Text("等待重试…").font(.caption).foregroundStyle(palette.textSecondary)
                                Button("立即重试") { Task { if let scene { await scene.retryPendingMessage(message.id) } else { await store.retryPendingMessage(message.id) } } }
                                    .disabled(state.retryDisabled).frame(minHeight: 44)
                                Button("取消") { store.discardPendingMessage(message.id) }.frame(minHeight: 44)
                            case .failed:
                                Label("发送失败", systemImage: "exclamationmark.circle").foregroundStyle(palette.danger)
                                Button("重试") { Task { if let scene { await scene.retryPendingMessage(message.id) } else { await store.retryPendingMessage(message.id) } } }
                                    .disabled(state.retryDisabled).frame(minHeight: 44)
                                Button("编辑") { if let scene { scene.editPendingMessage(message.id) } else { store.editPendingMessage(message.id) } }.frame(minHeight: 44)
                                Button("删除") { store.discardPendingMessage(message.id) }.frame(minHeight: 44)
                            }
                        }
                        if let error = state.pendingError { Text(error).font(.caption).foregroundStyle(palette.danger) }
                    }
                    if let attachments = message.attachments, attachments.contains(where: \.isImage) {
                        MessageAttachmentsView(
                            chatJid: message.chatJid,
                            messageId: message.id,
                            attachments: attachments,
                            alignTrailing: true
                        )
                    }
                    if let attachments = message.attachments, hasFileAttachments {
                        MessageFileAttachmentsView(message: message, attachments: attachments, alignTrailing: true)
                    }
                    if hasVisibleText {
                        let userText = strippedMessageContent
                        let foldable = HCUserBubbleFoldPolicy.shouldFold(userText)
                        let isUserBubbleExpanded = userBubbleExpanded.wrappedValue
                        VStack(alignment: .leading, spacing: 6) {
                            Text(userText)
                                .font(.body)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(foldable && !isUserBubbleExpanded ? HCUserBubbleFoldPolicy.foldedLineLimit : nil)
                                .modifier(HCUserBubbleScrollAwareSelection())

                            if foldable {
                                Button {
                                    HCHaptics.light()
                                    rowPin?.hold()
                                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                        userBubbleExpanded.wrappedValue.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(isUserBubbleExpanded ? "收起" : "展开全部（\(userText.count) 字）")
                                            .font(.caption.weight(.semibold))
                                        Image(systemName: isUserBubbleExpanded ? "chevron.up" : "chevron.down")
                                            .hcScaledFont(size: 10, weight: .bold)
                                    }
                                    .foregroundStyle(palette.accent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(palette.userBubble)
                        )
                        .contextMenu { messageActions }
                        // VoiceOver's Headings rotor jumps prompt to prompt (Hermex).
                        .accessibilityAddTraits(.isHeader)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func systemMarkerView(_ presentation: ChatMessage.SystemMessagePresentation) -> some View {
        switch presentation.style {
        case .divider:
            HStack(spacing: 10) {
                Rectangle()
                    .fill(palette.border.opacity(0.65))
                    .frame(height: 0.7)
                Text(presentation.text)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Rectangle()
                    .fill(palette.border.opacity(0.65))
                    .frame(height: 0.7)
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
        case .error:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                Text(presentation.text)
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.danger.opacity(0.10))
            )
            .accessibilityElement(children: .combine)
        }
    }

    private var workItemReportRow: some View {
        HStack(alignment: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if let attachments = message.attachments {
                    if attachments.contains(where: \.isImage) {
                        MessageAttachmentsView(chatJid: message.chatJid, messageId: message.id, attachments: attachments, alignTrailing: false)
                    }
                    if hasFileAttachments {
                        MessageFileAttachmentsView(message: message, attachments: attachments, alignTrailing: false)
                    }
                }
                if hasVisibleText {
                    proseWithMenu(WorkItemReportCardView(
                        content: strippedMessageContent, chatJid: message.chatJid,
                        rowKey: resolvedRowScope, browserURL: state.browserURL
                    ))
                }
            }
            moreMenu
                .opacity(showsHoverActions ? 1 : 0)
                .allowsHitTesting(showsHoverActions)
                .accessibilityHidden(!showsHoverActions)
            Spacer(minLength: 0)
        }
    }

    private var assistantProseView: some View {
        let base = MarkdownProseText(content: renderedBodyText, browserURL: state.browserURL, foldPart: part?.index)
            .environment(\.markdownImageSessionKey, message.chatJid)
            .environment(\.hcNativeProseRow, true)
            .frame(maxWidth: .infinity, alignment: .leading)
        return proseWithMenu(base)
    }

    @ViewBuilder
    private func proseWithMenu(_ base: some View) -> some View {
        #if canImport(UIKit)
        if HCNativeProse.isEnabled(isStreaming: false, exportMode: false, chatRow: true),
           let actionHandler {
            // Native UIKit `UIContextMenuInteraction` inside `HCNativeProseUIView` / `HCNativeTableUIView` /
            // `HCNativeAttributedText` anchors the menu at the touch point with zero giant-message lift or
            // raw-Markdown preview morph, while leaving image `.contextMenu` gestures uncontested.
            // Pure descriptor + stable reference dispatcher (`Equatable`) avoids closure environment churn.
            base
                .environment(\.chatMessageContextMenuProvider, makeNativeContextMenuProvider(dispatcher: actionHandler))
        } else {
            base.contextMenu { messageActions }
        }
        #else
        base.contextMenu { messageActions }
        #endif
    }

    #if canImport(UIKit)
    private func makeNativeContextMenuProvider(
        dispatcher: any ChatMessageContextMenuDispatcher
    ) -> ChatMessageContextMenuProvider {
        ChatMessageContextMenuProvider(
            descriptor: ChatMessageContextMenuDescriptor(
                messageId: message.id,
                chatJid: message.chatJid,
                content: presentedText,
                hasVisibleText: hasVisibleText,
                canDelete: state.canDelete,
                deleteBusy: state.deleteBusy
            ),
            dispatcher: dispatcher
        )
    }
    #endif

    /// Workspace file references shown in the message's "文件" menu section: excludes paths
    /// already rendered inline as Markdown images so image galleries never crowd out code/doc links.
    nonisolated static func menuFileReferences(in content: String) -> [String] {
        ChatMessageContextMenuProvider.menuFileReferences(in: content)
    }

    /// http(s) in the in-app browser (Mac: the default browser); mail/phone to the system;
    /// any other scheme from model output is refused.
    private func openWebLink(_ url: URL) -> OpenURLAction.Result {
        switch HCLinkPolicy.action(for: url) {
        case .inApp(let url):
            if HCPlatform.isMac || scene == nil { return .systemAction(url) }
            scene?.presentedWebPage = HCWebPage(url: url)
            return .handled
        case .system(let url):
            return .systemAction(url)
        case .refuse:
            store.showToast("出于安全考虑，不打开这种链接")
            return .discarded
        }
    }

    private func openLinkFromMenu(_ url: URL) {
        Self.openLinkFromMenu(url, scene: scene, store: store, openURL: openURLEnv)
    }

    private static func openLinkFromMenu(_ url: URL, scene: SceneSession?, store: AppStore, openURL: OpenURLAction) {
        switch HCLinkPolicy.action(for: url) {
        case .inApp(let target):
            if HCPlatform.isMac || scene == nil {
                openURL(target)
            } else {
                scene?.presentedWebPage = HCWebPage(url: target)
            }
        case .system(let target):
            openURL(target)
        case .refuse:
            store.showToast("出于安全考虑，不打开这种链接")
        }
    }

    private func openURLOutside(_ url: URL) {
        guard case .inApp = HCLinkPolicy.action(for: url) else { return }
        openURLEnv(url)
    }

    private func copyMessageText(_ text: String) {
        HCClipboard.copy(text)
        HCHaptics.success()
        store.showToast("已复制到剪贴板")
    }

    private func quoteMessageIntoComposer() {
        let message = presentedMessage
        HCHaptics.selection()
        if let scene { scene.replyingToMessage = message } else { store.replyingToMessage = message }
        store.focusComposerTrigger &+= 1
    }
}

#if os(iOS)
/// Telegram-style horizontal-only swipe-left-to-quote gesture on iOS.
/// Only engages when horizontal leftward motion dominates (`abs(dx) > abs(dy) * 2.0 && dx < -8`)
/// and neither an enclosing list scroll nor a nested horizontal scroller owns the touch, so
/// vertical 120Hz scrolling, tables/code scrollers, and iOS edge-back swipes stay unaffected.
///
/// The row's sideways offset goes back to 0 in `settle()`, which `HCSwipeToQuotePan` calls after every
/// touch sequence, also a cancelled one (the list took over the touch, the row was reconfigured
/// mid-stream): an offset left set leaves a whole reply shifted left with its edges cut off
/// (TestFlight 0.4.1 (250)).
private struct HCSwipeLeftToQuoteModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let enabled: Bool
    let onQuote: () -> Void

    /// How far the row is drawn to the left by the swipe under way (0 at rest).
    @State private var dragOffset: CGFloat = 0
    @State private var isSwiping = false
    /// One haptic per gesture: re-crossing the trigger while still dragging stays silent (I7).
    @State private var didFireTriggerHaptic = false

    func body(content: Content) -> some View {
        let offset = dragOffset + HCSwipeToQuoteDebug.stuckOffset
        let progress = HCSwipeToQuotePolicy.progress(for: dragOffset)
        let reached = HCSwipeToQuotePolicy.didReachTrigger(offset: dragOffset)

        ZStack(alignment: .trailing) {
            // Always mounted; only opacity changes, so no mid-drag structural insert.
            Image(systemName: "arrowshape.turn.up.left.fill")
                .hcFont(.section, weight: .semibold)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                .foregroundStyle(reached ? palette.onAccent : palette.accent)
                .frame(width: 30, height: 30)
                .background(Circle().fill(reached ? palette.accent : palette.accentSoft))
                .scaleEffect(0.7 + 0.35 * progress)
                .opacity(progress > 0.05 ? min(1.0, progress * 1.3) : 0)
                .padding(.trailing, 8)
                .accessibilityHidden(true)

            content
                .modifier(HCSwipeToQuoteDebug.OffsetProbe(offset: offset))
                .offset(x: offset)
                .gesture(HCSwipeToQuotePan(
                    enabled: enabled,
                    onBegan: {
                        isSwiping = true
                        didFireTriggerHaptic = false
                    },
                    onChanged: { translationX in
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            dragOffset = HCSwipeToQuotePolicy.dampedOffset(for: translationX)
                        }
                    },
                    onReleased: { translationX, velocityX in
                        if HCSwipeToQuotePolicy.shouldQuoteOnRelease(
                            offset: HCSwipeToQuotePolicy.dampedOffset(for: translationX),
                            predictedEndTranslationX: HCSwipeToQuotePolicy.predictedEnd(
                                translationX: translationX, velocityX: velocityX
                            )
                        ) { onQuote() }
                    },
                    onFinished: settle
                ))
        }
        // Reduce Motion: the row and its icon snap back instead of springing; tied to the swipe's
        // offset, so other animations in the row are left alone.
        .transaction(value: dragOffset) { transaction in
            if reduceMotion { transaction.animation = nil }
        }
        .onChange(of: reached) { wasReached, isReached in
            guard isSwiping, isReached, !wasReached, !didFireTriggerHaptic else { return }
            didFireTriggerHaptic = true
            HCHaptics.medium()
        }
        .onChange(of: enabled) { _, nowEnabled in
            if !nowEnabled { settle() }
        }
        .onDisappear(perform: settle)
    }

    private func settle() {
        guard isSwiping || dragOffset != 0 else { return }
        isSwiping = false
        withAnimation(HCMotion.resolve(HCMotion.gestureSettle(initialVelocity: 0), reduceMotion: reduceMotion)) { dragOffset = 0 }
    }
}

/// UI tests only (DEBUG builds launched with `--demo-wide-content`).
private enum HCSwipeToQuoteDebug {
    /// `--ui-test-stuck-swipe-offset` shifts every row as a stuck swipe did, so the UI tests can
    /// prove their stuck-row check sees such a row.
    static let stuckOffset: CGFloat = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--ui-test-stuck-swipe-offset") ? -40 : 0
        #else
        0
        #endif
    }()

    static let reportsOffset: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--demo-wide-content")
        #else
        false
        #endif
    }()

    /// Publishes the sideways offset the row is drawn at as an accessibility element
    /// (`chat-row-swipe-offset`, value in points). Accessibility frames do not follow `.offset`,
    /// so the UI tests read the applied offset itself.
    struct OffsetProbe: ViewModifier {
        let offset: CGFloat

        func body(content: Content) -> some View {
            if HCSwipeToQuoteDebug.reportsOffset {
                content.overlay(alignment: .topLeading) {
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityIdentifier("chat-row-swipe-offset")
                        .accessibilityValue(String(format: "%.1f", Double(offset)))
                        .allowsHitTesting(false)
                }
            } else {
                content
            }
        }
    }
}

private extension View {
    func hcSwipeLeftToQuote(enabled: Bool, onQuote: @escaping () -> Void) -> some View {
        modifier(HCSwipeLeftToQuoteModifier(enabled: enabled, onQuote: onQuote))
    }
}
#endif

extension ChatMessageRow {
    struct BodyPresentation: Equatable, Sendable {
        let renderedBodyText: String
        let hasVisibleMessageText: Bool
        let showsCodeChunk: Bool
        let showsProseBody: Bool
    }

    /// Resolves structural visibility for a message row or split part: code chunks always stay
    /// visible (even when the first chunk is all blank lines, so its expand control remains reachable),
    /// while prose parts require non-whitespace body content.
    nonisolated static func bodyPresentation(
        strippedMessageContent: String,
        attachments: [MessageAttachment]?,
        part: ChatMessageTextPart?
    ) -> BodyPresentation {
        let renderedBodyText = part?.text ?? strippedMessageContent
        let isFilePlaceholderOnly = WorkspaceFilePreviewLogic.isFilePlaceholderOnly(
            strippedMessageContent,
            attachments: attachments
        )
        let hasVisibleMessageText = !isFilePlaceholderOnly
            && strippedMessageContent.contains { !$0.isWhitespace }
        let isCodeChunk = part?.part.code != nil
        let showsCodeChunk = isCodeChunk && !isFilePlaceholderOnly
        let showsProseBody = !isCodeChunk && !isFilePlaceholderOnly
            && renderedBodyText.contains { !$0.isWhitespace }
        return BodyPresentation(
            renderedBodyText: renderedBodyText,
            hasVisibleMessageText: hasVisibleMessageText,
            showsCodeChunk: showsCodeChunk,
            showsProseBody: showsProseBody
        )
    }

    /// How far a part row reaches up over the list's row gap: none for a reply's first row, to one
    /// block gap (10 pt) for a later part, all of it for a code chunk continuing its block.
    nonisolated static func partTopInset(_ part: ChatMessageTextPart?) -> CGFloat {
        guard let part, !part.isFirst else { return 0 }
        if let code = part.part.code, !code.isFirst { return -ChatCollectionMetrics.rowSpacing }
        return -(ChatCollectionMetrics.rowSpacing - 10)
    }
}

enum HCMessageActionVisibility {
    static let hoverOnlyPlatform = HCPlatformTraits.revealsActionsOnHover

    /// Hover-only platforms reveal message actions while hovered or while a copy confirmation shows.
    static func isVisible(hoverOnly: Bool, isHovered: Bool, isFeedbackActive: Bool) -> Bool {
        !hoverOnly || isHovered || isFeedbackActive
    }
}
