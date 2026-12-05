# HappyClaw iOS

Native Swift 6 + SwiftUI iOS client for self-hosted [HappyClaw](https://github.com/riba2534/happyclaw) instances, built natively for **Liquid Glass (iOS 26+)** and **iPhone Duo (iOS 27.1+ SDK)**.

## Architecture

- **`Packages/HappyClawKit`** — Pure Swift 6 library (runs `swift test` on macOS & iOS) containing:
  - REST client (`Authorization: Bearer` signed session token + 2FA login)
  - WebSocket client (`URLSessionWebSocketTask` with exponential backoff + `AsyncStream`)
  - 1:1 ports of HappyClaw's `shared/session-order.ts` (`SessionOrdering`) and `shared/stream-steps.ts` (`StreamTurnReducer` + `AskUserQuestion` parsing)
  - Keychain credential store
- **`App/`** — Pure SwiftUI native app (`iOS 26.0` deployment target, built with `Xcode 27.1+ / iOS 27.1+ SDK`):
  - **Liquid Glass**: Floating chrome (`GlassEffectContainer`, `.glassEffect()`, `.glassEffectID`, `.buttonStyle(.glass)` / `.glassProminent`, `ConcentricRectangle`) strictly separated from solid content surfaces, with `accessibilityReduceTransparency` fallback.
  - **iPhone Duo**: Adaptive `NavigationSplitView` + trailing `.inspector` column for the 7.6″ unfolded inner screen (`regular × regular`), automatically collapsing to a streamlined compact stack for the 5.4″ outer screen (`compact`) with concise actions suited to iOS 27.1 vertical side bars.
  - **Themes**: Matches HappyClaw's `teal`, `orange`, and `neutral` themes across Light & Dark modes.

## Local Development

Requirements: **Xcode 27.1+ (iOS 27.1+ SDK)** and **XcodeGen** (`brew install xcodegen`).

```bash
# Run SwiftPM unit tests
swift test --package-path Packages/HappyClawKit

# Generate Xcode project
xcodegen generate --spec project.yml

# Optional: copy Config.xcconfig.example -> Config.xcconfig for signed device builds
cp Config.xcconfig.example Config.xcconfig
```

Launch with `--demo` (or tap **进入本地演示模式** on the login screen) to preview Liquid Glass and iPhone Duo adaptive layouts without a live server.

## Backend Requirement

Native Bearer session auth requires HappyClaw with the `feat/ios-bearer-auth` backend change (`X-HappyClaw-Client: ios` on login + `Authorization: Bearer <signed-session-token>` on HTTP & `/ws`).

## GitHub Release → TestFlight Automation

[`.github/workflows/ios-testflight.yml`](.github/workflows/ios-testflight.yml) runs on `xcode-27` (Apple Silicon) automatically when a **GitHub Release is published** (or manually via `workflow_dispatch`). It uses **App Store Connect API Key automatic signing** — no `.p12` certificates or provisioning profiles to rotate.

Configure these in GitHub **Settings → Environments → `ios-testflight`**:

| Kind | Name | Description |
| --- | --- | --- |
| Secret | `APP_STORE_CONNECT_KEY_ID` | App Store Connect API Key ID (`Admin` role, required for automatic signing certificate/profile creation) |
| Secret | `APP_STORE_CONNECT_ISSUER_ID` | App Store Connect Issuer UUID |
| Secret | `APP_STORE_CONNECT_PRIVATE_KEY` | Full contents of `AuthKey_<ID>.p8` |
| Variable | `APPLE_TEAM_ID` | 10-character Apple Developer Team ID |
| Variable | `IOS_BUNDLE_ID` | App Bundle ID (default: `io.happyclaw.ios`) |
| Variable | `IOS_APP_GROUP` | App Group ID (default: `group.io.happyclaw.ios`) |
