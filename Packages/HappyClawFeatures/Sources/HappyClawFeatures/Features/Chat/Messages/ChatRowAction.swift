import QuickLook
import SwiftUI
import UniformTypeIdentifiers
import HappyClawDesignSystem
import HappyClawKit

#if canImport(UIKit)
import UIKit
#endif

/// Image lightbox request lifted out of chat list cells (`UICollectionView` `UIHostingConfiguration`
/// / `NSTableView` cells) to list scope so full-screen presentation never depends on a hosted cell.
enum ChatImagePreviewRequest: Identifiable {
    case attachment(chatJid: String, messageId: String, attachmentIndex: Int, attachment: MessageAttachment)
    case markdown(data: Data, bitmap: ChatBitmap, identity: String, saveKey: String, alt: String)

    var id: String {
        switch self {
        case let .attachment(chatJid, messageId, index, attachment):
            "att|\(chatJid)|\(messageId)|\(index)|\(attachment.id)"
        case let .markdown(_, _, identity, saveKey, _):
            "md|\(saveKey)|\(identity)"
        }
    }
}

/// Sends a row's image-preview intent to the list that presents it.
struct ChatImagePreviewHandler {
    let present: @MainActor (ChatImagePreviewRequest) -> Void
}

/// A sheet or dialog a chat row asks for. Rows only emit these intents; the message list owns
/// the single `.sheet` / `.confirmationDialog` / `.quickLookPreview` / `.fileExporter` set, so a
/// row carries no presentation state that list recycling could drop and no per-row presentation modifiers.
struct ChatRowAction: Identifiable {
    enum Kind {
        case previewFile(WorkspaceReviewTarget)
        case downloadAndExportFile(WorkspaceReviewTarget, suggestedFilename: String)
        case downloadAndQuickLookFile(WorkspaceReviewTarget, suggestedFilename: String)
        case selectText
        case shareCard(MessageShareCardContext)
        case confirmDelete
    }

    let message: ChatMessage
    let kind: Kind

    var id: String {
        switch kind {
        case .previewFile(let target): "preview|" + message.id + "|" + target.id
        case .downloadAndExportFile(let target, _): "export|" + message.id + "|" + target.id
        case .downloadAndQuickLookFile(let target, _): "quicklook|" + message.id + "|" + target.id
        case .selectText: "select|" + message.id
        case .shareCard(let context): "share|" + message.id + "|" + context.id.uuidString
        case .confirmDelete: "delete|" + message.id
        }
    }

    var previewTarget: WorkspaceReviewTarget? { if case .previewFile(let target) = kind { target } else { nil } }
    var shareCard: MessageShareCardContext? { if case .shareCard(let context) = kind { context } else { nil } }
    var isSelectText: Bool { if case .selectText = kind { true } else { false } }
    var isConfirmDelete: Bool { if case .confirmDelete = kind { true } else { false } }
}

/// Sends a row's intent to the list that presents it.
struct ChatRowActionHandler {
    let perform: @MainActor (ChatRowAction) -> Void
}

extension EnvironmentValues {
    /// Set by the chat message list; nil elsewhere, where rows' sheet actions do nothing.
    @Entry var chatRowActionHandler: ChatRowActionHandler? = nil
    /// Set by the chat message list; nil outside the list (where image views fall back to local covers).
    @Entry var chatImagePreviewHandler: ChatImagePreviewHandler? = nil
    /// `WorkspaceReviewTarget.id` set of file attachments currently downloading in this list.
    @Entry var chatFileDownloadingIDs: Set<String> = []
    /// `WorkspaceReviewTarget.id` set of file attachments already cached on disk in this list.
    @Entry var chatFileDownloadedIDs: Set<String> = []
}

/// Presents every row's sheet, image lightbox, file download/QuickLook/export, and dialog once, at list scope.
struct ChatRowActionPresenter: ViewModifier {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene: SceneSession?
    @Binding var action: ChatRowAction?
    @State private var presentedImage: ChatImagePreviewRequest?
    @State private var quickLookURL: URL?
    @State private var exportFile: HCExportableFile?
    @State private var isExportingFile = false
    @State private var downloadingTargetIDs: Set<String> = []
    @State private var downloadedFiles: [String: URL] = [:]
    @State private var activeDownloadTasks: [String: Task<Void, Never>] = [:]
    @State private var pendingPresentationTask: Task<Void, Never>?
    @State private var isPresenterVisible = true
    #if canImport(UIKit)
    @State private var hostWindow: UIWindow?
    #endif

    private enum FileDeliveryMode {
        case export(suggestedFilename: String)
        case quickLook
    }

    /// The current action while it is of the given kind. The sheet closure receives the action
    /// itself, so its content keeps the message through the dismiss animation.
    private func item(_ matches: @escaping (ChatRowAction) -> Bool) -> Binding<ChatRowAction?> {
        Binding(
            get: { action.flatMap { matches($0) ? $0 : nil } },
            set: { if $0 == nil, let current = action, matches(current) { action = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            #if canImport(UIKit)
            .background(HCUIWindowProbe { hostWindow = $0 })
            #endif
            .environment(\.chatRowActionHandler, ChatRowActionHandler { incoming in
                switch incoming.kind {
                case let .downloadAndExportFile(target, suggestedFilename):
                    handleFileDownload(target: target, mode: .export(suggestedFilename: suggestedFilename))
                case let .downloadAndQuickLookFile(target, _):
                    handleFileDownload(target: target, mode: .quickLook)
                default:
                    action = incoming
                }
            })
            .environment(\.chatImagePreviewHandler, ChatImagePreviewHandler { presentedImage = $0 })
            .environment(\.chatFileDownloadingIDs, downloadingTargetIDs)
            .environment(\.chatFileDownloadedIDs, Set(downloadedFiles.keys))
            .quickLookPreview($quickLookURL)
            .fileExporter(
                isPresented: $isExportingFile,
                item: exportFile,
                contentTypes: [.data],
                defaultFilename: exportFile?.filename
            ) { result in
                if case .failure = result {
                    store.showToast("保存文件失败")
                }
            }
            .hcImageViewerCover(item: $presentedImage) { request in
                Group {
                    switch request {
                    case let .attachment(chatJid, messageId, index, attachment):
                        ImageAttachmentLightboxView(
                            chatJid: chatJid,
                            messageId: messageId,
                            attachmentIndex: index,
                            attachment: attachment
                        )
                    case let .markdown(data, bitmap, identity, saveKey, alt):
                        MarkdownImageLightboxView(
                            data: data,
                            bitmap: bitmap,
                            identity: identity,
                            saveKey: saveKey,
                            alt: alt
                        )
                    }
                }
                .id(request.id)
            }
            .onAppear { isPresenterVisible = true }
            .onDisappear {
                isPresenterVisible = false
                pendingPresentationTask?.cancel()
                pendingPresentationTask = nil
            }
            .onChange(of: scene?.activeSessionKey) { _, _ in
                pendingPresentationTask?.cancel()
                pendingPresentationTask = nil
            }
            .onChange(of: store.loginGeneration) { _, _ in
                resetAllState()
            }
            .sheet(item: item { $0.previewTarget != nil }) { item in
                if let target = item.previewTarget { WorkspaceFilePreview(target: target) }
            }
            .sheet(item: item(\.isSelectText)) { item in
                HCSelectableTextSheet(title: "自由选择文本", text: item.message.content)
            }
            .sheet(item: item { $0.shareCard != nil }) { item in
                if let context = item.shareCard {
                    HCMessageShareCardSheet(message: item.message, workspaceName: context.workspaceName, modelName: context.modelName, sessionName: context.sessionName)
                }
            }
            .confirmationDialog(
                "删除这条消息？",
                isPresented: Binding(
                    get: { action?.isConfirmDelete ?? false },
                    set: { if !$0, action?.isConfirmDelete == true { action = nil } }
                ),
                titleVisibility: .visible,
                presenting: action?.isConfirmDelete == true ? action?.message : nil
            ) { target in
                Button("删除消息", role: .destructive) { Task { await store.deleteMessage(target) } }
            } message: { _ in Text("将删除聊天记录；已进入运行中的输入不会因此撤回。") }
    }

    private func resetAllState() {
        presentedImage = nil
        quickLookURL = nil
        exportFile = nil
        isExportingFile = false
        pendingPresentationTask?.cancel()
        pendingPresentationTask = nil
        for task in activeDownloadTasks.values { task.cancel() }
        activeDownloadTasks.removeAll()
        downloadingTargetIDs.removeAll()
        downloadedFiles.removeAll()
    }

    private func handleFileDownload(target: WorkspaceReviewTarget, mode: FileDeliveryMode) {
        let originSessionKey = scene?.activeSessionKey
        if let cached = downloadedFiles[target.id], FileManager.default.fileExists(atPath: cached.path) {
            scheduleDelivery(url: cached, target: target, originSessionKey: originSessionKey, mode: mode)
            return
        }
        downloadedFiles.removeValue(forKey: target.id)
        guard !downloadingTargetIDs.contains(target.id) else { return }
        downloadingTargetIDs.insert(target.id)

        let task = Task { @MainActor in
            let url = await store.downloadReviewFile(target)
            activeDownloadTasks.removeValue(forKey: target.id)
            downloadingTargetIDs.remove(target.id)
            guard store.reviewIsCurrent(target), !Task.isCancelled else { return }
            guard let url else {
                HCHaptics.error()
                store.showToast(store.domainErrors[target.id] ?? "文件下载失败")
                return
            }
            downloadedFiles[target.id] = url
            HCHaptics.success()
            scheduleDelivery(url: url, target: target, originSessionKey: originSessionKey, mode: mode)
        }
        activeDownloadTasks[target.id] = task
    }

    private func scheduleDelivery(
        url: URL,
        target: WorkspaceReviewTarget,
        originSessionKey: String?,
        mode: FileDeliveryMode
    ) {
        pendingPresentationTask?.cancel()
        pendingPresentationTask = Task { @MainActor in
            defer { pendingPresentationTask = nil }
            // Wait briefly if a context menu or modal is actively dismissing so presentation never collides.
            await waitUntilTransitionIdle()
            guard canPresent(target: target, originSessionKey: originSessionKey) else { return }

            switch mode {
            case .quickLook:
                if quickLookURL == url {
                    quickLookURL = nil
                    await Task.yield()
                    guard canPresent(target: target, originSessionKey: originSessionKey) else { return }
                }
                quickLookURL = url
            case .export(let suggestedFilename):
                #if canImport(UIKit)
                let result = HCSystemFileShare.presentIfAvailable(url: url, in: hostWindow)
                if result == .presented { return }
                #endif
                exportFile = HCExportableFile(url: url, filename: suggestedFilename)
                isExportingFile = true
            }
        }
    }

    private func canPresent(target: WorkspaceReviewTarget, originSessionKey: String?) -> Bool {
        guard !Task.isCancelled,
              isPresenterVisible,
              store.reviewIsCurrent(target),
              scene?.activeSessionKey == originSessionKey,
              action == nil,
              presentedImage == nil else {
            return false
        }
        return true
    }

    private func waitUntilTransitionIdle() async {
        #if canImport(UIKit)
        for _ in 0..<12 {
            guard HCSystemFileShare.isTransitionBusy(in: hostWindow) else { return }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
        }
        #endif
    }
}
