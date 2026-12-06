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

    @Test("AppearancePreferences decodes legacy payloads without fontFamily cleanly")
    func appearanceLegacyFontFamilyFallback() throws {
        let json = #"{"colorScheme":"teal","appearanceMode":"dark","useAnthropicSerif":true}"#
        let decoded = try JSONDecoder().decode(AppearancePreferences.self, from: Data(json.utf8))
        #expect(decoded.fontFamily == .serif)
        #expect(decoded.useAnthropicSerif == true)
    }

    // Regression: returning from the background left the chat viewport stranded in blank
    // offset space because nothing re-anchored it (`onAppear` does not fire again on resume).
    @Test("Foreground resume after backgrounding re-settles the chat scroll position")
    func foregroundRecoveryResettlesAfterBackground() {
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(hasMessages: true, didEnterBackground: true)
                == .resettleWithoutAnimation
        )
    }

    @Test("Foreground resume without a real background trip keeps the reading position")
    func foregroundRecoveryIgnoresInactiveOnlyTrips() {
        // `.inactive` (notification centre, call banner, app-switcher peek) keeps rows alive.
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(hasMessages: true, didEnterBackground: false)
                == HCChatScrollPolicy.ForegroundScrollRecovery.none
        )
        // An empty session has nothing to anchor to.
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(hasMessages: false, didEnterBackground: true)
                == HCChatScrollPolicy.ForegroundScrollRecovery.none
        )
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(hasMessages: false, didEnterBackground: false)
                == HCChatScrollPolicy.ForegroundScrollRecovery.none
        )
    }

    // Regression for the blank switch: an unsettled session, and an empty-to-populated first
    // load, must snap without animation so the bottom-most rows actually materialize.
    @Test("Bottom scroll snaps without animation until the session has settled")
    func bottomScrollSnapsBeforeSettling() {
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true, hasSettledInitialScroll: false,
                previousTailId: "m1", newTailId: "m2"
            ) == .settleWithoutAnimation
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true, hasSettledInitialScroll: true,
                previousTailId: nil, newTailId: "m1"
            ) == .settleWithoutAnimation
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true, hasSettledInitialScroll: true,
                previousTailId: "m1", newTailId: "m2"
            ) == .animateToBottom
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: false, hasSettledInitialScroll: true,
                previousTailId: nil, newTailId: nil
            ) == .ignore
        )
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
