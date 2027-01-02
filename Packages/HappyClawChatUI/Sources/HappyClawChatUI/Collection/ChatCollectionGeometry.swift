import CoreGraphics
import HappyClawCore

/// Native iOS 26+ scroll-edge effect policy for `ChatCollectionList`.
///
/// Locks both top and bottom edges to explicit `.soft` (and `isHidden = false`) so scrolled prose
/// dissolves progressively beneath floating Liquid Glass navigation bars / title capsules and the
/// bottom composer dock instead of resolving `.automatic` into a hard-cut boundary inside `NavigationStack`.
public enum ChatCollectionEdgeEffectPolicy: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case soft
    }

    public static let topStyle: Style = .soft
    public static let isTopHidden: Bool = false
    public static let bottomStyle: Style = .soft
    public static let isBottomHidden: Bool = false
}

/// Resolves the `contentInset.top` needed for `ChatCollectionList` so SwiftUI `.safeAreaBar(edge: .top)`
/// combined with `.ignoresSafeArea(.container, edges: .top)` never zeroes out top safe-area clearance,
/// while avoiding double-insetting whenever UIKit already propagated `safeAreaInsets.top`.
public enum ChatCollectionTopInset {
    public static func resolvedContentInsetTop(
        extraTopInset: CGFloat,
        minimumSafeAreaTop: CGFloat,
        uiKitSafeAreaTop: CGFloat
    ) -> CGFloat {
        let clampedExtra = max(0, extraTopInset)
        let clampedMinSafe = max(0, minimumSafeAreaTop)
        let clampedUIKitSafe = max(0, uiKitSafeAreaTop)
        return max(clampedExtra, max(0, clampedMinSafe - clampedUIKitSafe))
    }
}

/// Resolves the `contentInset.bottom` needed for `ChatCollectionList` when the floating composer
/// dock sits in `.hcSafeAreaBar(edge: .bottom)` over a full-bleed `UICollectionView`
/// (`ignoresSafeArea(.container, edges: [.top, .bottom])`), keeping the newest message clear of the
/// dock at rest without ever double-insetting UIKit's own `safeAreaInsets.bottom` / automatic bar
/// adjustments while letting scrolled history pass behind the translucent Liquid Glass chrome all
/// the way to the physical bottom edge of the display (FLP-498 / FLP-562).
public enum ChatCollectionBottomInset {
    /// Light breathing clearance below the last message row above the floating bottom dock (FLP-562).
    public static let breathingMargin: CGFloat = 8

    /// Returns the effective automatic bottom inset UIKit already applied to the scroll view,
    /// covering both `safeAreaInsets.bottom` and any `.safeAreaBar(edge: .bottom)` adjustment
    /// surfaced directly through `adjustedContentInset.bottom - contentInset.bottom`.
    public static func effectiveUIKitBottomInset(
        safeAreaBottom: CGFloat,
        adjustedContentInsetBottom: CGFloat,
        contentInsetBottom: CGFloat
    ) -> CGFloat {
        let clampedSafe = safeAreaBottom.isFinite ? max(0, safeAreaBottom) : 0
        let autoAdjusted: CGFloat
        if adjustedContentInsetBottom.isFinite, contentInsetBottom.isFinite {
            autoAdjusted = max(0, adjustedContentInsetBottom - contentInsetBottom)
        } else {
            autoAdjusted = 0
        }
        return max(clampedSafe, autoAdjusted)
    }

    /// Returns the `contentInset.bottom` delta to add on top of UIKit's automatic bottom inset
    /// so `adjustedContentInset.bottom` matches `dockOverlap + breathingMargin` without ever
    /// double-insetting `.safeAreaBar(edge: .bottom)` + `ChatFloatingDockInsetBridge`.
    public static func resolvedContentInsetBottom(
        dockOverlap: CGFloat,
        breathingMargin: CGFloat = 0,
        uiKitSafeAreaBottom: CGFloat
    ) -> CGFloat {
        let clampedOverlap = dockOverlap.isFinite ? max(0, dockOverlap) : 0
        let clampedBreathing = breathingMargin.isFinite ? max(0, breathingMargin) : 0
        let desiredTotal = clampedOverlap + clampedBreathing
        let clampedUIKitSafe = uiKitSafeAreaBottom.isFinite ? max(0, uiKitSafeAreaBottom) : 0
        return max(0, desiredTotal - clampedUIKitSafe)
    }

    /// Computes the vertical overlap from the floating dock's top edge (`dockMinY`) to the
    /// full-bleed list's bottom edge (`listMaxY`) in a shared coordinate space.
    public static func overlap(
        listMaxY: CGFloat,
        dockMinY: CGFloat
    ) -> CGFloat {
        guard listMaxY.isFinite, dockMinY.isFinite else { return 0 }
        return max(0, listMaxY - dockMinY)
    }
}

/// Scroll geometry of the collection-view chat list, in UIKit terms, and the offsets the engine
/// scrolls to. Pure values so the math is tested without a collection view.
///
/// `contentOffsetY` is `-insetTop` at the top edge (UIKit's adjusted insets), the unobscured
/// viewport is `boundsHeight - insetTop - insetBottom` tall: the same contract
/// `HCChatScrollPolicy` uses for SwiftUI's `ScrollGeometry`.
public struct ChatCollectionGeometry: Equatable {
    public var contentOffsetY: CGFloat
    public var contentHeight: CGFloat
    public var boundsHeight: CGFloat
    public var insetTop: CGFloat
    public var insetBottom: CGFloat

    public init(
        contentOffsetY: CGFloat,
        contentHeight: CGFloat,
        boundsHeight: CGFloat,
        insetTop: CGFloat,
        insetBottom: CGFloat
    ) {
        self.contentOffsetY = contentOffsetY
        self.contentHeight = contentHeight
        self.boundsHeight = boundsHeight
        self.insetTop = insetTop
        self.insetBottom = insetBottom
    }

    /// Offsets within this distance count as already there (sub-pixel layout noise).
    public static let landingTolerance: CGFloat = 0.5

    /// Height of the part of the viewport not covered by bars or the keyboard.
    public var containerHeight: CGFloat { max(0, boundsHeight - insetTop - insetBottom) }
    /// The viewport has been laid out and can be scrolled meaningfully.
    public var isMeasured: Bool { boundsHeight > 0 }

    public var minOffsetY: CGFloat { -insetTop }
    public var maxOffsetY: CGFloat { max(minOffsetY, contentHeight + insetBottom - boundsHeight) }

    public func clamped(_ offsetY: CGFloat) -> CGFloat {
        min(max(offsetY, minOffsetY), maxOffsetY)
    }

    /// The unobscured viewport in content coordinates.
    public var visibleBand: HCChatScrollPolicy.VisibleVerticalBand {
        HCChatScrollPolicy.visibleVerticalBand(contentOffsetY: contentOffsetY, containerHeight: containerHeight, topInset: insetTop)
    }

    public var distanceFromBottom: CGFloat {
        HCChatScrollPolicy.distanceFromBottom(
            contentOffsetY: contentOffsetY,
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            topInset: insetTop
        )
    }

    /// `nil` before the viewport is laid out, so no synthetic bucket reaches the controller.
    public var bottomBucket: HCChatScrollPolicy.BottomBucket? {
        guard isMeasured, containerHeight > 0 else { return nil }
        return HCChatScrollPolicy.bottomBucket(
            contentOffsetY: contentOffsetY,
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            topInset: insetTop
        )
    }

    /// Content is scrolled under the top bar (drives the pre-iOS 26 frosted edge).
    public var isContentUnderTopBar: Bool { contentOffsetY + insetTop > 1 }

    /// Offset that puts `frame` (content coordinates) at `anchor` of the unobscured viewport.
    public func offset(toShow frame: CGRect, at anchor: ChatScrollAnchor) -> CGFloat {
        let target: CGFloat = switch anchor {
        case .top: frame.minY - insetTop
        case .center: frame.midY - insetTop - containerHeight / 2
        case .bottom: frame.maxY - (boundsHeight - insetBottom)
        }
        return clamped(target)
    }

    public func isAt(_ offsetY: CGFloat) -> Bool {
        abs(contentOffsetY - offsetY) <= Self.landingTolerance
    }

    /// Offset that keeps the reader's row where it was on screen after a snapshot change moved
    /// it in content coordinates from `anchorOldMinY` to `anchorNewMinY` (rows above it were
    /// inserted or removed). `alreadyShifted` is how far UIKit itself moved the offset meanwhile
    /// (the compositional layout compensates rows that self-size above the viewport), so a shift
    /// it already made is never applied twice. `nil` when nothing is left to correct.
    public func compensatedOffset(anchorOldMinY: CGFloat, anchorNewMinY: CGFloat, alreadyShifted: CGFloat = 0) -> CGFloat? {
        let remaining = (anchorNewMinY - anchorOldMinY) - alreadyShifted
        guard abs(remaining) > Self.landingTolerance else { return nil }
        return contentOffsetY + remaining
    }
}

/// When the list keeps the newest content in view as it grows, as SwiftUI's
/// `.defaultScrollAnchor(.bottom, for: .sizeChanges)` did for a following reader.
public enum ChatCollectionBottomPin {
    /// `isFollowing`: the controller follows the bottom, no finger or programmatic jump owns the
    /// list and no row disclosure is settling. Re-pins only when the layout actually changed
    /// (content height, viewport height or insets) and the offset is off the bottom.
    public static func shouldPin(
        isFollowing: Bool,
        isUserDriving: Bool,
        previous: ChatCollectionGeometry?,
        current: ChatCollectionGeometry
    ) -> Bool {
        guard isFollowing, !isUserDriving, current.isMeasured else { return false }
        guard !current.isAt(current.maxOffsetY) else { return false }
        guard let previous else { return true }
        return previous.contentHeight != current.contentHeight
            || previous.boundsHeight != current.boundsHeight
            || previous.insetTop != current.insetTop
            || previous.insetBottom != current.insetBottom
    }
}

/// The row a layout pass keeps still on screen: the topmost row that is at least partly inside
/// the unobscured viewport, with its top edge in content coordinates.
public struct ChatCollectionAnchor: Equatable {
    public let id: ChatCollectionItemID
    public let minY: CGFloat

    public init(id: ChatCollectionItemID, minY: CGFloat) {
        self.id = id
        self.minY = minY
    }

    public static func pick(
        rows: [(id: ChatCollectionItemID, frame: CGRect)],
        geometry: ChatCollectionGeometry
    ) -> ChatCollectionAnchor? {
        let band = geometry.visibleBand
        let candidate = rows
            .filter { $0.frame.maxY > band.top && $0.frame.minY < band.bottom }
            .min { $0.frame.minY < $1.frame.minY }
        return candidate.map { ChatCollectionAnchor(id: $0.id, minY: $0.frame.minY) }
    }
}

/// Keeps the reader's row still while rows above it self-size during a layout pass.
///
/// Every unmeasured row starts at `ChatCollectionMetrics.estimatedRowHeight` (320 pt). Scrolling up
/// through short history, each row that enters from the top is measured (often well under the
/// estimate) and everything below it moves up by the difference. The compositional layout offsets
/// some of these changes itself; whatever it leaves is corrected here, so the topmost visible row
/// keeps its place on screen to within `landingTolerance`.
public enum ChatCollectionReaderHold {
    /// Offset after a layout pass that puts the anchor back where it was on screen; `nil` leaves
    /// the offset. `anchor` and `offsetBefore` were read before the pass, `anchorMinYAfter` and
    /// `geometry` after it (`geometry.contentOffsetY` includes any shift the layout made itself).
    public static func correctedOffset(
        anchor: ChatCollectionAnchor,
        offsetBefore: CGFloat,
        anchorMinYAfter: CGFloat?,
        geometry: ChatCollectionGeometry
    ) -> CGFloat? {
        guard let anchorMinYAfter, let target = geometry.compensatedOffset(
            anchorOldMinY: anchor.minY,
            anchorNewMinY: anchorMinYAfter,
            alreadyShifted: geometry.contentOffsetY - offsetBefore
        ) else { return nil }
        let clamped = geometry.clamped(target)
        return geometry.isAt(clamped) ? nil : clamped
    }

    /// Whether a layout pass could have shifted the reader's anchor row relative to the viewport.
    /// Skipping `keepReaderRow` when `false` avoids redundant diffable index-path lookups and
    /// nested layout passes on steady 120Hz scroll/deceleration frames where no row self-sized.
    static func shouldInspectAfterLayout(
        before: ChatCollectionGeometry,
        after: ChatCollectionGeometry,
        widthChanged: Bool,
        selfSizingChanged: Bool
    ) -> Bool {
        if widthChanged || selfSizingChanged { return true }
        let tol = ChatCollectionGeometry.landingTolerance
        return abs(after.contentHeight - before.contentHeight) > tol
            || abs(after.boundsHeight - before.boundsHeight) > tol
            || abs(after.insetTop - before.insetTop) > tol
            || abs(after.insetBottom - before.insetBottom) > tol
            || abs(after.contentOffsetY - before.contentOffsetY) > tol
    }

    /// Whether `visibleCells` frames are proven to match the layout attributes from the previous
    /// pass, allowing `currentAnchor()` to scan `cell.frame` directly without per-cell data-source
    /// index-path lookups on steady scroll frames.
    ///
    /// After a width change, cell frames are intentionally used (they reflect what the reader was
    /// looking at before the width reflow). Otherwise `previousPassSettled` must be `true`,
    /// guaranteeing that a pass immediately following in-pass self-sizing or a snapshot apply always
    /// reads `layoutAttributesForItem(at:)` instead of stale cell frames (#314).
    static func canReadCellFramesDirectly(
        previous: ChatCollectionGeometry?,
        current: ChatCollectionGeometry,
        widthChanged: Bool,
        selfSizingChanged: Bool,
        previousPassSettled: Bool
    ) -> Bool {
        if widthChanged { return true }
        guard previousPassSettled, let previous, !selfSizingChanged else { return false }
        let tol = ChatCollectionGeometry.landingTolerance
        return abs(current.contentHeight - previous.contentHeight) <= tol
            && abs(current.boundsHeight - previous.boundsHeight) <= tol
            && abs(current.insetTop - previous.insetTop) <= tol
            && abs(current.insetBottom - previous.insetBottom) <= tol
    }
}

/// Spacing of the collection list, matching the SwiftUI `LazyVStack` it replaces.
public enum ChatCollectionMetrics {
    /// `LazyVStack(spacing: 16)`.
    public static let rowSpacing: CGFloat = 16
    /// `.padding(.top, 10)` above the first row.
    public static let topPadding: CGFloat = 10
    /// Light breathing clearance below the last row above the floating bottom dock (FLP-562).
    /// `adjustedContentInset.bottom` already covers the floating dock height and Home Indicator,
    /// so keeping section clearance to `8pt` prevents a dead black void above the bottom bar.
    public static let bottomClearance: CGFloat = ChatCollectionBottomInset.breathingMargin
    /// Starting estimate for an unmeasured row; rows self-size once they are laid out. The list
    /// measures every row whose estimated frame reaches into the viewport, so an estimate far
    /// under a long reply's real height measured several screens of Markdown to fill one; an
    /// estimate above a short row only takes one more cheap pass to fill the gap it leaves.
    public static let estimatedRowHeight: CGFloat = 320
}

/// Where the collection list puts its offset after a structural snapshot apply (rows inserted
/// or removed): a following reader lands on the bottom, everyone else keeps the row they were
/// reading where it was (an older page prepended above it, rows inserted or removed above it).
public enum ChatCollectionSnapshotLanding {
    /// `anchor` was captured before the apply with the offset `offsetBefore`; `anchorNewMinY` is
    /// the anchor row's frame after it and `geometry` the list after it. `nil` leaves the offset.
    public static func offset(
        isFollowing: Bool,
        anchor: ChatCollectionAnchor?,
        anchorNewMinY: CGFloat?,
        offsetBefore: CGFloat,
        geometry: ChatCollectionGeometry
    ) -> CGFloat? {
        if isFollowing {
            return geometry.isAt(geometry.maxOffsetY) ? nil : geometry.maxOffsetY
        }
        guard let anchor, let anchorNewMinY,
              let target = geometry.compensatedOffset(
                  anchorOldMinY: anchor.minY,
                  anchorNewMinY: anchorNewMinY,
                  alreadyShifted: geometry.contentOffsetY - offsetBefore
              ) else { return nil }
        return geometry.clamped(target)
    }
}

extension ChatCollectionSnapshotLanding {
    /// No message row of the old list is in the new one: a session was opened or switched to
    /// (the list then holds only estimates). Chrome rows (loading, "load older") do not count.
    public static func isFreshRowSet(old: [ChatCollectionItemID], new: [ChatCollectionItemID]) -> Bool {
        let shown = Set(old.lazy.compactMap(\.messageId))
        return !new.contains { $0.messageId.map(shown.contains) ?? false }
    }

    /// The fresh-bottom landing still owed after a structural apply (`pendingFreshBottomRowCount`).
    /// A fresh row set a following reader opens sets it; a later, non-fresh apply (REST data
    /// arriving while the list has no size yet) keeps it, with the new row count, so the first
    /// sized layout still starts at the bottom instead of at the top. It is dropped only when the
    /// reader stops following.
    public static func pendingFreshBottomRows(current: Int?, isFollowing: Bool, isFresh: Bool, rowCount: Int) -> Int? {
        guard isFollowing else { return nil }
        if isFresh { return rowCount }
        return current.map { _ in rowCount }
    }

    /// Height of `rowCount` rows that all still have their estimated height, as the layout adds it up.
    public static func estimatedContentHeight(rowCount: Int) -> CGFloat {
        guard rowCount > 0 else { return ChatCollectionMetrics.topPadding + ChatCollectionMetrics.bottomClearance }
        return ChatCollectionMetrics.topPadding
            + CGFloat(rowCount) * ChatCollectionMetrics.estimatedRowHeight
            + CGFloat(rowCount - 1) * ChatCollectionMetrics.rowSpacing
            + ChatCollectionMetrics.bottomClearance
    }

    /// Where to put the offset before the first layout of a fresh row set that a following reader
    /// opens at the bottom: the bottom of the estimated content. Laid out at the offset it had
    /// (the top, for a list that just entered the window), the list measured and hosted the rows
    /// there first and only then the newest ones it lands on; every hosted Markdown row costs tens
    /// of milliseconds (`list.row_measure`). `nil` keeps the offset.
    public static func freshBottomOffset(
        isFollowing: Bool,
        isFresh: Bool,
        rowCount: Int,
        geometry: ChatCollectionGeometry
    ) -> CGFloat? {
        guard isFollowing, isFresh, geometry.isMeasured else { return nil }
        var estimated = geometry
        estimated.contentHeight = estimatedContentHeight(rowCount: rowCount)
        return estimated.maxOffsetY
    }
}
