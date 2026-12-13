import Foundation

// MARK: - Agent Profiles (/api/agent-profiles)

public struct AgentProfile: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let avatarEmoji: String?
    public let avatarColor: String?
    public let identityPrompt: String?
    public let soulPrompt: String?
    public let agentsPrompt: String?
    public let toolsPrompt: String?
    public let isBuiltIn: Bool
    public let workspaceCount: Int
    public let modelSummary: String?
    public let tags: [String]
    public let updatedAt: String?

    public var modelConfigId: String? = nil
    public var model: String? = nil
    public var promptMode: String? = nil
    public var runtimePolicy: HCJSON? = nil

    enum CodingKeys: String, CodingKey {
        case modelConfigId = "model_config_id"
        case promptMode = "prompt_mode"
        case runtimePolicy = "runtime_policy"
        case id, name, tags, model
        case avatarEmoji = "avatar_emoji"
        case avatarColor = "avatar_color"
        case identityPrompt = "identity_prompt"
        case soulPrompt = "soul_prompt"
        case agentsPrompt = "agents_prompt"
        case toolsPrompt = "tools_prompt"
        case isBuiltIn = "is_built_in"
        case isDefault = "is_default"
        case workspaceCount = "workspace_count"
        case modelSummary = "model_summary"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        name: String,
        avatarEmoji: String? = "✦",
        avatarColor: String? = nil,
        identityPrompt: String? = nil,
        soulPrompt: String? = nil,
        agentsPrompt: String? = nil,
        toolsPrompt: String? = nil,
        isBuiltIn: Bool = false,
        workspaceCount: Int = 0,
        modelSummary: String? = nil,
        tags: [String] = [],
        updatedAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.avatarEmoji = avatarEmoji
        self.avatarColor = avatarColor
        self.identityPrompt = identityPrompt
        self.soulPrompt = soulPrompt
        self.agentsPrompt = agentsPrompt
        self.toolsPrompt = toolsPrompt
        self.isBuiltIn = isBuiltIn
        self.workspaceCount = workspaceCount
        self.modelSummary = modelSummary
        self.tags = tags
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        avatarEmoji = try c.decodeIfPresent(String.self, forKey: .avatarEmoji)
        avatarColor = try c.decodeIfPresent(String.self, forKey: .avatarColor)
        identityPrompt = try c.decodeIfPresent(String.self, forKey: .identityPrompt)
        soulPrompt = try c.decodeIfPresent(String.self, forKey: .soulPrompt)
        agentsPrompt = try c.decodeIfPresent(String.self, forKey: .agentsPrompt)
        toolsPrompt = try c.decodeIfPresent(String.self, forKey: .toolsPrompt)
        let builtIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn)
        let isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault)
        isBuiltIn = builtIn ?? isDefault ?? false
        workspaceCount = try c.decodeIfPresent(Int.self, forKey: .workspaceCount) ?? 0
        let summary = try c.decodeIfPresent(String.self, forKey: .modelSummary)
        let rawModel = try c.decodeIfPresent(String.self, forKey: .model)
        model = rawModel
        modelConfigId = try c.decodeIfPresent(String.self, forKey: .modelConfigId)
        promptMode = try c.decodeIfPresent(String.self, forKey: .promptMode)
        runtimePolicy = try c.decodeIfPresent(HCJSON.self, forKey: .runtimePolicy)
        modelSummary = summary ?? rawModel
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(modelConfigId, forKey: .modelConfigId)
        try c.encodeIfPresent(promptMode, forKey: .promptMode)
        try c.encodeIfPresent(runtimePolicy, forKey: .runtimePolicy)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(avatarEmoji, forKey: .avatarEmoji)
        try c.encodeIfPresent(avatarColor, forKey: .avatarColor)
        try c.encodeIfPresent(identityPrompt, forKey: .identityPrompt)
        try c.encodeIfPresent(soulPrompt, forKey: .soulPrompt)
        try c.encodeIfPresent(agentsPrompt, forKey: .agentsPrompt)
        try c.encodeIfPresent(toolsPrompt, forKey: .toolsPrompt)
        try c.encode(isBuiltIn, forKey: .isBuiltIn)
        try c.encode(workspaceCount, forKey: .workspaceCount)
        try c.encodeIfPresent(modelSummary, forKey: .modelSummary)
        try c.encode(tags, forKey: .tags)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}

// MARK: - Automations & Work Items (/api/automations, /api/work-items)

public struct AutomationSchedule: Codable, Sendable, Equatable {
    public let kind: String
    public let cronExpr: String?
    public let intervalMs: Int?
    public let runAt: String?
    public let timezone: String?

    public init(
        kind: String,
        cronExpr: String? = nil,
        intervalMs: Int? = nil,
        runAt: String? = nil,
        timezone: String? = nil
    ) {
        self.kind = kind
        self.cronExpr = cronExpr
        self.intervalMs = intervalMs
        self.runAt = runAt
        self.timezone = timezone
    }

    public var displaySummary: String {
        switch kind {
        case "cron":
            return cronExpr.map { HCCronHumanizer.describe($0) ?? $0 } ?? "Cron 计划"
        case "interval":
            if let ms = intervalMs {
                let mins = max(1, ms / 60_000)
                if mins % 1440 == 0 { return mins == 1440 ? "每天" : "每 \(mins / 1440) 天" }
                if mins % 60 == 0 { return mins == 60 ? "每小时" : "每 \(mins / 60) 小时" }
                return "每 \(mins) 分钟"
            }
            return "定时间隔"
        case "once":
            return runAt ?? "单次执行"
        default:
            return "手动触发"
        }
    }
}

public struct AutomationItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let prompt: String?
    public let status: String
    public let schedule: AutomationSchedule?
    public let silentWhenIdle: Bool
    public let nextRunAt: String?
    public let lastRunAt: String?
    public let lastRunStatus: String?
    public let workspaceJid: String?
    public let revision: Int?

    public var sessionMode: String? = nil
    public var targetSessionJid: String? = nil
    public var execution: String? = nil
    public var stopWhen: String? = nil
    public var endAt: String? = nil

    public var isActive: Bool {
        status == "active" || status == "enabled" || status == "running"
    }

    public init(
        id: String,
        name: String,
        prompt: String? = nil,
        status: String = "active",
        schedule: AutomationSchedule? = nil,
        silentWhenIdle: Bool = false,
        nextRunAt: String? = nil,
        lastRunAt: String? = nil,
        lastRunStatus: String? = nil,
        workspaceJid: String? = nil,
        revision: Int? = 1
    ) {
        self.id = id
        self.name = name
        self.prompt = prompt
        self.status = status
        self.schedule = schedule
        self.silentWhenIdle = silentWhenIdle
        self.nextRunAt = nextRunAt
        self.lastRunAt = lastRunAt
        self.lastRunStatus = lastRunStatus
        self.workspaceJid = workspaceJid
        self.revision = revision
    }

    enum CodingKeys: String, CodingKey {
        case id, name, prompt, scriptCommand, status, schedule, revision, sessionMode, targetSessionJid, execution, stopWhen, endAt
        case silentWhenIdle, nextRunAt, nextFireAt, lastRunAt, lastFiredAt, lastRunStatus, workspaceJid
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        let rawPrompt = try c.decodeIfPresent(String.self, forKey: .prompt)
        let rawScript = try c.decodeIfPresent(String.self, forKey: .scriptCommand)
        if let rawPrompt, !rawPrompt.isEmpty {
            prompt = rawPrompt
        } else if let rawScript, !rawScript.isEmpty {
            prompt = rawScript
        } else {
            prompt = rawPrompt
        }
        sessionMode = try c.decodeIfPresent(String.self, forKey: .sessionMode)
        targetSessionJid = try c.decodeIfPresent(String.self, forKey: .targetSessionJid)
        execution = try c.decodeIfPresent(String.self, forKey: .execution)
        stopWhen = try c.decodeIfPresent(String.self, forKey: .stopWhen)
        endAt = try c.decodeIfPresent(String.self, forKey: .endAt)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "active"
        schedule = try c.decodeIfPresent(AutomationSchedule.self, forKey: .schedule)
        silentWhenIdle = try c.decodeIfPresent(Bool.self, forKey: .silentWhenIdle) ?? false
        let nextRun = try c.decodeIfPresent(String.self, forKey: .nextRunAt)
        let nextFire = try c.decodeIfPresent(String.self, forKey: .nextFireAt)
        nextRunAt = nextRun ?? nextFire
        let lastRun = try c.decodeIfPresent(String.self, forKey: .lastRunAt)
        let lastFire = try c.decodeIfPresent(String.self, forKey: .lastFiredAt)
        lastRunAt = lastRun ?? lastFire
        lastRunStatus = try c.decodeIfPresent(String.self, forKey: .lastRunStatus)
        workspaceJid = try c.decodeIfPresent(String.self, forKey: .workspaceJid)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(sessionMode, forKey: .sessionMode)
        try c.encodeIfPresent(targetSessionJid, forKey: .targetSessionJid)
        try c.encodeIfPresent(execution, forKey: .execution)
        try c.encodeIfPresent(stopWhen, forKey: .stopWhen)
        try c.encodeIfPresent(endAt, forKey: .endAt)
        try c.encodeIfPresent(prompt, forKey: .prompt)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(schedule, forKey: .schedule)
        try c.encode(silentWhenIdle, forKey: .silentWhenIdle)
        try c.encodeIfPresent(nextRunAt, forKey: .nextRunAt)
        try c.encodeIfPresent(lastRunAt, forKey: .lastRunAt)
        try c.encodeIfPresent(lastRunStatus, forKey: .lastRunStatus)
        try c.encodeIfPresent(workspaceJid, forKey: .workspaceJid)
        try c.encodeIfPresent(revision, forKey: .revision)
    }
}

public struct AutomationRunRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let status: String
    public let startedAt: String?
    public let finishedAt: String?
    public let summary: String?
    public let silenced: Bool
    public var sessionJid: String? = nil
    public var readAt: String? = nil
    public var failure: String? = nil
    public var isRunning: Bool { status == "running" || status == "queued" }
    public var isFailure: Bool { ["failed", "interrupted", "missed"].contains(status) }

    public init(
        id: String,
        status: String,
        startedAt: String? = nil,
        finishedAt: String? = nil,
        summary: String? = nil,
        silenced: Bool = false
    ) {
        self.id = id
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.summary = summary
        self.silenced = silenced
    }

    enum CodingKeys: String, CodingKey {
        case id, status, startedAt, firedAt, createdAt, finishedAt, summary, resultText, error, silenced, sessionJid, readAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "completed"
        let started = try c.decodeIfPresent(String.self, forKey: .startedAt)
        let fired = try c.decodeIfPresent(String.self, forKey: .firedAt)
        let created = try c.decodeIfPresent(String.self, forKey: .createdAt)
        startedAt = started ?? fired ?? created
        finishedAt = try c.decodeIfPresent(String.self, forKey: .finishedAt)
        let rawSummary = try c.decodeIfPresent(String.self, forKey: .summary)
        let resultText = try c.decodeIfPresent(String.self, forKey: .resultText)
        let errText = try c.decodeIfPresent(String.self, forKey: .error)
        failure = errText
        sessionJid = try c.decodeIfPresent(String.self, forKey: .sessionJid)
        readAt = try c.decodeIfPresent(String.self, forKey: .readAt)
        summary = rawSummary ?? resultText ?? errText
        silenced = try c.decodeIfPresent(Bool.self, forKey: .silenced) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(startedAt, forKey: .startedAt)
        try c.encodeIfPresent(finishedAt, forKey: .finishedAt)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encode(silenced, forKey: .silenced)
        try c.encodeIfPresent(failure, forKey: .error)
        try c.encodeIfPresent(sessionJid, forKey: .sessionJid)
        try c.encodeIfPresent(readAt, forKey: .readAt)
    }
}

public struct WorkItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let status: String
    public let workspaceName: String?
    public let summary: String?
    public let updatedAt: String?
    public var workspaceJid: String? = nil
    public var agentId: String? = nil
    public var stage: String? = nil
    public var attention: String? = nil
    public var origin: String? = nil
    public var originAgentId: String? = nil
    public var endedAt: String? = nil
    public var seq: Int = 0

    public var isDelegated: Bool { origin == "delegated" }
    public var isOpen: Bool { !isEnded }
    public var needsApproval: Bool { stage == "approval" || status == "waiting_human" }
    public var isEnded: Bool { status == "ended" || status == "completed" || stage == "ended" || stage == "stopped" }
    public var stageLabel: String {
        switch stage ?? status {
        case "approval", "waiting_human": return "待批准"
        case "answer": return "等你回答"
        case "blocked": return "受阻"
        case "failed": return "失败"
        case "stopped": return "已停止"
        case "ready": return "已完成"
        case "working", "running", "open": return "工作中"
        case "idle": return "等待中"
        case "ended", "completed": return "已结束"
        default: return status
        }
    }
    public init(
        id: String,
        title: String,
        status: String,
        workspaceName: String? = nil,
        summary: String? = nil,
        updatedAt: String? = nil,
        workspaceJid: String? = nil,
        agentId: String? = nil,
        stage: String? = nil,
        attention: String? = nil,
        origin: String? = nil,
        originAgentId: String? = nil,
        endedAt: String? = nil,
        seq: Int = 0
    ) {
        self.id = id; self.title = title; self.status = status
        self.workspaceName = workspaceName; self.summary = summary; self.updatedAt = updatedAt
        self.workspaceJid = workspaceJid; self.agentId = agentId; self.stage = stage; self.attention = attention
        self.origin = origin; self.originAgentId = originAgentId; self.endedAt = endedAt; self.seq = seq
    }
    enum CodingKeys: String, CodingKey {
        case id, title, status, workspaceName, summary, lastSummary, updatedAt, workspaceJid, agentId, stage, attention
        case origin, originAgentId, parentSessionId, endedAt, seq
        case workspaceJidSnake = "workspace_jid"
        case agentIdSnake = "agent_id"
        case originAgentIdSnake = "origin_agent_id"
        case parentSessionIdSnake = "parent_session_id"
        case lastSummarySnake = "last_summary"
        case endedAtSnake = "ended_at"
        case updatedAtSnake = "updated_at"
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        status = try c.decode(String.self, forKey: .status)
        workspaceName = try c.decodeIfPresent(String.self, forKey: .workspaceName)
        summary = try c.decodeIfPresent(String.self, forKey: .lastSummary)
            ?? c.decodeIfPresent(String.self, forKey: .lastSummarySnake)
            ?? c.decodeIfPresent(String.self, forKey: .summary)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
            ?? c.decodeIfPresent(String.self, forKey: .updatedAtSnake)
        workspaceJid = try c.decodeIfPresent(String.self, forKey: .workspaceJid)
            ?? c.decodeIfPresent(String.self, forKey: .workspaceJidSnake)
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId)
            ?? c.decodeIfPresent(String.self, forKey: .agentIdSnake)
        stage = try c.decodeIfPresent(String.self, forKey: .stage)
        attention = try c.decodeIfPresent(String.self, forKey: .attention)
        origin = try c.decodeIfPresent(String.self, forKey: .origin)
        originAgentId = try c.decodeIfPresent(String.self, forKey: .originAgentId)
            ?? c.decodeIfPresent(String.self, forKey: .originAgentIdSnake)
            ?? c.decodeIfPresent(String.self, forKey: .parentSessionId)
            ?? c.decodeIfPresent(String.self, forKey: .parentSessionIdSnake)
        endedAt = try c.decodeIfPresent(String.self, forKey: .endedAt)
            ?? c.decodeIfPresent(String.self, forKey: .endedAtSnake)
        seq = try c.decodeIfPresent(Int.self, forKey: .seq) ?? 0
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title); try c.encode(status, forKey: .status)
        try c.encodeIfPresent(workspaceName, forKey: .workspaceName); try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt); try c.encodeIfPresent(workspaceJid, forKey: .workspaceJid)
        try c.encodeIfPresent(agentId, forKey: .agentId); try c.encodeIfPresent(stage, forKey: .stage)
        try c.encodeIfPresent(attention, forKey: .attention); try c.encodeIfPresent(origin, forKey: .origin)
        try c.encodeIfPresent(originAgentId, forKey: .originAgentId); try c.encodeIfPresent(endedAt, forKey: .endedAt)
        try c.encode(seq, forKey: .seq)
    }
}

// MARK: - Workspace Memory (/api/memory)

public enum MemoryKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case fact
    case decision
    case lesson
    case openLoop = "open_loop"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fact: return "事实"
        case .decision: return "决策"
        case .lesson: return "经验"
        case .openLoop: return "待办"
        }
    }
}

public struct WorkspaceMemoryItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let kind: MemoryKind
    public let title: String
    public let content: String
    public let revision: Int
    public let confidence: Double?
    public let importance: Double?
    public let updatedAt: String?
    public let status: String?

    public init(
        id: String,
        kind: MemoryKind,
        title: String,
        content: String,
        revision: Int = 1,
        confidence: Double? = nil,
        importance: Double? = nil,
        updatedAt: String? = nil,
        status: String? = "active"
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.content = content
        self.revision = revision
        self.confidence = confidence
        self.importance = importance
        self.updatedAt = updatedAt
        self.status = status
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, content, revision, confidence, importance, status
        case updatedAt = "updated_at"
        case updatedAtCamel = "updatedAt"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = (try? c.decode(MemoryKind.self, forKey: .kind)) ?? .fact
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名记忆"
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence)
        importance = try c.decodeIfPresent(Double.self, forKey: .importance)
        let camel = try c.decodeIfPresent(String.self, forKey: .updatedAtCamel)
        let snake = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        updatedAt = camel ?? snake
        status = try c.decodeIfPresent(String.self, forKey: .status)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(title, forKey: .title)
        try c.encode(content, forKey: .content)
        try c.encode(revision, forKey: .revision)
        try c.encodeIfPresent(confidence, forKey: .confidence)
        try c.encodeIfPresent(importance, forKey: .importance)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(status, forKey: .status)
    }
}

// MARK: - Capabilities: Skills, MCP Servers, Plugins, Channels

public struct SkillItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let description: String?
    public let source: String?
    public let enabled: Bool

    public init(id: String, name: String, description: String? = nil, source: String? = "user", enabled: Bool = true) {
        self.id = id
        self.name = name
        self.description = description
        self.source = source
        self.enabled = enabled
    }
}

public struct McpServerItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let transport: String?
    public let status: String?
    public let enabled: Bool
    public let toolCount: Int?
    /// Runtime-policy reference (`system:<id>` or `user:<id>`) the server
    /// reports as `sourceKey`. Optional so cached payloads keep decoding.
    public let sourceKey: String?

    public init(
        id: String,
        name: String,
        transport: String? = "stdio",
        status: String? = "connected",
        enabled: Bool = true,
        toolCount: Int? = nil,
        sourceKey: String? = nil
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.status = status
        self.enabled = enabled
        self.toolCount = toolCount
        self.sourceKey = sourceKey
    }

}

public struct PluginItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let marketplace: String?
    public let description: String?
    public let enabled: Bool

    public init(id: String, name: String, marketplace: String? = nil, description: String? = nil, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.marketplace = marketplace
        self.description = description
        self.enabled = enabled
    }
}

public struct ChannelAccountItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let provider: String
    public let name: String
    public let status: String
    public let enabled: Bool
    public let pairedCount: Int
    public let authMode: String?
    public let authStatus: String?
    public let transportStatus: String?
    public let isDefault: Bool?
    public let defaultWorkspaceJid: String?
    public let hasCredentials: Bool?
    public let isLegacyDefault: Bool?
    public let lastError: String?
    public let connectedAt: String?
    public let domain: String?
    public let streamingMode: String?
    public let bypassProxy: Bool?
    public let phoneNumber: String?

    public init(
        id: String,
        provider: String,
        name: String,
        status: String = "connected",
        enabled: Bool = true,
        pairedCount: Int = 0,
        authMode: String? = nil,
        authStatus: String? = nil,
        transportStatus: String? = nil,
        isDefault: Bool? = nil,
        defaultWorkspaceJid: String? = nil,
        hasCredentials: Bool? = nil,
        isLegacyDefault: Bool? = nil,
        lastError: String? = nil,
        connectedAt: String? = nil,
        domain: String? = nil,
        streamingMode: String? = nil,
        bypassProxy: Bool? = nil,
        phoneNumber: String? = nil
    ) {
        self.id = id
        self.provider = provider
        self.name = name
        self.status = status
        self.enabled = enabled
        self.pairedCount = pairedCount
        self.authMode = authMode
        self.authStatus = authStatus
        self.transportStatus = transportStatus
        self.isDefault = isDefault
        self.defaultWorkspaceJid = defaultWorkspaceJid
        self.hasCredentials = hasCredentials
        self.isLegacyDefault = isLegacyDefault
        self.lastError = lastError
        self.connectedAt = connectedAt
        self.domain = domain
        self.streamingMode = streamingMode
        self.bypassProxy = bypassProxy
        self.phoneNumber = phoneNumber
    }



    public func withTransportStatus(
        _ transportStatus: String,
        lastError: OptionalPatchValue<String>,
        connectedAt: String?
    ) -> ChannelAccountItem {
        let resolvedLastError: String?
        switch lastError {
        case .unchanged:
            resolvedLastError = self.lastError
        case .clear:
            resolvedLastError = nil
        case let .set(value):
            resolvedLastError = value
        }
        return ChannelAccountItem(
            id: id,
            provider: provider,
            name: name,
            status: transportStatus,
            enabled: enabled,
            pairedCount: pairedCount,
            authMode: authMode,
            authStatus: authStatus,
            transportStatus: transportStatus,
            isDefault: isDefault,
            defaultWorkspaceJid: defaultWorkspaceJid,
            hasCredentials: hasCredentials,
            isLegacyDefault: isLegacyDefault,
            lastError: resolvedLastError,
            connectedAt: connectedAt ?? self.connectedAt,
            domain: domain,
            streamingMode: streamingMode,
            bypassProxy: bypassProxy,
            phoneNumber: phoneNumber
        )
    }
}

// MARK: - Observability: Usage, Billing, Monitor

public struct UsageModelStat: Codable, Sendable, Identifiable, Equatable {
    public var id: String { model }
    public let model: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let costUSD: Double?

    public var totalTokens: Int { inputTokens + outputTokens }

    public init(model: String, inputTokens: Int, outputTokens: Int, costUSD: Double? = nil) {
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.costUSD = costUSD
    }
}

public struct UsageSummary: Codable, Sendable, Equatable {
    public let totalTokens: Int
    public let totalRequests: Int
    public let cacheHitRate: Double?
    public let estimatedCostUSD: Double?
    public let byModel: [UsageModelStat]

    public init(
        totalTokens: Int,
        totalRequests: Int,
        cacheHitRate: Double? = nil,
        estimatedCostUSD: Double? = nil,
        byModel: [UsageModelStat] = []
    ) {
        self.totalTokens = totalTokens
        self.totalRequests = totalRequests
        self.cacheHitRate = cacheHitRate
        self.estimatedCostUSD = estimatedCostUSD
        self.byModel = byModel
    }
}

public struct BillingBalance: Codable, Sendable, Equatable {
    public let planName: String
    public let balanceDisplay: String
    public let quotaUsedRatio: Double
    public let autoRenew: Bool

    public init(planName: String, balanceDisplay: String, quotaUsedRatio: Double, autoRenew: Bool = true) {
        self.planName = planName
        self.balanceDisplay = balanceDisplay
        self.quotaUsedRatio = quotaUsedRatio
        self.autoRenew = autoRenew
    }
}

public struct MonitorSystemStatus: Codable, Sendable, Equatable {
    public let healthy: Bool
    public let version: String
    public let activeSessions: Int
    public let activeContainers: Int
    public let uptimeDisplay: String

    public init(
        healthy: Bool,
        version: String,
        activeSessions: Int,
        activeContainers: Int,
        uptimeDisplay: String
    ) {
        self.healthy = healthy
        self.version = version
        self.activeSessions = activeSessions
        self.activeContainers = activeContainers
        self.uptimeDisplay = uptimeDisplay
    }
}

// MARK: - Model Selection

public enum ModelConnectionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case official
    case thirdParty = "third_party"
    case codex

    public var badgeTitle: String {
        switch self {
        case .official: return "官方"
        case .thirdParty: return "中转"
        case .codex: return "Codex"
        }
    }
}

public enum ModelDefaultSource: String, Codable, Sendable, Equatable {
    case agent
    case ownerMain = "owner_main"
    case systemMain = "system_main"
    case workspaceEnv = "workspace_env"
    case none

    public var displayLabel: String {
        switch self {
        case .agent: return "智能体默认"
        case .ownerMain: return "跟随主智能体"
        case .systemMain: return "跟随主 HappyClaw"
        case .workspaceEnv: return "工作区环境变量"
        case .none: return "未选择模型"
        }
    }
}

public struct ModelOptionItem: Codable, Sendable, Identifiable, Equatable {
    public var id: String { "\(modelConfigId ?? provider ?? "default"):\(model)" }
    public let modelConfigId: String?
    public let model: String
    public let displayName: String
    public let provider: String?
    public let connectionKind: ModelConnectionKind
    public let contextWindow: Int?
    public let efforts: [String]
    public let defaultEffort: String?
    public let effortsSource: String?
    public let usable: Bool
    public let needsReauth: Bool

    public var isRelayPassthrough: Bool {
        model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var formattedContextWindow: String? {
        guard let contextWindow, contextWindow > 0 else { return nil }
        if contextWindow >= 1_000_000 {
            let m = Double(contextWindow) / 1_000_000.0
            if m.rounded() == m {
                return "\(Int(m))M"
            }
            return String(format: "%.1fM", m)
        }
        if contextWindow >= 1_000 {
            return "\(contextWindow / 1_000)k"
        }
        return "\(contextWindow)"
    }

    public init(
        model: String,
        displayName: String,
        provider: String? = nil,
        modelConfigId: String? = nil,
        connectionKind: ModelConnectionKind = .official,
        contextWindow: Int? = nil,
        efforts: [String] = [],
        defaultEffort: String? = nil,
        effortsSource: String? = nil,
        usable: Bool = true,
        needsReauth: Bool = false
    ) {
        self.modelConfigId = modelConfigId
        self.model = model
        self.displayName = displayName
        self.provider = provider
        self.connectionKind = connectionKind
        self.contextWindow = contextWindow
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.effortsSource = effortsSource
        self.usable = usable
        self.needsReauth = needsReauth
    }
}

public struct ModelConnectionOption: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let kind: ModelConnectionKind
    public let defaultModel: String?
    public let usable: Bool
    public let needsReauth: Bool
    public let models: [ModelOptionItem]

    public init(
        id: String,
        name: String,
        kind: ModelConnectionKind,
        defaultModel: String? = nil,
        usable: Bool = true,
        needsReauth: Bool = false,
        models: [ModelOptionItem] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.defaultModel = defaultModel
        self.usable = usable
        self.needsReauth = needsReauth
        self.models = models
    }
}

public struct SessionModelSelectionState: Sendable, Equatable {
    public let selectedModelConfigId: String?
    public let selectedModel: String?
    public let selectedEffort: String?
    public let defaultSource: ModelDefaultSource
    public let defaultModelConfigId: String?
    public let defaultModel: String?
    public let defaultEffort: String?
    public let defaultConnectionMissing: Bool
    public let connections: [ModelConnectionOption]
    public let options: [ModelOptionItem]

    public var effectiveModelConfigId: String? { selectedModelConfigId ?? defaultModelConfigId }
    public var effectiveModel: String? {
        if selectedModelConfigId != nil {
            return selectedModel
        }
        return selectedModel ?? defaultModel
    }
    public var effectiveEffort: String? {
        selectedEffort
            ?? defaultEffort
            ?? activeOption?.defaultEffort
            ?? (activeOption?.efforts.count == 1 ? activeOption?.efforts.first : nil)
            ?? activeOption.flatMap { Self.effortSuffix(of: $0.model) }
    }
    public var isCustomSelection: Bool { selectedModelConfigId != nil }

    public var activeConnection: ModelConnectionOption? {
        guard let configId = effectiveModelConfigId else { return nil }
        return connections.first(where: { $0.id == configId })
    }

    public var activeOption: ModelOptionItem? {
        if let configId = effectiveModelConfigId {
            let targetModel = effectiveModel ?? ""
            if let exact = options.first(where: { $0.modelConfigId == configId && $0.model == targetModel }) {
                return exact
            }
            let normalizedTarget = Self.normalizedEffortModelId(targetModel)
            if !normalizedTarget.isEmpty,
               let normalizedMatch = options.first(where: {
                   $0.modelConfigId == configId && Self.normalizedEffortModelId($0.model) == normalizedTarget
               }) {
                return normalizedMatch
            }
            if targetModel.isEmpty,
               let passthrough = options.first(where: { $0.modelConfigId == configId && $0.isRelayPassthrough }) {
                return passthrough
            }
            if let firstInConn = options.first(where: { $0.modelConfigId == configId }) {
                return firstInConn
            }
        }
        if let effectiveModel, !effectiveModel.isEmpty {
            if let exact = options.first(where: { $0.model == effectiveModel }) {
                return exact
            }
            let normalizedTarget = Self.normalizedEffortModelId(effectiveModel)
            return options.first(where: { Self.normalizedEffortModelId($0.model) == normalizedTarget })
        }
        return nil
    }

    public var availableEfforts: [String] {
        guard let opt = activeOption else { return [] }
        if !opt.efforts.isEmpty {
            return opt.efforts
        }
        // Matches HappyClaw Web: when a custom model has unknown effort metadata (`effortsSource == "none"`),
        // allow selecting any of the 5 canonical reasoning levels instead of hiding the selector.
        if opt.effortsSource == "none" {
            return ["low", "medium", "high", "xhigh", "max"]
        }
        return []
    }

    /// Represents a selectable reasoning-effort target, either changing the effort of the
    /// active model directly (`targetModel == nil`) or seamlessly switching to a sibling
    /// effort-suffixed model variant in the same connection (e.g. `gemini-4-neon-low/medium/high`).
    public struct EffortSwitchTarget: Identifiable, Sendable, Equatable {
        public let effort: String
        public let modelConfigId: String?
        public let targetModel: String?
        public let passEffort: Bool
        public let isCurrent: Bool

        public var id: String { "\(effort)::\(targetModel ?? "")" }

        public init(
            effort: String,
            modelConfigId: String?,
            targetModel: String?,
            passEffort: Bool = true,
            isCurrent: Bool
        ) {
            self.effort = effort
            self.modelConfigId = modelConfigId
            self.targetModel = targetModel
            self.passEffort = passEffort
            self.isCurrent = isCurrent
        }
    }

    /// Resolves all user-switchable effort targets for the active model.
    /// When the active model only declares a single fixed effort (e.g. `gemini-4-neon-high` -> `["high"]`),
    /// automatically discovers sibling `-low`/`-medium`/`-high`/`-xhigh`/`-max` variants inside the same
    /// connection so the user can switch reasoning intensity with one tap.
    public var effortSwitchTargets: [EffortSwitchTarget] {
        let canonicalOrder = ["low", "medium", "high", "xhigh", "max"]
        let ownEfforts = availableEfforts
        let currentEff = effectiveEffort

        if ownEfforts.count > 1 {
            return ownEfforts.map { eff in
                EffortSwitchTarget(
                    effort: eff,
                    modelConfigId: effectiveModelConfigId,
                    targetModel: nil,
                    isCurrent: eff == currentEff
                )
            }
        }

        // Check for sibling effort-suffixed models in the same connection (e.g. `<base>-low`, `<base>-medium`, `<base>-high`).
        if let active = activeOption,
           let basePrefix = Self.stripEffortSuffix(from: active.model) {
            let siblings = options.filter { opt in
                opt.modelConfigId == active.modelConfigId
                    && opt.usable
                    && Self.stripEffortSuffix(from: opt.model) == basePrefix
            }
            var byEffort: [String: ModelOptionItem] = [:]
            for sib in siblings {
                if let suff = Self.effortSuffix(of: sib.model) {
                    byEffort[suff] = sib
                }
            }
            if byEffort.count > 1 {
                return canonicalOrder.compactMap { eff in
                    guard let sib = byEffort[eff] else { return nil }
                    return EffortSwitchTarget(
                        effort: eff,
                        modelConfigId: sib.modelConfigId,
                        targetModel: sib.model,
                        passEffort: sib.efforts.contains(eff),
                        isCurrent: sib.model == active.model
                    )
                }
            }
        }

        return ownEfforts.map { eff in
            EffortSwitchTarget(
                effort: eff,
                modelConfigId: effectiveModelConfigId,
                targetModel: nil,
                isCurrent: eff == currentEff
            )
        }
    }

    private static let knownEffortSuffixes = ["xhigh", "medium", "high", "low", "max"]

    private static func normalizedEffortModelId(_ modelId: String) -> String {
        let lower = modelId.lowercased()
        return lower.hasSuffix("[1m]") ? String(lower.dropLast(4)) : lower
    }

    private static func effortSuffix(of modelId: String) -> String? {
        let normalized = normalizedEffortModelId(modelId)
        for suffix in knownEffortSuffixes {
            if normalized.hasSuffix("-\(suffix)") {
                return suffix
            }
        }
        return nil
    }

    private static func stripEffortSuffix(from modelId: String) -> String? {
        let normalized = normalizedEffortModelId(modelId)
        guard let suffix = effortSuffix(of: normalized) else { return nil }
        let prefix = String(normalized.dropLast(suffix.count + 1))
        return prefix.isEmpty ? nil : prefix
    }

    public var triggerLabel: String {
        if isCustomSelection {
            if let activeOption {
                if activeOption.isRelayPassthrough {
                    return activeConnection?.name ?? activeOption.provider ?? "中转站默认"
                }
                return activeOption.displayName
            }
            if let selectedModel, !selectedModel.isEmpty {
                return selectedModel
            }
            if let activeConnection {
                return activeConnection.name
            }
            return "自定义模型"
        }

        if defaultConnectionMissing {
            return "默认连接失效"
        }
        if let activeOption {
            if activeOption.isRelayPassthrough {
                return activeConnection?.name ?? defaultSource.displayLabel
            }
            return activeOption.displayName
        }
        if let defaultModel, !defaultModel.isEmpty {
            return defaultModel
        }
        if let activeConnection {
            return activeConnection.name
        }
        return defaultSource.displayLabel
    }

    public var defaultDescription: String {
        if defaultConnectionMissing {
            return "默认连接已失效，请重新选择"
        }
        switch defaultSource {
        case .workspaceEnv:
            return "使用工作区环境变量配置"
        case .none:
            return "当前未配置默认模型"
        case .agent, .ownerMain, .systemMain:
            let connName = connections.first(where: { $0.id == defaultModelConfigId })?.name
            let modelLabel: String? = {
                guard let defaultModel, !defaultModel.isEmpty else {
                    return connName != nil ? "由中转站决定" : nil
                }
                if let matched = options.first(where: { $0.modelConfigId == defaultModelConfigId && $0.model == defaultModel }) {
                    return matched.displayName
                }
                return defaultModel
            }()
            if let connName, let modelLabel {
                return "\(connName) · \(modelLabel)"
            }
            return modelLabel ?? connName ?? defaultSource.displayLabel
        }
    }

    public func isSelected(option: ModelOptionItem) -> Bool {
        guard isCustomSelection else { return false }
        guard selectedModelConfigId == option.modelConfigId else { return false }
        return (selectedModel ?? "") == option.model
    }

    public init(
        selectedModelConfigId: String?,
        selectedModel: String?,
        selectedEffort: String?,
        defaultSource: ModelDefaultSource = .none,
        defaultModelConfigId: String?,
        defaultModel: String?,
        defaultEffort: String?,
        defaultConnectionMissing: Bool = false,
        connections: [ModelConnectionOption] = [],
        options: [ModelOptionItem]
    ) {
        self.selectedModelConfigId = selectedModelConfigId
        self.selectedModel = selectedModel
        self.selectedEffort = selectedEffort
        self.defaultSource = defaultSource
        self.defaultModelConfigId = defaultModelConfigId
        self.defaultModel = defaultModel
        self.defaultEffort = defaultEffort
        self.defaultConnectionMissing = defaultConnectionMissing
        self.connections = connections
        self.options = options
    }
}


/// Reads a 5-field cron expression as Chinese, e.g. `0 9 * * 1-5` → `工作日 09:00`.
/// Idea from Hermex's CronScheduleHumanizer (MIT); written for HappyClaw. Nil when it can't.
public enum HCCronHumanizer {
    public static func describe(_ expression: String) -> String? {
        let f = expression.split(whereSeparator: \.isWhitespace).map(String.init)
        guard f.count == 5, f[3] == "*" else { return nil }
        let (mi, hr, dom, dow) = (f[0], f[1], f[2], f[4])
        if dom == "*", dow == "*" {
            if hr == "*" {
                if mi == "*" { return "每分钟" }
                if let n = step(mi) { return "每 \(n) 分钟" }
                if let m = Int(mi), (0...59).contains(m) { return "每小时第 \(m) 分" }
            }
            if let n = step(hr), let m = Int(mi) { return m == 0 ? "每 \(n) 小时" : "每 \(n) 小时（第 \(m) 分）" }
        }
        guard let m = Int(mi), (0...59).contains(m) else { return nil }
        let hours = hr.split(separator: ",").compactMap { Int($0) }
        guard !hours.isEmpty, hours.allSatisfy({ (0...23).contains($0) }), hours.count == hr.split(separator: ",").count else { return nil }
        let time = hours.map { String(format: "%02d:%02d", $0, m) }.joined(separator: "、")
        let day: String
        if dom == "*" {
            switch dow {
            case "*": day = "每天"
            case "1-5", "MON-FRI": day = "工作日"
            case "0,6", "6,0", "SAT,SUN": day = "周末"
            default:
                let names = ["日", "一", "二", "三", "四", "五", "六", "日"]
                let ds = dow.split(separator: ",").compactMap { Int($0) }
                guard !ds.isEmpty, ds.count == dow.split(separator: ",").count, ds.allSatisfy({ (0...7).contains($0) }) else { return nil }
                day = "每周" + ds.map { names[$0] }.joined(separator: "、")
            }
        } else if dow == "*", let d = Int(dom), (1...31).contains(d) {
            day = "每月 \(d) 日"
        } else { return nil }
        return "\(day) \(time)"
    }

    private static func step(_ field: String) -> Int? {
        guard field.hasPrefix("*/"), let n = Int(field.dropFirst(2)), n > 0 else { return nil }
        return n
    }
}
