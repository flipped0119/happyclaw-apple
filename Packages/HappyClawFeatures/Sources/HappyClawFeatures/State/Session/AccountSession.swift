import Foundation
import Observation

/// Everything that belongs to one signed-in account identity: the account-scoped data shared by all
/// scene stores, the tasks working on that data, and a weak reference to the headless owner store.
///
/// For now there is exactly one session per `AppEnvironment` for the process lifetime and identity
/// changes still reset `data` in place (`retireIdentity`).
@MainActor @Observable
public final class AccountSession: Identifiable {
    public let id = UUID()
    let data = HCAccountData()
    let tasks = AccountTaskSet()
    /// The headless owner store of this session (not a scene window store). Process entry points
    /// (APNs, network path, Watch) resolve it through `AppEnvironment.currentSession`.
    @ObservationIgnored weak var owner: AppStore?

    init() {}
}
