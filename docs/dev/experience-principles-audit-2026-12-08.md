# 体验原则差距审计（2026-12-08）

对照 [体验与可靠性原则](experience-principles.md)，逐条记录 main（`a357496`，#129 合入后）的现状。

- 判定：**已满足** / **部分满足** / **缺失** / **违反**（代码在做原则禁止的事）。
- 优先级只给缺失和违反的条目：**P0** 白屏、卡顿、数据丢失；**P1** 手感；**P2** 打磨。
- 只读代码得出，没有跑真机 Instruments；带「待测量」的结论需要守卫建好后用数字确认。
- 路径缩写：`F/` = `Packages/HappyClawFeatures/Sources/HappyClawFeatures/`，`Core/` = `Packages/HappyClawCore/Sources/HappyClawCore/`，
  `Kit/` = `Packages/HappyClawKit/Sources/HappyClawKit/`，`DS/` = `Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/`。

## 结论摘要

用户在 TestFlight 上遇到的两个问题都能在代码里找到直接原因：

1. **会话列表和聊天滚动卡顿**：流式输出每 50 ms 合批一次写入 `HCSharedAppData.reducerBySessionKey`（整个字典作为一个被观察属性），
   聊天视图和侧栏的每一行都读它。结果是流式期间约 20 Hz 地让整个聊天视图和整个侧栏重算；侧栏每次重算还会在 `body` 里全量排序、分页，
   每行解析一次 ISO 8601 日期并做一次 Markdown 纯文本化。这正是修订 1 条目 3.1「侧栏 0 次」要消除的路径，`SessionFeedModel` 已写好但没接入。
2. **回前台白屏**：回前台时贴底的会话一律拆掉重建整个滚动面（`.id(... #scrollSurfaceGeneration)`），重建后 `LazyVStack` 从零测量；
   同时恢复入口不止 SyncCoordinator 一处，通知点击、聊天视图、App Lock 各自也会触发加载。白屏的已知根因（重复 reconcile）已由
   回归用例 10 守住，但「整块重建」本身仍会在重建那几帧里出现空白或跳动，需要真机 signpost 确认。

另外：

- 任务里提到会话列表 v3 的约束「来自 issue #50 讨论」，仓库里的 #50 是一个 CI 磁盘清理 PR，对不上，原则文档里没有引用这个编号。
- 动画参数在 Features 里硬编码了 15 处以上，不经 `HCMotion`；`HCMotion.quick` 本身是 `easeInOut` 而不是弹簧。

## 一、交互层

| 编号 | 判定 | 现状与证据 | 优先级 |
|---|---|---|---|
| I1 触摸容差 | 部分满足 | `contentShape` 43 处；Features 里固定 `frame` 宽或高在 20–39 pt 的有 33 处，其中一部分已用 `contentShape` 扩大，需要逐个核对。没有自动审计。 | P2 |
| I2 滞回 | 已满足 | `Core/ChatScrollPolicy.swift:9-30`：离开 80 pt（流式 150 pt），重新跟随 14 pt。 | — |
| I3 输入缓冲 | 已满足 | 发件箱先落盘再发（`F/State/MessageOutboxStore.swift:15-35`）；失败消息保留 `error`、可重试（`F/State/PendingOutgoingMessage.swift:24-40`）；回归用例 20。 | — |
| I4 手势消歧 | 已满足 | `F/Features/Chat/ChatInteractionPolicies.swift:93-110`：横向主导比 1.5、起拖 10 pt；左滑引用用 `simultaneousGesture` + `DragGesture(minimumDistance: 16)`（`F/Features/Chat/ChatComponents.swift:377-440`）。 | — |
| I5 指针捕获 | 已满足 | 拖动偏移放在 `@GestureState`（`ChatComponents.swift:377-440`）。 | — |
| I6 指针取消 | 已满足 | 同上，`@GestureState` 在取消时由系统复位，触发判断只在 `onEnded`。没有 UI 测试守卫。 | — |
| I7 触觉反馈 | 部分满足 | `DS/Haptics.swift:13-60` 的 `HCHaptics` 有 132 处调用；另有 7 处 `.sensoryFeedback`（如 `F/Features/Chat/ChatFeatureView.swift:643`），不受 `HCHaptics.isEnabled` 开关控制。 | P2 |
| I8 惯性滚动 | 已满足 | 流式贴底靠 `.defaultScrollAnchor(.bottom, for: .sizeChanges)`（`ChatFeatureView.swift:354`），注释明确不在每个 delta 调 `scrollTo`（`:694-695`）；恢复路径检查 `scrollActivity.isUserScrolling`（`:1411`）。 | — |
| I9 滚动吸附 | 部分满足 | 锚点按 `.top` 落位，容差 30 pt、上部 45%（`Core/ChatScrollPolicy.swift:9-30`）。但落位靠 sleep 轮询完成，见 S2。 | — |
| I10 橡皮筋 | 已满足 | `HCSwipeToQuotePolicy.dampedOffset`，上限 68 pt（`ChatInteractionPolicies.swift:93-110`）。 | — |
| I11 悬停意图 | 缺失 | `onHover` / `hoverEffect` 全仓只有 2 处，没有进入/离开延迟。 | P2 |
| I12 防重复点击 | 已满足 | `sendCurrentDraft` 有 `isSending` 闸（`F/State/AppStore+WorkspacesAndChat.swift:1360-1366`），下层有 `clientMessageId` 幂等。 | — |
| I13 键盘避让 | 部分满足 | `.scrollDismissesKeyboard(.interactively)`（`ChatFeatureView.swift:355`）；但键盘状态靠 `keyboardWillShow/Hide` 通知自己维护（`:737-742`），没有 #84 的 `keyboardShown` 滚动意图。 | P2 |
| I14 可访问性 | 部分满足 | `accessibilityLabel` 89 处，`reduceMotion` 21 处；但 `.font(.system(size:))` 写死字号 59 处，`dynamicTypeSize` 0 处，动态字体放大后这些文字不变。 | P2 |

## 二、动效与响应层

| 编号 | 判定 | 现状与证据 | 优先级 |
|---|---|---|---|
| M1 感知延迟 | 部分满足 | 选会话先同步设选中再异步加载（`AppStore+WorkspacesAndChat.swift:451-472`），首帧从磁盘 SWR 水合并显示加载中（`:477-525`）。但 `HCInteractionTiming`（`F/Services/HCInteractionTiming.swift`）只打了 `inspectorOpen` 一个区间，打开会话、发送、回前台都没有数字。 | P1 |
| M2 帧间隔稳定 | **违反** | 侧栏行 `body` 里解析日期、读 store、做 Markdown 纯文本化；列表在 `body` 里全量排序分页。见 P0-2。 | **P0** |
| M3 弹簧动画 | 违反 | 硬编码曲线：`ChatFeatureView.swift:640,1187,1324,2022,2032,2063`；`ChatComponents.swift:925,1052,1623,1760,2115`；`F/Shell/HappyClawRootView.swift:1794,1806,1831,1958`；`F/Features/Chat/ChatMediaSupport.swift:379`；`DS/PersonaAdaptedComponents.swift:323,406,416`。`HCMotion.quick` 是 `easeInOut(0.16)`（`DS/MotionSystem.swift:10-41`）。 | P1 |
| M4 可中断动画 | 部分满足 | 动画是状态驱动的 SwiftUI 动画；但滚动落位用 `Task.sleep` 串接多步（`ChatFeatureView.swift` 中 13 处 `Task.sleep`，如 `:1414,1429`）。 | P1 |
| M5 速度连续 | 部分满足 | 左滑引用回弹用固定曲线，没有接手势末速度。 | P2 |
| M6 对象恒常 | **违反** | 消息行 id 稳定（`ChatFeatureView.swift:283-296`），但滚动面用 `.id("<会话>#<scrollSurfaceGeneration>")`（`:616`）做整块重建，回前台贴底时必定触发（`:1236-1260`）。见 P0-3。 | **P0** |
| M7 空间连续 | 已满足 | 输入框按钮用 `hcGlassMorphID` 衔接（`ChatComponents.swift`），新消息用 `HCMotion.freshRowTransition`。 | — |
| M8 乐观更新 | 已满足 | 发送先插入 `PendingOutgoingMessage`，失败可编辑重试；置顶失败回滚写墓碑（回归用例 18、20）。 | — |
| M9 渐进式渲染 | 部分满足 | 打开会话先 SWR；封闭 Markdown 块的缓存和 `RenderProbe` 预算由 #126 落地（`ChatRenderBudgetTests`）。 | — |
| M10 背压与按帧合批 | **违反** | 合批存在：50 ms 前沿节流（`F/State/AppStore+WebSocketAndDemo.swift:313-324`），`Task.sleep(50ms)` 刷出（`:698-707`），终态前 flush（回归用例 14）。但刷出写入 `reducerBySessionKey`，它是整体被观察的字典（`F/State/HCSharedAppData.swift:38`），所有读它的视图都失效，后台会话的流也会让当前聊天和侧栏重算。`pendingStreamDeltas` 同样是被观察属性（`HCSharedAppData.swift:91`），修订 1 条目 3.1 要求 `@ObservationIgnored`。见 P0-1。 | **P0** |
| M11 冷启动与回前台首帧 | 部分满足 | 冷启动先从 `HCStateCache` 水合；回前台不清空、按并集合并（`F/State/AppResumeController.swift:326-330`，回归用例 10）。但恢复入口不唯一、贴底时整块重建、没有首帧时间打点。见 P0-3、P0-4。 | **P0** |
| M12 图片下采样 | 已满足 | `ChatMediaSupport.swift:134` 用 `kCGImageSourceThumbnailMaxPixelSize`；分享扩展上限 2048（`Apps/ShareExtension/Sources/ShareViewController.swift:209-233`）。 | — |

## 三、状态连续性层

| 编号 | 判定 | 现状与证据 | 优先级 |
|---|---|---|---|
| S1 滚动锚定 | 部分满足 | 加载更早消息用 `older + existing` 前插（`AppStore+WorkspacesAndChat.swift:746`），靠 `.defaultScrollAnchor(.bottom, for: .sizeChanges)` 保持位置；阅读中不贴底（`ChatFeatureView.swift:692-705`）。前插时可见首行是否位移没有测试，#84 的 `prependOlder` 意图未实现。 | P1（待测量） |
| S2 滚动位置恢复 | **违反** | #53：首帧先在底部再跳到锚点。根因见下文。 | P1 |
| S3 状态持久化 | 已满足 | 发件箱发请求前落盘，24 小时去重、7 天保留、每账号 50 条，损坏隔离（`MessageOutboxStore.swift:15-35,384-397`）；阅读锚点按会话持久化（回归用例 16）。 | — |
| S4 状态恢复 | 已满足 | 离线冷启动同步进入认证中（回归用例 11）；`HCStateCache` 保存工作区、会话、Agent、自动化、工作项。 | — |
| S5 焦点管理 | 部分满足 | 无自动守卫；未发现恢复路径主动收起键盘。 | — |
| S6 任务恢复延迟 | 部分满足 | resume 打断退避并把间隔重置为 1 s（`Kit/HappyClawWebSocket.swift:250-255,307-316`），网络恢复 drain 发件箱（`AppStore+WebSocketAndDemo.swift:114-118`）。但 `resync` 不刷新会话列表和工作区（`AppResumeController.swift:272-339`），后台很久回来列表是旧的，直到下次手动刷新。 | P1 |

### #53 根因

`ChatFeatureView.swift:352-354` 给滚动面设了 `.defaultScrollAnchor(.bottom, for: .initialOffset)`。滚动面挂载或重建时（`:1196-1229`），
SwiftUI 先按这个初始偏移把第一帧放在底部；有阅读锚点时，`settleToRememberedAnchor`（`:1394-1450`）在 `onAppear` 之后才第一次 `scrollTo`，
随后 `Task.yield()`、再 sleep 80 ms 再 `scrollTo`、再按 tick 轮询最多 12 次（首个 250 ms，之后每 160 ms，`Core/ChatScrollPolicy.swift:9-30`）。
因此用户看到的是「底部一帧 → 跳到锚点 → 可能再微调」。轮询本身是在补 `LazyVStack` 对未测量行的高度估计误差。

修复方向（#84 的 `initial` / `restoreAnchor` 意图）：有锚点时首帧就以锚点为初始位置（例如有锚点时不设 `.initialOffset` 的底部锚点，改用
`scrollPosition(id:anchor:)` 在首次布局前给定目标），落位完成前隐藏消息列表（不透明度 0，最多一帧预算）而不是让用户看到跳动；
轮询改为基于几何变化的事件，不用 sleep。

## 四、同步与数据层

| 编号 | 判定 | 现状与证据 | 优先级 |
|---|---|---|---|
| D1 本地优先 | 部分满足 | View 读 Store 快照；没有统一的本地真相源（#113 未做），缓存分散在 `HCStateCache` 和各 Store。 | — |
| D2 离线优先 | 已满足 | 401 以外的错误保留缓存和凭据（`AppStore+WebSocketAndDemo.swift:81-103`，回归用例 9、11）。 | — |
| D3 幂等 | 已满足 | `clientMessageId` 发请求前持久化，重放沿用（`MessageOutboxStore.swift:15-35`）。 | — |
| D4 竞态 | 部分满足 | 会话内容加载按 `sessionContentLoadsInFlight` 去重（`AppStore+WorkspacesAndChat.swift:558-600`），suspend 取消在途（`AppResumeController.swift:106-119`），回归用例 8、12、13。streamId 纪元（#120）未做。 | — |
| D5 最终一致 | 部分满足 | 并集合并、服务端为准（`reconcileLatestMessagesPage`）。恢复时同一会话可能被拉两次，见 P0-4。 | — |
| D6 有限状态机 | 部分满足 | `ReconnectPlan`（`Core/ReconnectPlan.swift:120-150`）、`HCChatScrollPolicy`、`SessionFeedLoadState` 是纯函数状态机；`PendingOutgoingMessage` 仍是 `isSending` / `isWaitingAutoRetry` / `error` 多个布尔组合。 | P2 |
| D7 单一写者 | **违反** | `scenePhase` 观察者 4 处：`Apps/Shared/HappyClawSceneView.swift:27,80`、`ChatFeatureView.swift:15`、`F/Services/AppLockCoordinator.swift:455`。`reconnectChat()` 直接调 `wsClient.resume()`，绕过 `ReconnectPlan`（`AppStore+WebSocketAndDemo.swift:120-127`，调用方 `ChatFeatureView.swift:185`）。通知点击走 `performSystemRoute(.session)` → `loadSessionContent`（`F/State/AppStore.swift:1871-1885`），与前台 resync 各拉一次。见 P0-4。 | **P0** |
| D8 取消传播 | 部分满足 | `.task(id:)` 随会话切换取消；但 `Task.detached` 18 处，需逐个确认是否必要。 | P2 |
| D9 超时与退避抖动 | 部分满足 | 超时齐全：API request 20 s / resource 60 s（`Kit/HappyClawAPIClient.swift:42-43`），GET 20 s、写 30 s（`:902`），WebSocket 握手 20 s（`Kit/HappyClawWebSocket.swift:380`）。退避 1/2/4/8/16 s 无抖动（`HappyClawWebSocket.swift:458-469`），发件箱重试 1/3/8 s 无抖动（`F/State/AppStore.swift:679`）。 | P2 |

## 五、降级层

| 编号 | 判定 | 现状与证据 | 优先级 |
|---|---|---|---|
| G1 优雅降级 | 已满足 | hydrate 不支持时回退旧路径；未知枚举兜底（回归用例 15）。 | — |
| G2 渐进增强 | 已满足 | Liquid Glass、zoom 转场用 `#available` 包裹（`DS/MotionSystem.swift` 的 `hcGlassMorphID`）。 | — |
| G3 可观测性 | 部分满足 | Diagnostics（#129）已合入；`Logger(subsystem:` 只有 2 处，`os_signpost` 只有 `inspectorOpen`；`RenderProbe` 只探聊天行和 Markdown 块，不探 `ChatFeatureView` 和侧栏行；DEBUG `ResumeCountProbe`（`HappyClawSceneView.swift`）已有。 | P1 |

## 修复清单

### P0

**P0-1 流式合批写入整体被观察的字典，聊天视图和侧栏约 20 Hz 整体重算（M10、M2）**

- 证据：`HCSharedAppData.swift:38`（`reducerBySessionKey`）、`:91`（`pendingStreamDeltas` 未标 `@ObservationIgnored`）；
  `AppStore+WebSocketAndDemo.swift:698-730` 刷出；读取方 `AppStore.swift:853-856`（`activeReducer`）、`:863-871`（`isSessionRunning`）、
  `ChatFeatureView.swift:692-705`、`HappyClawRootView.swift:1443-1444`。
- 方案：按修订 1 条目 3.1 做 `LiveTurnModel`：每个会话一个 `@Observable` 对象，delta 只让它失效；`runningSessions` 改为只在开始和结束时
  变化的存储集合；`pendingStreamDeltas` 标 `@ObservationIgnored`。刷出间隔从 `Task.sleep(50ms)` 改为按显示帧对齐。
- 守卫：给 `ChatFeatureView` 和侧栏行加 `RenderProbe`，在 `ChatRenderBudgetTests` 里断言每 100 个 delta 聊天 body ≤2 次、侧栏 0 次。
- 归属：#91。

**P0-2 会话列表在 body 里计算，行不是值类型（M2）**

- 证据：`HappyClawRootView.swift:865-891`（`unifiedFeedItems` 计算属性：遍历、过滤、`UnifiedFeedOrdering.sorted`）；`:1187-1207`
  （`feedFrontierCut`、`paginatedFeedItems`、未加载数求和）；`:1234-1246`（每个工作区 `contains(where: \.isRunning)`）；
  `:1439-1454`（行是 `@ViewBuilder` 函数，读选中态、`isSessionRunning`、`HCRelativeTimeFormatter`（`DS/GlassComponents.swift:550-571`，每次解析 ISO 8601）、
  `InlineMarkdown.plainPreview`）；`:1315` 用 `withAnimation` 包住加载更多；`:1312-1340` 自动加载挂在最后一行。
  `F/Features/Sessions/SessionFeedModel.swift:14` 已实现但生产代码没有任何调用。
- 方案：接入 `SessionFeedModel`，筛选、排序、分页在模型里增量完成，加载更多只追加；行改为预计算的 `Equatable` 结构体（标题、预览、相对时间字符串、
  运行态都是值），行 body 不读 store、不解析日期；去掉包住列表的 `withAnimation`；倒数第 5 行触发自动加载，三态底部。
- 守卫：`testConversationFeedScrollPerformance` 真机超预算帧合计 <300 ms、>33 ms 帧 ≤2 个；侧栏行 `RenderProbe`。
- 归属：#92、#121。

**P0-3 回前台贴底时整块重建滚动面（M6、M11）**

- 证据：`ChatFeatureView.swift:616`（`.id(... #scrollSurfaceGeneration)`）；`:644-676` 回前台和解锁都走恢复；
  `Core/ChatScrollPolicy.swift:284-291`：只要进过后台且在贴底就返回 `.rebuildAtBottom`；`ChatFeatureView.swift:1236-1260` 执行重建。
  重建会丢掉 `LazyVStack` 的全部测量，重建那几帧可能空白或跳动（待测量）。
- 方案：改为先检测再修：贴底时只在视口确实越界（回归用例 17 的 `strandedPastEnd`）时重建，否则原地 `scrollTo` 底部；
  重建前保留旧内容快照直到新面完成首次布局。对应 #84 的 `foregroundRecover`、`recoverStranded` 意图。
- 守卫：修订 1 证据测试 `testBackToListAndReopenAfterLiveResumeKeepsContentVisible` 连续 10 次；新增回前台到首帧可见的 `os_signpost` 区间，预算 ≤300 ms。
- 归属：#84。

**P0-4 恢复入口不唯一，同一会话恢复时重复拉取（D7、D5）**

- 证据：
  - `scenePhase` 观察者 4 处（`HappyClawSceneView.swift:27,80`、`ChatFeatureView.swift:15`、`F/Services/AppLockCoordinator.swift:455`）。
  - `reconnectChat()` 绕过 `ReconnectPlan`（`AppStore+WebSocketAndDemo.swift:120-127`）。
  - 通知点击 `AppStore.swift:1871-1885` → `selectSession` → `loadSessionContent`，与前台 `resync`（`AppResumeController.swift:272-339`）各拉一次消息，
    违反「每个数据域最多 1 次 REST」。
  - 每次切会话 `force: true` 拉工作项（`ChatFeatureView.swift:709-713`），消息数变化再拉一次（`:714-718`）。
- 方案：只有 App 根部观察 `scenePhase`，聊天视图订阅 SyncCoordinator 的阶段；重连按钮改为向 `ReconnectPlan` 发事件；
  通知深链只做路由，内容加载合并进同一次 resync（加载前查在途请求）；工作项拉取去掉 `force`，交给 WorkItemsStore 的缓存与失效。
- 守卫：`ResumeCountProbe` 断言一次前台往返每域 ≤1 次 REST；`check_architecture_guards.sh` 限制 `scenePhase` 观察者位置。
- 归属：#80、#109；工作项部分 #95。

### P1

| 项 | 证据 | 方案 | 归属 |
|---|---|---|---|
| 动画曲线硬编码，`HCMotion.quick` 不是弹簧（M3、M4） | 见 M3 行列出的 19 处；`DS/MotionSystem.swift:10-41` | 全部换成 `HCMotion` token；`quick` 改为短弹簧；CI 加禁止规则，以现有数量为基线只减不增 | 需新 issue（可挂 #114 之下） |
| 阅读锚点恢复靠 sleep 轮询，最长约 2 s，首帧先在底部（S2、#53） | `ChatFeatureView.swift:352-354,1394-1450`；`Core/ChatScrollPolicy.swift:9-30` | 见上文 #53 根因 | #84、#53 |
| 会话列表和工作区在回前台时不刷新（S6、D5） | `AppResumeController.swift:272-339` | resync 加会话列表域，按游标增量合并，遵守每域 1 次 | #80、#92 |
| 前插旧消息的锚定没有验证（S1） | `AppStore+WorkspacesAndChat.swift:746`；`ChatFeatureView.swift:245-282` | 实现 `prependOlder(anchorId)` 意图并加 UI 测试：前插后可见首行位移 ≤1 pt | #84 |
| 关键交互没有打点（M1、G3） | `HCInteractionTiming` 只有 `inspectorOpen`；`RenderProbe` 不探 `ChatFeatureView` 与侧栏行 | 加打开会话、发送、回前台首帧三个 signpost 区间；补两个 `RenderProbe` | 需新 issue（RenderProbe 部分归 #114） |

### P2

| 项 | 证据 | 归属 |
|---|---|---|
| 退避与重试无抖动（D9） | `Kit/HappyClawWebSocket.swift:458-469`；`F/State/AppStore.swift:679` | #81 |
| 写死字号 59 处，`dynamicTypeSize` 0 处（I14） | `rg '\.font\(\.system\(size:'` | 需新 issue |
| 小于 44 pt 的固定 frame 33 处待核对（I1） | Features 下 `frame(width:` / `height:` 20–39 | #103 |
| 两套触觉并存（I7） | 7 处 `.sensoryFeedback`，如 `ChatFeatureView.swift:643` | 需新 issue |
| 悬停意图缺失（I11） | 全仓 `onHover` / `hoverEffect` 共 2 处 | #103 |
| 键盘状态靠通知自维护（I13） | `ChatFeatureView.swift:737-742` | #84 |
| 发送状态是布尔组合而非枚举（D6） | `F/State/PendingOutgoingMessage.swift:24-40` | #91 |
| `Task.detached` 18 处待确认（D8） | — | #82 |
| 回弹不接手势末速度（M5） | `ChatComponents.swift:377-440` | #84 |
