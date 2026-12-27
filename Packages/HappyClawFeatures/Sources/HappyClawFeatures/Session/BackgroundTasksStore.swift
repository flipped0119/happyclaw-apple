import Foundation
import Observation
import HappyClawCore
import HappyClawKit

/// Per-session observable container for SDK background tasks so a `background_tasks_updated`
/// event on session B never triggers observation invalidations or redraws in session A.
@MainActor
@Observable
public final class SessionBackgroundTasksCell {
    public static let maxTrackedSubagents = 32

    public let sessionKey: String
    public private(set) var tasks: [SessionBackgroundTask] = []
    /// Monotonically incremented only when `tasks` actually changes, letting derived models skip
    /// redundant work on duplicate snapshots.
    public private(set) var revision: UInt64 = 0

    public private(set) var liveSubagentStates: [String: HCLiveSubagentTaskState] = [:]
    public private(set) var subagentStreamRevision: UInt64 = 0
    @ObservationIgnored private var liveSubagentMutationRev: [String: UInt64] = [:]

    public init(sessionKey: String) {
        self.sessionKey = sessionKey
    }

    public func liveSubagentState(for taskId: String) -> HCLiveSubagentTaskState? {
        liveSubagentStates[taskId]
    }

    public func applySubagentStreamEvent(_ payload: StreamEventPayload, nowMs: Int64) {
        let parent = payload.parentToolUseId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let notified = payload.taskId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id = payload.eventType == "task_notification" && !notified.isEmpty ? notified : parent
        guard !id.isEmpty else { return }
        let task = tasks.first { $0.id == id }
        // Nested events can precede the first task snapshot. Never retain shell notifications.
        guard task?.isSubagentTask != false else { return }
        if task == nil, payload.eventType == "task_notification",
           payload.taskResult?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            return
        }
        var state = liveSubagentStates[id] ?? HCLiveSubagentTaskState(taskId: id)
        let previous = state
        state.apply(payload, nowMs: nowMs)
        if task?.status.isRunning == false { state.clearActiveTools() }
        guard state != previous else { return }
        liveSubagentStates[id] = state
        subagentStreamRevision &+= 1
        liveSubagentMutationRev[id] = subagentStreamRevision
        evictProvisionalSubagentsIfNeeded()
    }

    private func evictProvisionalSubagentsIfNeeded() {
        let excess = liveSubagentStates.count - Self.maxTrackedSubagents
        guard excess > 0 else { return }
        let known = Set(tasks.map(\.id))
        let candidates = liveSubagentStates.filter { !known.contains($0.key) }.sorted {
            ($0.value.updatedAtMs, $0.key) < ($1.value.updatedAtMs, $1.key)
        }
        for (id, _) in candidates.prefix(excess) {
            liveSubagentStates.removeValue(forKey: id)
            liveSubagentMutationRev.removeValue(forKey: id)
        }
    }

    public func reconcileEndedSubagents(
        with tasks: [SessionBackgroundTask],
        preserveStreamsMutatedAfter startedStreamRev: UInt64? = nil
    ) {
        guard !liveSubagentStates.isEmpty else { return }
        var retained: [String: HCLiveSubagentTaskState] = [:]
        // A REST snapshot can predate the first event for a task that it omits.
        if let startedStreamRev {
            for (id, revision) in liveSubagentMutationRev where revision > startedStreamRev {
                retained[id] = liveSubagentStates[id]
            }
        }
        for task in tasks where task.isSubagentTask {
            guard var state = liveSubagentStates[task.id] else { continue }
            if !task.status.isRunning { state.clearActiveTools() }
            retained[task.id] = state
        }
        guard retained != liveSubagentStates else { return }
        for (id, state) in retained where liveSubagentStates[id] != state {
            liveSubagentMutationRev[id] = subagentStreamRevision &+ 1
        }
        liveSubagentStates = retained
        liveSubagentMutationRev = liveSubagentMutationRev.filter { retained[$0.key] != nil }
        subagentStreamRevision &+= 1
    }

    @discardableResult
    func replace(_ next: [SessionBackgroundTask], preserveStreamsMutatedAfter startedStreamRev: UInt64? = nil) -> Bool {
        reconcileEndedSubagents(with: next, preserveStreamsMutatedAfter: startedStreamRev)
        guard tasks != next else { return false }
        tasks = next
        revision &+= 1
        return true
    }

    @discardableResult
    func clear() -> Bool {
        let hadStreams = !liveSubagentStates.isEmpty
        if hadStreams {
            liveSubagentStates.removeAll()
            liveSubagentMutationRev.removeAll()
            subagentStreamRevision &+= 1
        }
        guard !tasks.isEmpty else { return hadStreams }
        tasks = []
        revision &+= 1
        return true
    }
}

/// Result of fetching a single SDK background task's bounded output tail.
public enum BackgroundTaskOutputFetchResult: Sendable, Equatable {
    case available(BackgroundTaskOutputTail)
    /// Output is unavailable in the current environment (404 / 403 / older server / container mode / non-admin).
    case unavailableInEnvironment
    /// Request was cancelled (e.g. view disappeared or superseded); callers should leave UI unchanged.
    case cancelled
    /// Transient network or 5xx error.
    case failed(String)
}

/// Account-scoped store owning live & recent SDK background tasks per session (`AccountSession`).
///
/// Key performance and correctness invariants:
/// - **Per-session observation isolation**: each `sessionKey` owns an independent
///   `SessionBackgroundTasksCell` held in an `@ObservationIgnored` map so updates to session B
///   never invalidate session A's chat or dock views.
/// - **Staleness-gated REST loading (persona #41274 / 69cb1063e5)**: opening a session skips
///   REST when the socket is connected, a REST/WS snapshot already landed on the current
///   `(connectionEpoch, foregroundEpoch)` within `freshTTL`, and the last read did not fail.
/// - **In-flight deduplication & WS-newer race protection**: concurrent opens for the same
///   session coalesce into one request, and a late HTTP response never overwrites a fresher
///   WebSocket update that arrived while the GET was in flight.
/// - **Silent 404 downgrade**: when an older server returns a missing-route 404/405/501, the store
///   records `isEndpointUnsupported = true` and suppresses repeat probes until reset or a live WS
///   `background_tasks_updated` frame arrives.
@MainActor
@Observable
public final class BackgroundTasksStore {
    public struct FreshnessScope: Equatable, Sendable {
        public let connectionEpoch: UInt64
        public let foregroundEpoch: UInt64

        public init(connectionEpoch: UInt64, foregroundEpoch: UInt64) {
            self.connectionEpoch = connectionEpoch
            self.foregroundEpoch = foregroundEpoch
        }
    }

    private struct SessionFreshness {
        var lastLoadedAt: Date?
        var scope: FreshnessScope?
        var lastReadFailed: Bool = false
        var forcedStale: Bool = false
        /// Incremented whenever `markAllStale()` invalidates cached state so an in-flight GET
        /// started before the invalidation cannot clear `forcedStale`.
        var staleGeneration: UInt64 = 0
        /// Incremented on every authoritative write (WS update, clear, applied HTTP snapshot)
        /// so stale in-flight HTTP responses cannot clobber newer WS pushes.
        var writeVersion: UInt64 = 0
    }

    @MainActor
    private final class InFlightRead {
        let token: UUID
        let sessionKey: String
        let seq: UInt64
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var isFinished = false
        var wasEvicted = false

        init(token: UUID, sessionKey: String, seq: UInt64) {
            self.token = token
            self.sessionKey = sessionKey
            self.seq = seq
        }

        func finish() {
            guard !isFinished else { return }
            isFinished = true
            let pending = waiters
            waiters.removeAll()
            for continuation in pending.values {
                continuation.resume()
            }
        }
    }

    public typealias TasksFetcher = @Sendable (String, String) async throws -> BackgroundTasksListOutcome

    @ObservationIgnored private var cells: [String: SessionBackgroundTasksCell] = [:]
    @ObservationIgnored private var freshnessBySession: [String: SessionFreshness] = [:]
    @ObservationIgnored private var inFlightBySession: [String: InFlightRead] = [:]
    @ObservationIgnored private var fetchSequenceBySession: [String: UInt64] = [:]
    @ObservationIgnored private var completedFetchSeqBySession: [String: UInt64] = [:]
    @ObservationIgnored private var connectionEpoch: UInt64 = 0
    @ObservationIgnored private var foregroundEpoch: UInt64 = 0
    @ObservationIgnored private var isSocketConnected: Bool = false
    @ObservationIgnored private(set) var isEndpointUnsupported: Bool = false
    @ObservationIgnored private var resetGeneration: UInt64 = 0
    @ObservationIgnored public var freshTTL: TimeInterval
    @ObservationIgnored public var now: @Sendable () -> Date

    public init(
        freshTTL: TimeInterval = 30,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.freshTTL = freshTTL
        self.now = now
    }

    /// Returns the isolated observable cell for `sessionKey` without establishing any
    /// cross-session observation dependency on the store itself.
    public func cell(for sessionKey: String) -> SessionBackgroundTasksCell {
        if let existing = cells[sessionKey] {
            return existing
        }
        let created = SessionBackgroundTasksCell(sessionKey: sessionKey)
        cells[sessionKey] = created
        return created
    }

    public func tasks(for sessionKey: String) -> [SessionBackgroundTask] {
        cell(for: sessionKey).tasks
    }

    public var currentScope: FreshnessScope {
        FreshnessScope(connectionEpoch: connectionEpoch, foregroundEpoch: foregroundEpoch)
    }

    // MARK: - Socket & Lifecycle Freshness Transitions

    public func markSocketConnected(resuming: Bool) {
        isSocketConnected = true
        if !resuming {
            connectionEpoch &+= 1
        }
    }

    public func markSocketDisconnected() {
        isSocketConnected = false
    }

    public func markForegroundReturn() {
        foregroundEpoch &+= 1
    }

    /// Marks every cached session stale (e.g. after a WebSocket sequence gap).
    public func markAllStale() {
        let allKeys = Set(freshnessBySession.keys).union(inFlightBySession.keys)
        for key in allKeys {
            var entry = freshnessBySession[key] ?? SessionFreshness()
            entry.forcedStale = true
            entry.staleGeneration &+= 1
            freshnessBySession[key] = entry
        }
    }

    // MARK: - WebSocket Updates

    public func applySubagentStreamEvent(sessionKey: String, payload: StreamEventPayload) {
        guard !sessionKey.isEmpty else { return }
        cell(for: sessionKey).applySubagentStreamEvent(payload, nowMs: Int64(now().timeIntervalSince1970 * 1_000))
    }

    /// Applies an authoritative `background_tasks_updated` WebSocket frame for a session.
    /// Mutates ONLY that session's isolated `SessionBackgroundTasksCell`.
    public func applySocketUpdate(
        workspaceJid: String,
        sessionId: String,
        tasks: [SessionBackgroundTask]
    ) {
        let resolvedWs = SessionAddress.split(workspaceJid).workspaceJid
        guard !resolvedWs.isEmpty, !sessionId.isEmpty else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: resolvedWs, sessionId: sessionId)
        isEndpointUnsupported = false
        let targetCell = cell(for: key)
        _ = targetCell.replace(tasks, preserveStreamsMutatedAfter: nil)
        var entry = freshnessBySession[key] ?? SessionFreshness()
        entry.writeVersion &+= 1
        entry.lastLoadedAt = now()
        entry.scope = currentScope
        entry.lastReadFailed = false
        entry.forcedStale = false
        freshnessBySession[key] = entry
    }

    public func clearSession(sessionKey: String) {
        if let existing = cells[sessionKey] {
            _ = existing.clear()
        }
        var entry = freshnessBySession[sessionKey] ?? SessionFreshness()
        entry.writeVersion &+= 1
        entry.lastLoadedAt = nil
        entry.scope = nil
        entry.forcedStale = false
        freshnessBySession[sessionKey] = entry
    }

    /// Evicts a deleted session's cached tasks, freshness metadata, and any in-flight request.
    public func removeSession(sessionKey: String) {
        if let read = inFlightBySession.removeValue(forKey: sessionKey) {
            read.wasEvicted = true
            read.task?.cancel()
            read.finish()
        }
        if let existing = cells.removeValue(forKey: sessionKey) {
            _ = existing.clear()
        }
        freshnessBySession.removeValue(forKey: sessionKey)
        fetchSequenceBySession.removeValue(forKey: sessionKey)
        completedFetchSeqBySession.removeValue(forKey: sessionKey)
    }

    /// Evicts all sessions belonging to a deleted workspace.
    public func removeWorkspace(workspaceJid: String) {
        guard !workspaceJid.isEmpty else { return }
        let allKeys = Set(cells.keys)
            .union(inFlightBySession.keys)
            .union(freshnessBySession.keys)
            .union(fetchSequenceBySession.keys)
            .union(completedFetchSeqBySession.keys)
        for key in allKeys where SessionAddress.split(key).workspaceJid == workspaceJid {
            removeSession(sessionKey: key)
        }
    }

    // MARK: - Staleness-Gated Loading

    /// Returns `true` when opening or inspecting `sessionKey` should issue a REST fetch.
    public func shouldFetchOnOpen(sessionKey: String, force: Bool = false) -> Bool {
        guard !sessionKey.isEmpty else { return false }
        if isEndpointUnsupported && !force {
            return false
        }
        if force {
            return true
        }
        guard let entry = freshnessBySession[sessionKey],
              let loadedAt = entry.lastLoadedAt else {
            return true
        }
        if entry.forcedStale || entry.lastReadFailed {
            return true
        }
        guard isSocketConnected else {
            return true
        }
        guard entry.scope == currentScope else {
            return true
        }
        let age = now().timeIntervalSince(loadedAt)
        return age >= freshTTL || age < 0
    }

    /// Loads SDK background tasks for `(workspaceJid, sessionId)` only when stale (or `force == true`),
    /// coalescing concurrent in-flight requests per `sessionKey`.
    ///
    /// A `force: true` caller is guaranteed not to return until a fetch started after it arrived has
    /// completed (unless cancelled or `reset()` is called), regardless of Swift Task waiter wakeup order.
    public func loadIfStale(
        workspaceJid: String,
        sessionId: String,
        force: Bool = false,
        fetcher: @escaping TasksFetcher
    ) async {
        let resolvedWs = SessionAddress.split(workspaceJid).workspaceJid
        guard !resolvedWs.isEmpty, !sessionId.isEmpty else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: resolvedWs, sessionId: sessionId)
        let startGeneration = resetGeneration
        let requiredForceSeq: UInt64? = force ? (fetchSequenceBySession[key] ?? 0) &+ 1 : nil

        while !Task.isCancelled, resetGeneration == startGeneration {
            if let existing = inFlightBySession[key], !existing.isFinished {
                await awaitRead(existing)
                guard !Task.isCancelled, resetGeneration == startGeneration, !existing.wasEvicted else { return }
                if let required = requiredForceSeq, (completedFetchSeqBySession[key] ?? 0) < required {
                    // Either another forced caller already launched a fetch with `seq >= required`,
                    // or no one has launched it yet: loop to await or start it cleanly.
                    continue
                }
                return
            }

            let needsForcedRun: Bool
            if let required = requiredForceSeq {
                if (completedFetchSeqBySession[key] ?? 0) >= required {
                    return
                }
                needsForcedRun = true
            } else {
                needsForcedRun = false
            }

            if !needsForcedRun {
                guard shouldFetchOnOpen(sessionKey: key, force: false) else {
                    return
                }
            }

            let token = UUID()
            let nextSeq = (fetchSequenceBySession[key] ?? 0) &+ 1
            fetchSequenceBySession[key] = nextSeq
            let startVersion = freshnessBySession[key]?.writeVersion ?? 0
            let startedStreamRev = cell(for: key).subagentStreamRevision
            let startStaleGeneration = freshnessBySession[key]?.staleGeneration ?? 0
            let requestScope = currentScope
            let read = InFlightRead(token: token, sessionKey: key, seq: nextSeq)

            let task = Task<Void, Never> { @MainActor [weak self] in
                guard let self else {
                    read.finish()
                    return
                }
                var didComplete = false
                defer {
                    let stillActive = self.resetGeneration == startGeneration
                        && !read.wasEvicted
                        && self.inFlightBySession[key]?.token == token
                    if didComplete && stillActive {
                        self.completedFetchSeqBySession[key] = max(self.completedFetchSeqBySession[key] ?? 0, nextSeq)
                    }
                    if self.inFlightBySession[key]?.token == token {
                        self.inFlightBySession.removeValue(forKey: key)
                    }
                    read.finish()
                }
                do {
                    let outcome = try await fetcher(resolvedWs, sessionId)
                    guard !Task.isCancelled, self.resetGeneration == startGeneration, !read.wasEvicted else { return }
                    didComplete = true
                    var entry = self.freshnessBySession[key] ?? SessionFreshness()
                    // Do not overwrite if a fresher WS update arrived while this GET was in flight.
                    guard entry.writeVersion == startVersion else { return }
                    if outcome.endpointUnsupported {
                        self.isEndpointUnsupported = true
                        entry.lastLoadedAt = self.now()
                        entry.scope = requestScope
                        entry.lastReadFailed = false
                        if entry.staleGeneration == startStaleGeneration {
                            entry.forcedStale = false
                        }
                        self.freshnessBySession[key] = entry
                        return
                    }
                    self.isEndpointUnsupported = false
                    _ = self.cell(for: key).replace(outcome.tasks, preserveStreamsMutatedAfter: startedStreamRev)
                    entry.writeVersion &+= 1
                    entry.lastLoadedAt = self.now()
                    entry.scope = requestScope
                    entry.lastReadFailed = false
                    if entry.staleGeneration == startStaleGeneration {
                        entry.forcedStale = false
                    }
                    self.freshnessBySession[key] = entry
                } catch is CancellationError {
                    return
                } catch let error as URLError where error.code == .cancelled {
                    return
                } catch {
                    guard self.resetGeneration == startGeneration, !read.wasEvicted else { return }
                    didComplete = true
                    var entry = self.freshnessBySession[key] ?? SessionFreshness()
                    // Do not taint a fresher WS snapshot that landed while this HTTP call failed.
                    guard entry.writeVersion == startVersion else { return }
                    if let apiError = error as? HappyClawAPIError, apiError.statusCode == 403 {
                        // Non-owner / guest forbidden: stay quiet and mark loaded for this scope so
                        // switching sessions does not spam 403s.
                        entry.lastLoadedAt = self.now()
                        entry.scope = requestScope
                        entry.lastReadFailed = false
                        if entry.staleGeneration == startStaleGeneration {
                            entry.forcedStale = false
                        }
                        self.freshnessBySession[key] = entry
                        return
                    }
                    entry.lastReadFailed = true
                    self.freshnessBySession[key] = entry
                }
            }
            read.task = task
            inFlightBySession[key] = read
            await awaitRead(read)
            return
        }
    }

    /// Awaits `read` while allowing each caller to return immediately on cancellation without
    /// aborting a shared fetch that still has other active waiters. Once the last waiter leaves,
    /// the read is evicted immediately and its underlying HTTP task is cancelled.
    private func awaitRead(_ read: InFlightRead) async {
        guard !read.isFinished else { return }
        if Task.isCancelled {
            cancelReadIfOrphaned(read)
            return
        }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if read.isFinished || Task.isCancelled {
                    continuation.resume()
                    cancelReadIfOrphaned(read)
                    return
                }
                read.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let continuation = read.waiters.removeValue(forKey: waiterID) else { return }
                continuation.resume()
                self?.cancelReadIfOrphaned(read)
            }
        }
    }

    private func cancelReadIfOrphaned(_ read: InFlightRead) {
        guard !read.isFinished, read.waiters.isEmpty else { return }
        if inFlightBySession[read.sessionKey]?.token == read.token {
            inFlightBySession.removeValue(forKey: read.sessionKey)
        }
        read.task?.cancel()
        read.finish()
    }

    /// Cancels all in-flight fetches and resets cached state (called on `AccountSession.close`).
    public func reset() {
        resetGeneration &+= 1
        let activeReads = Array(inFlightBySession.values)
        inFlightBySession.removeAll()
        for read in activeReads {
            read.wasEvicted = true
            read.task?.cancel()
            read.finish()
        }
        fetchSequenceBySession.removeAll()
        completedFetchSeqBySession.removeAll()
        for cell in cells.values {
            _ = cell.clear()
        }
        cells.removeAll()
        freshnessBySession.removeAll()
        connectionEpoch = 0
        foregroundEpoch = 0
        isSocketConnected = false
        isEndpointUnsupported = false
    }
}
