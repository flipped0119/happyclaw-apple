import Foundation
import HappyClawCore
import HappyClawKit

/// Isolated lock-state store backed by a test `UserDefaults` suite when legacy unit tests construct
/// `AppLockCoordinator(userDefaults: isolatedSuite)` without injecting an explicit `AppLockStateStoring`.
/// Production (`UserDefaults.standard`) ALWAYS uses `KeychainAppLockStore.defaultAppStore()`.
public final class UserDefaultsBackedAppLockStore: AppLockStateStoring, @unchecked Sendable {
    private static let blobKey = "happyclaw.apple.app_lock_state_blob.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func load() -> HCAppLockState? {
        guard let data = defaults.data(forKey: Self.blobKey) else { return nil }
        return try? JSONDecoder().decode(HCAppLockState.self, from: data)
    }

    public func save(_ state: HCAppLockState) throws {
        let data = try JSONEncoder().encode(state)
        defaults.set(data, forKey: Self.blobKey)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.blobKey)
    }
}
