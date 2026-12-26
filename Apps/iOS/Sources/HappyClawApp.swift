import AVFoundation
import SwiftUI
import HappyClawDiagnostics
import HappyClawFeatures
import HappyClawKit
import HappyClawFeatureSupport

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
