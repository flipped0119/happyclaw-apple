import Foundation

// MARK: - Lossy Decoding Helpers (Shared within HappyClawKit Workflow Models)

extension KeyedDecodingContainer {
    func decodeLossyInt(forKey key: Key) -> Int? {
        if let value = try? decode(Int.self, forKey: key) {
            return value
        }
        if let doubleValue = try? decode(Double.self, forKey: key),
           doubleValue.isFinite,
           doubleValue >= -0x1p63,
           doubleValue < 0x1p63 {
            return Int(doubleValue)
        }
        return nil
    }

    func decodeLossyTimeInterval(forKey key: Key) -> TimeInterval? {
        if let doubleValue = try? decode(Double.self, forKey: key),
           doubleValue.isFinite {
            return doubleValue
        }
        if let intValue = try? decode(Int.self, forKey: key) {
            return TimeInterval(intValue)
        }
        return nil
    }
}

extension WorkflowAgentSnapshot {
    public static func == (lhs: WorkflowAgentSnapshot, rhs: WorkflowAgentSnapshot) -> Bool {
        lhs.index == rhs.index
            && lhs.label == rhs.label
            && lhs.phaseIndex == rhs.phaseIndex
            && lhs.phaseTitle == rhs.phaseTitle
            && lhs.agentId == rhs.agentId
            && lhs.model == rhs.model
            && lhs.fallbackModel == rhs.fallbackModel
            && lhs.state == rhs.state
            && lhs.queuedAt == rhs.queuedAt
            && lhs.startedAt == rhs.startedAt
            && lhs.completedAt == rhs.completedAt
            && lhs.attempt == rhs.attempt
            && lhs.lastToolName == rhs.lastToolName
            && lhs.lastToolSummary == rhs.lastToolSummary
            && lhs.promptPreview == rhs.promptPreview
            && lhs.resultPreview == rhs.resultPreview
            && lhs.tokens == rhs.tokens
            && lhs.toolCalls == rhs.toolCalls
            && lhs.durationMs == rhs.durationMs
    }
}

extension WorkflowRunSnapshot {
    public static func == (lhs: WorkflowRunSnapshot, rhs: WorkflowRunSnapshot) -> Bool {
        lhs.taskId == rhs.taskId
            && lhs.runId == rhs.runId
            && lhs.workflowName == rhs.workflowName
            && lhs.summary == rhs.summary
            && lhs.status == rhs.status
            && lhs.startTime == rhs.startTime
            && lhs.completedAt == rhs.completedAt
            && lhs.durationMs == rhs.durationMs
            && lhs.agentCount == rhs.agentCount
            && lhs.totalTokens == rhs.totalTokens
            && lhs.totalToolCalls == rhs.totalToolCalls
            && lhs.error == rhs.error
            && lhs.toolUseId == rhs.toolUseId
            && lhs.phases == rhs.phases
            && lhs.agents == rhs.agents
    }
}
