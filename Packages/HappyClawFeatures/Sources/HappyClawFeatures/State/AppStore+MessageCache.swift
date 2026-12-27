import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Session Message SWR Disk Cache

    static func isEphemeralMessage(_ message: ChatMessage) -> Bool {
        SessionMessageDiskCachePolicy.isEphemeralMessage(message)
    }

    nonisolated static func sessionMessagesCacheKey(
        identityNamespace: String,
        serverURL: String,
        userId: String,
        sessionKey: String
    ) -> String {
        SessionMessageDiskCachePolicy.cacheKey(
            identityNamespace: identityNamespace,
            serverURL: serverURL,
            userId: userId,
            sessionKey: sessionKey
        )
    }

    func sessionMessagesCacheKey(for sessionKey: String) -> String {
        Self.sessionMessagesCacheKey(
            identityNamespace: identityNamespace,
            serverURL: serverURLString,
            userId: currentUser?.id ?? sharedData.cachedAccountUserId ?? currentUser?.username ?? "",
            sessionKey: sessionKey
        )
    }

    func messageCacheKey(for sessionKey: String) -> String? { sessionMessagesCacheKey(for: sessionKey) }

    func markAuthoritativeMessageReconcile(for sessionKey: String) {
        authoritativeMessageReconcileGenBySessionKey[sessionKey, default: 0] &+= 1
        messageCacheHydrateTasks.removeValue(forKey: sessionKey)?.cancel()
    }

    func hydrateCachedMessagesAsync(
        for sessionKey: String,
        loader: (@Sendable (String, URL?) async -> [ChatMessage]?)? = nil
    ) async {
        guard loader != nil || (persistsSessionState && enableMessageDiskCache) else { return }
        guard messagesBySessionKey[sessionKey] == nil else { return }
        let scope = taskScope
        let startUserEpoch = sharedData.messageCacheUserEpoch
        let reconcileGen = authoritativeMessageReconcileGenBySessionKey[sessionKey] ?? 0
        let startAppliedSeq = sharedData.threadLedger.appliedFetchSeq(for: sessionKey)
        let startLiveWriteSeq = sharedData.threadLedger.liveWriteSeq(for: sessionKey)
        let cacheKey = sessionMessagesCacheKey(for: sessionKey)
        let directory = stateCacheDirectory
        let cached: [ChatMessage]?
        if let loader {
            cached = await loader(cacheKey, directory)
        } else {
            cached = await fetchCachedMessagesFromLocalStoreOrLegacy(sessionKey: sessionKey, cacheKey: cacheKey, directory: directory)
        }
        guard !Task.isCancelled, let cached, scope.isActive,
              sharedData.messageCacheUserEpoch == startUserEpoch,
              sessionMessagesCacheKey(for: sessionKey) == cacheKey,
              (authoritativeMessageReconcileGenBySessionKey[sessionKey] ?? 0) == reconcileGen,
              messagesBySessionKey[sessionKey] == nil else { return }
        let persistedOnly = SessionMessageDiskCachePolicy.persistableMessages(from: cached)
        guard let seeded = sharedData.threadLedger.applyCacheSnapshot(
            persistedOnly,
            for: sessionKey,
            existing: messagesBySessionKey[sessionKey],
            sinceAppliedSeq: startAppliedSeq,
            sinceLiveWriteSeq: startLiveWriteSeq
        ) else { return }
        cachePlaceholderIdsBySessionKey[sessionKey] = Set(seeded.map(\.id))
        messagesBySessionKey[sessionKey] = seeded
        if activeSessionKey == sessionKey { requestContentPlacement() }
        appEnvironment?.requestContentPlacement(for: sessionKey)
    }

    @discardableResult
    func scheduleHydrateCachedMessages(for sessionKey: String) -> Task<Void, Never>? {
        guard persistsSessionState, enableMessageDiskCache, messagesBySessionKey[sessionKey] == nil else { return nil }
        let expectedCacheKey = sessionMessagesCacheKey(for: sessionKey)
        if let existing = messageCacheHydrateTasks[sessionKey] {
            if !existing.isCancelled, existing.cacheKey == expectedCacheKey { return existing.task }
            existing.cancel()
            messageCacheHydrateTasks.removeValue(forKey: sessionKey)
        }
        let entryID = UUID()
        var didFinish = false
        let task = taskScope.spawnKeyed(
            "hydrate-cache:\(sessionKey)",
            onFinish: { [weak self] in
                didFinish = true
                if let self, self.messageCacheHydrateTasks[sessionKey]?.id == entryID {
                    self.messageCacheHydrateTasks.removeValue(forKey: sessionKey)
                }
            }
        ) { [weak self] in
            await self?.hydrateCachedMessagesAsync(for: sessionKey)
        }
        if !didFinish {
            messageCacheHydrateTasks[sessionKey] = MessageCacheHydrateEntry(id: entryID, cacheKey: expectedCacheKey, task: task)
        }
        return task
    }

    func persistCachedMessages(for sessionKey: String) {
        guard persistsSessionState, enableMessageDiskCache, let dir = stateCacheDirectory else { return }
        messageCachePersistTasks[sessionKey]?.cancel()
        messageCachePersistTasks[sessionKey] = nil
        let snapshot = SessionMessageDiskCachePolicy.persistableMessages(from: messagesBySessionKey[sessionKey] ?? [], limit: 100)
        guard !snapshot.isEmpty else { evictCachedMessages(for: sessionKey); return }
        lastMessageCachePersistAt[sessionKey] = .now
        HCStateCache.saveIfChanged(sessionMessagesCacheKey(for: sessionKey), value: snapshot, in: dir)
    }

    /// Live (streaming) updates write at most once per `MessageCacheWritePolicy.minimumGap` per session:
    /// the first change after a quiet period writes after `delay`, later ones join the pending write,
    /// which snapshots the latest messages when it fires. Backgrounding and leaving the chat flush it.
    func schedulePersistCachedMessages(for sessionKey: String, delay: Duration = .milliseconds(450)) {
        guard persistsSessionState, enableMessageDiskCache else { return }
        if let pending = messageCachePersistTasks[sessionKey], !pending.isCancelled { return }
        let wait = MessageCacheWritePolicy.wait(
            since: lastMessageCachePersistAt[sessionKey], now: .now, delay: delay
        )
        let scope = taskScope
        let startUserEpoch = sharedData.messageCacheUserEpoch
        messageCachePersistTasks[sessionKey] = taskScope.spawnKeyed("persist-cache:\(sessionKey)") { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, scope.isActive,
                  self.sharedData.messageCacheUserEpoch == startUserEpoch else { return }
            self.messageCachePersistTasks[sessionKey] = nil
            self.persistCachedMessages(for: sessionKey)
        }
    }

    func flushPendingMessageCachePersists() {
        for key in Array(messageCachePersistTasks.keys) { persistCachedMessages(for: key) }
    }

    func flushPendingMessageCachePersist(for sessionKey: String) {
        guard messageCachePersistTasks[sessionKey] != nil else { return }
        persistCachedMessages(for: sessionKey)
    }

    func evictCachedMessages(for sessionKey: String) {
        messageCachePersistTasks[sessionKey]?.cancel()
        messageCachePersistTasks[sessionKey] = nil
        guard persistsSessionState, enableMessageDiskCache, let dir = stateCacheDirectory else { return }
        HCStateCache.remove(sessionMessagesCacheKey(for: sessionKey), in: dir)
    }
}

/// Throttle for live message-cache writes (ported from the to-do / live-chat cache throttle idea).
enum MessageCacheWritePolicy {
    static let minimumGap: Duration = .seconds(60)

    static func wait(
        since last: ContinuousClock.Instant?, now: ContinuousClock.Instant, delay: Duration
    ) -> Duration {
        guard let last else { return delay }
        let remaining = minimumGap - (now - last)
        return max(delay, remaining)
    }
}
