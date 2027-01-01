# RFC-0001：从 AppStore 上帝对象到「账号作用域 + 领域 Store + 单一同步协调者」

- **状态**：Implemented（核心架构与守卫已落地，`AppStore` 视图解耦按单调基线持续收口）
- **关联 Issue**：见第 6 节各工作流
- **作者**：@flipped0119
- **日期**：2026-12-07
- **修订**：[修订 1](0001-amendment-1.md)（会话层、事件管线、本地真相源、修正后的阶段顺序）、[修订 2](0001-amendment-2.md)（聊天列表引擎、多窗口双层作用域、本地优先观察粒度、4 阶段重构路线；与前文冲突处以最新修订为准）

## 1. 背景与问题证据

仓库三天内提交 104 次，其中 42 次是修复。修复集中在同几块代码上，根因不在单个 bug，而在结构：

| 指标（main @ 97c5596） | 数值 |
| --- | --- |
| `AppStore.swift` | 2483 行，235 个成员（65 个只是转发 `HCSharedAppData`） |
| `State/` 目录合计 | 10922 行，`AppStore` 及其 extension 承载约 25 个领域 |
| 世代检查 `isCurrentGeneration(` | 320 处（State 与 View 都有） |
| `isDemoMode` 分支 | 175 处，分布在 31 个文件 |
| View 直接用 `store.apiClient` | 19 处；View 直接给 store 赋值约 129 处 |
| `ChatFeatureView.swift` | 2251 行，34 个 `@State`、16 个 `onChange`、12 个 `Task.sleep` |
| `ChatComponents.swift` | 3359 行（composer、inspector、trace、markdown、follow-ups 混在一起） |
| iOS / macOS 两套 Shell | 会话过滤 `matchedSessions` 各写一份，macOS 没有接分页 |
| `HappyClawKit` | 带 sherpa-onnx、豆包 ASR、崩溃诊断和中文 UI 文案，不再是「纯协议层」 |

几个反复出问题的地方都能追到结构上：

1. **前后台恢复写了多遍。** `handleAppDidBecomeActive` 做了一次强制重连、收件箱、消息和 reconcile，WebSocket `.connected` 回调又做一遍，代码注释自己承认是「双重 reconcile」。scenePhase 有 3 个观察者（RootView、ChatFeatureView、AppLockCoordinator），对「离开」的语义各不相同。这是切后台回来白屏的主要嫌疑。
2. **切账号靠手工清字段。** `retireIdentity` 约 250 行，逐个字段置空，有的字段清了两遍；漏掉的字段就成了串号 bug，于是到处加世代检查（320 处）。
3. **Demo 是条件分支而不是一个实现。** 175 处 `if isDemoMode`，`--demo-stress` 在生产 `init` 里启动，没有 `#if DEBUG`。
4. **网络层不可替换。** `HappyClawAPIClient` 是没有协议的具体 `actor`，测试和 Demo 只能绕过它；服务端字段变了（例如 `StreamSteps` 缺 `outcome`，导致停止的工具调用显示成红色失败）没有契约测试拦住。
5. **滚动编排写在 View 里。** `ChatScrollPolicy` 已是 1147 行纯函数且测试完善，但调用它的状态机（mount、rebuild、verifyForegroundViewport、settleInitialScrollToBottom、recoverStrandedViewport）散在 View 的 `@State` 与 `Task.sleep` 里，无法测试。

**根因：文档在鼓励堆砌。** `ARCHITECTURE.md` 的目标是「与 Web 1:1 对齐」（约 15 个路由各要一个 iOS 入口），新增功能 SOP 第 3 步写的是「把状态和动作接进 `AppStore`」。每加一个功能，`AppStore` 就理所当然再胖一圈；多个 agent 并行改同几个文件，冲突解决时又各加一层保护。本 RFC 先改规则，再改代码。

## 2. 目标与非目标

**目标**

- 切账号、登出时，旧账号的状态和任务随一个对象一起销毁，不再靠清字段和世代检查。
- 前后台、断网恢复只有一个入口、一次同步，UI 能拿到「恢复中」状态，不再出现空白视口。
- Demo、预览、测试共用一个可替换的服务协议，生产代码里不出现 `isDemoMode`。
- iOS、iPad、macOS 共享同一份会话列表与聊天模型，只在 Shell 层分叉。
- 每个领域 Store 控制在 800 行以内，由 CI 守护；新增功能有明确的落点。
- 服务端契约由样本 JSON 测试守护，服务端能力差异显式声明。

**非目标**

- 不换 UI 技术栈，不引入 TCA、swift-dependencies 等框架。
- 不重写 `ChatScrollPolicy`、`StreamTurnReducer`、`HCStateCache` 等已稳定、已测试的纯逻辑。
- 不改服务端协议；需要服务端配合的项单独在上游提 PR。
- 不追求一次性大爆炸：迁移期间旧 `AppStore` 作为门面保留，逐步掏空。

## 3. 设计方案

### 3.1 产品范围：放弃「与 Web 1:1」

移动端只做高频、需要随身处理的事，其余只读或跳 Web：

| 级别 | 范围 | 处理 |
| --- | --- | --- |
| 核心 | 聊天、会话列表、工作区与会话切换、通知与推送、工作项审批、自动化（查看、启停、立即运行） | 原生完整实现 |
| 只读 | 记忆、用量、监控、Agent 详情 | 原生只读，编辑跳 Web |
| 跳 Web | Skills、MCP、Plugins、渠道账号、系统设置、计费 | 列表加「在 Web 打开」 |

`FeatureRegistry` 与「官网能力映射表」页面降级为开发用对照表，不再是验收标准。已有的管理页面保留，但冻结：只修 bug，不再加功能。

### 3.2 对象图

```text
HappyClawApp
└── AppEnvironment（与账号无关：偏好、主题、钥匙串、网络监测、服务器列表、Demo 开关）
    └── AccountSession?（登录后创建，登出时整体销毁）
        ├── api / socket                       （经 HTTPTransport / EventTransport，Live 或 DemoHub）
        ├── sync:    SyncCoordinator           （唯一的前后台/重连/补数入口）
        ├── sessions:   SessionsStore          （会话列表、分页、置顶、搜索 → SessionFeedModel）
        ├── chats:      ChatStoreRegistry      （按会话懒建 ChatStore：消息、流式归约、发件箱、阅读锚点）
        ├── workspaces: WorkspacesStore
        ├── automations: AutomationsStore
        ├── workItems:  WorkItemsStore
        ├── notifications: NotificationsStore  （推送、未读、Live Activity 汇总）
        └── platform:   按页面懒建的只读模型（Memory、Usage、Monitor……）
```

规则：

- `AccountSession` 持有一个 `TaskGroup`/任务集合，所有后台任务（轮询、延迟同步、重连、节流）都挂在它上面。登出 = 取消任务集合 + 丢弃对象。根视图用 `.id(session.id)` 挂载账号子树，切账号时整棵树随旧对象一起销毁（参考 Telegram 的 `AccountContext` 与 IceCubes 的 `.id(client.id)`）。不再需要 `retireIdentity`，世代检查随之删除。
- 领域 Store 之间不互相持有；需要协作时由 `AccountSession` 编排，或通过 `SyncCoordinator` 发出的事件。
- View 通过 `@Environment(AccountSession.self)` 或直接注入单个 Store 拿状态，**不得**直接调 API 客户端。
- 屏幕级临时状态（表单草稿、筛选条件）放在屏幕自己的 `@Observable` 模型里，不进入领域 Store。

### 3.3 SyncCoordinator：单一恢复入口

```text
            scenePhase(.background)              scenePhase(.active)
   live ───────────────────────────▶ suspended ──────────────────────▶ resuming
    ▲                                                                    │ 重连 socket
    │                               syncing ◀───────────────────────────┘
    └──────────── 一次 reconcile 完成 ──┘
```

- 只在 App 根部观察一次 `scenePhase`，翻译成 `suspend()` / `resume()` 交给协调者；`ChatFeatureView`、`AppLockCoordinator` 不再自行处理恢复。
- WebSocket `.connected` 只上报「已连接」，不自己补数据；补数据由协调者在 `resuming → syncing` 时按纯函数 `ReconnectPlan` 决定：服务端按事件游标续播成功时不重拉、不显示「更新中」；续播不上时才统一通知各 Store 增量刷新（会话列表、当前聊天、收件箱）。
- 并发刷新用已有的 `HCCoalescedRefresh` 合并：同一时刻只跑一个读，最多再排一个最新的跟进读。
- 对外暴露 `phase` 与单调递增的 `resumeID`。聊天视图在 `phase != .live` 时保持上一帧内容，不重建滚动容器，消除「恢复中重建 → 空白视口」。
- 节流（2 秒内重复 resume 合并）、退避都在协调者内部，有注入时钟的单元测试。

### 3.4 可替换的传输层与 Demo

不给 1400 行的客户端逐个方法抽协议，而是在最底下留一个注入点（参考 persona 的 `APIClient.transport` 与 `DemoHub`）：

- `HappyClawKit` 定义 `HTTPTransport`（`(URLRequest) async throws -> (Data, HTTPURLResponse)`）与 `EventTransport`（WebSocket 帧的异步序列）两个小协议。`HappyClawAPIClient`、`HappyClawWebSocket` 只通过它们收发，编解码逻辑保持一份。
- 新建 `HappyClawDemo` 包：`DemoHub` 按「METHOD 路径」回放真实格式的 JSON（与契约样本同源），并脚本化推送 WS 事件。Demo 登录 = 用 `DemoHub` 的传输创建一个普通的 `AccountSession`。页面、`ChatStore`、事件处理都不知道自己在 Demo 里。
- 单元测试用同一个 `FakeHub`（记录请求、返回固定 JSON），从不连真服务器；现有直接构造模型的测试逐步改为走真实解码路径。
- `--demo-stress` 只在 `#if DEBUG` 编入。
- 绕过客户端的直连路径（音频上传、少数 URLSession 直调）收回到 `HTTPTransport`。

### 3.5 聊天：ChatStore + ChatScrollController

- `ChatStore`（每个会话一个）持有消息、流式归约器、发件箱、阅读锚点；发件箱落盘移出主线程。
- `ChatScrollController`（`@MainActor @Observable`）持有原先散在 View 里的滚动状态机，所有决策调用 `ChatScrollPolicy`，时间通过注入的 `Clock` 获取，可在单元测试中快进。
- 滚动意图用枚举表达（参考 Telegram 的 `ChatHistoryLocation`、persona 的 `ChatFollow`）：`initial`、`restoreAnchor(id, offset)`、`followBottom`、`reading`、`jump(id)`。控制器根据意图与几何算出 `scrollTarget`，View 只把几何上报、把目标应用到 `ScrollPosition`，不再自己 `Task.sleep` 重试。
- `ChatComponents.swift` 按职责纯移动拆分：Composer、Inspector、Trace、Markdown、FollowUps，各自一个文件夹。

### 3.6 多平台共享

`SessionFeedModel`（过滤、分组、搜索、分页触发）放在 `SessionsStore` 旁，iOS、iPad、macOS 三个 Shell 只决定布局。`matchedSessions`、`unifiedFeedItems` 的三份实现合并为一份。

### 3.7 包结构

```text
HappyClawKit          协议、Codable 模型、REST/WS 实现、StreamTurnReducer、Keychain（无 UI、无 ASR）
HappyClawVoice        sherpa-onnx 本地 ASR、豆包流式 ASR        ← 从 Kit 移出
HappyClawDiagnostics  崩溃与连接诊断                              ← 从 Kit 移出
HappyClawCore         缓存、iCloud KVS、纯策略（ScrollPolicy、FleetActivityState）
HappyClawDemo         Demo 服务、Fixtures、压力脚本               ← 新建，从 Core 移出 Fixtures
HappyClawDesignSystem Tokens 不再依赖 Core
HappyClawFeatures     AccountSession、领域 Store、Shell、Feature 视图
```

### 3.8 契约测试与能力声明

- `HappyClawKitTests/Contract/` 存放从服务端 `shared/` 类型和真实响应抽取的样本 JSON（脱敏），每个解码模型至少一个样本；服务端字段命名以服务端输出为准（例如 `TurnTraceData` 只输出 snake_case）。
- 依赖未合入上游的端点（Bearer、APNs、扫码配对、分页、ASR）在客户端标记为「可选能力」：首次连接读取服务端版本或能力接口，缺失时隐藏入口而不是报错。

### 3.9 新的落点规则（替换旧 SOP）

| 要加的东西 | 放在哪里 |
| --- | --- |
| 新的服务端端点 | `HappyClawKit` 对应领域的子协议 + Live 实现 + Demo 实现 + 契约样本 |
| 跨屏共享、随账号存在的状态 | 对应领域 Store；没有合适的就新建 Store，挂到 `AccountSession` |
| 只在一个屏幕用的状态 | 该屏幕的 `@Observable` 模型 |
| 前后台、重连相关行为 | 只能加在 `SyncCoordinator` |
| 纯计算、策略 | `HappyClawCore` 纯函数，配单元测试 |
| `AppStore` | **冻结**：不得新增成员，只允许删减和转发 |

CI 守卫：

- `AppStore*.swift` 的总行数与成员数只降不升（基线写入仓库，PR 超过即失败）。
- 单个 Swift 源文件超过 800 行即失败，现有超限文件进白名单，白名单只能缩短。
- 生产 target 中出现 `isDemoMode` 的次数只降不升，迁移完成后为 0。

## 4. 替代方案与权衡

（调研结论见附录 A：persona、hermex、cindy、Telegram-iOS 及成熟 SwiftUI 应用的做法。）

| 方案 | 结论 |
| --- | --- |
| 维持现状，只修 bug | 拒绝。修复速度已赶不上新问题，根因在结构与文档。 |
| 引入 TCA / swift-dependencies | 拒绝。迁移成本高、学习曲线陡，对一人加 AI 代理维护的中小应用属于过度设计；`@Observable` + 协议注入已够用。 |
| 按屏幕拆 ViewModel，不要领域 Store | 部分采用。屏幕临时状态用屏幕模型；但会话列表、聊天要在多个屏幕和多个平台共享，必须有领域 Store。 |
| 一次性重写 | 拒绝。采用绞杀者模式：`AppStore` 先变门面，逐个领域迁出，每步可发版。 |

## 5. 向后兼容、隐私安全与回滚

- **持久化**：UserDefaults、`HCStateCache` 快照、iCloud KVS 的键名与格式不变；Store 迁移只改「谁来读写」。阅读锚点、草稿、置顶在迁移各自领域时补兼容测试。
- **凭据**：Keychain 只由 `AppEnvironment` 访问；`AccountSession` 拿到的是已解出的会话凭据，销毁时不落盘。
- **TCC**：不新增隐私键；Voice 包移出 Kit 不改变权限声明。
- **回滚**：每个工作流是独立 PR，门面保留期间可单独回退；`SyncCoordinator` 带运行时开关，出问题可退回旧恢复路径直到下一版删除。

## 6. 拆分与验证计划

工作流与依赖（同一核心区域同一时间只有一个作者）：

| # | 工作流 | 依赖 | 可并行 |
| --- | --- | --- | --- |
| W0 | 本 RFC：改写 `ARCHITECTURE.md`、开发规范、RFC README；加 CI 守卫（AppStore 冻结、800 行上限、isDemoMode 计数） | — | — |
| W1 | `SyncCoordinator`：单一 scenePhase 入口，删除重复 reconcile | 白屏根因结论 | 与 W5、W6 并行 |
| W2 | `HTTPTransport` / `EventTransport` 注入点 + `HappyClawDemo` 包（`DemoHub`），删除 `isDemoMode` | W0 | 与 W5、W6 并行 |
| W3 | `AccountSession` 作用域，删除 `retireIdentity` 与世代检查 | W1、W2 | 串行 |
| W4 | 领域 Store 迁出：Sessions（含 `SessionFeedModel`，统一三端）→ Chat → Workspaces → Automations/WorkItems → Notifications → Platform 只读模型；最后删除 `AppStore` | W3 | 按领域串行 |
| W5 | `ChatScrollController` + `ChatComponents` 纯移动拆分 + 删除死代码 | W0 | 与 W1、W2 并行 |
| W6 | 包结构：Voice、Diagnostics 移出 Kit，Tokens 去掉对 Core 的依赖 | W0 | 与 W1、W2 并行 |
| W7 | 契约测试样本 + `StreamSteps` 补 `outcome/resultFacts/from` + 可选能力声明 | — | 随时 |
| W8 | 产品范围收敛：管理页改只读或跳 Web，`FeatureRegistry` 降级 | W0 | 随时 |

验证：

- 每个 PR：SwiftPM 单测（Debug 与 Release `-O`）+ Xcode 27 构建，新逻辑必须有单测（协调者、作用域销毁、滚动控制器用注入时钟）。
- 行为回归：前后台切换（有无 Face ID）、断网恢复、切账号、Demo 登录、iPad 分屏尺寸切换、macOS 分页，作为发版前真机清单。
- 多个工作流 PR 合入 `main` 后统一跑一次完整验证，再手动触发一次发版（`release.yml` 只在 tag 或手动触发时运行，合入 `main` 不会自动发版）。

## 附录 A：参考实现调研

调研时间 2026-12。被调研的仓库大多也有上帝对象（persona 的 `AppModel` 约 3300 行、hermex 的 `ChatViewModel` 约 8900 行、cindy 移动端的 `remoteSessionStore` 约 7500 行），所以只借局部模式，不照搬整体结构。

| 来源 | 借用的模式 | 落到本 RFC |
| --- | --- | --- |
| persona（SwiftUI） | `APIClient` 留一个 `transport` 注入点；`DemoHub` 在传输层回放 JSON，「页面和 Store 不知道自己在 Demo 里」；测试用 `FakeHub`；服务端与客户端共用 fixtures | §3.4、W2、W7 |
| persona | 只有 App 根部观察 `scenePhase`；重连用 `ReconnectPlan` 纯函数 + 事件游标 + 合并刷新 | §3.3、W1 |
| persona | `ChatFollow` 纯状态机（following / reading / landing / holding）；扫描源码的守卫测试（渲染预算、读者计数） | §3.5、§3.9 |
| Telegram iOS | 每个账号一个 `AccountContext`，销毁即释放所有订阅，不做世代检查；前台处理只有一处；`ChatHistoryLocation` 用枚举表达滚动意图 | §3.2、§3.5、W3 |
| IceCubes | 小粒度领域 Store 经 environment 注入；`.id(client.id)` 切账号重建子树；一个 `AppView` 用 `sidebarAdaptable` 适配多端，不维护两套壳 | §3.2、§3.6、W4 |
| isowords | 依赖客户端分 live / preview / test 三种实现，Demo 是依赖替换而不是分支 | §3.4 |
| hermex（SwiftUI） | `.id(server)` 重建子树，并有一份「哪些状态按服务器隔离」清单；`followsHermesChanges` 修饰器：连上先补一次，之后防抖刷新；fixtures 由脚本从锁定版本的服务端抓取，测试校验版本；能力差异只看 capabilities 不看版本号；CI 禁止测试里 sleep | §3.3、§3.8、W1、W7 |
| hermes-ios、scarf | 传输协议放在底层包；把事件归并成状态的 `TurnStore` 可用假连接测试；功能之间禁止互相 import，跨功能导航走协调者 | §3.4、§3.9 |
| cindy（React Native） | 流式、分页、贴底等规则写在平台无关的共享包里（`historyViewController` 注入 transport，`remoteTextStream` 只允许全文快照修复前缀）；按会话的选择器只暴露该会话的数据；协议新增字段只追加、能力缺失明确返回不支持；`architecture-invariants` 文档 + 机械门禁 | §3.5、§3.8、§3.9 |

明确不采用：完整 TCA（学习与迁移成本高于收益）、Telegram 的 Postbox/SSignal 与 ~90 个 target、IceCubes 的 `.shared` 单例、hermex 的「禁止写注释、每个决定写 ADR」。
