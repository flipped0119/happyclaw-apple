import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Renders `send_file` attachments inside a chat message row as warm paper cards.
/// Carries zero per-cell presentation modifiers or download tasks: all preview, download, QuickLook,
/// and export flows are dispatched to the list-scoped `ChatRowActionPresenter`.
struct MessageFileAttachmentsView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene: SceneSession?
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowActionHandler) private var actionHandler
    @Environment(\.chatFileDownloadingIDs) private var downloadingIDs
    @Environment(\.chatFileDownloadedIDs) private var downloadedIDs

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
        let isDownloading = target.map { downloadingIDs.contains($0.id) } ?? false
        let isDownloaded = target.map { downloadedIDs.contains($0.id) } ?? false
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        HStack(spacing: 0) {
            Button {
                guard let target else { return }
                HCHaptics.light()
                switch kind {
                case .quickLook:
                    actionHandler?.perform(ChatRowAction(
                        message: message,
                        kind: .downloadAndQuickLookFile(target, suggestedFilename: displayName)
                    ))
                case .other:
                    actionHandler?.perform(ChatRowAction(
                        message: message,
                        kind: .downloadAndExportFile(target, suggestedFilename: displayName)
                    ))
                default:
                    actionHandler?.perform(ChatRowAction(message: message, kind: .previewFile(target)))
                }
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(iconTint(for: kind).opacity(palette.isDark ? 0.22 : 0.13))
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

                        metadataLine(
                            extBadge: extBadge,
                            sizeText: sizeText,
                            directory: directory,
                            isPreviewable: kind.isPreviewable
                        )
                    }

                    Spacer(minLength: 4)
                }
                .padding(.leading, 12)
                .padding(.vertical, 10)
                .frame(minHeight: 56, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(target == nil || ((kind == .other || kind == .quickLook) && isDownloading))
            .accessibilityLabel(kind.isPreviewable ? "预览文件 \(displayName)" : "下载文件 \(displayName)")

            Divider()
                .frame(height: 28)
                .overlay(palette.border.opacity(0.6))

            Button {
                guard let target else { return }
                HCHaptics.selection()
                actionHandler?.perform(ChatRowAction(
                    message: message,
                    kind: .downloadAndExportFile(target, suggestedFilename: displayName)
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
                            .foregroundStyle(isDownloaded ? palette.accent : palette.textSecondary)
                    }
                }
                .frame(width: 48, height: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(target == nil || isDownloading)
            .accessibilityLabel(isDownloaded ? "保存或分享 \(displayName)" : "下载 \(displayName)")
        }
        .background(cardShape.fill(palette.surface))
        .overlay(cardShape.strokeBorder(palette.border.opacity(0.75), lineWidth: 0.75))
        .contextMenu {
            if let target {
                if kind == .quickLook {
                    Button("系统预览（QuickLook）", systemImage: "eye") {
                        actionHandler?.perform(ChatRowAction(
                            message: message,
                            kind: .downloadAndQuickLookFile(target, suggestedFilename: displayName)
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
                            kind: .downloadAndQuickLookFile(target, suggestedFilename: displayName)
                        ))
                    }
                }
                Button("下载并保存", systemImage: "square.and.arrow.down") {
                    actionHandler?.perform(ChatRowAction(
                        message: message,
                        kind: .downloadAndExportFile(target, suggestedFilename: displayName)
                    ))
                }
                if kind == .other {
                    Button("尝试系统预览", systemImage: "doc.viewfinder") {
                        actionHandler?.perform(ChatRowAction(
                            message: message,
                            kind: .downloadAndQuickLookFile(target, suggestedFilename: displayName)
                        ))
                    }
                }
                Button("复制路径", systemImage: "doc.on.doc") {
                    HCClipboard.copy(target.path)
                    HCHaptics.success()
                    store.showToast("已复制文件路径")
                }
            }
        }
    }

    @ViewBuilder
    private func metadataLine(extBadge: String?, sizeText: String?, directory: String?, isPreviewable: Bool) -> some View {
        HStack(spacing: 5) {
            if let extBadge {
                Text(extBadge)
                    .hcFont(.micro, weight: .semibold)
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
                    .foregroundStyle(palette.textMuted)
            }
        }
    }

    private func iconTint(for kind: WorkspaceFileKind) -> Color {
        switch kind {
        case .pdf: palette.danger
        case .csv: palette.success
        case .json, .text, .markdown, .image, .quickLook: palette.accent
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
            fallbackSessionId: store.selectedSessionId
        )
    }
}
