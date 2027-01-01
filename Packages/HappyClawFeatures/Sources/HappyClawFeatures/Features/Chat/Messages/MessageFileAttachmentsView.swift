import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport

/// Renders `send_file` attachments inside a chat message row as warm paper cards.
/// Carries zero per-cell presentation modifiers or download tasks: all preview, download, QuickLook,
/// and export flows are dispatched to the list-scoped `ChatRowActionPresenter` and observed via
/// the reference-type `ChatFileAttachmentCoordinator` so hosted list cells update in place.
struct MessageFileAttachmentsView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene: SceneSession?
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowActionHandler) private var actionHandler
    @Environment(\.chatFileAttachmentCoordinator) private var fileCoordinator

    let message: ChatMessage
    let attachments: [MessageAttachment]
    let alignTrailing: Bool

    private var indexedFiles: [(index: Int, item: MessageAttachment)] {
        attachments.enumerated().compactMap { idx, item in
            item.isFile ? (idx, item) : nil
        }
    }

    var body: some View {
        if !indexedFiles.isEmpty {
            VStack(alignment: alignTrailing ? .trailing : .leading, spacing: 8) {
                ForEach(indexedFiles, id: \.index) { pair in
                    fileCard(for: pair.item)
                }
            }
            .frame(maxWidth: 360, alignment: alignTrailing ? .trailing : .leading)
        }
    }

    @ViewBuilder
    private func fileCard(for attachment: MessageAttachment) -> some View {
        let displayName = WorkspaceFilePreviewLogic.displayFileName(for: attachment)
        let classifySource = WorkspaceFilePreviewLogic.classificationSource(for: attachment)
        let kind = WorkspaceFileKind.classify(classifySource)
        let extBadge = WorkspaceFilePreviewLogic.fileExtensionBadge(for: classifySource)
        let sizeText = WorkspaceFilePreviewLogic.formattedByteCount(attachment.size)
        let directory = WorkspaceFilePreviewLogic.displayDirectory(for: attachment)
        let target = resolvedTarget(for: attachment)
        let isDownloading = target.map { fileCoordinator?.isDownloading($0.id) == true } ?? false
        let isDownloaded = target.map { fileCoordinator?.isDownloaded($0.id) == true } ?? false
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        let cardBody = HStack(spacing: 0) {
            Button {
                guard let target else { return }
                HCHaptics.light()
                switch kind {
                case .quickLook:
                    actionHandler?.perform(ChatRowAction(
                        message: message,
                        kind: .downloadAndQuickLookFile(target)
                    ))
                case .other:
                    actionHandler?.perform(ChatRowAction(
                        message: message,
                        kind: .downloadAndExportFile(target, suggestedFilename: target.downloadFileName)
                    ))
                default:
                    actionHandler?.perform(ChatRowAction(message: message, kind: .previewFile(target)))
                }
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(iconTint(for: kind).opacity(palette.isDark ? 0.12 : 0.07))
                            .frame(width: 40, height: 40)
                        Image(systemName: WorkspaceFilePreviewLogic.symbolName(for: kind, path: classifySource))
                            .hcFont(.body, weight: .semibold)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .foregroundStyle(iconTint(for: kind))
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayName)
                            .hcFont(.meta, weight: .semibold)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if target == nil {
                            Text("路径无效，无法在应用内访问")
                                .hcFont(.caption)
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                        } else {
                            metadataLine(
                                extBadge: extBadge,
                                sizeText: sizeText,
                                directory: directory,
                                isPreviewable: kind.isPreviewable
                            )
                        }
                    }

                    Spacer(minLength: 4)
                }
                .padding(.leading, 12)
                .padding(.vertical, 10)
                .frame(minHeight: 56, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(target == nil || ((kind == .other || kind == .quickLook) && isDownloading))
            .accessibilityLabel(target == nil ? "\(displayName)，路径无效" : (kind.isPreviewable ? "预览文件 \(displayName)" : "下载文件 \(displayName)"))

            if let target {
                Divider()
                    .frame(height: 28)
                    .overlay(palette.border.opacity(0.45))

                Button {
                    HCHaptics.selection()
                    actionHandler?.perform(ChatRowAction(
                        message: message,
                        kind: .downloadAndExportFile(target, suggestedFilename: target.downloadFileName)
                    ))
                } label: {
                    Group {
                        if isDownloading {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: isDownloaded ? "square.and.arrow.up" : "arrow.down.circle")
                                .hcFont(.body, weight: .medium)
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        }
                    }
                    .frame(width: 48, height: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .tint(isDownloaded ? palette.accent : palette.textSecondary)
                .disabled(isDownloading)
                .accessibilityLabel(isDownloaded ? "保存或分享 \(displayName)" : "下载 \(displayName)")
            }
        }
        .background(cardShape.fill(palette.surface))
        .overlay(cardShape.strokeBorder(palette.border.opacity(palette.isDark ? 0.45 : 0.65), lineWidth: 0.5))

        if let target {
            cardBody.contextMenu {
                if kind == .quickLook {
                    Button("系统预览（QuickLook）", systemImage: "eye") {
                        actionHandler?.perform(ChatRowAction(
                            message: message,
                            kind: .downloadAndQuickLookFile(target)
                        ))
                    }
                    Button("查看文件详情", systemImage: "doc.text.magnifyingglass") {
                        actionHandler?.perform(ChatRowAction(message: message, kind: .previewFile(target)))
                    }
                } else if kind.isPreviewable {
                    Button("打开预览", systemImage: "eye") {
                        actionHandler?.perform(ChatRowAction(message: message, kind: .previewFile(target)))
                    }
                    Button("系统预览（QuickLook）", systemImage: "doc.viewfinder") {
                        actionHandler?.perform(ChatRowAction(
                            message: message,
                            kind: .downloadAndQuickLookFile(target)
                        ))
                    }
                }
                Button("下载并保存", systemImage: "square.and.arrow.down") {
                    actionHandler?.perform(ChatRowAction(
                        message: message,
                        kind: .downloadAndExportFile(target, suggestedFilename: target.downloadFileName)
                    ))
                }
                if kind == .other {
                    Button("尝试系统预览", systemImage: "doc.viewfinder") {
                        actionHandler?.perform(ChatRowAction(
                            message: message,
                            kind: .downloadAndQuickLookFile(target)
                        ))
                    }
                }
                Button("复制路径", systemImage: "doc.on.doc") {
                    HCClipboard.copy(target.path)
                    HCHaptics.success()
                    store.showToast("已复制文件路径")
                }
            }
        } else {
            cardBody
        }
    }

    @ViewBuilder
    private func metadataLine(extBadge: String?, sizeText: String?, directory: String?, isPreviewable: Bool) -> some View {
        HStack(spacing: 5) {
            if let extBadge {
                Text(extBadge)
                    .hcFont(.micro, weight: .semibold)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.codeBackground)
                    )
            }
            if let sizeText {
                Text(sizeText)
                    .hcFont(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(palette.textMuted)
            }
            if let directory {
                Text("· \(directory)")
                    .hcFont(.caption)
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.head)
            } else if !isPreviewable {
                Text("· 点击下载")
                    .hcFont(.caption)
                    .lineLimit(1)
                    .foregroundStyle(palette.textMuted)
            }
        }
    }

    private func iconTint(for kind: WorkspaceFileKind) -> Color {
        switch kind {
        case .pdf: palette.danger
        case .csv: palette.success
        case .json, .text, .markdown, .mermaid, .image, .quickLook: palette.accent
        case .other: palette.textSecondary
        }
    }

    private func resolvedTarget(for attachment: MessageAttachment) -> WorkspaceReviewTarget? {
        if let scene {
            return scene.reviewTarget(for: attachment, chatJid: message.chatJid)
        }
        return WorkspaceReviewTarget.forFileAttachment(
            attachment,
            chatJid: message.chatJid,
            generation: store.loginGeneration,
            fallbackWorkspaceJid: store.selectedWorkspaceJid,
            fallbackSessionId: store.selectedSessionId,
            userEpoch: store.sharedData.messageCacheUserEpoch
        )
    }
}
