import SwiftUI
import HappyClawKit

/// A sheet or dialog a chat row asks for. Rows only emit these intents; the message list owns
/// the single `.sheet` / `.confirmationDialog` set, so a row carries no presentation state that
/// LazyVStack recycling could drop and no per-row presentation modifiers.
struct ChatRowAction: Identifiable {
    enum Kind {
        case previewFile(WorkspaceReviewTarget)
        case selectText
        case shareCard(MessageShareCardContext)
        case confirmDelete
    }

    let message: ChatMessage
    let kind: Kind

    var id: String {
        switch kind {
        case .previewFile(let target): "preview|" + message.id + "|" + target.id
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
}

/// Presents every row's sheet and dialog once, at list scope, from one optional action.
struct ChatRowActionPresenter: ViewModifier {
    @Environment(AppStore.self) private var store
    @Binding var action: ChatRowAction?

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
            .environment(\.chatRowActionHandler, ChatRowActionHandler { action = $0 })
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
