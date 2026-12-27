import Foundation
import HappyClawKit

public enum WorkItemPreviewPolicy {
    public static let maxTimelineEvents = 8
    public static let maxFollowupCharacters = 4000

    public static func canFollowup(_ item: WorkItem) -> Bool {
        !WorkItemPolicy.isEnded(item) && item.isDelegated
    }

    public static func followupToastMessage(for delivery: WorkItemFollowupDelivery) -> String {
        switch delivery {
        case .steered: "已插话引导"
        case .started: "已启动处理跟进"
        case .queued: "已排队跟进"
        case .waiting: "已送达，等待任务处理"
        case .unknown: "已发送跟进"
        }
    }

    public static func recentTimelineEvents(
        from events: [WorkItemEvent], limit: Int = maxTimelineEvents
    ) -> [WorkItemEvent] {
        let deduped = WorkItemEvent.deduplicatedKeepingLatest(events)
        let dated = deduped.map { event in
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
    public var submissionToken: UUID?

    public init(
        isExpanded: Bool = false, draft: String = "", mode: DeliveryMode = .steer,
        isSubmitting: Bool = false, errorMessage: String? = nil, submissionToken: UUID? = nil
    ) {
        self.isExpanded = isExpanded
        self.draft = draft
        self.mode = mode
        self.isSubmitting = isSubmitting
        self.errorMessage = errorMessage
        self.submissionToken = submissionToken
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

    /// Hides the form without discarding an unsent draft or clearing an in-flight submission.
    public mutating func collapse() {
        isExpanded = false
    }

    public mutating func collapseAndReset() {
        isExpanded = false
        draft = ""
        errorMessage = nil
        isSubmitting = false
        submissionToken = nil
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
        submissionToken = UUID()
        errorMessage = nil
        return (trimmedDraft, steer)
    }

    public mutating func finishSuccess() {
        collapseAndReset()
    }

    public mutating func finishFailure(_ message: String, keepExpanded: Bool = true) {
        isSubmitting = false
        submissionToken = nil
        isExpanded = keepExpanded
        errorMessage = message
    }
}

/// Preserves per-work-item follow-up form drafts and in-flight submission state across form switches,
/// while gating asynchronous submission completions on a per-submission token and pool generation.
public struct WorkerFollowupDraftPool: Sendable, Equatable {
    public struct SubmissionReceipt: Sendable, Equatable {
        public let itemID: String
        public let token: UUID
        public let poolGeneration: Int
        public let message: String
        public let steer: Bool
    }

    public private(set) var activeItemID: String?
    public private(set) var statesByItemID: [String: WorkerFollowupFormState] = [:]
    public private(set) var poolGeneration: Int = 0

    public init() {}

    public subscript(itemID: String) -> WorkerFollowupFormState {
        get { statesByItemID[itemID] ?? WorkerFollowupFormState() }
        set { statesByItemID[itemID] = newValue }
    }

    public mutating func activate(_ itemID: String) {
        if let previous = activeItemID, previous != itemID {
            var prev = self[previous]
            prev.collapse()
            statesByItemID[previous] = prev
        }
        activeItemID = itemID
        var next = self[itemID]
        next.open()
        statesByItemID[itemID] = next
    }

    public mutating func collapse(_ itemID: String) {
        var state = self[itemID]
        state.collapse()
        statesByItemID[itemID] = state
        if activeItemID == itemID { activeItemID = nil }
    }

    public mutating func cancelAndReset(_ itemID: String) {
        var state = self[itemID]
        state.collapseAndReset()
        statesByItemID.removeValue(forKey: itemID)
        if activeItemID == itemID { activeItemID = nil }
    }

    public mutating func beginSubmission(
        for itemID: String,
        overrideSteer: Bool? = nil
    ) -> SubmissionReceipt? {
        var state = self[itemID]
        guard let submission = state.beginSubmission(overrideSteer: overrideSteer),
              let token = state.submissionToken else {
            statesByItemID[itemID] = state
            return nil
        }
        statesByItemID[itemID] = state
        return SubmissionReceipt(
            itemID: itemID,
            token: token,
            poolGeneration: poolGeneration,
            message: submission.message,
            steer: submission.steer
        )
    }

    @discardableResult
    public mutating func finishSubmission(
        _ receipt: SubmissionReceipt,
        succeeded: Bool,
        failureMessage: String? = nil
    ) -> Bool {
        guard receipt.poolGeneration == poolGeneration,
              var state = statesByItemID[receipt.itemID],
              state.submissionToken == receipt.token else {
            return false
        }
        if succeeded {
            state.finishSuccess()
            statesByItemID.removeValue(forKey: receipt.itemID)
            if activeItemID == receipt.itemID { activeItemID = nil }
        } else {
            state.finishFailure(
                failureMessage ?? "跟进未发送，请检查连接后重试",
                keepExpanded: activeItemID == receipt.itemID
            )
            statesByItemID[receipt.itemID] = state
        }
        return true
    }

    public mutating func resetAll() {
        poolGeneration &+= 1
        activeItemID = nil
        statesByItemID.removeAll()
    }
}
