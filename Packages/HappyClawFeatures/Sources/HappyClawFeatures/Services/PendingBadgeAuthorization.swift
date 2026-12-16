import Foundation
#if os(iOS)
import UserNotifications
#endif

@MainActor
protocol PendingBadgeAuthorizing {
    func requestBadgePermission() async throws -> Bool
    func setCount(_ count: Int) async throws
}
@MainActor
struct SystemPendingBadgeAuthorization: PendingBadgeAuthorizing {
    func requestBadgePermission() async throws -> Bool {
        #if os(iOS)
        guard UserNotificationCenterAvailability.isAvailable() else { return false }
        let center = UNUserNotificationCenter.current()
        _ = try await center.requestAuthorization(options: [.badge])
        return await center.notificationSettings().badgeSetting == .enabled
        #else
        return true
        #endif
    }
    func setCount(_ count: Int) async throws {
        #if os(iOS)
        guard UserNotificationCenterAvailability.isAvailable() else { return }
        try await UNUserNotificationCenter.current().setBadgeCount(count)
        #endif
    }
}
