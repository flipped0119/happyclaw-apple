import Foundation

/// Shared `UserDefaults` keys and strongly-typed `PrefKey` descriptors referenced by
/// `PreferencesStore`, `AppStore`, and `UITestAuthReset` so production reads/writes and test
/// cleanup stay statically locked to one source of truth.
public enum PersistenceDefaultsKeys {
    public static let bookmarkDeletions = "happyclaw.bookmark_deletions.v1"
    public static let draftDeletions = "happyclaw.draft_deletions.v1"

    public static let appearanceData = PrefKey<Data?>("happyclaw.ios.appearance.v1")
    public static let appearanceUpdatedAt = PrefKey<Double>("happyclaw.ios.appearance_updated_at.v1", default: 0)
    public static let hapticsEnabled = PrefKey<Bool>("happyclaw.ios.haptics_enabled.v1", default: true)
    public static let iCloudSyncEnabled = PrefKey<Bool>("happyclaw.ios.icloud_sync_enabled.v1", default: true)
    public static let iCloudKeychainEnabled = PrefKey<Bool?>("happyclaw.ios.icloud_keychain_enabled.v1", default: nil)
    public static let liveActivitiesEnabled = PrefKey<Bool>("happyclaw.ios.live_activities_enabled.v1", default: true)
    public static let pendingBadgeEnabledKey = "happyclaw.pending_badge_enabled.v1"
    public static let pendingBadgeEnabled = PrefKey<Bool?>(pendingBadgeEnabledKey, default: nil)
    public static let hasAutoPromptedNotificationPermission = PrefKey<Bool>(
        "happyclaw.ios.has_auto_prompted_notification_permission.v1",
        default: false
    )
    public static let bookmarksData = PrefKey<Data?>("happyclaw.ios.server_bookmarks.v1")
    public static let bookmarkDeletionsPref = PrefKey<[String: TimeInterval]>(bookmarkDeletions, default: [:])
    public static let draftDeletionsPref = PrefKey<[String: TimeInterval]>(draftDeletions, default: [:])
}
