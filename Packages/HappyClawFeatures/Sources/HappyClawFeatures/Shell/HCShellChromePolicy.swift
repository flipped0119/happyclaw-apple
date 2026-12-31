import CoreGraphics
import Foundation
import SwiftUI
import HappyClawCore

/// Window structure of the iOS / iPadOS shell (the native Mac app has its own shell).
///
/// Any regular-width window (iPad full screen, landscape or portrait, 1/2 split on a 13" iPad,
/// a wide Stage Manager window, the iPad build on a Mac, an unfolded iPhone Duo, or a wide
/// landscape iPhone) converges on ONE unified `NavigationSplitView`:
/// - Left sidebar hosts lightweight primary section rows (Chat, Agents, Automations & Work Items,
///   Inbox), trackless Recent/Workspace list mode toggle, conversation feed, and a single bottom
///   account/settings row opening a native large Settings Sheet.
/// - Collapsing the sidebar (`columnVisibility == .detailOnly`) swaps in a mutually exclusive
///   56pt leading icon rail (`CollapsedLeadingSectionRail`); expanding hides the rail completely.
///
/// Any compact-width window (iPhone portrait, folded Duo, 1/3 split, iPad Slide Over, narrow
/// Stage Manager window) keeps the system `TabView` with its bottom tab bar.
enum HCShellChromePolicy: Equatable, Sendable {
    static func == (lhs: Self, rhs: Self) -> Bool { switch lhs {} }

    enum Navigation: Equatable, Sendable {
        /// System `TabView` (bottom tab bar).
        case tabView
        /// One unified `NavigationSplitView` (no bottom tab bar or 4-icon footer strip).
        case sectionShell
    }

    /// Width of the mutually exclusive collapsed leading icon rail when the regular sidebar is hidden.
    static let collapsedLeadingRailWidth: CGFloat = 56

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

    /// Mutually exclusive 56pt collapsed leading icon rail: visible ONLY when regular width AND
    /// the split view sidebar is explicitly collapsed (`.detailOnly`). Never shown beside an
    /// expanded sidebar.
    static func showsCollapsedLeadingRail(
        isRegularWidth: Bool,
        splitVisibility: NavigationSplitViewVisibility,
        hasConfiguredVisibility: Bool
    ) -> Bool {
        guard isRegularWidth, hasConfiguredVisibility else { return false }
        return splitVisibility == .detailOnly
    }

    /// Detail section displayed beside the unified regular sidebar.
    /// Opening `.platform` (Settings) presents a native large sheet over `lastDetailSection`
    /// so the active conversation, scroll position, and composer draft remain untouched underneath.
    static func regularDetailSection(for tab: AppTab, lastDetailSection: AppTab) -> AppTab {
        switch section(for: tab) {
        case .chat, .workspaces: .chat
        case .agents: .agents
        case .automations: .automations
        case .platform:
            switch section(for: lastDetailSection) {
            case .agents: .agents
            case .automations: .automations
            default: .chat
            }
        }
    }

    struct RegularTabReconciliation: Equatable, Sendable {
        let nextSelectedTab: AppTab
        let nextLastDetailSection: AppTab
        let nextSettingsSheetPresented: Bool
    }

    /// Reconciles programmatic `scene.selectedTab` transitions inside the unified regular split
    /// shell without immediately dismissing the Settings Sheet on the self-redirect back from
    /// `.platform` to `lastDetailSection`.
    static func reconcileRegularTabChange(
        from oldTab: AppTab,
        to newTab: AppTab,
        lastDetailSection: AppTab,
        settingsSheetPresented: Bool
    ) -> RegularTabReconciliation {
        let normalizedOld = section(for: oldTab)
        let normalizedNew = section(for: newTab)
        let normalizedLast = regularDetailSection(for: lastDetailSection, lastDetailSection: .chat)

        if normalizedNew == .platform {
            return RegularTabReconciliation(
                nextSelectedTab: normalizedLast,
                nextLastDetailSection: normalizedLast,
                nextSettingsSheetPresented: true
            )
        }
        if normalizedOld == .platform && normalizedNew == normalizedLast {
            // Self-redirect after presenting the Settings Sheet: keep the sheet open.
            return RegularTabReconciliation(
                nextSelectedTab: normalizedNew,
                nextLastDetailSection: normalizedLast,
                nextSettingsSheetPresented: settingsSheetPresented
            )
        }
        return RegularTabReconciliation(
            nextSelectedTab: normalizedNew,
            nextLastDetailSection: normalizedNew,
            nextSettingsSheetPresented: false
        )
    }

    /// Sections offered by the compact `TabView` and keyboard shortcuts, in tab order.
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

    /// Conversation list column. The top bar keeps only the system sidebar toggle and pinned new
    /// conversation button; avatar & settings live in the bottom row. 320pt leaves an 11" iPad
    /// portrait (834pt) a 514pt detail column; narrower regular containers (<800pt) tighten to 280pt.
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

    /// Height of a section switcher row/button: 44pt for touch, 32pt with a pointer (iPad build on a Mac).
    static func sectionButtonMinHeight(isiPadOnMac: Bool) -> CGFloat { isiPadOnMac ? 32 : 44 }

    /// Widest the centred scope title may get in the iPhone bar: avatar on the left, up to three
    /// 44pt buttons on the right; the title keeps clear of both.
    static let compactScopeTitleMaxWidth: CGFloat = 130
}
