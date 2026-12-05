# HappyClaw iOS

Native Swift 6 + SwiftUI iOS client for self-hosted [HappyClaw](https://github.com/riba2534/happyclaw) instances, built natively for **iOS 26 Liquid Glass** with **HappyClaw / Claude official palettes** and **1:1 HappyClaw Web feature parity**.

## 4-Layer Modular Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full architecture diagram and the **3-step Web-to-iOS parity SOP** for adding future HappyClaw Web pages.

- **`Packages/HappyClawKit`** — Pure Swift 6 networking & domain SDK: REST client (`Authorization: Bearer` + 2FA), WebSocket streaming (`URLSessionWebSocketTask`), `StreamTurnReducer`, `SessionOrdering`, `KeychainStore`, and full Platform API endpoints (Workspaces, AgentProfiles, Automations, WorkItems, Workspace Memory, Skills, MCP Servers, Plugins, IM Channels, Usage/Billing, Monitor).
- **`Packages/HappyClawCore`** — Pure Swift 6 navigation contract & `FeatureRegistry` (single source of truth mapping every HappyClaw Web route/file/API prefix to iOS), `AppearancePreferences`, and full-domain `HappyClawFixtures` for interactive Demo mode.
- **`Packages/HappyClawDesignSystem`** — Exports `HappyClawDesignTokens` (Web-synced `orange` Claude Warm Terracotta, `teal` HappyClaw Classic, and `neutral` palettes with WCAG 2.1 contrast tests) and `HappyClawDesignSystem` (`HappyClawThemeContainer`, `.hcLiquidGlass()`, `.hcPaperCard()`, and reusable Glass primitives).
- **`Packages/HappyClawFeatures`** — `@MainActor @Observable AppStore`, `HappyClawRootView`, `FloatingGlassTabBar`, and vertical feature slices (`Auth`, `Chat`, `Workspaces`, `Agents`, `Automations`, `Platform/*`).
- **`App/`** — Thin iOS application shell (`HappyClawApp.swift`, `Info.plist`, `Assets.xcassets`).

## Local Development & Verification

Requirements: **Swift 6.0+**, **XcodeGen** (`brew install xcodegen`), and **Xcode 27.1+ (iOS 26+/27.1+ SDK)** for iOS Simulator / device builds.

```bash
# Run all SwiftPM unit & design-token tests
swift test --package-path Packages/HappyClawKit
swift test --package-path Packages/HappyClawCore
swift test --package-path Packages/HappyClawDesignSystem

# Verify full SwiftUI feature layer compiles cleanly under Swift 6
swift build --package-path Packages/HappyClawFeatures

# Generate Xcode project
xcodegen generate --spec project.yml

# Optional: copy Config.xcconfig.example -> Config.xcconfig for signed device builds
cp Config.xcconfig.example Config.xcconfig
```

Tap **体验全功能 Demo（无需服务器）** on the login screen (or launch with `--demo`) to explore all 5 core tabs, all 11 Platform Hub modules, live Liquid Glass theme switching, and simulated streaming replies offline.

## Backend Requirement

Native Bearer session auth requires HappyClaw with `X-HappyClaw-Client: ios` on login and `Authorization: Bearer <signed-session-token>` on HTTP & `/ws`.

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
