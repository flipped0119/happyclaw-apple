import AVFoundation
import SwiftUI
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatures
import HappyClawKit
import HappyClawFeatureSupport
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
        HCCrashDiagnosticsCenter.shared.install(launchedInBackground: application.applicationState == .background)
        MainActor.assumeIsolated {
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
        // Wire HappyClawKit diagnostics before AppEnvironment starts its first restoreSavedSession() request.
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
        if ProcessInfo.processInfo.arguments.contains("--ui-classic-chat-chrome") {
            appEnv.preferences.appearance.compactFloatingChrome = false
        }
        #endif
        _environment = State(initialValue: appEnv)
        HappyClawShortcuts.updateAppShortcutParameters()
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
        }.commands { HappyClawWindowCommands() }
    }
}
