import Foundation

/// Lifecycle status of an SDK background task (`local_bash`, monitor, sub-agent, workflow).
/// Preserves unknown future server values via `.unknown(String)` for forward compatibility.
public enum SessionBackgroundTaskStatus: RawRepresentable, Codable, Hashable, Sendable, Equatable {
    case running
    case completed
    case failed
    case stopped
    case unknown(String)

    public init(rawValue: String) {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "running":
            self = .running
        case "completed":
            self = .completed
        case "failed":
            self = .failed
        case "stopped":
            self = .stopped
        default:
            self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .running: return "running"
        case .completed: return "completed"
        case .failed: return "failed"
        case .stopped: return "stopped"
        case let .unknown(raw): return raw
        }
    }

    public var isRunning: Bool {
        self == .running
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Resource usage statistics reported for an SDK background task.
public struct SessionBackgroundTaskUsage: Codable, Sendable, Equatable, Hashable {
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
        case totalTokensSnake = "total_tokens"
        case toolUsesSnake = "tool_uses"
        case durationMsSnake = "duration_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        totalTokens = Self.decodeInt(c, primary: .totalTokens, fallback: .totalTokensSnake) ?? 0
        toolUses = Self.decodeInt(c, primary: .toolUses, fallback: .toolUsesSnake) ?? 0
        durationMs = Self.decodeInt(c, primary: .durationMs, fallback: .durationMsSnake) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(totalTokens, forKey: .totalTokens)
        try c.encode(toolUses, forKey: .toolUses)
        try c.encode(durationMs, forKey: .durationMs)
    }

    private static func decodeInt(
        _ c: KeyedDecodingContainer<CodingKeys>,
        primary: CodingKeys,
        fallback: CodingKeys
    ) -> Int? {
        if let v = try? c.decodeIfPresent(Int.self, forKey: primary) { return v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: primary),
           v.isFinite, let exact = Int(exactly: v.rounded()) { return exact }
        if let v = try? c.decodeIfPresent(Int.self, forKey: fallback) { return v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: fallback),
           v.isFinite, let exact = Int(exactly: v.rounded()) { return exact }
        return nil
    }
}

/// Public representation of an SDK background task within a HappyClaw session
/// (`GET /api/groups/:jid/agents/:agentId/background-tasks` & WS `background_tasks_updated`).
public struct SessionBackgroundTask: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: String
    public let taskType: String
    public let title: String
    public let command: String?
    public let status: SessionBackgroundTaskStatus
    /// Epoch milliseconds when the task started.
    public let startedAt: Int64
    /// Epoch milliseconds when the task was last updated.
    public let updatedAt: Int64
    /// Epoch milliseconds when the task finished (nil while running).
    public let endedAt: Int64?
    public let summary: String?
    public let hasOutputFile: Bool
    public let lastToolName: String?
    public let usage: SessionBackgroundTaskUsage?

    public let subagentType: String?
    public let hasLiveOutput: Bool
    public let hasSubagentTrace: Bool

    public static let mcpKindLabel = "MCP 任务"
    public static let defaultMCPTaskTitle = "后台 MCP 任务"

    public static func isMCPTaskType(_ taskType: String) -> Bool {
        taskType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("mcp_")
    }

    public var isMCPTask: Bool { Self.isMCPTaskType(taskType) }

    public static func defaultTitle(for taskType: String) -> String {
        if isMCPTaskType(taskType) { return defaultMCPTaskTitle }
        switch taskType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "local_bash": return "后台命令"
        case "monitor": return "监视器"
        case let type where type.hasPrefix("monitor_"): return "监视器"
        case "local_agent", "remote_agent", "in_process_teammate": return "后台子代理"
        case "local_workflow": return "工作流"
        default: return "后台任务"
        }
    }

    public static func isReplaceableDefaultTitle(_ title: String) -> Bool {
        ["", "后台命令", "后台任务", "后台子代理", defaultMCPTaskTitle, "监视器", "Task"]
            .contains(title.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public var resolvedTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultTitle(for: taskType) : trimmed
    }

    public var isSubagentTask: Bool {
        taskType == "local_agent" || taskType == "remote_agent" || taskType == "in_process_teammate"
    }

    public var supportsLiveShellOutput: Bool {
        taskType == "local_bash" || taskType == "monitor" || taskType.hasPrefix("monitor_")
    }

    public var startedAtDate: Date {
        Date(timeIntervalSince1970: Double(startedAt) / 1000.0)
    }

    public var updatedAtDate: Date {
        Date(timeIntervalSince1970: Double(updatedAt) / 1000.0)
    }

    public var endedAtDate: Date? {
        endedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
    }

    public init(
        id: String,
        taskType: String,
        title: String,
        command: String? = nil,
        status: SessionBackgroundTaskStatus,
        startedAt: Int64,
        updatedAt: Int64,
        endedAt: Int64? = nil,
        summary: String? = nil,
        hasOutputFile: Bool = false,
        lastToolName: String? = nil,
        usage: SessionBackgroundTaskUsage? = nil,
        subagentType: String? = nil,
        hasLiveOutput: Bool = false,
        hasSubagentTrace: Bool = false
    ) {
        self.id = id
        self.taskType = taskType
        self.title = title
        self.command = command
        self.status = status
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.endedAt = endedAt
        self.summary = summary
        self.hasOutputFile = hasOutputFile
        self.lastToolName = lastToolName
        self.usage = usage
        self.subagentType = subagentType
        self.hasLiveOutput = hasLiveOutput
        self.hasSubagentTrace = hasSubagentTrace
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case taskType
        case taskTypeSnake = "task_type"
        case title
        case command
        case status
        case startedAt
        case startedAtSnake = "started_at"
        case updatedAt
        case updatedAtSnake = "updated_at"
        case endedAt
        case endedAtSnake = "ended_at"
        case summary
        case hasOutputFile
        case hasOutputFileSnake = "has_output_file"
        case lastToolName
        case lastToolNameSnake = "last_tool_name"
        case usage
        case subagentType, subagentTypeSnake = "subagent_type"
        case hasLiveOutput, hasLiveOutputSnake = "has_live_output"
        case hasSubagentTrace, hasSubagentTraceSnake = "has_subagent_trace"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        taskType = (try? c.decodeIfPresent(String.self, forKey: .taskType))
            ?? (try? c.decodeIfPresent(String.self, forKey: .taskTypeSnake))
            ?? "unknown"
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        command = try? c.decodeIfPresent(String.self, forKey: .command)
        status = (try? c.decodeIfPresent(SessionBackgroundTaskStatus.self, forKey: .status)) ?? .unknown("")
        startedAt = Self.decodeEpochMs(c, primary: .startedAt, fallback: .startedAtSnake) ?? 0
        updatedAt = Self.decodeEpochMs(c, primary: .updatedAt, fallback: .updatedAtSnake) ?? startedAt
        endedAt = Self.decodeEpochMs(c, primary: .endedAt, fallback: .endedAtSnake)
        summary = try? c.decodeIfPresent(String.self, forKey: .summary)
        hasOutputFile = (try? c.decodeIfPresent(Bool.self, forKey: .hasOutputFile))
            ?? (try? c.decodeIfPresent(Bool.self, forKey: .hasOutputFileSnake))
            ?? false
        lastToolName = (try? c.decodeIfPresent(String.self, forKey: .lastToolName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .lastToolNameSnake))
        subagentType = c.value(.subagentType, .subagentTypeSnake)
        hasLiveOutput = c.value(.hasLiveOutput, .hasLiveOutputSnake) ?? false
        hasSubagentTrace = c.value(.hasSubagentTrace, .hasSubagentTraceSnake) ?? false
        usage = try? c.decodeIfPresent(SessionBackgroundTaskUsage.self, forKey: .usage)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(taskType, forKey: .taskType)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(command, forKey: .command)
        try c.encode(status, forKey: .status)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(endedAt, forKey: .endedAt)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encode(hasOutputFile, forKey: .hasOutputFile)
        try c.encodeIfPresent(lastToolName, forKey: .lastToolName)
        try c.encodeIfPresent(subagentType, forKey: .subagentType)
        try c.encode(hasLiveOutput, forKey: .hasLiveOutput)
        try c.encode(hasSubagentTrace, forKey: .hasSubagentTrace)
        try c.encodeIfPresent(usage, forKey: .usage)
    }

    private static func decodeEpochMs(
        _ c: KeyedDecodingContainer<CodingKeys>,
        primary: CodingKeys,
        fallback: CodingKeys
    ) -> Int64? {
        if let v = try? c.decodeIfPresent(Int64.self, forKey: primary) { return v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: primary),
           v.isFinite, let exact = Int64(exactly: v.rounded()) { return exact }
        if let v = try? c.decodeIfPresent(Int64.self, forKey: fallback) { return v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: fallback),
           v.isFinite, let exact = Int64(exactly: v.rounded()) { return exact }
        return nil
    }
}

/// Bounded SDK or host output and optional retained subagent activity
/// (`GET /api/groups/:jid/agents/:agentId/background-tasks/:taskId/output`).
public struct BackgroundTaskOutputTail: Codable, Sendable, Equatable, Hashable {
    public let text: String
    public let truncated: Bool
    public let totalBytes: Int
    public let missing: Bool?
    public let binary: Bool?
    public let waiting: Bool
    public let liveSource: BackgroundTaskLiveSource?
    public let subagentTrace: BackgroundTaskSubagentTrace?

    public init(
        text: String,
        truncated: Bool = false,
        totalBytes: Int = 0,
        missing: Bool? = nil,
        binary: Bool? = nil,
        waiting: Bool = false,
        liveSource: BackgroundTaskLiveSource? = nil,
        subagentTrace: BackgroundTaskSubagentTrace? = nil
    ) {
        self.text = text
        self.truncated = truncated
        self.totalBytes = totalBytes
        self.missing = missing
        self.binary = binary
        self.waiting = waiting
        self.liveSource = liveSource
        self.subagentTrace = subagentTrace
    }

    private enum CodingKeys: String, CodingKey {
        case text
        case truncated
        case totalBytes
        case totalBytesSnake = "total_bytes"
        case missing
        case binary, waiting
        case liveSource, liveSourceSnake = "live_source"
        case subagentTrace, subagentTraceSnake = "subagent_trace"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        truncated = (try? c.decodeIfPresent(Bool.self, forKey: .truncated)) ?? false
        totalBytes = Self.decodeInt(c, primary: .totalBytes, fallback: .totalBytesSnake) ?? 0
        missing = try? c.decodeIfPresent(Bool.self, forKey: .missing)
        waiting = (try? c.decode(Bool.self, forKey: .waiting)) ?? false
        liveSource = c.value(.liveSource, .liveSourceSnake)
        subagentTrace = c.value(.subagentTrace, .subagentTraceSnake)
        binary = try? c.decodeIfPresent(Bool.self, forKey: .binary)
    }

    private static func decodeInt(
        _ c: KeyedDecodingContainer<CodingKeys>,
        primary: CodingKeys,
        fallback: CodingKeys
    ) -> Int? {
        if let v = try? c.decodeIfPresent(Int.self, forKey: primary) { return v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: primary),
           v.isFinite, let exact = Int(exactly: v.rounded()) { return exact }
        if let v = try? c.decodeIfPresent(Int.self, forKey: fallback) { return v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: fallback),
           v.isFinite, let exact = Int(exactly: v.rounded()) { return exact }
        return nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(truncated, forKey: .truncated)
        try c.encode(totalBytes, forKey: .totalBytes)
        try c.encodeIfPresent(missing, forKey: .missing)
        try c.encode(waiting, forKey: .waiting)
        try c.encodeIfPresent(liveSource, forKey: .liveSource)
        try c.encodeIfPresent(subagentTrace, forKey: .subagentTrace)
        try c.encodeIfPresent(binary, forKey: .binary)
    }
}

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ primary: Key, _ fallback: Key) -> T? {
        (try? decode(T.self, forKey: primary)) ?? (try? decode(T.self, forKey: fallback))
    }
}

public enum BackgroundTaskLiveSource: RawRepresentable, Codable, Hashable, Sendable, Equatable {
    case file
    case sdkControl
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "file": self = .file
        case "sdk_control": self = .sdkControl
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .file: "file"
        case .sdkControl: "sdk_control"
        case let .unknown(raw): raw
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

public struct BackgroundTaskSubagentTool: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { toolUseId }
    public let toolUseId: String
    public let toolName: String
    public let skillName: String?
    public let toolInputSummary: String?
    public let elapsedSeconds: Double?

    public init(
        toolUseId: String, toolName: String, skillName: String? = nil,
        toolInputSummary: String? = nil, elapsedSeconds: Double? = nil
    ) {
        self.toolUseId = toolUseId
        self.toolName = toolName
        self.skillName = skillName
        self.toolInputSummary = toolInputSummary
        self.elapsedSeconds = elapsedSeconds
    }

    private enum DecodingKeys: String, CodingKey {
        case toolUseId, toolUseIdSnake = "tool_use_id"
        case toolName, toolNameSnake = "tool_name"
        case skillName, skillNameSnake = "skill_name"
        case toolInputSummary, toolInputSummarySnake = "tool_input_summary"
        case elapsedSeconds, elapsedSecondsSnake = "elapsed_seconds"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DecodingKeys.self)
        guard let id: String = c.value(.toolUseId, .toolUseIdSnake), !id.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .toolUseId, in: c, debugDescription: "Missing tool ID")
        }
        toolUseId = id
        toolName = c.value(.toolName, .toolNameSnake) ?? "unknown"
        skillName = c.value(.skillName, .skillNameSnake)
        toolInputSummary = c.value(.toolInputSummary, .toolInputSummarySnake)
        elapsedSeconds = c.value(.elapsedSeconds, .elapsedSecondsSnake)
    }
}

public struct BackgroundTaskSubagentRecentTool: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let text: String
    public let kind: String
    public var isSkill: Bool { kind == "skill" }

    public init(id: String, text: String, kind: String = "tool") {
        self.id = id
        self.text = text
        self.kind = kind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try? c.decode(String.self, forKey: .id)
        id = rawID.flatMap { $0.isEmpty ? nil : $0 } ?? "recent-\(decoder.codingPath.last?.intValue ?? 0)"
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "tool"
    }
}

public struct BackgroundTaskSubagentTrace: Codable, Sendable, Equatable, Hashable {
    public let activeTools: [BackgroundTaskSubagentTool]
    public let recentTools: [BackgroundTaskSubagentRecentTool]
    public let thinkingTail: String
    public let textTail: String
    public let finalResult: String?

    public var hasContent: Bool {
        !activeTools.isEmpty || !recentTools.isEmpty
            || !thinkingTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !textTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(finalResult?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public init(
        activeTools: [BackgroundTaskSubagentTool] = [],
        recentTools: [BackgroundTaskSubagentRecentTool] = [],
        thinkingTail: String = "",
        textTail: String = "",
        finalResult: String? = nil
    ) {
        self.activeTools = activeTools
        self.recentTools = recentTools
        self.thinkingTail = thinkingTail
        self.textTail = textTail
        self.finalResult = finalResult
    }

    private enum DecodingKeys: String, CodingKey {
        case activeTools, activeToolsSnake = "active_tools"
        case recentTools, recentToolsSnake = "recent_tools"
        case thinkingTail, thinkingTailSnake = "thinking_tail"
        case textTail, textTailSnake = "text_tail"
        case finalResult, finalResultSnake = "final_result"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DecodingKeys.self)
        let active: ResilientArray<BackgroundTaskSubagentTool>? = c.value(.activeTools, .activeToolsSnake)
        let recent: ResilientArray<BackgroundTaskSubagentRecentTool>? = c.value(.recentTools, .recentToolsSnake)
        var activeIDs = Set<String>()
        var recentIDs = Set<String>()
        activeTools = active?.elements.filter { activeIDs.insert($0.id).inserted } ?? []
        recentTools = recent?.elements.filter { recentIDs.insert($0.id).inserted } ?? []
        thinkingTail = c.value(.thinkingTail, .thinkingTailSnake) ?? ""
        textTail = c.value(.textTail, .textTailSnake) ?? ""
        finalResult = c.value(.finalResult, .finalResultSnake)
    }
}
