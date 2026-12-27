import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
#if os(iOS)
import UserNotifications
#elseif os(macOS)
import AppKit
#endif

@MainActor
extension AppStore {
    /// All workflow responses belong to the login that issued them.
    @discardableResult
    func workflowRequest<Value: Sendable>(key: String, fetch: () async throws -> Value,
                                          apply: (Value) -> Void) async -> Bool {
        let scope = taskScope
        guard !workflowBusyKeys.contains(key) else { return false }
        workflowBusyKeys.insert(key)
        domainErrors[key] = nil
        defer { if !scope.isClosed { workflowBusyKeys.remove(key) } }
        do {
            let value = try await fetch()
            guard scope.isActive else { return false }
            apply(value)
            return true
        } catch {
            guard scope.isActive else { return false }
            if let apiErr = error as? HappyClawAPIError, apiErr.knownCode == .conflict || apiErr.statusCode == 409 {
                domainErrors[key] = "内容已被其他会话修改。请重新加载最新版本后再编辑。"
            } else {
                domainErrors[key] = WorkspaceFileErrorText.generic(for: error)
            }
            return false
        }
    }

    public func canDeleteMessage(_ message: ChatMessage) -> Bool {
        guard pendingOutgoing[message.id] == nil, let user = currentUser else { return false }
        return user.role == "admin" || (!message.isFromMe && message.sender == user.id)
    }
    public func deleteMessage(_ message: ChatMessage) async {
        guard canDeleteMessage(message) else { chatError = "你没有权限删除这条消息"; return }
        let key = message.chatJid
        let scope = taskScope
        guard let client = apiClient else { chatError = "尚未连接服务器"; return }
        let success = await workflowRequest(key: "deleteMessage", fetch: { try await client.deleteMessage(chatJid: key, messageId: message.id) }, apply: { _ in
            handleSocketEvent(.messageDeleted(chatJid: key, messageId: message.id))
        })
        guard scope.isActive else { return }
        if !success, let error = domainErrors["deleteMessage"] { chatError = error }
    }

    public var inboxItems: [PendingInboxItem] {
        var localQuestions: [String: PendingInbox.LocalSettledQuestion] = [:]
        let traces = turnTracesByKey
        for (key, messages) in messagesBySessionKey {
            localQuestions[key] = PendingInbox.settledQuestion(messages: messages) { traces[turnTraceCacheKey(chatJid: key, turnId: $0)]?.resolvedSteps }
        }
        let settledQuestions = PendingInbox.mergedSettledQuestions(local: localQuestions,
            server: sharedData.inboxQuestionsStore.serverQuestions, messagesByKey: messagesBySessionKey)
        let ledger = sharedData.automationsStore
        // Only sessions waiting on a question contribute a reducer item; reading just those keeps the
        // badge observer from re-running on every streamed batch of every other session.
        let reducers = sharedData.waitingQuestionSessionKeys.reduce(into: [String: StreamTurnReducer]()) { $0[$1] = reducerBySessionKey[$1] }
        return PendingInbox.build(workspaces: workspaces, sessions: sessionsByWorkspace, reducers: reducers,
            runnerStates: runnerStates, workItems: sharedData.workItemsStore.items, automations: ledger.items,
            runs: ledger.runsByID, settledQuestions: settledQuestions)
    }
    public var pendingInboxCount: Int { inboxItems.filter { $0.kind != .running }.count }
    public var activeTodos: [TodoItem] {
        if !activeReducer.todos.isEmpty { return activeReducer.todos }
        for message in activeMessages.reversed() {
            if !message.isFromMe { break }
            for step in (message.steps ?? []).reversed() where step.toolName == "TodoWrite" {
                if let todos = TodoItem.fromToolInput(step.toolInput) { return todos }
            }
        }
        return []
    }
    public func openInboxSession(_ key: String) async {
        let (jid, sid) = SessionAddress.split(key)
        guard let sid else { showToast("该记录尚未关联会话"); return }
        chatInboxPresented = false
        await selectSession(workspaceJid: jid, sessionId: sid, switchToChat: true)
    }
    public func refreshInbox(
        skipWorkspacesRefresh: Bool = false,
        skipMessageSessionKeys: Set<String> = []
    ) async {
        let scope = taskScope
        guard apiClient != nil else { return }
        // A request that arrives mid-refresh used to be dropped and its change lost until the next
        // trigger. It now leaves one pending follow-up, so a burst of triggers costs exactly one more pass.
        guard !isRefreshingInbox else { inboxRefreshPending = true; return }
        isRefreshingInbox = true
        defer { if !scope.isClosed { isRefreshingInbox = false } }
        await performInboxRefresh(skipWorkspacesRefresh: skipWorkspacesRefresh, skipMessageSessionKeys: skipMessageSessionKeys)
        while inboxRefreshPending, scope.isActive, apiClient != nil {
            inboxRefreshPending = false
            await performInboxRefresh(skipWorkspacesRefresh: false, skipMessageSessionKeys: [])
        }
    }

    private func performInboxRefresh(skipWorkspacesRefresh: Bool, skipMessageSessionKeys: Set<String>) async {
        let scope = taskScope
        if !skipWorkspacesRefresh {
            await refreshWorkspaces()
            guard scope.isActive else { return }
        }
        await loadAutomationsAndWorkItemsIfNeeded(force: true)
        guard scope.isActive else { return }
        let ledger = sharedData.automationsStore
        let access = AutomationAccess(store: self)
        for automation in ledger.items {
            await ledger.loadRuns(id: automation.id, access: access)
            guard scope.isActive else { return }
        }
        await refreshInboxQuestions(skipSessionKeys: skipMessageSessionKeys)
        guard scope.isActive else { return }
        updateLocalBadge(count: pendingInboxCount)
    }
    func updateLocalBadge(count: Int) {
        let count = pendingBadgeEnabled ? count : 0
        #if os(iOS)
        let scope = taskScope
        let generation = scope.id
        guard badgeRequestedCount != count || badgeRequestedGeneration != generation else { return }
        badgeRequestedCount = count
        badgeRequestedGeneration = generation
        let previous = badgeUpdateTask
        badgeUpdateTask = taskScope.spawnKeyed("badge-update") { [weak self] in
            await previous?.value
            guard let self, scope.isActive else { return }
            do { try await self.badgeAuthorization.setCount(count) }
            catch {
                guard scope.isActive else { return }
                self.badgeRequestedCount = nil
                self.domainErrors["badge"] = "更新本地角标失败：\(error.localizedDescription)"
            }
        }
        #elseif os(macOS)
        NSApp?.dockTile.badgeLabel = count > 0 ? String(count) : nil
        #endif
    }
}

extension AppStore {
    public func loadSessionCreationModels(workspaceJid: String) async {
        guard let client = apiClient else { domainErrors["sessionModels"] = "尚未连接服务器"; return }
        await workflowRequest(key: "sessionModels", fetch: { try await client.fetchModelOptions(workspaceJid: workspaceJid) }, apply: { modelOptionsByWorkspace[workspaceJid] = $0 })
    }
}

extension AppStore {
    func loadInboxTrace(chatJid: String, turnId: String) async {
        guard let client = apiClient else { return }
        let key = turnTraceCacheKey(chatJid: chatJid, turnId: turnId)
        await workflowRequest(key: "inboxTrace-" + key, fetch: { try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId) }, apply: { turnTracesByKey[key] = $0 })
    }
}
