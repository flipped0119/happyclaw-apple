import Foundation
import HappyClawKit

/// Metadata reference for an attachment staged on disk so startup hydration
/// does not block `@MainActor` reading image payloads into memory.
public struct OutboxAttachmentRef: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let type: String
    public let mimeType: String
    public let fileName: String?
    public let fileKey: String

    public init(id: String, type: String, mimeType: String, fileName: String?, fileKey: String) {
        self.id = id
        self.type = type
        self.mimeType = mimeType
        self.fileName = fileName
        self.fileKey = fileKey
    }
}

/// Kept separately from server messages and persisted in the local Outbox so reconnect
/// hydration or app restarts cannot discard an unconfirmed send or mint a duplicate ID.
public struct PendingOutgoingMessage: Identifiable, Sendable {
    public let id: String
    public let sessionKey: String
    public let content: String
    public var attachments: [OutgoingImageAttachment]
    public var persistedAttachmentRefs: [OutboxAttachmentRef]
    public let mode: FollowUpMode
    public let timestamp: String
    public let createdAt: Date
    public var error: String?
    public var isSending: Bool
    public var autoRetryCount: Int
    public var canAutoRetry: Bool
    public var isWaitingAutoRetry: Bool
    public var quotedReply: ChatMessage? = nil
    public var draftText: String? = nil
    public var draftUpdatedAt: TimeInterval? = nil
    public var originWindow: UUID? = nil
    public var draftClearedOnPersist: Bool = false

    public var hasAttachments: Bool {
        !attachments.isEmpty || !persistedAttachmentRefs.isEmpty
    }

    public init(
        id: String,
        sessionKey: String,
        content: String,
        attachments: [OutgoingImageAttachment],
        persistedAttachmentRefs: [OutboxAttachmentRef] = [],
        mode: FollowUpMode,
        timestamp: String,
        createdAt: Date = Date(),
        error: String? = nil,
        isSending: Bool,
        autoRetryCount: Int = 0,
        canAutoRetry: Bool = true,
        isWaitingAutoRetry: Bool = false,
        quotedReply: ChatMessage? = nil,
        draftText: String? = nil,
        draftUpdatedAt: TimeInterval? = nil,
        originWindow: UUID? = nil,
        draftClearedOnPersist: Bool = false
    ) {
        self.id = id
        self.sessionKey = sessionKey
        self.content = content
        self.attachments = attachments
        self.persistedAttachmentRefs = persistedAttachmentRefs
        self.mode = mode
        self.timestamp = timestamp
        self.createdAt = createdAt
        self.error = error
        self.isSending = isSending
        self.autoRetryCount = autoRetryCount
        self.canAutoRetry = canAutoRetry
        self.isWaitingAutoRetry = isWaitingAutoRetry
        self.quotedReply = quotedReply
        self.draftText = draftText
        self.draftUpdatedAt = draftUpdatedAt
        self.originWindow = originWindow
        self.draftClearedOnPersist = draftClearedOnPersist
    }

    public func matchesAttachments(_ candidate: [OutgoingImageAttachment]) -> Bool {
        if !attachments.isEmpty {
            return attachments == candidate
        }
        if !persistedAttachmentRefs.isEmpty {
            return candidate.count == persistedAttachmentRefs.count &&
                zip(candidate, persistedAttachmentRefs).allSatisfy { lhs, rhs in
                    lhs.id == rhs.id && lhs.mimeType == rhs.mimeType && lhs.fileName == rhs.fileName
                }
        }
        return candidate.isEmpty
    }

    public func message(sender: String, senderName: String) -> ChatMessage {
        ChatMessage(id: id, chatJid: sessionKey, sender: sender, senderName: senderName,
                    content: content, timestamp: timestamp, isFromMe: false,
                    deliveryStatus: (isSending || isWaitingAutoRetry) ? "sending" : "failed",
                    attachments: attachments.isEmpty ? nil : attachments.map { $0.asMessageAttachment() })
    }
}
