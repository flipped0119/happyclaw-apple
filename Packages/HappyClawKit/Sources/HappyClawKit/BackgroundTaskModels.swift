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
        usage: SessionBackgroundTaskUsage? = nil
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

/// Bounded UTF-8 tail of a server-recorded SDK background task output file
/// (`GET /api/groups/:jid/agents/:agentId/background-tasks/:taskId/output`).
public struct BackgroundTaskOutputTail: Codable, Sendable, Equatable, Hashable {
    public let text: String
    public let truncated: Bool
    public let totalBytes: Int
    public let missing: Bool?
    public let binary: Bool?

    public init(
        text: String,
        truncated: Bool = false,
        totalBytes: Int = 0,
        missing: Bool? = nil,
        binary: Bool? = nil
    ) {
        self.text = text
        self.truncated = truncated
        self.totalBytes = totalBytes
        self.missing = missing
        self.binary = binary
    }

    private enum CodingKeys: String, CodingKey {
        case text
        case truncated
        case totalBytes
        case totalBytesSnake = "total_bytes"
        case missing
        case binary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        truncated = (try? c.decodeIfPresent(Bool.self, forKey: .truncated)) ?? false
        totalBytes = Self.decodeInt(c, primary: .totalBytes, fallback: .totalBytesSnake) ?? 0
        missing = try? c.decodeIfPresent(Bool.self, forKey: .missing)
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
        try c.encodeIfPresent(binary, forKey: .binary)
    }
}
