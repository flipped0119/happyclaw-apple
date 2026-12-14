import Foundation
import HappyClawKit

/// Pure visibility policy for `StepsTraceDisclosure` during a live streaming turn.
///
/// Regular steps (`kind != .task`) and background/subagent tasks (`kind == .task`) share the
/// same collapsible "执行过程" disclosure so collapsing it hides the entire process trace
/// (only interactive approval/question cards stay visible). When expanded, long lists of
/// finished tasks collapse older entries while keeping every running task visible.
public enum StepsTraceDisclosurePolicy {
    public static let defaultVisibleStepCount = 5
    public static let defaultVisibleTaskCount = 5

    public struct IndexedTask: Equatable, Sendable {
        /// Zero-based position in the turn's full task list, so task indices stay stable when older tasks are hidden.
        public let originalIndex: Int
        public let step: StreamingStep

        public init(originalIndex: Int, step: StreamingStep) {
            self.originalIndex = originalIndex
            self.step = step
        }
    }

    public struct Slice: Equatable, Sendable {
        public let visibleSteps: [StreamingStep]
        public let hiddenOlderStepCount: Int
        public let totalStepCount: Int

        public let visibleTasks: [IndexedTask]
        public let hiddenOlderTaskCount: Int
        public let totalTaskCount: Int
        /// True when collapsing back from `showAllTasks == true` would actually hide at least one finished task.
        public let canCollapseTasks: Bool

        public init(
            visibleSteps: [StreamingStep],
            hiddenOlderStepCount: Int,
            totalStepCount: Int,
            visibleTasks: [IndexedTask],
            hiddenOlderTaskCount: Int,
            totalTaskCount: Int,
            canCollapseTasks: Bool
        ) {
            self.visibleSteps = visibleSteps
            self.hiddenOlderStepCount = hiddenOlderStepCount
            self.totalStepCount = totalStepCount
            self.visibleTasks = visibleTasks
            self.hiddenOlderTaskCount = hiddenOlderTaskCount
            self.totalTaskCount = totalTaskCount
            self.canCollapseTasks = canCollapseTasks
        }
    }

    public static func slice(
        steps: [StreamingStep],
        isExpanded: Bool,
        showAllSteps: Bool,
        showAllTasks: Bool,
        defaultStepLimit: Int = defaultVisibleStepCount,
        defaultTaskLimit: Int = defaultVisibleTaskCount
    ) -> Slice {
        let regular = steps.filter { $0.kind != .task }
        let tasks = steps.filter { $0.kind == .task }

        guard isExpanded else {
            return Slice(
                visibleSteps: [],
                hiddenOlderStepCount: 0,
                totalStepCount: regular.count,
                visibleTasks: [],
                hiddenOlderTaskCount: 0,
                totalTaskCount: tasks.count,
                canCollapseTasks: false
            )
        }

        let stepLimit = max(1, defaultStepLimit)
        let shownSteps: [StreamingStep]
        let hiddenSteps: Int
        if !showAllSteps && regular.count > stepLimit {
            hiddenSteps = regular.count - stepLimit
            shownSteps = Array(regular.suffix(stepLimit))
        } else {
            hiddenSteps = 0
            shownSteps = regular
        }

        let taskLimit = max(1, defaultTaskLimit)
        let runningIndices = Set(tasks.indices.filter { tasks[$0].status == .running })
        let remainingBudget = max(0, taskLimit - runningIndices.count)
        let finishedCount = tasks.count - runningIndices.count
        let collapsibleTaskCount = tasks.count > taskLimit ? max(0, finishedCount - remainingBudget) : 0

        let shownTasks: [IndexedTask]
        let hiddenTasks: Int
        if !showAllTasks && collapsibleTaskCount > 0 {
            let recentFinishedIndices = tasks.indices
                .filter { !runningIndices.contains($0) }
                .suffix(remainingBudget)
            let kept = runningIndices.union(recentFinishedIndices)
            shownTasks = tasks.indices.compactMap { idx in
                kept.contains(idx) ? IndexedTask(originalIndex: idx, step: tasks[idx]) : nil
            }
            hiddenTasks = tasks.count - shownTasks.count
        } else {
            shownTasks = tasks.enumerated().map { IndexedTask(originalIndex: $0.offset, step: $0.element) }
            hiddenTasks = 0
        }

        return Slice(
            visibleSteps: shownSteps,
            hiddenOlderStepCount: hiddenSteps,
            totalStepCount: regular.count,
            visibleTasks: shownTasks,
            hiddenOlderTaskCount: hiddenTasks,
            totalTaskCount: tasks.count,
            canCollapseTasks: showAllTasks && collapsibleTaskCount > 0
        )
    }

    /// Stable list-scope key for persisting a live turn's disclosure state across cell recycling.
    /// Returns `nil` when `startedAt` is absent or out of safe millisecond `Int64` range.
    public static func liveTurnScope(sessionKey: String? = nil, startedAt: Date?) -> String? {
        guard let startedAt else { return nil }
        let rawMs = startedAt.timeIntervalSince1970 * 1000.0
        // Double cannot represent Int64.max exactly; stay strictly within safe bounds to avoid trapping.
        let safeBound = 9_000_000_000_000_000.0
        guard rawMs.isFinite, rawMs >= -safeBound, rawMs <= safeBound else { return nil }
        let tsMs = Int64(rawMs.rounded())
        if let sessionKey, !sessionKey.isEmpty {
            return "live-turn-\(sessionKey)-\(tsMs)"
        }
        return "live-turn-\(tsMs)"
    }
}
