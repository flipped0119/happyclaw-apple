import Foundation

/// Which conversation-list actions sit in the navigation bar and which go into the "⋯" menu.
///
/// The bar keeps the primary action (new conversation) and the inbox only while it has pending
/// items, as the Claude / ChatGPT iOS apps do; every other action stays one tap away in "⋯".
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

    /// One slot in the navigation bar: a direct action or the "⋯" menu button.
    public enum BarItem: Hashable, Sendable {
        case action(Action)
        case moreMenu
    }

    /// Bar slots, left to right: the inbox while it has pending items, "⋯", then new conversation.
    public let barItems: [BarItem]
    /// Groups inside the "⋯" menu, top to bottom; the view puts a divider between groups.
    public let menuSections: [[Action]]

    public init(pendingInboxCount: Int) {
        let inboxInBar = pendingInboxCount > 0
        barItems = (inboxInBar ? [.action(.inbox)] : []) + [.moreMenu, .action(.newSession)]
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
