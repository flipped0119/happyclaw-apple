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
    /// Persisted once an HTTP send request for this entry is about to leave the device.
    /// Offline / undispatched entries stay `false` so same-text echoes from other devices can never swallow them.
    public var hasDispatched: Bool
    /// In-memory only: temporarily hides the sending bubble when an untagged same-text echo arrives
    /// while this dispatched request is still in flight; cleared immediately if the HTTP send fails.
    public var hiddenByTextEcho: Bool
    public var quotedReply: ChatMessage? = nil
    public var draftText: String? = nil
    public var draftUpdatedAt: TimeInterval? = nil
    public var originWindow: UUID? = nil
    public var draftClearedOnPersist: Bool = false
    /// Persisted immediately before `/api/attachments/chunk/finish` leaves the device so an app crash
    /// or restart mid-finish never auto-replays a duplicate chunk upload under a fresh uploadId.
    public var chunkFinishInFlight: Bool = false
    /// Lightweight per-index attachment representation (`.inline` marker or uploaded `.ref`) persisted
    /// incrementally so chunked uploads resume per-index and retries keep identical payload for `clientMessageId`.
    public var preparedAttachments: [Int: PreparedMessageAttachment]? = nil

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
        hasDispatched: Bool = false,
        hiddenByTextEcho: Bool = false,
        quotedReply: ChatMessage? = nil,
        draftText: String? = nil,
        draftUpdatedAt: TimeInterval? = nil,
        originWindow: UUID? = nil,
        draftClearedOnPersist: Bool = false,
        chunkFinishInFlight: Bool = false,
        preparedAttachments: [Int: PreparedMessageAttachment]? = nil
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
        self.hasDispatched = hasDispatched
        self.hiddenByTextEcho = hiddenByTextEcho
        self.quotedReply = quotedReply
        self.draftText = draftText
        self.draftUpdatedAt = draftUpdatedAt
        self.originWindow = originWindow
        self.draftClearedOnPersist = draftClearedOnPersist
        self.chunkFinishInFlight = chunkFinishInFlight
        self.preparedAttachments = preparedAttachments
    }

    /// Finds an in-flight, already-dispatched pending message that matches an untagged (legacy,
    /// `clientMessageId == nil`) echo from the same user so its bubble can be temporarily hidden
    /// while the HTTP send finishes. Never matches undispatched/offline messages, empty content,
    /// non-matching `clientMessageId`, or messages from another sender.
    public static func matchUntaggedEcho(
        _ message: ChatMessage,
        in pendingOutgoing: [String: PendingOutgoingMessage],
        sessionKey: String,
        currentUserId: String?
    ) -> String? {
        guard message.isEligibleForOutgoingEchoMatch,
              message.clientMessageId == nil || message.clientMessageId?.isEmpty == true,
              !message.content.isEmpty,
              currentUserId.map({ $0.isEmpty || message.sender == $0 }) ?? true else {
            return nil
        }
        return pendingOutgoing.values
            .filter {
                $0.sessionKey == sessionKey
                    && $0.isSending
                    && $0.hasDispatched
                    && !$0.hiddenByTextEcho
                    && $0.content == message.content
            }
            .min(by: { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) })?
            .id
    }

    /// Resets transient sending/hidden flags after a send failure, cancellation, or 401 expiry
    /// so a bubble temporarily hidden by an untagged echo reappears cleanly for recovery/retry.
    public mutating func resetTransientSendState(canAutoRetry: Bool, isWaitingAutoRetry: Bool = false, error: String?) {
        self.isSending = false
        self.hiddenByTextEcho = false
        self.isWaitingAutoRetry = isWaitingAutoRetry
        self.canAutoRetry = canAutoRetry
        self.error = error
    }

    /// Promotes monotonic durable flags (`draftClearedOnPersist`, `hasDispatched`, `chunkFinishInFlight`),
    /// restart recovery retry restrictions (`blocksAutoRetry`), and frozen `preparedAttachments` when
    /// hydrating from persisted storage; returns `true` iff changed.
    public mutating func promotePersistedFlags(
        draftCleared: Bool,
        dispatched: Bool,
        chunkFinishInFlight incomingFinishInFlight: Bool = false,
        blocksAutoRetry: Bool = false,
        incomingError: String? = nil,
        preparedAttachments incomingPrepared: [Int: PreparedMessageAttachment]? = nil
    ) -> Bool {
        var changed = false
        if draftCleared && !draftClearedOnPersist {
            draftClearedOnPersist = true
            changed = true
        }
        if dispatched && !hasDispatched {
            hasDispatched = true
            changed = true
        }
        if incomingFinishInFlight && (!chunkFinishInFlight || canAutoRetry) {
            chunkFinishInFlight = true
            canAutoRetry = false
            if let incomingError, !incomingError.isEmpty { error = incomingError }
            changed = true
        }
        if blocksAutoRetry {
            if canAutoRetry {
                canAutoRetry = false
                changed = true
            }
            if let incomingError, !incomingError.isEmpty, error != incomingError {
                error = incomingError
                changed = true
            }
        }
        if let incomingPrepared {
            if preparedAttachments == nil {
                preparedAttachments = incomingPrepared
                changed = true
            } else if !incomingPrepared.isEmpty {
                var merged = preparedAttachments ?? [:]
                for (index, item) in incomingPrepared where merged[index] == nil {
                    merged[index] = item
                    changed = true
                }
                if changed { preparedAttachments = merged }
            }
        }
        return changed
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
                    clientMessageId: id,
                    attachments: attachments.isEmpty ? nil : attachments.map { $0.asMessageAttachment() })
    }
}
