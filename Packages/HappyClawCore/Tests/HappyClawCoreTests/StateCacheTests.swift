import Foundation
import Testing
@testable import HappyClawCore

@Suite("HCStateCache & HCCoalescedRefresh")
struct StateCacheTests {
    @Test("HCStateCache round-trips snapshots and clears cleanly on sign-out")
    func stateCacheRoundTripAndClear() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-state-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        struct Sample: Codable, Equatable, Sendable {
            let names: [String]
        }

        let initial = Sample(names: ["Home", "HappyClaw"])
        HCStateCache.saveSync("workspaces", value: initial, in: dir)
        let loaded = HCStateCache.load("workspaces", as: Sample.self, in: dir)
        #expect(loaded == initial)

        HCStateCache.clearAll(in: dir)
        #expect(HCStateCache.load("workspaces", as: Sample.self, in: dir) == nil)
    }

    @Test("HCStateCache saveIfChanged encodes asynchronously and remove evicts a single key")
    func stateCacheAsyncSaveAndRemove() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-state-cache-async-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        struct Sample: Codable, Equatable, Sendable {
            let names: [String]
        }

        let first = Sample(names: ["Alpha"])
        let second = Sample(names: ["Beta"])
        HCStateCache.saveIfChanged("session_a", value: first, in: dir)
        HCStateCache.saveIfChanged("session_b", value: second, in: dir)
        HCStateCache.flush()

        #expect(HCStateCache.load("session_a", as: Sample.self, in: dir) == first)
        #expect(HCStateCache.load("session_b", as: Sample.self, in: dir) == second)

        HCStateCache.remove("session_a", in: dir)
        HCStateCache.flush()

        #expect(HCStateCache.load("session_a", as: Sample.self, in: dir) == nil)
        #expect(HCStateCache.load("session_b", as: Sample.self, in: dir) == second)
    }

    @Test("HCStateCache loadAsync reads saved snapshots and clearAll prevents queued write resurrection")
    func stateCacheLoadAsyncAndClearAllGenerationGuard() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-state-cache-clear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        struct Sample: Codable, Equatable, Sendable {
            let names: [String]
        }

        let payload = Sample(names: Array(repeating: "secret-chat-history", count: 200))
        HCStateCache.saveIfChanged("messages", value: payload, in: dir)
        let loaded = await HCStateCache.loadAsync("messages", as: Sample.self, in: dir)
        #expect(loaded == payload)

        // Enqueue multiple async writes and removes and immediately clearAll (sign-out):
        // queued operations from before clearAll MUST NOT resurrect or erase post-clearAll data.
        for index in 0 ..< 16 {
            HCStateCache.saveIfChanged("queued_\(index)", value: Sample(names: ["leaked-\(index)"]), in: dir)
        }
        HCStateCache.remove("messages", in: dir)
        HCStateCache.clearAll(in: dir)
        HCStateCache.flush()

        for index in 0 ..< 16 {
            #expect(await HCStateCache.loadAsync("queued_\(index)", as: Sample.self, in: dir) == nil)
        }
        #expect(await HCStateCache.loadAsync("messages", as: Sample.self, in: dir) == nil)

        // Subsequent writes after clearAll belong to the new generation and persist normally.
        let fresh = Sample(names: ["new-account"])
        HCStateCache.saveIfChanged("messages", value: fresh, in: dir)
        #expect(await HCStateCache.loadAsync("messages", as: Sample.self, in: dir) == fresh)
    }

    @Test("HCCoalescedRefresh deduplicates concurrent refreshes and respects TTL")
    @MainActor
    func coalescedRefreshDeduplicatesAndRespectsTTL() async {
        final class Box { var count = 0 }
        let coalescer = HCCoalescedRefresh()
        let box = Box()

        let t1 = Task { @MainActor in
            await coalescer.run(key: "agents", ttl: 60) {
                box.count += 1
                try? await Task.sleep(for: .milliseconds(30))
                return true
            }
        }
        let t2 = Task { @MainActor in
            await coalescer.run(key: "agents", ttl: 60) {
                box.count += 1
                return true
            }
        }
        await t1.value
        await t2.value
        #expect(box.count == 1)

        // Fresh within TTL -> skipped
        await coalescer.run(key: "agents", ttl: 60) {
            box.count += 1
            return true
        }
        #expect(box.count == 1)

        // Forced refresh bypasses TTL
        await coalescer.run(key: "agents", ttl: 60, force: true) {
            box.count += 1
            return true
        }
        #expect(box.count == 2)
    }

    @Test("写入后的刷新等待旧请求，再取新快照，即使旧请求刷新了 TTL", .timeLimit(.minutes(1)))
    @MainActor
    func refreshAfterCurrentRunsNewOperation() async {
        let coalescer = HCCoalescedRefresh()
        let entered = AsyncStream.makeStream(of: Void.self)
        let queued = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            entered.continuation.finish()
            queued.continuation.finish()
            release.continuation.finish()
        }
        var events: [String] = []
        let old = Task { @MainActor in
            await coalescer.run(key: "workspaces", ttl: 60) {
                entered.continuation.yield(())
                for await _ in release.stream { break }
                events.append("old")
                return true
            }
        }
        for await _ in entered.stream { break }
        let afterWrite = Task { @MainActor in
            queued.continuation.yield(())
            await coalescer.run(key: "workspaces", ttl: 60, afterCurrent: true) {
                events.append("fresh")
                return true
            }
        }
        for await _ in queued.stream { break }
        #expect(events.isEmpty)
        release.continuation.finish()
        await old.value
        await afterWrite.value
        #expect(events == ["old", "fresh"])
    }

    @Test("HCChatScrollPolicy releases follow on user swipe-up and re-arms at bottom")
    func scrollPolicyFollowLatch() {
        var latch = HCChatScrollPolicy.FollowLatch()
        #expect(latch.isFollowing == true)

        latch = HCChatScrollPolicy.resolveFollow(
            current: latch,
            event: .geometryChanged(distanceFromBottom: 180, isStreaming: true, isUserInteracting: true)
        )
        #expect(latch.isFollowing == false)
        #expect(HCChatScrollPolicy.showsJumpToBottom(distanceFromBottom: 180, isStreaming: true, isFollowing: latch.isFollowing, hasContent: true) == true)

        latch = HCChatScrollPolicy.resolveFollow(
            current: latch,
            event: .geometryChanged(distanceFromBottom: 8, isStreaming: true, isUserInteracting: false)
        )
        #expect(latch.isFollowing == true)
        #expect(HCChatScrollPolicy.showsJumpToBottom(distanceFromBottom: 8, isStreaming: true, isFollowing: latch.isFollowing, hasContent: true) == false)
    }

    // Regression: opening a conversation returned neither to the newest message nor to the
    // position the user had scrolled to.
    @Test("Opening a session returns to the remembered anchor when that message is still loaded")
    func initialPlacementRestoresRememberedAnchor() {
        let loaded: Set<String> = ["m1", "m2", "m3"]
        #expect(
            HCChatScrollPolicy.resolveInitialPlacement(rememberedAnchorId: "m2", loadedMessageIds: loaded)
                == .anchor(messageId: "m2")
        )
        // No record at all -> newest message.
        #expect(
            HCChatScrollPolicy.resolveInitialPlacement(rememberedAnchorId: nil, loadedMessageIds: loaded)
                == .bottom
        )
        // The remembered message has been purged from the loaded page: scrolling to an id
        // SwiftUI cannot resolve is a silent no-op, so fall back to the bottom instead.
        #expect(
            HCChatScrollPolicy.resolveInitialPlacement(rememberedAnchorId: "gone", loadedMessageIds: loaded)
                == .bottom
        )
        #expect(
            HCChatScrollPolicy.resolveInitialPlacement(rememberedAnchorId: "m1", loadedMessageIds: [])
                == .bottom
        )
    }

    @Test("Leaving while a remembered anchor is still being restored keeps that anchor")
    func anchorToRememberKeepsTheAnchorWhileRestoring() {
        #expect(
            HCChatScrollPolicy.anchorToRemember(isFollowingBottom: false, topVisibleMessageId: "m9", isRestoringAnchor: true)
                == .keep
        )
        #expect(
            HCChatScrollPolicy.anchorToRemember(isFollowingBottom: true, topVisibleMessageId: "m9", isRestoringAnchor: true)
                == .keep
        )
    }

    @Test("Being parked at the bottom is remembered as no anchor at all")
    func anchorToRememberSkipsBottomFollowing() {
        #expect(HCChatScrollPolicy.anchorToRemember(isFollowingBottom: true, topVisibleMessageId: "m9") == .clear)
        #expect(HCChatScrollPolicy.anchorToRemember(isFollowingBottom: true, topVisibleMessageId: nil) == .clear)
        #expect(
            HCChatScrollPolicy.anchorToRemember(isFollowingBottom: false, topVisibleMessageId: "m4")
                == .set(messageId: "m4")
        )
        // Not at the bottom, but no visible row known: an unknown position keeps the old record.
        #expect(HCChatScrollPolicy.anchorToRemember(isFollowingBottom: false, topVisibleMessageId: nil) == .keep)
    }

    @Test("Content arriving lands a session once, then never yanks a parked reader to the bottom")
    func placementRequestsOnlyLandOnce() {
        // The session view appeared empty; the cache or network then delivers messages.
        #expect(
            HCChatScrollPolicy.resolvePlacementRequest(hasMessages: false, hasSettledInitialScroll: false, isFollowingBottom: true)
                == .ignore
        )
        #expect(
            HCChatScrollPolicy.resolvePlacementRequest(hasMessages: true, hasSettledInitialScroll: false, isFollowingBottom: true)
                == .applyInitialPlacement
        )
        // Landed on a remembered anchor (not following): a later page with new messages stays put.
        #expect(
            HCChatScrollPolicy.resolvePlacementRequest(hasMessages: true, hasSettledInitialScroll: true, isFollowingBottom: false)
                == .ignore
        )
        // Landed on the newest message: keep following it.
        #expect(
            HCChatScrollPolicy.resolvePlacementRequest(hasMessages: true, hasSettledInitialScroll: true, isFollowingBottom: true)
                == .followBottom
        )
    }

    @Test("A following view that drifted from the bottom by itself is pinned again; a dragged one is not")
    func repinOnlyWhenDriftingWhileFollowing() {
        func repin(
            reArm: Bool = false, stranded: Bool = false, following: Bool = true, user: Bool = false,
            settled: Bool = true, programmatic: Bool = false
        ) -> Bool {
            HCChatScrollPolicy.shouldRepinToBottom(
                isWithinReArm: reArm, isStranded: stranded, isFollowingBottom: following,
                isUserScrolling: user, hasSettledInitialScroll: settled, isProgrammaticJump: programmatic
            )
        }
        #expect(repin())
        #expect(!repin(reArm: true))
        #expect(!repin(stranded: true)) // the stranded-viewport recovery owns that case
        #expect(!repin(following: false)) // parked in the history on purpose
        #expect(!repin(user: true))
        #expect(!repin(settled: false))
        // In-chat search jumping into the history while following must not be pulled back.
        #expect(!repin(programmatic: true))
    }

    @Test("A drag that starts and ends away from the bottom stops following it")
    func dragAwayFromBottomStopsFollowing() {
        var latch = HCChatScrollPolicy.FollowLatch()
        latch = HCChatScrollPolicy.resolveFollow(current: latch, event: .userScrollBegin)
        latch = HCChatScrollPolicy.resolveFollow(current: latch, event: .userScrollEnd(isAtBottom: false))
        #expect(!latch.isFollowing)
        latch = HCChatScrollPolicy.resolveFollow(current: latch, event: .userScrollBegin)
        latch = HCChatScrollPolicy.resolveFollow(current: latch, event: .userScrollEnd(isAtBottom: true))
        #expect(latch.isFollowing)
    }

    @Test("AppearancePreferences decodes legacy payloads without fontFamily cleanly")
    func appearanceLegacyFontFamilyFallback() throws {
        let json = #"{"colorScheme":"teal","appearanceMode":"dark","useAnthropicSerif":true}"#
        let decoded = try JSONDecoder().decode(AppearancePreferences.self, from: Data(json.utf8))
        #expect(decoded.fontFamily == .serif)
        #expect(decoded.useAnthropicSerif == true)
    }

    @Test("HCStateCache.removeFiles(withPrefix:) prunes legacy messages_ files without touching session_messages_")
    func stateCachePrunesLegacyPrefixOnly() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-prefix-prune-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        HCStateCache.saveSync("messages_legacy_jid", value: ["old"], in: dir)
        HCStateCache.saveSync("session_messages_abc123", value: ["new"], in: dir)
        HCStateCache.removeFiles(withPrefix: "messages_", in: dir)
        HCStateCache.flush()

        #expect(HCStateCache.load("messages_legacy_jid", as: [String].self, in: dir) == nil)
        #expect(HCStateCache.load("session_messages_abc123", as: [String].self, in: dir) == ["new"])
    }
}

@Suite("Cancelled refresh cleanup")
@MainActor
struct CancelledRefreshTests {
    @Test func cancelledOperationReleasesKeyWithoutMarkingFresh() async {
        let coalescer = HCCoalescedRefresh()
        await coalescer.run(key: "cancelled") {
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        #expect(!coalescer.isFresh("cancelled", ttl: 30))
        var reran = false
        await coalescer.run(key: "cancelled") { reran = true; return true }
        #expect(reran)
        #expect(coalescer.isFresh("cancelled", ttl: 30))
    }
}

@Suite("Chat scroll session switch policy")
struct ChatScrollSessionSwitchTests {
    @Test func initialEmptyToPopulatedSnapsWithoutAnimation() {
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: false,
                hasSettledInitialScroll: false,
                previousTailId: nil,
                newTailId: nil
            ) == .ignore
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true,
                hasSettledInitialScroll: false,
                previousTailId: nil,
                newTailId: "m-50"
            ) == .settleWithoutAnimation
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true,
                hasSettledInitialScroll: false,
                previousTailId: "m-49",
                newTailId: "m-50"
            ) == .settleWithoutAnimation
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true,
                hasSettledInitialScroll: true,
                previousTailId: nil,
                newTailId: "m-1"
            ) == .settleWithoutAnimation
        )
    }

    @Test func subsequentMessageInSettledSessionAnimates() {
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true,
                hasSettledInitialScroll: true,
                previousTailId: "m-49",
                newTailId: "m-50"
            ) == .animateToBottom
        )
    }
}
