import Foundation
import Observation
import HappyClawCore

/// Process-wide state. Holds only account-independent preferences and the current `AccountSession`;
/// anything tied to a signed-in identity (connection, workspaces, messages, caches, tasks) lives in
/// `AccountSession` / `HCAccountData`, so that switching accounts replaces the session wholesale.
///
/// The stored-property set is pinned by `AccountStateIsolationTests`: adding process-wide state here
/// must be a deliberate decision.
@MainActor @Observable
public final class AppEnvironment {
    var appearance = AppearancePreferences()
    var hapticsEnabled = true
    var voicePreferences = HCVoicePreferences()
    var liveActivitiesEnabled = true
    public private(set) var currentSession: AccountSession
    /// Builds the owner store of a replacement session with the first owner's dependencies
    /// (keychain, defaults, cache directories, clock). Registered by the first owner store.
    @ObservationIgnored var makeOwner: (@MainActor (AppEnvironment) -> AppStore)?

    public init() {
        currentSession = AccountSession()
    }

    /// Ends `session` and installs a fresh session with a fresh owner store, synchronously. The old
    /// session's background cleanup (socket, APNs unregister, logout) keeps running with the old
    /// client; the new session waits for it before registering APNs. Returns nil when `session` is
    /// no longer current (a late caller from an ended session), so it cannot replace a newer one.
    @discardableResult
    func replaceSession(ending session: AccountSession, reason: AccountSession.EndReason) -> AppStore? {
        guard session === currentSession, let makeOwner else { return nil }
        // A route parked while signed out waits for the next sign-in; one parked under an identity
        // never crosses into another.
        let carriedRoute = session.data.identityNamespace == "signed-out" ? session.data.pendingSystemRoute : nil
        let cleanup = session.end(reason: reason)
        let next = AccountSession()
        next.data.identityCleanupTask = cleanup
        next.data.pendingSystemRoute = carriedRoute
        currentSession = next
        return makeOwner(self)
    }
}
