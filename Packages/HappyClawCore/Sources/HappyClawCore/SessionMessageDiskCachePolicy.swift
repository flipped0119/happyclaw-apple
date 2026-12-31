import CryptoKit
import Foundation
import HappyClawKit

public struct MessageCacheHydrateEntry: Sendable {
    public let id: UUID
    public let cacheKey: String
    public let task: Task<Void, Never>

    public init(id: UUID, cacheKey: String, task: Task<Void, Never>) {
        self.id = id
        self.cacheKey = cacheKey
        self.task = task
    }

    public var isCancelled: Bool { task.isCancelled }
    public var value: Void { get async { await task.value } }
    public func cancel() { task.cancel() }
}

/// Pure, nonisolated cache-key and message-filtering policy for per-session SWR disk snapshots.
public enum SessionMessageDiskCachePolicy {
    /// Ephemeral local-only messages (`reply-*` streaming syntheses, `local-*` fallback sends, or
    /// `pending-*` optimistic bubbles) are excluded from the on-disk SWR cache so they never survive launches.
    public static func isEphemeralMessage(_ message: ChatMessage) -> Bool {
        message.isEphemeralLocalPlaceholder
    }

    public static func cacheKey(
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

    public static let fullSnapshotLimit = 100
    public static let tailSnapshotLimit = 25

    public static func persistableMessages(from messages: [ChatMessage], limit: Int? = nil) -> [ChatMessage] {
        let filtered = messages.filter { !isEphemeralMessage($0) }
        guard let limit else { return filtered }
        return Array(filtered.suffix(limit))
    }

    /// Lightweight recent slice persisted to `<key>.tail.json` for fast first-screen hydration.
    public static func tailMessages(from messages: [ChatMessage], limit: Int = tailSnapshotLimit) -> [ChatMessage] {
        persistableMessages(from: messages, limit: limit)
    }
}
