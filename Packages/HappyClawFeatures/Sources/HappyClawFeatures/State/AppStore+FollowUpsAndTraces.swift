import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Historical Turn Traces & Queued Follow-Ups

    public func loadTurnTrace(for message: ChatMessage, force: Bool = false) async {
        let generation = loginGeneration
        guard let turnId = message.turnId, !turnId.isEmpty else { return }
        let chatJid = activeSessionKey ?? message.chatJid
        let cacheKey = turnTraceCacheKey(chatJid: chatJid, turnId: turnId)

        if !force, turnTracesByKey[cacheKey] != nil { return }
        if turnTraceLoadingKeys.contains(cacheKey) { return }

        if isDemoMode {
            let demoSteps = message.steps ?? [
                StreamingStep(
                    id: "demo-trace-thinking-\(turnId)",
                    kind: .thinking,
                    at: 0,
                    endedAt: 1800,
                    status: .done,
                    text: "分析当前上下文与历史记忆，整理可执行方案。",
                    title: "分析当前上下文与历史记忆",
                    durationMs: 1800
                )
            ]
            turnTracesByKey[cacheKey] = TurnTraceData(
                turnId: turnId,
                thinking: demoSteps.first(where: { $0.kind == .thinking })?.text,
                thinkingDurationMs: demoSteps.first(where: { $0.kind == .thinking })?.durationMs,
                steps: demoSteps
            )
            turnTraceFailedKeys.remove(cacheKey)
            return
        }

        guard let client = apiClient else { return }
        turnTraceLoadingKeys.insert(cacheKey)
        turnTraceFailedKeys.remove(cacheKey)
        defer { if self.loginGeneration == generation { turnTraceLoadingKeys.remove(cacheKey) } }

        do {
            let trace = try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId)
            guard self.isCurrentGeneration(generation) else { return }
            turnTracesByKey[cacheKey] = trace
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            turnTraceFailedKeys.insert(cacheKey)
        }
    }

    public func loadFollowUps(for chatJid: String? = nil) async {
        let generation = loginGeneration
        guard !isDemoMode,
              let client = apiClient,
              let targetJid = chatJid ?? activeSessionKey else { return }
        if let items = try? await client.fetchFollowUps(chatJid: targetJid) {
            guard self.isCurrentGeneration(generation) else { return }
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
        let generation = loginGeneration
        guard let key = activeSessionKey, !actingFollowUpIds.contains(messageId) else { return false }

        if isDemoMode {
            var list = followUpsBySessionKey[key] ?? []
            guard let idx = list.firstIndex(where: { $0.id == messageId }) else { return false }
            switch action {
            case .cancel:
                list.remove(at: idx)
            case .edit:
                if let trimmed = content?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    let old = list[idx]
                    list[idx] = QueuedFollowUp(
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
            case .moveUp where idx > 0:
                list.swapAt(idx, idx - 1)
            case .moveDown where idx < list.count - 1:
                list.swapAt(idx, idx + 1)
            case .steer, .interruptAndRun:
                let item = list.remove(at: idx)
                let released = ChatMessage(
                    id: item.id,
                    chatJid: key,
                    sender: item.sender,
                    senderName: item.senderName,
                    content: item.content,
                    timestamp: item.timestamp,
                    isFromMe: false,
                    deliveryStatus: "released",
                    deliveryUpdatedAt: ISO8601DateFormatter().string(from: Date()),
                    attachments: item.attachments
                )
                appendMessageIfNeeded(released, to: key)
            default:
                break
            }
            followUpsBySessionKey[key] = list
            return true
        }

        guard let client = apiClient else { return false }
        actingFollowUpIds.insert(messageId)
        defer { if self.loginGeneration == generation { actingFollowUpIds.remove(messageId) } }

        do {
            let expectedRunId = (action == .steer || action == .interruptAndRun)
                ? activeRunIdBySessionKey[key]
                : nil
            let response = try await client.actOnFollowUp(
                chatJid: key,
                messageId: messageId,
                action: action,
                expectedRunId: expectedRunId,
                content: content
            )
            guard self.isCurrentGeneration(generation) else { return false }
            await loadFollowUps(for: key)
            guard self.isCurrentGeneration(generation) else { return false }
            if !response.ok {
                showToast(response.message ?? response.error ?? "排队消息操作失败")
                return false
            }
            return true
        } catch {
            guard self.isCurrentGeneration(generation) else { return false }
            showToast(error.localizedDescription)
            await loadFollowUps(for: key)
            guard self.isCurrentGeneration(generation) else { return false }
            return false
        }
    }

}
