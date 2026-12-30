# HappyClaw Apple（iOS / iPadOS / macOS）开发与测试规范

本规范适用于 `happyclaw-apple`（原 `happyclaw-ios`）仓库内所有 App Target 与 SwiftPM 模块。每条规则均对应真实线上崩溃或回归风险，**PR 合并前必须满足本规范并通过 CI 守护检查**。

---

## 1. 模块分层与职责边界

包结构、对象图、不变量和新代码落点以 [`ARCHITECTURE.md`](../ARCHITECTURE.md) 为准（迁移过程见 [RFC-0001](rfcs/0001-architecture-reset.md)），**严禁反向依赖或跨层泄漏**：

- **HappyClawKit**：纯协议、模型、流式归约器、传输层（`HTTPTransport` / `EventTransport`）与鉴权存储，**不得依赖 SwiftUI**，必须可在 macOS 命令行秒级跑完 `swift test`。
- **HappyClawCore**：本地缓存、iCloud/Keychain 适配与纯策略（如 `ChatScrollPolicy`），不得依赖 SwiftUI，所有系统能力必须可注入 mock（如 `KeyValueCloudStoring`）。
- **HappyClawDesignSystem**：视觉 Token、主题调色板、WCAG 对比度约束与 Liquid Glass 容器。
- **HappyClawFeatures**：`AccountSession`、领域 Store、Shell 与 Feature 视图。业务逻辑放在领域 Store、屏幕模型或纯函数 helper 中以便单元测试，不把复杂状态变更埋在 View 闭包里；View 不直接调用 API 客户端。
- **`AppStore` 已冻结**：只允许删减和转发到新的领域 Store，不允许新增成员。`ci/check_architecture_guards.sh` 分别限制 `AppStore*.swift`、其他文件的 `AppStore` 扩展、`HCSharedAppData` 声明及扩展的行数。在 `AppStore*.swift` 以外扩展任一类型时，文件及负责工单必须登记在 `ci/appstore-ext-owners.txt`，删除最后一个扩展时同步移除登记。
- **平台与序列化边界**：HappyClawSession 和 HappyClawCore 禁用 UIKit/AppKit 的 `canImport` 条件。HappyClawKit 调用 `JSONSerialization.data(withJSONObject:)` 前须在相邻的 `guard` 或 `if` 中用 `isValidJSONObject` 校验同一对象。
- **基线维护**：缩减后运行 `bash ci/check_architecture_guards.sh --tighten`。PR 使用目标提交的检查器核对基线，禁止提高上限、删除指标或新增超限文件和平台条件目录。新增指标须与 `--print` 实测值相同。
- **`.xcodeproj` 不入库**：所有 Target、依赖、Entitlements、Build Settings 统一维护在 `project.yml`，由 XcodeGen 生成。

---

## 2. 崩溃预防铁律（Crash-Free Checklist）

以下规则由 `ci/check_engineering_guards.sh` 与 CI 自动拦截，违反将直接阻断合并。

### 2.1 禁止不安全的字典/集合/索引操作

- **严禁在生产代码使用 `Dictionary(uniqueKeysWithValues:)`**
  - 服务端快照（`active_run_snapshot`）、REST 分页、WebSocket 回放或本地 SWR 缓存都可能出现重复 ID，`Dictionary(uniqueKeysWithValues:)` 会直接触发 `fatalError` 导致冷启动或重连秒退。
  - **统一改用**：`Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })`。
- **严禁在生产代码使用 `try!`、`as!`、`fatalError()`、`preconditionFailure()`**
  - CF/Security 常量（如 Keychain `kSecAttrSynchronizable`）直接传 Swift `Bool`（`true`/`false`），不要写 `kCFBooleanTrue!`。
- **严禁裸下标访问数组/字符串**
  - 访问 `array[0]`、`array[i]`、`string.index(_:offsetBy:)` 前必须先校验边界，优先使用 `.first` / `.last` / `.indices.contains(i)` / `index(_:offsetBy:limitedBy:)`。

### 2.2 Entitlements 与系统单例子系统必须具备运行期防护

- **`NSUbiquitousKeyValueStore.default` 禁止直接裸调**
  - 在未签名 iCloud KVS Entitlement 的包（如个人开发证书或未开 iCloud Capability 的 TestFlight 构建）中，直接访问 `NSUbiquitousKeyValueStore.default` 会在启动瞬间触发系统异常崩溃。
  - 必须统一通过 `Packages/HappyClawCore/Sources/HappyClawCore/CloudSyncStore.swift` 的 `UbiquitousKeyValueStoreAdapter` 访问，且其内部通过 `Info.plist` 的 `HappyClawICloudKVSEnabled` 显式开关保护。
- **新增任何需要 Entitlement 的能力**（iCloud、APNs、App Group、Associated Domains）：
  - 必须同步检查 `project.yml`、各 `Apps/iOS/*-entitlements.yml` 与 `.github/workflows/release.yml` 的签名配置；
  - 代码侧必须具备降级逻辑，不能假定 entitlement 一定存在。

### 2.3 Privacy Usage Descriptions（`Info.plist` TCC 强校验）

在 iOS 上调用受 TCC 保护的隐私 API 时，如果 `Apps/iOS/Info.plist` 缺少对应的 `*UsageDescription`，**系统会直接 `SIGABRT` 杀掉 App（无法被 Swift `try/catch` 捕获）**。

新增或修改以下能力时，必须同步补齐 `Info.plist`：

| 系统 API / 框架 | 必填 `Info.plist` 键 |
| --- | --- |
| `LAContext`（Face ID / 生物识别） | `NSFaceIDUsageDescription` |
| `AVAudioEngine` / 录音 | `NSMicrophoneUsageDescription` |
| `SFSpeechRecognizer` | `NSSpeechRecognitionUsageDescription` |
| `AVCaptureDevice` / 扫码拍照 | `NSCameraUsageDescription` |
| `PhotosPicker` / `PHPhotoLibrary` | `NSPhotoLibraryUsageDescription` |

### 2.4 Objective-C 异常与硬件会话安全（`AVAudioEngine` 等）

Swift `do / catch` **无法捕获** Objective-C `NSException`（如 `AVAudioEngine` 重复 `installTap` 或传入 `sampleRate == 0` / `channelCount == 0` 的音频格式）。

- `installTap(onBus:)` 前必须通过 `VoiceInputFormat.isUsable(sampleRate:channelCount:)` 校验 `sampleRate.isFinite && sampleRate > 0 && channelCount > 0`。
- 听写协调器用 `sessionGeneration` 与显式状态机（`.idle` → `.requestingPermission` → `.recording` → `.transcribing`）防止权限弹窗期间连点重入。`VoiceCaptureSession` 记录 Tap 是否安装，失败或取消时只移除已安装的 Tap，不依赖音频引擎是否正在运行。

### 2.5 Swift 6 严格并发与 `CheckedContinuation` 安全

工程开启 `SWIFT_VERSION: 6.0` 与 `SWIFT_STRICT_CONCURRENCY: complete`：

- **禁止 continuation 泄漏或二次 resume**（会触发 `SWIFT TASK CONTINUATION MISUSE` 致命崩溃）：
  - 将 pending `CheckedContinuation` 存为 `@MainActor` 实例属性，resume 前先置 `nil` 再调用；
  - 新请求到来前，先用 `.cancelled` 结束旧的 pending continuation；
  - 对于同时有同步失败返回值（如 `session.start() == false`）和异步回调的 Apple API，所有分支必须走同一份 `guard let pending = self.xxxContinuation` 一次性消费逻辑。
- **登出/切换账号必须取消后台 Task**：所有延迟同步、轮询、WebSocket 重连任务必须挂在 `AccountSession` 的任务集合上，登出时随 `AccountSession` 一起取消和丢弃，防止旧响应回写状态。迁移期间仍在 `AppStore` 中的任务继续在 `signOut()` 中取消。

### 2.6 数据持久化与接口协议向后兼容

App 升级（如 TestFlight Build N → Build N+1）必须能无崩溃读取旧版本写入的 `UserDefaults`、`Keychain` 和 `HCStateCache`：

- `Codable` 模型新增字段**必须为可选或提供自定义 `init(from:)` 默认值**（参见 `AppearancePreferences`、`AgentProfile`）。
- 枚举解码遇到未知服务端新值时，必须回落到 `.unknown` / 默认枚举分支，禁止直接解码失败导致整页白屏（参见 `WorkspaceMemoryKind`）。
- 新增或改动服务端字段时，同时兼容 snake_case / camelCase 与多种格式（如附件数组 vs JSON 字符串），并在 `HappyClawKitTests` 补充真实服务端 JSON 样本测试。

### 2.7 SwiftUI 列表、性能与交互规范

- **稳定身份标识**：`ForEach` 的 `id` 必须全局唯一且稳定；在合并/渲染消息或工作区前先去重。
- **原生容器优先**：管理类页面统一使用原生 `List` / `Form` + `.searchable()` + `DisclosureGroup`，不在 `List` 内部混用易引发 UIKit Cell 布局异常的复杂非标准手势/嵌套容器。
- **Liquid Glass 分层**：仅对悬浮控制层（Toolbar、Composer、浮层胶囊）应用 `.glassEffect()`，不对消息正文或列表行堆叠玻璃；所有玻璃组件必须尊重 `accessibilityReduceTransparency`。
- **iPhone Duo / iPad / macOS 自适应**：严禁硬编码屏幕宽高或机型名，统一用 `horizontalSizeClass`、`NavigationSplitView`、`.inspector`、`ConcentricRectangle`。
- **流式输出节流**：高频 WebSocket `thinking_delta` / `text_delta` 通过 50ms 节流合并，但终态事件（`run_finished`、`agent_error`、`stream_snapshot`）前必须强制 flush，严禁丢失尾部字符。

---

## 3. 单元测试维护规范（Mandatory Testing Policy）

单元测试是防止合入回归的第一道防线。**所有功能改动与 Bug 修复必须同步维护单测**。

### 3.1 测试分层与落点

| Package | 测试重点 | 必测场景 |
| --- | --- | --- |
| `Packages/HappyClawKit` | 协议解析、状态归约、鉴权、重连 | REST 编解码、Cookie/Bearer 鉴权、WS 帧解析、未知字段兼容、`StreamTurnReducer` 思考/工具/子代理隔离、指数退避重连 |
| `Packages/HappyClawCore` | 缓存与云同步 | SWR 磁盘读写损坏容错、`CloudSyncStore` 合并策略与无 entitlement 降级 |
| `Packages/HappyClawDesignSystem` | Token 与可访问性 | 全调色板 WCAG 对比度、浅色/深色主题不退化 |
| `Packages/HappyClawFeatures` | 领域 Store、`SyncCoordinator`、屏幕模型与业务闭环 | 登录/恢复/登出、SWR 缓存合并、重复键防崩、断网重连不丢消息、排队跟进 CRUD/steer、历史思考 trace 缓存重试、本地草稿与模型切换、硬件输入校验 |

### 3.2 强制规则

1. **Bug Fix 必带回归单测（Regression Test First）**
   - 任何崩溃或逻辑 Bug 修复，**必须在对应测试文件中新增至少一条可复现该场景的单测**，明确断言修复后的安全行为（例如重复 key 不崩溃、空音频格式被拒绝、异常响应不清空 Keychain）。这条测试要在旧代码上失败，PR 里写出它的名字。
   - 值得长期守住的坑登记到 [回归用例目录](dev/regression-cases.md)，写明由哪条测试或守卫脚本覆盖；CI 用 `ci/check_regression_cases.rb` 核对表里的测试都还存在。
2. **新功能必带核心路径 + 异常路径单测**
   - 至少覆盖：成功路径、服务端 4xx/5xx 失败恢复路径、取消/登出竞态路径。
3. **测试隔离与零外部依赖**
   - 严禁依赖真实公网/内网服务器、真实系统 Keychain 或共享 `UserDefaults.standard`。
   - 统一使用独立 UUID 名的 `TestDefaults.suite(named:)`（测试进程退出后删掉域和 `~/Library/Preferences` 里的 plist；测试里直接写 `UserDefaults(suiteName:)` 会被 `ci/check_engineering_guards.sh` 拦下）、`InMemoryCredentialStore`、`InMemoryKeyValueCloudStore`、`URLProtocol` Mock 与临时目录 `FileManager.default.temporaryDirectory`。
   - 仅当环境变量 `HAPPYCLAW_E2E_URL` 显式设置时才执行真机/真服务 E2E 测试。
4. **本地一键验证（提 PR 前必跑）**
   ```bash
   bash ci/run_all_tests.sh
   ```
   确保静态崩溃守护、CI 脚本自测与全部 8 个 SwiftPM Package 单测 100% 通过。各包的单测与前面的检查同时开始，分 4 路并行（HappyClawFeatures 单独一路，以 `nice` 低优先级运行），全部结束后按固定顺序打印每个包的完整输出；`HC_TEST_LANES=1` 改回逐个串行。
5. **禁止跳过或弱化失败单测**
   - 不得为了合入而注释、删除或放宽断言；若业务契约变更，需同步更新测试断言并在 PR 描述中说明原因。

---

## 4. 分支、PR 与发布纪律

- **严禁直接向 `main` 推送未经评审的大改代码**：所有修复与新功能均从 `main` 切分支（`fix/...`、`feat/...`、`chore/...`），通过 PR 合入。
- **PR 必须通过全部 CI Job**：
  - `Repository checks`（Linux 托管 runner：隐私/安全检查、workflow 静态检查（`ci/actionlint.sh`，固定版本并校验 sha256，本地 `ci/run_all_tests.sh` 也跑）、`ci/check_engineering_guards.sh`、PR 基线单调性检查（`ci/check_baseline_monotonicity.py`）、原生 UX 基线、CI 脚本自测；macOS job 等它通过才开始，失败时 `SwiftPM Unit Tests` 一并标红）
  - `SwiftPM Unit Tests`（4 包 Debug 单测）
  - `Xcode 27 Build`（iOS 27 Simulator 编译全部可选扩展 + macOS 原生 target 编译，不启动模拟器）
  - 模拟器 UI 测试（iPhone + iPad XCUITest + 运行时故障审计）和 SwiftPM Release `-O` 不在 PR 上跑，发版时对要发的提交跑一次。
  - 只改文档的 PR 跳过 `SwiftPM Unit Tests` 和 `Xcode 27 Build`（由 `Detect code changes` 判定，跳过的必选检查算作通过）；发版测试不受这条影响。
  - `Secret scan (gitleaks)` 在 PR 和推送 `main` 时扫描全部提交历史，不是必选检查，发版不跑（不拦发版）；下载失败只告警跳过，扫出命中才失败。误报按值加进 `.gitleaks.toml` 并写明原因。
  - `Mutation Tests (changed files)` 只在 PR 改了 `Packages/*/Sources` 下非 UI 的 Swift 时运行，排在 `SwiftPM Unit Tests` 和 `Xcode 27 Build` 都通过之后，不是必选检查（见 CONTRIBUTING「变异测试」）。
- **敏感信息红线**：绝不提交 `.p8`、`.p12`、`.mobileprovision`、`Config.xcconfig`、账号密码、个人手机号、内网/Tailscale IP 或私钥。
- **TestFlight 发版触发与能力策略**：
  - `.github/workflows/release.yml` 按需发版：`gh workflow run release.yml`（默认 `main`，`-f targets=ios|macos` 只发一端）或推送 Tag（`v*` 两端、`ios-v*`、`macos-v*`）。合入 `main` 不自动发版，多个 PR 合完再发一次，TestFlight 说明覆盖自上一个 `testflight/<build>` Tag 以来的全部提交。
  - 每次发版先对该提交跑一次发版测试（iOS CI `full: true`：SwiftPM Debug + Release `-O`、iPhone + iPad XCUITest 与运行时故障审计），通过后写入 `Release tests` 提交状态，同一提交再发（比如补发 macOS、上传失败重试）直接复用；`force_tests` 强制重跑，`skip_tests` 仅限紧急情况。之后 TestFlight 与 macOS 打包依次执行。
  - **零证书撤销邮件签名方案**：推荐在 GitHub Environment `ios-testflight` 中配置固定可复用的 `APPLE_DEV_CERT_P12_BASE64` 与 `APPLE_DEV_CERT_PASSWORD`——可直接手动运行一次 `.github/workflows/provision-dev-cert.yml`（复用线上 `ios-testflight` 环境的 ASC 私钥，以 RSA-OAEP + AES-256-CBC + HMAC-SHA256 加密导出后写入 Secrets），或在本机持有 `.p8` 时运行 `ruby ci/provision_reusable_dev_cert.rb --upload-gh-env ios-testflight`（绝不落盘到仓库）。配置后，`ci/import_signing_cert.sh` 会在 runner 临时钥匙串中导入该固定证书并自动跳过 `ci/cleanup_ephemeral_dev_certs.rb`，避免每次 `main` 合并重复签发和吊销 `Apple Development: Created via API` 证书；如需强制兜底，可在 `ios-testflight` 变量中设置 `REQUIRE_REUSABLE_DEV_CERT=YES`，未配置固定证书时直接阻断而非回退到临时证书。
  - **默认签名能力与降级规则**：TestFlight 工作流默认开启无需 App Group 的两项能力（`ENABLE_ICLOUD_KVS`、`ENABLE_APNS` 均默认 `YES`，由 `ci/ensure_apple_capabilities.rb` 自动幂等注册/开通；可在 `ios-testflight` 环境变量中显式设为 `NO` 关闭；非严格模式下若 ASC 暂无法开通某项会自动降级为 `NO` 并写入 GitHub Step Summary，设置 `STRICT_CAPABILITIES=YES` 则改为严格失败中止）。需手工关联 App Group 的 `ENABLE_SYSTEM_EXTENSIONS` 默认关闭，显式设为 `YES` 时若开通失败会直接 fail-fast 中止构建。
- **发版前检查**：推送 `vX.Y.Z` Tag 或运行 `.github/workflows/release.yml` 发布 TestFlight 后，在真机冷启动验证：冷启动恢复、切换工作区、发送/排队消息、开启 Face ID 锁、语音输入与主题切换。
