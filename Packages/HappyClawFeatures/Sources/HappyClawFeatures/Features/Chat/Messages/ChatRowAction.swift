import Observation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawFeatureSupport

/// A sheet or dialog a chat row asks for. Rows only emit these intents; the message list owns
/// the single `.sheet` / `.confirmationDialog` / `.quickLookPreview` / `.fileExporter` set, so a
/// row carries no presentation state that list recycling could drop and no per-row presentation modifiers.
struct ChatRowAction: Identifiable {
    enum Kind {
        case previewFile(WorkspaceReviewTarget)
        case downloadAndExportFile(WorkspaceReviewTarget, suggestedFilename: String)
        case downloadAndQuickLookFile(WorkspaceReviewTarget)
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
        case .downloadAndQuickLookFile(let target): "quicklook|" + message.id + "|" + target.id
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

/// Stable list-scoped coordinator receiving row action and context-menu intents.
///
/// Reference-identity `Equatable` (`===`) so injecting a `@State`-owned instance into
/// `EnvironmentValues` never invalidates the chat message tree when the parent `body` re-evaluates.
@MainActor
@Observable
final class ChatRowActionHandler: Equatable, ChatMessageContextMenuDispatcher {
    @ObservationIgnored var onPerform: (@MainActor (ChatRowAction) -> Void)?
    @ObservationIgnored var onMenuAction: (@MainActor (ChatMessageContextMenuAction, ChatMessageContextMenuDescriptor) -> Void)?
    @ObservationIgnored var onOpenURL: (@MainActor (URL) -> OpenURLAction.Result)?
    @ObservationIgnored var openSystemURL: (@MainActor (URL) -> Void)?
    @ObservationIgnored private var cachedOpenURLAction: OpenURLAction?

    init(
        onPerform: (@MainActor (ChatRowAction) -> Void)? = nil,
        onMenuAction: (@MainActor (ChatMessageContextMenuAction, ChatMessageContextMenuDescriptor) -> Void)? = nil,
        onOpenURL: (@MainActor (URL) -> OpenURLAction.Result)? = nil,
        openSystemURL: (@MainActor (URL) -> Void)? = nil
    ) {
        self.onPerform = onPerform
        self.onMenuAction = onMenuAction
        self.onOpenURL = onOpenURL
        self.openSystemURL = openSystemURL
    }

    /// Stable `OpenURLAction` injected once at message-list scope so individual `ChatMessageRow`
    /// bodies never allocate per-row closure environments.
    var openURLAction: OpenURLAction {
        if let cachedOpenURLAction { return cachedOpenURLAction }
        let action = OpenURLAction { [weak self] url in
            guard let self else { return .systemAction(url) }
            return self.handleOpenURL(url)
        }
        cachedOpenURLAction = action
        return action
    }

    func handleOpenURL(_ url: URL) -> OpenURLAction.Result {
        onOpenURL?(url) ?? .systemAction(url)
    }

    func perform(_ action: ChatRowAction) {
        onPerform?(action)
    }

    func perform(
        _ action: ChatMessageContextMenuAction,
        for descriptor: ChatMessageContextMenuDescriptor
    ) {
        onMenuAction?(action, descriptor)
    }

    nonisolated static func == (lhs: ChatRowActionHandler, rhs: ChatRowActionHandler) -> Bool {
        lhs === rhs
    }
}

extension EnvironmentValues {
    /// Set by the chat message list; nil elsewhere, where rows' sheet actions do nothing.
    @Entry var chatRowActionHandler: ChatRowActionHandler? = nil
}

/// Presents every row's sheet, image lightbox, file download/QuickLook/export, and dialog once, at list scope.
/// Modal presentations and lifecycle observers live in shallow sibling `.background` leaf drivers so
/// Debug builds never nest seven presentation modifiers around the scroll surface.
struct ChatRowActionPresenter: ViewModifier {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene: SceneSession?
    @Environment(\.openURL) private var openURL
    @Binding var action: ChatRowAction?
    @State private var rowActionHandler = ChatRowActionHandler()
    @State private var imagePreviewHandler = ChatImagePreviewHandler()
    @State private var mermaidPreviewHandler = ChatMermaidPreviewHandler()
    @State private var fileCoordinator = ChatFileAttachmentCoordinator()
    @State private var hostWindowBox = HCWindowBox()

    struct CoordinatorIdentity: Equatable {
        let store: ObjectIdentifier
        let scene: ObjectIdentifier?
    }

    /// Tracks object identity of `store` and `scene` without subscribing to any observed properties.
    private var coordinatorIdentity: CoordinatorIdentity {
        CoordinatorIdentity(
            store: ObjectIdentifier(store),
            scene: scene.map(ObjectIdentifier.init)
        )
    }

    func body(content: Content) -> some View {
        content
            .environment(\.chatRowActionHandler, rowActionHandler)
            .environment(\.chatImagePreviewHandler, imagePreviewHandler)
            .environment(\.chatMermaidPreviewHandler, mermaidPreviewHandler)
            .environment(\.chatFileAttachmentCoordinator, fileCoordinator)
            .environment(\.openURL, rowActionHandler.openURLAction)
            .background {
                ChatRowActionModalHost(
                    store: store,
                    scene: scene,
                    coordinatorIdentity: coordinatorIdentity,
                    action: $action,
                    imagePreviewHandler: imagePreviewHandler,
                    mermaidPreviewHandler: mermaidPreviewHandler,
                    fileCoordinator: fileCoordinator,
                    hostWindowBox: hostWindowBox,
                    onConfigureCoordinators: { configureCoordinators() }
                )
            }
    }

    /// Pure routing logic for list-scoped `openURL` interception (workspace files + web link policy).
    static func resolveListOpenURL(
        _ url: URL,
        workspaceRoot: String?,
        resolveTarget: (String) -> WorkspaceReviewTarget?,
        onPreviewFile: (WorkspaceReviewTarget) -> Void,
        onShowToast: (String) -> Void,
        onPresentWebPage: ((HCWebPage) -> Void)?
    ) -> OpenURLAction.Result {
        switch WorkspacePath.linkTarget(url, root: workspaceRoot) {
        case .workspace(let path):
            if let target = resolveTarget(path) {
                onPreviewFile(target)
            }
            return .handled
        case .unmapped:
            onShowToast("App 只能打开工作区内的文件，这个链接是宿主机上的绝对路径")
            return .handled
        case nil:
            switch HCLinkPolicy.action(for: url) {
            case .inApp(let target):
                if let onPresentWebPage {
                    onPresentWebPage(HCWebPage(url: target))
                    return .handled
                }
                return .systemAction(target)
            case .system(let target):
                return .systemAction(target)
            case .refuse:
                onShowToast("出于安全考虑，不打开这种链接")
                return .discarded
            }
        }
    }

    private func configureCoordinators() {
        let store = self.store
        let scene = self.scene
        let openURL = self.openURL
        let actionBinding = self.$action
        let fileCoordinator = self.fileCoordinator
        let imageHandler = self.imagePreviewHandler
        let mermaidHandler = self.mermaidPreviewHandler
        let windowBox = self.hostWindowBox

        rowActionHandler.openSystemURL = { url in
            openURL(url)
        }

        rowActionHandler.onOpenURL = { url in
            Self.resolveListOpenURL(
                url,
                workspaceRoot: (scene?.selectedWorkspace ?? store.selectedWorkspace)?.customCwd,
                resolveTarget: { path in
                    scene?.reviewTarget(path: path) ?? store.reviewTarget(path: path)
                },
                onPreviewFile: { target in
                    let placeholder = ChatMessage(
                        id: "link",
                        chatJid: scene?.activeSessionKey ?? "",
                        sender: "",
                        senderName: "",
                        content: "",
                        timestamp: "",
                        isFromMe: true
                    )
                    actionBinding.wrappedValue = ChatRowAction(message: placeholder, kind: .previewFile(target))
                },
                onShowToast: { store.showToast($0) },
                onPresentWebPage: (HCPlatform.isMac || scene == nil) ? nil : { page in
                    scene?.presentedWebPage = page
                }
            )
        }

        rowActionHandler.onPerform = { incoming in
            switch incoming.kind {
            case let .downloadAndExportFile(target, suggestedFilename):
                fileCoordinator.requestFile(target: target, mode: .export(suggestedFilename: suggestedFilename))
            case let .downloadAndQuickLookFile(target):
                fileCoordinator.requestFile(target: target, mode: .quickLook)
            default:
                actionBinding.wrappedValue = incoming
            }
        }

        let resolveMessages: @MainActor (ChatMessageContextMenuDescriptor) -> (original: ChatMessage, presented: ChatMessage) = { descriptor in
            let original = scene?.activeMessages.first(where: { $0.id == descriptor.messageId })
                ?? (scene?.activeSessionKey.flatMap { store.messagesBySessionKey[$0]?.first(where: { $0.id == descriptor.messageId }) })
                ?? store.messagesBySessionKey[descriptor.chatJid]?.first(where: { $0.id == descriptor.messageId })
                ?? ChatMessage(
                    id: descriptor.messageId,
                    chatJid: descriptor.chatJid,
                    sender: "",
                    senderName: "",
                    content: descriptor.content,
                    timestamp: "",
                    isFromMe: true
                )
            let presented = original.content == descriptor.content
                ? original
                : original.with { $0.content = descriptor.content }
            return (original, presented)
        }

        rowActionHandler.onMenuAction = { menuAction, descriptor in
            switch menuAction {
            case .shareCard:
                let (_, presented) = resolveMessages(descriptor)
                actionBinding.wrappedValue = ChatRowAction(
                    message: presented,
                    kind: .shareCard(MessageShareCardContext(store: store, scene: scene))
                )
            case .copyAll:
                HCClipboard.copy(descriptor.content)
                HCHaptics.success()
                store.showToast("已复制到剪贴板")
            case .selectText:
                let (_, presented) = resolveMessages(descriptor)
                actionBinding.wrappedValue = ChatRowAction(message: presented, kind: .selectText)
            case .quote:
                let (_, presented) = resolveMessages(descriptor)
                HCHaptics.selection()
                if let scene { scene.replyingToMessage = presented } else { store.replyingToMessage = presented }
                store.focusComposerTrigger &+= 1
            case let .openLinkInApp(url):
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
            case let .openLinkOutside(url):
                guard case .inApp = HCLinkPolicy.action(for: url) else { return }
                openURL(url)
            case let .copyLink(url):
                HCClipboard.copy(url.absoluteString)
                HCHaptics.success()
                store.showToast("已复制到剪贴板")
            case .shareLink:
                break
            case let .previewFile(path):
                if let target = scene?.reviewTarget(path: path) ?? store.reviewTarget(path: path) {
                    let (original, _) = resolveMessages(descriptor)
                    actionBinding.wrappedValue = ChatRowAction(message: original, kind: .previewFile(target))
                }
            case .delete:
                let (original, _) = resolveMessages(descriptor)
                actionBinding.wrappedValue = ChatRowAction(message: original, kind: .confirmDelete)
            }
        }

        imageHandler.resolveGallery = { request in
            let messages: [ChatMessage] = {
                if let active = scene?.activeMessages, !active.isEmpty {
                    return active
                }
                if let sessionKey = scene?.activeSessionKey,
                   let cached = store.messagesBySessionKey[sessionKey] {
                    return cached
                }
                if case let .attachment(chatJid, _, _, _) = request,
                   let cached = store.messagesBySessionKey[chatJid] {
                    return cached
                }
                return []
            }()
            let markdownStore = store.accountSession?.markdownImageStore
            return HCImageGalleryPolicy.collection(
                for: request,
                in: messages,
                fallbackSessionKey: scene?.activeSessionKey,
                isApprovedRemote: { url, slot in
                    guard let markdownStore else { return false }
                    return markdownStore.decoded(forKey: slot) != nil
                        || markdownStore.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) != nil
                }
            )
        }

        let hasLocalModal: @MainActor () -> Bool = {
            actionBinding.wrappedValue != nil
                || imageHandler.presentedRequest != nil
                || mermaidHandler.presentedRequest != nil
        }

        fileCoordinator.hooks = ChatFileAttachmentCoordinator.Hooks(
            download: { target in await store.accountSession?.downloadReviewFile(target) },
            isTargetCurrent: { target in store.reviewIsCurrent(target) },
            errorMessage: { id in store.domainErrors[id] },
            showToast: { message in store.showToast(message) },
            currentSessionKey: { scene?.activeSessionKey },
            hasBlockingOverlay: {
                if hasLocalModal() { return true }
                #if canImport(UIKit)
                return HCSystemFileShare.hasActiveModalPresentation(in: windowBox.window)
                #else
                return false
                #endif
            },
            isTransitionBusy: {
                #if canImport(UIKit)
                return HCSystemFileShare.isTransitionBusy(in: windowBox.window)
                #else
                return false
                #endif
            },
            presentNativeShare: { url in
                #if canImport(UIKit)
                return HCSystemFileShare.presentIfAvailable(url: url, in: windowBox.window)
                #else
                return HCSystemFileShare.presentIfAvailable(url: url)
                #endif
            },
            spawnDownloadTask: { operation in
                store.taskScope.spawn { await operation() }
            }
        )
    }
}

/// Hosts all seven row-level modal presentations and lifecycle observers in shallow sibling
/// `.background` leaf drivers so `ChatRowActionPresenter` never nests presentation modifiers
/// around the chat scroll surface.
private struct ChatRowActionModalHost: View {
    let store: AppStore
    let scene: SceneSession?
    let coordinatorIdentity: ChatRowActionPresenter.CoordinatorIdentity
    @Binding var action: ChatRowAction?
    let imagePreviewHandler: ChatImagePreviewHandler
    let mermaidPreviewHandler: ChatMermaidPreviewHandler
    let fileCoordinator: ChatFileAttachmentCoordinator
    let hostWindowBox: HCWindowBox
    let onConfigureCoordinators: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                ChatRowActionLifecycleDriver(
                    store: store,
                    scene: scene,
                    coordinatorIdentity: coordinatorIdentity,
                    action: $action,
                    imagePreviewHandler: imagePreviewHandler,
                    mermaidPreviewHandler: mermaidPreviewHandler,
                    fileCoordinator: fileCoordinator,
                    onConfigureCoordinators: onConfigureCoordinators
                )
            }
            .background {
                ChatRowFilePresentationsDriver(
                    fileCoordinator: fileCoordinator,
                    hostWindowBox: hostWindowBox
                )
            }
            .background {
                ChatRowMediaPresentationsDriver(
                    imagePreviewHandler: imagePreviewHandler,
                    mermaidPreviewHandler: mermaidPreviewHandler
                )
            }
            .background {
                ChatRowActionSheetsDriver(
                    store: store,
                    action: $action,
                    fileCoordinator: fileCoordinator
                )
            }
    }
}

private struct ChatRowActionLifecycleDriver: View {
    let store: AppStore
    let scene: SceneSession?
    let coordinatorIdentity: ChatRowActionPresenter.CoordinatorIdentity
    @Binding var action: ChatRowAction?
    let imagePreviewHandler: ChatImagePreviewHandler
    let mermaidPreviewHandler: ChatMermaidPreviewHandler
    let fileCoordinator: ChatFileAttachmentCoordinator
    let onConfigureCoordinators: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                onConfigureCoordinators()
                fileCoordinator.isVisible = true
            }
            .onChange(of: coordinatorIdentity) { _, _ in
                onConfigureCoordinators()
            }
            .onDisappear { fileCoordinator.handleDisappear() }
            .onChange(of: scene?.activeSessionKey) { _, _ in
                fileCoordinator.handleSessionChange()
            }
            .onChange(of: store.loginGeneration) { _, _ in
                action = nil
                imagePreviewHandler.dismiss()
                mermaidPreviewHandler.dismiss()
                fileCoordinator.resetAll()
            }
    }
}

private struct ChatRowFilePresentationsDriver: View {
    let fileCoordinator: ChatFileAttachmentCoordinator
    let hostWindowBox: HCWindowBox

    var body: some View {
        @Bindable var bindableFileCoordinator = fileCoordinator
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            #if canImport(UIKit)
            .background(HCUIWindowProbe(box: hostWindowBox))
            #endif
            .quickLookPreview($bindableFileCoordinator.quickLookURL)
            .fileExporter(
                isPresented: $bindableFileCoordinator.isExportingFile,
                item: fileCoordinator.exportFile,
                contentTypes: [.data],
                defaultFilename: HCTransferableFilename.sanitize(fileCoordinator.exportFile?.filename, fallback: "file")
            ) { result in
                fileCoordinator.handleExportCompletion(result)
            }
    }
}

private struct ChatRowMediaPresentationsDriver: View {
    let imagePreviewHandler: ChatImagePreviewHandler
    let mermaidPreviewHandler: ChatMermaidPreviewHandler

    var body: some View {
        @Bindable var bindableImageHandler = imagePreviewHandler
        @Bindable var bindableMermaidHandler = mermaidPreviewHandler
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .hcImageViewerCover(item: $bindableImageHandler.presentedRequest) { request in
                ChatImageGalleryLightboxView(
                    collection: imagePreviewHandler.presentedGallery
                        ?? HCImageGalleryPolicy.singleItemCollection(for: request)
                )
                .id(request.id)
            }
            .sheet(item: $bindableMermaidHandler.presentedRequest) { request in
                HCMermaidFullscreenSheet(request: request)
                    .id(request.id)
            }
    }
}

private struct ChatRowActionSheetsDriver: View {
    let store: AppStore
    @Binding var action: ChatRowAction?
    let fileCoordinator: ChatFileAttachmentCoordinator

    /// The current action while it is of the given kind. The sheet closure receives the action
    /// itself, so its content keeps the message through the dismiss animation.
    private func item(_ matches: @escaping (ChatRowAction) -> Bool) -> Binding<ChatRowAction?> {
        Binding(
            get: { action.flatMap { matches($0) ? $0 : nil } },
            set: { if $0 == nil, let current = action, matches(current) { action = nil } }
        )
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .sheet(item: item { $0.previewTarget != nil }) { item in
                if let target = item.previewTarget {
                    WorkspaceFilePreview(target: target) { mutatedTargetID in
                        fileCoordinator.invalidate(targetID: mutatedTargetID)
                    }
                    .id(target.id)
                }
            }
            .sheet(item: item(\.isSelectText)) { item in
                HCSelectableTextSheet(title: "自由选择文本", text: item.message.content)
            }
            .sheet(item: item { $0.shareCard != nil }) { item in
                if let context = item.shareCard {
                    HCMessageShareCardSheet(
                        message: item.message,
                        workspaceName: context.workspaceName,
                        modelName: context.modelName,
                        sessionName: context.sessionName
                    )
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
