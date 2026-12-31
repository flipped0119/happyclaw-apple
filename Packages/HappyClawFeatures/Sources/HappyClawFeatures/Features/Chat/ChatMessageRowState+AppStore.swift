import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit

extension ChatMessageRowState {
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
        let dayDividerByMessageId: [String: String]
        private var built: [String: (ChatMessage, ChatMessageRowState)] = [:]

        init(store: AppStore, scene: SceneSession? = nil, messages: [ChatMessage] = []) {
            self.store = store
            interruptedReplyErrors = store.interruptedReplyErrors
            pendingOutgoing = store.pendingOutgoing
            deleteInFlight = store.workflowBusyKeys.contains("deleteMessage")
            isSending = scene?.isSending ?? store.isSending
            reviewBrowserURL = store.reviewBrowserURL
            let parsed: [(id: String, date: Date)] = messages.compactMap { msg in
                guard let date = HCISO8601.date(from: msg.timestamp) else { return nil }
                return (id: msg.id, date: date)
            }
            let dividers = HCChatDateDividerPolicy.monotonicDayDividers(messages: parsed)
            // Only display day dividers when the timeline spans multiple calendar days.
            if dividers.count >= 2 {
                dayDividerByMessageId = Dictionary(dividers.map { ($0.messageId, $0.label) }, uniquingKeysWith: { _, latest in latest })
            } else {
                dayDividerByMessageId = [:]
            }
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
        let interruptedError = message.isFromMe ? context.interruptedReplyErrors[message.id] : nil
        var pending: Pending?
        var pendingError: String?
        if !message.isFromMe, !message.isWorkItemInputReport, let outgoing = context.pendingOutgoing[message.id] {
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
        let canDelete = store.canDeleteMessage(message)
        let deleteBusy = canDelete && context.deleteInFlight
        let retryDisabled = Self.showsRetry(interruptedError: interruptedError, pending: pending) && context.isSending
        let browserURL = (message.isFromMe || message.isWorkItemInputReport) ? context.reviewBrowserURL : nil
        self.init(
            interruptedError: interruptedError,
            pending: pending,
            pendingError: pendingError,
            canDelete: canDelete,
            deleteBusy: deleteBusy,
            retryDisabled: retryDisabled,
            browserURL: browserURL,
            dayDividerLabel: context.dayDividerByMessageId[message.id]
        )
    }
}

extension ChatMessageRow: Equatable {
    nonisolated static func == (lhs: ChatMessageRow, rhs: ChatMessageRow) -> Bool {
        lhs.message == rhs.message && lhs.state == rhs.state && lhs.part == rhs.part && lhs.rowKey == rhs.rowKey
    }
}
