import Foundation
import Testing
@testable import HappyClawFeatures

@Suite("UNUserNotificationCenter host guard")
struct UserNotificationCenterAvailabilityTests {
    @Test("Only app and app-extension bundles may touch UNUserNotificationCenter")
    func onlyAppBundlesAreAvailable() {
        #expect(UserNotificationCenterAvailability.isAvailable(bundleURL: URL(fileURLWithPath: "/x/HappyClaw.app")))
        #expect(UserNotificationCenterAvailability.isAvailable(bundleURL: URL(fileURLWithPath: "/x/Share.APPEX/")))
        #expect(!UserNotificationCenterAvailability.isAvailable(bundleURL: URL(fileURLWithPath: "/Xcode.app/Contents/Developer/Library/Xcode/Agents")))
        #expect(!UserNotificationCenterAvailability.isAvailable(bundleURL: URL(fileURLWithPath: "/x/Tests.xctest")))
    }

    @Test("Hostless test runner never reaches UNUserNotificationCenter (regression: ObjC crash on iOS simulator)")
    @MainActor
    func hostlessRunnerIsGuarded() async throws {
        #expect(!UserNotificationCenterAvailability.isAvailable())
        let badge = SystemPendingBadgeAuthorization()
        try await badge.setCount(3)
        #expect(try await badge.requestBadgePermission() == false || !isIOS)
    }

    private var isIOS: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }
}
