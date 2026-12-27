import Foundation
import SwiftUI
import HappyClawFeatureSupport
import HappyClawKit

/// Image lightbox request lifted out of chat list cells (`UICollectionView` `UIHostingConfiguration`
/// / `NSTableView` cells) to list scope so full-screen presentation never depends on a hosted cell.
public enum ChatImagePreviewRequest: Identifiable {
    case attachment(chatJid: String, messageId: String, attachmentIndex: Int, attachment: MessageAttachment)
    case markdown(data: Data, bitmap: ChatBitmap, identity: String, saveKey: String, alt: String)

    public var id: String {
        switch self {
        case let .attachment(chatJid, messageId, index, attachment):
            "att|\(chatJid)|\(messageId)|\(index)|\(attachment.id)"
        case let .markdown(_, _, identity, saveKey, _):
            "md|\(saveKey)|\(identity)"
        }
    }
}

/// Sends a row's image-preview intent to the list that presents it.
public struct ChatImagePreviewHandler {
    public let present: @MainActor (ChatImagePreviewRequest) -> Void

    public init(present: @escaping @MainActor (ChatImagePreviewRequest) -> Void) {
        self.present = present
    }
}

extension EnvironmentValues {
    /// Set by the chat message list; nil outside the list (where image views fall back to local covers).
    @Entry public var chatImagePreviewHandler: ChatImagePreviewHandler? = nil
}
