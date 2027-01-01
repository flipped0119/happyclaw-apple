import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

@MainActor
extension ChatOutboxCoordinator {
    /// Replays persisted/waiting outbox messages in strict FIFO order per session,
    /// reusing each entry's original `clientMessageId` so HappyClaw never executes duplicates.
    public func drainPendingOutbox(
        forSessionKey targetSessionKey: String? = nil,
        resetRetryBudget: Bool = false,
        now overrideNow: (() -> Date)? = nil
    ) async {
        guard let store = deliveryStore else { return }
        guard store.maySubmitOutbox else { return }
        let scope = store.taskScope
        let generation = store.ownership.identityGeneration
        let clock = overrideNow ?? store.now
        guard !store.sharedData.outboxReadFailed, case .connected = store.connectionState, store.apiClient != nil else { return }

        let sessionKeys: [String]
        if let targetSessionKey {
            sessionKeys = [targetSessionKey]
        } else {
            sessionKeys = Array(Set(store.pendingOutgoing.values.map(\.sessionKey))).sorted()
        }

        if !store.isNetworkSatisfied() {
            var changed = false
            for sessionKey in sessionKeys {
                guard let head = outboxHead(forSessionKey: sessionKey), !head.isSending, head.canAutoRetry else { continue }
                if clock().timeIntervalSince(head.createdAt) >= HCMessageOutboxStore.serverDedupWindow {
                    store.pendingOutgoing[head.id]?.canAutoRetry = false
                    store.pendingOutgoing[head.id]?.isWaitingAutoRetry = false
                    store.pendingOutgoing[head.id]?.error = "已超过 24 小时自动重发窗口，请确认历史记录后手动重试或删除。"
                    changed = true
                } else {
                    store.pendingOutgoing[head.id]?.isWaitingAutoRetry = true
                    store.pendingOutgoing[head.id]?.error = "网络已断开，恢复连接后将自动重发（已保留原消息编号避免重复）。"
                    changed = true
                }
            }
            if changed { store.persistPendingOutbox() }
            return
        }

        for sessionKey in sessionKeys {
            guard store.admitsIdentity(generation) else { return }
            while scope.isActive && store.admitsIdentity(generation) {
                guard !store.sendingSessionKeys.contains(sessionKey) else { break }
                guard let head = outboxHead(forSessionKey: sessionKey), !head.isSending else { break }
                if clock().timeIntervalSince(head.createdAt) >= HCMessageOutboxStore.serverDedupWindow {
                    store.pendingOutgoing[head.id]?.canAutoRetry = false
                    store.pendingOutgoing[head.id]?.isWaitingAutoRetry = false
                    store.pendingOutgoing[head.id]?.error = "已超过 24 小时自动重发窗口，请确认历史记录后手动重试或删除。"
                    store.persistPendingOutbox()
                    break
                }
                guard head.canAutoRetry else { break }

                let delivered = await deliverPendingMessage(head.id, resetRetryBudget: resetRetryBudget, automatic: true, now: clock)
                if !delivered { break }
            }
        }
    }

    func scheduleOutboxBackoffRetry(for sessionKey: String, pendingId: String, scope: AccountTaskScope, error: (any Error)? = nil) {
        guard let store = deliveryStore else { return }
        cancelOutboxRetryTask(for: sessionKey)
        guard let current = store.pendingOutgoing[pendingId],
              current.canAutoRetry,
              store.outboxRetryDelays.indices.contains(current.autoRetryCount) else { return }
        let delay = error.map { HappyClawAPIClient.retryDelay(for: $0, fallback: store.outboxRetryDelays[current.autoRetryCount]) } ?? store.outboxRetryDelays[current.autoRetryCount]
        store.pendingOutgoing[pendingId]?.autoRetryCount += 1
        store.pendingOutgoing[pendingId]?.isWaitingAutoRetry = true
        store.persistPendingOutbox()
        store.sharedData.outboxRetryTasks[sessionKey] = store.taskScope.spawnKeyed("outbox-retry:\(sessionKey)") { [weak store] in
            try? await Task.sleep(for: delay)
            guard let store, scope.isActive else { return }
            store.sharedData.outboxRetryTasks.removeValue(forKey: sessionKey)
            guard let item = store.pendingOutgoing[pendingId], !item.isSending, item.canAutoRetry else { return }
            await ChatOutboxCoordinator.forStore(store).drainPendingOutbox(forSessionKey: sessionKey, resetRetryBudget: false)
        }
    }

    @discardableResult
    func deliverPendingMessage(
        _ id: String,
        resetRetryBudget: Bool = false,
        automatic: Bool = false,
        now overrideNow: (() -> Date)? = nil,
        allowAutoRetry: Bool = true,
        admitDelivery: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        guard let store = deliveryStore else { return false }
        guard store.maySubmitOutbox else { return false }
        let scope = store.taskScope
        let generation = store.ownership.identityGeneration
        let clock = overrideNow ?? store.now
        guard var pending = store.pendingOutgoing[id], !store.sendingSessionKeys.contains(pending.sessionKey),
              outboxHead(forSessionKey: pending.sessionKey)?.id == id else { return false }
        let key = pending.sessionKey
        let (wsJid, sessionId) = SessionAddress.split(key)
        guard let sid = sessionId else { return false }
        cancelOutboxRetryTask(for: key)
        let text = pending.content
        let effectiveFollowUpMode = pending.mode
        let withinDedupWindowBeforeSend = clock().timeIntervalSince(pending.createdAt) < HCMessageOutboxStore.serverDedupWindow
        if !store.isNetworkSatisfied() {
            guard allowAutoRetry else {
                removeUndispatchedMessage(id, from: store)
                store.showToast("网络已断开，无法发送快捷消息")
                return false
            }
            let offlineError = withinDedupWindowBeforeSend
                ? "网络已断开，恢复连接后将自动重发（已保留原消息编号避免重复）。"
                : "已超过 24 小时自动重发窗口，请确认历史记录后手动重试或删除。"
            pending.resetTransientSendState(canAutoRetry: withinDedupWindowBeforeSend, isWaitingAutoRetry: withinDedupWindowBeforeSend, error: offlineError)
            store.pendingOutgoing[id] = pending
            store.persistPendingOutbox()
            if store.activeSessionKey == key { store.chatError = pending.error }
            return false
        }
        guard let client = store.apiClient else {
            let msg = "尚未连接到 HappyClaw 服务器"
            store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: allowAutoRetry, error: msg)
            store.persistPendingOutbox()
            if store.activeSessionKey == key { store.chatError = msg }
            store.showToast("发送失败：\(msg)")
            return false
        }
        let needsLazyAttachmentLoad = pending.attachments.isEmpty && !pending.persistedAttachmentRefs.isEmpty
        let wasPreviouslyDispatched = pending.hasDispatched
        pending.isSending = true
        pending.hiddenByTextEcho = false
        pending.isWaitingAutoRetry = false
        pending.error = nil
        if !wasPreviouslyDispatched && !pending.attachments.isEmpty && pending.preparedAttachments == nil {
            pending.preparedAttachments = [:]
        }
        if !needsLazyAttachmentLoad { pending.hasDispatched = true }
        if !allowAutoRetry || resetRetryBudget { pending.canAutoRetry = allowAutoRetry }
        if resetRetryBudget {
            pending.autoRetryCount = 0
            pending.chunkFinishInFlight = false
        }
        store.pendingOutgoing[id] = pending
        // Persist synchronously BEFORE transmitting so a crash or force-kill mid-flight keeps `clientMessageId` and `hasDispatched`.
        guard store.persistPendingOutbox() else {
            store.pendingOutgoing[id]?.hasDispatched = wasPreviouslyDispatched
            store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: false, error: store.chatError)
            return false
        }
        store.sendingSessionKeys.insert(key)
        if store.activeSessionKey == key { store.chatError = nil }
        defer {
            if !scope.isClosed {
                store.sendingSessionKeys.remove(key)
                if store.pendingOutgoing[id]?.isSending == true {
                    store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: allowAutoRetry, error: "发送已中断，请重试；将复用原消息编号避免重复发送。")
                    store.persistPendingOutbox()
                }
            }
        }

        let pendingAttachments: [OutgoingImageAttachment]
        if !pending.attachments.isEmpty {
            pendingAttachments = pending.attachments
        } else if !pending.persistedAttachmentRefs.isEmpty {
            do {
                let loaded = try await HCMessageOutboxStore.loadAttachments(pending.persistedAttachmentRefs, in: store.outboxDirectory)
                guard store.admitsIdentity(generation), store.maySubmitOutbox, store.pendingOutgoing[id] != nil else { return false }
                pendingAttachments = loaded
                store.pendingOutgoing[id]?.attachments = loaded
            } catch {
                guard store.admitsIdentity(generation), store.maySubmitOutbox else { return false }
                let msg = "本地附件已缺失，无法重发，请删除后重新发送。"
                store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: false, error: msg)
                store.persistPendingOutbox()
                if store.activeSessionKey == key { store.chatError = msg }
                store.showToast("发送失败：\(msg)")
                return false
            }
        } else {
            pendingAttachments = []
        }

        let pendingTimestamp = pending.timestamp
        let optimisticAttachments = pendingAttachments.isEmpty
            ? nil
            : pendingAttachments.map { $0.asMessageAttachment() }

        // Backward-compatible upgrade migration: a previously dispatched pre-upgrade outbox entry
        // has `wasPreviouslyDispatched == true` and `preparedAttachments == nil`; freeze it as `.inline`
        // so retrying with the same `clientMessageId` preserves the original inline payload.
        // Fresh new-format deliveries mark `preparedAttachments = [:]` (non-nil) before persisting
        // `hasDispatched = true` so an interrupted first upload retries via binary/chunked upload.
        if !pendingAttachments.isEmpty {
            if wasPreviouslyDispatched, store.pendingOutgoing[id]?.preparedAttachments == nil {
                let legacyInline = Dictionary(
                    pendingAttachments.indices.map { ($0, PreparedMessageAttachment.inline) },
                    uniquingKeysWith: { _, latest in latest }
                )
                store.pendingOutgoing[id]?.preparedAttachments = legacyInline
                guard store.persistPendingOutbox() else {
                    store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: false, error: store.chatError)
                    return false
                }
            } else if store.pendingOutgoing[id]?.preparedAttachments == nil {
                store.pendingOutgoing[id]?.preparedAttachments = [:]
                guard store.persistPendingOutbox() else {
                    store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: false, error: store.chatError)
                    return false
                }
            }
        }

        // After lazy attachment loading, persist `hasDispatched = true` before the HTTP request leaves.
        if store.pendingOutgoing[id]?.hasDispatched == false {
            store.pendingOutgoing[id]?.hasDispatched = true
            guard store.persistPendingOutbox() else {
                store.pendingOutgoing[id]?.hasDispatched = false
                store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: false, error: store.chatError)
                return false
            }
        }

        struct OutboxDedupWindowExpiredError: Error {}
        // The client re-enters beforeMessageDispatch for each transient retry.
        @MainActor final class DispatchState {
            var started = false
        }
        let dispatch = DispatchState()
        let createdAt = pending.createdAt
        let userEpoch = store.sharedData.messageCacheUserEpoch
        let clearWatermark = store.sharedData.threadLedger.captureOrReuseClearWatermark(
            for: key,
            clientMessageId: id,
            existingMessages: store.messagesBySessionKey[key] ?? [],
            existingFollowUpIds: (store.followUpsBySessionKey[key] ?? []).map(\.id),
            at: clock()
        )
        func isSameDeliveryIdentity() -> Bool {
            scope.isActive
                && store.admitsIdentity(generation) && store.maySubmitOutbox
                && store.sharedData.messageCacheUserEpoch == userEpoch
                && store.apiClient === client
        }
        func admitsRequest() -> Bool {
            isSameDeliveryIdentity() && (admitDelivery?() ?? true) && store.pendingOutgoing[id] != nil
        }
        do {
            let response = try await client.sendMessage(
                workspaceJid: wsJid,
                sessionId: sid,
                content: text,
                attachments: pendingAttachments,
                followUpBehavior: effectiveFollowUpMode,
                clientMessageId: id,
                // Automatic replays must return to the outbox for a fresh deadline check.
                retryTransientErrors: !automatic,
                preparedAttachmentsByIndex: store.pendingOutgoing[id]?.preparedAttachments ?? [:],
                beforeAttachmentStep: { @MainActor in
                    guard admitsRequest() else { throw CancellationError() }
                },
                beforeChunkFinish: { @MainActor in
                    guard admitsRequest() else { throw CancellationError() }
                    store.pendingOutgoing[id]?.chunkFinishInFlight = true
                    store.pendingOutgoing[id]?.canAutoRetry = false
                    guard store.persistPendingOutbox() else {
                        throw CancellationError()
                    }
                },
                afterChunkFinish: { @MainActor definitiveOutcome in
                    guard definitiveOutcome, isSameDeliveryIdentity(), store.pendingOutgoing[id] != nil else {
                        return
                    }
                    store.pendingOutgoing[id]?.chunkFinishInFlight = false
                    store.pendingOutgoing[id]?.canAutoRetry = allowAutoRetry
                    guard store.persistPendingOutbox() else {
                        throw CancellationError()
                    }
                },
                onItemPrepared: { @MainActor index, prepared in
                    guard isSameDeliveryIdentity(), store.pendingOutgoing[id] != nil else {
                        throw CancellationError()
                    }
                    var map = store.pendingOutgoing[id]?.preparedAttachments ?? [:]
                    map[index] = prepared
                    store.pendingOutgoing[id]?.preparedAttachments = map
                    guard store.persistPendingOutbox() else {
                        throw CancellationError()
                    }
                },
                beforeMessageDispatch: { @MainActor in
                    guard admitsRequest() else { throw CancellationError() }
                    if store.pendingOutgoing[id]?.chunkFinishInFlight == true {
                        store.pendingOutgoing[id]?.chunkFinishInFlight = false
                        store.pendingOutgoing[id]?.canAutoRetry = allowAutoRetry
                        guard store.persistPendingOutbox() else {
                            throw CancellationError()
                        }
                    }
                    if automatic, clock().timeIntervalSince(createdAt) >= HCMessageOutboxStore.serverDedupWindow {
                        throw OutboxDedupWindowExpiredError()
                    }
                    dispatch.started = true
                }
            )
            guard isSameDeliveryIdentity() else { return false }
            store.sharedData.threadLedger.discardClearWatermark(for: id)
            acknowledgePendingMessage(id)
            if response.cleared == true {
                let existing = store.messagesBySessionKey[key] ?? []
                let clearOutcome = store.sharedData.threadLedger.clearSession(
                    key,
                    watermark: clearWatermark,
                    existingMessages: existing,
                    at: store.now()
                )
                store.markAuthoritativeMessageReconcile(for: key)
                store.messagesBySessionKey[key] = clearOutcome.preservedMessages
                store.hasMoreMessagesBySessionKey[key] = false
                let preservedIds = Set(clearOutcome.preservedMessages.map(\.id))
                if preservedIds.isEmpty {
                    store.recentWebSocketMessageIdsBySessionKey.removeValue(forKey: key)
                    store.evictCachedMessages(for: key)
                } else {
                    if let recent = store.recentWebSocketMessageIdsBySessionKey[key] {
                        let kept = recent.filter { preservedIds.contains($0) }
                        store.recentWebSocketMessageIdsBySessionKey[key] = kept.isEmpty ? nil : kept
                    }
                    store.persistCachedMessages(for: key)
                }
                if clearOutcome.shouldClearFollowUps {
                    store.followUpsBySessionKey[key] = []
                } else if let currentQueue = store.followUpsBySessionKey[key] {
                    store.followUpsBySessionKey[key] = currentQueue.filter { !clearWatermark.preClearFollowUpIds.contains($0.id) }
                }
                store.cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
                store.serverConfirmedSessions.insert(key)
                if clearOutcome.shouldClearActiveRun {
                    store.reducerBySessionKey[key]?.reset()
                    store.activeRunIdBySessionKey[key] = nil
                    store.sharedData.reducerOwnerRunIdBySessionKey.removeValue(forKey: key)
                    store.runnerStates[key] = "idle"
                }
                guard admitDelivery?() ?? true else { return false }
                store.showToast("已清空当前会话上下文")
                return true
            }
            let hasAuthoritativeId = response.messageId.map { !$0.isEmpty } ?? false
            let messageId = hasAuthoritativeId ? (response.messageId ?? "local-\(UUID().uuidString)") : "local-\(UUID().uuidString)"
            let isDeletedMessage = (hasAuthoritativeId && store.sharedData.threadLedger.isTombstoned(messageId, for: key))
                || store.sharedData.threadLedger.isTombstoned(id, for: key)
            if isDeletedMessage {
                // Message was already deleted (e.g. from another device) before this delayed HTTP
                // receipt returned: keep the outbox acknowledged without resurrecting message/queue/run.
                return true
            }
            let timestamp = response.timestamp ?? pendingTimestamp
            let isQueued = response.disposition == "queued"
            let confirmed = ChatMessage(
                id: messageId,
                chatJid: key,
                sender: store.currentUser?.id ?? "me",
                senderName: store.currentUser?.displayName ?? store.currentUser?.username ?? "我",
                content: text,
                timestamp: timestamp,
                isFromMe: false,
                deliveryStatus: isQueued ? "queued" : nil,
                deliveryMode: effectiveFollowUpMode.rawValue,
                clientMessageId: id,
                attachments: optimisticAttachments
            )
            store.appendMessageIfNeeded(confirmed, to: key)
            if hasAuthoritativeId {
                store.persistCachedMessages(for: key)
            }
            guard admitDelivery?() ?? true else { return false }
            if store.activeSessionKey == key { store.requestScrollToBottom() }
            store.appEnvironment?.requestScrollToBottom(for: key)
            if response.deduplicated == true {
                // Server already accepted this `clientMessageId` earlier (e.g. before a restart): refresh history, don't start a spinner.
                scheduleReceiptRefresh(for: key, scope: scope, historyClient: client)
            } else if response.disposition == "started" {
                store.startRun(chatJid: key, runId: response.runId)
            } else if isQueued {
                store.adoptQueuedRunId(chatJid: key, runId: response.runId)
                var queue = store.followUpsBySessionKey[key] ?? []
                if !queue.contains(where: { $0.id == messageId }) {
                    queue.append(
                        QueuedFollowUp(
                            id: messageId,
                            chatJid: key,
                            sender: store.currentUser?.id ?? "me",
                            senderName: store.currentUser?.displayName ?? store.currentUser?.username ?? "我",
                            content: text,
                            timestamp: timestamp,
                            deliveryStatus: "queued",
                            deliveryMode: effectiveFollowUpMode.rawValue,
                            attachments: optimisticAttachments
                        )
                    )
                    store.followUpsBySessionKey[key] = queue
                    store.sharedData.threadLedger.recordQueuedFollowUpReceipt(for: key)
                }
                scheduleReceiptRefresh(for: key, scope: scope)
            } else if response.disposition == "steered" {
                store.showToast("已插队引导当前对话")
                scheduleReceiptRefresh(for: key, scope: scope)
            }
            return true
        } catch {
            guard isSameDeliveryIdentity() else { return false }
            guard admitDelivery?() ?? true else {
                // After a dispatch the server may already have accepted the message. Preserve
                // its id for manual retry, but never schedule another automatic attempt.
                if dispatch.started {
                    store.pendingOutgoing[id]?.resetTransientSendState(
                        canAutoRetry: false, error: "发送已中断，请核对后手动重试。"
                    )
                    store.persistPendingOutbox()
                } else {
                    removeUndispatchedMessage(id, from: store)
                }
                return false
            }
            if case HappyClawAPIError.unauthorized = error {
                if store.pendingOutgoing[id] != nil {
                    let message = allowAutoRetry
                        ? "登录会话已过期，重新登录后将自动补发。"
                        : "登录会话已过期，请重新登录后手动重试。"
                    store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: allowAutoRetry, error: message)
                    store.persistPendingOutbox()
                }
                // Preserve the scoped outbox and its retry policy across token expiration.
                _ = store.closeAccountSession(
                    reason: .expired,
                    authError: allowAutoRetry
                        ? "登录会话已过期，请重新登录（待发消息已保留，重新登录后将自动补发）。"
                        : "登录会话已过期，请重新登录后手动重试。"
                )
                return false
            }
            if store.pendingOutgoing[id] == nil { return true }
            let withinDedupWindow = clock().timeIntervalSince(pending.createdAt) < HCMessageOutboxStore.serverDedupWindow
            let retryable = allowAutoRetry && HappyClawAPIClient.isRetryableSendError(error) && withinDedupWindow
            let errorText = withinDedupWindow
                ? HCMessageOutboxStore.failureMessage(for: error)
                : "已超过 24 小时自动重发窗口，请确认历史记录后手动重试或删除。"
            store.pendingOutgoing[id]?.resetTransientSendState(canAutoRetry: retryable, error: errorText)

            if retryable {
                if !store.isNetworkSatisfied() {
                    store.pendingOutgoing[id]?.isWaitingAutoRetry = true
                    store.pendingOutgoing[id]?.error = "网络已断开，恢复连接后将自动重发（已保留原消息编号避免重复）。"
                    store.persistPendingOutbox()
                } else if (store.pendingOutgoing[id]?.autoRetryCount ?? 0) < store.outboxRetryDelays.count {
                    scheduleOutboxBackoffRetry(for: key, pendingId: id, scope: scope, error: error)
                } else {
                    store.persistPendingOutbox()
                }
            } else {
                store.persistPendingOutbox()
            }

            if store.activeSessionKey == key { store.chatError = error.localizedDescription }
            store.showToast("发送失败：\(error.localizedDescription)")
            return false
        }
    }

    private func scheduleReceiptRefresh(
        for key: String, scope: AccountTaskScope, historyClient: HappyClawAPIClient? = nil
    ) {
        guard let store = deliveryStore else { return }
        store.taskScope.spawn { [weak store] in
            guard let store, scope.isActive else { return }
            await ChatOutboxCoordinator.forStore(store).refreshReceipt(
                for: key, scope: scope, historyClient: historyClient
            )
        }
    }

    private func refreshReceipt(for key: String, scope: AccountTaskScope, historyClient: HappyClawAPIClient?) async {
        guard let store = deliveryStore else { return }
        if let historyClient {
            let (workspace, session) = SessionAddress.split(key)
            let generation = store.currentLiveMessageGen(for: key)
            let ticket = store.sharedData.threadLedger.beginFetch(for: key, at: store.now())
            if store.activeSessionKey == key, let session,
               let page = try? await historyClient.fetchMessagesPage(workspaceJid: workspace, sessionId: session) {
                guard scope.isActive else { return }
                _ = store.reconcileLatestMessagesPage(
                    fresh: page.messages, hasMore: page.hasMore, for: key,
                    startedAtLiveGen: generation, ticket: ticket
                )
            }
        }
        await store.loadFollowUps(for: key)
    }
}
