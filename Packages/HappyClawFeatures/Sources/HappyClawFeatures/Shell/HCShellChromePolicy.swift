import CoreGraphics
import Foundation
import SwiftUI
import HappyClawCore

/// Window structure of the iOS / iPadOS shell (the native Mac app has its own shell).
///
/// Any regular-width window (`horizontalSizeClass == .regular` and measured width >= 600pt:
/// iPad full screen, landscape or portrait, 1/2 split on a 13" iPad, a wide Stage Manager window,
/// the iPad build on a Mac, an unfolded iPhone Duo, or a wide landscape iPhone) converges on ONE
/// unified `NavigationSplitView`:
/// - Left sidebar hosts the conversation feed and bottom controls (section menu + account/settings).
/// - Collapsing the sidebar (`columnVisibility == .detailOnly`) gives 100% of the canvas back to
///   the detail column with zero 56pt leading rail, keeping only the native top-leading sidebar
///   toggle button and leading-edge swipe-to-expand gesture (FLP-498).
///
/// Any compact-width window (iPhone portrait, folded Duo including 466×678 fold transients,
/// 1/3 split, iPad Slide Over, narrow Stage Manager window) keeps the system `TabView`.
enum HCShellChromePolicy: Equatable, Sendable {
    static func == (lhs: Self, rhs: Self) -> Bool { switch lhs {} }

    enum Navigation: Equatable, Sendable {
        /// System `TabView` (bottom tab bar).
        case tabView
        /// One unified `NavigationSplitView` (no bottom tab bar or 4-icon footer strip).
        case sectionShell
    }

    /// Layout mode for `PlatformHubView` (Settings): embedded sheets never mount `NavigationSplitView`
    /// so UIKit cannot enter `_UISplitViewControllerAdaptiveImpl._solveLayout` inside sheet/narrow measurement (FLP-499).
    enum PlatformHubLayoutMode: Equatable, Sendable {
        case singleStack
        case sheetCustomTwoColumn
        case splitView
    }

    /// Minimum measured window width (pt) required before mounting the regular `NavigationSplitView`
    /// shell. Prevents iPhone Duo fold transients (e.g. `466×678pt` where `horizontalSizeClass` lags
    /// one frame at `.regular`) from feeding a narrow width into `UISplitViewController` (FLP-499).
    static let minSectionShellWindowWidth: CGFloat = 600

    /// Minimum measured container width (pt) required before showing two-column layouts inside
    /// `PlatformHubView` / `AgentsFeatureView` (FLP-499).
    static let minEmbeddedTwoColumnWidth: CGFloat = 640

    /// Leading sidebar column width (pt) for the lightweight custom two-column Settings Sheet (FLP-499).
    static let sheetTwoColumnSidebarWidth: CGFloat = 288

    /// Width of the collapsed leading rail when the regular sidebar is hidden (`0pt`: the legacy
    /// 56pt collapsed icon rail was removed in FLP-498 to eliminate dual-column sandwich chrome).
    static let collapsedLeadingRailWidth: CGFloat = 0

    static func navigation(isRegularWidth: Bool, containerWidth: CGFloat? = nil) -> Navigation {
        guard isRegularWidth else { return .tabView }
        if let containerWidth {
            // FLP-499: fail closed until a finite measured width `>= 600pt` is known, so a 466×678
            // Duo launch or shell reconstruction with a stale `.regular` trait can never mount
            // `UISplitViewController` before geometry arrives.
            guard containerWidth.isFinite, containerWidth >= minSectionShellWindowWidth else {
                return .tabView
            }
        }
        return .sectionShell
    }

    static func usesSectionShell(isRegularWidth: Bool, containerWidth: CGFloat? = nil) -> Bool {
        navigation(isRegularWidth: isRegularWidth, containerWidth: containerWidth) == .sectionShell
    }

    /// Result of translating regular-shell pushed chat work-item routes (`chatDetailPath`) into
    /// compact-shell sheet presentation (`presentedWorkItemDetailID`) and back across posture changes (FLP-495).
    struct ChatWorkItemRouteTransition: Equatable, Sendable {
        let chatDetailPath: [HCRegularChatDetailRoute]
        let presentedWorkItemDetailID: String?
    }

    static func transitionChatWorkItemRoute(
        toRegular: Bool,
        activeSection: AppTab,
        chatDetailPath: [HCRegularChatDetailRoute],
        presentedWorkItemDetailID: String?
    ) -> ChatWorkItemRouteTransition {
        let isChatActive = section(for: activeSection) == .chat
        if toRegular {
            // Only promote a root work-item sheet into `chatDetailPath` when Chat is the active
            // section; otherwise preserve `presentedWorkItemDetailID` so work-item notifications
            // opened over Agents/Automations/Settings never vanish into a hidden Chat stack (FLP-495).
            if isChatActive,
               let workItemID = presentedWorkItemDetailID,
               chatDetailPath.isEmpty {
                return ChatWorkItemRouteTransition(
                    chatDetailPath: [.workItem(id: workItemID)],
                    presentedWorkItemDetailID: nil
                )
            }
            return ChatWorkItemRouteTransition(
                chatDetailPath: chatDetailPath,
                presentedWorkItemDetailID: presentedWorkItemDetailID
            )
        }
        // Folding to compact: preserve any already-visible foreground work-item sheet (e.g. a
        // notification opened over Agents/Automations) instead of overwriting it with a hidden
        // Chat stack entry, and only promote a Chat work-item push while Chat is active.
        if let foregroundSheetID = presentedWorkItemDetailID {
            return ChatWorkItemRouteTransition(
                chatDetailPath: [],
                presentedWorkItemDetailID: foregroundSheetID
            )
        }
        if isChatActive, case let .workItem(workItemID)? = chatDetailPath.last {
            return ChatWorkItemRouteTransition(
                chatDetailPath: [],
                presentedWorkItemDetailID: workItemID
            )
        }
        return ChatWorkItemRouteTransition(
            chatDetailPath: [],
            presentedWorkItemDetailID: nil
        )
    }

    /// True when the active regular-shell detail section has pushed a secondary destination onto
    /// its `NavigationStack`, placing a native Back button in the top-leading toolbar area.
    static func hasActiveRegularDetailPush(
        activeDetailSection: AppTab,
        chatDetailDepth: Int,
        agentsDetailDepth: Int,
        automationsDetailDepth: Int
    ) -> Bool {
        switch section(for: activeDetailSection) {
        case .chat, .workspaces, .platform:
            return chatDetailDepth > 0
        case .agents:
            return agentsDetailDepth > 0
        case .automations:
            return automationsDetailDepth > 0
        }
    }

    /// Hides the floating top-leading `≡` expand button while a pushed detail view is showing its
    /// native Back button so the overlay never intercepts Back taps (FLP-498).
    static func showsCollapsedSidebarExpandButton(
        isSidebarCollapsed: Bool,
        activeDetailSection: AppTab,
        chatDetailDepth: Int,
        agentsDetailDepth: Int,
        automationsDetailDepth: Int
    ) -> Bool {
        guard isSidebarCollapsed else { return false }
        return !hasActiveRegularDetailPush(
            activeDetailSection: activeDetailSection,
            chatDetailDepth: chatDetailDepth,
            agentsDetailDepth: agentsDetailDepth,
            automationsDetailDepth: automationsDetailDepth
        )
    }

    /// Synchronizes `selectedPlatformDestination` when the user navigates inside a single-column
    /// `PlatformHubView` stack so popping back to the Settings root clears any stale split selection
    /// and reopening a narrow Settings sheet never resurrects a dismissed page.
    static func syncedPlatformSelectionForSingleStackPath(_ path: [PlatformDestination]) -> PlatformDestination {
        path.first ?? .appearance
    }

    /// Resolves whether `PlatformHubView`'s measured container width has settled into two-column (`true`),
    /// single-column (`false`), or is still awaiting its initial UIKit geometry pass (`nil`).
    static func resolvedPlatformTwoColumnState(
        isEmbeddedInSheet: Bool,
        isRegularWidth: Bool,
        measuredWidth: CGFloat
    ) -> Bool? {
        guard measuredWidth.isFinite, measuredWidth > 0 else { return nil }
        return platformHubLayoutMode(
            isEmbeddedInSheet: isEmbeddedInSheet,
            isRegularWidth: isRegularWidth,
            containerWidth: measuredWidth
        ) != .singleStack
    }

    /// Resolves `PlatformHubView`'s layout container:
    /// - Embedded in a Sheet: NEVER uses `NavigationSplitView`. Uses lightweight two-column `HStack`
    ///   when measured width `>= 640pt`, otherwise single-column `NavigationStack`.
    /// - Standalone (non-sheet): uses `NavigationSplitView` only when regular width AND measured width `>= 640pt`.
    static func platformHubLayoutMode(
        isEmbeddedInSheet: Bool,
        isRegularWidth: Bool,
        containerWidth: CGFloat
    ) -> PlatformHubLayoutMode {
        let hasWideContainer = containerWidth.isFinite && containerWidth >= minEmbeddedTwoColumnWidth
        if isEmbeddedInSheet {
            return hasWideContainer ? .sheetCustomTwoColumn : .singleStack
        }
        return (isRegularWidth && hasWideContainer) ? .splitView : .singleStack
    }

    /// Resolves whether `AgentsFeatureView` must force single-column `NavigationStack`
    /// (true when `forbidsSplitView` is enabled on UIKit, embedded in the unified shell,
    /// compact width, or measured width `< 640pt`).
    static func agentsUsesSingleStack(
        isRegularWidth: Bool,
        embeddedInUnifiedSplit: Bool,
        containerWidth: CGFloat,
        forbidsSplitView: Bool = false
    ) -> Bool {
        if forbidsSplitView || embeddedInUnifiedSplit || !isRegularWidth { return true }
        guard containerWidth.isFinite else { return true }
        return containerWidth < minEmbeddedTwoColumnWidth
    }

    static func showsSidebarSectionBar(
        usesSectionShell: Bool,
        hidesChatTabBar: Bool
    ) -> Bool {
        usesSectionShell || hidesChatTabBar
    }

    /// The legacy 56pt collapsed leading rail is permanently disabled (FLP-498): collapsing the
    /// sidebar always returns 100% width to the detail canvas with only the native sidebar toggle.
    static func showsCollapsedLeadingRail(
        isRegularWidth: Bool,
        splitVisibility: NavigationSplitViewVisibility,
        hasConfiguredVisibility: Bool
    ) -> Bool {
        _ = (isRegularWidth, splitVisibility, hasConfiguredVisibility)
        return false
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

    /// Resolves a single fixed sidebar column width for UIKit `NavigationSplitView`.
    ///
    /// On iOS 27.3.1 iPhone Duo fold transitions (`951×669 -> 466×678`), UIKit invokes
    /// `UISplitViewController.viewWillTransitionToSize:` synchronously before SwiftUI can swap out
    /// the split shell; passing `(min:ideal:max:)` sends `_UISplitViewControllerAdaptiveImpl._solveLayout`
    /// into a 4 GB allocation loop (FLP-499). UIKit therefore always uses a single finite fixed width.
    static func fixedUIKitSidebarColumnWidth(
        sidebarWidth: ColumnWidth,
        containerWidth: CGFloat? = nil,
        interactiveWidth: CGFloat? = nil
    ) -> CGFloat {
        if let interactiveWidth, interactiveWidth.isFinite, interactiveWidth > 0 {
            return min(max(interactiveWidth.rounded(), sidebarWidth.min), sidebarWidth.max)
        }
        if let containerWidth, containerWidth.isFinite, containerWidth > 0, containerWidth < 1000 {
            // Unfolded Duo portrait (<800pt -> 280pt) and unfolded Duo landscape (951pt -> 300pt).
            let compactRegularIdeal: CGFloat = containerWidth < compactSidebarContainerWidthThreshold ? 280 : 300
            return min(max(compactRegularIdeal, sidebarWidth.min), sidebarWidth.max)
        }
        return sidebarWidth.ideal
    }

    /// Fixed sidebar column width (pt) for secondary UIKit `NavigationSplitView` hosts (`PlatformHubView`,
    /// `AgentsFeatureView`) so they never pass a `(min:ideal:max:)` range to UIKit's adaptive solver (FLP-499).
    static let fixedUIKitSecondarySplitColumnWidth: CGFloat = 300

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
