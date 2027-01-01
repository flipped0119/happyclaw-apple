# RFC-0005: 深化本地 Swift Packages 模块拆分与原生 Xcode Synchronized Folders 工程化

- **状态**：Partially Implemented（Track A Wave A1+A2 `#322` 已合入；Track B 原生 `.xcodeproj` 暂缓）
- **关联 Issue**：#319（联动 RFC-0001 `#83` / `#84` / `#89` / `#91` / `#92` / `#103` / `#110`）
- **作者**：@flipped0119
- **日期**：2026-12-27
- **代码基线**：`main @ c982bc9`
- **编号说明**：`RFC-0002` 为 [`0002-apns-live-activity-and-widgets.md`](0002-apns-live-activity-and-widgets.md)（`#112` / `#337`）；`RFC-0003` 为 [`0003-ios-fluidity-and-hig-polish.md`](0003-ios-fluidity-and-hig-polish.md)（`#167`）；`RFC-0004` 协议能力已并入 `#320` / `#336` 落地而未单独入库；本提案采用 `RFC-0005`。

---

## 1. 背景与问题证据

在评估「深化本地 Swift Packages」与「用原生 Xcode 16+/27 Synchronized Folders + 薄 `.xcodeproj` 替代 `project.yml`（XcodeGen）」两项工程演进时，必须**把方案拆成两条独立轨道**并对照 `happyclaw-apple` 当前的真实代码结构与 CI 约束逐项核对，而不是照搬其他仓库的结论。

### 1.1 代码体量与耦合实测（`main @ c982bc9`）

#### App 壳层早已极薄，瓶颈不在 `Apps/`

| 目录 | Swift 源码文件 | 源码行数 | 说明 |
| --- | ---: | ---: | --- |
| `Apps/Shared` | 2 | 306 | 场景入口与平台桥接 |
| `Apps/iOS/Sources` | 1 | 85 | iOS App 入口 |
| `Apps/macOS/Sources` | 1 | 187 | macOS App 入口 |
| `Apps/Widgets` | 1 | 80 | 状态小组件扩展 |
| `Apps/ShareExtension` | 1 | 475 | 分享扩展 |
| **App 源码合计** | **6** | **1,133** | 无大规模共享源码重复编译问题 |
| `Apps/iOS/Tests` | 2 | 162 | 宿主单测 |
| `Apps/iOS/UITests` | 18 | 3,750 | iOS UI E2E 测试 |

#### 真正的编译与架构瓶颈在 `Packages/HappyClawFeatures` 单体巨包

| 本地 Package | 源码文件 | 源码行数 | 测试文件 | 测试行数 | 总行数 |
| --- | ---: | ---: | ---: | ---: | ---: |
| `Packages/HappyClawKit` | 44 | 11,992 | 34 | 8,311 | 20,303 |
| `Packages/HappyClawCore` | 43 | 8,669 | 36 | 6,700 | 15,369 |
| `Packages/HappyClawSession` | 16 | 5,147 | 9 | 3,390 | 8,537 |
| `Packages/HappyClawDemo` | 12 | 4,059 | 2 | 629 | 4,688 |
| `Packages/HappyClawDesignSystem` | 19 | 4,037 | 9 | 598 | 4,635 |
| `Packages/HappyClawDiagnostics` | 6 | 1,472 | 4 | 530 | 2,002 |
| `Packages/HappyClawVoice` | 2 | 245 | 1 | 65 | 310 |
| **下层 7 包小计** | **142** | **35,621** | **95** | **20,223** | **55,844** |
| **`Packages/HappyClawFeatures`** | **224** | **57,971** | **113** | **37,534** | **95,505** |

`Packages/HappyClawFeatures` 单个 SwiftPM target 的体量达到 **95,505 行**（源码 57,971 行 + 测试 37,534 行），一家体量超过其余 7 个本地 Package 总和。由此造成 3 项直接痛点：

1. **测试与增量编译长尾瓶颈**：`ci/run_all_tests.sh:21` 已明确注释 *“HappyClawFeatures alone takes as long as the other seven packages together, so it gets a lane of its own”*。更关键的是 `ci/affected_packages.py` 以 `Packages/<Name>` 为粒度计算变更闭包——修改任意一个小页面（如 `Features/Agents` 或 `Features/Auth`）1 行代码，都会触发 5.8 万行源码 + 3.7 万行测试的全量重编，以及整套 iOS Simulator `xcodebuild test -scheme HappyClawFeatures`。
2. **模块边界停留在脚本事后扫描**：下层 7 包已具备编译器级隔离，但 `HappyClawFeatures` 内 8 个 Feature + `Shell` + `Services` + `Session` + `State` 同处一个 Swift module，`Chat` 独占 `HappyClawVoice`、禁止跨 Feature 互相引用、禁止触碰 `LocalStore` 写门面仍依赖 `ci/check_architecture_guards.sh`（正则/awk）而非编译器 `import` / `internal` 强约束。值得注意的是，`ci/check_architecture_guards.sh:731-739` 已提前内置 `Packages/*Feature` 与 `Packages/HappyClawFeatures/Sources/*Feature` 守卫钩子，与 RFC-0001 修订 1 §2 的目标架构完全一致。
3. **拆包并不需要等待 `#83`（彻底删除 `AppStore`）归零**：对 `HappyClawFeatures` 子目录做 `AppStore` 引用审计（按字符串出现行数统计）显示，大量高体积模块早已接近或完全零耦合：

| `HappyClawFeatures` 子目录 | 源码文件 | 源码行数 | `AppStore` 引用行 | 拆包就绪度 |
| --- | ---: | ---: | ---: | --- |
| `Features/WorkItems` | 2 | 464 | **0** | 非 UI 领域 Store：纯刷新触发器下沉 `Core`，`WorkItemsStore` 归口 `HappyClawSession`（非 UI Feature） |
| `Features/Agents` | 2 | 393 | **0** | `AgentDirectory` 仍引用 `HappyClawFeatures/Session` 内的 `AccountSession`/`SceneSession` 及 `account.store`，须先加窄端口协议或随 `#83` 解耦后再拆 |
| `Features/Chat/Collection` | 10 | 1,931 | **0** | 9 文件立即可入 `ChatUI`（`ChatStressAutopilot` 等 1 文件含 `SceneSession` 留宿主） |
| `Features/Chat/NativeProse` | 3 | 1,194 | **0** | 立即可入 `ChatUI` |
| `Features/Chat/Scroll` | 17 | 3,047 | **0** | 立即可入 `ChatUI` |
| `Features/Chat/Status` | 1 | 372 | **0** | 含 `SceneSession` 引用，暂留宿主（Wave A3 收口） |
| `Features/Chat/Composer` | 10 | 2,404 | 1 | 8 个纯组件文件直接入 `ChatUI`，`GlassChatComposer` 留宿主 |
| `Features/Chat/FollowUps` | 1 | 346 | 1 | 依赖 `AppStore`/`SceneSession`，留宿主（Wave A3） |
| `Features/Chat/Trace` | 5 | 1,270 | 2 | 3 个纯渲染文件直接入 `ChatUI`，流式行留宿主 |
| `Features/Chat/Messages` | 13 | 3,051 | 4 | 10 个纯渲染文件直接入 `ChatUI`，主消息行留宿主 |
| `Features/Chat`（顶层文件） | 53 | 12,584 | 30 | 约 32 个纯渲染器/辅助文件直接入 `ChatUI`，状态编排随 `#91` 入 `ChatFeature` |
| `Features/Automations` | 2 | 699 | 1 | 随 `#83` 拆出 |
| `Features/Workspaces` | 2 | 651 | 4 | 随 `#93` 拆出 |
| `Features/Auth` | 4 | 1,471 | 5 | 随 `#98` 拆出 |
| `Features/Sessions` | 7 | 1,916 | 5 | 随 `#92` 拆出 |
| `Features/Platform` | 15 | 2,928 | 11 | 随管理页收敛拆出 |
| `Services` | 17 | 2,726 | 19 | 纯无 UI 策略下沉 `Core`，跨 Feature UI/系统服务拆 `FeatureSupport`（`PendingBadgeAuthorization` 含 `UserNotifications`/`#if os(`，入 `FeatureSupport`） |
| `Shell` | 20 | 5,676 | 21 | 随 `#103` 独立为 `HappyClawShell` |
| `Session` | 16 | 5,994 | 50 | 与 `State` 随 `#83` 收敛进 `HappyClawSession` |
| `State` | 24 | 8,854 | 65 | 纯策略/Outbox 下沉 `Core`/`Session`；`AppStore*.swift`（约 6,906 行）归口 `#83` 逐步消解 |

### 1.2 XcodeGen（`project.yml`）在 HappyClaw Apple 中的实际摩擦与特殊约束

当前仓库通过 `project.yml`（203 行）+ `Apps/iOS/default-entitlements.yml` + `Apps/iOS/system-extensions.yml` + `ci/generate_project.rb`（74 行）生成 `HappyClaw.xcodeproj`（gitignored），并为此维护了 `ci/test_project_capabilities.rb`（134 行）和 `ci/check_test_plans.py`（380 行）等配套脚本。

#### 痛点证据
1. **破坏增量构建缓存与 Xcode 状态**：PR `#313` 引入 `ci/stable_mtimes.py` 按 git blob 稳定 mtime 以保住自建 runner 增量编译缓存，但 `.dev.json`、CI 和本地每次构建都要先执行 `ruby ci/generate_project.rb` 重吐 `HappyClaw.xcodeproj/project.pbxproj` 与 `*.generated.entitlements`，刷新工程 mtime 并冲掉 Xcode GUI 里的本地签名、断点、Scheme 环境变量和索引状态。
2. **Xcode GUI / Preview / Instruments / Xcode MCP 无法开箱即用**：克隆仓库后不存在 `HappyClaw.xcodeproj`，必须先安装 `xcodegen` 并运行 `ruby ci/generate_project.rb`。
3. **第三方工具链依赖与 `PBXNativeTarget` UUID 脆性绑定**：`.github/actions/prepare-apple-runner/action.yml` 必须检查或 `brew install xcodegen`；`Apps/iOS/TestPlans/{Smoke,Full}.xctestplan` 硬编码了 24 位 hex Target ID（`59FCDDC8D163B7F65B7F3C98` / `86F32002B43509D0D1F3E4E3`），不得不编写 381 行 `ci/check_test_plans.py` 防止 XcodeGen 重算 ID 漂移。
4. **Xcode 27 / iOS 26–27 新特性滞后**：`AppIcon.icon`（Icon Composer）、新版 String Catalog 符号生成、Build Rules、SwiftPM Traits 及后续扩展类型都受制于 XcodeGen 适配进度。

#### HappyClaw 独有的硬约束（不可照搬简单单目标项目）
与只有单一签名配置的 App 不同，HappyClaw Apple 必须持续支持 **3 维能力开关（`2³ = 8` 组合）**：
- `HAPPYCLAW_ICLOUD_KVS=YES|NO`：控制 `com.apple.developer.ubiquity-kvstore-identifier` entitlement 与 Info.plist `HappyClawICloudKVSEnabled`（`CloudSyncStore` 强依赖此 fail-closed 门控，防止未签名 KVS 触发 `BUG IN CLIENT OF KVS`）。
- `HAPPYCLAW_APNS=YES|NO`：控制 `aps-environment` entitlement 与 Info.plist `HappyClawAPNsEnabled`。
- `HAPPYCLAW_SYSTEM_EXTENSIONS=YES|NO`：控制是否嵌入 `HappyClawWidgets.appex` 与 `HappyClawShare.appex` 以及主 App 的 `application-groups` / `keychain-access-groups`。该开关保证了未注册 `.widgets`/`.share` Bundle ID 的个人开发者或未开启扩展的 TestFlight 通道仍可无阻签名发版。

---

## 2. 目标与非目标

### 目标
1. **Track A — 深化本地 Swift Packages（高优先、纯正收益、与 Track B 完全解耦）**：
   - 打破 `HappyClawFeatures` 9.5 万行单体瓶颈：Wave A1 先下沉零 UI/零 `AppStore` 纯策略与 `MessageOutboxStore` 至 `HappyClawCore` / `HappyClawSession` 并抽离共享 UI/系统服务包 `HappyClawFeatureSupport`；Wave A2 抽离零 `AppStore` 依赖的聊天渲染与组件包 `HappyClawChatUI`；Wave A3 随 `#83`/`#91`/`#92`/`#103` 拆出其余叶子 Feature 与 `HappyClawChatFeature` / `HappyClawShell`。
   - 用 Swift 编译器 `import` 依赖图取代易漏的文本扫描，逐步落地 RFC-0001 修订 1 §2 目标模块拓扑。
   - 缩小 `ci/affected_packages.py` 与增量编译半径，显著降低非 Chat 改动时的本地 `ci/run_all_tests.sh` 与 CI 测试耗时。
2. **Track B — 原生 Xcode Synchronized Folders + 极薄 `.xcodeproj`（独立轨道、可控演进）**：
   - 将所有 Build Settings 完整抽入 `Apps/Config/*.xcconfig`，将 8 组能力配置固化为静态 `Apps/iOS/Entitlements/*.entitlements` + `.xcconfig`，实现零生成文件、零工作树污染。
   - 入库采用 Xcode 16+/27 `PBXFileSystemSynchronizedRootGroup` 的极薄 `HappyClaw.xcodeproj`，使 `Apps/` 下增删源码保持 **0 行 `pbxproj` diff**，同时克隆即支持 Xcode GUI / Preview / Instruments / Xcode MCP。
   - 保留 3 维能力开关（8 组合）与 App-only 签名降级的完整语义，并用 `ci/check_xcodeproj_hygiene.rb` 守卫防止 `pbxproj` 退化膨胀。

### 非目标
- 不在本 RFC 中替代 RFC-0001 `#83` 删除 `AppStore`，也不变更任何运行时状态机、同步协议、持久化路径或 UI 交互行为。
- 不把 `HappyClawFeatures` 强行拆成十余个碎片化独立本地 Package（避免 `Package.swift` 样板爆炸和重复依赖声明）。
- 不在 `.xcconfig` 与静态能力矩阵完成等价验证前删除 `project.yml` 或 `ci/generate_project.rb`。
- 不弱化 `HappyClawICloudKVSEnabled` / `HappyClawAPNsEnabled` / App Group / Keychain Access Group 的 fail-closed 安全边界。

---

## 3. 设计方案

两条轨道**完全解耦**：Track A 不依赖去掉 `project.yml`，可优先落地并立刻收获构建与测试加速；Track B 在任意时间窗口按 B1 → B2 → B3 渐进切换。

### 3.1 Track A：本地 Swift Packages 深化设计

#### 目标依赖拓扑（对齐 RFC-0001 修订 1 §2）

```mermaid
flowchart TB
  subgraph Apps["Apps/（薄壳，Synchronized Folders）"]
    iOS["HappyClaw / HappyClawFull"]
    mac["HappyClawMac"]
    W["HappyClawWidgets"]
    S["HappyClawShare"]
  end

  subgraph UIPackages["UI 与 Feature 层"]
    Shell["HappyClawShell（终态独立包）"]
    ChatF["HappyClawChatFeature（独占 HappyClawVoice）"]
    ChatUI["HappyClawChatUI（独立包：纯聊天渲染/滚动/输入组件）"]
    LeafTargets["HappyClawFeatures（同包多 Target：Agents/Auth/Sessions/Workspaces/Automations/Platform）"]
    Support["HappyClawFeatureSupport（独立包：跨 Feature UI 支撑与系统服务）"]
    DS["HappyClawDesignSystem / HappyClawDesignTokens"]
  end

  subgraph DomainAndBase["领域与基础层（无 SwiftUI）"]
    Session["HappyClawSession（GRDB / EventRouter / LocalStore / 非 UI 领域 Store）"]
    Core["HappyClawCore（纯策略与缓存）"]
    Kit["HappyClawKit（REST / WS / 模型 / Keychain）"]
    Voice["HappyClawVoice"]
    Diag["HappyClawDiagnostics"]
    Demo["HappyClawDemo"]
  end

  iOS & mac --> Shell
  W & S --> Core & Kit
  Shell --> ChatF & LeafTargets & Support
  ChatF --> ChatUI & Support & Voice & Session
  LeafTargets --> Support & Session
  ChatUI --> Support & DS & Session & Core & Kit
  Support --> DS & Session & Core & Kit
  DS --> Core
  Session --> Core & Kit
  Voice --> Kit
  Demo --> Core & Kit
  Diag --> Kit
```

#### 混合粒度拆分原则（大包独立 Package + 小型叶子同包多 Target）

| 模块 | 载体形态 | 职责边界 | 为什么选这种形态 |
| --- | --- | --- | --- |
| `HappyClawChatUI` | 独立本地 Package（`Packages/HappyClawChatUI`） | 零 `AppStore` 依赖的聊天组件：`Collection`、`Scroll`、`NativeProse`、无状态 Markdown/Diff/Mermaid/代码高亮/附件渲染器、纯视图态 `Composer`/`Messages`/`Trace` 组件（通过窄协议与宿主解耦） | 聊天模块占 `HappyClawFeatures` 45.2%（26.2k 行）；独立本地 Package 可直接被 `ci/affected_packages.py` 与 `ci/run_all_tests.sh` 独立分 lane 并行测试，改动非 Chat 代码时完全跳过约 1.6 万行聊天 UI 编译与测试 |
| `HappyClawFeatureSupport` | 独立本地 Package（`Packages/HappyClawFeatureSupport`） | 跨 Feature 复用的非业务 UI 支撑与系统集成：`HCToastWindow`、`HCClipboard`、`AppLockCoordinator`/`AppLockGateViews`、`PreferencesStore`、`APNsPushCenter`、`MarkdownImageStore`、`PendingBadgeAuthorization`、`VoicePreferencesPersistence`、`HCInteractionTiming`、`ChatImageCodec` 等（严格只依赖 `Kit`/`Core`/`Session`/`DesignSystem`） | 向上为所有 Feature 提供稳定的公共 UI 基础设施；同时将 `Services/` 与 `State/` 中严格零 UI、零 `UserNotifications`、零 `#if os(` 的纯策略文件（`HCDraftPersistencePolicy`、`HCCoalescedWrite`、`PersistenceDefaultsKeys`、`SessionMessageDiskCachePolicy`、`ActiveMessagesMemo`、`PendingOutgoingMessage`、`ShareFiles`、`WorkItemsMessageRefreshTrigger` 等）下沉 `HappyClawCore`，将 `MessageOutboxStore` 等非 UI 持久化 Store 下沉 `HappyClawSession`，走无 UI 秒级 `swift test` |
| 小型叶子 Feature（`AgentsFeature`、`AutomationsFeature`、`WorkspacesFeature`、`AuthFeature`、`SessionsFeature`、`PlatformFeature`；注：`WorkItemsStore` 为纯非 UI Store，终态归口 `HappyClawSession`） | `Packages/HappyClawFeatures` 内的独立 SwiftPM Targets（随 Wave A3 与 `#83` 端口解耦后拆分） | 每个 UI Feature 各自成为独立 `.target` 与 `.testTarget`，严禁彼此 `import`，跨 Feature 跳转统一走 `HappyClawSession.FeatureRouter`；在 `AccountSession`/`SceneSession` 仍位于 `HappyClawFeatures` 期间不强拆以免制造环依赖 | 合计约 8k 行、每个仅 0.4k–2.9k 行；作为同包多 Target 共享一份 `Package.swift` / `Package.resolved`，避免多份冗余清单，同时获得 100% 编译器边界隔离与增量编译半径收缩，且直接命中 `ci/check_architecture_guards.sh:736-739` 已预置的 `*Feature` 守卫 |
| `HappyClawChatFeature` & `HappyClawShell` | 终态独立本地 Package（Wave A3，随 `#83` / `#91` / `#103` 收口） | `HappyClawChatFeature` 封装聊天状态编排并独占 `HappyClawVoice` 依赖；`HappyClawShell` 封装 iPhone/iPad/macOS 导航壳层与 `FeatureRouter` 装配 | 编译器级锁死“仅 Chat 可引用 `HappyClawVoice`”和“Shell 汇总装配、Feature 互不可见”，并把快照测试（`swift-snapshot-testing`）隔离在 `Shell` 测试中，不再拖慢其他包解析 |

#### CI、测试脚本与既有架构守卫同步升级
1. `ci/run_all_tests.sh` 与 `.github/workflows/ios-ci.yml`：将新增独立 Package（`HappyClawFeatureSupport`、`HappyClawChatUI` 等）按耗时均衡分配到 `SWIFT_LANES` 并同步更新 `ios-ci.yml` 中硬编码的包测试列表与 Release `-O` 覆盖；第 4 步 iOS Simulator 测试必须覆盖全部含 `UIKit` 条件编译的 UI 包（`HappyClawFeatureSupport`、`HappyClawChatUI`、`HappyClawFeatures`），确保 `ci/local_ci_gate.py` 产出的 `local-ci` 凭证与远端 `SwiftPM Unit Tests` 严格等价。
2. `ci/affected_packages.py`：自动扫描 `Packages/*/Package.swift` 已有天然支持；对新独立 Package 零手工配置即可在 PR CI 中精准跳过无关包测试。
3. `ci/check_architecture_guards.sh`、`ci/architecture-baseline.txt`、`ci/state-owners.txt` 与 `ci/audit_regression_test.rb`：
   - 新增 `HappyClawFeatureSupport`、`HappyClawChatUI` 的严格 `check_allowed_imports` 白名单（禁止 `GRDB`、`HappyClawDemo`、`HappyClawVoice`）与 `check_no_local_store_writer`；
   - 同步扩展既有路径强绑定守卫，避免文件迁出 `Packages/HappyClawFeatures` 后守卫静默失效：包括聊天滚动 `Task.sleep` 禁令（覆盖 `HappyClawChatUI/Sources/HappyClawChatUI/Scroll`）、`view_api_client` / `require_in_type` / `require_in_dir`、以及 Wave A3 时在 `check_split_feature_target` 中同时放行 `HappyClawChatFeature` 的 `HappyClawVoice` 权限；
   - 移出 `State/` 的文件同步清理 `ci/state-owners.txt`；迁出含 `#if os(` 文件时在 `ci/architecture-baseline.txt` 做严格 1:1 预算转移（总 `if_os` 只降不升）。

---

### 3.2 Track B：原生 Xcode Synchronized Folders + 极薄 `.xcodeproj` 设计

#### 1. 全 `.xcconfig` 化目录结构（`Apps/Config/`）

将当前散落在 `project.yml`、`Apps/iOS/system-extensions.yml` 和 `ci/generate_project.rb` 中的全部 Build Settings 抽离到版本控制下的分层 `.xcconfig`：

```text
Apps/Config/
├── Base.xcconfig                  # SWIFT_VERSION=6.0, SWIFT_STRICT_CONCURRENCY=complete, GENERATE_INFOPLIST_FILE=NO, CODE_SIGN_STYLE=Automatic, ENABLE_USER_SCRIPT_SANDBOXING=YES（无本地 Config.xcconfig include）
├── iOSApp.xcconfig                # TARGETED_DEVICE_FAMILY=1,2, INFOPLIST_FILE, ASSETCATALOG_*, PRODUCT_NAME, BUNDLE_ID, HAPPYCLAW_IOS_ENTITLEMENTS=Apps/iOS/Entitlements/Base.entitlements, CODE_SIGN_ENTITLEMENTS=$(HAPPYCLAW_IOS_ENTITLEMENTS)
├── iOSAppFull.xcconfig            # #include "iOSApp.xcconfig" + HAPPYCLAW_IOS_ENTITLEMENTS=Apps/iOS/Entitlements/Extensions.entitlements + HAPPYCLAW_EXTENSIONS_ENABLED=YES + App/Keychain Group
├── iOSTests.xcconfig              # TEST_HOST, BUNDLE_LOADER, GENERATE_INFOPLIST_FILE=YES
├── iOSUITests.xcconfig            # TEST_TARGET_NAME, GENERATE_INFOPLIST_FILE=YES
├── macOSApp.xcconfig              # INFOPLIST_FILE, CODE_SIGN_ENTITLEMENTS=Apps/macOS/HappyClawMac.entitlements, BUNDLE_ID
├── Widgets.xcconfig               # APPLICATION_EXTENSION_API_ONLY=YES, SKIP_INSTALL=YES, CODE_SIGN_ENTITLEMENTS=Apps/Widgets/HappyClawWidgets.entitlements, HAPPYCLAW_SHARED_APP_GROUP
├── ShareExtension.xcconfig        # APPLICATION_EXTENSION_API_ONLY=YES, SKIP_INSTALL=YES, CODE_SIGN_ENTITLEMENTS=Apps/ShareExtension/HappyClawShare.entitlements
└── Capabilities/
    ├── Default.xcconfig           # APNS=NO, ICLOUD_KVS=NO, HAPPYCLAW_IOS_ENTITLEMENTS=Apps/iOS/Entitlements/Base.entitlements
    ├── APNs.xcconfig              # APNS=YES, ICLOUD_KVS=NO, HAPPYCLAW_IOS_ENTITLEMENTS=Apps/iOS/Entitlements/APNs.entitlements
    ├── iCloudKVS.xcconfig         # APNS=NO, ICLOUD_KVS=YES, HAPPYCLAW_IOS_ENTITLEMENTS=Apps/iOS/Entitlements/iCloud.entitlements
    └── APNs+iCloudKVS.xcconfig    # APNS=YES, ICLOUD_KVS=YES, HAPPYCLAW_IOS_ENTITLEMENTS=Apps/iOS/Entitlements/APNs+iCloud.entitlements（TestFlight 默认）
```

> **fail-closed 优先级与 CI `awk` 兼容**：根 `Config.defaults.xcconfig` 先 `#include "Apps/Config/Base.xcconfig"`、保留默认 Bundle ID / App Group / `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`（兼容 `ios-ci.yml` 与 `release.yml` 直接 `awk` 读取 `Config.defaults.xcconfig`），随后 `#include? "Config.xcconfig"`，**最后**再显式重置 `HAPPYCLAW_EXTENSIONS_ENABLED = NO`、`HAPPYCLAW_ICLOUD_KVS_ENABLED = NO`、`HAPPYCLAW_APNS_ENABLED = NO` 与空共享组变量。这样既保持本地 `Config.xcconfig`（gitignored）无需任何修改即可生效，又确保本地配置绝不会在无签名/默认构建中误开启能力标志。

#### 2. 3 维能力开关（`2³ = 8` 组合）的零生成原生方案

| 能力维度 | 迁移前（XcodeGen + `generate_project.rb`） | 迁移后（纯原生 `.xcodeproj` + `.xcconfig`） |
| --- | --- | --- |
| `HAPPYCLAW_ICLOUD_KVS`（YES/NO） | Ruby 拼装 YAML 写 `HappyClaw.generated.entitlements` + 注入 `HAPPYCLAW_ICLOUD_KVS_ENABLED` | 选择静态 `Apps/iOS/Entitlements/*.entitlements`，经专属变量 `HAPPYCLAW_IOS_ENTITLEMENTS=<静态路径>` + `HAPPYCLAW_ICLOUD_KVS_ENABLED=YES\|NO` 传给 `xcodebuild`（**严禁**直接传全局 `CODE_SIGN_ENTITLEMENTS=...`，避免覆写 `Widgets`/`Share`/`Tests`/`UITests` 等 sibling targets） |
| `HAPPYCLAW_APNS`（YES/NO） | 同上，写 `aps-environment` + `HAPPYCLAW_APNS_ENABLED` | 同上，经 `HAPPYCLAW_IOS_ENTITLEMENTS` + `HAPPYCLAW_APNS_ENABLED=YES\|NO` 传递，零文件生成、零工作树污染 |
| `HAPPYCLAW_SYSTEM_EXTENSIONS`（YES/NO） | 条件 `include: Apps/iOS/system-extensions.yml` 切换是否嵌入 `.appex` 与 App/Keychain Group | 在同一薄 `.xcodeproj` 中保留双极薄 iOS App Target：`HappyClaw`（默认 App-only，不嵌入扩展）与 `HappyClawFull`（共享同一组 Synchronized Folders / Packages / `iOSApp.xcconfig`，仅多嵌入 `HappyClawWidgets` + `HappyClawShare` 及扩展版 Entitlements），配 `HappyClaw` 与 `HappyClawFull` 两个 Shared Scheme |

静态 Entitlements 目录（`Apps/iOS/Entitlements/`，共 8 份，每份 5–22 行，清晰可审阅）：
- App-only：`Base.entitlements`、`APNs.entitlements`、`iCloud.entitlements`、`APNs+iCloud.entitlements`
- With Extensions（含 `application-groups` + `keychain-access-groups`）：`Extensions.entitlements`、`Extensions+APNs.entitlements`、`Extensions+iCloud.entitlements`、`Extensions+APNs+iCloud.entitlements`
- 扩展自身静态清单：`Apps/Widgets/HappyClawWidgets.entitlements`（去 `.generated`；同步更新 `ci/audit_regression_test.rb` 中原禁止该静态文件的历史断言）、`Apps/ShareExtension/HappyClawShare.entitlements`

同时提供一个无副作用的纯查询 helper（`ci/resolve_capability_args.rb`），输入环境变量 `HAPPYCLAW_SYSTEM_EXTENSIONS` / `HAPPYCLAW_ICLOUD_KVS` / `HAPPYCLAW_APNS`，仅向 stdout 输出对应的 `-scheme` 与 `xcodebuild` build settings 参数（`HAPPYCLAW_IOS_ENTITLEMENTS=... HAPPYCLAW_APNS_ENABLED=... HAPPYCLAW_ICLOUD_KVS_ENABLED=... HAPPYCLAW_EXTENSIONS_ENABLED=... HAPPYCLAW_SHARED_APP_GROUP=... HAPPYCLAW_SHARED_KEYCHAIN_GROUP=...`），**绝不传递裸 `CODE_SIGN_ENTITLEMENTS`**，且**完全不改写工作树内任何文件**。

#### 3. 双 iOS App Target 与 TestPlans / DerivedData 隔离规约

`HappyClaw` 与 `HappyClawFull` 均保持 `PRODUCT_NAME = HappyClaw` 与 `PRODUCT_BUNDLE_IDENTIFIER = $(HAPPYCLAW_BUNDLE_ID)`，确保 `release.yml` 导出的 `HappyClaw.ipa` 名称与历史发布流程完全一致。为避免 `xcodebuild` 重复产出冲突与残留 `.appex` 污染，执行以下明确规约：
1. **避免同图双 Target 产出 `HappyClaw.app`**：`HappyClawTests`（`TEST_HOST`）与 `HappyClawUITests`（`TEST_TARGET_NAME`）均绑定 `HappyClaw` Target；因此 `ios-ci.yml` 中验证系统扩展的 `Xcode 27 Build` 拆分为 `xcodebuild build -scheme HappyClawFull`（编译并验证 `Widgets` + `Share` 嵌入与 Info.plist/Entitlements 展开）+ `xcodebuild build-for-testing -scheme HappyClaw`（编译单测/UI 测试包），不在单次 `build-for-testing` 图中同时拉起 `HappyClaw` 与 `HappyClawFull`。
2. **DerivedData 隔离防残留 `.appex`**：当同一台机器在 `HappyClawFull` 与 `HappyClaw` 之间切换构建时（如 CI `Xcode 27 Build` 与 `ui-tests`），两者使用独立子目录或测试前清理 `HappyClaw.app/PlugIns`，确保 App-only 产物不会残留旧扩展包。
3. **UI 测试与系统扩展覆盖边界**：`ui-tests` 默认沿用 `HappyClaw`（App-only）执行主流程 Smoke/Full 回归；若 `ENABLE_SYSTEM_EXTENSIONS=YES` 需校验扩展存在性，由构建阶段直接核验 `HappyClawFull.app/PlugIns/{HappyClawWidgets,HappyClawShare}.appex` 及其 Info.plist/Entitlements。

#### 4. 极薄 `HappyClaw.xcodeproj` 骨架规范（Synchronized Folders）

- **格式版本**：Xcode 16+/27 原生 `objectVersion = 77`，全部 7 个源码目录使用 `PBXFileSystemSynchronizedRootGroup`：
  - `Apps/Shared`（同时挂载到 `HappyClaw`、`HappyClawFull`、`HappyClawMac`）
  - `Apps/iOS/Sources`（挂载到 `HappyClaw`、`HappyClawFull`）
  - `Apps/macOS/Sources`（挂载到 `HappyClawMac`）
  - `Apps/iOS/Tests`（挂载到 `HappyClawTests`）
  - `Apps/iOS/UITests`（挂载到 `HappyClawUITests`）
  - `Apps/Widgets/Sources`（挂载到 `HappyClawWidgets`）
  - `Apps/ShareExtension/Sources`（挂载到 `HappyClawShare`）
- **共享非 Swift 资源与 `Package.resolved`**：
  - `Apps/iOS/Assets.xcassets`、`Apps/iOS/AppIcon.icon` 与各 `Info.plist` / `.xcconfig` 以显式非 `.swift` `PBXFileReference` 挂载（受 `check_xcodeproj_hygiene.rb` 放行，仅禁止 `.swift` 散落引用）；
  - `HappyClaw.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/`（含自动生成的 `Package.resolved`）列入 `.gitignore`，保持单向以各 `Packages/*/Package.swift` 为真相源，避免本地打开 Xcode 产生无关脏树；同步更新 `ios-ci.yml` / `release.yml` 缓存哈希键与 `ci/affected_packages.py`（加入 `^HappyClaw\.xcodeproj/` 到 `NO_PACKAGE_EFFECT`）。
- **Shared Schemes 入库**：`HappyClaw.xcodeproj/xcshareddata/xcschemes/{HappyClaw,HappyClawFull,HappyClawMac}.xcscheme`，固定关联 `Apps/iOS/TestPlans/Full.xctestplan`（默认）与 `Smoke.xctestplan`。
- **`.gitignore` 精细化**：
  - 将 `*.xcodeproj` 替换为仅忽略用户态与 SwiftPM 工作区状态（`*.xcodeproj/xcuserdata/`、`*.xcodeproj/project.xcworkspace/xcuserdata/`、`*.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/`、`*.xcworkspace`），保留 `HappyClaw.xcodeproj/project.pbxproj`、`project.xcworkspace/contents.xcworkspacedata` 与 `xcshareddata/xcschemes/*.xcscheme` 入库。
  - Wave B3 移除已废弃的 `Apps/iOS/HappyClaw.generated.entitlements`、`Apps/Widgets/HappyClawWidgets.generated.entitlements` 条目。
- **增量缓存收益**：`HappyClaw.xcodeproj/project.pbxproj` 与静态 `.entitlements` 进入 git 后，`ci/stable_mtimes.py` 自动为其赋予内容哈希 mtime，自建 runner 跨 job 构建不再因重新生成工程而失效缓存。

#### 5. `pbxproj` 卫生守卫（把长期负收益压到最低）

针对 `.xcodeproj` 入库后的两项已知代价（AI/人工误改 `pbxproj`、Xcode GUI 顺手写入噪音），新增零外部依赖的纯 Ruby OpenStep plist/section 解析守卫 `ci/check_xcodeproj_hygiene.rb`（不依赖 macOS 专有 `plutil`，可在 Linux `Repository checks` 与本地 `ci/run_all_tests.sh` 无缝运行）：

1. **禁止散落源码文件引用**：`Apps/*` 下不允许新增 `PBXFileReference` 指向 `.swift` 文件，强制走 `PBXFileSystemSynchronizedRootGroup`。
2. **禁止业务 Build Settings 回流 `pbxproj`**：Target / Project `buildSettings` 中只允许保留 Xcode 必需的少量结构键（如 `INFOPLIST_FILE` 或 `baseConfigurationReference` 指向 `Apps/Config/*.xcconfig`），版本号、Bundle ID、Swift 版本、并发模式、Capability 标志、Signing Team 严禁写进 `pbxproj`。
3. **禁止个人/本机信息与测试专用包泄漏**：校验不含 `/Users/`、不含硬编码 10 位 `DEVELOPMENT_TEAM`、主 App targets 不链接 `HappyClawDemoTesting`、扩展 targets 只链接 `HappyClawKit` + `HappyClawCore`（覆盖原 `ci/test_project_capabilities.rb` 与 `ci/audit_regression_test.rb` 的全部断言）。
4. **TestPlans 与 Capabilities 矩阵强校验**：
   - `ci/check_test_plans.py` 直接读取入库 `HappyClaw.xcodeproj/project.pbxproj`，不再调用 `xcodegen` 或生成临时工程；
   - `ci/test_project_capabilities.rb` 改造为验证全部 8 组能力组合解析出的 `-scheme`、静态 `.entitlements` 内容及 `buildSettings` 与 `HappyClaw.xcodeproj` 100% 一致，并在 macOS CI 中实跑 `xcodebuild -showBuildSettings` 交叉验证。

---

## 4. 替代方案与权衡

### 4.1 Track A：`HappyClawFeatures` 拆分形态对比

| 方案 | 优点 | 缺点 | 结论 |
| --- | --- | --- | --- |
| **方案 1（采用）：混合粒度**——大体积高收益层拆独立本地 Package（`ChatUI`、`FeatureSupport`，终态 `ChatFeature`、`Shell`），小型叶子 Feature 放 `HappyClawFeatures` 内多 Target | 兼顾 `affected_packages.py` 并行加速与清单简洁；直接复用既有 `check_architecture_guards.sh` 的 `*Feature` 守卫 | 跨 Package 边界需要标注 `public`/`package` 权限 | **推荐** |
| **方案 2：全部 10+ 模块各建独立 Package** | 每个小 Feature 都能被 `affected_packages.py` 单独跳过 | 维护 16+ 份 `Package.swift`、大量跨包 `public` 暴露与重复依赖声明，心智负担高 | 不推荐 |
| **方案 3：全部留在单个 `HappyClawFeatures` 内做多 Target** | 只维护 1 份 `Package.swift` | `ci/run_all_tests.sh` 与 `affected_packages.py` 仍把 9.5 万行视为单包，无法并行拆分 lane 或在 PR 中跳过 Chat 测试 | 收益折半，不推荐 |

### 4.2 Track B：是否替换 `project.yml` 及系统扩展切换方案对比

| 方案 | 优点 | 缺点 | 结论 |
| --- | --- | --- | --- |
| **仅做 Track A，保留 `project.yml`** | 零 `.xcodeproj` 审查成本，YAML 对 AI 友好 | 持续依赖 `xcodegen`、`generate_project.rb` 破坏 `stable_mtimes.py` 增量缓存、无法开箱用 Xcode GUI / Xcode MCP、TestPlans ID 脆弱 | 短期可行（Track A 优先落地），长期仍有摩擦 |
| **Track B（采用）：薄原生 `.xcodeproj`（Synchronized Folders）+ 全 `.xcconfig` + 双极薄 iOS Target（`HappyClaw` / `HappyClawFull`）** | 零第三方生成器、克隆即开 Xcode/MCP、增删源码 0 行 `pbxproj` diff、完整保留 App-only 降级与 8 组合能力矩阵、缓存更稳 | 需维护极薄 `pbxproj` 骨架与卫生守卫；`HappyClaw` / `HappyClawFull` 需保持包依赖同步（由 `check_xcodeproj_hygiene.rb` 强校验） | **推荐** |
| **单 `HappyClaw` Target 始终嵌入 Widgets/Share** | 少一个薄 Target | 破坏无 App Groups 开发者与默认 TestFlight 通道的 App-only 签名回退能力 | 当前不可行；待未来全线默认启用系统扩展后可作为收敛终态 |

---

## 5. 向后兼容、隐私安全与回滚

- **持久化与 Upgrade 兼容性**：
  - Track A 仅改变模块归属与可见性（`internal` → `public`），不改变任何 `Codable` schema、SQLite `LocalStore` 表结构、Keychain service/account、`UserDefaults` key 或 iCloud KVS key。
  - Track B 保持 `PRODUCT_BUNDLE_IDENTIFIER`、`MARKETING_VERSION`、`CURRENT_PROJECT_VERSION`、`Apps/iOS/Info.plist` 与 `Apps/macOS/Info.plist` 宏展开值与现网逐字节一致；`Config.xcconfig` 继续被 `#include?` 且保持 gitignored。
- **TCC 隐私键与凭据脱敏影响**：
  - 所有 `NS*UsageDescription` 仍由 `Apps/iOS/Info.plist` 单一维护，且继续受 `ci/check_engineering_guards.sh` 守卫。
  - `HappyClawICloudKVSEnabled` fail-closed 门控与 `NSUbiquitousKeyValueStore.default` 集中管控不变；静态 `.entitlements` 中只含 `$(TeamIdentifierPrefix)` / `$(AppIdentifierPrefix)` / `$(HAPPYCLAW_BUNDLE_ID)` / `$(HAPPYCLAW_APP_GROUP)` 占位符，绝不含真实 Team ID、证书或个人路径。
  - `ci/check_xcodeproj_hygiene.rb` 强制拦截任何写入 `project.pbxproj` 的绝对路径、个人用户名或 `DEVELOPMENT_TEAM`。
- **失败降级与回滚路径**：
  - **Track A**：每个 Wave 为独立小步 PR，如某次拆分引入构建或预览回归，可直接单 PR revert，不影响其余已拆包。
  - **Track B**：
    - Wave B1（抽 `.xcconfig` 与静态 Entitlements）期间 `project.yml` 保持为主路径，零切换风险；
    - Wave B2 入库原生 `HappyClaw.xcodeproj` 并完整跑通 `ios-ci.yml`（含 iOS + macOS + Extensions Build + UI Smoke）与 `release.yml` dry-run 后，Wave B3 才删除 `project.yml` 与 `ci/generate_project.rb`；
    - 若 Wave B2/B3 发现极端 Xcode 签名回归，可单 PR 恢复 `project.yml` + `ci/generate_project.rb` 回退至 XcodeGen 路径。

---

## 6. 拆分与验证计划

### 6.1 拆分 PR 顺序

| 阶段 | 建议 PR 主题 | 涉及主要文件 | 依赖关系 |
| --- | --- | --- | --- |
| **Phase 0** | `docs(rfc): add RFC-0005 for Swift package modularization and native xcodeproj` | `docs/rfcs/0005-*.md`、`docs/rfcs/README.md` | 无 |
| **Wave A1** | 下沉纯无 UI 策略至 `Core`、Outbox 至 `Session`；拆出 `Packages/HappyClawFeatureSupport` | `Packages/HappyClawFeatureSupport/`、`Packages/HappyClawCore/`、`Packages/HappyClawSession/`、`Packages/HappyClawFeatures/`、`ci/run_all_tests.sh`、`ci/check_architecture_guards.sh` | 无 |
| **Wave A2** | 拆出 `Packages/HappyClawChatUI`（Collection / Scroll / NativeProse / 纯渲染组件与单测） | `Packages/HappyClawChatUI/`、`Packages/HappyClawFeatures/`、`project.yml`（或 `HappyClaw.xcodeproj`）、`ci/run_all_tests.sh` | Wave A1 |
| **Wave A3** | 联动 RFC-0001 `#83`/`#91`/`#92`/`#103`，拆出其余 `*Feature` Target、`Packages/HappyClawChatFeature` 与 `Packages/HappyClawShell` | `Packages/HappyClawChatFeature/`、`Packages/HappyClawShell/`、`Packages/HappyClawFeatures/` | `#83` / `#91` / `#92` / `#103` |
| **Wave B1** | 抽取 `Apps/Config/*.xcconfig` 与 `Apps/iOS/Entitlements/*.entitlements` + `ci/resolve_capability_args.rb`，与现有 `project.yml` 对拍等价 | `Apps/Config/`、`Apps/iOS/Entitlements/`、`ci/resolve_capability_args.rb` | 无（与 Track A 并行） |
| **Wave B2** | 入库原生极薄 `HappyClaw.xcodeproj`（Synchronized Folders + Shared Schemes）+ `ci/check_xcodeproj_hygiene.rb`，更新 `.dev.json`、`ci/*`、`.github/workflows/*`、`.gitignore` | `HappyClaw.xcodeproj/`、`ci/check_xcodeproj_hygiene.rb`、`ci/check_test_plans.py`、`ci/test_project_capabilities.rb`、`ci/audit_regression_test.rb`、`.dev.json`、`.github/workflows/*` | Wave B1 |
| **Wave B3** | 删除 `project.yml`、`Apps/iOS/{default-entitlements,system-extensions}.yml`、`ci/generate_project.rb`，移除 runner `xcodegen` 依赖，更新 `CLAUDE.md` / `ARCHITECTURE.md` / `README.md` / `CONTRIBUTING.md` | 上述配置与文档 | Wave B2 全链路验证通过 |

### 6.2 单元测试与静态守卫验证（含 Release `-O`）
- 每个 Track A PR 必须通过：
  - `bash ci/run_all_tests.sh`（全部 SwiftPM 包 macOS 单测 + iOS Simulator 单测 + 架构/工程守卫）
  - 新增包的 `swift test -c release --package-path Packages/<NewPkg>`
  - `python3 -I ci/affected_packages.py --self-test` 与 `bash ci/check_architecture_guards.sh --self-test`
- 每个 Track B PR 必须通过：
  - `ruby ci/check_xcodeproj_hygiene.rb`（覆盖：零散落源码引用、零业务 Build Settings 回流、零个人路径/Team ID、8 组合能力矩阵、TestPlans ID 一致性）
  - `ruby ci/audit_regression_test.rb` 与 `python3 -I ci/check_test_plans.py --xcodeproj HappyClaw.xcodeproj`
  - 全部 8 组能力组合的 `xcodebuild -showBuildSettings` 实测校验（对比 `CODE_SIGN_ENTITLEMENTS`、`HAPPYCLAW_*_ENABLED`、`PRODUCT_BUNDLE_IDENTIFIER`）

### 6.3 iOS 27 模拟器 / 真机 / macOS 验证证据
- **iOS Simulator（App-only 与 Full）**：
  - `xcodebuild build -project HappyClaw.xcodeproj -scheme HappyClaw -destination 'generic/platform=iOS Simulator'`
  - `xcodebuild build -project HappyClaw.xcodeproj -scheme HappyClawFull -destination 'generic/platform=iOS Simulator'`
  - `bash ci/run_ios_smoke_and_audit.sh`（Smoke TestPlan + 日志/崩溃/KVS 故障审计）
- **macOS**：
  - `xcodebuild build -project HappyClaw.xcodeproj -scheme HappyClawMac -destination 'platform=macOS,arch=arm64'`
- **原生生态验收（Wave B2/B3）**：
  - 干净克隆仓库（无 `xcodegen`）后直接通过 Xcode GUI 与 Xcode MCP 打开 `HappyClaw.xcodeproj`，验证 Build / Preview / RunAllTests 一次通过；
  - 在 `Apps/Shared/` 下新增并删除一个 `.swift` 文件，验证 `git diff HappyClaw.xcodeproj` 为空（0 行变更）；
  - 自建 runner 连续两次跑 `Xcode 27 Build`，记录 `ci/stable_mtimes.py` 增量构建耗时对比。

### 6.4 量化验收指标

| 轨道 | 指标 | 基线（`c982bc9`） | 目标 |
| --- | --- | --- | --- |
| Track A | `HappyClawFeatures` 单体源码行数 | 57,971 | Wave A2 `≤ 40,000`（实测 38,150）；Wave A3 `≤ 15,000` |
| Track A | 非 Chat PR 触发的 `ci/run_all_tests.sh` 耗时 | 全量重编 95.5k 行 | 下降 `≥ 35%` |
| Track A | `Chat` 独占 `HappyClawVoice` / 跨 Feature 隔离 | 靠 bash/awk 扫描 | Swift 编译器强制拦截 |
| Track B | `Apps/` 增删 `.swift` 文件产生的 `pbxproj` diff | N/A（全量重生成） | **0 行** |
| Track B | 外部构建工具依赖 | 强依赖 `xcodegen` | **0 个第三方工程生成器** |
| Track B | 3 维能力开关覆盖 | 8 组合（依赖 Ruby 拼 YAML） | 8 组合 100% 等价（静态清单 + 0 脏文件） |
