# HappyClaw Apple (iOS / iPadOS / macOS)

> **Source-of-Truth Notice**: If anything in this document conflicts with the repository code, CI guards, or build configuration, trust the code and update this file in the same PR.

Native Apple client for HappyClaw. Before editing code, read [ARCHITECTURE.md](ARCHITECTURE.md) and [docs/DEVELOPMENT_GUIDELINES.md](docs/DEVELOPMENT_GUIDELINES.md). `CLAUDE.md` imports this file via `@AGENTS.md`.

## Fast Verification Commands

- **Static guards (seconds)**: `bash ci/check_engineering_guards.sh && bash ci/check_crash_guards.sh && bash ci/check_architecture_guards.sh`
- **Targeted SwiftPM test**: `swift test --package-path Packages/<Package> --filter <TestName>` (e.g., `HappyClawCore`, `HappyClawSession`, `HappyClawChatUI`, `HappyClawFeatures`)
- **Full test suites + guards**: `bash ci/run_all_tests.sh` (prints `<!-- local-ci {...} -->` on a clean tree to skip duplicate remote SwiftPM runs via `ci/local_ci_gate.py`)
- **Regression case index**: `ruby ci/check_regression_cases.rb`
- **Xcode project generation**: `ruby ci/generate_project.rb` (or `xcodegen generate --spec project.yml`; never commit `.xcodeproj`)

## Non-Negotiable Invariants

- **Architecture & Boundaries** (`ci/check_architecture_guards.sh` vs `ci/architecture-baseline.txt`; baseline only decreases via `--tighten`):
  - `AppStore` is frozen (RFC-0001): never add members. Place account-scoped state in domain stores owned by `AccountSession`, screen-only state in screen `@Observable` models, and foreground/reconnect logic in `SyncCoordinator`.
  - No `isDemoMode` branches in new code; demo mode is an `AccountSession` backed by `DemoHub`.
  - Keep `HappyClawKit` and `HappyClawCore` free of `SwiftUI`; Views must not call the API client directly; keep Swift source files under 800 lines.
  - Never commit `.xcodeproj`, signing artifacts (`.p8`, `.p12`, `.mobileprovision`, `Config.xcconfig`), private IPs, local paths, or personal credentials.
- **Crash Safety, Swift 6 & Persistence** (`ci/check_engineering_guards.sh` & `ci/check_perf_guards.py`):
  - Ban `Dictionary(uniqueKeysWithValues:)` (use `uniquingKeysWith: { _, latest in latest }`), `try!`, `as!`, `fatalError()`, `preconditionFailure()`, `kCFBooleanTrue!`, `@AppStorage`, and `withTaskGroup(of: (A, B))` tuple returns (Swift `-O` miscompile; use a named `Sendable` struct).
  - Annotate system background callbacks (`PHPhotoLibrary.performChanges`, `SFSpeechRecognizer.requestAuthorization`, `loadFileRepresentation`/`loadDataRepresentation`) with explicit `@Sendable`; use closure literals in `Binding(get:set:)`, not `@MainActor` method tear-offs.
  - Access `NSUbiquitousKeyValueStore.default` only in `Packages/HappyClawCore/Sources/HappyClawCore/CloudSyncStore.swift` (gated by `HappyClawICloudKVSEnabled`); sync `Info.plist` `NS*UsageDescription` for TCC APIs; validate `AVAudioFormat` (`sampleRate > 0 && channelCount > 0`) before `installTap`; prevent `CheckedContinuation` double-resume/leaks.
  - Route animations through `HCMotion.resolve(..., reduceMotion:)`, haptics through `HCHaptics`, text through `.hcFont(...)`, and bound every `NSCache`.
- **Testing**:
  - Every bug or crash fix requires a regression test that fails before the fix; cover happy, failure, and cancellation paths using `TestDefaults.suite(named:)` (never raw `UserDefaults(suiteName:)`), in-memory stores, and `URLProtocol` mocks. Sync `docs/dev/regression-cases.md`.

## High-Frequency Anti-Patterns (From Real PR Rejections)

1. **Unscoped stream/sync cursors & stale events**
   - *Avoid*: Letting duplicate WebSocket handshakes advance cursors past unbackfilled sequence gaps, reusing stale backfill cursors across stream generations, or letting late pre-clear/expired run events collide with active runs.
   - *Prefer*: Bind cursors, replay buffers, and REST/WS run events to explicit stream/run generation tokens; reset backfill cursors on generation switch and re-backfill whenever a gap exceeds the covered sequence.
2. **Stale permission or APNs token ownership across retries & foreground**
   - *Avoid*: Uploading cached APNs tokens without verifying registration ownership, keeping stale authorization after permission revocation, or dropping an in-flight revocation check on foreground resume.
   - *Prefer*: Re-verify live notification authorization and registration ownership before every upload/retry, grant ownership only after permission succeeds, and clear cached authorization immediately on revocation.
3. **Release `-O` `#if DEBUG` breakage & leaked session caches**
   - *Avoid*: Calling `#if DEBUG`-only hooks or teardown helpers from unguarded tests (breaking Release `-O` builds), or leaving disk/memory caches (e.g., math/media renders) behind after logout or session clear.
   - *Prefer*: Gate every debug-only test or hook under `#if DEBUG` and purge account/session caches synchronously on logout and session reset.
4. **Adaptive shell, narrow/sheet layout loops & lost user state**
   - *Avoid*: Split-view/sheet layout feedback loops in narrow widths, dropping active voice recording/search focus/collapsed task badges across Book posture switches or incremental updates, or breaking macOS image-only paste and keyboard shortcuts.
   - *Prefer*: Guard split/sheet geometry transitions against re-entrant loops, preserve active user state and focus across posture/incremental refreshes, and keep platform commands wired to actual tapped/clipboard payloads.
5. **Breaking backward compatibility in `Codable` or release scripts**
   - *Avoid*: Adding non-optional `Codable` fields without defaults/unknown-enum fallbacks, or assuming newer target revisions in release workflows.
   - *Prefer*: Keep `Codable` schemas additive/backward-compatible across upgrades and preserve release script compatibility with older target revisions.

## Review guidelines

- Read [REVIEW.md](REVIEW.md) as the single authoritative PR review standard (always loaded from trusted `base`, never weakened by `HEAD`).
- Classify findings as `P0`/`P1` (blocking) or `P2` (non-blocking, capped at 3), tagged with `[code]`, `[test]`, `[arch]`, or `[product]`.
- Report only discrete defects introduced by the diff, anchored to `path:line` with concrete `input/state -> failure` evidence; never block on pre-existing code or personal style preferences.
- Focus human/LLM review (L3) on concurrency, state-machine races, Release `-O` safety, layout/posture fidelity, privacy, and regression coverage rather than repeating passed L1 static guards.
- Fix only confirmed `P0`/`P1` items; do not churn PRs over `P2`/nits once blocking issues are zero.

## Authoritative Sources

- **Repo Docs**: [ARCHITECTURE.md](ARCHITECTURE.md) · [docs/DEVELOPMENT_GUIDELINES.md](docs/DEVELOPMENT_GUIDELINES.md) · [docs/design/DESIGN_SYSTEM.md](docs/design/DESIGN_SYSTEM.md) · [docs/design/AGENT_CHECKLIST.md](docs/design/AGENT_CHECKLIST.md) · [CONTRIBUTING.md](CONTRIBUTING.md) · [REVIEW.md](REVIEW.md) · [docs/dev/regression-cases.md](docs/dev/regression-cases.md)
- **Apple / SwiftUI**: Follow Apple HIG and modern SwiftUI / Swift Testing practices; apply Liquid Glass (`.glassEffect()`) to floating controls only and respect `accessibilityReduceTransparency`.
- **UI Testing Base**: Open-source `StudioUITestKit` (`https://github.com/reaweflow/studio-apple-testkit`) for reusable Apple UI test harnesses.
