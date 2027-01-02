#if canImport(UIKit)
import HappyClawCore
import HappyClawKit
import HappyClawDesignSystem
import SwiftUI
import UIKit

/// The collection view behind the chat list. It reports live geometry to
/// `CollectionChatViewportAdapter` and keeps a following reader on the newest content.
///
/// - **Bottom pin.** While the controller follows the bottom, a change of content height,
///   viewport height or insets (a streaming reply growing, the keyboard) keeps the offset at the
///   bottom after the layout pass, as SwiftUI's `.defaultScrollAnchor(.bottom, for: .sizeChanges)`
///   did.
/// - **Reader's row.** Rows above the viewport that self-size from their estimate while the
///   reader scrolls up are normally compensated by UIKit (it adjusts the content offset);
///   `keepReaderRow` adds only what a layout pass left uncompensated. Snapshot changes above the
///   reader (older pages) are compensated by `ChatCollectionListCoordinator`.
@MainActor
public final class ChatMessageCollectionView: UICollectionView, ChatCollectionSurface {
    /// Whether the controller currently follows the bottom (bottom pin).
    public var isFollowingBottom: () -> Bool = { false }
    /// Runs after every layout pass, once the bottom pin was applied.
    public var didLayout: (ChatMessageCollectionView) -> Void = { _ in }
    /// Runs when the view enters a window.
    public var didEnterWindow: () -> Void = {}
    /// Resolves an item to its index path in the data source.
    public var indexPathForItem: (ChatCollectionItemID) -> IndexPath? = { _ in nil }

    public var suppressesLayoutCorrections = false
    /// Between `setContentOffset(_:animated: true)` (or a scroll-to-top) and its end: the
    /// animation owns the offset, so the bottom pin waits.
    public var isAnimatingProgrammaticScroll = false
    private var isInLayout = false
    private var lastGeometry: ChatCollectionGeometry?
    /// Width of the last layout pass.
    private var lastLayoutWidth: CGFloat?
    /// Incremented whenever a hosted cell self-sizes to a new height/width.
    private(set) var selfSizingGeneration: UInt64 = 0
    private var lastLayoutSelfSizingGeneration: UInt64 = 0
    /// True only after a layout pass completed with no self-sizing, geometry shift, width change,
    /// or follow-up layout pending, proving `visibleCells` frames match layout attributes (#314).
    private var cellFramesSettledWithLayout = false
    /// Temporarily reserves collapsed streaming-header height at the bottom so ending a live turn
    /// does not drop the trailing text in a single frame (Alma `10525936` / PM-514).
    var tailRoom = ChatStreamTailRoom()
    /// Cross-platform 1.5s resize stabilization window locking the pre-resize anchor across
    /// rotation / Duo fold / split-screen size changes and suppressing transient off-bottom reports.
    public var resizeAnchor = HCResizeAnchor()
    /// Monotonic timestamp source for `resizeAnchor`; injectable in deterministic tests.
    public var now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Notifies coordinator when a resize stabilization window opens or extends.
    public var didUpdateResizeAnchorWindow: (() -> Void)?
    /// Notifies coordinator when `resizeAnchor` is cancelled so any pending expiry task cancels.
    public var didCancelResizeAnchor: (() -> Void)?
    var targetExtraTopInset: CGFloat = 0
    var targetMinimumTopSafeAreaInset: CGFloat = 0
    var targetBottomDockOverlap: CGFloat = 0
    private var isSyncingBottomInset = false

    public func cancelResizeAnchor() {
        let hadTarget = resizeAnchor.lockedTarget != nil
        resizeAnchor.cancel()
        if hadTarget {
            didCancelResizeAnchor?()
        }
    }

    public override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        syncTopContentInset()
        syncBottomContentInset()
    }

    public override func adjustedContentInsetDidChange() {
        super.adjustedContentInsetDidChange()
        guard !isSyncingBottomInset else { return }
        syncBottomContentInset()
    }

    func syncTopContentInset() {
        let target = ChatCollectionTopInset.resolvedContentInsetTop(
            extraTopInset: targetExtraTopInset,
            minimumSafeAreaTop: targetMinimumTopSafeAreaInset,
            uiKitSafeAreaTop: safeAreaInsets.top
        )
        guard abs(contentInset.top - target) > 0.5 else { return }
        let wasAtTop = contentOffset.y <= -adjustedContentInset.top + 1
        contentInset.top = target
        if wasAtTop {
            contentOffset.y = -adjustedContentInset.top
        }
        resetCorrectionBaseline()
    }

    private var resolvedBaseBottomInset: CGFloat {
        let uiKitBottom = ChatCollectionBottomInset.effectiveUIKitBottomInset(
            safeAreaBottom: safeAreaInsets.bottom,
            adjustedContentInsetBottom: adjustedContentInset.bottom,
            contentInsetBottom: contentInset.bottom
        )
        return ChatCollectionBottomInset.resolvedContentInsetBottom(
            dockOverlap: targetBottomDockOverlap,
            uiKitSafeAreaBottom: uiKitBottom
        )
    }

    public func updateBottomDockOverlap(_ overlap: CGFloat) {
        let clamped = overlap.isFinite ? max(0, overlap) : 0
        guard abs(targetBottomDockOverlap - clamped) > 0.5 else { return }
        targetBottomDockOverlap = clamped
        syncBottomContentInset()
    }

    func syncBottomContentInset() {
        guard !isSyncingBottomInset else { return }
        let base = resolvedBaseBottomInset
        let target = base + tailRoom.reservedBottomInset
        let insetChanged = abs(contentInset.bottom - target) > ChatStreamTailRoom.epsilon
        let indicatorChanged = abs(verticalScrollIndicatorInsets.bottom - base) > 0.5
        guard insetChanged || indicatorChanged else { return }
        let shouldFollow = isFollowingBottom()
            && !isTracking
            && !isDecelerating
            && !isAnimatingProgrammaticScroll
            && !suppressesLayoutCorrections
        isSyncingBottomInset = true
        defer { isSyncingBottomInset = false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            if insetChanged {
                contentInset.bottom = target
            }
            if indicatorChanged {
                verticalScrollIndicatorInsets.bottom = base
            }
            if insetChanged && shouldFollow && geometry.isMeasured {
                contentOffset.y = geometry.maxOffsetY
            }
        }
        CATransaction.commit()
        if insetChanged {
            resetCorrectionBaseline()
        }
    }

    func noteCellSelfSized() {
        selfSizingGeneration &+= 1
        cellFramesSettledWithLayout = false
    }

    func markCellFramesUnsettled() {
        cellFramesSettledWithLayout = false
    }

    // MARK: ChatCollectionSurface

    /// Off-window the list holds no rows yet (see `ChatCollectionListCoordinator.update`), so it
    /// reports itself unmeasured and scroll commands wait for the first layout in a window.
    public var geometry: ChatCollectionGeometry {
        ChatCollectionGeometry(
            contentOffsetY: contentOffset.y,
            contentHeight: contentSize.height,
            boundsHeight: window == nil ? 0 : bounds.height,
            insetTop: adjustedContentInset.top,
            insetBottom: adjustedContentInset.bottom
        )
    }

    /// The later part rows a message shows (`HCAnswerParts`); empty for a whole message.
    public var rowPartsOfMessage: (String) -> [Int] = { _ in [] }
    /// Maps a message id to its stable `ChatRowKeys` diffable identifier (`sendKey`).
    public var resolveRowKey: (String) -> String = { $0 }
    /// Maps a `ChatRowKeys` diffable identifier back to the current `ChatMessage.id`.
    public var resolveMessageId: (String) -> String = { $0 }

    /// A split reply counts as one message whose frame is the union of its visible parts.
    public var visibleMessageFrames: [(id: String, frame: CGRect)] {
        ChatCollectionMessageFrames.union(visibleCells.compactMap { cell in
            guard let id = (cell as? ChatCollectionCell)?.itemID else { return nil }
            return (id, cell.frame)
        }).map { (resolveMessageId($0.id), $0.frame) }
    }

    public func frame(ofMessage id: String) -> CGRect? {
        let key = resolveRowKey(id)
        return ChatCollectionMessageFrames.frame(ofMessage: key, parts: rowPartsOfMessage(key)) { frame(of: $0) }
    }

    public func frame(ofMessage id: String, part: Int) -> CGRect? {
        let key = resolveRowKey(id)
        return frame(of: .row(ofMessage: key, part: part))
            ?? ChatCollectionMessageFrames.frame(ofMessage: key, parts: rowPartsOfMessage(key)) { frame(of: $0) }
    }

    public func frame(of item: ChatCollectionItemID) -> CGRect? {
        guard let indexPath = indexPathForItem(item) else { return nil }
        return layoutAttributesForItem(at: indexPath)?.frame
    }

    public func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) {
        let target = CGPoint(x: contentOffset.x, y: offsetY)
        if animated {
            isAnimatingProgrammaticScroll = true
            setContentOffset(target, animated: true)
        } else {
            isAnimatingProgrammaticScroll = false
            contentOffset = target
        }
    }

    /// A nested `layoutIfNeeded()` from inside `layoutSubviews` is skipped: the offset change
    /// already scheduled the next pass.
    public func layoutNow() {
        guard !isInLayout else { return }
        layoutIfNeeded()
    }

    public func reloadAll() {
        reloadData()
        layoutNow()
        resetCorrectionBaseline()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { didEnterWindow() }
    }

    // MARK: Bottom pin

    public override func layoutSubviews() {
        isInLayout = true
        startAtFreshBottomIfPending()
        let timestamp = now()
        _ = resizeAnchor.expireIfNeeded(at: timestamp)
        let following = isFollowingBottom() && !isTracking && !isDecelerating && !isAnimatingProgrammaticScroll
        let geometryBefore = geometry
        let widthChanged = lastLayoutWidth != bounds.width
        let selfSizingBefore = selfSizingGeneration
        let canStabilizeResize = !suppressesLayoutCorrections
            && !isTracking
            && !isDecelerating
            && !isAnimatingProgrammaticScroll
        let openedOrExtendedResizeWindow = resizeAnchor.noteSize(bounds.size, at: timestamp) {
            guard canStabilizeResize, geometryBefore.isMeasured else { return nil }
            return captureResizeAnchorTarget(
                following: following,
                geometryBefore: geometryBefore,
                widthChanged: widthChanged
            )
        }
        if openedOrExtendedResizeWindow {
            didUpdateResizeAnchorWindow?()
        }
        let activeResizeTarget = canStabilizeResize ? resizeAnchor.activeTarget(at: timestamp) : nil
        let hold = (following || activeResizeTarget != nil)
            ? nil
            : readerHold(geometryBefore: geometryBefore, widthChanged: widthChanged)
        // A streamed word or step grows the live row (self-sizing invalidation). Lay out the new
        // height and move the bottom pin in the exact same non-animated transaction & pass so cells
        // never slide down for one frame and snap back up on the next.
        let useBottomPinBranch: Bool
        if case .row = activeResizeTarget {
            useBottomPinBranch = false
        } else {
            useBottomPinBranch = following
        }
        if useBottomPinBranch {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation {
                super.layoutSubviews()
                if !suppressesLayoutCorrections, tailRoom.reservedBottomInset > 0, let prev = lastGeometry {
                    tailRoom.consumeGrowth(from: prev.contentHeight, to: contentSize.height)
                    applyTailRoomInset()
                }
                // Bounded settle loop: if pinning to the new bottom brings in or resizes a cell
                // that grows contentSize again, re-pin in the same frame instead of stranding above bottom.
                for _ in 0..<3 {
                    guard pinToBottomIfFollowing() else { break }
                    lastGeometry = geometry
                    super.layoutSubviews()
                }
            }
            CATransaction.commit()
            cellFramesSettledWithLayout = false
        } else {
            super.layoutSubviews()
            let geometryAfter = geometry
            var didKeepReaderRow = false
            var needsReaderHoldCheck = false
            if let activeResizeTarget, restoreResizeAnchor(activeResizeTarget) {
                didKeepReaderRow = true
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                UIView.performWithoutAnimation {
                    super.layoutSubviews()
                }
                CATransaction.commit()
            } else {
                needsReaderHoldCheck = ChatCollectionReaderHold.shouldInspectAfterLayout(
                    before: geometryBefore,
                    after: geometryAfter,
                    widthChanged: widthChanged,
                    selfSizingChanged: selfSizingGeneration != selfSizingBefore
                )
                if needsReaderHoldCheck, keepReaderRow(hold) {
                    didKeepReaderRow = true
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    UIView.performWithoutAnimation {
                        super.layoutSubviews()
                    }
                    CATransaction.commit()
                }
            }
            cellFramesSettledWithLayout = !needsReaderHoldCheck
                && !didKeepReaderRow
                && activeResizeTarget == nil
                && selfSizingGeneration == selfSizingBefore
                && !layer.needsLayout()
        }
        lastGeometry = geometry
        lastLayoutWidth = bounds.width
        lastLayoutSelfSizingGeneration = selfSizingGeneration
        didLayout(self)
        isInLayout = false
    }

    private func captureResizeAnchorTarget(
        following: Bool,
        geometryBefore: ChatCollectionGeometry,
        widthChanged: Bool
    ) -> HCResizeAnchor.Target? {
        if following {
            return .bottom(distance: 0)
        }
        let readCellFrames = ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: lastGeometry,
            current: geometryBefore,
            widthChanged: widthChanged,
            selfSizingChanged: selfSizingGeneration != lastLayoutSelfSizingGeneration,
            previousPassSettled: cellFramesSettledWithLayout
        )
        guard let anchor = currentAnchor(
            geometry: geometryBefore,
            readsLayout: !readCellFrames
        ) else { return nil }
        let offsetFromTop = anchor.minY - geometryBefore.visibleBand.top
        return .row(id: anchor.id.resizeAnchorKey, offsetFromTop: offsetFromTop)
    }

    @discardableResult
    private func restoreResizeAnchor(_ target: HCResizeAnchor.Target) -> Bool {
        let current = geometry
        guard current.isMeasured else { return false }
        let desiredOffsetY: CGFloat
        switch target {
        case let .bottom(distance):
            desiredOffsetY = current.clamped(current.maxOffsetY - distance)
        case let .row(key, offsetFromTop):
            guard let itemID = ChatCollectionItemID(resizeAnchorKey: key),
                  let anchorFrame = frame(of: itemID) else {
                return false
            }
            let raw = anchorFrame.minY - offsetFromTop - current.insetTop
            desiredOffsetY = current.clamped(raw)
        }
        guard abs(contentOffset.y - desiredOffsetY) > 0.5 else { return false }
        contentOffset.y = desiredOffsetY
        return true
    }

    /// Rows of a fresh snapshot a following reader opens at the bottom, until the list has a size
    /// to put its offset at the estimated bottom before laying anything out.
    public var pendingFreshBottomRowCount: Int?

    public func startAtFreshBottomIfPending() {
        guard let rows = pendingFreshBottomRowCount else { return }
        guard let start = ChatCollectionSnapshotLanding.freshBottomOffset(
            isFollowing: isFollowingBottom(), isFresh: true, rowCount: rows, geometry: geometry
        ) else {
            // Unsized: wait for the first sized layout. No longer following: nothing to do.
            if !isFollowingBottom() { pendingFreshBottomRowCount = nil }
            return
        }
        pendingFreshBottomRowCount = nil
        HCPerf.mark("list.fresh_bottom", "\(rows)")
        contentOffset.y = start
    }

    /// The row a reader scrolled away from the bottom is looking at, before a layout pass that may
    /// measure rows above it (`ChatCollectionReaderHold`). `nil` while the bottom pin, a landing or
    /// a programmatic animation owns the offset.
    private func readerHold(
        geometryBefore: ChatCollectionGeometry,
        widthChanged: Bool
    ) -> (anchor: ChatCollectionAnchor, offsetY: CGFloat)? {
        guard !suppressesLayoutCorrections, !isAnimatingProgrammaticScroll, geometryBefore.isMeasured,
              !isFollowingBottom() else { return nil }
        let readCellFrames = ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: lastGeometry,
            current: geometryBefore,
            widthChanged: widthChanged,
            selfSizingChanged: selfSizingGeneration != lastLayoutSelfSizingGeneration,
            previousPassSettled: cellFramesSettledWithLayout
        )
        guard let anchor = currentAnchor(
            geometry: geometryBefore,
            readsLayout: !readCellFrames
        ) else { return nil }
        return (anchor, geometryBefore.contentOffsetY)
    }

    @discardableResult
    private func keepReaderRow(_ hold: (anchor: ChatCollectionAnchor, offsetY: CGFloat)?) -> Bool {
        guard let hold, let target = ChatCollectionReaderHold.correctedOffset(
            anchor: hold.anchor, offsetBefore: hold.offsetY,
            anchorMinYAfter: frame(of: hold.anchor.id)?.minY, geometry: geometry
        ) else { return false }
        contentOffset.y = target
        return true
    }

    @discardableResult
    private func pinToBottomIfFollowing() -> Bool {
        guard !suppressesLayoutCorrections else { return false }
        let current = geometry
        guard ChatCollectionBottomPin.shouldPin(
            isFollowing: isFollowingBottom(),
            isUserDriving: isTracking || isDecelerating || isAnimatingProgrammaticScroll,
            previous: lastGeometry,
            current: current
        ) else { return false }
        contentOffset.y = current.maxOffsetY
        return true
    }

    /// Re-reads the baseline after the offset was set outside a layout pass (snapshot applies).
    public func resetCorrectionBaseline() {
        lastGeometry = geometry
        lastLayoutSelfSizingGeneration = selfSizingGeneration
        cellFramesSettledWithLayout = false
    }

    /// Applies `resolvedBaseBottomInset + tailRoom.reservedBottomInset` to `contentInset.bottom` without animation.
    public func applyTailRoomInset() {
        let target = resolvedBaseBottomInset + tailRoom.reservedBottomInset
        guard abs(contentInset.bottom - target) > ChatStreamTailRoom.epsilon else { return }
        isSyncingBottomInset = true
        defer { isSyncingBottomInset = false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            contentInset.bottom = target
        }
        CATransaction.commit()
        markCellFramesUnsettled()
    }

    /// Absorbs any height contraction at live-turn end and cancels unstarted UIKit additive
    /// `bounds.origin` bounce animations so the trailing text stays put (Alma `10525936`).
    public func absorbLiveTurnEndShrink(
        from baseline: ChatStreamTailRoom? = nil,
        isFollowing: Bool,
        contentHeightBefore: CGFloat
    ) {
        let baseBottomInset = max(0, adjustedContentInset.bottom - tailRoom.reservedBottomInset)
        if let baseline {
            tailRoom.reconcileLiveTurnEnd(
                from: baseline,
                isFollowing: isFollowing,
                contentHeightBefore: contentHeightBefore,
                contentHeightAfter: contentSize.height,
                boundsHeight: bounds.height,
                insetTop: adjustedContentInset.top,
                baseInsetBottom: baseBottomInset
            )
        } else {
            tailRoom.absorbLiveTurnEndShrink(
                isFollowing: isFollowing,
                contentHeightBefore: contentHeightBefore,
                contentHeightAfter: contentSize.height,
                boundsHeight: bounds.height,
                insetTop: adjustedContentInset.top,
                baseInsetBottom: baseBottomInset
            )
        }
        applyTailRoomInset()
        for key in layer.animationKeys() ?? [] where key.hasPrefix("bounds.origin") {
            layer.removeAnimation(forKey: key)
        }
    }

    /// The row kept in place across a layout pass or a snapshot change; read it before
    /// `contentOffset`.
    ///
    /// When a row self-sizes between passes, UIKit moves the layout and the offset together, but the
    /// cells keep their old frames until the next `super.layoutSubviews()`. Pairing an old cell frame
    /// with the new offset counted that shift twice, and the list jumped past whole rows, so rows are
    /// read from the layout. After a width change (rotation, window resize) the layout may move
    /// without the offset: there the cells' frames are what the reader was looking at. On steady
    /// scroll frames after a settled layout pass with no self-sizing or geometry change, `cell.frame`
    /// already matches layout attributes and avoids per-cell diffable index-path lookups.
    public func currentAnchor() -> ChatCollectionAnchor? {
        let currentGeometry = geometry
        let widthChanged = lastLayoutWidth != bounds.width
        let readCellFrames = ChatCollectionReaderHold.canReadCellFramesDirectly(
            previous: lastGeometry,
            current: currentGeometry,
            widthChanged: widthChanged,
            selfSizingChanged: selfSizingGeneration != lastLayoutSelfSizingGeneration,
            previousPassSettled: cellFramesSettledWithLayout
        )
        return currentAnchor(geometry: currentGeometry, readsLayout: !readCellFrames)
    }

    private func currentAnchor(
        geometry: ChatCollectionGeometry,
        readsLayout: Bool
    ) -> ChatCollectionAnchor? {
        let band = geometry.visibleBand
        var best: ChatCollectionAnchor?
        for cell in visibleCells {
            guard let id = (cell as? ChatCollectionCell)?.itemID else { continue }
            let rowFrame = readsLayout ? (frame(of: id) ?? cell.frame) : cell.frame
            guard rowFrame.maxY > band.top, rowFrame.minY < band.bottom else { continue }
            if let existing = best, rowFrame.minY >= existing.minY { continue }
            best = ChatCollectionAnchor(id: id, minY: rowFrame.minY)
        }
        return best
    }
}

/// A cell that remembers which item it shows, so geometry and corrections can name rows
/// without resolving index paths that a pending update may have shifted.
public final class ChatCollectionCell: UICollectionViewCell {
    public var itemID: ChatCollectionItemID?
    /// Last content configured into this cell; lets `willDisplay` skip redundant
    /// `UIHostingConfiguration` rebuilds when UIKit re-displays an unchanged prepared cell.
    public var configuredContent: ChatCollectionRowContent?
    /// `ChatCollectionListCoordinator.hostGeneration` the hosting view was built under.
    public var hostGeneration = 0
    /// `ChatCollectionListCoordinator.appearanceGeneration` the cell was last configured with.
    public var appearanceGeneration = 0
    public weak var collectionOwner: ChatMessageCollectionView?

    public override func prepareForReuse() {
        super.prepareForReuse()
        itemID = nil
        configuredContent = nil
        appearanceGeneration = 0
    }

    /// Self-sizing: the hosted SwiftUI row lays out here (`HCPerf` lane `list.row_measure`).
    public override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let before = layoutAttributes.size
        let fitted = HCPerf.measure(.rowMeasure) { super.preferredLayoutAttributesFitting(layoutAttributes) }
        // Single-column vertical chat list: never let a hosted SwiftUI self-sizing invalidation
        // narrow a row cell below the compositional layout's proposed column width.
        if before.width > 0, abs(fitted.size.width - before.width) > 0.05 {
            fitted.size.width = before.width
        }
        if abs(fitted.size.height - before.height) > 0.05 {
            (collectionOwner ?? superview as? ChatMessageCollectionView)?.noteCellSelfSized()
        }
        return fitted
    }
}

/// Everything one render of the chat page hands the collection list.
public struct ChatCollectionListModel {
    public var itemIDs: [ChatCollectionItemID]
    /// What an item shows now; `nil` once it left the list.
    public var content: (ChatCollectionItemID) -> ChatCollectionRowContent?
    /// The row view for a content value, before the reading-column layout is applied.
    public var view: (ChatCollectionRowContent) -> AnyView
    public var column: ChatCollectionColumn
    /// The reader's latest code-block fold (`ChatCollectionCodeFold`); applied once per token.
    public var foldRequest: ChatCollectionFoldRequest? = nil
    /// Stable mapping between `ChatMessage.id` and `ChatRowKeys` diffable item keys (`sendKey`).
    public var rowKeyByMessageId: [String: String] = [:]
    public var messageIdByRowKey: [String: String] = [:]
    /// Extra top scroll room below the status bar when compact floating corner chrome replaces the nav bar.
    public var extraTopInset: CGFloat = 0
    /// Minimum top safe-area clearance captured outside `.ignoresSafeArea(.container, edges: .top)`
    /// (e.g. from SwiftUI `.safeAreaBar(edge: .top)`), applied via `contentInset.top` only for the
    /// delta UIKit did not already receive in `safeAreaInsets.top`.
    public var minimumTopSafeAreaInset: CGFloat = 0
    /// Measured vertical overlap from the floating bottom dock's top edge to the bottom edge of
    /// the full-bleed collection view, synced to `contentInset.bottom` so the tail message rests
    /// above the composer while scrolled history flows underneath the translucent glass dock.
    /// When `nil`, preserves the value updated imperatively via `updateBottomDockOverlap(_:)`.
    public var bottomDockOverlap: CGFloat? = nil

    public init(
        itemIDs: [ChatCollectionItemID],
        content: @escaping (ChatCollectionItemID) -> ChatCollectionRowContent?,
        view: @escaping (ChatCollectionRowContent) -> AnyView,
        column: ChatCollectionColumn,
        foldRequest: ChatCollectionFoldRequest? = nil,
        rowKeyByMessageId: [String: String] = [:],
        messageIdByRowKey: [String: String] = [:],
        extraTopInset: CGFloat = 0,
        minimumTopSafeAreaInset: CGFloat = 0,
        bottomDockOverlap: CGFloat? = nil
    ) {
        self.itemIDs = itemIDs
        self.content = content
        self.view = view
        self.column = column
        self.foldRequest = foldRequest
        self.rowKeyByMessageId = rowKeyByMessageId
        self.messageIdByRowKey = messageIdByRowKey
        self.extraTopInset = extraTopInset
        self.minimumTopSafeAreaInset = minimumTopSafeAreaInset
        self.bottomDockOverlap = bottomDockOverlap
    }
}

/// What the list reports back to the chat page and asks of it.
@MainActor
public struct ChatCollectionCallbacks {
    public var scrollPhaseChanged: (HCChatScrollPolicy.ScrollPhaseKind, HCChatScrollPolicy.ScrollPhaseKind) -> Void
    public var bucketChanged: (HCChatScrollPolicy.BottomBucket) -> Void
    public var contentUnderTopBarChanged: (Bool) -> Void
    public var loadOlderBecameVisible: () -> Void
    /// Following the bottom with nothing else (finger, jump, row disclosure) owning the list.
    public var isFollowingBottom: () -> Bool
    /// The tap-to-dismiss-keyboard rule of `hcResignsComposerOnConversationTap`.
    public var resignComposerOnTap: () -> Bool
    /// Invoked once when the underlying `ChatMessageCollectionView` attaches to the coordinator.
    public var collectionViewDidAttach: ((ChatMessageCollectionView) -> Void)? = nil
    /// Reports interactive vertical drag deltas `(deltaY, isUserDragging)` for compact floating chrome
    /// auto-collapse debouncing without forcing outer view redraws on every scroll frame.
    public var onUserVerticalDrag: ((CGFloat, Bool) -> Void)? = nil
    /// Reports when the `loadOlder` sentinel row moves off screen so upward paging quota resets.
    public var loadOlderDidDisappear: (() -> Void)? = nil
    /// Reports when distance from the newest edge crosses `HCChatScrollRecoveryPolicy.streamingGlanceThreshold`
    /// even if the coarse bottom bucket did not change.
    public var streamingGlanceThresholdCrossed: (() -> Void)? = nil

    public init(
        scrollPhaseChanged: @escaping (HCChatScrollPolicy.ScrollPhaseKind, HCChatScrollPolicy.ScrollPhaseKind) -> Void,
        bucketChanged: @escaping (HCChatScrollPolicy.BottomBucket) -> Void,
        contentUnderTopBarChanged: @escaping (Bool) -> Void,
        loadOlderBecameVisible: @escaping () -> Void,
        isFollowingBottom: @escaping () -> Bool,
        resignComposerOnTap: @escaping () -> Bool,
        collectionViewDidAttach: ((ChatMessageCollectionView) -> Void)? = nil,
        onUserVerticalDrag: ((CGFloat, Bool) -> Void)? = nil,
        loadOlderDidDisappear: (() -> Void)? = nil,
        streamingGlanceThresholdCrossed: (() -> Void)? = nil
    ) {
        self.scrollPhaseChanged = scrollPhaseChanged
        self.bucketChanged = bucketChanged
        self.contentUnderTopBarChanged = contentUnderTopBarChanged
        self.loadOlderBecameVisible = loadOlderBecameVisible
        self.isFollowingBottom = isFollowingBottom
        self.resignComposerOnTap = resignComposerOnTap
        self.collectionViewDidAttach = collectionViewDidAttach
        self.onUserVerticalDrag = onUserVerticalDrag
        self.loadOlderDidDisappear = loadOlderDidDisappear
        self.streamingGlanceThresholdCrossed = streamingGlanceThresholdCrossed
    }

    public static let inert = ChatCollectionCallbacks(
        scrollPhaseChanged: { _, _ in },
        bucketChanged: { _ in },
        contentUnderTopBarChanged: { _ in },
        loadOlderBecameVisible: {},
        isFollowingBottom: { false },
        resignComposerOnTap: { false },
        collectionViewDidAttach: nil,
        onUserVerticalDrag: nil,
        loadOlderDidDisappear: nil,
        streamingGlanceThresholdCrossed: nil
    )
}

/// `UICollectionView` chat list with the existing SwiftUI rows hosted in its cells
/// (`UIHostingConfiguration`). One section, estimated self-sizing heights, a diffable data source
/// keyed by message id; a changed row is reconfigured in place.
public struct ChatCollectionList: UIViewRepresentable {
    public let model: ChatCollectionListModel
    public let adapter: CollectionChatViewportAdapter
    public let callbacks: ChatCollectionCallbacks

    public init(
        model: ChatCollectionListModel,
        adapter: CollectionChatViewportAdapter,
        callbacks: ChatCollectionCallbacks
    ) {
        self.model = model
        self.adapter = adapter
        self.callbacks = callbacks
    }

    public func makeCoordinator() -> ChatCollectionListCoordinator { ChatCollectionListCoordinator() }

    public func makeUIView(context: Context) -> ChatMessageCollectionView {
        let view = ChatMessageCollectionView(frame: .zero, collectionViewLayout: Self.makeLayout())
        view.backgroundColor = .clear
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        // Vertical-only scroll view (`alwaysBounceVertical = true`, `alwaysBounceHorizontal = false`):
        // adjust top/bottom safe-area insets (nav bar + bottom composer dock) without double-insetting
        // horizontal safe areas (e.g. iPhone Duo's vertical system toolbar) already applied by SwiftUI.
        view.contentInsetAdjustmentBehavior = .scrollableAxes
        view.selfSizingInvalidation = .enabled
        view.accessibilityIdentifier = "chat-message-scroll"
        if #available(iOS 26.0, *) {
            Self.applyEdgeEffects(to: view)
        }
        context.coordinator.callbacks = callbacks
        context.coordinator.attach(view, adapter: adapter)
        return view
    }

    @available(iOS 26.0, *)
    static func applyEdgeEffects(to view: UIScrollView) {
        // Explicit progressive `.soft` fade on both top (navigation bar / title capsule) and bottom
        // (composer dock); `.automatic` resolves to a hard-cut edge inside NavigationStack on iOS 26/27.
        view.topEdgeEffect.style = ChatCollectionEdgeEffectPolicy.topStyle == .soft ? .soft : .automatic
        view.topEdgeEffect.isHidden = ChatCollectionEdgeEffectPolicy.isTopHidden
        view.bottomEdgeEffect.style = ChatCollectionEdgeEffectPolicy.bottomStyle == .soft ? .soft : .automatic
        view.bottomEdgeEffect.isHidden = ChatCollectionEdgeEffectPolicy.isBottomHidden
    }

    public func updateUIView(_ view: ChatMessageCollectionView, context: Context) {
        view.targetExtraTopInset = model.extraTopInset
        view.targetMinimumTopSafeAreaInset = model.minimumTopSafeAreaInset
        if let overlap = model.bottomDockOverlap {
            view.targetBottomDockOverlap = overlap
        }
        view.syncTopContentInset()
        view.syncBottomContentInset()
        context.coordinator.callbacks = callbacks
        context.coordinator.update(model: model, environment: context.environment)
    }

    public static func dismantleUIView(_ view: ChatMessageCollectionView, coordinator: ChatCollectionListCoordinator) {
        coordinator.detach()
    }

    public static func makeLayout() -> UICollectionViewCompositionalLayout {
        let size = NSCollectionLayoutSize(
            widthDimension: .fractionalWidth(1),
            heightDimension: .estimated(ChatCollectionMetrics.estimatedRowHeight)
        )
        let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
        let section = NSCollectionLayoutSection(group: group)
        section.contentInsetsReference = .none
        section.interGroupSpacing = ChatCollectionMetrics.rowSpacing
        section.contentInsets = NSDirectionalEdgeInsets(
            top: ChatCollectionMetrics.topPadding,
            leading: 0,
            bottom: ChatCollectionMetrics.bottomClearance,
            trailing: 0
        )
        return UICollectionViewCompositionalLayout(section: section)
    }
}
#endif
