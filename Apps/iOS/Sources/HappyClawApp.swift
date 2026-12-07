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

    @State private var store: AppStore

    init() {
        let environment = AppEnvironment()
        let shared = AppStore(environment: environment)
        _store = State(initialValue: shared)
        WatchPhoneCoordinator.shared.start(environment: environment)
        HappyClawIntentRouter.store = shared
        HappyClawShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            HappyClawSceneView(sharedStore: store)
        }.commands { HappyClawWindowCommands() }
    }
}
