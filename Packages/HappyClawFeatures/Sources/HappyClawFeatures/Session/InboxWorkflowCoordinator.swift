import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
#if canImport(AppKit) && !canImport(UIKit)
import AppKit
#endif

@MainActor
enum InboxWorkflowCoordinator {
    /// All workflow responses belong to the login that issued them.
    @discardableResult
    static func workflowRequest<Value: Sendable>(
        key: String, store: AppStore,
        fetch: () async throws -> Value,
        apply: (Value) -> Void
    ) async -> Bool {
        let scope = store.taskScope
        guard !store.workflowBusyKeys.contains(key) else { return false }
        store.workflowBusyKeys.insert(key)
        store.domainErrors[key] = nil
        defer { if !scope.isClosed { store.workflowBusyKeys.remove(key) } }
        do {
            let value = try await fetch()
            guard scope.isActive else { return false }
            apply(value)
            return true
        } catch {
            guard scope.isActive else { return false }
            if let apiErr = error as? HappyClawAPIError, apiErr.knownCode == .conflict || apiErr.statusCode == 409 {
                store.domainErrors[key] = "内容已被其他会话修改。请重新加载最新版本后再编辑。"
            } else {
                store.domainErrors[key] = WorkspaceFileErrorText.generic(for: error)
            }
            return false
        }
    }

    static func canDeleteMessage(_ message: ChatMessage, store: AppStore) -> Bool {
        guard store.pendingOutgoing[message.id] == nil, let user = store.currentUser else { return false }
        return user.role == "admin" || (!message.isFromMe && message.sender == user.id)
    }

    static func deleteMessage(_ message: ChatMessage, store: AppStore) async {
        guard canDeleteMessage(message, store: store) else { store.chatError = "你没有权限删除这条消息"; return }
        let key = message.chatJid
        let scope = store.taskScope
        guard let client = store.apiClient else { store.chatError = "尚未连接服务器"; return }
        let success = await workflowRequest(
            key: "deleteMessage", store: store,
            fetch: { try await client.deleteMessage(chatJid: key, messageId: message.id) },
            apply: { _ in store.handleSocketEvent(.messageDeleted(chatJid: key, messageId: message.id)) }
        )
        guard scope.isActive else { return }
        if !success, let error = store.domainErrors["deleteMessage"] { store.chatError = error }
    }

    static func inboxItems(store: AppStore) -> [PendingInboxItem] {
        var localQuestions: [String: PendingInbox.LocalSettledQuestion] = [:]
        let traces = store.turnTracesByKey
        for (key, messages) in store.messagesBySessionKey {
            localQuestions[key] = PendingInbox.settledQuestion(messages: messages) { traces[store.turnTraceCacheKey(chatJid: key, turnId: $0)]?.resolvedSteps }
        }
        let settledQuestions = PendingInbox.mergedSettledQuestions(local: localQuestions,
            server: store.sharedData.inboxQuestionsStore.serverQuestions, messagesByKey: store.messagesBySessionKey)
        let ledger = store.sharedData.automationsStore
        // Only sessions waiting on a question contribute a reducer item; reading just those keeps the
        // badge observer from re-running on every streamed batch of every other session.
        let reducers = store.sharedData.waitingQuestionSessionKeys.reduce(into: [String: StreamTurnReducer]()) { $0[$1] = store.reducerBySessionKey[$1] }
        return PendingInbox.build(workspaces: store.workspaces, sessions: store.sessionsByWorkspace, reducers: reducers,
            runnerStates: store.runnerStates, workItems: store.sharedData.workItemsStore.items, automations: ledger.items,
            runs: ledger.runsByID, settledQuestions: settledQuestions,
            hasSyncedActiveRunSnapshot: store.sharedData.hasSyncedActiveRunSnapshot)
    }

    static func pendingInboxCount(store: AppStore) -> Int {
        inboxItems(store: store).filter { $0.kind != .running }.count
    }

    static func activeTodos(store: AppStore) -> [TodoItem] {
        if !store.activeReducer.todos.isEmpty { return store.activeReducer.todos }
        return TodoItem.fromTrailingAssistantMessages(store.activeMessages)
    }

    static func openInboxSession(_ key: String, store: AppStore) async {
        let (jid, sid) = SessionAddress.split(key)
        guard let sid else { store.showToast("该记录尚未关联会话"); return }
        store.chatInboxPresented = false
        await store.selectSession(workspaceJid: jid, sessionId: sid, switchToChat: true)
    }

    static func refreshInbox(
        skipWorkspacesRefresh: Bool = false,
        skipMessageSessionKeys: Set<String> = [],
        store: AppStore
    ) async {
        _ = await refreshInboxWithOutcome(
            skipWorkspacesRefresh: skipWorkspacesRefresh,
            skipMessageSessionKeys: skipMessageSessionKeys,
            store: store
        )
    }

    /// Structured-outcome inbox refresh bypassing the `Void` `AppStore.refreshInbox` wrapper so
    /// `AppResumeController` and `SystemIntegrationCoordinator` only advance `statusUpdatedAt`
    /// on genuine full-fresh server fetches (RFC-0002 §4.1).
    static func refreshInboxWithOutcome(
        skipWorkspacesRefresh: Bool = false,
        skipMessageSessionKeys: Set<String> = [],
        store: AppStore
    ) async -> HCRefreshOutcome {
        let scope = store.taskScope
        guard scope.isActive, !Task.isCancelled else { return .cancelled }
        guard store.apiClient != nil else { return .failed }
        // A request that arrives mid-refresh leaves one pending follow-up so bursts cost one extra pass.
        guard !store.isRefreshingInbox else {
            store.inboxRefreshPending = true
            return .reusedCache
        }
        store.isRefreshingInbox = true
        defer { if !scope.isClosed { store.isRefreshingInbox = false } }
        var finalOutcome = await performInboxRefreshWithOutcome(
            skipWorkspacesRefresh: skipWorkspacesRefresh,
            skipMessageSessionKeys: skipMessageSessionKeys,
            store: store
        )
        while store.inboxRefreshPending, scope.isActive, !Task.isCancelled, store.apiClient != nil {
            store.inboxRefreshPending = false
            finalOutcome = await performInboxRefreshWithOutcome(
                skipWorkspacesRefresh: false,
                skipMessageSessionKeys: [],
                store: store
            )
        }
        return finalOutcome
    }

    private static func performInboxRefreshWithOutcome(
        skipWorkspacesRefresh: Bool,
        skipMessageSessionKeys: Set<String>,
        store: AppStore
    ) async -> HCRefreshOutcome {
        let scope = store.taskScope
        guard scope.isActive, !Task.isCancelled else { return .cancelled }
        var hadSuccess = false
        var hadFailure = false

        if !skipWorkspacesRefresh {
            let errorBefore = store.chatError
            store.chatError = nil
            await store.refreshWorkspaces()
            guard scope.isActive, !Task.isCancelled else { return .cancelled }
            if store.chatError != nil {
                hadFailure = true
            } else {
                if errorBefore != nil { store.chatError = errorBefore }
                hadSuccess = true
            }
        }

        await store.loadAutomationsAndWorkItemsIfNeeded(force: true)
        guard scope.isActive, !Task.isCancelled else { return .cancelled }
        let ledger = store.sharedData.automationsStore
        if ledger.overviewError != nil || store.domainErrors[PlatformDomainKey.workItems] != nil {
            hadFailure = true
        } else {
            hadSuccess = true
        }

        let access = AutomationAccess(store: store)
        for automation in ledger.items {
            await ledger.loadRuns(id: automation.id, access: access)
            guard scope.isActive, !Task.isCancelled else { return .cancelled }
        }

        let questionsOutcome = await store.refreshInboxQuestionsWithOutcome(skipSessionKeys: skipMessageSessionKeys)
        guard scope.isActive, !Task.isCancelled else { return .cancelled }
        switch questionsOutcome {
        case .fetchedFresh, .coalescedFresh:
            hadSuccess = true
        case .partialFailure:
            hadSuccess = true
            hadFailure = true
        case .failed:
            hadFailure = true
        case .cancelled:
            return .cancelled
        case .reusedCache:
            break
        }

        updateLocalBadge(count: pendingInboxCount(store: store), store: store)

        if hadFailure {
            return hadSuccess ? .partialFailure : .failed
        }
        if hadSuccess {
            return .fetchedFresh
        }
        return .reusedCache
    }

    /// Process-level badge coordinator keyed by sink identity:
    /// - Production `SystemPendingBadgeAuthorization` shares `.system` across replacement `AppStore`s so
    ///   old-account teardown can never clear a newer account's badge.
    /// - Test mocks (reference types) isolate by `ObjectIdentifier` so parallel tests never interfere,
    ///   while two stores sharing the same mock serialize identically to production.
    @MainActor
    enum LocalBadgeOwner {
        private enum SinkKey: Hashable {
            case system
            case object(ObjectIdentifier)
        }

        private struct Channel {
            var generation: UInt64 = 0
            var tailTask: Task<Void, Never>?
        }

        private static var channels: [SinkKey: Channel] = [:]

        private static func key(for authorization: any PendingBadgeAuthorizing) -> SinkKey {
            if authorization is SystemPendingBadgeAuthorization {
                return .system
            }
            return .object(ObjectIdentifier(authorization as AnyObject))
        }

        static func currentGeneration(for authorization: any PendingBadgeAuthorizing) -> UInt64 {
            channels[key(for: authorization)]?.generation ?? 0
        }

        @discardableResult
        static func enqueueWrite(
            count: Int,
            authorization: any PendingBadgeAuthorizing,
            scope: AccountTaskScope,
            onError: @escaping @MainActor (Error) -> Void
        ) -> Task<Void, Never> {
            guard scope.isActive else { return Task {} }
            let sinkKey = key(for: authorization)
            var channel = channels[sinkKey] ?? Channel()
            channel.generation &+= 1
            let claimed = channel.generation
            let previous = channel.tailTask
            // Use a non-cancellable serialization barrier on the sink channel so pre-start
            // cancellation of an intermediate write can never sever the chain and let a newer
            // write overtake a still-suspended earlier `setCount`.
            let task = Task<Void, Never> { @MainActor in
                await previous?.value
                guard scope.isActive, channels[sinkKey]?.generation == claimed else { return }
                do { try await authorization.setCount(count) }
                catch {
                    guard scope.isActive, channels[sinkKey]?.generation == claimed else { return }
                    onError(error)
                }
            }
            channel.tailTask = task
            channels[sinkKey] = channel
            return task
        }

        static func clearOnTeardown(
            expectedGeneration: UInt64,
            previousBadgeTask: Task<Void, Never>?,
            authorization: any PendingBadgeAuthorizing
        ) async {
            let sinkKey = key(for: authorization)
            var channel = channels[sinkKey] ?? Channel()
            let previous = channel.tailTask
            let clearTask = Task<Void, Never> { @MainActor in
                await previousBadgeTask?.value
                await previous?.value
                guard (channels[sinkKey]?.generation ?? 0) == expectedGeneration else { return }
                try? await authorization.setCount(0)
            }
            channel.tailTask = clearTask
            channels[sinkKey] = channel
            await clearTask.value
        }
    }

    static func updateLocalBadge(count: Int, store: AppStore) {
        let scope = store.taskScope
        guard scope.isActive else { return }
        let count = store.pendingBadgeEnabled ? count : 0
        let generation = scope.id
        guard store.badgeRequestedCount != count || store.badgeRequestedGeneration != generation else { return }
        store.badgeRequestedCount = count
        store.badgeRequestedGeneration = generation
        store.badgeUpdateTask = LocalBadgeOwner.enqueueWrite(
            count: count,
            authorization: store.badgeAuthorization,
            scope: scope
        ) { [weak store] error in
            guard let store, scope.isActive else { return }
            store.badgeRequestedCount = nil
            store.domainErrors["badge"] = "更新本地角标失败：\(error.localizedDescription)"
        }
    }

    static func loadSessionCreationModels(workspaceJid: String, store: AppStore) async {
        guard let client = store.apiClient else { store.domainErrors["sessionModels"] = "尚未连接服务器"; return }
        await workflowRequest(
            key: "sessionModels", store: store,
            fetch: { try await client.fetchModelOptions(workspaceJid: workspaceJid) },
            apply: { store.modelOptionsByWorkspace[workspaceJid] = $0 }
        )
    }

    static func loadInboxTrace(chatJid: String, turnId: String, store: AppStore) async {
        guard let client = store.apiClient else { return }
        let key = store.turnTraceCacheKey(chatJid: chatJid, turnId: turnId)
        let sessionEpoch = store.sessionPaging.sessionIdentityEpochByKey[chatJid] ?? 0
        await workflowRequest(
            key: "inboxTrace-" + key, store: store,
            fetch: { try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId) },
            apply: {
                guard (store.sessionPaging.sessionIdentityEpochByKey[chatJid] ?? 0) == sessionEpoch else { return }
                store.turnTracesByKey[key] = $0
            }
        )
    }
}
