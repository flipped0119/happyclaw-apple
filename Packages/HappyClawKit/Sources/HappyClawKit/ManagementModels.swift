import Foundation

/// Lossless server-owned configuration. Unknown policy fields survive an edit.
public enum HCJSON: Codable, Sendable, Equatable, Hashable {
    case object([String: HCJSON]), array([HCJSON]), string(String), number(Double), bool(Bool), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: HCJSON].self) { self = .object(v) }
        else { self = .array(try c.decode([HCJSON].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public subscript(_ key: String) -> HCJSON { object[key] ?? .null }
    public var object: [String: HCJSON] { if case .object(let v) = self { v } else { [:] } }
    public var array: [HCJSON] { if case .array(let v) = self { v } else { [] } }
    public var string: String { if case .string(let v) = self { v } else { "" } }
    public var bool: Bool { if case .bool(let v) = self { v } else { false } }
    public var int: Int { if case .number(let v) = self, v.isFinite, v >= Double(Int.min), v < Double(Int.max) { Int(v) } else { 0 } }
    public static func strings(_ values: [String: String]) -> HCJSON { .object(values.mapValues(HCJSON.string)) }
}

public struct AgentProfileDraft: Codable, Sendable, Equatable {
    public var name = ""
    public var identity_prompt = ""
    public var soul_prompt = ""
    public var agents_prompt = ""
    public var tools_prompt = ""
    public var prompt_mode = "append"
    public var prompt_schema_version = 2
    public var avatar_emoji = "✦"
    public var avatar_color = ""
    public var runtime_policy: HCJSON? = nil
    public var model_config_id: String? = nil
    public var model: String? = nil
    public init(profile: AgentProfile? = nil) {
        guard let p = profile else { return }
        name = p.name; identity_prompt = p.identityPrompt ?? ""; soul_prompt = p.soulPrompt ?? ""
        agents_prompt = p.agentsPrompt ?? ""; tools_prompt = p.toolsPrompt ?? ""
        prompt_mode = p.promptMode ?? "append"; avatar_emoji = p.avatarEmoji ?? ""
        model_config_id = p.modelConfigId; model = p.model; avatar_color = p.avatarColor ?? ""
    }
    public func encode(to encoder: Encoder) throws {
        enum Keys: String, CodingKey { case name, identity_prompt, soul_prompt, agents_prompt, tools_prompt, prompt_mode, prompt_schema_version, avatar_emoji, avatar_color, runtime_policy, model_config_id, model }
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(name, forKey: .name)
        try c.encode(identity_prompt, forKey: .identity_prompt); try c.encode(soul_prompt, forKey: .soul_prompt)
        try c.encode(agents_prompt, forKey: .agents_prompt); try c.encode(tools_prompt, forKey: .tools_prompt)
        try c.encode(prompt_mode, forKey: .prompt_mode); try c.encode(prompt_schema_version, forKey: .prompt_schema_version)
        try c.encode(avatar_emoji, forKey: .avatar_emoji)
        try c.encode(avatar_color.isEmpty ? nil : avatar_color, forKey: .avatar_color)
        try c.encodeIfPresent(runtime_policy, forKey: .runtime_policy)
        try c.encode(model_config_id, forKey: .model_config_id); try c.encode(model, forKey: .model)
    }
    public var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf16.count > 80 { return "名称需为 1–80 个字符" }
        if [identity_prompt, soul_prompt, agents_prompt, tools_prompt].contains(where: { $0.utf16.count > 20_000 }) { return "每段提示词最多 20000 个字符" }
        if !avatar_color.isEmpty && avatar_color.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) == nil { return "头像颜色需为 #RRGGBB 格式" }
        if avatar_emoji.utf16.count > 8 { return "头像表情最多 8 个字符" }
        return nil
    }
    public mutating func applyPrompts(_ value: HCJSON) {
        for key in ["identity_prompt", "soul_prompt", "agents_prompt", "tools_prompt"] {
            guard case .string(let text) = value[key] else { continue }
            switch key {
            case "identity_prompt": identity_prompt = text
            case "soul_prompt": soul_prompt = text
            case "agents_prompt": agents_prompt = text
            default: tools_prompt = text
            }
        }
        if !value["name"].string.isEmpty { name = value["name"].string }
    }
}

public struct ManagedMCP: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var source: String?
    public var readonly: Bool?
    public var type: String?
    public var command: String?
    public var args: [String]?
    public var url: String?
    public var description: String?
    public var enabled: Bool?
    public var envKeys: [String]?
    public var headerKeys: [String]?
    public var env: [String: String]?
    public var headers: [String: String]?
    public var sourceKey: String { "\(source ?? "user"):\(id)" }
    public init(id: String, source: String = "user", type: String = "stdio", command: String = "", enabled: Bool = true) {
        self.id = id; self.source = source; self.type = type; self.command = command; self.enabled = enabled
    }
}
public struct SkillSearchResult: Decodable, Sendable, Identifiable {
    public let package: String
    public let url: String
    public let description: String?
    public let source: String?
    public let skillId: String?
    public var id: String { package }
}
public struct UsageRecord: Decodable, Sendable, Identifiable {
    public var id: String {
        if !eventId.isEmpty {
            return "\(eventId):\(model):\(createdAt)"
        }
        return "\(createdAt):\(model):\(groupFolder):\(agentId ?? ""):\(source):\(inputTokens):\(outputTokens):\(cacheReadTokens):\(cacheCreationTokens):\(reasoningTokens)"
    }
    public let eventId: String
    public let model: String
    public let groupFolder: String
    public let agentId: String?
    public let source: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheCreationTokens: Int
    public let reasoningTokens: Int
    public let providerEstimatedCostUSD: Double
    public let billedCostUSD: Double
    public let createdAt: String

    private enum CodingKeys: String, CodingKey {
        case eventId, model, groupFolder, agentId, source
        case inputTokens, outputTokens, cacheReadTokens, cacheCreationTokens, reasoningTokens
        case providerEstimatedCostUSD, billedCostUSD, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        groupFolder = try c.decodeIfPresent(String.self, forKey: .groupFolder) ?? ""
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
        cacheReadTokens = try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens) ?? 0
        cacheCreationTokens = try c.decodeIfPresent(Int.self, forKey: .cacheCreationTokens) ?? 0
        reasoningTokens = try c.decodeIfPresent(Int.self, forKey: .reasoningTokens) ?? 0
        providerEstimatedCostUSD = try c.decodeIfPresent(Double.self, forKey: .providerEstimatedCostUSD) ?? 0
        billedCostUSD = try c.decodeIfPresent(Double.self, forKey: .billedCostUSD) ?? 0
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}
public struct UsageRecordsPage: Decodable, Sendable {
    public let records: [UsageRecord]
    public let total: Int
    public let totalPages: Int
    public let page: Int
}
public struct UsageQuery: Sendable, Equatable {
    public var days = 7
    public var model = ""
    public var agentId = ""
    public var groupFolder = ""
    public var source = ""
    public var userId = ""
    public var from = ""
    public var to = ""
    public init() {}
    public var queryItems: [URLQueryItem] {
        var values = ["days": String(min(365, max(1, days))), "model": model, "agentId": agentId,
                      "groupFolder": groupFolder, "source": source, "userId": userId, "from": from, "to": to]
        values = values.filter { !$0.value.isEmpty }
        return values.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    }
}
