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
- **Crash Safety, Swift 6 & Persistence** (`ci/check_engineering_guards.sh`, `ci/check_perf_guards.py`, `ci/check_binary_symbols.sh`):
  - Ban `Dictionary(uniqueKeysWithValues:)` (use `uniquingKeysWith: { _, latest in latest }`), `try!`, `as!`, `fatalError()`, `preconditionFailure()`, `kCFBooleanTrue!`, `@AppStorage`, and `withTaskGroup(of: (A, B))` tuple returns (Swift `-O` miscompile; use a named `Sendable` struct).
  - Guard Obj-C/runtime traps: verify `JSONSerialization.isValidJSONObject` before `JSONSerialization.data(withJSONObject:)`; check `UserNotificationCenterAvailability.isAvailable()` before `UNUserNotificationCenter.current()` (hostless `xctest` throws); clamp finite floats before `Int(...)`; compare `Date.timeIntervalSinceReferenceDate` instead of `Date >=`/`<=` (avoids Xcode 27.2 `@backDeployed` weak-import `0x0` crash).
  - Annotate system background callbacks (`PHPhotoLibrary.performChanges`, `SFSpeechRecognizer.requestAuthorization`, `loadFileRepresentation`/`loadDataRepresentation`) with `@Sendable`; use closure literals in `Binding(get:set:)`; ban `UNUserNotificationCenterDelegate` `async` methods, `Button(configuration).buttonStyle(.glass)`, and `.toolbarVisibility(..., for: .tabBar)`.
  - Access `NSUbiquitousKeyValueStore.default` only in `Packages/HappyClawCore/Sources/HappyClawCore/CloudSyncStore.swift` (gated by `HappyClawICloudKVSEnabled`); sync `Info.plist` `NS*UsageDescription` for TCC APIs; validate `AVAudioFormat` (`sampleRate > 0 && channelCount > 0`) before `installTap`; prevent `CheckedContinuation` double-resume/leaks.
  - Route animations through `HCMotion.resolve(..., reduceMotion:)`, haptics through `HCHaptics`, text through `.hcFont(...)`, and bound every `NSCache`.
- **Testing**:
  - Every bug or crash fix requires a regression test that fails before the fix; cover happy, failure, and cancellation paths using in-memory stores, `URLProtocol` mocks, `TestDefaults.suite(named:)` whenever tests touch preferences (never raw `UserDefaults(suiteName:)`), and `XCUIApplication.happyClaw()` for UI tests. Sync `docs/dev/regression-cases.md`.

## High-Frequency Anti-Patterns (From Real PR Rejections & Crash Fixes)

1. **Zero `UISplitViewController` / `NavigationSplitView` on UIKit & lossless Duo Book Posture**
   - *Avoid*: Mounting `UISplitViewController` or `NavigationSplitView` on iOS/iPadOS/Duo (triggers `_UISplitViewControllerAdaptiveImpl._solveLayout` 4 GB OOM loops on fold/rotate/sheets), destroying live views via SwiftUI `if isBookPosture`, or reacting to hinge jitter without deadzone.
   - *Prefer*: Use persistent `HCDuoHomeController` (floating glass drawer + `UIArrangementViewController` reparenting with `0.035 rad` hinge deadzone) and single-column `NavigationStack` in sheets; restrict `NavigationSplitView` to macOS standalone wide windows (`>= 640pt`), preserving recording, IME, search, and collapsed task badges across posture switches.
2. **SwiftUI `Transferable` / `.fileExporter` crashes & Debug stack / hot-path stalls**
   - *Avoid*: Passing optional, empty, all-dot, or separator-containing filenames to `.fileExporter(defaultFilename:)` or omitting `Transferable.suggestedFileName` (throws `NSFileWrapper` `NSInvalidArgumentException`), nesting sheets/observers in one screen `body` (Debug stack `> 512 KB`), binding per-row `openURL`, or doing O(n²)/O(n³)/ImageIO/Base64 work on the main thread.
   - *Prefer*: Sanitize all export/share filenames via `HCTransferableFilename`, extract sheets/presenters into sibling `.background` leaves (`< 512 KB`), lift `openURL` to list scope, and use single-pass linear parsing with off-main-thread decoding.
3. **Release `-O` link/symbol traps, `#if DEBUG` leaks & offline WebKit/cache teardown**
   - *Avoid*: Putting `if #available` inside `@ToolbarContentBuilder` (unexported `buildLimitedAvailability` Release `-O` link failure), referencing `#if DEBUG` hooks from unguarded tests, or leaving KaTeX/WebKit/media caches behind across logout or WebContent crashes.
   - *Prefer*: Hoist `#available` to `@ViewBuilder` (e.g., `.hcToolbar`), wrap debug-only tests/helpers in `#if DEBUG`, and enforce zero-network isolation, WebContent-crash recovery, and synchronous logout/reset purge on offline `WKWebView` renderers.
4. **Unscoped stream/sync cursors, persistence order & stale events**
   - *Avoid*: Advancing WebSocket resume cursors before SQLite persistence succeeds, letting duplicate handshakes or stale pre-clear/expired run events advance past gaps or kill active runs, or letting stale REST/evicted-chat pages resurrect deleted messages.
   - *Prefer*: Bind cursors, replay buffers, and REST/WS run events to explicit stream/run generation tokens; advance resume cursors only after persistence ACK; apply tombstones to both memory and SQLite writes.
5. **Account ownership quarantine, APNs permission races & AppLock/Intents fencing**
   - *Avoid*: Uploading cached APNs tokens without live permission/ownership checks, committing new `accountUserId` or scheduling disk wipes before isolating unowned drafts/SQLite ownership, skipping AppLock grace checks in `MenuBarExtra`/deferred restores, or reading mutable selection across async waits in App Intents.
   - *Prefer*: Re-verify live notification permission and ownership on every upload/retry (clearing immediately on revocation); persist conservative quarantine intent before async verification; enforce AppLock grace across all entry points; bind immutable account/send targets in App Intents.
6. **iOS 26/27 safe areas, scroll edges, Liquid Glass & platform input parity**
   - *Avoid*: Pairing `.hcSafeAreaBar(edge: .top)` with `.ignoresSafeArea(.container, edges: .top)` without `contentInset.top` compensation, leaving `.scrollEdgeEffectStyle` at `.automatic` (hard-clips under `NavigationStack`), nesting `.glassEffect()` or forcing `.colorScheme` over glass, treating `horizontalSizeClass == .regular` as desktop, or breaking macOS `NSTextView` image-only paste and iPad hardware Return vs floating soft keyboard.
   - *Prefer*: Measure and compensate outer top/bottom safe areas explicitly, apply `.hcSoftScrollEdge()`, inherit environment `colorScheme` on floating glass only, gate desktop layout on `HCPlatform.isMac`, use native macOS sidebar `List` + `HCComposerMacTextView`, and route iPad hardware Return via `pressesBegan`/`HCComposerHardwareReturnPolicy`.
7. **Accessibility containers, 44pt hit targets & view identity**
   - *Avoid*: Attaching `.accessibilityIdentifier` to a container without `.accessibilityElement(children: .contain)`, shrinking capsule/badge/toolbar targets below 44×44pt or clipping corners with `.contentShape(Circle())`, leaving covered views reachable by VoiceOver under open drawers, or branching `.presentationDetents` (resetting sheet identity).
   - *Prefer*: Pair container IDs with `.accessibilityElement(children: .contain)`, enforce 44×44pt `.contentShape(Rectangle())` hit targets, hide obscured VoiceOver elements while overlays are open, expose VoiceOver selected/expanded states, and unify modifier branches.
8. **Backward compatibility in `Codable` & release scripts**
   - *Avoid*: Adding non-optional `Codable` fields without defaults/unknown-enum fallbacks, or assuming newer script flags when release workflows check out older target revisions.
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
