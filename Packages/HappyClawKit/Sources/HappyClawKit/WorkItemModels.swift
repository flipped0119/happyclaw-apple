import Foundation

/// Verification evidence state for a work item's latest report, mirroring `WorkEvidenceStatus`
/// in HappyClaw `shared/work-items.ts`.
public enum WorkEvidenceStatus: String, Codable, Sendable, Equatable {
    case present
    case missing
    case notApplicable = "not_applicable"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self = WorkEvidenceStatus(rawValue: raw) ?? .notApplicable
    }

    /// Derives verification evidence state when the server omits `evidenceStatus` (legacy payloads
    /// or cached records). Mirrors `deriveWorkEvidenceStatus` in `shared/work-items.ts`.
    public static func derive(
        origin: String?,
        status: String,
        outcome: String?,
        lastReport: String?,
        lastEvidence: String?
    ) -> WorkEvidenceStatus {
        if let origin, !origin.isEmpty, origin != "delegated" {
            return .notApplicable
        }
        guard lastReport == "ready" else {
            return .notApplicable
        }
        if status == "ended", outcome != "completed" {
            return .notApplicable
        }
        if let evidence = lastEvidence?.trimmingCharacters(in: .whitespacesAndNewlines), !evidence.isEmpty {
            return .present
        }
        return .missing
    }
}

/// One clipped message from a worker session's transcript returned on demand via
/// `GET /api/work-items/:id?includeMessages=1&messageLimit=10`.
public struct WorkItemMessageExcerpt: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let role: String
    public let senderName: String
    public let text: String
    public let timestamp: String

    public init(
        id: String,
        role: String,
        senderName: String,
        text: String,
        timestamp: String
    ) {
        self.id = id
        self.role = role
        self.senderName = senderName
        self.text = text
        self.timestamp = timestamp
    }

    enum CodingKeys: String, CodingKey {
        case id, role, senderName, text, content, timestamp, createdAt
        case senderNameSnake = "sender_name"
        case createdAtSnake = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedRole = try c.decodeIfPresent(String.self, forKey: .role) ?? "assistant"
        role = decodedRole
        senderName = try c.decodeIfPresent(String.self, forKey: .senderName)
            ?? c.decodeIfPresent(String.self, forKey: .senderNameSnake)
            ?? (decodedRole == "assistant" ? "Worker" : "HappyClaw")
        text = try c.decodeIfPresent(String.self, forKey: .text)
            ?? c.decodeIfPresent(String.self, forKey: .content)
            ?? ""
        timestamp = try c.decodeIfPresent(String.self, forKey: .timestamp)
            ?? c.decodeIfPresent(String.self, forKey: .createdAt)
            ?? c.decodeIfPresent(String.self, forKey: .createdAtSnake)
            ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(senderName, forKey: .senderName)
        try c.encode(text, forKey: .text)
        try c.encode(timestamp, forKey: .timestamp)
    }
}

public struct WorkItemEvent: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: Int
    public let workItemId: String
    public let kind: String
    public let state: String?
    public let text: String
    public let triggerMessageId: String?
    public let createdAt: String

    public init(
        id: Int, workItemId: String, kind: String, state: String? = nil,
        text: String = "", triggerMessageId: String? = nil, createdAt: String
    ) {
        self.id = id
        self.workItemId = workItemId
        self.kind = kind
        self.state = state
        self.text = text
        self.triggerMessageId = triggerMessageId
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, workItemId, kind, state, text, triggerMessageId, createdAt
    }

    private enum LegacyKeys: String, CodingKey {
        case workItemId = "work_item_id"
        case triggerMessageId = "trigger_message_id"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        if let integer = try? c.decode(Int.self, forKey: .id) {
            id = integer
        } else {
            let number = try c.decode(Double.self, forKey: .id)
            guard number.isFinite, let integer = Int(exactly: number.rounded(.towardZero)) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "Invalid event id")
            }
            id = integer
        }
        workItemId = try c.decodeIfPresent(String.self, forKey: .workItemId)
            ?? legacy.decode(String.self, forKey: .workItemId)
        kind = try c.decode(String.self, forKey: .kind)
        state = try c.decodeIfPresent(String.self, forKey: .state)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        triggerMessageId = try c.decodeIfPresent(String.self, forKey: .triggerMessageId)
            ?? legacy.decodeIfPresent(String.self, forKey: .triggerMessageId)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
            ?? legacy.decode(String.self, forKey: .createdAt)
    }
}

/// Detail envelope returned by `GET /api/work-items/:id?includeMessages=1&messageLimit=...`.
public struct WorkItemDetailPayload: Codable, Sendable, Equatable {
    public let item: WorkItem
    public let recentMessages: [WorkItemMessageExcerpt]

    public let events: [WorkItemEvent]

    public init(item: WorkItem, recentMessages: [WorkItemMessageExcerpt] = [], events: [WorkItemEvent] = []) {
        self.events = events
        self.item = item
        self.recentMessages = recentMessages
    }

    enum CodingKeys: String, CodingKey {
        case item, events
        case recentMessages
        case recentMessagesSnake = "recent_messages"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        item = try c.decode(WorkItem.self, forKey: .item)
        let resilient = (try? c.decodeIfPresent(ResilientArray<WorkItemMessageExcerpt>.self, forKey: .recentMessages))
            ?? (try? c.decodeIfPresent(ResilientArray<WorkItemMessageExcerpt>.self, forKey: .recentMessagesSnake))
        resilient?.logDroppedIfNeeded(context: "GET /api/work-items/:id recentMessages")
        let timeline = try? c.decode(ResilientArray<WorkItemEvent>.self, forKey: .events)
        timeline?.logDroppedIfNeeded(context: "GET /api/work-items/:id events")
        events = WorkItemEvent.deduplicatedKeepingLatest(timeline?.elements ?? [])
        var seen = Set<String>()
        recentMessages = (resilient?.elements ?? []).filter { seen.insert($0.id).inserted }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(item, forKey: .item)
        if !events.isEmpty { try c.encode(events, forKey: .events) }
        if !recentMessages.isEmpty {
            try c.encode(recentMessages, forKey: .recentMessages)
        }
    }
}

public extension WorkItemEvent {
    /// Deduplicates timeline events by `id`, retaining the last occurrence (so later corrected
    /// payloads win consistently across decoding, store application, and timeline presentation).
    static func deduplicatedKeepingLatest(_ events: [WorkItemEvent]) -> [WorkItemEvent] {
        guard events.count > 1 else { return events }
        var lastIndexByID: [Int: Int] = [:]
        lastIndexByID.reserveCapacity(events.count)
        for (index, event) in events.enumerated() {
            lastIndexByID[event.id] = index
        }
        return events.enumerated().compactMap { index, event in
            lastIndexByID[event.id] == index ? event : nil
        }
    }
}

public struct WorkItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let status: String
    public let workspaceName: String?
    public let summary: String?
    public let updatedAt: String?
    public var createdAt: String? = nil
    public var workspaceJid: String? = nil
    public var agentId: String? = nil
    public var stage: String? = nil
    public var attention: String? = nil
    public var origin: String? = nil
    public var originAgentId: String? = nil
    public var endedAt: String? = nil
    public var seq: Int = 0
    public var lastEvidence: String? = nil
    public var evidenceStatus: String? = nil
    public var artifacts: [String]? = nil
    public var originSessionName: String? = nil
    public var model: String? = nil
    public var effort: String? = nil
    public var delegationDepth: Int? = nil
    public var lastReport: String? = nil
    public var outcome: String? = nil

    public var isDelegated: Bool { origin == "delegated" }
    public var isOpen: Bool { !isEnded }
    public var needsApproval: Bool { stage == "approval" || status == "waiting_human" }
    public var isEnded: Bool { status == "ended" || status == "completed" || stage == "ended" || stage == "stopped" }

    /// Resolved verification evidence status.
    /// - When the server sends a non-empty `evidenceStatus`, known values map directly and unknown
    ///   future values degrade safely to `.notApplicable` (never triggering false missing-evidence warnings).
    /// - Only when `evidenceStatus` is omitted or blank (legacy server/cache) does it derive from
    ///   `lastReport` / `lastEvidence` / `outcome`.
    public var resolvedEvidenceStatus: WorkEvidenceStatus {
        if let raw = evidenceStatus?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return WorkEvidenceStatus(rawValue: raw) ?? .notApplicable
        }
        return WorkEvidenceStatus.derive(
            origin: origin,
            status: status,
            outcome: outcome,
            lastReport: lastReport,
            lastEvidence: lastEvidence
        )
    }

    /// Retains immutable delegation execution metadata (`originSessionName`, `model`, `effort`,
    /// `delegationDepth`) from `previous` when a sparse list or WebSocket payload omits them.
    public func preservingExecutionMetadata(from previous: WorkItem) -> WorkItem {
        var merged = self
        if merged.originSessionName == nil { merged.originSessionName = previous.originSessionName }
        if merged.createdAt == nil { merged.createdAt = previous.createdAt }
        if merged.model == nil { merged.model = previous.model }
        if merged.effort == nil { merged.effort = previous.effort }
        if merged.delegationDepth == nil { merged.delegationDepth = previous.delegationDepth }
        return merged
    }

    /// Retains report/evidence fields from `previous` at equal timestamps when lifecycle state
    /// (`status` and `stage`) has not changed.
    public func preservingLeadMetadata(from previous: WorkItem) -> WorkItem {
        var merged = preservingExecutionMetadata(from: previous)
        guard merged.status == previous.status && merged.stage == previous.stage else {
            return merged
        }
        if merged.lastEvidence == nil { merged.lastEvidence = previous.lastEvidence }
        if merged.evidenceStatus == nil { merged.evidenceStatus = previous.evidenceStatus }
        if merged.artifacts == nil { merged.artifacts = previous.artifacts }
        if merged.lastReport == nil { merged.lastReport = previous.lastReport }
        if merged.outcome == nil { merged.outcome = previous.outcome }
        return merged
    }

    public var stageLabel: String {
        switch stage ?? status {
        case "approval", "waiting_human": return "待批准"
        case "answer": return "等你回答"
        case "blocked": return "受阻"
        case "failed": return "失败"
        case "stopped": return "已停止"
        case "ready": return "已完成"
        case "working", "running", "open": return "工作中"
        case "idle": return "等待中"
        case "ended", "completed": return "已结束"
        default: return status
        }
    }

    public init(
        id: String,
        title: String,
        status: String,
        workspaceName: String? = nil,
        summary: String? = nil,
        updatedAt: String? = nil,
        workspaceJid: String? = nil,
        agentId: String? = nil,
        stage: String? = nil,
        attention: String? = nil,
        origin: String? = nil,
        originAgentId: String? = nil,
        endedAt: String? = nil,
        seq: Int = 0,
        lastEvidence: String? = nil,
        evidenceStatus: String? = nil,
        artifacts: [String]? = nil,
        originSessionName: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        delegationDepth: Int? = nil,
        lastReport: String? = nil,
        outcome: String? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.workspaceName = workspaceName
        self.summary = summary
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.workspaceJid = workspaceJid
        self.agentId = agentId
        self.stage = stage
        self.attention = attention
        self.origin = origin
        self.originAgentId = originAgentId
        self.endedAt = endedAt
        self.seq = seq
        self.lastEvidence = lastEvidence
        self.evidenceStatus = evidenceStatus
        self.artifacts = artifacts
        self.originSessionName = originSessionName
        self.model = model
        self.effort = effort
        self.delegationDepth = delegationDepth
        self.lastReport = lastReport
        self.outcome = outcome
    }

    private struct MandateMetadata: Decodable {
        let delegationDepth: Int?
        let delegationDepthSnake: Int?

        enum CodingKeys: String, CodingKey {
            case delegationDepth
            case delegationDepthSnake = "delegation_depth"
        }

        var resolvedDepth: Int? { delegationDepth ?? delegationDepthSnake }
    }

    enum CodingKeys: String, CodingKey {
        case id, title, status, workspaceName, summary, lastSummary, updatedAt, workspaceJid, agentId, stage, attention
        case origin, originAgentId, parentSessionId, endedAt, seq
        case lastEvidence, evidenceStatus, artifacts, originSessionName, model, effort, delegationDepth, lastReport, outcome
        case mandate, workerModel, workerEffort
        case workspaceNameSnake = "workspace_name"
        case workspaceJidSnake = "workspace_jid"
        case agentIdSnake = "agent_id"
        case originAgentIdSnake = "origin_agent_id"
        case parentSessionIdSnake = "parent_session_id"
        case lastSummarySnake = "last_summary"
        case endedAtSnake = "ended_at"
        case createdAt
        case createdAtSnake = "created_at"
        case updatedAtSnake = "updated_at"
        case lastEvidenceSnake = "last_evidence"
        case evidenceStatusSnake = "evidence_status"
        case artifactsJSONSnake = "artifacts_json"
        case originSessionNameSnake = "origin_session_name"
        case workerModelSnake = "worker_model"
        case workerEffortSnake = "worker_effort"
        case delegationDepthSnake = "delegation_depth"
        case lastReportSnake = "last_report"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        status = try c.decode(String.self, forKey: .status)
        workspaceName = try c.decodeIfPresent(String.self, forKey: .workspaceName)
            ?? c.decodeIfPresent(String.self, forKey: .workspaceNameSnake)
        summary = try c.decodeIfPresent(String.self, forKey: .lastSummary)
            ?? c.decodeIfPresent(String.self, forKey: .lastSummarySnake)
            ?? c.decodeIfPresent(String.self, forKey: .summary)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
            ?? c.decodeIfPresent(String.self, forKey: .createdAtSnake)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
            ?? c.decodeIfPresent(String.self, forKey: .updatedAtSnake)
        workspaceJid = try c.decodeIfPresent(String.self, forKey: .workspaceJid)
            ?? c.decodeIfPresent(String.self, forKey: .workspaceJidSnake)
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId)
            ?? c.decodeIfPresent(String.self, forKey: .agentIdSnake)
        stage = try c.decodeIfPresent(String.self, forKey: .stage)
        attention = try c.decodeIfPresent(String.self, forKey: .attention)
        origin = try c.decodeIfPresent(String.self, forKey: .origin)
        originAgentId = try c.decodeIfPresent(String.self, forKey: .originAgentId)
            ?? c.decodeIfPresent(String.self, forKey: .originAgentIdSnake)
            ?? c.decodeIfPresent(String.self, forKey: .parentSessionId)
            ?? c.decodeIfPresent(String.self, forKey: .parentSessionIdSnake)
        endedAt = try c.decodeIfPresent(String.self, forKey: .endedAt)
            ?? c.decodeIfPresent(String.self, forKey: .endedAtSnake)
        seq = try c.decodeIfPresent(Int.self, forKey: .seq) ?? 0
        lastEvidence = try c.decodeIfPresent(String.self, forKey: .lastEvidence)
            ?? c.decodeIfPresent(String.self, forKey: .lastEvidenceSnake)
        evidenceStatus = try c.decodeIfPresent(String.self, forKey: .evidenceStatus)
            ?? c.decodeIfPresent(String.self, forKey: .evidenceStatusSnake)
        artifacts = Self.decodeArtifacts(from: c)
        originSessionName = try c.decodeIfPresent(String.self, forKey: .originSessionName)
            ?? c.decodeIfPresent(String.self, forKey: .originSessionNameSnake)
        model = try c.decodeIfPresent(String.self, forKey: .model)
            ?? c.decodeIfPresent(String.self, forKey: .workerModel)
            ?? c.decodeIfPresent(String.self, forKey: .workerModelSnake)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
            ?? c.decodeIfPresent(String.self, forKey: .workerEffort)
            ?? c.decodeIfPresent(String.self, forKey: .workerEffortSnake)
        let mandateMeta = try? c.decodeIfPresent(MandateMetadata.self, forKey: .mandate)
        delegationDepth = (try? c.decodeIfPresent(Int.self, forKey: .delegationDepth))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .delegationDepthSnake))
            ?? mandateMeta?.resolvedDepth
        lastReport = try c.decodeIfPresent(String.self, forKey: .lastReport)
            ?? c.decodeIfPresent(String.self, forKey: .lastReportSnake)
        outcome = try c.decodeIfPresent(String.self, forKey: .outcome)
    }

    private static func decodeArtifacts(from container: KeyedDecodingContainer<CodingKeys>) -> [String]? {
        if let direct = try? container.decodeIfPresent([String].self, forKey: .artifacts) {
            return direct
        }
        if let snakeDirect = try? container.decodeIfPresent([String].self, forKey: .artifactsJSONSnake) {
            return snakeDirect
        }
        let rawJSON = (try? container.decodeIfPresent(String.self, forKey: .artifacts))
            ?? (try? container.decodeIfPresent(String.self, forKey: .artifactsJSONSnake))
        if let rawJSON, !rawJSON.isEmpty, let data = rawJSON.data(using: .utf8),
           let parsed = try? JSONDecoder().decode([String].self, from: data) {
            return parsed
        }
        return nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(workspaceName, forKey: .workspaceName)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(workspaceJid, forKey: .workspaceJid)
        try c.encodeIfPresent(agentId, forKey: .agentId)
        try c.encodeIfPresent(stage, forKey: .stage)
        try c.encodeIfPresent(attention, forKey: .attention)
        try c.encodeIfPresent(origin, forKey: .origin)
        try c.encodeIfPresent(originAgentId, forKey: .originAgentId)
        try c.encodeIfPresent(endedAt, forKey: .endedAt)
        try c.encode(seq, forKey: .seq)
        try c.encodeIfPresent(lastEvidence, forKey: .lastEvidence)
        try c.encodeIfPresent(evidenceStatus, forKey: .evidenceStatus)
        try c.encodeIfPresent(artifacts, forKey: .artifacts)
        try c.encodeIfPresent(originSessionName, forKey: .originSessionName)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(effort, forKey: .effort)
        try c.encodeIfPresent(delegationDepth, forKey: .delegationDepth)
        try c.encodeIfPresent(lastReport, forKey: .lastReport)
        try c.encodeIfPresent(outcome, forKey: .outcome)
    }
}
