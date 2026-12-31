import Foundation

public enum MonitorExecutionMode: String, Codable, UnknownFallbackEnum, Sendable, Equatable, Hashable {
    case host
    case container
    case unknown

    public static func parse(_ raw: String?) -> MonitorExecutionMode {
        guard let raw else { return .unknown }
        return MonitorExecutionMode(wireValue: raw)
    }

    public init?(knownWireValue: String) {
        switch knownWireValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "host": self = .host
        case "container": self = .container
        default: return nil
        }
    }

    public static func unknownFallback(_ rawValue: String) -> MonitorExecutionMode {
        .unknown
    }
}

public struct MonitorClaudeCodeVersions: Codable, Sendable, Equatable {
    public let host: String?
    public let container: String?
    public let latest: String?

    public init(
        host: String? = nil,
        container: String? = nil,
        latest: String? = nil
    ) {
        self.host = host
        self.container = container
        self.latest = latest
    }
}

public struct MonitorGroupStatus: Codable, Sendable, Equatable, Identifiable {
    public let jid: String
    public let workspaceName: String?
    public let workspaceFolder: String?
    public let sessionId: String?
    public let sessionName: String?
    public let executionMode: String?
    public let active: Bool
    public let pendingMessages: Bool
    public let pendingTasks: Int
    public let containerName: String?
    public let displayName: String?
    public let groupFolder: String?
    public let ownerUsername: String?
    public let selectedProviderId: String?
    public let selectedProviderName: String?

    public var id: String { jid }
    public var parsedExecutionMode: MonitorExecutionMode { MonitorExecutionMode.parse(executionMode) }
    public var hasPendingWork: Bool { pendingTasks > 0 || pendingMessages }

    public init(
        jid: String,
        workspaceName: String? = nil,
        workspaceFolder: String? = nil,
        sessionId: String? = nil,
        sessionName: String? = nil,
        executionMode: String? = nil,
        active: Bool = false,
        pendingMessages: Bool = false,
        pendingTasks: Int = 0,
        containerName: String? = nil,
        displayName: String? = nil,
        groupFolder: String? = nil,
        ownerUsername: String? = nil,
        selectedProviderId: String? = nil,
        selectedProviderName: String? = nil
    ) {
        self.jid = jid
        self.workspaceName = workspaceName
        self.workspaceFolder = workspaceFolder
        self.sessionId = sessionId
        self.sessionName = sessionName
        self.executionMode = executionMode
        self.active = active
        self.pendingMessages = pendingMessages
        self.pendingTasks = pendingTasks
        self.containerName = containerName
        self.displayName = displayName
        self.groupFolder = groupFolder
        self.ownerUsername = ownerUsername
        self.selectedProviderId = selectedProviderId
        self.selectedProviderName = selectedProviderName
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        jid = try values.decode(String.self, forKey: .jid)
        workspaceName = values.decodeLossyIfPresent(String.self, forKey: .workspaceName)
        workspaceFolder = values.decodeLossyIfPresent(String.self, forKey: .workspaceFolder)
        sessionId = values.decodeLossyIfPresent(String.self, forKey: .sessionId)
        sessionName = values.decodeLossyIfPresent(String.self, forKey: .sessionName)
        executionMode = values.decodeLossyIfPresent(String.self, forKey: .executionMode)
        active = values.decodeLossy(Bool.self, forKey: .active, default: false)
        pendingMessages = values.decodeLossy(Bool.self, forKey: .pendingMessages, default: false)
        pendingTasks = values.decodeLossy(Int.self, forKey: .pendingTasks, default: 0)
        containerName = values.decodeLossyIfPresent(String.self, forKey: .containerName)
        displayName = values.decodeLossyIfPresent(String.self, forKey: .displayName)
        groupFolder = values.decodeLossyIfPresent(String.self, forKey: .groupFolder)
        ownerUsername = values.decodeLossyIfPresent(String.self, forKey: .ownerUsername)
        selectedProviderId = values.decodeLossyIfPresent(String.self, forKey: .selectedProviderId)
        selectedProviderName = values.decodeLossyIfPresent(String.self, forKey: .selectedProviderName)
    }
}

public struct MonitorSystemStatus: Codable, Sendable, Equatable {
    public let healthy: Bool
    public let version: String
    public let activeSessions: Int
    public let activeContainers: Int
    public let uptimeDisplay: String
    public let activeHostProcesses: Int?
    public let activeTotal: Int?
    public let maxConcurrentContainers: Int?
    public let queueLength: Int
    public let uptimeSeconds: Int?
    public let adminHostOnlyMode: Bool?
    public let deploymentMode: String?
    public let claudeCodeVersions: MonitorClaudeCodeVersions?
    public let groups: [MonitorGroupStatus]

    public init(
        healthy: Bool,
        version: String,
        activeSessions: Int,
        activeContainers: Int,
        uptimeDisplay: String,
        activeHostProcesses: Int? = nil,
        activeTotal: Int? = nil,
        maxConcurrentContainers: Int? = nil,
        queueLength: Int = 0,
        uptimeSeconds: Int? = nil,
        adminHostOnlyMode: Bool? = nil,
        deploymentMode: String? = nil,
        claudeCodeVersions: MonitorClaudeCodeVersions? = nil,
        groups: [MonitorGroupStatus] = []
    ) {
        self.healthy = healthy
        self.version = version
        self.activeSessions = activeSessions
        self.activeContainers = activeContainers
        self.uptimeDisplay = uptimeDisplay
        self.activeHostProcesses = activeHostProcesses
        self.activeTotal = activeTotal
        self.maxConcurrentContainers = maxConcurrentContainers
        self.queueLength = queueLength
        self.uptimeSeconds = uptimeSeconds
        self.adminHostOnlyMode = adminHostOnlyMode
        self.deploymentMode = deploymentMode
        self.claudeCodeVersions = claudeCodeVersions
        self.groups = groups
    }

    // Keep the synthesized encoding for cached and demo snapshots.
    private enum ServerKeys: String, CodingKey { case ok, uptime }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let server = try decoder.container(keyedBy: ServerKeys.self)
        let lanes = try values.decodeIfPresent(ResilientArray<MonitorGroupStatus>.self, forKey: .groups)
        groups = lanes?.elements ?? []
        healthy = try values.decodeIfPresent(Bool.self, forKey: .healthy)
            ?? server.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        activeContainers = try values.decodeIfPresent(Int.self, forKey: .activeContainers) ?? 0
        activeHostProcesses = try values.decodeIfPresent(Int.self, forKey: .activeHostProcesses)
        let total = try values.decodeIfPresent(Int.self, forKey: .activeTotal)
        activeTotal = total
        maxConcurrentContainers = try values.decodeIfPresent(Int.self, forKey: .maxConcurrentContainers)
        adminHostOnlyMode = try values.decodeIfPresent(Bool.self, forKey: .adminHostOnlyMode)
        deploymentMode = try values.decodeIfPresent(String.self, forKey: .deploymentMode)
        let versions = try values.decodeIfPresent(MonitorClaudeCodeVersions.self, forKey: .claudeCodeVersions)
        claudeCodeVersions = versions
        let inferredActiveSessions = try values.decodeIfPresent(Int.self, forKey: .activeSessions)
            ?? total ?? lanes?.elements.filter { $0.active }.count ?? 0
        activeSessions = inferredActiveSessions
        let resolvedVersion = try values.decodeIfPresent(String.self, forKey: .version)
            ?? versions?.host ?? versions?.latest ?? "HappyClaw"
        version = resolvedVersion
        let queue = try values.decodeIfPresent(Int.self, forKey: .queueLength)
        queueLength = queue ?? 0
        uptimeSeconds = try values.decodeIfPresent(Int.self, forKey: .uptimeSeconds)
            ?? server.decodeIfPresent(Int.self, forKey: .uptime)
        let displayValue = try values.decodeIfPresent(String.self, forKey: .uptimeDisplay)
        let formattedUptime: String
        if let display = displayValue, !display.isEmpty {
            formattedUptime = display
        } else if let seconds = uptimeSeconds, seconds >= 0 {
            let days = seconds / 86_400
            let hours = (seconds % 86_400) / 3_600
            let mins = (seconds % 3_600) / 60
            if days > 0 {
                formattedUptime = "\(days)天 \(hours)小时 \(mins)分"
            } else if hours > 0 {
                formattedUptime = "\(hours)小时 \(mins)分"
            } else {
                formattedUptime = "\(mins)分钟"
            }
        } else if let q = queue {
            formattedUptime = "队列等待 \(q)"
        } else {
            formattedUptime = "运行正常"
        }
        uptimeDisplay = formattedUptime
    }
}
