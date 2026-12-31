import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
enum SessionMessageCacheCoordinator {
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

    static func sessionMessagesCacheKey(for sessionKey: String, store: AppStore) -> String {
        Self.sessionMessagesCacheKey(
            identityNamespace: store.identityNamespace,
            serverURL: store.serverURLString,
            userId: store.currentUser?.id ?? store.sharedData.cachedAccountUserId ?? store.currentUser?.username ?? "",
            sessionKey: sessionKey
        )
    }

    static func messageCacheKey(for sessionKey: String, store: AppStore) -> String? {
        sessionMessagesCacheKey(for: sessionKey, store: store)
    }

    static func markAuthoritativeMessageReconcile(for sessionKey: String, store: AppStore) {
        store.authoritativeMessageReconcileGenBySessionKey[sessionKey, default: 0] &+= 1
        store.messageCacheHydrateTasks.removeValue(forKey: sessionKey)?.cancel()
    }

    private static func recordMemoryAccess(_ sessionKey: String, store: AppStore) {
        SessionCacheMemoryManager.recordMessageSessionAccess(sessionKey, in: store.sharedData) { [weak store] evicted in
            guard let store else { return }
            for key in evicted {
                store.cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
                store.messageCacheHydrateTasks.removeValue(forKey: key)?.cancel()
            }
        }
    }

    static func hydrateCachedMessagesAsync(
        for sessionKey: String,
        tailLoader: (@Sendable (String, URL?) async -> [ChatMessage]?)? = nil,
        loader: (@Sendable (String, URL?) async -> [ChatMessage]?)? = nil,
        store: AppStore
    ) async {
        guard loader != nil || tailLoader != nil || (store.persistsSessionState && store.enableMessageDiskCache) else { return }
        if store.messagesBySessionKey[sessionKey] != nil {
            recordMemoryAccess(sessionKey, store: store)
            return
        }
        let scope = store.taskScope
        let startUserEpoch = store.sharedData.messageCacheUserEpoch
        let reconcileGen = store.authoritativeMessageReconcileGenBySessionKey[sessionKey] ?? 0
        let startAppliedSeq = store.sharedData.threadLedger.appliedFetchSeq(for: sessionKey)
        let startLiveWriteSeq = store.sharedData.threadLedger.liveWriteSeq(for: sessionKey)
        let cacheKey = sessionMessagesCacheKey(for: sessionKey, store: store)
        let directory = store.stateCacheDirectory

        func isFenceIntact() -> Bool {
            !Task.isCancelled
                && scope.isActive
                && store.sharedData.messageCacheUserEpoch == startUserEpoch
                && sessionMessagesCacheKey(for: sessionKey, store: store) == cacheKey
                && (store.authoritativeMessageReconcileGenBySessionKey[sessionKey] ?? 0) == reconcileGen
        }

        // Stage 1: Fast first-screen tail hydration from `<key>.tail.json` off `@MainActor`.
        var appliedTailIds: Set<String>? = nil
        let shouldAttemptTail = tailLoader != nil || (loader == nil && directory != nil)
        if shouldAttemptTail {
            let tailCached: [ChatMessage]?
            if let tailLoader {
                tailCached = await tailLoader(cacheKey, directory)
            } else {
                tailCached = await HCStateCache.loadTailAsync(cacheKey, as: [ChatMessage].self, in: directory)
            }
            if isFenceIntact(),
               let tailCached,
               store.messagesBySessionKey[sessionKey] == nil {
                let tailPersistable = SessionMessageDiskCachePolicy.persistableMessages(from: tailCached)
                if let seededTail = store.sharedData.threadLedger.applyCacheSnapshot(
                    tailPersistable,
                    for: sessionKey,
                    existing: nil,
                    sinceAppliedSeq: startAppliedSeq,
                    sinceLiveWriteSeq: startLiveWriteSeq
                ), !seededTail.isEmpty {
                    let ids = Set(seededTail.map(\.id))
                    appliedTailIds = ids
                    store.cachePlaceholderIdsBySessionKey[sessionKey] = ids
                    store.sharedData.threadLedger.markTailCacheHydrated(sessionKey)
                    store.messagesBySessionKey[sessionKey] = seededTail
                    recordMemoryAccess(sessionKey, store: store)
                    if store.activeSessionKey == sessionKey { store.requestContentPlacement() }
                    store.appEnvironment?.requestContentPlacement(for: sessionKey)
                }
            }
        }

        guard isFenceIntact() else { return }

        // Stage 2: Full history merge off `@MainActor` (skipped if authoritative/live data arrived).
        let cached: [ChatMessage]?
        if let loader {
            cached = await loader(cacheKey, directory)
        } else {
            cached = await store.fetchCachedMessagesFromLocalStoreOrLegacy(sessionKey: sessionKey, cacheKey: cacheKey, directory: directory)
        }
        guard isFenceIntact(), let cached else { return }

        let currentMessages = store.messagesBySessionKey[sessionKey]
        let holdsOnlyOurTail: Bool
        if let appliedTailIds, let currentMessages {
            holdsOnlyOurTail = store.cachePlaceholderIdsBySessionKey[sessionKey] == appliedTailIds
                && Set(currentMessages.map(\.id)) == appliedTailIds
        } else {
            holdsOnlyOurTail = false
        }
        guard currentMessages == nil || holdsOnlyOurTail else { return }

        let persistedOnly = SessionMessageDiskCachePolicy.persistableMessages(from: cached)
        guard let seeded = store.sharedData.threadLedger.applyCacheSnapshot(
            persistedOnly,
            for: sessionKey,
            existing: holdsOnlyOurTail ? nil : currentMessages,
            sinceAppliedSeq: startAppliedSeq,
            sinceLiveWriteSeq: startLiveWriteSeq
        ) else { return }
        store.sharedData.threadLedger.markFullCacheHydrated(sessionKey)
        if holdsOnlyOurTail, let currentMessages, seeded == currentMessages {
            return
        }
        store.cachePlaceholderIdsBySessionKey[sessionKey] = Set(seeded.map(\.id))
        store.messagesBySessionKey[sessionKey] = seeded
        recordMemoryAccess(sessionKey, store: store)
        if store.activeSessionKey == sessionKey { store.requestContentPlacement() }
        store.appEnvironment?.requestContentPlacement(for: sessionKey)
    }

    @discardableResult
    static func scheduleHydrateCachedMessages(for sessionKey: String, store: AppStore) -> Task<Void, Never>? {
        if store.messagesBySessionKey[sessionKey] != nil {
            recordMemoryAccess(sessionKey, store: store)
            return nil
        }
        guard store.persistsSessionState, store.enableMessageDiskCache else { return nil }
        let expectedCacheKey = sessionMessagesCacheKey(for: sessionKey, store: store)
        if let existing = store.messageCacheHydrateTasks[sessionKey] {
            if !existing.isCancelled, existing.cacheKey == expectedCacheKey { return existing.task }
            existing.cancel()
            store.messageCacheHydrateTasks.removeValue(forKey: sessionKey)
        }
        let entryID = UUID()
        var didFinish = false
        let task = store.taskScope.spawnKeyed(
            "hydrate-cache:\(sessionKey)",
            onFinish: { [weak store] in
                didFinish = true
                if let store, store.messageCacheHydrateTasks[sessionKey]?.id == entryID {
                    store.messageCacheHydrateTasks.removeValue(forKey: sessionKey)
                }
            }
        ) { [weak store] in
            guard let store else { return }
            await hydrateCachedMessagesAsync(for: sessionKey, store: store)
        }
        if !didFinish {
            store.messageCacheHydrateTasks[sessionKey] = MessageCacheHydrateEntry(id: entryID, cacheKey: expectedCacheKey, task: task)
        }
        return task
    }

    static func persistCachedMessages(for sessionKey: String, store: AppStore) {
        guard store.persistsSessionState, store.enableMessageDiskCache, let dir = store.stateCacheDirectory else {
            SessionCacheMemoryManager.clearPersistPending(sessionKey, in: store.sharedData)
            return
        }
        store.messageCachePersistTasks[sessionKey]?.cancel()
        store.messageCachePersistTasks[sessionKey] = nil
        SessionCacheMemoryManager.clearPersistPending(sessionKey, in: store.sharedData)
        // If rows were already evicted from memory (`nil`) or only contain post-eviction live deltas
        // before full hydration / server fetch settles, never overwrite complete disk history.
        guard !store.sharedData.threadLedger.isAwaitingFullHistoryAfterEviction(for: sessionKey),
              let source = store.messagesBySessionKey[sessionKey]
        else { return }
        let snapshot = SessionMessageDiskCachePolicy.persistableMessages(
            from: source,
            limit: SessionMessageDiskCachePolicy.fullSnapshotLimit
        )
        guard !snapshot.isEmpty else { evictCachedMessages(for: sessionKey, store: store); return }
        let tail = SessionMessageDiskCachePolicy.tailMessages(from: snapshot)
        let key = sessionMessagesCacheKey(for: sessionKey, store: store)
        store.lastMessageCachePersistAt[sessionKey] = .now
        HCStateCache.saveTailIfChanged(key, value: tail, in: dir)
        HCStateCache.saveIfChanged(key, value: snapshot, in: dir)
        recordMemoryAccess(sessionKey, store: store)
    }

    /// Live (streaming) updates write at most once per `MessageCacheWritePolicy.minimumGap` per session:
    /// the first change after a quiet period writes after `delay`, later ones join the pending write,
    /// which snapshots the latest messages when it fires. Backgrounding and leaving the chat flush it.
    static func schedulePersistCachedMessages(for sessionKey: String, delay: Duration = .milliseconds(450), store: AppStore) {
        guard store.persistsSessionState, store.enableMessageDiskCache,
              !store.sharedData.threadLedger.isAwaitingFullHistoryAfterEviction(for: sessionKey)
        else { return }
        if let pending = store.messageCachePersistTasks[sessionKey], !pending.isCancelled { return }
        let wait = MessageCacheWritePolicy.wait(
            since: store.lastMessageCachePersistAt[sessionKey], now: .now, delay: delay
        )
        let scope = store.taskScope
        let startUserEpoch = store.sharedData.messageCacheUserEpoch
        SessionCacheMemoryManager.markPersistPending(sessionKey, in: store.sharedData)
        store.messageCachePersistTasks[sessionKey] = store.taskScope.spawnKeyed("persist-cache:\(sessionKey)") { [weak store] in
            do {
                try await Task.sleep(for: wait)
            } catch {
                if let store, store.messageCachePersistTasks[sessionKey] == nil {
                    SessionCacheMemoryManager.clearPersistPending(sessionKey, in: store.sharedData)
                }
                return
            }
            guard !Task.isCancelled, let store, scope.isActive,
                  store.sharedData.messageCacheUserEpoch == startUserEpoch else {
                if let store, store.messageCachePersistTasks[sessionKey] == nil {
                    SessionCacheMemoryManager.clearPersistPending(sessionKey, in: store.sharedData)
                }
                return
            }
            store.messageCachePersistTasks[sessionKey] = nil
            persistCachedMessages(for: sessionKey, store: store)
        }
    }

    static func flushPendingMessageCachePersists(store: AppStore) {
        for key in Array(store.messageCachePersistTasks.keys) { persistCachedMessages(for: key, store: store) }
    }

    static func flushPendingMessageCachePersist(for sessionKey: String, store: AppStore) {
        guard store.messageCachePersistTasks[sessionKey] != nil else { return }
        persistCachedMessages(for: sessionKey, store: store)
    }

    static func evictCachedMessages(for sessionKey: String, store: AppStore) {
        store.messageCachePersistTasks[sessionKey]?.cancel()
        store.messageCachePersistTasks[sessionKey] = nil
        SessionCacheMemoryManager.clearPersistPending(sessionKey, in: store.sharedData)
        guard store.persistsSessionState, store.enableMessageDiskCache, let dir = store.stateCacheDirectory else { return }
        HCStateCache.remove(sessionMessagesCacheKey(for: sessionKey, store: store), in: dir)
    }

    /// Prunes a deleted message from both `<key>.json` and `<key>.tail.json` when the conversation
    /// is not currently resident in `messagesBySessionKey` (e.g., evicted by LRU/memory warning or
    /// not yet opened), deleting both snapshot files if the conversation becomes empty.
    static func removeCachedMessage(id messageId: String, for sessionKey: String, store: AppStore) {
        guard store.persistsSessionState, store.enableMessageDiskCache, let dir = store.stateCacheDirectory else { return }
        let key = sessionMessagesCacheKey(for: sessionKey, store: store)
        HCStateCache.updateSnapshots(
            key,
            as: [ChatMessage].self,
            in: dir,
            transform: { messages in
                SessionMessageDiskCachePolicy.persistableMessages(
                    from: messages.filter { $0.id != messageId },
                    limit: SessionMessageDiskCachePolicy.fullSnapshotLimit
                )
            },
            tailSlice: { messages in
                SessionMessageDiskCachePolicy.tailMessages(from: messages)
            }
        )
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
