import Foundation
import HappyClawKit

/// Memoizes the sorted, filtered chat timeline of the active session.
///
/// `ChatFeatureView` reads `activeMessages` a dozen times per body evaluation, and its body
/// re-runs on every scroll phase change. Rebuilding meant concatenating, filtering and sorting
/// a 200+ message array each time. Inputs are compared by value; an unchanged message array
/// compares in O(1) because Swift arrays short-circuit equality on shared storage.
final class ActiveMessagesMemo {
    struct Inputs: Equatable {
        let sessionKey: String
        let messages: [ChatMessage]
        let pending: [ChatMessage]
        let queuedFollowUpIds: Set<String>
    }

    private var cachedFollowUps: [QueuedFollowUp]?
    private var cachedFollowUpIds: Set<String> = []
    private var cachedInputs: Inputs?
    private var cachedResult: [ChatMessage] = []
    private(set) var rebuildCount = 0

    func timeline(for inputs: Inputs) -> [ChatMessage] {
        if let cachedInputs, cachedInputs == inputs { return cachedResult }
        let result = Self.build(inputs)
        cachedInputs = inputs
        cachedResult = result
        rebuildCount += 1
        return result
    }

    /// Assembles the inputs cheaply before the memo check: the outbox is scanned only when it holds
    /// a message for this session, and the follow-up id set is rebuilt only when the list changes.
    func timeline(
        sessionKey: String,
        messages: [ChatMessage],
        pendingOutgoing: [String: PendingOutgoingMessage],
        followUps: [QueuedFollowUp],
        sender: @autoclosure () -> String,
        senderName: @autoclosure () -> String
    ) -> [ChatMessage] {
        var pending: [ChatMessage] = []
        if pendingOutgoing.values.contains(where: { $0.sessionKey == sessionKey }) {
            let id = sender(), name = senderName()
            pending = pendingOutgoing.values
                .filter { $0.sessionKey == sessionKey }
                .sorted { $0.id < $1.id }
                .map { $0.message(sender: id, senderName: name) }
        }
        if cachedFollowUps != followUps {
            cachedFollowUps = followUps
            cachedFollowUpIds = Set(followUps.map(\.id))
        }
        return timeline(for: Inputs(sessionKey: sessionKey, messages: messages, pending: pending,
                                    queuedFollowUpIds: cachedFollowUpIds))
    }

    static func build(_ inputs: Inputs) -> [ChatMessage] {
        let visible = (inputs.messages + inputs.pending).filter { message in
            if message.isHiddenFollowUpInTimeline { return false }
            if !message.isFromMe && inputs.queuedFollowUpIds.contains(message.id) { return false }
            return true
        }
        return visible.sorted { lhs, rhs in
            let lTs = lhs.displayTimestamp
            let rTs = rhs.displayTimestamp
            if lTs == rTs {
                return lhs.id < rhs.id
            }
            return lTs < rTs
        }
    }
}
