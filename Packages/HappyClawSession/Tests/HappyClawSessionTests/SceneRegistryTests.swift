import Foundation
import HappyClawCore
import HappyClawSession
import Testing

private final class FixedStepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(start: TimeInterval = 1_000) {
        self.current = Date(timeIntervalSince1970: start)
    }

    var now: Date { lock.withLock { current } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

@Suite("SceneRegistry (#140)", .timeLimit(.minutes(1)))
@MainActor
struct SceneRegistryTests {
    @Test("Multi-window phase aggregation: one backgrounded window does not suspend; inactive->active never resumes; first active after all-background resumes once")
    func multiWindowPhaseAggregation() {
        let clock = FixedStepClock()
        let registry = SceneRegistry(now: { clock.now })
        var transitions: [HCAppPhaseTransition] = []
        registry.onPhaseTransition = { transitions.append($0) }

        let sceneA = SceneID()
        let sceneB = SceneID()

        #expect(registry.updatePhase(scene: sceneA, phase: .active) == nil)
        clock.advance(by: 1)
        #expect(registry.updatePhase(scene: sceneB, phase: .active) == nil)
        #expect(!registry.isAppSuspended)

        // One window goes to background while the other stays active -> no suspension.
        #expect(registry.updatePhase(scene: sceneA, phase: .background) == nil)
        #expect(!registry.isAppSuspended)

        // The remaining active window bounces inactive -> active (Face ID / Notification Center) -> no resume.
        #expect(registry.updatePhase(scene: sceneB, phase: .inactive) == nil)
        #expect(registry.updatePhase(scene: sceneB, phase: .active) == nil)
        #expect(transitions.isEmpty)

        // Both windows reach background -> single .suspended transition.
        #expect(registry.updatePhase(scene: sceneB, phase: .background) == .suspended)
        #expect(registry.isAppSuspended)
        #expect(transitions == [.suspended])

        // First window returns to active -> single .resumed transition.
        clock.advance(by: 5)
        #expect(registry.updatePhase(scene: sceneA, phase: .active) == .resumed)
        #expect(!registry.isAppSuspended)

        // Second window returning to active does NOT trigger a duplicate resume.
        clock.advance(by: 1)
        #expect(registry.updatePhase(scene: sceneB, phase: .active) == nil)
        #expect(transitions == [.suspended, .resumed])
    }

    /// A push or background-fetch launch: the first scene starts in the background, so no
    /// `.suspended`/`.resumed` transition ever marks the first time the app comes to the front.
    @Test("Active-scene changes are reported, including the first active scene after a background launch")
    func activeSceneChangeAfterBackgroundLaunch() {
        let registry = SceneRegistry()
        var changes: [Bool] = []
        var transitions: [HCAppPhaseTransition] = []
        registry.onActiveSceneChange = { changes.append($0) }
        registry.onPhaseTransition = { transitions.append($0) }
        let scene = SceneID()
        registry.updatePhase(scene: scene, phase: .background)
        #expect(changes.isEmpty)
        #expect(!registry.hasActiveScene)
        registry.updatePhase(scene: scene, phase: .inactive)
        registry.updatePhase(scene: scene, phase: .active)
        #expect(changes == [true])
        registry.updatePhase(scene: scene, phase: .active)
        registry.updatePhase(scene: scene, phase: .inactive)
        #expect(changes == [true, false])
        let other = SceneID()
        registry.updatePhase(scene: other, phase: .active)
        registry.remove(scene: other)
        #expect(changes == [true, false, true, false])
        #expect(registry.hasActiveScene == false)
    }

    @Test("visibleSessionKeys computes the union across non-background scenes")
    func visibleSessionKeysUnion() {
        let registry = SceneRegistry()
        let sceneA = SceneID()
        let sceneB = SceneID()
        let sceneC = SceneID()

        registry.updatePhase(scene: sceneA, phase: .active)
        registry.updatePhase(scene: sceneB, phase: .inactive)
        registry.updatePhase(scene: sceneC, phase: .background)

        registry.updateVisibleSession(scene: sceneA, sessionKey: "web:w1#agent:s1")
        registry.updateVisibleSession(scene: sceneB, sessionKey: "web:w2#agent:s2")
        registry.updateVisibleSession(scene: sceneC, sessionKey: "web:w3#agent:s3")

        #expect(registry.visibleSessionKeys == ["web:w1#agent:s1", "web:w2#agent:s2"])
        #expect(registry.allRegisteredSessionKeys == ["web:w1#agent:s1", "web:w2#agent:s2", "web:w3#agent:s3"])

        registry.updatePhase(scene: sceneB, phase: .background)
        #expect(registry.visibleSessionKeys == ["web:w1#agent:s1"])

        registry.remove(scene: sceneA)
        #expect(registry.visibleSessionKeys.isEmpty)
    }

    @Test("resolveTargetScene enforces 3-tier routing priority and ignores auxiliary non-main windows")
    func threeTierTargetSceneResolution() {
        let clock = FixedStepClock()
        let registry = SceneRegistry(now: { clock.now })

        let sceneA = SceneID()
        let sceneB = SceneID()
        let settingsScene = SceneID()

        // Tier 3: no active main scene -> deferUntilActive (even if auxiliary Settings window is active).
        registry.updatePhase(scene: settingsScene, phase: .active, isMainWindow: false)
        #expect(registry.resolveTargetScene(for: "web:w1#agent:s1") == .deferUntilActive)

        // Activate sceneA at t=1000 with session s1, then sceneB at t=1010 with session s2.
        registry.updatePhase(scene: sceneA, phase: .active, isMainWindow: true)
        registry.updateVisibleSession(scene: sceneA, sessionKey: "web:w1#agent:s1")

        clock.advance(by: 10)
        registry.updatePhase(scene: sceneB, phase: .active, isMainWindow: true)
        registry.updateVisibleSession(scene: sceneB, sessionKey: "web:w2#agent:s2")

        // Tier 1: routing to s1 picks sceneA even though sceneB was activated more recently.
        #expect(registry.resolveTargetScene(for: "web:w1#agent:s1") == .existingSessionScene(sceneA))

        // Tier 2: routing to an unopened session s3 picks sceneB (most recently activated active main window).
        #expect(registry.resolveTargetScene(for: "web:w3#agent:s3") == .mostRecentlyActiveScene(sceneB))
        #expect(registry.resolveTargetScene(for: nil) == .mostRecentlyActiveScene(sceneB))

        // Re-activating sceneA makes sceneA win Tier 2 for unopened sessions.
        clock.advance(by: 10)
        registry.updatePhase(scene: sceneA, phase: .active, isMainWindow: true)
        #expect(registry.resolveTargetScene(for: "web:w3#agent:s3") == .mostRecentlyActiveScene(sceneA))

        // Backgrounding all main windows falls back to Tier 3 even while Settings remains active.
        registry.updatePhase(scene: sceneA, phase: .background, isMainWindow: true)
        registry.updatePhase(scene: sceneB, phase: .inactive, isMainWindow: true)
        #expect(registry.resolveTargetScene(for: "web:w1#agent:s1") == .deferUntilActive)
    }

    @Test("Pending route enqueues and drains once")
    func pendingRouteEnqueueAndDrain() {
        let registry = SceneRegistry()
        let route = HCSystemRoute.session(workspace: "web:w1", id: "s1")
        #expect(registry.pendingRoute == nil)
        registry.enqueuePendingRoute(route)
        #expect(registry.pendingRoute == route)
        #expect(registry.takePendingRoute() == route)
        #expect(registry.pendingRoute == nil)
        #expect(registry.takePendingRoute() == nil)
    }

    @Test("Pending route isolates accountSessionID and distinguishes signed-out routes")
    func pendingRouteAccountSessionIsolation() {
        let registry = SceneRegistry()
        let accountA = AccountSessionID()
        let accountB = AccountSessionID()
        let routeA = HCSystemRoute.session(workspace: "web:a", id: "s1")
        let signedOutRoute = HCSystemRoute.session(workspace: "web:home", id: "s9")

        registry.enqueuePendingRoute(routeA, accountSessionID: accountA)
        #expect(registry.pendingRouteEntry == PendingSceneRoute(route: routeA, accountSessionID: accountA))
        #expect(registry.pendingRoute(for: accountB) == nil)
        #expect(registry.takePendingRoute(for: accountB) == nil)
        #expect(registry.pendingRoute(for: nil) == nil)
        #expect(registry.pendingRoute(for: accountA) == routeA)

        // Clearing for another account does not drop A's route; clearing for A drops it.
        registry.clearPendingRoute(matching: accountB)
        #expect(registry.pendingRouteEntry?.route == routeA)
        registry.clearPendingRoute(matching: accountA)
        #expect(registry.pendingRouteEntry == nil)

        // Signed-out routes (accountSessionID == nil) survive clearing a specific account and can
        // be adopted by a real account, but are withheld when allowSignedOutRoute is false.
        registry.enqueuePendingRoute(signedOutRoute, accountSessionID: nil)
        registry.clearPendingRoute(matching: accountA)
        #expect(registry.pendingRouteEntry == PendingSceneRoute(route: signedOutRoute, accountSessionID: nil))
        #expect(registry.pendingRoute(for: accountB, allowSignedOutRoute: false) == nil)
        #expect(registry.takePendingRoute(for: accountB, allowSignedOutRoute: true) == signedOutRoute)
        #expect(registry.pendingRouteEntry == nil)
    }
}
