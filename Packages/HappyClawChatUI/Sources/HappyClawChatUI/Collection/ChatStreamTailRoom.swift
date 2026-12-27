import CoreGraphics
import HappyClawCore

/// Guards the chat list against a single-frame downward drop when a streaming turn ends and its
/// live header/status chrome collapses into the settled message row (Alma `10525936` / PM-514).
///
/// Pure value type (cross-platform testable):
/// - When `.liveTurn` disappears while the reader is following the bottom and the actual bottom
///   scroll offset (`maxOffsetY`) contracts, temporarily reserves the contraction (capped at
///   `maxReservedInset`) in bottom content inset so the last line stays at the exact same Y pixel.
/// - Short threads whose `maxOffsetY` is already clamped at `-insetTop` reserve `0pt`.
/// - Subsequent content growth smoothly absorbs the reserved room in place (0pt jump).
/// - Releases leftover room only once the reader has stopped dragging/decelerating AND scrolled
///   past `reservedBottomInset + followReArmThreshold` (guaranteeing `contentOffset.y < newMaxOffsetY`,
///   so releasing never triggers a rubber-band overscroll snap).
public struct ChatStreamTailRoom: Equatable, Sendable {
    /// Caps temporary tail reservation so only realistic streaming chrome collapse (~17–44pt) is
    /// absorbed, never leaving an abnormally tall empty gap at the bottom of the chat.
    public static let maxReservedInset: CGFloat = 64
    public static let epsilon: CGFloat = 0.5

    public private(set) var reservedBottomInset: CGFloat = 0

    public init() {}

    /// True only when a non-fresh structural snapshot transitions a live turn out of the current
    /// session; switching sessions (`isFresh == true`) resets tail room instead of absorbing shrink.
    public static func shouldAbsorbLiveTurnEnd(
        isStructuralChange: Bool,
        isFresh: Bool,
        hadLiveTurn: Bool,
        hasLiveTurn: Bool
    ) -> Bool {
        isStructuralChange && !isFresh && hadLiveTurn && !hasLiveTurn
    }

    /// Re-evaluates live-turn-end contraction against an immutable pre-apply `baseline` and original
    /// `contentHeightBefore` so multi-pass self-sizing settle loops (where estimated row heights
    /// overshoot before converging) never inflate bottom inset or double-count growth.
    @discardableResult
    public mutating func reconcileLiveTurnEnd(
        from baseline: ChatStreamTailRoom,
        isFollowing: Bool,
        contentHeightBefore: CGFloat,
        contentHeightAfter: CGFloat,
        boundsHeight: CGFloat,
        insetTop: CGFloat,
        baseInsetBottom: CGFloat = 0
    ) -> CGFloat {
        self = baseline
        return absorbLiveTurnEndShrink(
            isFollowing: isFollowing,
            contentHeightBefore: contentHeightBefore,
            contentHeightAfter: contentHeightAfter,
            boundsHeight: boundsHeight,
            insetTop: insetTop,
            baseInsetBottom: baseInsetBottom
        )
    }

    /// Absorbs a tail `maxOffsetY` contraction right as a live turn finishes while following the bottom.
    @discardableResult
    public mutating func absorbLiveTurnEndShrink(
        isFollowing: Bool,
        contentHeightBefore: CGFloat,
        contentHeightAfter: CGFloat,
        boundsHeight: CGFloat,
        insetTop: CGFloat,
        baseInsetBottom: CGFloat = 0
    ) -> CGFloat {
        guard isFollowing,
              contentHeightBefore.isFinite,
              contentHeightAfter.isFinite,
              boundsHeight.isFinite, boundsHeight > 0,
              insetTop.isFinite, baseInsetBottom.isFinite else {
            return reservedBottomInset
        }
        let minOffsetY = -insetTop
        let maxOffsetBefore = max(minOffsetY, contentHeightBefore + baseInsetBottom + reservedBottomInset - boundsHeight)
        let maxOffsetAfter = max(minOffsetY, contentHeightAfter + baseInsetBottom + reservedBottomInset - boundsHeight)
        let effectiveDrop = maxOffsetBefore - maxOffsetAfter
        guard effectiveDrop > Self.epsilon else {
            // Content stayed equal, grew, or thread is too short to scroll: consume prior room on growth.
            return consumeGrowth(from: contentHeightBefore, to: contentHeightAfter)
        }
        reservedBottomInset = min(Self.maxReservedInset, reservedBottomInset + effectiveDrop)
        return reservedBottomInset
    }

    /// Consumes reserved bottom inset as new content grows into the room left behind.
    @discardableResult
    public mutating func consumeGrowth(from previousContentHeight: CGFloat, to currentContentHeight: CGFloat) -> CGFloat {
        guard reservedBottomInset > Self.epsilon,
              previousContentHeight.isFinite,
              currentContentHeight.isFinite else {
            return reservedBottomInset
        }
        let growth = currentContentHeight - previousContentHeight
        guard growth > Self.epsilon else { return reservedBottomInset }
        reservedBottomInset = max(0, reservedBottomInset - growth)
        if reservedBottomInset <= Self.epsilon { reservedBottomInset = 0 }
        return reservedBottomInset
    }

    /// Releases leftover room only when the reader is idle (not dragging/decelerating) AND scrolled
    /// far enough above the bottom that dropping `reservedBottomInset` keeps `contentOffset.y`
    /// strictly inside the new scrollable range (zero overscroll jump).
    @discardableResult
    public mutating func releaseIfScrolledAway(
        isFollowing: Bool,
        isUserDraggingOrDecelerating: Bool,
        distanceFromBottom: CGFloat
    ) -> CGFloat {
        guard reservedBottomInset > 0 else { return 0 }
        guard !isFollowing, !isUserDraggingOrDecelerating else { return reservedBottomInset }
        if distanceFromBottom > reservedBottomInset + HCChatScrollPolicy.followReArmThreshold + Self.epsilon {
            reservedBottomInset = 0
        }
        return reservedBottomInset
    }

    /// Resets reserved room on session switch or when a new live turn begins.
    public mutating func reset() {
        reservedBottomInset = 0
    }
}
