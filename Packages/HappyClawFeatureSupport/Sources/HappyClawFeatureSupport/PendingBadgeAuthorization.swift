import Foundation
import HappyClawCore
#if os(iOS)
import UserNotifications
#elseif canImport(AppKit)
import AppKit
#endif

@MainActor
public protocol PendingBadgeAuthorizing {
    func requestBadgePermission() async throws -> Bool
    func setCount(_ count: Int) async throws
}

@MainActor
public struct SystemPendingBadgeAuthorization: PendingBadgeAuthorizing {
    public init() {}

    public func requestBadgePermission() async throws -> Bool {
        #if os(iOS)
        guard UserNotificationCenterAvailability.isAvailable() else { return false }
        let center = UNUserNotificationCenter.current()
        _ = try await center.requestAuthorization(options: [.badge])
        return await center.notificationSettings().badgeSetting == .enabled
        #else
        return true
        #endif
    }

    public func setCount(_ count: Int) async throws {
        #if os(iOS)
        guard UserNotificationCenterAvailability.isAvailable() else { return }
        try await UNUserNotificationCenter.current().setBadgeCount(count)
        #elseif canImport(AppKit)
        NSApp?.dockTile.badgeLabel = count > 0 ? String(count) : nil
        #endif
    }
}
