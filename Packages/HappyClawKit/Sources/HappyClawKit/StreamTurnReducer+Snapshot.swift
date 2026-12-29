import Foundation

extension StreamTurnReducer {
    mutating func mergeSnapshotToolsAndProgress(
        _ snapshot: StreamSnapshotPayload, hasNewerLiveWrite: Bool, nowMs: TimeInterval
    ) {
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
    }
}
