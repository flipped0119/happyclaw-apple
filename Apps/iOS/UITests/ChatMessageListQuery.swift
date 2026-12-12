import XCTest

extension XCUIElement {
    /// Accessibility identifier of the chat message list.
    static let chatMessageListID = "chat-message-scroll"

    /// The chat message list, whichever engine draws it: a SwiftUI `ScrollView` (scroll view) or
    /// the iOS `UICollectionView` engine (collection view), see `HCChatListEnginePolicy`.
    var chatMessageList: XCUIElement {
        descendants(matching: .any).matching(identifier: Self.chatMessageListID).firstMatch
    }
}
