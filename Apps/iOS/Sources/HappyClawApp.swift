import SwiftUI
import HappyClawDiagnostics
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
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--reset-auth") {
            KeychainStore().clear()
            KeychainStore.extensionStore()?.clear()
            UserDefaults.standard.removeObject(forKey: "happyclaw.ios.server_bookmarks.v1")
        }
        #endif
        // Wire HappyClawKit diagnostics before AppStore() starts its first restoreSavedSession() request.
        HCDiagnosticsLog.installSharedKitSink()
        let shared = AppStore()
        _store = State(initialValue: shared)
        HappyClawIntentRouter.store = shared
        HappyClawShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            HappyClawSceneView(sharedStore: store)
        }.commands { HappyClawWindowCommands() }
    }
}
