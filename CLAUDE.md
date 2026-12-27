# HappyClaw Apple (iOS / iPadOS / macOS) — Repository Guidelines

Before editing code in this repository, read `ARCHITECTURE.md` (target architecture, placement rules) and `docs/DEVELOPMENT_GUIDELINES.md`.

## Mandatory Rules

1. **Crash Safety (enforced by `ci/check_engineering_guards.sh`)**:
   - NEVER use `Dictionary(uniqueKeysWithValues:)` in `Apps/*/Sources` or `Packages/*/Sources`; always use `Dictionary(..., uniquingKeysWith: { _, latest in latest })`.
   - NEVER use `try!`, `as!`, `fatalError()`, or `preconditionFailure()` in production sources; use Swift `Bool` (`true`/`false`) instead of `kCFBooleanTrue!`.
   - NEVER access `NSUbiquitousKeyValueStore.default` outside `Packages/HappyClawCore/Sources/HappyClawCore/CloudSyncStore.swift` (it must stay gated behind `HappyClawICloudKVSEnabled`).
   - Whenever referencing TCC-protected Apple frameworks (`LAContext`, `AVAudioEngine`, `SFSpeechRecognizer`, `AVCaptureDevice`, `PhotosPicker`), ensure the corresponding `NS*UsageDescription` exists in `Apps/iOS/Info.plist`.
   - Guard Objective-C exceptions (e.g. validate `AVAudioFormat` `sampleRate > 0 && channelCount > 0` before `installTap`, always track and remove taps on cleanup) and prevent `CheckedContinuation` leaks/double-resumes.
   - Keep `Codable` models backward-compatible across TestFlight upgrades (optional fields or safe `init(from:)` defaults; unknown enum fallback).

2. **Unit Tests (mandatory on every change)**:
   - Every bug/crash fix MUST add a regression unit test in the corresponding SwiftPM test target (`HappyClawKitTests`, `HappyClawCoreTests`, `HappyClawDesignSystemTests`, or `HappyClawFeaturesTests`).
   - Every new feature MUST cover both happy-path and failure/cancellation paths using isolated `TestDefaults.suite(named:)` suites (never `UserDefaults(suiteName:)` directly; `ci/check_engineering_guards.sh` enforces it), in-memory stores, and `URLProtocol` mocks.
   - Run `bash ci/run_all_tests.sh` before finishing any change and verify 100% pass.
   - On success it prints a `<!-- local-ci {...} -->` record bound to the committed diff. Paste it into the PR description: the remote "SwiftPM Unit Tests" job then skips that diff instead of re-running the same suites on the same Mac (`ci/local_ci_gate.py`). Local evidence or remote CI, one of the two — never wait for both. Commit first; a dirty tree prints no record. Releases always run the full suites.

3. **Independent AI review before merge (mandatory — Opus / Gemini / Codex)**:
   - Before merging any PR to `main`, the agent preparing it MUST run an independent local review using Claude Opus (`claude-opus-*`), Gemini (`gemini-*`), or Codex (`gpt-*` / `codex-*`, e.g. `gpt-6.3-astra`) via its sub-agent / Codex tool (contributor's own quota — do not start a separate `claude -p` process) and give it only the diff (`git diff origin/main...HEAD`) and the touched files — not its own conclusions — asking for correctness, crash-safety, compatibility and missing-test findings.
   - Fix or explicitly justify every finding, then record model, score, blockers and the fingerprint stamp in the PR's "Opus 评审" section. Re-review if the diff changes materially afterwards.
   - The reviewer must return a 0–100 score and a blocker count. Merge only with **score ≥ 90 and 0 blockers**; otherwise fix and re-review.
   - Stamp the result: `python3 ci/opus_review_gate.py stamp --model <model-id> --score <n> --blockers 0` prints `<!-- opus-review {...} -->` with a fingerprint of the current diff (sha256 of `git diff --binary origin/main...HEAD`). Paste it into the PR description. The required `Opus Review Gate` check (script taken from the base commit, not the PR) recomputes the fingerprint; any code change after review invalidates it.
   - The gate calls no model; do not add workflows that call a model on PRs.

4. **Architecture & Hygiene**:
   - Never commit `.xcodeproj` (edit `project.yml`), signing artifacts (`.p8`, `.p12`, `.mobileprovision`, `Config.xcconfig`), private IPs, or personal credentials.
   - Keep `HappyClawKit` and `HappyClawCore` free of `SwiftUI` imports so protocol/model tests stay fast and cross-platform.
   - `AppStore` is frozen (RFC-0001): never add members to it. New account-scoped state goes into a domain store owned by `AccountSession`; screen-only state goes into that screen's `@Observable` model; foreground/reconnect behaviour goes only into `SyncCoordinator`.
   - No `isDemoMode` branches in new code: demo mode is an `AccountSession` with a replaced transport (`DemoHub`).
   - Views must not call the API client directly. Keep Swift source files under 800 lines.
   - `ci/check_architecture_guards.sh` enforces these against `ci/architecture-baseline.txt`; baseline numbers may only go down (`--tighten` after shrinking).
