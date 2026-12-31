import Foundation
import Observation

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
            // while hidden (even before its queued `onChange` MainActor task ran) is never dropped.
            // When nothing changed, `sync` returns immediately via Fast Path 1.
            isDirty = false
            sync(now: now, calendar: calendar)
            if isObserving {
                observationPassGeneration &+= 1
                scheduleObservationPass(generation: observationPassGeneration)
            }
        }
    }

    public func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
        observationPassGeneration &+= 1
        dayChangeTask?.cancel()
        dayChangeTask = nil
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
                let ns = self.store.sharedData.identityNamespace
                if ns != self.cachedIdentityNamespace {
                    self.cachedIdentityNamespace = ns
                    self.didRestoreSavedScope = false
                    self.restoreSavedScopeIfNeeded()
                    self.restart()
                }
                if !self.isSidebarVisible {
                    // Defer layout/projection while the sidebar drawer/column is closed;
                    // `setSidebarVisible(true)` flushes synchronously on reveal.
                    self.isDirty = true
                    return
                }
                self.sync()
                self.scheduleObservationPass(generation: generation)
            }
        }
    }
}
