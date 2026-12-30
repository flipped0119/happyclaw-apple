import HappyClawFeatureSupport
import HappyClawKit

extension AppEnvironment {
    @discardableResult
    func installAppLockSecurityBridge(
        appLock: AppLockCoordinator = .shared,
        extensionStoreProvider: @escaping @Sendable () -> (any CredentialStoring)? = { KeychainStore.extensionStore() }
    ) -> AppLockSecurityRegistration {
        appLockSecurityRegistration?.invalidate()
        let registration = AppLockSecurityBridge.attach(
            environment: self, appLock: appLock, extensionStoreProvider: extensionStoreProvider
        )
        appLockSecurityRegistration = registration
        return registration
    }

    func uninstallAppLockSecurityBridge() {
        appLockSecurityRegistration?.invalidate()
        appLockSecurityRegistration = nil
    }
}
