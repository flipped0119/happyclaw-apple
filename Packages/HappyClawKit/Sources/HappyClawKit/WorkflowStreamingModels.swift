import Foundation

// MARK: - Live Workflow & Task Streaming Models (Mirrors shared/stream-event.ts & src/web.ts)

/// Cumulative SDK task telemetry attached to `task_progress` / `task_notification` events
/// and `stream_snapshot.taskStates[id].usage`.
public struct SDKTaskUsage: Codable, Sendable, Equatable {
    public let totalTokens: Int
    public let toolUses: Int
    public let durationMs: Int

    public init(totalTokens: Int = 0, toolUses: Int = 0, durationMs: Int = 0) {
        self.totalTokens = totalTokens
        self.toolUses = toolUses
        self.durationMs = durationMs
    }

    private enum CodingKeys: String, CodingKey {
        case totalTokens
        case toolUses
        case durationMs
    }

    private enum SnakeKeys: String, CodingKey {
        case total_tokens
        case tool_uses
        case duration_ms
    }

    public init(from decoder: Decoder) throws {
        let camel = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeKeys.self)
        let decodedTokens = camel.decodeLossyInt(forKey: .totalTokens)
            ?? snake.decodeLossyInt(forKey: .total_tokens)
        let decodedToolUses = camel.decodeLossyInt(forKey: .toolUses)
            ?? snake.decodeLossyInt(forKey: .tool_uses)
        let decodedDuration = camel.decodeLossyInt(forKey: .durationMs)
            ?? snake.decodeLossyInt(forKey: .duration_ms)
        guard decodedTokens != nil || decodedToolUses != nil || decodedDuration != nil else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "SDKTaskUsage contains no recognized numeric usage fields"
                )
            )
        }
        totalTokens = decodedTokens ?? 0
        toolUses = decodedToolUses ?? 0
        durationMs = decodedDuration ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(totalTokens, forKey: .totalTokens)
        try container.encode(toolUses, forKey: .toolUses)
        try container.encode(durationMs, forKey: .durationMs)
    }
}

/// Incremental state patch emitted by SDK `task_updated` events (`shared/stream-event.ts`).
public struct StreamTaskPatch: Codable, Sendable, Equatable {
    public let status: String?
    public let description: String?
    public let endTime: TimeInterval?
    public let totalPausedMs: Int?
    public let error: String?
    public let isBackgrounded: Bool?

    public init(
        status: String? = nil,
        description: String? = nil,
        endTime: TimeInterval? = nil,
        totalPausedMs: Int? = nil,
        error: String? = nil,
        isBackgrounded: Bool? = nil
    ) {
        self.status = status
        self.description = description
        self.endTime = endTime
        self.totalPausedMs = totalPausedMs
        self.error = error
        self.isBackgrounded = isBackgrounded
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case description
        case endTime = "end_time"
        case totalPausedMs = "total_paused_ms"
        case error
        case isBackgrounded = "is_backgrounded"
    }

    private enum CamelKeys: String, CodingKey {
        case endTime
        case totalPausedMs
        case isBackgrounded
    }

    public init(from decoder: Decoder) throws {
        let snake = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: CamelKeys.self)
        status = try? snake.decodeIfPresent(String.self, forKey: .status)
        description = try? snake.decodeIfPresent(String.self, forKey: .description)
        endTime = snake.decodeLossyTimeInterval(forKey: .endTime)
            ?? camel.decodeLossyTimeInterval(forKey: .endTime)
        totalPausedMs = snake.decodeLossyInt(forKey: .totalPausedMs)
            ?? camel.decodeLossyInt(forKey: .totalPausedMs)
        error = try? snake.decodeIfPresent(String.self, forKey: .error)
        isBackgrounded = (try? snake.decodeIfPresent(Bool.self, forKey: .isBackgrounded))
            ?? (try? camel.decodeIfPresent(Bool.self, forKey: .isBackgrounded))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(endTime, forKey: .endTime)
        try container.encodeIfPresent(totalPausedMs, forKey: .totalPausedMs)
        try container.encodeIfPresent(error, forKey: .error)
        try container.encodeIfPresent(isBackgrounded, forKey: .isBackgrounded)
    }
}

/// One task entry restored from server `stream_snapshot.snapshot.taskStates` (`src/web.ts`).
public struct StreamSnapshotTaskState: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let status: String
    public let subagentType: String?
    public let taskType: String?
    public let workflowName: String?
    public let workflowRun: WorkflowRunSnapshot?
    public let usage: SDKTaskUsage?
    public let latestSummary: String?
    public let lastToolName: String?
    public let updatedAt: TimeInterval?

    public init(
        id: String,
        title: String = "",
        status: String = "running",
        subagentType: String? = nil,
        taskType: String? = nil,
        workflowName: String? = nil,
        workflowRun: WorkflowRunSnapshot? = nil,
        usage: SDKTaskUsage? = nil,
        latestSummary: String? = nil,
        lastToolName: String? = nil,
        updatedAt: TimeInterval? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.subagentType = subagentType
        self.taskType = taskType
        self.workflowName = workflowName
        self.workflowRun = workflowRun
        self.usage = usage
        self.latestSummary = latestSummary
        self.lastToolName = lastToolName
        self.updatedAt = updatedAt
    }

    /// True when this task represents a dynamic Claude Code Workflow run.
    public var isWorkflowTask: Bool {
        workflowRun != nil || taskType == "local_workflow"
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case status
        case subagentType
        case taskType
        case workflowName
        case workflowRun
        case usage
        case latestSummary
        case lastToolName
        case updatedAt
    }

    private enum AltKeys: String, CodingKey {
        case subagent_type
        case task_type
        case workflow_name
        case workflow_run
        case sdkTaskUsage
        case sdk_task_usage
        case latest_summary
        case last_tool_name
        case updated_at
    }

    public init(from decoder: Decoder) throws {
        let camel = try decoder.container(keyedBy: CodingKeys.self)
        let alt = try decoder.container(keyedBy: AltKeys.self)

        let decodedWorkflowRun = (try? camel.decodeIfPresent(WorkflowRunSnapshot.self, forKey: .workflowRun))
            ?? (try? alt.decodeIfPresent(WorkflowRunSnapshot.self, forKey: .workflow_run))
        let explicitId = (try? camel.decodeIfPresent(String.self, forKey: .id))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedId: String
        if let explicitId, !explicitId.isEmpty {
            resolvedId = explicitId
        } else if let runId = decodedWorkflowRun?.taskId.trimmingCharacters(in: .whitespacesAndNewlines), !runId.isEmpty {
            resolvedId = runId
        } else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "StreamSnapshotTaskState requires a non-empty id"
                )
            )
        }

        let decodedWorkflowName = (try? camel.decodeIfPresent(String.self, forKey: .workflowName))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .workflow_name))

        id = resolvedId
        workflowRun = decodedWorkflowRun
        workflowName = decodedWorkflowName
        title = (try? camel.decodeIfPresent(String.self, forKey: .title))
            ?? decodedWorkflowName
            ?? decodedWorkflowRun?.summary
            ?? ""
        status = (try? camel.decodeIfPresent(String.self, forKey: .status))
            ?? decodedWorkflowRun?.status
            ?? "unknown"
        subagentType = (try? camel.decodeIfPresent(String.self, forKey: .subagentType))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .subagent_type))
        taskType = (try? camel.decodeIfPresent(String.self, forKey: .taskType))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .task_type))
        usage = (try? camel.decodeIfPresent(SDKTaskUsage.self, forKey: .usage))
            ?? (try? alt.decodeIfPresent(SDKTaskUsage.self, forKey: .sdkTaskUsage))
            ?? (try? alt.decodeIfPresent(SDKTaskUsage.self, forKey: .sdk_task_usage))
        latestSummary = (try? camel.decodeIfPresent(String.self, forKey: .latestSummary))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .latest_summary))
        lastToolName = (try? camel.decodeIfPresent(String.self, forKey: .lastToolName))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .last_tool_name))
        updatedAt = camel.decodeLossyTimeInterval(forKey: .updatedAt)
            ?? alt.decodeLossyTimeInterval(forKey: .updated_at)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(subagentType, forKey: .subagentType)
        try container.encodeIfPresent(taskType, forKey: .taskType)
        try container.encodeIfPresent(workflowName, forKey: .workflowName)
        try container.encodeIfPresent(workflowRun, forKey: .workflowRun)
        try container.encodeIfPresent(usage, forKey: .usage)
        try container.encodeIfPresent(latestSummary, forKey: .latestSummary)
        try container.encodeIfPresent(lastToolName, forKey: .lastToolName)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}
