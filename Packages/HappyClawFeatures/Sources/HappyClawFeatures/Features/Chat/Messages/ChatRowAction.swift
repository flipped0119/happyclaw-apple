import QuickLook
import SwiftUI
import UniformTypeIdentifiers
import HappyClawDesignSystem
import HappyClawKit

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
/// the single `.sheet` / `.confirmationDialog` set, so a row carries no presentation state that
/// LazyVStack recycling could drop and no per-row presentation modifiers.
struct ChatRowAction: Identifiable {
    enum Kind {
        case previewFile(WorkspaceReviewTarget)
        case exportFile(URL)
        case quickLookFile(URL)
        case selectText
        case shareCard(MessageShareCardContext)
        case confirmDelete
    }

    let message: ChatMessage
    let kind: Kind

    var id: String {
        switch kind {
        case .previewFile(let target): "preview|" + message.id + "|" + target.id
        case .exportFile(let url): "export|" + message.id + "|" + url.path
        case .quickLookFile(let url): "quicklook|" + message.id + "|" + url.path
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
}

/// Presents every row's sheet, image lightbox and dialog once, at list scope.
struct ChatRowActionPresenter: ViewModifier {
    @Environment(AppStore.self) private var store
    @Binding var action: ChatRowAction?
    @State private var presentedImage: ChatImagePreviewRequest?
    @State private var quickLookURL: URL?
    @State private var exportFile: HCExportableFile?
    @State private var isExportingFile = false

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
            .environment(\.chatRowActionHandler, ChatRowActionHandler { incoming in
                switch incoming.kind {
                case .quickLookFile(let url):
                    quickLookURL = url
                case .exportFile(let url):
                    if !HCSystemFileShare.presentIfAvailable(url: url) {
                        exportFile = HCExportableFile(url: url)
                        isExportingFile = true
                    }
                default:
                    action = incoming
                }
            })
            .environment(\.chatImagePreviewHandler, ChatImagePreviewHandler { presentedImage = $0 })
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
            .onChange(of: store.loginGeneration) { _, _ in
                presentedImage = nil
                quickLookURL = nil
                exportFile = nil
                isExportingFile = false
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
}
