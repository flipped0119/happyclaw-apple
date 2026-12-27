import CoreGraphics
import Foundation
import HappyClawCore

/// Everything that may move the chat list. Each request goes through
/// `ChatScrollController.perform(_:)`, which decides what it cancels and whether it runs at all.
///
/// Three classes, from strongest to weakest:
/// - **User** (`reading`, `followBottom`, `jump`, `searchJump`): an explicit act of the person
///   reading. It cancels every placement, re-pin, keyboard follow and foreground check in flight.
/// - **Placement** (`initial`, `restoreAnchor`, `foregroundRecover`, `prependOlder`): the list
///   (re)landing for a session, a resume or a page of older messages. It replaces any earlier
///   placement, re-pin and keyboard follow.
/// - **Automatic** (`keyboardShown`, `recoverStranded`, `repinAfterMeasurement`): corrections
///   the list makes on its own. They are dropped while a placement, a programmatic jump or a
///   foreground check owns the viewport, so they can never pull it away from a landing.
public enum ChatScrollIntent: Equatable, Sendable {
    /// Land a freshly shown session: the remembered reading row, else the newest message.
    case initial
    /// Return to a remembered reading row (top-aligned), verified against measured geometry.
    case restoreAnchor(messageId: String)
    /// Go to the newest message and keep following it (jump button, live-turn bar).
    case followBottom
    /// A finger took the list: stop following and stop every placement.
    case reading
    /// Programmatic jump to a message (centered).
    case jump(messageId: String)
    /// Jump to an in-chat search match, with one bounded retry if it landed in blank space.
    case searchJump(messageId: String)
    /// Older messages were inserted above: keep `anchorId` where the reader saw it.
    case prependOlder(anchorId: String)
    /// The keyboard appeared while the reader was at the bottom.
    case keyboardShown
    /// The scene came back from the background or App Lock.
    case foregroundRecover(followingBottom: Bool)
    /// The viewport shows none of the content.
    case recoverStranded
    /// Late row measurement pushed the bottom below a following viewport.
    case repinAfterMeasurement

    public enum Kind: Equatable, Sendable {
        case user
        case placement
        case automatic
    }

    public var kind: Kind {
        switch self {
        case .reading, .followBottom, .jump, .searchJump:
            return .user
        case .initial, .restoreAnchor, .foregroundRecover, .prependOlder:
            return .placement
        case .keyboardShown, .recoverStranded, .repinAfterMeasurement:
            return .automatic
        }
    }
}

/// Inputs the chat view forwards to the controller, one per source of change.
public enum ChatScrollEvent: Equatable, Sendable {
    /// A scroll surface for `sessionKey` appeared (first show, session switch, navigation return).
    case mount(sessionKey: String?)
    /// The active session is about to change away from `oldKey`.
    case sessionWillChange(oldKey: String?)
    /// The chat page left the screen.
    case disappeared
    /// The last message id changed.
    case messagesArrived(oldTailId: String?, newTailId: String?)
    /// Rows near the tail were inserted, removed or reordered, or the live turn row went away
    /// (steer / send-now of a queued message), without being a plain append.
    case timelineReshaped
    /// Messages arrived from cache or network, or the session was selected.
    case placementRequested
    /// Streaming text or steps grew.
    case streamDeltaArrived
    case streamingChanged(isStreaming: Bool)
    /// Something outside the list asked for the newest message (sending a message, etc.).
    case userRequestedBottom
    case sceneBecameActive
    case sceneBecameInactive
    case sceneEnteredBackground
    case lockChanged(isLocked: Bool)
    case scrollPhaseChanged(old: HCChatScrollPolicy.ScrollPhaseKind, new: HCChatScrollPolicy.ScrollPhaseKind)
    case bucketChanged(HCChatScrollPolicy.BottomBucket)
    case keyboardChanged(isActive: Bool)
}
