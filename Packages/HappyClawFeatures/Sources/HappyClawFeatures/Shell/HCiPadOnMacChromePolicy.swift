import CoreGraphics
import Foundation
import HappyClawCore

/// The iPad build running on a Mac ("Designed for iPad"). The window already has a Mac title bar,
/// so the iPad top tab bar and the roomy card rows stack too much chrome and leave the split-view
/// sidebar cramped. Only this case changes; real iPads and the native Mac shell are untouched.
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

    /// In a regular-width window the system TabView (and its top tab bar row, which
    /// `toolbarVisibility` cannot hide on iPadOS) is replaced by `IPadOnMacSectionShell`; the chat
    /// sidebar footer and a bottom bar switch sections instead (⌘1–⌘4 still work from the menu bar).
    static func usesSectionShell(isActive: Bool, isRegularWidth: Bool) -> Bool {
        isActive && isRegularWidth
    }

    /// Sections offered by the section bar, in tab order.
    static let sectionTabs: [AppTab] = [.chat, .agents, .automations, .platform]

    /// Section showing a tab; the legacy workspaces tab lives inside chat.
    static func section(for tab: AppTab) -> AppTab {
        tab == .workspaces ? .chat : tab
    }

    struct ColumnWidth: Equatable {
        let min: CGFloat
        let ideal: CGFloat
        let max: CGFloat
    }

    static func sidebarColumnWidth(isActive: Bool) -> ColumnWidth {
        isActive ? ColumnWidth(min: 280, ideal: 340, max: 440) : ColumnWidth(min: 240, ideal: 280, max: 360)
    }

    /// Horizontal content margin of the card list. The sidebar is narrow, so the Mac case keeps a
    /// smaller gutter than the 16pt card inset and ignores the wide-window card cap.
    static func cardListSideMargin(isActive: Bool, listWidth: CGFloat) -> CGFloat {
        isActive ? 10 : SessionCardMetrics.sideMargin(forListWidth: listWidth)
    }

    /// Widest the scope title menu may get in the sidebar bar.
    static func scopeTitleMaxWidth(isActive: Bool, isRegularWidth: Bool) -> CGFloat {
        // Phone bar: avatar on the left, three 44pt buttons on the right; the centred title keeps
        // clear of both (a long workspace name ran under the trailing group).
        guard isRegularWidth else { return 130 }
        return isActive ? 150 : 84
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
