import Foundation

/// Shared `UserDefaults` keys referenced by both `AppStore` and `UITestAuthReset` so
/// test cleanup stays statically locked to production persistence keys.
public enum PersistenceDefaultsKeys {
    public static let bookmarkDeletions = "happyclaw.bookmark_deletions.v1"
    public static let draftDeletions = "happyclaw.draft_deletions.v1"
}
