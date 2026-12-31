import CoreGraphics
import Foundation
import HappyClawCore

/// Window structure of the iOS / iPadOS shell (the native Mac app has its own shell).
///
/// Any regular-width window (iPad full screen, landscape or portrait, 1/2 split on a 13" iPad,
/// a wide Stage Manager window, the iPad build on a Mac, an unfolded iPhone Duo, or a wide
/// landscape iPhone) shows one `NavigationSplitView`: the conversation list is its sidebar, and
/// a section switcher in the sidebar footer (bottom bar on the other sections, ⌘1–⌘4 from the
/// menu) changes section. The system `TabView(.sidebarAdaptable)` would add a floating top tab
/// bar with its own sidebar toggle above the split view's, so two sidebar toggles and two
/// navigation layers stacked on one screen, with the detail title squeezed under the tab bar
/// (#300). HIG Tab bars: "To present a sidebar without the option to convert it to a tab bar,
/// use a navigation split view instead of a tab view."
///
/// Any compact-width window (iPhone portrait, folded Duo, 1/3 split, iPad Slide Over, narrow
/// Stage Manager window) keeps the system `TabView` with its bottom tab bar.
enum HCShellChromePolicy: Equatable, Sendable {
    static func == (lhs: Self, rhs: Self) -> Bool { switch lhs {} }

    enum Navigation: Equatable, Sendable {
        /// System `TabView` (bottom tab bar).
        case tabView
        /// One `NavigationSplitView` with the section switcher.
        case sectionShell
    }

    static func navigation(isRegularWidth: Bool) -> Navigation {
        isRegularWidth ? .sectionShell : .tabView
    }

    static func usesSectionShell(isRegularWidth: Bool) -> Bool {
        navigation(isRegularWidth: isRegularWidth) == .sectionShell
    }

    static func showsSidebarSectionBar(
        usesSectionShell: Bool,
        hidesChatTabBar: Bool
    ) -> Bool {
        usesSectionShell || hidesChatTabBar
    }

    /// Sections offered by the section switcher, in tab order.
    static let sectionTabs: [AppTab] = [.chat, .agents, .automations, .platform]

    /// Sections rendered in sidebar chrome. When the Duo trailing action rail owns Settings
    /// (`.platform`), omit `.platform` from the sidebar footer / collapsed rail while keeping
    /// Chat, Agents, and Automations 1-tap reachable.
    static func sectionTabs(omitsPlatformForTrailingRail: Bool) -> [AppTab] {
        omitsPlatformForTrailingRail ? sectionTabs.filter { $0 != .platform } : sectionTabs
    }

    /// Section showing a tab; the legacy workspaces tab lives inside chat.
    static func section(for tab: AppTab) -> AppTab {
        tab == .workspaces ? .chat : tab
    }

    struct ColumnWidth: Equatable, Sendable {
        let min: CGFloat
        let ideal: CGFloat
        let max: CGFloat
    }

    /// Regular windows narrower than this (e.g. unfolded Duo portrait or narrow Stage Manager)
    /// tighten the sidebar column so the detail column keeps comfortable reading room.
    static let compactSidebarContainerWidthThreshold: CGFloat = 800

    /// Conversation list column. Its bar holds only the avatar, 更多, new conversation and the
    /// split view's sidebar toggle; the scope title has its own row below, so the column only has
    /// to fit the cards. 320pt leaves an 11" iPad in portrait (834pt) a 514pt detail column;
    /// narrower regular containers (<800pt) tighten to 280pt ideal.
    static func sidebarColumnWidth(isiPadOnMac: Bool, containerWidth: CGFloat? = nil) -> ColumnWidth {
        if isiPadOnMac { return ColumnWidth(min: 280, ideal: 340, max: 440) }
        if let containerWidth, containerWidth.isFinite, containerWidth > 0,
           containerWidth < compactSidebarContainerWidthThreshold {
            return ColumnWidth(min: 240, ideal: 280, max: 360)
        }
        return ColumnWidth(min: 260, ideal: 320, max: 400)
    }

    /// The conversation list sits in a split view's sidebar column (no compact `NavigationStack`).
    /// Driven purely by the container (`!inCompactStack`), never by `userInterfaceIdiom`.
    static func isSidebarColumn(inCompactStack: Bool) -> Bool {
        !inCompactStack
    }

    /// A detail column sits beside the list (any split view).
    static func hasDetailColumn(inCompactStack: Bool) -> Bool { !inCompactStack }

    /// The agent to show: the remembered one while it still exists, else the first (nil when
    /// there are none). The selection outlives the view, so the agent may have been deleted since.
    static func resolvedAgentSelection(remembered: String?, available: [String]) -> String? {
        if let remembered, available.contains(remembered) { return remembered }
        return available.first
    }

    /// Height of a section switcher button: 44pt for touch, 32pt with a pointer (iPad build on a Mac).
    static func sectionButtonMinHeight(isiPadOnMac: Bool) -> CGFloat { isiPadOnMac ? 32 : 44 }

    /// Widest the centred scope title may get in the iPhone bar: avatar on the left, up to three
    /// 44pt buttons on the right; the title keeps clear of both.
    static let compactScopeTitleMaxWidth: CGFloat = 130
}
