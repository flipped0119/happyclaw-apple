import SwiftUI
import HappyClawFeatures
import HappyClawKit

#if os(iOS)
import UIKit

final class HappyClawAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        HCCrashDiagnosticsCenter.shared.install()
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
        let environment = AppEnvironment()
        // The first owner store installs itself as the current session's owner and restores it.
        _ = AppStore(environment: environment)
        _environment = State(initialValue: environment)
        WatchPhoneCoordinator.shared.start(environment: environment)
        HappyClawIntentRouter.environment = environment
        HappyClawShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            HappyClawSessionScene(environment: environment)
        }.commands { HappyClawWindowCommands() }
    }
}
