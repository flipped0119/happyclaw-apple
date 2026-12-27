import Foundation
import HappyClawKit

public enum WorkItemPreviewPolicy {
    public static let maxTimelineEvents = 8
    public static let maxFollowupCharacters = 4000

    public static func canFollowup(_ item: WorkItem) -> Bool {
        !WorkItemPolicy.isEnded(item) && item.isDelegated
    }

    public static func recentTimelineEvents(
        from events: [WorkItemEvent], limit: Int = maxTimelineEvents
    ) -> [WorkItemEvent] {
        var latest: [Int: WorkItemEvent] = [:]
        for event in events { latest[event.id] = event }
        let dated = latest.values.map { event in
            (event: event, time: WorkItemPolicy.parseTimestamp(event.createdAt)?.timeIntervalSinceReferenceDate)
        }
        let sorted = dated.sorted { lhs, rhs in
            switch (lhs.time, rhs.time) {
            case let (left?, right?) where left != right: return left > right
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil) where lhs.event.createdAt != rhs.event.createdAt:
                return lhs.event.createdAt > rhs.event.createdAt
            default: return lhs.event.id > rhs.event.id
            }
        }
        return sorted.prefix(max(0, limit)).map { $0.event }
    }

    public static func eventKindLabel(for kind: String) -> String {
        switch kind.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "report": "汇报"
        case "ack": "确认收到"
        case "reply": "群里回复"
        case "handback": "交回路由"
        case "input": "新消息"
        case "reminder": "提醒交回结果"
        case "stop": "停止"
        case "approve": "批准修改"
        case "resume": "恢复"
        case let other: other
        }
    }

    public static func reportStateLabel(for state: String?) -> String? {
        switch state?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" {
        case "": nil
        case "progress": "进展"
        case "waiting": "等待新消息"
        case "ready": "完成"
        case "blocked": "受阻"
        case "failed": "失败"
        case "dropped": "无需处理"
        case let other: other
        }
    }
}

public struct WorkerFollowupFormState: Sendable, Equatable {
    public enum DeliveryMode: String, CaseIterable, Sendable, Equatable, Hashable {
        case steer, queue

        public var isSteer: Bool { self == .steer }
        public var actionTitle: String { isSteer ? "插话引导" : "排队跟进" }
        public var shortLabel: String { isSteer ? "插队" : "排队" }
    }

    public var isExpanded: Bool
    public var draft: String
    public var mode: DeliveryMode
    public var isSubmitting: Bool
    public var errorMessage: String?

    public init(
        isExpanded: Bool = false, draft: String = "", mode: DeliveryMode = .steer,
        isSubmitting: Bool = false, errorMessage: String? = nil
    ) {
        self.isExpanded = isExpanded
        self.draft = draft
        self.mode = mode
        self.isSubmitting = isSubmitting
        self.errorMessage = errorMessage
    }

    public var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var validationError: String? {
        let text = trimmedDraft
        if text.isEmpty { return "跟进内容不能为空" }
        let limit = WorkItemPreviewPolicy.maxFollowupCharacters
        return text.count > limit ? "跟进内容不能超过 \(limit) 字" : nil
    }

    public var canSubmit: Bool { !isSubmitting && validationError == nil }

    public mutating func open() {
        isExpanded = true
        errorMessage = nil
    }

    public mutating func collapseAndReset() {
        isExpanded = false
        draft = ""
        errorMessage = nil
        isSubmitting = false
    }

    public mutating func selectMode(_ next: DeliveryMode) {
        mode = next
        errorMessage = nil
    }

    public mutating func beginSubmission(overrideSteer: Bool? = nil) -> (message: String, steer: Bool)? {
        guard !isSubmitting else { return nil }
        if let validationError {
            errorMessage = validationError
            return nil
        }
        let steer = overrideSteer ?? mode.isSteer
        mode = steer ? .steer : .queue
        isSubmitting = true
        errorMessage = nil
        return (trimmedDraft, steer)
    }

    public mutating func finishSuccess() {
        collapseAndReset()
    }

    public mutating func finishFailure(_ message: String) {
        isSubmitting = false
        isExpanded = true
        errorMessage = message
    }
}
