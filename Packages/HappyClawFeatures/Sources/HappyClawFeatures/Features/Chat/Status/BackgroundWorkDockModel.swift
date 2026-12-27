import Foundation
import Observation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Pure value-type inputs for computing the unified composer-dock background work snapshot.
/// Separated from SwiftUI `View.body` so sorting and merging run only when inputs genuinely change
/// and can execute off the main thread via `OffMainWork.run` (inspired by persona #41247 / 1cd14fbd89).
public struct BackgroundWorkDockInputs: Equatable, Sendable {
    public let sessionKey: String
    public let sessionId: String
    public let includeDelegated: Bool
    public let workItems: [WorkItem]
    public let workItemsRevision: UInt64
    public let sdkTasks: [SessionBackgroundTask]
    public let sdkTasksRevision: UInt64
    public let personWroteAtMs: Int64?
    public let workspaceError: String?

    public init(
        sessionKey: String,
        sessionId: String,
        includeDelegated: Bool,
        workItems: [WorkItem],
        workItemsRevision: UInt64,
        sdkTasks: [SessionBackgroundTask],
        sdkTasksRevision: UInt64,
        personWroteAtMs: Int64?,
        workspaceError: String?
    ) {
        self.sessionKey = sessionKey
        self.sessionId = sessionId
        self.includeDelegated = includeDelegated
        self.workItems = workItems
        self.workItemsRevision = workItemsRevision
        self.sdkTasks = sdkTasks
        self.sdkTasksRevision = sdkTasksRevision
        self.personWroteAtMs = personWroteAtMs
        self.workspaceError = workspaceError
    }

    public static func empty(sessionKey: String = "", sessionId: String = "") -> BackgroundWorkDockInputs {
        BackgroundWorkDockInputs(
            sessionKey: sessionKey,
            sessionId: sessionId,
            includeDelegated: false,
            workItems: [],
            workItemsRevision: 0,
            sdkTasks: [],
            sdkTasksRevision: 0,
            personWroteAtMs: nil,
            workspaceError: nil
        )
    }
}

/// Immutable, pre-sorted render snapshot consumed by `BackgroundWorkDockView`.
public struct BackgroundWorkDockSnapshot: Equatable, Sendable {
    public let sessionKey: String
    public let items: [UnifiedBackgroundItem]
    public let summary: UnifiedBackgroundSummary
    public let workspaceError: String?

    public static let empty = BackgroundWorkDockSnapshot(
        sessionKey: "",
        items: [],
        summary: .empty,
        workspaceError: nil
    )

    public init(
        sessionKey: String,
        items: [UnifiedBackgroundItem],
        summary: UnifiedBackgroundSummary,
        workspaceError: String?
    ) {
        self.sessionKey = sessionKey
        self.items = items
        self.summary = summary
        self.workspaceError = workspaceError
    }

    public var isVisible: Bool {
        !items.isEmpty || workspaceError != nil
    }

    public var isOverflowList: Bool {
        items.count > UnifiedBackgroundWorkPolicy.autoExpandMax
    }
}

/// Change-driven, off-main-capable snapshot cache for `BackgroundWorkDockView`.
///
/// Key properties (aligned with persona `ActionBarModel` / `1cd14fbd89`):
/// - **Zero work in SwiftUI `body`**: `body` reads only `snapshot`, `revision`, and `expandState`.
///   Elapsed 1Hz ticks live in isolated leaf views and never call into this model.
/// - **Fingerprint short-circuit**: identical `(sessionKey, includeDelegated, workItemsRevision,
///   sdkTasksRevision, personWroteAtMs, workspaceError)` inputs return in O(1) without sorting or
///   bumping `revision`.
/// - **Immediate first frame & session switch**: first draw and session switches compute
///   synchronously so Frame 1 never flickers, and reset bucket disclosure state cleanly.
/// - **Structured off-main updates (`OffMainWork.run`)**: subsequent updates on the same session
///   coalesce and run off the main actor with a monotonic stamp fence so stale results never
///   overwrite a newer session switch or newer inputs.
@MainActor
@Observable
public final class BackgroundWorkDockModel {
    public struct InputFingerprint: Equatable, Sendable {
        public let sessionKey: String
        public let includeDelegated: Bool
        public let workItemsRevision: UInt64
        public let sdkTasksRevision: UInt64
        public let personWroteAtMs: Int64?
        public let workspaceError: String?

        public init(from inputs: BackgroundWorkDockInputs) {
            self.sessionKey = inputs.sessionKey
            self.includeDelegated = inputs.includeDelegated
            self.workItemsRevision = inputs.workItemsRevision
            self.sdkTasksRevision = inputs.sdkTasksRevision
            self.personWroteAtMs = inputs.personWroteAtMs
            self.workspaceError = inputs.workspaceError
        }
    }

    public private(set) var snapshot: BackgroundWorkDockSnapshot = .empty
    /// Bumped only when `snapshot` actually changes so unchanged recomputations trigger 0 redraws.
    public private(set) var revision: UInt64 = 0
    public private(set) var expandState = BackgroundDockExpandState(count: 0)

    /// Total number of times `computeSnapshot` ran (exposed for unit tests proving 0 recomputation
    /// on identical inputs or unrelated 1Hz timer ticks).
    @ObservationIgnored public private(set) var computeCount: Int = 0
    @ObservationIgnored private var lastFingerprint: InputFingerprint?
    /// Fingerprint of the snapshot currently applied to `snapshot`; restored to `lastFingerprint`
    /// if a pending off-main pass is cancelled before landing.
    @ObservationIgnored private var appliedFingerprint: InputFingerprint?
    @ObservationIgnored private var stamp: UInt64 = 0
    @ObservationIgnored private var pendingInputs: BackgroundWorkDockInputs?
    @ObservationIgnored private var offMainTask: Task<Void, Never>?
    @ObservationIgnored private let offMainThreshold: Int

    /// `offMainThreshold` sets the minimum combined input size that dispatches off-main via
    /// `OffMainWork.run` on same-session updates (0 = always off-main for same-session updates).
    public init(offMainThreshold: Int = 1) {
        self.offMainThreshold = max(0, offMainThreshold)
    }

    public var isExpanded: Bool {
        expandState.isExpanded(count: snapshot.items.count)
    }

    public func toggleExpanded() {
        expandState.toggle(count: snapshot.items.count)
    }

    /// Cancels any pending off-main recomputation (e.g. when the chat view disappears) and rolls
    /// `lastFingerprint` back to `appliedFingerprint` so reappearing with unchanged inputs recomputes.
    public func cancelPendingWork() {
        offMainTask?.cancel()
        offMainTask = nil
        pendingInputs = nil
        lastFingerprint = appliedFingerprint
    }

    /// Pure off-main-safe computation of dock items and unified summary counts.
    public nonisolated static func computeSnapshot(
        from inputs: BackgroundWorkDockInputs
    ) -> BackgroundWorkDockSnapshot {
        guard !inputs.sessionKey.isEmpty, !inputs.sessionId.isEmpty else {
            return .empty
        }
        let items = UnifiedBackgroundWorkPolicy.selectDockItems(
            workItems: inputs.includeDelegated ? inputs.workItems : [],
            sdkTasks: inputs.sdkTasks,
            sessionId: inputs.sessionId,
            personWroteAtMs: inputs.personWroteAtMs,
            includeDelegated: inputs.includeDelegated
        )
        let summary = UnifiedBackgroundWorkPolicy.summarize(items)
        return BackgroundWorkDockSnapshot(
            sessionKey: inputs.sessionKey,
            items: items,
            summary: summary,
            workspaceError: inputs.workspaceError
        )
    }

    /// Updates the model only if `inputs` changed since the last sync.
    /// First render and session switches apply synchronously; subsequent same-session mutations
    /// coalesce and run off the main actor via `OffMainWork.run`.
    public func sync(inputs: BackgroundWorkDockInputs) {
        let fingerprint = InputFingerprint(from: inputs)
        if fingerprint == lastFingerprint {
            return
        }
        let isSessionSwitchOrFirst = (lastFingerprint == nil) || (lastFingerprint?.sessionKey != inputs.sessionKey)
        lastFingerprint = fingerprint

        let totalInputCount = inputs.workItems.count + inputs.sdkTasks.count
        if isSessionSwitchOrFirst || totalInputCount < offMainThreshold {
            offMainTask?.cancel()
            offMainTask = nil
            pendingInputs = nil
            stamp &+= 1
            let computed = Self.computeSnapshot(from: inputs)
            computeCount += 1
            apply(computed, fingerprint: fingerprint, resetExpand: isSessionSwitchOrFirst)
            return
        }

        pendingInputs = inputs
        guard offMainTask == nil else { return }
        scheduleNextOffMainPass()
    }

    /// Waits for any in-flight off-main update pass to finish (deterministic test helper).
    public func waitUntilIdle() async {
        while let task = offMainTask {
            await task.value
        }
    }

    private func scheduleNextOffMainPass() {
        guard let nextInputs = pendingInputs else { return }
        pendingInputs = nil
        let nextFingerprint = InputFingerprint(from: nextInputs)
        stamp &+= 1
        let capturedStamp = stamp
        let task = Task<Void, Never> { @MainActor [weak self] in
            let computed = await OffMainWork.run(priority: .userInitiated) {
                BackgroundWorkDockModel.computeSnapshot(from: nextInputs)
            }
            guard let self, !Task.isCancelled else { return }
            self.computeCount += 1
            if self.stamp == capturedStamp {
                self.apply(computed, fingerprint: nextFingerprint, resetExpand: false)
            }
            self.offMainTask = nil
            if self.pendingInputs != nil {
                self.scheduleNextOffMainPass()
            }
        }
        offMainTask = task
    }

    private func apply(
        _ next: BackgroundWorkDockSnapshot,
        fingerprint: InputFingerprint,
        resetExpand: Bool
    ) {
        appliedFingerprint = fingerprint
        let changed = (snapshot != next)
        if changed {
            snapshot = next
            revision &+= 1
        }
        if resetExpand {
            expandState = BackgroundDockExpandState(count: next.items.count)
        } else {
            expandState.reconcile(count: next.items.count)
        }
    }
}
