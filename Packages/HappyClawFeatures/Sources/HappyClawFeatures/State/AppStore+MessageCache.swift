import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Session Message SWR Disk Cache

    static func isEphemeralMessage(_ message: ChatMessage) -> Bool {
        SessionMessageCacheCoordinator.isEphemeralMessage(message)
    }

    nonisolated static func sessionMessagesCacheKey(identityNamespace: String, serverURL: String, userId: String, sessionKey: String) -> String {
        SessionMessageCacheCoordinator.sessionMessagesCacheKey(identityNamespace: identityNamespace, serverURL: serverURL, userId: userId, sessionKey: sessionKey)
    }

    func sessionMessagesCacheKey(for sessionKey: String) -> String {
        SessionMessageCacheCoordinator.sessionMessagesCacheKey(for: sessionKey, store: self)
    }

    func messageCacheKey(for sessionKey: String) -> String? {
        SessionMessageCacheCoordinator.messageCacheKey(for: sessionKey, store: self)
    }

    func markAuthoritativeMessageReconcile(for sessionKey: String) {
        SessionMessageCacheCoordinator.markAuthoritativeMessageReconcile(for: sessionKey, store: self)
    }

    func hydrateCachedMessagesAsync(for sessionKey: String, loader: (@Sendable (String, URL?) async -> [ChatMessage]?)? = nil) async {
        await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(for: sessionKey, loader: loader, store: self)
    }

    @discardableResult
    func scheduleHydrateCachedMessages(for sessionKey: String) -> Task<Void, Never>? {
        SessionMessageCacheCoordinator.scheduleHydrateCachedMessages(for: sessionKey, store: self)
    }

    func persistCachedMessages(for sessionKey: String) {
        SessionMessageCacheCoordinator.persistCachedMessages(for: sessionKey, store: self)
    }

    func schedulePersistCachedMessages(for sessionKey: String, delay: Duration = .milliseconds(450)) {
        SessionMessageCacheCoordinator.schedulePersistCachedMessages(for: sessionKey, delay: delay, store: self)
    }

    func flushPendingMessageCachePersists() {
        SessionMessageCacheCoordinator.flushPendingMessageCachePersists(store: self)
    }

    func flushPendingMessageCachePersist(for sessionKey: String) {
        SessionMessageCacheCoordinator.flushPendingMessageCachePersist(for: sessionKey, store: self)
    }

    func evictCachedMessages(for sessionKey: String) {
        SessionMessageCacheCoordinator.evictCachedMessages(for: sessionKey, store: self)
    }
}
