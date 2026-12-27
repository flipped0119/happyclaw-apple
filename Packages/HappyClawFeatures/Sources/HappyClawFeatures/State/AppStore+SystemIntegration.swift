import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawFeatureSupport

extension AppStore {
    public var systemSnapshot: HCSystemSnapshot {
        SystemIntegrationCoordinator.systemSnapshot(for: self)
    }

    public func publishSystemSnapshot(appLock: AppLockCoordinator = .shared) {
        SystemIntegrationCoordinator.publishSystemSnapshot(for: self, appLock: appLock)
    }

    func publishEmptySystemSnapshot() {
        SystemIntegrationCoordinator.publishEmptySystemSnapshot(for: self)
    }

    func mirrorExtensionCredentials(appLock: AppLockCoordinator = .shared, credentials: ServerCredentials? = nil) {
        SystemIntegrationCoordinator.mirrorExtensionCredentials(for: self, appLock: appLock, credentials: credentials)
    }

    @discardableResult
    public func performSystemRoute(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        loadSessionContent: Bool = true
    ) async -> Bool {
        await SystemIntegrationCoordinator.performSystemRoute(
            route, send: send, appLock: appLock, loadSessionContent: loadSessionContent, on: self
        )
    }

    public func consumePendingSystemRoute(appLock: AppLockCoordinator? = nil) async {
        await SystemIntegrationCoordinator.consumePendingSystemRoute(for: self, appLock: appLock)
    }

    public var pendingLockedPairingLink: HCPairingLink? {
        SystemIntegrationCoordinator.pendingLockedPairingLink(for: self)
    }

    public func consumePendingAppLockActions(appLock: AppLockCoordinator? = nil) async {
        await SystemIntegrationCoordinator.consumePendingAppLockActions(for: self, appLock: appLock)
    }

    func storePendingLockedPairingLink(_ link: HCPairingLink, appLock: AppLockCoordinator) {
        SystemIntegrationCoordinator.storePendingLockedPairingLink(link, for: self, appLock: appLock)
    }

    func clearPendingLockedPairingLink() {
        SystemIntegrationCoordinator.clearPendingLockedPairingLink(for: self)
    }

    func schedulePendingAppLockDrain(on appLock: AppLockCoordinator) {
        SystemIntegrationCoordinator.schedulePendingAppLockDrain(for: self, on: appLock)
    }

    public var systemIdentityGeneration: UUID { loginGeneration }
}
