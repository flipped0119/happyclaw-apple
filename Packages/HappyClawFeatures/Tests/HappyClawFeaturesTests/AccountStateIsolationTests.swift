import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

private struct IsolationTestCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Account state isolation", .serialized)
@MainActor
struct AccountStateIsolationTests {
    private func makeStore(environment: AppEnvironment? = nil) throws -> (store: AppStore, defaults: UserDefaults, suite: String) {
        let suite = "account-isolation-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: IsolationTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            environment: environment
        )
        return (store, defaults, suite)
    }

    @Test func appEnvironmentHoldsOnlyAllowlistedProcessWideState() {
        let allowlist: Set<String> = [
            "appearance", "hapticsEnabled", "voicePreferences", "liveActivitiesEnabled", "currentSession",
        ]
        let labels = Set(Mirror(reflecting: AppEnvironment()).children.compactMap { child -> String? in
            guard let label = child.label, label != "_$observationRegistrar" else { return nil }
            return label.hasPrefix("_") ? String(label.dropFirst()) : label
        })
        #expect(
            labels == allowlist,
            "AppEnvironment stored properties changed: \(labels.sorted()). New process-wide state must be justified; account data belongs in HCAccountData."
        )
    }

    @Test func windowStoresShareTheOwnersEnvironmentAndSession() throws {
        let (owner, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = owner.makeWindowStore()
        #expect(window.environment === owner.environment)
        #expect(window.session === owner.session)
        #expect(owner.session === owner.environment.currentSession)
        #expect(owner.session.owner === owner)
        #expect(window.sharedData === owner.sharedData)
    }

    @Test func ownerStoreUsesTheInjectedEnvironment() throws {
        let environment = AppEnvironment()
        let (owner, defaults, suite) = try makeStore(environment: environment)
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(owner.environment === environment)
        #expect(owner.session === environment.currentSession)
        #expect(environment.currentSession.owner === owner)
    }

    @Test func accountTaskSetCancelsReplacedAndRemovedTasks() async {
        let tasks = AccountTaskSet()
        #expect(tasks.isEmpty)
        let first = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        tasks.set("a", first)
        #expect(!tasks.isEmpty)
        // Re-setting the same task must not cancel it.
        tasks.set("a", first)
        #expect(!first.isCancelled)

        let second = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        tasks.set("a", second)
        #expect(first.isCancelled)
        #expect(!second.isCancelled)

        tasks.cancel("a")
        #expect(second.isCancelled)
        #expect(tasks.isEmpty)

        let third = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        let fourth = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        tasks.set("b", third)
        tasks.set("c", fourth)
        tasks.set("c", nil)
        #expect(fourth.isCancelled)
        tasks.cancelAll()
        #expect(third.isCancelled)
        #expect(tasks.isEmpty)
    }
}
