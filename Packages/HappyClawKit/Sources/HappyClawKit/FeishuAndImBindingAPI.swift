import Foundation

// MARK: - Channel Account Rich Decoding & PATCH

public enum OptionalPatchValue<T: Sendable & Equatable>: Sendable, Equatable {
    case unchanged
    case clear
    case set(T)
}

struct RawChannelAccountPayload: Decodable {
    struct Options: Decodable {
        let domain: String?
        let streamingMode: String?
        let bypassProxy: Bool?
        let phoneNumber: String?
    }

    let id: String
    let provider: String?
    let name: String?
    let status: String?
    let transportStatus: String?
    let authMode: String?
    let authStatus: String?
    let enabled: Bool?
    let isDefault: Bool?
    let defaultWorkspaceJid: String?
    let hasCredentials: Bool?
    let isLegacyDefault: Bool?
    let lastError: String?
    let connectedAt: String?
    let options: Options?

    enum CodingKeys: String, CodingKey {
        case id, provider, name, status, enabled, options
        case transportStatus = "transport_status"
        case authMode = "auth_mode"
        case authStatus = "auth_status"
        case isDefault = "is_default"
        case defaultWorkspaceJid = "default_workspace_jid"
        case hasCredentials = "has_credentials"
        case isLegacyDefault = "is_legacy_default"
        case lastError = "last_error"
        case connectedAt = "connected_at"
    }

    func toModel() -> ChannelAccountItem {
        let resolvedStatus = transportStatus ?? status ?? "disconnected"
        return ChannelAccountItem(
            id: id,
            provider: provider ?? "im",
            name: name ?? id,
            status: resolvedStatus,
            enabled: enabled ?? true,
            pairedCount: 0,
            authMode: authMode,
            authStatus: authStatus,
            transportStatus: transportStatus ?? status,
            isDefault: isDefault,
            defaultWorkspaceJid: defaultWorkspaceJid,
            hasCredentials: hasCredentials,
            isLegacyDefault: isLegacyDefault,
            lastError: lastError,
            connectedAt: connectedAt,
            domain: options?.domain,
            streamingMode: options?.streamingMode,
            bypassProxy: options?.bypassProxy,
            phoneNumber: options?.phoneNumber
        )
    }
}

// MARK: - IM Bindings & Response Policy

public enum ImConversationKind: String, Codable, Sendable, Equatable, Hashable {
    case direct
    case group
    case topic
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw.lowercased()) ?? .unknown
    }

    public var displayName: String {
        switch self {
        case .direct: return "私聊"
        case .group: return "普通群"
        case .topic: return "话题群"
        case .unknown: return "类型未知"
        }
    }
}

public struct AvailableImGroup: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { jid }
    public let jid: String
    public let name: String
    public let channelType: String
    public let conversationKind: ImConversationKind
    public let chatMode: String?
    public let groupMessageType: String?
    public let isThreadCapable: Bool?
    public let accountId: String?
    public let accountName: String?
    public let boundAgentId: String?
    public let boundSessionId: String?
    public let boundMainJid: String?
    public let boundWorkspaceJid: String?
    public let boundTargetName: String?
    public let boundWorkspaceName: String?
    public let bindingMode: String?
    public let routingMode: String?
    public let replyPolicy: String?
    public let activationMode: String?
    public let audienceMode: String?
    public let ownerImId: String?
    public let senderAllowlistLocked: Bool
    public let memberCount: Int?
    public let addedAt: String?

    enum CodingKeys: String, CodingKey {
        case jid, name
        case channelType = "channel_type"
        case conversationKind = "conversation_kind"
        case chatMode = "chat_mode"
        case groupMessageType = "group_message_type"
        case isThreadCapable = "is_thread_capable"
        case channelAccountId = "channel_account_id"
        case channelAccountName = "channel_account_name"
        case accountId = "account_id"
        case accountName = "account_name"
        case boundAgentId = "bound_agent_id"
        case boundSessionId = "bound_session_id"
        case boundMainJid = "bound_main_jid"
        case boundWorkspaceJid = "bound_workspace_jid"
        case boundTargetName = "bound_target_name"
        case boundWorkspaceName = "bound_workspace_name"
        case bindingMode = "binding_mode"
        case routingMode = "routing_mode"
        case replyPolicy = "reply_policy"
        case activationMode = "activation_mode"
        case audienceMode = "audience_mode"
        case ownerImId = "owner_im_id"
        case senderAllowlistLocked = "sender_allowlist_locked"
        case memberCount = "member_count"
        case addedAt = "added_at"
    }

    public init(
        jid: String,
        name: String,
        channelType: String,
        conversationKind: ImConversationKind = .group,
        chatMode: String? = nil,
        groupMessageType: String? = nil,
        isThreadCapable: Bool? = nil,
        accountId: String? = nil,
        accountName: String? = nil,
        boundAgentId: String? = nil,
        boundSessionId: String? = nil,
        boundMainJid: String? = nil,
        boundWorkspaceJid: String? = nil,
        boundTargetName: String? = nil,
        boundWorkspaceName: String? = nil,
        bindingMode: String? = nil,
        routingMode: String? = nil,
        replyPolicy: String? = nil,
        activationMode: String? = nil,
        audienceMode: String? = nil,
        ownerImId: String? = nil,
        senderAllowlistLocked: Bool = false,
        memberCount: Int? = nil,
        addedAt: String? = nil
    ) {
        self.jid = jid
        self.name = name
        self.channelType = channelType
        self.conversationKind = conversationKind
        self.chatMode = chatMode
        self.groupMessageType = groupMessageType
        self.isThreadCapable = isThreadCapable
        self.accountId = accountId
        self.accountName = accountName
        self.boundAgentId = boundAgentId
        self.boundSessionId = boundSessionId
        self.boundMainJid = boundMainJid
        self.boundWorkspaceJid = boundWorkspaceJid
        self.boundTargetName = boundTargetName
        self.boundWorkspaceName = boundWorkspaceName
        self.bindingMode = bindingMode
        self.routingMode = routingMode
        self.replyPolicy = replyPolicy
        self.activationMode = activationMode
        self.audienceMode = audienceMode
        self.ownerImId = ownerImId
        self.senderAllowlistLocked = senderAllowlistLocked
        self.memberCount = memberCount
        self.addedAt = addedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jid = try c.decode(String.self, forKey: .jid)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? jid
        channelType = try c.decodeIfPresent(String.self, forKey: .channelType)
            ?? ImBindingPolicy.inferChannelType(fromJid: jid)
        let decodedKind = try c.decodeIfPresent(ImConversationKind.self, forKey: .conversationKind)
        chatMode = try c.decodeIfPresent(String.self, forKey: .chatMode)
        groupMessageType = try c.decodeIfPresent(String.self, forKey: .groupMessageType)
        isThreadCapable = try c.decodeIfPresent(Bool.self, forKey: .isThreadCapable)
        if let decodedKind {
            // Preserve backend's authoritative `conversation_kind` verbatim, including `.unknown` (fail-closed).
            conversationKind = decodedKind
        } else {
            conversationKind = ImBindingPolicy.inferConversationKind(
                jid: jid,
                chatMode: chatMode,
                groupMessageType: groupMessageType,
                isThreadCapable: isThreadCapable
            )
        }
        accountId = try c.decodeIfPresent(String.self, forKey: .channelAccountId)
            ?? c.decodeIfPresent(String.self, forKey: .accountId)
        accountName = try c.decodeIfPresent(String.self, forKey: .channelAccountName)
            ?? c.decodeIfPresent(String.self, forKey: .accountName)
        boundAgentId = try c.decodeIfPresent(String.self, forKey: .boundAgentId)
        boundSessionId = try c.decodeIfPresent(String.self, forKey: .boundSessionId)
        boundMainJid = try c.decodeIfPresent(String.self, forKey: .boundMainJid)
        boundWorkspaceJid = try c.decodeIfPresent(String.self, forKey: .boundWorkspaceJid)
        boundTargetName = try c.decodeIfPresent(String.self, forKey: .boundTargetName)
        boundWorkspaceName = try c.decodeIfPresent(String.self, forKey: .boundWorkspaceName)
        bindingMode = try c.decodeIfPresent(String.self, forKey: .bindingMode)
        routingMode = try c.decodeIfPresent(String.self, forKey: .routingMode)
        replyPolicy = try c.decodeIfPresent(String.self, forKey: .replyPolicy)
        activationMode = try c.decodeIfPresent(String.self, forKey: .activationMode)
        audienceMode = try c.decodeIfPresent(String.self, forKey: .audienceMode)
        ownerImId = try c.decodeIfPresent(String.self, forKey: .ownerImId)
        senderAllowlistLocked = try c.decodeIfPresent(Bool.self, forKey: .senderAllowlistLocked) ?? false
        memberCount = try c.decodeIfPresent(Int.self, forKey: .memberCount)
        addedAt = try c.decodeIfPresent(String.self, forKey: .addedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(jid, forKey: .jid)
        try c.encode(name, forKey: .name)
        try c.encode(channelType, forKey: .channelType)
        try c.encode(conversationKind, forKey: .conversationKind)
        try c.encodeIfPresent(chatMode, forKey: .chatMode)
        try c.encodeIfPresent(groupMessageType, forKey: .groupMessageType)
        try c.encodeIfPresent(isThreadCapable, forKey: .isThreadCapable)
        try c.encodeIfPresent(accountId, forKey: .channelAccountId)
        try c.encodeIfPresent(accountName, forKey: .channelAccountName)
        try c.encodeIfPresent(boundAgentId, forKey: .boundAgentId)
        try c.encodeIfPresent(boundSessionId, forKey: .boundSessionId)
        try c.encodeIfPresent(boundMainJid, forKey: .boundMainJid)
        try c.encodeIfPresent(boundWorkspaceJid, forKey: .boundWorkspaceJid)
        try c.encodeIfPresent(boundTargetName, forKey: .boundTargetName)
        try c.encodeIfPresent(boundWorkspaceName, forKey: .boundWorkspaceName)
        try c.encodeIfPresent(bindingMode, forKey: .bindingMode)
        try c.encodeIfPresent(routingMode, forKey: .routingMode)
        try c.encodeIfPresent(replyPolicy, forKey: .replyPolicy)
        try c.encodeIfPresent(activationMode, forKey: .activationMode)
        try c.encodeIfPresent(audienceMode, forKey: .audienceMode)
        try c.encodeIfPresent(ownerImId, forKey: .ownerImId)
        try c.encode(senderAllowlistLocked, forKey: .senderAllowlistLocked)
        try c.encodeIfPresent(memberCount, forKey: .memberCount)
        try c.encodeIfPresent(addedAt, forKey: .addedAt)
    }
}

public enum ImBindingPolicy {
    public static func inferChannelType(fromJid jid: String) -> String {
        let prefix = jid.split(separator: ":", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
        switch prefix {
        case "feishu", "telegram", "qq", "wechat", "wecom", "dingtalk", "discord", "whatsapp":
            return prefix
        default:
            return "im"
        }
    }

    public static func channelDisplayName(_ channelType: String) -> String {
        switch channelType.lowercased() {
        case "feishu": return "飞书"
        case "telegram": return "Telegram"
        case "qq": return "QQ"
        case "wechat": return "微信"
        case "wecom": return "企业微信"
        case "dingtalk": return "钉钉"
        case "discord": return "Discord"
        case "whatsapp": return "WhatsApp"
        default: return channelType.uppercased()
        }
    }

    /// Mirrors backend `resolveChannelConversationKind` (`src/channel-conversation-kind.ts`)
    /// when talking to legacy servers that omit `conversation_kind`.
    /// Crucially, `isThreadCapable` MUST NEVER classify Feishu chats as `.topic`, because legacy
    /// Feishu mention routing wrote `is_thread_capable = 1` onto opaque `oc_*` P2P and ordinary groups.
    public static func inferConversationKind(
        jid: String,
        chatMode: String? = nil,
        groupMessageType: String? = nil,
        isThreadCapable: Bool? = nil
    ) -> ImConversationKind {
        let baseJid = jid.split(separator: "#", maxSplits: 1).first.map(String.init) ?? jid
        let normalizedMode = chatMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedMessageType = groupMessageType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if baseJid.hasPrefix("feishu:") {
            if normalizedMode == "p2p" { return .direct }
            if normalizedMode == "topic" || normalizedMessageType == "thread" { return .topic }
            if normalizedMode == "group" { return .group }
            return .unknown
        }
        if baseJid.hasPrefix("qq:") {
            if baseJid.hasPrefix("qq:c2c:") { return .direct }
            if baseJid.hasPrefix("qq:group:") { return .group }
            return .unknown
        }
        if baseJid.hasPrefix("dingtalk:") {
            if baseJid.hasPrefix("dingtalk:c2c:") { return .direct }
            return baseJid.count > "dingtalk:".count ? .group : .unknown
        }
        if baseJid.hasPrefix("discord:") {
            if baseJid.hasPrefix("discord:dm:") { return .direct }
            return baseJid.count > "discord:".count ? .group : .unknown
        }
        if baseJid.hasPrefix("wecom:") {
            if baseJid.hasPrefix("wecom:c2c:") { return .direct }
            if baseJid.hasPrefix("wecom:group:") { return .group }
            return .unknown
        }
        if baseJid.hasPrefix("whatsapp:") {
            let directSuffixes = ["@s.whatsapp.net", "@c.us", "@lid", "@hosted", "@hosted.lid"]
            if directSuffixes.contains(where: { baseJid.hasSuffix($0) }) { return .direct }
            if baseJid.hasSuffix("@g.us") { return .group }
            return .unknown
        }
        if baseJid.hasPrefix("wechat:") {
            return baseJid.count > "wechat:".count ? .direct : .unknown
        }
        if baseJid.hasPrefix("telegram:") {
            let rawId = String(baseJid.dropFirst("telegram:".count))
            if let numericId = Int64(rawId), String(numericId) == rawId {
                if numericId > 0 { return .direct }
                if numericId < 0 { return isThreadCapable == true ? .topic : .group }
            }
            return .unknown
        }
        return .unknown
    }
}

// MARK: - Feishu Ordinary Group Team Mode (团队模式)

public enum TeamAdmissionOutcome: String, Codable, Sendable, CaseIterable, Identifiable, Equatable {
    case explicit
    case inferred
    case ignore

    public var id: String { rawValue }
}

public struct TeamAdmissionTable: Codable, Sendable, Equatable {
    public var listedUnaddressed: TeamAdmissionOutcome
    public var unlistedAddressed: TeamAdmissionOutcome
    public var unlistedUnaddressed: TeamAdmissionOutcome

    public init(
        listedUnaddressed: TeamAdmissionOutcome = .inferred,
        unlistedAddressed: TeamAdmissionOutcome = .inferred,
        unlistedUnaddressed: TeamAdmissionOutcome = .ignore
    ) {
        self.listedUnaddressed = listedUnaddressed
        self.unlistedAddressed = unlistedAddressed
        self.unlistedUnaddressed = unlistedUnaddressed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listedUnaddressed = try c.decodeIfPresent(TeamAdmissionOutcome.self, forKey: .listedUnaddressed) ?? .inferred
        unlistedAddressed = try c.decodeIfPresent(TeamAdmissionOutcome.self, forKey: .unlistedAddressed) ?? .inferred
        unlistedUnaddressed = try c.decodeIfPresent(TeamAdmissionOutcome.self, forKey: .unlistedUnaddressed) ?? .ignore
    }
}

public enum TeamAcceptMode: String, Codable, Sendable, CaseIterable, Identifiable, Equatable {
    case off
    case observe
    case auto

    public var id: String { rawValue }
}

public struct TeamRule: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var instruction: String
    public var enabled: Bool

    public init(id: String = UUID().uuidString, name: String, instruction: String, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.instruction = instruction
        self.enabled = enabled
    }
}

public struct TeamSettings: Codable, Sendable, Equatable {
    public var version: Int?
    public var enabled: Bool
    public var admission: TeamAdmissionTable
    public var acceptMode: TeamAcceptMode
    public var rules: [TeamRule]

    public init(
        version: Int? = nil,
        enabled: Bool = false,
        admission: TeamAdmissionTable = TeamAdmissionTable(),
        acceptMode: TeamAcceptMode = .off,
        rules: [TeamRule] = []
    ) {
        self.version = version
        self.enabled = enabled
        self.admission = admission
        self.acceptMode = acceptMode
        self.rules = rules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        admission = try c.decodeIfPresent(TeamAdmissionTable.self, forKey: .admission) ?? TeamAdmissionTable()
        acceptMode = try c.decodeIfPresent(TeamAcceptMode.self, forKey: .acceptMode) ?? .off
        rules = try c.decodeIfPresent([TeamRule].self, forKey: .rules) ?? []
    }
}

public struct TeamMountView: Codable, Sendable, Identifiable, Equatable {
    public var id: String { channelJid }
    public let channelJid: String
    public let channelName: String?
    public let eligible: Bool
    public let ineligibleReason: String?
    public let settings: TeamSettings
    public let routerAgentId: String?

    public init(
        channelJid: String,
        channelName: String? = nil,
        eligible: Bool = true,
        ineligibleReason: String? = nil,
        settings: TeamSettings = TeamSettings(),
        routerAgentId: String? = nil
    ) {
        self.channelJid = channelJid
        self.channelName = channelName
        self.eligible = eligible
        self.ineligibleReason = ineligibleReason
        self.settings = settings
        self.routerAgentId = routerAgentId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channelJid = try c.decode(String.self, forKey: .channelJid)
        channelName = try c.decodeIfPresent(String.self, forKey: .channelName)
        eligible = try c.decodeIfPresent(Bool.self, forKey: .eligible) ?? false
        ineligibleReason = try c.decodeIfPresent(String.self, forKey: .ineligibleReason)
        settings = try c.decodeIfPresent(TeamSettings.self, forKey: .settings) ?? TeamSettings()
        routerAgentId = try c.decodeIfPresent(String.self, forKey: .routerAgentId)
    }
}
