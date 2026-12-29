import Foundation
import HappyClawKit

/// Capture the cursor and its base rows together when the fetch ticket is issued.
struct MessagePageRefresh: Sendable {
    struct Result: Sendable {
        let messages: [ChatMessage]
        let hasMore: Bool
        let delta: MessageDeltaPage?
        var isLatestPage: Bool { delta == nil }
    }

    private let existing: [ChatMessage]
    private let cursor: Int?
    private let hasMore: Bool

    @MainActor
    init(store: AppStore, key: String) {
        let rows = store.messagesBySessionKey[key] ?? []
        let lastPage = store.sharedData.threadLedger.lastFullPageAtBySessionKey[key]
        let allowsDelta = !store.activeEventRouter.isBufferingForResync
            && AppStoreSyncExecutor.allowsDelta(lastFullPageAt: lastPage, now: store.now())
        cursor = allowsDelta ? AppStoreSyncExecutor.deltaCursor(
            existing: rows, hasPlaceholders: !(store.cachePlaceholderIdsBySessionKey[key]?.isEmpty ?? true)
        ) : nil
        existing = cursor == nil ? [] : rows
        hasMore = store.hasMoreMessagesBySessionKey[key] ?? true
    }

    func fetch(client: HappyClawAPIClient, workspaceJid: String, sessionId: String) async throws -> Result {
        if let cursor,
           let delta = try? await client.fetchMessagesAfter(
               workspaceJid: workspaceJid, sessionId: sessionId,
               afterSequence: cursor, limit: AppStoreSyncExecutor.deltaPageLimit
           ), delta.honored, delta.messages.count < AppStoreSyncExecutor.deltaPageLimit {
            return Result(messages: AppStoreSyncExecutor.mergeDelta(existing: existing, delta: delta.messages),
                          hasMore: hasMore, delta: delta)
        }
        try Task.checkCancellation()
        let page = try await client.fetchMessagesPage(workspaceJid: workspaceJid, sessionId: sessionId)
        return Result(messages: page.messages, hasMore: page.hasMore, delta: nil)
    }
}
