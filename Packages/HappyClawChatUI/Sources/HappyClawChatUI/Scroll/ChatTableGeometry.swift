import CoreGraphics
import Foundation
import HappyClawCore

/// What the table chat list shows right now, in the table's (flipped) coordinates.
///
/// The clip view's bounds origin is the scroll offset. Content insets keep rows clear of the
/// toolbar: the unobscured band is `[originY + topInset, originY + boundsHeight - bottomInset]`,
/// and the offset runs from `-topInset` (top of the content under the inset) to
/// `contentHeight + bottomInset - boundsHeight` (bottom of the content at the band's bottom).
public struct ChatTableGeometry: Equatable {
    public struct Row: Equatable {
        public let id: String
        public let minY: CGFloat
        public let maxY: CGFloat
    }

    public var originY: CGFloat
    public var boundsHeight: CGFloat
    public var topInset: CGFloat = 0
    public var bottomInset: CGFloat = 0
    /// Bottom of the last row.
    public var contentHeight: CGFloat
    /// Message rows that intersect the unobscured band, top to bottom.
    public var visibleMessageRows: [Row] = []

    public var visibleTop: CGFloat { originY + topInset }
    public var visibleBottom: CGFloat { originY + boundsHeight - bottomInset }
    public var viewportHeight: CGFloat { max(0, boundsHeight - topInset - bottomInset) }
    public var distanceFromBottom: CGFloat { max(0, contentHeight - visibleBottom) }

    public var minOriginY: CGFloat { -topInset }
    public var maxOriginY: CGFloat { max(minOriginY, contentHeight + bottomInset - boundsHeight) }

    public func clamped(_ originY: CGFloat) -> CGFloat {
        guard originY.isFinite else { return minOriginY }
        return min(max(originY, minOriginY), maxOriginY)
    }

    /// The offset that shows the end of the content at the bottom of the band.
    public var bottomOriginY: CGFloat { maxOriginY }

    /// The offset that puts a row at `anchor` of the band, clamped like a scroll view clamps.
    public func originY(forRowMinY minY: CGFloat, maxY: CGFloat, anchor: ChatScrollAnchor) -> CGFloat {
        let raw: CGFloat
        switch anchor {
        case .top: raw = minY - topInset
        case .center: raw = (minY + maxY) / 2 - topInset - viewportHeight / 2
        case .bottom: raw = maxY - (boundsHeight - bottomInset)
        }
        return clamped(raw)
    }

    /// Same bucket the SwiftUI list derives from `ScrollGeometry`; `nil` before layout.
    public var bottomBucket: HCChatScrollPolicy.BottomBucket? {
        guard viewportHeight > 0 else { return nil }
        return HCChatScrollPolicy.bottomBucket(
            contentOffsetY: originY,
            contentHeight: contentHeight,
            containerHeight: viewportHeight,
            topInset: topInset
        )
    }

    public var isContentUnderTopBar: Bool { originY + topInset > 1 }

    /// The visible-row bookkeeping the SwiftUI list keeps, filled from this snapshot so both
    /// engines answer `isOnScreen`, `isAnchorAligned` and `topVisibleId` with the same rules.
    @MainActor
    public func makeTracker() -> ChatVisibleRowTracker {
        let tracker = ChatVisibleRowTracker()
        for row in visibleMessageRows {
            tracker.setVisible(row.id, true)
            tracker.setExtent(row.id, minY: row.minY, maxY: row.maxY)
        }
        if viewportHeight > 0 {
            tracker.setViewport(top: visibleTop, bottom: visibleBottom, contentHeight: contentHeight)
        }
        return tracker
    }
}

extension ScrollSample {
    /// The sample the SwiftUI list takes from `onScrollGeometryChange`, from table geometry.
    public init(_ geometry: ChatTableGeometry) {
        self.init(
            isContentUnderTopBar: geometry.isContentUnderTopBar,
            band: ChatVisibleBand(
                top: HCChatScrollPolicy.quantizedBandValue(geometry.visibleTop),
                bottom: HCChatScrollPolicy.quantizedBandValue(geometry.visibleBottom),
                contentHeight: HCChatScrollPolicy.quantizedBandValue(geometry.contentHeight)
            ),
            bucket: geometry.bottomBucket
        )
    }
}

/// Where the viewport is pinned while rows are inserted, removed or change height, so the
/// content the reader sees does not move.
public enum ChatTableViewportAnchor: Equatable {
    /// Following the bottom: keep this distance from the end (flush when within re-arm).
    case bottom(distance: CGFloat)
    /// Keep this row's top at this offset from the band's top.
    case row(id: String, offsetFromTop: CGFloat)
    case none

    /// `firstRow` is the first anchor-candidate row whose bottom is below the band's top.
    public static func capture(
        _ geometry: ChatTableGeometry,
        followsBottom: Bool,
        firstRow: ChatTableGeometry.Row?
    ) -> ChatTableViewportAnchor {
        if followsBottom {
            let distance = geometry.distanceFromBottom
            return .bottom(distance: distance <= HCChatScrollPolicy.followReArmThreshold ? 0 : distance)
        }
        guard let firstRow else { return .none }
        return .row(id: firstRow.id, offsetFromTop: firstRow.minY - geometry.visibleTop)
    }

    /// The row to keep in place across a change: the first visible candidate that survives it.
    /// A removed row cannot anchor; a resized row that starts above the band's top would push
    /// everything below it, so it grows upward instead and the next row anchors.
    public static func anchorRow(
        among candidates: [ChatTableGeometry.Row],
        visibleTop: CGFloat,
        removedIds: Set<String> = [],
        resizedIds: Set<String> = []
    ) -> ChatTableGeometry.Row? {
        candidates.first { row in
            guard row.maxY > visibleTop, !removedIds.contains(row.id) else { return false }
            return !(resizedIds.contains(row.id) && row.minY < visibleTop)
        }
    }

    /// The offset that restores this anchor in `geometry` (rows already moved); `nil` keeps the
    /// current offset (no anchor, or the anchored row left the table).
    public func restoredOriginY(in geometry: ChatTableGeometry, rowMinY: (String) -> CGFloat?) -> CGFloat? {
        switch self {
        case .none:
            return nil
        case let .bottom(distance):
            let visibleBottom = geometry.contentHeight - distance
            return geometry.clamped(visibleBottom - geometry.boundsHeight + geometry.bottomInset)
        case let .row(id, offsetFromTop):
            guard let minY = rowMinY(id) else { return nil }
            return geometry.clamped(minY - offsetFromTop - geometry.topInset)
        }
    }
}

/// Turns AppKit scroll input into the scroll phases the controller understands.
///
/// Trackpad gestures and scroller drags are bracketed by the scroll view's live-scroll
/// notifications, which last through momentum; wheel events inside them tell finger from
/// momentum. A classic mouse wheel sends unphased events and no live-scroll notifications, so it
/// counts as interacting until it has been quiet for `wheelIdleDelay`.
public struct ChatTableScrollPhaseTracker: Equatable {
    public enum WheelPhase: Equatable, Sendable {
        case none, mayBegin, began, changed, stationary, ended, cancelled
    }

    public enum Input: Equatable, Sendable {
        case liveScrollStarted
        case liveScrollEnded
        case wheel(phase: WheelPhase, momentum: WheelPhase)
        /// The idle timer of an unphased wheel fired.
        case wheelIdle
    }

    public typealias Phase = HCChatScrollPolicy.ScrollPhaseKind

    public static let wheelIdleDelay: Duration = .milliseconds(160)

    public private(set) var phase: Phase = .idle
    public private(set) var isLiveScrolling = false
    /// An unphased wheel is scrolling; the owner restarts the idle timer on every such event.
    public private(set) var needsWheelIdleTimer = false

    /// Applies an input; returns the phase change, if any.
    public mutating func handle(_ input: Input) -> (old: Phase, new: Phase)? {
        let next: Phase
        switch input {
        case .liveScrollStarted:
            isLiveScrolling = true
            needsWheelIdleTimer = false
            next = phase == .decelerating ? .decelerating : .interacting
        case .liveScrollEnded:
            isLiveScrolling = false
            needsWheelIdleTimer = false
            next = .idle
        case let .wheel(phase: fingers, momentum: momentum):
            switch (fingers, momentum) {
            case (.none, .none):
                needsWheelIdleTimer = !isLiveScrolling
                next = .interacting
            case (.began, _), (.changed, _), (.stationary, _):
                needsWheelIdleTimer = false
                next = .interacting
            case (_, .began), (_, .changed), (_, .stationary):
                needsWheelIdleTimer = false
                next = .decelerating
            case (_, .ended), (_, .cancelled):
                // Live scrolling ends with its own notification.
                next = isLiveScrolling ? phase : .idle
            case (.ended, .none), (.cancelled, .none):
                // Fingers lifted; momentum may follow. Inside live scrolling its end
                // notification closes the gesture, outside it the idle timer does.
                needsWheelIdleTimer = !isLiveScrolling
                next = phase
            default:
                // Fingers merely touched: no change yet.
                next = phase
            }
        case .wheelIdle:
            guard needsWheelIdleTimer, !isLiveScrolling else { return nil }
            needsWheelIdleTimer = false
            next = .idle
        }
        guard next != phase else { return nil }
        let old = phase
        phase = next
        return (old, next)
    }
}
