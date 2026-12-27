import SwiftUI

public enum HCSwipeToQuoteSpace {
    /// Whether a horizontal scroller with this content and viewport width can scroll (half a
    /// point of rounding is not scrolling).
    public static func scrolls(contentWidth: CGFloat, viewportWidth: CGFloat) -> Bool {
        contentWidth > viewportWidth + 0.5
    }
}

extension View {
    /// Marks a horizontal `ScrollView` as an area swipe-to-quote must not take drags from.
    /// On UIKit, `HCSwipeToQuotePan` inspects nested horizontally scrollable `UIScrollView`s
    /// synchronously at touch-down (`HCScrollGestureHierarchy`), avoiding per-row `GeometryReader`
    /// and `PreferenceKey` rebuilds while scrolling.
    public func hcExcludedFromSwipeToQuote() -> some View {
        self
    }
}
