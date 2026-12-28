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
        if ProcessInfo.processInfo.arguments.contains("--reset-auth") {
            UITestAuthReset.resetForUITesting()
        }
        #endif
        // Wire HappyClawKit diagnostics before AppEnvironment starts its first restoreSavedSession() request.
        HCDiagnosticsLog.installSharedKitSink()
        HCControlIntentBridge.registerDispatcher { route, trigger in
            try await HappyClawIntentRouter.run(route, send: false, trigger: trigger)
        }
        #if canImport(ActivityKit) && canImport(UIKit)
        AppEnvironment.registerDefaultLiveActivityHost(
            activeInstanceIDsProvider: {
                Activity<HCFleetActivityAttributes>.activities
                    .filter { $0.activityState == .active || $0.activityState == .stale }
                    .map(\.attributes.fleetInstanceId)
            },
            coordinatorFactory: { session, policyCoordinator in
                LiveActivityCoordinator(session: session, policyCoordinator: policyCoordinator)
            }
        )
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
        HappyClawShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            HappyClawSceneView(environment: environment)
        }.commands { HappyClawWindowCommands() }
    }
}
