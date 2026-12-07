import Foundation
import Testing
import HappyClawKit
import HappyClawCore
@testable import HappyClawFeatures

private struct ManagementCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
@MainActor
struct ManagementStoreTests {
    private func store() -> AppStore {
        let defaults = UserDefaults(suiteName: "management-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return AppStore(keychain: ManagementCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
    }
    @Test("Guests cannot manage capabilities; members can")
    func capabilityPermissionFollowsRole() {
        let store = store()
        store.currentUser = UserPublic(id: "guest", username: "guest", role: "guest")
        #expect(!store.canManageCapabilities)
        store.currentUser = UserPublic(id: "member", username: "member", role: "member")
        #expect(store.canManageCapabilities)
    }
}
