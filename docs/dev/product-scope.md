# Apple 端与 Web 功能对照

这是开发参考，不是功能对齐清单。Apple 端只原生实现需要随身处理的流程；管理功能默认打开当前账号所连服务器的 Web 页面。范围决定见 [RFC-0001 §3.1](../rfcs/0001-architecture-reset.md) 与 [#87](https://github.com/flipped0119/happyclaw-apple/issues/87)。

| 能力 | Apple 端 | Web 目标 |
| --- | --- | --- |
| 对话、工作区与会话切换 | 原生。工作区创建、宿主目录浏览与工作区设置跳 Web | `/chat`；工作区设置从 `/chat/<folder>` 进入，均需在 Web 打开对应对话框 |
| 收件箱、工作项、通知 | 原生查看与处理提问、审批和运行状态 | — |
| 自动化 | 原生查看、启停、立即运行；新建及编辑跳 Web | `/automations`、`/automations/<id>` |
| 智能体 | 原生只读详情；新建及编辑跳 Web | `/agent-profiles?create=1`、`/agent-profiles?agent=<id>` |
| 工作区记忆 | 原生查看；新建及编辑跳 Web | `/memory?workspace=<jid>`；编辑时另带 `item=<id>` |
| 用量与计费 | 原生用量摘要；明细与计费跳 Web | `/usage`、`/billing` |
| 系统监控 | 原生本机诊断；服务器运行状态跳 Web | `/monitor` |
| Skills、MCP、Plugins | 保留入口，管理跳 Web | `/capabilities/skills`、`/capabilities/mcp`、`/capabilities/plugins` |
| 渠道账号、会话绑定与团队模式 | 保留入口，管理跳 Web | `/settings?tab=my-channels`；绑定与团队另带 `view=bindings` |
| 登录、本机设置及账号安全 | 原生登录、外观、语音、推送与 App Lock；服务端安全设置与个人资料跳 Web | `/settings?tab=security`、`/settings?tab=profile` |

运行时链接由 [`HCWebRoute`](../../Packages/HappyClawCore/Sources/HappyClawCore/WebRoute.swift) 管理。新增或调整跳转时，更新路由的测试并同步本表；不要把 Web 页面源码路径或 API 前缀重新加入原生菜单。
