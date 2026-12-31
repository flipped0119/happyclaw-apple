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
        if var nextCursor = cursor {
            let limit = AppStoreSyncExecutor.deltaPageLimit
            var collected: [ChatMessage] = []
            for page in 1...AppStoreSyncExecutor.maxDeltaPages {
                try Task.checkCancellation()
                let delta: MessageDeltaPage
                do {
                    delta = try await client.fetchMessagesAfter(
                        workspaceJid: workspaceJid, sessionId: sessionId, afterSequence: nextCursor, limit: limit
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    break
                }
                try Task.checkCancellation()
                guard delta.honored else { break }
                collected.append(contentsOf: delta.messages)

                if delta.hasMoreAfter == true {
                    guard page < AppStoreSyncExecutor.maxDeltaPages,
                          let advanced = delta.messages.compactMap(\.ingestSequence).max(),
                          advanced > nextCursor else { break }
                    nextCursor = advanced
                    continue
                }
                // Legacy servers omit hasMoreAfter. A full page may still be truncated.
                guard delta.hasMoreAfter == false || delta.messages.count < limit else { break }
                return Result(
                    messages: AppStoreSyncExecutor.mergeDelta(existing: existing, delta: collected),
                    hasMore: hasMore,
                    delta: MessageDeltaPage(messages: collected, honored: true, hasMoreAfter: delta.hasMoreAfter)
                )
            }
        }
        try Task.checkCancellation()
        let page = try await client.fetchMessagesPage(workspaceJid: workspaceJid, sessionId: sessionId)
        return Result(messages: page.messages, hasMore: page.hasMore, delta: nil)
    }
}
