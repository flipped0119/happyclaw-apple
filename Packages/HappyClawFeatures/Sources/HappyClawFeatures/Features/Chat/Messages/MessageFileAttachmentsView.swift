import QuickLook
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Renders `send_file` attachments inside a chat message row as warm paper cards.
/// Previewable files open `WorkspaceFilePreview` when tapping the card body and download+share/save
/// when tapping the trailing action button; non-previewable archives/binaries download directly on tap.
struct MessageFileAttachmentsView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene: SceneSession?
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowActionHandler) private var actionHandler

    let message: ChatMessage
    let attachments: [MessageAttachment]
    let alignTrailing: Bool

    @State private var downloadingKeys: Set<String> = []
    @State private var cachedURLs: [String: URL] = [:]
    @State private var fallbackQuickLookURL: URL?
    @State private var fallbackExportFile: HCExportableFile?
    @State private var fallbackExporting = false

    private var indexedFiles: [(index: Int, item: MessageAttachment)] {
        attachments.enumerated().compactMap { idx, item in
            item.isFile ? (idx, item) : nil
        }
    }

    var body: some View {
        if !indexedFiles.isEmpty {
            VStack(alignment: alignTrailing ? .trailing : .leading, spacing: 8) {
                ForEach(indexedFiles, id: \.index) { pair in
                    fileCard(for: pair.item, rowKey: "\(pair.index)::\(pair.item.id)")
                }
            }
            .frame(maxWidth: 360, alignment: alignTrailing ? .trailing : .leading)
            .quickLookPreview($fallbackQuickLookURL)
            .fileExporter(
                isPresented: $fallbackExporting,
                item: fallbackExportFile,
                contentTypes: [.data],
                defaultFilename: fallbackExportFile?.filename
            ) { result in
                if case .failure = result {
                    store.showToast("保存文件失败")
                }
            }
            .onChange(of: store.loginGeneration) { _, _ in
                downloadingKeys.removeAll()
                cachedURLs.removeAll()
                fallbackQuickLookURL = nil
                fallbackExportFile = nil
                fallbackExporting = false
            }
        }
    }

    @ViewBuilder
    private func fileCard(for attachment: MessageAttachment, rowKey: String) -> some View {
        let displayName = WorkspaceFilePreviewLogic.displayFileName(for: attachment)
        let rawPath = attachment.path ?? displayName
        let kind = WorkspaceFileKind.classify(rawPath)
        let extBadge = WorkspaceFilePreviewLogic.fileExtensionBadge(for: rawPath)
        let sizeText = WorkspaceFilePreviewLogic.formattedByteCount(attachment.size)
        let directory = WorkspaceFilePreviewLogic.displayDirectory(for: attachment)
        let isDownloading = downloadingKeys.contains(rowKey)
        let isDownloaded = cachedURLs[rowKey].map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let target = resolvedTarget(for: attachment)
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        HStack(spacing: 0) {
            Button {
                guard let target else {
                    store.showToast("文件路径无效，无法打开")
                    return
                }
                HCHaptics.light()
                if kind.isPreviewable {
                    emitPreview(target)
                } else {
                    downloadAndPresent(target: target, rowKey: rowKey, mode: .export)
                }
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(iconTint(for: kind).opacity(palette.isDark ? 0.22 : 0.13))
                            .frame(width: 40, height: 40)
                        Image(systemName: WorkspaceFilePreviewLogic.symbolName(for: kind, path: rawPath))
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

                        metadataLine(extBadge: extBadge, sizeText: sizeText, directory: directory, isPreviewable: kind.isPreviewable)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.leading, 12)
                .padding(.vertical, 10)
                .frame(minHeight: 56, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(target == nil || (!kind.isPreviewable && isDownloading))
            .accessibilityLabel(kind.isPreviewable ? "预览文件 \(displayName)" : "下载文件 \(displayName)")

            Divider()
                .frame(height: 28)
                .overlay(palette.border.opacity(0.6))

            Button {
                guard let target else {
                    store.showToast("文件路径无效，无法下载")
                    return
                }
                HCHaptics.selection()
                downloadAndPresent(target: target, rowKey: rowKey, mode: .export)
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
                if kind.isPreviewable {
                    Button("打开预览", systemImage: "eye") {
                        emitPreview(target)
                    }
                }
                Button("系统预览（QuickLook）", systemImage: "doc.viewfinder") {
                    downloadAndPresent(target: target, rowKey: rowKey, mode: .quickLook)
                }
                Button("下载并保存", systemImage: "square.and.arrow.down") {
                    downloadAndPresent(target: target, rowKey: rowKey, mode: .export)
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
        case .json, .text, .markdown: palette.accent
        case .image, .quickLook: palette.accent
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

    private func emitPreview(_ target: WorkspaceReviewTarget) {
        actionHandler?.perform(ChatRowAction(message: message, kind: .previewFile(target)))
    }

    private enum DeliveryMode {
        case export
        case quickLook
    }

    private func downloadAndPresent(target: WorkspaceReviewTarget, rowKey: String, mode: DeliveryMode) {
        if let existing = cachedURLs[rowKey], FileManager.default.fileExists(atPath: existing.path) {
            deliver(url: existing, mode: mode)
            return
        }
        guard !downloadingKeys.contains(rowKey) else { return }
        downloadingKeys.insert(rowKey)

        store.taskScope.spawn {
            let url = await store.downloadReviewFile(target)
            downloadingKeys.remove(rowKey)
            guard store.reviewIsCurrent(target), !Task.isCancelled else { return }
            guard let url else {
                HCHaptics.error()
                store.showToast(store.domainErrors[target.id] ?? "文件下载失败")
                return
            }
            cachedURLs[rowKey] = url
            HCHaptics.success()
            deliver(url: url, mode: mode)
        }
    }

    private func deliver(url: URL, mode: DeliveryMode) {
        switch mode {
        case .export:
            if let actionHandler {
                actionHandler.perform(ChatRowAction(message: message, kind: .exportFile(url)))
            } else if !HCSystemFileShare.presentIfAvailable(url: url) {
                fallbackExportFile = HCExportableFile(url: url)
                fallbackExporting = true
            }
        case .quickLook:
            if let actionHandler {
                actionHandler.perform(ChatRowAction(message: message, kind: .quickLookFile(url)))
            } else {
                fallbackQuickLookURL = url
            }
        }
    }
}
