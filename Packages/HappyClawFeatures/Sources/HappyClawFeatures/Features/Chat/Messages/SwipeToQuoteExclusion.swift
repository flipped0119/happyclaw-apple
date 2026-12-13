import SwiftUI

/// Areas of a message row that scroll sideways themselves (tables, unwrapped code, formulas,
/// Mermaid source). A drag that starts in one belongs to that scroll view: swipe-to-quote stays
/// out of it, so scrolling a table left no longer quotes the message.
struct HCSwipeToQuoteExclusionKey: PreferenceKey {
    static let defaultValue: [CGRect] = []

    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

enum HCSwipeToQuoteSpace {
    /// The row's own coordinate space (set by the swipe-to-quote modifier).
    static let name = "hcSwipeToQuoteRow"
}

extension View {
    /// Marks this view as a sideways-scrolling area swipe-to-quote must not take drags from.
    func hcExcludedFromSwipeToQuote() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: HCSwipeToQuoteExclusionKey.self,
                    value: [proxy.frame(in: .named(HCSwipeToQuoteSpace.name))]
                )
            }
        }
    }
}
