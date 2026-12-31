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
    @Test func collectionViewportWaitsForRebuiltHeightBeforeRestoringSavedGap() {
        final class FakeSurface: ChatCollectionSurface {
            var geometry: ChatCollectionGeometry
            var visibleMessageFrames: [(id: String, frame: CGRect)] = []
            var appliedOffsets: [CGFloat] = []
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
            func reloadAll() {}
        }

        // Before rebuild lays out full history, contentHeight == boundsHeight (reachable == 0 < savedGap 260).
        let surface = FakeSurface(geometry: ChatCollectionGeometry(
            contentOffsetY: 0,
            contentHeight: 700,
            boundsHeight: 700,
            insetTop: 0,
            insetBottom: 0
        ))
        let adapter = CollectionChatViewportAdapter()
        adapter.surface = surface

        adapter.restoreSavedGap(260, fallbackAnchorID: nil)
        // Must NOT clamp to bottom (0) while height is not ready!
        #expect(surface.appliedOffsets.isEmpty)
        #expect(adapter.pendingCommand != nil)

        // Once rebuilt Lazy/Collection layout measures full height (1600pt -> maxOffsetY = 900),
        // surfaceDidLayout restores exact offset 900 - 260 = 640.
        surface.geometry.contentHeight = 1_600
        adapter.surfaceDidLayout()
        #expect(surface.appliedOffsets == [640])
        #expect(adapter.pendingCommand == nil)
    }
}
