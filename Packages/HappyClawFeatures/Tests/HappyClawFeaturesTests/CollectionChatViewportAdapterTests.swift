import CoreGraphics
import HappyClawChatUI
import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

/// A collection view stand-in: rows at fixed content frames, an offset that moves when told,
/// and an optional re-measurement on each layout (rows above growing from their estimate).
@MainActor
private final class FakeCollectionSurface: ChatCollectionSurface {
    var geometry: ChatCollectionGeometry
    var frames: [String: CGRect] = [:]
    var offsets: [(CGFloat, animated: Bool)] = []
    var layoutCount = 0
    var reloadCount = 0
    var suppressionSeen: [Bool] = []
    var suppressesLayoutCorrections = false
    /// Runs on each `layoutNow()`; models rows measured as the target scrolls in.
    var onLayout: ((FakeCollectionSurface) -> Void)?

    init(boundsHeight: CGFloat = 800, contentHeight: CGFloat = 4_000, insetTop: CGFloat = 100) {
        geometry = ChatCollectionGeometry(
            contentOffsetY: -insetTop, contentHeight: contentHeight,
            boundsHeight: boundsHeight, insetTop: insetTop, insetBottom: 0
        )
    }

    var visibleMessageFrames: [(id: String, frame: CGRect)] {
        let top = geometry.contentOffsetY, bottom = top + geometry.boundsHeight
        return frames.filter { $0.value.maxY > top && $0.value.minY < bottom }
            .sorted { $0.value.minY < $1.value.minY }
            .map { ($0.key, $0.value) }
    }

    func frame(ofMessage id: String) -> CGRect? { frames[id] }

    func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) {
        suppressionSeen.append(suppressesLayoutCorrections)
        offsets.append((offsetY, animated))
        geometry.contentOffsetY = offsetY
    }

    func layoutNow() {
        layoutCount += 1
        onLayout?(self)
    }

    func reloadAll() { reloadCount += 1 }

    /// Rows of 200 pt with 16 pt gaps from y = 10, like the real layout's spacing.
    func addRows(_ count: Int) {
        for index in 0..<count {
            frames["m\(index)"] = CGRect(x: 0, y: 10 + CGFloat(index) * 216, width: 320, height: 200)
        }
        geometry.contentHeight = 10 + CGFloat(count) * 216 - 16 + 44
    }
}

@MainActor
struct CollectionChatViewportAdapterTests {
    private func makeAdapter(_ surface: FakeCollectionSurface) -> CollectionChatViewportAdapter {
        let adapter = CollectionChatViewportAdapter()
        adapter.surface = surface
        return adapter
    }

    @Test func commandBeforeFirstLayoutWaitsForIt() {
        let surface = FakeCollectionSurface(boundsHeight: 0)
        surface.addRows(30)
        let adapter = makeAdapter(surface)
        adapter.scrollToBottom(animated: false)
        #expect(surface.offsets.isEmpty)
        #expect(adapter.pendingCommand == .bottom(animated: false))

        surface.geometry.boundsHeight = 800
        adapter.surfaceDidLayout()
        #expect(adapter.pendingCommand == nil)
        #expect(surface.geometry.isAt(surface.geometry.maxOffsetY))
    }

    @Test func laterCommandReplacesPendingOneAndResetDropsIt() {
        let surface = FakeCollectionSurface(boundsHeight: 0)
        surface.addRows(30)
        let adapter = makeAdapter(surface)
        adapter.scrollToBottom(animated: false)
        adapter.scrollTo("m3", anchor: .top, animated: false)
        #expect(adapter.pendingCommand == .row("m3", .top, animated: false))
        adapter.resetMeasurements()
        surface.geometry.boundsHeight = 800
        adapter.surfaceDidLayout()
        #expect(surface.offsets.isEmpty)
    }

    @Test func bottomLandingReaimsWhileRowsMeasureIn() {
        let surface = FakeCollectionSurface()
        surface.addRows(30)
        // Each layout pass measures the rows near the bottom taller than estimated.
        surface.onLayout = { $0.geometry.contentHeight += 120 }
        let adapter = makeAdapter(surface)
        adapter.scrollToBottom(animated: false)
        #expect(surface.offsets.count == CollectionChatViewportAdapter.maxLandingPasses)
        #expect(surface.offsets.allSatisfy { !$0.animated })
        // Corrections are off while the adapter owns the offset, and back on afterwards.
        #expect(surface.suppressionSeen.allSatisfy { $0 })
        #expect(!surface.suppressesLayoutCorrections)
    }

    @Test func stableLayoutLandsInOnePass() {
        let surface = FakeCollectionSurface()
        surface.addRows(30)
        let adapter = makeAdapter(surface)
        adapter.scrollTo("m10", anchor: .top, animated: false)
        #expect(surface.offsets.count == 1)
        #expect(surface.geometry.contentOffsetY == surface.frames["m10"]!.minY - 100)
        #expect(adapter.isAnchorAligned("m10"))
        #expect(adapter.topVisibleId(in: (0..<30).map { message("m\($0)") }) == "m10")
    }

    @Test func alreadyThereIssuesNothing() {
        let surface = FakeCollectionSurface()
        surface.addRows(30)
        let adapter = makeAdapter(surface)
        adapter.scrollToBottom(animated: false)
        let count = surface.offsets.count
        adapter.scrollToBottom(animated: true)
        adapter.scrollToBottom(animated: false)
        #expect(surface.offsets.count == count)
    }

    @Test func animatedCommandIsOneAnimatedMove() {
        let surface = FakeCollectionSurface()
        surface.addRows(30)
        let adapter = makeAdapter(surface)
        adapter.scrollTo("m20", anchor: .center, animated: true)
        #expect(surface.offsets.count == 1)
        #expect(surface.offsets[0].animated)
        #expect(surface.layoutCount == 0)
    }

    @Test func unknownRowIsIgnored() {
        let surface = FakeCollectionSurface()
        surface.addRows(5)
        let adapter = makeAdapter(surface)
        adapter.scrollTo("missing", anchor: .top, animated: false)
        #expect(surface.offsets.isEmpty)
    }

    @Test func measurementsComeFromLiveGeometry() {
        let surface = FakeCollectionSurface()
        surface.addRows(30)
        let adapter = makeAdapter(surface)
        #expect(adapter.measuredContentHeight == Int(surface.geometry.contentHeight.rounded()))
        #expect(adapter.hasVisibleRows)
        #expect(adapter.isOnScreen("m0"))
        #expect(!adapter.isOnScreen("m20"))
        #expect(adapter.viewportOverlapsContent == true)
        #expect(adapter.distanceFromBottom == surface.geometry.contentHeight - 700)

        adapter.scrollToBottom(animated: false)
        #expect(adapter.distanceFromBottom == 0)
        #expect(adapter.isOnScreen("m29"))
    }

    @Test func strandedViewportIsVisibleToTheController() {
        let surface = FakeCollectionSurface()
        surface.addRows(10)
        surface.geometry.contentOffsetY = 9_000
        let adapter = makeAdapter(surface)
        #expect(adapter.viewportOverlapsContent == false)
        #expect(!adapter.hasVisibleRows)
    }

    @Test func noSurfaceOrNoLayoutMeansNoMeasurement() {
        let adapter = CollectionChatViewportAdapter()
        #expect(adapter.distanceFromBottom == nil)
        #expect(adapter.measuredContentHeight == nil)
        #expect(adapter.viewportOverlapsContent == nil)
        #expect(!adapter.hasVisibleRows)
        #expect(adapter.topVisibleId(in: [message("m0")]) == nil)
        let surface = FakeCollectionSurface(boundsHeight: 0)
        adapter.surface = surface
        #expect(adapter.distanceFromBottom == nil)
    }

    @Test func rebuildReloadsInPlace() {
        let surface = FakeCollectionSurface()
        let adapter = makeAdapter(surface)
        #expect(adapter.rebuildSurface() == false)
        #expect(surface.reloadCount == 1)
    }

    @Test func controllerRebuildLandsAgainWithoutRemount() async {
        let surface = FakeCollectionSurface()
        surface.addRows(30)
        let adapter = makeAdapter(surface)
        let controller = ChatScrollController(clock: ManualTestClock())
        controller.attach(adapter)
        controller.rebuild(reanchor: false)
        #expect(surface.reloadCount == 1)
        #expect(controller.pendingRecoveryRemount == nil)
        #expect(surface.geometry.isAt(surface.geometry.maxOffsetY))
    }

    /// Nit review: the collection adapter was not wired to `syncReduceMotion`, so jumps kept
    /// animating with Reduce Motion on.
    @Test func reduceMotionLandsWithoutAnimation() {
        let surface = FakeCollectionSurface()
        surface.addRows(30)
        let adapter = makeAdapter(surface)
        ChatFeatureView.syncReduceMotion(
            true, viewport: SwiftUIChatViewportAdapter(), scroll: ChatScrollController(clock: ManualTestClock()),
            collectionViewport: adapter
        )
        adapter.scrollToBottom(animated: true)
        adapter.scrollTo("m3", anchor: .top, animated: true)
        #expect(!surface.offsets.isEmpty)
        #expect(surface.offsets.allSatisfy { !$0.animated })

        ChatFeatureView.syncReduceMotion(
            false, viewport: SwiftUIChatViewportAdapter(), scroll: ChatScrollController(clock: ManualTestClock()),
            collectionViewport: adapter
        )
        surface.offsets.removeAll()
        adapter.scrollToBottom(animated: true)
        #expect(surface.offsets.map(\.animated) == [true])
    }

    private func message(_ id: String) -> ChatMessage {
        ChatMessage(id: id, chatJid: "c", sender: "s", senderName: "S", content: id, timestamp: "2026-12-01T00:00:00Z", isFromMe: true)
    }
}
