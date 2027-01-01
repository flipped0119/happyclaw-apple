# RFC-0010: iOS 27.x 高级平台特性全面落地（Toolbar 27 / App Intents 27 / 非 List 滑动与拖拽排序 / 端侧 FoundationModels）

- **状态**：Implemented（`#378` / `FLP-426` 已合入）
- **关联工单**：Multica `FLP-426`
- **基线**：承接 RFC-0009（`#355`），保留 `iOS 26.0 / macOS 26.0` 最低部署目标，基于 Xcode 27.2 / iOS 27.x SDK 渐进增强
- **日期**：2026-12-31

## 1. 背景与平台基线

在 RFC-0009 完成 Widgets / 全端 Liquid Glass、SwiftUI 聊天热路径数据流与 iPhone Duo / iPad 多窗解耦后，项目已全面升级至 Xcode 27.2（Swift 6.4 / iOS 27.2 & macOS 27.2 SDK），同时业务要求**继续保持 `project.yml` 最低部署目标为 `iOS 26.0 / macOS 26.0`**（本地 SwiftPM 包维持 `.iOS(.v18) / .macOS(.v15)`），确保 26.x 存量设备平滑运行、27.x 设备自动解锁新一代系统交互能力。

对照 Xcode 27.2 内置权威文档与 Apple 官方工程规范（`swiftui-whats-new-27`、`app-intents-whats-new-27`、`FoundationModels-Using-on-device-LLM-in-your-app.md`），梳理出四项高价值平台能力缺口：

1. **窄屏 Toolbar 溢出治理与弹窗单源绑定（Track 1）**：
   - iPhone 紧凑宽度、iPad Slide Over / 分屏及折叠屏窄窗下，顶部工具栏按钮缺乏优先级与固定尾项声明，次要操作挤占主操作；同时旧版 `alert(isPresented:)` / `confirmationDialog(isPresented:)` 需要维护独立布尔开关与可选 payload，存在失步与空态弹窗隐患。
2. **App Intents 26/27 现代化与系统生态接入（Track 2）**：
   - 现有 Intent 仍沿用待淘汰的 `openAppWhenRun`，未迁移至 `supportedModes`；缺少交互式 `SnippetIntent`、长耗时任务 `LongRunningIntent`、Spotlight 索引查询 `IndexedEntityQuery` 与跨设备同步实体 `SyncableEntity`。
3. **非 `List` 滚动容器的原生滑动操作与拖拽重排（Track 3）**：
   - 自定义卡片流、工作区/队列堆栈与网格容器无法直接复用系统级行滑动交互与原生拖拽排序，此前需要手写手势或妥协为 `List`。
4. **Apple Intelligence 端侧 `FoundationModels` 离线辅助（Track 4）**：
   - 用户在撰写较长技术提示词或梳理历史会话标题时，需要零云端延迟、零隐私外泄的端侧智能辅助；在不支持或未开启 Apple Intelligence 的设备上则必须做到零视觉噪音、安全降级。

## 2. 目标与非目标

- **目标**：
  1. 在不抬高 `iOS 26.0 / macOS 26.0` 最低部署目标的前提下，以 `#available(iOS 27.0, macOS 27.0, *)`、`#if canImport(FoundationModels)`、`#if compiler(>=6.4)` 门控分四条互不重叠轨道落地全部 iOS 27.x 核心特性。
  2. 严格遵守 RFC-0001 与 `CLAUDE.md` 硬不变量：`AppStore` 保持冻结不新增成员，不涨 `ci/architecture-baseline.txt`，所有 Swift 源文件控制在 800 行以内，新增平台条件统一使用 `#if canImport(...)` 而非 `#if os(...)`。
  3. 端侧智能严格遵循纯离线隐私边界：仅使用本机 `SystemLanguageModel.default`，不将任何草稿或对话内容发送至 Apple 云端或第三方模型服务，且支持用户独立开关控制。
  4. 全链路遵守 Xcode 27.2 与 Swift 6.3–6.4 Release `-O` 避坑红线，所有新增能力配套 Swift Testing 回归单测（零 `Task.sleep`、零裸 `UserDefaults(suiteName:)`）。
- **非目标**：
  - 不将最低部署目标提升至 `iOS 27.0 / macOS 27.0`。
  - 不修改 HappyClaw 服务端 REST / WebSocket 同步与传输协议。
  - 暂不接入 `PrivateCloudComputeLanguageModel`（保持 100% 端侧离线隐私承诺）。

## 3. 四路并行拆分方案（互不重叠文件集 + 两段式攒批集成）

围绕 `FLP-426` 拆分为 4 条文件边界严格正交的并行工作流，阶段一各路在独立 git worktree 内完成代码、单测与秒级静态守卫，阶段二由主协调者合拢至单一批集成 worktree 统一编译与验收：

| 轨道 | 主题 | 核心系统 API 与降级策略 | 边界与产物重点 |
| --- | --- | --- | --- |
| **Track 1** | Toolbar 27.0 窄屏控制 + 弹窗 `item:` 单源绑定封装 | `.topBarPinnedTrailing`、`.visibilityPriority(...)`、`ToolbarOverflowMenu`、`.toolbarMinimizeBehavior(...)`、`.contentMarginsRemoved()`、`alert(item:)` / `confirmationDialog(item:)`；`< 27.0` 优雅回退至现有 Toolbar 与兼容弹窗桥接 | `HappyClawDesignSystem` 封装可复用 Toolbar / Item-Alert 适配层，收敛窄屏工具栏拥挤与弹窗双状态源问题 |
| **Track 2** | App Intents 26/27 现代化 | 淘汰 `openAppWhenRun` → `supportedModes`；补齐 `SnippetIntent`、`LongRunningIntent`、`IndexedEntityQuery`、`SyncableEntity`；沿用现有 `Apps/iOS/Shared` 与 `Apps/Widgets` 边界 | 保持 `Apps/Widgets` 与 `Apps/iOS/Shared` `if_os = 0` 且不引入 `LocalStore` 写门面或 `GRDB` |
| **Track 3** | 非 `List` 滑动操作 + 任意容器拖拽排序 | `.swipeActionsContainer()` 承接 `ScrollView` / 堆栈 / 网格行级 `.swipeActions(...)`；`.reorderable()` + `.reorderContainer(for:)` 应用 `ReorderDifference`；`< 27.0` 保留上下文菜单/按钮兜底 | 非 `List` 交互与重排均经 `HCHaptics` / `HCMotion.resolve` 门控，遵守 120Hz 渲染预算与 Reduce Motion |
| **Track 4** | 端侧 `FoundationModels` Apple Intelligence 离线辅助 + RFC-0010 架构文档 | `SystemLanguageModel.default.availability`、`LanguageModelSession`、`@Generable`、`@Guide(..., .maximumCount(3))`、`GenerationOptions`、`respond(to:generating:options:)`、`isResponding`；`!canImport(FoundationModels)` 或 `< 26.0` 降级为 `.unsupportedOS` | 详见 §3.1；同时完成本文档与 `docs/rfcs/README.md` 登记 |

### 3.1 Track 4 端侧 `FoundationModels` 架构细则

1. **领域层与执行层（`Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/HCOnDeviceIntelligenceService.swift`）**：
   - 保持零 `SwiftUI` 依赖，仅导入 `Foundation`、`Observation` 与条件编译的 `#if canImport(FoundationModels) import FoundationModels #endif`（并在 `ci/check_architecture_guards.sh` 中将 `FoundationModels` 纳入 `HappyClawFeatureSupport` 允许导入清单）。
   - 公共 `Sendable` 领域模型全版本可用：`HCOnDeviceModelAvailability`（6 态覆盖及完整中文 `statusTitle` / `statusDetail`）、`HCSessionTitleSuggestion`、`HCPromptPolishResult`、`HCOnDeviceIntelligenceError`、`HCOnDeviceIntelligencePreferences`（独立 `UserDefaults` 持久化开关，默认 `true`，不动冻结的 `AppStore`）及 `HCOnDeviceIntelligenceProviding` 协议。
   - **非重入串行化与取消安全**：通过 `HCOnDeviceIntelligenceGate` + `HCOnDeviceIntelligenceExecutor`（`actor` + `NSLock` 保护的 FIFO 等待队列 + `withTaskCancellationHandler`）彻底消除 Swift `actor` 跨 `await` 重入导致的 `LanguageModelSession` 并发冲突；每次请求前后校验 `Task.checkCancellation()`、`availability == .available`、非空与长度边界（标题摘录截断 ≤2,400 字、草稿润色拦截 ≤6,000 字以避开 4,096 token 上下文上限）；排队中被取消的请求立即以 `CancellationError` 退出且绝不泄露或重复恢复 `CheckedContinuation`。
   - **结构化引导生成**：在 `#if canImport(FoundationModels)` + `@available(iOS 26.0, macOS 26.0, *)` 下实现 `HCAppleFoundationModelsProvider`，内部 `@Generable` 结构体均显式声明 `Sendable` 并配合 `@Guide`（标签 `.maximumCount(3)`、草稿原样保留代码块/路径/命令/URL/专有名词），单轮推理每次新建独立 `LanguageModelSession` 并校验 `!session.isResponding`；返回结果再经 `HCOnDeviceIntelligenceSanitizer` 规范化清洗。
2. **设置页独立区块（`OnDeviceIntelligenceSettingsSection.swift`）**：
   - 在 `AccountSettingsView`（`AppearanceAndSettingsViews.swift`）轻触挂接 1 行 `OnDeviceIntelligenceSettingsSection()`。
   - 展示端侧辅助开关、实时设备模型状态徽章（可用 / 已关闭 / 未开启 / 下载中 / 设备不支持 / 系统不支持）、详细中文指引、纯离线零云端隐私声明，以及仅在 `.available && isEnabled` 时可点的「试测端侧润色」按钮（支持运行中取消与离页自动取消，经 `\.hcScenePhase` 回前台自动刷新可用性）。
3. **聊天输入框零噪音按需挂接（`GlassChatComposer+Controls.swift`）**：
   - 仅当 `HCOnDeviceIntelligenceService.shared.canOfferInlineAssist` 为真且草稿非空（或润色进行中）时，在 `+` 菜单顶部显示「端侧润色」（`sparkles`）或「取消端侧润色」（`xmark.circle`）；旧设备或模型不可用时彻底隐藏，零视觉噪音。
   - 通过 `HCOnDeviceIntelligenceService.runInlineDraftPolish(_:)` 单飞防重入，返回前核验会话键、登录代数与原文未变更，避免跨会话串写或覆盖用户中途输入，完成后原地替换草稿并触发 `HCHaptics.success()`。

## 4. Xcode 27.2 与 Release `-O` 避坑纪律（硬红线）

RFC-0010 全轨道实现与后续维护必须严格遵守以下编译器与 SDK 纪律：

1. **禁止生产代码使用 `Date.>=` / `Date.<=`（回归 #62）**：
   - Xcode 27.2 SDK 为 `Foundation.Date.>=` 与 `Date.<=` 新增 `@backDeployed(before: iOS 27.2, macOS 27.2)`，在部署目标 `< 27.2` 时会生成无空指针检查的弱导入跳转（`_$s10Foundation4DateV2geoiySbAC_ACtFZ` / `leoi`），在早期 27.2 Beta（如 iPadOS 27.2 `24B5089g`）冷启动即触发 `CODESIGNING 2 Invalid Page` 闪退。
   - **规范**：统一比较标量 `dateA.timeIntervalSinceReferenceDate >= dateB.timeIntervalSinceReferenceDate`，由 `ci/check_binary_symbols.sh` 在 CI 与归档发版阶段扫描所有 Mach-O 二进制强制阻断。
2. **禁止 `withTaskGroup` / `withThrowingTaskGroup` 返回元组（回归 #5）**：
   - Swift 6.3–6.4 Release `-O` 下 LLVM 死存储消除（`swiftlang/swift#93208`）会错误编译返回元组的 TaskGroup，造成多路并发结果串台。
   - **规范**：统一定义具名 `Sendable` 结构体承载结果，由 `ci/check_engineering_guards.sh` 静态门禁阻断。
3. **SwiftUI 27 `@State` 宏与 `@ContentBuilder` 兼容**：
   - 不得对声明处已赋初值的 `@State` 在自定义 `init` 中再次赋值（编译报错或状态失效）；优先无自定义 `init` 或在 `.onAppear` / `.task` 初始化动态值。
   - `@ToolbarContentBuilder` 内不直接裸写可能造成歧义的 `if #available`，复杂版本分流封装到独立 `ToolbarContent` 或辅助方法。
4. **`FoundationModels` 26/27 API 洁净度与并发防爆**：
   - 使用 `GenerationOptions(temperature:maximumResponseTokens:)`（不触碰已弃用的 `sampling`）；优先捕获 `CancellationError` 及 `#available(iOS 27.0, macOS 27.0, *)` 下的 `LanguageModelError` / `LanguageModelSession.Error`，不引用在 iOS 27.0 弃用的 `LanguageModelSession.GenerationError` 枚举项。
   - 严守 4,096 token 上下文上限与单会话串行调用原则，杜绝并发进入 `LanguageModelSession.respond`。
5. **测试卫生硬规**：
   - 所有涉及 `UserDefaults` 的单测一律走 `TestDefaults.suite(named:)`（回归 #58）；严禁在单测中新增 `Task.sleep` / `Thread.sleep` / `sleep(`（使用确定性 `CheckedContinuation` 信号量或注入时钟）。

## 5. 架构边界与静态守卫

- `AppStore` 保持冻结（`appstore_lines` / `appstore_external_ext_lines` 不涨）。
- `ci/architecture-baseline.txt` 所有指标只降不升，新增文件全部 `< 800` 行，不新增 `#if os(...)`（全部使用 `#if canImport(...)`）。
- 仅在 `ci/check_architecture_guards.sh` 为 `HappyClawFeatureSupport` 增加 `FoundationModels` 系统框架白名单，不破坏任何跨包依赖隔离。
- 动画与触觉统一经 `HCMotion.resolve(..., reduceMotion:)` 与 `HCHaptics` 路由，字号遵循 `.hcFont` / `.hcScaledFont` Dynamic Type 规范。

## 6. 验证与两段式发布计划

1. **阶段一（4 路并行 L1 Worker）**：
   - 各轨道在独立 worktree 内完成源码实现、Swift Testing 单测与秒级静态门禁：
     `bash ci/check_engineering_guards.sh && bash ci/check_crash_guards.sh && bash ci/check_architecture_guards.sh`
   - 禁止 L1 阶段各自重编译或装机，避免 4 路并发编译争抢全机资源。
2. **阶段二（单一批集成 L2）**：
   - 主协调者在批集成 worktree 按序合拢 Track 1–4 分支，统一执行：
     - 双端增量编译（Debug + Release `-O`）：`HAPPYCLAW_SYSTEM_EXTENSIONS=YES dev build-ios` 与 `dev build`；
     - 定向与全量 SwiftPM 单测（含 `HCOnDeviceIntelligenceTests` 及各轨道新增测试套件）；
     - 二进制符号门禁：`bash ci/check_binary_symbols.sh` 核验零 `Date.>=`/`<=` 弱导入；
     - iOS 27 模拟器 `dev ui` 实装截图验收（Toolbar 27、设置页 Apple Intelligence 区块、非 List 滑动与拖拽排序）。
3. **评审、合入与发版**：
   - 推送集成分支并提交 MR（关联 `FLP-426`），由 CI 绿灯与 `mr-gate` 独立盲审（评分 ≥85 且无实锤 P0/P1）自动收敛合入 `main`。
   - 合入后在 Multica `FLP-426` 回填验证证据，按需手动触发 `release.yml`（`targets=ios|macos|both`）发 TestFlight，并执行 `git worktree remove` 清理全部临时 worktree。
