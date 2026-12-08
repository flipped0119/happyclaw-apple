import Foundation
import HappyClawCore
import HappyClawKit
import Testing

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

private final class TestExtensionCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    var unprotected: ServerCredentials?
    var protected: ServerCredentials?
    var requiredContextID: ObjectIdentifier?
    var protectedReadCount = 0
    var unprotectedReadCount = 0

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { unprotected = credentials }
    }

    func save(_ credentials: ServerCredentials, synchronizable: Bool, requireUserPresence: Bool) throws {
        lock.withLock {
            if requireUserPresence {
                protected = credentials
                unprotected = nil
            } else {
                unprotected = credentials
                protected = nil
            }
        }
    }

    func load() -> ServerCredentials? {
        load(authenticationContext: nil)
    }

    func load(authenticationContext: AnyObject?) -> ServerCredentials? {
        loadProtected(authenticationContext: authenticationContext) ?? loadUnprotected()
    }

    func loadUnprotected() -> ServerCredentials? {
        lock.withLock {
            unprotectedReadCount += 1
            return unprotected
        }
    }

    func loadProtected(authenticationContext: AnyObject?) -> ServerCredentials? {
        lock.withLock {
            protectedReadCount += 1
            guard let protected else { return nil }
            if let requiredContextID {
                guard let ctx = authenticationContext, ObjectIdentifier(ctx) == requiredContextID else {
                    return nil
                }
            }
            return protected
        }
    }

    var hasProtectedCredentials: Bool {
        lock.withLock { protected != nil }
    }

    func clear() {
        lock.withLock {
            unprotected = nil
            protected = nil
        }
    }

    func clearUnprotectedCredentials() {
        lock.withLock { unprotected = nil }
    }
}

private final class DummyLAContext: Sendable {}

private final class AuthCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

struct ShareExtensionLockGateTests {
    private let sampleCredentials = ServerCredentials(
        serverURL: "https://claw.example.com",
        username: "alice",
        sessionToken: "ext-token-123"
    )

    @Test("5.1: Lock disabled authorizes directly without prompting authentication")
    func shareGateAllowsWithoutAuthWhenLockDisabled() async {
        let lockStore = InMemoryAppLockStateStore(initialState: HCAppLockState(enabled: false, delaySeconds: 0, lastActiveAt: nil))
        let credStore = TestExtensionCredentialStore()
        credStore.unprotected = sampleCredentials
        let authCalls = AuthCallCounter()

        let gate = HCShareExtensionLockGate(
            lockStateStore: lockStore,
            credentialStore: credStore,
            authenticator: { _ in
                authCalls.increment()
                return .failed
            }
        )

        #expect(HCShareExtensionLockGate.evaluateDecision(keychainLockState: lockStore.load(), snapshotLockState: nil, at: Date()) == .allowWithoutAuth)
        let outcome = await gate.authorize()
        #expect(outcome == .authorized(sampleCredentials))
        #expect(authCalls.value == 0)
    }

    @Test("5.1: Within grace period allows unprotected copy, or authenticates on demand once plaintext is cleared")
    func shareGateGracePeriodDecisionAndProtectedRead() async {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let lockStore = InMemoryAppLockStateStore(
            initialState: HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: base)
        )

        #expect(
            HCShareExtensionLockGate.evaluateDecision(
                keychainLockState: lockStore.load(),
                snapshotLockState: nil,
                at: base.addingTimeInterval(30)
            ) == .allowWithoutAuth
        )

        // When App Lock has already cleared plaintext extension credentials and only the userPresence-protected
        // item remains, Share Extension still requires authentication to read the protected token.
        let credStore = TestExtensionCredentialStore()
        let authCtx = DummyLAContext()
        credStore.protected = sampleCredentials
        credStore.requiredContextID = ObjectIdentifier(authCtx)
        let authCalls = AuthCallCounter()

        let gate = HCShareExtensionLockGate(
            lockStateStore: lockStore,
            credentialStore: credStore,
            authenticator: { _ in
                authCalls.increment()
                return .succeeded(HCAuthContextBox(authCtx))
            },
            now: { base.addingTimeInterval(30) }
        )

        let outcome = await gate.authorize()
        #expect(outcome == .authorized(sampleCredentials))
        #expect(authCalls.value == 1)
    }

    @Test("5.1: Grace elapsed requires authentication before any network call; failure or cancel drops share with unlock prompt")
    func shareGateBlocksNetworkBeforeAuthAndFailsClosedOnFailureOrCancel() async {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let lockStore = InMemoryAppLockStateStore(
            initialState: HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: base)
        )
        let credStore = TestExtensionCredentialStore()
        credStore.protected = sampleCredentials

        #expect(
            HCShareExtensionLockGate.evaluateDecision(
                keychainLockState: lockStore.load(),
                snapshotLockState: nil,
                at: base.addingTimeInterval(61)
            ) == .requireAuthentication
        )

        for authResult in [HCShareAuthOutcome.failed, .cancelled, .unavailable] {
            let authCalls = AuthCallCounter()
            var networkCalls = 0
            var persistedPayload: String?

            let gate = HCShareExtensionLockGate(
                lockStateStore: lockStore,
                credentialStore: credStore,
                authenticator: { _ in
                    authCalls.increment()
                    return authResult
                },
                now: { base.addingTimeInterval(61) }
            )

            let outcome = await gate.authorize()
            if case .authorized = outcome {
                networkCalls += 1
                persistedPayload = "should-not-happen"
            }

            #expect(outcome == .locked(message: "请先解锁 HappyClaw"))
            #expect(authCalls.value == 1)
            #expect(networkCalls == 0)
            #expect(persistedPayload == nil)
            // Credential store was never read for protected token when authentication failed.
            #expect(credStore.protectedReadCount == 0)
        }
    }

    @Test("5.1: Grace elapsed authorizes protected credentials only after local authentication succeeds")
    func shareGateAuthorizesAfterAuthPasses() async {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let lockStore = InMemoryAppLockStateStore(
            initialState: HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: base)
        )
        let credStore = TestExtensionCredentialStore()
        let authCtx = DummyLAContext()
        credStore.protected = sampleCredentials
        credStore.requiredContextID = ObjectIdentifier(authCtx)

        let authCalls = AuthCallCounter()
        let networkCallsBeforeAuth = AuthCallCounter()
        var networkCallsAfterAuth = 0

        let gate = HCShareExtensionLockGate(
            lockStateStore: lockStore,
            credentialStore: credStore,
            authenticator: { _ in
                #expect(networkCallsBeforeAuth.value == 0)
                authCalls.increment()
                return .succeeded(HCAuthContextBox(authCtx))
            },
            now: { base.addingTimeInterval(5) }
        )

        let outcome = await gate.authorize()
        if case let .authorized(creds) = outcome {
            #expect(creds == sampleCredentials)
            networkCallsAfterAuth += 1
        } else {
            Issue.record("Expected authorized outcome, got \(outcome)")
        }
        #expect(authCalls.value == 1)
        #expect(networkCallsAfterAuth == 1)
        #expect(networkCallsBeforeAuth.value == 0)
    }

    @Test("5.1: Snapshot lock state and clock rollback fail closed even when Keychain lock item is absent")
    func shareGateFailsClosedOnSnapshotLockOrClockRollback() async {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let credStore = TestExtensionCredentialStore()
        credStore.unprotected = sampleCredentials

        // Snapshot reports lock active with rolled-back clock (now < lastActiveAt) -> must require auth.
        let gate = HCShareExtensionLockGate(
            lockStateStore: nil,
            credentialStore: credStore,
            snapshotLockStateProvider: { HCAppLockState(enabled: true, delaySeconds: 300, lastActiveAt: base.addingTimeInterval(30)) },
            authenticator: { _ in .cancelled },
            now: { base }
        )
        #expect(await gate.authorize() == .locked(message: "请先解锁 HappyClaw"))
    }

    @Test("5.1: verifyBeforeSend rejects if lock engages or credentials change while the share sheet stays open")
    func shareGateVerifyBeforeSendCatchesLateLockOrAccountSwitch() async {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let lockStore = InMemoryAppLockStateStore(initialState: HCAppLockState(enabled: false))
        let credStore = TestExtensionCredentialStore()
        credStore.unprotected = sampleCredentials

        let gate = HCShareExtensionLockGate(
            lockStateStore: lockStore,
            credentialStore: credStore,
            authenticator: { _ in .failed },
            now: { base }
        )
        #expect(await gate.verifyBeforeSend(expectedCredentials: sampleCredentials) == .authorized(sampleCredentials))

        // Main app enables App Lock before the user taps Send.
        try? lockStore.save(HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: nil))
        credStore.clearUnprotectedCredentials()
        #expect(await gate.verifyBeforeSend(expectedCredentials: sampleCredentials) == .locked(message: "请先解锁 HappyClaw"))

        // Main app unlocks/disables lock but switches to a different account.
        try? lockStore.save(HCAppLockState(enabled: false))
        credStore.unprotected = ServerCredentials(serverURL: "https://other.example.com", username: "bob", sessionToken: "other")
        if case .notSignedIn = await gate.verifyBeforeSend(expectedCredentials: sampleCredentials) {
            // expected
        } else {
            Issue.record("Expected credential mismatch to reject send")
        }
    }

    @Test("5.1: Missing lock state (nil) with protected credentials present fails closed and requires authentication")
    func shareGateFailsClosedWhenLockStateNilAndProtectedCredentialsExist() async {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let lockStore = InMemoryAppLockStateStore(initialState: nil)
        let credStore = TestExtensionCredentialStore()
        let authCtx = DummyLAContext()
        credStore.protected = sampleCredentials
        credStore.unprotected = sampleCredentials // Even if a stale plaintext item lingered, protected presence must fail closed.
        credStore.requiredContextID = ObjectIdentifier(authCtx)

        #expect(
            HCShareExtensionLockGate.evaluateDecision(
                keychainLockState: nil,
                snapshotLockState: nil,
                hasProtectedCredentials: true,
                at: base
            ) == .requireAuthentication
        )

        let deniedCalls = AuthCallCounter()
        let deniedGate = HCShareExtensionLockGate(
            lockStateStore: lockStore,
            credentialStore: credStore,
            snapshotLockStateProvider: { nil },
            authenticator: { _ in
                deniedCalls.increment()
                return .cancelled
            },
            now: { base }
        )
        #expect(await deniedGate.authorize() == .locked(message: HCShareExtensionLockGate.unlockRequiredMessage))
        #expect(deniedCalls.value == 1)

        let approvedCalls = AuthCallCounter()
        let approvedGate = HCShareExtensionLockGate(
            lockStateStore: lockStore,
            credentialStore: credStore,
            snapshotLockStateProvider: { nil },
            authenticator: { _ in
                approvedCalls.increment()
                return .succeeded(HCAuthContextBox(authCtx))
            },
            now: { base }
        )
        #expect(await approvedGate.authorize() == .authorized(sampleCredentials))
        #expect(approvedCalls.value == 1)
    }

    @Test("5.1: Single share flow reuses LAContext across verifyBeforeSend and post-step checks with only 1 prompt, while still catching account switch or late lock")
    func shareGateReusesAuthContextWithSinglePromptAndBlocksLateSwitchOrLock() async {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let lockStore = InMemoryAppLockStateStore(
            initialState: HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: nil)
        )
        let credStore = TestExtensionCredentialStore()
        let authCtx = DummyLAContext()
        credStore.protected = sampleCredentials
        credStore.requiredContextID = ObjectIdentifier(authCtx)
        let authCalls = AuthCallCounter()

        let gate = HCShareExtensionLockGate(
            lockStateStore: lockStore,
            credentialStore: credStore,
            authenticator: { _ in
                authCalls.increment()
                return .succeeded(HCAuthContextBox(authCtx))
            },
            now: { base }
        )

        // 1. Load phase authenticates exactly once and captures the evaluated context.
        let authResult = await gate.authorizeWithContext()
        #expect(authResult.outcome == .authorized(sampleCredentials))
        #expect(authResult.authenticationContext != nil)
        #expect(authCalls.value == 1)

        // 2. Pre-send & post-createSession / post-sendMessage consistency checks reuse the context with 0 extra prompts.
        #expect(
            await gate.verifyBeforeSend(
                expectedCredentials: sampleCredentials,
                authenticationContext: authResult.authenticationContext,
                lockStateAtAuthorization: authResult.lockStateAtAuthorization
            ) == .authorized(sampleCredentials)
        )
        #expect(
            gate.verifyCredentialsNonInteractively(
                expectedCredentials: sampleCredentials,
                authenticationContext: authResult.authenticationContext,
                lockStateAtAuthorization: authResult.lockStateAtAuthorization
            ) == .authorized(sampleCredentials)
        )
        #expect(authCalls.value == 1)

        // 3. Account switch mid-send is caught non-interactively without prompting again.
        credStore.protected = ServerCredentials(serverURL: "https://claw.example.com", username: "bob", sessionToken: "bob-tok")
        if case .notSignedIn = await gate.verifyBeforeSend(
            expectedCredentials: sampleCredentials,
            authenticationContext: authResult.authenticationContext,
            lockStateAtAuthorization: authResult.lockStateAtAuthorization
        ) {
            // expected
        } else {
            Issue.record("Expected switched account to fail verifyBeforeSend")
        }
        #expect(authCalls.value == 1)

        // 4. Logout (clearing protected item) mid-send is caught non-interactively.
        credStore.clear()
        if case .notSignedIn = gate.verifyCredentialsNonInteractively(
            expectedCredentials: sampleCredentials,
            authenticationContext: authResult.authenticationContext,
            lockStateAtAuthorization: authResult.lockStateAtAuthorization
        ) {
            // expected
        } else {
            Issue.record("Expected logout to fail post-step consistency check")
        }
        #expect(authCalls.value == 1)

        // 5. Main app locking after a grace-period authorization invalidates the cached context without re-prompting.
        let graceLockStore = InMemoryAppLockStateStore(
            initialState: HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: base)
        )
        let graceCredStore = TestExtensionCredentialStore()
        graceCredStore.protected = sampleCredentials
        graceCredStore.requiredContextID = ObjectIdentifier(authCtx)
        let graceAuthCalls = AuthCallCounter()
        let graceGate = HCShareExtensionLockGate(
            lockStateStore: graceLockStore,
            credentialStore: graceCredStore,
            authenticator: { _ in
                graceAuthCalls.increment()
                return .succeeded(HCAuthContextBox(authCtx))
            },
            now: { base.addingTimeInterval(10) }
        )
        let graceResult = await graceGate.authorizeWithContext()
        #expect(graceResult.outcome == .authorized(sampleCredentials))
        #expect(graceAuthCalls.value == 1)

        // Main app explicitly locks (lastActiveAt -> nil) before Send is tapped.
        try? graceLockStore.save(HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: nil))
        #expect(
            await graceGate.verifyBeforeSend(
                expectedCredentials: sampleCredentials,
                authenticationContext: graceResult.authenticationContext,
                lockStateAtAuthorization: graceResult.lockStateAtAuthorization
            ) == .locked(message: HCShareExtensionLockGate.unlockRequiredMessage)
        )
        #expect(graceAuthCalls.value == 1)
    }
}
