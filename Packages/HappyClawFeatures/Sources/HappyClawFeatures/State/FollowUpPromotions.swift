import Foundation
import HappyClawKit

/// Queue-row promoting overlay and optimistic rollback for queued follow-ups.
extension AppStore {
    /// Marks a steer/interrupt as in flight; returns nil for other actions.
    func beginFollowUpPromotion(chatJid: String, messageId: String, action: FollowUpQueueAction) -> String? {
        guard action == .steer || action == .interruptAndRun else { return nil }
        let key = Self.promotionKey(chatJid: chatJid, messageId: messageId)
        sharedData.promotedFollowUpAt[key] = (Date(), action.rawValue)
        return key
    }

    func endFollowUpPromotion(_ key: String?) {
        if let key {
            sharedData.promotedFollowUpAt[key] = nil
        }
    }

    static func promotionKey(chatJid: String, messageId: String) -> String {
        chatJid + "\u{1}" + messageId
    }

    /// Keeps a just-steered follow-up shown as promoting while the server still lists it as queued
    /// (the run has not picked it up yet), so the row does not flash back to queued. Bounded to 10s.
    func keepingAcceptedPromotions(_ items: [QueuedFollowUp], chatJid: String) -> [QueuedFollowUp] {
        let prefix = chatJid + "\u{1}"
        let present = Set(items.map { Self.promotionKey(chatJid: chatJid, messageId: $0.id) })
        if !sessionPaging.overlaidFollowUpAuthoritativeState.isEmpty {
            // Retain rollback baselines for in-flight actions independently of the 10s visual expiry;
            // drop entries belonging to this session only when the item disappeared or the server
            // itself confirmed `"promoting"`.
            sessionPaging.overlaidFollowUpAuthoritativeState = sessionPaging.overlaidFollowUpAuthoritativeState.filter { key, _ in
                !key.hasPrefix(prefix) || present.contains(key)
            }
            for item in items where item.deliveryStatus == "promoting" {
                sessionPaging.overlaidFollowUpAuthoritativeState.removeValue(
                    forKey: Self.promotionKey(chatJid: chatJid, messageId: item.id)
                )
            }
        }
        let marks = sharedData.promotedFollowUpAt
        guard !marks.isEmpty else { return items }
        let now = Date()
        let kept = marks.filter { key, mark in
            now.timeIntervalSince(mark.at) < 10 && (!key.hasPrefix(prefix) || present.contains(key))
        }
        // Only reassign when something was dropped, so frequent queue pushes don't invalidate observers.
        if kept.count != marks.count { sharedData.promotedFollowUpAt = kept }
        return items.map { item in
            let pKey = Self.promotionKey(chatJid: chatJid, messageId: item.id)
            guard item.deliveryStatus != "promoting", let mark = kept[pKey] else { return item }
            sessionPaging.overlaidFollowUpAuthoritativeState[pKey] = (
                status: item.deliveryStatus,
                mode: item.deliveryMode
            )
            return QueuedFollowUp(
                id: item.id, chatJid: item.chatJid, sender: item.sender, senderName: item.senderName,
                content: item.content, timestamp: item.timestamp, deliveryStatus: "promoting",
                deliveryMode: mark.mode, deliveryUpdatedAt: item.deliveryUpdatedAt,
                attachments: item.attachments
            )
        }
    }

    func rollbackOptimisticFollowUp(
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
