import Foundation

/// Swift 1:1 counterpart of HappyClaw's `shared/stream-steps.ts`.
/// Keeps the ordered steps of one streamed reply: reasoning bursts, tool calls,
/// sub-agents, and commentary/progress passages.
public enum StepKind: String, Codable, Sendable {
    case thinking
    case tool
    case task
    case text

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "thinking", "reasoning", "thought":
            self = .thinking
        case "tool", "tool_use", "tool_call", "function_call":
            self = .tool
        case "task", "subagent", "agent":
            self = .task
        case "text", "commentary", "progress", "output":
            self = .text
        default:
            self = .text
        }
    }
}

public enum StepStatus: String, Codable, Sendable {
    case running
    case done
    case error
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "running", "in_progress", "started", "pending":
            self = .running
        case "done", "completed", "complete", "success", "succeeded", "finished", "ok":
            self = .done
        case "error", "failed", "failure", "cancelled", "canceled", "stopped":
            self = .error
        default:
            self = .unknown
        }
    }
}

/// Terminal non-failure reason attached by the server (`shared/stream-steps.ts`) when a step ends
/// with `status == .error` because the user interrupted the turn or permission was denied, rather
/// than an unexpected tool failure.
public enum StepOutcome: String, Codable, Sendable, Equatable {
    case stopped
    case denied
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "stopped":
            self = .stopped
        case "denied":
            self = .denied
        default:
            self = .unknown
        }
    }
}

/// Structured tool result facts attached by the server (`shared/stream-steps.ts` `resultFacts`),
/// such as shell exit code / line counts or file edit added / removed counts. Unknown future keys
/// survive decode → encode round-trips via `extra`.
public struct StepResultFacts: Codable, Sendable, Equatable {
    public let exitCode: Int?
    public let lines: Int?
    public let added: Int?
    public let removed: Int?
    public let files: Int?
    public let matches: Int?
    public let truncated: Bool?
    public let extra: [String: HCJSON]

    public init(
        exitCode: Int? = nil,
        lines: Int? = nil,
        added: Int? = nil,
        removed: Int? = nil,
        files: Int? = nil,
        matches: Int? = nil,
        truncated: Bool? = nil,
        extra: [String: HCJSON] = [:]
    ) {
        self.exitCode = exitCode
        self.lines = lines
        self.added = added
        self.removed = removed
        self.files = files
        self.matches = matches
        self.truncated = truncated
        self.extra = extra
    }

    /// Concise human-readable summary for step detail sheets.
    public var formattedSummary: String? {
        var parts: [String] = []
        if let exitCode { parts.append("退出码 \(exitCode)") }
        if let lines { parts.append("\(lines) 行") }
        if let added, let removed {
            parts.append("+\(added) -\(removed)")
        } else {
            if let added { parts.append("+\(added)") }
            if let removed { parts.append("-\(removed)") }
        }
        if let files { parts.append("\(files) 个文件") }
        if let matches { parts.append("\(matches) 处匹配") }
        if truncated == true { parts.append("已截断") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private struct DynamicKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
        init(_ key: String) {
            self.stringValue = key
            self.intValue = nil
        }
    }

    private static let knownKeys: Set<String> = [
        "exitCode", "lines", "added", "removed", "files", "matches", "truncated",
    ]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        func decodeInt(_ name: String) -> Int? {
            let key = DynamicKey(name)
            if let v = try? container.decodeIfPresent(Int.self, forKey: key) {
                return v
            }
            if let d = try? container.decodeIfPresent(Double.self, forKey: key), d.isFinite {
                return Int(d)
            }
            return nil
        }
        exitCode = decodeInt("exitCode")
        lines = decodeInt("lines")
        added = decodeInt("added")
        removed = decodeInt("removed")
        files = decodeInt("files")
        matches = decodeInt("matches")
        truncated = try? container.decodeIfPresent(Bool.self, forKey: DynamicKey("truncated"))

        var unknown: [String: HCJSON] = [:]
        for key in container.allKeys where !Self.knownKeys.contains(key.stringValue) {
            if let val = try? container.decode(HCJSON.self, forKey: key) {
                unknown[key.stringValue] = val
            }
        }
        extra = unknown
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicKey.self)
        try container.encodeIfPresent(exitCode, forKey: DynamicKey("exitCode"))
        try container.encodeIfPresent(lines, forKey: DynamicKey("lines"))
        try container.encodeIfPresent(added, forKey: DynamicKey("added"))
        try container.encodeIfPresent(removed, forKey: DynamicKey("removed"))
        try container.encodeIfPresent(files, forKey: DynamicKey("files"))
        try container.encodeIfPresent(matches, forKey: DynamicKey("matches"))
        try container.encodeIfPresent(truncated, forKey: DynamicKey("truncated"))
        for (key, value) in extra where !Self.knownKeys.contains(key) {
            try container.encode(value, forKey: DynamicKey(key))
        }
    }
}

public struct StepQuestion: Codable, Sendable, Equatable, Identifiable {
    public var id: String { question }
    public let question: String
    public let multiSelect: Bool
    public let options: [String]
    public let descriptions: [String]

    public init(
        question: String,
        multiSelect: Bool = false,
        options: [String],
        descriptions: [String] = []
    ) {
        self.question = question
        self.multiSelect = multiSelect
        self.options = options
        self.descriptions = descriptions
    }

    enum CodingKeys: String, CodingKey {
        case question, multiSelect, options, descriptions
    }

    private struct OptionObject: Decodable {
        let label: String?
        let value: String?
        let description: String?
    }

    private enum RawOptionElement: Decodable {
        case string(String)
        case object(OptionObject)
        case invalid

        init(from decoder: Decoder) {
            if let text = try? decoder.singleValueContainer().decode(String.self) {
                self = .string(text)
            } else if let obj = try? OptionObject(from: decoder) {
                self = .object(obj)
            } else {
                self = .invalid
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        question = try container.decode(String.self, forKey: .question)
        multiSelect = try container.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false

        var parsedOptions: [String] = []
        var inlineDescriptions: [String] = []
        var sawObjectOption = false
        if let rawElements = try? container.decodeIfPresent([RawOptionElement].self, forKey: .options) {
            for element in rawElements {
                switch element {
                case let .string(text):
                    parsedOptions.append(text)
                    inlineDescriptions.append("")
                case let .object(item):
                    let nonEmptyLabel = item.label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? item.label
                        : nil
                    let nonEmptyValue = item.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? item.value
                        : nil
                    guard let label = nonEmptyLabel ?? nonEmptyValue else { continue }
                    sawObjectOption = true
                    parsedOptions.append(label)
                    inlineDescriptions.append(item.description ?? "")
                case .invalid:
                    continue
                }
            }
        }
        options = parsedOptions

        let explicitDescriptions: [String] = {
            guard let raw = try? container.decodeIfPresent([String?].self, forKey: .descriptions) else { return [] }
            return raw.map { $0 ?? "" }
        }()
        if !explicitDescriptions.isEmpty {
            descriptions = explicitDescriptions
        } else if sawObjectOption {
            descriptions = inlineDescriptions
        } else {
            descriptions = []
        }
    }
}

public struct StreamingStep: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let kind: StepKind
    public let at: TimeInterval
    public var endedAt: TimeInterval?
    public var status: StepStatus
    public var outcome: StepOutcome?
    public var text: String?
    public var title: String?
    public var durationMs: Int?
    public var toolUseId: String?
    public var toolInput: String?
    public var toolName: String?
    public var skillName: String?
    public var summary: String?
    public var resultPreview: String?
    public var resultFacts: StepResultFacts?
    public var taskId: String?
    public var from: Int?
    public var commentary: Bool?
    public var progress: Bool?
    public var questions: [StepQuestion]?

    public init(
        id: String,
        kind: StepKind,
        at: TimeInterval = Date().timeIntervalSince1970 * 1000,
        endedAt: TimeInterval? = nil,
        status: StepStatus = .running,
        outcome: StepOutcome? = nil,
        text: String? = nil,
        title: String? = nil,
        durationMs: Int? = nil,
        toolUseId: String? = nil,
        toolInput: String? = nil,
        toolName: String? = nil,
        skillName: String? = nil,
        summary: String? = nil,
        resultPreview: String? = nil,
        resultFacts: StepResultFacts? = nil,
        taskId: String? = nil,
        from: Int? = nil,
        commentary: Bool? = nil,
        progress: Bool? = nil,
        questions: [StepQuestion]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.at = at
        self.endedAt = endedAt
        self.status = status
        self.outcome = outcome
        self.text = text
        self.title = title
        self.durationMs = durationMs
        self.toolUseId = toolUseId
        self.toolInput = toolInput
        self.toolName = toolName
        self.skillName = skillName
        self.summary = summary
        self.resultPreview = resultPreview
        self.resultFacts = resultFacts
        self.taskId = taskId
        self.from = from
        self.commentary = commentary
        self.progress = progress
        self.questions = questions
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, at, status, outcome, text, title, summary, from, commentary, progress, questions
        case timestamp, detail
        case endedAt, endedAtSnake = "ended_at"
        case durationMs, durationMsSnake = "duration_ms"
        case toolUseId, toolUseIdSnake = "tool_use_id"
        case toolInput, toolInputSnake = "tool_input"
        case toolName, toolNameSnake = "tool_name"
        case skillName, skillNameSnake = "skill_name"
        case resultPreview, resultPreviewSnake = "result_preview"
        case resultFacts, resultFactsSnake = "result_facts"
        case taskId, taskIdSnake = "task_id"
        case isError, isErrorSnake = "is_error"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedToolName = (try? c.decodeIfPresent(String.self, forKey: .toolName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .toolNameSnake))
        let decodedToolUseId = (try? c.decodeIfPresent(String.self, forKey: .toolUseId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .toolUseIdSnake))
        let decodedTaskId = (try? c.decodeIfPresent(String.self, forKey: .taskId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .taskIdSnake))
        let decodedText = try? c.decodeIfPresent(String.self, forKey: .text)
        let decodedTitle = try? c.decodeIfPresent(String.self, forKey: .title)
        let decodedSummary = try? c.decodeIfPresent(String.self, forKey: .summary)
        let decodedAt = (try? c.decodeIfPresent(TimeInterval.self, forKey: .at))
            ?? (try? c.decodeIfPresent(TimeInterval.self, forKey: .timestamp))
            ?? 0

        let decodedKind: StepKind
        let rawKind = (try? c.decodeIfPresent(String.self, forKey: .kind))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch rawKind {
        case "thinking", "reasoning", "thought":
            decodedKind = .thinking
        case "tool", "tool_use", "tool_call", "function_call":
            decodedKind = .tool
        case "task", "subagent", "agent":
            decodedKind = .task
        case "text", "commentary", "progress", "output":
            decodedKind = .text
        default:
            if decodedToolName != nil || decodedToolUseId != nil {
                decodedKind = .tool
            } else if decodedTaskId != nil {
                decodedKind = .task
            } else {
                decodedKind = .text
            }
        }
        kind = decodedKind
        at = decodedAt

        endedAt = (try? c.decodeIfPresent(TimeInterval.self, forKey: .endedAt))
            ?? (try? c.decodeIfPresent(TimeInterval.self, forKey: .endedAtSnake))

        if let explicitStatus = try? c.decodeIfPresent(StepStatus.self, forKey: .status) {
            status = explicitStatus
        } else if ((try? c.decodeIfPresent(Bool.self, forKey: .isError)) ?? (try? c.decodeIfPresent(Bool.self, forKey: .isErrorSnake))) == true {
            status = .error
        } else {
            status = .done
        }

        outcome = try? c.decodeIfPresent(StepOutcome.self, forKey: .outcome)
        text = decodedText
        title = decodedTitle
        if let dur = (try? c.decodeIfPresent(Int.self, forKey: .durationMs))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .durationMsSnake)) {
            durationMs = dur
        } else if let durDouble = (try? c.decodeIfPresent(Double.self, forKey: .durationMs))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .durationMsSnake)),
                  durDouble.isFinite {
            durationMs = Int(durDouble)
        } else {
            durationMs = nil
        }

        toolUseId = decodedToolUseId
        if let rawInput = (try? c.decodeIfPresent(String.self, forKey: .toolInput))
            ?? (try? c.decodeIfPresent(String.self, forKey: .toolInputSnake)) {
            toolInput = rawInput
        } else if let anyInput = (try? c.decodeIfPresent(HCJSON.self, forKey: .toolInput))
            ?? (try? c.decodeIfPresent(HCJSON.self, forKey: .toolInputSnake)),
                  let encoded = try? JSONEncoder().encode(anyInput),
                  let str = String(data: encoded, encoding: .utf8) {
            toolInput = str
        } else {
            toolInput = nil
        }
        toolName = decodedToolName
        skillName = (try? c.decodeIfPresent(String.self, forKey: .skillName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .skillNameSnake))
        summary = decodedSummary
        resultPreview = (try? c.decodeIfPresent(String.self, forKey: .resultPreview))
            ?? (try? c.decodeIfPresent(String.self, forKey: .resultPreviewSnake))
            ?? (try? c.decodeIfPresent(String.self, forKey: .detail))
        resultFacts = (try? c.decodeIfPresent(StepResultFacts.self, forKey: .resultFacts))
            ?? (try? c.decodeIfPresent(StepResultFacts.self, forKey: .resultFactsSnake))
        taskId = decodedTaskId
        from = try? c.decodeIfPresent(Int.self, forKey: .from)
        commentary = try? c.decodeIfPresent(Bool.self, forKey: .commentary)
        progress = try? c.decodeIfPresent(Bool.self, forKey: .progress)
        questions = try? c.decodeIfPresent([StepQuestion].self, forKey: .questions)

        if let explicitId = try? c.decodeIfPresent(String.self, forKey: .id),
           !explicitId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            id = explicitId
        } else if let toolUseId = decodedToolUseId, !toolUseId.isEmpty {
            id = toolUseId
        } else if let taskId = decodedTaskId, !taskId.isEmpty {
            id = taskId
        } else {
            // Use bitPattern so extreme TimeInterval values never trap on Int(...) conversion.
            let fingerprint = [
                decodedKind.rawValue,
                String(decodedAt.bitPattern),
                decodedToolName ?? "",
                decodedTitle ?? "",
                decodedSummary ?? "",
                String((decodedText ?? "").prefix(96))
            ].joined(separator: "|")
            id = "step-\(Self.stableHashHex(fingerprint))"
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(at, forKey: .at)
        try c.encodeIfPresent(endedAt, forKey: .endedAt)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(outcome, forKey: .outcome)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(durationMs, forKey: .durationMs)
        try c.encodeIfPresent(toolUseId, forKey: .toolUseId)
        try c.encodeIfPresent(toolInput, forKey: .toolInput)
        try c.encodeIfPresent(toolName, forKey: .toolName)
        try c.encodeIfPresent(skillName, forKey: .skillName)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(resultPreview, forKey: .resultPreview)
        try c.encodeIfPresent(resultFacts, forKey: .resultFacts)
        try c.encodeIfPresent(taskId, forKey: .taskId)
        try c.encodeIfPresent(from, forKey: .from)
        try c.encodeIfPresent(commentary, forKey: .commentary)
        try c.encodeIfPresent(progress, forKey: .progress)
        try c.encodeIfPresent(questions, forKey: .questions)
    }

    private static func stableHashHex(_ input: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16, uppercase: false)
    }
}

public struct StreamEventPayload: Sendable, Equatable {
    public let eventType: String
    public let text: String?
    public let thinkingDurationMs: Int?
    public let toolUseId: String?
    public let toolInput: String?
    public let toolName: String?
    public let skillName: String?
    public let toolInputSummary: String?
    public let toolResultPreview: String?
    public let resultFacts: StepResultFacts?
    public let permissionDeniedReason: String?
    public let isError: Bool?
    public let taskId: String?
    public let taskDescription: String?
    public let taskStatus: String?
    public let summary: String?
    public let statusText: String?
    public let progress: Bool?
    public let questions: [StepQuestion]?
    public let todos: [TodoItem]?
    public let parentToolUseId: String?
    public let isNested: Bool?
    public let runId: String?
    public let elapsedSeconds: Double?
    public let subagentType: String?
    public let taskResult: String?
    public let taskType: String?
    public let workflowName: String?
    public let workflowRun: WorkflowRunSnapshot?
    public let taskPatch: StreamTaskPatch?
    public let lastToolName: String?
    public let sdkTaskUsage: SDKTaskUsage?

    public init(
        eventType: String,
        text: String? = nil,
        thinkingDurationMs: Int? = nil,
        toolUseId: String? = nil,
        toolInput: String? = nil,
        toolName: String? = nil,
        skillName: String? = nil,
        toolInputSummary: String? = nil,
        toolResultPreview: String? = nil,
        resultFacts: StepResultFacts? = nil,
        permissionDeniedReason: String? = nil,
        isError: Bool? = nil,
        taskId: String? = nil,
        taskDescription: String? = nil,
        taskStatus: String? = nil,
        summary: String? = nil,
        statusText: String? = nil,
        progress: Bool? = nil,
        questions: [StepQuestion]? = nil,
        todos: [TodoItem]? = nil,
        parentToolUseId: String? = nil,
        isNested: Bool? = nil,
        runId: String? = nil,
        elapsedSeconds: Double? = nil,
        subagentType: String? = nil,
        taskResult: String? = nil,
        taskType: String? = nil,
        workflowName: String? = nil,
        workflowRun: WorkflowRunSnapshot? = nil,
        taskPatch: StreamTaskPatch? = nil,
        lastToolName: String? = nil,
        sdkTaskUsage: SDKTaskUsage? = nil
    ) {
        self.eventType = eventType
        self.text = text
        self.thinkingDurationMs = thinkingDurationMs
        self.toolUseId = toolUseId
        self.toolInput = toolInput
        self.toolName = toolName
        self.skillName = skillName
        self.toolInputSummary = toolInputSummary
        self.toolResultPreview = toolResultPreview
        self.resultFacts = resultFacts
        self.permissionDeniedReason = permissionDeniedReason
        self.isError = isError
        self.taskId = taskId
        self.taskDescription = taskDescription
        self.taskStatus = taskStatus
        self.summary = summary
        self.statusText = statusText
        self.progress = progress
        self.questions = questions
        self.todos = todos
        self.parentToolUseId = parentToolUseId
        self.isNested = isNested
        self.runId = runId
        self.elapsedSeconds = elapsedSeconds
        self.subagentType = subagentType
        self.taskResult = taskResult
        self.taskType = taskType
        self.workflowName = workflowName
        self.workflowRun = workflowRun
        self.taskPatch = taskPatch
        self.lastToolName = lastToolName
        self.sdkTaskUsage = sdkTaskUsage
    }
}
