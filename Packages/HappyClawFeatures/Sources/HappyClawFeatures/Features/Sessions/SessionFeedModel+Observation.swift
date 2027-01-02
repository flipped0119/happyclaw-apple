import Foundation
import Observation
import HappyClawKit

/// Pure coalescing-throttle policy preventing concurrent background-task bursts from flooding
/// the main thread with repeated full sidebar rebuilds (FLP-498).
enum SidebarObservationThrottlePolicy {
    static let defaultIntervalSeconds: TimeInterval = 0.25

    /// Returns the remaining delay (in seconds) before flushing an observation-driven sync,
    /// or `0` when the update should flush immediately (first update after idle, selection change,
    /// or account identity change).
    static func flushDelay(
        elapsedSinceLastSync: TimeInterval?,
        selectionOrIdentityChanged: Bool,
        interval: TimeInterval = defaultIntervalSeconds
    ) -> TimeInterval {
        guard !selectionOrIdentityChanged, interval > 0 else { return 0 }
        guard let elapsed = elapsedSinceLastSync, elapsed >= 0 else { return 0 }
        let remaining = interval - elapsed
        return remaining > 0.005 ? remaining : 0
    }
}

extension SessionFeedModel {
    /// Begins coarse-grained observation of `AppStore` properties relevant to the session list,
    /// isolating the view tree from per-delta stream flushes and message buffer edits.
    /// Each start/stop bumps `observationGeneration` so any previously suspended
    /// `withObservationTracking` closure becomes a no-op and never accumulates duplicate chains.
    public func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        observationPassGeneration &+= 1
        let lifecycleGeneration = observationGeneration
        let passGeneration = observationPassGeneration
        cachedIdentityNamespace = store.sharedData.identityNamespace
        lastObservedSelectionKey = currentObservedSelectionKey()
        // Leave `lastObservationSyncUptime` nil so the first real store mutation after startup
        // flushes immediately; only rapid follow-up bursts within the throttle window coalesce.
        lastObservationSyncUptime = nil
        restoreSavedScopeIfNeeded()
        sync()
        scheduleObservationPass(generation: passGeneration)
        dayChangeTask?.cancel()
        dayChangeTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .NSCalendarDayChanged) {
                guard let self, self.isObserving, lifecycleGeneration == self.observationGeneration else { break }
                self.cachedMinuteBucket = -1
                if !self.isSidebarVisible {
                    self.isDirty = true
                } else {
                    self.sync()
                }
            }
        }
    }

    func beginObserving(_ token: UUID) {
        observers.insert(token)
        startObserving()
    }

    /// The window drops this model (account rebind): no view will end its claim.
    func invalidate() {
        observers.removeAll()
        stopObserving()
    }

    func endObserving(_ token: UUID) {
        observers.remove(token)
        if observers.isEmpty { stopObserving() }
    }

    /// Updates sidebar visibility; closed/collapsed sidebars defer upstream redraws into `isDirty`
    /// and flush synchronously the instant the sidebar reveals.
    public func setSidebarVisible(
        _ visible: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        guard isSidebarVisible != visible else { return }
        isSidebarVisible = visible
        if visible {
            // Sync unconditionally before replacing the observation pass so any mutation that landed
            // while hidden (including account switches) is never dropped.
            observationThrottleTask?.cancel()
            observationThrottleTask = nil
            isDirty = false
            let ns = store.sharedData.identityNamespace
            if ns != cachedIdentityNamespace {
                cachedIdentityNamespace = ns
                didRestoreSavedScope = false
                restoreSavedScopeIfNeeded()
                restart()
            }
            lastObservationSyncUptime = nil
            lastObservedSelectionKey = currentObservedSelectionKey()
            sync(now: now, calendar: calendar)
            if isObserving {
                observationPassGeneration &+= 1
                scheduleObservationPass(generation: observationPassGeneration)
            }
        } else {
            observationThrottleTask?.cancel()
            observationThrottleTask = nil
        }
    }

    public func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
        observationPassGeneration &+= 1
        observationThrottleTask?.cancel()
        observationThrottleTask = nil
        lastObservationSyncUptime = nil
        dayChangeTask?.cancel()
        dayChangeTask = nil
    }

    private func currentObservedSelectionKey() -> String? {
        let ws = sceneSession?.selectedWorkspaceJid ?? store.selectedWorkspaceJid
        let sid = sceneSession?.selectedSessionId ?? store.selectedSessionId
        guard let ws, let sid else { return nil }
        return SessionAddress.runtimeJid(workspaceJid: ws, sessionId: sid)
    }

    private func flushObservationSync(generation: UInt64) {
        guard isObserving, generation == observationPassGeneration else { return }
        observationThrottleTask?.cancel()
        observationThrottleTask = nil
        let ns = store.sharedData.identityNamespace
        if ns != cachedIdentityNamespace {
            cachedIdentityNamespace = ns
            didRestoreSavedScope = false
            restoreSavedScopeIfNeeded()
            restart()
        }
        lastObservedSelectionKey = currentObservedSelectionKey()
        lastObservationSyncUptime = ProcessInfo.processInfo.systemUptime
        if !isSidebarVisible {
            isDirty = true
            return
        }
        sync()
        scheduleObservationPass(generation: generation)
    }

    private func scheduleObservationPass(generation: UInt64) {
        guard isObserving, generation == observationPassGeneration else { return }
        withObservationTracking {
            _ = store.workspaces
            _ = store.sessionsByWorkspace
            _ = store.sessionPageStateByWorkspace
            if let sceneSession {
                _ = sceneSession.selectedWorkspaceJid
                _ = sceneSession.selectedSessionId
            } else {
                _ = store.selectedWorkspaceJid
                _ = store.selectedSessionId
            }
            if let prefs = activeCustomGroupPrefs {
                _ = prefs.groupsRevision
            }
            _ = HCSessionSwitchHistoryStore.shared.humanInteractionRevision(
                for: store,
                account: sceneSession?.accountSession
            )
            let shared = store.sharedData
            _ = shared.streamingSessionKeys
            _ = shared.waitingQuestionSessionKeys
            _ = shared.workItemsStore.waitingAnswerKeys
            _ = shared.workItemsStore.allItems
            _ = shared.workItemsStore.busyItemIDs
            _ = shared.runnerStates
            _ = shared.hasSyncedActiveRunSnapshot
            _ = shared.stoppingSessionKeys
            _ = shared.usageLimitWaits
            _ = shared.systemUnreadCompletedAt
            _ = shared.systemRunFailures
            _ = shared.identityNamespace
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, generation == self.observationPassGeneration else { return }
                if !self.isSidebarVisible {
                    // Defer layout/projection while the sidebar drawer/column is closed;
                    // `setSidebarVisible(true)` flushes synchronously on reveal.
                    self.isDirty = true
                    return
                }
                let identityChanged = self.store.sharedData.identityNamespace != self.cachedIdentityNamespace
                let selectionChanged = self.currentObservedSelectionKey() != self.lastObservedSelectionKey
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = self.lastObservationSyncUptime.map { now - $0 }
                let delay = SidebarObservationThrottlePolicy.flushDelay(
                    elapsedSinceLastSync: elapsed,
                    selectionOrIdentityChanged: identityChanged || selectionChanged,
                    interval: self.observationThrottleInterval
                )
                if delay <= 0 {
                    self.flushObservationSync(generation: generation)
                } else if self.observationThrottleTask == nil {
                    self.observationThrottleTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(Int((delay * 1000).rounded())))
                        guard let self, !Task.isCancelled else { return }
                        self.flushObservationSync(generation: generation)
                    }
                }
            }
        }
    }
}
