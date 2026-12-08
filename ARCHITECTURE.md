# HappyClaw Apple 架构

本文描述目标架构和新增代码的落点规则。迁移过程与理由见 [RFC-0001](docs/rfcs/0001-architecture-reset.md)。
迁移期间旧的 `AppStore` 仍在，但已**冻结**：只允许删减和转发，不允许新增成员。

## 1. 产品范围

移动端不追求与 Web 1:1 对齐，只做需要随身处理的事。

| 级别 | 范围 |
| --- | --- |
| 核心（原生完整实现） | 聊天、会话列表、工作区与会话切换、通知与推送、工作项审批、自动化（查看、启停、立即运行） |
| 只读（编辑跳 Web） | 记忆、用量摘要、Agent 详情 |
| 跳 Web | Skills、MCP、Plugins、渠道账号、服务器监控、服务端安全设置、计费 |

要把新的 Web 能力搬到移动端，先说明它为什么需要随身处理；默认答案是「在 Web 打开」。
[开发用产品范围对照](docs/dev/product-scope.md) 不决定应用菜单或验收标准；菜单只使用应用内导航目标。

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
        ├── notifications     NotificationsStore（推送、未读）
        └── 屏幕模型          只读页面按需创建，随页面销毁
```

不变量：

1. 所有后台任务都挂在 `AccountSession` 的任务集合上；登出 = 取消任务 + 丢弃对象。不写逐字段清理，不加世代检查。
2. 只有 App 根部观察 `scenePhase`，只有 `SyncCoordinator` 决定重连后补拉什么。View 和 Store 不自己处理前后台。
3. View 不直接调用 API 客户端，只调 Store 的方法。
4. 领域 Store 之间不互相持有；协作由 `AccountSession` 编排，或订阅 `SyncCoordinator` 的事件。
5. 生产代码里没有 `isDemoMode`：Demo 是一个替换了传输层的普通 `AccountSession`。
6. 平台差异只在 Shell 层（布局、导航容器）；过滤、分组、分页逻辑只有一份。

## 3. 包结构与依赖方向

```text
Apps/(iOS, macOS, Widgets, ShareExtension)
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
- `HappyClawKit`、`HappyClawCore`、`HappyClawDiagnostics`、`HappyClawSession` 禁止 `import SwiftUI`，必须能在命令行秒级跑完 `swift test`；`HappyClawSession` 额外禁止 UI 框架、`HappyClawDemo` 与 `#if os(`，并通过 `FeatureRouter` 隔离跨 Feature 导航。
- `HappyClawDemo`、`HappyClawSession` 与本地写门面不进 Widgets、ShareExtension 等扩展 target。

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
- `HappyClawKit`、`HappyClawCore`、`HappyClawDiagnostics`、`HappyClawDesignTokens`、`HappyClawDesignSystem`、`HappyClawSession`、`ShareExtension`、`Widgets` 按严格白名单（`check_allowed_imports`）检查允许的 `import`；后续如需引入新的 Apple 系统框架（如 `OSLog`、`Combine`、`Compression` 等），需同步更新白名单并在 PR 中说明理由。Feature target 与扩展不得访问 `LocalStore` 写门面或跨 Feature 直接 import，Feature 视图不得出现 `.apiClient`（迁移期基线计数）。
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
swift test --package-path Packages/HappyClawDesignSystem
swift test --package-path Packages/HappyClawFeatures
bash ci/check_architecture_guards.sh
xcodegen generate --spec project.yml
```

开发规范见 [docs/DEVELOPMENT_GUIDELINES.md](docs/DEVELOPMENT_GUIDELINES.md)，RFC 流程见 [docs/rfcs/README.md](docs/rfcs/README.md)。
