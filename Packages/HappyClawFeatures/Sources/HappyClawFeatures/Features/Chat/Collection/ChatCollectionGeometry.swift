import CoreGraphics
import HappyClawCore

/// Scroll geometry of the collection-view chat list, in UIKit terms, and the offsets the engine
/// scrolls to. Pure values so the math is tested without a collection view.
///
/// `contentOffsetY` is `-insetTop` at the top edge (UIKit's adjusted insets), the unobscured
/// viewport is `boundsHeight - insetTop - insetBottom` tall: the same contract
/// `HCChatScrollPolicy` uses for SwiftUI's `ScrollGeometry`.
struct ChatCollectionGeometry: Equatable {
    var contentOffsetY: CGFloat
    var contentHeight: CGFloat
    var boundsHeight: CGFloat
    var insetTop: CGFloat
    var insetBottom: CGFloat

    /// Offsets within this distance count as already there (sub-pixel layout noise).
    static let landingTolerance: CGFloat = 0.5

    /// Height of the part of the viewport not covered by bars or the keyboard.
    var containerHeight: CGFloat { max(0, boundsHeight - insetTop - insetBottom) }
    /// The viewport has been laid out and can be scrolled meaningfully.
    var isMeasured: Bool { boundsHeight > 0 }

    var minOffsetY: CGFloat { -insetTop }
    var maxOffsetY: CGFloat { max(minOffsetY, contentHeight + insetBottom - boundsHeight) }

    func clamped(_ offsetY: CGFloat) -> CGFloat {
        min(max(offsetY, minOffsetY), maxOffsetY)
    }

    /// The unobscured viewport in content coordinates.
    var visibleBand: HCChatScrollPolicy.VisibleVerticalBand {
        HCChatScrollPolicy.visibleVerticalBand(contentOffsetY: contentOffsetY, containerHeight: containerHeight, topInset: insetTop)
    }

    var distanceFromBottom: CGFloat {
        HCChatScrollPolicy.distanceFromBottom(
            contentOffsetY: contentOffsetY,
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            topInset: insetTop
        )
    }

    /// `nil` before the viewport is laid out, so no synthetic bucket reaches the controller.
    var bottomBucket: HCChatScrollPolicy.BottomBucket? {
        guard isMeasured, containerHeight > 0 else { return nil }
        return HCChatScrollPolicy.bottomBucket(
            contentOffsetY: contentOffsetY,
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            topInset: insetTop
        )
    }

    /// Content is scrolled under the top bar (drives the pre-iOS 26 frosted edge).
    var isContentUnderTopBar: Bool { contentOffsetY + insetTop > 1 }

    /// Offset that puts `frame` (content coordinates) at `anchor` of the unobscured viewport.
    func offset(toShow frame: CGRect, at anchor: ChatScrollAnchor) -> CGFloat {
        let target: CGFloat = switch anchor {
        case .top: frame.minY - insetTop
        case .center: frame.midY - insetTop - containerHeight / 2
        case .bottom: frame.maxY - (boundsHeight - insetBottom)
        }
        return clamped(target)
    }

    func isAt(_ offsetY: CGFloat) -> Bool {
        abs(contentOffsetY - offsetY) <= Self.landingTolerance
    }

    /// Offset that keeps the reader's row where it was on screen after a snapshot change moved
    /// it in content coordinates from `anchorOldMinY` to `anchorNewMinY` (rows above it were
    /// inserted or removed). `alreadyShifted` is how far UIKit itself moved the offset meanwhile
    /// (the compositional layout compensates rows that self-size above the viewport), so a shift
    /// it already made is never applied twice. `nil` when nothing is left to correct.
    func compensatedOffset(anchorOldMinY: CGFloat, anchorNewMinY: CGFloat, alreadyShifted: CGFloat = 0) -> CGFloat? {
        let remaining = (anchorNewMinY - anchorOldMinY) - alreadyShifted
        guard abs(remaining) > Self.landingTolerance else { return nil }
        return contentOffsetY + remaining
    }
}

/// When the list keeps the newest content in view as it grows, as SwiftUI's
/// `.defaultScrollAnchor(.bottom, for: .sizeChanges)` did for a following reader.
enum ChatCollectionBottomPin {
    /// `isFollowing`: the controller follows the bottom, no finger or programmatic jump owns the
    /// list and no row disclosure is settling. Re-pins only when the layout actually changed
    /// (content height, viewport height or insets) and the offset is off the bottom.
    static func shouldPin(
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
struct ChatCollectionAnchor: Equatable {
    let id: ChatCollectionItemID
    let minY: CGFloat

    static func pick(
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

/// Spacing of the collection list, matching the SwiftUI `LazyVStack` it replaces.
enum ChatCollectionMetrics {
    /// `LazyVStack(spacing: 16)`.
    static let rowSpacing: CGFloat = 16
    /// `.padding(.top, 10)` above the first row.
    static let topPadding: CGFloat = 10
    /// Clearance below the last row: the stack spacing plus the 28 pt bottom anchor, so landing on
    /// the bottom leaves the same 44 pt as the SwiftUI list.
    static let bottomClearance: CGFloat = rowSpacing + 28
    /// Starting estimate for an unmeasured row; rows self-size once they are laid out.
    static let estimatedRowHeight: CGFloat = 160
}

/// Where the collection list puts its offset after a structural snapshot apply (rows inserted
/// or removed): a following reader lands on the bottom, everyone else keeps the row they were
/// reading where it was (an older page prepended above it, rows inserted or removed above it).
enum ChatCollectionSnapshotLanding {
    /// `anchor` was captured before the apply with the offset `offsetBefore`; `anchorNewMinY` is
    /// the anchor row's frame after it and `geometry` the list after it. `nil` leaves the offset.
    static func offset(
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
