import Foundation
import Observation
import HappyClawCore

/// Account-scoped reactive driver for `HCStopSendGuard`, owned by `AccountSession` so all open
/// windows share one source of truth for per-session 0-frame stopping feedback, 10 s stop-patience
/// liveness recovery (surviving initiating-window close and A → B → A switches), explicit-failure
/// rollback, and 350 ms / 450 ms post-generation touch mistap guards without touching
/// `GlassChatComposer.swift`.
@MainActor
@Observable
public final class HCStopSendGuardController {
    public struct StopRequest: Equatable, Sendable {
        public let token: UInt64
        public let isPatienceRetry: Bool
    }

    private struct SessionEntry {
        var guardState = HCStopSendGuard()
        var lastObservedGenerating = false
        var activeStopToken: UInt64?
        var dispatchGeneration: UInt64 = 0
        var lastTouchedAt: TimeInterval = 0
    }

    private static let maxTrackedSessions = 64
    private static let defaultSessionBucket = "__unkeyed__"

    @ObservationIgnored private var entries: [String: SessionEntry] = [:]
    @ObservationIgnored private var lastActivatedSessionKey: String = HCStopSendGuardController.defaultSessionBucket
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let now: @Sendable () -> TimeInterval
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var nextStopToken: UInt64 = 0

    /// Incremented whenever stop-patience or coyote-guard timers expire or session state updates.
    public private(set) var revision: UInt64 = 0

    public init(
        clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.clock = clock
        self.now = now
    }

    private func normalizedKey(_ sessionKey: String?) -> String {
        guard let sessionKey, !sessionKey.isEmpty else { return Self.defaultSessionBucket }
        return sessionKey
    }

    private func pruneIfNeeded(keeping protectedKey: String) {
        guard entries.count > Self.maxTrackedSessions else { return }
        let sorted = entries
            .filter { $0.key != protectedKey }
            .sorted { $0.value.lastTouchedAt < $1.value.lastTouchedAt }
        let dropCount = max(1, entries.count - Self.maxTrackedSessions)
        for (oldKey, _) in sorted.prefix(dropCount) {
            entries.removeValue(forKey: oldKey)
        }
    }

    /// Synchronizes a session bucket on switch/activation without erasing other sessions' pending
    /// stop deadlines or misinterpreting a stale previous-session flag as generation completion.
    public func activateSession(_ sessionKey: String?, isGenerating: Bool = false) {
        let key = normalizedKey(sessionKey)
        lastActivatedSessionKey = key
        let timestamp = now()
        if var entry = entries[key] {
            entry.lastTouchedAt = timestamp
            if isGenerating {
                entry.lastObservedGenerating = true
            } else {
                entry.lastObservedGenerating = false
                entry.activeStopToken = nil
                entry.guardState.cancelStop()
            }
            entries[key] = entry
        } else if isGenerating {
            var fresh = SessionEntry()
            fresh.lastObservedGenerating = true
            fresh.lastTouchedAt = timestamp
            entries[key] = fresh
            pruneIfNeeded(keeping: key)
        }
        revision &+= 1
        scheduleEarliestExpiry(now: timestamp)
    }

    /// True if either the shared stop guard (within 10 s patience) or the store reports stopping.
    public func effectiveStopping(isGenerating: Bool, storeStopping: Bool, sessionKey: String? = nil) -> Bool {
        _ = revision
        let key = sessionKey.map(normalizedKey) ?? lastActivatedSessionKey
        guard let entry = entries[key] else {
            return storeStopping
        }
        if entry.guardState.isStopping(isGenerating: isGenerating, now: now()) {
            return true
        }
        return storeStopping && entry.guardState.stoppedAt == nil
    }

    /// Records a Stop tap for `sessionKey`. Returns `nil` if not generating or already stopping
    /// within `stopPatience` (10 s); returns a `StopRequest` token (with `isPatienceRetry == true`
    /// when recovering after 10 s patience expiry) so the caller can bypass stale store deduplication
    /// and roll back only this exact request on explicit failure.
    @discardableResult
    public func beginStop(isGenerating: Bool, sessionKey: String? = nil) -> StopRequest? {
        let key = sessionKey.map(normalizedKey) ?? lastActivatedSessionKey
        let timestamp = now()
        var entry = entries[key] ?? SessionEntry()
        let wasExpiredPatience = entry.guardState.stoppedAt != nil
            && !entry.guardState.isStopping(isGenerating: isGenerating, now: timestamp)
        guard entry.guardState.beginStop(isGenerating: isGenerating, now: timestamp) else {
            return nil
        }
        nextStopToken &+= 1
        let token = nextStopToken
        entry.activeStopToken = token
        entry.lastObservedGenerating = isGenerating
        entry.lastTouchedAt = timestamp
        entries[key] = entry
        pruneIfNeeded(keeping: key)
        revision &+= 1
        scheduleEarliestExpiry(now: timestamp)
        return StopRequest(token: token, isPatienceRetry: wasExpiredPatience)
    }

    /// Monotonically advances and returns the dispatch generation for `sessionKey` so late results
    /// from a cancelled/superseded stop request cannot roll back or mutate a newer retry's state.
    public func nextDispatchGeneration(for sessionKey: String) -> UInt64 {
        let key = normalizedKey(sessionKey)
        var entry = entries[key] ?? SessionEntry()
        entry.dispatchGeneration &+= 1
        entry.lastTouchedAt = now()
        entries[key] = entry
        pruneIfNeeded(keeping: key)
        return entry.dispatchGeneration
    }

    public func isCurrentDispatchGeneration(_ generation: UInt64, for sessionKey: String) -> Bool {
        let key = normalizedKey(sessionKey)
        return entries[key]?.dispatchGeneration == generation
    }

    /// Rolls back the local stopping state immediately when the matching stop request explicitly
    /// failed while generation is still active (e.g. network error), without affecting newer retries
    /// or other sessions.
    public func cancelStop(token: UInt64, sessionKey: String? = nil) {
        let key = sessionKey.map(normalizedKey) ?? lastActivatedSessionKey
        guard var entry = entries[key], entry.activeStopToken == token else { return }
        entry.activeStopToken = nil
        entry.guardState.cancelStop()
        let timestamp = now()
        entry.lastTouchedAt = timestamp
        entries[key] = entry
        revision &+= 1
        scheduleEarliestExpiry(now: timestamp)
    }

    /// Tracks real-time `isGenerating` transitions for a specific `sessionKey`.
    public func handleGenerationChanged(isGenerating: Bool, sessionKey: String? = nil) {
        let key = sessionKey.map(normalizedKey) ?? lastActivatedSessionKey
        var entry = entries[key] ?? SessionEntry()
        let wasGenerating = entry.lastObservedGenerating
        guard wasGenerating != isGenerating else { return }
        entry.lastObservedGenerating = isGenerating
        if !isGenerating {
            entry.activeStopToken = nil
        }
        let timestamp = now()
        entry.guardState.generationChanged(wasGenerating: wasGenerating, isGenerating: isGenerating, now: timestamp)
        entry.lastTouchedAt = timestamp
        entries[key] = entry
        pruneIfNeeded(keeping: key)
        revision &+= 1
        scheduleEarliestExpiry(now: timestamp)
    }

    /// Whether a touch/pointer tap on the Send button should be swallowed by the coyote-time guard.
    /// Deliberate hardware keyboard Return / shortcuts bypass this check.
    public func isTouchSendGuarded(isGenerating: Bool, sessionKey: String? = nil) -> Bool {
        _ = revision
        let key = sessionKey.map(normalizedKey) ?? lastActivatedSessionKey
        guard let entry = entries[key] else { return false }
        return entry.guardState.isTapGuarded(isGenerating: isGenerating, now: now())
    }

    /// Clears all per-session guard state and cancels pending timers (account close / reset).
    public func reset() {
        timerTask?.cancel()
        timerTask = nil
        entries.removeAll()
        lastActivatedSessionKey = Self.defaultSessionBucket
        revision &+= 1
    }

    private func scheduleEarliestExpiry(now timestamp: TimeInterval) {
        timerTask?.cancel()
        timerTask = nil
        var soonest: TimeInterval?
        for entry in entries.values {
            let candidate: TimeInterval? = entry.lastObservedGenerating
                ? entry.guardState.remainingStopPatience(isGenerating: true, now: timestamp)
                : entry.guardState.remainingGuard(isGenerating: false, now: timestamp)
            if let candidate, candidate > 0 {
                soonest = soonest.map { min($0, candidate) } ?? candidate
            }
        }
        guard let delay = soonest else { return }
        let clock = clock
        timerTask = Task { @MainActor [weak self] in
            do {
                try await clock.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.timerTask = nil
            self.revision &+= 1
            self.scheduleEarliestExpiry(now: self.now())
        }
    }
}
