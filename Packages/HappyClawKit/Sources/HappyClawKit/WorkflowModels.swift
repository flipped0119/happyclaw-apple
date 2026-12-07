import Foundation

/// Only fields accepted by the standard backend's AutomationCreate/Patch schemas.
public struct AutomationDraft: Encodable, Sendable, Equatable {
    public var name: String = ""
    public var workspaceJid: String = ""
    public var prompt: String? = ""
    public var schedule = AutomationSchedule(kind: "interval", intervalMs: 3_600_000)
    public var sessionMode: String = "fresh"
    public var targetSessionJid: String? = nil
    public var silentWhenIdle: Bool = true
    public var stopWhen: String? = nil
    public var endAt: String? = nil
    public init() {}
    public init(item: AutomationItem) {
        name = item.name; workspaceJid = item.workspaceJid ?? ""; prompt = item.execution == "script" ? nil : item.prompt
        schedule = item.schedule ?? schedule; sessionMode = item.sessionMode ?? "fresh"
        targetSessionJid = item.targetSessionJid; silentWhenIdle = item.silentWhenIdle
        stopWhen = item.stopWhen; endAt = item.endAt
    }
    public func validationError(now: Date = Date()) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 200 { return "请填写名称（最多 200 字）" }
        if workspaceJid.isEmpty { return "请选择工作区" }
        if let prompt, prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写提示词" }
        if sessionMode == "bound" && (targetSessionJid?.isEmpty ?? true) { return "请选择绑定会话" }
        switch schedule.kind {
        case "interval":
            if (schedule.intervalMs ?? 0) < 60_000 { return "运行间隔至少为 1 分钟" }
        case "cron":
            if schedule.cronExpr?.split(whereSeparator: { $0.isWhitespace }).count != 5 { return "请填写五段 Cron 表达式" }
            if let zone = schedule.timezone, TimeZone(identifier: zone) == nil { return "请输入有效的时区" }
        case "once":
            guard let raw = schedule.runAt, let date = Self.instant(raw), date > now else { return "请选择将来的运行时间" }
        case "manual": break
        default: return "请选择调度类型"
        }
        if let endAt, !endAt.isEmpty, Self.instant(endAt).map({ $0 > now }) != true { return "结束时间需要是将来时间（ISO 8601）" }
        return nil
    }
    private static func instant(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: raw)
    }
}

public struct HostMount: Encodable, Sendable, Equatable {
    public let host_path: String
    public let container_path: String
    public let readonly: Bool
    public init(hostPath: String, containerPath: String, readonly: Bool = true) {
        host_path = hostPath; container_path = containerPath; self.readonly = readonly
    }
}
public struct HostDirectory: Decodable, Sendable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let hasChildren: Bool
    public let selectable: Bool?
    public init(name: String, path: String, hasChildren: Bool = false, selectable: Bool? = nil) {
        self.name = name; self.path = path; self.hasChildren = hasChildren; self.selectable = selectable
    }
}
public struct HostDirectoryListing: Decodable, Sendable {
    public let currentPath: String?
    public let parentPath: String?
    public let mountingEnabled: Bool?
    public let directories: [HostDirectory]
    public init(currentPath: String? = nil, parentPath: String? = nil, mountingEnabled: Bool? = nil, directories: [HostDirectory] = []) {
        self.currentPath = currentPath; self.parentPath = parentPath; self.mountingEnabled = mountingEnabled; self.directories = directories
    }
}
public struct MemoryVersionPage: Decodable, Sendable {
    public let versions: [WorkspaceMemoryItem]
    public let nextCursor: String?
    public init(versions: [WorkspaceMemoryItem], nextCursor: String? = nil) { self.versions = versions; self.nextCursor = nextCursor }
}
public struct UsageLimitWait: Codable, Sendable, Equatable {
    public let chatJid: String
    public let agentId: String?
    public let resumeAt: String?
    public let waitCount: Int?
    public var sessionKey: String { agentId.map { SessionAddress.runtimeJid(workspaceJid: chatJid, sessionId: $0) } ?? chatJid }
    public init(chatJid: String, agentId: String? = nil, resumeAt: String?, waitCount: Int? = nil) {
        self.chatJid = chatJid; self.agentId = agentId; self.resumeAt = resumeAt; self.waitCount = waitCount
    }
}
public struct TodoItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let content: String
    public let status: String
    public init(id: String, content: String, status: String) { self.id = id; self.content = content; self.status = status }
    enum CodingKeys: String, CodingKey { case id, content, status }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        content = try c.decode(String.self, forKey: .content)
        status = try c.decode(String.self, forKey: .status)
        let rawId = try c.decodeIfPresent(String.self, forKey: .id)
        // TodoWrite inputs may omit IDs; array positions match the Web's checklist order.
        id = rawId?.isEmpty == false ? rawId! : "todo-\(decoder.codingPath.last?.intValue ?? 0)"
    }
    public static func fromToolInput(_ input: String?) -> [TodoItem]? {
        guard let input, let data = input.data(using: .utf8) else { return nil }
        struct Body: Decodable { let todos: [TodoItem] }
        return try? JSONDecoder().decode(Body.self, from: data).todos
    }
}
