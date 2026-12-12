# HappyClaw Apple 全面架构、实现、稳定性与性能评审（2026-12-11）

- **评审日期**：2026-12-11
- **代码基线**：`main @ df43b2d`（生产 Swift 代码 69,171 行 / 251 文件，单元测试 42,400 行 / 135 文件，iOS UI 测试 3,677 行 / 14 文件）
- **评审方式**：全仓只读源码深度审计、全量静态守卫脚本执行（`check_engineering_guards.sh`、`check_architecture_guards.sh`、`check_crash_guards.sh` 均通过）与全库符号/文件交叉引用扫描；未在真机执行 Instruments 运行时剖析。
- **对照基准**：[`ARCHITECTURE.md`](../../ARCHITECTURE.md)、[`docs/DEVELOPMENT_GUIDELINES.md`](../DEVELOPMENT_GUIDELINES.md)、[RFC-0001](../rfcs/0001-architecture-reset.md)（含[修订 1](../rfcs/0001-amendment-1.md)、[修订 2](../rfcs/0001-amendment-2.md)）、[RFC-0003](../rfcs/0003-ios-fluidity-and-hig-polish.md)。

---

## 总体结论速览

| 维度 | 当前评级 | 核心定性 |
| --- | --- | --- |
| **1. 架构设计** | **中（蓝图先进，落地半程停滞）** | RFC-0001/0003 架构蓝图与 8 包 DAG 清晰，但实际运行态处于**“基础设施建成、主体未切流”的倒挂期**，出现 `AppStore` 旁路扩张、五层持久化并存与守卫空转等腐化迹象。 |
| **2. 功能实现** | **中偏上（工程纪律强，多窗/状态机欠债多）** | 宽松解码、契约样本、Motion/Haptics 集中管控纪律良好，但多窗口串态、聊天发送/流式/搜索边角缺陷与 SwiftUI 滚动补丁复杂度突出。 |
| **3. 冗余与测试** | **中（体量大无空壳，结构失衡）** | 1,075 个单测均含有效断言，但 151 处旧 `AppStore` 实例化锁死架构退场；`HappyClawVoice`/扩展/DesignSystem/Release `-O` 存在明显盲区，且有若干废弃配置与零引用死代码可清。 |
| **4. 稳定性** | **偏低（存在阻塞级缺陷）** | 定位到 **2 个 Critical**（换代游标黑洞吞实时消息、畸形 WS 帧触发 `SIGABRT`）与 **6 个 High** 级稳定性/安全/锁屏缺陷，建议先止血再大规模放量。 |
| **5. 性能** | **中（RFC-0003 完成约 40%）** | 离主线程图片/Mermaid、Diff 合并、代码高亮与 LaTeX 缓存上限、草稿防抖已落地，但 20Hz 观察击穿、主线程同步写盘、无界内存与 `LazyVStack` 天花板仍是核心瓶颈。 |

---

## 一、架构设计：合理性、腐化迹象与优化方向

### 1.1 合理且值得保留的设计

- **无环分层包结构**：8 个 SwiftPM 包依赖方向严格自上而下，`HappyClawKit`、`HappyClawCore`、`HappyClawDiagnostics`、`HappyClawVoice`、`HappyClawSession` 以及 `HappyClawDesignSystem` 包内的独立目标 `HappyClawDesignTokens` 均不依赖 `SwiftUI`；扩展目标 `HappyClawWidgets` 与 `HappyClawShare` 仅依赖 `HappyClawKit` + `HappyClawCore`。
- **机器守卫与契约治理**：`ci/check_architecture_guards.sh`、`ci/check_engineering_guards.sh`、`ci/state-owners.txt`、Opus 评审门禁、44 份服务端契约样本 JSON 以及传输层 `DemoHub` 注入构成了高起点工程基座。

### 1.2 实际运行态倒挂与腐化迹象

#### 1. 运行时对象图与文档声明倒挂

`ARCHITECTURE.md` 描述 `AccountSession` 拥有 `api/socket`、`localStore`、`eventRouter`、`syncCoordinator`、`authController` 与各领域 Store，`AppStore` 已冻结待退役。但实际运行时 **41 个 SwiftUI 视图仍注入 `@Environment(AppStore.self)`，0 个视图注入 `@Environment(AccountSession.self)`**：

```text
HappyClawApp / HappyClawMacApp
└── AppEnvironment (762L)
    ├── preferences: PreferencesStore (174L)      [onLocalChange/onCloudSyncRequested 回调回 activeStore]
    ├── sceneRegistry: SceneRegistry (254L)
    ├── signedOutStore: AppStore                  [未登录仍常驻完整 AppStore，并持续持有进程级观察者]
    ├── sceneSessionsByID: [SceneID: WeakSceneSession]
    │   └── SceneSession (5 文件 / 2,012L)        [隔离窗口选态/输入/导航，仍直接修改 AppStore 内部态]
    └── currentSession: AccountSession? (6 文件 / 2,064L)
        ├── taskScope: AccountTaskScope           [替代 AppStore.taskScope]
        ├── localStore: LocalStore?               [GRDB SQLite；仅冷启动水合，0 个实时 UI 读消费者]
        ├── agentDirectory: AgentDirectory (71L)  [真正归属 AccountSession，仍回写旧 HCStateCache]
        ├── markdownImageStore (413L)             [无 sessionKey 时回退读 store.selectedWorkspaceJid]
        ├── authController: nil                   [死挂载点，生产代码从未赋值]
        ├── automationsStore / workItemsStore ──┐ [从 store.sharedData 取别名]
        ├── mountedEventRouter ─────────────────┼──► store: AppStore (实为 7,978L 含外置 extension)
        └── mountedSyncCoordinator ─────────────┘    └── sharedData: HCSharedAppData (218L + 91L 扩展)
                                                         ├── apiClient / wsClient
                                                         ├── eventRouter / resume (SyncCoordinator)
                                                         └── 聊天、消息、工作区、会话分页、发件箱、草稿、
                                                             阅读锚点、流式 Reducer、追踪、文件缓存、通知
```

关键实证：
- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession.swift:93-105`：`AccountSession.init` 直接将 `automationsStore`、`workItemsStore`、`eventRouter`、`coordinator` 从 `store.sharedData` / `store.resume` 别名挂载；`:134-140` 的 `apiClient`、`wsClient` 仅是转发 `store` 的计算属性。
- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession.swift:50,245,250,276`：`authController` 钩子从未在生产代码赋值；`Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Auth/AuthController.swift:9-163` 是无状态 `struct AuthController { let store: AppStore }`，直接改写 `AppStore` 字段。
- 领域迁出进度：`AutomationsStore` 与 `WorkItemsStore` 已拆出但仍由 `HCSharedAppData` 分配并经桥接层回写旧缓存；`SessionsStore`、`ChatStore`、`WorkspacesStore`、`NotificationsStore` 均未实质拆分。

#### 2. `AppStore`“名义冻结、实质绕道扩张”

`ci/check_architecture_guards.sh:469` 仅通过 `-name 'AppStore*.swift'` 统计 `appstore_lines`（现值 `6,897` 行，基线 `6,916` 行），导致大量新增或搬迁的 `AppStore` 扩展与紧耦合配套文件未计入基线：

| 旁路位置 | 文件与行号 | 未计入行数 |
| --- | --- | ---: |
| `Session/` 中的 `extension AppStore` | `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+Teardown.swift:54-750` | 697 |
| `Session/` 中的 `extension AppStore: EventRouterProjectionSink` | `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+LocalStoreAndRouting.swift:529-769` | 241 |
| `Session/` 中的 `extension AppStore` | `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SceneSession+Actions.swift:579-605` | 27 |
| `State/` 中独立文件的 `extension AppStore` 体 | `FollowUpPromotions.swift:5-76` (72L)、`ChatRunAdoption.swift:3-20` (18L)、`ReadAnchorPersistence.swift:5-17` (13L)、`InboxBadgeCount.swift:1-9` (9L)、`AppResumeController.swift:133-136` (4L) | 116 |
| 新增存储字段迁入 `HCSharedAppData` | `State/HCSharedAppData.swift` (218L) + `Services/HCAppLifecycleObservers.swift:62-152` (91L) | 309 |
| 直接改写 `AppStore` 的认证包装器 | `Features/Auth/AuthController.swift` (163L) | 163 |

`AppStore` 直接代码量实为 **7,978 行**（`6,897 + 1,081`）；计入 `HCSharedAppData`（含其生命周期扩展）、`AuthController` 与 `AppStoreSyncExecutor` 后仍达 **~8,450+ 行**（此外 `State/AppStore+SystemIntegration.swift:247-338` 的 92 行 `AppStoreLockDeferredStorage` 虽已计入 `AppStore*.swift`，但属于挂载在 `AppStore` 旁的进程级全局静态侧表）。

#### 3. 五层持久化并存，`LocalStore` 沦为“只写死路径”

账号数据目前同时写入 5 个重叠存储：① `AppStore`/`HCSharedAppData` 内存字典（UI 唯一真实读源）、② GRDB SQLite `LocalStore`、③ 旧 JSON `HCStateCache`、④ 旧 JSON `HCMessageOutboxStore`、⑤ `UserDefaults`（阅读锚点、草稿、上次选区、`lastUserIdDefaultsKey` 等）。

- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+LocalStoreAndRouting.swift:417-456` 启动的 GRDB D10 `AsyncValueObservation`（`observedSessions`、`observedOutboxCount`）及 `observeMessages/observeSessions/observeOutbox`（`:11-26`）在生产代码中 **0 处被视图或 Store 消费**，每次写 SQLite 都在白跑观察回调和 `@Observable` 通知。
- `SceneRegistry.pendingRouteEntry` 与 `HCSharedAppData.pendingSystemRoute` 并存，深链被写入两份并由 `HappyClawRootView.swift:184` 与 `AppEnvironment` 并行消费。

#### 4. 模块边界与平台隔离尚未收口

- **跨 Feature 守卫空转**：`HappyClawFeatures` 仍是 38,891 行单 Target，`ci/check_architecture_guards.sh:648-684` 遍历 `Packages/*Feature` 与 `Packages/HappyClawFeatures/Sources/*Feature` 均不存在，检查形同虚设；`Packages/HappyClawSession/Sources/HappyClawSession/FeatureRouter.swift` 生产代码 **0 实现、0 消费**。
- **`#if os(` 泄漏严重**：`ci/architecture-baseline.txt:17-31` 共 131 处 `#if os(` / `#elseif os(`，仅 10 处（7.6%）在 `Shell/`，69 处散落在 `Features/`，10 处在 `State/`（且 `State/` 多文件直接 `import SwiftUI` 与 `HappyClawDesignSystem`）。
- **`HappyClawFeatures` 强依赖 `HappyClawDemo`**：`Packages/HappyClawFeatures/Package.swift:16,30` 直接链接 `HappyClawDemo`，尚未下沉到 App 宿主注入。

### 1.3 架构改进方向

1. **封堵冻结漏洞**：修改 `ci/check_architecture_guards.sh`，统计全仓所有 `extension AppStore` 代码块与 `HCSharedAppData.swift`，防止绕道回涨。
2. **翻转所有权并消灭双写**：先让 `SessionFeedModel` 与聊天消息时间线直接消费 `LocalStoreReader`，随后下线 `HCStateCache`（工作区/会话/消息）与 `HCMessageOutboxStore` JSON；将 `apiClient`/`wsClient`/`EventRouter`/`SyncCoordinator`/`AutomationsStore`/`WorkItemsStore` 的实例化所有权迁回 `AccountSession`。
3. **拆包与解耦**：逐步抽出 `SessionsStore`、`ChatStore`、`WorkspacesStore`、`NotificationsStore`，将 `HappyClawFeatures` 按功能拆分为独立 SwiftPM Target，在 iOS/macOS Shell 实现 `FeatureRouter`，并把 `HappyClawDemo` 移至 App Host 注入。

---

## 二、功能实现：代码质量、潜在缺陷、临时修复与技术债

### 2.1 工程亮点

- 协议层具备宽松解码（`Packages/HappyClawKit/Sources/HappyClawKit/ResilientDecoding.swift`）、服务端能力声明（`ServerCapabilities.swift`）和 44 份契约样本。
- iOS 输入栏 `HCComposerTextView.swift` 正确处理 `markedTextRange == nil` CJK 输入法安全回车、外接键盘快捷键与大文本折叠为芯片；`MotionSystem` 与 `Haptics` 集中管控且通过 CI 禁用了裸动画曲线与 `.sensoryFeedback`。

### 2.2 明确的逻辑缺陷与功能 Bug

1. **多窗口（iPadOS / macOS）操作错发目标与状态互踩**
   - ~~**Queued Follow-Ups 错打主窗口会话**~~（已修复：PR #245，回归用例 #55）：`Features/Chat/FollowUps/QueuedFollowUpsPanel.swift:255-290` 渲染 `scene.activeFollowUps`，但所有操作调用 `store.actOnFollowUp(...)`，后者在 `State/AppStore+FollowUpsAndTraces.swift:112` 取共享 `store.activeSessionKey`（而非 `item.chatJid`/`scene.activeSessionKey`），并在 `:119` 检查共享 `canInterruptActiveWorkspaceRun`，导致副窗口执行 steer/编辑/取消时操作错误会话或静默失败。
   - **Turn Trace 优先级反转**：`State/AppStore+FollowUpsAndTraces.swift:14` 写为 `let chatJid = activeSessionKey ?? message.chatJid`，优先读共享 `store.activeSessionKey`，副窗口点击消息轨迹拉取失败。
   - **Inspector 文件列表与图片上下文串台**：`filesByWorkspace` / `currentFilesSubpathByWorkspace` 仅按 `workspaceJid` 存在 `AppStore`（`State/AppStore.swift:167-174`），同一工作区开两窗口时目录浏览互相覆盖；`Session/MarkdownImageStore.swift:401-412` 在 `sessionKey == nil` 时回退读旧 `store.selectedWorkspaceJid`；`Session/SceneSession+Selection.swift:38-39` 切会话时会取消全局 `backing.tracePrefetchTask`。
   - **macOS Settings 窗口未绑定账号子树**：`Apps/Shared/HappyClawSceneView.swift:121-139` 与 `Apps/macOS/Sources/HappyClawMacApp.swift:45-68` 缺少 `.id(environment.rootSubtreeID)`，切账号/登出后 Settings 窗口 `@State` 残留。

2. **聊天发送、流式转定稿与搜索边界 Bug**
   - **Steer 在首帧 delta 前被静默降级为 Queue**：`Session/SceneSession+Actions.swift:104-105` 仅判断 `backing.reducerBySessionKey[key]?.isStreaming == true`，忽略了 UI 按钮所依据的 `runnerStates[key] == "running"`，导致任务启动初期发送 steer 被静默改走 queue。
   - **发送受阻时大粘贴芯片被展开回写输入框**：`Session/SceneSession+Actions.swift:26-30` 在校验 `/clear`、建会话失败、发送锁（`:58-113`）之前就将 `composerPastedBlocks` 拼进 `composerText` 并清空芯片；一旦发送中止，超长粘贴文本直接裸灌回 `UITextView`。
   - **纯工具步无文本完成时依赖后续事件清理步骤**：`State/AppStore+WebSocketAndDemo.swift:464-483` 中若 `partialText` 为空而 `!steps.isEmpty` 且 `!wasInterrupted`，`reducer.finish()` 已按设计清除 `isStreaming` / `awaitingModel` 与运行中步骤（`StreamTurnReducer.swift:593-605`），但有意保留已完结步骤等待后续 `new_message` 到达；若服务端未补发 `new_message`，已完结步骤行会滞留至下一次事件。
   - **聊天内搜索无防抖且易越界**：`Features/Chat/ChatFeatureView+Search.swift:14-42` 每击键同步全量 `.lowercased().contains(q)` 并调用 `requestSearchJump`（瞬间把 `ChatRenderWindow` 展开至全部历史）；`.onChange(of: scene.activeMessages.count)` 漏掉原地内容更新，且匹配变短时未 clamp `activeSearchMatchIndex`。

3. **剪贴板图片粘贴重复与焦点竞态**
   - **iOS 同时附加图片与文件 URL 造成重复**：`Features/Chat/Composer/HCComposerImagePaste.swift:65-70` 在 iOS 上同时填充 `imageData`（`pb.images`）与 `fileURLs`（`pb.urls`），缺少 macOS 分支（`:74`）的互斥判断。
   - **普通网页 URL 触发多余剪贴板读 IPC（含系统权限弹窗权衡）**：`HCComposerImagePaste.swift:88-90` 返回 `pb.hasImages || pb.hasURLs` 是为了避开 iOS 剪贴板读取权限弹窗的有意权衡，但代价是粘贴普通网页链接也会先调用 `HCPasteboardImageReader.read()` 再回退 `super.paste`；优化时需保持不重新触发粘贴权限弹窗。
   - **未受控异步切焦点**：`Features/Chat/Composer/HCComposerTextView.swift:58-74` 在 `updateUIView`/`sizeThatFits` 中通过无取消令牌的 `DispatchQueue.main.async` 调 `becomeFirstResponder()` / `resignFirstResponder()` / `isScrollEnabled`，快速切换时易竞态。

4. **滚动控制器竞态与窗口残留**
   - **惯性滚动中点回底被误判中止**：`Features/Chat/Scroll/ChatScrollController.swift:558-578,667` 中 `jumpToBottomAndSettle()` 未清除 `isUserScrolling`，在减速阶段点击回底会被 `BottomSettleTracker` 立刻判为 `.abortedByUser`。
   - **未追踪的前插回锚任务**：`Features/Chat/Scroll/ChatScrollController+Tasks.swift:205-215` 的 `repinAfterPrepend` 启动孤立 `Task`，无法被 `cancelAll()` / `cancelPlacementWork()` 取消。
   - **会话 A→B→A 残留展开窗口**：`Features/Chat/ChatFeatureView.swift:484-494` 切会话时未重置 `renderWindow`；从 A（展开数百条）切到未翻页的 B 再切回 A 时，命中 `sessionKey == self.sessionKey`（`ChatRenderWindow.swift:81`），直接全量挂载而非 40 条窗口。

### 2.3 临时补丁、HIG 偏差与技术债

- **SwiftUI `LazyVStack` 补丁体系过于沉重**：`ChatScrollPolicy.swift`（1,107 行）+ `ChatScrollController.swift`（792 行）叠加 6 条轮询循环（最长 2.4s）、40 条截断窗口与 `surfaceToken` 整树重挂（`SwiftUIChatViewportAdapter.swift:46-52`）；RFC-0001 修订 2 决定的 iOS `UICollectionView` 聊天引擎尚未落地。
- **全局字号缩放未统一为单一缩放源**：`Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/HappyClawPalette.swift:218,231` 将 `preferences.textSize` 注入 `palette`（全仓共 5 处 `textSize.multiplier`：`HappyClawPalette.swift:150,167,251` 与 `MessageShareAndSelectionSheets.swift:269,315`，其中 3 处经 `palette.textSize.multiplier`），同时刻意将 UIKit 覆盖固定为 `HCSceneTextSizeApplier.apply(.standard)` 以避免双重放大（commit `9e50cb9`）。需注意 `HCSceneTextSizeApplier.apply` 仅在 iOS 生效（`HappyClawPalette.swift:28-46`），且直接覆写 `preferredContentSizeCategory` 会把系统 AX 无障碍大字号钉死在固定档位；因此不可简单移除 macOS 共享的 `* textSize.multiplier`（否则 macOS 字号设置失效），而应保留 macOS 缩放、修复 iOS 无障碍动态字体兼容，并去除 `Shell/SessionListRowView.swift:361-364`（`AutomationGroupRowView`）的硬编码 `.system(size:)`。
- **Liquid Glass 与 iPad 壳层欠债**：`ChatFeatureView.swift:461` 仍在 `GlassChatComposer` 下垫不透明 `palette.canvas` 阻断玻璃折射；`GlassChatComposer.swift:556` 的 `HCGlassEffectGroup` 包裹了带 morphID 但未挂 `.glassEffect()` 的 mic/stop/send 按钮，且存在孤立 `.hcGlassMorphID("composer-plus")`（`GlassChatComposer+Controls.swift:142`）；iPadOS 下 `HappyClawRootView.swift:252-266` 的 `.sidebarAdaptable` `TabView` 嵌套子 `NavigationSplitView` 存在双侧栏风险。
- **卡线横向拆档**：10 个核心文件集中在 750–792 行边缘（`ChatScrollController` 792、`Models` 789、`ChatFeatureView` 786、`KeychainStore` 783、`MacTelegramShellView` 774、`AccountSession+LocalStoreAndRouting` 769、`AppEnvironment` 762、`DemoHub+Routes` 759、`GlassChatComposer` 753、`AccountSession+Teardown` 750），另有 8 个超 800 行基线文件长期未缩减。
- **世代检查残留**：除基线 5 处 `isCurrentGeneration(`（`AppStore.swift:423`、`AppStore+Review.swift:21,148,155,168`）外，还存在约 7 处未计入指标的 `loginGeneration ==` / `taskScope.id ==` 直接比较。

---

## 三、无效/失效文件、死代码清理与单元测试质量

### 3.1 可清理 / 精简的文件与代码清单

| 类别 | 路径 / 符号 | 核实依据 | 建议处理 |
| --- | --- | --- | --- |
| **废弃 Entitlements 配置（6 文件）** | `Apps/iOS/{apns,full,icloud}-entitlements.yml` 与 `Apps/iOS/HappyClaw.{apns,full,icloud}.entitlements` | `ci/generate_project.rb:26-37` 已统一动态合成 `HappyClaw.generated.entitlements`；3 个 `.yml` 全仓 **0 引用**，3 个 `.entitlements` 仅被这 3 个孤立 `.yml` 引用 | 删除并同步更新 `docs/DEVELOPMENT_GUIDELINES.md:40` 的 glob 引用 |
| **零引用 DesignSystem 组件（7 符号 / 1 整文件）** | `Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/ContextWindowRingView.swift`（157 行整文件）、`HCGlassCircleButton`、`HCMetricTile`、`HCSectionHeader`、`HCEmptyStateView`（`GlassComponents.swift`）、`HCGlassTabSwitcherBar`（`TelegramDesignComponents.swift`）、`HCConfirmationQueue`（`PersonaAdaptedComponents.swift`，仅 2 处单测引用） | 全仓 `Packages/*/Sources` 与 `Apps/` 生产引用计数均为 **0** | 非规划保留项则直接删除 |
| **零引用 Feature / Session / Kit 符号** | `ComposerSlashOption`（`ComposerAutocompleteOverlay.swift`）、`WorkItemSummaryRow`（`WorkflowDetailViews.swift`）、`AccountSession.authController`、`FeatureRouter` / `AnyFeatureRouter`（`FeatureRouter.swift`，生产 0 实现/0 消费）、`ClosureEventTransport`（`Transports.swift`，生产 0 引用） | 全仓交叉引用统计确认 | 死结构体直接删；`FeatureRouter` 与 `authController` 尽快接线或先移去空壳 |
| **待删遗留垫片与重复路由字段** | `State/AppStore+ImBindings.swift`（`HCImBindingTarget`）、`HCSharedAppData.pendingSystemRoute` | `ci/state-owners.txt:14` 标注待移除；`pendingSystemRoute` 与 `SceneRegistry.pendingRouteEntry` 重复 | 收口到 `HCWebRoute` 与 `SceneRegistry` 后删除 |
| **零消费者运行时观察** | `AccountSession.observedSessions`、`observedOutboxCount`、`startLocalStoreObservations()`（`AccountSession+LocalStoreAndRouting.swift:417-456`） | 生产代码 0 处读取，持续白跑 SQLite 观察回调 | 接入 UI/Store 消费；若暂关需同步更新 `Stage1IntegrationTests.swift` |
| **重复 CI 守卫脚本及扫描盲区** | `ci/check_crash_guards.sh` 与 `ci/check_engineering_guards.sh` | 规则 1、2、3/4、5 高度重复；`check_engineering_guards.sh` 的崩溃守卫（`:10,16,23`）与 `check_crash_guards.sh` 均**漏扫 `Apps/Shared`、`Apps/ShareExtension/Sources`、`Apps/Widgets/Sources`**（动效/触觉守卫 `:88-94` 已覆盖） | 合并为一份并补全崩溃规则的 `Apps/*` 目录覆盖 |
| **文档漂移** | `CLAUDE.md:16`（仅列出 4 个单测 Target）与 `docs/DEVELOPMENT_GUIDELINES.md:120,131`（写“4 个 SwiftPM Package”） | 仓库已拆为 **8 个 Package**（`ci/run_all_tests.sh:49-58`） | 同步更新文档与架构现状描述 |

### 3.2 单元测试与 UI 测试质量评估

全仓量化统计（共 **1,075 个单元测试**，含 `Apps/iOS/Tests` 的 2 个用例，以及 **32 个 UI 测试**，扫描显示 **0 个无断言空壳测试**）：

| Target / Package | 生产源码 | 单测文件 / 行数 | `@Test` / XCTest | `sleep` 次数 | 主要问题 |
| --- | ---: | ---: | ---: | ---: | --- |
| `HappyClawFeatures` | 38,891L | 62 / 25,515L | 566 / 1 | 22 | 含 **150 处旧 `AppStore(...)` 实例化**（另 `Apps/iOS/Tests` 1 处，共 151 处），反向绑死 `AppStore` 退场 |
| `HappyClawKit` | 10,888L | 28 / 7,582L | 184 / 0 | 7 | 契约测试扎实；`LiveE2ETests` 含长 sleep |
| `HappyClawCore` | 5,622L | 26 / 4,884L | 189 / 29 | 1 | 覆盖最健康；**CI 未跑 Release `-O`** |
| `HappyClawSession` | 5,089L | 9 / 3,328L | 68 / 0 | 0 | 核心状态机单测干净；**CI 未跑 Release `-O`** |
| `HappyClawDesignSystem` | 3,459L | 5 / 293L | 12 / 0 | 0 | 测试密度偏低（仅覆盖 token/对比度/少量组件） |
| `HappyClawDemo` | 3,194L | 1 / 464L | 13 / 0 | 0 | `DemoHub+WebSocket.swift:159` ack 顺序与真实服务端相反 |
| `HappyClawDiagnostics` | 666L | 2 / 200L | 7 / 0 | 0 | 基本覆盖；缺正则脱敏边界与性能覆盖 |
| `HappyClawVoice` | 245L | 1 / 65L | 4 / 0 | 0 | **严重盲区**：只测 `VoicePCM16Buffer`，`VoiceCaptureSession` 0 测试 |
| `Apps/iOS/Tests` | 84L | 1 / 69L | 2 / 0 | 0 | 第 1 个用例硬编码遗留键（`:38`）；第 2 个用例仍走旧 `AppStore.enterDemoMode()` |
| `Apps/{ShareExtension,Widgets,Shared,macOS}` | 1,033L | **0 / 0L** | **0 / 0** | 0 | **完全 0 单元测试** |
| `Apps/iOS/UITests` | — | 14 / 3,677L | 0 / 32 | 16 | 含 18 处 `XCTSkip`（`ScrollRestoreUITests` 内容不足会静默跳过） |

额外测试基础设施问题：
- **Release `-O` 覆盖缺口**：`.github/workflows/ios-ci.yml:267-333` 仅在发版全量测试（`FULL` 置位；普通 PR 跳过）时对 `HappyClawKit` 与 `HappyClawFeatures` 跑 `swift test -c release`，其余 6 个包（含 GRDB/并发密集的 `HappyClawSession` 和 `HappyClawCore`）从未经过 `-O` 验证。
- **真实时钟 `sleep` 仍存 30 处**：与 `ci/architecture-baseline.txt` 的 `metric test_sleep_calls 30` 持平（距 RFC-0001 零 sleep 目标仍有差距），含 850ms/900ms/40s 真实等待，增加 CI 抖动。

---

## 四、稳定性评估与风险清单

**稳定性定性**：当前客户端**存在阻塞级可靠性与数据隔离缺陷**。在服务端重启、畸形 WS 帧、App Lock 锁屏、离线登出、Token 过期或同用户名重建账号等场景下，会触发**实时消息永久黑洞、进程直接 `SIGABRT`、Share Extension 凭据被误清、最长 120 秒假死或跨用户串号**。

### Critical（阻断级）

#### C1. `EventRouter` 换代游标回退导致实时消息永久黑洞
- **位置**：`Packages/HappyClawSession/Sources/HappyClawSession/EventRouter+Backfill.swift:185,239-259,34-46`、`EventRouterTypes.swift:74-83,110-130`
- **触发**：服务端重启或 `streamId` 换代（新流 `latestSeq` 如 `3` 小于客户端旧 `cursor` 如 `500`），重连触发 gap backfill 且期间无新帧到达（`resyncContiguousSeq == nil`）。
- **机制**：第 185 行计算 `var finalCursor: Int64 = max(targetCursor ?? cursor, resyncContiguousSeq ?? cursor)`，第二项回退到旧 `cursor`（`500`），于是将 `(cursor: 500, streamId: S2)` 写入 SQLite `meta` 与内存 `self.cursor`。此外 `observeBufferedSequence`（`:34-46`）对跳跃首帧未检查与 `targetCursor` 的连续性，也会跳过未收到区间。
- **影响**：新流后续所有 `seq = 4...500` 实时消息均满足 `seq <= currentCursor` 被判为 `.alreadyApplied` 静默丢弃，且因已落 SQLite `meta`，**杀进程重启仍无法恢复**。

#### C2. WebSocket 帧解析未校验 JSON 容器引发不可捕获 `SIGABRT`
- **位置**：`Packages/HappyClawKit/Sources/HappyClawKit/HappyClawWebSocket+Frames.swift:144-147,352-355`
- **触发**：服务端或中间层发来 `new_message.message` 为 `null`/原始值，或 `follow_up_update.transition` 为非对象原始值。
- **机制**：未做 `JSONSerialization.isValidJSONObject(...)` 或 `[String: Any]` 转换即调用 `try? JSONSerialization.data(withJSONObject:)`，触发 Objective-C `NSInvalidArgumentException`，Swift `try?` 无法捕获。
- **影响**：收到单条畸形 WS 帧即触发 `SIGABRT` 闪退。

### High（高危）

#### H1. `AppStore.init` 覆盖进程级回调 + `signedOutStore` 每次锁屏擦除 Share Extension 凭据
- **位置**：`Session/AppEnvironment.swift:54,111-127,702-744`、`State/AppStore.swift:617-626,1295-1329`、`Services/AppLockSecurityBridge.swift:185,220-273`
- **机制**：`AppEnvironment.makeStore` 在设置 `store.appEnvironment = self` 之前先执行了 `AppStore.init`，导致 `guard appEnvironment == nil` 始终成立，每次建/关会话都覆写 `APNsPushCenter.shared` 与 `HCNetworkPathMonitor.shared` 回调，并向 `AppLockCoordinator.shared.stateChangeObservers` 永久泄漏观察者闭包。常驻的 `signedOutStore`（`connectionState == .signedOut`）在每次 App Lock 上锁时都会跑该观察者（缺 `activeStore === store` 守卫直到第 273 行才加），命中 `else { extensionStore?.clear() }` 删掉活账号的 Share Extension 生物识别 Keychain 凭据，并在解锁时与活账号竞态将 Widget 快照归零。
- **影响**：开启 App Lock 后，每次上锁 Share Extension 凭据即丢失，用户被困在「请先解锁 HappyClaw」；Widget 计数随机归零；进程级推送/断网恢复回调被旧 store 劫持。

#### H2. 同用户名重建账号绕过 Fail-Closed Wipe + SQLite 历史/发件箱/工作区复活
- **位置**：`Session/AccountSession+Teardown.swift:160-198`、`State/AppStore+WorkspacesAndChat.swift:1124-1153,1603-1615`、`Packages/HappyClawSession/Sources/HappyClawSession/LocalStoreWriter.swift:159-188`
- **机制**：
  1. SQLite 目录按 `username` 隔离且 `meta` 表未存 `user.id`，识别服务端同用户名重建依赖 `UserDefaults` 的 `lastUserIdDefaultsKey`；但 `clearDurableSessionArtifacts` 在 `.expired` / `.switchAccount` / `.enterDemo`（保留 SQLite 与发件箱）时无条件清除了 `lastUserIdDefaultsKey`，导致新 `user.id` 登录后跳过擦除，直接挂载并发送前用户离线数据。
  2. `clearActiveHistory` 与 `/clear` 清空了内存与 `HCStateCache`，但未向 `EventRouter` 镜像删除 outbox 行和清空 SQLite `messages`；全仓无一处传入 `replacedWorkspaceJids`，已删除的工作区/会话在 SQLite 中成为永久幽灵行。
- **影响**：同用户名重建账号发生跨用户数据与发件箱串号；清空对话、取消发件箱或删除工作区后冷启动复活旧数据。

#### H3. `AccountSession.close(reason:)` 绕过 `SyncCoordinator.stop()` 排空 + 任务/内存逃逸
- **位置**：`Session/AccountSession.swift:266-276`、`Session/AccountSession+Teardown.swift:101,592-662`、`Packages/HappyClawSession/Sources/HappyClawSession/SyncCoordinator.swift:205-249`、`Session/SceneSession.swift:314-353`
- **机制**：`prepareForSessionClose` 先同步调 `sharedData.resume.reset()` 清空 4 个同步任务句柄，随后的 `await mountedSync?.stop()` 等待数组为空，未真正排空在途 resync 即关闭 `LocalStore`。另有 `sessionPageLoads`、`pendingBadgeScanTask`、`turnTraceInFlightTasks`、`badgeUpdateTask` 等未纳入 `AccountTaskScope`；`SceneSession.rebind(to:)` 漏清 `activeMessagesMemo`，登出后上一账号完整聊天时间线仍滞留内存。

#### H4. GET 去重阻断取消 + `waitsForConnectivity` 致离线登出/切账号挂起最长 120.5 秒
- **位置**：`Packages/HappyClawKit/Sources/HappyClawKit/HappyClawAPIClient.swift:9-14,561-569,969-987,1086-1092`、`Session/AccountSession.swift:273-274`、`Session/AppEnvironment.swift:424`
- **机制**：`requestWithResponseData` 生成非结构化 `Task` 且未用 `withTaskCancellationHandler` 转发取消；`defaultSession` 开启 `waitsForConnectivity = true` + 60s `timeoutIntervalForResource`；超时后 `executeWireRequest` 用 `try? await Task.sleep` 吞掉 `CancellationError` 再发起第二轮 60s 请求。`AccountSession.close` 排空与 `commitAuthenticatedSession` 等待 `previousClose` 因此挂死最长 120.5s。

#### H5. 缺集中 HTTP 401 处理 + WebSocket 握手永久卡死 / 无限重连风暴
- **位置**：`State/AppResumeController.swift:244-455`、`State/AppStore+WorkspacesAndChat.swift:148-354`、`Packages/HappyClawKit/Sources/HappyClawKit/HappyClawWebSocket.swift:92-103,192-215,328-340`
- **机制**：全仓仅 3 处对 `.unauthorized` 转 `.expired`，同步/刷新路径把 401 当普通错误吞掉；WS 升级遇 401 退化为 `URLError(.badServerResponse)`，导致死令牌每 8–16s 无限重试 `/ws`。同时 `sharedWebSocketSession` 启用 `waitsForConnectivity = true` 却未设 `timeoutIntervalForResource`（默认 7 天）且 `open()` 无超时看门狗，切网/挂起后 `resume()` 见 `isTransportConnected == false` 直接返回，可能永久卡在 `.connecting`。

#### H6. macOS `MenuBarExtra` 绕过 App Lock 宽限期锁定
- **位置**：`Apps/macOS/Sources/HappyClawMacApp.swift:40,86-177`、`Services/AppLockCoordinator.swift:376-449`
- **机制**：直接读取原始 `appLock.isLocked` 而非 `effectiveIsLocked` / `refreshForExternalEntry()`。设置 1/5 分钟延迟锁后关闭窗口等待超时，点击菜单栏即可直接查看运行中会话、8 个工作区名称并触发中断/新建会话。

### Medium（中危）

- **SQLite `LocalStore` 缺少损坏重建、挂起处理、后台写排空与空间上限**：`LocalStore.swift:51-62`、`LocalStoreSchema.swift:19-25` 遇 `SQLITE_CORRUPT` 仅降级为 `nil` 不重建；未开启 GRDB `observesSuspensionNotifications` 且 `HCAppLifecycleObservers.swift:22-46` 后台保活只等 `HCStateCache.flush()` 未等 `EventRouter.drainPendingWrites()`；无表裁剪与 WAL checkpoint。
- **`LocalStoreWriter.upsertMessage` 破坏 `display_rank`**：`LocalStoreWriter.swift:356-368` 冲突更新保留 `ingest_sequence = COALESCE(...)`，却无条件覆写 `display_rank = excluded.display_rank`（无序帧为 `Int64.max`），会将历史消息跳到队尾。
- **手动 `Cookie` 重定向泄露与 HTTPS 降级**：`HappyClawAPIClient.swift:7-29,1206-1213` 未安装 `URLSessionTaskDelegate` 拦截重定向，手动注入的 `Cookie` 头在 301/302 跨源跳转时不受 RFC 6265 域保护。
- **语音模块缺中断处理与卡死风险**：`VoiceCaptureSession.swift:28-191` 未监听 `AVAudioSession` 中断/路由切换/配置变更；`ComposerVoiceDictation.swift:206-230,263` 权限等待期间会话切换会提前返回不复位，使麦克风按钮永久卡死在 `.requestingPermission`。
- **`NotificationCenter` 块观察者泄漏**：`AppResumeController.swift:88` 与 `AppStore.swift:1333` 未在 `deinit` 移除 block observer。
- **ShareExtension 内存与离线挂起风险**：`Apps/ShareExtension/Sources/ShareViewController.swift:163,231-232,381-409` 文本加载无字节上限、复用带 24MB 内存缓存与 `waitsForConnectivity = true` 的 `defaultSession`（120MB 扩展限额与 2 分钟离线卡死），且 `load()` 与 `.onChange` 竞态触发两次 `loadSessions()`。
- **其余边界缺陷**：`StreamSteps.swift:155-156,365-368` 对大浮点数直接 `Int(d)` 存在溢出 trap；`KeychainStore.swift:293-309,717-723` 无 `authenticationContext` 时可能把受保护凭据误报 `.absent`，`saveProtectedData` 删除+写入非原子；`HappyClawAPIClient+Audio.swift:150,167` multipart `filename` 未转义且绕过 `mapTransportError`。

---

## 五、性能优化空间（对照 RFC-0003 进展与剩余热点）

### 已落地优化（已见效）
- 图片离主线程 ImageIO 下采样（`ChatMediaSupport.swift:44-78`）、Mermaid 离主线程解析（`RichMarkdownSupport.swift:445-454`）、Diff 连续行合并（`MarkdownBlockView.swift:359-389`）、代码高亮与分享 16 KiB 上限、LaTeX 格式化有界缓存（256 条 / 2 MiB / 4 KiB 源码上限）、草稿 300ms 防抖、`pasteboardHasImages` 状态化、`RunStatusBar` 玻璃外移。

### 五大剩余高收益性能热点

1. **20Hz 流式写入引发 O(全库消息) 观察风暴**
   - `HCSystemSnapshotObserver`（`Shell/HappyClawRootView.swift:215-238`）虽隔开了根视图重建，但其自身每 50ms 仍评估 `store.systemSnapshot` + `store.pendingInboxCount`，在 `@MainActor` 执行 **2 遍全库 `messagesBySessionKey` 扫描 + 全会话排序**。
   - `ChatFeatureView.body` 11 处读取 `scene.activeReducer`（`ChatFeatureView.swift:86-500`），使外层视图、全量 `ChatMessageRowState` 构造、`GlassChatComposer` 与 `ComposerRunStateObserver` 按 20Hz 重算；每次读 `scene.activeMessages`（`SceneSession.swift:172-185`）都新建 `pending` 与 `Set`。
   - 目录侧栏（`SessionsListView+Directory.swift:93,422`）与 macOS 侧栏（`MacTelegramShellView.swift:366`）调 `store.isSessionRunning` 订阅 `reducerBySessionKey` 而非粗粒度 `streamingSessionKeys`。

2. **主线程同步 I/O、编解码、哈希与音频编码**
   - 发消息主路径 3 次同步 `HCMessageOutboxStore.saveSync`（`AccountSession+LocalStoreAndRouting.swift:718`）。
   - 冷启动连续 5 次主线程 `HCStateCache.load`（`writeQueue.sync` on `.utility` QoS，优先级反转）+ 同步 `loadReport` / `syncWithCloudNow` / `installStartupSecurity`。
   - 滚停同步 `JSONEncoder().encode` 最多 200 条阅读锚点（`ChatScrollController.swift:420` -> `AppStore+ReadAnchors.swift:105-109`）。
   - `MarkdownBlockView.swift:298,304` 在 `body` 同步执行 `HCDiffRun.runs`（`:298`）与 `SHA256` 缓存键计算（`:304`）；`ChatMediaSupport.swift:629` `AttachmentBitmapView` 仍传**整段多 MB Base64** 给 `.task(id:)`；拍照（`ChatMediaSupport.swift:608`）、粘贴（`HCComposerImagePaste.swift:31,66`）、分享图生成（`MessageShareAndSelectionSheets.swift:499-520`）与长录音 WAV 编码（`ComposerVoiceDictation.swift:272`）仍在主线程执行；`DiagnosticsLog.swift:61-79` 每次记录事件同步重编译 14 次 `NSRegularExpression`。

3. **120Hz 滚动与流式长消息渲染瓶颈**
   - `ChatFeatureView.swift:213-221,272-320` 在 `ScrollView` 上挂 3 路 `onScrollGeometryChange`（其中 `VisibleBand` 4pt 量化在正常滚动下几乎逐帧 120Hz 回调 `@MainActor`），每行还挂 `onScrollVisibilityChange` + `onGeometryChange`。
   - 超长单条回复在 `MarkdownBlockView` 内急切铺为单一 `VStack`，无 `AnswerPartRow` 懒拆分；流式结束经历 3 次 row ID 替换（`streaming-turn` -> `reply-<runId>` -> `<server-id>`）与 `deferHighlighting` 切换。

4. **无界内存增长与内存告警清理不全**
   - `messagesBySessionKey`（含内联 Base64 附件）与 `SceneSession` 的 `attachmentsBySessionKey` / `pastedBlocksBySessionKey` **均无上限**；`turnTracesByKey` 仅限 400 条不限字节。
   - `HCAppLifecycleObservers.swift:68-77` 响应 `didReceiveMemoryWarningNotification` 时未清理 `ParsedTextCaches`（~31MB）、`ChatImageMemoryCache`（48MB）与 `MarkdownImageStore`（双 64MB = 128MB），且刻意保留 `messagesBySessionKey`（因其承载分页与未发送状态，且 `inboxItems` / `pendingInboxCount` 在 `AppStore+Workflows.swift:55,67` 仍全量扫描该字典——因此对消息加 LRU 驱逐前必须先解耦徽标/分页/未发送状态，避免改变收件箱、Widget 与系统快照计数）。

5. **Gap Resync 双倍 REST 拉取且补拉结果对 UI 不可见**
   - `State/AppResumeController.swift:223-224` 在 gap 恢复时先通过 `Self.pull(domains: .all)` 拉一遍所有可见会话消息，紧接着又调 `EventRouter.performResyncBackfill` 再拉第二遍；而 `EventRouter+Backfill.swift:126-135` 补拉回来的历史空洞页只写 SQLite 未投影到 `AppStore.messagesBySessionKey`，用户需重启才能看到补回消息。

---

## 六、分阶段行动路线图

### Phase 0：稳定性与安全止血（最高优先级，建议拆为 3 个小 PR）

1. **EventRouter 与 WebSocket 崩溃修复**
   - 修复 `EventRouter+Backfill.swift:185` 换代游标计算（新 `streamId` 以 `targetCursor` 为下界，不与旧 `cursor` 取 `max`）与首帧连续性检查；消除 gap resync 双倍拉取并将 backfill 页投影到 UI。
   - 修复 `HappyClawWebSocket+Frames.swift:146,354` 校验 `JSONSerialization.isValidJSONObject` / `[String: Any]`；修复 `StreamSteps.swift` `Int(Double)` 溢出检查。
2. **账号生命周期、App Lock 与多账号隔离修复**
   - `AppStore.init` 增加 `wireSystemCallbacks` 参数（由 `AppEnvironment` 管理的 store 传 `false`）；将 `AppLockSecurityBridge` 观察统一收口到 `AppEnvironment` 单点并管理 token，彻底消除 `signedOutStore` 误删 Share Extension 凭据与全局回调覆写。
   - `AccountSession.close` 取消先同步 `resume.reset()`，让 `await mountedSync?.stop()` 真实排空任务；将逃逸 Task 全部挂入 `AccountTaskScope`；`SceneSession.rebind` 清空 `activeMessagesMemo`；为 `HappyClawAuxiliarySceneView` 补 `.id(environment.rootSubtreeID)`。
   - SQLite `meta` 持久化 `user.id` 且 `.expired`/`.switchAccount`/`.enterDemo` 不删 `lastUserIdDefaultsKey`；补齐 `/clear`、outbox 删除、工作区删除的 SQLite 镜像；修复 macOS `MenuBarExtra` 读取 `effectiveIsLocked`。
3. **网络取消、401 集中处理与重定向防护**
   - `HappyClawAPIClient` GET coalescing 补取消传播与等待者计数、`Task.sleep` 不吞 `CancellationError`、收敛 `waitsForConnectivity` 并给 WS `open()` 加超时看门狗；加重定向代理防 `Cookie` 跨源泄露与 HTTPS 降级；建立集中 HTTP 401 -> `.expired` 通道。

### Phase 1：性能关键路径、清理与测试加固

1. **打掉 20Hz 观察风暴与主线程同步阻塞**
   - 落地单会话 `@Observable LiveTurnModel`、增量 `pendingInboxCount`，侧栏统一改读 `streamingSessionKeys`。
   - 发件箱写盘异步化（或统一走 `EventRouter` SQLite）、`AttachmentBitmapView` 改用 `attachment.id`、预编译 `DiagnosticsLog` 正则、拍照/粘贴/分享图/WAV 编码全部迁离主线程、给聊天内搜索补防抖与索引 clamp。
2. **内存上限与 SQLite 韧性**
   - 在完成增量 `pendingInboxCount` 与分页/未发送状态解耦后，为 `messagesBySessionKey` 设活跃 + 最近 12 会话 LRU（其余回源 SQLite），草稿附件改存磁盘临时文件；完善 `didReceiveMemoryWarningNotification` 对图片/文本缓存的清理范围。
   - `LocalStore` 补损坏隔离重建、`observesSuspensionNotifications`、后台 `drainPendingWrites` 排空与 `display_rank` upsert 修复；修复 `VoiceCaptureSession` 系统中断/路由监听与 `ComposerVoiceDictation` 权限卡死。
3. **代码清理、多窗缺陷修复与 CI 补洞**
   - 删除 6 个废弃 entitlements 配置（同步更新 `docs/DEVELOPMENT_GUIDELINES.md:40`）、7 个零引用 DesignSystem 组件与死结构体；合并 `check_crash_guards.sh` 与 `check_engineering_guards.sh` 并补扫崩溃规则的 `Apps/*`；扩大 `appstore_lines` 统计至全仓 `extension AppStore` + `HCSharedAppData`。
   - 修复多窗口 `QueuedFollowUpsPanel` / `loadTurnTrace` / Inspector 状态归属、steer 降级、大粘贴回灌、iOS 粘贴双图与 `DemoHub` ack 顺序；保留 macOS 所需 `textSize` 缩放的同时修正 iOS 无障碍动态字体兼容，并去除 `AutomationGroupRowView` 硬编码字号。
   - 在 `ios-ci.yml` 给其余 6 个包补齐 Release `-O` 测试；为 `HappyClawVoice` 与 `ShareExtension` 核心逻辑补充单元测试；同步更新 `CLAUDE.md` 与 `docs/DEVELOPMENT_GUIDELINES.md`。

### Phase 2：完成 RFC-0001 与 RFC-0003 终态收口

1. 让 UI/Store 正式切换消费 `LocalStoreReader`，彻底移除 `HCStateCache` 与 `HCMessageOutboxStore` 双写。
2. 迁出 `SessionsStore`、`ChatStore`、`WorkspacesStore`、`NotificationsStore`，将 151 处旧 `AppStore` 单测迁往 `AccountSession`/`SceneSession`，归零 `AppStore` 并拆分 Feature Target 启用 `FeatureRouter`。
3. 落地 RFC-0001 修订 2 的 iOS `UICollectionView` 聊天列表引擎与长消息 `AnswerPartRow` 拆分，卸载 `LazyVStack` 轮询补丁与 `surfaceToken` 整树重建机制。
