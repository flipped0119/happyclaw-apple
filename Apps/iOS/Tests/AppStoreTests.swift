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

        let store = AppStore(keychain: AppTargetCredentialStore(), userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()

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

        let store = AppStore(keychain: AppTargetCredentialStore(), userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()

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

    @Test("LiveActivityCoordinator only shows unauthorized toast when a session is actively running")
    func liveActivityCoordinatorUnauthorizedToastGate() throws {
        let deepLink = try #require(URL(string: "happyclaw://pending"))
        let idleSession = HCActivitySession(
            key: "ws#idle",
            runID: "gen:1",
            workspace: "Home",
            session: "Idle",
            tool: "正在执行",
            needsAnswer: false,
            running: false,
            failed: false,
            url: deepLink,
            startedAt: nil
        )
        let runningSession = HCActivitySession(
            key: "ws#run",
            runID: "gen:2",
            workspace: "Home",
            session: "Running",
            tool: "Bash",
            needsAnswer: false,
            running: true,
            failed: false,
            url: deepLink,
            startedAt: Date()
        )

        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true,
            enabled: true,
            areActivitiesEnabled: false,
            states: []
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true,
            enabled: true,
            areActivitiesEnabled: false,
            states: [idleSession]
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: false,
            enabled: true,
            areActivitiesEnabled: false,
            states: [runningSession]
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true,
            enabled: false,
            areActivitiesEnabled: false,
            states: [runningSession]
        ))
        #expect(!LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true,
            enabled: true,
            areActivitiesEnabled: true,
            states: [runningSession]
        ))
        #expect(LiveActivityCoordinator.shouldNotifyUnauthorized(
            allowStart: true,
            enabled: true,
            areActivitiesEnabled: false,
            states: [idleSession, runningSession]
        ))
    }
}
