# HappyClaw Apple 架构

本文描述目标架构和新增代码的落点规则。迁移过程与理由见 [RFC-0001](docs/rfcs/0001-architecture-reset.md)。
迁移期间旧的 `AppStore` 仍在，但已**冻结**：只允许删减和转发，不允许新增成员。

## 1. 产品范围

移动端不追求与 Web 1:1 对齐，只做需要随身处理的事。

| 级别 | 范围 |
| --- | --- |
| 核心（原生完整实现） | 聊天、会话列表、工作区与会话切换、通知与推送、工作项审批、自动化（查看、启停、立即运行） |
| 只读（编辑跳 Web） | 记忆、用量、监控、Agent 详情 |
| 跳 Web | Skills、MCP、Plugins、渠道账号、系统设置、计费 |

要把新的 Web 能力搬到移动端，先说明它为什么需要随身处理；默认答案是「在 Web 打开」。
`FeatureRegistry` 只是开发用对照表，不是验收标准。

## 2. 对象图

```text
HappyClawApp
└── AppEnvironment            与账号无关：偏好、主题、钥匙串、网络监测、服务器列表
    └── AccountSession?       登录后创建，登出或切账号时整体销毁（根视图 .id(session.id)）
        ├── api / socket      经 HTTPTransport / EventTransport 收发（Live 或 DemoHub）
        ├── sync              SyncCoordinator：唯一的前后台、重连、补数入口
        ├── sessions          SessionsStore + SessionFeedModel（iOS / iPad / macOS 共用）
        ├── chats             按会话懒建 ChatStore（消息、流式归约、发件箱、阅读锚点）
        ├── workspaces        WorkspacesStore
        ├── automations       AutomationsStore
        ├── workItems         WorkItemsStore
        ├── notifications     NotificationsStore（推送、未读、Live Activity）
        └── 屏幕模型          只读页面按需创建，随页面销毁
```

不变量：

1. 所有后台任务都挂在 `AccountSession` 的任务集合上；登出 = 取消任务 + 丢弃对象。不写逐字段清理，不加世代检查。
2. 只有 App 根部观察 `scenePhase`，只有 `SyncCoordinator` 决定重连后补拉什么。View 和 Store 不自己处理前后台。
3. View 不直接调用 API 客户端，只调 Store 的方法。
4. 领域 Store 之间不互相持有；协作由 `AccountSession` 编排，或订阅 `SyncCoordinator` 的事件。
5. 生产代码里没有 `isDemoMode`：Demo 是一个替换了传输层的普通 `AccountSession`。
6. 平台差异只在 Shell 层（布局、导航容器）；过滤、分组、分页逻辑只有一份。

## 状态隔离

状态按生命周期分三类，新状态先判断归哪一类：

| 类别 | 载体 | 生命周期 | 例子 |
| --- | --- | --- | --- |
| 账号 | `AccountSession` + `HCAccountData`（同一账号的各个窗口共享） | 登录到 `end(reason:)` | API 客户端、WebSocket、工作区与会话列表、消息缓存、发件箱、`session.tasks` |
| 全局 | `AppEnvironment` | 整个进程 | 外观、触感、语音偏好、Live Activity 开关、`currentSession` |
| 窗口 | 窗口的 `AppStore` | 随窗口创建；账号结束时 `cancelWindowWork()` 取消其工作，随新会话重建 | 当前选中的工作区与会话、输入框、Passkey 请求、语音听写 |

- `session.id` 就是代次（`AppStore.loginGeneration`）。一个 store 只服务一个 session，「结果还属于当前账号吗」等价于 `!session.hasEnded`；同一账号内会被新请求取代的工作用 `!Task.isCancelled`、请求序号或尝试 id 判断。
- 账号级后台工作用 `session.tasks.run { }`（或带 key 的 `session.tasks.set`）登记，`end()` 一次取消；`end()` 之后 `run` 不再登记，直接返回已取消的任务。只写内存的回调不再检查代次：结束后的 store 没有客户端，写进去的内容随 store 丢弃。
- 逃出账号的副作用（钥匙串、iCloud KVS、按身份分区的 UserDefaults、角标、系统快照、Live Activity、Watch、扩展凭据）在入口处 `guard !session.hasEnded`。

`end(reason:)` 对任何原因都会：关闭任务集合，取消窗口、发件箱、中断兜底和实时引导任务，移除 iCloud 观察者，清扩展钥匙串、状态缓存、上次选择的 defaults、图片与文本解析缓存和 URL 缓存，角标归零，置空客户端与 socket，发布空的系统快照。其余按原因区分（草稿按身份存放，任何原因都不删）：

| EndReason | 钥匙串凭据 | 发件箱 | 阅读锚点 | 注销 APNs 并 logout |
| --- | --- | --- | --- | --- |
| `signOut(clearOutbox:)` | 删除 | `clearOutbox` 为真时删除 | 删除 | 是 |
| `expired`（401） | 删除 | 保留 | 保留 | 是 |
| `switch(revokeSession:)` | 保留 | 保留 | 保留 | `revokeSession` 为真时 |

## 3. 包结构与依赖方向

```text
Apps/(iOS, macOS, Watch, Widgets, ShareExtension)
        │
HappyClawFeatures      AccountSession、领域 Store、Shell、Feature 视图
        │
   ┌────┼──────────────┬──────────────┬──────────────┐
HappyClawDesignSystem  HappyClawDemo  HappyClawVoice  HappyClawDiagnostics
        │                   │              │              │
HappyClawCore          缓存、iCloud KVS、纯策略（ChatScrollPolicy 等），无 SwiftUI
        │
HappyClawKit           传输协议、Codable 模型、REST/WS、StreamTurnReducer、Keychain，无 UI、无 ASR
```

- 依赖只能自上而下。`HappyClawDesignTokens` 不依赖任何业务包。
- `HappyClawKit`、`HappyClawCore` 禁止 `import SwiftUI`，必须能在命令行秒级跑完 `swift test`。
- `HappyClawDemo` 不进 Widgets、ShareExtension、Watch 等扩展 target。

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

- `AppStore*.swift` 总行数、`isDemoMode` 出现次数、`isCurrentGeneration(` 出现次数不得超过基线。
- 单个 Swift 源文件不超过 800 行；现有超限文件列在基线里，上限只能降低。
- `HappyClawKit`、`HappyClawCore` 不得 `import SwiftUI`；Feature 视图不得出现 `.apiClient`（迁移期基线计数）。
- `state_bare_task`：State 目录下未登记、未赋值的 `Task {` / `Task.detached {` 语句数，账号级工作应改用 `session.tasks.run`。


## 6. 视觉

- Liquid Glass（`.hcLiquidGlass`）只用于浮动的导航与控制层；长文、思考与工具步骤、卡片用暖纸面（`.hcPaperCard()`）。
- 配色只来自 `HappyClawDesignTokens` 的三套方案（`orange` 默认、`teal`、`neutral`），组件不写死颜色。

## 7. 验证

```bash
swift test --package-path Packages/HappyClawKit
swift test --package-path Packages/HappyClawCore
swift test --package-path Packages/HappyClawDesignSystem
swift test --package-path Packages/HappyClawFeatures
bash ci/check_architecture_guards.sh
xcodegen generate --spec project.yml
```

开发规范见 [docs/DEVELOPMENT_GUIDELINES.md](docs/DEVELOPMENT_GUIDELINES.md)，RFC 流程见 [docs/rfcs/README.md](docs/rfcs/README.md)。
