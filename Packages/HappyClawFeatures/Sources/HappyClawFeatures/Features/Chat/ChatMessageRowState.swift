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
        self = Context(store: store, scene: scene).state(for: message)
    }

    /// Store-wide inputs read once per list body instead of once per row; rows memoize by id
    /// within one body so a message rendered twice (search highlight + row) is built once.
    @MainActor
    final class Context {
        let store: AppStore
        let interruptedReplyErrors: [String: String]
        let pendingOutgoing: [String: PendingOutgoingMessage]
        let deleteInFlight: Bool
        let isSending: Bool
        let reviewBrowserURL: URL?
        private var built: [String: (ChatMessage, ChatMessageRowState)] = [:]

        init(store: AppStore, scene: SceneSession? = nil) {
            self.store = store
            interruptedReplyErrors = store.interruptedReplyErrors
            pendingOutgoing = store.pendingOutgoing
            deleteInFlight = store.workflowBusyKeys.contains("deleteMessage")
            isSending = scene?.isSending ?? store.isSending
            reviewBrowserURL = store.reviewBrowserURL
        }

        func state(for message: ChatMessage) -> ChatMessageRowState {
            if let (cachedMessage, state) = built[message.id], cachedMessage == message { return state }
            let state = ChatMessageRowState(message: message, context: self)
            built[message.id] = (message, state)
            return state
        }
    }

    @MainActor
    private init(message: ChatMessage, context: Context) {
        let store = context.store
        interruptedError = message.isFromMe ? context.interruptedReplyErrors[message.id] : nil
        if !message.isFromMe, let outgoing = context.pendingOutgoing[message.id] {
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
        deleteBusy = canDelete && context.deleteInFlight
        retryDisabled = Self.showsRetry(interruptedError: interruptedError, pending: pending) && context.isSending
        browserURL = message.isFromMe ? context.reviewBrowserURL : nil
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
        lhs.message == rhs.message && lhs.state == rhs.state && lhs.part == rhs.part && lhs.rowKey == rhs.rowKey
    }
}
