import Foundation
import HappyClawKit

private func nonBlank(_ value: String?) -> String? {
    guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return value
}

/// One task's bounded stream history. The task list remains authoritative for lifecycle.
public struct HCLiveSubagentTaskState: Sendable, Equatable {
    public static let maxActiveTools = 10
    public static let maxRecentTools = 20
    public static let maxThinkingTailChars = 4_000
    public static let maxTextTailChars = 8_000
    public static let maxFinalResultChars = 16_000

    public let taskId: String
    public private(set) var subagentType: String?
    public private(set) var activeTools: [BackgroundTaskSubagentTool] = []
    public private(set) var endedToolIds: Set<String> = []
    public private(set) var hasObservedToolLifecycle = false
    public private(set) var recentTools: [BackgroundTaskSubagentRecentTool] = []
    public private(set) var thinkingTail = ""
    public private(set) var textTail = ""
    public private(set) var finalResult: String?
    public private(set) var lastToolName: String?
    public private(set) var updatedAtMs: Int64
    private var sequence: UInt64 = 0

    public init(taskId: String, subagentType: String? = nil, updatedAtMs: Int64 = 0) {
        self.taskId = taskId
        self.subagentType = subagentType
        self.updatedAtMs = updatedAtMs
    }

    public mutating func clearActiveTools() {
        activeTools.removeAll()
    }

    public mutating func apply(_ event: StreamEventPayload, nowMs: Int64) {
        switch event.eventType {
        case "text_delta":
            guard let text = event.text, !text.isEmpty else { return }
            textTail = String((textTail + text).suffix(Self.maxTextTailChars))
        case "thinking_delta":
            guard let text = event.text, !text.isEmpty else { return }
            thinkingTail = String((thinkingTail + text).suffix(Self.maxThinkingTailChars))
        case "tool_use_start", "tool_progress":
            let starting = event.eventType == "tool_use_start"
            let id = nonBlank(event.toolUseId) ?? "subtool-\(sequence)"
            let index = activeTools.firstIndex { $0.id == id }
            guard starting || (event.toolUseId != nil && index != nil) else { return }
            let previous = index.map { activeTools[$0] }
            let name = nonBlank(event.toolName) ?? previous?.toolName ?? "unknown"
            let tool = BackgroundTaskSubagentTool(
                toolUseId: id, toolName: name,
                skillName: nonBlank(event.skillName) ?? previous?.skillName,
                toolInputSummary: nonBlank(event.toolInputSummary) ?? previous?.toolInputSummary,
                elapsedSeconds: event.elapsedSeconds ?? previous?.elapsedSeconds
            )
            if let index {
                activeTools[index] = tool
            } else {
                activeTools.append(tool)
                if activeTools.count > Self.maxActiveTools { activeTools.removeFirst() }
            }
            if starting {
                hasObservedToolLifecycle = true
                endedToolIds.remove(id)
                lastToolName = name
                let label = tool.skillName.map { "技能 \($0)" } ?? "工具 \(name)"
                record(label + (tool.toolInputSummary.map { " (\($0))" } ?? ""), isSkill: tool.skillName != nil)
            }
        case "tool_use_end", "tool_result":
            guard let id = nonBlank(event.toolUseId) else { return }
            hasObservedToolLifecycle = true
            endedToolIds.insert(id)
            let ended = activeTools.first { $0.id == id }
            activeTools.removeAll { $0.id == id }
            let name = ended?.toolName ?? nonBlank(event.toolName) ?? id
            lastToolName = name
            record((event.isError == true ? "✗ " : "✓ ") + name)
        case "task_notification":
            hasObservedToolLifecycle = true
            clearActiveTools()
            if let result = nonBlank(event.taskResult) {
                finalResult = String(result.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxFinalResultChars))
            }
        default:
            return
        }
        subagentType = nonBlank(event.subagentType) ?? subagentType
        updatedAtMs = nowMs
    }

    private mutating func record(_ text: String, isSkill: Bool = false) {
        sequence &+= 1
        recentTools.append(.init(id: "rt-\(sequence)", text: text, kind: isSkill ? "skill" : "tool"))
        if recentTools.count > Self.maxRecentTools { recentTools.removeFirst() }
    }
}

public struct HCSubagentActivitySnapshot: Sendable, Equatable {
    public let taskId: String
    public let subagentType: String?
    public let lastToolName: String?
    public let activeTools: [BackgroundTaskSubagentTool]
    public let recentTools: [BackgroundTaskSubagentRecentTool]
    public let thinkingTail: String
    public let textTail: String
    public let finalResult: String?
    public let isFromLiveStream: Bool

    public var hasContent: Bool {
        !activeTools.isEmpty || !recentTools.isEmpty || nonBlank(thinkingTail) != nil || primaryOutputText != nil
    }

    public var primaryOutputText: String? {
        (nonBlank(finalResult) ?? nonBlank(textTail))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum HCSubagentActivityProjection {
    public static func project(
        task: SessionBackgroundTask,
        liveState: HCLiveSubagentTaskState?,
        serverTrace: BackgroundTaskSubagentTrace?,
        fallbackOutputText: String? = nil
    ) -> HCSubagentActivitySnapshot {
        let live = liveState?.taskId == task.id ? liveState : nil
        let active = live?.activeTools ?? []
        let recent = live?.recentTools ?? []
        let thinking = nonBlank(live?.thinkingTail)
        let text = nonBlank(live?.textTail)
        let result = nonBlank(live?.finalResult)
        let finalResult = result ?? nonBlank(serverTrace?.finalResult)
        let textTail = text ?? nonBlank(serverTrace?.textTail)
            ?? (finalResult == nil ? nonBlank(fallbackOutputText) : nil)
        let activeTools: [BackgroundTaskSubagentTool]
        if !task.status.isRunning {
            activeTools = []
        } else if let live {
            // A live lifecycle can authoritatively report zero tools even with a stale trace.
            if !active.isEmpty || live.hasObservedToolLifecycle {
                activeTools = active
            } else {
                activeTools = (serverTrace?.activeTools ?? []).filter { !live.endedToolIds.contains($0.id) }
            }
        } else {
            activeTools = serverTrace?.activeTools ?? []
        }
        let hasLiveContent = !active.isEmpty || !recent.isEmpty || thinking != nil || text != nil || result != nil
        return HCSubagentActivitySnapshot(
            taskId: task.id,
            subagentType: nonBlank(live?.subagentType) ?? task.subagentType,
            lastToolName: nonBlank(live?.lastToolName) ?? task.lastToolName,
            activeTools: activeTools,
            recentTools: recent.isEmpty ? serverTrace?.recentTools ?? [] : recent,
            thinkingTail: thinking ?? serverTrace?.thinkingTail ?? "",
            textTail: textTail ?? "",
            finalResult: finalResult,
            isFromLiveStream: hasLiveContent
        )
    }
}
