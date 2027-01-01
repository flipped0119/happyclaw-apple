import CoreGraphics
import Foundation
@testable import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import Testing
#if canImport(UIKit)
import UIKit
#endif

@Suite("Scroll & gesture hardening regressions")
struct ScrollGestureHardeningTests {

    // MARK: - ChatCollectionReaderHold hot-path gating (cross-platform)

    @Test("Steady 120Hz scroll frames skip reader-hold post-layout scan and read cell frames directly")
    func readerHoldSkipsSteadyScrollFrames() {
        let base = ChatCollectionGeometry(
            contentOffsetY: 600,
            contentHeight: 4_000,
            boundsHeight: 800,
            insetTop: 100,
            insetBottom: 20
        )
        // Same layout metrics across super.layoutSubviews(): no post-layout inspection needed.
        #expect(!ChatCollectionReaderHold.shouldInspectAfterLayout(
            before: base,
            after: base,
            widthChanged: false,
            selfSizingChanged: false
        ))
        // Sub-pixel noise stays ignored.
        var jitter = base
        jitter.contentHeight += 0.3
        jitter.contentOffsetY -= 0.2
        #expect(!ChatCollectionReaderHold.shouldInspectAfterLayout(
            before: base,
            after: jitter,
            widthChanged: false,
            selfSizingChanged: false
        ))
        // Steady scroll frame after a settled pass (only contentOffsetY changed): cell frames already match layout.
        var scrolled = base
        scrolled.contentOffsetY = 480
        #expect(ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: base,
            current: scrolled,
            widthChanged: false,
            selfSizingChanged: false,
            previousPassSettled: true
        ))
        // Pass immediately following in-pass self-sizing or snapshot apply (previousPassSettled == false):
        // must NOT read potentially stale cell.frame directly even when contentHeight matches (#314).
        #expect(!ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: base,
            current: scrolled,
            widthChanged: false,
            selfSizingChanged: false,
            previousPassSettled: false
        ))
    }

    @Test("Self-sizing, contentHeight, inset, width, or internal offset changes always trigger reader-hold check")
    func readerHoldTriggersOnAnyLayoutShift() {
        let base = ChatCollectionGeometry(
            contentOffsetY: 600,
            contentHeight: 4_000,
            boundsHeight: 800,
            insetTop: 100,
            insetBottom: 20
        )
        // Net zero contentHeight delta when one row above grows and one below shrinks: selfSizingChanged catches it.
        #expect(ChatCollectionReaderHold.shouldInspectAfterLayout(
            before: base,
            after: base,
            widthChanged: false,
            selfSizingChanged: true
        ))
        #expect(!ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: base,
            current: base,
            widthChanged: false,
            selfSizingChanged: true,
            previousPassSettled: true
        ))
        // Content height change (e.g. estimate replaced during scroll-up).
        var shrunk = base
        shrunk.contentHeight -= 240
        #expect(ChatCollectionReaderHold.shouldInspectAfterLayout(
            before: base,
            after: shrunk,
            widthChanged: false,
            selfSizingChanged: false
        ))
        #expect(!ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: base,
            current: shrunk,
            widthChanged: false,
            selfSizingChanged: false,
            previousPassSettled: true
        ))
        // Width change (rotation / split-screen): must inspect after layout, and uses cell frames before layout (#314).
        #expect(ChatCollectionReaderHold.shouldInspectAfterLayout(
            before: base,
            after: base,
            widthChanged: true,
            selfSizingChanged: false
        ))
        #expect(ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: base,
            current: base,
            widthChanged: true,
            selfSizingChanged: false,
            previousPassSettled: false
        ))
        // Inset change (keyboard / nav bar) or UIKit-internal contentOffset shift inside super.layoutSubviews().
        var insetChanged = base
        insetChanged.insetBottom = 320
        #expect(ChatCollectionReaderHold.shouldInspectAfterLayout(
            before: base,
            after: insetChanged,
            widthChanged: false,
            selfSizingChanged: false
        ))
        var offsetShifted = base
        offsetShifted.contentOffsetY -= 120
        #expect(ChatCollectionReaderHold.shouldInspectAfterLayout(
            before: base,
            after: offsetShifted,
            widthChanged: false,
            selfSizingChanged: false
        ))
        // First layout (no previous baseline): cannot assume cell frames match layout.
        #expect(!ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: nil,
            current: base,
            widthChanged: false,
            selfSizingChanged: false,
            previousPassSettled: true
        ))
    }

    // MARK: - UIKit gesture hierarchy, swipe-to-quote, link press & native tap recognizers

    #if canImport(UIKit)
    private final class StubScrollView: UIScrollView {
        var stubDragging = false
        var stubDecelerating = false
        override var isDragging: Bool { stubDragging }
        override var isDecelerating: Bool { stubDecelerating }
    }

    @MainActor
    @Test("HCSwipeToQuotePan declines touches while enclosing UIScrollView is dragging or decelerating")
    func swipeToQuoteDeclinesDuringAncestorScrollOrDeceleration() {
        let outerList = StubScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let cellHost = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 120))
        let proseView = UIView(frame: CGRect(x: 16, y: 8, width: 358, height: 104))
        outerList.addSubview(cellHost)
        cellHost.addSubview(proseView)

        let coordinator = HCSwipeToQuotePan.Coordinator()
        coordinator.enabled = true
        let recognizer = HCSwipeToQuotePan.Recognizer()
        recognizer.delegate = coordinator
        cellHost.addGestureRecognizer(recognizer)
        recognizer.movementOverrideForTesting = CGSize(width: -24, height: 2)

        // Idle list: receives touch and engages on horizontal leftward drag.
        #expect(coordinator.shouldReceiveTouch(in: proseView, recognizerView: cellHost) == true)
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == true)

        // Coasting from a vertical fling: both shouldReceive and shouldBegin reject takeover.
        outerList.stubDecelerating = true
        #expect(coordinator.shouldReceiveTouch(in: proseView, recognizerView: cellHost) == false)
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)

        // Actively dragging vertically: both shouldReceive and shouldBegin reject takeover.
        outerList.stubDecelerating = false
        outerList.stubDragging = true
        #expect(coordinator.shouldReceiveTouch(in: proseView, recognizerView: cellHost) == false)
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)

        // Subview detached mid-touch (superview == nil) still falls back to pan.view and sees outerList scrolling.
        let detachedChild = UIView(frame: CGRect(x: 0, y: 0, width: 40, height: 20))
        recognizer.trackedTouchViewOverrideForTesting = detachedChild
        #expect(coordinator.shouldReceiveTouch(in: detachedChild, recognizerView: cellHost) == false)
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)
        recognizer.trackedTouchViewOverrideForTesting = nil

        // Disabled row never receives or begins.
        outerList.stubDragging = false
        coordinator.enabled = false
        #expect(coordinator.shouldReceiveTouch(in: proseView, recognizerView: cellHost) == false)
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)
    }

    @MainActor
    @Test("HCSwipeToQuotePan declines touches inside nested horizontally scrollable UIScrollViews while keeping short scrollers quotable")
    func swipeToQuoteSyncsWithNestedHorizontalScrollers() {
        let outerList = StubScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        outerList.contentSize = CGSize(width: 900, height: 2_000) // even if outer were wide, stoppingAt host prevents false match
        let cellHost = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        let proseAbove = UIView(frame: CGRect(x: 16, y: 8, width: 358, height: 40))

        let wideTableScroller = UIScrollView(frame: CGRect(x: 16, y: 56, width: 358, height: 100))
        wideTableScroller.contentSize = CGSize(width: 720, height: 100)
        let tableContent = UIView(frame: CGRect(x: 0, y: 0, width: 720, height: 100))
        wideTableScroller.addSubview(tableContent)

        let shortCodeScroller = UIScrollView(frame: CGRect(x: 16, y: 164, width: 358, height: 48))
        shortCodeScroller.contentSize = CGSize(width: 240, height: 48)
        let shortCodeContent = UIView(frame: CGRect(x: 0, y: 0, width: 240, height: 48))
        shortCodeScroller.addSubview(shortCodeContent)

        outerList.addSubview(cellHost)
        cellHost.addSubview(proseAbove)
        cellHost.addSubview(wideTableScroller)
        cellHost.addSubview(shortCodeScroller)

        let coordinator = HCSwipeToQuotePan.Coordinator()
        coordinator.enabled = true

        // Touch inside wide table scroller (both content child and scroll view itself) is rejected synchronously.
        #expect(coordinator.shouldReceiveTouch(in: tableContent, recognizerView: cellHost) == false)
        #expect(coordinator.shouldReceiveTouch(in: wideTableScroller, recognizerView: cellHost) == false)

        // Touch on prose above the table still quotes (outer list is above cellHost, ignored by nested scan).
        #expect(coordinator.shouldReceiveTouch(in: proseAbove, recognizerView: cellHost) == true)

        // Touch on short code block whose content fits still quotes.
        #expect(coordinator.shouldReceiveTouch(in: shortCodeContent, recognizerView: cellHost) == true)

        // Disabled horizontal scroller or zero-width unmeasured scroller never blocks quoting.
        wideTableScroller.isScrollEnabled = false
        #expect(coordinator.shouldReceiveTouch(in: tableContent, recognizerView: cellHost) == true)
        wideTableScroller.isScrollEnabled = true

        // Adjusted content insets widen the scrollable horizontal span when they push content beyond viewport.
        let insetScroller = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 48))
        insetScroller.contentSize = CGSize(width: 310, height: 48)
        insetScroller.contentInset = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        #expect(HCScrollGestureHierarchy.isHorizontallyScrollable(insetScroller) == true)

        let unmeasured = UIScrollView(frame: .zero)
        unmeasured.contentSize = CGSize(width: 400, height: 40)
        #expect(HCScrollGestureHierarchy.isHorizontallyScrollable(unmeasured) == false)

        // gestureRecognizerShouldBegin also re-checks trackedTouchView against nested horizontal scrollers
        // and active nested scrollers even when pan.view is the enclosing cell host.
        let recognizer = HCSwipeToQuotePan.Recognizer()
        recognizer.delegate = coordinator
        cellHost.addGestureRecognizer(recognizer)
        recognizer.movementOverrideForTesting = CGSize(width: -24, height: 1)

        recognizer.trackedTouchViewOverrideForTesting = tableContent
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)

        let activeInnerScroller = StubScrollView(frame: CGRect(x: 16, y: 164, width: 358, height: 48))
        activeInnerScroller.contentSize = CGSize(width: 240, height: 48)
        activeInnerScroller.stubDecelerating = true
        let activeInnerContent = UIView(frame: activeInnerScroller.bounds)
        activeInnerScroller.addSubview(activeInnerContent)
        cellHost.addSubview(activeInnerScroller)
        recognizer.trackedTouchViewOverrideForTesting = activeInnerContent
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)

        recognizer.trackedTouchViewOverrideForTesting = proseAbove
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == true)
    }

    @MainActor
    @Test("HCSwipeToQuotePan rejects one-handed diagonal vertical flings, resets cleanly, and suppresses synchronous reset during view update")
    func swipeToQuoteRecognizerAnglesAndReset() {
        let cellHost = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 120))
        let coordinator = HCSwipeToQuotePan.Coordinator()
        coordinator.enabled = true
        let recognizer = HCSwipeToQuotePan.Recognizer()
        recognizer.delegate = coordinator
        cellHost.addGestureRecognizer(recognizer)

        var resetCount = 0
        recognizer.onReset = { resetCount += 1 }

        // Diagonal thumb flings rejected
        for movement in [
            CGSize(width: -10, height: 12),
            CGSize(width: -8, height: 6),
            CGSize(width: -14, height: 8),
            CGSize(width: -7, height: 0),
        ] {
            recognizer.movementOverrideForTesting = movement
            #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == false)
        }

        // Deliberate leftward swipe accepted
        recognizer.movementOverrideForTesting = CGSize(width: -20, height: 2)
        #expect(coordinator.gestureRecognizerShouldBegin(recognizer) == true)

        // Reset clears internal touch state and notifies settle callback
        recognizer.reset()
        #expect(recognizer.touchDownGlobal == nil)
        #expect(resetCount == 1)

        // Toggling enabled during SwiftUI updateUIGestureRecognizer must not synchronously invoke onReset
        // even when UIKit invokes reset() upon cancelling an active recognizer.
        final class ResetOnDisableRecognizer: HCSwipeToQuotePan.Recognizer {
            var didInvokeResetOnDisable = false
            override var isEnabled: Bool {
                didSet {
                    if !isEnabled {
                        didInvokeResetOnDisable = true
                        reset()
                    }
                }
            }
        }
        let activeRecognizer = ResetOnDisableRecognizer()
        var activeResetCount = 0
        activeRecognizer.onReset = { activeResetCount += 1 }
        activeRecognizer.setEnabledDuringViewUpdate(false)
        #expect(activeRecognizer.didInvokeResetOnDisable == true)
        #expect(activeRecognizer.isEnabled == false)
        #expect(activeRecognizer.suppressesResetCallback == false)
        #expect(activeResetCount == 0)
        activeRecognizer.setEnabledDuringViewUpdate(true)
        #expect(activeRecognizer.isEnabled == true)
        // A regular reset outside updateUIGestureRecognizer still invokes onReset.
        activeRecognizer.reset()
        #expect(activeResetCount == 1)
    }

    @MainActor
    @Test("HCLinkPressAnchor cleans up superview recognizer on detach/reparent/window removal and yields during scroll")
    func linkPressAnchorLifecycleAndScrollGating() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let outerList = StubScrollView(frame: window.bounds)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 358, height: 60))
        let hostB = UIView(frame: CGRect(x: 0, y: 80, width: 358, height: 60))
        let anchor = HCLinkPressAnchor.AnchorView(frame: host.bounds)
        let sampleURL = try #require(URL(string: "https://example.com/docs"))
        let linkRect = CGRect(x: 10, y: 10, width: 80, height: 24)
        anchor.linkHitOverrideForTesting = { point in
            linkRect.contains(point) ? HCTextLinks.Link(range: NSRange(location: 0, length: 4), url: sampleURL, words: "docs") : nil
        }

        // Off-window: no recognizer installed on superview yet.
        host.addSubview(anchor)
        #expect(anchor.recognizer == nil)
        #expect((host.gestureRecognizers ?? []).isEmpty)

        // Entering window installs one non-delaying long-press recognizer on host.
        outerList.addSubview(host)
        outerList.addSubview(hostB)
        window.addSubview(outerList)
        let press = try #require(anchor.recognizer)
        #expect(press.view === host)
        #expect(press.delaysTouchesEnded == false)
        #expect(host.gestureRecognizers?.filter { $0 === press }.count == 1)

        // Only link hits while list is idle are accepted.
        #expect(anchor.shouldReceiveTouch(at: CGPoint(x: 20, y: 20)) == true)
        #expect(anchor.shouldReceiveTouch(at: CGPoint(x: 200, y: 20)) == false)

        // Decelerating or dragging outer list blocks long-press even directly over a link.
        outerList.stubDecelerating = true
        #expect(anchor.shouldReceiveTouch(at: CGPoint(x: 20, y: 20)) == false)
        outerList.stubDecelerating = false
        outerList.stubDragging = true
        #expect(anchor.shouldReceiveTouch(at: CGPoint(x: 20, y: 20)) == false)
        outerList.stubDragging = false

        // Direct reparenting from host to hostB without an intermediate removeFromSuperview replaces
        // the recognizer on host cleanly and clears its delegate.
        hostB.addSubview(anchor)
        let pressOnB = try #require(anchor.recognizer)
        #expect(pressOnB !== press)
        #expect(pressOnB.view === hostB)
        #expect(press.delegate == nil)
        #expect((host.gestureRecognizers ?? []).isEmpty)

        // Removing anchor from its superview while hostB stays in window cleans up hostB immediately.
        anchor.removeFromSuperview()
        #expect(anchor.recognizer == nil)
        #expect(pressOnB.delegate == nil)
        #expect((hostB.gestureRecognizers ?? []).isEmpty)

        // Re-adding to hostB and leaving the window (e.g. cell offscreen) removes the recognizer cleanly.
        hostB.addSubview(anchor)
        let pressBeforeOffscreen = try #require(anchor.recognizer)
        hostB.removeFromSuperview()
        #expect(anchor.recognizer == nil)
        #expect(pressBeforeOffscreen.delegate == nil)
        #expect(!(hostB.gestureRecognizers ?? []).contains { $0 === pressBeforeOffscreen })

        // Re-attaching to window reinstalls cleanly, and dismantle removes without leaking.
        outerList.addSubview(hostB)
        let reinstalled = try #require(anchor.recognizer)
        #expect(reinstalled.view === hostB)
        HCLinkPressAnchor.dismantleUIView(anchor, coordinator: ())
        #expect(anchor.recognizer == nil)
        #expect(reinstalled.delegate == nil)
        #expect((hostB.gestureRecognizers ?? []).isEmpty)

        outerList.removeFromSuperview()
    }

    @MainActor
    @Test("HCNativeProseUIView and HCNativeTableUIView tap recognizers never cancel/delay touches and decline during scroll")
    func nativeProseAndTableTapRecognizersStayNonBlocking() {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: .large)
        let outerList = StubScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))

        let prose = HCNativeProseUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 60))
        prose.text = HCNativeProseText.build([.paragraph(id: 0, text: "[文档](https://example.com) 后面是普通正文")], style: style)
        outerList.addSubview(prose)

        #expect(HCNativeLinks.containsLink(in: prose.text) == true)
        #expect(prose.tap.cancelsTouchesInView == false)
        #expect(prose.tap.delaysTouchesEnded == false)
        #expect(prose.shouldReceiveTap(at: CGPoint(x: 10, y: 10)) == true)
        #expect(prose.shouldReceiveTap(at: CGPoint(x: 240, y: 10)) == false)

        outerList.stubDecelerating = true
        #expect(prose.shouldReceiveTap(at: CGPoint(x: 10, y: 10)) == false)
        outerList.stubDecelerating = false

        // Plain prose with no links rejects immediately.
        prose.text = HCNativeProseText.build([.paragraph(id: 0, text: "纯文本无链接")], style: style)
        #expect(HCNativeLinks.containsLink(in: prose.text) == false)
        #expect(prose.shouldReceiveTap(at: CGPoint(x: 10, y: 10)) == false)

        // Native table inside horizontal scroller inside outer list.
        let innerScroller = StubScrollView(frame: CGRect(x: 0, y: 80, width: 320, height: 120))
        let table = HCNativeTableUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        let tableLayout = HCNativeTableLayout(
            headers: ["名称", "链接"],
            rows: [["示例", "[官网](https://example.com/tab)"]],
            palette: palette,
            style: style
        )
        #expect(tableLayout.hasLinks == true)
        #expect(tableLayout.cellHasLinks == [[false, false], [false, true]])
        table.layout = tableLayout
        innerScroller.addSubview(table)
        outerList.addSubview(innerScroller)

        #expect(table.tap.cancelsTouchesInView == false)
        #expect(table.tap.delaysTouchesEnded == false)
        let rowY = (table.layout?.rowHeights.first ?? 30) + 12
        let col2X = (table.layout?.columnWidths.first ?? 88) + 16
        #expect(table.shouldReceiveTap(at: CGPoint(x: col2X, y: rowY)) == true)
        #expect(table.shouldReceiveTap(at: CGPoint(x: 16, y: rowY)) == false)

        // Either inner horizontal scroller OR outer vertical list scrolling suppresses table link tap.
        innerScroller.stubDragging = true
        #expect(table.shouldReceiveTap(at: CGPoint(x: col2X, y: rowY)) == false)
        innerScroller.stubDragging = false
        outerList.stubDecelerating = true
        #expect(table.shouldReceiveTap(at: CGPoint(x: col2X, y: rowY)) == false)

        // Linkless table reports hasLinks == false and never claims taps.
        let plainLayout = HCNativeTableLayout(headers: ["名称"], rows: [["无链接"]], palette: palette, style: style)
        #expect(plainLayout.hasLinks == false)
        table.layout = plainLayout
        outerList.stubDecelerating = false
        #expect(table.shouldReceiveTap(at: CGPoint(x: 16, y: rowY)) == false)
    }

    @MainActor
    @Test("ChatConversationTapResigner declines touches during outer or nested scroller deceleration/dragging and recovers on idle")
    func tapResignerDeclinesDuringScrollAndDragging() {
        let scrollView = StubScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let nestedTableScroller = StubScrollView(frame: CGRect(x: 0, y: 100, width: 390, height: 120))
        let content = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        let tableContent = UIView(frame: CGRect(x: 0, y: 0, width: 700, height: 120))
        scrollView.addSubview(content)
        nestedTableScroller.addSubview(tableContent)
        scrollView.addSubview(nestedTableScroller)

        var resigned = 0
        let coordinator = ChatConversationTapResigner.Coordinator(resignIfNeeded: { true })
        coordinator.resignFirstResponder = { resigned += 1 }
        coordinator.install(on: scrollView)

        scrollView.stubDecelerating = true
        #expect(coordinator.shouldReceiveTouch(in: content) == false)
        coordinator.tapped()
        #expect(resigned == 0)

        scrollView.stubDecelerating = false
        scrollView.stubDragging = true
        #expect(coordinator.shouldReceiveTouch(in: content) == false)
        coordinator.tapped()
        #expect(resigned == 0)

        // Outer list idle, but nested horizontal table scroller is decelerating: fling-stop tap must not dismiss keyboard.
        scrollView.stubDragging = false
        nestedTableScroller.stubDecelerating = true
        #expect(coordinator.shouldReceiveTouch(in: tableContent) == false)
        coordinator.tapped()
        #expect(resigned == 0)

        nestedTableScroller.stubDecelerating = false
        #expect(coordinator.shouldReceiveTouch(in: tableContent) == true)
        coordinator.tapped()
        #expect(resigned == 1)
    }

    @MainActor
    @Test("ChatCollectionCell self-sizing advances collection view self-sizing generation only when size changes")
    func collectionCellNotifiesCollectionViewOnSelfSize() {
        let layout = ChatCollectionList.makeLayout()
        let collectionView = ChatMessageCollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), collectionViewLayout: layout)
        let cell = ChatCollectionCell(frame: CGRect(x: 0, y: 0, width: 390, height: 320))
        cell.collectionOwner = collectionView

        let initialGen = collectionView.selfSizingGeneration
        let attrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
        attrs.frame = CGRect(x: 0, y: 0, width: 390, height: 320)
        // A cell with explicit constraints fitting to a shorter height advances selfSizingGeneration.
        let fixedHeight = cell.contentView.heightAnchor.constraint(equalToConstant: 80)
        fixedHeight.priority = .required
        fixedHeight.isActive = true
        _ = cell.preferredLayoutAttributesFitting(attrs)
        #expect(collectionView.selfSizingGeneration > initialGen)

        // Calling again with the already-fitted height leaves selfSizingGeneration unchanged.
        let afterResizeGen = collectionView.selfSizingGeneration
        let settledAttrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
        settledAttrs.frame = CGRect(x: 0, y: 0, width: 390, height: 80)
        _ = cell.preferredLayoutAttributesFitting(settledAttrs)
        #expect(collectionView.selfSizingGeneration == afterResizeGen)

        // Single-column cells preserve their proposed column width even if hosted content is narrower (FLP-478).
        let narrowAttrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
        narrowAttrs.frame = CGRect(x: 0, y: 0, width: 384, height: 320)
        let fitted = cell.preferredLayoutAttributesFitting(narrowAttrs)
        #expect(abs(fitted.size.width - 384) < 0.1)
    }

    @MainActor
    @Test("ChatMessageCollectionView skips index-path lookups on settled frames and falls back to layout attributes after self-sizing or baseline reset")
    func collectionViewAnchorFastPathAndFallback() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let flow = UICollectionViewFlowLayout()
        flow.itemSize = CGSize(width: 390, height: 120)
        flow.minimumLineSpacing = 16
        let collectionView = ChatMessageCollectionView(frame: window.bounds, collectionViewLayout: flow)
        window.addSubview(collectionView)
        defer { collectionView.removeFromSuperview() }

        let ids: [ChatCollectionItemID] = (0..<12).map { .message("m\($0)") }
        let reg = UICollectionView.CellRegistration<ChatCollectionCell, ChatCollectionItemID> { cell, _, id in
            cell.itemID = id
            cell.collectionOwner = collectionView
        }
        let dataSource = UICollectionViewDiffableDataSource<Int, ChatCollectionItemID>(collectionView: collectionView) { cv, indexPath, id in
            cv.dequeueConfiguredReusableCell(using: reg, for: indexPath, item: id)
        }
        var indexPathLookups = 0
        collectionView.indexPathForItem = { id in
            indexPathLookups += 1
            return dataSource.indexPath(for: id)
        }
        collectionView.isFollowingBottom = { false }

        var snapshot = NSDiffableDataSourceSnapshot<Int, ChatCollectionItemID>()
        snapshot.appendSections([0])
        snapshot.appendItems(ids, toSection: 0)
        dataSource.apply(snapshot, animatingDifferences: false)

        // First layout measures initial geometry (not settled yet).
        collectionView.layoutIfNeeded()
        // Second layout at identical geometry & zero self-sizing proves cell frames settled with layout.
        collectionView.setNeedsLayout()
        collectionView.layoutIfNeeded()

        // Steady frame: currentAnchor() reads cell.frame directly with 0 indexPathForItem lookups.
        indexPathLookups = 0
        let steadyAnchor = try #require(collectionView.currentAnchor())
        #expect(steadyAnchor.id == .message("m0"))
        #expect(indexPathLookups == 0)

        // After a cell self-sizes, currentAnchor() MUST fall back to layoutAttributesForItem(at:).
        collectionView.noteCellSelfSized()
        indexPathLookups = 0
        let postSelfSizeAnchor = try #require(collectionView.currentAnchor())
        #expect(postSelfSizeAnchor.id == .message("m0"))
        #expect(indexPathLookups > 0)

        // Another clean pass re-enables the fast path; resetCorrectionBaseline() and markCellFramesUnsettled()
        // each re-engage layout-attribute reads immediately.
        collectionView.setNeedsLayout()
        collectionView.layoutIfNeeded()
        collectionView.setNeedsLayout()
        collectionView.layoutIfNeeded()
        indexPathLookups = 0
        _ = collectionView.currentAnchor()
        #expect(indexPathLookups == 0)

        collectionView.resetCorrectionBaseline()
        indexPathLookups = 0
        _ = collectionView.currentAnchor()
        #expect(indexPathLookups > 0)

        collectionView.setNeedsLayout()
        collectionView.layoutIfNeeded()
        indexPathLookups = 0
        _ = collectionView.currentAnchor()
        #expect(indexPathLookups == 0)

        collectionView.markCellFramesUnsettled()
        indexPathLookups = 0
        _ = collectionView.currentAnchor()
        #expect(indexPathLookups > 0)
    }
    #endif
}
