import Foundation
import HappyClawKit

/// Rich, realistic fixture dataset spanning every HappyClaw platform domain.
/// Used by interactive Demo Mode, SwiftUI Previews, and unit tests.
public enum HappyClawFixtures {
    public static let demoUser = UserPublic(
        id: "demo-user-01",
        username: "demo",
        displayName: "HappyClaw 体验官",
        role: "admin",
        avatarEmoji: "✦",
        avatarColor: "#C96442"
    )

    public static let workspaces: [WorkspaceGroup] = [
        WorkspaceGroup(
            jid: "web:home",
            name: "HappyClaw Home",
            folder: "home",
            interactionMode: "assistant",
            workMode: "multi",
            kind: "home",
            isHome: true,
            isMyHome: true,
            executionMode: "host",
            agentProfileName: "HappyClaw",
            agentProfileAvatarEmoji: "✦",
            pinnedAt: "2026-12-05T09:00:00Z",
            lastMessageTime: "2026-12-05T11:30:00Z"
        ),
        WorkspaceGroup(
            jid: "web:ios-redesign",
            name: "iOS 26 Liquid Glass",
            folder: "happyclaw-ios",
            interactionMode: "assistant",
            workMode: "multi",
            kind: "workspace",
            isHome: false,
            isMyHome: false,
            executionMode: "host",
            agentProfileName: "iOS 架构师",
            agentProfileAvatarEmoji: "",
            lastMessageTime: "2026-12-05T10:45:00Z"
        ),
        WorkspaceGroup(
            jid: "feishu:oc_ops_daily",
            name: "研发运维群 · 飞书",
            folder: "ops-feishu",
            interactionMode: "assistant",
            workMode: "single",
            kind: "channel",
            isHome: false,
            isMyHome: false,
            executionMode: "container",
            agentProfileName: "运维值守",
            agentProfileAvatarEmoji: "⚡",
            lastMessageTime: "2026-12-05T08:15:00Z"
        ),
    ]

    public static let sessions: [SessionInfo] = [
        SessionInfo(
            id: "main",
            name: "主对话 · 架构设计与联调",
            kind: "conversation",
            status: "idle",
            createdAt: "2026-12-05T08:00:00Z",
            lastActiveAt: "2026-12-05T11:30:00Z",
            pinnedAt: "2026-12-05T08:01:00Z",
            lastMessagePreview: "已完成 4 层 SwiftPM 架构与 15 个功能模块映射",
            linkedImGroups: [
                LinkedImGroup(jid: "feishu:oc_demo_eng", name: "研发核心群")
            ]
        ),
        SessionInfo(
            id: "sess-design",
            name: "Liquid Glass 视觉验收",
            kind: "conversation",
            status: "running",
            createdAt: "2026-12-05T09:20:00Z",
            lastActiveAt: "2026-12-05T11:10:00Z",
            lastMessagePreview: "对比 Claude 暖陶土与翡翠青两套色板"
        ),
    ]

    public static let initialMessages: [ChatMessage] = [
        ChatMessage(
            id: "demo-m1",
            chatJid: "web:home#agent:main",
            sender: "demo-user-01",
            senderName: "我",
            content: "帮我检查一下当前工作区的模块划分，并汇总一下官网已经接入的能力。",
            timestamp: "2026-12-05T11:28:00Z",
            isFromMe: false
        ),
        ChatMessage(
            id: "demo-m2",
            chatJid: "web:home#agent:main",
            sender: "happyclaw",
            senderName: "HappyClaw",
            content: """
            已完成全站能力盘点，当前 iOS 客户端已与 HappyClaw Web 实现 **1:1 能力映射**：

            - **核心工作流**：流式对话、工作区与多会话隔离、AgentProfile 智能体、自动化定时任务
            - **知识与任务**：工作区持久记忆（事实/决策/经验/待办）、跨会话工作项队列
            - **扩展能力**：Skills 技能库、MCP 服务器、插件市场、IM 多渠道挂载
            - **可观测性**：Token 用量与计费统计、系统健康监控与容器运行状态

            你可以在底部液态玻璃导航栏直接切换核心页，或进入「平台」中心一键管理全部模块。
            """,
            timestamp: "2026-12-05T11:29:00Z",
            isFromMe: true,
            turnId: "demo-turn-initial",
            hasTrace: true,
            steps: [
                StreamingStep(
                    id: "st-1",
                    kind: .thinking,
                    status: .done,
                    text: "核对 18 个后端路由前缀并归类至 5 大能力域。",
                    title: "梳理 HappyClaw Web 全部路由与 REST 前缀"
                ),
                StreamingStep(
                    id: "st-2",
                    kind: .tool,
                    status: .done,
                    toolName: "workspace_feature_audit",
                    summary: "确认核心流程在原生 App 内可用，管理功能走 Web 跳转。"
                ),
            ]
        ),
    ]

    public static let agentProfiles: [AgentProfile] = [
        AgentProfile(
            id: "builtin-happyclaw",
            name: "HappyClaw",
            avatarEmoji: "✦",
            avatarColor: "#C96442",
            identityPrompt: "HappyClaw 平台内置主 Agent，负责统筹工作区、会话、自定义智能体、渠道与自动化任务。",
            soulPrompt: "克制、清晰、直接交付验证后的结果。",
            agentsPrompt: "拆解任务、并行调研与执行、遵循安全守则与交付契约。",
            toolsPrompt: "按需调用工作区工具、Workspace Memory、Automation 与 MCP 能力。",
            isBuiltIn: true,
            workspaceCount: 1,
            modelSummary: "Claude Opus 4.6 · 自适应思考",
            tags: ["内置主控", "全局编排"]
        ),
        AgentProfile(
            id: "agent-ios-architect",
            name: "iOS 架构师",
            avatarEmoji: "",
            avatarColor: "#0D9488",
            identityPrompt: "专注 Apple 平台 Swift 6、SwiftUI 与 iOS 26 Liquid Glass 体验的客户端架构师。",
            soulPrompt: "崇尚简洁分层、严格并发安全与原生质感。",
            agentsPrompt: "先对齐设计 Token 与 SwiftPM 边界，再实现可测业务模块并跑通 CI。",
            toolsPrompt: "XcodeGen、SwiftPM、GitHub Actions CI。",
            isBuiltIn: false,
            workspaceCount: 2,
            modelSummary: "Claude Sonnet 4.6 · High",
            tags: ["Swift 6", "Liquid Glass"]
        ),
        AgentProfile(
            id: "agent-ops-guard",
            name: "运维值守",
            avatarEmoji: "⚡",
            avatarColor: "#475569",
            identityPrompt: "负责服务健康检查、CI 流水线监控与异常告警分诊的自动化运维助手。",
            soulPrompt: "低噪音、只在异常时提醒，附带可执行的排障步骤。",
            agentsPrompt: "定时巡检容器与渠道连通性；空闲无异常时保持安静模式。",
            toolsPrompt: "Monitor API、飞书推送、Webhook 巡检。",
            isBuiltIn: false,
            workspaceCount: 1,
            modelSummary: "Claude Haiku 4.5 · Low",
            tags: ["安静模式", "巡检"]
        ),
    ]

    public static let automations: [AutomationItem] = [
        AutomationItem(
            id: "auto-ci-watch",
            name: "每日 CI 与 TestFlight 构建巡检",
            prompt: "检查最近 24 小时 GitHub Actions 构建状态与包体积变化，如有失败立即汇总原因。",
            status: "active",
            schedule: AutomationSchedule(kind: "cron", cronExpr: "0 9 * * 1-5", timezone: "Asia/Shanghai"),
            silentWhenIdle: true,
            nextRunAt: "明天 09:00",
            lastRunAt: "今天 09:00",
            lastRunStatus: "succeeded"
        ),
        AutomationItem(
            id: "auto-channel-health",
            name: "IM 渠道连通性保活检查",
            prompt: "巡检飞书、Telegram、Discord 渠道账号在线状态，断连超过 5 分钟发送告警。",
            status: "active",
            schedule: AutomationSchedule(kind: "interval", intervalMs: 1_800_000),
            silentWhenIdle: true,
            nextRunAt: "24 分钟后",
            lastRunAt: "6 分钟前",
            lastRunStatus: "succeeded"
        ),
        AutomationItem(
            id: "auto-weekly-digest",
            name: "每周工作区记忆整理",
            prompt: "归档已完成的待办记忆，合并重复事实并输出周度回顾。",
            status: "paused",
            schedule: AutomationSchedule(kind: "cron", cronExpr: "0 20 * * 0", timezone: "Asia/Shanghai"),
            silentWhenIdle: false,
            nextRunAt: "已暂停",
            lastRunAt: "上周日 20:00",
            lastRunStatus: "succeeded"
        ),
    ]

    public static let workItems: [WorkItem] = [
        WorkItem(
            id: "wi-1",
            title: "审批 iOS TestFlight 1.2 构建发布",
            status: "open",
            workspaceName: "iOS 26 Liquid Glass",
            summary: "CI 已通过全部单元测试与 Swift 6 严格并发编译，等待确认上传外部测试组。",
            updatedAt: "2026-12-05T11:25:00Z",
            workspaceJid: "web:ios-redesign",
            agentId: "sess-design",
            stage: "approval",
            origin: "delegated",
            originAgentId: "main",
            seq: 1,
            lastEvidence: "bash ci/run_all_tests.sh -> 8/8 SwiftPM packages passed (0 failures)",
            evidenceStatus: "present",
            artifacts: [
                "Apps/iOS/Info.plist",
                "docs/release-1.2.md",
            ],
            originSessionName: "主对话 · 架构设计与联调",
            model: "claude-opus-4-6",
            effort: "high",
            delegationDepth: 1,
            lastReport: "ready"
        ),
        WorkItem(
            id: "wi-2",
            title: "同步官网新上线的 MCP 诊断接口",
            status: "open",
            workspaceName: "HappyClaw Home",
            summary: "正在验证 /api/mcp-servers 响应字段与 iOS 客户端模型映射。",
            updatedAt: "2026-12-05T11:28:00Z",
            workspaceJid: "web:home",
            agentId: "main",
            stage: "working",
            origin: "delegated",
            originAgentId: "sess-design",
            seq: 2,
            originSessionName: "Liquid Glass 视觉验收",
            model: "claude-sonnet-4-6",
            effort: "medium",
            delegationDepth: 0,
            lastReport: "progress"
        ),
        WorkItem(
            id: "wi-3",
            title: "归档上季度渠道用量报表",
            status: "ended",
            workspaceName: "HappyClaw Home",
            summary: "已导出 CSV 并发送至飞书运维群。",
            updatedAt: "2026-12-05T10:15:00Z",
            workspaceJid: "web:home",
            agentId: "sess-design",
            stage: "ended",
            origin: "delegated",
            originAgentId: "main",
            endedAt: "2026-12-05T10:15:00Z",
            seq: 1,
            lastEvidence: nil,
            evidenceStatus: "missing",
            artifacts: [
                "reports/q4-channel-usage.csv",
            ],
            originSessionName: "主对话 · 架构设计与联调",
            model: "claude-haiku-4-5",
            delegationDepth: 0,
            lastReport: "ready",
            outcome: "completed"
        ),
        WorkItem(
            id: "wi-4",
            title: "确认暗色主题低电量渲染策略",
            status: "open",
            workspaceName: "iOS 26 Liquid Glass",
            summary: "需要确认低电量模式下是否关闭实时高亮动画。",
            updatedAt: "2026-12-05T11:20:00Z",
            workspaceJid: "web:ios-redesign",
            agentId: "main",
            stage: "answer",
            attention: "请确认是否在低电量模式下自动降频渲染？",
            origin: "team",
            seq: 2,
            evidenceStatus: "not_applicable",
            lastReport: "waiting"
        ),
    ]

    public static func workItemRecentMessages(for id: String) -> [WorkItemMessageExcerpt] {
        [
            WorkItemMessageExcerpt(
                id: "\(id)-msg-1",
                role: "user",
                senderName: "HappyClaw",
                text: "请完成检查并在 work_report 中附上实际执行的验证命令与产物清单。",
                timestamp: "2026-12-05T11:18:00Z"
            ),
            WorkItemMessageExcerpt(
                id: "\(id)-msg-2",
                role: "assistant",
                senderName: "Worker",
                text: "已执行全部 SwiftPM 单测与架构守卫检查，结果通过并已回报摘要与产物路径。",
                timestamp: "2026-12-05T11:24:30Z"
            ),
        ]
    }

    public static func memoryDreamStatus(workspaceJid: String) -> WorkspaceMemoryDreamStatus {
        WorkspaceMemoryDreamStatus(
            workspaceJid: workspaceJid,
            config: MemoryDreamConfig(enabled: true, mode: .auto, minHours: 24, minSessions: 3),
            state: MemoryDreamStateSnapshot(
                lastConsolidatedAt: "2026-12-05T03:00:00Z",
                lastMessageTimestamp: "2026-12-05T02:58:00Z",
                lastStoreRevision: 12,
                lastStatus: .changed,
                lastReason: nil,
                lastRunId: "demo-dream-run-1",
                running: false
            ),
            metrics: MemoryDreamMetrics(
                activeMemoryCount: memories.count,
                directoryChars: 680,
                directoryMaxEntries: 200,
                directoryMaxChars: 25_000,
                currentStoreRevision: 14,
                pendingSessions: 2,
                pendingOwnerMessages: 8,
                workspaceBusy: false,
                gate: MemoryDreamGateDecision(
                    allowed: false,
                    reason: "insufficient_sessions",
                    nextEligibleAt: "2026-12-06T03:00:00Z"
                )
            ),
            runs: [
                MemoryDreamRunRecord(
                    id: "demo-dream-run-1",
                    workspaceJid: workspaceJid,
                    trigger: "scheduled",
                    status: .changed,
                    reason: nil,
                    model: "claude-sonnet-4-6",
                    startedAt: "2026-12-05T02:59:10Z",
                    finishedAt: "2026-12-05T03:00:00Z",
                    summary: "合并 1 条重复架构事实，保留 4 条高价值记忆。",
                    stats: MemoryDreamRunStats(
                        activeBefore: 5,
                        activeAfter: 4,
                        sessionsScanned: 3,
                        messagesInspected: 24,
                        created: 0,
                        updated: 1,
                        superseded: 1,
                        forgotten: 0,
                        proposed: 0,
                        droppedInvalid: 0,
                        droppedUnverified: 0,
                        circuitBroken: false
                    ),
                    undoState: .available,
                    undoneAt: nil
                ),
            ]
        )
    }

    public static let memories: [WorkspaceMemoryItem] = [
        WorkspaceMemoryItem(
            id: "mem-1",
            kind: .decision,
            title: "iOS 客户端采用 4 层 SwiftPM 模块化架构",
            content: "核心会话流程留在原生 App；工作区记忆可在 App 查看，编辑与其他管理入口在 Web 打开。",
            revision: 2,
            confidence: 0.98,
            importance: 0.95,
            updatedAt: "2026-12-05"
        ),
        WorkspaceMemoryItem(
            id: "mem-2",
            kind: .fact,
            title: "HappyClaw 默认视觉色板为 Claude 暖陶土",
            content: "浅色画布 #FAF9F5，表面 #F0EEE6，主强调色 #C96442；同时内置 HappyClaw 翡翠青与极简石墨两套官方色板。",
            revision: 1,
            confidence: 0.99,
            importance: 0.9,
            updatedAt: "2026-12-05"
        ),
        WorkspaceMemoryItem(
            id: "mem-3",
            kind: .lesson,
            title: "Liquid Glass 仅用于悬浮导航与控制层",
            content: "长对话气泡与内容列表应保持干净的纸感表面，避免叠加玻璃模糊影响对比度与长时间阅读舒适度。",
            revision: 1,
            confidence: 0.95,
            importance: 0.85,
            updatedAt: "2026-12-04"
        ),
        WorkspaceMemoryItem(
            id: "mem-4",
            kind: .openLoop,
            title: "补齐 APNs 推送证书配置与静默唤醒",
            content: "待 TestFlight 首次上架审核通过后，在 Apple Developer 启用远程推送能力并对接 /api/push。",
            revision: 1,
            confidence: 0.9,
            importance: 0.8,
            updatedAt: "2026-12-05"
        ),
    ]

    public static let skills: [SkillItem] = [
        SkillItem(id: "feishu-cli-chat", name: "飞书消息与群聊", description: "读取群历史、发送交互卡片与文档协同", source: "host", enabled: true),
        SkillItem(id: "ego-browser", name: "可视化浏览器操控", description: "打开网页、填表截图与登录态协同", source: "host", enabled: true),
        SkillItem(id: "code-review-kit", name: "代码评审清单", description: "并发安全、边界条件与性能审查模板", source: "user", enabled: true),
        SkillItem(id: "release-notes", name: "发版日志生成器", description: "按 Commit 历史自动汇总中英文变更说明", source: "user", enabled: false),
    ]

    public static let mcpServers: [McpServerItem] = [
        McpServerItem(id: "mcp-happyclaw", name: "HappyClaw Platform MCP", transport: "in-process", status: "connected", enabled: true, toolCount: 28),
        McpServerItem(id: "mcp-home-assistant", name: "Home Assistant", transport: "sse", status: "connected", enabled: true, toolCount: 16),
        McpServerItem(id: "mcp-github", name: "GitHub Workspace", transport: "stdio", status: "connected", enabled: true, toolCount: 14),
    ]

    public static let plugins: [PluginItem] = [
        PluginItem(id: "official/feishu-suite", name: "Feishu Collaboration Suite", marketplace: "HappyClaw Official", description: "飞书文档、多维表格、日历与审批全套插件", enabled: true),
        PluginItem(id: "official/ios-devtools", name: "Apple Platform DevTools", marketplace: "HappyClaw Official", description: "XcodeGen、TestFlight 与 CI 构建洞察", enabled: true),
    ]

    public static let channels: [ChannelAccountItem] = [
        ChannelAccountItem(
            id: "ch-feishu",
            provider: "feishu",
            name: "飞书机器人 · 主账号",
            status: "connected",
            enabled: true,
            pairedCount: 4,
            authMode: "credentials",
            authStatus: "authorized",
            transportStatus: "connected",
            isDefault: true,
            defaultWorkspaceJid: "web:home",
            hasCredentials: true,
            connectedAt: "2026-12-05T08:00:00Z",
            domain: "feishu"
        ),
        ChannelAccountItem(
            id: "ch-telegram",
            provider: "telegram",
            name: "Telegram Bot",
            status: "connected",
            enabled: true,
            pairedCount: 2,
            authMode: "credentials",
            authStatus: "authorized",
            transportStatus: "connected",
            isDefault: true,
            hasCredentials: true,
            streamingMode: "edit"
        ),
        ChannelAccountItem(
            id: "ch-discord",
            provider: "discord",
            name: "Discord 研发频道",
            status: "disconnected",
            enabled: false,
            pairedCount: 1,
            authMode: "credentials",
            authStatus: "authorized",
            transportStatus: "disconnected",
            hasCredentials: true,
            streamingMode: "off"
        ),
    ]

    public static let imGroups: [AvailableImGroup] = [
        AvailableImGroup(
            jid: "feishu:oc_demo_eng",
            name: "研发核心群",
            channelType: "feishu",
            conversationKind: .group,
            chatMode: "group",
            accountId: "ch-feishu",
            accountName: "飞书机器人 · 主账号",
            boundAgentId: "main",
            boundSessionId: "main",
            boundMainJid: "web:home",
            boundWorkspaceJid: "web:home",
            boundTargetName: "主对话 · 架构设计与联调",
            boundWorkspaceName: "HappyClaw 主工作区",
            bindingMode: "single_context",
            routingMode: "single_session",
            replyPolicy: "source_only",
            activationMode: "when_mentioned",
            audienceMode: "everyone",
            senderAllowlistLocked: true,
            memberCount: 18
        ),
        AvailableImGroup(
            jid: "feishu:oc_demo_topic",
            name: "产品需求话题群",
            channelType: "feishu",
            conversationKind: .topic,
            chatMode: "group",
            groupMessageType: "thread",
            isThreadCapable: true,
            accountId: "ch-feishu",
            accountName: "飞书机器人 · 主账号",
            boundMainJid: "web:home",
            boundWorkspaceJid: "web:home",
            boundWorkspaceName: "HappyClaw 主工作区",
            bindingMode: "thread_map",
            routingMode: "thread_map",
            replyPolicy: "source_only",
            activationMode: "auto",
            audienceMode: "everyone",
            memberCount: 24
        ),
        AvailableImGroup(
            jid: "feishu:oc_demo_dm",
            name: "飞书私聊 · 个人助手",
            channelType: "feishu",
            conversationKind: .direct,
            chatMode: "p2p",
            accountId: "ch-feishu",
            accountName: "飞书机器人 · 主账号",
            replyPolicy: "source_only",
            activationMode: "always"
        ),
    ]

    public static let teamMounts: [TeamMountView] = [
        TeamMountView(
            channelJid: "feishu:oc_demo_eng",
            channelName: "研发核心群",
            eligible: true,
            ineligibleReason: nil,
            settings: TeamSettings(
                version: 1,
                enabled: false,
                admission: TeamAdmissionTable(
                    listedUnaddressed: .inferred,
                    unlistedAddressed: .inferred,
                    unlistedUnaddressed: .ignore
                ),
                acceptMode: .observe,
                rules: [
                    TeamRule(
                        id: "demo-rule-bug",
                        name: "线上异常排查",
                        instruction: "群里提到线上报错、崩溃日志或 500 告警时，自动进入只读排查并汇报原因。",
                        enabled: true
                    )
                ]
            ),
            routerAgentId: nil
        )
    ]

    public static let usageSummary = UsageSummary(
        totalTokens: 2_845_900,
        totalRequests: 412,
        cacheHitRate: 0.78,
        estimatedCostUSD: 14.82,
        byModel: [
            UsageModelStat(model: "claude-opus-4-6", inputTokens: 1_120_000, outputTokens: 280_000, costUSD: 9.40),
            UsageModelStat(model: "claude-sonnet-4-6", inputTokens: 980_000, outputTokens: 245_900, costUSD: 4.72),
            UsageModelStat(model: "claude-haiku-4-5", inputTokens: 170_000, outputTokens: 50_000, costUSD: 0.70),
        ]
    )

    public static let billingBalance = BillingBalance(
        planName: "HappyClaw Pro · 团队版",
        balanceDisplay: "$85.18 剩余额度",
        quotaUsedRatio: 0.34,
        autoRenew: true
    )

    public static let monitorStatus = MonitorSystemStatus(
        healthy: true,
        version: "HappyClaw v2.6.0",
        activeSessions: 2,
        activeContainers: 1,
        uptimeDisplay: "连续运行 14 天 6 小时",
        activeHostProcesses: 1,
        activeTotal: 2,
        maxConcurrentContainers: 4,
        queueLength: 1,
        uptimeSeconds: 1_231_200,
        adminHostOnlyMode: false,
        deploymentMode: "multi-user",
        claudeCodeVersions: .init(host: "2.1.40", container: "2.1.39", latest: "2.1.40"),
        groups: [
            .init(jid: "web:home", workspaceName: "HappyClaw Home", workspaceFolder: "home",
                  sessionId: "main", sessionName: "主对话 · 架构设计与联调", executionMode: "host"),
            .init(jid: "web:ios-redesign#agent:sess-design", workspaceName: "iOS 26 Liquid Glass",
                  workspaceFolder: "happyclaw-ios", sessionId: "sess-design", sessionName: "Liquid Glass 视觉验收",
                  executionMode: "host", active: true, containerName: "host-ios", selectedProviderName: "Claude"),
            .init(jid: "feishu:oc_ops_daily", workspaceName: "研发运维群 · 飞书", workspaceFolder: "ops-feishu",
                  sessionId: "main", sessionName: "主对话 · 架构设计与联调", executionMode: "container",
                  active: true, containerName: "ops-runner", ownerUsername: "demo"),
            .init(jid: "web:ios-redesign#agent:main", workspaceName: "iOS 26 Liquid Glass",
                  workspaceFolder: "happyclaw-ios", sessionId: "main", sessionName: "主对话 · 架构设计与联调",
                  executionMode: "host", pendingMessages: true, pendingTasks: 2),
        ]
    )

    public static let files: [WorkspaceFileEntry] = [
        WorkspaceFileEntry(name: "Packages", path: "Packages", type: "directory", size: nil),
        WorkspaceFileEntry(name: "App", path: "App", type: "directory", size: nil),
        WorkspaceFileEntry(name: "project.yml", path: "project.yml", type: "file", size: 2480),
        WorkspaceFileEntry(name: "ARCHITECTURE.md", path: "ARCHITECTURE.md", type: "file", size: 6120),
    ]

    public static let modelConnections: [ModelConnectionOption] = [
        ModelConnectionOption(
            id: "conn-anthropic",
            name: "Anthropic Official",
            kind: .official,
            defaultModel: "claude-opus-4-6",
            usable: true,
            needsReauth: false,
            models: [
                ModelOptionItem(
                    model: "claude-opus-4-6",
                    displayName: "Claude Opus 4.6",
                    provider: "Anthropic Official",
                    modelConfigId: "conn-anthropic",
                    connectionKind: .official,
                    contextWindow: 200_000,
                    efforts: ["low", "medium", "high", "max"],
                    defaultEffort: "high"
                ),
                ModelOptionItem(
                    model: "claude-sonnet-4-6",
                    displayName: "Claude Sonnet 4.6",
                    provider: "Anthropic Official",
                    modelConfigId: "conn-anthropic",
                    connectionKind: .official,
                    contextWindow: 200_000,
                    efforts: ["low", "medium", "high"],
                    defaultEffort: "medium"
                ),
                ModelOptionItem(
                    model: "claude-haiku-4-5",
                    displayName: "Claude Haiku 4.5",
                    provider: "Anthropic Official",
                    modelConfigId: "conn-anthropic",
                    connectionKind: .official,
                    contextWindow: 200_000
                ),
            ]
        ),
        ModelConnectionOption(
            id: "conn-relay",
            name: "团队 API 中转站",
            kind: .thirdParty,
            defaultModel: "",
            usable: true,
            needsReauth: false,
            models: [
                ModelOptionItem(
                    model: "",
                    displayName: "由中转站决定",
                    provider: "团队 API 中转站",
                    modelConfigId: "conn-relay",
                    connectionKind: .thirdParty
                ),
            ]
        ),
        ModelConnectionOption(
            id: "conn-codex",
            name: "OpenAI Codex",
            kind: .codex,
            defaultModel: "gpt-5.4",
            usable: true,
            needsReauth: false,
            models: [
                ModelOptionItem(
                    model: "gpt-5.4",
                    displayName: "GPT-5.4",
                    provider: "OpenAI Codex",
                    modelConfigId: "conn-codex",
                    connectionKind: .codex,
                    efforts: ["low", "medium", "high", "xhigh"],
                    defaultEffort: "high"
                ),
            ]
        ),
    ]

    public static let modelOptions: [ModelOptionItem] = modelConnections.flatMap(\.models)

    public static let demoModelSelectionState = SessionModelSelectionState(
        selectedModelConfigId: nil,
        selectedModel: nil,
        selectedEffort: nil,
        defaultSource: .agent,
        defaultModelConfigId: "conn-anthropic",
        defaultModel: "claude-opus-4-6",
        defaultEffort: "high",
        defaultConnectionMissing: false,
        connections: modelConnections,
        options: modelOptions
    )
}

public extension HappyClawFixtures {
    static var automationRuns: [AutomationRunRecord] {
        [AutomationRunRecord(id: "demo-failure", status: "failed", startedAt: "2026-12-06T02:00:00Z", summary: "演示：外部服务暂不可用，请检查连接后重试"),
         AutomationRunRecord(id: "demo-success", status: "success", startedAt: "2026-12-05T02:00:00Z", summary: "检查完成，已整理本周进展。")]
    }
    static func memoryVersionPage(_ item: WorkspaceMemoryItem) -> MemoryVersionPage {
        MemoryVersionPage(versions: [item, WorkspaceMemoryItem(id: item.id, kind: item.kind, title: item.title, content: "演示历史版本：" + item.content, revision: max(1, item.revision - 1))])
    }
}

public extension HappyClawFixtures {
    static func reviewText(path: String) -> String {
        if (path as NSString).pathExtension == "yml" { return "name: HappyClaw\noptions:\n  deploymentTarget: 26\n" }
        return """
        # 工作区阅读演示

        > 文件内容来自演示数据，编辑与删除已禁用。

        | 功能 | 状态 |
        | --- | --- |
        | 预览与分享 | **可用** |

        - [x] 阅读 Markdown
        - [ ] 查看 Git 变更

        ```swift
        // 欢迎使用 HappyClaw
        let count = 42
        print("Hello")
        ```

        ---

        ```mermaid
        graph LR
          A[阅读] --> B[审阅]
        ```

        $$
        E = mc^2
        $$
        """
    }
    static var gitReviewStatus: GitReviewStatus {
        GitReviewStatus(branch: "demo/review", files: [GitReviewFile(path: "Sources/App.swift", additions: 2, deletions: 1)], total_files: 1, truncated: false)
    }
    static var gitReviewDiff: GitReviewDiff {
        GitReviewDiff(diff: "diff --git a/Sources/App.swift b/Sources/App.swift\n--- a/Sources/App.swift\n+++ b/Sources/App.swift\n@@ -1,2 +1,3 @@\n import SwiftUI\n-let title = \"旧标题\"\n+let title = \"HappyClaw\"\n+let count = 42", binary: false, truncated: false)
    }
}

public extension HappyClawFixtures {
}
