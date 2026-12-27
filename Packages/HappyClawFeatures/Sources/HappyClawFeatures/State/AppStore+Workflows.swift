import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit

@MainActor
extension AppStore {
    @discardableResult
    func workflowRequest<Value: Sendable>(key: String, fetch: () async throws -> Value, apply: (Value) -> Void) async -> Bool {
        await InboxWorkflowCoordinator.workflowRequest(key: key, store: self, fetch: fetch, apply: apply)
    }

    public func canDeleteMessage(_ message: ChatMessage) -> Bool {
        InboxWorkflowCoordinator.canDeleteMessage(message, store: self)
    }

    public func deleteMessage(_ message: ChatMessage) async {
        await InboxWorkflowCoordinator.deleteMessage(message, store: self)
    }

    public var inboxItems: [PendingInboxItem] {
        InboxWorkflowCoordinator.inboxItems(store: self)
    }

    public var pendingInboxCount: Int {
        InboxWorkflowCoordinator.pendingInboxCount(store: self)
    }

    public var activeTodos: [TodoItem] {
        InboxWorkflowCoordinator.activeTodos(store: self)
    }

    public func openInboxSession(_ key: String) async {
        await InboxWorkflowCoordinator.openInboxSession(key, store: self)
    }

    public func refreshInbox(skipWorkspacesRefresh: Bool = false, skipMessageSessionKeys: Set<String> = []) async {
        await InboxWorkflowCoordinator.refreshInbox(skipWorkspacesRefresh: skipWorkspacesRefresh, skipMessageSessionKeys: skipMessageSessionKeys, store: self)
    }

    func updateLocalBadge(count: Int) {
        InboxWorkflowCoordinator.updateLocalBadge(count: count, store: self)
    }

    public func loadSessionCreationModels(workspaceJid: String) async {
        await InboxWorkflowCoordinator.loadSessionCreationModels(workspaceJid: workspaceJid, store: self)
    }

    func loadInboxTrace(chatJid: String, turnId: String) async {
        await InboxWorkflowCoordinator.loadInboxTrace(chatJid: chatJid, turnId: turnId, store: self)
    }
}
