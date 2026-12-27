import SwiftUI

/// Areas of a message row that scroll sideways themselves (tables, unwrapped code, formulas,
/// Mermaid source). A drag that starts in one belongs to that scroll view: swipe-to-quote stays
/// out of it, so scrolling a table left no longer quotes the message. An area whose content fits
/// (nothing to scroll) is not excluded: swiping on a short code block still quotes.
public struct HCSwipeToQuoteExclusionKey: PreferenceKey {
    public static let defaultValue: [CGRect] = []

    public static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

public enum HCSwipeToQuoteSpace {
    /// The row's own coordinate space (set by the swipe-to-quote modifier).
    public static var space: NamedCoordinateSpace { .named("hcSwipeToQuoteRow") }

    /// Whether a horizontal scroller with this content and viewport width can scroll (half a
    /// point of rounding is not scrolling).
    public static func scrolls(contentWidth: CGFloat, viewportWidth: CGFloat) -> Bool {
        contentWidth > viewportWidth + 0.5
    }
}

extension View {
    /// Marks this horizontal `ScrollView` as an area swipe-to-quote must not take drags from.
    public func hcExcludedFromSwipeToQuote() -> some View {
        modifier(HCSwipeToQuoteExclusion())
    }
}

private struct HCSwipeToQuoteExclusion: ViewModifier {
    @State private var scrolls = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) {
                HCSwipeToQuoteSpace.scrolls(contentWidth: $0.contentSize.width, viewportWidth: $0.containerSize.width)
            } action: { _, now in
                scrolls = now
            }
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: HCSwipeToQuoteExclusionKey.self,
                        value: scrolls ? [proxy.frame(in: HCSwipeToQuoteSpace.space)] : []
                    )
                }
            }
    }
}
