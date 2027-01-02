import CoreGraphics
import SwiftUI

/// The reading column every row of the collection list is laid out in.
public struct ChatCollectionColumn: Equatable, Sendable {
    public var horizontalPadding: CGFloat
    public var contentMaxWidth: CGFloat
    public var leadingPadding: CGFloat
    public var trailingPadding: CGFloat

    public init(
        horizontalPadding: CGFloat,
        contentMaxWidth: CGFloat,
        leadingPadding: CGFloat? = nil,
        trailingPadding: CGFloat? = nil
    ) {
        self.horizontalPadding = horizontalPadding
        self.contentMaxWidth = contentMaxWidth
        self.leadingPadding = leadingPadding ?? horizontalPadding
        self.trailingPadding = trailingPadding ?? horizontalPadding
    }
}

/// Inputs every hosted row depends on besides its own content: a change reconfigures all
/// visible rows (column width, theme, contrast, text size and weight, layout direction).
public struct ChatCollectionAppearance: Equatable {
    public var column: ChatCollectionColumn
    public var environment: ChatRowEnvironmentFingerprint

    public init(column: ChatCollectionColumn, environment: EnvironmentValues) {
        self.column = column
        self.environment = ChatRowEnvironmentFingerprint(environment)
    }
}
