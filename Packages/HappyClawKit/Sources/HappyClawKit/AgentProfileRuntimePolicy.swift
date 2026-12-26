import Foundation

/// One MCP server selected in `AgentProfile.runtime_policy.mcp`.
public struct AgentProfileMCPServerEntry: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    /// When `true`, the server is listed in `runtime_policy.mcp.optional_ids`: disabled or
    /// deleted servers are skipped with a warning instead of blocking agent startup.
    public let isOptional: Bool

    public init(id: String, isOptional: Bool) {
        self.id = id
        self.isOptional = isOptional
    }
}

/// Read-only projection of `AgentProfile.runtime_policy.mcp`, backward-compatible with older
/// servers that omit `optional_ids` or `runtime_policy`.
public struct AgentProfileMCPPolicy: Equatable, Sendable {
    public enum Mode: String, Equatable, Sendable {
        case inherit
        case custom
        case disabled
        case unknown

        public var displayLabel: String {
            switch self {
            case .inherit: return "继承工作区"
            case .custom: return "自定义"
            case .disabled: return "已禁用"
            case .unknown: return "默认"
            }
        }
    }

    public let mode: Mode
    public let servers: [AgentProfileMCPServerEntry]

    public var ids: [String] { servers.map(\.id) }
    public var optionalIds: Set<String> { Set(servers.filter(\.isOptional).map(\.id)) }
    public var hasOptionalServers: Bool { servers.contains(where: \.isOptional) }
    /// Whether the server list applies under this policy mode (`custom`, or `unknown` with explicit ids).
    public var showsServerList: Bool { mode == .custom || (mode == .unknown && !servers.isEmpty) }

    public init(mode: Mode, servers: [AgentProfileMCPServerEntry]) {
        self.mode = mode
        self.servers = servers
    }
}

public extension AgentProfile {
    /// Decodes `runtime_policy.mcp` including optional server markings (`optional_ids` / `optionalIds`).
    /// Returns `nil` when `runtime_policy` or its `mcp` section is absent.
    var mcpPolicy: AgentProfileMCPPolicy? {
        guard let policy = runtimePolicy, case let .object(root) = policy,
              let rawMCP = root["mcp"], case let .object(mcp) = rawMCP else {
            return nil
        }
        let rawMode = mcp["mode"]?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let mode = AgentProfileMCPPolicy.Mode(rawValue: rawMode) ?? .unknown

        let rawOptional: HCJSON? = {
            if let snake = mcp["optional_ids"], snake != .null { return snake }
            if let camel = mcp["optionalIds"], camel != .null { return camel }
            return nil
        }()
        let optionalSet: Set<String>
        if case let .array(items) = rawOptional {
            optionalSet = Set(items.compactMap { item -> String? in
                guard case let .string(value) = item else { return nil }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            })
        } else {
            optionalSet = []
        }

        var seen = Set<String>()
        var entries: [AgentProfileMCPServerEntry] = []
        if case let .array(items) = mcp["ids"] {
            for item in items {
                guard case let .string(value) = item else { continue }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
                entries.append(
                    AgentProfileMCPServerEntry(
                        id: trimmed,
                        isOptional: optionalSet.contains(trimmed)
                    )
                )
            }
        }
        return AgentProfileMCPPolicy(mode: mode, servers: entries)
    }
}
