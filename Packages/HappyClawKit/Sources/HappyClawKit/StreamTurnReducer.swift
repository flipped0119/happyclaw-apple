import Foundation

/// Exhaustive classification of HappyClaw server `StreamEventType` values (`shared/stream-event.ts`,
/// RFC-0001 W7 / R0-4.8). Contract tests assert every server event type is explicitly classified as
/// either `.handled` or `.intentionallyIgnored` so newly added server event types never drift silently.
public enum StreamEventClassification: Sendable, Equatable {
    case handled
    case intentionallyIgnored(reason: String)
    case unclassified
}

/// Pure, testable reducer for one active streaming turn.
public struct StreamTurnReducer: Sendable, Equatable {
    public private(set) var todos: [TodoItem] = []
    public private(set) var partialText: String = ""
    /// `partialText.count`, kept as text arrives so per-token observers never recount the whole reply.
    public private(set) var partialTextCount = 0
    /// `partialText` as drawn: a tool call between two runs of reply text becomes a paragraph break instead of
    /// the sentences running together ("…copy.Next I'll…"). Display only: `partialText` stays exactly what the
    /// server sent, so snapshot reconciliation (`partialTextCount`) and saved partial replies match the server.
    public private(set) var displayText: String = ""
    private var textNeedsBlockBreak = false
    public internal(set) var steps: [StreamingStep] = []
    public var workflowRuns: [WorkflowRunSnapshot] = []
    public internal(set) var statusText: String?
    public internal(set) var isStreaming: Bool = false
    public internal(set) var isInterrupted: Bool = false
    public internal(set) var interruptedAt: Date?
    public private(set) var runStartedAt: Date?
    public internal(set) var awaitingModel: Bool = false
    /// Timestamp of the most recent live `apply(_:)` write (for snapshot recency fencing).
    public private(set) var lastLiveWriteAt: Date?

    private var counter: Int = 0
    /// Per-workflow live-write timestamps so an unrelated delta (e.g. text or another workflow)
    /// does not fence out reconnect snapshot recovery for a different workflow.
    var workflowLastLiveWriteAt: [String: Date] = [:]
    /// Per-workflow normalized activity timestamps (epoch seconds) updated from both live events
    /// and rehydrated `stream_snapshot.taskStates.updatedAt` without poisoning the live-write fence.
    var workflowActivityAt: [String: TimeInterval] = [:]
    /// Buffered sparse task updates/notifications that arrived before snapshot hydration revealed
    /// whether the referenced `taskId` belongs to a workflow.
    var pendingWorkflowTaskEvents: [String: [PendingWorkflowTaskEvent]] = [:]
    /// Retired tool-use aliases mapped to the latest normalized start timestamp (epoch seconds)
    /// of the retired execution (or `nil` when retired without a start time). Sparse replays are
    /// rejected, while a demonstrably newer distinct execution (`startTime > retiredAt`) may reclaim it.
    var retiredWorkflowToolUseIds: [String: TimeInterval] = [:]
    /// Workflow execution `runId`s superseded by newer distinct executions on the same `taskId`,
    /// fencing delayed timestamp-less replays on both live and snapshot paths.
    var retiredWorkflowRunIds: [String: TimeInterval] = [:]

    public init() {}

    /// Explicit registry of every `StreamEventType` (`shared/stream-event.ts`) handled by `StreamTurnReducer`.
    public static let handledEventTypes: Set<String> = [
        "text_delta",
        "commentary",
        "thinking_start",
        "thinking_delta",
        "thinking_end",
        "tool_use_start",
        "tool_progress",
        "tool_use_end",
        "tool_result",
        "permission_denied",
        "task_start",
        "task_progress",
        "task_updated",
        "task_notification",
        "todo_update",
        "status",
    ]

    /// Server `StreamEventType` values (`shared/stream-event.ts`) intentionally ignored by
    /// `StreamTurnReducer` because they are telemetry/debug metadata or surfaced via top-level WS frames.
    public static let intentionallyIgnoredEventTypes: [String: String] = [
        "hook_started": "SDK hook lifecycle telemetry; not rendered in live step list",
        "hook_progress": "SDK hook lifecycle telemetry; not rendered in live step list",
        "hook_response": "SDK hook lifecycle telemetry; not rendered in live step list",
        "memory_recall": "Memory recall telemetry; surfaced in debug/trace views rather than live chat steps",
        "compact_boundary": "Context compaction marker; surfaced via persisted system message and status",
        "notification": "Host/SDK status notification; surfaced via top-level WS status/notification frames",
        "prompt_suggestion": "Follow-up prompt suggestion telemetry; not part of turn execution steps",
        "raw_sdk_event": "Debug-only raw SDK event envelope; excluded from user-facing live turn steps",
        "context_audit": "Context files/rules/skills audit metadata; rendered in diagnostics, not live steps",
        "usage": "Turn completion token/cost ledger; surfaced via top-level context_usage / billing APIs",
        "usage_progress": "Mid-turn cumulative usage projection; surfaced via top-level context_usage updates",
        "init": "SDK turn initialization metadata; no live step representation",
    ]

    /// Classifies a server `StreamEventType` string for contract drift detection (R0-4.8).
    public static func classify(eventType: String) -> StreamEventClassification {
        if handledEventTypes.contains(eventType) {
            return .handled
        }
        if let reason = intentionallyIgnoredEventTypes[eventType] {
            return .intentionallyIgnored(reason: reason)
        }
        return .unclassified
    }

    /// True only while the turn is actively generating (not frozen by an interrupt).
    public var isActivelyRunning: Bool {
        isStreaming && !isInterrupted
    }

    /// True while streaming, or while holding frozen interrupted partial output/steps
    /// until the persisted `interrupt_partial` message or fallback cleanup settles.
    public var shouldDisplayLiveTurn: Bool {
        isStreaming || (isInterrupted && (!partialText.isEmpty || !steps.isEmpty || !workflowRuns.isEmpty))
    }

    public mutating func reset() {
        todos = []
        partialText = ""
        partialTextCount = 0
        displayText = ""
        textNeedsBlockBreak = false
        steps = []
        workflowRuns = []
        statusText = nil
        isStreaming = false
        isInterrupted = false
        interruptedAt = nil
        runStartedAt = nil
        awaitingModel = false
        lastLiveWriteAt = nil
        counter = 0
        workflowLastLiveWriteAt = [:]
        workflowActivityAt = [:]
        pendingWorkflowTaskEvents = [:]
        retiredWorkflowToolUseIds = [:]
        retiredWorkflowRunIds = [:]
    }

    public mutating func start(startedAt: Date = Date()) {
        isStreaming = true
        isInterrupted = false
        interruptedAt = nil
        if runStartedAt == nil {
            runStartedAt = startedAt
        }
    }

    /// Freeze the live turn upon explicit interruption (matching server `shared/stream-steps.ts`
    /// and Web `freezeStreamingState`):
    /// - Running/unknown `.tool` and `.task` calls settle to `status = .error, outcome = .stopped`
    ///   (with `"已停止"` default preview on tools), matching the stored turn-trace contract.
    /// - Running/unknown `.thinking` and `.text` steps settle to `.done`.
    /// - Blocks late-arriving deltas until the terminal `interrupt_partial` message arrives.
    public mutating func freezeForInterrupt(at nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000) {
        for idx in steps.indices where steps[idx].status == .running || steps[idx].status == .unknown {
            steps[idx].endedAt = nowMs
            switch steps[idx].kind {
            case .tool:
                steps[idx].status = .error
                steps[idx].outcome = .stopped
                if steps[idx].resultPreview?.isEmpty ?? true {
                    steps[idx].resultPreview = "已停止"
                }
            case .task:
                steps[idx].status = .error
                steps[idx].outcome = .stopped
            case .thinking:
                steps[idx].status = .done
                if steps[idx].durationMs == nil {
                    steps[idx].durationMs = Self.safeElapsedMs(from: steps[idx].at, to: nowMs)
                }
            case .text:
                steps[idx].status = .done
            }
        }
        settleWorkflowRunsForInterrupt(at: nowMs)
        statusText = "interrupted"
        awaitingModel = false
        isStreaming = false
        isInterrupted = true
        let freezeDate = Date(timeIntervalSince1970: WorkflowRunSnapshot.normalizedEpochSeconds(nowMs))
        if interruptedAt == nil {
            interruptedAt = freezeDate
        }
        if lastLiveWriteAt == nil || freezeDate > (lastLiveWriteAt ?? .distantPast) {
            lastLiveWriteAt = freezeDate
        }
    }

    /// Whether a reasoning burst is currently open and streaming.
    public var isThinkingActive: Bool {
        steps.contains { $0.kind == .thinking && $0.status == .running }
    }

    /// Running non-nested tool steps.
    public var activeToolSteps: [StreamingStep] {
        steps.filter { $0.kind == .tool && $0.status == .running }
    }

    /// Whether any thinking step in this turn contains non-whitespace text (zero allocation).
    public var hasThinkingText: Bool {
        steps.contains { step in
            guard step.kind == .thinking, let text = step.text else { return false }
            return text.contains { !$0.isWhitespace }
        }
    }

    /// Concatenated reasoning text across all thinking steps in this turn.
    public var combinedThinkingText: String {
        steps
            .filter { $0.kind == .thinking }
            .compactMap { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// Bounded prefix of the reasoning text for collapsed live rendering.
    /// Stops at `maxLines + 1` lines or `maxCharacters` characters (whichever comes first)
    /// so later `thinking_delta` chunks produce an identical string and avoid re-laying out
    /// text that `.lineLimit(maxLines)` clips away anyway.
    public func collapsedThinkingText(maxLines: Int, maxCharacters: Int) -> String {
        guard maxLines > 0, maxCharacters > 0 else { return "" }
        let lineBudget = maxLines + 1
        var result = ""
        result.reserveCapacity(min(maxCharacters, 256))
        var lineCount = 0
        var charCount = 0
        var stepIndex = 0

        for step in steps where step.kind == .thinking {
            guard let raw = step.text else { continue }
            guard let firstNonWS = raw.firstIndex(where: { !$0.isWhitespace }),
                  let lastNonWS = raw.lastIndex(where: { !$0.isWhitespace }) else { continue }
            let trimmed = raw[firstNonWS...lastNonWS]

            if stepIndex > 0 {
                let separator = "\n\n"
                if charCount + separator.count >= maxCharacters || lineCount + 2 > lineBudget {
                    return result
                }
                result.append(separator)
                charCount += separator.count
                lineCount += 2
            } else {
                lineCount = 1
            }
            stepIndex += 1

            for ch in trimmed {
                if charCount >= maxCharacters {
                    return result
                }
                if ch.isNewline {
                    lineCount += 1
                    if lineCount > lineBudget {
                        return result
                    }
                }
                result.append(ch)
                charCount += 1
            }
        }
        return result
    }

    /// Latest non-empty reasoning title across thinking steps.
    public var latestThinkingTitle: String? {
        steps
            .last(where: { $0.kind == .thinking && !($0.title?.isEmpty ?? true) })?
            .title
    }

    /// Total measured thinking duration (ms) accumulated across thinking steps.
    public var totalThinkingDurationMs: Int? {
        let total = steps
            .filter { $0.kind == .thinking }
            .compactMap(\.durationMs)
            .reduce(0, +)
        return total > 0 ? total : nil
    }

    /// Human-readable phase label for the floating RunStatusBar pill (1:1 with Web `describeRunStatus`).
    public var phaseLabel: String {
        if isInterrupted || statusText == "interrupted" {
            return "已停止"
        }
        if let status = statusText, !status.isEmpty {
            if status == "compacting" { return "压缩上下文中" }
            if status != "idle", !Self.phaseStatusTexts.contains(status) { return status }
        }
        if isThinkingActive {
            return "思考中"
        }
        if let activeTool = activeToolSteps.last {
            if let skill = activeTool.skillName, !skill.isEmpty {
                return "使用技能 \(skill)"
            }
            if let name = activeTool.toolName, !name.isEmpty {
                return Self.activeToolPhaseLabel(for: name)
            }
            return "调用工具中"
        }
        if !partialText.isEmpty {
            return "回复中"
        }
        if awaitingModel {
            return "等待模型响应"
        }
        return "思考中"
    }

    /// Status texts that name the run's phase (shown by the derived label), not news for the reader.
    static let phaseStatusTexts: Set<String> = ["requesting", "正在深入分析…"]

    /// `delta` as appended after `existing`: a blank line first when a tool call separated them.
    static func joiningBlock(_ delta: String, after existing: String, breakNeeded: Bool) -> String {
        guard breakNeeded, !existing.isEmpty, !existing.hasSuffix("\n\n") else { return delta }
        let trimmed = String(delta.drop(while: { $0 == "\n" }))
        return (existing.hasSuffix("\n") ? "\n" : "\n\n") + trimmed
    }

    public mutating func apply(_ event: StreamEventPayload, nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000) {
        // Guard: sub-agent nested stream events must not corrupt main-agent thinking bursts
        // or leak sub-agent output into the main reply's `partialText`.
        let isNestedEvent = (event.isNested == true) || !(event.parentToolUseId?.isEmpty ?? true)
        if isNestedEvent {
            switch event.eventType {
            case "text_delta", "thinking_start", "thinking_delta", "thinking_end", "commentary",
                 "tool_use_start", "tool_progress", "tool_use_end", "tool_result", "permission_denied",
                 "task_start", "task_started", "task_progress", "task_updated", "task_notification":
                return
            default:
                break
            }
        }

        // Nested TodoWrite/todo_update belong to the child, including unknown nested event types.
        if !isNestedEvent {
            if let items = event.todos { todos = items }
            else if event.toolName == "TodoWrite", let items = TodoItem.fromToolInput(event.toolInput) { todos = items }
        }

        if event.eventType == "status", event.statusText == "interrupted" {
            freezeForInterrupt(at: nowMs)
            return
        }

        // A stopped turn stays frozen until its terminal message arrives or a new run starts.
        if isInterrupted {
            return
        }

        if event.eventType == "status", event.statusText == "idle" {
            statusText = nil
            awaitingModel = false
            return
        }

        isStreaming = true
        let writeDate = Date(timeIntervalSince1970: nowMs / 1000)
        if let prev = lastLiveWriteAt {
            if writeDate > prev { lastLiveWriteAt = writeDate }
        } else {
            lastLiveWriteAt = writeDate
        }
        if runStartedAt == nil {
            runStartedAt = writeDate
        }

        switch event.eventType {
        case "text_delta":
            if let delta = event.text, !delta.isEmpty {
                awaitingModel = false
                closeOpenThinking(at: nowMs)
                displayText += Self.joiningBlock(delta, after: displayText, breakNeeded: textNeedsBlockBreak)
                textNeedsBlockBreak = false
                partialText += delta
                partialTextCount += delta.count
            }

        case "commentary":
            if let text = event.text, !text.isEmpty {
                awaitingModel = false
                closeOpenThinking(at: nowMs)
                steps.append(
                    StreamingStep(
                        id: nextId(prefix: "commentary"),
                        kind: .text,
                        at: nowMs,
                        endedAt: nowMs,
                        status: .done,
                        text: text,
                        commentary: true,
                        progress: event.progress
                    )
                )
            }

        case "thinking_start":
            awaitingModel = false
            if lastOpenThinkingIndex() == nil {
                steps.append(
                    StreamingStep(
                        id: nextId(prefix: "thinking"),
                        kind: .thinking,
                        at: nowMs,
                        status: .running,
                        text: ""
                    )
                )
            }

        case "thinking_delta":
            guard let delta = event.text, !delta.isEmpty else { return }
            awaitingModel = false
            if let idx = lastOpenThinkingIndex() {
                // Appended in place: rebuilding the whole thinking text per delta made a long burst O(n²).
                let existingTitle = steps[idx].title
                let shouldUpdateTitle = existingTitle == nil || !Self.hasFinalizedThinkingTitle(in: steps[idx].text ?? "")
                if steps[idx].text == nil { steps[idx].text = "" }
                steps[idx].text?.append(delta)
                if shouldUpdateTitle, let text = steps[idx].text {
                    steps[idx].title = Self.extractThinkingTitle(from: text)
                }
            } else {
                steps.append(
                    StreamingStep(
                        id: nextId(prefix: "thinking"),
                        kind: .thinking,
                        at: nowMs,
                        status: .running,
                        text: delta,
                        title: Self.extractThinkingTitle(from: delta)
                    )
                )
            }

        case "thinking_end":
            closeOpenThinking(at: nowMs, durationMs: event.thinkingDurationMs)

        case "tool_use_start":
            awaitingModel = false
            closeOpenThinking(at: nowMs)
            if !partialText.isEmpty { textNeedsBlockBreak = true }
            let toolId = event.toolUseId ?? nextId(prefix: "tool")
            let name = event.toolName ?? "Tool"
            if let idx = steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == toolId }) {
                steps[idx].toolInput = event.toolInput ?? steps[idx].toolInput
                steps[idx].summary = event.toolInputSummary ?? steps[idx].summary
                steps[idx].skillName = event.skillName ?? steps[idx].skillName
                if let q = event.questions, !q.isEmpty {
                    steps[idx].questions = q
                }
            } else {
                steps.append(
                    StreamingStep(
                        id: toolId,
                        kind: .tool,
                        at: nowMs,
                        status: .running,
                        toolUseId: toolId,
                        toolInput: event.toolInput,
                        toolName: name,
                        skillName: event.skillName,
                        summary: event.toolInputSummary,
                        questions: event.questions
                    )
                )
            }

        case "tool_progress":
            guard let rawToolId = event.toolUseId else { return }
            let toolId = Self.normalizeToolProgressId(rawToolId)
            guard let idx = steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == toolId }) else {
                return
            }
            if let summary = event.toolInputSummary, !summary.isEmpty {
                steps[idx].summary = summary
            }
            if let skill = event.skillName, !skill.isEmpty {
                steps[idx].skillName = skill
            }
            if let q = event.questions, !q.isEmpty {
                steps[idx].questions = q
            }

        case "tool_use_end", "tool_result":
            let toolId = event.toolUseId
            let idx = toolId.flatMap { id in
                steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == id })
            } ?? steps.lastIndex(where: { $0.kind == .tool && $0.status == .running })
            if let idx {
                steps[idx].endedAt = nowMs
                steps[idx].status = (event.isError == true) ? .error : .done
                if let preview = event.toolResultPreview, !preview.isEmpty {
                    steps[idx].resultPreview = preview
                }
                if let facts = event.resultFacts {
                    steps[idx].resultFacts = facts
                }
            }

        case "permission_denied":
            awaitingModel = false
            closeOpenThinking(at: nowMs)
            let toolId = event.toolUseId
            let reason = event.permissionDeniedReason
                ?? event.toolResultPreview
                ?? event.summary
            let idx = toolId.flatMap { id in
                steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == id })
            } ?? steps.lastIndex(where: { $0.kind == .tool && $0.status == .running })
            if let idx {
                steps[idx].endedAt = nowMs
                steps[idx].status = .error
                steps[idx].outcome = .denied
                if let reason, !reason.isEmpty {
                    steps[idx].resultPreview = reason
                }
            } else {
                let id = toolId ?? nextId(prefix: "tool")
                steps.append(
                    StreamingStep(
                        id: id,
                        kind: .tool,
                        at: nowMs,
                        endedAt: nowMs,
                        status: .error,
                        outcome: .denied,
                        toolUseId: toolId,
                        toolName: event.toolName ?? "Tool",
                        summary: event.toolInputSummary,
                        resultPreview: reason
                    )
                )
            }

        case "task_start", "task_started":
            guard mergeWorkflowEvent(event, nowMs: nowMs) else { return }
            closeOpenThinking(at: nowMs)
            let taskId = WorkflowRunSnapshot.nonBlank(event.taskId)
                ?? WorkflowRunSnapshot.nonBlank(event.workflowRun?.taskId)
                ?? WorkflowRunSnapshot.nonBlank(event.toolUseId)
                ?? nextId(prefix: "task")
            let stepToolUseId = WorkflowRunSnapshot.nonBlank(event.toolUseId)
                ?? WorkflowRunSnapshot.nonBlank(event.workflowRun?.toolUseId)
            let stepTitle = event.taskDescription
                ?? event.workflowName
                ?? event.workflowRun?.workflowName
                ?? event.summary
                ?? "子任务"
            let stepSummary = event.summary ?? event.workflowRun?.summary
            steps.append(
                StreamingStep(
                    id: taskId,
                    kind: .task,
                    at: nowMs,
                    status: .running,
                    title: stepTitle,
                    toolUseId: stepToolUseId,
                    summary: stepSummary,
                    taskId: taskId
                )
            )

        case "task_progress", "task_updated":
            guard mergeWorkflowEvent(event, nowMs: nowMs) else { return }
            guard let taskId = event.taskId ?? event.workflowRun?.taskId,
                  let idx = steps.lastIndex(where: { $0.kind == .task && $0.taskId == taskId }) else {
                return
            }
            applyTaskUpdateToStep(at: idx, event: event, nowMs: nowMs)

        case "task_notification":
            guard mergeWorkflowEvent(event, nowMs: nowMs) else { return }
            guard let taskId = event.taskId ?? event.workflowRun?.taskId,
                  let idx = steps.lastIndex(where: { $0.kind == .task && $0.taskId == taskId }) else {
                return
            }
            steps[idx].endedAt = nowMs
            if event.taskStatus == "stopped" || event.taskStatus == "killed" {
                steps[idx].status = .error
                steps[idx].outcome = .stopped
            } else if event.taskStatus == "failed" {
                steps[idx].status = .error
            } else {
                steps[idx].status = .done
            }
            if let summary = event.summary ?? event.workflowRun?.summary, !summary.isEmpty {
                steps[idx].summary = summary
            }

        case "todo_update":
            break

        case "status":
            statusText = event.statusText ?? event.text

        default:
            break
        }
    }

    /// Rehydrate in-progress turn state from server `stream_snapshot` (pushed on WS connect/reconnect).
    /// When `requestedAt` is supplied and predates `lastLiveWriteAt`, stale snapshot fields
    /// (`todos`, `statusText`, `awaitingModel`, active-tool closures) will not overwrite newer live writes.
    public mutating func applySnapshot(
        _ snapshot: StreamSnapshotPayload,
        startedAt: Date? = nil,
        requestedAt: Date? = nil,
        nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000
    ) {
        let snapshotInterrupted = snapshot.systemStatus == "interrupted"
        let hasNewerLiveWrite = requestedAt.flatMap { req in lastLiveWriteAt.map { $0 > req } } ?? false
        if !hasNewerLiveWrite {
            isStreaming = !snapshotInterrupted
            isInterrupted = snapshotInterrupted
            if !snapshotInterrupted {
                interruptedAt = nil
            }
            todos = snapshot.todos
            awaitingModel = snapshotInterrupted ? false : snapshot.awaitingModel
            statusText = snapshot.systemStatus
        } else {
            // Merge-only: keep live state authoritative (a stale snapshot must never interrupt
            // an active stream or revert newer todos/status/awaitingModel).
            if !isInterrupted {
                isStreaming = true
            }
            if todos.isEmpty && !snapshot.todos.isEmpty {
                todos = snapshot.todos
            }
        }

        if let startedAt {
            if let existing = runStartedAt {
                runStartedAt = min(existing, startedAt)
            } else {
                runStartedAt = startedAt
            }
        } else if runStartedAt == nil {
            if let ts = snapshot.thinkingStartedAt, ts > 0 {
                runStartedAt = Date(timeIntervalSince1970: ts / 1000)
            } else {
                runStartedAt = Date(timeIntervalSince1970: nowMs / 1000)
            }
        }

        let snapshotCount = snapshot.partialText.count
        if snapshotCount >= partialTextCount && !snapshot.partialText.isEmpty {
            partialText = snapshot.partialText
            partialTextCount = snapshotCount
            displayText = snapshot.partialText
            textNeedsBlockBreak = false
        }

        let trimmedThinking = snapshot.thinkingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedThinking.isEmpty || snapshot.isThinking {
            let thinkingStatus: StepStatus = snapshot.isThinking ? .running : .done
            let thinkingAt = snapshot.thinkingStartedAt ?? nowMs
            if let idx = steps.lastIndex(where: { $0.kind == .thinking }) {
                let existingLen = steps[idx].text?.count ?? 0
                if snapshot.thinkingText.count >= existingLen {
                    steps[idx].text = snapshot.thinkingText
                    steps[idx].title = Self.extractThinkingTitle(from: snapshot.thinkingText)
                }
                if !hasNewerLiveWrite {
                    steps[idx].status = thinkingStatus
                    if thinkingStatus == .done && steps[idx].endedAt == nil {
                        steps[idx].endedAt = nowMs
                    }
                }
                if let dur = snapshot.thinkingDurationMs, steps[idx].durationMs == nil || !hasNewerLiveWrite {
                    steps[idx].durationMs = dur
                }
            } else {
                // If live reply text is already streaming, a late snapshot's thinking burst has
                // already completed — never insert a stuck `.running` thinking step.
                let insertedStatus: StepStatus = (hasNewerLiveWrite && !partialText.isEmpty) ? .done : thinkingStatus
                steps.insert(
                    StreamingStep(
                        id: nextId(prefix: "thinking"),
                        kind: .thinking,
                        at: thinkingAt,
                        endedAt: insertedStatus == .done ? nowMs : nil,
                        status: insertedStatus,
                        text: snapshot.thinkingText,
                        title: Self.extractThinkingTitle(from: snapshot.thinkingText),
                        durationMs: snapshot.thinkingDurationMs
                    ),
                    at: 0
                )
            }
        }

        let activeToolIds = Set(snapshot.activeTools.filter { !$0.isNested }.map { Self.normalizeToolProgressId($0.toolUseId) })
        if !hasNewerLiveWrite {
            for idx in steps.indices where steps[idx].kind == .tool && steps[idx].status == .running {
                if !activeToolIds.contains(steps[idx].toolUseId ?? steps[idx].id) {
                    steps[idx].status = .done
                    steps[idx].endedAt = nowMs
                }
            }
        }
        for tool in snapshot.activeTools where !tool.isNested {
            let normalizedToolId = Self.normalizeToolProgressId(tool.toolUseId)
            if let idx = steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == normalizedToolId }) {
                // Never reopen a tool that a newer live `tool_result` already settled.
                if !hasNewerLiveWrite || steps[idx].status == .unknown {
                    steps[idx].status = .running
                }
                steps[idx].toolInput = tool.toolInput ?? steps[idx].toolInput
                if let input = tool.toolInput?.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: input) {
                    steps[idx].questions = HappyClawWebSocketClient.parseQuestions(from: object)
                }
                if let summary = tool.toolInputSummary, !summary.isEmpty {
                    steps[idx].summary = summary
                }
            } else {
                steps.append(
                    StreamingStep(
                        id: normalizedToolId,
                        kind: .tool,
                        at: nowMs,
                        status: .running,
                        toolUseId: normalizedToolId,
                        toolInput: tool.toolInput,
                        toolName: tool.toolName,
                        skillName: tool.skillName,
                        summary: tool.toolInputSummary,
                        questions: tool.toolInput.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) }.flatMap { HappyClawWebSocketClient.parseQuestions(from: $0) }
                    )
                )
            }
        }

        // Multiset occurrence matching preserves repeated identical progress lines within one turn
        // while staying idempotent across repeated `applySnapshot` calls on reconnect.
        var remainingExistingCounts: [String: Int] = [:]
        for step in steps where step.kind == .text {
            if let text = step.text {
                remainingExistingCounts[text, default: 0] += 1
            }
        }
        for (index, entry) in snapshot.progress.enumerated() {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let count = remainingExistingCounts[trimmed], count > 0 {
                remainingExistingCounts[trimmed] = count - 1
                continue
            }
            steps.append(
                StreamingStep(
                    id: "snapshot-progress-\(index)",
                    kind: .text,
                    at: nowMs,
                    endedAt: nowMs,
                    status: .done,
                    text: trimmed,
                    commentary: true,
                    progress: true
                )
            )
        }
        mergeWorkflowRunsFromSnapshot(snapshot.taskStates, requestedAt: requestedAt, nowMs: nowMs)
        if snapshotInterrupted && !hasNewerLiveWrite {
            freezeForInterrupt(at: nowMs)
        }
    }

    public mutating func finish(at nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000) {
        for idx in steps.indices where steps[idx].status == .running {
            steps[idx].status = .done
            steps[idx].endedAt = nowMs
            if steps[idx].kind == .thinking && steps[idx].durationMs == nil {
                steps[idx].durationMs = Self.safeElapsedMs(from: steps[idx].at, to: nowMs)
            }
        }
        settleWorkflowRunsForFinish(at: nowMs)
        statusText = nil
        awaitingModel = false
        isStreaming = false
        isInterrupted = false
        interruptedAt = nil
    }

    private mutating func nextId(prefix: String) -> String {
        counter += 1
        return "\(prefix)-\(counter)"
    }

    private func lastOpenThinkingIndex() -> Int? {
        steps.lastIndex(where: { $0.kind == .thinking && $0.status == .running })
    }

    private mutating func closeOpenThinking(at nowMs: TimeInterval, durationMs: Int? = nil) {
        guard let idx = lastOpenThinkingIndex() else { return }
        steps[idx].status = .done
        steps[idx].endedAt = nowMs
        steps[idx].durationMs = durationMs ?? Self.safeElapsedMs(from: steps[idx].at, to: nowMs)
    }
}
