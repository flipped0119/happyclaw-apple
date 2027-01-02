import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

/// Coordinates outgoing messages while the account store owns the queue and its tasks.
@MainActor
public final class ChatOutboxCoordinator {
    private weak var store: AppStore?

    // Read-only access for the delivery extension in a separate file.
    var deliveryStore: AppStore? { store }

    public init(store: AppStore) {
        self.store = store
    }

    static func forStore(_ store: AppStore) -> ChatOutboxCoordinator {
        store.accountSession?.outboxCoordinator ?? ChatOutboxCoordinator(store: store)
    }

    @discardableResult
    public func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async -> Bool {
        guard let store else { return false }
        guard store.maySubmitOutbox else { return false }
        let scope = store.taskScope
        let generation = store.ownership.identityGeneration
        let submittedDraftText = overrideText == nil ? store.composerText : nil
        let rawText = (overrideText ?? store.composerText).trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = overrideText == nil ? store.composerAttachments : []
        guard !rawText.isEmpty || !pendingAttachments.isEmpty else { return false }
        guard !store.isSending else { return false }

        let quoteKey = store.activeSessionKey
        let quotedReply = overrideText == nil ? quoteKey.flatMap { store.replyingToMessageBySessionKey[$0] } : nil
        let text: String = {
            guard let quotedReply else { return rawText }
            return HCWorkItemReportCardPolicy.formatQuotedMessage(quotedReply, replyText: rawText)
        }()

        // Resolve target workspace (fall back to the first workspace if none is explicitly selected).
        let resolvedWorkspaceJid: String
        if let currentWs = store.selectedWorkspaceJid {
            resolvedWorkspaceJid = currentWs
        } else if let firstWs = store.workspaces.first?.jid {
            store.selectedWorkspaceJid = firstWs
            resolvedWorkspaceJid = firstWs
        } else {
            let msg = "尚无可用工作区，请创建工作区或点击刷新"
            store.chatError = msg
            store.showToast("发送失败：\(msg)")
            return false
        }

        // Resolve target session: reuse selected session, pick existing first session,
        // or transparently create a fresh session so tapping Send never fails silently.
        let resolvedSessionId: String
        var ownsTargetSessionDraft = true
        var deferredSelectExistingSession = false
        if let currentSid = store.selectedSessionId { resolvedSessionId = currentSid }
        else if let existingSid = store.sessionsByWorkspace[resolvedWorkspaceJid]?.first?.id {
            resolvedSessionId = existingSid
            if store.draftsBySessionKey[store.draftKey(SessionAddress.runtimeJid(workspaceJid: resolvedWorkspaceJid, sessionId: existingSid))] != nil {
                ownsTargetSessionDraft = false; deferredSelectExistingSession = true
            } else { store.selectedSessionId = existingSid }
        } else {
            let preservedText = overrideText == nil ? store.composerText : nil
            let preservedAttachments = overrideText == nil ? store.composerAttachments : []
            guard let created = await store.createSession(in: resolvedWorkspaceJid) else {
                if scope.isActive { store.showToast("发送失败：\(store.chatError ?? "无法自动创建新会话，请稍后重试")") }
                return false
            }
            guard scope.isActive, store.admitsIdentity(generation), store.maySubmitOutbox else { return false }
            if store.selectedWorkspaceJid == resolvedWorkspaceJid && store.selectedSessionId == created.id {
                if let preservedText, store.composerText.isEmpty { store.composerText = preservedText } else if store.composerText != submittedDraftText { ownsTargetSessionDraft = false }
                let existingAttIds = Set(store.composerAttachments.map(\.id))
                store.composerAttachments += preservedAttachments.filter { !existingAttIds.contains($0.id) }
            }
            resolvedSessionId = created.id
        }
        let wsJid = resolvedWorkspaceJid, sid = resolvedSessionId
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let effectiveFollowUpMode = mode ?? (store.isSessionRunning(workspaceJid: wsJid, sessionId: sid) ? store.composerFollowUpMode : .queue)
        if text == "/clear", pendingAttachments.isEmpty { store.contextResetTarget = key; return false }
        guard !store.sendingSessionKeys.contains(key), !store.stagingSessionKeys.contains(key) else {
            store.showToast("此会话正在发送消息，请稍后重试"); return false
        }
        if overrideText != nil, let existing = store.pendingOutgoing.values.first(where: {
            $0.sessionKey == key && $0.draftText == nil && $0.content == text && $0.mode == effectiveFollowUpMode
                && $0.matchesAttachments(pendingAttachments) && !$0.isSending
        }) { return await retryOutboxHead(existing) }

        let submittedDraftUpdatedAt = (overrideText == nil && ownsTargetSessionDraft) ? store.draftsBySessionKey[store.draftKey(key)]?.updatedAt : nil
        let submittedAttachmentIds = Set(pendingAttachments.map(\.id)), submittedQuoteId = quotedReply?.id
        let currentTime = store.now()
        let pending = PendingOutgoingMessage(
            id: UUID().uuidString.lowercased(), sessionKey: key, content: text, attachments: pendingAttachments,
            mode: effectiveFollowUpMode, timestamp: HCISO8601.plain.string(from: currentTime), createdAt: currentTime,
            isSending: false, quotedReply: quotedReply, draftText: submittedDraftText,
            draftUpdatedAt: submittedDraftUpdatedAt, originWindow: store.windowID, draftClearedOnPersist: true
        )
        return await enqueueOutgoing(pending, onPersisted: { [weak store] in
            guard let store else { return }
            HCSessionSwitchHistoryStore.shared.recordHumanInteraction(
                for: store,
                account: store.accountSession,
                workspaceJid: wsJid,
                sessionId: sid,
                at: currentTime
            )
            let draft = store.draftsBySessionKey[store.draftKey(key)]
            let safeToSelect = submittedDraftText.map { store.composerText == $0 } ?? store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if deferredSelectExistingSession && safeToSelect && store.selectedWorkspaceJid == wsJid && store.selectedSessionId == nil {
                store.selectedSessionId = sid
                let existingAtts = store.attachmentsBySessionKey[key] ?? []
                let existingIds = Set(existingAtts.map(\.id))
                let merged = existingAtts + store.composerAttachments.filter { !submittedAttachmentIds.contains($0.id) && !existingIds.contains($0.id) }
                if !merged.isEmpty { store.attachmentsBySessionKey[key] = merged }
                store.isSwitchingSessionDraft = true
                store.composerAttachments = merged
                if submittedDraftText == nil, let preserved = draft?.text, !preserved.isEmpty { store.composerText = preserved }
                store.isSwitchingSessionDraft = false
            }
            if store.activeSessionKey == key { store.composerFollowUpMode = .queue }
            guard let submitted = submittedDraftText else { return }
            if let quoteId = submittedQuoteId, store.replyingToMessageBySessionKey[key]?.id == quoteId { store.replyingToMessageBySessionKey[key] = nil }
            let sameRevision = !ownsTargetSessionDraft || draft == nil || submittedDraftUpdatedAt == draft?.updatedAt
            if store.activeSessionKey == key {
                if store.composerText == submitted && (sameRevision || (ownsTargetSessionDraft && !submitted.isEmpty)) {
                    store.isSwitchingSessionDraft = true
                    store.composerText = ((!ownsTargetSessionDraft || !sameRevision) ? draft?.text : nil) ?? ""
                    store.isSwitchingSessionDraft = false
                }
                if !submittedAttachmentIds.isEmpty { store.composerAttachments.removeAll { submittedAttachmentIds.contains($0.id) } }
            } else if !submittedAttachmentIds.isEmpty {
                store.attachmentsBySessionKey[key]?.removeAll { submittedAttachmentIds.contains($0.id) }
            }
            store.appEnvironment?.clearCommittedDraftInScenes(
                store: store, sessionKey: key, submittedText: submitted, submittedAttachmentIds: submittedAttachmentIds,
                submittedQuoteId: submittedQuoteId, sameRevision: ownsTargetSessionDraft && sameRevision
            )
            let scopedKey = store.draftKey(key)
            let oversized = submitted.utf8.count > CloudSyncEngine.maxLocalDraftsTotalUTF8Bytes - scopedKey.utf8.count
            if ownsTargetSessionDraft, sameRevision, let draft,
               draft.text == submitted || (oversized && submittedDraftUpdatedAt != nil && submitted.hasPrefix(draft.text)) {
                store.deleteDraft(for: key); store.saveLocalDrafts(); store.pushCloudSnapshotIfEnabled()
            }
        })
    }

    public func outboxHead(forSessionKey key: String) -> PendingOutgoingMessage? {
        guard let store else { return nil }
        return store.pendingOutgoing.values.filter { $0.sessionKey == key }
            .min { ($0.createdAt.timeIntervalSinceReferenceDate, $0.timestamp, $0.id) < ($1.createdAt.timeIntervalSinceReferenceDate, $1.timestamp, $1.id) }
    }

    /// True when this pending message is queued behind an earlier message in the same session
    /// that stopped auto-retrying (permanent failure or >24h expired).
    public func isPendingBlockedByFailedHead(_ pending: PendingOutgoingMessage) -> Bool {
        guard let head = outboxHead(forSessionKey: pending.sessionKey), head.id != pending.id else { return false }
        return !head.isSending && !head.canAutoRetry && !head.isWaitingAutoRetry
    }

    func enqueueOutgoing(
        _ message: PendingOutgoingMessage,
        onPersisted: (() -> Void)? = nil,
        allowAutoRetry: Bool = true,
        admitDelivery: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        guard let store else { return false }
        guard store.maySubmitOutbox else { return false }
        let scope = store.taskScope
        let key = message.sessionKey
        guard !store.stagingSessionKeys.contains(key) else {
            store.showToast("此会话正在发送消息，请稍后重试")
            return false
        }
        guard !store.sharedData.outboxReadFailed else {
            store.loadPersistedOutbox()
            if !store.sharedData.outboxReadFailed { store.showToast("已恢复待发消息，请核对后重新发送。") }
            return false
        }
        guard store.pendingOutgoing.count < HCMessageOutboxStore.maxEntriesPerIdentity else {
            let error = "待发消息已达 50 条，请先处理已有消息。"
            store.chatError = error
            store.showToast(error)
            return false
        }
        let generation = store.ownership.identityGeneration
        store.stagingSessionKeys.insert(key)
        var holdsStagingGuard = true
        defer {
            if holdsStagingGuard && !scope.isClosed {
                store.stagingSessionKeys.remove(key)
            }
        }
        var pending = message
        var stagedRefs: [OutboxAttachmentRef] = []
        let stagingDir = store.outboxDirectory
        defer {
            if !stagedRefs.isEmpty {
                HCMessageOutboxStore.releaseStagedAttachments(stagedRefs, in: stagingDir)
            }
        }
        if !pending.attachments.isEmpty && pending.persistedAttachmentRefs.isEmpty, let dir = stagingDir {
            do {
                let refs = try await store.sharedData.stageOutboxAttachments(pending.id, pending.attachments, dir)
                stagedRefs = refs
                guard scope.isActive, store.admitsIdentity(generation), store.maySubmitOutbox else { return false }
                pending.persistedAttachmentRefs = refs
            } catch {
                guard scope.isActive, store.admitsIdentity(generation), store.maySubmitOutbox else { return false }
                let msg = "待发消息保存失败，请检查设备存储空间后重试。"
                store.chatError = msg
                store.showToast(msg)
                return false
            }
        }
        guard store.pendingOutgoing.count < HCMessageOutboxStore.maxEntriesPerIdentity else {
            let error = "待发消息已达 50 条，请先处理已有消息。"
            store.chatError = error
            store.showToast(error)
            return false
        }
        guard admitDelivery?() ?? true else { return false }
        let hasHead = outboxHead(forSessionKey: key) != nil
        if !allowAutoRetry {
            // A later drain cannot revalidate this intent's original authorization.
            guard !hasHead else {
                store.showToast("此会话有待发消息尚未完成，请处理后重试")
                return false
            }
            guard store.isNetworkSatisfied() else {
                store.showToast("网络已断开，无法发送快捷消息")
                return false
            }
            pending.canAutoRetry = false
        }
        pending.isWaitingAutoRetry = hasHead
        store.pendingOutgoing[pending.id] = pending
        guard store.persistPendingOutbox() else {
            store.pendingOutgoing[pending.id] = nil
            return false
        }
        onPersisted?()
        store.requestScrollToBottom()
        store.appEnvironment?.requestScrollToBottom(for: key)
        if pending.isWaitingAutoRetry {
            if isPendingBlockedByFailedHead(pending) {
                store.showToast("已排队，请先处理此会话中更早的失败消息。")
            } else {
                store.showToast("已排队，等待前面的消息发送。")
            }
            return false
        }
        if holdsStagingGuard && !scope.isClosed {
            store.stagingSessionKeys.remove(key)
            holdsStagingGuard = false
        }
        guard admitDelivery?() ?? true else {
            removeUndispatchedMessage(pending.id, from: store)
            return false
        }
        let delivered = await deliverPendingMessage(
            pending.id, allowAutoRetry: allowAutoRetry, admitDelivery: admitDelivery
        )
        if delivered && scope.isActive {
            advanceOutbox(for: key)
        }
        return delivered
    }

    func removeUndispatchedMessage(_ id: String, from store: AppStore) {
        store.pendingOutgoing[id] = nil
        store.persistPendingOutbox()
        store.mirrorOutboxRemovalToEventRouter(clientMessageId: id)
    }

    func cancelOutboxRetryTask(for sessionKey: String) {
        guard let store else { return }
        store.sharedData.outboxRetryTasks.removeValue(forKey: sessionKey)?.cancel()
    }

    func cancelAllOutboxTasks() {
        guard let store else { return }
        for task in store.sharedData.outboxRetryTasks.values {
            task.cancel()
        }
        store.sharedData.outboxRetryTasks.removeAll()
        for task in store.sharedData.outboxDrainTasks.values { task.cancel() }
        store.sharedData.outboxDrainTasks.removeAll()
    }

    func schedulePendingOutboxDrain(forSessionKey key: String? = nil, resetRetryBudget: Bool = false) {
        guard let store else { return }
        guard store.maySubmitOutbox else { return }
        let scope = store.taskScope
        guard case .connected = store.connectionState, store.apiClient != nil else { return }
        if store.sharedData.outboxReadFailed { store.loadPersistedOutbox() }
        let keys = key.map { Set([$0]) } ?? Set(store.pendingOutgoing.values.map(\.sessionKey))
        for session in keys where store.sharedData.outboxDrainTasks[session] == nil {
            store.sharedData.outboxDrainTasks[session] = store.taskScope.spawnKeyed("outbox-drain:\(session)") { [weak store] in
                guard let store, scope.isActive else { return }
                await ChatOutboxCoordinator.forStore(store).drainPendingOutbox(forSessionKey: session, resetRetryBudget: resetRetryBudget)
                if !scope.isClosed { store.sharedData.outboxDrainTasks[session] = nil }
            }
        }
    }

    func advanceOutbox(for key: String) {
        cancelOutboxRetryTask(for: key)
        if outboxHead(forSessionKey: key)?.canAutoRetry == true {
            schedulePendingOutboxDrain(forSessionKey: key)
        }
    }

    func acknowledgePendingMessage(_ id: String) {
        guard let store else { return }
        guard let pending = store.pendingOutgoing.removeValue(forKey: id) else { return }
        store.persistPendingOutbox()
        store.mirrorOutboxRemovalToEventRouter(clientMessageId: id)
        // Clean up any pre-upgrade legacy draft whose revision predates this pending entry.
        guard !pending.draftClearedOnPersist, let submitted = pending.draftText, !submitted.isEmpty else { return }
        let key = pending.sessionKey
        guard let draft = store.draftsBySessionKey[store.draftKey(key)], draft.text == submitted,
              pending.draftUpdatedAt.map({ $0 == draft.updatedAt }) ?? (draft.updatedAt < pending.createdAt.timeIntervalSince1970)
        else { return }
        if store.activeSessionKey == key && store.composerText == submitted {
            store.isSwitchingSessionDraft = true
            store.composerText = ""
            store.isSwitchingSessionDraft = false
        }
        store.appEnvironment?.clearCommittedDraftInScenes(
            store: store, sessionKey: key, submittedText: submitted, submittedAttachmentIds: [],
            submittedQuoteId: pending.quotedReply?.id, sameRevision: true
        )
        store.deleteDraft(for: key)
        store.saveLocalDrafts()
        store.pushCloudSnapshotIfEnabled()
    }

    func reconcilePendingEcho(_ message: ChatMessage) {
        guard let store else { return }
        guard message.isEligibleForOutgoingEchoMatch, let id = message.clientMessageId,
              store.pendingOutgoing[id]?.sessionKey == message.chatJid else { return }
        let key = message.chatJid
        let idleHead = !store.sendingSessionKeys.contains(key) && outboxHead(forSessionKey: key)?.id == id
        acknowledgePendingMessage(id)
        if idleHead { advanceOutbox(for: key) }
    }

    func retryOutboxHead(_ pending: PendingOutgoingMessage) async -> Bool {
        guard let store else { return false }
        guard store.maySubmitOutbox else { return false }
        let key = pending.sessionKey
        guard outboxHead(forSessionKey: key)?.id == pending.id else {
            store.showToast("请先处理此会话中更早的待发消息。")
            return false
        }
        guard await deliverPendingMessage(pending.id, resetRetryBudget: true) else { return false }
        await drainPendingOutbox(forSessionKey: key)
        return true
    }

    public func retryPendingMessage(_ id: String) async {
        guard let store else { return }
        guard store.maySubmitOutbox else { return }
        guard let pending = store.pendingOutgoing[id], !pending.isSending else { return }
        _ = await retryOutboxHead(pending)
    }

    public func editPendingMessage(_ id: String) {
        guard let store else { return }
        ComposerDraftRecoveryCoordinator.editPendingMessage(id: id, store: store)
    }

    public func discardPendingMessage(_ id: String) {
        guard let store else { return }
        guard let pending = store.pendingOutgoing[id], !pending.isSending else { return }
        let wasHead = outboxHead(forSessionKey: pending.sessionKey)?.id == id
        store.pendingOutgoing[id] = nil
        guard store.persistPendingOutbox() else {
            store.pendingOutgoing[id] = pending
            return
        }
        store.mirrorOutboxRemovalToEventRouter(clientMessageId: id)
        if wasHead { advanceOutbox(for: pending.sessionKey) }
    }

    public func retryInterruptedReply(_ message: ChatMessage) async {
        guard let store else { return }
        guard store.maySubmitOutbox else { return }
        let scope = store.taskScope
        let key = message.chatJid
        guard !store.sendingSessionKeys.contains(key), store.activeSessionKey == key || store.appEnvironment?.isSessionVisibleInAnyScene(key) == true,
              let userMessage = (store.messagesBySessionKey[key] ?? []).last(where: {
                  !$0.isFromMe && !$0.isHiddenFollowUpInTimeline && $0.displayTimestamp <= message.displayTimestamp
              }) else { return }
        store.sendingSessionKeys.insert(key)
        defer {
            if !scope.isClosed {
                store.sendingSessionKeys.remove(key)
            }
        }
        let userEpoch = store.sharedData.messageCacheUserEpoch
        let initialClient = store.apiClient
        func isSameIdentity() -> Bool {
            scope.isActive && store.sharedData.messageCacheUserEpoch == userEpoch && store.apiClient === initialClient
        }
        do {
            var attachments: [OutgoingImageAttachment] = []
            for (index, attachment) in (userMessage.attachments ?? []).enumerated() where attachment.isImage {
                let data: String
                if let ref = attachment.ref, !ref.isEmpty {
                    let fetched: Data?
                    if let account = store.accountSession {
                        do {
                            let bytes = try await account.fetchAttachmentRefCached(ref)
                            fetched = bytes.isEmpty ? nil : bytes
                        } catch is CancellationError {
                            guard isSameIdentity() else { return }
                            fetched = nil
                        } catch {
                            fetched = nil
                        }
                    } else {
                        fetched = nil
                    }
                    guard isSameIdentity() else { return }
                    if let fetched {
                        data = fetched.base64EncodedString()
                    } else if attachment.hasOriginal == true {
                        guard let client = initialClient else { throw HappyClawAPIError.unauthorized }
                        let original = try await client.fetchOriginalAttachment(chatJid: key, messageId: userMessage.id, index: index)
                        guard isSameIdentity() else { return }
                        data = original.base64EncodedString()
                    } else if !attachment.data.isEmpty {
                        data = attachment.data
                    } else {
                        throw HappyClawAPIError.serverError(status: 404, message: "附件原图不可用", code: nil)
                    }
                } else if attachment.hasOriginal == true {
                    guard let client = initialClient else { throw HappyClawAPIError.unauthorized }
                    let original = try await client.fetchOriginalAttachment(chatJid: key, messageId: userMessage.id, index: index)
                    guard isSameIdentity() else { return }
                    data = original.base64EncodedString()
                } else {
                    data = attachment.data
                }
                attachments.append(OutgoingImageAttachment(data: data, mimeType: attachment.mimeType ?? "image/jpeg", fileName: attachment.name))
            }
            guard isSameIdentity() else { return }
            let currentTime = store.now()
            let pending = PendingOutgoingMessage(id: UUID().uuidString.lowercased(), sessionKey: key,
                content: userMessage.content, attachments: attachments, mode: .queue,
                timestamp: HCISO8601.plain.string(from: currentTime), createdAt: currentTime, isSending: false)
            store.sendingSessionKeys.remove(key)
            _ = await enqueueOutgoing(pending)
        } catch {
            guard isSameIdentity() else { return }
            ComposerDraftRecoveryCoordinator.recoverMessageToTargetDraft(
                store: store, sessionKey: key, draftText: userMessage.content, content: userMessage.content
            )
            if store.activeSessionKey == key { store.chatError = error.localizedDescription }
            store.showToast("重试失败：\(error.localizedDescription)")
        }
    }
}
