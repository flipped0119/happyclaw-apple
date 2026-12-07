# RFC-0001 Amendment 1: the session layer, event pipeline, local source of truth, and a corrected plan

- **Status**: Draft (for review)
- **Amends**: [RFC-0001](0001-architecture-reset.md)
- **Inputs**: R0 review (#90, 91 findings: 1 P0, 49 P1, 41 P2), epic #89, #80–#87, #91–#103, PR #107 (merged)
- **Baseline**: `main @ 58180ac` (the R0 baseline d0582da plus #107), `ci/architecture-baseline.txt`
- **Date**: 2026-12-08

RFC-0001 stays in force. This amendment adds what R0 found missing (32 gaps, groups A–G) and corrects the phase order. Where the two disagree, this amendment wins.

## 1. Summary

1. **Add the layer RFC-0001 left implicit.** RFC-0001 moved `AccountSession` and the domain stores into the SwiftUI Features module, but did not say how events reach the stores, who owns the WebSocket cursor, or how multiple windows and process-level entry points find the current account. Groups A, B and C (17 of the 32 gaps) all sit in that layer. The amendment defines it:
   - a UI-free `HappyClawSession` target;
   - an `EventRouter` as the single writer, which advances the cursor only after the store has committed;
   - `AppEnvironment.currentSession` plus a scene registry;
   - an account-scoped local SQLite store as the source of truth.
2. **Correct the phase order.**
   - Split #80. **#80a** is a pure `ReconnectPlan` plus an aggregated app phase, and comes first. **#80b** is the `SyncCoordinator` owned by `AccountSession`, and comes after the #82 skeleton.
   - Move the #87 decision and the deletions to the front.
   - Gate #82 on this amendment.
3. **Product scope (#87).** Recommend option C. It deletes about 12.3k source lines and 3k test lines before anything is migrated (§8).
4. **Release trains.** A train is a batch of PRs merged into `main`, verified once, then shipped as one TestFlight build. The plan has trains 0–9.
   - At most 3 concurrent code streams, plus 1 docs or server stream.
   - Hot files have a single owner per train.

## 2. Layers and targets

```mermaid
flowchart TB
  subgraph Apps["App targets (thin, one per platform)"]
    iOSApp["iOS / iPadOS app<br/>platform port adapters"]
    macApp["macOS app<br/>platform port adapters"]
    ShareExt["Share Extension"]
    Widgets["Widgets / Live Activity"]
  end
  subgraph UI["UI"]
    Shell["Shell: one AppView for iOS+iPad, one macOS shell<br/>FeatureRouter impl, SceneModel"]
    ChatF["ChatFeature"]
    SessF["SessionsFeature"]
    WsF["WorkspacesFeature"]
    PlatF["PlatformFeatures"]
    AuthF["AuthFeature"]
    FS["FeatureSupport"]
    DS["HappyClawDesignSystem"]
  end
  subgraph Domain["HappyClawSession (new, no UI frameworks)"]
    Env["AppEnvironment: currentSession, scene registry"]
    AS["AccountSession"]
    Sync["SyncCoordinator"]
    ER["EventRouter (single writer)"]
    Stores["Domain stores"]
    LS["LocalStore (account-scoped SQLite)"]
    Ports["Platform ports"]
    FR["FeatureRouter protocol"]
  end
  subgraph Base["Base"]
    Core["HappyClawCore: pure policies"]
    Kit["HappyClawKit: models, REST/WS, transports, keychain"]
    Voice["HappyClawVoice"]
    Diag["HappyClawDiagnostics"]
    Demo["HappyClawDemo"]
  end
  Apps --> Shell
  ShareExt --> Domain
  Widgets --> Kit
  Shell --> ChatF & SessF & WsF & PlatF & AuthF
  ChatF & SessF & WsF & PlatF & AuthF --> FS --> DS
  ChatF & SessF & WsF & PlatF & AuthF --> Domain
  Domain --> Core & Kit
  ChatF --> Voice
  Demo --> Kit
  Apps --> Diag
```

This replaces the package list in RFC-0001 §3.7. Each rule below is enforced by a CI import check per target (gap 8.2):

| Target | May import | Must not |
| --- | --- | --- |
| `HappyClawKit` | Foundation, Security | UI frameworks, ASR, diagnostics |
| `HappyClawCore` | Kit | UI frameworks |
| `HappyClawSession` (8.1) | Foundation, Observation, Kit, Core | SwiftUI, UIKit, AppKit, DesignSystem, WidgetKit, UserNotifications; no `#if os(` |
| Feature targets (8.2) | Session, FeatureSupport, DesignSystem (+Voice for Chat) | each other; cross-feature navigation goes through `FeatureRouter` (`makeChat(sessionKey:)`, `openWorkspace(_:)`) |
| Shell | all features | — |

- **Platform ports (8.7).** `BadgeSink`, `WidgetRefresher`, `HapticsPort`, `ClipboardPort`, `PushRegistrar` and `ShareSheetPort` are protocols in `HappyClawSession`; the app targets implement them. CI keeps a per-directory baseline count of `#if os(`.
- **Ownership table (8.4).** Every file and `// MARK:` section under `Features/State/` has a named owner issue. A file without an owner fails CI.
- **`HappyClawSessionTests`** run with `swift test` and need no simulator.

## 3. Object graph and scope

Amends RFC-0001 §3.2.

```mermaid
flowchart TB
  App["App"] --> Env["AppEnvironment (process-scoped, account-free)"]
  Env --> Cur["currentSession: AccountSession? (observable, single source)"]
  Env --> Reg["Scene registry: sceneID → selected route"]
  Env --> Adapters["Process adapters: IntentRouter, PushRouter,<br/>LiveActivityAdapter, WidgetRefresher"]
  Cur --> AS["AccountSession (app-scoped, shared by all scenes)<br/>key = server + userID; states restoring → live / locked"]
  AS --> T["Transports (live or DemoHub)"]
  AS --> ER["EventRouter"]
  AS --> Sync["SyncCoordinator"]
  AS --> LS["LocalStore"]
  AS --> St["Domain stores"]
  subgraph Scene["Per window"]
    SM["SceneModel: selection, composer, inspector, scroll anchors<br/>built inside the .id(session.id) subtree"]
  end
  St -.observed by.-> SM
```

- **1.1 Multiple windows.** `AccountSession` is app-scoped. Per-window UI state lives in `SceneModel`, so it is rebuilt with the `.id` subtree when the account changes. Test: two windows across a sign-out and sign-in.
- **6.10 Cold restore.** The session is created synchronously, before the first `body`, in the `restoring` state, from the keychain credentials plus the launch snapshot. Server validation turns it into `live` in place; it is discarded only if the server reports a different account or a revoked token. An unavailable keychain gives `locked`, not `signedOut`. Done means one instance and zero `.id` remounts on cold launch.
- **8.6 Process-level entry points.** They read `currentSession` at call time and carry an `accountID`; a mismatch is logged and dropped. A CI grep bans `static weak var store` and `start(store:)`.

## 4. Event pipeline

Amends RFC-0001 §3.3.

```mermaid
sequenceDiagram
  participant WS as EventTransport
  participant ER as EventRouter
  participant S as Stores / LocalStore
  participant SC as SyncCoordinator
  WS->>ER: ws_resume_ack {replayed, gap, latestSeq, streamId}
  alt streamId matches and gap == false
    ER->>ER: consume replay in order
  else mismatch or gap
    ER->>SC: request ReconnectPlan
    SC->>S: invalidate all lists and run state, coalesced delta refresh
  end
  loop each frame
    ER->>S: apply(frame), committed in one transaction
    S-->>ER: committed seq
    ER->>ER: advance cursor (written to meta in the same transaction)
  end
```

- **8.5 Single writer.** Only `EventRouter` writes to the stores. Each store exposes a pure `apply(_:)`, unit-tested against the #86 fixtures. Demo replay goes through the same router.
- **2.5 Cursor ownership.** The cursor belongs to `AccountSession` and is reset only when the account or server changes. `ReconnectPlan` reacts to `ws_resume_ack`, not to `.connected`.
- **4.3 Stream epoch.** This needs the server.
  - The server returns a `streamId` (boot id plus a per-user epoch) in every `ws_resume_ack`, and the client sends it back when resuming. A mismatch is treated as a gap.
  - Until the server ships this, the client treats `latestSeq < afterSeq` as a gap.
  - #86 adds a server-restart fixture.
- **2.9 Aggregated phase.** `SyncCoordinator` consumes one app phase: it resumes when the first scene becomes active and suspends when no scene is in the foreground. The visible-session set (the union of each scene's selected session) is an input to `ReconnectPlan`. `AppLockCoordinator` keeps its per-scene overlay but does no syncing.
- **2.4 Backoff shortcut.** `resume()` and network recovery cancel any pending backoff and reset the attempt count; an in-flight handshake is left alone. Test with an injected clock: at a 16 s backoff, network recovery starts the next connect within 0 s.
- **2.10 App Lock.** Sync continues while locked. Unlocking is not a resume. Unlocking applies at most one diff to the chat view.

## 5. Local source of truth (8.3, 6.3)

Amends RFC-0001 §5 ("persistence format unchanged") and Appendix A.

**Option A (decided 2026-12-08):** one SQLite database per account at `Application Support/<account-id>/state.sqlite`, with file protection `completeUntilFirstUserAuthentication`.

| Table | Content |
| --- | --- |
| `sessions` | workspace JID, session id, sort keys |
| `messages` | session key, `ingest_sequence` (the server's monotonic key, see #107), encoded row |
| `coverage` | session key, `from_seq`, `to_seq`; uncovered ranges are holes |
| `outbox`, `read_anchors` | pending sends, read anchors |
| `meta` | WS cursor, `streamId`, schema version |

- Loading older messages fills holes instead of appending.
- Cold launch renders from the database, which replaces the launch snapshot of 6.3. Until then, 6.3 ships only a minimal snapshot: last route, about 30 session rows, and the last message page, read off the main thread in parallel with the keychain read.
- Sign-out or an account switch deletes the account directory.
- The existing `HCStateCache` blob is imported once. The blob is kept for one release as a rollback point.
- Dependency: GRDB (MIT), pinned to an exact version. Size: about 1.0–1.5k lines plus 0.5k lines of tests.
- RFC-0001 Appendix A's rejection applies to adopting the Postbox *framework*, not to having a local database.

**Option B:** a versioned blob with covered ranges, about 300 lines. Resume keeps three sources of truth. Rejected.

## 6. Render budget and scroll intent

- **3.1** One `LiveTurnModel` per session. Streaming deltas invalidate only that model. `runningSessionKeys` is assigned only on start and finish, and `pendingStreamDeltas` is `@ObservationIgnored`. Budget: at most 2 chat `body` evaluations per 100 deltas, 0 for the sidebar.
- **3.2** Cache sealed markdown blocks, and make `MarkdownBlockView` `Equatable`. Budget: streaming 40 blocks token by token evaluates each sealed block at most once after it seals.
- **3.3** Message rows are `Equatable` and take only value inputs; add a DEBUG-only `RenderProbe`. Budget: toggling `isSending` evaluates 0 row bodies.
- **3.5** Add these cases to the RFC-0001 §3.5 intent enum, each with a fast-clock test, plus one supersession test:
  - `foregroundRecover(followingBottom:)`
  - `recoverStranded`
  - `searchJump(id)`
  - `keyboardShown`
  - `repinAfterMeasurement`
  - `prependOlder(anchorId)`

## 7. Security (group E)

| Gap | Decision |
| --- | --- |
| 5.1 Share Extension bypasses App Lock | Add `appLock {enabled, delay, lastActiveAt}` to the shared contract. The extension runs its own `LAContext` check before any network request |
| 5.2 Widgets, Live Activities and banners leak content | Snapshots carry `redactWhenLocked` (counts, no names). `willPresent` returns no `.banner` while locked |
| 5.6 ATS | Remove `NSAllowsArbitraryLoads` from the iOS, macOS and Share Extension plists, keep `NSAllowsLocalNetworking`, and route tailnet hosts through `ServerURLPolicy` |
| 5.7 Token synced through iCloud Keychain | Sync only the server URL and username. Each device signs in or pairs once. The extension copy is cleared on lock and sign-out |
| 5.11 Lock switch can be edited directly on macOS | Store it in the keychain with `ThisDeviceOnly` and `SecAccessControl(.userPresence)`. The same item is the extension's source for the lock state |

## 8. Product scope (#87)

Amends RFC-0001 §3.1.

| Option | Content | Effect |
| --- | --- | --- |
| A Freeze | Keep the admin pages, frozen | #93–#97 and #102 migrate about 7.8k lines; #96 proceeds |
| B R0 tiers | Delete the web-parity pages | −7.8k source lines, −3k test lines; #96 is dropped; about 80 generation checks disappear |
| **C (recommended)** | B, plus delete the Watch target, the Fleet Live Activity, and the `openAICompatible`, `doubaoSAUC` and `onDeviceOffline` ASR engines | a further −4.5k lines; #99 wraps 2 engines; no third-party ASR keys on device |

Reasons for C:

- The Watch and Fleet LA are updated only while the phone app runs, and the server has no APNs route (9.3, 9.6, 9.7), so what they show is misleading.
- `serverAuto` plus `appleSystem` already cover online and offline dictation (9.8).
- Replacements come after the refactor:
  - actionable notifications with `.authenticationRequired`, which mirror to the Watch;
  - a push-token Live Activity once the server can send pushes.

Tiers under C:

| Tier | Scope |
| --- | --- |
| Core | chat, sessions, inbox, work-item approve/reject, automations list (toggle, run now), notifications, auth / App Lock, dictation, Share Extension, App Intents, status widget |
| Read-only | agent detail, memory, usage summary |
| Web link | every editor, settings, billing and admin page |
| Delete | as listed in the table above |
| iPhone tabs | Chats / Automations / Settings |

## 9. Shells (8.10)

Two shells:

- iOS and iPad share one `AppView` (`sidebarAdaptable` plus a split view).
- macOS has its own shell, because it has windows, a menu bar and a `Settings` scene.

Both shells use the same `SessionFeedModel` and `FeatureRouter`. #103 also moves all selection logic, including `platformRootShowsSelection`, out of the store.

## 10. Corrected plan

This replaces RFC-0001 §6 and the order in #89 (8.9).

```mermaid
flowchart LR
  T0["Train 0: white-screen fix + TF"] --> T1["Train 1: reconcile by sequence, cold launch,<br/>CI v2, this amendment (design gate), #87 decision"]
  T1 --> T2["Train 2: N8 deletions, N1 (#80a), #86, #85, ATS"]
  T2 --> T3["Train 3: #81, N2, #84, #99"]
  T3 --> T4["Train 4: #82 skeleton, N3, N5 infra"]
  T4 --> T5["Train 5: #80b, #98, N7"]
  T5 --> T6["Train 6: #92 + N5 wiring"]
  T6 --> T7["Train 7: #91 + N6"]
  T7 --> T8["Train 8: #93 #94 #95 #97 #102 #100 #101"]
  T8 --> T9["Train 9: #103, #83"]
  N4["N4 server: streamId, APNs"] -.-> T5
  N4 -.-> T8
```

- Batch gate (7.6): run Debug and Release `-O` package tests on the integrated `main` commit, plus iPhone and iPad UI smoke tests, then upload to TestFlight. PR CI runs only the guards and the build.
- Concurrency: at most 3 code streams. `Features/State/`, `ChatFeatureView.swift`, `Package.swift` and the Xcode project each have one owner per train.

New issues proposed (not yet filed):

| Id | Title | Gaps |
| --- | --- | --- |
| N1 | [W1a] Pure ReconnectPlan + aggregated app phase | 2.9, 2.4, 2.10 |
| N2 | [W9] Module boundaries: HappyClawSession target, feature targets, FeatureRouter, platform ports | 8.1, 8.2, 8.4, 8.7 |
| N3 | [W3b] EventRouter: single writer, apply-then-advance cursor | 2.5, 8.5, client side of 4.3 |
| N4 | [Server] WS resume streamId epoch, APNs sender | server side of 4.3, 9.3 |
| N5 | [W10] Local source of truth: account-scoped SQLite | 8.3, 6.3 |
| N6 | [W11] Render budget | 3.2, 3.3 |
| N7 | [W12] App Lock across extensions and data at rest | 5.1, 5.2, 5.6, 5.7, 5.11 |
| N8 | [W8b] Delete per #87 decision | 9.1, 9.6, 9.7, 9.8 |

Gaps attached to existing issues instead:

| Issue | Gaps |
| --- | --- |
| #82 | 1.1, 6.10, 8.6, filling the 8.1 target |
| #84 | 3.5 |
| #86 | 4.3 fixtures |
| #91 | 3.1 |
| #98 | 5.11, 2.10 ordering test |
| #100 | 5.1 contract field |
| #103 | 8.10 |
| #87 | 9.1 |
| #89 | 8.9 |
| CI v2 | 7.6 |

## 11. Decisions

Decided by the owner on 2026-12-08:

1. #87: **option C**. Watch, Fleet Live Activity and the 3 third-party ASR engines are removed by N8. Watch and Live Activity come back later, driven by server push; that design is RFC-0002.
2. Local store: **option A**, account-scoped SQLite with GRDB pinned to an exact version (N5).

Still open:

3. Who builds the server-side `streamId` and APNs sender (N4), and when. RFC-0002 covers the APNs part.
4. 5.7: stopping token sync means other devices must sign in once more.
5. 5.6: whether any public plain-HTTP server is still in use.
6. Two shells; six feature targets.

## 12. Compatibility and rollback

- `SyncCoordinator` (#80b) keeps a runtime switch back to the old path until train 9.
- The SQLite import keeps the old blob for one release; an import failure falls back to the blob.
- The guard baseline may only go down. #107 set the example: it moved code out instead of raising the baseline.
