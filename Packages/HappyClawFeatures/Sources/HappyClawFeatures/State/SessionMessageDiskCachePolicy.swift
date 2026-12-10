import CryptoKit
import Foundation
import HappyClawKit

struct MessageCacheHydrateEntry {
    let id: UUID
    let cacheKey: String
    let task: Task<Void, Never>

    var isCancelled: Bool { task.isCancelled }
    var value: Void { get async { await task.value } }
    func cancel() { task.cancel() }
}

/// Pure, nonisolated cache-key and message-filtering policy for per-session SWR disk snapshots.
enum SessionMessageDiskCachePolicy {
    /// Ephemeral local-only messages (`reply-*` streaming syntheses, `local-*` fallback sends, or
    /// `pending-*` optimistic bubbles) are excluded from the on-disk SWR cache so they never survive launches.
    static func isEphemeralMessage(_ message: ChatMessage) -> Bool {
        message.id.hasPrefix("reply-") || message.id.hasPrefix("local-") || message.id.hasPrefix("pending-")
    }

    static func cacheKey(
        identityNamespace: String,
        serverURL: String,
        userId: String,
        sessionKey: String
    ) -> String {
        let host = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let scoped = "\(identityNamespace)|\(host)|\(userId)|\(sessionKey)"
        let digest = SHA256.hash(data: Data(scoped.utf8)).map { String(format: "%02x", $0) }.joined()
        return "session_messages_\(digest)"
    }

    static func persistableMessages(from messages: [ChatMessage], limit: Int? = nil) -> [ChatMessage] {
        let filtered = messages.filter { !isEphemeralMessage($0) }
        guard let limit else { return filtered }
        return Array(filtered.suffix(limit))
    }
}
