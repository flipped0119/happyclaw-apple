import Foundation
import HappyClawKit

/// Persisted session row stored in `sessions`, keyed by canonical `SessionAddress.runtimeJid`.
public struct LocalSessionRow: Codable, Sendable, Equatable, Identifiable {
    public var id: String { sessionKey }
    public let sessionKey: String
    public let workspaceJid: String
    public let session: SessionInfo
    public let updatedAt: Date

    public init(
        workspaceJid: String,
        session: SessionInfo,
        updatedAt: Date = Date()
    ) {
        self.workspaceJid = workspaceJid
        self.session = session
        self.sessionKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
        self.updatedAt = updatedAt
    }

    public init(
        sessionKey: String,
        workspaceJid: String,
        session: SessionInfo,
        updatedAt: Date = Date()
    ) {
        self.sessionKey = sessionKey
        self.workspaceJid = workspaceJid
        self.session = session
        self.updatedAt = updatedAt
    }
}

/// Closed contiguous interval `[fromSeq, toSeq]` of server `ingest_sequence` values stored locally.
public struct LocalCoverageInterval: Codable, Sendable, Equatable {
    public let fromSeq: Int
    public let toSeq: Int

    public init(fromSeq: Int, toSeq: Int) throws {
        guard fromSeq <= toSeq else {
            throw LocalStoreError.invalidCoverageRange(fromSeq: fromSeq, toSeq: toSeq)
        }
        self.fromSeq = fromSeq
        self.toSeq = toSeq
    }

    init(uncheckedFrom fromSeq: Int, to toSeq: Int) {
        self.fromSeq = fromSeq
        self.toSeq = toSeq
    }

    /// Sorts and coalesces overlapping or adjacent (`lhs.toSeq + 1 >= rhs.fromSeq`) intervals.
    public static func merge(_ intervals: [LocalCoverageInterval]) -> [LocalCoverageInterval] {
        guard !intervals.isEmpty else { return [] }
        let sorted = intervals.sorted { lhs, rhs in
            if lhs.fromSeq != rhs.fromSeq { return lhs.fromSeq < rhs.fromSeq }
            return lhs.toSeq < rhs.toSeq
        }
        var merged: [LocalCoverageInterval] = [sorted[0]]
        for interval in sorted.dropFirst() {
            let last = merged[merged.count - 1]
            if interval.fromSeq <= last.toSeq + 1 {
                merged[merged.count - 1] = LocalCoverageInterval(
                    uncheckedFrom: last.fromSeq,
                    to: max(last.toSeq, interval.toSeq)
                )
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    /// Returns uncovered sequence holes strictly between coalesced intervals.
    public static func gaps(in intervals: [LocalCoverageInterval]) -> [LocalCoverageGap] {
        let merged = merge(intervals)
        guard merged.count > 1 else { return [] }
        var result: [LocalCoverageGap] = []
        for idx in 0..<(merged.count - 1) {
            let current = merged[idx]
            let next = merged[idx + 1]
            if current.toSeq + 1 < next.fromSeq {
                result.append(LocalCoverageGap(fromSeq: current.toSeq + 1, toSeq: next.fromSeq - 1))
            }
        }
        return result
    }
}

/// Uncovered `ingest_sequence` hole between two stored `LocalCoverageInterval` spans.
public struct LocalCoverageGap: Codable, Sendable, Equatable {
    public let fromSeq: Int
    public let toSeq: Int

    public init(fromSeq: Int, toSeq: Int) {
        self.fromSeq = fromSeq
        self.toSeq = toSeq
    }
}

/// Staged attachment reference persisted inside a `LocalOutboxEntry`.
public struct LocalOutboxAttachmentRef: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let type: String
    public let mimeType: String
    public let fileName: String?
    public let fileKey: String

    public init(
        id: String,
        type: String,
        mimeType: String,
        fileName: String?,
        fileKey: String
    ) {
        self.id = id
        self.type = type
        self.mimeType = mimeType
        self.fileName = fileName
        self.fileKey = fileKey
    }
}

/// Durable pending outgoing message stored in the account's `outbox` table.
public struct LocalOutboxEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { clientMessageId }
    public let clientMessageId: String
    public let sessionKey: String
    public let content: String
    public let mode: FollowUpMode
    public let timestamp: String
    public let createdAt: Date
    public let error: String?
    public let autoRetryCount: Int
    public let canAutoRetry: Bool
    public let attachmentRefs: [LocalOutboxAttachmentRef]
    public let quotedReply: ChatMessage?
    public let draftText: String?
    public let draftUpdatedAt: TimeInterval?
    public let draftClearedOnPersist: Bool?
    public let hasDispatched: Bool?

    public init(
        clientMessageId: String,
        sessionKey: String,
        content: String,
        mode: FollowUpMode = .queue,
        timestamp: String,
        createdAt: Date = Date(),
        error: String? = nil,
        autoRetryCount: Int = 0,
        canAutoRetry: Bool = true,
        attachmentRefs: [LocalOutboxAttachmentRef] = [],
        quotedReply: ChatMessage? = nil,
        draftText: String? = nil,
        draftUpdatedAt: TimeInterval? = nil,
        draftClearedOnPersist: Bool? = nil,
        hasDispatched: Bool? = nil
    ) {
        self.clientMessageId = clientMessageId
        self.sessionKey = sessionKey
        self.content = content
        self.mode = mode
        self.timestamp = timestamp
        self.createdAt = createdAt
        self.error = error
        self.autoRetryCount = autoRetryCount
        self.canAutoRetry = canAutoRetry
        self.attachmentRefs = attachmentRefs
        self.quotedReply = quotedReply
        self.draftText = draftText
        self.draftUpdatedAt = draftUpdatedAt
        self.draftClearedOnPersist = draftClearedOnPersist
        self.hasDispatched = hasDispatched
    }
}

/// Persisted reading position for a session in `read_anchors`.
public struct LocalReadAnchor: Codable, Sendable, Equatable {
    public let sessionKey: String
    public let messageId: String
    public let updatedAt: Date

    public init(sessionKey: String, messageId: String, updatedAt: Date = Date()) {
        self.sessionKey = sessionKey
        self.messageId = messageId
        self.updatedAt = updatedAt
    }
}

/// Sync metadata snapshot read from `meta` (RFC-0001 Amendment 1 §5.1).
public struct LocalSyncState: Codable, Sendable, Equatable {
    public let cursor: Int64?
    public let streamId: String?
    public let lastSelectedSessionKey: String?
    public let schemaVersion: Int

    public init(
        cursor: Int64?,
        streamId: String?,
        lastSelectedSessionKey: String?,
        schemaVersion: Int
    ) {
        self.cursor = cursor
        self.streamId = streamId
        self.lastSelectedSessionKey = lastSelectedSessionKey
        self.schemaVersion = schemaVersion
    }
}

/// Per-session message write payload for `LocalEventWriteBatch`.
public struct LocalMessageUpsert: Sendable, Equatable {
    public let sessionKey: String
    public let messages: [ChatMessage]
    /// Optional contiguous `ingest_sequence` range proven by this REST page or ordered replay.
    /// Leave `nil` for unsequenced live frames so gaps are never falsely sealed.
    public let coveredRange: LocalCoverageInterval?
    /// When `true`, clears existing messages and coverage for `sessionKey` before inserting.
    public let replaceAll: Bool

    public init(
        sessionKey: String,
        messages: [ChatMessage],
        coveredRange: LocalCoverageInterval? = nil,
        replaceAll: Bool = false
    ) {
        self.sessionKey = sessionKey
        self.messages = messages
        self.coveredRange = coveredRange
        self.replaceAll = replaceAll
    }
}

/// Explicit cursor + `streamId` update applied atomically inside a `LocalEventWriteBatch`.
public struct LocalCursorUpdate: Sendable, Equatable {
    public let cursor: Int64?
    public let streamId: String?

    public init(cursor: Int64?, streamId: String?) {
        self.cursor = cursor
        self.streamId = streamId
    }
}

/// Explicit update for `meta.last_selected_session_key` inside a `LocalEventWriteBatch`.
public struct LocalSelectionUpdate: Sendable, Equatable {
    public let sessionKey: String?

    public init(sessionKey: String?) {
        self.sessionKey = sessionKey
    }
}

/// Explicit deletion of a single message row inside a `LocalEventWriteBatch`.
public struct LocalMessageDeletion: Sendable, Equatable {
    public let sessionKey: String
    public let serverMessageId: String

    public init(sessionKey: String, serverMessageId: String) {
        self.sessionKey = sessionKey
        self.serverMessageId = serverMessageId
    }
}

public struct LocalOutboxRemoval: Sendable, Equatable {
    public let sessionKey: String
    public let clientMessageId: String

    public init(sessionKey: String, clientMessageId: String) {
        self.sessionKey = sessionKey
        self.clientMessageId = clientMessageId
    }
}

/// Atomic event batch committed in a single SQLite transaction by the single writer (`EventRouter`).
/// Cursor advancement (`cursorUpdate`) commits together with data mutations and rolls back if any
/// mutation fails.
public struct LocalEventWriteBatch: Sendable, Equatable {
    var cutoverAccountUserId: String? = nil
    public var upsertedSessions: [LocalSessionRow]
    public var deletedSessionKeys: [String]
    public var replacedWorkspaceJids: Set<String>
    public var workspacesSnapshotUpdate: [WorkspaceGroup]?
    public var messageBatches: [LocalMessageUpsert]
    public var deletedMessages: [LocalMessageDeletion]
    public var enqueuedOutbox: [LocalOutboxEntry]
    public var removedOutboxClientMessageIds: [String]
    public var removedOutboxMatches: [LocalOutboxRemoval]
    public var readAnchorUpdates: [String: LocalReadAnchor?]
    public var cursorUpdate: LocalCursorUpdate?
    public var lastSelectedSessionKeyUpdate: LocalSelectionUpdate?

    public init(
        upsertedSessions: [LocalSessionRow] = [],
        deletedSessionKeys: [String] = [],
        replacedWorkspaceJids: Set<String> = [],
        workspacesSnapshotUpdate: [WorkspaceGroup]? = nil,
        messageBatches: [LocalMessageUpsert] = [],
        deletedMessages: [LocalMessageDeletion] = [],
        enqueuedOutbox: [LocalOutboxEntry] = [],
        removedOutboxClientMessageIds: [String] = [],
        removedOutboxMatches: [LocalOutboxRemoval] = [],
        readAnchorUpdates: [String: LocalReadAnchor?] = [:],
        cursorUpdate: LocalCursorUpdate? = nil,
        lastSelectedSessionKeyUpdate: LocalSelectionUpdate? = nil
    ) {
        self.upsertedSessions = upsertedSessions
        self.deletedSessionKeys = deletedSessionKeys
        self.replacedWorkspaceJids = replacedWorkspaceJids
        self.workspacesSnapshotUpdate = workspacesSnapshotUpdate
        self.messageBatches = messageBatches
        self.deletedMessages = deletedMessages
        self.enqueuedOutbox = enqueuedOutbox
        self.removedOutboxClientMessageIds = removedOutboxClientMessageIds
        self.removedOutboxMatches = removedOutboxMatches
        self.readAnchorUpdates = readAnchorUpdates
        self.cursorUpdate = cursorUpdate
        self.lastSelectedSessionKeyUpdate = lastSelectedSessionKeyUpdate
    }

    public var hasMutations: Bool {
        cutoverAccountUserId != nil
            || !upsertedSessions.isEmpty
            || !deletedSessionKeys.isEmpty
            || !replacedWorkspaceJids.isEmpty
            || workspacesSnapshotUpdate != nil
            || !messageBatches.isEmpty
            || !deletedMessages.isEmpty
            || !enqueuedOutbox.isEmpty
            || !removedOutboxClientMessageIds.isEmpty
            || !removedOutboxMatches.isEmpty
            || !readAnchorUpdates.isEmpty
            || cursorUpdate != nil
            || lastSelectedSessionKeyUpdate != nil
    }
}
