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

        public init(
            visibleSteps: [StreamingStep],
            hiddenOlderStepCount: Int,
            totalStepCount: Int,
            visibleTasks: [IndexedTask],
            hiddenOlderTaskCount: Int,
            totalTaskCount: Int
        ) {
            self.visibleSteps = visibleSteps
            self.hiddenOlderStepCount = hiddenOlderStepCount
            self.totalStepCount = totalStepCount
            self.visibleTasks = visibleTasks
            self.hiddenOlderTaskCount = hiddenOlderTaskCount
            self.totalTaskCount = totalTaskCount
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
                totalTaskCount: tasks.count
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
        let shownTasks: [IndexedTask]
        let hiddenTasks: Int
        if !showAllTasks && tasks.count > taskLimit {
            let runningIndices = Set(tasks.indices.filter { tasks[$0].status == .running })
            let remainingBudget = max(0, taskLimit - runningIndices.count)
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
            totalTaskCount: tasks.count
        )
    }

    /// Stable list-scope key for persisting the live turn's collapsed state across cell recycling.
    public static func liveTurnScope(sessionId: String? = nil, startedAt: Date?) -> String? {
        guard let startedAt else { return nil }
        let ts = Int64(startedAt.timeIntervalSince1970)
        if let sessionId, !sessionId.isEmpty {
            return "live-turn-\(sessionId)-\(ts)"
        }
        return "live-turn-\(ts)"
    }
}
