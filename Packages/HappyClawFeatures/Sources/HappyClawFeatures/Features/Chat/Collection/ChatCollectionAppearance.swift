import CoreGraphics
import SwiftUI

/// The reading column every row of the collection list is laid out in.
struct ChatCollectionColumn: Equatable {
    var horizontalPadding: CGFloat
    var contentMaxWidth: CGFloat
}

/// Inputs every hosted row depends on besides its own content: a change reconfigures all
/// visible rows (column width, theme, contrast, text size and weight, layout direction).
struct ChatCollectionAppearance: Equatable {
    var column: ChatCollectionColumn
    var environment: ChatRowEnvironmentFingerprint

    init(column: ChatCollectionColumn, environment: EnvironmentValues) {
        self.column = column
        self.environment = ChatRowEnvironmentFingerprint(environment)
    }
}
