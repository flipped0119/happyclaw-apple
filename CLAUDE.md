# HappyClaw Apple (iOS / iPadOS / macOS)

Native Apple client for HappyClaw. Before editing code, read `ARCHITECTURE.md` (target architecture & ownership) and `docs/DEVELOPMENT_GUIDELINES.md`.

## Non-Negotiable Invariants

- **Architecture & Boundaries** (enforced by `ci/check_architecture_guards.sh` against `ci/architecture-baseline.txt`; baseline only decreases via `--tighten`):
  - `AppStore` is frozen (RFC-0001): never add members. Put account-scoped state in domain stores owned by `AccountSession`, screen-only state in screen `@Observable` models, and foreground/reconnect logic in `SyncCoordinator`.
  - No `isDemoMode` branches in new code; demo mode is an `AccountSession` backed by `DemoHub`.
  - Keep `HappyClawKit` and `HappyClawCore` free of `SwiftUI`; Views must not call the API client directly; keep Swift source files under 800 lines.
  - Never commit `.xcodeproj` (edit `project.yml`), signing artifacts (`.p8`, `.p12`, `.mobileprovision`, `Config.xcconfig`), private IPs, or personal credentials.
- **Crash Safety & Persistence** (`ci/check_engineering_guards.sh` & `ci/check_crash_guards.sh`):
  - Ban `Dictionary(uniqueKeysWithValues:)` (use `uniquingKeysWith: { _, latest in latest }`), `try!`, `as!`, `fatalError()`, `preconditionFailure()`, and `kCFBooleanTrue!` in production sources.
  - Access `NSUbiquitousKeyValueStore.default` only inside `Packages/HappyClawCore/Sources/HappyClawCore/CloudSyncStore.swift` (gated by `HappyClawICloudKVSEnabled`).
  - Sync `Apps/iOS/Info.plist` `NS*UsageDescription` for TCC-protected APIs (`LAContext`, `AVAudioEngine`, `SFSpeechRecognizer`, `AVCaptureDevice`, `PhotosPicker`). Validate `AVAudioFormat` (`sampleRate > 0 && channelCount > 0`) before `installTap` and prevent `CheckedContinuation` double-resume/leaks.
  - Keep `Codable` models backward-compatible across upgrades (optional/defaulted fields, unknown enum fallback).
- **Testing**:
  - Every bug/crash fix requires a regression test that fails before the fix; cover happy and failure/cancellation paths with `TestDefaults.suite(named:)` (never raw `UserDefaults(suiteName:)`), in-memory stores, and `URLProtocol` mocks. Sync `docs/dev/regression-cases.md` (`ruby ci/check_regression_cases.rb`).

## Core Commands

- `bash ci/check_engineering_guards.sh && bash ci/check_crash_guards.sh && bash ci/check_architecture_guards.sh` — static crash-safety, privacy, UX & architecture guards
- `bash ci/run_all_tests.sh` — full SwiftPM test suites + guards (prints `<!-- local-ci {...} -->` on a clean tree to skip duplicate remote SwiftPM runs via `ci/local_ci_gate.py`)
- `xcodegen generate --spec project.yml` — regenerate `HappyClaw.xcodeproj` from `project.yml`

## Authoritative Sources

- **Repo Docs**: [ARCHITECTURE.md](ARCHITECTURE.md) · [docs/DEVELOPMENT_GUIDELINES.md](docs/DEVELOPMENT_GUIDELINES.md) · [CONTRIBUTING.md](CONTRIBUTING.md) · [docs/dev/regression-cases.md](docs/dev/regression-cases.md)
- **Apple / SwiftUI Guidelines**: Follow Apple HIG and authoritative Apple agent specs — `swiftui-specialist`, `swiftui-whats-new-27`, `app-resizability` (dynamic windows / foldable iPhone Duo), `app-intents-specialist`, and `modernize-tests` (Swift Testing). Apply Liquid Glass (`.glassEffect()`) to floating controls only and respect `accessibilityReduceTransparency`.
- **UI Testing Base**: Open-source `StudioUITestKit` (`https://github.com/reaweflow/studio-apple-testkit`) for reusable Apple UI test harnesses.
