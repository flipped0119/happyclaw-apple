import Foundation
import HappyClawCore
import HappyClawDemoTesting
import HappyClawKit
import Security
import Testing
import UserNotifications
@testable import HappyClawFeatures
import HappyClawFeatureSupport

private final class InMemoryAppLockStateStore: AppLockStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: HCAppLockState?

    init(initialState: HCAppLockState? = nil) {
        self.state = initialState
    }

    func load() -> HCAppLockState? {
        lock.withLock { state }
    }

    func save(_ state: HCAppLockState) throws {
        lock.withLock { self.state = state }
    }

    func clear() {
        lock.withLock { self.state = nil }
    }
}

private final class SecurityTestKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
    struct Key: Hashable {
        let service: String
        let account: String
        let accessGroup: String
        let synchronizable: Bool
    }

    struct Entry {
        var data: Data
        var generic: Data?
        var requiresUserPresence: Bool
    }

    private let lock = NSLock()
    var storage: [Key: Entry] = [:]
    var failAccessControlWith: OSStatus?
    var interactiveProtectedReadCount: Int = 0
    var protectedDataReadCount: Int = 0
    var lockStateWriteCount: Int = 0

    func add(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            let requiresUP = query[kSecAttrAccessControl as String] != nil
            if requiresUP, let status = failAccessControlWith {
                return status
            }
            guard let key = makeKey(query), let data = query[kSecValueData as String] as? Data else {
                return errSecParam
            }
            if storage[key] != nil { return errSecDuplicateItem }
            if key.service == KeychainAppLockStore.defaultPrimaryService || key.service == KeychainAppLockStore.defaultSharedService {
                lockStateWriteCount += 1
            }
            storage[key] = Entry(
                data: data,
                generic: query[kSecAttrGeneric as String] as? Data,
                requiresUserPresence: requiresUP
            )
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            guard let key = makeKey(query),
                  var entry = storage[key],
                  let data = attributes[kSecValueData as String] as? Data else {
                return errSecItemNotFound
            }
            if key.service == KeychainAppLockStore.defaultPrimaryService || key.service == KeychainAppLockStore.defaultSharedService {
                lockStateWriteCount += 1
            }
            entry.data = data
            storage[key] = entry
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        lock.withLock {
            guard let key = makeKey(query), let entry = storage[key] else {
                return (errSecItemNotFound, nil)
            }
            let returnData = (query[kSecReturnData as String] as? Bool) ?? false
            let returnAttrs = (query[kSecReturnAttributes as String] as? Bool) ?? false
            if returnAttrs && !returnData {
                var attrs: [String: Any] = [kSecAttrAccount as String: key.account]
                if let generic = entry.generic {
                    attrs[kSecAttrGeneric as String] = generic
                }
                return (errSecSuccess, attrs as NSDictionary)
            }
            if entry.requiresUserPresence {
                protectedDataReadCount += 1
                let authUI = query[kSecUseAuthenticationUI as String] as? String
                if authUI == (kSecUseAuthenticationUISkip as String) {
                    return (errSecItemNotFound, nil)
                }
                if query[kSecUseAuthenticationContext as String] == nil {
                    interactiveProtectedReadCount += 1
                    return (errSecInteractionNotAllowed, nil)
                }
            }
            return (errSecSuccess, entry.data as NSData)
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            guard let service = query[kSecAttrService as String] as? String,
                  let account = query[kSecAttrAccount as String] as? String else {
                return errSecParam
            }
            let group = (query[kSecAttrAccessGroup as String] as? String) ?? ""
            let sync = query[kSecAttrSynchronizable as String]
            var removed = false
            for key in Array(storage.keys) where key.service == service && key.account == account && key.accessGroup == group {
                if let any = sync as? String, any == (kSecAttrSynchronizableAny as String) {
                    storage.removeValue(forKey: key)
                    removed = true
                } else if let flag = sync as? Bool, key.synchronizable == flag {
                    storage.removeValue(forKey: key)
                    removed = true
                }
            }
            return removed ? errSecSuccess : errSecItemNotFound
        }
    }

    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) {
        var error: Unmanaged<CFError>?
        let control = SecAccessControlCreateWithFlags(kCFAllocatorDefault, protection, .userPresence, &error)
        return (control, control == nil ? errSecParam : errSecSuccess)
    }

    private func makeKey(_ query: [String: Any]) -> Key? {
        guard let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String,
              let sync = query[kSecAttrSynchronizable as String] as? Bool else {
            return nil
        }
        return Key(
            service: service,
            account: account,
            accessGroup: (query[kSecAttrAccessGroup as String] as? String) ?? "",
            synchronizable: sync
        )
    }
}

private final class MutableLockFlag: @unchecked Sendable {
    var locked: Bool
    init(_ locked: Bool) { self.locked = locked }
}

private final class DummyAuthObject {}

@Suite("RFC-0001 #115 App Lock security, macOS anti-bypass, notification & widget redaction", .serialized)
@MainActor
struct AppLockSecurityTests {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "hc-applock-sec-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.removePersistentDomain(forName: suite)
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return (defaults, suite)
    }

    @Test("5.2: Notification willPresent suppresses .banner while keeping .list when App Lock is locked and restores .banner when unlocked")
    func notificationWillPresentSuppressesBannerWhileLocked() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Static decision check
        let lockedOptions = APNsPushCenter.foregroundPresentationOptions(isAppLocked: true)
        #expect(!lockedOptions.contains(.banner))
        #expect(lockedOptions.contains(.list))
        #expect(lockedOptions.contains(.badge))
        #expect(lockedOptions.contains(.sound))

        let unlockedOptions = APNsPushCenter.foregroundPresentationOptions(isAppLocked: false)
        #expect(unlockedOptions.contains(.banner))
        #expect(unlockedOptions.contains(.list))
        #expect(unlockedOptions.contains(.sound))
        #expect(unlockedOptions.contains(.badge))

        // Instance delegation via injected App Lock state
        let flag = MutableLockFlag(true)
        let center = APNsPushCenter(
            userDefaults: defaults,
            infoDictionaryProvider: { ["HappyClawAPNsEnabled": "YES"] },
            isAppLockedProvider: { flag.locked }
        )
        #expect(!center.foregroundPresentationOptions().contains(.banner))
        #expect(center.foregroundPresentationOptions().contains(.list))

        flag.locked = false
        #expect(center.foregroundPresentationOptions().contains(.banner))
        #expect(center.foregroundPresentationOptions().contains(.list))
    }

    @Test("5.11: Tampering with UserDefaults on macOS cannot disable App Lock or relax lock delay once persisted in Keychain")
    func macOSUserDefaultsTamperingCannotBypassKeychainAppLock() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let backing = SecurityTestKeychainBacking()
        let lockStore = KeychainAppLockStore(
            service: KeychainAppLockStore.defaultPrimaryService,
            backing: backing
        )
        let baseWall = Date(timeIntervalSince1970: 1_800_000_000)

        let coordinator = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .succeeded },
            wallNow: { baseWall }
        )

        #expect(await coordinator.setEnabled(true))
        #expect(coordinator.isEnabled == true)
        #expect(lockStore.load()?.enabled == true)
        #expect(lockStore.load()?.delaySeconds == 0)

        // Attacker / script overwrites UserDefaults directly (e.g. `defaults write ... -bool false` on macOS).
        defaults.set(false, forKey: "happyclaw.apple.app_lock_enabled.v1")
        defaults.set(AppLockCoordinator.LockDelay.fiveMinutes.rawValue, forKey: "happyclaw.apple.app_lock_delay.v1")

        // 1. Live coordinator resists tampering and restores authoritative values into UserDefaults.
        coordinator.reconcilePersistedState()
        #expect(coordinator.isEnabled == true)
        #expect(coordinator.lockDelay == .immediate)
        #expect(defaults.bool(forKey: "happyclaw.apple.app_lock_enabled.v1") == true)
        #expect(defaults.integer(forKey: "happyclaw.apple.app_lock_delay.v1") == 0)

        // 2. Tamper again right before app relaunch: freshly initialized coordinator reads Keychain authority
        //    and boots locked with the original strict delay, repairing UserDefaults immediately.
        defaults.set(false, forKey: "happyclaw.apple.app_lock_enabled.v1")
        defaults.set(AppLockCoordinator.LockDelay.fiveMinutes.rawValue, forKey: "happyclaw.apple.app_lock_delay.v1")

        let relaunched = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .failed },
            wallNow: { baseWall.addingTimeInterval(10) }
        )
        #expect(relaunched.isEnabled == true)
        #expect(relaunched.isLocked == true)
        #expect(relaunched.lockDelay == .immediate)
        #expect(defaults.bool(forKey: "happyclaw.apple.app_lock_enabled.v1") == true)
        #expect(defaults.integer(forKey: "happyclaw.apple.app_lock_delay.v1") == 0)

        // 3. Attempting to turn off or lengthen delay via Settings without passing auth fails closed.
        #expect(await relaunched.setEnabled(false) == false)
        #expect(await relaunched.setLockDelay(.fiveMinutes) == false)
        #expect(lockStore.load()?.enabled == true)
        #expect(lockStore.load()?.delaySeconds == 0)
    }

    @Test("5.11: Legacy UserDefaults-only App Lock state migrates into Keychain lock-state item on upgrade")
    func legacyUserDefaultsAppLockMigratesIntoKeychain() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let backing = SecurityTestKeychainBacking()
        let lockStore = KeychainAppLockStore(service: KeychainAppLockStore.defaultPrimaryService, backing: backing)
        #expect(lockStore.load() == nil)

        defaults.set(true, forKey: "happyclaw.apple.app_lock_enabled.v1")
        defaults.set(AppLockCoordinator.LockDelay.oneMinute.rawValue, forKey: "happyclaw.apple.app_lock_delay.v1")

        let migrated = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .failed }
        )
        #expect(migrated.isEnabled == true)
        #expect(migrated.isLocked == true)
        #expect(migrated.lockDelay == .oneMinute)
        #expect(lockStore.load()?.enabled == true)
        #expect(lockStore.load()?.delaySeconds == 60)
    }

    @Test("5.1 + 5.2: Enabling App Lock clears extension plaintext token and produces redacted widget snapshot")
    func enablingAppLockClearsExtensionPlaintextAndRedactsSnapshot() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let backing = SecurityTestKeychainBacking()
        let extStore = KeychainStore(
            service: "io.happyclaw.shared.credentials",
            accessGroup: "TEAM123456.io.happyclaw.ios.shared",
            allowDeviceOnlyFallback: false,
            backing: backing
        )
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "secret-ext-token")

        // Before App Lock: extension has standard local copy.
        #expect(
            AppLockSecurityBridge.syncExtensionCredentials(
                credentials: creds,
                isLiveConnected: true,
                isAppLockEnabled: false,
                extensionStore: extStore
            ) == true
        )
        #expect(extStore.loadUnprotected() == creds)

        // After enabling App Lock: plaintext extension copy is cleared; only userPresence-protected item stays.
        #expect(
            AppLockSecurityBridge.syncExtensionCredentials(
                credentials: creds,
                isLiveConnected: true,
                isAppLockEnabled: true,
                extensionStore: extStore
            ) == true
        )
        #expect(extStore.loadUnprotected() == nil)
        #expect(extStore.hasProtectedCredentials == true)
        #expect(extStore.loadProtected(authenticationContext: nil) == nil)
        #expect(extStore.loadProtected(authenticationContext: DummyAuthObject()) == creds)

        // If the environment rejects SecAccessControl on the extension group, plaintext must still be cleared (fail-closed).
        let unentitledBacking = SecurityTestKeychainBacking()
        let unentitledExt = KeychainStore(
            service: "io.happyclaw.shared.credentials",
            accessGroup: "TEAM123456.io.happyclaw.ios.shared",
            allowDeviceOnlyFallback: false,
            backing: unentitledBacking
        )
        try unentitledExt.save(creds, synchronizable: false, requireUserPresence: false)
        unentitledBacking.failAccessControlWith = errSecMissingEntitlement
        #expect(
            AppLockSecurityBridge.syncExtensionCredentials(
                credentials: creds,
                isLiveConnected: true,
                isAppLockEnabled: true,
                extensionStore: unentitledExt
            ) == false
        )
        #expect(unentitledExt.loadUnprotected() == nil)
        #expect(unentitledExt.hasProtectedCredentials == false)

        // Widget snapshot redaction when App Lock is enabled/locked.
        let lockStore = InMemoryAppLockStateStore()
        let lock = AppLockCoordinator(userDefaults: defaults, lockStateStore: lockStore, authenticator: { _ in .succeeded })
        let baseSnapshot = HCSystemSnapshot(
            running: 2,
            pending: 5,
            recent: [.init(workspace: "web:priv", workspaceName: "私密工作区", session: "s1", name: "机密讨论")]
        )

        let unredacted = AppLockSecurityBridge.makePersistedSnapshot(base: baseSnapshot, appLock: lock)
        #expect(unredacted.redactWhenLocked == false)
        #expect(unredacted.recent.count == 1)

        #expect(await lock.setEnabled(true))
        lock.lockIfEnabled()
        let redacted = AppLockSecurityBridge.makePersistedSnapshot(base: baseSnapshot, appLock: lock)
        #expect(redacted.redactWhenLocked == true)
        #expect(redacted.running == 2)
        #expect(redacted.pending == 5)
        #expect(redacted.recent.isEmpty)
        #expect(redacted.appLock?.enabled == true)
        #expect(redacted.appLock?.lastActiveAt == nil)
    }

    @Test("5.11 + RFC-0002 §4.3: App Lock locking, unlocking, and delay changes trigger 0 REST requests even with a bound device policy coordinator")
    func appLockLifecycleAndUnlockTriggerZeroRESTRequests() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = FakeHub()

        let backing = SecurityTestKeychainBacking()
        let primaryKeychain = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        let extKeychain = KeychainStore(
            service: "io.happyclaw.shared.credentials",
            accessGroup: "TEAM123456.io.happyclaw.ios.shared",
            allowDeviceOnlyFallback: false,
            backing: backing
        )
        let lockStore = KeychainAppLockStore(service: KeychainAppLockStore.defaultPrimaryService, backing: backing)
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "live-tok")
        try primaryKeychain.save(creds, synchronizable: false)

        let store = AppStore(
            keychain: primaryKeychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-lock-0rest-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
        store.connectionState = .connected(demo: false)
        store.apiClient = store.makeAPIClient(
            baseURL: try #require(URL(string: "https://claw.example.com")),
            sessionToken: creds.sessionToken
        )

        let lock = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .succeeded }
        )
        let observerToken = AppLockSecurityBridge.attach(
            store: store,
            appLock: lock,
            extensionStoreProvider: { extKeychain }
        )
        defer { lock.removeStateChangeObserver(observerToken) }

        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        #expect(await lock.setEnabled(true))
        #expect(await lock.setLockDelay(.oneMinute))
        // Seed protected extension credentials (representing an evaluated-context enable) and verify locking preserves them.
        #expect(
            AppLockSecurityBridge.syncExtensionCredentials(
                credentials: creds,
                isLiveConnected: true,
                isAppLockEnabled: true,
                extensionStore: extKeychain
            ) == true
        )
        lock.lockIfEnabled()
        #expect(lock.isLocked == true)
        #expect(extKeychain.hasProtectedCredentials == true)
        #expect(extKeychain.loadUnprotected() == nil)
        #expect(backing.interactiveProtectedReadCount == 0)
        await lock.unlock()
        #expect(lock.isLocked == false)
        #expect(await lock.setLockDelay(.fiveMinutes))
        #expect(await lock.setEnabled(false))

        // Drain any scheduled MainActor work without sleeping.
        for _ in 0..<10 {
            await Task.yield()
        }
        #expect(transport.recordedRequests.isEmpty)
        #expect(backing.interactiveProtectedReadCount == 0)
    }

    @Test("RFC-0002 §4.3: Explicit App Lock toggle sends at most 1 PUT /device-policy while lock/unlock/delay changes send 0 REST")
    func appLockExplicitToggleSendsAtMostOnePolicyPutAndLockUnlockSendZero() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-lock-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recordedPaths = LockedBox<[String]>([])
        let serverState = LockedBox<(epoch: Int, revision: Int)>((1, 1))
        let futureLeaseMs = Int64(Date().timeIntervalSince1970 * 1_000) + 7 * 86_400_000
        let bindingId = "33333333-3333-4333-8333-333333333333"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)

        let stubTransport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            recordedPaths.withLock { $0.append("\(req.httpMethod ?? "GET") \(path)") }
            if path == "/api/push/apns/status" {
                return StubHTTPTransport.response(
                    for: req,
                    body: #"{"available":true,"mode":"direct","hide_preview":false,"device_count":1,"devices":[],"device_bind_supported":true,"live_activity_supported":true}"#
                )
            }
            if path == "/api/push/apns/device-bind" {
                return StubHTTPTransport.response(
                    for: req,
                    body: """
                    {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":1,"policy":{"policy_revision":1,"privacy_epoch":1,"privacy_mode":"full","full_preview_lease_until_ms":\(futureLeaseMs),"global_hide_preview":false,"badge_enabled":true,"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}}
                    """
                )
            }
            if path == "/api/push/apns/device-policy" {
                if let bodyData = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                    let minEpoch = json["minimum_privacy_epoch"] as? Int
                    let (nextEpoch, nextRev) = serverState.withLock { st -> (Int, Int) in
                        st.revision += 1
                        st.epoch = max(st.epoch + 1, minEpoch ?? st.epoch)
                        return (st.epoch, st.revision)
                    }
                    let mode = (json["privacy_mode"] as? String) ?? "redacted"
                    return StubHTTPTransport.response(
                        for: req,
                        body: """
                        {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":{"policy_revision":\(nextRev),"privacy_epoch":\(nextEpoch),"privacy_mode":"\(mode)","full_preview_lease_until_ms":\(futureLeaseMs),"global_hide_preview":false,"badge_enabled":true,"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}}
                        """
                    )
                }
            }
            return StubHTTPTransport.response(for: req, body: #"{"success":true}"#)
        }

        let backing = SecurityTestKeychainBacking()
        let primaryKeychain = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        let lockStore = KeychainAppLockStore(service: KeychainAppLockStore.defaultPrimaryService, backing: backing)
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "live-tok")
        try primaryKeychain.save(creds, synchronizable: false)

        let env = AppEnvironment(
            keychain: primaryKeychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: stubTransport,
            stateCacheDirectory: tempDir,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: creds.serverURL,
            username: creds.username
        )
        session.store.serverURLString = creds.serverURL
        session.store.currentUser = UserPublic(id: "u-lock", username: "alice", displayName: "Alice", role: "member")
        session.store.apiClient = session.store.makeAPIClient(
            baseURL: try #require(URL(string: creds.serverURL)),
            sessionToken: creds.sessionToken
        )
        session.store.connectionState = .connected(demo: false)

        let lock = AppLockCoordinator(userDefaults: defaults, lockStateStore: lockStore, authenticator: { _ in .succeeded })
        let policyCoordinator = APNsDevicePolicyCoordinator(
            session: session,
            bindingStore: APNsBindingKeychainStore(service: "io.happyclaw.lock.test.\(UUID().uuidString)", backing: backing),
            appLock: lock,
            preferences: env.preferences,
            privacyGateCache: HCFleetLocalPrivacyGateCache(directory: tempDir),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: tempDir) },
            reloadWidgetTimelines: {}
        )
        session.devicePolicyCoordinator = policyCoordinator
        await policyCoordinator.activateIfAuthenticated(reason: .interactiveSignIn)
        #expect(policyCoordinator.activationState == .registered)

        let observerToken = AppLockSecurityBridge.attach(store: session.store, appLock: lock, extensionStoreProvider: { nil })
        defer { lock.removeStateChangeObserver(observerToken) }

        // 1. Explicit enable toggle -> at most 1 PUT /device-policy
        recordedPaths.value = []
        #expect(await lock.setEnabled(true))
        for _ in 0..<25 { await Task.yield() }
        let enablePuts = recordedPaths.value.filter { $0 == "PUT /api/push/apns/device-policy" }
        #expect(enablePuts.count <= 1)
        #expect(enablePuts.count == 1)

        // 2. Delay change, lock, and unlock -> strictly 0 REST requests!
        recordedPaths.value = []
        #expect(await lock.setLockDelay(.oneMinute))
        lock.lockIfEnabled()
        await lock.unlock()
        #expect(await lock.setLockDelay(.fiveMinutes))
        for _ in 0..<25 { await Task.yield() }
        #expect(recordedPaths.value.isEmpty)

        // 3. Explicit disable toggle -> at most 1 PUT /device-policy
        recordedPaths.value = []
        #expect(await lock.setEnabled(false))
        for _ in 0..<25 { await Task.yield() }
        let disablePuts = recordedPaths.value.filter { $0 == "PUT /api/push/apns/device-policy" }
        #expect(disablePuts.count <= 1)
        #expect(disablePuts.count == 1)

        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Blocking #1: Locking clears only plaintext and preserves protected extension credentials with zero interactive Keychain reads")
    func lockingPreservesProtectedExtensionCredentialsWithoutInteractiveKeychainRead() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let backing = SecurityTestKeychainBacking()
        let primaryKeychain = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        let extKeychain = KeychainStore(
            service: "io.happyclaw.shared.credentials",
            accessGroup: "TEAM123456.io.happyclaw.ios.shared",
            allowDeviceOnlyFallback: false,
            backing: backing
        )
        let lockStore = KeychainAppLockStore(service: KeychainAppLockStore.defaultPrimaryService, backing: backing)
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "live-secret-tok")

        try primaryKeychain.save(creds, synchronizable: false, requireUserPresence: true)
        try extKeychain.save(creds, synchronizable: false, requireUserPresence: true)
        // Plant stray unprotected copies to prove locking cleans plaintext while keeping protected items intact.
        let strayKey = SecurityTestKeychainBacking.Key(
            service: "io.happyclaw.shared.credentials",
            account: "happyclaw.primary.credentials",
            accessGroup: "TEAM123456.io.happyclaw.ios.shared",
            synchronizable: false
        )
        backing.storage[strayKey] = SecurityTestKeychainBacking.Entry(
            data: try JSONEncoder().encode(creds),
            generic: nil,
            requiresUserPresence: false
        )
        #expect(extKeychain.hasProtectedCredentials == true)
        #expect(extKeychain.loadUnprotected() == creds)

        let transport = FakeHub()
        let store = AppStore(
            keychain: primaryKeychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-lock-keep-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
        store.connectionState = .connected(demo: false)
        store.apiClient = store.makeAPIClient(
            baseURL: try #require(URL(string: "https://claw.example.com")),
            sessionToken: creds.sessionToken
        )

        let lock = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .succeeded },
            hasProtectedCredentialsProvider: { primaryKeychain.hasProtectedCredentials }
        )
        // Fail-closed init booted locked because protected credentials exist; unlock into an active session first.
        #expect(lock.isEnabled == true)
        #expect(lock.isLocked == true)
        await lock.unlock()
        #expect(lock.isLocked == false)

        let observerToken = AppLockSecurityBridge.attach(
            store: store,
            appLock: lock,
            extensionStoreProvider: { extKeychain }
        )
        defer { lock.removeStateChangeObserver(observerToken) }

        // Reset counters right before locking.
        backing.protectedDataReadCount = 0
        backing.interactiveProtectedReadCount = 0

        lock.lockIfEnabled()
        #expect(lock.isLocked == true)
        #expect(extKeychain.hasProtectedCredentials == true)
        #expect(extKeychain.loadUnprotected() == nil)
        #expect(primaryKeychain.hasProtectedCredentials == true)
        #expect(primaryKeychain.loadUnprotected() == nil)
        #expect(backing.protectedDataReadCount == 0)
        #expect(backing.interactiveProtectedReadCount == 0)

        // Calling mirrorExtensionCredentials or nil-context downgrade while locked must also preserve protected items.
        AppLockSecurityBridge.mirrorExtensionCredentials(store: store, appLock: lock, extensionStore: extKeychain)
        _ = AppLockSecurityBridge.syncPrimaryCredentialProtection(
            primaryStore: primaryKeychain,
            isAppLockEnabled: false,
            authenticationContext: nil
        )
        #expect(extKeychain.hasProtectedCredentials == true)
        #expect(primaryKeychain.hasProtectedCredentials == true)
        #expect(backing.protectedDataReadCount == 0)
        #expect(backing.interactiveProtectedReadCount == 0)
    }

    @Test("临时传输会话不会在 App Lock 状态变化时读写真实凭据")
    func appLockLeavesCredentialStoresUntouchedInEphemeralSession() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let backing = SecurityTestKeychainBacking()
        let primary = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        let shared = KeychainStore(service: "io.happyclaw.shared.credentials", backing: backing)
        let credentials = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "stored-live-token")
        try primary.save(credentials, synchronizable: false)
        try shared.save(credentials, synchronizable: false)

        let store = AppStore(keychain: primary, userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
                             httpTransport: FakeHub(), autoRestore: false, enableWebSocket: false)
        store.enterDemoMode()
        try #require(!store.persistsSessionState)
        // 展示标记不应改变临时传输的持久化权限。
        store.connectionState = .connected(demo: false)
        let appLock = AppLockCoordinator(userDefaults: defaults, lockStateStore: InMemoryAppLockStateStore(),
                                         authenticator: { _ in .succeeded },
                                         hasProtectedCredentialsProvider: { primary.hasProtectedCredentials })
        let extensionAccesses = LockedBox(0)
        let observer = AppLockSecurityBridge.attach(store: store, appLock: appLock, extensionStoreProvider: {
            extensionAccesses.withLock { $0 += 1 }
            return shared
        })
        defer { appLock.removeStateChangeObserver(observer) }
        AppLockSecurityBridge.mirrorExtensionCredentials(store: store, appLock: appLock, extensionStore: shared)
        #expect(await appLock.setEnabled(true))
        appLock.lockIfEnabled()
        #expect(appLock.isLocked)
        #expect(extensionAccesses.value == 0)
        #expect(primary.loadUnprotected() == credentials)
        #expect(shared.loadUnprotected() == credentials)
        #expect(!primary.hasProtectedCredentials && !shared.hasProtectedCredentials)
    }

    @Test("5.11: Deleting Keychain lock-state item and setting UserDefaults=false fails closed when protected credentials or migration marker exist")
    func deletingKeychainLockItemAndSettingDefaultsFalseCannotBypassAppLock() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let backing = SecurityTestKeychainBacking()
        let primaryKeychain = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        let lockStore = KeychainAppLockStore(service: KeychainAppLockStore.defaultPrimaryService, backing: backing)
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok-bypass")
        try primaryKeychain.save(creds, synchronizable: false, requireUserPresence: true)

        let initial = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .succeeded },
            hasProtectedCredentialsProvider: { primaryKeychain.hasProtectedCredentials }
        )
        #expect(await initial.setEnabled(true))
        #expect(lockStore.load()?.enabled == true)

        // Attack A: delete Keychain lock-state item AND overwrite UserDefaults (including clearing migration flag)
        // while protected credentials remain in Keychain.
        lockStore.clear()
        defaults.set(false, forKey: "happyclaw.apple.app_lock_enabled.v1")
        defaults.set(AppLockCoordinator.LockDelay.fiveMinutes.rawValue, forKey: "happyclaw.apple.app_lock_delay.v1")
        defaults.removeObject(forKey: "happyclaw.apple.app_lock_migrated_to_keychain.v1")

        let relaunchedWithProtected = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .failed },
            hasProtectedCredentialsProvider: { primaryKeychain.hasProtectedCredentials }
        )
        #expect(relaunchedWithProtected.isEnabled == true)
        #expect(relaunchedWithProtected.isLocked == true)
        #expect(relaunchedWithProtected.lockDelay == .immediate)
        #expect(lockStore.load()?.enabled == true)
        #expect(defaults.bool(forKey: "happyclaw.apple.app_lock_enabled.v1") == true)

        // Attack B: no protected credentials (e.g. signed out), attacker deletes Keychain lock-state item
        // and sets UserDefaults enabled=false while migration marker remains.
        lockStore.clear()
        defaults.set(false, forKey: "happyclaw.apple.app_lock_enabled.v1")
        defaults.set(AppLockCoordinator.LockDelay.fiveMinutes.rawValue, forKey: "happyclaw.apple.app_lock_delay.v1")

        let relaunchedWithMigrationFlag = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .failed },
            hasProtectedCredentialsProvider: { false }
        )
        #expect(relaunchedWithMigrationFlag.isEnabled == true)
        #expect(relaunchedWithMigrationFlag.isLocked == true)
        #expect(relaunchedWithMigrationFlag.lockDelay == .immediate)
        #expect(lockStore.load()?.enabled == true)

        // Attack C: live coordinator detects deleted Keychain lock-state item on reconcilePersistedState().
        let liveUnlocked = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .succeeded },
            hasProtectedCredentialsProvider: { primaryKeychain.hasProtectedCredentials }
        )
        await liveUnlocked.unlock()
        #expect(liveUnlocked.isLocked == false)

        lockStore.clear()
        defaults.set(false, forKey: "happyclaw.apple.app_lock_enabled.v1")
        liveUnlocked.reconcilePersistedState()
        #expect(liveUnlocked.isEnabled == true)
        #expect(liveUnlocked.isLocked == true)
        #expect(lockStore.load()?.enabled == true)
    }

    @Test("reconcilePersistedState and unchanged scene activations skip redundant Keychain writes")
    func reconcileAndUnchangedSceneActivationsSkipRedundantKeychainWrites() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let backing = SecurityTestKeychainBacking()
        let lockStore = KeychainAppLockStore(service: KeychainAppLockStore.defaultPrimaryService, backing: backing)
        let baseWall = Date(timeIntervalSince1970: 1_800_000_000)

        let lock = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: lockStore,
            authenticator: { _ in .succeeded },
            wallNow: { baseWall }
        )
        #expect(await lock.setEnabled(true))
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)

        backing.lockStateWriteCount = 0
        lock.reconcilePersistedState()
        lock.reconcilePersistedState()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidChangePhase(scene, to: .active)
        #expect(backing.lockStateWriteCount == 0)

        // Actual transition (locking) writes once; repeated lockIfEnabled() is a no-op write.
        lock.lockIfEnabled()
        #expect(backing.lockStateWriteCount == 1)
        lock.lockIfEnabled()
        #expect(backing.lockStateWriteCount == 1)
    }

    @Test("5.7: Startup pre-fills server URL and username from iCloud synced profile without auto-signing in or making REST calls")
    func startupPrefillsSyncedProfileWithoutAutoLogin() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = FakeHub()

        let backing = SecurityTestKeychainBacking()
        let keychain = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        try keychain.saveSyncedProfile(SyncedServerProfile(serverURL: "https://sync.example.com", username: "bob"))

        let store = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        #expect(store.connectionState == .signedOut)
        #expect(store.serverURLString == "https://sync.example.com")
        #expect(store.loginUsername == "bob")
        #expect(transport.recordedRequests.isEmpty)
    }
}
