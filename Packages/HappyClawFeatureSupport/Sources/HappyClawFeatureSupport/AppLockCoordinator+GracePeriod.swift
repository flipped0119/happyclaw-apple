import Foundation

extension AppLockCoordinator {
    public typealias GraceWait = @MainActor @Sendable (Duration) async throws -> Void

    /// Only a departure during this authentication constrains its result.
    /// Keep both the monotonic and extension deadlines anchored to that departure.
    func prepareGraceForUnlock(hasActiveScene: Bool) -> Bool {
        reconcilePersistedState()
        guard isEnabled, !hasActiveScene, let departure = unlockDeparture else {
            unlockDeparture = nil
            return true
        }
        guard lockDelay != .immediate, now() - departure.instant < .seconds(lockDelay.rawValue) else {
            lockIfEnabled()
            return false
        }
        backgroundedAt = departure.instant
        return true
    }

    func finishReconcile(wasLocked: Bool, previousDelay: LockDelay) {
        if isLocked {
            endGracePeriod()
            if !wasLocked { publishLockTransition() }
        } else if previousDelay != lockDelay {
            scheduleGraceExpiration()
        }
    }

    func endGracePeriod() {
        cancelGraceTimer()
        backgroundedAt = nil
    }

    private func cancelGraceTimer() {
        graceGeneration = nil
        graceTask?.cancel()
        graceTask = nil
    }

    /// Keep the original departure time across policy changes. Returns true when
    /// locking synchronously already notified state observers.
    @discardableResult
    func scheduleGraceExpiration() -> Bool {
        guard isEnabled, !isLocked, let since = backgroundedAt else { return false }
        cancelGraceTimer()
        let deadline = since.advanced(by: .seconds(lockDelay.rawValue))
        guard now() < deadline else {
            lockIfEnabled()
            return true
        }

        let generation = UUID()
        graceGeneration = generation
        // Account for a busy main actor or system suspension before the task starts.
        // Never retain the coordinator while waiting.
        graceTask = Task { [weak self, now, graceWait] in
            guard !Task.isCancelled else { return }
            let remaining = deadline - now()
            var waitFailed = false
            if remaining > .zero {
                do { try await graceWait(remaining) }
                catch { waitFailed = true }
            }
            guard !Task.isCancelled, let self, self.graceGeneration == generation else { return }
            self.graceTask = nil
            self.graceGeneration = nil
            // A stricter persisted policy may itself lock or install a replacement timer.
            self.reconcilePersistedState()
            guard !self.isLocked, self.isEnabled, self.backgroundedAt != nil, self.graceTask == nil else { return }
            if waitFailed { self.lockIfEnabled() }
            else { self.scheduleGraceExpiration() }
        }
        return false
    }
}
