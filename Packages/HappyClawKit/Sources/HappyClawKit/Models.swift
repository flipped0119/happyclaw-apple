import Foundation
import CryptoKit

// MARK: - Auth & User

public struct AuthStatusResponse: Codable, Sendable {
    public let initialized: Bool
    public let deploymentMode: String?
    public let deploymentModeSource: String?
}

public struct UserPublic: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let username: String
    public let displayName: String?
    public let role: String
    public let status: String
    public let avatarEmoji: String?
    public let avatarColor: String?
    public let avatarURL: String?
    public var permissions: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case id, username, role, status, permissions
        case displayName = "display_name"
        case avatarEmoji = "avatar_emoji"
        case avatarColor = "avatar_color"
        case avatarURL = "avatar_url"
    }

    public init(
        id: String,
        username: String,
        displayName: String? = nil,
        role: String = "admin",
        status: String = "active",
        avatarEmoji: String? = nil,
        avatarColor: String? = nil,
        avatarURL: String? = nil
    ) {
        self.id = id
        self.username = username
        self.displayName = displayName
        self.role = role
        self.status = status
        self.avatarEmoji = avatarEmoji
        self.avatarColor = avatarColor
        self.avatarURL = avatarURL
    }
}

public enum LoginOutcome: Sendable {
    case authenticated(user: UserPublic, sessionToken: String)
    case mfaRequired(challenge: String)
}

public struct MeResponse: Codable, Sendable {
    public let user: UserPublic
    public let deploymentMode: String?
    /// Optional server capability declaration embedded on `GET /api/auth/me` (`features` / `capabilities`).
    public let capabilities: ServerCapabilities?

    enum CodingKeys: String, CodingKey {
        case user, deploymentMode, capabilities, features, protocolVersion
        case protocolVersionSnake = "protocol_version"
    }

    public init(
        user: UserPublic,
        deploymentMode: String? = nil,
        capabilities: ServerCapabilities? = nil
    ) {
        self.user = user
        self.deploymentMode = deploymentMode
        self.capabilities = capabilities
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user = try c.decode(UserPublic.self, forKey: .user)
        deploymentMode = try c.decodeIfPresent(String.self, forKey: .deploymentMode)
        if let caps = try? c.decodeIfPresent(ServerCapabilities.self, forKey: .capabilities) {
            capabilities = caps
        } else if let featureMap = try? c.decodeIfPresent([String: Bool].self, forKey: .features) {
            let version = (try? c.decodeIfPresent(Int.self, forKey: .protocolVersion))
                ?? (try? c.decodeIfPresent(Int.self, forKey: .protocolVersionSnake))
                ?? 1
            capabilities = ServerCapabilities(
                protocolVersion: version,
                isDeclared: true,
                features: featureMap
            )
        } else {
            capabilities = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(user, forKey: .user)
        try c.encodeIfPresent(deploymentMode, forKey: .deploymentMode)
        try c.encodeIfPresent(capabilities, forKey: .capabilities)
    }
}

// MARK: - Workspaces & Sessions

public struct WorkspaceGroup: Codable, Sendable, Identifiable, Hashable {
    public var id: String { jid }
    public let jid: String
    public let name: String
    public let folder: String
    public let addedAt: String?
    public let interactionMode: String?
    public let workMode: String?
    public let kind: String?
    public let isHome: Bool?
    public let isMyHome: Bool?
    public let executionMode: String?
    public let agentProfileId: String?
    public let agentProfileName: String?
    public let agentProfileAvatarEmoji: String?
    public let pinnedAt: String?
    public let lastMessageTime: String?
    public let readOnly: Bool?
    public let customCwd: String?
    public let canModify: Bool?
    public let conversationNavMode: String?
    public let conversationSource: String?

    public init(
        jid: String,
        name: String,
        folder: String,
        addedAt: String? = nil,
        interactionMode: String? = "assistant",
        workMode: String? = "single",
        kind: String? = "web",
        isHome: Bool? = false,
        isMyHome: Bool? = false,
        executionMode: String? = "host",
        agentProfileId: String? = nil,
        agentProfileName: String? = nil,
        agentProfileAvatarEmoji: String? = nil,
        pinnedAt: String? = nil,
        lastMessageTime: String? = nil,
        readOnly: Bool? = false,
        customCwd: String? = nil,
        canModify: Bool? = nil,
        conversationNavMode: String? = nil,
        conversationSource: String? = nil
    ) {
        self.jid = jid
        self.name = name
        self.folder = folder
        self.addedAt = addedAt
        self.interactionMode = interactionMode
        self.workMode = workMode
        self.kind = kind
        self.isHome = isHome
        self.isMyHome = isMyHome
        self.executionMode = executionMode
        self.agentProfileId = agentProfileId
        self.agentProfileName = agentProfileName
        self.agentProfileAvatarEmoji = agentProfileAvatarEmoji
        self.pinnedAt = pinnedAt
        self.lastMessageTime = lastMessageTime
        self.readOnly = readOnly
        self.customCwd = customCwd
        self.canModify = canModify
        self.conversationNavMode = conversationNavMode
        self.conversationSource = conversationSource
    }

    public var isPinned: Bool {
        guard let pinnedAt else { return false }
        return !pinnedAt.isEmpty
    }

    public func withPinnedAt(_ pinnedAt: String?) -> WorkspaceGroup {
        WorkspaceGroup(
            jid: jid,
            name: name,
            folder: folder,
            addedAt: addedAt,
            interactionMode: interactionMode,
            workMode: workMode,
            kind: kind,
            isHome: isHome,
            isMyHome: isMyHome,
            executionMode: executionMode,
            agentProfileId: agentProfileId,
            agentProfileName: agentProfileName,
            agentProfileAvatarEmoji: agentProfileAvatarEmoji,
            pinnedAt: pinnedAt,
            lastMessageTime: lastMessageTime,
            readOnly: readOnly,
            customCwd: customCwd,
            canModify: canModify,
            conversationNavMode: conversationNavMode,
            conversationSource: conversationSource
        )
    }
}

/// The list route keys groups by jid, while creation returns the jid alongside the group.
struct WorkspaceGroupPayload: Decodable {
    private let name, folder: String
    private let addedAt, interactionMode, conversationNavMode, conversationSource, workMode, kind: String?
    private let isHome, isMyHome, readOnly, canModify: Bool?
    private let executionMode, agentProfileId, agentProfileName, agentProfileAvatarEmoji: String?
    private let pinnedAt, lastMessageTime, customCwd: String?

    private enum CodingKeys: String, CodingKey {
        case name, folder, kind, added_at, addedAt, interaction_mode, interactionMode
        case conversation_nav_mode, conversationNavMode, conversation_source, conversationSource
        case work_mode, workMode, is_home, isHome, is_my_home, isMyHome, execution_mode, executionMode
        case agent_profile_id, agentProfileId, agent_profile_name, agentProfileName
        case agent_profile_avatar_emoji, agentProfileAvatarEmoji, pinned_at, pinnedAt
        case last_message_time, lastMessageTime, read_only, readOnly, custom_cwd, customCwd, can_modify, canModify
    }

    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        func metadata<T: Decodable>(_ first: CodingKeys, _ second: CodingKeys) -> T? {
            (try? keys.decode(T.self, forKey: first)) ?? (try? keys.decode(T.self, forKey: second))
        }
        name = try keys.decode(String.self, forKey: .name)
        folder = try keys.decode(String.self, forKey: .folder)
        addedAt = metadata(.added_at, .addedAt)
        interactionMode = metadata(.interaction_mode, .interactionMode)
        conversationNavMode = metadata(.conversation_nav_mode, .conversationNavMode)
        conversationSource = metadata(.conversation_source, .conversationSource)
        workMode = metadata(.work_mode, .workMode)
        kind = try? keys.decode(String.self, forKey: .kind)
        isHome = metadata(.is_home, .isHome)
        isMyHome = metadata(.is_my_home, .isMyHome)
        executionMode = metadata(.execution_mode, .executionMode)
        agentProfileId = metadata(.agent_profile_id, .agentProfileId)
        agentProfileName = metadata(.agent_profile_name, .agentProfileName)
        agentProfileAvatarEmoji = metadata(.agent_profile_avatar_emoji, .agentProfileAvatarEmoji)
        pinnedAt = metadata(.pinned_at, .pinnedAt)
        lastMessageTime = metadata(.lastMessageTime, .last_message_time)
        readOnly = metadata(.read_only, .readOnly)
        customCwd = metadata(.custom_cwd, .customCwd)
        canModify = metadata(.can_modify, .canModify)
    }

    func workspace(jid: String, fallbackCwd: String? = nil) -> WorkspaceGroup {
        WorkspaceGroup(
            jid: jid, name: name, folder: folder, addedAt: addedAt, interactionMode: interactionMode,
            workMode: workMode, kind: kind, isHome: isHome, isMyHome: isMyHome, executionMode: executionMode,
            agentProfileId: agentProfileId, agentProfileName: agentProfileName,
            agentProfileAvatarEmoji: agentProfileAvatarEmoji, pinnedAt: pinnedAt,
            lastMessageTime: lastMessageTime, readOnly: readOnly, customCwd: customCwd ?? fallbackCwd,
            canModify: canModify, conversationNavMode: conversationNavMode, conversationSource: conversationSource
        )
    }
}

public struct LinkedImGroup: Codable, Sendable, Identifiable, Hashable {
    public var id: String { jid }
    public let jid: String
    public let name: String

    public init(jid: String, name: String) {
        self.jid = jid
        self.name = name
    }
}

public struct SessionInfo: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let kind: String?
    public let status: String?
    public let createdAt: String
    public let lastActiveAt: String?
    public let pinnedAt: String?
    public let lastMessagePreview: String?
    public let sourceKind: String?
    public let automationId: String?
    public let linkedImGroups: [LinkedImGroup]?

    enum CodingKeys: String, CodingKey {
        case id, name, kind, status
        case createdAt = "created_at"
        case lastActiveAt = "last_active_at"
        case pinnedAt = "pinned_at"
        case lastMessagePreview = "last_message_preview"
        case latestMessage = "latest_message"
        case sourceKind = "source_kind"
        case automationId = "automation_id"
        case legacyAutomationId = "automationId"
        case linkedImGroups = "linked_im_groups"
    }

    private struct LatestMessagePayload: Decodable {
        let content: String?
        let timestamp: String?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        let latest = try c.decodeIfPresent(LatestMessagePayload.self, forKey: .latestMessage)
        lastActiveAt = try c.decodeIfPresent(String.self, forKey: .lastActiveAt) ?? latest?.timestamp
        pinnedAt = try c.decodeIfPresent(String.self, forKey: .pinnedAt)
        lastMessagePreview = try c.decodeIfPresent(String.self, forKey: .lastMessagePreview) ?? latest?.content
        sourceKind = try c.decodeIfPresent(String.self, forKey: .sourceKind)
        automationId = try c.decodeIfPresent(String.self, forKey: .automationId)
            ?? c.decodeIfPresent(String.self, forKey: .legacyAutomationId)
        linkedImGroups = try c.decodeIfPresent([LinkedImGroup].self, forKey: .linkedImGroups)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(lastActiveAt, forKey: .lastActiveAt)
        try c.encodeIfPresent(pinnedAt, forKey: .pinnedAt)
        try c.encodeIfPresent(lastMessagePreview, forKey: .lastMessagePreview)
        try c.encodeIfPresent(sourceKind, forKey: .sourceKind)
        try c.encodeIfPresent(automationId, forKey: .automationId)
        try c.encodeIfPresent(linkedImGroups, forKey: .linkedImGroups)
    }

    public init(
        id: String,
        name: String,
        kind: String? = "conversation",
        status: String? = "idle",
        createdAt: String,
        lastActiveAt: String? = nil,
        pinnedAt: String? = nil,
        lastMessagePreview: String? = nil,
        sourceKind: String? = nil,
        automationId: String? = nil,
        linkedImGroups: [LinkedImGroup]? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.status = status
        self.createdAt = createdAt
        self.lastActiveAt = lastActiveAt
        self.pinnedAt = pinnedAt
        self.lastMessagePreview = lastMessagePreview
        self.sourceKind = sourceKind
        self.automationId = automationId
        self.linkedImGroups = linkedImGroups
    }

    public var isPinned: Bool {
        guard let pinnedAt else { return false }
        return !pinnedAt.isEmpty
    }

    public var isRunning: Bool {
        status == "running"
    }

    /// True when a direct chat or ordinary IM group can be bound to this session
    /// (matches backend `isBindableSession`: excludes team, automation, and native thread sessions).
    public var isImBindable: Bool {
        let isConversation = (kind == nil || kind == "conversation")
        guard isConversation else { return false }
        guard let sourceKind, !sourceKind.isEmpty else { return true }
        return !Self.unbindableSourceKinds.contains(sourceKind)
    }

    private static let unbindableSourceKinds: Set<String> = [
        "team_router",
        "work_item",
        "automation",
        "native_thread",
        "feishu_thread"
    ]

    public func withPinnedAt(_ pinnedAt: String?) -> SessionInfo {
        copying(status: status, pinnedAt: pinnedAt, sourceKind: sourceKind)
    }

    public func withStatus(_ status: String?) -> SessionInfo {
        copying(status: status, pinnedAt: pinnedAt, sourceKind: sourceKind)
    }

    public func withSourceKind(_ sourceKind: String?) -> SessionInfo {
        copying(status: status, pinnedAt: pinnedAt, sourceKind: sourceKind)
    }

    public func preservingSourceKind(from previous: SessionInfo?) -> SessionInfo {
        guard sourceKind == nil, let previousKind = previous?.sourceKind else { return self }
        return withSourceKind(previousKind)
    }

    private func copying(status: String?, pinnedAt: String?, sourceKind: String?) -> SessionInfo {
        SessionInfo(
            id: id, name: name, kind: kind, status: status, createdAt: createdAt,
            lastActiveAt: lastActiveAt, pinnedAt: pinnedAt, lastMessagePreview: lastMessagePreview,
            sourceKind: sourceKind, automationId: automationId, linkedImGroups: linkedImGroups
        )
    }
}

// MARK: - Messages & Context

// MessageAttachment lives in MessageAttachment.swift.


public struct OutgoingImageAttachment: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let type: String
    public let data: String
    public let mimeType: String
    public let fileName: String?

    enum CodingKeys: String, CodingKey {
        case type, data, mimeType
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        type: String = "image",
        data: String,
        mimeType: String = "image/jpeg",
        fileName: String? = nil
    ) {
        self.id = id
        self.type = type
        self.data = data
        self.mimeType = mimeType
        self.fileName = fileName
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID().uuidString.lowercased()
        self.type = try container.decodeIfPresent(String.self, forKey: .type) ?? "image"
        self.data = try container.decode(String.self, forKey: .data)
        self.mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType) ?? "image/jpeg"
        self.fileName = nil
    }

    public func asMessageAttachment() -> MessageAttachment {
        MessageAttachment(type: type, data: data, mimeType: mimeType, name: fileName)
    }
}

public struct UploadedFileResult: Codable, Sendable, Equatable {
    public let name: String
    public let path: String
    public let size: Int?

    public init(name: String, path: String, size: Int? = nil) {
        self.name = name
        self.path = path
        self.size = size
    }
}

/// 上传接口 `files` 数组的一项：服务端给文件名字符串，也兼容 `{name, path, size}` 对象。
enum UploadedFileEntry: Decodable, Sendable, Equatable {
    case name(String)
    case result(UploadedFileResult)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let name = try? container.decode(String.self) {
            self = .name(name)
        } else {
            self = .result(try container.decode(UploadedFileResult.self))
        }
    }
}

public enum FollowUpMode: String, Codable, Sendable {
    case queue
    case steer
}

public enum FollowUpQueueAction: String, Codable, Sendable {
    case steer
    case cancel
    case edit
    case moveUp = "move_up"
    case moveDown = "move_down"
    case interruptAndRun = "interrupt_and_run"
}

public struct QueuedFollowUp: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let chatJid: String
    public let sender: String
    public let senderName: String
    public let content: String
    public let timestamp: String
    public let deliveryStatus: String
    public let deliveryMode: String?
    public let deliveryUpdatedAt: String?
    public let attachments: [MessageAttachment]?

    enum CodingKeys: String, CodingKey {
        case id, sender, content, timestamp, attachments
        case chatJid = "chat_jid"
        case senderName = "sender_name"
        case deliveryStatus = "delivery_status"
        case deliveryMode = "delivery_mode"
        case deliveryUpdatedAt = "delivery_updated_at"
    }

    public init(
        id: String,
        chatJid: String,
        sender: String,
        senderName: String,
        content: String,
        timestamp: String,
        deliveryStatus: String = "queued",
        deliveryMode: String? = "queue",
        deliveryUpdatedAt: String? = nil,
        attachments: [MessageAttachment]? = nil
    ) {
        self.id = id
        self.chatJid = chatJid
        self.sender = sender
        self.senderName = senderName
        self.content = content
        self.timestamp = timestamp
        self.deliveryStatus = deliveryStatus
        self.deliveryMode = deliveryMode
        self.deliveryUpdatedAt = deliveryUpdatedAt
        self.attachments = attachments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        chatJid = try container.decodeIfPresent(String.self, forKey: .chatJid) ?? ""
        sender = try container.decodeIfPresent(String.self, forKey: .sender) ?? ""
        senderName = try container.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        timestamp = try container.decodeIfPresent(String.self, forKey: .timestamp) ?? ""
        deliveryStatus = try container.decodeIfPresent(String.self, forKey: .deliveryStatus) ?? "queued"
        deliveryMode = try container.decodeIfPresent(String.self, forKey: .deliveryMode)
        deliveryUpdatedAt = try container.decodeIfPresent(String.self, forKey: .deliveryUpdatedAt)

        attachments = MessageAttachment.decodeLossyList(from: container, forKey: .attachments)
    }

    public var isPromoting: Bool {
        deliveryStatus == "promoting"
    }
}

public struct FollowUpTransition: Codable, Sendable, Equatable {
    public let id: String
    public let deliveryStatus: String
    public let deliveryRunId: String?
    public let deliveryUpdatedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case deliveryStatus = "delivery_status"
        case deliveryRunId = "delivery_run_id"
        case deliveryUpdatedAt = "delivery_updated_at"
    }

    public init(
        id: String,
        deliveryStatus: String,
        deliveryRunId: String? = nil,
        deliveryUpdatedAt: String
    ) {
        self.id = id
        self.deliveryStatus = deliveryStatus
        self.deliveryRunId = deliveryRunId
        self.deliveryUpdatedAt = deliveryUpdatedAt
    }
}

public struct FollowUpActionResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let message: String?
    public let error: String?

    public init(ok: Bool, message: String? = nil, error: String? = nil) {
        self.ok = ok
        self.message = message
        self.error = error
    }
}

public struct ActiveRunEntry: Codable, Sendable, Equatable {
    public let chatJid: String
    public let runId: String
    public let startedAt: String?
    public let phase: String?

    public init(chatJid: String, runId: String, startedAt: String? = nil, phase: String? = nil) {
        self.chatJid = chatJid
        self.runId = runId
        self.startedAt = startedAt
        self.phase = phase
    }
}

public struct StreamSnapshotActiveTool: Sendable, Equatable {
    public let toolUseId: String
    public let toolInput: String?
    public let toolName: String
    public let skillName: String?
    public let toolInputSummary: String?
    public let isNested: Bool

    public init(
        toolUseId: String,
        toolName: String,
        toolInput: String? = nil,
        skillName: String? = nil,
        toolInputSummary: String? = nil,
        isNested: Bool = false
    ) {
        self.toolUseId = toolUseId
        self.toolInput = toolInput
        self.toolName = toolName
        self.skillName = skillName
        self.toolInputSummary = toolInputSummary
        self.isNested = isNested
    }
}

public struct StreamSnapshotPayload: Sendable, Equatable {
    public let partialText: String
    public let thinkingText: String
    public let thinkingDurationMs: Int?
    public let thinkingStartedAt: TimeInterval?
    public let isThinking: Bool
    public let awaitingModel: Bool
    public let activeTools: [StreamSnapshotActiveTool]
    public let systemStatus: String?
    public let turnId: String?
    public let progress: [String]
    public let todos: [TodoItem]
    public let taskStates: [StreamSnapshotTaskState]?

    public init(
        partialText: String = "",
        thinkingText: String = "",
        thinkingDurationMs: Int? = nil,
        thinkingStartedAt: TimeInterval? = nil,
        isThinking: Bool = false,
        awaitingModel: Bool = false,
        activeTools: [StreamSnapshotActiveTool] = [],
        systemStatus: String? = nil,
        turnId: String? = nil,
        todos: [TodoItem] = [],
        progress: [String] = [],
        taskStates: [StreamSnapshotTaskState]? = nil
    ) {
        self.partialText = partialText
        self.thinkingText = thinkingText
        self.thinkingDurationMs = thinkingDurationMs
        self.thinkingStartedAt = thinkingStartedAt
        self.isThinking = isThinking
        self.awaitingModel = awaitingModel
        self.activeTools = activeTools
        self.systemStatus = systemStatus
        self.turnId = turnId
        self.progress = progress
        self.todos = todos
        self.taskStates = taskStates
    }
}

public struct MessageCreateResponse: Codable, Sendable {
    public let success: Bool?
    public let messageId: String?
    public let timestamp: String?
    public let disposition: String?
    public let runId: String?
    public let deduplicated: Bool?
    public let cleared: Bool?
}

public struct ContextUsage: Codable, Sendable, Equatable {
    public let usedTokens: Int?
    public let contextWindow: Int?
    public let percentage: Double?
    public let model: String?
    public let updatedAt: String?

    public init(
        usedTokens: Int? = nil,
        contextWindow: Int? = nil,
        percentage: Double? = nil,
        model: String? = nil,
        updatedAt: String? = nil
    ) {
        self.usedTokens = usedTokens
        self.contextWindow = contextWindow
        self.percentage = percentage
        self.model = model
        self.updatedAt = updatedAt
    }
}

public struct WorkspaceFileEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let type: String
    public let size: Int?
    public let modifiedAt: String?

    public var isDirectory: Bool { type == "directory" }

    public init(
        name: String,
        path: String,
        type: String,
        size: Int? = nil,
        modifiedAt: String? = nil
    ) {
        self.name = name
        self.path = path
        self.type = type
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public struct SessionModelSummary: Sendable, Equatable {
    public let modelConfigId: String?
    public let connectionName: String?
    public let model: String
    public let effort: String?
    public let isCustomSelection: Bool

    public init(
        modelConfigId: String? = nil,
        connectionName: String?,
        model: String,
        effort: String? = nil,
        isCustomSelection: Bool = false
    ) {
        self.modelConfigId = modelConfigId
        self.connectionName = connectionName
        self.model = model
        self.effort = effort
        self.isCustomSelection = isCustomSelection
    }
}

// MARK: - Helpers

public enum SessionAddress {
    public static func runtimeJid(workspaceJid: String, sessionId: String) -> String {
        "\(workspaceJid)#agent:\(sessionId)"
    }

    public static func split(_ runtimeJid: String) -> (workspaceJid: String, sessionId: String?) {
        guard let range = runtimeJid.range(of: "#agent:") else {
            return (runtimeJid, nil)
        }
        let workspace = String(runtimeJid[..<range.lowerBound])
        let session = String(runtimeJid[range.upperBound...])
        return (workspace, session.isEmpty ? nil : session)
    }
}
