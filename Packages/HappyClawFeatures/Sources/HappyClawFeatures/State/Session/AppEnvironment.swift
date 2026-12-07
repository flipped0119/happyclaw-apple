import Foundation
import Observation
import HappyClawCore

/// Process-wide state. Holds only account-independent preferences and the current `AccountSession`;
/// anything tied to a signed-in identity (connection, workspaces, messages, caches, tasks) lives in
/// `AccountSession` / `HCAccountData`, so that switching accounts can replace the session wholesale.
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

    public init() {
        currentSession = AccountSession()
    }
}
