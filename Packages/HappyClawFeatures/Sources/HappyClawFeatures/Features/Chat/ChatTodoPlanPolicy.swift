import Foundation
import HappyClawKit

/// Pure summary & expansion state machine for the active chat plan card
/// (aligned 1:1 with HappyClaw Web `TodoProgressPanel.tsx`).
public struct HCChatTodoPlanSummary: Equatable, Sendable {
    public let completedCount: Int
    public let totalCount: Int
    public let progress: Double
    public let isAllDone: Bool
    /// Per-item identity keys used to distinguish incremental `TaskCreate` appends from a
    /// brand-new plan. Positional ID-less `TodoWrite` entries (`todo-*`) include content so
    /// two distinct same-length plans never collide.
    public let itemKeys: [String]
    /// Joined signature for SwiftUI `.onChange` identity.
    public let planSignature: String

    public init(todos: [TodoItem]) {
        let completed = todos.reduce(into: 0) { count, item in
            if item.status == "completed" { count += 1 }
        }
        let total = todos.count
        let keys = todos.map { item -> String in
            item.id.hasPrefix("todo-") ? "\(item.id)\u{0001}\(item.content)" : item.id
        }
        self.completedCount = completed
        self.totalCount = total
        self.progress = total > 0 ? Double(completed) / Double(total) : 0
        self.isAllDone = total > 0 && completed == total
        self.itemKeys = keys
        self.planSignature = keys.joined(separator: "\u{0000}")
    }

    public var headerTitle: String {
        isAllDone ? "计划已完成" : "计划"
    }

    public var countText: String {
        "\(completedCount)/\(totalCount)"
    }

    public var resetKey: HCChatTodoPlanResetKey {
        HCChatTodoPlanResetKey(isAllDone: isAllDone, itemKeys: itemKeys)
    }
}

public struct HCChatTodoPlanResetKey: Equatable, Hashable, Sendable {
    public let isAllDone: Bool
    public let itemKeys: [String]

    public init(isAllDone: Bool, itemKeys: [String]) {
        self.isAllDone = isAllDone
        self.itemKeys = itemKeys
    }
}

/// Manages default-expanded in-progress display, automatic collapse upon completion,
/// click-to-reopen inspection, and automatic manual-override reset when completion flips
/// or a new plan arrives (while preserving manual collapse across incremental `TaskCreate` appends).
public struct HCChatTodoPlanExpansionState: Equatable, Sendable {
    public private(set) var manualExpanded: Bool?
    private var lastResetKey: HCChatTodoPlanResetKey?

    public init(manualExpanded: Bool? = nil) {
        self.manualExpanded = manualExpanded
    }

    private static func isIncrementalAppend(from previous: HCChatTodoPlanResetKey, to next: HCChatTodoPlanResetKey) -> Bool {
        guard previous.isAllDone == next.isAllDone,
              !previous.itemKeys.isEmpty,
              next.itemKeys.count >= previous.itemKeys.count else {
            return false
        }
        return next.itemKeys.starts(with: previous.itemKeys)
    }

    public func isExpanded(for summary: HCChatTodoPlanSummary) -> Bool {
        let nextKey = summary.resetKey
        let effectiveManual: Bool?
        if let lastResetKey, lastResetKey != nextKey, !Self.isIncrementalAppend(from: lastResetKey, to: nextKey) {
            effectiveManual = nil
        } else {
            effectiveManual = manualExpanded
        }
        return effectiveManual ?? !summary.isAllDone
    }

    /// Resets any manual toggle whenever completion state flips or a genuinely new plan arrives.
    /// Incremental `TaskCreate` appends to an active plan keep the user's manual toggle intact.
    @discardableResult
    public mutating func reconcile(with summary: HCChatTodoPlanSummary) -> Bool {
        let nextKey = summary.resetKey
        guard lastResetKey != nextKey else { return false }
        if let previous = lastResetKey, Self.isIncrementalAppend(from: previous, to: nextKey) {
            lastResetKey = nextKey
            return false
        }
        lastResetKey = nextKey
        manualExpanded = nil
        return true
    }

    /// Clears remembered state when switching sessions or when the plan disappears.
    public mutating func reset() {
        manualExpanded = nil
        lastResetKey = nil
    }

    /// Toggles the user's explicit open/closed preference for the current plan state.
    public mutating func toggle(for summary: HCChatTodoPlanSummary) {
        let currentlyExpanded = isExpanded(for: summary)
        lastResetKey = summary.resetKey
        manualExpanded = !currentlyExpanded
    }
}
