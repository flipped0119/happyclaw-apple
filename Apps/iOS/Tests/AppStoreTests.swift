import Foundation
import HappyClawCore
import HappyClawFeatures
import HappyClawKit
import Testing
@testable import HappyClaw

private final class AppTargetCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) {
        self.stored = initial
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func clear() {
        lock.withLock { stored = nil }
    }
}

@Suite("HappyClaw iOS App Integration")
@MainActor
struct HappyClawAppTests {
    @Test("App target boots AppStore in Demo mode with full Web-parity modules")
    func appStoreDemoBootstrap() throws {
        let suiteName = "io.happyclaw.app.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let environment = AppEnvironment()
        AppStore(keychain: AppTargetCredentialStore(), userDefaults: defaults, autoRestore: false, environment: environment).enterDemoMode()
        let store = try #require(environment.currentSession.owner)

        #expect(store.isDemoMode == true)
        #expect(store.selectedTab == .chat)
        #expect(store.workspaces.count >= 2)
        #expect(!store.agentProfiles.isEmpty)
        #expect(!store.automations.isEmpty)
        #expect(FeatureRegistry.allFeatures.count >= 12)
    }

    @Test("Model switch and reset work cleanly on active session")
    func demoModelSwitchAndReset() async throws {
        let suiteName = "io.happyclaw.app.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let environment = AppEnvironment()
        AppStore(keychain: AppTargetCredentialStore(), userDefaults: defaults, autoRestore: false, environment: environment).enterDemoMode()
        let store = try #require(environment.currentSession.owner)

        let option = try #require(store.activeModelOptions.first)
        await store.selectModel(option, effort: "medium")
        #expect(store.activeModelSummary.model == option.model)
        #expect(store.activeModelSummary.isCustomSelection == true)

        await store.resetModelToDefault()
        #expect(store.activeModelSummary.isCustomSelection == false)
    }

    @Test("LiveActivityCoordinator build capability gate honors standalone and extension Info.plist flags")
    func liveActivityCoordinatorBuildFlagGate() {
        #expect(!LiveActivityCoordinator.isLiveActivityBuildEnabled(in: nil))
        #expect(!LiveActivityCoordinator.isLiveActivityBuildEnabled(in: [:]))
        #expect(!LiveActivityCoordinator.isLiveActivityBuildEnabled(in: [
            "HappyClawLiveActivitiesEnabled": "NO",
            "HappyClawExtensionsEnabled": "NO"
        ]))
        #expect(!LiveActivityCoordinator.isLiveActivityBuildEnabled(in: [
            "HappyClawLiveActivitiesEnabled": "$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)"
        ]))
        #expect(LiveActivityCoordinator.isLiveActivityBuildEnabled(in: [
            "HappyClawLiveActivitiesEnabled": "YES",
            "HappyClawExtensionsEnabled": "NO"
        ]))
        #expect(LiveActivityCoordinator.isLiveActivityBuildEnabled(in: [
            "HappyClawLiveActivitiesEnabled": false,
            "HappyClawExtensionsEnabled": true
        ]))
    }

    @Test("LiveActivityCoordinator only shows unauthorized toast when the Fleet Live Activity has active work")
    func liveActivityCoordinatorUnauthorizedToastGate() {
        let emptyFleet = HCFleetState.empty
        let doneOnlyFleet = HCFleetState(done: 2)
        // Idle users (nothing running or waiting) must not be nagged while Live Activities default to on.
        let idleFailedFleet = HCFleetState(failed: 1, done: 1)
        let workingFleet = HCFleetState(working: 1)
        let needsYouFleet = HCFleetState(needsYou: 1)

        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true, enabled: true, areActivitiesEnabled: false, fleetState: emptyFleet
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true, enabled: true, areActivitiesEnabled: false, fleetState: doneOnlyFleet
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true, enabled: true, areActivitiesEnabled: false, fleetState: idleFailedFleet
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: false, enabled: true, areActivitiesEnabled: false, fleetState: workingFleet
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true, enabled: false, areActivitiesEnabled: false, fleetState: workingFleet
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true, enabled: true, areActivitiesEnabled: true, fleetState: workingFleet
        ))
        #expect(LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true, enabled: true, areActivitiesEnabled: false, fleetState: workingFleet
        ))
        #expect(LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true, enabled: true, areActivitiesEnabled: false, fleetState: needsYouFleet
        ))
    }

    @Test("LiveActivityCoordinator notifies Activity.request start failure at most once per identity")
    func liveActivityCoordinatorStartFailureNotifiesOncePerIdentity() {
        var notified: Set<String> = []
        #expect(LiveActivityCoordinator.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "gen-A"))
        notified.insert("gen-A")
        #expect(!LiveActivityCoordinator.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "gen-A"))
        #expect(LiveActivityCoordinator.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "gen-B"))
        notified.remove("gen-A")
        #expect(LiveActivityCoordinator.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "gen-A"))
    }
}
