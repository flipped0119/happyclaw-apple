import CoreGraphics
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawChatUI

@Suite("Single-Line Composer Layout Skip & Direct Rebuild Restore (FLP-463)")
struct ComposerSingleLineAndRebuildRestoreTests {
    @Test func singleLineAndCJKIMEMarkedTextSkipRedundantLayoutAndScroll() {
        #expect(HCComposerSingleLineScrollPolicy.shouldSkipLayoutAndScroll(
            isScrollEnabled: false,
            text: "你好世界",
            hasMarkedText: false
        ))
        // CJK IME composition stage on single non-overflowing line also skips redundant layout/scroll.
        #expect(HCComposerSingleLineScrollPolicy.shouldSkipLayoutAndScroll(
            isScrollEnabled: false,
            text: "ni hao",
            hasMarkedText: true
        ))
        // Multi-line or overflowing text must keep scroll-to-caret active.
        #expect(!HCComposerSingleLineScrollPolicy.shouldSkipLayoutAndScroll(
            isScrollEnabled: false,
            text: "line1\nline2",
            hasMarkedText: false
        ))
        #expect(!HCComposerSingleLineScrollPolicy.shouldSkipLayoutAndScroll(
            isScrollEnabled: true,
            text: "overflowing draft",
            hasMarkedText: false
        ))
    }

    @MainActor
    @Test func controllerDrivenRebuildUsesHeightAwareSavedGapRestoration() {
        final class FakeSurface: ChatCollectionSurface {
            var geometry: ChatCollectionGeometry
            var visibleMessageFrames: [(id: String, frame: CGRect)] = [
                ("m1", CGRect(x: 0, y: 100, width: 390, height: 80)),
            ]
            var appliedOffsets: [CGFloat] = []
            var reloadCount = 0
            var suppressesLayoutCorrections = false

            init(geometry: ChatCollectionGeometry) {
                self.geometry = geometry
            }

            func frame(ofMessage id: String) -> CGRect? { nil }
            func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) {
                appliedOffsets.append(offsetY)
                geometry.contentOffsetY = offsetY
            }
            func layoutNow() {}
            func reloadAll() {
                reloadCount += 1
                // Simulate rebuilt surface resetting to unmeasured single-screen height before full layout.
                geometry.contentHeight = geometry.boundsHeight
                geometry.contentOffsetY = 0
            }
        }

        // Pre-rebuild: contentHeight = 1600, boundsHeight = 700 -> maxOffsetY = 900.
        // Reader is positioned at offset 640 (savedGap = 260pt above bottom).
        let surface = FakeSurface(geometry: ChatCollectionGeometry(
            contentOffsetY: 640,
            contentHeight: 1_600,
            boundsHeight: 700,
            insetTop: 0,
            insetBottom: 0
        ))
        let adapter = CollectionChatViewportAdapter()
        adapter.surface = surface
        let controller = ChatScrollController(clock: ManualTestClock())
        controller.attach(adapter)
        controller.environment = ChatScrollEnvironment(
            messages: {
                [ChatMessage(id: "m1", chatJid: "ws:1", sender: "u", senderName: "U", content: "hi", timestamp: "2026-12-31T00:00:00Z", isFromMe: false)]
            },
            activeSessionKey: { "ws:1" },
            hasTrailingNonMessageContent: { false },
            isStreaming: { false },
            initialPlacement: { _ in .bottom },
            rememberAnchor: { _, _ in },
            messagesForSession: { _ in [] },
            reduceMotion: { true }
        )

        controller.rebuild(reanchor: true)
        #expect(surface.reloadCount == 1)
        // Must NOT clamp to bottom (0) while rebuilt height is not yet ready!
        #expect(surface.appliedOffsets.isEmpty)
        #expect(adapter.pendingCommand != nil)
        #expect(adapter.hasPendingRestore)
        #expect(!controller.followLatch.isFollowing)

        // An intermediate short-height layout reporting `isWithinReArm == true` must NOT re-arm
        // followLatch while the pending `.directGap` restore is still waiting for full height.
        controller.bucketChanged(HCChatScrollPolicy.BottomBucket(isWithinReArm: true, isFarFromBottom: false, isStranded: false))
        #expect(!controller.followLatch.isFollowing)

        // Once rebuilt layout measures full height (1600pt -> maxOffsetY = 900),
        // surfaceDidLayout restores exact offset 900 - 260 = 640.
        surface.geometry.contentHeight = 1_600
        adapter.surfaceDidLayout()
        #expect(surface.appliedOffsets == [640])
        #expect(adapter.pendingCommand == nil)
        #expect(!adapter.hasPendingRestore)
    }

    @MainActor
    @Test func bottomFollowingPreservedAtNewestEdgeAndGlanceHeldOnlyWhenOffsetDuringStreaming() {
        final class FakeSurface: ChatCollectionSurface {
            var geometry: ChatCollectionGeometry
            var visibleMessageFrames: [(id: String, frame: CGRect)] = []
            var suppressesLayoutCorrections = false

            init(geometry: ChatCollectionGeometry) { self.geometry = geometry }
            func frame(ofMessage id: String) -> CGRect? { nil }
            func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) { geometry.contentOffsetY = offsetY }
            func layoutNow() {}
            func reloadAll() {}
        }

        var streaming = true
        let surface = FakeSurface(geometry: ChatCollectionGeometry(
            contentOffsetY: 900,
            contentHeight: 1_600,
            boundsHeight: 700,
            insetTop: 0,
            insetBottom: 0
        ))
        let adapter = CollectionChatViewportAdapter()
        adapter.surface = surface
        let controller = ChatScrollController(clock: ManualTestClock())
        controller.attach(adapter)
        controller.environment = ChatScrollEnvironment(
            messages: { [] },
            activeSessionKey: { "ws:1" },
            hasTrailingNonMessageContent: { false },
            isStreaming: { streaming },
            initialPlacement: { _ in .bottom },
            rememberAnchor: { _, _ in },
            messagesForSession: { _ in [] },
            reduceMotion: { true }
        )

        // At newest edge (distance == 0): must NOT hold glance, so bottom following stays true!
        #expect(controller.followLatch.isFollowing)
        #expect(!controller.isHoldingStreamingGlance)

        // User glances up 45pt during streaming -> holds glance.
        surface.geometry.contentOffsetY = 855
        controller.isUserPositionedGlance = true
        #expect(controller.isHoldingStreamingGlance)

        // Once streaming stops, glance hold drops.
        streaming = false
        #expect(!controller.isHoldingStreamingGlance)

        // Tapping follow-bottom clears user glance state.
        streaming = true
        controller.markFollowingBottom()
        #expect(!controller.isUserPositionedGlance)
        #expect(!controller.isHoldingStreamingGlance)

        // Fresh user drag notifies drag-retry hook + bumps observable counter for visible older-paging sentinel.
        var dragRetryCount = 0
        controller.onOlderPagingDragRetry = { dragRetryCount += 1 }
        controller.scrollPhaseChanged(from: .idle, to: .interacting)
        #expect(dragRetryCount == 1)
        #expect(controller.olderPagingDragRetryCount == 1)
    }

    @MainActor
    @Test func streamingGlanceSuppressesControllerRepinAcrossGestureGrowthAndBucketTransition() {
        final class FakeSurface: ChatCollectionSurface {
            var geometry: ChatCollectionGeometry
            var visibleMessageFrames: [(id: String, frame: CGRect)] = [
                ("m1", CGRect(x: 0, y: 800, width: 390, height: 80)),
            ]
            var appliedOffsets: [CGFloat] = []
            var suppressesLayoutCorrections = false

            init(geometry: ChatCollectionGeometry) { self.geometry = geometry }
            func frame(ofMessage id: String) -> CGRect? { nil }
            func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) {
                appliedOffsets.append(offsetY)
                geometry.contentOffsetY = offsetY
            }
            func layoutNow() {}
            func reloadAll() {}
        }

        // contentHeight 1600, boundsHeight 700 -> maxOffsetY = 900.
        let surface = FakeSurface(geometry: ChatCollectionGeometry(
            contentOffsetY: 900,
            contentHeight: 1_600,
            boundsHeight: 700,
            insetTop: 0,
            insetBottom: 0
        ))
        let adapter = CollectionChatViewportAdapter()
        adapter.surface = surface
        let controller = ChatScrollController(clock: ManualTestClock())
        controller.attach(adapter)
        controller.environment = ChatScrollEnvironment(
            messages: {
                [ChatMessage(id: "m1", chatJid: "ws:1", sender: "a", senderName: "A", content: "hi", timestamp: "2026-12-31T00:00:00Z", isFromMe: true)]
            },
            activeSessionKey: { "ws:1" },
            hasTrailingNonMessageContent: { true },
            isStreaming: { true },
            initialPlacement: { _ in .bottom },
            rememberAnchor: { _, _ in },
            messagesForSession: { _ in [] },
            reduceMotion: { true }
        )
        controller.mount(sessionKey: "ws:1")
        surface.appliedOffsets.removeAll()

        // 1. Reader drags 10pt above bottom and releases (still within 14pt re-arm threshold -> following stays true).
        controller.scrollPhaseChanged(from: .idle, to: .interacting)
        surface.geometry.contentOffsetY = 890
        controller.bucketChanged(HCChatScrollPolicy.BottomBucket(isWithinReArm: true, isFarFromBottom: false, isStranded: false))
        controller.scrollPhaseChanged(from: .interacting, to: .idle)
        #expect(controller.followLatch.isFollowing)
        #expect(controller.isUserPositionedGlance)
        #expect(controller.isHoldingStreamingGlance)

        // 2. Streamed content grows incrementally to 90pt (past 80pt isFarFromBottom bucket, still < 100pt).
        //    Controller must NOT trigger repinToBottom() or yank back to the newest edge.
        surface.geometry.contentHeight = 1_680
        controller.bucketChanged(HCChatScrollPolicy.BottomBucket(isWithinReArm: false, isFarFromBottom: true, isStranded: false))
        #expect(!controller.isRepinning)
        #expect(controller.followLatch.isFollowing)
        #expect(controller.suppressesBottomPinForGlance)
        #expect(surface.appliedOffsets.isEmpty)

        // 3. Streamed content grows from 90pt to 110pt WITHOUT a bucket transition (already isFarFromBottom).
        //    Layout-frame suppression stays active until threshold crossing / stream delta disengages followLatch.
        surface.geometry.contentHeight = 1_700
        #expect(controller.suppressesBottomPinForGlance)
        controller.disengageStreamingGlanceIfBeyondThreshold()
        #expect(!controller.isRepinning)
        #expect(!controller.followLatch.isFollowing)
        #expect(!controller.isUserPositionedGlance)
        #expect(surface.appliedOffsets.isEmpty)
    }

    @MainActor
    @Test func userDragCancelsPendingDirectGapRebuildRestore() {
        final class FakeSurface: ChatCollectionSurface {
            var geometry: ChatCollectionGeometry
            var visibleMessageFrames: [(id: String, frame: CGRect)] = [
                ("m1", CGRect(x: 0, y: 100, width: 390, height: 80)),
            ]
            var appliedOffsets: [CGFloat] = []
            var suppressesLayoutCorrections = false

            init(geometry: ChatCollectionGeometry) { self.geometry = geometry }
            func frame(ofMessage id: String) -> CGRect? { nil }
            func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) {
                appliedOffsets.append(offsetY)
                geometry.contentOffsetY = offsetY
            }
            func layoutNow() {}
            func reloadAll() {
                geometry.contentHeight = geometry.boundsHeight
                geometry.contentOffsetY = 0
            }
        }

        let surface = FakeSurface(geometry: ChatCollectionGeometry(
            contentOffsetY: 640,
            contentHeight: 1_600,
            boundsHeight: 700,
            insetTop: 0,
            insetBottom: 0
        ))
        let adapter = CollectionChatViewportAdapter()
        adapter.surface = surface
        let controller = ChatScrollController(clock: ManualTestClock())
        controller.attach(adapter)
        controller.environment = ChatScrollEnvironment(
            messages: {
                [ChatMessage(id: "m1", chatJid: "ws:1", sender: "u", senderName: "U", content: "hi", timestamp: "2026-12-31T00:00:00Z", isFromMe: false)]
            },
            activeSessionKey: { "ws:1" },
            hasTrailingNonMessageContent: { false },
            isStreaming: { false },
            initialPlacement: { _ in .bottom },
            rememberAnchor: { _, _ in },
            messagesForSession: { _ in [] },
            reduceMotion: { true }
        )

        // Rebuild queues pending `.directGap` because rebuilt height is initially too short.
        controller.rebuild(reanchor: true)
        #expect(adapter.pendingCommand != nil)

        // User starts dragging before height settles -> pending restore must be cancelled.
        controller.scrollPhaseChanged(from: .idle, to: .interacting)
        #expect(adapter.pendingCommand == nil)

        // Later layout pass must NOT overwrite the user's manual scroll position.
        surface.geometry.contentHeight = 1_600
        adapter.surfaceDidLayout()
        #expect(surface.appliedOffsets.isEmpty)
    }

    @MainActor
    @Test func foregroundRebuildWithUnmeasuredOrCollapsedHeightRestoresRememberedAnchorInsteadOfSnappingToNewest() {
        final class FakeSurface: ChatCollectionSurface {
            var geometry: ChatCollectionGeometry
            var visibleMessageFrames: [(id: String, frame: CGRect)] = []
            var appliedOffsets: [CGFloat] = []
            var requestedFrameIDs: [String] = []
            var reloadCount = 0
            var suppressesLayoutCorrections = false

            init(geometry: ChatCollectionGeometry) { self.geometry = geometry }
            func frame(ofMessage id: String) -> CGRect? {
                requestedFrameIDs.append(id)
                return id == "m-old" ? CGRect(x: 0, y: 200, width: 390, height: 80) : nil
            }
            func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) {
                appliedOffsets.append(offsetY)
                geometry.contentOffsetY = offsetY
            }
            func layoutNow() {}
            func reloadAll() { reloadCount += 1 }
        }

        // Case 1: Collapsed height (`contentHeight == boundsHeight`, `distanceFromBottom == 0`, no visible rows)
        // must NOT be mistaken for resting at the bottom edge; must restore remembered anchor `m-old`.
        let collapsedSurface = FakeSurface(geometry: ChatCollectionGeometry(
            contentOffsetY: 0,
            contentHeight: 700,
            boundsHeight: 700,
            insetTop: 0,
            insetBottom: 0
        ))
        let adapter1 = CollectionChatViewportAdapter()
        adapter1.surface = collapsedSurface
        let controller1 = ChatScrollController(clock: ManualTestClock())
        controller1.attach(adapter1)
        controller1.environment = ChatScrollEnvironment(
            messages: {
                [ChatMessage(id: "m-old", chatJid: "ws:1", sender: "u", senderName: "U", content: "old", timestamp: "2026-12-31T00:00:00Z", isFromMe: false)]
            },
            activeSessionKey: { "ws:1" },
            hasTrailingNonMessageContent: { false },
            isStreaming: { false },
            initialPlacement: { _ in .anchor(messageId: "m-old") },
            rememberAnchor: { _, _ in },
            messagesForSession: { _ in [] },
            reduceMotion: { true }
        )

        controller1.rebuild(reanchor: true)
        #expect(collapsedSurface.reloadCount == 1)
        #expect(!controller1.followLatch.isFollowing)
        #expect(controller1.isRestoringAnchor)
        #expect(collapsedSurface.requestedFrameIDs.contains("m-old"))

        // Case 2: Unmeasured content (`contentHeight == 0`, `distanceFromBottom == 0`, no visible rows)
        // also restores remembered anchor `m-old` instead of snapping to bottom.
        let unmeasuredSurface = FakeSurface(geometry: ChatCollectionGeometry(
            contentOffsetY: 0,
            contentHeight: 0,
            boundsHeight: 700,
            insetTop: 0,
            insetBottom: 0
        ))
        let adapter2 = CollectionChatViewportAdapter()
        adapter2.surface = unmeasuredSurface
        let controller2 = ChatScrollController(clock: ManualTestClock())
        controller2.attach(adapter2)
        controller2.environment = controller1.environment

        controller2.rebuild(reanchor: true)
        #expect(unmeasuredSurface.reloadCount == 1)
        #expect(!controller2.followLatch.isFollowing)
        #expect(controller2.isRestoringAnchor)
        #expect(unmeasuredSurface.requestedFrameIDs.contains("m-old"))

        // Case 3: Off-window / unmeasured bounds (`boundsHeight == 0`) queues `.row("m-old", .top)`
        // rather than `.bottom`.
        let unmeasuredBoundsSurface = FakeSurface(geometry: ChatCollectionGeometry(
            contentOffsetY: 0,
            contentHeight: 0,
            boundsHeight: 0,
            insetTop: 0,
            insetBottom: 0
        ))
        let adapter3 = CollectionChatViewportAdapter()
        adapter3.surface = unmeasuredBoundsSurface
        let controller3 = ChatScrollController(clock: ManualTestClock())
        controller3.attach(adapter3)
        controller3.environment = controller1.environment

        controller3.rebuild(reanchor: true)
        #expect(unmeasuredBoundsSurface.reloadCount == 1)
        #expect(!controller3.followLatch.isFollowing)
        #expect(controller3.isRestoringAnchor)
        #expect(adapter3.pendingCommand == .row("m-old", .top, animated: false))
    }
}
