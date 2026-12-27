#if canImport(UIKit)
import UIKit

/// Synchronous UIKit view-hierarchy checks used by chat gesture recognizers so scroll containers
/// keep uncontested priority without waiting for SwiftUI `PreferenceKey` or geometry round-trips.
@MainActor
public enum HCScrollGestureHierarchy {
    /// Whether `scrollView` is enabled and has horizontal overflow wider than its viewport.
    /// Areas whose content fits (such as short code blocks or narrow tables) return `false` so
    /// swipe-to-quote still engages on them.
    public static func isHorizontallyScrollable(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.isScrollEnabled else { return false }
        let viewportWidth = scrollView.bounds.width
        guard viewportWidth > 0, viewportWidth.isFinite else { return false }
        let insets = scrollView.adjustedContentInset
        let contentWidth = scrollView.contentSize.width + insets.left + insets.right
        guard contentWidth.isFinite else { return false }
        return HCSwipeToQuoteSpace.scrolls(contentWidth: contentWidth, viewportWidth: viewportWidth)
    }

    /// Walks from `touchView` upward toward `hostView` (exclusive) and returns `true` if any
    /// nested `UIScrollView` inside the row can scroll horizontally.
    public static func containsNestedHorizontalScroller(from touchView: UIView?, stoppingAt hostView: UIView?) -> Bool {
        var node = touchView
        while let current = node {
            if let hostView, current === hostView { break }
            if let scrollView = current as? UIScrollView, isHorizontallyScrollable(scrollView) {
                return true
            }
            node = current.superview
        }
        return false
    }

    /// Whether `scrollView` is actively dragging or coasting from a fling.
    public static func isActivelyScrolling(_ scrollView: UIScrollView) -> Bool {
        if scrollView.isDecelerating || scrollView.isDragging { return true }
        let panState = scrollView.panGestureRecognizer.state
        return panState == .began || panState == .changed
    }

    /// Walks from `view` upward through all ancestor views and returns `true` if any enclosing
    /// `UIScrollView` (such as `ChatMessageCollectionView` or a nested horizontal scroller) is
    /// currently dragging or decelerating.
    public static func hasActiveAncestorScroll(from view: UIView?) -> Bool {
        var node = view
        while let current = node {
            if let scrollView = current as? UIScrollView, isActivelyScrolling(scrollView) {
                return true
            }
            node = current.superview
        }
        return false
    }
}
#endif
