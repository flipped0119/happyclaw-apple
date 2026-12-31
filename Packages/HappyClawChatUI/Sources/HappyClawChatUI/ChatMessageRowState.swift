import Foundation
import HappyClawKit
import HappyClawCore

/// Everything a chat message row shows that does not come from the message itself (#114 3.3).
///
/// The row reads these values instead of the store, so a store change re-evaluates a row only
/// when its own state changes. Store-wide flags are folded in only where the row uses them:
/// `isSending` disables the retry buttons, so it reaches the row only while one is shown.
public struct ChatMessageRowState: Equatable, Sendable {
    /// Where an outgoing message stands while it is still in the outbox.
    public enum Pending: Equatable, Sendable {
        case sending
        /// Queued behind a failed message (`headID`) that no longer retries by itself.
        case blocked(headID: String)
        case waitingAutoRetry
        case failed
    }

    public var interruptedError: String?
    public var pending: Pending?
    public var pendingError: String?
    public var canDelete = false
    public var deleteBusy = false
    /// The retry buttons are disabled while another send is in flight.
    public var retryDisabled = false
    public var browserURL: URL?
    /// Monotonic day divider label shown above the first message of a calendar day (`HCChatDateDividerPolicy`).
    public var dayDividerLabel: String?

    public init(
        interruptedError: String? = nil,
        pending: Pending? = nil,
        pendingError: String? = nil,
        canDelete: Bool = false,
        deleteBusy: Bool = false,
        retryDisabled: Bool = false,
        browserURL: URL? = nil,
        dayDividerLabel: String? = nil
    ) {
        self.interruptedError = interruptedError
        self.pending = pending
        self.pendingError = pendingError
        self.canDelete = canDelete
        self.deleteBusy = deleteBusy
        self.retryDisabled = retryDisabled
        self.browserURL = browserURL
        self.dayDividerLabel = dayDividerLabel
    }

    /// Whether the row shows a retry button that `isSending` disables.
    public static func showsRetry(interruptedError: String?, pending: Pending?) -> Bool {
        if interruptedError != nil { return true }
        switch pending {
        case .blocked, .waitingAutoRetry, .failed: return true
        case .sending, nil: return false
        }
    }
}
