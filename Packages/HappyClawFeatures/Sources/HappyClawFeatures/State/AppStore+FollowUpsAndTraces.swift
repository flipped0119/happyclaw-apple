import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Historical Turn Traces & Queued Follow-Ups

    public func loadTurnTrace(for message: ChatMessage, sessionKey: String? = nil, force: Bool = false, isPrefetch: Bool = false) async {
        await TurnTraceAndFollowUpsCoordinator.loadTurnTrace(for: message, sessionKey: sessionKey, force: force, isPrefetch: isPrefetch, store: self)
    }

    func scheduleTurnTracePrefetch(for sessionKey: String, generation: UUID? = nil, limit: Int = 3) {
        TurnTraceAndFollowUpsCoordinator.scheduleTurnTracePrefetch(for: sessionKey, generation: generation, limit: limit, store: self)
    }

    public func loadFollowUps(for chatJid: String? = nil) async {
        await TurnTraceAndFollowUpsCoordinator.loadFollowUps(for: chatJid, store: self)
    }

    @discardableResult
    public func actOnFollowUp(messageId: String, action: FollowUpQueueAction, content: String? = nil, sessionKey: String? = nil) async -> Bool {
        await TurnTraceAndFollowUpsCoordinator.actOnFollowUp(messageId: messageId, action: action, content: content, sessionKey: sessionKey, store: self)
    }
}
