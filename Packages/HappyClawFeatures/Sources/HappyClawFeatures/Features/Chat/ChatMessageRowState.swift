import Foundation
import HappyClawKit

/// Everything a chat message row shows that does not come from the message itself (#114 3.3).
///
/// The row reads these values instead of the store, so a store change re-evaluates a row only
/// when its own state changes. Store-wide flags are folded in only where the row uses them:
/// `isSending` disables the retry buttons, so it reaches the row only while one is shown.
struct ChatMessageRowState: Equatable, Sendable {
    /// Where an outgoing message stands while it is still in the outbox.
    enum Pending: Equatable, Sendable {
        case sending
        /// Queued behind a failed message (`headID`) that no longer retries by itself.
        case blocked(headID: String)
        case waitingAutoRetry
        case failed
    }

    var interruptedError: String?
    var pending: Pending?
    var pendingError: String?
    var canDelete = false
    var deleteBusy = false
    /// The retry buttons are disabled while another send is in flight.
    var retryDisabled = false
    var browserURL: URL?

    init(
        interruptedError: String? = nil,
        pending: Pending? = nil,
        pendingError: String? = nil,
        canDelete: Bool = false,
        deleteBusy: Bool = false,
        retryDisabled: Bool = false,
        browserURL: URL? = nil
    ) {
        self.interruptedError = interruptedError
        self.pending = pending
        self.pendingError = pendingError
        self.canDelete = canDelete
        self.deleteBusy = deleteBusy
        self.retryDisabled = retryDisabled
        self.browserURL = browserURL
    }

    @MainActor
    init(message: ChatMessage, store: AppStore, scene: SceneSession? = nil) {
        interruptedError = message.isFromMe ? store.interruptedReplyErrors[message.id] : nil
        if !message.isFromMe, let outgoing = store.pendingOutgoing[message.id] {
            pendingError = outgoing.error
            if outgoing.isSending {
                pending = .sending
            } else if store.isPendingBlockedByFailedHead(outgoing),
                      let head = store.outboxHead(forSessionKey: outgoing.sessionKey) {
                pending = .blocked(headID: head.id)
            } else if outgoing.isWaitingAutoRetry {
                pending = .waitingAutoRetry
            } else {
                pending = .failed
            }
        }
        canDelete = store.canDeleteMessage(message)
        deleteBusy = canDelete && store.workflowBusyKeys.contains("deleteMessage")
        let sending = scene?.isSending ?? store.isSending
        retryDisabled = Self.showsRetry(interruptedError: interruptedError, pending: pending) && sending
        browserURL = message.isFromMe ? store.reviewBrowserURL : nil
    }

    /// Whether the row shows a retry button that `isSending` disables.
    static func showsRetry(interruptedError: String?, pending: Pending?) -> Bool {
        if interruptedError != nil { return true }
        switch pending {
        case .blocked, .waitingAutoRetry, .failed: return true
        case .sending, nil: return false
        }
    }
}

extension ChatMessageRow: Equatable {
    nonisolated static func == (lhs: ChatMessageRow, rhs: ChatMessageRow) -> Bool {
        lhs.message == rhs.message && lhs.state == rhs.state
    }
}
