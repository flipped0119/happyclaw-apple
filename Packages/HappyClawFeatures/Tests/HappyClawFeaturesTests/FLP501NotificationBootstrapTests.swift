import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

@Suite("FLP-501 post-login automatic notification & badge bootstrap", .serialized)
@MainActor
struct FLP501NotificationBootstrapTests {
    @MainActor
    private final class MockBadgeAuth: PendingBadgeAuthorizing {
        var counts: [Int] = []

        func requestBadgePermission() async throws -> Bool { true }

        func setCount(_ count: Int) async throws {
            counts.append(count)
        }
    }

    @MainActor
    private final class MockDriver {
        var authorizationState: APNsPushCenter.AuthorizationState = .notDetermined
        var grantResult: Bool = true
        var deviceTokenHex: String?
        var hasRemoteRegistrationError = false
        var isBuildPushCapable = true
        var isNotificationCenterAvailable = true
        var isAutomatedTestProcess = false
        var isForegroundForPrompt: Bool?

        var refreshCount = 0
        var requestPromptCount = 0
        var silentRegisterCount = 0
        var syncedTokens: [(AccountSessionID, String)] = []

        var onBeforeRequestAuthorization: (@MainActor () async -> Void)?

        func makeDependencies() -> HCNotificationBootstrapDependencies {
            HCNotificationBootstrapDependencies(
                refreshAuthorizationStatus: { [weak self] in
                    guard let self else { return .unknown }
                    self.refreshCount += 1
                    return self.authorizationState
                },
                requestNotificationAuthorization: { [weak self] in
                    guard let self else { return false }
                    self.requestPromptCount += 1
                    if let hook = self.onBeforeRequestAuthorization {
                        await hook()
                    }
                    self.authorizationState = self.grantResult ? .authorized : .denied
                    return self.grantResult
                },
                registerForRemoteNotificationsSilently: { [weak self] in
                    self?.silentRegisterCount += 1
                    self?.hasRemoteRegistrationError = false
                },
                hasRemoteRegistrationError: { [weak self] in
                    self?.hasRemoteRegistrationError ?? false
                },
                deviceTokenHex: { [weak self] in
                    self?.deviceTokenHex
                },
                isBuildPushCapable: { [weak self] in
                    self?.isBuildPushCapable ?? false
                },
                isNotificationCenterAvailable: { [weak self] in
                    self?.isNotificationCenterAvailable ?? false
                },
                isAutomatedTestProcess: { [weak self] in
                    self?.isAutomatedTestProcess ?? true
                },
                isForegroundForPrompt: { [weak self] registry in
                    self?.isForegroundForPrompt ?? registry.hasActiveScene
                },
                syncTokenToServer: { [weak self] session, tokenHex in
                    self?.syncedTokens.append((session.id, tokenHex))
                    session.store.registeredAPNsToken = tokenHex
                }
            )
        }
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "io.happyclaw.flp501.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        return (defaults, suite)
    }

    private func makeEnvironment(
        defaults: UserDefaults,
        driver: MockDriver
    ) -> AppEnvironment {
        let transport = StubHTTPTransport { request in
            switch request.url?.path {
            case "/api/groups":
                return StubHTTPTransport.response(for: request, body: #"{"groups":[]}"#)
            case "/api/audio/transcribe/status":
                return StubHTTPTransport.response(for: request, body: #"{"configured":false}"#)
            default:
                return StubHTTPTransport.response(for: request, body: #"{}"#)
            }
        }
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.notificationBootstrap.dependenciesOverride = driver.makeDependencies()
        return env
    }

    @discardableResult
    private func activateLiveAccount(
        in env: AppEnvironment,
        username: String = "alex",
        userId: String = "u-1",
        role: String = "admin",
        badgeAuth: MockBadgeAuth = MockBadgeAuth()
    ) throws -> AccountSession {
        let url = try #require(URL(string: "https://chat.example.com"))
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: url.absoluteString,
            username: username
        ) { next in
            let store = next.store
            store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: "tok-\(userId)", enableResponseCache: false)
            store.currentUser = UserPublic(id: userId, username: username, role: role)
            store.connectionState = .connected(demo: false)
            store.badgeAuthorization = badgeAuth
        }
        return session
    }

    private func makeUnlockedAppLock(defaults: UserDefaults) -> AppLockCoordinator {
        AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
    }

    private func makeLockedAppLock(defaults: UserDefaults) async throws -> AppLockCoordinator {
        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let enabled = await lock.setEnabled(true)
        try #require(enabled)
        lock.lockIfEnabled()
        try #require(lock.isLocked)
        return lock
    }

    @Test("First login with .notDetermined prompts once, marks prompted before dialog completes, enables unset badge, and syncs token")
    func firstLoginNotDeterminedAutoPromptsOnceAndEnablesUnsetBadge() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.grantResult = true
        driver.deviceTokenHex = "aabbccdd00112233"
        driver.isForegroundForPrompt = true

        var promptedFlagDuringDialog = false
        driver.onBeforeRequestAuthorization = {
            promptedFlagDuringDialog = HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults)
        }

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let badgeAuth = MockBadgeAuth()
        let session = try activateLiveAccount(in: env, badgeAuth: badgeAuth)

        let firstTask = env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)
        await firstTask?.value

        #expect(promptedFlagDuringDialog)
        #expect(driver.requestPromptCount == 1)
        #expect(driver.silentRegisterCount == 1)
        #expect(HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))
        #expect(session.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == true)
        #expect(driver.syncedTokens.count == 1)
        #expect(driver.syncedTokens.first?.0 == session.id)
        #expect(driver.syncedTokens.first?.1 == "aabbccdd00112233")

        // A second bootstrap attempt after permission was already granted must never re-prompt or duplicate sync.
        let secondTask = env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)
        await secondTask?.value
        #expect(driver.requestPromptCount == 1)
        #expect(driver.silentRegisterCount == 1)
        #expect(driver.syncedTokens.count == 1)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Denied auto-prompt persists prompted marker, leaves badge disabled and unset, and never prompts again")
    func autoPromptDeniedMarksPromptedAndNeverRePromptsOrEnablesBadge() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.grantResult = false
        driver.isForegroundForPrompt = true

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let session = try activateLiveAccount(in: env)

        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(driver.requestPromptCount == 1)
        #expect(HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))
        #expect(!session.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == nil)
        #expect(driver.syncedTokens.isEmpty)

        // Even if authorization somehow remained .notDetermined or became .denied, never prompt a second time.
        driver.authorizationState = .notDetermined
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        driver.authorizationState = .denied
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(driver.requestPromptCount == 1)
        #expect(driver.silentRegisterCount == 0)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Already authorized silently registers and syncs without prompting, and never overrides explicit badge opt-out")
    func authorizedSilentlyRegistersSyncsTokenAndRespectsExplicitBadgeOptOut() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // User previously turned pending badge explicitly OFF.
        defaults.set(false, forKey: PersistenceDefaultsKeys.pendingBadgeEnabledKey)

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = "1122334455667788"
        driver.isForegroundForPrompt = false

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let session = try activateLiveAccount(in: env)

        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value

        #expect(driver.requestPromptCount == 0)
        #expect(driver.silentRegisterCount == 1)
        #expect(driver.syncedTokens.count == 1)
        #expect(driver.syncedTokens.first?.1 == "1122334455667788")
        #expect(!session.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == false)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Already authorized with unset badge preference auto-enables badge silently")
    func authorizedWithUnsetBadgeAutoEnablesBadgeSilently() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = "deadbeef01020304"

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let session = try activateLiveAccount(in: env)

        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value

        #expect(driver.requestPromptCount == 0)
        #expect(driver.silentRegisterCount == 1)
        #expect(session.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == true)
        #expect(driver.syncedTokens.count == 1)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Provisional authorization registers and syncs silently without prompting or forcing badge on")
    func provisionalSilentlyRegistersAndSyncsWithoutForcingBadge() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .provisional
        driver.deviceTokenHex = "00ff00ff11223344"

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let session = try activateLiveAccount(in: env)

        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value

        #expect(driver.requestPromptCount == 0)
        #expect(driver.silentRegisterCount == 1)
        #expect(driver.syncedTokens.count == 1)
        #expect(!session.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == nil)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Demo, automated test process, guest role, and incapable build always skip bootstrap")
    func demoAndAutomatedTestAndGuestAndIncapableBuildSkipBootstrap() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.isForegroundForPrompt = true

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)

        // 1. Demo session skips.
        let demoSession = env.enterDemoSession()
        #expect(env.scheduleNotificationBootstrapIfNeeded(for: demoSession, appLock: lock) == nil)
        #expect(driver.refreshCount == 0)
        #expect(driver.requestPromptCount == 0)

        // 2. Guest user skips.
        let guestSession = try activateLiveAccount(in: env, username: "guest", userId: "g-1", role: "guest")
        #expect(env.scheduleNotificationBootstrapIfNeeded(for: guestSession, appLock: lock) == nil)
        #expect(driver.refreshCount == 0)

        // 3. Automated test process skips.
        let realSession = try activateLiveAccount(in: env, username: "alex", userId: "u-1")
        driver.isAutomatedTestProcess = true
        #expect(env.scheduleNotificationBootstrapIfNeeded(for: realSession, appLock: lock) == nil)
        #expect(driver.refreshCount == 0)
        driver.isAutomatedTestProcess = false

        // 4. Non push-capable build skips.
        driver.isBuildPushCapable = false
        #expect(env.scheduleNotificationBootstrapIfNeeded(for: realSession, appLock: lock) == nil)
        driver.isBuildPushCapable = true

        // 5. Unavailable notification center skips.
        driver.isNotificationCenterAvailable = false
        #expect(env.scheduleNotificationBootstrapIfNeeded(for: realSession, appLock: lock) == nil)
        #expect(driver.requestPromptCount == 0)
        #expect(!HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))

        await realSession.closeAndWait(reason: .cancelled)
    }

    @Test("AppLock locked defers notification prompt until unlock, and sign-out while locked cancels pending observer")
    func appLockLockedDefersBootstrapUntilUnlockAndCleansUpOnSignOut() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.grantResult = true
        driver.deviceTokenHex = "0000111122223333"
        driver.isForegroundForPrompt = true

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = try await makeLockedAppLock(defaults: defaults)
        let session = try activateLiveAccount(in: env)

        // While locked, no prompt fires and hasAutoPrompted remains false.
        let taskWhileLocked = env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)
        #expect(taskWhileLocked == nil)
        #expect(driver.requestPromptCount == 0)
        #expect(!HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))
        #expect(env.notificationBootstrap.unlockObservation?.sessionID == session.id)

        // Unlocking triggers the deferred notification bootstrap automatically.
        await lock.unlock()
        #expect(!lock.isLocked)
        await env.notificationBootstrap.inFlightTask?.value

        #expect(driver.requestPromptCount == 1)
        #expect(session.store.pendingBadgeEnabled)
        #expect(driver.syncedTokens.count == 1)
        #expect(env.notificationBootstrap.unlockObservation == nil)

        // Verify observer cleanup when closing session while locked.
        let suite2 = "io.happyclaw.flp501.lockcancel.\(UUID().uuidString)"
        let defaults2 = try #require(TestDefaults.suite(named: suite2))
        defer { defaults2.removePersistentDomain(forName: suite2) }

        let driver2 = MockDriver()
        driver2.authorizationState = .notDetermined
        driver2.isForegroundForPrompt = true
        let env2 = makeEnvironment(defaults: defaults2, driver: driver2)
        let lock2 = try await makeLockedAppLock(defaults: defaults2)
        let session2 = try activateLiveAccount(in: env2, username: "bob", userId: "u-2")

        _ = env2.scheduleNotificationBootstrapIfNeeded(for: session2, appLock: lock2)
        #expect(env2.notificationBootstrap.unlockObservation?.sessionID == session2.id)

        await env2.closeCurrentSession(reason: .cancelled)?.value
        #expect(env2.notificationBootstrap.unlockObservation == nil)

        await lock2.unlock()
        #expect(driver2.requestPromptCount == 0)
        #expect(driver2.refreshCount == 0)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Inactive or background launch defers auto-prompt until a scene becomes active")
    func inactiveLaunchDefersPromptUntilSceneBecomesActive() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.grantResult = true
        // Use real SceneRegistry.hasActiveScene check.
        driver.isForegroundForPrompt = nil

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let session = try activateLiveAccount(in: env)

        // No active scene yet: defers without marking hasAutoPrompted.
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(driver.requestPromptCount == 0)
        #expect(!HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))
        #expect(env.notificationBootstrap.deferredForActiveSceneSessionID == session.id)

        // Main window becomes active -> deferred bootstrap runs automatically.
        let scene = env.makeSceneSession(isMainWindow: true)
        env.handleScenePhaseChange(scene: scene, phase: .active)
        await env.notificationBootstrap.inFlightTask?.value

        #expect(driver.requestPromptCount == 1)
        #expect(HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))
        #expect(session.store.pendingBadgeEnabled)
        #expect(env.notificationBootstrap.deferredForActiveSceneSessionID == nil)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Switching accounts mid-prompt cancels old account and never leaks tokens across accounts")
    func accountSwitchMidPromptCancelsOldSessionAndPreventsCrossAccountTokenLeak() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let gate = AsyncStream.makeStream(of: Void.self)
        let enteredPrompt = AsyncStream.makeStream(of: Void.self)

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.grantResult = true
        driver.deviceTokenHex = "cafebabe00112233"
        driver.isForegroundForPrompt = true
        driver.onBeforeRequestAuthorization = {
            enteredPrompt.continuation.yield(())
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
        }

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let sessionA = try activateLiveAccount(in: env, username: "alice", userId: "u-a")

        let taskA = env.scheduleNotificationBootstrapIfNeeded(for: sessionA, appLock: lock)
        var enteredIter = enteredPrompt.stream.makeAsyncIterator()
        _ = await enteredIter.next()

        // Switch from Account A to Account B while Account A's prompt is still suspended.
        driver.onBeforeRequestAuthorization = nil
        let sessionB = try activateLiveAccount(in: env, username: "bob", userId: "u-b")
        // Release Account A's suspended prompt closure (returns granted=true after A is closed).
        gate.continuation.yield(())
        await taskA?.value

        // Account A must NEVER call platform registration, receive token sync, or mutate badge after close.
        #expect(sessionA.isClosed)
        #expect(driver.silentRegisterCount == 0)
        #expect(!sessionA.store.pendingBadgeEnabled)
        #expect(sessionA.store.registeredAPNsToken == nil)
        #expect(!driver.syncedTokens.contains(where: { $0.0 == sessionA.id }))

        // Account B now runs with authorized state -> silently registers and syncs strictly to B.
        driver.authorizationState = .authorized
        await env.scheduleNotificationBootstrapIfNeeded(for: sessionB, appLock: lock)?.value
        #expect(driver.silentRegisterCount == 1)
        #expect(sessionB.store.pendingBadgeEnabled)
        #expect(sessionB.store.registeredAPNsToken == "cafebabe00112233")
        #expect(driver.syncedTokens.map(\.0) == [sessionB.id])

        await sessionB.closeAndWait(reason: .cancelled)
    }

    @Test("Delayed APNs device token callbacks from a closed session are fenced against guest and unregistered replacement sessions")
    func delayedAPNsTokenCallbackIsFencedAcrossSessionCloseAndGuestSwitch() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = nil

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let sessionA = try activateLiveAccount(in: env, username: "alice", userId: "u-a")

        // Account A initiates silent registration (OS token callback has not arrived yet).
        await env.scheduleNotificationBootstrapIfNeeded(for: sessionA, appLock: lock)?.value
        #expect(driver.silentRegisterCount == 1)
        #expect(driver.syncedTokens.isEmpty)

        // Switch to a guest account before the delayed OS APNs callback arrives.
        let guestSession = try activateLiveAccount(in: env, username: "guest", userId: "g-1", role: "guest")
        await env.handleReceivedAPNsDeviceToken("delayed-token-from-a")
        #expect(driver.syncedTokens.isEmpty)
        #expect(guestSession.store.registeredAPNsToken == nil)

        // Switch to real Account B, still before B initiates its own eligible registration.
        let sessionB = try activateLiveAccount(in: env, username: "bob", userId: "u-b")
        await env.handleReceivedAPNsDeviceToken("delayed-token-from-a")
        #expect(driver.syncedTokens.isEmpty)
        #expect(sessionB.store.registeredAPNsToken == nil)

        // Once Account B runs its own eligible bootstrap (or manual registration), callbacks sync to B.
        driver.deviceTokenHex = "delayed-token-from-a"
        await env.scheduleNotificationBootstrapIfNeeded(for: sessionB, appLock: lock)?.value
        #expect(driver.syncedTokens.count == 1)
        #expect(driver.syncedTokens.first?.0 == sessionB.id)
        #expect(sessionB.store.registeredAPNsToken == "delayed-token-from-a")

        // A later rotated OS token while B remains active syncs cleanly to B.
        await env.handleReceivedAPNsDeviceToken("rotated-token-b")
        #expect(driver.syncedTokens.count == 2)
        #expect(driver.syncedTokens.last?.0 == sessionB.id)
        #expect(driver.syncedTokens.last?.1 == "rotated-token-b")

        await sessionB.closeAndWait(reason: .cancelled)
    }

    @Test("Automatic badge opt-in enforces guest, demo, build capability, test-process, and AppLock guards")
    func autoEnablePendingBadgeEnforcesAllBootstrapEligibilityGuards() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (lockedDefaults, lockedSuite) = try makeDefaults()
        defer { lockedDefaults.removePersistentDomain(forName: lockedSuite) }

        let driver = MockDriver()
        let env = makeEnvironment(defaults: defaults, driver: driver)
        let unlocked = makeUnlockedAppLock(defaults: defaults)
        let locked = try await makeLockedAppLock(defaults: lockedDefaults)

        // 1. Guest session must never auto-enable shared badge preference.
        let guest = try activateLiveAccount(in: env, username: "guest", userId: "g-1", role: "guest")
        #expect(!env.autoEnablePendingBadgeIfUnset(for: guest, authorizationState: .authorized, appLock: unlocked))
        #expect(!guest.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == nil)

        // 2. Demo session must never auto-enable shared badge preference.
        let demo = env.enterDemoSession()
        #expect(!env.autoEnablePendingBadgeIfUnset(for: demo, authorizationState: .authorized, appLock: unlocked))
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == nil)

        // 3. Real session fails closed on incapable build, automated test process, and locked AppLock.
        let real = try activateLiveAccount(in: env, username: "alex", userId: "u-1")
        driver.isBuildPushCapable = false
        #expect(!env.autoEnablePendingBadgeIfUnset(for: real, authorizationState: .authorized, appLock: unlocked))
        driver.isBuildPushCapable = true

        driver.isAutomatedTestProcess = true
        #expect(!env.autoEnablePendingBadgeIfUnset(for: real, authorizationState: .authorized, appLock: unlocked))
        driver.isAutomatedTestProcess = false

        #expect(!env.autoEnablePendingBadgeIfUnset(for: real, authorizationState: .authorized, appLock: locked))
        #expect(!real.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == nil)

        // 4. Eligible unlocked real session succeeds and sets preference to true.
        #expect(env.autoEnablePendingBadgeIfUnset(for: real, authorizationState: .authorized, appLock: unlocked))
        #expect(real.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == true)

        await real.closeAndWait(reason: .cancelled)
    }

    @Test("Returning from background after enabling notifications in System Settings silently registers and enables badge")
    func foregroundResumeAfterSystemSettingsEnableRegistersAndEnablesBadge() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .denied
        driver.deviceTokenHex = "9988776655443322"

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        _ = env.installAppLockSecurityBridge(appLock: lock)
        let session = try activateLiveAccount(in: env)
        let scene = env.makeSceneSession(isMainWindow: true)
        env.handleScenePhaseChange(scene: scene, phase: .active)

        // Initial bootstrap while denied -> skips cleanly.
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(driver.requestPromptCount == 0)
        #expect(driver.silentRegisterCount == 0)
        #expect(!session.store.pendingBadgeEnabled)

        // User backgrounds app to System Settings, grants notifications, then returns to foreground.
        env.handleScenePhaseChange(scene: scene, phase: .background)
        driver.authorizationState = .authorized
        env.handleScenePhaseChange(scene: scene, phase: .active)
        await env.notificationBootstrap.inFlightTask?.value

        #expect(driver.requestPromptCount == 0)
        #expect(driver.silentRegisterCount == 1)
        #expect(session.store.pendingBadgeEnabled)
        #expect(driver.syncedTokens.count == 1)

        // A second background/foreground cycle with token already synced must not duplicate sync or register.
        env.handleScenePhaseChange(scene: scene, phase: .background)
        env.handleScenePhaseChange(scene: scene, phase: .active)
        await env.notificationBootstrap.inFlightTask?.value
        #expect(driver.silentRegisterCount == 1)
        #expect(driver.syncedTokens.count == 1)

        env.uninstallAppLockSecurityBridge()
        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Interactive commitAuthenticatedSession triggers automatic notification bootstrap through AccountSession")
    func interactiveCommitAuthenticatedSessionTriggersNotificationBootstrap() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.grantResult = true
        driver.deviceTokenHex = "0102030405060708"
        driver.isForegroundForPrompt = true

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        _ = env.installAppLockSecurityBridge(appLock: lock)

        let url = try #require(URL(string: "https://login.example.com"))
        let client = env.activeStore.makeAPIClient(baseURL: url, sessionToken: "session-token", enableResponseCache: false)
        let user = UserPublic(id: "u-login", username: "sam", role: "admin")

        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "session-token")
        #expect(committed)
        await env.notificationBootstrap.inFlightTask?.value

        let session = try #require(env.currentSession)
        #expect(driver.requestPromptCount == 1)
        #expect(HCNotificationAutoPromptPolicy.hasAutoPrompted(in: defaults))
        #expect(session.store.pendingBadgeEnabled)
        #expect(session.store.registeredAPNsToken == "0102030405060708")
        #expect(driver.syncedTokens.count == 1)

        env.uninstallAppLockSecurityBridge()
        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Cached APNs token sync requires registration ownership and is fenced across session close and guest switches")
    func cachedAPNsTokenDuringRefreshWorkspacesIsFencedAcrossSessionCloseAndGuestSwitch() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-flp501-cache-fence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Use an isolated APNsPushCenter instance so tests never mutate process-global shared state.
        let isolatedPushCenter = APNsPushCenter(userDefaults: defaults)

        let registerCalls = LockedBox<[(String, String)]>([])
        let transport = StubHTTPTransport { request in
            switch request.url?.path {
            case "/api/groups":
                return StubHTTPTransport.response(for: request, body: #"{"groups":[]}"#)
            case "/api/push/apns/register":
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                registerCalls.withLock { $0.append((auth, body)) }
                return StubHTTPTransport.response(for: request, body: #"{"success":true,"configured":true,"mode":"direct"}"#)
            case "/api/push/apns/preferences":
                return StubHTTPTransport.response(for: request, body: #"{"ok":true}"#)
            default:
                return StubHTTPTransport.response(for: request, body: #"{}"#)
            }
        }

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = nil
        var deps = driver.makeDependencies()
        // Exercise the REAL LiveActivityController.syncToken path on syncTokenToServer.
        deps.syncTokenToServer = { session, tokenHex in
            await session.store.syncAPNsTokenToServer(tokenHex)
        }

        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: tempDir,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.notificationBootstrap.dependenciesOverride = deps
        let lock = makeUnlockedAppLock(defaults: defaults)

        // 0. Before any session claims registration ownership (even with a cached token),
        //    cached-token sync MUST NOT upload.
        isolatedPushCenter.handleRegisteredDeviceToken(Data([0xde, 0xad, 0xbe, 0xef]))
        let cachedHex = try #require(isolatedPushCenter.deviceTokenHex)
        #expect(cachedHex == "deadbeef")
        let sessionA = try activateLiveAccount(in: env, username: "alice", userId: "u-a")
        sessionA.store.sharedData.pushController = testPushController(sessionA.store, directory: tempDir)
        await sessionA.store.syncAPNsTokenToServer(cachedHex)
        #expect(registerCalls.value.isEmpty)
        #expect(sessionA.store.registeredAPNsToken == nil)

        // 1. Account A initiates silent registration (OS callback still in flight).
        await env.scheduleNotificationBootstrapIfNeeded(for: sessionA, appLock: lock)?.value
        #expect(driver.silentRegisterCount == 1)
        #expect(registerCalls.value.isEmpty)

        // 2. Switch to a persistent guest session; delayed OS callback caches token in push center.
        let guestSession = try activateLiveAccount(in: env, username: "guest", userId: "g-1", role: "guest")
        guestSession.store.sharedData.pushController = testPushController(guestSession.store, directory: tempDir)
        isolatedPushCenter.handleRegisteredDeviceToken(Data([0xde, 0xad, 0xbe, 0xef]))
        await env.handleReceivedAPNsDeviceToken(cachedHex)

        // Both guest role and ownership fence MUST block cached-token uploads via syncAPNsTokenToServer.
        await guestSession.store.syncAPNsTokenToServer(cachedHex)
        #expect(registerCalls.value.isEmpty)
        #expect(guestSession.store.registeredAPNsToken == nil)

        // 3. Switch to real Account B before B runs its own eligible bootstrap: cached sync MUST still be fenced.
        let sessionB = try activateLiveAccount(in: env, username: "bob", userId: "u-b")
        sessionB.store.sharedData.pushController = testPushController(sessionB.store, directory: tempDir)
        await sessionB.store.syncAPNsTokenToServer(cachedHex)
        #expect(registerCalls.value.isEmpty)
        #expect(sessionB.store.registeredAPNsToken == nil)

        // 4. Once Account B completes its own eligible notification bootstrap, cached token syncs strictly to B.
        driver.deviceTokenHex = cachedHex
        await env.scheduleNotificationBootstrapIfNeeded(for: sessionB, appLock: lock)?.value
        #expect(registerCalls.value.count == 1)
        #expect(registerCalls.value.first?.0 == "Bearer tok-u-b")
        #expect(registerCalls.value.first?.1.contains("deadbeef") == true)
        #expect(sessionB.store.registeredAPNsToken == "deadbeef")

        await sessionB.closeAndWait(reason: .cancelled)
    }

    @Test("AppLock engaging mid-authorization defers APNs registration, badge auto-enable, and token sync until unlock")
    func appLockEngagingMidAuthorizationDefersRegistrationAndBadgeUntilUnlock() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let enabled = await lock.setEnabled(true)
        try #require(enabled)
        #expect(!lock.isLocked)

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.grantResult = true
        driver.deviceTokenHex = "0000444455556666"
        driver.isForegroundForPrompt = true
        driver.onBeforeRequestAuthorization = {
            // Simulate AppLock engaging while the system notification sheet is on screen.
            lock.lockIfEnabled()
        }

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let session = try activateLiveAccount(in: env)

        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value

        // Authorization completed with granted=true while locked, so registration/sync/badge MUST defer until unlock.
        #expect(driver.requestPromptCount == 1)
        #expect(driver.silentRegisterCount == 0)
        #expect(driver.syncedTokens.isEmpty)
        #expect(!session.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == nil)
        #expect(env.notificationBootstrap.unlockObservation?.sessionID == session.id)

        // Unlocking resumes deferred bootstrap silently (.authorized) -> registers, enables badge, and syncs token.
        driver.onBeforeRequestAuthorization = nil
        await lock.unlock()
        #expect(!lock.isLocked)
        await env.notificationBootstrap.inFlightTask?.value

        #expect(driver.requestPromptCount == 1)
        #expect(driver.silentRegisterCount == 1)
        #expect(session.store.pendingBadgeEnabled)
        #expect(HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults) == true)
        #expect(driver.syncedTokens.count == 1)
        #expect(driver.syncedTokens.first?.0 == session.id)
        #expect(driver.syncedTokens.first?.1 == "0000444455556666")

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Silent bootstrap distinguishes server sync retry from OS APNs registration retry when a cached token exists")
    func failedSilentRegistrationWithCachedTokenRetriesOnNextBootstrap() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = "1111222233334444"

        var shouldFailSync = true
        var deps = driver.makeDependencies()
        deps.syncTokenToServer = { [weak driver] session, tokenHex in
            driver?.syncedTokens.append((session.id, tokenHex))
            if !shouldFailSync {
                session.store.registeredAPNsToken = tokenHex
            }
        }

        let env = makeEnvironment(defaults: defaults, driver: driver)
        env.notificationBootstrap.dependenciesOverride = deps
        let lock = makeUnlockedAppLock(defaults: defaults)
        let session = try activateLiveAccount(in: env)

        // 1. Initial attempt: OS registration runs once, server upload fails.
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(driver.silentRegisterCount == 1)
        #expect(driver.syncedTokens.count == 1)
        #expect(session.store.registeredAPNsToken == nil)

        // 2. Server upload retry when OS registration did NOT fail: retries server upload without
        //    re-invoking OS registerForRemoteNotifications().
        shouldFailSync = false
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(driver.silentRegisterCount == 1)
        #expect(driver.syncedTokens.count == 2)
        #expect(session.store.registeredAPNsToken == "1111222233334444")

        // 3. If a subsequent OS APNs registration error is recorded while cached token exists,
        //    next bootstrap retries OS registration cleanly.
        driver.hasRemoteRegistrationError = true
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(driver.silentRegisterCount == 2)
        #expect(!driver.hasRemoteRegistrationError)
        #expect(driver.syncedTokens.count == 2)

        // 4. Steady state once both OS registration and server sync succeeded: no redundant calls.
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(driver.silentRegisterCount == 2)
        #expect(driver.syncedTokens.count == 2)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Revoking notification permission clears registration ownership and blocks subsequent APNs token uploads")
    func revokingNotificationPermissionClearsRegistrationOwnershipAndBlocksSubsequentTokenUploads() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = "2222333344445555"

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        _ = env.installAppLockSecurityBridge(appLock: lock)
        let session = try activateLiveAccount(in: env)
        let scene = env.makeSceneSession(isMainWindow: true)
        env.handleScenePhaseChange(scene: scene, phase: .active)

        // 1. Authorized bootstrap claims registration ownership and syncs token.
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(env.notificationBootstrap.registrationOwnership?.sessionID == session.id)
        #expect(env.allowsAPNsTokenSync(for: session))
        #expect(driver.syncedTokens.count == 1)

        // 2. User backgrounds app, revokes Notifications in System Settings (.denied), and returns.
        env.handleScenePhaseChange(scene: scene, phase: .background)
        driver.authorizationState = .denied
        env.handleScenePhaseChange(scene: scene, phase: .active)
        await env.notificationBootstrap.inFlightTask?.value

        // Ownership and silent-registration state MUST be cleared, blocking delayed/cached uploads.
        #expect(env.notificationBootstrap.registrationOwnership == nil)
        #expect(env.notificationBootstrap.silentlyRegisteredSessionID == nil)
        #expect(!env.allowsAPNsTokenSync(for: session))
        await env.handleReceivedAPNsDeviceToken("3333444455556666")
        #expect(driver.syncedTokens.count == 1)

        // 3. If user later re-enables Notifications in System Settings (.authorized), returning
        //    re-registers and resumes token synchronization cleanly.
        env.handleScenePhaseChange(scene: scene, phase: .background)
        driver.authorizationState = .authorized
        driver.deviceTokenHex = "3333444455556666"
        env.handleScenePhaseChange(scene: scene, phase: .active)
        await env.notificationBootstrap.inFlightTask?.value

        #expect(env.notificationBootstrap.registrationOwnership?.sessionID == session.id)
        #expect(driver.silentRegisterCount == 2)
        #expect(driver.syncedTokens.count == 2)
        #expect(driver.syncedTokens.last?.1 == "3333444455556666")

        env.uninstallAppLockSecurityBridge()
        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Queued LiveActivityController APNs registration retries recheck ownership and drop revoked tokens")
    func pendingRegistrationRetryRechecksOwnershipAndDropsRevokedToken() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-flp501-retry-fence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let registerAttempts = LockedBox(0)
        let shouldFailFirst = LockedBox(true)
        let transport = StubHTTPTransport { request in
            switch request.url?.path {
            case "/api/push/apns/register":
                registerAttempts.withLock { $0 += 1 }
                if shouldFailFirst.value {
                    return StubHTTPTransport.response(for: request, status: 500, body: #"{"success":false}"#)
                }
                return StubHTTPTransport.response(for: request, body: #"{"success":true,"configured":true,"mode":"direct"}"#)
            case "/api/push/apns/preferences":
                return StubHTTPTransport.response(for: request, body: #"{"ok":true}"#)
            default:
                return StubHTTPTransport.response(for: request, body: #"{}"#)
            }
        }

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = "0000111100002222"
        var deps = driver.makeDependencies()
        deps.syncTokenToServer = { session, tokenHex in
            await session.store.syncAPNsTokenToServer(tokenHex)
        }

        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: tempDir,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.notificationBootstrap.dependenciesOverride = deps
        let lock = makeUnlockedAppLock(defaults: defaults)
        _ = env.installAppLockSecurityBridge(appLock: lock)

        let session = try activateLiveAccount(in: env, username: "alice", userId: "u-a")
        let controller = testPushController(session.store, directory: tempDir)
        session.store.sharedData.pushController = controller

        // 1. Authorized bootstrap queues pendingRegistrationToken, and the initial /register fails (500).
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(registerAttempts.value == 1)
        #expect(session.store.registeredAPNsToken == nil)

        // 2. Notification permission is revoked before LiveActivityController retries on resume/startAndReconcile.
        shouldFailFirst.withLock { $0 = false }
        driver.authorizationState = .denied
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(env.notificationBootstrap.registrationOwnership == nil)

        // 3. Reconciling LiveActivityController MUST NOT retry the stale pendingRegistrationToken.
        await controller.startAndReconcile()
        #expect(registerAttempts.value == 1)
        #expect(session.store.registeredAPNsToken == nil)

        env.uninstallAppLockSecurityBridge()
        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Manual APNs authorization claims ownership only after grant and revokes ownership on denial")
    func manualAPNsAuthorizationClaimsOwnershipOnlyOnGrantAndRevokesOnDenial() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let driver = MockDriver()
        driver.authorizationState = .notDetermined
        driver.grantResult = false
        driver.deviceTokenHex = "0000333300004444"

        let env = makeEnvironment(defaults: defaults, driver: driver)
        let lock = makeUnlockedAppLock(defaults: defaults)
        let session = try activateLiveAccount(in: env)

        var ownershipDuringRequest: AccountSessionID?
        driver.onBeforeRequestAuthorization = {
            ownershipDuringRequest = env.notificationBootstrap.registrationOwnership?.sessionID
        }

        // 1. Denied manual request must NEVER grant ownership before or after the sheet.
        let deniedResult = await env.enableManualAPNsPushNotifications(for: session, appLock: lock)
        #expect(!deniedResult)
        #expect(ownershipDuringRequest == nil)
        #expect(env.notificationBootstrap.registrationOwnership == nil)
        #expect(driver.silentRegisterCount == 0)
        #expect(driver.syncedTokens.isEmpty)
        #expect(!session.store.pendingBadgeEnabled)

        // 2. Granted manual request claims ownership only AFTER authorization succeeds, registers, enables badge, and syncs.
        driver.authorizationState = .notDetermined
        driver.grantResult = true
        let grantedResult = await env.enableManualAPNsPushNotifications(for: session, appLock: lock)
        #expect(grantedResult)
        #expect(ownershipDuringRequest == nil)
        #expect(env.notificationBootstrap.registrationOwnership?.sessionID == session.id)
        #expect(driver.silentRegisterCount == 1)
        #expect(driver.syncedTokens.count == 1)
        #expect(session.store.pendingBadgeEnabled)

        // 3. If authorization is later denied when the user taps resync, prior ownership is revoked cleanly.
        driver.onBeforeRequestAuthorization = nil
        driver.grantResult = false
        let revokedResult = await env.enableManualAPNsPushNotifications(for: session, appLock: lock)
        #expect(!revokedResult)
        #expect(env.notificationBootstrap.registrationOwnership == nil)
        #expect(driver.syncedTokens.count == 1)

        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Foreground resume during an in-flight bootstrap triggers a deferred revocation recheck instead of dropping it")
    func foregroundResumeDuringInFlightBootstrapRunsDeferredRevocationRecheck() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let enteredSync = AsyncStream.makeStream(of: Void.self)
        let releaseSync = AsyncStream.makeStream(of: Void.self)

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = "0000555500006666"
        var deps = driver.makeDependencies()
        deps.syncTokenToServer = { [weak driver] session, tokenHex in
            driver?.syncedTokens.append((session.id, tokenHex))
            enteredSync.continuation.yield(())
            var iter = releaseSync.stream.makeAsyncIterator()
            _ = await iter.next()
            session.store.registeredAPNsToken = tokenHex
        }

        let env = makeEnvironment(defaults: defaults, driver: driver)
        env.notificationBootstrap.dependenciesOverride = deps
        let lock = makeUnlockedAppLock(defaults: defaults)
        _ = env.installAppLockSecurityBridge(appLock: lock)
        let session = try activateLiveAccount(in: env)
        let scene = env.makeSceneSession(isMainWindow: true)
        env.handleScenePhaseChange(scene: scene, phase: .active)

        // 1. Start initial bootstrap; it pauses inside syncTokenToServer after claiming ownership.
        let initialTask = env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)
        var enteredIter = enteredSync.stream.makeAsyncIterator()
        _ = await enteredIter.next()
        #expect(env.notificationBootstrap.registrationOwnership?.sessionID == session.id)

        // 2. While syncTokenToServer is in flight, user backgrounds app, revokes Notifications, and returns.
        env.handleScenePhaseChange(scene: scene, phase: .background)
        driver.authorizationState = .denied
        env.handleScenePhaseChange(scene: scene, phase: .active)
        #expect(env.notificationBootstrap.pendingRecheckSessionID == session.id)

        // 3. Releasing the in-flight sync triggers the queued revocation recheck automatically.
        releaseSync.continuation.yield(())
        await initialTask?.value

        #expect(driver.refreshCount == 2)
        #expect(env.notificationBootstrap.pendingRecheckSessionID == nil)
        #expect(env.notificationBootstrap.registrationOwnership == nil)
        #expect(env.notificationBootstrap.silentlyRegisteredSessionID == nil)
        #expect(!env.allowsAPNsTokenSync(for: session, appLock: lock))

        env.uninstallAppLockSecurityBridge()
        await session.closeAndWait(reason: .cancelled)
    }

    @Test("Re-locking App Lock pauses cached and callback APNs uploads until unlock")
    func reLockingAppPausesCachedAndCallbackAPNsUploadsUntilUnlock() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let enabled = await lock.setEnabled(true)
        try #require(enabled)
        #expect(!lock.isLocked)

        let driver = MockDriver()
        driver.authorizationState = .authorized
        driver.deviceTokenHex = "0000777700008888"

        let env = makeEnvironment(defaults: defaults, driver: driver)
        _ = env.installAppLockSecurityBridge(appLock: lock)
        let session = try activateLiveAccount(in: env)

        // 1. Initial unlocked bootstrap claims ownership and syncs the first token.
        await env.scheduleNotificationBootstrapIfNeeded(for: session, appLock: lock)?.value
        #expect(env.notificationBootstrap.registrationOwnership?.sessionID == session.id)
        #expect(driver.syncedTokens.count == 1)

        // 2. App Lock re-engages: both allowsAPNsTokenSync and async token callbacks MUST pause uploads.
        lock.lockIfEnabled()
        #expect(lock.isLocked)
        #expect(!env.allowsAPNsTokenSync(for: session, appLock: lock))

        driver.deviceTokenHex = "000099990000aaaa"
        await env.handleReceivedAPNsDeviceToken("000099990000aaaa", appLock: lock)
        #expect(driver.syncedTokens.count == 1)
        #expect(env.notificationBootstrap.unlockObservation?.sessionID == session.id)

        // 3. Unlocking resumes deferred bootstrap and uploads the rotated cached token cleanly.
        await lock.unlock()
        #expect(!lock.isLocked)
        await env.notificationBootstrap.inFlightTask?.value
        #expect(driver.syncedTokens.count == 2)
        #expect(driver.syncedTokens.last?.0 == session.id)
        #expect(driver.syncedTokens.last?.1 == "000099990000aaaa")

        env.uninstallAppLockSecurityBridge()
        await session.closeAndWait(reason: .cancelled)
    }
}
