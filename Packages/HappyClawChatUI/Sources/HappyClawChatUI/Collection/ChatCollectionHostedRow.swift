import SwiftUI

/// Root of a hosted collection-list row.
///
/// - **Row-scoped identity.** Every cell's `UIHostingConfiguration` has this same root type, so a
///   reused cell would update the previous row's view in place and keep its `@State` (a loaded
///   original image, a swipe-to-quote offset, copied and hover flags, an image's load phase).
///   `.id(rowID)` gives each row its own SwiftUI identity, as `ChatTableCellRoot` does on the Mac:
///   reconfiguring the same row keeps its state, showing another row starts fresh.
/// - **Environment.** Hands the row the chat page's environment (store, scene, palette, row
///   handlers): a `UIHostingConfiguration` inside a `UIViewRepresentable` does not inherit it. The
///   hosting cell's own accessibility state wins, so rows configured before assistive technology
///   (or a UI test) attached still publish their accessibility content.
public struct ChatCollectionHostedRow<Content: View>: View {
    public let rowID: ChatCollectionItemID
    public let environment: EnvironmentValues
    @ViewBuilder public let content: Content
    @Environment(\.accessibilityEnabled) private var accessibilityEnabled

    public init(rowID: ChatCollectionItemID, environment: EnvironmentValues, @ViewBuilder content: () -> Content) {
        self.rowID = rowID
        self.environment = environment
        self.content = content()
    }

    public var body: some View {
        content
            .id(rowID)
            .environment(\.self, environment)
            .environment(\.accessibilityEnabled, accessibilityEnabled)
    }
}

/// Pins a hosted row to `bounds.minY` while reporting only its natural height. Unlike
/// `.frame(maxHeight: .infinity, alignment: .top)`, this never inflates short cells to
/// `UICollectionView`'s 320 pt estimated row height during self-sizing, yet prevents a
/// growing streaming cell from briefly centering vertically and snapping back down.
public struct ChatTopAlignedRowLayout: Layout {
    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width
        guard let subview = subviews.first else {
            return CGSize(width: width ?? 0, height: 0)
        }
        let fitted = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width ?? fitted.width, height: fitted.height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.midX, y: bounds.minY),
            anchor: .top,
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }
}
