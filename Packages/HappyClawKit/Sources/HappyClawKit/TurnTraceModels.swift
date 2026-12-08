import Foundation

public struct TurnTraceEventRecord: Codable, Sendable, Equatable {
    public let id: String?
    public let kind: String?
    public let at: TimeInterval?
    public let timestamp: TimeInterval?
    public let text: String?
    public let title: String?
    public let toolName: String?
    public let skillName: String?
    public let summary: String?
    public let detail: String?
    public let resultPreview: String?
    public let taskId: String?
    public let toolUseId: String?
    public let isError: Bool?
    public let status: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, at, timestamp, text, title, summary, detail, status
        case taskId, toolUseId
        case toolName = "tool_name"
        case skillName = "skill_name"
        case resultPreview = "result_preview"
        case isError = "is_error"
    }
}

public struct TurnTraceData: Codable, Sendable, Equatable {
    public let turnId: String
    public let thinking: String?
    public let thinkingDurationMs: Int?
    public let steps: [StreamingStep]?
    public let trace: [TurnTraceEventRecord]?
    public let stepsDropped: Int?
    public let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case thinking, reasoning, steps, trace, data
        case turnId = "turn_id"
        case turnIdCamel = "turnId"
        case thinkingDurationMs = "thinking_duration_ms"
        case thinkingDurationMsCamel = "thinkingDurationMs"
        case stepsDropped = "steps_dropped"
        case stepsDroppedCamel = "stepsDropped"
        case createdAt = "created_at"
        case createdAtCamel = "createdAt"
    }

    public init(
        turnId: String,
        thinking: String? = nil,
        thinkingDurationMs: Int? = nil,
        steps: [StreamingStep]? = nil,
        trace: [TurnTraceEventRecord]? = nil,
        stepsDropped: Int? = nil,
        createdAt: String? = nil
    ) {
        self.turnId = turnId
        self.thinking = thinking
        self.thinkingDurationMs = thinkingDurationMs
        self.steps = steps
        self.trace = trace
        self.stepsDropped = stepsDropped
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: CodingKeys.self)
        let c: KeyedDecodingContainer<CodingKeys>
        if let nested = try? root.nestedContainer(keyedBy: CodingKeys.self, forKey: .trace) {
            c = nested
        } else if let nested = try? root.nestedContainer(keyedBy: CodingKeys.self, forKey: .data) {
            c = nested
        } else {
            c = root
        }

        turnId = (try? c.decodeIfPresent(String.self, forKey: .turnId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .turnIdCamel))
            ?? ""
        thinking = (try? c.decodeIfPresent(String.self, forKey: .thinking))
            ?? (try? c.decodeIfPresent(String.self, forKey: .reasoning))
        if let ms = try? c.decodeIfPresent(Int.self, forKey: .thinkingDurationMs) {
            thinkingDurationMs = ms
        } else if let ms = try? c.decodeIfPresent(Int.self, forKey: .thinkingDurationMsCamel) {
            thinkingDurationMs = ms
        } else if let msDouble = (try? c.decodeIfPresent(Double.self, forKey: .thinkingDurationMs))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .thinkingDurationMsCamel)) {
            thinkingDurationMs = Int(msDouble)
        } else {
            thinkingDurationMs = nil
        }

        if let resilientSteps = try? c.decodeIfPresent(ResilientArray<StreamingStep>.self, forKey: .steps) {
            resilientSteps.logDroppedIfNeeded(context: "TurnTraceData.steps")
            steps = resilientSteps.elements
        } else {
            steps = nil
        }

        if let resilientRecords = try? c.decodeIfPresent(ResilientArray<TurnTraceEventRecord>.self, forKey: .trace) {
            resilientRecords.logDroppedIfNeeded(context: "TurnTraceData.trace")
            trace = resilientRecords.elements
        } else {
            trace = nil
        }

        stepsDropped = (try? c.decodeIfPresent(Int.self, forKey: .stepsDropped))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .stepsDroppedCamel))
        createdAt = (try? c.decodeIfPresent(String.self, forKey: .createdAt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .createdAtCamel))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(turnId, forKey: .turnId)
        try c.encodeIfPresent(thinking, forKey: .thinking)
        try c.encodeIfPresent(thinkingDurationMs, forKey: .thinkingDurationMs)
        try c.encodeIfPresent(steps, forKey: .steps)
        try c.encodeIfPresent(trace, forKey: .trace)
        try c.encodeIfPresent(stepsDropped, forKey: .stepsDropped)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
    }

    /// Returns a copy with `fallbackTurnId` filled in when the server omitted `turn_id`.
    public func withTurnId(_ fallbackTurnId: String) -> TurnTraceData {
        guard turnId.isEmpty, !fallbackTurnId.isEmpty else { return self }
        return TurnTraceData(
            turnId: fallbackTurnId,
            thinking: thinking,
            thinkingDurationMs: thinkingDurationMs,
            steps: steps,
            trace: trace,
            stepsDropped: stepsDropped,
            createdAt: createdAt
        )
    }

    /// Synthesizes unified `[StreamingStep]` timeline from persisted `steps`, `thinking`, and fallback `trace` records.
    public var resolvedSteps: [StreamingStep] {
        var result = steps ?? []
        let trimmedThinking = thinking?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasThinkingStepWithText = result.contains {
            $0.kind == .thinking && !($0.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        if !trimmedThinking.isEmpty && !hasThinkingStepWithText {
            let synthetic = StreamingStep(
                id: "trace-thinking-\(turnId)",
                kind: .thinking,
                at: 0,
                endedAt: nil,
                status: .done,
                text: trimmedThinking,
                title: StreamTurnReducer.extractThinkingTitle(from: trimmedThinking),
                durationMs: thinkingDurationMs
            )
            result.insert(synthetic, at: 0)
        } else if result.isEmpty, let duration = thinkingDurationMs, duration > 0 {
            result.append(
                StreamingStep(
                    id: "trace-thinking-summary-\(turnId)",
                    kind: .thinking,
                    at: 0,
                    endedAt: nil,
                    status: .done,
                    text: nil,
                    title: nil,
                    durationMs: duration
                )
            )
        }

        if result.isEmpty, let traceRecords = trace, !traceRecords.isEmpty {
            let turnBaseAt: TimeInterval = traceRecords.compactMap { $0.at ?? $0.timestamp }.first
                ?? Self.parseISO8601Millis(createdAt)
                ?? 0
            for (idx, record) in traceRecords.enumerated() {
                let kind: StepKind
                switch record.kind {
                case "thinking": kind = .thinking
                case "task", "subagent": kind = .task
                case "text", "commentary", "progress": kind = .text
                default: kind = .tool
                }
                let effectiveAt = record.at ?? record.timestamp ?? turnBaseAt
                result.append(
                    StreamingStep(
                        id: record.id ?? "trace-\(idx)",
                        kind: kind,
                        at: effectiveAt,
                        endedAt: effectiveAt,
                        status: record.isError == true ? .error : .done,
                        text: record.text,
                        title: record.title,
                        toolUseId: record.toolUseId,
                        toolName: record.toolName,
                        skillName: record.skillName,
                        summary: record.summary,
                        resultPreview: record.resultPreview ?? record.detail,
                        taskId: record.taskId
                    )
                )
            }
        }
        return result
    }

    private static func parseISO8601Millis(_ raw: String?) -> TimeInterval? {
        guard let raw, !raw.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: raw) {
            return date.timeIntervalSince1970 * 1000
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw).map { $0.timeIntervalSince1970 * 1000 }
    }
}
