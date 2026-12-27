import Foundation

private struct TaskCreateToolInput: Decodable {
    let subject: String?
}

private struct TaskUpdateToolInput: Decodable {
    let taskId: String?
    let status: String?
    let subject: String?

    enum CodingKeys: String, CodingKey { case taskId, status, subject }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        if let str = try? c.decode(String.self, forKey: .taskId) {
            taskId = str
        } else if let intVal = try? c.decode(Int.self, forKey: .taskId) {
            taskId = String(intVal)
        } else {
            taskId = nil
        }
    }
}

private struct CreatedTaskPreviewPayload: Decodable {
    struct InnerTask: Decodable {
        let id: String?
        enum CodingKeys: String, CodingKey { case id }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let s = try? c.decode(String.self, forKey: .id) { id = s }
            else if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
            else { id = nil }
        }
    }
    let id: String?
    let taskId: String?
    let task: InnerTask?
    enum CodingKeys: String, CodingKey { case id, taskId, task }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        task = try c.decodeIfPresent(InnerTask.self, forKey: .task)
        if let s = try? c.decode(String.self, forKey: .id) { id = s }
        else if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = nil }
        if let s = try? c.decode(String.self, forKey: .taskId) { taskId = s }
        else if let i = try? c.decode(Int.self, forKey: .taskId) { taskId = String(i) }
        else { taskId = nil }
    }
}

public extension TodoItem {
    /// Reconstructs the plan checklist across the trailing contiguous assistant messages of the
    /// latest turn so multi-message turns splitting `TaskCreate` and `TaskUpdate` preserve every
    /// task's subject and state.
    static func fromTrailingAssistantMessages(_ messages: [ChatMessage]) -> [TodoItem] {
        var trailingSteps: [[StreamingStep]] = []
        for message in messages.reversed() {
            if !message.isFromMe { break }
            if let steps = message.steps, !steps.isEmpty {
                trailingSteps.append(steps)
            }
        }
        guard !trailingSteps.isEmpty else { return [] }
        let chronological = trailingSteps.reversed().flatMap { $0 }
        return fromSteps(chronological) ?? []
    }

    /// Reconstructs the final plan checklist from a settled message's persisted tool steps.
    ///
    /// Supports both legacy `TodoWrite` snapshots and Claude Code's `TaskCreate` / `TaskUpdate`
    /// plan mutations (aligning with HappyClaw runner's live `todo_update` projection).
    /// Returns `nil` when `steps` contain no valid plan mutation so callers can keep scanning
    /// earlier assistant messages in the same turn.
    static func fromSteps(_ steps: [StreamingStep]) -> [TodoItem]? {
        var order: [String] = []
        var itemsById: [String: TodoItem] = [:]
        var nextAutoId = 1
        var hasPlanMutation = false

        for step in steps where step.kind == .tool {
            switch step.toolName {
            case "TodoWrite":
                guard step.status != .error,
                      let todos = TodoItem.fromToolInput(step.toolInput) else { continue }
                hasPlanMutation = true
                order.removeAll(keepingCapacity: true)
                itemsById.removeAll(keepingCapacity: true)
                for todo in todos {
                    if itemsById[todo.id] == nil {
                        order.append(todo.id)
                    }
                    itemsById[todo.id] = todo
                    if let numeric = Int(todo.id), numeric >= nextAutoId {
                        nextAutoId = numeric + 1
                    }
                }

            case "TaskCreate":
                guard step.status != .error,
                      let data = step.toolInput?.data(using: .utf8),
                      let parsed = try? JSONDecoder().decode(TaskCreateToolInput.self, from: data),
                      let subject = trimmedNonEmpty(parsed.subject) else { continue }
                hasPlanMutation = true
                let resolvedId = extractCreatedTaskId(from: step.resultPreview) ?? String(nextAutoId)
                if let numeric = Int(resolvedId), numeric >= nextAutoId {
                    nextAutoId = numeric + 1
                } else {
                    nextAutoId += 1
                }
                if itemsById[resolvedId] == nil {
                    order.append(resolvedId)
                }
                itemsById[resolvedId] = TodoItem(id: resolvedId, content: subject, status: "pending")

            case "TaskUpdate":
                guard step.status != .error,
                      let data = step.toolInput?.data(using: .utf8),
                      let parsed = try? JSONDecoder().decode(TaskUpdateToolInput.self, from: data),
                      let taskId = trimmedNonEmpty(parsed.taskId) else { continue }
                let rawStatus = trimmedNonEmpty(parsed.status)
                if rawStatus == "deleted" {
                    if itemsById.removeValue(forKey: taskId) != nil {
                        order.removeAll { $0 == taskId }
                        hasPlanMutation = true
                    }
                    continue
                }
                hasPlanMutation = true
                let existing = itemsById[taskId]
                let subject = trimmedNonEmpty(parsed.subject) ?? existing?.content ?? "Task #\(taskId)"
                let nextStatus: String
                switch rawStatus {
                case "pending", "in_progress", "completed":
                    nextStatus = rawStatus ?? "pending"
                default:
                    nextStatus = existing?.status ?? "pending"
                }
                if existing == nil {
                    order.append(taskId)
                }
                itemsById[taskId] = TodoItem(id: taskId, content: subject, status: nextStatus)

            default:
                continue
            }
        }

        guard hasPlanMutation else { return nil }
        return order.compactMap { itemsById[$0] }
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func extractCreatedTaskId(from preview: String?) -> String? {
        guard let preview, !preview.isEmpty else { return nil }
        if let data = preview.data(using: .utf8),
           let parsed = try? JSONDecoder().decode(CreatedTaskPreviewPayload.self, from: data),
           let id = trimmedNonEmpty(parsed.task?.id ?? parsed.id ?? parsed.taskId) {
            return id
        }
        guard let hashRange = preview.range(of: "Task #", options: .caseInsensitive) else {
            return nil
        }
        let remainder = preview[hashRange.upperBound...]
        let digits = remainder.prefix { $0.isASCII && $0.isNumber }
        return digits.isEmpty ? nil : String(digits)
    }
}
