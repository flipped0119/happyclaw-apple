import Foundation

/// Which conversation-list actions sit in the navigation bar and which live in a menu (the "更多" button on iPhone/iPad, the title menu on Mac).
///
/// The bar keeps only the primary action (new conversation) and the inbox while it has pending
/// items; every secondary action (command palette, workspace files, layout toggle, new workspace)
/// sits inside the title scope menu so the title and bar buttons stay on one single line.
/// Nothing is dropped: the bar and the menu together always cover every action exactly once.
///
/// The view renders `barItems` and `menuSections` as given, so this type is the single source of
/// truth for what appears where and in which order.
public struct HCConversationListToolbarLayout: Equatable, Sendable {
    public enum Action: String, CaseIterable, Sendable {
        case inbox
        case commandPalette
        case workspaceFiles
        case layoutToggle
        case newWorkspace
        case newSession
    }

    /// One slot in the navigation bar: a direct action button.
    public enum BarItem: Hashable, Sendable {
        case action(Action)
    }

    /// Where the scope title ("全部 13 ▾" / workspace name) goes.
    public enum ScopeTitlePlacement: Equatable, Sendable {
        /// Centred in the navigation bar (iPhone): the bar spans the screen, so the title fits.
        case principal
        /// A leading row under the bar that spans the iPad sidebar column. The bar
        /// there is ~280pt and also holds the avatar, 更多, new conversation and the sidebar
        /// toggle, so a principal title was squeezed to an ellipsis next to the 更多 ellipsis.
        case sidebarHeader
    }

    /// Bar slots, left to right: the inbox while it has pending items (iPhone only; in the iPad
    /// sidebar it stays in the menu), then new conversation.
    public let barItems: [BarItem]
    /// Groups inside that menu, top to bottom; the view puts a divider between groups.
    public let menuSections: [[Action]]
    public let scopeTitlePlacement: ScopeTitlePlacement

    /// The 更多 button carries the pending-inbox badge because the inbox sits in its menu.
    public let badgesOverflowButton: Bool

    public init(pendingInboxCount: Int, isSidebarColumn: Bool = false, omitsNewSession: Bool = false) {
        scopeTitlePlacement = isSidebarColumn ? .sidebarHeader : .principal
        // The sidebar bar shares ~300pt with the split view's toggle; a fourth trailing button
        // sends new conversation into the system overflow ("•••"), so the inbox stays in 更多
        // there and badges it (the section bar's 设置 also shows the count).
        let inboxInBar = pendingInboxCount > 0 && !isSidebarColumn
        badgesOverflowButton = pendingInboxCount > 0 && isSidebarColumn
        barItems = (inboxInBar ? [.action(.inbox)] : []) + (omitsNewSession ? [] : [.action(.newSession)])
        menuSections = [
            (inboxInBar ? [] : [.inbox]) + [.commandPalette, .workspaceFiles, .layoutToggle],
            [.newWorkspace],
        ]
    }

    /// Actions shown directly in the bar, in order.
    public var barActions: [Action] {
        barItems.compactMap { item in
            if case let .action(action) = item { return action }
            return nil
        }
    }

    /// Actions inside the "⋯" menu, in order.
    public var overflowActions: [Action] { menuSections.flatMap { $0 } }

    public var showsInboxInBar: Bool { barActions.contains(.inbox) }
}
