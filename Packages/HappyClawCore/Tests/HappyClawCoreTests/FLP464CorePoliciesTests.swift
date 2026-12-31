import Foundation
import HappyClawCore
import HappyClawKit
import Testing

@Suite("FLP-464 Core Policies (Tail Cache, LRU, ForegroundGate, OutboxRecovery, SidebarGroups)")
struct FLP464CorePoliciesTests {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-flp464-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMessage(id: String, index: Int) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: "ws:1#agent:s1",
            sender: "user",
            senderName: "User",
            content: "message-\(index)",
            timestamp: "2026-12-31T10:00:\(String(format: "%02d", index % 60))Z",
            isFromMe: true
        )
    }

    // MARK: - Tail Snapshot & Disk Cache Policy

    @Test("HCStateCache saves, loads async, and removes sibling .tail.json alongside full .json")
    func stateCacheTailRoundTripAndRemove() async throws {
        let dir = try makeTempDir("tail")
        defer { try? FileManager.default.removeItem(at: dir) }

        let all = (1...40).map { makeMessage(id: "m-\($0)", index: $0) }
        let tail = SessionMessageDiskCachePolicy.tailMessages(from: all)
        #expect(tail.count == SessionMessageDiskCachePolicy.tailSnapshotLimit)
        #expect(tail.first?.id == "m-16")
        #expect(tail.last?.id == "m-40")

        HCStateCache.saveIfChanged("session_key_1", value: all, in: dir)
        HCStateCache.saveTailIfChanged("session_key_1", value: tail, in: dir)
        HCStateCache.flush()

        let loadedTail = await HCStateCache.loadTailAsync("session_key_1", as: [ChatMessage].self, in: dir)
        let loadedFull = await HCStateCache.loadAsync("session_key_1", as: [ChatMessage].self, in: dir)
        #expect(loadedTail?.map(\.id) == tail.map(\.id))
        #expect(loadedFull?.count == 40)

        let tailFile = dir.appendingPathComponent("session_key_1.tail.json")
        #expect(FileManager.default.fileExists(atPath: tailFile.path))

        HCStateCache.remove("session_key_1", in: dir)
        HCStateCache.flush()
        #expect(HCStateCache.loadTail("session_key_1", as: [ChatMessage].self, in: dir) == nil)
        #expect(HCStateCache.load("session_key_1", as: [ChatMessage].self, in: dir) == nil)
    }

    @Test("SessionMessageDiskCachePolicy.tailMessages strips ephemeral local placeholders")
    func tailMessagesFiltersEphemeral() {
        let messages = [
            makeMessage(id: "m-1", index: 1),
            makeMessage(id: "reply-stream-1", index: 2),
            makeMessage(id: "local-draft-1", index: 3),
            makeMessage(id: "pending-opt-1", index: 4),
            makeMessage(id: "m-2", index: 5),
        ]
        let tail = SessionMessageDiskCachePolicy.tailMessages(from: messages, limit: 10)
        #expect(tail.map(\.id) == ["m-1", "m-2"])
    }

    // MARK: - LRU & Memory Warning Eviction Policy

    @Test("HCCacheBounds LRU touches recency, evicts oldest non-protected keys, and purges on memory warning")
    func cacheBoundsLRUAndMemoryWarning() {
        var order: [String] = []
        for idx in 1...5 {
            order = HCCacheBounds.touchLRU("s\(idx)", in: order)
        }
        // Touch s1 so s2 becomes the oldest.
        order = HCCacheBounds.touchLRU("s1", in: order)
        #expect(order == ["s2", "s3", "s4", "s5", "s1"])

        let keys = Set(order)
        let protected: Set<String> = ["s2"]
        let evicted = HCCacheBounds.lruEvictions(keys, accessOrder: order, limit: 4, target: 3) { protected.contains($0) }
        #expect(evicted == ["s3", "s4"])

        let warningDropped = Set(HCCacheBounds.memoryWarningEvictions(keys) { $0 == "s1" || $0 == "s2" })
        #expect(warningDropped == ["s3", "s4", "s5"])
    }

    // MARK: - HCForegroundRefreshGate

    @Test("HCForegroundRefreshGate defers cold start, skips brief switch within cooldown, and runs after long away or cooldown")
    func foregroundRefreshGateStateMachine() {
        var gate = HCForegroundRefreshGate(
            initialDelay: .milliseconds(800),
            cooldown: .seconds(45),
            shortBackgroundThreshold: .seconds(20)
        )
        let t0 = ContinuousClock.now

        // Cold start defers past first frame.
        #expect(gate.evaluate(isInitial: true, at: t0) == .deferBy(.milliseconds(800)))

        // Mark executed at t0 + 1s.
        let tRun = t0.advanced(by: .seconds(1))
        gate.markRan(at: tRun)

        // Brief background (5s away) within 45s cooldown -> skip.
        gate.enteredBackground(at: tRun.advanced(by: .seconds(5)))
        #expect(gate.evaluate(isInitial: false, at: tRun.advanced(by: .seconds(10))) == .skip)

        // Long background (25s away >= 20s threshold) still within cooldown -> runNow.
        gate.enteredBackground(at: tRun.advanced(by: .seconds(10)))
        #expect(gate.evaluate(isInitial: false, at: tRun.advanced(by: .seconds(35))) == .runNow)

        // Brief background (3s away) after cooldown elapsed (50s >= 45s) -> runNow.
        gate.enteredBackground(at: tRun.advanced(by: .seconds(47)))
        #expect(gate.evaluate(isInitial: false, at: tRun.advanced(by: .seconds(50))) == .runNow)

        gate.reset()
        #expect(gate.lastBackgroundAt == nil)
        #expect(gate.lastRunAt == nil)
    }

    // MARK: - HCOutboxRecoveryPolicy

    @Test("HCOutboxRecoveryPolicy separates pre-dispatch retryable crashes from post-dispatch unconfirmed crashes")
    func outboxRecoveryPolicyCases() {
        // Crashed before dispatch left device -> safely retryable.
        let preDispatch = HCOutboxRecoveryPolicy.evaluate(
            wasSending: true,
            hasDispatched: false,
            chunkFinishInFlight: false,
            previousCanAutoRetry: true,
            previousError: nil,
            withinDedupWindow: true
        )
        #expect(preDispatch.state == .retryable)
        #expect(preDispatch.canAutoRetry == true)

        // Crashed after HTTP dispatch without confirmation -> .unconfirmed, no blind auto-retry.
        let postDispatch = HCOutboxRecoveryPolicy.evaluate(
            wasSending: true,
            hasDispatched: true,
            chunkFinishInFlight: false,
            previousCanAutoRetry: true,
            previousError: nil,
            withinDedupWindow: true
        )
        #expect(postDispatch.state == .unconfirmed)
        #expect(postDispatch.canAutoRetry == false)
        #expect(postDispatch.restoredError?.contains("未收到服务端确认") == true)

        // Chunk finish in flight -> .unconfirmed.
        let chunkFinish = HCOutboxRecoveryPolicy.evaluate(
            wasSending: false,
            hasDispatched: false,
            chunkFinishInFlight: true,
            previousCanAutoRetry: true,
            previousError: nil,
            withinDedupWindow: true
        )
        #expect(chunkFinish.state == .unconfirmed)
        #expect(chunkFinish.canAutoRetry == false)

        // Expired past 24h dedup window -> .manualOnly.
        let expired = HCOutboxRecoveryPolicy.evaluate(
            wasSending: true,
            hasDispatched: false,
            chunkFinishInFlight: false,
            previousCanAutoRetry: true,
            previousError: nil,
            withinDedupWindow: false
        )
        #expect(expired.state == .manualOnly)
        #expect(expired.canAutoRetry == false)
    }

    // MARK: - Sidebar Single-Slot Projection & Delete Protection

    @Test("HCSidebarSlotProjection guarantees mutual exclusion across pinned, custom groups, and recent")
    func sidebarSingleSlotProjection() {
        struct Entry: Sendable {
            let key: String
            let pinned: Bool
        }
        let workGroup = HCSidebarCustomGroup(id: "g-work", name: "工作")
        let researchGroup = HCSidebarCustomGroup(id: "g-res", name: "调研")
        let groups = [workGroup, researchGroup]
        let items = [
            Entry(key: "s-pinned-only", pinned: true),
            // Even if stale mapping assigns a group to a pinned item, it occupies only the pinned slot.
            Entry(key: "s-pinned-stale-group", pinned: true),
            Entry(key: "s-work", pinned: false),
            Entry(key: "s-work", pinned: false), // duplicate key dropped
            Entry(key: "s-stale-group", pinned: false), // unknown group falls back to recent
            Entry(key: "s-recent", pinned: false),
        ]
        let assignments: [String: String] = [
            "s-pinned-stale-group": "g-work",
            "s-work": "g-work",
            "s-stale-group": "g-deleted",
        ]

        let partition = HCSidebarSlotProjection.partition(
            items,
            groups: groups,
            key: \.key,
            isPinned: \.pinned,
            assignedGroupId: { assignments[$0] }
        )

        #expect(partition.pinned.map(\.key) == ["s-pinned-only", "s-pinned-stale-group"])
        #expect(partition.customGroups.count == 1)
        #expect(partition.customGroups.first?.group.id == "g-work")
        #expect(partition.customGroups.first?.items.map(\.key) == ["s-work"])
        #expect(partition.recent.map(\.key) == ["s-stale-group", "s-recent"])
    }

    @Test("HCSidebarSessionRemovalPolicy blocks deleting unarchived grouped sessions and allows ungrouped or archived")
    func sidebarDeleteProtectionPolicy() {
        let groups = [HCSidebarCustomGroup(id: "g1", name: "重点项目")]

        let blocked = HCSidebarSessionRemovalPolicy.eligibility(isArchived: false, customGroupId: "g1", groups: groups)
        #expect(blocked == .protectedInCustomGroup(groupName: "重点项目"))
        #expect(!blocked.isAllowed)
        #expect(HCSidebarSessionRemovalPolicy.protectionMessage(groupName: "重点项目").contains("移出分组或归档"))

        // Archived grouped session is deletable.
        #expect(HCSidebarSessionRemovalPolicy.eligibility(isArchived: true, customGroupId: "g1", groups: groups) == .allowed)
        // Ungrouped session is deletable.
        #expect(HCSidebarSessionRemovalPolicy.eligibility(isArchived: false, customGroupId: nil, groups: groups) == .allowed)
        // Deleted/undefined group ID is deletable.
        #expect(HCSidebarSessionRemovalPolicy.eligibility(isArchived: false, customGroupId: "g-missing", groups: groups) == .allowed)
    }

    // MARK: - AppearancePreferences & Toolbar Layout

    @Test("AppearancePreferences decodes legacy JSON safely with Duo rail disabled by default and clamps sidebar width")
    func appearancePreferencesBackwardCompatibility() throws {
        let legacyJSON = Data(#"{"colorScheme":"teal","appearanceMode":"dark"}"#.utf8)
        let decoded = try JSONDecoder().decode(AppearancePreferences.self, from: legacyJSON)
        #expect(decoded.colorScheme == .teal)
        #expect(decoded.duoTrailingActionRail == false)
        #expect(decoded.regularSidebarWidth == nil)

        let clampedLow = AppearancePreferences(regularSidebarWidth: 100)
        #expect(clampedLow.regularSidebarWidth == 220)
        let clampedHigh = AppearancePreferences(regularSidebarWidth: 500)
        #expect(clampedHigh.regularSidebarWidth == 340)

        let layoutWithRail = HCConversationListToolbarLayout(pendingInboxCount: 2, isSidebarColumn: true, omitsNewSession: true)
        #expect(!layoutWithRail.barActions.contains(.newSession))
        #expect(layoutWithRail.overflowActions.contains(.inbox))
    }
}
