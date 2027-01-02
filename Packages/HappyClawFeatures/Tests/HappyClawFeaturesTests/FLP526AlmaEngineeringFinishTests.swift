import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import SwiftUI
import Testing
@testable import HappyClawFeatures

#if canImport(UIKit)
import UIKit
#endif

@Suite("FLP-526 Alma Engineering Finish Integration Tests")
struct FLP526AlmaEngineeringFinishTests {
    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval
        init(_ initial: TimeInterval = 100.0) { self.current = initial }
        func now() -> TimeInterval { lock.withLock { current } }
        func advance(by delta: TimeInterval) { lock.withLock { current += delta } }
    }

    @Test("HCStopSendGuardController enforces 0-frame stopping, 10s patience recovery, explicit failure rollback, and 350ms/450ms touch send guard")
    @MainActor
    func stopSendGuardControllerLifecycleAndTouchMistapGuard() throws {
        let time = MutableClock(50.0)
        let controller = HCStopSendGuardController(now: { time.now() })

        // Start generating in session s1
        controller.activateSession("s1", isGenerating: true)
        controller.handleGenerationChanged(isGenerating: true, sessionKey: "s1")
        #expect(!controller.effectiveStopping(isGenerating: true, storeStopping: false, sessionKey: "s1"))

        // First Stop tap gives zero-frame stopping feedback; duplicate tap suppressed
        let firstReq = try #require(controller.beginStop(isGenerating: true, sessionKey: "s1"))
        #expect(!firstReq.isPatienceRetry)
        #expect(controller.effectiveStopping(isGenerating: true, storeStopping: false))
        #expect(controller.beginStop(isGenerating: true, sessionKey: "s1") == nil)

        // Explicit failure rollback immediately re-enables Stop only for the matching token & session
        controller.cancelStop(token: firstReq.token + 99, sessionKey: "s1")
        #expect(controller.effectiveStopping(isGenerating: true, storeStopping: false))
        controller.cancelStop(token: firstReq.token, sessionKey: "other-session")
        #expect(controller.effectiveStopping(isGenerating: true, storeStopping: false))
        controller.cancelStop(token: firstReq.token, sessionKey: "s1")
        #expect(!controller.effectiveStopping(isGenerating: true, storeStopping: false))

        // Re-arm Stop and verify 10s patience recovery flags `isPatienceRetry == true`
        let armedReq = try #require(controller.beginStop(isGenerating: true, sessionKey: "s1"))
        #expect(!armedReq.isPatienceRetry)
        time.advance(by: HCStopSendGuard.stopPatience)
        #expect(!controller.effectiveStopping(isGenerating: true, storeStopping: true))
        let retryReq = try #require(controller.beginStop(isGenerating: true, sessionKey: "s1"))
        #expect(retryReq.isPatienceRetry)
        #expect(controller.effectiveStopping(isGenerating: true, storeStopping: true))

        // Generation ends after stop -> 450ms touch send guard
        time.advance(by: 0.2)
        controller.handleGenerationChanged(isGenerating: false)
        #expect(controller.isTouchSendGuarded(isGenerating: false))
        time.advance(by: 0.40)
        #expect(controller.isTouchSendGuarded(isGenerating: false))
        time.advance(by: 0.06)
        #expect(!controller.isTouchSendGuarded(isGenerating: false))

        // Natural end -> 350ms touch send guard
        controller.handleGenerationChanged(isGenerating: true)
        time.advance(by: 1.0)
        controller.handleGenerationChanged(isGenerating: false)
        #expect(controller.isTouchSendGuarded(isGenerating: false))
        time.advance(by: 0.30)
        #expect(controller.isTouchSendGuarded(isGenerating: false))
        time.advance(by: 0.06)
        #expect(!controller.isTouchSendGuarded(isGenerating: false))

        // Reset clears immediately (session switch)
        controller.handleGenerationChanged(isGenerating: true)
        controller.handleGenerationChanged(isGenerating: false)
        #expect(controller.isTouchSendGuarded(isGenerating: false))
        controller.reset()
        #expect(!controller.isTouchSendGuarded(isGenerating: false))
    }

    @Test("SceneSession seed decision skips auto-restore in safe mode while still allowing manual selection")
    @MainActor
    func safeModeSkipsAutoSeedSelectionWhileAllowingManualSelection() {
        let baseInputs = SceneSession.SeedSelectionInputs(
            isConnected: true,
            workspaceJids: ["ws-1"],
            sessionIdsByWorkspace: ["ws-1": ["s-1", "s-2"]],
            hasBlockingPendingSystemRoute: false,
            needsLiveBootstrapAfterCacheHydration: false,
            hasAuthenticatedUser: true,
            isLoadingSessions: false,
            hasPendingLiveBootstrapTask: false,
            storeSelectedWorkspaceJid: nil,
            storeSelectedSessionId: nil,
            pendingOpenChatDetail: false,
            populatedMessageSessionKeys: [],
            nonEmptyPlaceholderSessionKeys: [],
            persistsSessionState: true,
            savedWorkspaceJid: "ws-1",
            savedSessionId: "s-1",
            sceneSelectedWorkspaceJid: nil,
            sceneSelectedSessionId: nil,
            sceneExpandedWorkspaces: [],
            hasProvisionalCacheSeed: false,
            hasActiveNewSessionSheet: false,
            hasComposerDraftText: false,
            hasComposerAttachments: false,
            selectedTab: .chat,
            chatInboxPresented: false,
            isSafeMode: false
        )

        // Normal mode restores saved session s-1
        if case let .selectSession(ws, sid, _, _, _, _, _) = SceneSession.resolveSeedSelection(baseInputs) {
            #expect(ws == "ws-1")
            #expect(sid == "s-1")
        } else {
            Issue.record("Expected normal mode to restore saved session")
        }

        // Safe mode returns .noOp so user stays safely on the conversation list
        var safeInputs = baseInputs
        safeInputs.isSafeMode = true
        #expect(SceneSession.resolveSeedSelection(safeInputs) == .noOp)
    }

    @Test("AccountSession binds remote image disk cache for persistent accounts and clears on sign-out and account switch")
    @MainActor
    func accountSessionRemoteImageDiskCacheSignOutAndSwitchCleanup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-acct-remote-img-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "io.happyclaw.tests.flp526.acct.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let url = try #require(URL(string: "https://cdn.example.com/avatar.png"))
        let bytes = Data(repeating: 0x3C, count: 96)

        func makeSession(username: String) -> AccountSession {
            let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults)
            store.activateIdentity(serverURL: "https://example.test", username: username)
            let session = AccountSession(
                state: .live,
                serverURL: "https://example.test",
                username: username,
                transports: store.transports,
                store: store
            )
            session.fileCacheBaseDirectory = root
            session.syncMarkdownRemoteDiskCache(userId: username)
            return session
        }

        // 1. Sign-out clears remote image disk cache
        let signOutSession = makeSession(username: "alice")
        let cacheAlice = try #require(signOutSession.markdownImageStore.boundRemoteDiskCache)
        #expect(cacheAlice.store(bytes, for: url))
        #expect(signOutSession.markdownImageStore.hasDiskCachedRemoteImage(for: url))
        await signOutSession.closeAndWait(reason: .signOut(forceDiscardOutbox: true))
        #expect(!cacheAlice.contains(url: url))
        #expect(cacheAlice.load(for: url) == nil)

        // 2. Account switch clears outgoing account's remote image disk cache
        let switchSession = makeSession(username: "bob")
        let cacheBob = try #require(switchSession.markdownImageStore.boundRemoteDiskCache)
        #expect(cacheBob.store(bytes, for: url))
        #expect(switchSession.markdownImageStore.hasDiskCachedRemoteImage(for: url))
        await switchSession.closeAndWait(reason: .switchAccount)
        #expect(!cacheBob.contains(url: url))
        #expect(cacheBob.load(for: url) == nil)
    }

    @Test("SceneSession.stopActiveSession clears stale stoppingSessionKeys deduplication on 10s patience retry")
    @MainActor
    func stopActiveSessionPatienceRetryClearsStaleStoreDeduplication() async throws {
        let suiteName = "io.happyclaw.tests.flp526.stop-retry.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let env = AppEnvironment(keychain: InMemoryCredentialStore(), userDefaults: defaults)
        let store = env.activeStore
        let scene = env.makeSceneSession(isMainWindow: true)
        scene.selectedWorkspaceJid = "ws-stop"
        scene.selectedSessionId = "s-stop"
        let key = SessionAddress.runtimeJid(workspaceJid: "ws-stop", sessionId: "s-stop")

        // Simulate a wedged prior interrupt that left `key` stuck in `stoppingSessionKeys`.
        store.stoppingSessionKeys.insert(key)
        #expect(store.stoppingSessionKeys.contains(key))

        // Without patience retry, `interruptSession` is deduplicated and leaves key stuck.
        let deduped = await scene.stopActiveSession(forceRetryAfterPatience: false)
        #expect(!deduped)
        #expect(store.stoppingSessionKeys.contains(key))

        // With `forceRetryAfterPatience: true`, stale deduplication is cleared before attempting retry.
        _ = await scene.stopActiveSession(forceRetryAfterPatience: true)
        #expect(!store.stoppingSessionKeys.contains(key))

        // Session A -> B -> A switch retains A's hung stop deadline so returning after 10s allows retry.
        let time = MutableClock(200.0)
        let guardCtrl = HCStopSendGuardController(now: { time.now() })
        guardCtrl.activateSession("ws#a", isGenerating: true)
        let reqA = try #require(guardCtrl.beginStop(isGenerating: true, sessionKey: "ws#a"))
        #expect(!reqA.isPatienceRetry)
        #expect(guardCtrl.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: "ws#a"))

        // Switch to B: B is clean and independent.
        guardCtrl.activateSession("ws#b", isGenerating: false)
        #expect(!guardCtrl.effectiveStopping(isGenerating: false, storeStopping: false, sessionKey: "ws#b"))

        // Advance past 10s and return to A: A's hung stop deadline expired and now permits patience retry.
        time.advance(by: HCStopSendGuard.stopPatience)
        guardCtrl.activateSession("ws#a", isGenerating: true)
        #expect(!guardCtrl.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: "ws#a"))
        let retryA = try #require(guardCtrl.beginStop(isGenerating: true, sessionKey: "ws#a"))
        #expect(retryA.isPatienceRetry)

        // Switching from generating A directly to generating B seeds B's generating baseline so B's
        // subsequent natural end still arms the 350ms touch send coyote guard.
        guardCtrl.activateSession("ws#gen-b", isGenerating: true)
        guardCtrl.handleGenerationChanged(isGenerating: true, sessionKey: "ws#gen-b")
        guardCtrl.handleGenerationChanged(isGenerating: false, sessionKey: "ws#gen-b")
        #expect(guardCtrl.isTouchSendGuarded(isGenerating: false, sessionKey: "ws#gen-b"))

        // Real in-flight HTTP interrupt test: sibling duplicate stop does not cancel in-flight request,
        // and disconnecting window 1 while HTTP is in flight does not strand `stoppingSessionKeys`.
        actor InterruptGate {
            private var started = false
            private var released = false
            private var startWaiters: [CheckedContinuation<Void, Never>] = []
            private var holdContinuations: [CheckedContinuation<Void, Never>] = []
            private(set) var callCount = 0
            private(set) var sawCancellation = false

            func awaitInterrupt() async throws {
                callCount += 1
                started = true
                for w in startWaiters { w.resume() }
                startWaiters.removeAll()
                if !released {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                            if released { c.resume() } else { holdContinuations.append(c) }
                        }
                    } onCancel: {
                        Task { await self.markCancelled() }
                    }
                }
                if Task.isCancelled {
                    sawCancellation = true
                    throw CancellationError()
                }
            }

            private func markCancelled() {
                sawCancellation = true
                released = true
                for c in holdContinuations { c.resume() }
                holdContinuations.removeAll()
            }

            func waitUntilStarted() async {
                if started { return }
                await withCheckedContinuation { startWaiters.append($0) }
            }

            func release() {
                released = true
                for c in holdContinuations { c.resume() }
                holdContinuations.removeAll()
            }
        }

        let interruptGate = InterruptGate()
        let baseURL = try #require(URL(string: "https://example.test"))
        let transport = ClosureHTTPTransport { request in
            try await interruptGate.awaitInterrupt()
            let url = request.url ?? baseURL
            let resp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"temporary failure"}"#.utf8), resp)
        }
        store.apiClient = HappyClawAPIClient(
            baseURL: baseURL,
            sessionToken: "tok-stop",
            transport: transport,
            enableResponseCache: false
        )

        let siblingScene = env.makeSceneSession(isMainWindow: false)
        siblingScene.selectedWorkspaceJid = "ws-stop"
        siblingScene.selectedSessionId = "s-stop"

        let stopTask = Task {
            await scene.stopSession(
                workspaceJid: "ws-stop",
                sessionId: "s-stop",
                expectedAccountSessionID: scene.accountSession?.id,
                forceRetryAfterPatience: false
            )
        }
        // Wait until the HTTP interrupt request is genuinely in flight and stoppingSessionKeys is populated.
        await interruptGate.waitUntilStarted()
        #expect(store.stoppingSessionKeys.contains(key))
        #expect(await interruptGate.callCount == 1)

        // Ordinary duplicate stop from sibling window must NOT cancel window 1's in-flight request.
        let siblingDup = await siblingScene.stopSession(
            workspaceJid: "ws-stop",
            sessionId: "s-stop",
            expectedAccountSessionID: siblingScene.accountSession?.id,
            forceRetryAfterPatience: false
        )
        #expect(!siblingDup)
        #expect(await interruptGate.callCount == 1)
        #expect(await !interruptGate.sawCancellation)
        #expect(store.stoppingSessionKeys.contains(key))

        // Disconnect window 1 while the account-scoped stop HTTP request is still in flight.
        scene.disconnect()
        #expect(await !interruptGate.sawCancellation)

        // Observer-chain regression test: hung stop on A -> switch to idle B -> return to still-generating A
        // must preserve A's original 10s deadline (never sampling stale B=false against A).
        let obsTime = MutableClock(500.0)
        let obsGuard = HCStopSendGuardController(now: { obsTime.now() })
        let snapAOn = ComposerStopSendGuardObserver.Snapshot(sessionKey: "ws#obs-a", isRunning: true)
        let snapBIdle = ComposerStopSendGuardObserver.Snapshot(sessionKey: "ws#obs-b", isRunning: false)
        ComposerStopSendGuardObserver.apply(from: nil, to: snapAOn, on: obsGuard)
        let stopA = try #require(obsGuard.beginStop(isGenerating: true, sessionKey: "ws#obs-a"))
        #expect(!stopA.isPatienceRetry)
        obsTime.advance(by: 6.0)
        ComposerStopSendGuardObserver.apply(from: snapAOn, to: snapBIdle, on: obsGuard)
        obsTime.advance(by: 1.0)
        ComposerStopSendGuardObserver.apply(from: snapBIdle, to: snapAOn, on: obsGuard)
        // Still 3s left in A's original 10s patience window
        #expect(obsGuard.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: "ws#obs-a"))
        obsTime.advance(by: 3.1)
        // Original 10s deadline expired -> A offers patience retry
        #expect(!obsGuard.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: "ws#obs-a"))
        let retryObsA = try #require(obsGuard.beginStop(isGenerating: true, sessionKey: "ws#obs-a"))
        #expect(retryObsA.isPatienceRetry)

        // Multi-window account-scoped patience inheritance: window 1 initiates stop and disconnects
        // while the stop remains hung; after 10s, sibling window 2 sharing the same AccountSession
        // inherits the expired deadline and triggers `isPatienceRetry == true`.
        let sharedTime = MutableClock(700.0)
        let acctSuite = "io.happyclaw.tests.flp526.shared-stop.\(UUID().uuidString)"
        let acctDefaults = try #require(TestDefaults.suite(named: acctSuite))
        let acctEnv = AppEnvironment(keychain: InMemoryCredentialStore(), userDefaults: acctDefaults)
        let (_, sharedAccount) = acctEnv.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://example.test",
            username: "shared-user"
        )
        sharedAccount.stopSendGuard = HCStopSendGuardController(now: { sharedTime.now() })
        let win1 = acctEnv.makeSceneSession(isMainWindow: true)
        let win2 = acctEnv.makeSceneSession(isMainWindow: false)
        let sharedKey = SessionAddress.runtimeJid(workspaceJid: "ws-shared", sessionId: "s-shared")
        let win1Req = try #require(win1.stopSendGuard.beginStop(isGenerating: true, sessionKey: sharedKey))
        #expect(!win1Req.isPatienceRetry)
        // Window 1 closes while HTTP stop is still hung
        win1.disconnect()
        // Window 2 still sees stopping within 10s, then recovers after 10s and gets isPatienceRetry == true
        #expect(win2.stopSendGuard.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: sharedKey))
        sharedTime.advance(by: HCStopSendGuard.stopPatience)
        #expect(!win2.stopSendGuard.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: sharedKey))
        let win2Retry = try #require(win2.stopSendGuard.beginStop(isGenerating: true, sessionKey: sharedKey))
        #expect(win2Retry.isPatienceRetry)
        win2.disconnect()
        await sharedAccount.closeAndWait(reason: .cancelled)

        // Release the 500 response: the account-scoped task completes cleanly and clears stoppingSessionKeys
        // so sibling window 2 is never wedged; deterministically assert zero cancellation after completion.
        await interruptGate.release()
        let stopDelivered = await stopTask.value
        #expect(!stopDelivered)
        #expect(await !interruptGate.sawCancellation)
        #expect(await interruptGate.callCount == 1)
        #expect(!store.stoppingSessionKeys.contains(key))

        // Mismatched expectedAccountSessionID refuses to dispatch against a switched account.
        let mismatched = await siblingScene.stopSession(
            workspaceJid: "ws-stop",
            sessionId: "s-stop",
            expectedAccountSessionID: AccountSessionID(),
            forceRetryAfterPatience: true
        )
        #expect(!mismatched)
        siblingScene.disconnect()
    }

    @Test("Unified stopActiveSession shares 10s patience retry across all entry points and isolates late cancelled results")
    @MainActor
    func unifiedStopActiveSessionSharesPatienceRetryAndIsolatesCancelledLateCompletion() async throws {
        actor TwoPhaseInterruptGate {
            private var call = 0
            private var firstStarted = false
            private var secondStarted = false
            private var firstWaiters: [CheckedContinuation<Void, Never>] = []
            private var secondWaiters: [CheckedContinuation<Void, Never>] = []
            private var firstHold: [CheckedContinuation<Void, Never>] = []
            private var secondHold: [CheckedContinuation<Void, Never>] = []

            func handle() async throws -> (Data, Int) {
                call += 1
                let current = call
                if current == 1 {
                    firstStarted = true
                    for w in firstWaiters { w.resume() }
                    firstWaiters.removeAll()
                    // Intentionally wait until explicitly released even after cancellation so we
                    // exercise a late-completing cancelled request racing a newer patience retry.
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        firstHold.append(c)
                    }
                    return (Data(#"{"error":"late cancelled error"}"#.utf8), 500)
                } else {
                    secondStarted = true
                    for w in secondWaiters { w.resume() }
                    secondWaiters.removeAll()
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        secondHold.append(c)
                    }
                    return (Data(#"{"interrupted":true}"#.utf8), 200)
                }
            }

            func waitForFirst() async {
                if firstStarted { return }
                await withCheckedContinuation { firstWaiters.append($0) }
            }

            func waitForSecond() async {
                if secondStarted { return }
                await withCheckedContinuation { secondWaiters.append($0) }
            }

            func releaseFirst() {
                for c in firstHold { c.resume() }
                firstHold.removeAll()
            }

            func releaseSecond() {
                for c in secondHold { c.resume() }
                secondHold.removeAll()
            }
        }

        let suite = "io.happyclaw.tests.flp526.unified-stop.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let clock = MutableClock(900.0)
        let env = AppEnvironment(keychain: InMemoryCredentialStore(), userDefaults: defaults)
        let (_, account) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://example.test",
            username: "stop-user"
        )
        account.stopSendGuard = HCStopSendGuardController(now: { clock.now() })
        let store = account.store
        let gate = TwoPhaseInterruptGate()
        let baseURL = try #require(URL(string: "https://example.test"))
        store.apiClient = HappyClawAPIClient(
            baseURL: baseURL,
            sessionToken: "tok",
            transport: ClosureHTTPTransport { request in
                let (data, status) = try await gate.handle()
                let resp = HTTPURLResponse(url: request.url ?? baseURL, statusCode: status, httpVersion: nil, headerFields: nil)!
                return (data, resp)
            },
            enableResponseCache: false
        )

        let scene = env.makeSceneSession(isMainWindow: true)
        scene.selectedWorkspaceJid = "ws-u"
        scene.selectedSessionId = "s-u"
        let key = SessionAddress.runtimeJid(workspaceJid: "ws-u", sessionId: "s-u")
        store.runnerStates[key] = "running"

        // First stop via unified `stopActiveSession()` (shared by menu bar, command palette, compact chrome)
        let firstTask = Task { await scene.stopActiveSession() }
        await gate.waitForFirst()
        #expect(store.stoppingSessionKeys.contains(key))
        #expect(scene.stopSendGuard.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: key))

        // Duplicate call within 10s is suppressed
        #expect(!(await scene.stopActiveSession()))

        // After 10s patience expires, calling unified `stopActiveSession()` triggers a real patience retry
        clock.advance(by: HCStopSendGuard.stopPatience)
        #expect(!scene.stopSendGuard.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: key))
        let retryTask = Task { await scene.stopActiveSession() }
        await gate.waitForSecond()
        #expect(store.stoppingSessionKeys.contains(key))

        // Late completion from the cancelled 1st request must NOT clear retry's stopping state or guard
        await gate.releaseFirst()
        #expect(!(await firstTask.value))
        #expect(store.stoppingSessionKeys.contains(key))
        #expect(scene.stopSendGuard.effectiveStopping(isGenerating: true, storeStopping: true, sessionKey: key))

        // Retry succeeds cleanly
        await gate.releaseSecond()
        #expect(await retryTask.value)
        #expect(store.stoppingSessionKeys.contains(key))

        scene.disconnect()
        await account.closeAndWait(reason: .cancelled)
    }

    @Test("AppEnvironment folds multi-window scene phases before settling HCLaunchGuard")
    @MainActor
    func multiWindowScenePhaseAggregationSettlesLaunchGuardOnlyWhenAllWindowsBackground() throws {
        let suiteName = "io.happyclaw.tests.flp526.launch-multiwindow.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let launchGuard = HCLaunchGuard(
            defaults: defaults,
            buildVersion: "900",
            isAutomatedTesting: false,
            settleDelay: .seconds(60)
        )
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)

        let env = AppEnvironment(keychain: InMemoryCredentialStore(), userDefaults: defaults)
        env.launchGuard = launchGuard
        let win1 = env.makeSceneSession(isMainWindow: true)
        let win2 = env.makeSceneSession(isMainWindow: false)

        // Both windows become active
        win1.updatePhase(.active)
        win2.updatePhase(.active)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)

        // Moving only window 2 to background while window 1 stays active must NOT prematurely settle launch
        win2.updatePhase(.background)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)

        // Only once window 1 also backgrounds (whole process suspended) does the launch settle cleanly
        win1.updatePhase(.background)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 0)

        win1.disconnect()
        win2.disconnect()
    }

    @Test("SceneSession.isLaunchSafeModeActive follows environment.launchGuard and stays bypassed in automated tests")
    @MainActor
    func sceneSessionRespectsEnvironmentLaunchGuardAndAutomatedTestBypass() throws {
        let suiteName = "io.happyclaw.tests.launch-guard.scene.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defaults.set(HCLaunchGuard.crashThreshold, forKey: HCLaunchGuard.unfinishedLaunchesKey)
        defaults.set("901", forKey: HCLaunchGuard.unfinishedBuildKey)

        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        defer { scene.disconnect() }

        // Default environment uses the process-wide guard, which must stay bypassed during swift test.
        #expect(!scene.isLaunchSafeModeActive)

        // Injecting an environment-scoped safe-mode guard propagates into SceneSession.isLaunchSafeModeActive.
        let safeGuard = HCLaunchGuard(defaults: defaults, buildVersion: "901", isAutomatedTesting: false)
        #expect(safeGuard.isSafeMode)
        env.launchGuard = safeGuard
        #expect(scene.isLaunchSafeModeActive)

        // Explicit scene-level override still takes precedence over environment.launchGuard.
        scene.launchSafeModeOverride = false
        #expect(!scene.isLaunchSafeModeActive)
    }

    #if canImport(UIKit)
    @Test("HCDuoHomeController resets isDrawerInteractivelyRevealing when migrating into Book Posture")
    @MainActor
    func duoHomeControllerClearsDrawerInteractiveRevealOnBookPostureMigration() {
        let fakeFoldController = UIViewController()
        let fakeFoldHost = HCDuoFoldHost(
            controller: fakeFoldController,
            applyPanes: { _, _ in }
        )

        var revealTransitions: [Bool] = []
        let controller = HCDuoHomeController(
            primary: AnyView(Color.clear),
            secondary: AnyView(Color.clear),
            configuration: HCDuoHomeController.Configuration(
                isBookPosture: false,
                isSidebarCollapsed: true,
                isRegularWidthOverride: true
            ),
            installsSystemHingeInteraction: false,
            foldHostFactory: { _ in fakeFoldHost }
        )
        controller.onDrawerInteractiveRevealChange = { revealTransitions.append($0) }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 960, height: 680))
        controller.view.frame = window.bounds
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()

        // Simulate an in-progress interactive drawer reveal right before Book Posture takes over
        controller.activeDrawerDragOpening = true
        revealTransitions.append(true)

        var bookConfig = controller.configuration
        bookConfig.isBookPosture = true
        controller.applyConfiguration(bookConfig)
        controller.reconcileLayoutImmediately()

        #expect(controller.isUsingBookArrangement)
        #expect(controller.activeDrawerDragOpening == nil)
        #expect(revealTransitions.last == false)
    }

    @Test("HCComposerLazyMenuButtonHost defers menu evaluation until menu presentation")
    @MainActor
    func lazyAttachMenuBuildsDeferredElementsOnlyOnDemand() {
        var evaluationCount = 0
        let host = HCComposerLazyMenuButtonHost(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        host.itemsProvider = {
            evaluationCount += 1
            return [
                HCComposerLazyMenuItem(title: "上传文件", systemImage: "doc.badge.plus"),
                HCComposerLazyMenuItem(title: "粘贴图片", systemImage: "doc.on.clipboard", startsGroup: true),
            ]
        }
        // Constructing and updating the production UIKit host must NOT evaluate the provider or query pasteboard.
        #expect(evaluationCount == 0)
        #expect(host.showsMenuAsPrimaryAction)
        #expect(host.menu != nil)

        // Opening the menu triggers the uncached deferred resolver on demand each time.
        let firstElements = host.resolveDeferredMenuElements()
        #expect(evaluationCount == 1)
        #expect(firstElements.count == 2)

        let secondElements = host.resolveDeferredMenuElements()
        #expect(evaluationCount == 2)
        #expect(secondElements.count == 2)
    }
    #endif
}
