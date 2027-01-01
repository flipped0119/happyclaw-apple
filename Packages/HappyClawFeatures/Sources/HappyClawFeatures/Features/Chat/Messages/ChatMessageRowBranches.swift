import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

/// Isolated branch views for `ChatMessageRow` so Debug `-Onone` builds do not allocate the
/// combined stack footprint of all four message styles simultaneously inside every cell frame.
struct ChatSystemMarkerRowView: View {
    @Environment(\.hcPalette) private var palette
    let presentation: ChatMessage.SystemMessagePresentation

    var body: some View {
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
}

struct ChatUserMessageRowView<MoreMenu: View, ContextMenuContent: View>: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatRowPin) private var rowPin

    let store: AppStore
    let scene: SceneSession?
    let message: ChatMessage
    let state: ChatMessageRowState
    let strippedMessageContent: String
    let hasVisibleText: Bool
    let hasFileAttachments: Bool
    let showsHoverActions: Bool
    @Binding var isUserBubbleExpanded: Bool
    let moreMenu: () -> MoreMenu
    let contextMenuActions: () -> ContextMenuContent

    var body: some View {
        // The menu sits beside the bubble's last line instead of floating above it, where it
        // read as a stray typing indicator and pushed every user message 50 pt down.
        HStack(alignment: .bottom, spacing: 0) {
            Spacer(minLength: 0)
            moreMenu()
                .opacity(showsHoverActions ? 1 : 0)
                .allowsHitTesting(showsHoverActions)
                .accessibilityHidden(!showsHoverActions)
            VStack(alignment: .trailing, spacing: 6) {
                if let pending = state.pending {
                    ChatUserPendingStatusStrip(
                        store: store,
                        scene: scene,
                        messageId: message.id,
                        pending: pending,
                        pendingError: state.pendingError,
                        retryDisabled: state.retryDisabled
                    )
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
                                    isUserBubbleExpanded.toggle()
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
                    .contextMenu { contextMenuActions() }
                    // VoiceOver's Headings rotor jumps prompt to prompt (Hermex).
                    .accessibilityAddTraits(.isHeader)
                }
            }
        }
    }
}

private struct ChatUserPendingStatusStrip: View {
    @Environment(\.hcPalette) private var palette
    let store: AppStore
    let scene: SceneSession?
    let messageId: String
    let pending: ChatMessageRowState.Pending
    let pendingError: String?
    let retryDisabled: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                switch pending {
                case .sending:
                    DelayedSendingIndicator()
                case .blocked(let headID):
                    Label("被前面的失败消息阻塞", systemImage: "pause.circle").foregroundStyle(palette.warning)
                    Button("重试队首") { Task { if let scene { await scene.retryPendingMessage(headID) } else { await store.retryPendingMessage(headID) } } }
                        .disabled(retryDisabled).frame(minHeight: 44)
                    Button("删除队首") { store.discardPendingMessage(headID) }.frame(minHeight: 44)
                    Button("取消") { store.discardPendingMessage(messageId) }.frame(minHeight: 44)
                case .waitingAutoRetry:
                    ProgressView().controlSize(.small)
                    Text("等待重试…").font(.caption).foregroundStyle(palette.textSecondary)
                    Button("立即重试") { Task { if let scene { await scene.retryPendingMessage(messageId) } else { await store.retryPendingMessage(messageId) } } }
                        .disabled(retryDisabled).frame(minHeight: 44)
                    Button("取消") { store.discardPendingMessage(messageId) }.frame(minHeight: 44)
                case .failed:
                    Label("发送失败", systemImage: "exclamationmark.circle").foregroundStyle(palette.danger)
                    Button("重试") { Task { if let scene { await scene.retryPendingMessage(messageId) } else { await store.retryPendingMessage(messageId) } } }
                        .disabled(retryDisabled).frame(minHeight: 44)
                    Button("编辑") { if let scene { scene.editPendingMessage(messageId) } else { store.editPendingMessage(messageId) } }.frame(minHeight: 44)
                    Button("删除") { store.discardPendingMessage(messageId) }.frame(minHeight: 44)
                }
            }
            if let error = pendingError {
                Text(error).font(.caption).foregroundStyle(palette.danger)
            }
        }
    }
}

struct ChatAssistantMessageFooterStrip<MoreMenu: View>: View {
    @Environment(\.hcPalette) private var palette
    let copied: Bool
    let showsHoverActions: Bool
    let onCopy: () -> Void
    let onSelectText: () -> Void
    let onShareCard: () -> Void
    let onQuote: () -> Void
    let moreMenu: () -> MoreMenu

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onCopy) {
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

            Button(action: onSelectText) {
                Image(systemName: "text.cursor")
                    .hcFont(.caption, weight: .medium)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("自由选择文本")

            Button(action: onShareCard) {
                Image(systemName: "square.and.arrow.up")
                    .hcFont(.caption, weight: .medium)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("分享为图片卡片")

            Button(action: onQuote) {
                Image(systemName: "arrowshape.turn.up.left")
                    .hcFont(.caption, weight: .medium)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("引用并追问")

            moreMenu()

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
