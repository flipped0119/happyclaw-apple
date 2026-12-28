# HappyClaw Widgets

`HappyClawWidgets.appex` 是 HappyClaw 的统一 WidgetKit / ActivityKit / ControlWidget 系统扩展（RFC-0002 §3.4 & §4.2），挂载全部 6 个原生系统组件。

## 6 组件矩阵

| 组件 | Kind / 类型 | 支持形态 / 位置 | 数据源与新鲜度域 | 交互与深链 |
| --- | --- | --- | --- | --- |
| `HappyClawStatusWidget` | `HappyClawStatus` (`AppIntentConfiguration`) | `.systemSmall` / `.systemMedium` / `.systemLarge` / `.accessoryInline` / `.accessoryCircular` / `.accessoryRectangular` | App Group `system-snapshot.json`（`statusUpdatedAt` 独立新鲜度）+ `privacy-gate.json`；Smart Stack 评分（待处理 `90` / 运行 `60` / 过时 `10` / 空闲 `0`） | 可按工作区筛选（非可选 `.all` 哨兵实体 `id == "__all__"`）；点击直达待处理收件箱或对应会话 |
| `HappyClawActivityWidget` | `HappyClawActivity` (`AppIntentConfiguration`) | `.systemSmall` / `.systemMedium` / `.systemLarge` | App Group `system-snapshot.json`（`activityUpdatedAt` 独立新鲜度）+ `privacy-gate.json` | 展示运行中会话、Workflow 阶段进度条与后台 Worker；点击 `Link` 直达对应会话/工作项 |
| `HappyClawFleetLiveActivity` | `ActivityConfiguration(for: HCFleetActivityAttributes.self)` | Dynamic Island（紧凑态含 iOS 27 限宽适配 / 展开态 / 最小态）、锁屏卡片、Watch Smart Stack (`.small`) | APNs / 前台推送的 `HCFleetState` + `privacy-gate.json` + `fleet-avatar-look.<accountHash>.json` | 展开态与锁屏态点击 `Link` 直达具体会话/工作项；本地 `Text(timerInterval:)` 零轮询走表 |
| `HCNewChatControl` | `io.happyclaw.control.new-chat` (`ControlWidget`) | 控制中心 / 锁屏底部 / Action Button | 无快照依赖，调用 `HCOpenNewChatIntent` | 前台打开 HappyClaw 并准备新对话草稿 |
| `HCVoiceAskControl` | `io.happyclaw.control.voice-ask` (`ControlWidget`) | 控制中心 / 锁屏底部 / Action Button | 无快照依赖，调用 `HCOpenVoiceAskIntent` | 携带可信 `.trustedAppIntent` 触发打开语音提问 |
| `HCPendingInboxControl` | `io.happyclaw.control.pending-inbox` (`ControlWidget`) | 控制中心 / 锁屏底部 / Action Button | 无快照依赖，调用 `HCOpenPendingInboxIntent` | 前台打开待确认与待回答收件箱 |

## App Group 隐私门禁（Fail-Closed）

扩展进程永不接触会话凭据（不挂载共享 Keychain Group），所有明文展示均受 App Group 内 `privacy-gate.json`（硬上限 `4 KiB`、`stat` 实时感知、单 FD 限长读）保护：

- **Live Activity 7 项门禁**：`FleetLiveActivity` 渲染前经 `HCFleetLocalPrivacyGateCache.shared.allowsLiveActivityPlaintext(...)` 核验 `contentState.effectiveRedacted == false`（含 `v <= 2`）、`gate.redacted == false`、`nowMs >= gate.updatedAtMs && nowMs < gate.leaseExpiresAtMs`（防墙钟回拨）、`accountHash`、`bindingTag`、`attributes.privacyEpoch >= gate.minAllowedPrivacyEpoch`、`!revoked && allowed`。任一失败立即降级为匿名计数与中性默认头像。
- **Widgets & EntityQuery 5 项门禁 + 渲染期二次复核**：Timeline Provider、Widget `View.body` 与 `HCWorkspaceEntityQuery` 统一经 `HCWidgetPrivacyEvaluator` 复核门禁与 App Lock 状态；锁态/过期/登出时 `HCWorkspaceEntityQuery` 仅返回 `[.all]`，跨账号或跨绑定（A→B→A）旧工作区键自动失效并提示长按重选。
- **多 Entry 退让时间线**：`policy: .never`，按 `.timeIntervalSinceReferenceDate` 在 `staleAt`、明文租约到期及 App Lock 延迟到期点自动插入退让 Entry，无需后台轮询。

## 30 MB 扩展内存红线与构建约束

- **最小依赖白名单**：仅链接 `HappyClawKit` 与 `HappyClawCore`，源码仅允许 import `Foundation`、`SwiftUI`、`WidgetKit`、`ActivityKit`、`AppIntents`、`HappyClawKit`、`HappyClawCore`（严禁引入 `HappyClawFeatures`、`HappyClawDesignSystem`、`GRDB` 或 `os`）。
- **零位图 / 零重复动画**：`HCFleetAvatarFace` 全部使用纯矢量 `Canvas` / SF Symbols 绘制；`HCFleetProgressBar` 为静态胶囊进度条，无 `repeatForever` 或高频刷新动画，确保 6 组件与灵动岛并发渲染峰值内存严守 `≤ 30 MB` 红线。
- **工程生成与构建**：扩展随系统扩展开关统一生成并嵌入主 App（Stage 2 起将 `Apps/iOS/Shared/` 同时纳入 `HappyClaw` 与 `HappyClawWidgets`）：

```bash
HAPPYCLAW_SYSTEM_EXTENSIONS=YES ruby ci/generate_project.rb
```

轻量快照与隐私门禁不含 token 或消息正文；分享凭据位于独立 Keychain 访问组。
