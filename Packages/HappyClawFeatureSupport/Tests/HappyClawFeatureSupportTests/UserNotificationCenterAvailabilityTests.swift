import Foundation
import HappyClawCore
import Testing
@testable import HappyClawFeatureSupport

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
        // This package's test scheme has no host app; if one is ever added, this premise changes.
        #expect(!UserNotificationCenterAvailability.isAvailable())
        let badge = SystemPendingBadgeAuthorization()
        try await badge.setCount(3)
        #if os(iOS)
        #expect(try await badge.requestBadgePermission() == false)
        #endif
    }
}
