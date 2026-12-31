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

        let beforeSyncs = model.syncCallCount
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
        #expect(model.syncCallCount == beforeSyncs)

        // Revealing flushes synchronously and clears isDirty.
        model.setSidebarVisible(true)
        #expect(model.isDirty == false)
        #expect(model.syncCallCount == beforeSyncs + 1)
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

        // Opted ON + unfolded landscape Duo -> active on trailing edge, hides sidebar footer, omits duplicates.
        let edge = HCDuoAdaptiveLayoutPolicy.trailingActionRailEdge(
            enabledInPreferences: true, posture: .wideRegular, toolbarVerticalEdge: .trailing, isMac: false
        )
        #expect(edge == .trailing)
        #expect(HCDuoAdaptiveLayoutPolicy.hidesSidebarBottomFooter(showsTrailingActionRail: true))
        #expect(HCDuoAdaptiveLayoutPolicy.omitsDuplicatedSidebarActions(showsTrailingActionRail: true))
        #expect(!HCShellChromePolicy.showsSidebarSectionBar(
            usesSectionShell: true, hidesChatTabBar: false, hidesForTrailingActionRail: true
        ))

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
}
