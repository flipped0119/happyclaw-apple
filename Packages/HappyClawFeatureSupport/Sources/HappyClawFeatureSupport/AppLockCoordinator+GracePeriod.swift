import Foundation

extension AppLockCoordinator {
    public typealias GraceWait = @MainActor @Sendable (Duration) async throws -> Void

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
            if remaining > .zero {
                do { try await graceWait(remaining) }
                catch {
                    guard !Task.isCancelled, let self, self.graceGeneration == generation else { return }
                    self.lockIfEnabled()
                    return
                }
            }
            guard !Task.isCancelled, let self, self.graceGeneration == generation else { return }
            self.graceTask = nil
            self.graceGeneration = nil
            // Recompute against the live delay, including after early wakes.
            self.scheduleGraceExpiration()
        }
        return false
    }
}
