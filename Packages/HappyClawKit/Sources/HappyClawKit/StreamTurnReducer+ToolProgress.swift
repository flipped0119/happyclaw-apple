import Foundation

public extension StreamTurnReducer {
    /// Strips Claude Code's synthetic `-heartbeat-<N>` suffix from 30s `tool_progress`
    /// heartbeats so they always reconcile onto the original tool step instead of creating
    /// phantom rows or missing progress updates.
    static func normalizeToolProgressId(_ toolUseId: String) -> String {
        let marker = "-heartbeat-"
        guard let markerRange = toolUseId.range(of: marker, options: .backwards),
              markerRange.lowerBound > toolUseId.startIndex else {
            return toolUseId
        }
        let digits = toolUseId[markerRange.upperBound...]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return toolUseId
        }
        return String(toolUseId[..<markerRange.lowerBound])
    }

    /// Maps an active tool name to its localized phase label (aligning with Web `describeToolActivity`).
    static func activeToolPhaseLabel(for toolName: String) -> String {
        switch toolName {
        case "TodoWrite", "TaskCreate", "TaskUpdate":
            return "正在更新计划"
        case "TaskList", "TaskGet":
            return "正在查看计划"
        default:
            return "调用 \(toolName)"
        }
    }
}
