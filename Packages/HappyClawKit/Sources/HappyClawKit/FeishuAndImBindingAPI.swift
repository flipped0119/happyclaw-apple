import Foundation

// MARK: - Feishu / Lark One-Click App Registration

public enum FeishuBrand: String, Codable, Sendable, CaseIterable, Identifiable, Equatable {
    case feishu
    case lark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .feishu: return "飞书（中国大陆）"
        case .lark: return "Lark（国际版）"
        }
    }

    public var shortName: String {
        switch self {
        case .feishu: return "飞书"
        case .lark: return "Lark"
        }
    }

    public var consoleBaseURL: String {
        switch self {
        case .feishu: return "https://open.feishu.cn/app"
        case .lark: return "https://open.larksuite.com/app"
        }
    }
}

public enum FeishuRegistrationStatus: String, Codable, Sendable, Equatable {
    case pending
    case creating
    case success
    case expired
    case denied
    case error
    case cancelled
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unknown
    }

    public var isTerminal: Bool {
        switch self {
        case .pending, .creating:
            return false
        case .success, .expired, .denied, .error, .cancelled, .unknown:
            return true
        }
    }
}

public struct FeishuRegistration: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let status: FeishuRegistrationStatus
    public let brand: FeishuBrand
    public let userCode: String?
    public let verificationUrl: String?
    public let qrDataUrl: String?
    public let expiresAt: String?
    public let interval: Int?
    public let error: String?
    public let accountId: String?
    public let eventConsoleUrl: String?

    enum CodingKeys: String, CodingKey {
        case id, status, brand, interval, error
        case userCode = "user_code"
        case verificationUrl = "verification_url"
        case qrDataUrl = "qr_data_url"
        case expiresAt = "expires_at"
        case accountId = "account_id"
        case eventConsoleUrl = "event_console_url"
    }

    public init(
        id: String,
        status: FeishuRegistrationStatus,
        brand: FeishuBrand = .feishu,
        userCode: String? = nil,
        verificationUrl: String? = nil,
        qrDataUrl: String? = nil,
        expiresAt: String? = nil,
        interval: Int? = nil,
        error: String? = nil,
        accountId: String? = nil,
        eventConsoleUrl: String? = nil
    ) {
        self.id = id
        self.status = status
        self.brand = brand
        self.userCode = userCode
        self.verificationUrl = verificationUrl
        self.qrDataUrl = qrDataUrl
        self.expiresAt = expiresAt
        self.interval = interval
        self.error = error
        self.accountId = accountId
        self.eventConsoleUrl = eventConsoleUrl
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        status = try c.decodeIfPresent(FeishuRegistrationStatus.self, forKey: .status) ?? .unknown
        if let rawBrand = try c.decodeIfPresent(String.self, forKey: .brand),
           let parsedBrand = FeishuBrand(rawValue: rawBrand.lowercased()) {
            brand = parsedBrand
        } else {
            brand = .feishu
        }
        userCode = try c.decodeIfPresent(String.self, forKey: .userCode)
        verificationUrl = try c.decodeIfPresent(String.self, forKey: .verificationUrl)
        qrDataUrl = try c.decodeIfPresent(String.self, forKey: .qrDataUrl)
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
        interval = try c.decodeIfPresent(Int.self, forKey: .interval)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        accountId = try c.decodeIfPresent(String.self, forKey: .accountId)
        eventConsoleUrl = try c.decodeIfPresent(String.self, forKey: .eventConsoleUrl)
    }

    /// The poll GET response intentionally omits `qr_data_url` because the QR image never changes.
    /// Merge the latest poll state while keeping the original QR image and verification links if needed.
    public func mergingPolled(_ newer: FeishuRegistration) -> FeishuRegistration {
        FeishuRegistration(
            id: newer.id,
            status: newer.status,
            brand: newer.brand,
            userCode: newer.userCode ?? userCode,
            verificationUrl: newer.verificationUrl ?? verificationUrl,
            qrDataUrl: newer.qrDataUrl ?? qrDataUrl,
            expiresAt: newer.expiresAt ?? expiresAt,
            interval: newer.interval ?? interval,
            error: newer.error,
            accountId: newer.accountId ?? accountId,
            eventConsoleUrl: newer.eventConsoleUrl ?? eventConsoleUrl
        )
    }
}

public struct FeishuRegistrationPollResult: Sendable, Equatable {
    public let registration: FeishuRegistration
    public let account: ChannelAccountItem?

    public init(registration: FeishuRegistration, account: ChannelAccountItem? = nil) {
        self.registration = registration
        self.account = account
    }
}

public struct FeishuEventSubscriptionItem: Sendable, Identifiable, Equatable {
    public var id: String { eventKey }
    public let eventKey: String
    public let title: String
    public let purpose: String

    public init(eventKey: String, title: String, purpose: String) {
        self.eventKey = eventKey
        self.title = title
        self.purpose = purpose
    }

    /// Manual event subscriptions to add after one-click Feishu app creation
    /// (`im.message.receive_v1` is automatically added by Feishu's onboarding flow).
    public static let manualSubscriptions: [FeishuEventSubscriptionItem] = [
        FeishuEventSubscriptionItem(
            eventKey: "card.action.trigger",
            title: "卡片回传交互",
            purpose: "支持审批卡片、选项按钮与交互回传"
        ),
        FeishuEventSubscriptionItem(
            eventKey: "im.message.recalled_v1",
            title: "消息撤回",
            purpose: "同步处理飞书侧撤回的消息"
        ),
        FeishuEventSubscriptionItem(
            eventKey: "im.chat.member.bot.added_v1",
            title: "机器人进群",
            purpose: "拉入群聊后自动发现并纳入可绑定列表"
        ),
        FeishuEventSubscriptionItem(
            eventKey: "im.chat.member.bot.deleted_v1",
            title: "机器人移出群",
            purpose: "移出群聊后自动清理无效群状态"
        ),
        FeishuEventSubscriptionItem(
            eventKey: "im.chat.disbanded_v1",
            title: "群解散",
            purpose: "群解散后及时同步绑定状态"
        )
    ]
}

// MARK: - Channel Account Rich Decoding & PATCH

public enum OptionalPatchValue<T: Sendable & Equatable>: Sendable, Equatable {
    case unchanged
    case clear
    case set(T)
}

public struct ChannelAccountPatch: Sendable, Equatable {
    public var name: String?
    public var enabled: Bool?
    public var isDefault: Bool?
    public var defaultWorkspaceJid: OptionalPatchValue<String>
    public var credentials: [String: String]?

    public init(
        name: String? = nil,
        enabled: Bool? = nil,
        isDefault: Bool? = nil,
        defaultWorkspaceJid: OptionalPatchValue<String> = .unchanged,
        credentials: [String: String]? = nil
    ) {
        self.name = name
        self.enabled = enabled
        self.isDefault = isDefault
        self.defaultWorkspaceJid = defaultWorkspaceJid
        self.credentials = credentials
    }

    func toJSON() -> HCJSON {
        var obj: [String: HCJSON] = [:]
        if let name { obj["name"] = .string(name) }
        if let enabled { obj["enabled"] = .bool(enabled) }
        if let isDefault { obj["is_default"] = .bool(isDefault) }
        switch defaultWorkspaceJid {
        case .unchanged:
            break
        case .clear:
            obj["default_workspace_jid"] = .null
        case let .set(value):
            obj["default_workspace_jid"] = value.isEmpty ? .null : .string(value)
        }
        if let credentials, !credentials.isEmpty {
            obj["credentials"] = .strings(credentials)
        }
        return .object(obj)
    }
}

public enum ChannelAccountValidation {
    /// Matches backend zod `z.string().trim().min(1).max(80)` (UTF-16 length in JS).
    public static let maxNameUTF16Length = 80

    public static func nameProblem(_ name: String, required: Bool) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return required ? "请填写账号名称" : nil
        }
        if trimmed.utf16.count > maxNameUTF16Length {
            return "账号名称过长（最多 \(maxNameUTF16Length) 个字符，emoji 按双字符计算）"
        }
        return nil
    }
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

public enum ImBindingScope: String, Codable, Sendable, Equatable, Hashable {
    case session
    case workspace
}

public enum ImActivationMode: String, Codable, Sendable, CaseIterable, Identifiable, Equatable {
    case auto
    case always
    case whenMentioned = "when_mentioned"
    case ownerMentioned = "owner_mentioned"
    case disabled

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "沿用默认"
        case .always: return "响应所有允许消息"
        case .whenMentioned: return "仅 @机器人 时响应"
        case .ownerMentioned: return "仅主人 @机器人 时响应"
        case .disabled: return "暂停响应"
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: return "默认"
        case .always: return "全部消息"
        case .whenMentioned: return "仅 @"
        case .ownerMentioned: return "仅主人 @"
        case .disabled: return "暂停"
        }
    }
}

public enum ImAudienceMode: String, Codable, Sendable, CaseIterable, Identifiable, Equatable {
    case everyone
    case ownerOnly = "owner_only"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .everyone: return "响应所有人"
        case .ownerOnly: return "仅响应主人"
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

    public var effectiveBoundSessionId: String? {
        if let boundSessionId, !boundSessionId.isEmpty { return boundSessionId }
        if let boundAgentId, !boundAgentId.isEmpty { return boundAgentId }
        return nil
    }

    public var effectiveBoundWorkspaceJid: String? {
        if let boundWorkspaceJid, !boundWorkspaceJid.isEmpty { return boundWorkspaceJid }
        if let boundMainJid, !boundMainJid.isEmpty { return boundMainJid }
        return nil
    }

    /// Returns `.workspace` for topic groups, `.session` for direct/ordinary groups,
    /// or `nil` when `conversationKind == .unknown` (fail-closed; must sync or interact first).
    public var bindingScope: ImBindingScope? {
        ImBindingPolicy.resolveBindingScope(self)
    }

    public var isBindable: Bool {
        bindingScope != nil
    }

    public var isBound: Bool {
        effectiveBoundSessionId != nil || effectiveBoundWorkspaceJid != nil
    }

    public var hasPolicyMismatch: Bool {
        ImBindingPolicy.hasBindingPolicyMismatch(self)
    }

    public var isFeishuP2p: Bool {
        ImBindingPolicy.isFeishuP2p(self)
    }

    public var resolvedActivationMode: ImActivationMode {
        guard let activationMode, let mode = ImActivationMode(rawValue: activationMode) else {
            return .auto
        }
        return mode
    }

    public var resolvedAudienceMode: ImAudienceMode {
        guard let audienceMode, let mode = ImAudienceMode(rawValue: audienceMode) else {
            return .everyone
        }
        return mode
    }
}

public struct ImGroupSyncResult: Codable, Sendable, Equatable {
    public let success: Bool
    public let discovered: Int?
    public let updated: Int?

    public init(success: Bool = true, discovered: Int? = nil, updated: Int? = nil) {
        self.success = success
        self.discovered = discovered
        self.updated = updated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = try c.decodeIfPresent(Bool.self, forKey: .success) ?? true
        discovered = try c.decodeIfPresent(Int.self, forKey: .discovered)
        updated = try c.decodeIfPresent(Int.self, forKey: .updated)
    }

    enum CodingKeys: String, CodingKey {
        case success, discovered, updated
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

    public static let unknownConversationKindHint = "会话类型未知，请先在 IM 中与机器人互动或点击同步后再绑定"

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

    public static func resolveBindingScope(_ group: AvailableImGroup) -> ImBindingScope? {
        switch group.conversationKind {
        case .topic: return .workspace
        case .direct, .group: return .session
        case .unknown: return nil
        }
    }

    public static func isFeishuP2p(_ group: AvailableImGroup) -> Bool {
        group.channelType.lowercased() == "feishu" && group.conversationKind == .direct
    }

    /// Mirrors Web `hasBindingPolicyMismatch(group)` (`web/src/utils/im-binding-policy.ts`):
    /// - unbound chats are never mismatched
    /// - bound chats whose `conversation_kind == .unknown` are flagged mismatched (fail-closed)
    /// - topic groups must bind to a workspace (thread_map), never a single session
    /// - direct / ordinary groups must bind to a session, never directly to a workspace or `thread_map`
    public static func hasBindingPolicyMismatch(_ group: AvailableImGroup) -> Bool {
        let hasSession = group.effectiveBoundSessionId != nil
        let hasWorkspace = group.effectiveBoundWorkspaceJid != nil
        if !hasSession && !hasWorkspace {
            return false
        }
        guard let scope = resolveBindingScope(group) else {
            return true
        }
        switch scope {
        case .workspace:
            return hasSession
        case .session:
            return !hasSession
                || group.routingMode == "thread_map"
                || group.bindingMode == "thread_map"
        }
    }

    public static func availableActivationModes(for group: AvailableImGroup) -> [ImActivationMode] {
        let isFeishu = group.channelType.lowercased() == "feishu"
        if isFeishuP2p(group) {
            return [.auto, .always, .disabled]
        }
        if isFeishu {
            return [.auto, .always, .whenMentioned, .disabled]
        }
        return [.auto, .always, .whenMentioned, .ownerMentioned, .disabled]
    }

    public static func supportsAudienceMode(_ group: AvailableImGroup) -> Bool {
        group.channelType.lowercased() == "feishu"
            && (group.conversationKind == .group || group.conversationKind == .topic)
            && !hasBindingPolicyMismatch(group)
    }

    public static func canCarryTeamMode(_ group: AvailableImGroup) -> Bool {
        group.channelType.lowercased() == "feishu"
            && group.conversationKind == .group
            && !hasBindingPolicyMismatch(group)
            && group.effectiveBoundSessionId != nil
    }

    /// Validates that a JID passed to `DELETE /api/groups/:imJid` is a non-empty IM chat JID
    /// and never a `web:` workspace JID (which shares the same endpoint namespace on the server).
    public static func validateDeletableImJid(_ jid: String) -> String? {
        let trimmed = jid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "聊天 JID 不能为空。"
        }
        if trimmed.lowercased().hasPrefix("web:") {
            return "不能通过删除 IM 聊天接口删除 Web 工作区（\(trimmed)）。"
        }
        guard let colonIndex = trimmed.firstIndex(of: ":"),
              colonIndex > trimmed.startIndex,
              trimmed.index(after: colonIndex) < trimmed.endIndex else {
            return "无效的 IM 聊天 JID：\(trimmed)"
        }
        return nil
    }
}

// MARK: - Feishu Ordinary Group Team Mode (团队模式)

public enum TeamAdmissionOutcome: String, Codable, Sendable, CaseIterable, Identifiable, Equatable {
    case explicit
    case inferred
    case ignore

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .explicit: return "算请求"
        case .inferred: return "只作候选"
        case .ignore: return "忽略"
        }
    }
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

    public var label: String {
        switch self {
        case .off: return "关闭"
        case .observe: return "只记录"
        case .auto: return "自动"
        }
    }

    public var description: String {
        switch self {
        case .off: return "只处理明确请求，候选一律忽略。"
        case .observe: return "候选命中规则时只记一条决策，不开工作项，供你复核。"
        case .auto: return "候选命中规则时自动开一个只读工作项。"
        }
    }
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

    /// Validates draft before `PUT /api/workspaces/:jid/team-mounts/:channelJid`.
    /// Returns the first human-readable validation error, or `nil` when valid.
    public var validationProblem: String? {
        if rules.count > 20 {
            return "主动处理规则最多 20 条"
        }
        var seenIds = Set<String>()
        for (index, rule) in rules.enumerated() {
            let trimmedName = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedInstruction = rule.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedName.isEmpty {
                return "第 \(index + 1) 条规则缺少名称"
            }
            if trimmedName.utf16.count > 60 {
                return "规则「\(trimmedName)」名称不能超过 60 个字符（emoji 按双字符计算）"
            }
            if trimmedInstruction.isEmpty {
                return "规则「\(trimmedName)」缺少说明"
            }
            if trimmedInstruction.utf16.count > 2000 {
                return "规则「\(trimmedName)」说明不能超过 2000 个字符（emoji 按双字符计算）"
            }
            if rule.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || rule.id.utf16.count > 64
                || !seenIds.insert(rule.id).inserted {
                return "规则「\(trimmedName)」ID 重复、为空或超过 64 个字符"
            }
        }
        return nil
    }

    /// Server-owned `version` must be omitted from the PUT request body (`TeamSettingsBodySchema`).
    func toPutBody() -> HCJSON {
        let rulesJSON: [HCJSON] = rules.map { rule in
            .object([
                "id": .string(rule.id),
                "name": .string(rule.name.trimmingCharacters(in: .whitespacesAndNewlines)),
                "instruction": .string(rule.instruction.trimmingCharacters(in: .whitespacesAndNewlines)),
                "enabled": .bool(rule.enabled)
            ])
        }
        return .object([
            "settings": .object([
                "enabled": .bool(enabled),
                "admission": .object([
                    "listedUnaddressed": .string(admission.listedUnaddressed.rawValue),
                    "unlistedAddressed": .string(admission.unlistedAddressed.rawValue),
                    "unlistedUnaddressed": .string(admission.unlistedUnaddressed.rawValue)
                ]),
                "acceptMode": .string(acceptMode.rawValue),
                "rules": .array(rulesJSON)
            ])
        ])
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

/// Pure form-state rules for `TeamModeSheet`:
/// - Network load failure (`loadFailed == true` or `mount == nil`) blocks toggling and saving so
///   empty defaults can never overwrite persisted server rules.
/// - An ineligible mount that is currently enabled can still be switched OFF and saved so the user
///   is never trapped in a broken enabled state.
public enum TeamModeFormPolicy {
    public static func canToggleEnabled(
        mount: TeamMountView?,
        loadFailed: Bool,
        draftEnabled: Bool
    ) -> Bool {
        guard !loadFailed, let mount else { return false }
        if mount.eligible { return true }
        return mount.settings.enabled || draftEnabled
    }

    public static func canSave(
        mount: TeamMountView?,
        loadFailed: Bool,
        isLoading: Bool,
        isSaving: Bool,
        draft: TeamSettings
    ) -> Bool {
        guard !isLoading, !isSaving, !loadFailed, let mount else { return false }
        guard draft.validationProblem == nil else { return false }
        if mount.eligible { return true }
        return mount.settings.enabled && !draft.enabled
    }
}

// MARK: - API Client Methods

public extension HappyClawAPIClient {
    // MARK: Feishu One-Click App Registration

    func startFeishuAppRegistration(brand: FeishuBrand, name: String? = nil) async throws -> FeishuRegistration {
        struct Envelope: Decodable { let registration: FeishuRegistration }
        var body: [String: HCJSON] = ["brand": .string(brand.rawValue)]
        if let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            body["name"] = .string(trimmed)
        }
        let env: Envelope = try await request(
            "POST",
            path: "/api/channel-accounts/feishu/registrations",
            body: HCJSON.object(body)
        )
        return env.registration
    }

    func pollFeishuAppRegistration(id: String) async throws -> FeishuRegistrationPollResult {
        struct Envelope: Decodable {
            let registration: FeishuRegistration
            let account: RawChannelAccountPayload?
        }
        let env: Envelope = try await request(
            "GET",
            path: "/api/channel-accounts/feishu/registrations/\(encodePathSegment(id))"
        )
        return FeishuRegistrationPollResult(
            registration: env.registration,
            account: env.account?.toModel()
        )
    }

    func cancelFeishuAppRegistration(id: String) async throws {
        let _: HCJSON = try await request(
            "DELETE",
            path: "/api/channel-accounts/feishu/registrations/\(encodePathSegment(id))"
        )
    }

    // MARK: Channel Account Detail & Partial Update

    func fetchChannelAccountDetail(id: String) async throws -> ChannelAccountItem {
        struct Envelope: Decodable { let account: RawChannelAccountPayload }
        let env: Envelope = try await request(
            "GET",
            path: "/api/channel-accounts/\(encodePathSegment(id))"
        )
        return env.account.toModel()
    }

    func updateChannelAccount(id: String, patch: ChannelAccountPatch) async throws -> ChannelAccountItem {
        struct Envelope: Decodable { let account: RawChannelAccountPayload }
        let env: Envelope = try await request(
            "PATCH",
            path: "/api/channel-accounts/\(encodePathSegment(id))",
            body: patch.toJSON()
        )
        return env.account.toModel()
    }

    // MARK: IM Groups & Bindings

    func fetchImGroups(workspaceJid: String) async throws -> [AvailableImGroup] {
        struct Envelope: Decodable {
            let imGroups: [AvailableImGroup]?
            let groups: [AvailableImGroup]?
        }
        let env: Envelope = try await request(
            "GET",
            path: "/api/groups/\(encodePathSegment(workspaceJid))/im-groups"
        )
        return env.imGroups ?? env.groups ?? []
    }

    func syncImGroups(workspaceJid: String) async throws -> ImGroupSyncResult {
        try await request(
            "POST",
            path: "/api/groups/\(encodePathSegment(workspaceJid))/im-groups/sync"
        )
    }

    func bindSessionImGroup(
        workspaceJid: String,
        sessionId: String,
        imJid: String,
        force: Bool = false,
        activationMode: ImActivationMode? = nil,
        audienceMode: ImAudienceMode? = nil
    ) async throws {
        var body: [String: HCJSON] = [
            "im_jid": .string(imJid),
            "reply_policy": .string("source_only")
        ]
        if force { body["force"] = .bool(true) }
        if let activationMode { body["activation_mode"] = .string(activationMode.rawValue) }
        if let audienceMode { body["audience_mode"] = .string(audienceMode.rawValue) }
        let _: HCJSON = try await request(
            "PUT",
            path: "/api/groups/\(encodePathSegment(workspaceJid))/sessions/\(encodePathSegment(sessionId))/im-binding",
            body: HCJSON.object(body)
        )
    }

    func unbindSessionImGroup(workspaceJid: String, sessionId: String, imJid: String) async throws {
        let _: HCJSON = try await request(
            "DELETE",
            path: "/api/groups/\(encodePathSegment(workspaceJid))/sessions/\(encodePathSegment(sessionId))/im-binding/\(encodePathSegment(imJid))"
        )
    }

    func bindWorkspaceImGroup(
        workspaceJid: String,
        imJid: String,
        force: Bool = false,
        activationMode: ImActivationMode? = nil,
        audienceMode: ImAudienceMode? = nil,
        ownerImId: String? = nil
    ) async throws {
        var body: [String: HCJSON] = [
            "im_jid": .string(imJid),
            "reply_policy": .string("source_only")
        ]
        if force { body["force"] = .bool(true) }
        if let activationMode { body["activation_mode"] = .string(activationMode.rawValue) }
        if let audienceMode { body["audience_mode"] = .string(audienceMode.rawValue) }
        if let ownerImId { body["owner_im_id"] = ownerImId.isEmpty ? .null : .string(ownerImId) }
        let _: HCJSON = try await request(
            "PUT",
            path: "/api/groups/\(encodePathSegment(workspaceJid))/im-binding",
            body: HCJSON.object(body)
        )
    }

    func unbindWorkspaceImGroup(workspaceJid: String, imJid: String) async throws {
        let _: HCJSON = try await request(
            "DELETE",
            path: "/api/groups/\(encodePathSegment(workspaceJid))/im-binding/\(encodePathSegment(imJid))"
        )
    }

    func updateGlobalImBinding(
        imJid: String,
        targetMainJid: String? = nil,
        targetSessionId: String? = nil,
        unbind: Bool = false,
        force: Bool = false,
        activationMode: ImActivationMode? = nil,
        audienceMode: ImAudienceMode? = nil,
        ownerImId: OptionalPatchValue<String> = .unchanged
    ) async throws {
        var body: [String: HCJSON] = [:]
        if unbind {
            body["unbind"] = .bool(true)
        } else {
            body["reply_policy"] = .string("source_only")
            if let targetMainJid, !targetMainJid.isEmpty {
                body["target_main_jid"] = .string(targetMainJid)
            }
            if let targetSessionId, !targetSessionId.isEmpty {
                body["target_session_id"] = .string(targetSessionId)
            }
            if force { body["force"] = .bool(true) }
            if let activationMode { body["activation_mode"] = .string(activationMode.rawValue) }
            if let audienceMode { body["audience_mode"] = .string(audienceMode.rawValue) }
            switch ownerImId {
            case .unchanged: break
            case .clear: body["owner_im_id"] = .null
            case let .set(value): body["owner_im_id"] = value.isEmpty ? .null : .string(value)
            }
        }
        let _: HCJSON = try await request(
            "PUT",
            path: "/api/config/user-im/bindings/\(encodePathSegment(imJid))",
            body: HCJSON.object(body)
        )
    }

    func resetImSenderAllowlist(imJid: String) async throws {
        let _: HCJSON = try await request(
            "POST",
            path: "/api/config/user-im/bindings/\(encodePathSegment(imJid))/reset-allowlist"
        )
    }

    func deleteImGroupRecord(imJid: String) async throws {
        if let problem = ImBindingPolicy.validateDeletableImJid(imJid) {
            throw HappyClawAPIError.validationFailed(problem)
        }
        let _: HCJSON = try await request(
            "DELETE",
            path: "/api/groups/\(encodePathSegment(imJid))"
        )
    }

    // MARK: Team Mode (Feishu Ordinary Groups)

    func fetchTeamMounts(workspaceJid: String) async throws -> [TeamMountView] {
        struct Envelope: Decodable { let mounts: [TeamMountView]? }
        let env: Envelope = try await request(
            "GET",
            path: "/api/workspaces/\(encodePathSegment(workspaceJid))/team-mounts"
        )
        return env.mounts ?? []
    }

    func saveTeamMountSettings(
        workspaceJid: String,
        channelJid: String,
        settings: TeamSettings
    ) async throws -> TeamMountView {
        struct Envelope: Decodable { let mount: TeamMountView }
        let env: Envelope = try await request(
            "PUT",
            path: "/api/workspaces/\(encodePathSegment(workspaceJid))/team-mounts/\(encodePathSegment(channelJid))",
            body: settings.toPutBody()
        )
        return env.mount
    }
}
