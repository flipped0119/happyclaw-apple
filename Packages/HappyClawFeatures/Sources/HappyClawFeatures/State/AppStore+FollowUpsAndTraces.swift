import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawSession

@MainActor
extension AppStore {
    // MARK: - Historical Turn Traces & Queued Follow-Ups

    public func loadTurnTrace(for message: ChatMessage, force: Bool = false, isPrefetch: Bool = false) async {
        let scope = taskScope
        guard let turnId = message.turnId, !turnId.isEmpty else { return }
        let chatJid = activeSessionKey ?? message.chatJid
        let cacheKey = turnTraceCacheKey(chatJid: chatJid, turnId: turnId)

        if !force, turnTracesByKey[cacheKey] != nil { return }
        if let existing = turnTraceInFlightTasks[cacheKey] {
            if !isPrefetch {
                turnTraceFailedKeys.remove(cacheKey)
            }
            let trace = await existing.task.value
            guard scope.isActive else { return }
            if trace == nil, !isPrefetch, turnTracesByKey[cacheKey] == nil {
                turnTraceFailedKeys.insert(cacheKey)
            }
            return
        }

        guard let client = apiClient else { return }
        turnTraceLoadingKeys.insert(cacheKey)
        if !isPrefetch {
            turnTraceFailedKeys.remove(cacheKey)
        }

        let taskId = UUID()
        let task = Task<TurnTraceData?, Never> { [weak self] in
            defer {
                if let self, !scope.isClosed, self.turnTraceInFlightTasks[cacheKey]?.id == taskId {
                    self.turnTraceLoadingKeys.remove(cacheKey)
                    self.turnTraceInFlightTasks.removeValue(forKey: cacheKey)
                }
            }
            do {
                let trace = try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId)
                guard let self, scope.isActive else { return nil }
                self.turnTracesByKey[cacheKey] = trace
                self.turnTraceFailedKeys.remove(cacheKey)
                return trace
            } catch {
                guard let self, scope.isActive else { return nil }
                if !isPrefetch {
                    self.turnTraceFailedKeys.insert(cacheKey)
                }
                return nil
            }
        }
        turnTraceInFlightTasks[cacheKey] = (id: taskId, task: task)
        _ = await task.value
    }

    /// Quietly pre-warms turn traces for the latest few assistant messages after session hydration so
    /// expanding historical thinking steps feels instant. Failures stay silent so explicit taps retry.
    func scheduleTurnTracePrefetch(for sessionKey: String, generation: UUID? = nil, limit: Int = 3) {
        let scope = taskScope
        if let generation, scope.id != generation { return }
        tracePrefetchTask?.cancel()
        tracePrefetchTask = nil
        guard apiClient != nil else { return }
        let candidates = (messagesBySessionKey[sessionKey] ?? [])
            .filter { message in
                guard message.isFromMe, message.hasTrace == true, let turnId = message.turnId, !turnId.isEmpty else {
                    return false
                }
                let cacheKey = turnTraceCacheKey(chatJid: sessionKey, turnId: turnId)
                return turnTracesByKey[cacheKey] == nil && !turnTraceLoadingKeys.contains(cacheKey)
            }
            .suffix(limit)
            .reversed()
        let targets = Array(candidates)
        guard !targets.isEmpty else { return }

        tracePrefetchTask = taskScope.spawnKeyed("trace-prefetch") { [weak self] in
            for message in targets {
                guard let self, scope.isActive, self.activeSessionKey == sessionKey else {
                    return
                }
                await self.loadTurnTrace(for: message, force: false, isPrefetch: true)
            }
        }
    }

    public func loadFollowUps(for chatJid: String? = nil) async {
        let scope = taskScope
        guard let client = apiClient,
              let targetJid = chatJid ?? activeSessionKey else { return }
        if let items = try? await client.fetchFollowUps(chatJid: targetJid) {
            guard scope.isActive else { return }
            followUpsBySessionKey[targetJid] = items
            syncFollowUpContentIntoMessages(chatJid: targetJid, items: items)
        }
    }

    @discardableResult
    public func actOnFollowUp(
        messageId: String,
        action: FollowUpQueueAction,
        content: String? = nil
    ) async -> Bool {
        let scope = taskScope
        guard let key = activeSessionKey, !actingFollowUpIds.contains(messageId) else { return false }

        guard let client = apiClient else { return false }
        let previousList = followUpsBySessionKey[key] ?? []
        if previousList.first(where: { $0.id == messageId })?.deliveryStatus == "promoting" {
            return false
        }
        let downgradedFromInterrupt = (action == .interruptAndRun && !canInterruptActiveWorkspaceRun)
        let effectiveAction: FollowUpQueueAction = downgradedFromInterrupt ? .steer : action
        if downgradedFromInterrupt {
            showToast("当前工作区无权中断运行，已改为引导运行")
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
            followUpsBySessionKey[key] = optimistic
        }

        actingFollowUpIds.insert(messageId)
        defer { if !scope.isClosed { actingFollowUpIds.remove(messageId) } }

        do {
            // A hint only: the server resolves the current run itself, and a session between
            // turns has none (the steer then makes the input the next turn).
            let expectedRunId = (effectiveAction == .steer || effectiveAction == .interruptAndRun)
                ? activeRunIdBySessionKey[key]
                : nil
            let response = try await client.actOnFollowUp(
                chatJid: key,
                messageId: messageId,
                action: effectiveAction,
                expectedRunId: expectedRunId,
                content: content
            )
            guard scope.isActive else { return false }
            if !response.ok {
                rollbackOptimisticFollowUp(
                    messageId: messageId,
                    previousItem: previousItem,
                    previousIndex: previousIndex,
                    action: effectiveAction,
                    for: key
                )
                await loadFollowUps(for: key)
                guard scope.isActive else { return false }
                showToast(response.message ?? response.error ?? "排队消息操作失败")
                return false
            }
            await loadFollowUps(for: key)
            guard scope.isActive else { return false }
            return true
        } catch {
            guard scope.isActive else { return false }
            rollbackOptimisticFollowUp(
                messageId: messageId,
                previousItem: previousItem,
                previousIndex: previousIndex,
                action: effectiveAction,
                for: key
            )
            showToast(error.localizedDescription)
            await loadFollowUps(for: key)
            guard scope.isActive else { return false }
            return false
        }
    }

    private func rollbackOptimisticFollowUp(
        messageId: String,
        previousItem: QueuedFollowUp?,
        previousIndex: Int?,
        action: FollowUpQueueAction,
        for key: String
    ) {
        guard let previousItem else { return }
        var current = followUpsBySessionKey[key] ?? []
        switch action {
        case .cancel:
            if !current.contains(where: { $0.id == messageId }) {
                let insertAt = min(previousIndex ?? current.count, current.count)
                current.insert(previousItem, at: insertAt)
            }
        case .steer, .interruptAndRun, .edit:
            if let idx = current.firstIndex(where: { $0.id == messageId }) {
                current[idx] = previousItem
            }
        case .moveUp, .moveDown:
            if let currentIdx = current.firstIndex(where: { $0.id == messageId }),
               let originalIdx = previousIndex {
                let item = current.remove(at: currentIdx)
                current.insert(item, at: min(originalIdx, current.count))
            }
        }
        followUpsBySessionKey[key] = current
    }

}
