import Foundation
import HappyClawCore
import HappyClawKit

/// Reason a WebSocket frame or resume acknowledgement was classified as a gap requiring resync
/// (RFC-0001 Amendment 1 §4.3 / #111 / #120).
public enum WSGapReason: Equatable, Sendable {
    /// Frame sequence jumped ahead (`seq > cursor + 1`).
    case sequenceJump
    /// Server stream epoch (`streamId`) changed (server restart or LRU user-entry eviction).
    case streamIdMismatch(expected: String, actual: String)
    /// Server explicitly flagged `gap: true` in `ws_resume_ack`.
    case serverReportedGap
    /// Second line of defense for older servers without `streamId`: `latestSeq < afterSeq`.
    case sequenceRegressed(afterSeq: Int64, latestSeq: Int64)
    /// SQLite commit failed while routing a sequenced or durable frame; requires authoritative resync.
    case persistenceFailure

    /// True when the gap represents a server stream epoch reset whose sequence space starts anew.
    public var resetsStreamEpoch: Bool {
        switch self {
        case .streamIdMismatch, .sequenceRegressed:
            return true
        case .sequenceJump, .serverReportedGap, .persistenceFailure:
            return false
        }
    }
}

/// Telegram-style three-way classification of one sequenced inbound WebSocket frame.
public enum WSCursorClassification: Equatable, Sendable {
    /// `seq <= cursor`: already applied; caller drops the frame.
    case alreadyApplied(seq: Int64, cursor: Int64)
    /// `seq == cursor + 1` on the matching stream: apply and advance cursor in one transaction.
    case contiguous(nextSeq: Int64)
    /// Stream mismatch or `seq > cursor + 1`: enter resync buffering mode.
    case gap(expectedSeq: Int64, receivedSeq: Int64, reason: WSGapReason)
}

/// Decodable representation of a server `ws_resume_ack` payload matching the `#86`/`#120` fixtures.
public struct WSResumeAckPayload: Codable, Equatable, Sendable {
    public let type: String?
    public let afterSeq: Int64?
    public let latestSeq: Int64
    public let replayed: Int
    public let gap: Bool
    public let streamId: String?

    public init(
        type: String? = "ws_resume_ack",
        afterSeq: Int64? = nil,
        latestSeq: Int64,
        replayed: Int = 0,
        gap: Bool = false,
        streamId: String? = nil
    ) {
        self.type = type
        self.afterSeq = afterSeq
        self.latestSeq = latestSeq
        self.replayed = replayed
        self.gap = gap
        self.streamId = streamId
    }
}

/// Classification outcome for a `ws_resume_ack` handshake frame.
public enum WSCursorDecision: Equatable, Sendable {
    /// Same stream epoch (or initial connect) with no gap; cursor advances to `cursor`.
    case inSync(cursor: Int64, streamId: String?)
    /// Stream mismatch, explicit server gap, or regressed `latestSeq`; enter resync and adopt
    /// `(nextCursor, streamId)` only after resync finishes.
    case gap(nextCursor: Int64, streamId: String?, reason: WSGapReason)
}

/// Pure, stateless classifier for WebSocket sequence numbers and `ws_resume_ack` stream epochs.
public enum EventSequenceClassifier {
    /// Classifies a single sequenced live/replayed frame against the last committed `(currentCursor, currentStreamId)`.
    public static func classifyFrame(
        seq: Int64,
        streamId: String?,
        currentCursor: Int64,
        currentStreamId: String?
    ) -> WSCursorClassification {
        let incomingStream = normalizedNonEmpty(streamId)
        let storedStream = normalizedNonEmpty(currentStreamId)
        let (nextSeqValue, overflowed) = currentCursor.addingReportingOverflow(1)
        let expectedNext = overflowed ? Int64.max : nextSeqValue
        if let incomingStream, let storedStream, incomingStream != storedStream {
            return .gap(
                expectedSeq: expectedNext,
                receivedSeq: seq,
                reason: .streamIdMismatch(expected: storedStream, actual: incomingStream)
            )
        }
        if seq <= currentCursor {
            return .alreadyApplied(seq: seq, cursor: currentCursor)
        }
        if !overflowed && seq == nextSeqValue {
            return .contiguous(nextSeq: seq)
        }
        return .gap(
            expectedSeq: expectedNext,
            receivedSeq: seq,
            reason: .sequenceJump
        )
    }

    /// Classifies a `ws_resume_ack` against the last committed `(currentCursor, currentStreamId)`.
    ///
    /// Order of checks:
    /// 1. `streamId` mismatch (primary N4a `#120` guard — catches restart-ahead and user-evicted).
    /// 2. Server-reported `gap == true`.
    /// 3. `latestSeq < afterSeq` or `latestSeq < currentCursor` (second line of defense for older servers).
    /// 4. Otherwise `.inSync`.
    public static func classifyResumeAck(
        _ ack: WSResumeAckPayload,
        currentCursor: Int64,
        currentStreamId: String?
    ) -> WSCursorDecision {
        let ackStream = normalizedNonEmpty(ack.streamId)
        let storedStream = normalizedNonEmpty(currentStreamId)
        let effectiveAfterSeq = max(ack.afterSeq ?? currentCursor, currentCursor)

        if let ackStream, let storedStream, ackStream != storedStream {
            return .gap(
                nextCursor: ack.latestSeq,
                streamId: ackStream,
                reason: .streamIdMismatch(expected: storedStream, actual: ackStream)
            )
        }
        if ack.gap {
            return .gap(
                nextCursor: ack.latestSeq,
                streamId: ackStream ?? storedStream,
                reason: .serverReportedGap
            )
        }
        if ack.latestSeq < effectiveAfterSeq {
            return .gap(
                nextCursor: ack.latestSeq,
                streamId: ackStream ?? storedStream,
                reason: .sequenceRegressed(afterSeq: effectiveAfterSeq, latestSeq: ack.latestSeq)
            )
        }
        return .inSync(
            cursor: max(currentCursor, ack.latestSeq),
            streamId: ackStream ?? storedStream
        )
    }

    static func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Bounded backfill budget enforced during a single gap resync pass (RFC-0001 Amendment 1 §4 / #111).
public struct ResyncBackfillBudget: Equatable, Sendable {
    /// Maximum REST message pages fetched per gap resync pass.
    public static let defaultMaxPagesPerResync: Int = 3
    /// Maximum coverage holes filled per gap resync pass.
    public static let defaultMaxHolesPerResync: Int = 2
    /// Maximum live frames held in memory while a gap resync is running.
    public static let defaultMaxBufferedFrames: Int = 512

    public let maxPages: Int
    public let maxHoles: Int
    public let maxBufferedFrames: Int

    public static let `default` = ResyncBackfillBudget(
        maxPages: defaultMaxPagesPerResync,
        maxHoles: defaultMaxHolesPerResync,
        maxBufferedFrames: defaultMaxBufferedFrames
    )

    public init(
        maxPages: Int = defaultMaxPagesPerResync,
        maxHoles: Int = defaultMaxHolesPerResync,
        maxBufferedFrames: Int = defaultMaxBufferedFrames
    ) {
        self.maxPages = max(1, maxPages)
        self.maxHoles = max(0, maxHoles)
        self.maxBufferedFrames = max(1, maxBufferedFrames)
    }
}

/// One REST message page returned to `EventRouter` during gap backfill.
public struct ResyncBackfillPage: Sendable, Equatable {
    public let sessionKey: String
    public let messages: [ChatMessage]
    public let hasMore: Bool
    public let coveredRange: LocalCoverageInterval?
    public let replaceAll: Bool

    public init(
        sessionKey: String,
        messages: [ChatMessage],
        hasMore: Bool,
        coveredRange: LocalCoverageInterval? = nil,
        replaceAll: Bool = false
    ) {
        self.sessionKey = sessionKey
        self.messages = messages
        self.hasMore = hasMore
        self.coveredRange = coveredRange
        self.replaceAll = replaceAll
    }
}

/// Summary of one budgeted gap-backfill pass and buffered-frame replay.
public struct ResyncBackfillOutcome: Sendable, Equatable {
    public let pagesFetched: Int
    public let holesFilled: Int
    public let remainingGapsBySession: [String: [LocalCoverageGap]]
    public let budgetExhausted: Bool
    public let replayedBufferedFrames: Int
    public let deduplicatedMessageCount: Int
    public let failedSessions: [String: String]

    public var hasUncoveredHistory: Bool {
        budgetExhausted
            || remainingGapsBySession.values.contains(where: { !$0.isEmpty })
            || !failedSessions.isEmpty
    }

    public init(
        pagesFetched: Int,
        holesFilled: Int,
        remainingGapsBySession: [String: [LocalCoverageGap]],
        budgetExhausted: Bool,
        replayedBufferedFrames: Int,
        deduplicatedMessageCount: Int,
        failedSessions: [String: String]
    ) {
        self.pagesFetched = pagesFetched
        self.holesFilled = holesFilled
        self.remainingGapsBySession = remainingGapsBySession
        self.budgetExhausted = budgetExhausted
        self.replayedBufferedFrames = replayedBufferedFrames
        self.deduplicatedMessageCount = deduplicatedMessageCount
        self.failedSessions = failedSessions
    }
}

/// Inbound WebSocket event paired with optional server sequence metadata (`seq`, `streamId`).
public struct SequencedSocketFrame: Sendable {
    public let seq: Int64?
    public let streamId: String?
    public let event: HappyClawSocketEvent

    public init(seq: Int64? = nil, streamId: String? = nil, event: HappyClawSocketEvent) {
        self.seq = seq
        self.streamId = streamId
        self.event = event
    }
}

/// One coalesced batch of ephemeral streaming deltas targeting a single session
/// (never written to SQLite; prepares the isolated channel for `#91` `LiveTurnModel`).
public struct LiveTurnStreamBatch: Sendable, Equatable {
    public let sessionKey: String
    public let events: [StreamEventPayload]
    public let flushedBeforeTerminal: Bool

    public init(
        sessionKey: String,
        events: [StreamEventPayload],
        flushedBeforeTerminal: Bool = false
    ) {
        self.sessionKey = sessionKey
        self.events = events
        self.flushedBeforeTerminal = flushedBeforeTerminal
    }
}

/// Projection consumer notified by `EventRouter` ONLY after transactional persistence commits
/// (for persistent frames) or after ≤50 ms delta coalescing (for ephemeral streaming deltas).
@MainActor
public protocol EventRouterProjectionSink: AnyObject {
    /// Delivers a coalesced batch of high-frequency streaming deltas solely to `batch.sessionKey`.
    func eventRouterDidEmitStreamBatch(_ batch: LiveTurnStreamBatch)
    /// Delivers a committed persistent or control socket event after SQLite commit succeeded.
    func eventRouterDidCommitSocketEvent(_ event: HappyClawSocketEvent)
    /// Invoked immediately after a terminal frame (`new_message` assistant final, `run_finished`,
    /// `agent_error`) has flushed deltas AND committed to SQLite so active streaming state can clear atomically.
    func eventRouterDidCommitTerminalEvent(for sessionKey: String, event: HappyClawSocketEvent)
    /// Notifies the sync layer when sequence/streamId classification detects a gap.
    func eventRouterDidDetectGap(_ reason: WSGapReason)
}

public extension EventRouterProjectionSink {
    func eventRouterDidCommitTerminalEvent(for sessionKey: String, event: HappyClawSocketEvent) {}
    func eventRouterDidDetectGap(_ reason: WSGapReason) {}
}
