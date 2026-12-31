# Changelog

User-facing changes. 中文版见 [CHANGELOG.zh-CN.md](CHANGELOG.zh-CN.md); a pull request updates both files with matching entries.

How to write an entry:

- One line per change, in words a user understands: what they can do now, or what changed for them. No implementation details. End with the pull request number, for example "Filter the session list by workspace (#123)".
- Put it under **Unreleased**, in one of these sections: **Upgrade notes** (anything a user must notice or do after upgrading, such as signing in again, a reset setting or a new minimum OS version), **New** (new features), **Improvements** (existing features that got easier or faster), **Fixes** (bugs and crashes). Leave a section empty when it has nothing.
- Internal-only changes (CI, tests, refactoring, docs) get no entry.
- At release time, rename **Unreleased** to the version and date (for example `## 0.5.0 (Build 70) — 2026-12-20`) in both files and start a new empty **Unreleased**.

## Unreleased

### Upgrade notes

- iCloud Keychain no longer syncs login tokens (only server URL and username are synced); after upgrading, other devices need to sign in again once, and older un-upgraded devices will be signed out once the iCloud token cleanup syncs (simply sign in again) (#115)

### New

### Improvements

- Reply share images are redrawn as a desktop-style card that widens for tables and code: headings, nested and task lists, quotes, bordered tables, highlighted code, formulas and images render like the chat, long replies export whole, and a phone-width layout and dark appearance are available
- Code blocks over 60 lines start collapsed to their first 30 lines with "Show all N lines" (a block you watched stream stays open, and share images keep every line); scrolling past code blocks hundreds or thousands of lines long, and streaming them, no longer stutters
- When sharing a reply, very long code blocks are shown in full as plain text instead of taking extra time to apply syntax highlighting (#203)
- Very long LaTeX formulas are shown as complete source text instead of being reformatted while the conversation is drawn (#205)

- Turning off haptic feedback in Settings now silences every tactile response across the app, Force Touch trackpads on macOS provide subtle haptic ticks, and animations consistently respect Reduce Motion (#141, #157)

- App Lock now protects the Share Extension before any network access, hides session titles on widgets while locked, suppresses foreground notification banners while locked, and persists lock state in the Keychain to prevent UserDefaults tampering on macOS (#115)

- The platform menu makes it clearer which features you can use in the app and which settings open in the browser (#144)

- Switching accounts or signing out now cleanly isolates per-account sessions and cancels in-flight background work, and multi-window notification/shortcut links route directly to the matching active window without triggering duplicate refreshes (#82, #140)

- Conversations and recent messages now persist in per-account local SQLite storage for instant offline cold launch and offline A → B → A account switching, pending messages survive 401 session expiry and resume sending automatically after signing back in, and returning from background refreshes workspaces and session lists alongside visible chats in a single pass (#80, #111, #113)
- Agent profiles, usage summaries, and local diagnostics load when you open their pages. View balances and manage billing on the Web; local usage totals remain available in the app (#149)

- Workspace memory loads when you open its page; switching conversations in the same workspace no longer refetches background work items (#150)

### Fixes

- Background tasks whose parent conversation is already loaded now wait for it while other workspaces page instead of appearing briefly on their own (#304)
- Pinned background tasks stay visible so they can be unpinned both before task details load and while their parent conversation is behind another workspace's page (#304)

- Returning to the app from the background—including in Dark Mode with the keyboard open, after the system reclaims a background window, or after closing and reopening the app—now keeps your current conversation on screen and loads messages received while away, and deleting a conversation only updates windows viewing it without switching other open windows (#139, #158)

- When you unpin a conversation on the Web, the app reflects it on the next refresh instead of restoring an older pin from iCloud (#151)

- Pausing or resuming an automation now keeps the confirmed state even if refreshing the list fails (#152)
