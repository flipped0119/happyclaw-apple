import Foundation

/// RFC-0003 P0-2: composer drafts are written to UserDefaults at most once per pause in typing,
/// not on every keystroke. Each local write normalizes every draft and JSON-encodes them all;
/// doing that per keystroke put an O(drafts) encode plus a defaults write on the typing path.
/// The pending write is flushed when the app goes to the background, when the account session
/// tears down, and whenever something calls `saveLocalDrafts()` directly (sending, switching
/// sessions, cloud merge), so no draft written before those points is lost.
enum HCDraftPersistencePolicy {
    static let localWriteDelay: Duration = .milliseconds(300)
}
