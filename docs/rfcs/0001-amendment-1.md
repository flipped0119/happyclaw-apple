# RFC-0001 修订 1：会话层、事件管线、本地真相源与修正后的计划

- **状态**：Implemented（原 2026-12-08 拍板，会话层 / 事件管线 / 本地真相源已合入主干）
- **修订对象**：[RFC-0001](0001-architecture-reset.md)
- **输入**：R0 审查（#90，91 条：1 个 P0、49 个 P1、41 个 P2）、总表 #89、#80–#87、#91–#103、PR #107；本修订稿的独立审查（结论「修改后采纳」，见 §13）；PR #108 上的 Opus 审查评论
- **基线**：`main @ 5ad0801`（含 #107、#117、#118、#119），计数口径见 §1.3
- **日期**：2026-12-08

RFC-0001 继续有效。本修订补上 R0 指出的缺口（32 个缺口，A–G 组），并修正阶段顺序。两者不一致时以本修订为准。缺口编号沿用 R0（如 2.5、8.3）。

## 1. 背景

### 1.1 概述

1. **补上 RFC-0001 没写明的一层。** RFC-0001 把 `AccountSession` 和领域 store 放进了 SwiftUI 的 Features 模块，但没说事件怎么到达 store、WebSocket 游标归谁、多窗口和进程级入口怎么找到当前账号。A、B、C 三组（32 个缺口中的 17 个）都在这一层。本修订定义：
   - 不依赖 UI 框架的 `HappyClawSession` target；
   - `EventRouter` 作为唯一写入方，store 提交之后才推进游标；
   - `AppEnvironment.currentSession` 加窗口登记表；
   - 按账号划分的本地 SQLite 作为唯一持久真相，界面从数据库读（§5.3）。
2. **服务端纪元前置。** 服务端在进程重启或用户条目被淘汰后序号从 1 重来，客户端仅靠 `latestSeq < afterSeq` 判断不出来，单写入方会把错误的「补发」连同游标一起提交进 SQLite。因此服务端改动 **N4a（#120：`streamId` + 总是回 `ws_resume_ack`）放进车次 1**，N3、N5 接线硬依赖它（§4.3）。
3. **修正阶段顺序。**
   - #80 拆分：**#80a = N1（#109）**，纯 `ReconnectPlan` 加聚合 app phase，车次 2；**#80b** 是 `AccountSession` 持有的 `SyncCoordinator`，在 #82 骨架之后，与 N3 同一 owner（车次 5）。
   - #87 决定和删除提前（N8 已随 #117 合入）。
   - #82 以本修订为准入。
4. **产品范围（#87）。** 已选方案 C，迁移前删掉约 12.3k 行源码和 3k 行测试（§8）。
5. **车次。** 一个车次是一批合入 `main` 的 PR，集成后验证一次，发一个 TestFlight 版本。计划为车次 0–9（§10）：
   - 最多 3 条并行代码流，另加 1 条文档或服务端流；
   - 热文件每车次只有一个 owner。

### 1.2 目标与非目标

**目标**

- 前后台恢复、重连只走一条路径，一次前台往返每个数据域最多一次 REST 请求。
- 一个账号一份持久真相（SQLite），一个写入方（`EventRouter`），游标与数据同事务提交。
- 账号切换换掉整个 `AccountSession`，删掉 `retireIdentity` 的手工字段表。
- 车次可独立发版、独立回滚（N8 的删除和车次 6 的数据迁移除外，见 §12）。

**非目标**

- 推送、Watch、实时活动（Live Activity）的回归：属于 RFC-0002，推迟到重构中期，本修订只要求 N4b（APNs 发送）不与 N4a 绑定。
- 每个窗口各选一个账号：一个进程同时只有一个账号（§11 D3）。
- 流式 delta 持久化（§11 D4）。
- Share Extension 读本地会话库（§5.4）。
- 自研数据库框架、引入 TCA 等状态管理框架；GRDB 和 GRDBQuery 只作为库使用。
- 重新设计服务端协议：除 N4a 的一个字段和「总是回 ack」外，服务端契约不变。

### 1.3 计数口径

本文所有计数取自 `bash ci/check_architecture_guards.sh --print` @ `5ad0801`（N8 合入之后）：

| 指标 | 修订稿初稿（@ 58180ac） | 现值（@ 5ad0801） |
| --- | --- | --- |
| `AppStore*` 总行数 | 10,425 | 8,821 |
| `isDemoMode` 出现次数（生产代码） | 175 | 124 |
| `isCurrentGeneration(` 调用（生产代码） | 328 | 255 |
| 视图里直接用 API client | 0 | 0 |

之后引用计数一律写明「`--print` @ 提交」，不再沿用 R0 或路线图里的旧数。

## 2. 分层与 target

```mermaid
flowchart TB
  subgraph Apps["App target（薄，每平台一个）"]
    iOSApp["iOS / iPadOS app<br/>平台端口适配"]
    macApp["macOS app<br/>平台端口适配"]
    ShareExt["Share Extension"]
    Widgets["Widgets"]
  end
  subgraph UI["UI"]
    Shell["Shell：iOS+iPad 一个 AppView，macOS 一个壳<br/>FeatureRouter 实现、SceneModel"]
    ChatF["ChatFeature"]
    SessF["SessionsFeature"]
    PlatF["其他 Feature（随 M 系列拆出）"]
    AuthF["AuthFeature"]
    FS["FeatureSupport"]
    DS["HappyClawDesignSystem"]
  end
  subgraph Domain["HappyClawSession（新，无 UI 框架）"]
    Env["AppEnvironment：currentSession、窗口登记表"]
    AS["AccountSession"]
    Sync["SyncCoordinator"]
    ER["EventRouter（唯一写入方，持有 DatabaseWriter）"]
    Stores["领域 store（界面状态 + LiveTurnModel）"]
    LS["LocalStore（按账号的 SQLite，只读 reader 对外）"]
    Ports["平台端口"]
    FR["FeatureRouter 协议"]
  end
  subgraph Base["基础层"]
    Core["HappyClawCore：纯策略"]
    Kit["HappyClawKit：模型、REST/WS、传输、钥匙串"]
    Voice["HappyClawVoice"]
    Diag["HappyClawDiagnostics"]
    Demo["HappyClawDemo"]
  end
  Apps --> Shell
  ShareExt --> Kit
  Widgets --> Kit
  Shell --> ChatF & SessF & PlatF & AuthF
  ChatF & SessF & PlatF & AuthF --> FS --> DS
  ChatF & SessF & PlatF & AuthF --> Domain
  Domain --> Core & Kit
  ChatF --> Voice
  Demo --> Kit
  Apps --> Diag
  Apps --> Demo
```

取代 RFC-0001 §3.7 的包列表。下表每条规则由 CI 按 target 做 import 检查（8.2）：

| Target | 可以 import | 不可以 |
| --- | --- | --- |
| `HappyClawKit` | Foundation、Security | UI 框架、ASR、诊断 |
| `HappyClawCore` | Kit | UI 框架 |
| `HappyClawSession`（8.1） | Foundation、Observation、Kit、Core、GRDB | SwiftUI、UIKit、AppKit、DesignSystem、WidgetKit、UserNotifications、`HappyClawDemo`；不得出现 `#if os(` |
| Feature target（8.2） | Session 的只读面、FeatureSupport、DesignSystem、GRDBQuery（Chat 另加 Voice） | 彼此；`LocalStore` 的写门面（`DatabaseWriter`）；跨 Feature 导航经 `FeatureRouter`（例：`SessionsFeature` 打开会话调 `makeChat(sessionKey:)`） |
| Share Extension | Kit、DesignSystem | `HappyClawSession`、本地数据库 |
| Shell | 全部 Feature | — |

- **Demo 传输（Opus 审查）。** `HappyClawSession` 不 import `HappyClawDemo`。`AccountSession` 只认 `EventTransport`/`RESTTransport` 协议，demo 传输（`DemoHub`）由 app 层在创建会话时注入。
- **平台端口（8.7）。** `BadgeSink`、`WidgetRefresher`、`HapticsPort`、`ClipboardPort`、`PushRegistrar`、`ShareSheetPort` 是 `HappyClawSession` 里的协议，由 app target 实现。端口随第一个使用方落地（#100、#101），不在 N2 一次建空壳。CI 按目录维护 `#if os(` 计数基线。
- **owner 表（8.4）。** `Features/State/` 下每个文件和每个 `// MARK:` 段都有指定的 owner issue，没有 owner 的文件让 CI 失败。
- **`HappyClawSessionTests`** 用 `swift test` 运行，不需要模拟器。

## 3. 对象图与作用域

修订 RFC-0001 §3.2。

```mermaid
flowchart TB
  App["App"] --> Env["AppEnvironment（进程级，不含账号）"]
  Env --> Cur["currentSession: AccountSession?（可观察，唯一来源）"]
  Env --> Reg["窗口登记表：sceneID → 路由（只用于窗口恢复）"]
  Env --> Adapters["进程级适配器：IntentRouter、PushRouter、WidgetRefresher"]
  Cur --> AS["AccountSession（app 级，所有窗口共享）<br/>key = server + userID；状态 restoring → live / locked"]
  AS --> T["传输（live 或 app 注入的 DemoHub）"]
  AS --> ER["EventRouter"]
  AS --> Sync["SyncCoordinator"]
  AS --> LS["LocalStore（read_anchors、meta）"]
  AS --> Drafts["草稿存储（iCloud KVS 适配）"]
  AS --> St["领域 store"]
  subgraph Scene["每个窗口"]
    SM["SceneModel：当前选中、输入框焦点、滚动意图<br/>在 .id(session.id) 子树内创建，按 key 引用账号级状态"]
  end
  St -.被观察.-> SM
  LS -.ValueObservation.-> SM
```

- **1.1 多窗口。** `AccountSession` 是 app 级。窗口内的瞬时状态放 `SceneModel`，账号变化时随 `.id` 子树重建。测试：两个窗口跨一次登出再登录。
- **状态归属规则（P1-12）。** 要跨重启或跨设备保留的状态归 `AccountSession`；`SceneModel` 只放窗口瞬时状态，按 key 引用前者：
  - 草稿：由 `AccountSession` 下的草稿存储持有，保留现有 iCloud KVS 同步（按账号命名空间，最多 20 条、每条 4000 字）。关窗再开、A→B→A 切换后草稿仍在。
  - 读位置：写账号库 `read_anchors`。
  - 上次选中的会话：写账号库 `meta`。
  - 窗口登记表只用于窗口恢复，不作为选中会话的第二个来源。
- **6.10 冷启动恢复。** 会话在第一次 `body` 之前同步创建，状态为 `restoring`，用钥匙串凭据加启动快照初始化。服务端校验后原地转为 `live`；只有服务端报告不同账号或凭据被吊销时才丢弃。钥匙串不可用时是 `locked`，不是 `signedOut`。完成标准：冷启动只有一个实例、零次 `.id` 重挂。
- **8.6 进程级入口。** 调用时读 `currentSession`，并携带 `accountID`；不一致时记日志并丢弃。CI grep 禁止 `static weak var store` 和 `start(store:)`。`start(store:)` 现存的调用随 N8 删除 Watch 已消失，这条规则在车次 2 即可开启；`static weak var store`（`Apps/Shared/HappyClawIntents.swift`）随 #82 改造后开启。
- **销毁（#82）。** `close()` 是唯一的销毁入口，幂等，重复调用返回同一个 Task；顺序固定为停止收敛 → 取消并等待全部子 Task → 关连接 → 关库 → 按 §5.2 的规则处理目录。切换前先让窗口释放旧 `AccountSession`（`.id(session.id)` 已经做到）。验收：切换后旧账号存活的 Task 数为 0。

## 4. 事件管线

修订 RFC-0001 §3.3。

```mermaid
sequenceDiagram
  participant WS as EventTransport
  participant SC as SyncCoordinator（ReconnectPlan）
  participant ER as EventRouter
  participant DB as LocalStore（SQLite）
  participant UI as LiveTurnModel / 界面
  WS->>SC: .connected(resuming)
  SC->>SC: 进入 awaitingAck(deadline = now + 3 s)
  alt 收到 ack：streamId 一致且 gap == false
    WS->>ER: 补发帧（按序）
    SC->>SC: 不发 REST
  else gap == true、streamId 不符或 deadline 到期
    SC->>ER: 开始 resync：实时帧进缓冲
    ER->>DB: REST 结果写库（有预算，超出留洞）
    ER->>DB: 回放缓冲，按服务端 message id 去重
  end
  loop 每一帧
    alt delta 帧
      ER->>UI: 只更新内存 LiveTurnModel，游标在内存推进
    else new_message / 终态帧
      ER->>DB: 一个事务：写行 + coverage + meta.cursor（后台队列提交）
      DB-->>UI: 提交后经 ValueObservation 更新 @MainActor 界面
    end
  end
```

- **8.5 唯一写入方。** 只有 `EventRouter` 写库和写 store。每个 store 暴露纯 `apply(_:)`，用 #86 的 fixtures 做单元测试。Demo 回放走同一个 router；N3 接入 demo 回放时同时删掉 `AppStore+WebSocketAndDemo.swift` 里的 demo 分支，并 `--tighten` 守卫基线。
- **判定表（照 Telegram 三分类）。** 每一帧按序号归入三类之一：已应用（`seq <= cursor`，丢弃）/ 连续（`seq == cursor + 1`，应用并推进）/ gap（其余，进入 resync）。
- **事务边界（Opus 审查）。** SQLite 提交在后台串行队列上完成，游标和数据在同一个事务里写进 `meta`；提交之后才把结果应用到 `@MainActor` 的 store 与界面。主线程不做任何数据库写。
- **2.5 游标归属。** 游标归 `AccountSession`，只在账号或服务器变化时重置。N5 接线之前，游标只在 `AccountSession` 内存里，账号或服务器变化时清零（P2-7）。
- **ReconnectPlan 的形状。** `ReconnectPlan` 输出「期望连接状态 + 是否 resync」，由 `AccountSession` 上唯一的串行执行者收敛到最新期望；前台、网络恢复、`.connected`、ack、超时都只是触发信号，重复触发自然合并。
- **4.3 流纪元。**
  - N4a（#120，车次 1，服务端）：每个 `ws_resume_ack` 带 `streamId = <进程启动 UUID>:<用户条目 nonce>`；客户端续传时带回，不一致时服务端回 `gap:true` 且不补发；无论是否带 `afterSeq`、`latestSeq` 是否为 0，连接建立后都回且只回一次 ack。
  - N3、N5 接线硬依赖 N4a。客户端已有的 `latestSeq < afterSeq` 判据保留为第二道防线，它抓不到「重启或淘汰后新序号已超过客户端游标」的情况。
  - #86 增加两个 fixture：服务端重启、用户条目被淘汰，两者都要求 `gap:true`。
- **ack 超时（P0-3）。** `.connected` 之后进入 `awaitingAck(deadline)`；收到 `gap:false` 不拉 REST；`gap:true`、`streamId` 不符或超时都执行一次合并的 resync。超时取 2–3 s，实现取 3 s（#109 的 `resumeAckGrace`），也兼容没有 ack 的旧服务端。用注入时钟测试。
- **流式 delta（P1-6）。** delta 帧只更新内存 `LiveTurnModel`，不入库；`new_message` 与终态帧在一个事务里写行、coverage 和游标。崩溃最多丢失上次提交之后的 delta，由下一次续传或 resync 补齐。
- **gap 补拉（P1-11）。**
  - resync 期间到达的实时帧先进 `EventRouter` 的内存缓冲，补拉结果写库之后再回放缓冲，按服务端 message id 去重；
  - `messages` 表对服务端 message id 加唯一约束，作为幂等兜底；
  - 补拉有预算（每次最多若干页、若干个洞，具体数值写进 #111 验收），超出预算或失败时在 `coverage` 留一个洞，界面显示「加载更早消息」，不静默跳过；
  - REST 结果只写库，不直接写界面状态。
- **2.9 聚合 phase。** 只有 `HappyClawSceneView` 向同步层报告 phase；app 级聚合：任一窗口 active 即 active，全部 background 才算挂起，挂起之后第一个窗口回到 active 才算恢复。inactive→active（没经过 background，例如下拉通知中心、Face ID 弹窗）不算恢复。可见会话集合（各窗口选中会话的并集）是 `ReconnectPlan` 的输入。
- **唯一触发同步的 observer（P1-3）。** 现有 3 个 `scenePhase` observer：`HappyClawRootView` 的（触发同步，由 #109 删除）、`ChatFeatureView` 的（读位置锚点与滚动恢复，#84 保留）、`AppLockCoordinator` 的（每窗口锁屏遮罩，保留）。后两者保留，但不得调用任何网络或 store 写方法；同步入口的调用点 = 1，用 CI grep 计数。
- **2.4 退避捷径。** `resume()` 和网络恢复取消正在等待的退避并把尝试次数归零；进行中的握手不动。注入时钟测试：退避到 16 s 时，网络恢复在 0 s 内开始下一次连接。
- **2.10 App Lock。** 锁定期间同步照常；解锁不是恢复，不调用同步层；解锁后聊天视图最多应用一次 diff、0 次 REST。

## 5. 本地真相源（8.3、6.3）

修订 RFC-0001 §5（「持久化格式不变」）和附录 A。

### 5.1 选型与表结构

**方案 A（2026-12-08 已决）：** 每个账号一个 SQLite 数据库，位于应用容器 `Application Support/<账号目录名>/state.sqlite`，文件保护级别 `completeUntilFirstUserAuthentication`。

- **目录名（Opus 审查）。** `<账号目录名>` = `server + userID` 规范化后的 SHA-256 前 16 个十六进制字符，不直接用原始 id（避免路径非法字符和泄露账号信息）；规范化规则与 `ServerURLPolicy`（§7）一致。

| 表 | 内容 |
| --- | --- |
| `sessions` | 工作区 JID、会话 id、排序键 |
| `messages` | 会话 key、服务端 message id（唯一）、`ingest_sequence`（服务端单调键，见 #107）、编码后的行 |
| `coverage` | 会话 key、`from_seq`、`to_seq`；未覆盖的区间就是洞 |
| `outbox`、`read_anchors` | 待发送消息、读位置 |
| `meta` | WS 游标、`streamId`、上次选中的会话、schema 版本 |

- 加载更早消息是补洞，不是在末尾追加。
- 冷启动从数据库渲染，取代 6.3 的启动快照。在此之前 6.3 只做最小快照：上次路由、约 30 行会话、最近一页消息，在主线程之外与钥匙串读取并行。
- 现有 `HCStateCache` blob 导入一次，blob 保留一个版本作为回滚点。
- 依赖：GRDB 与 GRDBQuery（均为 MIT），锁定精确版本。规模：约 1.0–1.5k 行加 0.5k 行测试。
- RFC-0001 附录 A 否定的是引入 Postbox 这类框架，不是否定本地数据库。

**方案 B：** 带覆盖区间的版本化 blob，约 300 行；续传时仍有三个真相源。不采纳。

### 5.2 账号目录的生命周期（P0-2）

| 事件 | 处理 |
| --- | --- |
| 登出（`end(.signOut)`） | 删除整个账号目录。outbox 里还有未发送消息时，先提示用户（发送、放弃或取消登出），不静默删除 |
| 切换账号或服务器（`end(.switch)`） | 关闭数据库连接，**保留目录**；切回时直接打开 |
| 401 过期（`end(.expired)`） | 保留目录，包括 outbox 和草稿；同一账号重新登录后继续发送 |
| 保留上限 | 保留最近使用的 3 个账号目录，且最长 30 天，超出删最旧的；数字写进 #113 验收 |

测试：401 过期 → 同账号重新登录 → outbox 里的消息被发出；切换 A→B→A → A 的会话列表离线可见。

### 5.3 读路径（P1-5）

- SQLite 是唯一持久真相。已提交的会话列表和消息窗口由 GRDB `ValueObservation` 读出：按窗口经 SwiftUI Environment 注入当前账号的只读 `DatabaseReader`（GRDBQuery 的 `@Query`），窗口可见时才观察。
- store 不再持有这些行的副本，只保留选中项、滚动意图等界面状态，以及内存里的 `LiveTurnModel`。
- 只有 `EventRouter` 持有 `DatabaseWriter`；N2 的导入守卫禁止 Feature target import 写门面。
- 两个窗口看同一会话（1.1）由数据库观察天然满足，store 之间不需要同步。

### 5.4 位置与扩展（P1-10）

数据库在应用容器，**不放 App Group**：应用挂起时持有 App Group 里的 SQLite 文件锁会被系统以 0xdead10cc 终止，而收益只是让扩展读到会话列表。Share Extension 不读本地数据库，只用 Kit 和 #100 的共享契约（含 §7 的锁状态记录）。

## 6. 渲染预算与滚动意图

- **3.1（#91）** 每个会话一个 `LiveTurnModel`，流式 delta 只让这个模型失效。`runningSessions`（`AppStore.swift` 里经 `isSessionRunning` 计算的属性）改为只在开始和结束时变化的存储集合；`pendingStreamDeltas`（现挂在 `HCSharedAppData`）标 `@ObservationIgnored`。预算：每 100 个 delta 最多 2 次聊天 `body` 求值，侧栏 0 次。
- **3.2（N6）** 缓存已封闭的 markdown 块，并新增 `Equatable` 的 `MarkdownBlockView`（Core 里已有 `MarkdownBlock`，`HappyClawCore/MarkdownReader.swift`）。预算：逐 token 流式 40 个块，每个已封闭块封闭之后最多求值 1 次。
- **3.3（N6）** 消息行 `Equatable`、只接收值输入；新增只在 DEBUG 编译的 `RenderProbe`。预算：切换 `isSending` 时 0 个行 `body` 求值。
- **3.5（#84）** 在 RFC-0001 §3.5 的意图枚举里加入下列 case，每个配一个快时钟测试，另加一个覆盖关系测试：
  - `foregroundRecover(followingBottom:)`
  - `recoverStranded`
  - `searchJump(id)`
  - `keyboardShown`
  - `repinAfterMeasurement`
  - `prependOlder(anchorId)`

## 7. 安全（E 组，N7）

| 缺口 | 决定 |
| --- | --- |
| 5.1 Share Extension 绕过 App Lock | 共享契约增加 `appLock {enabled, delay, lastActiveAt}`；扩展在任何网络请求之前自己做 `LAContext` 检查 |
| 5.2 小组件、横幅泄露内容 | 快照带 `redactWhenLocked`（只有计数，没有名称）；锁定时 `willPresent` 不返回 `.banner` |
| 5.6 ATS | 从 iOS、macOS、Share Extension 三个 `Info.plist` 删除 `NSAllowsArbitraryLoads`，保留 `NSAllowsLocalNetworking`；tailnet 主机经新增的 `ServerURLPolicy` 放行。`ServerURLPolicy` 是新类型，包装并取代现有的 `HCHostClassifier`（`HappyClawCore/HostClassifier.swift`）和 `AppStore.normalizeServerURL`（`AppStore+WebSocketAndDemo.swift`）。单独一个 PR，车次 2 |
| 5.7 凭据经 iCloud 钥匙串同步 | 只同步服务器地址和用户名；每台设备各登录或配对一次（发版说明写明）。扩展的明文副本在锁定和登出时清除 |
| 5.11 macOS 上锁开关可被直接改写 | 钥匙串拆成两项，见下 |

**钥匙串拆分（Opus 审查）：**

- **锁状态项**：记录开关与延迟，不带访问控制，`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，放在 app 与扩展共享的 access group。扩展据此判断要不要先验证，读取它不弹验证。
- **受保护的凭据项**：token 存在带 `SecAccessControl(.userPresence)` 的项里，`ThisDeviceOnly`。
- **锁定时的扩展**：锁开启后清除扩展可读的明文 token 副本；扩展通过 `LAContext` 验证后从受保护项读取 token。验证失败或取消时，分享内容不发送，扩展提示「请先解锁 HappyClaw」并结束，不排队、不落盘。

## 8. 产品范围（#87）

修订 RFC-0001 §3.1。已选方案 C，由 N8 执行，已随 #117 合入 `main`。

| 方案 | 内容 | 效果 |
| --- | --- | --- |
| A 冻结 | 保留管理类页面，冻结 | #93–#97、#102 迁移约 7.8k 行；#96 继续 |
| B R0 分层 | 删除对齐网页版的页面 | −7.8k 行源码、−3k 行测试；#96 取消 |
| **C（已选）** | B，再删 Watch target、Fleet 实时活动，以及 `openAICompatible`、`doubaoSAUC`、`onDeviceOffline` 三个 ASR 引擎 | 再 −4.5k 行；#99 只封装 2 个引擎；设备上不再有第三方 ASR 密钥 |

合入后的结果（核对 @ `5ad0801`）：sherpa-onnx 依赖已从 `HappyClawKit/Package.swift` 移除；`HCVoiceEngine` 只剩 `serverAuto` 和 `appleSystem`，自定义 `init(from:)` 把已删除的值解码为 `serverAuto`；`Apps/` 下没有 Watch target。计数变化见 §1.3（「约 80 处 generation 检查消失」的旧说法无来源，以 `--print` 实测为准）。

选 C 的理由：

- Watch 和 Fleet 实时活动只在手机 app 运行时更新，服务端没有 APNs 路由（9.3、9.6、9.7），显示的内容会误导。
- `serverAuto` 加 `appleSystem` 已经覆盖在线和离线听写（9.8）。
- 替代品放在重构之后（RFC-0002）：带 `.authenticationRequired` 的可操作通知（会镜像到 Watch）；服务端能推送后再做推送 token 驱动的实时活动。

方案 C 下的分层：

| 层级 | 范围 |
| --- | --- |
| 核心 | 聊天、会话、收件箱、工作项批准/拒绝、自动化列表（开关、立即运行）、通知、认证 / App Lock、听写、Share Extension、App Intents、状态小组件 |
| 只读 | 智能体详情、记忆、用量摘要 |
| 网页链接 | 所有编辑器、设置、计费和管理页面 |
| 删除 | 见上表 |
| iPhone 标签 | 对话 / 自动化 / 设置 |

遗留的一处收尾：`--demo-stress`（`AppStore+DemoStress.swift`）仍未包进 `#if DEBUG`，并入 #83。

## 9. 壳（8.10）

两个壳：

- iOS 和 iPad 共用一个 `AppView`（`sidebarAdaptable` 加分栏视图）。
- macOS 单独一个壳，因为它有窗口、菜单栏和 `Settings` scene。

两个壳共用同一个 `SessionFeedModel` 和 `FeatureRouter`。#103 同时把所有选中逻辑（包括 `platformRootShowsSelection`）移出 store。

## 10. 修正后的计划

取代 RFC-0001 §6 和 #89 里的顺序（8.9）。

### 10.1 车次表

| 车次 | 内容 | 热文件 owner |
| --- | --- | --- |
| 0 | TestFlight 基线 | — |
| 1 | 按序号对账、冷启动（#118）、CI v2、本修订、#87 决定、**N4a #120**（服务端） | — |
| 2 | N8 #116（已随 #117 合入）、N1 #109、#86、5.6 ATS（N7 拆出的单独 PR，只改 3 个 `Info.plist`） | N8 持有 `project.yml` 与 `Package.swift`（已完成）；#109 持有 `State/` 下它列出的文件 |
| 3 | #81（持有 `HappyClawKit/HappyClawWebSocket.swift`）、N2 #110（只建 `HappyClawSession` target）、#84（持有 `ChatFeatureView.swift`、`ChatComponents.swift`） | N2 持有 `Package.swift` |
| 4 | #82 骨架（持有 `Features/State/`）、N5 #113 基础设施（只在 `Packages/HappyClawSession/` 新建文件）、#85 与 #99 合并的 Voice/Diagnostics 项（持有其余 `Package.swift` 与 `project.yml`） | 见左 |
| 5 | N3 #111 与 #80b（同一 owner，都是事件/同步路径）、#98、N7 #115 | N3/#80b 持有 socket 处理 |
| 6 | #92 + N5 接线（outbox 双写一个版本） | — |
| 7 | #91 + N6 #114 | — |
| 8 | M 系列：#93 #94 #95 #97 #102 #100 #101 | 明示例外：超过 3 条代码流，每项只动自己的目录 |
| 9 | #103、#83 | — |

关于白屏：车次 0 的分析把根因定为恢复时的重复 reconcile（同一次前台往返里 `handleAppDidBecomeActive` 和 `.connected` 各拉一遍，列表→聊天重开时滚动面撞上第二次 reconcile）。`main` 上没有止血逻辑，修复就是 #109 本身，证据是 `testBackToListAndReopenAfterLiveResumeKeepsContentVisible` 连续 10 次通过。因此审查建议的「#109 拆两步」不再需要（§13）。

```mermaid
flowchart LR
  T0["车次 0：TF 基线"] --> T1["车次 1：按序号对账、冷启动、CI v2、<br/>本修订、#87、N4a #120"]
  T1 --> T2["车次 2：N8、N1 #109、#86、ATS"]
  T2 --> T3["车次 3：#81、N2、#84"]
  T3 --> T4["车次 4：#82 骨架、N5 基础设施、#85+#99"]
  T4 --> T5["车次 5：N3 + #80b、#98、N7"]
  T5 --> T6["车次 6：#92 + N5 接线"]
  T6 --> T7["车次 7：#91 + N6"]
  T7 --> T8["车次 8：M 系列"]
  T8 --> T9["车次 9：#103、#83"]
  N4a["N4a #120 服务端：streamId + 总是 ack"] ==> T1
  N4a ==> N3["N3 #111"]
  N4a ==> N5w["N5 接线"]
  N4b["N4b APNs（#112）"] -.-> R2["RFC-0002"]
```

- **批次门槛（7.6）：** 在集成后的 `main` 提交上跑 Debug 与 Release `-O` 包测试，加 iPhone、iPad UI 冒烟测试，然后上传 TestFlight。PR CI 只跑守卫和构建。
- **并发：** 最多 3 条代码流。`Features/State/`、`ChatFeatureView.swift`、每个包的 `Package.swift` 和 `project.yml` 每车次各一个 owner。车次 8 是明示例外。
- **回退开关：** `hc.sync.legacyResume` 每次引入（#109 车次 2、#80b 车次 5）只保留一个 TestFlight 版本，下一车次删除；车次 6 之前一个都不剩。

### 10.2 N 系列 issue

N1–N8 的 Owns 与 Must not touch 写在各 issue 正文里（#89 规则 4）。

| 编号 | Issue | 标题 | 缺口 | 车次 |
| --- | --- | --- | --- | --- |
| N1 | #109 | 纯 ReconnectPlan + 聚合 app phase（#80a） | 2.9、2.4、2.10 | 2 |
| N2 | #110 | 模块边界：`HappyClawSession` target、导入守卫、owner 表 | 8.1、8.2、8.4、8.7 | 3 |
| N3 | #111 | EventRouter：唯一写入方、先应用后推进游标 | 2.5、8.5、4.3 客户端侧 | 5 |
| N4a | #120 | 服务端：`ws_resume_ack` 总是回复并带 `streamId` | 4.3 服务端侧 | 1 |
| N4b | #112 | 服务端 APNs 发送（转入 RFC-0002） | 9.3 | — |
| N5 | #113 | 本地真相源：按账号的 SQLite | 8.3、6.3 | 4（基础设施）、6–7（接线） |
| N6 | #114 | 渲染预算 | 3.2、3.3 | 7 |
| N7 | #115 | 跨扩展的 App Lock 与静态数据保护 | 5.1、5.2、5.6、5.7、5.11 | 5（5.6 在车次 2） |
| N8 | #116 | 按 #87 删除（已随 #117 合入） | 9.1、9.6、9.7、9.8 | 2 |

挂到既有 issue 上的缺口与后续要补的验收（这些 issue 的正文由各自 owner 在开车次前更新，不在本 PR 范围）：

| Issue | 缺口 / 要补的验收 |
| --- | --- |
| #80（#80b） | 回退开关只留一个 TF 版本；与 N3 同车次同 owner |
| #82 | 1.1、6.10、8.6、填充 8.1 target；`end(.switch)` 关库保留目录、`end(.expired)` 保留 outbox 与草稿、A→B→A 测试；`close()` 唯一销毁入口；草稿归 `AccountSession` |
| #84 | 3.5；`ChatFeatureView` 的 `scenePhase` observer 只做读位置与滚动恢复 |
| #85 | 删去 Voice 一条（交给 #99），挪到车次 4 与 #99 合并 |
| #86 | 4.3 fixtures：服务端重启、用户条目淘汰；`streamId` 字段与 N4a 同步 |
| #91 | 3.1，用 `RenderProbe` 计数 |
| #98 | 5.11；2.10 顺序测试：锁定中收到 N 个事件 → 解锁 → 最多 1 次 diff、0 次 REST |
| #100 | 5.1 契约字段 `appLock {enabled, delay, lastActiveAt}`；扩展不读账号数据库 |
| #103 | 8.10 |
| #83 | `--demo-stress` 包进 `#if DEBUG`；DemoHub 收尾 |
| #89 | 8.9；车次表换成 §10.1 |
| CI v2 | 7.6 |

## 11. 决定

**2026-12-08 已决：**

| 编号 | 决定 |
| --- | --- |
| — | #87 选**方案 C**：Watch、Fleet 实时活动和 3 个第三方 ASR 引擎由 N8 删除（已合入）。Watch 和实时活动以后由服务端推送驱动回归，设计在 RFC-0002 |
| — | 本地存储选**方案 A**：按账号的 SQLite，GRDB 锁定精确版本（N5） |
| D1 | 接受客户端重构依赖一次服务端发版：N4a（#120）在 HappyClaw 主仓库实现，车次 1，向后兼容 |
| D2 | 账号目录：登出删除、切换保留、401 保留；最多保留 3 个账号、30 天（§5.2） |
| D3 | 一个进程同时只有一个账号，所有窗口同账号 |
| D4 | 流式 delta 不入库 |
| D5 | 草稿保留 iCloud KVS 同步，归 `AccountSession`；`SceneModel` 只绑定 key |
| D6 | 数据库不放 App Group，Share Extension 不读本地会话库 |
| D7 | 读路径用 GRDBQuery |
| D8 | 回退开关只保留一个 TestFlight 版本 |
| D9 | ack 超时 2–3 s，实现取 3 s |

**待定（不阻塞车次 2）：**

1. 5.7：停止 token 同步后，其他设备需要重新登录一次；发版说明怎么写，在 N7 合入前定。
2. 5.6：仍在使用的公网明文 HTTP 服务器个数；要求为 0，或写进 `ServerURLPolicy` 白名单。

## 12. 兼容与回滚

- `hc.sync.legacyResume`：每次引入只保留一个 TestFlight 版本，车次 6 之前删除（§10.1）。
- SQLite 导入保留旧 blob 一个版本，导入失败时回退到 blob。N5 接线那一版 outbox 双写（SQLite 与旧格式），回滚到旧版时迁移后才入队的消息不丢；下一版去掉双写。
- N5 接线之前游标只在内存，账号或服务器变化时清零，不需要迁移。
- N4a 对旧客户端向后兼容：只多一个字段，旧客户端忽略。
- N8 的删除不可回滚（产品决定）。
- 守卫基线只降不升。#107 是先例：把代码移出去，而不是抬高基线。

## 13. 审查记录

本修订稿经过一次独立审查，结论为**修改后采纳**：方向与 Element X、Signal、matrix-rust-sdk、Telegram、Wire 等客户端一致，不需要重做；但有 3 处（P0）会在落地时造成错数据或丢数据，12 处（P1）会让验收不可测或车次互相踩文件。另有一份 Opus 审查评论：<https://github.com/flipped0119/happyclaw-apple/pull/108#issuecomment-7489857256>。

**采纳：**

| 审查项 | 落在本文 |
| --- | --- |
| P0-1 服务端纪元 | N4a #120 放车次 1，N3、N5 硬依赖（§4.3、§10） |
| P0-2 账号目录与 outbox 冲突 | 登出删、切换保留、401 保留，上限 3 个账号 / 30 天（§5.2） |
| P0-3 ack 不总是存在 | `awaitingAck`，超时按 gap 处理；N4a 总是回 ack（§4） |
| P1-2 缺 Owns | 写进 #109–#115 正文 |
| P1-3 唯一 observer 不精确 | 改为唯一触发同步的 observer（§4） |
| P1-4 章节引用错误 | #113→§5、#114→§6（3.2/3.3）、#115→§7 |
| P1-5 读路径 | §5.3 |
| P1-6 delta 不入库 | §4 |
| P1-7 ASR 偏好解码 | N8 已实现宽松解码（§8） |
| P1-8 车次违反热文件规则 | §10.1 车次表 |
| P1-9 N8 与 #85 | 「N8 先于 #85、#99」；#85 的 Voice 一条交给 #99 |
| P1-10 Share Extension 与数据库位置 | `ShareExt --> Kit`，数据库不放 App Group（§2、§5.4） |
| P1-11 gap 补拉时序 | 缓冲、去重、唯一约束、预算与留洞（§4） |
| P1-12 状态归属 | §3 |
| P2-1 计数口径 | §1.3 |
| P2-2 回退开关期限 | 一个 TF 版本，车次 6 前删除 |
| P2-3 N2 前置过多 | N2 只建 Session target，端口与 Feature target 随使用方 |
| P2-4 demo 分支 | N3 删除并 `--tighten` |
| P2-5 `--demo-stress` | 并入 #83 |
| P2-6 回滚 | N5 接线版 outbox 双写 |
| P2-7 游标过渡规则 | §4 2.5 |
| P2-8 FeatureRouter 示例 | 改为 `SessionsFeature → Chat` |
| Opus：钥匙串拆分、锁定时扩展的行为 | §7 |
| Opus：账号目录名哈希 | §5.1 |
| Opus：真实标识符 | `runningSessions`、`MarkdownBlockView`（新）、`ServerURLPolicy`（新）（§6、§7） |
| Opus：状态行、非目标、事务边界、Demo 注入、登出时 outbox 非空 | 文首、§1.2、§4、§2、§5.2 |

**未采纳或调整：**

| 审查项 | 处理 | 理由 |
| --- | --- | --- |
| P1-1 #109 拆两步，第 2 步等车次 0 根因 | 不拆 | 车次 0 已把根因定为恢复时的重复 reconcile，`main` 上没有止血逻辑可删；#109 本身就是修复，以 UI 用例连续 10 次通过为证据 |
| D9 ack 超时 2 s | 取 3 s | #109 方案的 `resumeAckGrace` 为 3 s，兼顾没有 ack 的旧服务端；审查也说按实测往返再调 |
| N4 整体放车次 1 | 只放 N4a | APNs 发送（N4b，#112）属于 RFC-0002，不与 N4a 绑定 |
| #109 方案里「回退开关车次 9 删除」 | 以本文为准（一个 TF 版本） | 本文不改 #109 的方案评论，在 #109 正文注明以修订稿为准 |
| #109 方案里「解锁时调用一次 `.unlock`」 | 不做 | 与 P1-3「同步入口调用点只有 1 处」冲突；实现者已在认领评论中放弃 |
| 审查 §7 对 #80、#82、#84、#85、#86、#91、#98、#100、#103、#89 的正文修改 | 记在 §10.2 表里 | 不在本次范围，由各 issue owner 在开车次前更新 |
