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

Password login sends `X-HappyClaw-Client: ios`. The client supports Bearer session tokens and falls back to an explicitly stored session Cookie for stock servers; native Passkey bridging and QR pairing require backend support. Server addresses without a scheme use HTTP for localhost, `.local`, private LAN and private tunnel IPs (including Tailscale), and HTTPS for public hosts/IPs, including custom ports. Explicit public HTTP requires confirmation in the login screen.

iCloud KVS, iCloud Keychain, APNs push and the biometric app lock are optional. KVS/APNs require the corresponding build entitlements and server support. Local caches, selection and drafts are scoped to server and username. Session selection stays on the current device and is no longer synced through iCloud. Signing out or switching identities clears transient session state and composer attachments while preserving all persisted drafts. Legacy unscoped drafts migrate once to the identity used at login or restore; legacy unscoped selection and caches are not reused. Live backend E2E tests require `HAPPYCLAW_E2E_URL`; normal package tests do not establish real backend compatibility.

## GitHub Release → TestFlight Automation

[`.github/workflows/release.yml`](.github/workflows/release.yml) ships TestFlight and the macOS build on demand: run `gh workflow run release.yml` (defaults to `main`; `-f targets=ios` or `macos` for one app) or push a **`v*` / `ios-v*` / `macos-v*` tag** (a tag also gets a GitHub Release with generated notes). Merging to `main` does not release, so several merges ship as one build whose notes cover all of them. Each release first runs the release tests (SwiftPM Debug + Release `-O`, iPhone + iPad XCUITest smoke with the runtime fault audit) once per commit; a passing run sets the `Release tests` commit status and later releases of the same commit reuse it. Configuring a reusable development certificate (`APPLE_DEV_CERT_P12_BASE64` + `APPLE_DEV_CERT_PASSWORD`, minted once via [`.github/workflows/provision-dev-cert.yml`](.github/workflows/provision-dev-cert.yml) or `ruby ci/provision_reusable_dev_cert.rb`) avoids per-merge ephemeral certificate creation/revocation emails. It uses **App Store Connect API Key automatic signing** and `ci/ensure_apple_capabilities.rb` to idempotently provision `PUSH_NOTIFICATIONS`, `ICLOUD` (Key-Value Storage), and `<IOS_BUNDLE_ID>.widgets` (ActivityKit Live Activities & Dynamic Island).

Configure these in GitHub **Settings → Environments → `ios-testflight`**:

| Kind | Name | Description |
| --- | --- | --- |
| Secret | `APP_STORE_CONNECT_KEY_ID` | App Store Connect API Key ID (`Admin` role) |
| Secret | `APP_STORE_CONNECT_ISSUER_ID` | App Store Connect Issuer UUID |
| Secret | `APP_STORE_CONNECT_PRIVATE_KEY` | Full contents of `AuthKey_<ID>.p8` |
| Secret | `APPLE_DEV_CERT_P12_BASE64` | Optional reusable Apple Development `.p12` (base64, minted once via `.github/workflows/provision-dev-cert.yml` or `ruby ci/provision_reusable_dev_cert.rb`) to completely eliminate ephemeral `"Created via API"` cert rotation emails |
| Secret | `APPLE_DEV_CERT_PASSWORD` | Password for `APPLE_DEV_CERT_P12_BASE64` |
| Variable | `APPLE_TEAM_ID` | 10-character Apple Developer Team ID |
| Variable | `IOS_BUNDLE_ID` | App Bundle ID (default: `io.happyclaw.ios`) |
| Variable | `IOS_APP_GROUP` | App Group ID (default: `group.io.happyclaw.ios`) |
| Variable | `TESTFLIGHT_GROUPS` | Optional comma-separated TestFlight beta group names attached in a separate best-effort step after upload (never blocks primary/internal delivery) |
| Variable | `TESTFLIGHT_EXTERNAL_GROUPS` | Optional comma-separated external TestFlight group names (best-effort attach + auto-submit Beta App Review without failing main release) |
| Variable | `ENABLE_LIVE_ACTIVITIES` | Default `YES` in TestFlight (embeds App-Group-free `HappyClawWidgets` for Dynamic Island & Lock Screen Live Activities; set `NO` to disable) |
| Variable | `ENABLE_ICLOUD_KVS` | Default `YES` in TestFlight (auto-enables `ICLOUD` KVS on the App ID via ASC API and injects `HappyClawICloudKVSEnabled`; set `NO` to disable) |
| Variable | `ENABLE_APNS` | Default `YES` in TestFlight (auto-enables `PUSH_NOTIFICATIONS` on the App ID via ASC API and embeds `aps-environment=production`; set `NO` to disable) |
| Variable | `ENABLE_SYSTEM_EXTENSIONS` | Optional (`YES`) to embed App Group Status Widget + Share Extension + shared Keychain after linking `group.io.happyclaw.ios` in Apple Developer Portal |
| Variable | `ENABLE_WATCH_APP` | Optional (`YES`) to build and embed the `HappyClawWatch` companion watchOS 26 app (`<IOS_BUNDLE_ID>.watchkitapp`) |
| Variable | `REQUIRE_REUSABLE_DEV_CERT` | Optional (`YES`) to fail fast when `APPLE_DEV_CERT_P12_BASE64` / `APPLE_DEV_CERT_PASSWORD` are unset instead of falling back to ephemeral cert creation |
| Variable | `STRICT_CAPABILITIES` | Optional (`YES`) to fail fast instead of downgrading `ENABLE_APNS` / `ENABLE_ICLOUD_KVS` / `ENABLE_LIVE_ACTIVITIES` when ASC auto-provisioning fails |

## macOS Releases

[The release workflow](.github/workflows/release.yml) also produces an unsigned DMG and ZIP for artifacts, tagged GitHub Releases and, with `-f publish_macos_github_release=true`, the rolling `macos-latest` prerelease. Signing, notarization and Mac TestFlight delivery are not implemented.

iOS 签名证书清理沿用 main 的方案：配置固定可复用的 `APPLE_DEV_CERT_P12_BASE64` 时跳过清理；否则 `ci/cleanup_ephemeral_dev_certs.rb` 仅撤销名称含 “Created via API” 的开发证书，可用 `PRESERVE_DEV_CERT_ID` / `PRESERVE_DEV_CERT_SERIAL` 保护指定证书，`--dry-run` 只列出不撤销。详见 `docs/DEVELOPMENT_GUIDELINES.md`。

## 批次 4：系统集成与可选签名能力

本地默认关闭全部可选签名扩展（`ruby ci/generate_project.rb` 不带环境变量时保持 App-only 签名）；而 TestFlight 工作流默认开启无需手工配置 App Group 的三项能力（`ENABLE_LIVE_ACTIVITIES=YES`、`ENABLE_ICLOUD_KVS=YES`、`ENABLE_APNS=YES`，由 `ci/ensure_apple_capabilities.rb` 自动幂等开通，若 ASC 暂无法开通某项则在非严格模式下自动降级为 `NO` 并写入 GitHub Step Summary，也可在 GitHub `ios-testflight` 环境显式设为 `NO` 关闭），需手工关联 App Group 的 `ENABLE_SYSTEM_EXTENSIONS` 与配对表端 `ENABLE_WATCH_APP` 仍默认关闭——这两项仅在显式设为 `YES` 时启用，一旦开通或注册失败会直接中止构建（fail-fast，不静默降级），以便在 API Key 权限不足或尚未关联 App Group 时立即暴露配置问题。正式开发/CI 使用 `ruby ci/generate_project.rb`，它把系统扩展、独立灵动岛、Apple Watch、iCloud KVS、APNs 五个正交开关组合成同一份生成的工程与 entitlement，避免互相覆盖。开关是**生成工程时的环境变量**，仅在 Config.xcconfig 中设置不会启用 target。不要直接手改生成的 `.xcodeproj` 或 `HappyClaw.generated.entitlements`。

```bash
# 保持原有 App-only 签名（本地默认）
ruby ci/generate_project.rb
# 单独启用灵动岛 / 锁屏实时活动、iCloud KVS、APNs（无需 App Group，TestFlight 默认组合）
HAPPYCLAW_LIVE_ACTIVITIES=YES HAPPYCLAW_ICLOUD_KVS=YES HAPPYCLAW_APNS=YES ruby ci/generate_project.rb
# 叠加启用需要 App Group 的主屏小组件 + 分享扩展，以及独立可选的 Apple Watch
HAPPYCLAW_SYSTEM_EXTENSIONS=YES HAPPYCLAW_WATCH_APP=YES HAPPYCLAW_ICLOUD_KVS=YES HAPPYCLAW_APNS=YES ruby ci/generate_project.rb
# 检验全部 32 种开关组合，最后恢复调用者的配置
ruby ci/test_project_capabilities.rb
```

在 Apple Developer 后台完成下列配置后，才将 GitHub `ios-testflight` 环境变量 `ENABLE_SYSTEM_EXTENSIONS=YES`：

| Identifier / 能力 | 后台配置 | GitHub 变量 / 构建设置 |
| --- | --- | --- |
| 主 App | 保留现有显式 App ID，开启 App Groups | `IOS_BUNDLE_ID` → `HAPPYCLAW_BUNDLE_ID` |
| Widget Extension | 注册 `<IOS_BUNDLE_ID>.widgets`；主屏状态小组件还需开启 App Groups | 仅灵动岛模式随 `ENABLE_LIVE_ACTIVITIES=YES` 默认创建/嵌入（无需 App Groups）；完整主屏小组件随 `ENABLE_SYSTEM_EXTENSIONS=YES` 嵌入 |
| Share Extension | 注册 `<IOS_BUNDLE_ID>.share`，开启 App Groups | 随 `ENABLE_SYSTEM_EXTENSIONS=YES` 创建/嵌入 |
| Apple Watch（独立可选） | 注册 `<IOS_BUNDLE_ID>.watchkitapp`，与 iPhone App 配对，不需要 App Group 或共享钥匙串 | 随 `ENABLE_WATCH_APP=YES` 创建/嵌入（与 `ENABLE_SYSTEM_EXTENSIONS` 解耦） |
| App Group | 注册组并关联主 App、Widget 和 Share 三个 App ID | `IOS_APP_GROUP`（默认 `group.io.happyclaw.ios`）→ `HAPPYCLAW_APP_GROUP` |
| Keychain Sharing | 主 App 与 Share Extension 的 Xcode 签名配置均声明共享访问组；更新对应开发/分发 provisioning profiles，确保允许该访问组 | 自动使用 `$(AppIdentifierPrefix)$(HAPPYCLAW_BUNDLE_ID).shared`，无需额外 GitHub 变量；前缀使用签名的 App Identifier Prefix，兼容历史团队 |
| iCloud KVS（已有、独立可选） | 主 App ID 开启 iCloud / Key-value storage | `ENABLE_ICLOUD_KVS=YES` → `HAPPYCLAW_ICLOUD_KVS` |
| APNs（已有、独立可选） | 主 App ID 开启 Push Notifications，并配置后端推送 | `ENABLE_APNS=YES` → `HAPPYCLAW_APNS` |

自动签名的 ASC API key 所属团队需有权限管理这些 Identifier、App Group 与 profiles。Widget/分享扩展无需单独创建 App Store Connect 应用。本批次 Live Activity **不需要 APNs**，通过主 App 的 `NSSupportsLiveActivities` 和本地 ActivityKit 启动/更新；App Intents 使用 App Shortcuts，无需旧 SiriKit entitlement。能力暂未开通时，将 `ENABLE_SYSTEM_EXTENSIONS` 留空并重新生成即可退化。

- 快捷指令/Siri：“在 HappyClaw 发起任务”（工作区精确名称或 ID、提示词、新会话开关）、“打开会话”（工作区、会话 ID）、“查看待处理”。任务快捷指令显式发送，需先登录；存在未处理草稿时会提示处理后重试。
- 深链：`happyclaw://new?workspace=<编码后的名称或ID>&prompt=<编码后的提示词>&newSession=true`、`happyclaw://session?workspace=<ID>&id=<会话ID>`、`happyclaw://pending`。URL 只导航或准备草稿，由用户点击发送；原 `happyclaw://pair?...` 仍需配对确认。深链只作用于当前已登录服务器。
- Widget 显示运行数、待处理数及最近会话，使用 App Group 内原子写入的轻量 JSON；没有 token 或消息正文。状态变化后主 App 去抖写入并请求 WidgetKit 刷新；系统决定实际刷新时间，App 挂起时没有实时保证。锁屏内容标记为隐私敏感；注销/切换账号会清空共享快照。
- 实时活动默认开启，可在“账号与服务器设置 → 实时活动与灵动岛”关闭或重新开启。显示工作区/会话、当前工具、计时与“需要你回答”；完成/失败后保留约 3 分钟。**仅 App 运行期间（前台或系统允许的短暂后台）更新**，挂起、强退、离线后不会持续更新；90 秒后提示状态待刷新，需打开 App。开始时已运行的任务计时从 App 观察/恢复到的时间开始。系统可能因权限、容量或设备限制拒绝创建，错误在 App 显示。
- 分享扩展可选择工作区与已有/新会话，支持文本、链接和最多 10 张图片；图片转成 JPEG，每张最多 10 MB。使用现有 `/api/groups`、`/api/groups/:jid/agents`、`/api/groups/:jid/sessions` 和 `/api/messages`，无需新增后端。发送失败留在扩展内提示，可按原请求幂等重试；首次发送后锁定内容与目的地，避免超时后重试改变请求。取消可退出重新分享。
- 主 App 保留旧钥匙串 service/访问组，不迁移或删除既有凭据；登录/恢复后另外复制到仅主 App 与 Share Extension 可访问的 Keychain 访问组，采用 `AfterFirstUnlockThisDeviceOnly`，不写 UserDefaults/App Group 文件，也不进入 Widget。注销/切换账号/Demo 清除共享副本；扩展在发送前后比对凭据，身份已变化时拒绝继续。升级后先打开主 App 登录/恢复一次，扩展才能读取凭据。系统扩展关闭时不会尝试读取 App Group 或共享钥匙串。
- iPad/macOS：⌘K 命令面板、⌘N 新会话、⌘⇧N 新工作区、⌘F 搜索会话、⌘. 停止、⌘↩ 发送、⌘⇧↩ 引导。命令面板与输入补全支持 ↑/↓/回车。macOS 多窗口共享模型、连接与代次，但各自持有 AppStore 窗口实例，独立选择会话、编辑草稿和显示检查器；窗口草稿在当前进程内独立，不提供跨重启的每窗口恢复。

CI 的 iOS Simulator job 同时覆盖扩展关闭/开启；TestFlight 与 smoke 脚本复用同一生成器。扩展开启后的真机签名与 Siri、锁屏、灵动岛、系统分享面板仍需在已配置能力的团队/设备上验收。

## 批次 5：能力与账号管理

- 智能体列表可新建、编辑四段提示词/模型/头像/运行策略、复制和删除；AI 生成与优化先展示建议，再由用户应用并保存。内置智能体不能复制或删除，关联工作区阻止删除时显示服务端原因。未编辑的运行策略及子代理配置保留。
- Skills 支持在线搜索、详情、技能包/GitHub 安装、Git 分支/子目录导入和 ZIP 导入。系统或宿主来源只读，个人技能可启停和删除。MCP 支持个人/系统及工作区 stdio、HTTP、SSE 配置；系统配置仅管理员可修改。环境变量与 headers 始终遮罩，修改时显式替换整组，未选替换则保留服务端密钥。
- 工作区列表工具栏或长按 →「工作区设置」可管理自定义环境变量、MCP 继承/选择，以及工作区独立 Skills/MCP。环境变量只向管理员或具备 `manage_group_env` 的工作区所有者开放，后端仍执行所有权及宿主执行权限校验。服务商专用环境字段通过独立表单按字段替换，未选择的密钥保留。
- 账号设置 →「个人资料、密码与账号安全」提供显示名/表情头像与图片上传、密码轮换、2FA、恢复码、通行密钥及登录设备管理。iOS 原生通行密钥注册使用 AuthenticationServices，需要服务器域名的 `webcredentials` Associated Domains 与 AASA；默认发布不新增此签名能力，未配置时显示系统错误并可打开服务器 `/settings` 在浏览器添加。macOS 使用浏览器添加。密码轮换同时更新本机/分享扩展凭据并重建 WebSocket。
- IM 账号支持所有后端渠道的创建、测试、启停、删除、配对码及微信/WhatsApp 二维码授权，授权状态通过显式刷新获取；微信支持补交验证码。二维码可以打开链接或在另一屏幕扫码。旧版默认账号不能删除；绑定未解除时显示后端拒绝原因。
- 用量总览进入「用量明细与筛选」，支持日期窗口、模型、智能体、工作区、来源及管理员用户筛选，50 条分页。普通用户由后端限定为本人。
- Demo 支持智能体编辑/复制/删除，其他需真实外部系统或安全凭据的管理操作就地说明不可用。

### Apple Watch（可选）

`Apps/iOS/watch-companion.yml` 声明独立的 `HappyClawWatch` watchOS 26 App，通过 `ENABLE_WATCH_APP=YES` → `HAPPYCLAW_WATCH_APP=YES` → `ci/generate_project.rb` 控制（与 `HAPPYCLAW_SYSTEM_EXTENSIONS` 解耦），**默认关闭，现有发布不强制要求 watchOS provisioning profile**。开启后的 iPhone App 会嵌入 Watch App；签名团队需支持对应 Watch Identifier（`ci/ensure_apple_capabilities.rb` 会自动注册 `<IOS_BUNDLE_ID>.watchkitapp`），完整 Xcode 需安装 watchOS SDK。Watch 仅直接编译无网络依赖的共享协议源码，不链接语音模型或外部 SwiftPM 包。图标沿用主 App 的 1024 像素资源，采用 Apple 的[单尺寸图标配置](https://developer.apple.com/documentation/xcode/configuring-your-app-icon)。

Watch 显示待处理收件箱及运行中会话，可提交提问的单选/多选答案、批准/拒绝工作项和停止会话。通过 WatchConnectivity 获取 iPhone 快照并请求 iPhone 代调现有 API，**Watch 不持有 token**；拒绝工作项对应后端 stop 操作。没有可选答案或尚未加载详情的提问提示在 iPhone 处理。快照/命令 90 秒过期，iPhone 校验账号代次、事项版本、权限和答案，并防止同一请求或事项版本重复执行。离线/不可达时显示错误，操作不会排队留待后台执行；超时后请在 iPhone 核对结果并刷新。切换账号/注销发布空快照，旧账号命令会被拒绝。

WatchConnectivity 与 iPhone 前台/系统允许的后台执行有关，不保证 iPhone 被挂起、强退或断网时实时刷新，也不新增 APNs 服务。验证时应在成对 iPhone/Watch 模拟器或真机上检查安装、刷新、单/多选、批准/拒绝、停止、超时、重复请求、账号切换与注销。

### 审查修复中的实现取舍

- Keychain 继续同步执行少量凭据读写：身份退休必须在首次挂起前使旧凭据与 Share Extension 镜像失效；登录成功保存与账号切换需要严格顺序。当前只存单条小型凭据，不在列表/流式更新中读取。将来若改为后台，需要带序号的串行凭据仓库，避免注销清理覆盖新登录；不能直接用独立 Task 包装各次读写。
- 分享文件不随页面消失删除；进程启动时清理超过 24 小时的过期文件，避免 SwiftUI 消失早于系统分享结束。回复图片在后台使用 Core Text/ImageIO 绘制与编码，SwiftUI 不在主线程分配整页截图。
- `Info.plist` 能力开关的缺省门禁按系统框架行为区分：`UbiquitousKeyValueStoreAdapter.isEntitlementDeclared` 采用严格 **fail-closed**（必须同时存在已启用的 `HappyClawICloudKVSEnabled` 以及含有效 `<TeamID>.<BundleID>` 前缀的 `HappyClawICloudKVStoreIdentifier`，防止未签名构建或测试进程触碰 `NSUbiquitousKeyValueStore.default` 触发系统 `BUG IN CLIENT OF KVS` 故障）；`HCInfoPlistFlag.isAPNsBuildEnabled` 在主 App 显式注入 `HappyClawAPNsEnabled=NO` 时拦截无推送签名的调用，仅在非 App 测试 bundle 完全缺失该键时默认放行，以便单元测试覆盖 `UNUserNotificationCenter` / `NSCocoaErrorDomain` 运行时错误分支。
