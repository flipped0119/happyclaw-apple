import CoreGraphics
import Foundation
import HappyClawCore

/// The iPad build running on a Mac ("Designed for iPad"): denser sidebar rows and a wider column.
/// The window structure (section shell instead of the TabView) is shared with every regular-width
/// iPad window and lives in `HCShellChromePolicy`.
enum HCiPadOnMacChromePolicy {
    /// Lets the iPad simulator preview this layout (UI tests, screenshots).
    static let launchArgument = "--hc-ipad-on-mac"

    static let isActive: Bool = resolve(
        isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac,
        arguments: ProcessInfo.processInfo.arguments
    )

    static func resolve(isiOSAppOnMac: Bool, arguments: [String]) -> Bool {
        isiOSAppOnMac || arguments.contains(launchArgument)
    }

    /// Horizontal content margin of the card list. The sidebar is narrow, so the Mac case keeps a
    /// smaller gutter than the 16pt card inset and ignores the wide-window card cap.
    static func cardListSideMargin(isActive: Bool, listWidth: CGFloat) -> CGFloat {
        isActive ? 10 : SessionCardMetrics.sideMargin(forListWidth: listWidth)
    }

    /// Row layout in the card feed.
    struct RowStyle: Equatable {
        /// The live status takes the time slot on the first line (plain coloured text, no
        /// capsule), so the status dot and a 运行中 pill no longer repeat each other and the
        /// preview keeps the whole second line.
        let statusReplacesTime: Bool
        let verticalInset: CGFloat
    }

    static func rowStyle(isActive: Bool) -> RowStyle {
        isActive
            ? RowStyle(statusReplacesTime: true, verticalInset: 10)
            : RowStyle(statusReplacesTime: false, verticalInset: 12)
    }
}
