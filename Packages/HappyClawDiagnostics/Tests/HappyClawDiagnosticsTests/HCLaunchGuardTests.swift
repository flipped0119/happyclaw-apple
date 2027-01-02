import Foundation
import Testing
@testable import HappyClawDiagnostics

@Suite("FLP-526 HCLaunchGuard")
struct HCLaunchGuardTests {
    private final class ImmediateClock: Clock, @unchecked Sendable {
        struct Instant: InstantProtocol {
            var offset: Duration
            func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
            func duration(to other: Instant) -> Duration { other.offset - offset }
            static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
        }
        var now: Instant { Instant(offset: .zero) }
        var minimumResolution: Duration { .zero }
        func sleep(until deadline: Instant, tolerance: Duration?) async throws {
            try Task.checkCancellation()
        }
    }

    @Test("Two consecutive unsettled launches trigger safe mode on 3rd launch, and build upgrade resets automatically")
    @MainActor
    func crashLoopEntersSafeModeOnThirdLaunchAndResetsOnNewBuild() throws {
        let suiteName = "io.happyclaw.tests.launch-guard.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))

        // Launch 1 crashes before settling
        let launch1 = HCLaunchGuard(defaults: defaults, buildVersion: "100", isAutomatedTesting: false)
        #expect(!launch1.isSafeMode)
        #expect(!launch1.isAlertPending)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)

        // Launch 2 crashes before settling
        let launch2 = HCLaunchGuard(defaults: defaults, buildVersion: "100", isAutomatedTesting: false)
        #expect(!launch2.isSafeMode)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 2)

        // Launch 3 automatically enters safe mode
        let launch3 = HCLaunchGuard(defaults: defaults, buildVersion: "100", isAutomatedTesting: false)
        #expect(launch3.isSafeMode)
        #expect(launch3.isAlertPending)
        launch3.dismissAlert()
        #expect(!launch3.isAlertPending)
        #expect(launch3.isSafeMode)
        launch3.markSettled()
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 0)

        // Same build stays in safe mode until user exits or build upgrades
        let launch4SameBuild = HCLaunchGuard(defaults: defaults, buildVersion: "100", isAutomatedTesting: false)
        #expect(launch4SameBuild.isSafeMode)
        #expect(launch4SameBuild.isAlertPending)

        // Upgrading build version resets safe mode and opens normally
        let launch5NewBuild = HCLaunchGuard(defaults: defaults, buildVersion: "101", isAutomatedTesting: false)
        #expect(!launch5NewBuild.isSafeMode)
        #expect(!launch5NewBuild.isAlertPending)
        #expect(defaults.string(forKey: HCLaunchGuard.safeModeBuildKey) == nil)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)

        // Two unsettled launches on build 101 (NOT yet in safe mode), then upgrading to build 102
        // must reset the prior build's unfinished count and NOT trip safe mode on build 102 launch 1.
        _ = HCLaunchGuard(defaults: defaults, buildVersion: "101", isAutomatedTesting: false)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 2)
        #expect(defaults.string(forKey: HCLaunchGuard.safeModeBuildKey) == nil)

        let upgradedBeforeSafeMode = HCLaunchGuard(defaults: defaults, buildVersion: "102", isAutomatedTesting: false)
        #expect(!upgradedBeforeSafeMode.isSafeMode)
        #expect(!upgradedBeforeSafeMode.isAlertPending)
        #expect(upgradedBeforeSafeMode.unfinishedLaunchesAtStart == 0)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)
    }

    @Test("Settling on active delay, backgrounding, or silent background launch prevents false safe mode")
    @MainActor
    func settlingAndBackgroundLaunchDoNotTripSafeMode() async throws {
        let suiteName = "io.happyclaw.tests.launch-guard.settle.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))

        // 1. Background push launch rolls back count
        let bgLaunch = HCLaunchGuard(defaults: defaults, buildVersion: "200", isAutomatedTesting: false)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)
        bgLaunch.noteBackgroundLaunch()
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 0)

        // 2. Foreground active settles via clock
        let fgLaunch = HCLaunchGuard(
            defaults: defaults,
            buildVersion: "200",
            isAutomatedTesting: false,
            settleDelay: .zero,
            clock: ImmediateClock()
        )
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)
        fgLaunch.sceneDidBecomeActive()
        await fgLaunch.settleTask?.value
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 0)

        // 3. User-initiated backgrounding counts as settled
        let leaveLaunch = HCLaunchGuard(defaults: defaults, buildVersion: "200", isAutomatedTesting: false)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 1)
        leaveLaunch.sceneDidLeaveForeground(toBackground: true)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 0)
    }

    @Test("openNormally clears safe mode and arms one-crash return trip until settled")
    @MainActor
    func openNormallyArmsReturnTripUntilSettled() throws {
        let suiteName = "io.happyclaw.tests.launch-guard.open-normally.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))

        _ = HCLaunchGuard(defaults: defaults, buildVersion: "300", isAutomatedTesting: false)
        _ = HCLaunchGuard(defaults: defaults, buildVersion: "300", isAutomatedTesting: false)
        let safeLaunch = HCLaunchGuard(defaults: defaults, buildVersion: "300", isAutomatedTesting: false)
        #expect(safeLaunch.isSafeMode)

        // User asks to open normally; if this immediately crashes before settling, next launch goes back to safe mode
        safeLaunch.openNormally()
        #expect(!safeLaunch.isSafeMode)
        #expect(!safeLaunch.isAlertPending)
        #expect(defaults.string(forKey: HCLaunchGuard.safeModeBuildKey) == nil)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == HCLaunchGuard.crashThreshold)

        let crashedAgain = HCLaunchGuard(defaults: defaults, buildVersion: "300", isAutomatedTesting: false)
        #expect(crashedAgain.isSafeMode)
    }

    @Test("Automated UI testing flag (--uitesting) bypasses safe mode without mutating defaults")
    @MainActor
    func uiTestingBypassesSafeMode() throws {
        let suiteName = "io.happyclaw.tests.launch-guard.uitest.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defaults.set(99, forKey: HCLaunchGuard.unfinishedLaunchesKey)
        defaults.set("400", forKey: HCLaunchGuard.safeModeBuildKey)

        #expect(HCLaunchGuard.defaultIsAutomatedTestProcess(arguments: ["App", "--uitesting"], environment: [:]))
        #expect(!HCLaunchGuard.defaultIsAutomatedTestProcess(arguments: ["App"], environment: [:]))

        let testGuard = HCLaunchGuard(defaults: defaults, buildVersion: "400", isAutomatedTesting: true)
        #expect(!testGuard.isSafeMode)
        #expect(!testGuard.isAlertPending)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == 99)
    }

    @Test("SwiftPM and Xcode test runners bypass HCLaunchGuard without mutating persisted defaults")
    @MainActor
    func swiftPMAndXcodeTestRunnersBypassLaunchGuard() throws {
        // Pure argument/environment detection covers SwiftPM Swift Testing, SwiftPM XCTest, and Xcode test hosts
        #expect(HCLaunchGuard.defaultIsAutomatedTestProcess(
            arguments: ["/usr/libexec/swift/pm/swiftpm-testing-helper", "--test-bundle-path", "/tmp/Tests.xctest"],
            environment: [:]
        ))
        #expect(HCLaunchGuard.defaultIsAutomatedTestProcess(
            arguments: ["/usr/bin/xctest", "/tmp/Tests.xctest"],
            environment: [:]
        ))
        #expect(HCLaunchGuard.defaultIsAutomatedTestProcess(
            arguments: ["TestRunner", "--testing-library", "swift-testing"],
            environment: [:]
        ))
        #expect(HCLaunchGuard.defaultIsAutomatedTestProcess(
            arguments: ["App"],
            environment: ["XCTestBundlePath": "/tmp/AppTests.xctest"]
        ))
        #expect(HCLaunchGuard.defaultIsAutomatedTestProcess(
            arguments: ["App"],
            environment: ["XCTestSessionIdentifier": "session-1"]
        ))
        #expect(HCLaunchGuard.defaultIsAutomatedTestProcess(
            arguments: ["App"],
            environment: ["DYLD_INSERT_LIBRARIES": "/usr/lib/libXCTestBundleInject.dylib"]
        ))
        #expect(HCLaunchGuard.defaultIsAutomatedTestProcess(
            arguments: ["App"],
            environment: ["DYLD_INSERT_LIBRARIES": "/usr/lib/libXCTTargetBootstrapInject.dylib"]
        ))
        #expect(!HCLaunchGuard.defaultIsAutomatedTestProcess(
            arguments: ["/Applications/HappyClaw.app/Contents/MacOS/HappyClaw"],
            environment: [:]
        ))

        // Live test process detection must always identify the active SwiftPM/Xcode runner
        // so default HCLaunchGuard initialization never writes crash counters or trips safe mode
        // even when persisted defaults already carry stale safe-mode/crash-loop markers.
        #expect(HCLaunchGuard.isCurrentProcessAutomatedTest())
        #expect(HCLaunchGuard.shared.isBypassedForAutomatedTesting)
        #expect(!HCLaunchGuard.shared.isSafeMode)

        let suiteName = "io.happyclaw.tests.launch-guard.swiftpm-bypass.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defaults.set(HCLaunchGuard.crashThreshold, forKey: HCLaunchGuard.unfinishedLaunchesKey)
        defaults.set("0", forKey: HCLaunchGuard.unfinishedBuildKey)
        defaults.set("0", forKey: HCLaunchGuard.safeModeBuildKey)

        let liveTestGuard = HCLaunchGuard(defaults: defaults, buildVersion: "0")
        #expect(liveTestGuard.isBypassedForAutomatedTesting)
        #expect(!liveTestGuard.isSafeMode)
        #expect(!liveTestGuard.isAlertPending)
        #expect(defaults.integer(forKey: HCLaunchGuard.unfinishedLaunchesKey) == HCLaunchGuard.crashThreshold)
        #expect(defaults.string(forKey: HCLaunchGuard.safeModeBuildKey) == "0")
    }
}
