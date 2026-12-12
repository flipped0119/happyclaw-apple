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
struct ChatCollectionHostedRow<Content: View>: View {
    let rowID: ChatCollectionItemID
    let environment: EnvironmentValues
    @ViewBuilder let content: Content
    @Environment(\.accessibilityEnabled) private var accessibilityEnabled

    var body: some View {
        content
            .id(rowID)
            .environment(\.self, environment)
            .environment(\.accessibilityEnabled, accessibilityEnabled)
    }
}
