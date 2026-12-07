import Foundation

/// One persisted chat row (REST page, WS `new_message`, optimistic echo or cache entry).
/// Fields are `var` so call sites derive a variant with `with { ... }` instead of
/// re-listing every field, which silently dropped newly added fields.
public struct ChatMessage: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var chatJid: String
    public var sender: String
    public var senderName: String
    public var content: String
    public var timestamp: String
    public var isFromMe: Bool
    public var turnId: String?
    public var hasTrace: Bool?
    public var deliveryStatus: String?
    public var deliveryMode: String?
    public var deliveryUpdatedAt: String?
    public var deliveryRunId: String?
    public var clientMessageId: String?
    public var sourceKind: String?
    public var finalizationReason: String?
    public var steps: [StreamingStep]?
    public var attachments: [MessageAttachment]?
    public var workflowRuns: [WorkflowRunSnapshot]?
    /// Server ingest order (`ingest_sequence`): unique per session, unlike `timestamp`.
    /// Present on REST pages; `nil` on WS frames, optimistic rows and old caches.
    public var ingestSequence: Int?

    enum CodingKeys: String, CodingKey {
        case id, sender, content, timestamp, steps, attachments
        case ingestSequence = "ingest_sequence"
        case chatJid = "chat_jid"
        case senderName = "sender_name"
        case isFromMe = "is_from_me"
        case turnId = "turn_id"
        case hasTrace = "has_trace"
        case deliveryStatus = "delivery_status"
        case deliveryMode = "delivery_mode"
        case deliveryUpdatedAt = "delivery_updated_at"
        case clientMessageId = "client_message_id"
        case deliveryRunId = "delivery_run_id"
        case sourceKind = "source_kind"
        case finalizationReason = "finalization_reason"
        case workflowRuns = "workflow_runs"
    }

    public init(
        id: String,
        chatJid: String,
        sender: String,
        senderName: String,
        content: String,
        timestamp: String,
        isFromMe: Bool,
        turnId: String? = nil,
        hasTrace: Bool? = nil,
        deliveryStatus: String? = nil,
        deliveryMode: String? = nil,
        deliveryUpdatedAt: String? = nil,
        deliveryRunId: String? = nil,
        clientMessageId: String? = nil,
        sourceKind: String? = nil,
        finalizationReason: String? = nil,
        steps: [StreamingStep]? = nil,
        attachments: [MessageAttachment]? = nil,
        workflowRuns: [WorkflowRunSnapshot]? = nil,
        ingestSequence: Int? = nil
    ) {
        self.id = id
        self.chatJid = chatJid
        self.sender = sender
        self.senderName = senderName
        self.content = content
        self.timestamp = timestamp
        self.isFromMe = isFromMe
        self.turnId = turnId
        self.hasTrace = hasTrace
        self.deliveryStatus = deliveryStatus
        self.deliveryMode = deliveryMode
        self.deliveryUpdatedAt = deliveryUpdatedAt
        self.deliveryRunId = deliveryRunId
        self.clientMessageId = clientMessageId
        self.sourceKind = sourceKind
        self.finalizationReason = finalizationReason
        self.steps = steps
        self.attachments = attachments
        self.workflowRuns = workflowRuns
        self.ingestSequence = ingestSequence
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        ingestSequence = try? container.decodeIfPresent(Int.self, forKey: .ingestSequence)
        chatJid = (try? container.decodeIfPresent(String.self, forKey: .chatJid)) ?? ""
        sender = (try? container.decodeIfPresent(String.self, forKey: .sender)) ?? ""
        senderName = (try? container.decodeIfPresent(String.self, forKey: .senderName)) ?? ""
        content = (try? container.decodeIfPresent(String.self, forKey: .content)) ?? ""
        let decodedDeliveryUpdatedAt = try? container.decodeIfPresent(String.self, forKey: .deliveryUpdatedAt)
        let decodedTimestamp = (try? container.decodeIfPresent(String.self, forKey: .timestamp)) ?? ""
        // Fall back to deliveryUpdatedAt when timestamp is omitted on sparse frames;
        // mergeMessageLists also excludes empty timestamps from pagination window bounds.
        timestamp = decodedTimestamp.isEmpty ? (decodedDeliveryUpdatedAt ?? "") : decodedTimestamp
        if let boolVal = try? container.decodeIfPresent(Bool.self, forKey: .isFromMe) {
            isFromMe = boolVal
        } else if let intVal = try? container.decodeIfPresent(Int.self, forKey: .isFromMe) {
            isFromMe = intVal != 0
        } else {
            isFromMe = false
        }
        turnId = try? container.decodeIfPresent(String.self, forKey: .turnId)
        if let boolVal = try? container.decodeIfPresent(Bool.self, forKey: .hasTrace) {
            hasTrace = boolVal
        } else if let intVal = try? container.decodeIfPresent(Int.self, forKey: .hasTrace) {
            hasTrace = intVal != 0
        } else {
            hasTrace = nil
        }
        deliveryStatus = try? container.decodeIfPresent(String.self, forKey: .deliveryStatus)
        deliveryMode = try? container.decodeIfPresent(String.self, forKey: .deliveryMode)
        deliveryUpdatedAt = decodedDeliveryUpdatedAt
        deliveryRunId = try? container.decodeIfPresent(String.self, forKey: .deliveryRunId)
        clientMessageId = try? container.decodeIfPresent(String.self, forKey: .clientMessageId)
        sourceKind = try? container.decodeIfPresent(String.self, forKey: .sourceKind)
        finalizationReason = try? container.decodeIfPresent(String.self, forKey: .finalizationReason)
        // Auxiliary metadata must never drop a persisted assistant reply or fail a REST message page decode.
        steps = try? container.decodeIfPresent([StreamingStep].self, forKey: .steps)
        workflowRuns = try? container.decodeIfPresent([WorkflowRunSnapshot].self, forKey: .workflowRuns)

        // HappyClaw server stores `attachments` as a JSON-encoded string in SQLite & REST/WS payloads,
        // while optimistic/local payloads may encode it directly as a JSON array. Support both.
        if let decodedArray = try? container.decodeIfPresent([MessageAttachment].self, forKey: .attachments),
           !decodedArray.isEmpty {
            attachments = decodedArray
        } else if let rawString = try? container.decodeIfPresent(String.self, forKey: .attachments),
                  !rawString.isEmpty,
                  let data = rawString.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode([MessageAttachment].self, from: data),
                  !parsed.isEmpty {
            attachments = parsed
        } else {
            attachments = nil
        }
    }

    /// System marker message persisted by the backend (e.g. `query_interrupted`, `context_reset`, `agent_error:...`).
    public var isSystemMessage: Bool {
        sender == "__system__"
    }

    /// Whether this assistant reply was truncated by an explicit user interruption.
    public var isInterruptedPartial: Bool {
        sourceKind == "interrupt_partial" || finalizationReason == "interrupted"
    }

    public struct SystemMessagePresentation: Sendable, Equatable {
        public enum Style: Sendable, Equatable {
            case divider
            case error
        }
        public var style: Style
        public var text: String

        public init(style: Style, text: String) {
            self.style = style
            self.text = text
        }
    }

    /// Maps backend `__system__` marker payloads to human-readable divider/error banners (1:1 with Web `system-message-registry.ts`).
    public var systemMessagePresentation: SystemMessagePresentation? {
        guard isSystemMessage else { return nil }
        if content == "context_reset" {
            return SystemMessagePresentation(style: .divider, text: "上下文已清除")
        }
        if content.hasPrefix("context_reset:") {
            return SystemMessagePresentation(style: .divider, text: String(content.dropFirst("context_reset:".count)))
        }
        if content == "context_fresh_window" {
            return SystemMessagePresentation(style: .divider, text: "已开启新上下文窗口（零摘要换窗）")
        }
        if content.hasPrefix("[HAPPYCLAW_FRESH_WINDOW_HANDOFF]") {
            return SystemMessagePresentation(style: .divider, text: "新窗口交接说明（零摘要）")
        }
        if content == "query_interrupted" {
            return SystemMessagePresentation(style: .divider, text: "已停止")
        }
        if content.hasPrefix("agent_error:") {
            return SystemMessagePresentation(style: .error, text: String(content.dropFirst("agent_error:".count)))
        }
        if content.hasPrefix("agent_max_retries:") {
            return SystemMessagePresentation(style: .error, text: String(content.dropFirst("agent_max_retries:".count)))
        }
        if content.hasPrefix("system_error:") {
            return SystemMessagePresentation(style: .error, text: String(content.dropFirst("system_error:".count)))
        }
        if content.hasPrefix("system_info:") {
            return SystemMessagePresentation(style: .divider, text: String(content.dropFirst("system_info:".count)))
        }
        return SystemMessagePresentation(style: .divider, text: content)
    }

    /// Queued/promoting/cancelled/subsumed user follow-ups stay in the composer queue dock
    /// rather than appearing prematurely in the durable chat transcript (1:1 with Web `message-timeline.ts`).
    public var isHiddenFollowUpInTimeline: Bool {
        guard !isFromMe, let status = deliveryStatus else { return false }
        return status == "queued" || status == "promoting" || status == "cancelled" || status == "subsumed"
    }

    /// Released follow-ups take their execution timestamp so they appear immediately after the prior answer.
    public var displayTimestamp: String {
        if !isFromMe, deliveryStatus == "released", let updated = deliveryUpdatedAt, !updated.isEmpty {
            return updated
        }
        return timestamp
    }
}

extension ChatMessage {
    /// A copy with `edit` applied; every field it does not touch is preserved.
    public func with(_ edit: (inout ChatMessage) -> Void) -> ChatMessage {
        var copy = self
        edit(&copy)
        return copy
    }
}
