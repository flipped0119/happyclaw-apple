import Foundation
import HappyClawKit

/// Memoizes the sorted, filtered chat timeline of the active session.
///
/// `ChatFeatureView` reads `activeMessages` a dozen times per body evaluation, and its body
/// re-runs on every scroll phase change. Rebuilding meant concatenating, filtering and sorting
/// a 200+ message array each time. Inputs are compared by value; an unchanged message array
/// compares in O(1) because Swift arrays short-circuit equality on shared storage.
public final class ActiveMessagesMemo {
    public struct Inputs: Equatable {
        public let sessionKey: String
        public let messages: [ChatMessage]
        public let pending: [ChatMessage]
        public let queuedFollowUpIds: Set<String>

        public init(
            sessionKey: String,
            messages: [ChatMessage],
            pending: [ChatMessage],
            queuedFollowUpIds: Set<String>
        ) {
            self.sessionKey = sessionKey
            self.messages = messages
            self.pending = pending
            self.queuedFollowUpIds = queuedFollowUpIds
        }

        /// Same session, follow-ups and the very same message arrays (not just equal ones).
        public func sharesStorage(with other: Inputs) -> Bool {
            sessionKey == other.sessionKey
                && Self.sameStorage(messages, other.messages)
                && Self.sameStorage(pending, other.pending)
                && queuedFollowUpIds == other.queuedFollowUpIds
        }

        private static func sameStorage(_ lhs: [ChatMessage], _ rhs: [ChatMessage]) -> Bool {
            guard lhs.count == rhs.count else { return false }
            if lhs.isEmpty { return true }
            return lhs.withUnsafeBufferPointer { l in
                rhs.withUnsafeBufferPointer { r in l.baseAddress == r.baseAddress }
            }
        }
    }

    private var cachedFollowUps: [QueuedFollowUp]?
    private var cachedFollowUpIds: Set<String> = []
    private var cachedInputs: Inputs?
    private var cachedResult: [ChatMessage] = []
    public private(set) var rebuildCount = 0
    /// Element-by-element comparisons that found equal content in a new array (see `timeline(for:)`).
    public private(set) var contentComparisonCount = 0

    public init() {}

    /// An unchanged array is recognized by its storage, in O(1). A new array with the same content
    /// (a REST reconcile or a store read that rebuilt the list) is compared element by element once
    /// and then adopted as the cached input: keeping the old array made every later read compare
    /// all messages again, a dozen times per chat body, and a long CJK session spent hundreds of
    /// milliseconds per body in `String ==` (TestFlight build 229 freezes).
    public func timeline(for inputs: Inputs) -> [ChatMessage] {
        if let cachedInputs {
            if cachedInputs.sharesStorage(with: inputs) { return cachedResult }
            if cachedInputs == inputs {
                contentComparisonCount += 1
                self.cachedInputs = inputs
                return cachedResult
            }
        }
        let result = Self.build(inputs)
        cachedInputs = inputs
        cachedResult = result
        rebuildCount += 1
        return result
    }

    /// Assembles the inputs cheaply before the memo check: the outbox is scanned only when it holds
    /// a message for this session, and the follow-up id set is rebuilt only when the list changes.
    public func timeline(
        sessionKey: String,
        messages: [ChatMessage],
        pendingOutgoing: [String: PendingOutgoingMessage],
        followUps: [QueuedFollowUp],
        sender: @autoclosure () -> String,
        senderName: @autoclosure () -> String
    ) -> [ChatMessage] {
        var pending: [ChatMessage] = []
        if pendingOutgoing.values.contains(where: { $0.sessionKey == sessionKey && !$0.hiddenByTextEcho }) {
            let id = sender(), name = senderName()
            pending = pendingOutgoing.values
                .filter { $0.sessionKey == sessionKey && !$0.hiddenByTextEcho }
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

    public static func build(_ inputs: Inputs) -> [ChatMessage] {
        let perf = HCPerf.begin(.timelineBuild)
        defer { HCPerf.end(perf) }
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
