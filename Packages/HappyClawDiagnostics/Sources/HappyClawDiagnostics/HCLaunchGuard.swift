import Foundation
import HappyClawKit

/// Breaks launch crash loops by tracking consecutive launches that never settle (modeled after
/// Alma `LaunchGuard`).
///
/// - On cold start, increments `unfinishedLaunches`. Once the app stays active for `settleDelay`
///   (default 5 s) or cleanly enters the background, `unfinishedLaunches` resets to `0`.
/// - After `crashThreshold` (2) consecutive unsettled launches, the 3rd launch automatically enters
///   safe mode (`isSafeMode == true`): session auto-restore is skipped so the user lands directly
///   on the conversation list with a gentle notice and can still open any conversation manually.
/// - Upgrading to a newer `buildVersion` automatically resets safe mode so a fixed build opens
///   normally again.
/// - Automated test processes (XCUITest `--uitesting`, `HC_DISABLE_LAUNCH_GUARD=1`, Xcode XCTest,
///   SwiftPM `xctest` / `swiftpm-testing-helper`, or any process with a loaded `.xctest` bundle)
///   bypass safe-mode triggers and never write to `UserDefaults.standard`.
@MainActor
public final class HCLaunchGuard {
    public static let shared = HCLaunchGuard()

    public static let didChangeNotification = Notification.Name("HCLaunchGuard.didChange")
    public static let unfinishedLaunchesKey = "happyclaw.launch_guard.unfinished_launches.v1"
    public static let unfinishedBuildKey = "happyclaw.launch_guard.unfinished_build.v1"
    public static let safeModeBuildKey = "happyclaw.launch_guard.safe_mode_build.v1"

    /// Consecutive unsettled launches before the next launch enters safe mode.
    public static let crashThreshold = 2
    /// Time the app must stay active in the foreground before counting as settled.
    public static let defaultSettleDelay: Duration = .seconds(5)

    public private(set) var isSafeMode: Bool
    /// True once per safe-mode launch until the user dismisses the gentle notice or exits safe mode.
    public private(set) var isAlertPending: Bool
    public private(set) var unfinishedLaunchesAtStart: Int
    public let buildVersion: String
    public let isBypassedForAutomatedTesting: Bool

    private let defaults: UserDefaults
    private let settleDelay: Duration
    private let clock: any Clock<Duration>
    private var settled = false
    private var countedThisLaunch = false
    internal private(set) var settleTask: Task<Void, Never>?

    public static func defaultIsAutomatedTestProcess(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if arguments.contains("--uitesting") { return true }
        if arguments.contains("--test-bundle-path") { return true }
        if arguments.contains("--testing-library") { return true }
        if let executable = arguments.first.map({ URL(fileURLWithPath: $0).lastPathComponent }),
           executable == "xctest"
            || executable == "swiftpm-testing-helper"
            || executable.hasSuffix(".xctest") {
            return true
        }
        if environment["HC_DISABLE_LAUNCH_GUARD"] == "1" { return true }
        if environment["XCTestConfigurationFilePath"]?.isEmpty == false { return true }
        if environment["XCTestBundlePath"]?.isEmpty == false { return true }
        if environment["XCTestSessionIdentifier"]?.isEmpty == false { return true }
        if let dyld = environment["DYLD_INSERT_LIBRARIES"],
           dyld.localizedCaseInsensitiveContains("XCTestBundleInject")
            || dyld.localizedCaseInsensitiveContains("XCTTargetBootstrapInject") {
            return true
        }
        return false
    }

    /// Detects automated test execution for the live process using both launch arguments/environment
    /// and runtime-loaded test bundles (`XCTestCase` / `.xctest` bundles).
    public static func isCurrentProcessAutomatedTest(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if defaultIsAutomatedTestProcess(arguments: arguments, environment: environment) {
            return true
        }
        if NSClassFromString("XCTestCase") != nil {
            return true
        }
        if Bundle.allBundles.contains(where: { $0.bundleURL.pathExtension == "xctest" }) {
            return true
        }
        return false
    }

    public static func defaultBuildVersion(bundle: Bundle = .main) -> String {
        if let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty {
            return build
        }
        if let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !short.isEmpty {
            return short
        }
        return "0"
    }

    public init(
        defaults: UserDefaults = .standard,
        buildVersion: String = HCLaunchGuard.defaultBuildVersion(),
        isAutomatedTesting: Bool = HCLaunchGuard.isCurrentProcessAutomatedTest(),
        settleDelay: Duration = HCLaunchGuard.defaultSettleDelay,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.defaults = defaults
        self.buildVersion = buildVersion
        self.isBypassedForAutomatedTesting = isAutomatedTesting
        self.settleDelay = settleDelay
        self.clock = clock

        if isAutomatedTesting {
            self.isSafeMode = false
            self.isAlertPending = false
            self.unfinishedLaunchesAtStart = 0
            self.settled = true
            self.countedThisLaunch = false
            return
        }

        var unfinished = max(0, defaults.integer(forKey: Self.unfinishedLaunchesKey))
        let recordedUnfinishedBuild = defaults.string(forKey: Self.unfinishedBuildKey)
        let recordedSafeBuild = defaults.string(forKey: Self.safeModeBuildKey)
        let buildUpgradedFromSafe = recordedSafeBuild != nil && recordedSafeBuild != buildVersion
        let buildUpgradedFromUnfinished = recordedUnfinishedBuild != nil && recordedUnfinishedBuild != buildVersion
        if buildUpgradedFromSafe || buildUpgradedFromUnfinished {
            // Upgraded to a new build: reset both prior safe mode and prior-build crash counts
            // so a new build carrying a fix never inherits stale unfinished launches from an older build.
            defaults.removeObject(forKey: Self.safeModeBuildKey)
            defaults.set(0, forKey: Self.unfinishedLaunchesKey)
            unfinished = 0
        }

        self.unfinishedLaunchesAtStart = unfinished
        let carriedSafeMode = (recordedSafeBuild == buildVersion)
        let enteringSafeMode = !carriedSafeMode && unfinished >= Self.crashThreshold
        let safe = carriedSafeMode || enteringSafeMode
        self.isSafeMode = safe
        self.isAlertPending = safe

        if enteringSafeMode {
            defaults.set(buildVersion, forKey: Self.safeModeBuildKey)
            defaults.set(0, forKey: Self.unfinishedLaunchesKey)
        }
        let nextUnfinished = (enteringSafeMode ? 0 : unfinished) + 1
        defaults.set(nextUnfinished, forKey: Self.unfinishedLaunchesKey)
        defaults.set(buildVersion, forKey: Self.unfinishedBuildKey)
        self.countedThisLaunch = true
    }

    /// Call when iOS launches the process directly into the background (silent push / background fetch)
    /// so a later OS termination without a foreground screen does not count as a launch crash.
    public func noteBackgroundLaunch() {
        guard !isBypassedForAutomatedTesting, countedThisLaunch, !settled, settleTask == nil else { return }
        countedThisLaunch = false
        let current = defaults.integer(forKey: Self.unfinishedLaunchesKey)
        defaults.set(max(0, current - 1), forKey: Self.unfinishedLaunchesKey)
    }

    /// Call when a main foreground scene becomes active. Schedules settling after `settleDelay`.
    public func sceneDidBecomeActive() {
        guard !isBypassedForAutomatedTesting else { return }
        if !countedThisLaunch && !settled {
            countedThisLaunch = true
            let current = max(0, defaults.integer(forKey: Self.unfinishedLaunchesKey))
            defaults.set(current + 1, forKey: Self.unfinishedLaunchesKey)
        }
        guard !settled, settleTask == nil else { return }
        let delay = settleDelay
        let clock = clock
        settleTask = Task { @MainActor [weak self] in
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.settleTask = nil
            self.markSettled()
        }
    }

    /// Call when the app leaves `.active`. Backgrounding is user-initiated and counts as settled so
    /// iOS reclaiming a suspended background app does not trip safe mode on the next launch.
    public func sceneDidLeaveForeground(toBackground: Bool) {
        guard !isBypassedForAutomatedTesting else { return }
        settleTask?.cancel()
        settleTask = nil
        if toBackground {
            markSettled()
        }
    }

    /// Marks this launch as settled and resets `unfinishedLaunches` to 0.
    public func markSettled() {
        guard !isBypassedForAutomatedTesting, !settled else { return }
        settled = true
        settleTask?.cancel()
        settleTask = nil
        defaults.set(0, forKey: Self.unfinishedLaunchesKey)
    }

    /// Dismisses the one-time safe-mode notice while remaining in safe mode for this launch.
    public func dismissAlert() {
        guard isAlertPending else { return }
        isAlertPending = false
        postChange()
    }

    /// Exits safe mode at the user's request and arms a single-crash return trip until this launch settles.
    public func openNormally() {
        guard !isBypassedForAutomatedTesting else { return }
        defaults.removeObject(forKey: Self.safeModeBuildKey)
        defaults.set(Self.crashThreshold, forKey: Self.unfinishedLaunchesKey)
        settled = false
        countedThisLaunch = true
        isSafeMode = false
        isAlertPending = false
        settleTask?.cancel()
        settleTask = nil
        postChange()
        sceneDidBecomeActive()
    }

    private func postChange() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }
}
