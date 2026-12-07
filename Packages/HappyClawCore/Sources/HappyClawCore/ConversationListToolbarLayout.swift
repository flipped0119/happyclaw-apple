import Foundation

/// Which conversation-list actions sit in the navigation bar and which go into the "⋯" menu.
///
/// The bar keeps the primary action (new conversation) and the inbox only while it has pending
/// items, as the Claude / ChatGPT iOS apps do; every other action stays one tap away in "⋯".
/// Nothing is dropped: `barActions` and `overflowActions` together always cover every action.
public struct HCConversationListToolbarLayout: Equatable, Sendable {
    public enum Action: String, CaseIterable, Sendable {
        case inbox
        case commandPalette
        case workspaceFiles
        case layoutToggle
        case newWorkspace
        case newSession
    }

    /// Actions shown directly in the bar, in order (the "⋯" menu button sits before the last one).
    public let barActions: [Action]
    /// Actions inside the "⋯" menu, in order.
    public let overflowActions: [Action]

    public init(pendingInboxCount: Int) {
        let inboxInBar = pendingInboxCount > 0
        barActions = inboxInBar ? [.inbox, .newSession] : [.newSession]
        overflowActions = (inboxInBar ? [] : [.inbox])
            + [.commandPalette, .workspaceFiles, .layoutToggle, .newWorkspace]
    }

    public var showsInboxInBar: Bool { barActions.contains(.inbox) }
}
