import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
enum TurnTraceAndFollowUpsCoordinator {
    static func resolvedTraceChatJid(for message: ChatMessage, sessionKey: String?, store: AppStore) -> String {
        if let sessionKey, !sessionKey.isEmpty { return sessionKey }
        if !message.chatJid.isEmpty { return message.chatJid }
        return store.activeSessionKey ?? ""
    }

    static func loadTurnTrace(
        for message: ChatMessage,
        sessionKey: String? = nil,
        force: Bool = false,
        isPrefetch: Bool = false,
        store: AppStore
    ) async {
        let scope = store.taskScope
        guard scope.isActive, let turnId = message.turnId, !turnId.isEmpty else { return }
        let chatJid = resolvedTraceChatJid(for: message, sessionKey: sessionKey, store: store)
        guard !chatJid.isEmpty else { return }
        let cacheKey = store.turnTraceCacheKey(chatJid: chatJid, turnId: turnId)
        let sessionEpoch = store.sessionPaging.sessionIdentityEpochByKey[chatJid] ?? 0

        if !force, store.turnTracesByKey[cacheKey] != nil { return }

        // One shared task owns the loading flag until completion. An explicit caller
        // promotes even a background request, and no waiter writes state after awaiting.
        @MainActor func waitForTrace(_ task: Task<TurnTraceData?, Never>) async {
            if !isPrefetch {
                store.turnTraceLoadingKeys.insert(cacheKey)
                store.turnTraceFailedKeys.remove(cacheKey)
            }
            _ = await task.value
        }

        if let existing = store.turnTraceInFlightTasks[cacheKey] {
            await waitForTrace(existing.task)
            return
        }

        guard let client = store.apiClient else { return }
        let taskId = UUID()
        let task = Task<TurnTraceData?, Never> { [weak store] in
            defer {
                if let store, !scope.isClosed, store.turnTraceInFlightTasks[cacheKey]?.id == taskId {
                    if store.turnTraceLoadingKeys.contains(cacheKey) {
                        store.turnTraceLoadingKeys.remove(cacheKey)
                    }
                    store.turnTraceInFlightTasks.removeValue(forKey: cacheKey)
                }
            }
            do {
                let trace = try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId)
                guard let store, scope.isActive,
                      store.turnTraceInFlightTasks[cacheKey]?.id == taskId,
                      (store.sessionPaging.sessionIdentityEpochByKey[chatJid] ?? 0) == sessionEpoch else { return nil }
                store.turnTracesByKey[cacheKey] = trace
                store.turnTraceFailedKeys.remove(cacheKey)
                return trace
            } catch {
                guard let store, scope.isActive,
                      store.turnTraceInFlightTasks[cacheKey]?.id == taskId,
                      (store.sessionPaging.sessionIdentityEpochByKey[chatJid] ?? 0) == sessionEpoch else { return nil }
                if store.turnTraceLoadingKeys.contains(cacheKey) {
                    store.turnTraceFailedKeys.insert(cacheKey)
                }
                return nil
            }
        }
        store.turnTraceInFlightTasks[cacheKey] = (id: taskId, task: task)
        await waitForTrace(task)
    }

    /// Quietly pre-warms turn traces for the latest few assistant messages after session hydration so
    /// expanding historical thinking steps feels instant. Failures stay silent so explicit taps retry.
    static func scheduleTurnTracePrefetch(for sessionKey: String, generation: UUID? = nil, limit: Int = 3, store: AppStore) {
        let scope = store.taskScope
        if let generation, scope.id != generation { return }
        store.tracePrefetchTask?.cancel()
        store.tracePrefetchTask = nil
        guard store.apiClient != nil else { return }
        let candidates = (store.messagesBySessionKey[sessionKey] ?? [])
            .filter { message in
                guard message.isFromMe, message.hasTrace == true, let turnId = message.turnId, !turnId.isEmpty else {
                    return false
                }
                let cacheKey = store.turnTraceCacheKey(chatJid: sessionKey, turnId: turnId)
                return store.turnTracesByKey[cacheKey] == nil
                    && store.turnTraceInFlightTasks[cacheKey] == nil
                    && !store.turnTraceLoadingKeys.contains(cacheKey)
            }
            .suffix(limit)
            .reversed()
        let targets = Array(candidates)
        guard !targets.isEmpty else { return }

        store.tracePrefetchTask = store.taskScope.spawnKeyed("trace-prefetch") { [weak store] in
            for message in targets {
                guard let store, scope.isActive else { return }
                let stillVisible = store.activeSessionKey == sessionKey
                    || (store.appEnvironment?.isSessionVisibleInAnyScene(sessionKey) == true)
                guard stillVisible else { return }
                await loadTurnTrace(for: message, sessionKey: sessionKey, force: false, isPrefetch: true, store: store)
            }
        }
    }

    static func loadFollowUps(for chatJid: String? = nil, store: AppStore) async {
        let startUserEpoch = store.sharedData.messageCacheUserEpoch
        let scope = store.taskScope
        guard let client = store.apiClient,
              let targetJid = chatJid ?? store.activeSessionKey else { return }
        let ticket = store.sharedData.threadLedger.beginFollowUpFetch(for: targetJid)
        if let items = try? await client.fetchFollowUps(chatJid: targetJid) {
            guard scope.isActive, store.sharedData.messageCacheUserEpoch == startUserEpoch else { return }
            SocketEventProjector(store: store).applyFetchedFollowUps(items, ticket: ticket, for: targetJid)
        }
    }

    /// Acts on a queued follow-up of `sessionKey`. Window UI must pass its own scene's session key:
    /// the store-level selection is not updated when a window switches sessions, so falling back to
    /// it would send the action to a different conversation. Interrupt permission is read from the
    /// workspace of the target key, never from the selected workspace.
    @discardableResult
    static func actOnFollowUp(
        messageId: String,
        action: FollowUpQueueAction,
        content: String? = nil,
        sessionKey: String? = nil,
        store: AppStore
    ) async -> Bool {
        let scope = store.taskScope
        guard let key = sessionKey ?? store.activeSessionKey, !store.actingFollowUpIds.contains(messageId) else { return false }

        guard let client = store.apiClient else { return false }
        let previousList = store.followUpsBySessionKey[key] ?? []
        if previousList.first(where: { $0.id == messageId })?.deliveryStatus == "promoting" {
            return false
        }
        let (targetWorkspaceJid, _) = SessionAddress.split(key)
        let targetWorkspace = store.workspaces.first { $0.jid == targetWorkspaceJid }
        let interruptAllowed = targetWorkspace.map { workspace in
            workspace.readOnly != true && (workspace.canModify ?? true)
        } ?? false
        let downgradedFromInterrupt = (action == .interruptAndRun && !interruptAllowed)
        let effectiveAction: FollowUpQueueAction = downgradedFromInterrupt ? .steer : action
        if downgradedFromInterrupt {
            store.showToast("当前工作区无权中断运行，已改为引导运行")
        }

        let previousIndex = previousList.firstIndex(where: { $0.id == messageId })
        let previousItem = previousIndex.map { previousList[$0] }

        // Optimistically update the queued follow-up list for instant visual feedback, and roll back
        // only this item on failure so concurrent updates to other follow-ups are preserved.
        if let idx = previousIndex {
            var optimistic = previousList
            switch effectiveAction {
            case .steer, .interruptAndRun:
                let old = optimistic[idx]
                optimistic[idx] = QueuedFollowUp(
                    id: old.id,
                    chatJid: old.chatJid,
                    sender: old.sender,
                    senderName: old.senderName,
                    content: old.content,
                    timestamp: old.timestamp,
                    deliveryStatus: "promoting",
                    deliveryMode: effectiveAction.rawValue,
                    deliveryUpdatedAt: old.deliveryUpdatedAt,
                    attachments: old.attachments
                )
            case .cancel:
                optimistic.remove(at: idx)
            case .moveUp where idx > 0:
                optimistic.swapAt(idx, idx - 1)
            case .moveDown where idx < optimistic.count - 1:
                optimistic.swapAt(idx, idx + 1)
            case .edit:
                if let trimmed = content?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    let old = optimistic[idx]
                    optimistic[idx] = QueuedFollowUp(
                        id: old.id,
                        chatJid: old.chatJid,
                        sender: old.sender,
                        senderName: old.senderName,
                        content: trimmed,
                        timestamp: old.timestamp,
                        deliveryStatus: old.deliveryStatus,
                        deliveryMode: old.deliveryMode,
                        deliveryUpdatedAt: old.deliveryUpdatedAt,
                        attachments: old.attachments
                    )
                }
            default:
                break
            }
            store.followUpsBySessionKey[key] = optimistic
        }

        store.actingFollowUpIds.insert(messageId)
        defer { if !scope.isClosed { store.actingFollowUpIds.remove(messageId) } }

        // Hold "promoting" from the moment the request is sent: a queue broadcast arriving while it
        // is in flight must not flip the row back. Dropped again unless the server accepts it.
        let sessionEpoch = store.sessionPaging.sessionIdentityEpochByKey[key] ?? 0
        let actionToken = store.sharedData.threadLedger.beginFollowUpAction(for: key, messageId: messageId)
        var actionEnded = false
        defer {
            if !actionEnded {
                _ = store.sharedData.threadLedger.endFollowUpAction(actionToken, for: key)
            }
        }
        let promotionKey = store.beginFollowUpPromotion(chatJid: key, messageId: messageId, action: effectiveAction)
        var promotionAccepted = false
        defer { if !promotionAccepted { store.endFollowUpPromotion(promotionKey) } }

        do {
            let expectedRunId = (effectiveAction == .steer || effectiveAction == .interruptAndRun)
                ? store.steerRunIdHint(for: key)
                : nil
            let response = try await client.actOnFollowUp(
                chatJid: key,
                messageId: messageId,
                action: effectiveAction,
                expectedRunId: expectedRunId,
                content: content
            )
            if response.ok { promotionAccepted = true }  // keep the mark even if the scope ended
            guard scope.isActive,
                  (store.sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch else { return false }
            let wasSuperseded = store.sharedData.threadLedger.endFollowUpAction(actionToken, for: key)
            actionEnded = true
            if !response.ok {
                store.endFollowUpPromotion(promotionKey)
                // Suppress full rollback if superseded by a newer authoritative queue/deletion;
                // for a superseded failed promotion, still clear the local `"promoting"` overlay
                // so the row is not left permanently blocked while keeping newer server content.
                if !wasSuperseded {
                    store.rollbackOptimisticFollowUp(
                        messageId: messageId,
                        previousItem: previousItem,
                        previousIndex: previousIndex,
                        action: effectiveAction,
                        for: key
                    )
                } else if effectiveAction == .steer || effectiveAction == .interruptAndRun {
                    clearStuckPromotingOverlay(promotionKey: promotionKey, messageId: messageId, for: key, store: store)
                }
                await loadFollowUps(for: key, store: store)
                guard scope.isActive,
                      (store.sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch else { return false }
                store.showToast(response.message ?? response.error ?? "排队消息操作失败")
                return false
            }
            if let promotionKey {
                store.sessionPaging.overlaidFollowUpAuthoritativeState.removeValue(forKey: promotionKey)
            }
            await loadFollowUps(for: key, store: store)
            guard scope.isActive,
                  (store.sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch else { return false }
            return true
        } catch {
            guard scope.isActive,
                  (store.sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch else { return false }
            let wasSuperseded = store.sharedData.threadLedger.endFollowUpAction(actionToken, for: key)
            actionEnded = true
            store.endFollowUpPromotion(promotionKey)
            if !wasSuperseded {
                store.rollbackOptimisticFollowUp(
                    messageId: messageId,
                    previousItem: previousItem,
                    previousIndex: previousIndex,
                    action: effectiveAction,
                    for: key
                )
            } else if effectiveAction == .steer || effectiveAction == .interruptAndRun {
                clearStuckPromotingOverlay(promotionKey: promotionKey, messageId: messageId, for: key, store: store)
            }
            store.showToast(error.localizedDescription)
            await loadFollowUps(for: key, store: store)
            guard scope.isActive,
                  (store.sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch else { return false }
            return false
        }
    }

    private static func clearStuckPromotingOverlay(promotionKey: String?, messageId: String, for key: String, store: AppStore) {
        // Only strip our local overlay when `keepingAcceptedPromotions` actually overlaid a
        // non-promoting authoritative server row; preserve server-confirmed `"promoting"` rows.
        guard let promotionKey,
              let authoritative = store.sessionPaging.overlaidFollowUpAuthoritativeState.removeValue(forKey: promotionKey),
              var list = store.followUpsBySessionKey[key],
              let idx = list.firstIndex(where: { $0.id == messageId && $0.deliveryStatus == "promoting" }) else {
            return
        }
        let item = list[idx]
        list[idx] = QueuedFollowUp(
            id: item.id, chatJid: item.chatJid, sender: item.sender, senderName: item.senderName,
            content: item.content, timestamp: item.timestamp,
            deliveryStatus: authoritative.status, deliveryMode: authoritative.mode,
            deliveryUpdatedAt: item.deliveryUpdatedAt, attachments: item.attachments
        )
        store.followUpsBySessionKey[key] = list
    }
}
