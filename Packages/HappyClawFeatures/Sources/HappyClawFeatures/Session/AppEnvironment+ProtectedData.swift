import Foundation

/// Deferred cold-start restore while the Keychain is unreadable (RFC-0001 R0-6.5, #98).
extension AppEnvironment {
    /// Retries a restore that found the Keychain unreadable. Wired to
    /// `protectedDataDidBecomeAvailableNotification`; a no-op otherwise.
    @discardableResult
    public func protectedDataDidBecomeAvailable() -> Task<Void, Never>? {
        guard awaitingProtectedData, currentSession == nil else { return nil }
        let task = restoreSavedAccountSession()
        if awaitingProtectedData {
            protectedDataRetries += 1
            if protectedDataRetries >= Self.maxProtectedDataRetries {
                awaitingProtectedData = false
            }
        } else {
            protectedDataRetries = 0
        }
        if !awaitingProtectedData, currentSession == nil, case .authenticating = signedOutStore.connectionState {
            signedOutStore.connectionState = .signedOut
        }
        return task
    }

    func installProtectedDataObserver() {
        // `UIApplication.protectedDataDidBecomeAvailableNotification` by raw name, so this stays
        // platform-neutral; macOS never posts it and has no before-first-unlock state.
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("UIApplicationProtectedDataDidBecomeAvailable"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.protectedDataDidBecomeAvailable() }
        }
    }
}
