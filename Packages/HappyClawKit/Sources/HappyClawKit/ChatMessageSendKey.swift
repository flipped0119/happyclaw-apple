import Foundation

extension ChatMessage {
    /// Whether this row is a client-local ephemeral placeholder (`reply-*`, `local-*`, `pending-*`)
    /// that must never be persisted to SQLite/disk caches, imported from legacy caches, or treated
    /// as a confirmed server cursor. Worker report callbacks (`work_item_input`) are server records
    /// even when their server ID carries one of those prefixes.
    public var isEphemeralLocalPlaceholder: Bool {
        guard !isWorkItemInputReport else { return false }
        return id.hasPrefix("reply-") || id.hasPrefix("local-") || id.hasPrefix("pending-")
    }

    /// Whether this row is a client-local optimistic or synthetic placeholder awaiting
    /// confirmation/persistence from the server.
    public var isOptimistic: Bool {
        guard !isWorkItemInputReport else { return false }
        if isEphemeralLocalPlaceholder {
            return true
        }
        if !isFromMe, let status = deliveryStatus, status == "sending" || status == "failed" {
            return true
        }
        return false
    }

    /// Whether this row can represent a user-sent outgoing echo eligible to acknowledge
    /// a pending outbox message or replace an optimistic `local-*` placeholder.
    /// Worker report callbacks (`work_item_input`) arrive with `isFromMe == false` on the wire
    /// and must never acknowledge or overwrite pending outgoing user messages.
    public var isEligibleForOutgoingEchoMatch: Bool {
        !isFromMe && !isWorkItemInputReport
    }

    /// Stable UI identity across optimistic/synthetic → server-persisted replacement (Alma PM-364).
    ///
    /// - Outgoing user messages carry `clientMessageId` from the pending outbox bubble through
    ///   `local-*` echoes, WebSocket `new_message`, REST pages and SWR caches, so the bubble's
    ///   list identity, height measurement, fold state and entrance animation stay continuous.
    /// - Streaming/synthetic assistant replies (`reply-<runId>`) and their persisted terminal rows
    ///   share `deliveryRunId` (when non-empty and not an independent scheduled task result).
    ///   `ChatRowKeys.keyed(_:)` guarantees uniqueness if a single run emits multiple rows.
    /// - All other rows identify by their own `id`.
    public var sendKey: String {
        if isEligibleForOutgoingEchoMatch, let clientId = clientMessageId, !clientId.isEmpty {
            return "client:\(clientId)"
        }
        if isFromMe, !isSystemMessage, sourceKind != "scheduled_task_result",
           let runId = deliveryRunId, !runId.isEmpty {
            return "run:\(runId)"
        }
        return id
    }
}

/// One chat list row bound to its stable, unique row key (`sendKey`, with deterministic fallback).
public struct KeyedChatMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let message: ChatMessage

    public init(id: String, message: ChatMessage) {
        self.id = id
        self.message = message
    }
}

/// Assigns stable, guaranteed-unique view/data-source keys to a chat message timeline.
public enum ChatRowKeys {
    /// Returns every message in `messages` paired with a unique row key derived from `sendKey`.
    /// If two rows share one `sendKey` (e.g. multiple rows from one run or a brief duplicate),
    /// the second falls back to `message.id`, then `"\(message.id)#\(index)"` so diffable
    /// data sources and `ForEach` never see duplicate identifiers.
    public static func keyed<Messages: Sequence>(_ messages: Messages) -> [KeyedChatMessage]
    where Messages.Element == ChatMessage {
        var seen = Set<String>()
        var result: [KeyedChatMessage] = []
        result.reserveCapacity(messages.underestimatedCount)
        for (index, message) in messages.enumerated() {
            var key = message.sendKey
            if !seen.insert(key).inserted {
                key = message.id
                if !seen.insert(key).inserted {
                    key = "\(message.id)#\(index)"
                    seen.insert(key)
                }
            }
            result.append(KeyedChatMessage(id: key, message: message))
        }
        return result
    }

    /// Computes the exact same `KeyedChatMessage` identities as `keyed(full)[startIndex...]`,
    /// seeding collision state from `full[..<startIndex]` without allocating rows outside the window.
    /// Guarantees row keys stay identical between full-timeline lookups (search jump, viewport
    /// resolver) and windowed list slices even when two rows of the same `deliveryRunId` straddle
    /// the render-window boundary.
    public static func keyedSlice(of full: [ChatMessage], startIndex: Int) -> [KeyedChatMessage] {
        let clampedStart = min(max(0, startIndex), full.count)
        guard clampedStart > 0 else { return keyed(full) }
        var seen = Set<String>()
        seen.reserveCapacity(full.count)
        for index in 0..<clampedStart {
            let message = full[index]
            var key = message.sendKey
            if !seen.insert(key).inserted {
                key = message.id
                if !seen.insert(key).inserted {
                    key = "\(message.id)#\(index)"
                    seen.insert(key)
                }
            }
        }
        var result: [KeyedChatMessage] = []
        result.reserveCapacity(full.count - clampedStart)
        for index in clampedStart..<full.count {
            let message = full[index]
            var key = message.sendKey
            if !seen.insert(key).inserted {
                key = message.id
                if !seen.insert(key).inserted {
                    key = "\(message.id)#\(index)"
                    seen.insert(key)
                }
            }
            result.append(KeyedChatMessage(id: key, message: message))
        }
        return result
    }

    /// Maps each `message.id` in `messages` to its unique row key (keeping first occurrence).
    public static func keyMap<Messages: Sequence>(for messages: Messages) -> [String: String]
    where Messages.Element == ChatMessage {
        var map: [String: String] = [:]
        for row in keyed(messages) where map[row.message.id] == nil {
            map[row.message.id] = row.id
        }
        return map
    }

    /// Resolves a message id (or an already-resolved row key) to its row key in `messages`.
    /// Returns `messageId` unchanged when not present in `messages`.
    public static func key<Messages: Sequence>(of messageId: String, in messages: Messages) -> String
    where Messages.Element == ChatMessage {
        for row in keyed(messages) {
            if row.message.id == messageId || row.id == messageId {
                return row.id
            }
        }
        return messageId
    }
}
