#if DEBUG
import Foundation
import HappyClawKit
import HappyClawSession

/// Clears persisted auth credentials, server bookmarks, disk caches, and account-scoped SQLite stores
/// before `AppStore` initializes during `--reset-auth` UI tests.
public enum UITestAuthReset {
    private static let bookmarkDeletionsKey = "happyclaw.bookmark_deletions.v1"

    /// Wipes all persisted auth and local cache state so an XCUITest starts from a deterministic signed-out state.
    @MainActor
    public static func resetForUITesting(
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        clearKeychain: (() -> Void)? = nil,
        accountsRootURL: URL? = nil,
        stateCacheRootURL: URL? = nil,
        outboxRootURL: URL? = nil
    ) {
        if let clearKeychain {
            clearKeychain()
        } else {
            KeychainStore().clear()
            KeychainStore.extensionStore()?.clear()
        }

        let keysToClear = [
            AppStore.bookmarksDefaultsKey,
            bookmarkDeletionsKey,
            AppStore.lastWorkspaceDefaultsKey,
            AppStore.lastSessionDefaultsKey,
            AppStore.lastReadAnchorsDefaultsKey,
            AppStore.localDraftsDefaultsKey,
            AppStore.localPinnedSessionsDefaultsKey,
            AppStore.expandedWorkspacesDefaultsKey,
        ]
        let existingKeys = Array(userDefaults.dictionaryRepresentation().keys)
        for baseKey in keysToClear {
            userDefaults.removeObject(forKey: baseKey)
            let scopedPrefix = "\(baseKey)."
            for existing in existingKeys where existing.hasPrefix(scopedPrefix) {
                userDefaults.removeObject(forKey: existing)
            }
        }

        let resolvedAccountsRoot = accountsRootURL ?? (try? AccountDirectoryManager.defaultAccountsRootURL())
        let resolvedStateCacheRoot = stateCacheRootURL ?? fileManager
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("happyclaw-state", isDirectory: true)
        let resolvedOutboxRoot = outboxRootURL ?? fileManager
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("happyclaw-outbox", isDirectory: true)

        for dir in [resolvedAccountsRoot, resolvedStateCacheRoot, resolvedOutboxRoot].compactMap({ $0 }) {
            if fileManager.fileExists(atPath: dir.path) {
                try? fileManager.removeItem(at: dir)
            }
        }
    }
}
#endif
