# HappyClaw Apple 架构

本文描述目标架构和新增代码的落点规则。迁移过程与理由见 [RFC-0001](docs/rfcs/0001-architecture-reset.md)。
迁移期间旧的 `AppStore` 仍在，但已**冻结**：只允许删减和转发，不允许新增成员。

## 1. 产品范围

移动端不追求与 Web 1:1 对齐，只做需要随身处理的事。

| 级别 | 范围 |
| --- | --- |
| 核心（原生完整实现） | 聊天、会话列表、工作区与会话切换、通知与推送、工作项审批、自动化（查看、启停、立即运行） |
| 只读（编辑跳 Web） | 记忆、用量摘要、Agent 详情、服务器状态只读快照（`/api/status` 与会话跳转） |
| 跳 Web | Skills、MCP、Plugins、渠道账号、服务端运维配置、服务端安全设置、计费 |

要把新的 Web 能力搬到移动端，先说明它为什么需要随身处理；默认答案是「在 Web 打开」。
[开发用产品范围对照](docs/dev/product-scope.md) 不决定应用菜单或验收标准；菜单只使用应用内导航目标。

## 2. 对象图与状态归属隔离清单

```text
HappyClawApp
└── AppEnvironment            与账号无关：偏好、主题、钥匙串、网络监测、服务器列表、SceneRegistry
    ├── SceneRegistry         活跃窗口表（sceneID → phase / visibleSessionKey / lastActivatedAt）
    └── AccountSession?       登录后创建，close(reason:) 整体销毁（根视图 .id(rootSubtreeID)）
        ├── taskScope         AccountTaskScope：结构化后台任务集合，close() 统一取消并等清零
        ├── api / socket      经 HTTPTransport / EventTransport 收发（Live 或 DemoHub）
        ├── localStore        按账号 SQLite（#113，Application Support/<sha256>/state.sqlite，只读 LocalStoreReader 对外，D10 AsyncValueObservation）
        ├── eventRouter       单写者事件路由（#111，唯一持有 LocalStoreWriter；三分类游标事务提交、流式 ≤50ms 合批隔离、gap 缓冲去重与预算补拉）
        ├── syncCoordinator   统一前后台/重连协调（#80，live → suspended → resuming → syncing → live，已移除 hc.sync.legacyResume）
        ├── authController    账号级认证与锁状态（#98 挂载点）
        └── 领域 Store        Sessions / Chat / Workspaces / Automations / WorkItems / Notifications
    └── SceneSession（每窗口一份，与 AccountSession 共享同一份账号数据，禁止克隆 AppStore）
        └── 窗口级选中会话、Tab/导航栈投影、Inspector、命令面板、滚动控制器与场景 phase
```

### 状态归属隔离清单

| 归属层 | 典型状态与能力 | 持久化 / 销毁规则 |
| --- | --- | --- |
| **App 级（`AppEnvironment` + `SceneRegistry`）** | 主题、字号、触觉与语音偏好、服务器书签、`ServerURLPolicy`、Keychain 访问器、网络可达性、`SceneRegistry`（窗口 phase、可见会话并集、待落窗深链） | 跨窗口共享，登出与切账号保留；`SceneRegistry` 仅内存态 |
| **账号级（`AccountSession`）** | `AccountSessionID`、`AccountTaskScope`、`HappyClawTransports`、API/WS 客户端、SQLite `LocalStore`（`LocalStoreReader.AsyncValueObservation` 读路径，无 `GRDBQuery`）、单写者 `EventRouter`、`SyncCoordinator`、会话列表、消息、发件箱（阶段 1 双写过渡）、草稿（含 iCloud KVS）、阅读锚点、运行状态与领域 Store | 全进程单实例，所有窗口共享；`close(reason:)` 为唯一销毁入口：停止 `SyncCoordinator`、排空 `taskScope` 与 `EventRouter` 后台写队列后再按原因处理 `LocalStore`——`.signOut` 清凭据/目录/发件箱/锚点并注销服务端与反注册 APNs；`.enterDemo` 清本地凭据并注销服务端与反注册 APNs，保留按账号隔离的 `LocalStore` 目录、草稿、发件箱与锚点；`.switchAccount` 与 `.expired` 保留按账号隔离的 `LocalStore` 目录（最多 3 个账号 / 30 天）、草稿、发件箱与锚点，切回或 401 重登后离线可见并自动恢复发送 |
| **窗口级（`SceneSession`）** | `SceneID`、`selectedWorkspaceJid` / `selectedSessionId` / `selectedTab`、导航栈与分栏状态、Inspector/Sheet/命令面板开关、场景 `phase` | 每窗口独立互不串态；窗口关闭时从 `SceneRegistry` 注销，账号切换随 `.id(rootSubtreeID)` 与 `rebind(to:)` 重置 |
| **View 本地** | 手势位移（`@GestureState`）、按钮按压态、局部展开与搜索草稿 | 随视图卸载或手势取消自动复位 |

不变量：

1. 所有账号级后台任务挂在 `AccountSession.taskScope` 上，离线/重计算走结构化 `OffMainWork.run`（不滥用 `Task.detached`）；登出或切账号统一走 `AccountSession.close(reason:)`，不再手工 `retireIdentity`，不再靠世代检查防串号。
2. 全仓仅 `Apps/Shared/HappyClawSceneView.swift` 一处监听 `@Environment(\.scenePhase)` 并经 `SceneSession` 上报 `SceneRegistry`，由 `HCAppPhaseAggregator` 折叠后驱动同步层；下游 UI 只读 `\.hcScenePhase`，绝不自行触发网络同步。
3. 禁止 `makeWindowStore()` 克隆 `AppStore`；所有窗口共享同一 `AccountSession`，各自持有独立 `SceneSession`。通知点击与 App Intents 经 `AppEnvironment.active` → `SceneRegistry.resolveTargetScene(for:)` 确定性落窗，禁止 `static weak var store`。
4. View 不直接调用 API 客户端，只调 Store / Session 方法；领域 Store 之间不互相持有。`LocalStoreWriter` / `DatabaseWriter` 仅由 `HappyClawSession` 内部的 `EventRouter`（及一次性 `HCStateCache` 迁移导入器）持有，所有持久化写库在 GRDB 后台串行写队列执行，主线程 0 次 SQLite 写；只读消费统一使用 `LocalStoreReader.AsyncValueObservation`（D10，不引入 `GRDBQuery`）。
5. 已知限制（阶段 1）：连接内序号缺口由 `SyncCoordinator`（`.sequenceGap`）发起 resync，`EventRouter` 只补拉**可见会话**的最新页；缺口内属于不可见会话的持久帧在 cursor 推进后不会补进 `LocalStore`，打开该会话时由会话级 REST 拉取补齐。缓冲期间只暂存带序号的持久帧，缓冲溢出时本轮不推进 cursor；30 秒无 backfill 接手则放弃缓冲并重新报 gap。
6. 生产代码里没有 `isDemoMode` 与 `hc.sync.legacyResume`：Demo 是一个注入 `DemoHub` 传输层的普通 `AccountSession`，所有前后台与重连恢复均走唯一的 `SyncCoordinator`（含工作区与会话列表合并刷新、每域 REST ≤ 1 次、App Lock 解锁 REST = 0）。
7. 平台差异只在 Shell 层（布局、导航容器）；过滤、分组、分页逻辑只有一份。

## 3. 包结构与依赖方向

```text
Apps/(iOS, macOS, Widgets, ShareExtension)
        │
HappyClawFeatures      AccountSession、领域 Store、Shell、Feature 视图
        │
HappyClawChatUI        纯聊天 UI、渲染（Markdown/Mermaid/NativeProse/ShareCard）、列表/滚动与输入组件，无 AppStore/GRDB/Demo/Voice
        │
HappyClawFeatureSupport  跨 Feature 支撑（AppLock、APNs、Preferences、Toast、MarkdownImageStore 等），无 GRDB/Demo/Voice
        │
   ┌────┼──────────────┬──────────────┬──────────────┐
HappyClawDesignSystem  HappyClawDemo  HappyClawVoice  HappyClawDiagnostics
        │                   │              │              │
HappyClawCore          缓存、iCloud KVS、纯策略（ChatScrollPolicy 等），无 SwiftUI
        │
HappyClawKit           传输协议、Codable 模型、REST/WS、StreamTurnReducer、Keychain，无 UI、无 ASR
```

- 依赖只能自上而下。`HappyClawDesignTokens` 不依赖任何业务包。
- `HappyClawKit`、`HappyClawCore`、`HappyClawDiagnostics`、`HappyClawSession` 禁止 `import SwiftUI`，必须能在命令行秒级跑完 `swift test`；`HappyClawSession` 额外禁止 UI 框架、`HappyClawDemo` 与 `#if os(`，并通过 `FeatureRouter` 隔离跨 Feature 导航。
- `HappyClawDemo`、`HappyClawSession`、`HappyClawVoice`、`HappyClawFeatureSupport`、`HappyClawChatUI` 与本地写门面不进 Widgets、ShareExtension 等扩展 target。
- `HappyClawVoice` 封装录音、重采样和 Apple 系统听写，只依赖 `HappyClawKit` 与系统音频框架。聊天的听写协调器提供给试音屏幕复用；iOS 录音会话策略由 App 宿主注入。

## 4. 新增代码放哪里

| 要加的东西 | 放在哪里 |
| --- | --- |
| 新的服务端端点 | `HappyClawKit` 对应领域文件 + 解码模型 + 契约样本 JSON + `DemoHub` 路由 |
| 跨屏共享、随账号存在的状态 | 对应领域 Store；没有合适的就新建 Store，挂到 `AccountSession` |
| 只在一个屏幕用的状态 | 该屏幕自己的 `@Observable` 模型 |
| 前后台、重连相关行为 | 只能加在 `SyncCoordinator` |
| 纯计算、策略、状态机规则 | `HappyClawCore` 纯函数或值类型，配单元测试 |
| 平台布局差异 | `Shell/` 下对应平台的视图 |
| `AppStore` | 不允许新增，迁移中只删不加 |

## 5. 机器守卫

`ci/check_architecture_guards.sh` 在 Repository checks 中运行，基线文件 `ci/architecture-baseline.txt` 只能往小改：

- `AppStore*.swift` 总行数、`isDemoMode` 出现次数、`isCurrentGeneration(` 出现次数、`Task.detached` 调用次数（`task_detached_calls`）与单测 sleep 次数不得超过基线；生产代码禁止出现 `retireIdentity`、`makeWindowStore`、`start(store:)`、`static weak var store`、`hc.sync.legacyResume` / `LegacyResumeHandlers`，且 `@Environment(\.scenePhase)` 仅允许出现在 `Apps/Shared/HappyClawSceneView.swift`（最多 1 处）。
- 单个 Swift 源文件不超过 800 行；现有超限文件列在基线里，上限只能降低。
- `HappyClawKit`、`HappyClawCore`、`HappyClawDiagnostics`、`HappyClawDesignTokens`、`HappyClawDesignSystem`、`HappyClawSession`、`ShareExtension`、`Widgets` 按严格白名单（`check_allowed_imports`）检查允许的 `import`；后续如需引入新的 Apple 系统框架（如 `OSLog`、`Combine`、`Compression` 等），需同步更新白名单并在 PR 中说明理由。`HappyClawFeatures`、`Apps/Shared` 与扩展不得访问 `LocalStore` 写门面或跨 Feature 直接 import，Feature 视图不得出现 `.apiClient`（迁移期基线计数）。
- `Features/State/` 下每个文件和每个 `// MARK:` 段必须在 `ci/state-owners.txt` 登记 owner issue；各目录 `#if os(` / `#elseif os(` 计数在基线中只允许下降。

## 6. 视觉

- Liquid Glass（`.hcLiquidGlass`）只用于浮动的导航与控制层；长文、思考与工具步骤、卡片用暖纸面（`.hcPaperCard()`）。
- 配色只来自 `HappyClawDesignTokens` 的三套方案（`orange` 默认、`teal`、`neutral`），组件不写死颜色。

## 7. 验证

```bash
swift test --package-path Packages/HappyClawKit
swift test --package-path Packages/HappyClawDiagnostics
swift test --package-path Packages/HappyClawCore
swift test --package-path Packages/HappyClawDemo
swift test --package-path Packages/HappyClawSession
swift test --package-path Packages/HappyClawVoice
swift test --package-path Packages/HappyClawDesignSystem
swift test --package-path Packages/HappyClawFeatureSupport
swift test --package-path Packages/HappyClawChatUI
swift test --package-path Packages/HappyClawFeatures
bash ci/check_architecture_guards.sh
xcodegen generate --spec project.yml
```

开发规范见 [docs/DEVELOPMENT_GUIDELINES.md](docs/DEVELOPMENT_GUIDELINES.md)，RFC 流程见 [docs/rfcs/README.md](docs/rfcs/README.md)。
