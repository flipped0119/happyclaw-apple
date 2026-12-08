#if DEBUG
import Foundation
import XCTest
@testable import HappyClawFeatures

final class UITestResetHelperTests: XCTestCase {
    @MainActor
    func testResetForUITestingClearsBookmarksDefaultsKeychainAndOnDiskStores() throws {
        let suiteName = "io.happyclaw.tests.ui-reset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        defaults.set(Data("[]".utf8), forKey: AppStore.bookmarksDefaultsKey)
        defaults.set("ws-1", forKey: AppStore.lastWorkspaceDefaultsKey)
        defaults.set("ws-scoped", forKey: "\(AppStore.lastWorkspaceDefaultsKey).acct-123")
        defaults.set("sess-1", forKey: AppStore.lastSessionDefaultsKey)
        defaults.set("sess-scoped", forKey: "\(AppStore.lastSessionDefaultsKey).acct-123")

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("hc-ui-reset-\(UUID().uuidString)", isDirectory: true)
        let accountsRoot = tempRoot.appendingPathComponent("Accounts/abc123", isDirectory: true)
        let cacheRoot = tempRoot.appendingPathComponent("happyclaw-state", isDirectory: true)
        let outboxRoot = tempRoot.appendingPathComponent("happyclaw-outbox", isDirectory: true)
        try fm.createDirectory(at: accountsRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: outboxRoot, withIntermediateDirectories: true)
        try Data("sqlite".utf8).write(to: accountsRoot.appendingPathComponent("state.sqlite"))
        try Data("{}".utf8).write(to: cacheRoot.appendingPathComponent("workspaces.json"))
        try Data("{}".utf8).write(to: outboxRoot.appendingPathComponent("outbox.json"))
        addTeardownBlock {
            try? fm.removeItem(at: tempRoot)
        }

        var keychainCleared = false
        UITestAuthReset.resetForUITesting(
            userDefaults: defaults,
            fileManager: fm,
            clearKeychain: { keychainCleared = true },
            accountsRootURL: tempRoot.appendingPathComponent("Accounts", isDirectory: true),
            stateCacheRootURL: cacheRoot,
            outboxRootURL: outboxRoot
        )

        XCTAssertTrue(keychainCleared, "resetForUITesting must invoke keychain clearing")
        XCTAssertNil(defaults.object(forKey: AppStore.bookmarksDefaultsKey))
        XCTAssertNil(defaults.object(forKey: AppStore.lastWorkspaceDefaultsKey))
        XCTAssertNil(defaults.object(forKey: "\(AppStore.lastWorkspaceDefaultsKey).acct-123"))
        XCTAssertNil(defaults.object(forKey: AppStore.lastSessionDefaultsKey))
        XCTAssertNil(defaults.object(forKey: "\(AppStore.lastSessionDefaultsKey).acct-123"))
        XCTAssertFalse(fm.fileExists(atPath: tempRoot.appendingPathComponent("Accounts", isDirectory: true).path))
        XCTAssertFalse(fm.fileExists(atPath: cacheRoot.path))
        XCTAssertFalse(fm.fileExists(atPath: outboxRoot.path))
    }
}
#endif
