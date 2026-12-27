import HappyClawFeatureSupport
import HappyClawCore
#if DEBUG
import Foundation
import XCTest
@testable import HappyClawFeatures

final class UITestResetHelperTests: XCTestCase {
    @MainActor
    func testResetForUITestingClearsBookmarksDefaultsKeychainAndOnDiskStores() throws {
        let suiteName = "io.happyclaw.tests.ui-reset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suiteName))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let unrelatedKey = "io.happyclaw.tests.unrelated_pref"
        let clearedBaseKeys = [
            AppStore.bookmarksDefaultsKey,
            PersistenceDefaultsKeys.bookmarkDeletions,
            PersistenceDefaultsKeys.draftDeletions,
            AppStore.lastWorkspaceDefaultsKey,
            AppStore.lastSessionDefaultsKey,
            AppStore.lastReadAnchorsDefaultsKey,
            AppStore.localDraftsDefaultsKey,
            AppStore.localPinnedSessionsDefaultsKey,
            AppStore.expandedWorkspacesDefaultsKey,
            PreferencesStore.appearanceDefaultsKey,
            PreferencesStore.appearanceUpdatedAtDefaultsKey,
        ]
        for key in clearedBaseKeys {
            defaults.set("base-\(key)", forKey: key)
            defaults.set("scoped-\(key)", forKey: "\(key).acct-123")
        }
        defaults.set("keep-me", forKey: unrelatedKey)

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
        for key in clearedBaseKeys {
            XCTAssertNil(defaults.object(forKey: key), "Expected exact key \(key) to be removed")
            XCTAssertNil(defaults.object(forKey: "\(key).acct-123"), "Expected scoped key \(key).acct-123 to be removed")
        }
        XCTAssertEqual(defaults.string(forKey: unrelatedKey), "keep-me", "Unrelated defaults keys must be preserved")
        XCTAssertFalse(fm.fileExists(atPath: tempRoot.appendingPathComponent("Accounts", isDirectory: true).path))
        XCTAssertFalse(fm.fileExists(atPath: cacheRoot.path))
        XCTAssertFalse(fm.fileExists(atPath: outboxRoot.path))
    }
}
#endif
