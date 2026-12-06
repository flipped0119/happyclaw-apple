# HappyClaw Apple

Native Swift 6 + SwiftUI Apple clients (**iOS, iPadOS & macOS**) for self-hosted [HappyClaw](https://github.com/riba2534/happyclaw) instances, built natively for **iOS 26 / macOS Tahoe 26 Liquid Glass** with **HappyClaw / Claude official palettes** and **native coverage of HappyClaw Web features** (operation-level parity is a goal; some platform pages currently provide browsing only).

## Multiplatform Monorepo Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full architecture diagram and the **3-step Web-to-Apple parity SOP** for adding future HappyClaw Web pages.

- **`Apps/iOS/`** — Thin iOS / iPadOS shell (`HappyClawApp.swift`, APNs `AppDelegate`, conditional entitlements, `Info.plist`, `Assets.xcassets`).
- **`Apps/macOS/`** — Thin native macOS shell (`HappyClawMacApp.swift` with multi-window `WindowGroup`, `MenuBarExtra` status menu, and macOS keyboard shortcuts).
- **`Apps/Widgets/`** — Reserved for future WidgetKit / ActivityKit (Dynamic Island Live Activity) extensions.
- **`Packages/HappyClawKit`** — Pure Swift 6 networking & domain SDK (0 SwiftUI dependencies): HTTP/2 pooled client with in-flight GET coalescing, short-TTL read-through cache + write-through invalidation, WebSocket keep-alive + 8s Pong watchdog, `NWPathMonitor`, `HCDiagnosticsLog`, `StreamTurnReducer`, `SessionOrdering`, `KeychainStore`, and full Platform API endpoints.
- **`Packages/HappyClawCore`** — Pure Swift 6 navigation contract & `FeatureRegistry`, `HCStateCache` (SWR disk snapshots), `HCCoalescedRefresh`, `CloudSyncEngine`, `HCChatScrollPolicy`, `AppearancePreferences`, and `HappyClawFixtures`.
- **`Packages/HappyClawDesignSystem`** — Exports `HappyClawDesignTokens` (seven palettes, including Claude Warm Terracotta, HappyClaw Classic and Neutral, with WCAG contrast tests) and `HappyClawDesignSystem` (`HappyClawThemeContainer`, `.hcLiquidGlass()`, `HCHaptics`, `HCTactileButtonStyle`, `HCContextWindowRingView`, and Persona-adapted `HCTaskRows` / `HCApprovalCard` / `HCToastCapsule`).
- **`Packages/HappyClawFeatures`** — Modularized `@MainActor @Observable AppStore` (`AppStore.swift` + 4 domain extensions), `HappyClawRootView`, and vertical feature slices (`Auth`, `Chat`, `Workspaces`, `Agents`, `Automations`, `Platform/*`).

## Local Development & Verification

Requirements: **Swift 6.0+**, **XcodeGen** (`brew install xcodegen`), and **Xcode 27.1+ (iOS 26+/27.1+ SDK)** for iOS Simulator / device builds.

```bash
# Run all SwiftPM unit & design-token tests
swift test --package-path Packages/HappyClawKit
swift test --package-path Packages/HappyClawCore
swift test --package-path Packages/HappyClawDesignSystem

# Run SwiftUI feature tests under Swift 6
swift test --package-path Packages/HappyClawFeatures

# Generate Xcode project
xcodegen generate --spec project.yml

# Optional: copy Config.xcconfig.example -> Config.xcconfig for signed device builds
cp Config.xcconfig.example Config.xcconfig
# Edit DEVELOPMENT_TEAM; regenerate after creating the local file.
```

Tap **体验全功能 Demo（无需服务器）** on the login screen (or launch with `--demo`) to explore the 4 core tabs (**Chat, Agents, Automations, Platform**; workspaces and sessions live in the Chat sidebar), all 11 Platform Hub modules, live Liquid Glass theme switching, and simulated streaming replies offline.

## Backend Requirement

Password login sends `X-HappyClaw-Client: ios`. The client supports Bearer session tokens and falls back to an explicitly stored session Cookie for stock servers; native Passkey bridging and QR pairing require backend support. Server addresses without a scheme always use HTTPS, regardless of host or port. For a LAN server without TLS, enter `http://` explicitly.

iCloud KVS, iCloud Keychain, APNs push and the biometric app lock are optional. KVS/APNs require the corresponding build entitlements and server support. Local caches, selection and drafts are scoped to server and username. Session selection stays on the current device and is no longer synced through iCloud. Signing out or switching identities clears transient session state and composer attachments while preserving all persisted drafts. Legacy unscoped drafts migrate once to the identity used at login or restore; legacy unscoped selection and caches are not reused. Live backend E2E tests require `HAPPYCLAW_E2E_URL`; normal package tests do not establish real backend compatibility.

## GitHub Release → TestFlight Automation

[`.github/workflows/ios-testflight.yml`](.github/workflows/ios-testflight.yml) runs on `xcode-27` (Apple Silicon) automatically when commits land on `main`, when a **`v*` / `ios-v*` release tag** is pushed (or created via GitHub Release — also auto-creates a GitHub Release with generated notes if missing), or manually via `workflow_dispatch`. It uses **App Store Connect API Key automatic signing** — no `.p12` certificates or provisioning profiles to rotate.

Configure these in GitHub **Settings → Environments → `ios-testflight`**:

| Kind | Name | Description |
| --- | --- | --- |
| Secret | `APP_STORE_CONNECT_KEY_ID` | App Store Connect API Key ID (`Admin` role) |
| Secret | `APP_STORE_CONNECT_ISSUER_ID` | App Store Connect Issuer UUID |
| Secret | `APP_STORE_CONNECT_PRIVATE_KEY` | Full contents of `AuthKey_<ID>.p8` |
| Variable | `APPLE_TEAM_ID` | 10-character Apple Developer Team ID |
| Variable | `IOS_BUNDLE_ID` | App Bundle ID (default: `io.happyclaw.ios`) |
| Variable | `IOS_APP_GROUP` | App Group ID (default: `group.io.happyclaw.ios`) |
| Variable | `TESTFLIGHT_GROUPS` | Optional comma-separated TestFlight beta group names attached in a separate best-effort step after upload (never blocks primary/internal delivery) |
| Variable | `TESTFLIGHT_EXTERNAL_GROUPS` | Optional comma-separated external TestFlight group names (best-effort attach + auto-submit Beta App Review without failing main release) |
| Variable | `ENABLE_ICLOUD_KVS` | Optional (`YES`) to embed iCloud KVS entitlements after enabling iCloud on the App ID in Apple Developer Portal |
| Variable | `ENABLE_APNS` | Optional (`YES`) to embed `aps-environment=production` after enabling Push Notifications on the App ID in Apple Developer Portal (combines cleanly with `ENABLE_ICLOUD_KVS`) |

## macOS Releases

[The macOS workflow](.github/workflows/macos-release.yml) produces an unsigned ZIP for artifacts and tagged GitHub Releases. Signing, notarization and Mac TestFlight delivery are not implemented.

The iOS signing workflow snapshots team development certificate IDs before building. Cleanup only revokes certificates newly created during the current run whose signing private key is present on that runner; pre-existing IDs and new certificates without a local signing private key are preserved. If the run crashes before cleanup, its certificates require manual inspection and removal in Apple Developer Portal. With the `APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, and `APP_STORE_CONNECT_KEY_PATH` environment variables set, `ruby ci/cleanup_ephemeral_dev_certs.rb --list-api-created` lists API-created development certificates for inspection only; it never revokes them and does not establish which run created them.
