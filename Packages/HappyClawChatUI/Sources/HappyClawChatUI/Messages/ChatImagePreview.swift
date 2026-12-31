import Foundation
import Observation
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

/// Stable list-scoped coordinator that receives image-preview intents from chat rows.
///
/// Reference-identity `Equatable` (`===`) so injecting a `@State`-owned instance into
/// `EnvironmentValues` never invalidates the message tree on parent `body` re-evaluation.
@MainActor
@Observable
public final class ChatImagePreviewHandler: Equatable {
    public var presentedRequest: ChatImagePreviewRequest? {
        didSet {
            if presentedRequest == nil {
                presentedGallery = nil
            }
        }
    }
    public private(set) var presentedGallery: HCImageGalleryCollection?
    @ObservationIgnored private var onPresent: (@MainActor (ChatImagePreviewRequest) -> Void)?
    @ObservationIgnored public var resolveGallery: (@MainActor (ChatImagePreviewRequest) -> HCImageGalleryCollection)?

    public init(present: (@MainActor (ChatImagePreviewRequest) -> Void)? = nil) {
        self.onPresent = present
    }

    public func present(_ request: ChatImagePreviewRequest, gallery: HCImageGalleryCollection? = nil) {
        if let onPresent {
            onPresent(request)
        } else {
            presentedGallery = gallery ?? resolveGallery?(request) ?? HCImageGalleryPolicy.singleItemCollection(for: request)
            presentedRequest = request
        }
    }

    public func dismiss() {
        presentedRequest = nil
        presentedGallery = nil
    }

    public nonisolated static func == (lhs: ChatImagePreviewHandler, rhs: ChatImagePreviewHandler) -> Bool {
        lhs === rhs
    }
}

extension EnvironmentValues {
    /// Set by the chat message list; nil outside the list (where image views fall back to local covers).
    @Entry public var chatImagePreviewHandler: ChatImagePreviewHandler? = nil
}
