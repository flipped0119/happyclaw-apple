import AVFoundation
import SwiftUI
#if canImport(QuartzCore)
import QuartzCore
#endif
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatures
import HappyClawKit
import HappyClawFeatureSupport
import HappyClawSession
#if canImport(ActivityKit) && canImport(UIKit)
import ActivityKit
#endif

#if os(iOS)
import UIKit

final class HappyClawAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // A push or background-fetch launch: no scene phase transition will pause the watchdog.
        let launchedInBackground = application.applicationState == .background
        HCCrashDiagnosticsCenter.shared.install(launchedInBackground: launchedInBackground)
        MainActor.assumeIsolated {
            if launchedInBackground {
                HCLaunchGuard.shared.noteBackgroundLaunch()
            } else {
                _ = HCLaunchGuard.shared
            }
            APNsPushCenter.shared.configureNotificationCenterDelegate()
        }
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { @MainActor in
            APNsPushCenter.shared.handleRegisteredDeviceToken(deviceToken)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        Task { @MainActor in
            APNsPushCenter.shared.handleRegistrationError(error)
        }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        guard let signal = HCSilentPushSignal.parse(userInfo: userInfo) else {
            return .noData
        }
        guard let environment = await MainActor.run(body: { AppEnvironment.active }) else {
            return .noData
        }
        switch await environment.handleSilentPushSignal(signal) {
        case .newData:
            return .newData
        case .noData:
            return .noData
        case .failed:
            return .failed
        }
    }
}
#endif

@main
struct HappyClawApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(HappyClawAppDelegate.self) private var appDelegate
    #endif

    @State private var environment: AppEnvironment

    init() {
        #if DEBUG
        Self.silenceConsoleForUITesting()
        if ProcessInfo.processInfo.arguments.contains("--reset-auth") {
            UITestAuthReset.resetForUITesting()
        }
        #endif
        // Wire launch crash-loop guard & HappyClawKit diagnostics before AppEnvironment starts its first restoreSavedSession() request.
        _ = HCLaunchGuard.shared
        HCDiagnosticsLog.installSharedKitSink()
        HCControlIntentBridge.registerDispatcher { route, trigger in
            try await HappyClawIntentRouter.run(route, send: false, trigger: trigger)
        }
        HCSpotlightIndexBridge.registerInvalidator {
            HCSpotlightEntityIndexCoordinator.shared.invalidate()
        }
        if AppLockCoordinator.shared.effectiveIsLocked || AppLockCoordinator.shared.isEnabled {
            HCSpotlightEntityIndexCoordinator.shared.invalidate()
        }
        #if canImport(ActivityKit) && canImport(UIKit)
        LiveActivityController.makeDriver = { HCActivityKitDriver() }
        #endif
        let appEnv = AppEnvironment(voiceRecordingHost: HCVoiceRecordingHost(
            supportsSystemDictation: true,
            requestMicrophonePermission: { await AVAudioApplication.requestRecordPermission() },
            activateAudioSession: {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .measurement, options: .duckOthers)
                try session.setActive(true, options: .notifyOthersOnDeactivation)
            },
            deactivateAudioSession: {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        ))
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-appearance-dark") {
            appEnv.preferences.appearance.appearanceMode = .dark
        }
        #endif
        _environment = State(initialValue: appEnv)
    }

    #if DEBUG
    /// XCTest launches the app with every os_log line copied to stderr, a terminal that xcodebuild reads. XCTest
    /// answers UI queries on the app's main thread and logs each attribute it fetches, so when a busy runner
    /// reads late, the main thread blocks in the write and the query times out (#248). The unified log is unaffected.
    private static func silenceConsoleForUITesting() {
        guard ProcessInfo.processInfo.environment["HC_UITEST_SILENCE_CONSOLE"] == "1" else { return }
        let null = open("/dev/null", O_WRONLY)
        guard null >= 0 else { return }
        dup2(null, STDOUT_FILENO)
        dup2(null, STDERR_FILENO)
        if null > STDERR_FILENO { close(null) }
    }
    #endif

    var body: some Scene {
        WindowGroup {
            HappyClawSceneView(environment: environment)
                .task(priority: .utility) {
                    await HappyClawAppDeferredStartup.shared.runAppShortcutsRefreshIfNeeded()
                }
        }.commands {
            SidebarCommands()
            HappyClawWindowCommands()
        }
    }
}

/// Defers non-first-frame App Shortcuts parameter indexing until after the first frame commits,
/// keeping `HappyClawApp.init()` free of synchronous App Intents IPC on cold launch.
///
/// Coalesces overlapping callers (such as multiple iPadOS scenes launching together) onto a single
/// app-scoped task so cancelling one scene never drops indexing for surviving scenes or leaves a
/// completed refresh unrecorded.
@MainActor
final class HappyClawAppDeferredStartup {
    static let shared = HappyClawAppDeferredStartup()
    private var didCompleteShortcutsRefresh = false
    private var activeTask: Task<Void, Never>?

    /// Suspends until a real display refresh tick (`CADisplayLink`) has fired and the main
    /// RunLoop returns to idle `.default` mode, ensuring cold-start first-frame rendering commits
    /// before App Shortcuts indexing runs.
    static func waitForFirstFrameCommit() async {
        let gate = SingleResumeGate()
        let callbackBox = NextFrameCallbackBox()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                let callback = NextFrameCallback {
                    callbackBox.clear()
                    gate.resume()
                }
                if !callbackBox.install(callback) {
                    callback.invalidate()
                }
            }
        } onCancel: {
            callbackBox.cancel()
            gate.resume()
        }
    }

    func runAppShortcutsRefreshIfNeeded(
        waitForFirstFrame: @escaping @MainActor () async -> Void = { await HappyClawAppDeferredStartup.waitForFirstFrameCommit() },
        refresh: @escaping @Sendable () -> Void = { HappyClawShortcuts.updateAppShortcutParameters() }
    ) async {
        if didCompleteShortcutsRefresh { return }
        let task: Task<Void, Never>
        if let existing = activeTask {
            task = existing
        } else {
            guard !Task.isCancelled else { return }
            let created = Task<Void, Never>(priority: .utility) { @MainActor [weak self] in
                await waitForFirstFrame()
                guard !Task.isCancelled else {
                    self?.activeTask = nil
                    return
                }
                await OffMainWork.run(priority: .utility) {
                    refresh()
                }
                self?.didCompleteShortcutsRefresh = true
                self?.activeTask = nil
            }
            activeTask = created
            task = created
        }
        // Return promptly if THIS scene's `.task` is cancelled, without cancelling the app-scoped
        // `activeTask` shared by surviving scenes.
        let waiter = SingleResumeGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.install(continuation)
                Task { @MainActor in
                    await task.value
                    waiter.resume()
                }
            }
        } onCancel: {
            waiter.resume()
        }
    }
}

private final class SingleResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var alreadyResumed = false

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        let shouldResumeImmediately: Bool = lock.withLock {
            if alreadyResumed { return true }
            self.continuation = continuation
            return false
        }
        if shouldResumeImmediately {
            continuation.resume()
        }
    }

    func resume() {
        let pending: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !alreadyResumed else { return nil }
            alreadyResumed = true
            let current = continuation
            continuation = nil
            return current
        }
        pending?.resume()
    }
}

/// One-shot `CADisplayLink` observer that fires once after a real display frame tick and then
/// hands off on the main RunLoop's idle `.default` mode.
@MainActor
private final class NextFrameCallback: NSObject {
    #if canImport(QuartzCore)
    private var displayLink: CADisplayLink?
    #endif
    private var onFrame: (@MainActor () -> Void)?
    private var isInvalidated = false

    init(onFrame: @escaping @MainActor () -> Void) {
        self.onFrame = onFrame
        super.init()
        #if canImport(QuartzCore)
        let link = CADisplayLink(target: self, selector: #selector(handleFrame(_:)))
        link.add(to: .main, forMode: .common)
        self.displayLink = link
        #else
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                self?.fireIfActive()
            }
        }
        #endif
    }

    #if canImport(QuartzCore)
    @objc private func handleFrame(_ link: CADisplayLink) {
        link.invalidate()
        displayLink = nil
        guard !isInvalidated else { return }
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                self?.fireIfActive()
            }
        }
    }
    #endif

    private func fireIfActive() {
        guard !isInvalidated else { return }
        isInvalidated = true
        let callback = onFrame
        onFrame = nil
        callback?()
    }

    func invalidate() {
        isInvalidated = true
        onFrame = nil
        #if canImport(QuartzCore)
        displayLink?.invalidate()
        displayLink = nil
        #endif
    }
}

/// Thread-safe handle allowing `withTaskCancellationHandler.onCancel` to cancel and invalidate
/// `NextFrameCallback` on `@MainActor` even if cancellation races with installation.
private final class NextFrameCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: NextFrameCallback?
    private var cancelled = false

    func install(_ callback: NextFrameCallback) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            self.callback = callback
            return true
        }
    }

    func clear() {
        lock.withLock {
            callback = nil
        }
    }

    func cancel() {
        let existing: NextFrameCallback? = lock.withLock {
            cancelled = true
            let current = callback
            callback = nil
            return current
        }
        if let existing {
            Task { @MainActor in
                existing.invalidate()
            }
        }
    }
}
