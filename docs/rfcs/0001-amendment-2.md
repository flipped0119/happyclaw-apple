# RFC-0001 修订 2：聊天列表引擎、多窗口双层作用域、本地优先观察粒度与 4 阶段重构路线

- **状态**：Draft（阶段 0 架构拍板，待批准后启动阶段 1）
- **修订对象**：[RFC-0001](0001-architecture-reset.md)、[修订 1](0001-amendment-1.md)（与前文冲突处以本修订为准）
- **输入**：
  - 已闭环基础设施 PR `#122–#137`（`#122`、`#123`、`#124`、`#125`、`#126`、`#129`、`#130`、`#131`、`#133`、`#135`、`#137`）
  - PR `#136` 定位的 iPad 越界占位坐标与重建循环根因（已按彻底重构决策关闭）
  - [体验与可靠性原则](../dev/experience-principles.md) 与 [2026-12-08 差距审计](../dev/experience-principles-audit-2026-12-08.md)（4 个 P0）
  - 大型 iOS / iPadOS / macOS 客户端公开架构对标（§2）
- **基线**：`main @ b15fa48`（最低部署目标：iOS 26.0 / iPadOS 26.0 / macOS 26.0，Swift 6 严格并发，120 Hz 高刷）
- **日期**：2026-12-08

---

## 1. 背景、基线与为什么需要修订 2

### 1.1 已闭环底座与现状计数

修订 1 规划的前置基础设施已大部分合入 `main @ b15fa48`：

| PR | 对应 Issue | 已落地内容 |
| --- | --- | --- |
| `#122` | `#121` L1 | 共享 `SessionFeedModel` 分页与首屏填满逻辑（尚未接入主视图） |
| `#123` | `#115` 5.6 | 删除 `NSAllowsArbitraryLoads`，新增 `ServerURLPolicy` |
| `#124` | `#109`（N1） | `ReconnectPlan`、`AppPhaseAggregator`、`AppResumeController` 统一 resume 调度 |
| `#125` | CI v2 | 20 条回归用例目录、PR 证据模板、gitleaks 扫描 |
| `#126`、`#130` | `#114` 部分 | 封闭 Markdown 块缓存、`Equatable` 消息行、仅 DEBUG 编译的 `RenderProbe` |
| `#129` | `#85`（W6） | 拆分 `HappyClawDiagnostics`，`HappyClawDesignTokens` 脱离 Core |
| `#131` | 体验原则 | `experience-principles.md` 硬预算 + 差距审计（定位 P0-1 至 P0-4） |
| `#133` | `#110`（N2） | `HappyClawSession` 纯领域 target、`FeatureRouter`、导入守卫与 `ci/state-owners.txt` |
| `#135` | `#113` 基础设施 | 按账号 SQLite `LocalStore`（GRDB `7.12.1`，WAL `DatabasePool`，`LocalStoreReader` / `LocalStoreWriter` 读写分离，按 `session_key` 区域观察） |
| `#137` | `#86`（W7） | 服务端契约 fixtures、能力声明、宽松解码、`StreamSteps` outcome/facts |

精确基线（`bash ci/check_architecture_guards.sh --print` @ `b15fa48`）：

| 指标 | 修订 1（@ `5ad0801`） | 现值（@ `b15fa48`） | 阶段 3 终态目标 |
| --- | ---: | ---: | ---: |
| `appstore_lines`（`AppStore*.swift` 总行数） | 8,821 | 8,672 | **0** |
| `is_demo_mode`（生产源码出现次数） | 124 | 124 | **0**（阶段 1 归零） |
| `is_current_generation(`（生产源码调用） | 255 | 254 | **0** |
| `view_api_client` | 0 | 0 | **0** |
| `test_sleep_calls`（单测 sleep 调用） | — | 40 | **0** |
| 超 800 行热文件（UI 侧） | 4 个 | `ChatComponents` 3,123 / `ChatFeatureView` 2,256 / `HappyClawRootView` 2,155 / `MacTelegramShellView` 1,224 | **全部 ≤ 800 行** |
| `#if os(` 指令总数 | — | 154（其中 `Features/Chat` 占 59） | 仅留在 `Apps/`、`Shell/`、`DesignSystem/` 与平台适配器 |

### 1.2 触发修订 2 的三个直接证据

1. **SwiftUI `LazyVStack` 在长聊天流中已触及框架天花板（PR `#136` + `#53`）。**
   PR `#136` 在 iPadOS 27.2 模拟器上 100% 复现并定位到一条底层框架缺陷：从后台经 App Lock 解锁回到 404 条长对话后，SwiftUI `LazyVStack` 的 `onGeometryChange` 在同一批次末尾上报超出 `contentHeight`（`33568`）的未就位占位坐标（`35624.25...35685.75`），叠加旧滚动表面的滞后回调误清零 `consecutiveRebuilds`，导致连续 3 次重建滚动视图（耗时约 5.8 s）并在 XCUITest 判定 `isHittable` 时触发 `kAXErrorInvalidUIElement`。同时 `#53` 证实 `.defaultScrollAnchor(.bottom, for: .initialOffset)` + 最多 12 轮 `Task.sleep` 轮询导致恢复阅读位置必然首帧闪底。继续在 2,256 行的旧 `ChatFeatureView` 上给 `LazyVStack` 与 `scrollSurfaceGeneration` 打补丁，边际收益已经归零。
2. **四个 P0 体验缺陷全部指向「状态粒度」与「多窗口边界」（差距审计 `#131`）。**
   - **P0-1**：流式合批每 50 ms 写入整体被观察字典 `HCSharedAppData.reducerBySessionKey`，驱动聊天视图与侧栏按约 20 Hz 整体重算。
   - **P0-2**：`HappyClawRootView` 与 `MacTelegramShellView` 在 `body` 内全量排序、分页、解析 ISO 8601 日期并做 Markdown 纯文本化；`SessionFeedModel` 已落地却未接入。
   - **P0-3**：回前台贴底时无条件递增 `scrollSurfaceGeneration` 整块重建滚动面，丢弃全部测量并产生空白/跳动帧。
   - **P0-4**：`scenePhase` 观察点 4 处，通知深链、`reconnectChat()`、切会话 `force: true` 各自触发二次拉取；同时 `HappyClawSceneView` 靠 `sharedStore.makeWindowStore()` 克隆整个 `AppStore`，账号态与窗口态彻底混缠。
3. **修订 1 的 9 车次表已过碎，产生大量胶水成本。**
   底座（`#110`、`#113` 基础设施、`#86`、`#85`、`#109`）已经合入，剩余工作本质上高度内聚为「账号内核与单写者接线」「聊天与会话体验重建」「剩余领域与退场」三波，继续拆成车次 3–9 只会让胶水层反复重写。

---

## 2. 大型 iOS / iPadOS / macOS App 架构深度对标

以下结论均来自公开工程文档与开源仓库源码，逐条对照 HappyClaw（iOS 26 / macOS 26、一人 + AI 代理维护、120 Hz 预算 ≤ 8.33 ms/帧）给出取舍判断。

### 2.1 聊天消息列表引擎对标

| 参考对象 | 真实工程做法 | 关键教训 / 适用性判断 |
| --- | --- | --- |
| **Element X iOS** (`element-hq/element-x-ios`) | 全 SwiftUI 重写项目，但 `CHANGES.md` 记录了明确演进轨迹：`#330`（滚动性能）→ `#332`（`LazyVStack` 改为 `VStack`）→ `#349`（彻底重写为 `UITableView` 解决滚动故障）；Matrix 生态 macOS 客户端亦在 *This Week in Matrix*（2026-05）记录因回翻分页与行高缓存从 SwiftUI `LazyVStack` 迁向 AppKit `NSTableView` | **高度印证**。即使是全新 SwiftUI 聊天客户端，只要涉及长历史回翻、动态行高与精确视口锚定，纯 `LazyVStack` 最终仍需退回 UIKit/AppKit 列表底盘。 |
| **Signal iOS** (`signalapp/Signal-iOS`) | `ConversationViewController` + `ConversationCollectionView` + 自定义 `ConversationViewLayout`，由 `CVLoadCoordinator` 从 GRDB/SQLCipher 异步加载并投影为不可变渲染项 | **核心参考**。证明「GRDB 后台投影 + 自定义 `UICollectionViewLayout`」是复杂长对话与动态气泡的稳态解。 |
| **Telegram iOS** (`Telegram-iOS`) | 裁剪保留约 35% 的 `AsyncDisplayKit`（`ASDisplayNode` / `ASScrollNode`）+ Swift 自研 `Display/ListView` 与 `ChatHistoryListNode` 手工排版，绕过 `UICollectionView` 与 SwiftUI | **不照搬引擎，只借设计思想**。手工异步排版栈维护成本极高，且与 iOS 26 SwiftUI DesignSystem / Liquid Glass 割裂；仅借鉴其「枚举滚动意图」与「账号作用域整体销毁」。 |
| **Apple UIKit + SwiftUI 互操作**（WWDC22 / Apple *Building high-performance lists and collection views*） | `UICollectionView` + `UICollectionViewDiffableDataSource` + `UIHostingConfiguration`（iOS 16+）承载 SwiftUI 单元格；用 `reconfigureItems` 原地刷新替代 `reloadItems`（不触发 `prepareForReuse`）；开启 `selfSizingInvalidation` 自动重算动态行高 | **直接采纳**。兼得 UIKit 的权威 `contentOffset` / 布局事务控制与 SwiftUI 的气泡组件复用；需严格处理 cell 复用时的 SwiftUI identity 与异步任务取消。 |
| **开源聊天容器对照**（`ekazaev/ChatLayout`、`FluidGroup/swiftui-messaging-ui`、`danielraffel/ChatViewportKit`） | `ChatLayout` 用自定义 `UICollectionViewLayout` 解决 `UIScrollView` 默认顶锚问题（并在 iOS 18 后放弃 supplementary views，统一用 cell）；`swiftui-messaging-ui`（iOS 17+/Swift 6）用 `UICollectionView` 桥接实现零跳动 prepend 与键盘 inset；`ChatViewportKit` 实证纯 SwiftUI 后端仍须靠 `UIScrollView` 桥接补 offset 与“快照遮罩+探测对齐”才能模拟 `scrollTo` | **直接指导实现细节**：自研单列轻量 `ChatCollectionLayout`（全 cell，不用 supplementary views），彻底放弃纯 SwiftUI 探测/sleep 补丁。 |
| **Discord / Slack 工程实践** | Discord 移动端长期将高频聊天列表下沉到原生列表层；Slack 工程团队（*Unified Cross-Platform Performance Metrics*）将启动、切会话延迟、帧率纳入跨端统一硬指标 | 确立「高频消息面走原生底盘、体验指标跨端数字化考核」的底线。 |

### 2.2 多窗口与双层作用域对标

| 参考对象 | 真实工程做法 | 对 HappyClaw 的直接启示 |
| --- | --- | --- |
| **Apple WWDC19 (212) & WWDC22 (10054 / 10058)** | 明确拆分进程级数据模型与 `UISceneSession` / `WindowGroup` 级场景状态；使用 `NavigationSplitView` + `horizontalSizeClass` 在 iPad regular（分栏）与 compact（Slide Over / 窄分屏）间无损切换 | 立刻废除 `sharedStore.makeWindowStore()` 克隆 `AppStore` 的反模式；建立独立的 `SceneSession` 与进程级 `SceneRegistry`。 |
| **IceCubesApp** (`Dimillian/IceCubesApp`) | 模块化 SwiftPM 包拆分；`@Observable` 经 `Environment` 注入 `CurrentAccount` / `Router` / `Theme`；本地 SQLite 缓存 + 阅读位置持久化 + iCloud 草稿同步；覆盖 iOS / iPadOS / macOS | 验证了「薄 SwiftPM 分层 + `@Observable` + 本地缓存 + `.id(session.id)` 重建」在不引入 TCA 的前提下足以支撑多端应用。 |
| **Signal iOS** (`AppContext` + `DependenciesBridge`) | 通过 `AppContext` 严格隔离主 App 与扩展（NSE / Share Extension）的生命周期与依赖范围 | 与修订 1 §5.4 一致：扩展不接入 `HappyClawSession` 与 SQLite，防止挂起态持有 App Group 文件锁触发 `0xdead10cc`。 |

### 2.3 本地优先单写者与观察粒度对标

| 参考对象 | 真实工程做法 | 对 HappyClaw 的直接启示 |
| --- | --- | --- |
| **Linear Sync Engine**（Tuomas Artman / Convex *An Object Sync Engine for Local-first Apps*） | 本地持久化对象存储 + 乐观写进队列（outbox）+ WebSocket 单调增量 delta 日志 + 服务端权威收敛；UI 只读本地投影 | 与 HappyClaw 已落地的 `LocalStore`（`#135`）+ `outbox` + `EventRouter`（`#111`）完全同构；关键是补上「读路径隔离」与「单写者唯一通道」。 |
| **Signal iOS (GRDB)** & **Element X (`matrix-rust-sdk`)** | SQLite 后台串行写、前端只读投影快照；流式/高频事件在边界节流合并，避免每次事件触发整树视图 diff | 证实只需让 `EventRouter` 写 SQLite（持久态）+ 按会话定向写 `LiveTurnModel`（瞬时流式态），即可把 20 Hz 全局重算压至 `0` 次侧栏求值。 |

---

## 3. 决定 1：聊天消息列表引擎（iOS / iPadOS 与 macOS）

### 3.1 采用的方案

1. **跨平台共享控制层（不重写已有纯策略）**
   - 在 `HappyClawFeatures`（依赖 `HappyClawCore` 已有 1,147 行 `HCChatScrollPolicy`）落地唯一的 `@MainActor @Observable` 状态机 `ChatScrollController`，注入 `Clock`，负责所有意图转换：
     - `initial`（首次进入贴底）
     - `restoreAnchor(id: String, offset: CGFloat)`（阅读位置首帧直达）
     - `followBottom`（贴底跟随新消息与流式增长）
     - `reading`（用户主动上滑浏览，锁定视口，只更新未读计数）
     - `jump(id: String)` / `searchJump(id: String)`（消息定位居中）
     - `prependOlder(anchorId: String)`（顶部加载历史消息保持锚点零位移）
     - `keyboardShown`（键盘动画期间贴底保持贴底、阅读中保持首行不动）
     - `foregroundRecover(followingBottom: Bool)`（回前台原地校验，**不再触发整块重建**）
     - `repinAfterMeasurement`（展开 trace / 图片加载引起单行高度变化后的定向修正）
   - 彻底废弃 `scrollSurfaceGeneration`、`.id("\(activeSessionKey)#\(scrollSurfaceGeneration)")` 整块重建机制与 View 内 13 处 `Task.sleep` 轮询（根治 `#136` 与 P0-3）。
   - 定义平台无关的视口协议 `ChatListViewportAdapter`，由各平台视图实现；`ChatFeatureView` 只做组合编排（拆分后 ≤ 500 行）。

2. **iOS / iPadOS 列表引擎：`ChatCollectionViewBridge`（`UICollectionView` + `UIHostingConfiguration` + 自研单列底锚 `ChatCollectionLayout`）**
   - **数据驱动**：`UICollectionViewDiffableDataSource<ChatSection, ChatRowID>`。
     - 历史已提交消息与发件箱消息使用稳定 `ChatRowID.message(stableId)`；发件箱乐观消息确认后沿用同一稳定 id（原则 `M6`）。内容变更（状态角标、trace 展开、失败提示）一律调用 `reconfigureItems` 原地刷新，不触发 `prepareForReuse`。
     - 流式输出中的活跃回复作为独立尾部项 `ChatRowID.liveTurn(sessionKey)`：其 cell 通过 `UIHostingConfiguration` **直接观察本会话的 `LiveTurnModel`**。流式 delta 到来时**不提交 DiffableDataSource snapshot**，仅由 cell 自身通过 `selfSizingInvalidation = .enabled`（按显示帧节流）原地增高，历史消息行求值次数严格为 `0`。
   - **布局底盘（自研单列 `ChatCollectionLayout: UICollectionViewLayout`，约 250–350 行）**：
     - 全量采用 cell（不使用 supplementary views，规避 iOS 18+ `UICollectionView` 补充视图布局抖动，参照 `ekazaev/ChatLayout` 经验）；维护 `[ChatRowID: CGFloat]` 实测行高缓存。
     - **五大硬场景机制**：
       1. **底部锚定 + `prependOlder` 零跳动**：在 `prepare(forCollectionViewUpdates:)` 识别顶部前插区间，在 `finalizeCollectionViewUpdates()` 前关闭隐式动画（`CATransaction.setDisableActions(true)`）同步补偿 `bounds.origin.y += insertedHeight`；当顶部上方未测量 cell 实测高度回写（`preferredLayoutAttributesFitting`）产生差值 `Δh` 时，在同一布局事务内通过 `invalidationContext.contentOffsetAdjustment.y += Δh` 原子补偿，保证视口首行位移 `≤ 1 pt`（原则 `S1`）。
       2. **恢复阅读位置首帧直达（彻底关闭 `#53`）**：`ChatCollectionLayout.prepare()` 在首次布局完成、首帧合成之前，直接读取 `ChatScrollController` 的初始意图（`restoreAnchor(id, offset)` 或 `initial` 底部），一次性计算出目标 `contentOffset` 并同步定位，**0 帧底部闪现，0 次 `Task.sleep` 轮询**（原则 `S2`）。
       3. **流式高频刷新单条气泡**：仅末尾 `LiveTurnCell` 随本会话 `LiveTurnModel` 刷新；封闭 Markdown 块沿用 `#126` 缓存与 `Equatable`；`followBottom` 态下 `LiveTurnCell` 增高量 `Δh` 直接在布局失效回调中同步递增 `contentOffset.y`（用户手指拖拽或减速期 `isDragging || isDecelerating` 严格禁止改写，满足原则 `I8`）。
       4. **后台返回 + App Lock 解锁零重建**：`UICollectionView` 持有权威 UIKit 几何，不存在 `LazyVStack` 上报 `35624 > 33568` 越界坐标的框架问题；App Lock 仅作为独立遮罩覆盖于窗口顶层，不卸载 `UICollectionView`；回前台由 `SyncCoordinator` 原地增量更新 DiffableDataSource，彻底消灭 `scrollSurfaceGeneration` 与 `#136` 循环重建（原则 `M6`、`M11`）。
       5. **键盘避让与复用卫生**：通过 `keyboardLayoutGuide` / 输入栏 `additionalSafeAreaInsets` 联动，键盘动画帧内若处于 `followBottom` 则同步贴底，处于 `reading` 则保持首行不动（原则 `I13`）；cell 在 `prepareForReuse()` 中取消异步图片/高亮任务，并以稳定 `ChatRowID` 绑定内容，杜绝复用闪旧图或错位动画。

3. **macOS 端适配策略（明确决策，不双倍过度设计）**
   - macOS 端**共用同一套 `ChatScrollController`、`ChatStore`、`LiveTurnModel`、`ChatRowSnapshot` 与 `ChatListViewportAdapter` 契约**。
   - **阶段 2 实施**：macOS 的 `ChatListViewportAdapter` 实现**保持轻量 SwiftUI `ScrollView` + `LazyVStack` + `ScrollPosition`（移除 `scrollSurfaceGeneration` 重建循环、移除 13 处 `Task.sleep`、移除 P0-1 字典观察）**。
   - **判断理由**：
     1. 实证问题集中在触屏端：PR `#136`（iPad AppLock 解锁越界占位坐标）、`#53`（触屏首帧跳底）、120 Hz 触屏惯性手势竞争与软键盘避让均不存在于 macOS；macOS 端的主要卡顿来源是 P0-1（20 Hz 全局重算）与 P0-2（`MacTelegramShellView` 在 `body` 重算会话列表），这两项在阶段 2 已被数据层彻底消除。
     2. 工程性价比：`NSCollectionView` / `NSTableView` + `NSHostingView` 需独立处理跨气泡鼠标划词选区、动态行高失效与 Trackpad 弹性，如果在阶段 2 与 iOS `UICollectionView` 同步双开两套原生列表引擎，交付风险与回归成本翻倍。
     3. 可演进性：由于 `ChatListViewportAdapter` 已完成平台抽象，若后续 macOS 真机压测在 500+ 条消息下出现 prepend 跳动 `> 1 pt` 或主线程帧耗时 `> 8.33 ms`，可单独开启一个小型 PR 将 `#if os(macOS)` 实现替换为 `NSScrollView` + `NSTableView`/`NSCollectionView`，业务层与状态机零改动。

### 3.2 明确拒绝的备选方案

| 备选方案 | 拒绝理由 |
| --- | --- |
| 继续在 iOS/iPadOS 使用纯 SwiftUI `ScrollView` + `LazyVStack` | 实证已在 iOS 26/27 上出现未测量行估算漂移、prepend 跳动、首帧闪底（`#53`）与 AppLock 解锁越界坐标（`#136`：`35624 > 33568`）；继续外挂补丁只会继续膨胀 `ChatScrollPolicy` 与重建逻辑。 |
| 180° 倒置 `ScrollView`（`.rotationEffect(.degrees(180))`） | 破坏系统文本选择方向、长按菜单、滚动条方向、VoiceOver 阅读顺序（违反 `I14`、`M7`）。 |
| 使用 `UITableView` 代替 `UICollectionView` | 无法通过自定义 `UICollectionViewLayout` 在同一布局事务内用 `invalidationContext.contentOffsetAdjustment` 精确原子补偿前插与动态行高变化。 |
| 引入 `AsyncDisplayKit` / `Texture` 或 MessageKit | 重型第三方渲染栈维护成本远超团队规模，且无法复用 SwiftUI `HappyClawDesignSystem` 与 iOS 26 Liquid Glass。 |
| 阶段 2 同步为 macOS 自研 `NSCollectionView` 引擎 | 收益不成比例（macOS 无 AppLock 越界坐标与软键盘问题），会拖慢核心重构节奏；保留 `ChatListViewportAdapter` 扩展口按实测数据决定是否升级。 |

### 3.3 验收门槛与回退策略

- **验收门槛（全部可自动化验证）**：
  1. 400 条长对话触发 `prependOlder` 前后，可见首行 id 不变且垂直位移 `≤ 1 pt`（UI 测试，原则 `S1`）。
  2. 恢复阅读位置首帧截图断言直接落在目标锚点，0 帧闪底，彻底关闭 `#53`（原则 `S2`）。
  3. 100 个流式 delta 期间，`ChatFeatureView` 外层 `body ≤ 2` 次，非活跃消息 cell `0` 次，侧栏 `0` 次（`RenderProbe` 单测，原则 `M10`）。
  4. iPad Pro 11-inch + App Lock 连续 10 次前后台往返：0 次滚动面重建、0 次 `isHittable` 失败、回前台到内容可见 `≤ 300 ms`（`os_signpost`，原则 `M6`/`M11`）。
  5. 120 Hz 快速 3 屏滑动：超预算帧合计 `< 300 ms`，`> 33 ms` 帧 `≤ 2` 个（`HappyClawScrollPerformanceUITests`，原则 `M2`）。
- **回退策略**：阶段 2 首个 TestFlight 版本保留只读降级开关 `hc.chat.legacySwiftUIList`（默认关闭，仅用于严重异常时紧急回切），阶段 3 启动前删除（遵守修订 1 D8）。

---

## 4. 决定 2：iPadOS / macOS 多窗口 —— `AccountSession` 与 `SceneSession` 双层作用域

修订并深化修订 1 §3：正式将修订 1 中的 `SceneModel` 定型为 **`SceneSession`**，并彻底移除 `HappyClawSceneView` 的 `sharedStore.makeWindowStore()` 反模式。

### 4.1 四层对象图

```mermaid
flowchart TB
  App["App 进程"] --> Env["AppEnvironment（进程级，无账号数据）<br/>主题/偏好、Keychain 访问器、NetworkMonitor、ServerURLPolicy"]
  Env --> Reg["SceneRegistry（活跃窗口表）<br/>sceneID → {phase, visibleSessionKey, lastActivatedAt}"]
  Env --> Cur["currentSession: AccountSession?（单进程同账号，所有窗口共享）"]

  Cur --> AS["AccountSession（账号级，登录创建 / close() 整体销毁）<br/>TaskScope、Transport（Live/DemoHub）、LocalStore、EventRouter、<br/>SyncCoordinator、Domain Stores、DraftStore（iCloud KVS）"]

  subgraph WinA["Window / Scene A（.id(session.id) 子树内）"]
    SSA["SceneSession A<br/>导航栈/分栏选中、horizontalSizeClass 投影、<br/>ChatScrollController A、Inspector、Sheet/Toast、AppLock 遮罩"]
  end
  subgraph WinB["Window / Scene B（.id(session.id) 子树内）"]
    SSB["SceneSession B<br/>独立选中会话、ChatScrollController B、独立 Inspector/焦点"]
  end

  AS -.只读投影 / 共享 LiveTurnModel.-> SSA & SSB
  SSA & SSB --唯一 scenePhase / 可见会话上报--> Reg
  Reg --聚合 AppPhase + 可见会话并集--> AS
```

### 4.2 精确状态归属表

| 状态项 | 归属层 | 持久载体 | 多窗口行为 / 销毁规则 |
| --- | --- | --- | --- |
| 主题、字号、触觉开关、已保存服务器列表、`ServerURLPolicy` | **App 级**（`AppEnvironment`） | UserDefaults / iCloud KVS | 跨窗口共享，登出保留 |
| Keychain 读写器、网络可达性、系统扩展快照发布器 | **App 级**（`AppEnvironment`） | Keychain / App Group 共享契约 | 进程级单例能力，无账号内存态 |
| 活跃窗口注册表（`sceneID`、`phase`、`visibleSessionKey`、`lastActivatedAt`） | **App 级**（`SceneRegistry`） | 纯内存 | 窗口关闭移出，用于聚合 `AppPhase` 与深链路由 |
| 认证凭据、连接状态（`restoring` / `live` / `locked`）、`TaskScope` | **`AccountSession`** | 内存（凭据由 Keychain 解出） | 所有窗口共享；`close()` 取消并等待全部任务后释放 |
| `HTTPTransport` / `EventTransport`（Live 或 `DemoHub`）、`SyncCoordinator`、`EventRouter` | **`AccountSession`** | 内存 + SQLite `meta`（`ws_cursor` / `ws_stream_id`） | 进程内唯一写者与唯一同步协调者 |
| 会话列表、历史消息、`coverage`、`outbox`、`read_anchors` | **`AccountSession`**（`LocalStore`） | `Application Support/.../state.sqlite` | 单写者写库，多窗口经 `LocalStoreReader` 共享投影 |
| 流式活跃回复 `LiveTurnModel`、发件箱在途态、`runningSessionKeys` | **`AccountSession`**（`ChatStoreRegistry`） | 纯内存（按 `sessionKey` 隔离） | 两窗口看同一会话共享实时流，互不触发其他会话刷新 |
| 会话草稿（含引用与待发附件元信息） | **`AccountSession`**（`DraftStore`） | 本地 + iCloud KVS（按账号命名空间） | 关窗重开、A→B→A 切回不丢失（延续修订 1 D5） |
| 锁状态判定（`isLocked`、宽限计时、`lastActiveAt`） | **`AccountSession` / 安全服务** | Keychain 锁状态项（`AfterFirstUnlockThisDeviceOnly`） | 进程级同步锁定/解锁，但**不触发 `SyncCoordinator.resume()`** |
| 窗口选中的 `selectedWorkspaceJid` / `selectedSessionKey` / `selectedTab` | **`SceneSession`** | 内存（最近激活的写入 `meta.last_selected_session_key` 作冷启动恢复） | 窗口 A、B 独立选择不同会话互不干扰 |
| 导航路径 `compactPath`、`splitVisibility`、`preferredCompactColumn` | **`SceneSession`** | 纯内存 | `horizontalSizeClass` 变化时以单一 `selectedSessionKey` 投影到 SplitView 或 Stack |
| 聊天滚动控制器 `ChatScrollController`（滚动意图、未读横幅、距底状态） | **`SceneSession`** | 纯内存（阅读锚点写回 `AccountSession.LocalStore`） | 两窗口打开同一会话时各自独立滚动，互不抢位置 |
| Inspector 开关与 tab、输入框焦点、Sheet / Alert / Toast 队列、附件选择器 | **`SceneSession`** | 纯内存 | 仅影响当前窗口，账号切换随 `.id(session.id)` 自动销毁 |
| App Lock 全屏隐私遮罩视图状态 | **`SceneSession`**（视图表现） | 纯内存 | 每个窗口（含 macOS `Settings` 窗口）各自覆盖，锁定时遮挡一切内容 |
| 左滑引用偏移（`@GestureState`）、按钮按压态、Hover 延迟计时器 | **View 本地** | `@GestureState` / `@State` | 手势取消或视图卸载自动复位（原则 `I5`/`I6`） |

### 4.3 四个多窗口硬场景规则

1. **多窗口并开不同会话 / 同一会话**：窗口 A 看会话 1、窗口 B 看会话 2，两者 `SceneSession` 各自向 `SceneRegistry` 登记可见会话，`SyncCoordinator` 始终对并集 `{1, 2}` 做 resync；若双窗同看会话 1，内容由 `LocalStoreReader.observeMessages(sessionKey:)` + 共享 `LiveTurnModel` 自动同步，滚动状态各自归属 `SceneSession` A/B。
2. **iPad Regular（`NavigationSplitView`）↔ Compact（Slide Over / 窄分屏 `NavigationStack`）动态切换**：
   - `SceneSession` 只维护一份权威选中态（`selectedSessionKey: String?` 与 `activeDestination`）。
   - `horizontalSizeClass` 切换时仅切换容器外壳，不更换 `ChatStore` 与 `ChatScrollController` 实例，不丢失草稿与滚动位置。
   - UI 测试一律依据真实布局结构（是否存在 SplitView 侧栏）而非 `UIDevice.userInterfaceIdiom` 判断分支（吸收 PR `#136` 审查意见）。
3. **`scenePhase` 唯一聚合**：全仓只有 `Apps/Shared/HappyClawSceneView.swift` 一处监听 `@Environment(\.scenePhase)` 并上报 `SceneRegistry`。聚合规则：任一窗口 `active` 即 App `active`；所有窗口都进入 `background` 才执行 `suspend()`；仅当从全体 `background` 回到首个 `active` 才触发 `resume()`；`inactive → active`（下拉通知中心、Face ID 弹窗、多任务手势取消）一律不触发同步。
4. **App Lock 与通知 / App Intents 深链落点**：
   - 锁定期间后台同步照常，解锁是纯 UI 遮罩解除，触发 **0 次 REST**。
   - 通知点击、Spotlight、App Intents 与 macOS `MenuBarExtra` 路由一律经 `SceneRegistry.resolveTargetScene(for: sessionKey)` 按固定优先级落窗：**① 已打开该会话的活跃窗口 → ② `lastActivatedAt` 最新的 `active` 主窗口 → ③ 挂起路由等待下次主窗口激活**。路由只更新目标窗口的 `SceneSession`，**禁止直接调用 `loadSessionContent` 绕过 `SyncCoordinator`**（彻底消灭 P0-4 重复拉取）。

### 4.4 明确拒绝的备选方案与回退策略

- **拒绝方案 A：保留 `sharedStore.makeWindowStore()` 克隆 `AppStore`**。原因：235 个成员跨共享/窗口两份对象转发，既无法根除状态泄漏，又阻碍 `AppStore` 删除。
- **拒绝方案 B：每窗口登录不同账号（多 `AccountSession` 并存）**。原因：通知路由、APNs token、Share Extension、Keychain 与资源占用复杂度成倍上升；继续坚持修订 1 D3「一进程一账号」。
- **验收门槛**：iPad 双窗分别操作不同会话 0 串态；登出再登录两窗同步切换且旧账号存活 Task = `0`；iPad SplitView ↔ Slide Over 连续切换 5 次不丢草稿/滚动位置/0 多余 REST；`ResumeCountProbe` 验证通知点击 + 回前台每域 REST `≤ 1` 次。
- **回退策略**：阶段 1 在 `HappyClawSceneView` 内单点切换 `AppEnvironment` + `SceneSession` 入口；迁移完成前旧窗口路由可通过阶段 1 集成前分支直接回退。

---

## 5. 决定 3：本地优先单写者数据流与观察粒度

基于已合入的 `Packages/HappyClawSession`（PR `#135`，GRDB `7.12.1` WAL `DatabasePool`），建立严格的 CQRS 读写分离契约，彻底根除 P0-1（20 Hz 全局重算）与 P0-2（列表 `body` 全量计算）。

### 5.1 写路径与读路径契约

```mermaid
flowchart LR
  WS["EventTransport (WS)"] --> ER["EventRouter（唯一写者）"]
  REST["HTTPTransport (REST / Resync)"] --> ER
  UIAct["用户写操作（发消息/置顶/锚点）"] --> ER

  ER -- "delta / tool_progress（按帧/≤50ms 合批，不落盘）" --> LTM["LiveTurnModel（按 sessionKey 独立 @Observable）"]
  ER -- "new_message / 终态 / sessions / outbox / cursor（后台单事务）" --> LSW["LocalStoreWriter (SQLite WAL)"]

  LSW --> DB[("state.sqlite<br/>每账号独立，Application Support")]
  DB -- "LocalStoreReader.observeMessages(sessionKey:) 区域隔离" --> CS["ChatStore（不可变消息快照 + 叠加 LiveTurnModel）"]
  DB -- "LocalStoreReader.observeSessions()" --> SS["SessionsStore → SessionFeedModel（预计算 Equatable 行）"]

  LTM --> CS
  CS --> ChatUI["iOS: UICollectionView / macOS: ChatListSurface"]
  SS --> ListUI["三端共享会话列表（侧栏 0 次流式求值）"]
```

核心规则：

1. **单写者与事务原子性**：
   - `LocalStoreWriter` 只由 `HappyClawSession` 内部 `EventRouter` 持有；CI 守卫已拦截 Feature / Shell / Extension 任何对 `LocalStoreWriter` / `DatabaseWriter` 的引用。
   - 持久事件（`new_message`、终态 `run_finished` / `run_error`、REST 分页/resync、`sessions`、`coverage`、`outbox`、`read_anchors`）全部在 GRDB 后台串行写队列经 `commitEventBatch` 与 `meta.ws_cursor` / `ws_stream_id` 同事务提交；**主线程 0 次 SQLite 写**。
   - 硬依赖服务端 N4a（`#120`）：`ws_resume_ack` 携带 `streamId`；`EventRouter` 严格执行三分类（`seq <= cursor` 丢弃 / `seq == cursor + 1` 应用并推进 / `gap` 或 `streamId` 不符则缓冲实时帧 → 有预算 REST 补拉写库 → 按 `server_message_id` 唯一约束去重回放缓冲）。
2. **流式态隔离（消灭 P0-1）**：
   - 废除整体被观察字典 `HCSharedAppData.reducerBySessionKey` 与未标 `@ObservationIgnored` 的 `pendingStreamDeltas`。
   - `ChatStoreRegistry` 为每个会话维护独立 `@Observable` 对象 `LiveTurnModel`；`EventRouter` 按显示帧（上限 50 ms）合批后仅定向写入该会话的 `LiveTurnModel`。
   - 侧栏与菜单栏只观察 `SessionsStore.runningSessionKeys: Set<String>`（仅在回合开始/结束时变更，**绝不读取 `LiveTurnModel` 内部文本**）。
   - 终态到达前强制 flush，待 SQLite 事务提交成功后原子清理 `LiveTurnModel` 活跃态，避免流式气泡与持久化消息并存闪烁或短暂消失（覆盖回归用例 14）。
3. **预计算只读投影（消灭 P0-2）**：
   - `SessionsStore` 订阅 `LocalStoreReader.observeSessions()`，在模型层通过已合入的 `SessionFeedModel` 预计算不可变 `Equatable` 结构体 `SessionRowSnapshot`（标题、纯文本摘要、已格式化的相对时间字符串、置顶状态、工作区标识、分组头），并随分钟边界轻量刷新相对时间。
   - 侧栏行 `body` 禁止读 Store、禁止排序分页、禁止解析 ISO 8601、禁止做 Markdown 纯文本化；去掉包住列表加载更多的 `withAnimation`，倒数第 5 行自动续拉。
4. **读观测原语收敛（调整修订 1 D7）**：
   - 修订 1 D7 曾选用 `GRDBQuery`（`@Query`）。经架构复审，iOS/iPadOS 聊天列表改用 `UICollectionViewDiffableDataSource`，而 PR `#135` 已在 `LocalStoreReader` 中实现了按 `session_key` 区域隔离的 `AsyncValueObservation`（`observeMessages` / `observeSessions` / `observeOutbox` / `observeReadAnchor`）。
   - **本修订建议调整 D7（待拍板项 D10）**：统一以 `LocalStoreReader` 的 `AsyncValueObservation` 作为唯一只读观测原语，由 `ChatStore` / `SessionsStore` 消费并输出不可变快照，**不再引入额外的 `GRDBQuery` 第三方依赖**，保持 UIKit/SwiftUI/macOS 三侧读路径完全一致且无 View 层数据库耦合。
5. **Stale-while-revalidate 零白屏保证（原则 `M11`、`D1`、`D2`）**：
   - 冷启动同步创建 `AccountSession(state: .restoring)`，首帧从 SQLite 读取上次会话列表与当前会话尾页（冷启动首屏 `≤ 1 s`，零次 `.id` 重挂）。
   - 切后台回来保留全部当前 SQLite 投影，resync 写入数据库后经 `ValueObservation` 增量更新；网络错误或超时只展示状态横幅，**绝不清空已显示内容**（仅 `signOut` 与 `401` 可清理敏感视图）。

### 5.2 明确拒绝的备选方案与回退策略

- **拒绝方案 A：保留 `HCSharedAppData` 大字典仅做局部节流**。原因：只要字典本身是单个 `@Observable` 属性，任何后台会话的 delta 都会广播给所有读取该字典的视图，无法达成「侧栏 0 次求值」。
- **拒绝方案 B：流式 delta 逐 token 写入 SQLite**。原因：造成 SQLite 写放大与主/后台队列竞争，违背修订 1 D4，且断线后权威结果来自服务端。
- **拒绝方案 C：SwiftUI View 直接 `@Query` 叠加 Store 缓存**。原因：制造双份真相源，且无法直接服务 `UICollectionViewDiffableDataSource`。
- **验收门槛**：`ChatRenderBudgetTests` + 侧栏 `RenderProbe`（100 delta 聊天外层 `≤ 2`、侧栏 `0`、非当前会话 `0`）；`testConversationFeedScrollPerformance`（超预算帧 `< 300 ms`、`> 33 ms` 帧 `≤ 2`）；`EventRouter` 单测覆盖三分类、streamId 变更、gap 缓冲去重与事务回滚；离线冷启动直出缓存且回前台空白帧 `= 0`。
- **回退策略**：阶段 1 接线首个 TestFlight 版本保留 `HCStateCache` 旧 blob 一次导入与失败回退，并保留 outbox 双写一个版本（阶段 3 删除，延续修订 1 §12）。

---

## 6. 模块化边界与架构守卫收紧计划

### 6.1 目标模块边界

延续修订 1 §2 的包拓扑，按阶段演进并由 `ci/check_architecture_guards.sh` 强制执行：

| Target | 允许依赖 | 明确禁止 |
| --- | --- | --- |
| `HappyClawKit` | Foundation、Security、CryptoKit、Network | UI 框架、ASR、诊断、GRDB |
| `HappyClawCore` | Foundation、CryptoKit、CoreGraphics、`HappyClawKit` | UI 框架、GRDB |
| `HappyClawDiagnostics` | Foundation、MetricKit、`HappyClawKit` | UI 框架 |
| `HappyClawDesignTokens` | Foundation | 业务包与 UI 框架 |
| `HappyClawDesignSystem` | SwiftUI、UIKit/AppKit、CoreGraphics、`HappyClawCore`、`HappyClawDesignTokens` | `HappyClawSession`、`HappyClawDemo` |
| `HappyClawSession` | Foundation、CryptoKit、Observation、`HappyClawKit`、`HappyClawCore`、GRDB | SwiftUI、UIKit、AppKit、DesignSystem、`HappyClawDemo`、任何 `#if os(`、App Group 容器 |
| `HappyClawDemo`（阶段 1 新建） | Foundation、`HappyClawKit`、`HappyClawCore` | UI 框架、GRDB；不链接入 Widgets / Share Extension |
| `HappyClawVoice`（阶段 3 拆出） | Foundation、AVFoundation、Speech、`HappyClawKit` | `HappyClawSession`（仅 `ChatFeature` 可 import） |
| Feature targets / `HappyClawFeatures` | `HappyClawSession` 只读面（`LocalStoreReader`）、DesignSystem | `LocalStoreWriter` / `DatabaseWriter`、GRDB、`HappyClawDemo`、兄弟 Feature 互相 import（跨 Feature 走 `FeatureRouter`） |
| `Apps/iOS`、`Apps/macOS` | 对应 Shell、`HappyClawDiagnostics`、`HappyClawDemo`（注入用） | 业务逻辑下沉至 App 入口 |
| `Apps/ShareExtension`、`Apps/Widgets` | `HappyClawKit`、`HappyClawCore`、DesignSystem/Tokens | `HappyClawSession`、GRDB、本地数据库 |

### 6.2 分阶段守卫收紧表

将 [体验与可靠性原则](../dev/experience-principles.md) 中「待建」守卫按阶段装入 `ci/check_architecture_guards.sh` 与 `ci/check_engineering_guards.sh`：

| 阶段 | 新增 / 收紧的自动化门禁 | 对应体验原则 |
| --- | --- | --- |
| **阶段 1** | 1. `@Environment(\.scenePhase)` 同步入口仅允许出现在 `Apps/Shared/HappyClawSceneView.swift`（计数 = 1）；<br/>2. 禁止生产代码出现 `static weak var store`（`HappyClawIntents.swift` 迁移后开启）；<br/>3. `metric is_demo_mode` 归零；<br/>4. 新增 `metric task_detached_calls` 基线只降不升；<br/>5. `ResumeCountProbe` 断言回前台每域 REST `≤ 1`、AppLock 解锁 `= 0` | `D7`、`D8`、`M11`、`S6` |
| **阶段 2** | 1. 禁止新增 `scrollSurfaceGeneration` 与 `.id("\(…#…)")` 滚动面整块重建；<br/>2. 禁止 `Sources/` 新增硬编码动画曲线（`.easeOut(duration:` / `.easeInOut(duration:` / 非 `HCMotion` 的 `.spring(`），基线归零；<br/>3. 禁止新增 `.sensoryFeedback(` 与 `Haptics.swift` 外的 `UI*FeedbackGenerator`；<br/>4. `ChatRenderBudgetTests` 纳入聊天外层 + 侧栏行 `RenderProbe` 断言；<br/>5. 新增 `prependOlder ≤ 1 pt` 与 `#53` 首帧锚点截图 UI 测试；<br/>6. `HCInteractionTiming` 补齐打开会话、发送、回前台首帧 3 个 `os_signpost` 区间 | `M1`、`M2`、`M3`、`M6`、`M10`、`S1`、`S2`、`I7`、`G3` |
| **阶段 3** | 1. `metric appstore_lines == 0`、`metric is_current_generation == 0`、`metric test_sleep_calls == 0`；<br/>2. `ChatComponents`、`ChatFeatureView`、`HappyClawRootView`、`MacTelegramShellView` 全部移出超 800 行白名单；<br/>3. 禁止新增不带 `relativeTo:` 的 `.font(.system(size:`；<br/>4. `ci/run_ios_smoke_and_audit.sh` 接入 `XCUIApplication.performAccessibilityAudit`（覆盖 `.hitRegion` 与可访问性标签） | `I1`、`I14`、`D6`、`G3` |

---

## 7. 压缩后的 4 阶段重构路线（取代修订 1 的 9 车次表）

```mermaid
flowchart LR
  P0["阶段 0：对标与冻结<br/>RFC 修订 2 + 同步 Issue 树<br/>冻结旧 Chat / AppStore"]
  P1["阶段 1：账号内核与单写者数据流<br/>#81 #82 #111 #80 #113接线 #98 #115<br/>+ 新建 SceneSession 骨架<br/>→ TF-1"]
  P2["阶段 2：聊天引擎与会话列表重建<br/>#91 #84/#53(UICollectionView) #114<br/>#92/#121(SessionFeedModel)<br/>+ 新建动效/打点项<br/>→ TF-2"]
  P3["阶段 3：剩余领域、双壳收口与退场<br/>#93 #94 #95 #97 #99 #100 #101 #102<br/>#103(双壳+多窗口) #83(删 AppStore)<br/>→ TF-3 结项"]

  N4a["硬前提：#120 服务端 N4a<br/>ws_resume_ack + streamId"] ==> P1
  P0 --> P1 --> P2 --> P3
```

### 7.1 阶段总表、热文件所有权与发版门槛

并发纪律：**每阶段最多 3 条并行代码流（阶段 3 独立领域 Store 各自独占目录时除外）；任何热文件在单个阶段内只允许 1 个 owner**。每阶段全部 PR 合入 `main` 后，统一跑一次完整验证（Debug & Release `-O` 包单测 + iPhone / iPad UI 冒烟与日志审计 + macOS 构建）再发一个 TestFlight 版本。

| 阶段 | 目标与包含 Issue | 热文件所有权（防冲突分区） | 阶段验收 & TF 发版硬门禁 |
| --- | --- | --- | --- |
| **阶段 0**<br/>对标与冻结 | 本修订 2 获批；同步更新 GitHub Issue 树（§8）；冻结旧 `ChatFeatureView` 与 `AppStore`（除 P0 崩溃/无法登录外不再打补丁） | 仅 `docs/rfcs/` | 架构守卫、工程守卫、崩溃守卫、回归目录检查全绿；Draft PR 获批合并 |
| **阶段 1**<br/>账号内核 + 单写者数据流<br/>（发 **TF-1**） | **硬前提：`#120`（N4a 服务端上线）**<br/>- 流 A：`#81`（`HTTPTransport`/`EventTransport` + `HappyClawDemo`，清 `isDemoMode` + 退避抖动 D9）<br/>- 流 B：`#82`（`AppEnvironment` + `AccountSession` + `SceneSession`/`SceneRegistry` 骨架，删 `retireIdentity`）+ `#111`（`EventRouter` 单写者）+ `#80`（`SyncCoordinator` 接管 `#109`，删 `hc.sync.legacyResume`，补会话列表 resync 与去重复拉取）+ `#113` 接线（`LocalStore` 接入、`HCStateCache` 导入、outbox 双写）<br/>- 流 C：`#98` + `#115`（Auth/AppLock 迁至 `AccountSession`、钥匙串双项拆分、跨扩展 AppLock） | - 流 A：`HappyClawKit/HappyClawWebSocket.swift`、`HappyClawAPIClient*.swift`、`Packages/HappyClawDemo/`<br/>- 流 B：`Packages/HappyClawSession/`、`State/AppStore+WebSocketAndDemo.swift`、`State/AppResumeController.swift`、`Apps/Shared/HappyClawSceneView.swift`（同 owner 或严格串行）<br/>- 流 C：`Features/Auth/*`、`Services/AppLockCoordinator.swift`、`KeychainStore.swift`、`Apps/ShareExtension/` | - `is_demo_mode == 0`、`retireIdentity` 删除、`scenePhase` 同步入口 `== 1`、`static weak var store == 0`<br/>- 体验硬门禁：`D1–D5`、`D7–D9`、`S3`/`S4`/`S6`、`M11`（冷启动 `≤ 1 s`、回前台每域 REST `≤ 1`、AppLock 解锁 REST `= 0`、401→重登 outbox 发出、A→B→A 离线可见）<br/>- Debug/Release `-O` 单测 + iPhone/iPad UI 冒烟 + macOS 构建全通过 → **TF-1** |
| **阶段 2**<br/>聊天与会话核心体验重建<br/>（发 **TF-2**） | 彻底消灭全部 4 个审计 P0、关闭 `#53` 与 `#136` 根因：<br/>- 流 A：`#91`（`ChatStoreRegistry`/`ChatStore` + 按会话隔离 `LiveTurnModel` + `PendingOutgoingMessage` 状态枚举化 D6）+ `#114` 收尾（`RenderProbe` 覆盖聊天外层与侧栏行）<br/>- 流 B：`#84` + `#53`（`ChatScrollController` + iOS/iPadOS `UICollectionView`/`UIHostingConfiguration`/`ChatCollectionLayout` + macOS 共享控制器适配 + `ChatComponents.swift` 拆分 + 删除 `scrollSurfaceGeneration`）<br/>- 流 C：`#92` + `#121`（`SessionsStore` + 接入 `SessionFeedModel` + 预计算 `Equatable` 行 + 一行顶栏与极简时间流，三端统一）<br/>- 穿插收尾：新建 Issue B 的阶段 2 部分（`HCMotion` 弹簧统一 + 3 个 `os_signpost` 区间 + 触觉统一） | - 流 A：`State/AppStore+WorkspacesAndChat.swift`（先小 PR 机械拆出 Chat 与 Workspaces 两文件）、`State/MessageOutboxStore.swift`、`State/AppStore+FollowUpsAndTraces.swift`、`State/AppStore+ReadAnchors.swift`<br/>- 流 B：`Features/Chat/ChatFeatureView.swift`、`Features/Chat/ChatComponents.swift` 及新拆子目录<br/>- 流 C：`State/AppStore+SessionPaging.swift`、`Features/Sessions/SessionFeedModel.swift`、会话列表视图组件 | - 体验硬门禁全部量化达标：<br/>  - 120 Hz 每帧 `≤ 8.33 ms`；会话列表 3 屏急滑超预算帧 `< 300 ms`、`> 33 ms` 帧 `≤ 2`<br/>  - 100 delta 聊天外层 `body ≤ 2`、侧栏 `0`、非活跃行 `0`、封闭 Markdown 块 `≤ 1`、切换 `isSending` `0`<br/>  - `prependOlder` 位移 `≤ 1 pt`；`#53` 首帧直达锚点 0 闪底；`0` 处滚动面整块重建<br/>  - iPad + AppLock 10/10 连续通过，回前台可见 `≤ 300 ms`（`os_signpost`）<br/>  - `ChatFeatureView` 与拆出文件全部 `≤ 800` 行<br/>- iPhone + iPad + macOS 全量回归 → **TF-2** |
| **阶段 3**<br/>剩余领域、双壳与 `AppStore` 退场<br/>（发 **TF-3**） | - 并行领域 Store 迁出：`#93`（Workspaces/Files/Review）、`#94`（Automations）、`#95`（WorkItems/Memory，去切会话 `force: true`）、`#97`（只读管理页）、`#99`（`HappyClawVoice` 2 引擎）、`#100`（Notifications + 平台端口）、`#101`（Widgets/Share 共享契约）、`#102`（PreferencesStore + 动态字号）<br/>- 双壳收口：`#103` + 新建 Issue A 闭环（iOS+iPad 单 `AppView` + macOS 独立壳 + `SceneSession` 多窗口闭环 + `FeatureRouter` + I1 命中区/I11 悬停延迟 + `#136` iPad SplitView 测试适配）<br/>- 最终清场：`#83`（删除 `AppStore*.swift`、`HCSharedAppData.swift`、旧 `HCStateCache` blob、outbox 双写、`hc.chat.legacySwiftUIList`、`--demo-stress` 移入 `#if DEBUG`） | - 领域 Store 各占独立目录，互不重叠<br/>- `#103` 独占 `Shell/HappyClawRootView.swift`、`Shell/MacTelegramShellView.swift`、`Shell/WindowCommands.swift`<br/>- `#83` 串行最后删除 `Features/State/AppStore*.swift` 与 `ci/state-owners.txt` 剩余条目 | - `appstore_lines == 0`、`is_current_generation == 0`、`is_demo_mode == 0`、`test_sleep_calls == 0`<br/>- 全部生产源码文件 `≤ 800` 行（或仅留有明示记录的纯策略表）<br/>- 体验硬门禁补齐：`I1` hitRegion 审计、`I11` 悬停延迟、`I14` 消除 59 处硬编码字号、`G3` 完整审计摘要<br/>- 多窗口全回归（iPad 双窗 + Slide Over、macOS 多窗 + MenuBarExtra + Settings 锁屏）→ **TF-3（RFC-0001 结项）** |

---

## 8. 既有 Issue 树同步清单（获批后执行，本轮不改写任何 Issue）

原则：**最大限度复用现有 GitHub Issue 编号，不推倒重来；仅在真正没有承接载体处补建 2 张缺口 Issue**。

### 8.1 需更新正文 / 阶段映射的既有 Issue

| Issue | 当前状态 | 修订 2 同步动作（获批后执行） |
| --- | --- | --- |
| `#89` | OPEN | 将车次 0–9 表替换为本修订 §7 的阶段 0–3 路线图，更新已闭环项（`#85`/`#86`/`#110`/`#116`/`#124`/`#135` 等）与 `@ b15fa48` 基线指标 |
| `#109` | OPEN | 核验 `#124` 已覆盖验收项（除待 `#80` 清理的回退开关外），标记交接给 `#80` 并关闭 `#109` |
| `#120` | OPEN | 标注为**阶段 1 合入硬前提**（服务端 N4a：`streamId` + 总是回复 `ws_resume_ack`） |
| `#80` | OPEN | 归入**阶段 1**：`SyncCoordinator` 挂到 `AccountSession`，删除 `hc.sync.legacyResume`，补会话列表/工作区 resync（审计 S6），通知深链改为纯路由并入同一次 resync（消除 P0-4） |
| `#81` | OPEN | 归入**阶段 1**：`HTTPTransport`/`EventTransport` + `HappyClawDemo`（`is_demo_mode → 0`）+ 补齐退避随机抖动单测（原则 `D9`） |
| `#82` | OPEN | 归入**阶段 1**：按本修订 §4 落地 `AppEnvironment` / `AccountSession` 作用域，淘汰 `sharedStore.makeWindowStore()`，删 `retireIdentity`，审计并收敛 18 处 `Task.detached`（原则 `D8`） |
| `#111` | OPEN | 归入**阶段 1**（与 `#80`/`#82` 同流）：`EventRouter` 单写者事务提交 + `LiveTurnModel` 定向背压通道（硬依赖 `#120`） |
| `#113` | OPEN | 标注基础设施已由 `#135` 合入；剩余验收聚焦**阶段 1 接线**（`HCStateCache` 导入、outbox 双写过渡），若 D10 获批则将读路径口径由 `GRDBQuery` 更新为 `LocalStoreReader.AsyncValueObservation` |
| `#98`、`#115` | OPEN | 归入**阶段 1**：`#115` 标注 5.6 ATS 已由 `#123` 完成，聚焦钥匙串双项拆分、跨扩展 AppLock 与解锁 0 REST |
| `#84`、`#53` | OPEN | 归入**阶段 2**：实质升级 `#84` 验收口径为**决定 1**（iOS/iPadOS `UICollectionView` + `UIHostingConfiguration` + 自研单列底锚 `ChatCollectionLayout`，macOS 共享 `ChatScrollController` + 轻量 SwiftUI 适配；删除 `scrollSurfaceGeneration` 承接 `#136` 根因；补齐 `prependOlder ≤ 1 pt`、键盘避让与 `#53` 首帧截图断言） |
| `#91` | OPEN | 归入**阶段 2**：`ChatStoreRegistry`/`ChatStore` + 按会话 `LiveTurnModel` 彻底消灭 P0-1（100 delta 聊天外层 `≤ 2`、侧栏 `0`），`PendingOutgoingMessage` 状态枚举化（原则 `D6`） |
| `#92`、`#121` | OPEN | 归入**阶段 2**：接入 `#122` 已落地的 `SessionFeedModel`、行改为预计算 `Equatable` 值类型消灭 P0-2、落齐一行顶栏与极简时间流，三端统一 |
| `#114` | OPEN | 标注封闭 Markdown 块与基础 `RenderProbe` 已由 `#126` 合入；**阶段 2 收尾**将 `RenderProbe` 扩展至聊天外层与侧栏行并锁定 P0-1/P0-2 预算 |
| `#93`、`#94`、`#95`、`#97`、`#99`、`#100`、`#101`、`#102` | OPEN | 统一归入**阶段 3**；`#95` 补充「移除切会话 `force: true` 重复拉取（P0-4）」 |
| `#103` | OPEN | 归入**阶段 3**：iOS/iPadOS 单壳 + macOS 独立壳 `< 800` 行，接入 `SceneSession` 与 `FeatureRouter`，纳入 `I1` 命中区、`I11` 悬停延迟与 `#136` 留存的 iPad SplitView 切会话测试适配 |
| `#83` | OPEN | 归入**阶段 3 最终清场**：删 `AppStore*.swift`、`HCSharedAppData.swift`、旧 `HCStateCache` blob、outbox 双写、`hc.chat.legacySwiftUIList`，`--demo-stress` 移入 `#if DEBUG` |

### 8.2 建议补建的 2 张缺口 Issue（获批后新建）

1. **`[RFC-0001] SceneSession 多窗口作用域与 SceneRegistry 路由`**
   - **归属阶段**：阶段 1（骨架，与 `#82` 联动）→ 阶段 3（双壳多窗口闭环，与 `#103` 联动）。
   - **范围**：建立 `SceneRegistry` 与 `SceneSession`；实现 iPad 双窗口并行不同会话 / 同会话独立滚动、Regular SplitView ↔ Compact Slide Over 无损切换、通知/App Intents/macOS `MenuBarExtra` 精准落窗路由与多窗口 UI 回归测试。
2. **`[RFC-0001] 体验原则打磨与自动化守卫（弹簧动效、交互 signpost、动态字号与触觉收敛）`**
   - **归属阶段**：阶段 2（动效、触觉与 `os_signpost` 打点）→ 阶段 3（动态字号与可访问性审计）。
   - **范围**：集中消化差距审计（`#131`）中无既有归属的横切项——替换 Features/DesignSystem 中 19+ 处硬编码动画曲线并将 `HCMotion.quick` 改为短弹簧（`M3`）、统一 7 处 `.sensoryFeedback` 到 `HCHaptics`（`I7`）、补齐打开会话/发送/回前台首帧 3 个 `HCInteractionTiming` `os_signpost` 区间（`M1`/`G3`）、收敛 59 处写死 `.font(.system(size:))` 并接入 `performAccessibilityAudit(.hitRegion)`（`I1`/`I14`）。

---

## 9. 决策汇总与待拍板项

### 9.1 本修订拟拍板的核心决策

| 编号 | 决策 | 状态 |
| --- | --- | --- |
| **A2-1** | 聊天消息列表底盘：iOS/iPadOS 采用 `UICollectionView` + `UIHostingConfiguration` + 自研单列底锚 `ChatCollectionLayout`，彻底删除 `scrollSurfaceGeneration` 重建循环与 sleep 轮询；跨平台共享 `ChatScrollController` 状态机 | 拟拍板 |
| **A2-2** | 多窗口采用 `AppEnvironment` → `AccountSession`（单进程同账号）→ `SceneSession`（每窗口独立）双层会话作用域，淘汰 `sharedStore.makeWindowStore()` 克隆模式 | 拟拍板 |
| **A2-3** | 本地优先单写者数据流：`EventRouter` 单写者提交 SQLite + 按会话定向写入独立 `LiveTurnModel`；`SessionsStore` 经 `SessionFeedModel` 输出预计算 `Equatable` 行快照，彻底消灭 P0-1 与 P0-2 | 拟拍板 |
| **A2-4** | 正式冻结旧 `ChatFeatureView` 与 `AppStore`，将修订 1 的 9 车次表压缩为 4 阶段（阶段 0–3），每个阶段绑定体验原则量化门禁并独立发 TestFlight | 拟拍板 |

### 9.2 待用户拍板的 3 个开放问题

1. **D10（是否覆写修订 1 D7：移除 `GRDBQuery` 依赖）**
   - **推荐**：是。改由 `LocalStoreReader.AsyncValueObservation`（已在 `#135` 落地且按 `session_key` 区域隔离）统一驱动 `ChatStore`（供 UIKit `UICollectionViewDiffableDataSource` / macOS）和 `SessionsStore`（供 SwiftUI 列表），减少第三方依赖并消除双路读模型。
2. **D11（macOS 端聊天列表在阶段 2 的实施策略）**
   - **推荐**：macOS 在阶段 2 共享同一套 `ChatScrollController` + `ChatListViewportAdapter`，先用轻量 SwiftUI `ScrollView`（移除重建循环、sleep 轮询与 P0-1 广播），仅在 500+ 条消息实测触碰 8.33 ms 帧预算或 prepend 位移 `> 1 pt` 时再单独切 `NSScrollView` / `NSTableView`。若希望阶段 2 同步上 AppKit 列表，请明确指示。
3. **D12（阶段 1 前置确认）**
   - 确认服务端 N4a（`#120`）的合入与部署窗口（阶段 1 接线硬依赖它）；
   - 确认修订 1 §11 遗留项：当前仍在使用的公网明文 HTTP 服务器个数是否为 0（或需写入 `ServerURLPolicy` 白名单）。
