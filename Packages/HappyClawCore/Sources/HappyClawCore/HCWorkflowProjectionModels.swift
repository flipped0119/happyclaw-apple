import Foundation

// MARK: - Lifecycle Outcomes & Agent States

/// Normalized lifecycle outcome for a workflow run or phase block.
public enum HCWorkflowOutcome: String, Sendable, Equatable, Hashable, CaseIterable {
    case running
    case completed
    case failed
    case stopped
    case stalled

    public var isRunning: Bool { self == .running }
    public var isTerminal: Bool { self != .running }

    /// Concise status wording shared by badges and accessibility summaries.
    public var displayLabel: String {
        switch self {
        case .running: return "运行中"
        case .completed: return "已完成"
        case .failed: return "已失败"
        case .stopped: return "已停止"
        case .stalled: return "已停滞"
        }
    }

    /// Normalizes a raw backend/stream workflow status string into a canonical outcome.
    /// Unknown or unrecognized statuses safely fall back to `.completed`.
    public static func normalize(_ raw: String) -> HCWorkflowOutcome {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "in_progress", "in-progress", "active", "working", "queued", "pending", "started", "starting", "backgrounded":
            return .running
        case "failed", "error", "errored", "timeout", "timed_out":
            return .failed
        case "stopped", "killed", "cancelled", "canceled", "aborted", "interrupted":
            return .stopped
        case "stalled":
            return .stalled
        case "completed", "done", "succeeded", "success", "finished":
            return .completed
        default:
            return .completed
        }
    }
}

/// Normalized execution state for an individual workflow agent.
public enum HCWorkflowAgentState: String, Sendable, Equatable, Hashable, CaseIterable {
    case queued
    case running
    case done
    case failed
    case skipped

    public var isActive: Bool { self == .running || self == .queued }
    public var isTerminal: Bool { self == .done || self == .failed || self == .skipped }

    /// Normalizes tolerant raw agent state strings across hub/SDK versions.
    public static func normalize(_ raw: String) -> HCWorkflowAgentState {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "completed", "done", "succeeded", "success", "finished":
            return .done
        case "running", "in_progress", "in-progress", "active", "working", "started", "starting":
            return .running
        case "queued", "pending", "waiting", "scheduled", "created":
            return .queued
        case "failed", "error", "errored", "timeout", "timed_out":
            return .failed
        case "killed", "cancelled", "canceled", "skipped", "stopped", "aborted", "interrupted":
            return .skipped
        default:
            return .queued
        }
    }
}

// MARK: - Optional Extension Metadata

/// Optional run-level metadata decoupled from `WorkflowRunSnapshot` for staged protocol rollout.
/// All timestamps are Unix epoch seconds (`TimeInterval`).
public struct HCWorkflowRunExtras: Sendable, Equatable, Hashable {
    public static let defaultStalledThresholdSeconds: TimeInterval = 1800

    public let startTime: TimeInterval?
    public let completedAt: TimeInterval?
    public let updatedAt: TimeInterval?
    public let error: String?
    public let toolUseId: String?
    public let stalledThresholdSeconds: TimeInterval

    public init(
        startTime: TimeInterval? = nil,
        completedAt: TimeInterval? = nil,
        updatedAt: TimeInterval? = nil,
        error: String? = nil,
        toolUseId: String? = nil,
        stalledThresholdSeconds: TimeInterval = HCWorkflowRunExtras.defaultStalledThresholdSeconds
    ) {
        self.startTime = startTime
        self.completedAt = completedAt
        self.updatedAt = updatedAt
        self.error = error
        self.toolUseId = toolUseId
        self.stalledThresholdSeconds = stalledThresholdSeconds
    }
}

/// Optional per-agent metadata decoupled from `WorkflowAgentSnapshot` for staged protocol rollout.
/// All timestamps are Unix epoch seconds (`TimeInterval`).
public struct HCWorkflowAgentExtras: Sendable, Equatable, Hashable {
    public let fallbackModel: String?
    public let attempt: Int?
    public let promptPreview: String?
    public let queuedAt: TimeInterval?
    public let startedAt: TimeInterval?
    public let completedAt: TimeInterval?

    public init(
        fallbackModel: String? = nil,
        attempt: Int? = nil,
        promptPreview: String? = nil,
        queuedAt: TimeInterval? = nil,
        startedAt: TimeInterval? = nil,
        completedAt: TimeInterval? = nil
    ) {
        self.fallbackModel = fallbackModel
        self.attempt = attempt
        self.promptPreview = promptPreview
        self.queuedAt = queuedAt
        self.startedAt = startedAt
        self.completedAt = completedAt
    }
}

/// Combined run + agent metadata bag for single-argument projection wiring.
public struct HCWorkflowRunMetadata: Sendable, Equatable, Hashable {
    public let extras: HCWorkflowRunExtras
    public let agentExtras: [String: HCWorkflowAgentExtras]

    public init(extras: HCWorkflowRunExtras = .init(), agentExtras: [String: HCWorkflowAgentExtras] = [:]) {
        self.extras = extras
        self.agentExtras = agentExtras
    }

    public init(
        startTime: TimeInterval? = nil,
        completedAt: TimeInterval? = nil,
        updatedAt: TimeInterval? = nil,
        error: String? = nil,
        toolUseId: String? = nil,
        stalledThresholdSeconds: TimeInterval = HCWorkflowRunExtras.defaultStalledThresholdSeconds,
        agentExtras: [String: HCWorkflowAgentExtras] = [:]
    ) {
        self.extras = HCWorkflowRunExtras(
            startTime: startTime,
            completedAt: completedAt,
            updatedAt: updatedAt,
            error: error,
            toolUseId: toolUseId,
            stalledThresholdSeconds: stalledThresholdSeconds
        )
        self.agentExtras = agentExtras
    }
}

// MARK: - Projected Leaf View Models

/// Pure, SwiftUI-free projection of a single workflow agent row for `Equatable` leaf views.
public struct HCWorkflowAgentRow: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let index: Int
    public let label: String
    public let state: HCWorkflowAgentState
    public let modelBadge: String?
    public let attempt: Int?
    public let lastToolName: String?
    public let lastToolSummary: String?
    public let subtitle: String?
    public let resultPreview: String?
    public let promptPreview: String?
    public let tokensLabel: String?
    public let toolCallsCount: Int
    public let durationLabel: String?

    public init(
        id: String, index: Int, label: String, state: HCWorkflowAgentState,
        modelBadge: String? = nil, attempt: Int? = nil,
        lastToolName: String? = nil, lastToolSummary: String? = nil,
        subtitle: String? = nil,
        resultPreview: String? = nil, promptPreview: String? = nil,
        tokensLabel: String? = nil, toolCallsCount: Int = 0, durationLabel: String? = nil
    ) {
        self.id = id
        self.index = index
        self.label = label
        self.state = state
        self.modelBadge = modelBadge
        self.attempt = attempt
        self.lastToolName = lastToolName
        self.lastToolSummary = lastToolSummary
        self.subtitle = subtitle
        self.resultPreview = resultPreview
        self.promptPreview = promptPreview
        self.tokensLabel = tokensLabel
        self.toolCallsCount = toolCallsCount
        self.durationLabel = durationLabel
    }
}

/// Pure, SwiftUI-free projection of one phase block inside a workflow card.
public struct HCWorkflowPhaseBlock: Identifiable, Sendable, Equatable, Hashable {
    public static let unphasedID = "phase-unphased"

    public let id: String
    public let index: Int
    public let title: String
    public let detail: String?
    public let isActive: Bool
    public let outcome: HCWorkflowOutcome
    public let doneCount: Int
    public let runningCount: Int
    public let failedCount: Int
    public let queuedCount: Int
    public let totalCount: Int
    public let agents: [HCWorkflowAgentRow]
    public let progressFraction: Double

    /// `true` when this trailing block collects agents that declared no phase.
    public var isUnphased: Bool { title.isEmpty }

    /// Count of agents in `.skipped` state (including killed/cancelled agents).
    public var skippedCount: Int {
        agents.reduce(into: 0) { if $1.state == .skipped { $0 += 1 } }
    }

    /// Persona-aligned phase auto-disclosure: open while active or running, folded once settled.
    public var defaultExpanded: Bool { isActive || runningCount > 0 }

    public init(
        id: String, index: Int, title: String, detail: String? = nil,
        isActive: Bool, outcome: HCWorkflowOutcome,
        doneCount: Int, runningCount: Int, failedCount: Int, queuedCount: Int, totalCount: Int,
        agents: [HCWorkflowAgentRow], progressFraction: Double
    ) {
        self.id = id
        self.index = index
        self.title = title
        self.detail = detail
        self.isActive = isActive
        self.outcome = outcome
        self.doneCount = doneCount
        self.runningCount = runningCount
        self.failedCount = failedCount
        self.queuedCount = queuedCount
        self.totalCount = totalCount
        self.agents = agents
        self.progressFraction = progressFraction
    }
}

/// Pure, SwiftUI-free projection of a workflow run card.
public struct HCWorkflowRunCardModel: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let runId: String?
    public let title: String
    public let summary: String?
    public let outcome: HCWorkflowOutcome
    public let isRunning: Bool
    public let progressText: String?
    public let progressFraction: Double
    public let activePhaseTitle: String?
    public let runningAgentCount: Int
    public let failedAgentCount: Int
    public let totalTokensLabel: String?
    public let totalToolCalls: Int
    public let durationLabel: String?
    public let errorHeadline: String?
    public let toolUseId: String?
    public let phases: [HCWorkflowPhaseBlock]
    public let disclosureKey: String
    public let spokenSummary: String

    public init(
        id: String, runId: String? = nil, title: String, summary: String? = nil,
        outcome: HCWorkflowOutcome, isRunning: Bool,
        progressText: String? = nil, progressFraction: Double,
        activePhaseTitle: String? = nil, runningAgentCount: Int, failedAgentCount: Int,
        totalTokensLabel: String? = nil, totalToolCalls: Int,
        durationLabel: String? = nil, errorHeadline: String? = nil, toolUseId: String? = nil,
        phases: [HCWorkflowPhaseBlock], disclosureKey: String, spokenSummary: String
    ) {
        self.id = id
        self.runId = runId
        self.title = title
        self.summary = summary
        self.outcome = outcome
        self.isRunning = isRunning
        self.progressText = progressText
        self.progressFraction = progressFraction
        self.activePhaseTitle = activePhaseTitle
        self.runningAgentCount = runningAgentCount
        self.failedAgentCount = failedAgentCount
        self.totalTokensLabel = totalTokensLabel
        self.totalToolCalls = totalToolCalls
        self.durationLabel = durationLabel
        self.errorHeadline = errorHeadline
        self.toolUseId = toolUseId
        self.phases = phases
        self.disclosureKey = disclosureKey
        self.spokenSummary = spokenSummary
    }
}
