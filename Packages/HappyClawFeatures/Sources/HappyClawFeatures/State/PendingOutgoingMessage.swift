import Foundation
import HappyClawKit

/// Kept separately from server messages so reconnect hydration cannot discard a failed send.
public struct PendingOutgoingMessage: Identifiable, Sendable {
    public let id: String
    public let sessionKey: String
    public let content: String
    public let attachments: [OutgoingImageAttachment]
    public let mode: FollowUpMode
    public let timestamp: String
    public var error: String?
    public var isSending: Bool
    var quotedReply: ChatMessage? = nil
    var draftText: String? = nil
    var originWindow: UUID? = nil

    func message(sender: String, senderName: String) -> ChatMessage {
        ChatMessage(id: id, chatJid: sessionKey, sender: sender, senderName: senderName,
                    content: content, timestamp: timestamp, isFromMe: false,
                    deliveryStatus: isSending ? "sending" : "failed",
                    attachments: attachments.isEmpty ? nil : attachments.map { $0.asMessageAttachment() })
    }
}
