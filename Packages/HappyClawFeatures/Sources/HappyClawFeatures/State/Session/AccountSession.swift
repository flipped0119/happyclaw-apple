import Foundation
import Observation

/// Everything that belongs to one signed-in account identity: the account-scoped data shared by all
/// scene stores, the tasks working on that data, and the headless owner store.
///
/// A session lives for exactly one identity. Signing in, signing out, an expired token or entering
/// demo mode ends the current session (`end(reason:)`) and `AppEnvironment.replaceSession` installs a
/// fresh one with a fresh owner store; nothing is reset in place.
@MainActor @Observable
public final class AccountSession: Identifiable {
    public let id = UUID()
    let data = HCAccountData()
    let tasks = AccountTaskSet()
    /// The headless owner store of this session (not a scene window store). Process entry points
    /// (APNs, network path, Watch, intents) resolve it through `AppEnvironment.currentSession`.
    /// Held strongly (the owner holds the session too); `end(reason:)` breaks the cycle.
    @ObservationIgnored public internal(set) var owner: AppStore?
    /// Set once by `end(reason:)`: the background cleanup that outlives the session (old socket,
    /// APNs unregister and logout with the old client).
    @ObservationIgnored private(set) var endedCleanup: Task<Void, Never>?

    public var hasEnded: Bool { endedCleanup != nil }

    init() {}

    func markEnded(_ cleanup: Task<Void, Never>) {
        endedCleanup = cleanup
        owner = nil
    }
}
