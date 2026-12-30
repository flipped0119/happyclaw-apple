import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import Testing
@testable import HappyClawFeatures

@Suite(.serialized)
@MainActor
struct SystemIntegrationCoordinatorTests {
    private struct Credentials: CredentialStoring {
        func save(_ credentials: ServerCredentials) throws {}
        func load() -> ServerCredentials? { nil }
        func clear() {}
    }

    @MainActor
    private final class ReloadCounter {
        var count = 0
    }

    @MainActor
    private final class WeakStoreBox {
        weak var store: AppStore?
        init(_ store: AppStore) { self.store = store }
    }

    private func makeStore(_ defaults: UserDefaults, persistent: Bool = false) -> AppStore {
        AppStore(
            keychain: Credentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false, enableWebSocket: false, persistsSessionState: persistent
        )
    }

    private func makeLockedCoordinator(_ defaults: UserDefaults) async throws -> AppLockCoordinator {
        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let enabled = await lock.setEnabled(true)
        try #require(enabled)
        lock.lockIfEnabled()
        try #require(lock.isLocked)
        return lock
    }

    private func makeLink(_ code: String) throws -> HCPairingLink {
        let server = try #require(URL(string: "https://pair.example.com"))
        return HCPairingLink(serverURL: server, code: code)
    }

    @Test func directDrainRespectsLockAndPresentsOnlyTheLatestLink() async throws {
        let suite = "hc-integration-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = makeStore(defaults)
        let lock = try await makeLockedCoordinator(defaults)
        let first = try makeLink("first_pair_code_12345678")
        let latest = try makeLink("latest_pair_code_1234567")

        store.storePendingLockedPairingLink(first, appLock: lock)
        #expect(store.pendingLockedPairingLink == first)
        store.clearPendingLockedPairingLink()
        #expect(store.pendingLockedPairingLink == nil)
        store.storePendingLockedPairingLink(first, appLock: lock)
        store.storePendingLockedPairingLink(latest, appLock: lock)
        await SystemIntegrationCoordinator.consumePendingAppLockActions(for: store, appLock: lock)
        #expect(store.pendingLockedPairingLink == latest)
        #expect(store.pendingPairConfirmation == nil)

        // Run the direct drain on the same actor before yielding to the queued observer task.
        await lock.unlock()
        try #require(!lock.isLocked)
        try #require(store.pendingLockedPairingLink == latest)
        await SystemIntegrationCoordinator.consumePendingAppLockActions(for: store, appLock: lock)
        #expect(store.pendingPairConfirmation?.link == latest)
        #expect(store.pendingLockedPairingLink == nil)
        #expect(!SystemIntegrationCoordinator.hasLockDeferredEntry(for: ObjectIdentifier(store)))
    }

    @Test func switchingLocksDetachesTheFirstObserver() async throws {
        let suite = "hc-integration-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let otherSuite = "hc-integration-other-\(UUID())"
        let otherDefaults = try #require(TestDefaults.suite(named: otherSuite))
        defer { otherDefaults.removePersistentDomain(forName: otherSuite) }
        otherDefaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)

        let store = makeStore(defaults)
        let first = try await makeLockedCoordinator(defaults)
        let second = try await makeLockedCoordinator(otherDefaults)
        let link = try makeLink("deferred_pair_code_12345")
        store.storePendingLockedPairingLink(link, appLock: first)
        store.schedulePendingAppLockDrain(on: second)
        store.schedulePendingAppLockDrain(on: second)

        await first.unlock()
        #expect(!first.isLocked)
        for _ in 0..<10 { await Task.yield() }
        #expect(store.pendingPairConfirmation == nil)
        #expect(store.pendingLockedPairingLink == link)

        await second.unlock()
        for _ in 0..<50 {
            if store.pendingPairConfirmation != nil { break }
            await Task.yield()
        }
        #expect(store.pendingPairConfirmation?.link == link)
        #expect(store.pendingLockedPairingLink == nil)
        #expect(!SystemIntegrationCoordinator.hasLockDeferredEntry(for: ObjectIdentifier(store)))
    }

    @Test func lockedSendCannotReplaceDeferredFilesRoute() async throws {
        let suite = "hc-integration-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = makeStore(defaults)
        let lock = try await makeLockedCoordinator(defaults)
        store.connectionState = .connected(demo: true)
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "home")]
        let files = HCSystemRoute.files(workspace: "web:home", path: "README.md")
        let send = HCSystemRoute.newTask(workspace: "web:home", prompt: "Do not send", newSession: false)

        let opened = await SystemIntegrationCoordinator.performSystemRoute(files, send: false, appLock: lock, on: store)
        #expect(!opened)
        #expect(store.pendingSystemRoute == files)
        #expect(!store.showWorkspaceFilesSheet)
        let sent = await SystemIntegrationCoordinator.performSystemRoute(send, send: true, appLock: lock, on: store)
        #expect(!sent)
        #expect(store.pendingSystemRoute == files)
        #expect(store.composerText.isEmpty)
        await store.consumePendingSystemRoute(appLock: lock)
        #expect(store.pendingSystemRoute == files)
        #expect(!store.showWorkspaceFilesSheet)
        #expect(store.pendingFilesBrowserSubpath.isEmpty)

        await lock.unlock()
        for _ in 0..<50 {
            if store.showWorkspaceFilesSheet { break }
            await Task.yield()
        }
        #expect(store.pendingSystemRoute == nil)
        #expect(store.showWorkspaceFilesSheet)
        #expect(store.pendingFilesBrowserSubpath == "README.md")
        #expect(store.selectedWorkspaceJid == "web:home")
        #expect(store.composerText.isEmpty)
    }

    private func connect(_ store: AppStore) {
        store.connectionState = .connected(demo: !store.persistsSessionState)
        let workspace = WorkspaceGroup(jid: "web:home", name: "Home", folder: "home")
        store.workspaces = [workspace]
        store.sessionsByWorkspace[workspace.jid] = [
            SessionInfo(id: "a", name: "Older", createdAt: "2026-01-01T00:00:00Z"),
            SessionInfo(id: "b", name: "Newer", createdAt: "2026-01-02T00:00:00Z")
        ]
        store.runnerStates[SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: "a")] = "running"
    }

    @Test func publishesActiveRedactedAndEmptySnapshots() async throws {
        let suite = "hc-integration-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshots = HCSystemSnapshotStore(directory: directory)
        let store = makeStore(defaults, persistent: true)
        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let reloads = ReloadCounter()
        let reload: @MainActor () -> Void = { reloads.count += 1 }

        #expect(store.systemSnapshot == HCSystemSnapshot(updatedAt: .distantPast))
        connect(store)
        store.sharedData.workItemsStore.applyOverview([
            WorkItem(id: "review", title: "Review", status: "open", workspaceJid: "web:home", stage: "approval")
        ])
        SystemIntegrationCoordinator.noteStatusFreshness(for: store, at: store.now())
        SystemIntegrationCoordinator.publishSystemSnapshot(
            for: store, appLock: lock, snapshotStoreProvider: { snapshots }, reloadWidgetTimelines: reload
        )
        let active = try snapshots.read()
        #expect(reloads.count == 1)
        #expect(active.updatedAt != .distantPast)
        #expect(active.statusUpdatedAt == active.updatedAt)
        #expect(active.running == 1)
        #expect(active.pending == 1)
        #expect(!active.redactWhenLocked)
        #expect(active.recent.map(\.session) == ["b", "a"])
        #expect(active.recent.first?.workspaceName == "Home")
        #expect(active.recent.first?.name == "Newer")

        let enabled = await lock.setEnabled(true)
        try #require(enabled)
        lock.lockIfEnabled()
        try #require(lock.isLocked)
        SystemIntegrationCoordinator.publishSystemSnapshot(
            for: store, appLock: lock, snapshotStoreProvider: { snapshots }, reloadWidgetTimelines: reload
        )
        let redacted = try snapshots.read()
        #expect(reloads.count == 2)
        #expect(redacted.redactWhenLocked)
        #expect(redacted.updatedAt == active.updatedAt)
        #expect(redacted.recent.isEmpty)
        #expect(redacted.running == active.running)
        #expect(redacted.pending == active.pending)

        SystemIntegrationCoordinator.publishEmptySystemSnapshot(
            for: store, snapshotStoreProvider: { snapshots }, reloadWidgetTimelines: reload
        )
        let empty = try snapshots.read()
        #expect(reloads.count == 3)
        #expect(empty.running == 0)
        #expect(empty.pending == 0)
        #expect(empty.recent.isEmpty)
        #expect(empty.appLock == nil)
    }

    @Test func temporarySessionLeavesExistingSnapshotUntouched() throws {
        let suite = "hc-integration-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshots = HCSystemSnapshotStore(directory: directory)
        let original = HCSystemSnapshot(updatedAt: .distantPast, running: 7, pending: 3)
        try snapshots.write(original)
        let store = makeStore(defaults)
        connect(store)
        let lock = AppLockCoordinator(userDefaults: defaults)
        let reloads = ReloadCounter()
        SystemIntegrationCoordinator.publishSystemSnapshot(
            for: store, appLock: lock, snapshotStoreProvider: { snapshots }, reloadWidgetTimelines: { reloads.count += 1 }
        )
        let saved = try snapshots.read()
        #expect(saved == original)
        #expect(reloads.count == 0)
    }

    @Test func failedWritesShowOperationSpecificToastsAndSkipReloads() throws {
        let suite = "hc-integration-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        // Place a regular file at the snapshot directory path so `createDirectory` / `write` fails deterministically.
        let blockerFile = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try Data("blocker".utf8).write(to: blockerFile)
        defer { try? FileManager.default.removeItem(at: blockerFile) }
        let snapshots = HCSystemSnapshotStore(directory: blockerFile)
        let store = makeStore(defaults, persistent: true)
        connect(store)
        let lock = AppLockCoordinator(userDefaults: defaults)
        let reloads = ReloadCounter()
        SystemIntegrationCoordinator.publishSystemSnapshot(
            for: store, appLock: lock, snapshotStoreProvider: { snapshots }, reloadWidgetTimelines: { reloads.count += 1 }
        )
        #expect(store.platformToast?.hasPrefix("小组件更新失败：") == true)
        SystemIntegrationCoordinator.publishEmptySystemSnapshot(
            for: store, snapshotStoreProvider: { snapshots }, reloadWidgetTimelines: { reloads.count += 1 }
        )
        #expect(store.platformToast?.hasPrefix("小组件清理失败：") == true)
        #expect(reloads.count == 0)
    }

    private func makeEphemeralRegistration(
        defaults: UserDefaults, lock: AppLockCoordinator, link: HCPairingLink
    ) -> (id: ObjectIdentifier, ref: WeakStoreBox) {
        let store = makeStore(defaults)
        let id = ObjectIdentifier(store)
        SystemIntegrationCoordinator.storePendingLockedPairingLink(link, for: store, appLock: lock)
        SystemIntegrationCoordinator.schedulePendingAppLockDrain(for: store, on: lock)
        #expect(SystemIntegrationCoordinator.hasLockDeferredEntry(for: id))
        return (id, WeakStoreBox(store))
    }

    private func registerEphemeralStore(
        defaults: UserDefaults, lock: AppLockCoordinator, link: HCPairingLink
    ) -> ObjectIdentifier {
        let registration = makeEphemeralRegistration(defaults: defaults, lock: lock, link: link)
        #expect(registration.ref.store == nil)
        #expect(SystemIntegrationCoordinator.hasLockDeferredEntry(for: registration.id))
        return registration.id
    }

    @Test func deadEntriesAreRemovedByLookupAndByUnlock() async throws {
        let suite = "hc-integration-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let survivor = makeStore(defaults)
        let lock = try await makeLockedCoordinator(defaults)
        let link = try makeLink("ephemeral_pair_code_1234")
        let deadID = registerEphemeralStore(defaults: defaults, lock: lock, link: link)
        #expect(SystemIntegrationCoordinator.pendingLockedPairingLink(for: survivor) == nil)
        #expect(!SystemIntegrationCoordinator.hasLockDeferredEntry(for: deadID))

        let deadID2 = registerEphemeralStore(defaults: defaults, lock: lock, link: link)
        await lock.unlock()
        #expect(!lock.isLocked)
        #expect(!SystemIntegrationCoordinator.hasLockDeferredEntry(for: deadID2))
    }
}
