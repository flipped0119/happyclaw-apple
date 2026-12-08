# Changelog

User-facing changes. 中文版见 [CHANGELOG.zh-CN.md](CHANGELOG.zh-CN.md); a pull request updates both files with matching entries.

How to write an entry:

- One line per change, in words a user understands: what they can do now, or what changed for them. No implementation details. End with the pull request number, for example "Filter the session list by workspace (#123)".
- Put it under **Unreleased**, in one of these sections: **Upgrade notes** (anything a user must notice or do after upgrading, such as signing in again, a reset setting or a new minimum OS version), **New** (new features), **Improvements** (existing features that got easier or faster), **Fixes** (bugs and crashes). Leave a section empty when it has nothing.
- Internal-only changes (CI, tests, refactoring, docs) get no entry.
- At release time, rename **Unreleased** to the version and date (for example `## 0.5.0 (Build 70) — 2026-12-20`) in both files and start a new empty **Unreleased**.

## Unreleased

### Upgrade notes

### New

### Improvements

### Fixes

- Stop the iPad chat message list from repeatedly rebuilding after unlocking App Lock when returning to a long conversation
