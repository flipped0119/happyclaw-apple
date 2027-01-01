import CoreGraphics
import Foundation
import SwiftUI
import Testing
import HappyClawCore
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

private final class FLP464AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var entered = false
    private var waitEnteredCont: CheckedContinuation<Void, Never>?
    private var released = false

    func waitForRelease() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let wakeEnter: CheckedContinuation<Void, Never>? = lock.withLock {
                entered = true
                let wake = waitEnteredCont
                waitEnteredCont = nil
                if released {
                    cont.resume()
                } else {
                    continuation = cont
                }
                return wake
            }
            wakeEnter?.resume()
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = lock.withLock { () -> Bool in
                if entered { return true }
                waitEnteredCont = cont
                return false
            }
            if already { cont.resume() }
        }
    }

    func release() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume()
    }
}

private struct FailingCustomGroupRemoteSync: SidebarCustomGroupRemoteSyncing {
    struct SyncFailure: LocalizedError {
        var errorDescription: String? { "simulated group sync failure" }
    }

    func setSessionGroup(workspaceJid: String, sessionId: String, groupId: String?) async throws {
        throw SyncFailure()
    }
}

@Suite("FLP-464 Features (Tail Warmup, LRU Trim, Closed Sidebar Dirty Flag, Duo Chrome, Single-Slot Groups)")
@MainActor
struct FLP464FeaturesTests {
    private func makeIsolatedStore() throws -> (store: AppStore, defaults: UserDefaults, suiteName: String, cacheDir: URL) {
        let suiteName = "io.happyclaw.flp464.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-flp464-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.enterDemoMode()
        return (store, defaults, suiteName, cacheDir)
    }

    private func makeMessage(id: String, sessionKey: String, index: Int) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: sessionKey,
            sender: "user",
            senderName: "User",
            content: "msg-\(index)",
            timestamp: "2026-12-31T10:00:\(String(format: "%02d", index % 60))Z",
            isFromMe: true
        )
    }

    // MARK: - 1. Two-Stage Async Tail Warmup & Generation Cancellation

    @Test("Two-stage async hydration paints tail snapshot first, then merges full history")
    func twoStageTailThenFullHydration() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let sessionKey = "ws:tail#agent:s1"
        let tailMessages = [makeMessage(id: "m-2", sessionKey: sessionKey, index: 2)]
        let fullMessages = [
            makeMessage(id: "m-1", sessionKey: sessionKey, index: 1),
            makeMessage(id: "m-2", sessionKey: sessionKey, index: 2),
        ]
        let fullGate = FLP464AsyncGate()

        let task = Task { @MainActor in
            await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(
                for: sessionKey,
                tailLoader: { _, _ in tailMessages },
                loader: { _, _ in
                    await fullGate.waitForRelease()
                    return fullMessages
                },
                store: ctx.store
            )
        }

        await fullGate.waitUntilEntered()
        // Stage 1 tail already painted while full history read is still suspended.
        #expect(ctx.store.messagesBySessionKey[sessionKey]?.map(\.id) == ["m-2"])

        fullGate.release()
        await task.value
        // Stage 2 full history replaced the tail placeholder seamlessly.
        #expect(ctx.store.messagesBySessionKey[sessionKey]?.map(\.id) == ["m-1", "m-2"])
    }

    @Test("Authoritative reconcile arriving between tail and full read cancels stale full hydration")
    func generationFenceCancelsStaleFullHistory() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let sessionKey = "ws:fence#agent:s1"
        let tailMessages = [makeMessage(id: "tail-1", sessionKey: sessionKey, index: 1)]
        let staleFull = [
            makeMessage(id: "stale-0", sessionKey: sessionKey, index: 0),
            makeMessage(id: "tail-1", sessionKey: sessionKey, index: 1),
        ]
        let liveMessages = [makeMessage(id: "live-99", sessionKey: sessionKey, index: 99)]
        let fullGate = FLP464AsyncGate()

        let task = Task { @MainActor in
            await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(
                for: sessionKey,
                tailLoader: { _, _ in tailMessages },
                loader: { _, _ in
                    await fullGate.waitForRelease()
                    return staleFull
                },
                store: ctx.store
            )
        }

        await fullGate.waitUntilEntered()
        #expect(ctx.store.messagesBySessionKey[sessionKey]?.map(\.id) == ["tail-1"])

        // Authoritative live update arrives before full disk read completes.
        SessionMessageCacheCoordinator.markAuthoritativeMessageReconcile(for: sessionKey, store: ctx.store)
        ctx.store.messagesBySessionKey[sessionKey] = liveMessages

        fullGate.release()
        await task.value
        // Stale full read must be discarded; live messages stay intact.
        #expect(ctx.store.messagesBySessionKey[sessionKey]?.map(\.id) == ["live-99"])
    }

    // MARK: - 2. Hot Message LRU & Memory Warning Trimming

    @Test("SessionCacheMemoryManager trims LRU sessions above limit and purges inactive sessions on memory warning")
    func messageCacheLRUAndMemoryWarningPruning() throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let shared = ctx.store.sharedData
        let registry = SceneRegistry()
        let sceneId = SceneID()
        registry.updateVisibleSession(scene: sceneId, sessionKey: "ws:1#agent:visible")
        shared.resume.sceneRegistry = registry

        shared.messagesBySessionKey = [
            "ws:1#agent:visible": [makeMessage(id: "v1", sessionKey: "ws:1#agent:visible", index: 1)],
            "ws:1#agent:streaming": [makeMessage(id: "st1", sessionKey: "ws:1#agent:streaming", index: 2)],
            "ws:1#agent:outbox": [makeMessage(id: "o1", sessionKey: "ws:1#agent:outbox", index: 3)],
            "ws:1#agent:cold1": [makeMessage(id: "c1", sessionKey: "ws:1#agent:cold1", index: 4)],
            "ws:1#agent:cold2": [makeMessage(id: "c2", sessionKey: "ws:1#agent:cold2", index: 5)],
        ]
        shared.streamingSessionKeys = ["ws:1#agent:streaming"]
        shared.pendingOutgoing["cid-1"] = PendingOutgoingMessage(
            id: "cid-1",
            sessionKey: "ws:1#agent:outbox",
            content: "pending",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-31T10:00:00Z",
            isSending: false
        )

        // Record access order: cold1 oldest, cold2 newer.
        _ = SessionCacheMemoryManager.recordMessageSessionAccess("ws:1#agent:cold1", in: shared, limit: 10, target: 8)
        _ = SessionCacheMemoryManager.recordMessageSessionAccess("ws:1#agent:cold2", in: shared, limit: 10, target: 8)
        let lruDropped = SessionCacheMemoryManager.recordMessageSessionAccess("ws:1#agent:visible", in: shared, limit: 4, target: 4)
        #expect(lruDropped == ["ws:1#agent:cold1"])
        #expect(shared.messagesBySessionKey["ws:1#agent:cold1"] == nil)
        #expect(shared.messagesBySessionKey["ws:1#agent:cold2"] != nil)

        // Memory warning drops remaining inactive cold2, keeping visible + streaming + outbox.
        let warningDropped = SessionCacheMemoryManager.purgeRefetchableCaches(in: shared)
        #expect(warningDropped == ["ws:1#agent:cold2"])
        #expect(shared.messagesBySessionKey["ws:1#agent:visible"] != nil)
        #expect(shared.messagesBySessionKey["ws:1#agent:streaming"] != nil)
        #expect(shared.messagesBySessionKey["ws:1#agent:outbox"] != nil)
        #expect(shared.messagesBySessionKey["ws:1#agent:cold2"] == nil)
        SessionCacheMemoryManager.reset(for: shared)
    }

    // MARK: - 3. Closed Sidebar Dirty Flag

    @Test("SessionFeedModel defers updates into isDirty while sidebar is closed and flushes synchronously on reveal")
    func closedSidebarDirtyFlagDeferral() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let model = SessionFeedModel(store: ctx.store, userDefaults: ctx.defaults)
        model.startObserving()
        defer { model.stopObserving() }

        #if DEBUG
        let beforeSyncs = model.syncCallCount
        #endif
        model.setSidebarVisible(false)
        #expect(!model.isSidebarVisible)

        // Mutate upstream sessions while sidebar is closed.
        if let firstWs = ctx.store.workspaces.first {
            let added = SessionInfo(
                id: "s-dirty-added",
                name: "Dirty Session",
                createdAt: "2026-12-31T10:10:00Z",
                lastActiveAt: "2026-12-31T10:10:00Z"
            )
            var list = ctx.store.sessionsByWorkspace[firstWs.jid] ?? []
            list.append(added)
            ctx.store.sessionsByWorkspace[firstWs.jid] = list
        }
        for _ in 0..<20 where !model.isDirty {
            await Task.yield()
        }
        #expect(model.isDirty == true)
        #if DEBUG
        #expect(model.syncCallCount == beforeSyncs)
        #endif

        // Revealing flushes synchronously and clears isDirty.
        model.setSidebarVisible(true)
        #expect(model.isDirty == false)
        #if DEBUG
        #expect(model.syncCallCount == beforeSyncs + 1)
        #endif
    }

    // MARK: - 4. Duo Draggable Split Divider & Trailing Action Rail Posture Matrix

    @Test("HCDuoAdaptiveLayoutPolicy clamps 220-340pt divider drag and triggers collapse indicator below 180pt")
    func duoDividerDragAndCollapsePolicy() {
        let grow = HCDuoAdaptiveLayoutPolicy.evaluateSidebarDrag(startWidth: 280, translationWidth: 120)
        #expect(grow.showsCollapseIndicator == false)
        #expect(grow.previewWidth == 340)
        #expect(grow.commitOutcome == .resize(340))

        let shrinkMin = HCDuoAdaptiveLayoutPolicy.evaluateSidebarDrag(startWidth: 280, translationWidth: -80)
        #expect(shrinkMin.showsCollapseIndicator == false)
        #expect(shrinkMin.previewWidth == 220)
        #expect(shrinkMin.commitOutcome == .resize(220))

        let collapse = HCDuoAdaptiveLayoutPolicy.evaluateSidebarDrag(startWidth: 240, translationWidth: -80)
        #expect(collapse.showsCollapseIndicator == true)
        #expect(collapse.commitOutcome == .collapse)
        #expect(collapse.previewWidth == 160)
    }

    @Test("Duo trailing action rail activates strictly on opted-in unfolded landscape Duo and leaves all other postures unchanged")
    func duoTrailingActionRailPostureMatrix() {
        // Default OFF -> never active even on unfolded landscape Duo.
        #expect(!HCDuoAdaptiveLayoutPolicy.showsTrailingActionRail(
            enabledInPreferences: false, posture: .wideRegular, toolbarVerticalEdge: .trailing, isMac: false
        ))

        // Opted ON + unfolded landscape Duo -> active on trailing edge, omits .platform from sidebar chrome
        // while keeping Chat, Agents, and Automations 1-tap reachable, and omits duplicated actions.
        let edge = HCDuoAdaptiveLayoutPolicy.trailingActionRailEdge(
            enabledInPreferences: true, posture: .wideRegular, toolbarVerticalEdge: .trailing, isMac: false
        )
        #expect(edge == .trailing)
        #expect(HCDuoAdaptiveLayoutPolicy.omitsPlatformTabFromSidebarChrome(showsTrailingActionRail: true))
        #expect(HCDuoAdaptiveLayoutPolicy.omitsDuplicatedSidebarActions(showsTrailingActionRail: true))
        #expect(HCShellChromePolicy.showsSidebarSectionBar(usesSectionShell: true, hidesChatTabBar: false))
        let sidebarTabs = HCShellChromePolicy.sectionTabs(omitsPlatformForTrailingRail: true)
        #expect(sidebarTabs == [.chat, .agents, .automations])
        #expect(!sidebarTabs.contains(.platform))
        #expect(HCDuoAdaptiveLayoutPolicy.resolvedRailNewSessionWorkspaceJid(
            feedTargetWorkspaceJid: "ws:feed-scope",
            sceneSelectedWorkspaceJid: "ws:detail-open",
            storeSelectedWorkspaceJid: "ws:store",
            firstWorkspaceJid: "ws:first"
        ) == "ws:feed-scope")

        // Unfolded portrait Duo -> nil.
        #expect(!HCDuoAdaptiveLayoutPolicy.showsTrailingActionRail(
            enabledInPreferences: true, posture: .tallRegular, toolbarVerticalEdge: nil, isMac: false
        ))
        // Folded outer Duo / compact iPhone -> nil even if vertical edge is present.
        #expect(!HCDuoAdaptiveLayoutPolicy.showsTrailingActionRail(
            enabledInPreferences: true, posture: .compact, toolbarVerticalEdge: .trailing, isMac: false
        ))
        // iPad (no vertical toolbar edge) -> nil.
        #expect(!HCDuoAdaptiveLayoutPolicy.showsTrailingActionRail(
            enabledInPreferences: true, posture: .wideRegular, toolbarVerticalEdge: nil, isMac: false
        ))
        // macOS -> nil.
        #expect(!HCDuoAdaptiveLayoutPolicy.showsTrailingActionRail(
            enabledInPreferences: true, posture: .wideRegular, toolbarVerticalEdge: .trailing, isMac: true
        ))
    }

    // MARK: - 5. Single-Slot Pinned <-> Custom Group Transitions & Delete Protection

    @Test("One-step Pinned <-> Custom Group moves preserve single-slot uniqueness, roll back on failure, and guard delete")
    func singleSlotGroupTransitionsRollbackAndDeleteProtection() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let ws = try #require(ctx.store.workspaces.first(where: { ws in
            (ctx.store.sessionsByWorkspace[ws.jid] ?? []).contains(where: { !$0.isPinned })
        }))
        let session = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first(where: { !$0.isPinned }))
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)

        let prefs = WorkspaceSidebarPrefsStore(userDefaults: ctx.defaults, namespace: ctx.store.identityNamespace, isPersistent: true)
        let group = try #require(prefs.createCustomGroup(named: "核心跟进"))

        // 1. Pin session first.
        let pinnedOK = await SidebarCustomGroupCoordinator.togglePinSession(
            workspaceJid: ws.jid, session: session, store: ctx.store, prefs: prefs
        )
        #expect(pinnedOK)
        let pinnedSession = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first { $0.id == session.id })
        #expect(pinnedSession.isPinned == true)

        // 2. Move pinned session directly into custom group in one step -> unpins + assigns group.
        let movedOK = await SidebarCustomGroupCoordinator.moveSessionToGroup(
            workspaceJid: ws.jid, session: pinnedSession, groupId: group.id, store: ctx.store, prefs: prefs
        )
        #expect(movedOK)
        let groupedSession = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first { $0.id == session.id })
        #expect(groupedSession.isPinned == false)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == group.id)

        // Verify feed projection contains session in exactly ONE slot (the custom group section, zero duplicates).
        let feed = SessionFeedModel(store: ctx.store, promotePinned: true, userDefaults: ctx.defaults)
        feed.customGroupPrefsOverride = prefs
        feed.sync()
        let duplicates = SessionFeedListRowStyle.duplicateEntryIDs(in: feed.renderedSections)
        #expect(duplicates.isEmpty)
        let customSection = try #require(feed.renderedSections.first { $0.customGroupId == group.id })
        #expect(customSection.entries.contains { entry in
            if case let .row(row) = entry { return row.runtimeKey == runtimeKey }
            return false
        })

        // 3. Unarchived grouped session is protected from deletion.
        #expect(SidebarCustomGroupCoordinator.deleteEligibility(
            workspaceJid: ws.jid, session: groupedSession, prefs: prefs
        ) == .protectedInCustomGroup(groupName: "核心跟进"))

        // Archiving unlocks deletion eligibility.
        prefs.setSessionArchived(true, for: runtimeKey)
        #expect(SidebarCustomGroupCoordinator.deleteEligibility(
            workspaceJid: ws.jid, session: groupedSession, prefs: prefs
        ) == .allowed)
        prefs.setSessionArchived(false, for: runtimeKey)

        // 4. Remote failure on Custom Group -> Pinned rolls back both pin state and group membership.
        let failedPin = await SidebarCustomGroupCoordinator.togglePinSession(
            workspaceJid: ws.jid,
            session: groupedSession,
            store: ctx.store,
            prefs: prefs,
            remoteSync: FailingCustomGroupRemoteSync()
        )
        #expect(failedPin == false)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == group.id)
        let rolledBack = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first { $0.id == session.id })
        #expect(rolledBack.isPinned == false)

        // 5. One-step Custom Group -> Pinned clears group and pins cleanly.
        let repinnedOK = await SidebarCustomGroupCoordinator.togglePinSession(
            workspaceJid: ws.jid, session: rolledBack, store: ctx.store, prefs: prefs
        )
        #expect(repinnedOK)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)
        let finalSession = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first { $0.id == session.id })
        #expect(finalSession.isPinned == true)
    }

    // MARK: - 6. Review Hardening Regressions (P1 Fixes)

    @Test("Stage 2 full hydration replaces tail when message IDs match but content differs")
    func fullHydrationReplacesStaleTailContentWithMatchingIDs() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let sessionKey = "ws:content-diff#agent:s1"
        let staleTail = [ChatMessage(
            id: "m-1", chatJid: sessionKey, sender: "assistant", senderName: "Bot",
            content: "stale tail text", timestamp: "2026-12-31T10:00:00Z", isFromMe: true
        )]
        let fresherFull = [ChatMessage(
            id: "m-1", chatJid: sessionKey, sender: "assistant", senderName: "Bot",
            content: "updated local-store text", timestamp: "2026-12-31T10:00:00Z", isFromMe: true
        )]
        await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(
            for: sessionKey,
            tailLoader: { _, _ in staleTail },
            loader: { _, _ in fresherFull },
            store: ctx.store
        )
        #expect(ctx.store.messagesBySessionKey[sessionKey]?.first?.content == "updated local-store text")
    }

    @Test("Eviction invalidates delta baseline, preserves tombstones, allows disk rehydration, and protects pending disk writes")
    func evictionLedgerInvalidationAndPendingPersistProtection() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let shared = ctx.store.sharedData
        let evictedKey = "ws:evict#agent:cold"
        let pendingWriteKey = "ws:evict#agent:pending-write"

        let msg1 = makeMessage(id: "m-1", sessionKey: evictedKey, index: 1)
        let tombstoned = makeMessage(id: "m-del", sessionKey: evictedKey, index: 2)
        let ticket = shared.threadLedger.beginFetch(for: evictedKey, at: Date())
        _ = shared.threadLedger.reconcileSnapshot(
            prev: nil, snapshot: [msg1], requestedAt: Date(), for: evictedKey, ticket: ticket
        )
        shared.threadLedger.addTombstone(tombstoned.id, for: evictedKey)
        shared.threadLedger.lastFullPageAtBySessionKey[evictedKey] = Date()
        let staleTicket = shared.threadLedger.beginFetch(for: evictedKey, at: Date())

        shared.messagesBySessionKey = [
            evictedKey: [msg1],
            pendingWriteKey: [makeMessage(id: "pw-1", sessionKey: pendingWriteKey, index: 3)],
        ]
        SessionCacheMemoryManager.markPersistPending(pendingWriteKey, in: shared)

        let dropped = SessionCacheMemoryManager.purgeRefetchableCaches(in: shared)
        #expect(dropped == [evictedKey])
        #expect(shared.messagesBySessionKey[evictedKey] == nil)
        #expect(shared.messagesBySessionKey[pendingWriteKey] != nil)
        // Delta baseline invalidated so post-eviction live message cannot trigger a partial delta cursor.
        #expect(shared.threadLedger.lastFullPageAtBySessionKey[evictedKey] == nil)
        // Pre-eviction in-flight fetch ticket is rejected as stale.
        let staleResult = shared.threadLedger.reconcileSnapshot(
            prev: nil, snapshot: [msg1], requestedAt: Date(), for: evictedKey, ticket: staleTicket
        )
        #expect(staleResult.isStale)

        // Disk rehydration works after eviction while still filtering out tombstoned messages.
        await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(
            for: evictedKey,
            tailLoader: { _, _ in [msg1, tombstoned] },
            loader: { _, _ in [msg1, tombstoned] },
            store: ctx.store
        )
        #expect(ctx.store.messagesBySessionKey[evictedKey]?.map(\.id) == ["m-1"])
        SessionCacheMemoryManager.clearPersistPending(pendingWriteKey, in: shared)
        SessionCacheMemoryManager.reset(for: shared)
    }

    @Test("Dual-store outbox restore preserves unconfirmed delivery restriction when merging manifest into SQLite entries")
    func dualStoreOutboxMergePreservesUnconfirmedState() throws {
        let suiteName = "io.happyclaw.flp464.outbox.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let outboxDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-flp464-outbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outboxDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: outboxDir)
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            outboxDirectory: outboxDir,
            autoRestore: false,
            enableWebSocket: false
        )
        let now = Date()
        let owner = "user-dual-outbox"
        store.activateOwnershipNamespace("https://example.test::\(owner)")
        let user = UserPublic(id: owner, username: owner)
        store.reconcileAuthenticatedAccountUser(user)
        #expect(store.maySubmitOutbox)

        // Persist an in-flight dispatched message to the manifest (simulating crash mid-request).
        let manifestMsg = PendingOutgoingMessage(
            id: "cid-unconfirmed-1",
            sessionKey: "ws:1#agent:s1",
            content: "hello once",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-31T10:00:00Z",
            createdAt: now.addingTimeInterval(-10),
            isSending: true,
            canAutoRetry: true,
            hasDispatched: true
        )
        let resolvedOutboxDir = try #require(store.outboxDirectory)
        #expect(HCMessageOutboxStore.saveSync([manifestMsg], in: resolvedOutboxDir, ownerUserId: owner))

        // First restore SQLite LocalOutboxEntry (which retains canAutoRetry = true).
        let sqliteEntry = LocalOutboxEntry(
            clientMessageId: "cid-unconfirmed-1",
            sessionKey: "ws:1#agent:s1",
            content: "hello once",
            mode: .queue,
            timestamp: "2026-12-31T10:00:00Z",
            createdAt: now.addingTimeInterval(-10),
            error: nil,
            autoRetryCount: 0,
            canAutoRetry: true,
            attachmentRefs: [],
            hasDispatched: true
        )
        store.restoreOwnedOutbox([sqliteEntry])
        #expect(store.pendingOutgoing["cid-unconfirmed-1"]?.canAutoRetry == true)

        // Then merge manifest into existing entries (exact production order in AccountOwnershipGuard).
        store.loadPersistedOutbox(now: now, mergeIntoExisting: true)
        let merged = try #require(store.pendingOutgoing["cid-unconfirmed-1"])
        #expect(merged.canAutoRetry == false)
        #expect(merged.error?.contains("避免重复发送") == true)
    }

    @Test("Direct store.togglePinSession clears custom group, fenced rollback prevents stale overwrite, and archive is visible & reversible")
    func directPinSingleSlotFencedRollbackAndReversibleArchive() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let account = AccountSession(
            transports: ctx.store.transports,
            store: ctx.store
        )
        defer { _ = account.close(reason: .signOut()) }
        let prefs = account.workspaceSidebarPrefs
        let groupA = try #require(prefs.createCustomGroup(named: "分组 A"))
        let groupB = try #require(prefs.createCustomGroup(named: "分组 B"))

        let ws = try #require(ctx.store.workspaces.first(where: { ws in
            (ctx.store.sessionsByWorkspace[ws.jid] ?? []).contains(where: { !$0.isPinned })
        }))
        let session = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first(where: { !$0.isPinned }))
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)

        // 1. Direct AppStore.togglePinSession clears custom group membership (covers Chat/QuickSwitcher/WindowCommands).
        prefs.assignSession(runtimeKey, toGroup: groupA.id)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == groupA.id)
        await ctx.store.togglePinSession(workspaceJid: ws.jid, session: session)
        let pinned = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first { $0.id == session.id })
        #expect(pinned.isPinned == true)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)

        // 2. Archive moves session into trailing `.archived` section; unarchiving or moving to a group restores protection.
        let movedToB = await SidebarCustomGroupCoordinator.moveSessionToGroup(
            workspaceJid: ws.jid, session: pinned, groupId: groupB.id, store: ctx.store, prefs: prefs
        )
        #expect(movedToB)
        let grouped = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first { $0.id == session.id })
        prefs.setSessionArchived(true, for: runtimeKey)
        let feed = SessionFeedModel(store: ctx.store, promotePinned: true, userDefaults: ctx.defaults)
        feed.customGroupPrefsOverride = prefs
        feed.sync()
        let archivedSection = try #require(feed.renderedSections.first { $0.bucket == .archived })
        #expect(archivedSection.entries.contains {
            if case let .row(row) = $0 { return row.runtimeKey == runtimeKey && row.isArchived }
            return false
        })
        #expect(SidebarCustomGroupCoordinator.deleteEligibility(workspaceJid: ws.jid, session: grouped, prefs: prefs) == .allowed)

        // Assigning an archived session to a custom group automatically unarchives and restores delete protection.
        prefs.assignSession(runtimeKey, toGroup: groupA.id)
        #expect(!prefs.isSessionArchived(runtimeKey))
        #expect(SidebarCustomGroupCoordinator.deleteEligibility(
            workspaceJid: ws.jid, session: grouped, prefs: prefs
        ) == .protectedInCustomGroup(groupName: "分组 A"))
    }

    @Test("Automation run assigned to a custom group stays projected in its group when automation fold is collapsed")
    func customGroupProjectsAutomationRunsBeforeFolding() throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let ws = try #require(ctx.store.workspaces.first)
        let autoGrouped = SessionInfo(
            id: "auto-in-group",
            name: "Daily Digest",
            createdAt: "2026-12-31T09:00:00Z",
            lastActiveAt: "2026-12-31T09:05:00Z",
            sourceKind: "automation"
        )
        let autoFolded = SessionInfo(
            id: "auto-folded",
            name: "Hourly Sync",
            createdAt: "2026-12-31T09:10:00Z",
            lastActiveAt: "2026-12-31T09:15:00Z",
            sourceKind: "automation"
        )
        ctx.store.sessionsByWorkspace[ws.jid] = [autoGrouped, autoFolded]

        let prefs = WorkspaceSidebarPrefsStore(userDefaults: ctx.defaults, namespace: ctx.store.identityNamespace, isPersistent: true)
        let group = try #require(prefs.createCustomGroup(named: "巡检"))
        let groupedKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: autoGrouped.id)
        prefs.assignSession(groupedKey, toGroup: group.id)

        let feed = SessionFeedModel(store: ctx.store, promotePinned: true, userDefaults: ctx.defaults)
        feed.customGroupPrefsOverride = prefs
        feed.setScope(.workspace(ws.jid))
        // Automation groups remain collapsed (`expandedGroupIds` empty).
        feed.sync(now: Date(timeIntervalSince1970: 1_798_711_200))

        let customSection = try #require(feed.renderedSections.first { $0.customGroupId == group.id })
        #expect(customSection.entries.contains {
            if case let .row(row) = $0 { return row.runtimeKey == groupedKey }
            return false
        })
        let autoCounts = feed.renderedSections.flatMap(\.entries).compactMap { entry -> Int? in
            if case let .automationGroup(g) = entry { return g.count }
            return nil
        }
        // Only the unassigned automation run stays in the collapsed automation group.
        #expect(autoCounts.reduce(0, +) == 1)
    }

    @Test("Day-change observation survives sidebar hide/reveal cycles and AccountSession wires foreground housekeeping gate")
    func dayChangeSurvivesSidebarToggleAndHousekeepingGateWired() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let account = AccountSession(
            transports: ctx.store.transports,
            store: ctx.store
        )
        defer { _ = account.close(reason: .signOut()) }
        #expect(account.mountedSyncCoordinator.onForegroundHousekeeping != nil)

        #if DEBUG
        let model = SessionFeedModel(store: ctx.store, userDefaults: ctx.defaults)
        model.startObserving()
        defer { model.stopObserving() }
        // Let the detached dayChangeTask begin awaiting NotificationCenter notifications.
        for _ in 0..<5 { await Task.yield() }

        model.setSidebarVisible(false)
        model.setSidebarVisible(true)
        let beforeDayChange = model.syncCallCount

        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        for _ in 0..<50 where model.syncCallCount == beforeDayChange {
            await Task.yield()
        }
        #expect(model.syncCallCount > beforeDayChange)
        #endif
    }

    @Test("Superseded pin rollback does not overwrite a newer group move and failed delete preserves sidebar metadata")
    func fencedPinRollbackAndFailedDeletePreservesMetadata() async throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let account = AccountSession(
            transports: ctx.store.transports,
            store: ctx.store
        )
        defer { _ = account.close(reason: .signOut()) }
        let prefs = account.workspaceSidebarPrefs
        let groupA = try #require(prefs.createCustomGroup(named: "旧分组 A"))
        let groupB = try #require(prefs.createCustomGroup(named: "新分组 B"))

        let ws = try #require(ctx.store.workspaces.first(where: { ws in
            (ctx.store.sessionsByWorkspace[ws.jid] ?? []).contains(where: { !$0.isPinned })
        }))
        let session = try #require(ctx.store.sessionsByWorkspace[ws.jid]?.first(where: { !$0.isPinned }))
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)
        prefs.assignSession(runtimeKey, toGroup: groupA.id)

        // Start a direct pin group clear token (as AppStore.togglePinSession does before awaiting network),
        // then supersede it with a move to group B before the older pin fails and attempts rollback.
        let clear = try #require(SidebarCustomGroupCoordinator.beginDirectPinGroupClear(for: runtimeKey, in: prefs))
        let moved = await SidebarCustomGroupCoordinator.moveSessionToGroup(
            workspaceJid: ws.jid, session: session, groupId: groupB.id, store: ctx.store, prefs: prefs
        )
        #expect(moved)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == groupB.id)

        SidebarCustomGroupCoordinator.rollbackDirectPinGroupClear(
            token: clear.token, previousGroupId: clear.previousGroupId, for: runtimeKey, in: prefs
        )
        // Older pin rollback must be fenced and never overwrite group B back to group A.
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == groupB.id)

        // Failed delete (offline / no apiClient) must preserve sidebar group metadata.
        ctx.store.apiClient = nil
        await ctx.store.deleteSession(workspaceJid: ws.jid, sessionId: session.id)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == groupB.id)

        // Remote removal (`event.isRemoved`) must clear sidebar group and archive metadata.
        prefs.setSessionArchived(true, for: runtimeKey)
        SessionPagingCoordinator.applyAgentStatus(
            store: ctx.store,
            event: AgentStatusEvent(workspaceJid: ws.jid, agentId: session.id, status: "idle", resultSummary: "__removed__")
        )
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)
        #expect(!prefs.isSessionArchived(runtimeKey))
    }

    @Test("Backgrounded scene selection stays protected from memory warning and immediate sidebar reveal syncs pre-delivery mutations")
    func backgroundSceneProtectionAndImmediateSidebarReveal() throws {
        let ctx = try makeIsolatedStore()
        defer {
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            try? FileManager.default.removeItem(at: ctx.cacheDir)
        }
        let shared = ctx.store.sharedData
        let registry = SceneRegistry()
        let bgScene = SceneID()
        let bgKey = "ws:bg#agent:selected"
        let coldKey = "ws:bg#agent:cold"
        registry.updatePhase(scene: bgScene, phase: .background)
        registry.updateVisibleSession(scene: bgScene, sessionKey: bgKey)
        shared.resume.sceneRegistry = registry
        shared.messagesBySessionKey = [
            bgKey: [makeMessage(id: "bg-1", sessionKey: bgKey, index: 1)],
            coldKey: [makeMessage(id: "cold-1", sessionKey: coldKey, index: 2)],
        ]

        let dropped = SessionCacheMemoryManager.purgeRefetchableCaches(in: shared)
        #expect(dropped == [coldKey])
        #expect(shared.messagesBySessionKey[bgKey] != nil)
        SessionCacheMemoryManager.reset(for: shared)

        // Mutate upstream while hidden and reveal synchronously BEFORE queued `onChange` task executes.
        let model = SessionFeedModel(store: ctx.store, userDefaults: ctx.defaults)
        model.startObserving()
        defer { model.stopObserving() }
        model.setSidebarVisible(false)
        let ws = try #require(ctx.store.workspaces.first)
        let added = SessionInfo(id: "s-immediate-reveal", name: "Immediate Reveal", createdAt: "2026-12-31T10:20:00Z", lastActiveAt: "2026-12-31T10:20:00Z")
        ctx.store.sessionsByWorkspace[ws.jid] = (ctx.store.sessionsByWorkspace[ws.jid] ?? []) + [added]
        #expect(!model.isDirty) // queued MainActor Task has not run yet
        model.setSidebarVisible(true)
        let renderedIds = model.renderedSections.flatMap(\.entries).compactMap { entry -> String? in
            if case let .row(row) = entry { return row.sessionId }
            return nil
        }
        #expect(renderedIds.contains("s-immediate-reveal"))
    }
}
