import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit

/// Tracks which message rows are on screen and where they sit, so leaving a session can record
/// the row the user is actually reading.
///
/// Deliberately *not* `@Observable` and never stored in `@State` as a value: scrolling a long
/// conversation changes row visibility many times a second, and routing that through SwiftUI's
/// observation graph would invalidate the whole message `LazyVStack` on every tick. The chat
/// view only reads it at the few moments it needs an anchor (leaving the session, going to the
/// background), so it can stay a plain reference box.
@MainActor
final class ChatVisibleRowTracker {
    private var visibleIds: Set<String> = []
    /// Row extents in the scroll content's coordinate space. They only change when layout
    /// changes, not while scrolling.
    private var rowExtents: [String: ClosedRange<CGFloat>] = [:]
    /// The visible part of the viewport (below the top bars, above the bottom ones) in the same
    /// coordinate space; `nil` until the scroll view has reported its geometry.
    private var viewport: ClosedRange<CGFloat>?
    /// Height of the scroll content in the same coordinate space; `nil` until reported.
    private var contentHeight: CGFloat?

    func setVisible(_ id: String, _ visible: Bool) {
        if visible {
            visibleIds.insert(id)
        } else {
            visibleIds.remove(id)
        }
    }

    func setExtent(_ id: String, minY: CGFloat, maxY: CGFloat) {
        rowExtents[id] = minY...max(minY, maxY)
    }

    func setViewport(top: CGFloat, bottom: CGFloat, contentHeight: CGFloat? = nil) {
        viewport = top...max(top, bottom)
        if let contentHeight { self.contentHeight = contentHeight }
    }

    /// How far the bottom of the visible area is above the end of the content, from the last
    /// reported geometry; `nil` before the scroll view has reported it.
    var distanceFromBottom: CGFloat? {
        guard let viewport, let contentHeight else { return nil }
        return max(0, contentHeight - viewport.upperBound)
    }

    /// Last measured scroll content height in whole points; `nil` before geometry is reported.
    var measuredContentHeight: Int? {
        contentHeight.map { Int($0.rounded()) }
    }

    /// Whether the visible area overlaps the content at all; `nil` before geometry is known
    /// (or while the viewport has non-positive height).
    var viewportOverlapsContent: Bool? {
        guard let viewport, let contentHeight, contentHeight > 0, viewport.upperBound > viewport.lowerBound else {
            return nil
        }
        return !HCChatScrollPolicy.isStranded(
            visibleTop: viewport.lowerBound,
            visibleBottom: viewport.upperBound,
            contentHeight: contentHeight
        )
    }

    /// Whether `extent` lies within `[0, contentHeight]`.
    /// During `LazyVStack` layout/measurement passes, SwiftUI can emit an unplaced row extent
    /// beyond `contentHeight` (from an earlier estimated height). Such an extent cannot describe
    /// a placed row in the current content coordinate space.
    private func isExtentInContentBounds(_ extent: ClosedRange<CGFloat>) -> Bool {
        guard let contentHeight, contentHeight > 0 else { return true }
        return extent.upperBound > 0 && extent.lowerBound < contentHeight
    }

    /// Whether row `id` is materialized and at least partly inside the visible area. Uses the
    /// row's own extent when known and within `[0, contentHeight]`, so a stale visibility flag
    /// cannot vouch for an off-screen row while an unplaced `LazyVStack` extent beyond
    /// `contentHeight` cannot reject a row that `onScrollVisibilityChange` confirmed visible.
    func isOnScreen(_ id: String) -> Bool {
        guard visibleIds.contains(id) else { return false }
        if viewportOverlapsContent == false { return false }
        guard let viewport, let extent = rowExtents[id], isExtentInContentBounds(extent) else {
            return true
        }
        return extent.upperBound > viewport.lowerBound && extent.lowerBound < viewport.upperBound
    }

    /// Whether row `id` is materialized and positioned near the top of the visible area
    /// (matching `scrollTo(id, anchor: .top)`), or visible while the scroll view is already
    /// clamped at the bottom so the row cannot be scrolled any higher.
    func isAnchorAligned(_ id: String) -> Bool {
        guard visibleIds.contains(id),
              let viewport,
              viewport.upperBound > viewport.lowerBound,
              let extent = rowExtents[id],
              isExtentInContentBounds(extent)
        else {
            return false
        }
        guard extent.upperBound > viewport.lowerBound && extent.lowerBound < viewport.upperBound else {
            return false
        }
        let viewportHeight = viewport.upperBound - viewport.lowerBound
        let upperHalfLimit = viewport.lowerBound + viewportHeight * HCChatScrollPolicy.anchorUpperViewportFraction
        if extent.lowerBound >= viewport.lowerBound - HCChatScrollPolicy.anchorTopInsetTolerance
            && extent.lowerBound <= upperHalfLimit
        {
            return true
        }
        if let distanceFromBottom, distanceFromBottom <= HCChatScrollPolicy.followReArmThreshold {
            return true
        }
        return false
    }

    /// Whether any message row is currently on screen.
    /// Validates each visible id against `isOnScreen(_:)` so stale `onScrollVisibilityChange`
    /// flags from off-screen rows cannot mask a blank viewport.
    var hasVisibleRows: Bool {
        visibleIds.contains { isOnScreen($0) }
    }

    func reset() {
        visibleIds.removeAll()
        rowExtents.removeAll()
        viewport = nil
        contentHeight = nil
    }

    /// The row a returning visit should land on (with `scrollTo(id, anchor: .top)`), in the
    /// order of `ordered` — visibility callbacks arrive in whatever order SwiftUI materializes
    /// rows, so insertion order means nothing.
    ///
    /// Picks the first row whose top edge is inside the viewport. A row that merely peeks in at
    /// the top (or sits under a translucent bar) is skipped: restoring it with `.top` would
    /// scroll *up* by its hidden part, and every round trip would drift further up. The one
    /// exception is a tall row that fills most of the screen with its top already scrolled
    /// past — moving on to the next row would jump almost a screen down, so that row is kept
    /// and the visit lands on its start.
    func topVisibleId(in ordered: [ChatMessage]) -> String? {
        guard !visibleIds.isEmpty else { return nil }
        let visible = ordered.lazy.map(\.id).filter { self.visibleIds.contains($0) }
        guard let viewport else { return visible.first }

        let tolerance: CGFloat = 2
        var cutOff: String?
        var firstUnmeasured: String?
        for id in visible {
            guard let extent = rowExtents[id], isExtentInContentBounds(extent) else {
                if firstUnmeasured == nil { firstUnmeasured = id }
                continue
            }
            // Entirely above or below the visible area (e.g. under a bar or stale off-screen id).
            if extent.upperBound <= viewport.lowerBound + tolerance { continue }
            if extent.lowerBound >= viewport.upperBound - tolerance { continue }
            if extent.lowerBound >= viewport.lowerBound - tolerance {
                guard let cutOff else { return id }
                // The row above was cut off; prefer it when this one starts low on the screen.
                let half = viewport.lowerBound + (viewport.upperBound - viewport.lowerBound) / 2
                return extent.lowerBound <= half ? id : cutOff
            }
            if cutOff == nil { cutOff = id }
        }
        return cutOff ?? firstUnmeasured
    }
}
