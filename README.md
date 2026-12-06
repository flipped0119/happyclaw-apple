# HappyClaw Apple

Native Swift 6 + SwiftUI Apple clients (**iOS, iPadOS & macOS**) for self-hosted [HappyClaw](https://github.com/riba2534/happyclaw) instances, built natively for **iOS 26 / macOS Tahoe 26 Liquid Glass** with **HappyClaw / Claude official palettes** and **native coverage of HappyClaw Web features** (operation-level parity is a goal; some platform pages currently provide browsing only).

## Multiplatform Monorepo Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full architecture diagram and the **3-step Web-to-Apple parity SOP** for adding future HappyClaw Web pages.

- **`Apps/iOS/`** — Thin iOS / iPadOS shell (`HappyClawApp.swift`, APNs `AppDelegate`, conditional entitlements, `Info.plist`, `Assets.xcassets`).
- **`Apps/macOS/`** — Thin native macOS shell (`HappyClawMacApp.swift` with multi-window `WindowGroup`, `MenuBarExtra` status menu, and macOS keyboard shortcuts).
- **`Apps/Widgets/`** — WidgetKit 主屏/锁屏状态与 ActivityKit 灵动岛（显式启用）。
- **`Apps/ShareExtension/`** — 文本、链接、图片分享扩展（显式启用）。
- **`Apps/Shared/`** — App Intents、每窗口入口与实时活动属性。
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
ruby ci/generate_project.rb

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
| Variable | `ENABLE_SYSTEM_EXTENSIONS` | 可选，仅精确 `YES` 启用 Widget/Live Activity/Share targets、App Group 和共享钥匙串；空值或 `NO` 不生成、不嵌入扩展，保持主 App 发布路径 |
| Variable | `ENABLE_ICLOUD_KVS` | Optional (`YES`) to embed iCloud KVS entitlements after enabling iCloud on the App ID in Apple Developer Portal |
| Variable | `ENABLE_APNS` | Optional (`YES`) to embed `aps-environment=production` after enabling Push Notifications on the App ID in Apple Developer Portal (combines cleanly with `ENABLE_ICLOUD_KVS`) |

## macOS Releases

[The macOS workflow](.github/workflows/macos-release.yml) produces an unsigned ZIP for artifacts and tagged GitHub Releases. Signing, notarization and Mac TestFlight delivery are not implemented.

The iOS signing workflow snapshots team development certificate IDs before building. Cleanup only revokes certificates newly created during the current run whose signing private key is present on that runner; pre-existing IDs and new certificates without a local signing private key are preserved. If the run crashes before cleanup, its certificates require manual inspection and removal in Apple Developer Portal. With the `APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, and `APP_STORE_CONNECT_KEY_PATH` environment variables set, `ruby ci/cleanup_ephemeral_dev_certs.rb --list-api-created` lists API-created development certificates for inspection only; it never revokes them and does not establish which run created them.

## 批次 4：系统集成与可选签名能力

默认关闭系统扩展；已有 TestFlight 环境无需新增能力或变量。`project.yml` 通过 `HAPPYCLAW_SYSTEM_EXTENSIONS` 条件包含 `Apps/iOS/system-extensions.yml`。正式开发/CI 使用 `ruby ci/generate_project.rb`，它把扩展、iCloud KVS、APNs 三个开关组合成同一份生成的 entitlement，避免互相覆盖。开关是**生成工程时的环境变量**，仅在 Config.xcconfig 中设置不会启用 target。不要直接手改生成的 `.xcodeproj` 或 `HappyClaw.generated.entitlements`。

```bash
# 保持原有 App-only 签名（默认）
ruby ci/generate_project.rb
# 本地启用扩展；这两个可选能力可分别叠加
HAPPYCLAW_SYSTEM_EXTENSIONS=YES ruby ci/generate_project.rb
HAPPYCLAW_SYSTEM_EXTENSIONS=YES HAPPYCLAW_ICLOUD_KVS=YES HAPPYCLAW_APNS=YES ruby ci/generate_project.rb
# 检验 8 种开关组合，最后恢复调用者的配置
ruby ci/test_project_capabilities.rb
```

在 Apple Developer 后台完成下列配置后，才将 GitHub `ios-testflight` 环境变量 `ENABLE_SYSTEM_EXTENSIONS=YES`：

| Identifier / 能力 | 后台配置 | GitHub 变量 / 构建设置 |
| --- | --- | --- |
| 主 App | 保留现有显式 App ID，开启 App Groups | `IOS_BUNDLE_ID` → `HAPPYCLAW_BUNDLE_ID` |
| Widget Extension | 注册 `<IOS_BUNDLE_ID>.widgets`，开启 App Groups | 随 `ENABLE_SYSTEM_EXTENSIONS=YES` 创建/嵌入 |
| Share Extension | 注册 `<IOS_BUNDLE_ID>.share`，开启 App Groups | 随 `ENABLE_SYSTEM_EXTENSIONS=YES` 创建/嵌入 |
| App Group | 注册组并关联上述三个 App ID | `IOS_APP_GROUP`（默认 `group.io.happyclaw.ios`）→ `HAPPYCLAW_APP_GROUP` |
| Keychain Sharing | 主 App 与 Share Extension 的 Xcode 签名配置均声明共享访问组；更新对应开发/分发 provisioning profiles，确保允许该访问组 | 自动使用 `$(AppIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID).shared`，无需额外 GitHub 变量；前缀使用签名的 App Identifier Prefix，兼容历史团队 |
| iCloud KVS（已有、独立可选） | 主 App ID 开启 iCloud / Key-value storage | `ENABLE_ICLOUD_KVS=YES` → `HAPPYCLAW_ICLOUD_KVS` |
| APNs（已有、独立可选） | 主 App ID 开启 Push Notifications，并配置后端推送 | `ENABLE_APNS=YES` → `HAPPYCLAW_APNS` |

自动签名的 ASC API key 所属团队需有权限管理这些 Identifier、App Group 与 profiles。Widget/分享扩展无需单独创建 App Store Connect 应用。本批次 Live Activity **不需要 APNs**，通过主 App 的 `NSSupportsLiveActivities` 和本地 ActivityKit 启动/更新；App Intents 使用 App Shortcuts，无需旧 SiriKit entitlement。能力暂未开通时，将 `ENABLE_SYSTEM_EXTENSIONS` 留空并重新生成即可退化。

- 快捷指令/Siri：“在 HappyClaw 发起任务”（工作区精确名称或 ID、提示词、新会话开关）、“打开会话”（工作区、会话 ID）、“查看待处理”。任务快捷指令显式发送，需先登录；存在未处理草稿时会提示处理后重试。
- 深链：`happyclaw://new?workspace=<编码后的名称或ID>&prompt=<编码后的提示词>&newSession=true`、`happyclaw://session?workspace=<ID>&id=<会话ID>`、`happyclaw://pending`。URL 只导航或准备草稿，由用户点击发送；原 `happyclaw://pair?...` 仍需配对确认。深链只作用于当前已登录服务器。
- Widget 显示运行数、待处理数及最近会话，使用 App Group 内原子写入的轻量 JSON；没有 token 或消息正文。状态变化后主 App 去抖写入并请求 WidgetKit 刷新；系统决定实际刷新时间，App 挂起时没有实时保证。锁屏内容标记为隐私敏感；注销/切换账号会清空共享快照。
- 实时活动默认关闭，在“账号与服务器设置 → 实时活动与灵动岛”开启。显示工作区/会话、当前工具、计时与“需要你回答”；完成/失败后保留约 3 分钟。**仅 App 运行期间（前台或系统允许的短暂后台）更新**，挂起、强退、离线后不会持续更新；90 秒后提示状态待刷新，需打开 App。开始时已运行的任务计时从 App 观察/恢复到的时间开始。系统可能因权限、容量或设备限制拒绝创建，错误在 App 显示。
- 分享扩展可选择工作区与已有/新会话，支持文本、链接和最多 10 张图片；图片转成 JPEG，每张最多 10 MB。使用现有 `/api/groups`、`/api/groups/:jid/agents`、`/api/groups/:jid/sessions` 和 `/api/messages`，无需新增后端。发送失败留在扩展内提示，可按原请求幂等重试；首次发送后锁定内容与目的地，避免超时后重试改变请求。取消可退出重新分享。
- 主 App 保留旧钥匙串 service/访问组，不迁移或删除既有凭据；登录/恢复后另外复制到仅主 App 与 Share Extension 可访问的 Keychain 访问组，采用 `AfterFirstUnlockThisDeviceOnly`，不写 UserDefaults/App Group 文件，也不进入 Widget。注销/切换账号/Demo 清除共享副本；扩展在发送前后比对凭据，身份已变化时拒绝继续。升级后先打开主 App 登录/恢复一次，扩展才能读取凭据。系统扩展关闭时不会尝试读取 App Group 或共享钥匙串。
- iPad/macOS：⌘K 命令面板、⌘N 新会话、⌘⇧N 新工作区、⌘F 搜索会话、⌘. 停止、⌘↩ 发送、⌘⇧↩ 引导。命令面板与输入补全支持 ↑/↓/回车。macOS 多窗口共享模型、连接与代次，但各自持有 AppStore 窗口实例，独立选择会话、编辑草稿和显示检查器；窗口草稿在当前进程内独立，不提供跨重启的每窗口恢复。

CI 的 iOS Simulator job 同时覆盖扩展关闭/开启；TestFlight 与 smoke 脚本复用同一生成器。扩展开启后的真机签名与 Siri、锁屏、灵动岛、系统分享面板仍需在已配置能力的团队/设备上验收。
