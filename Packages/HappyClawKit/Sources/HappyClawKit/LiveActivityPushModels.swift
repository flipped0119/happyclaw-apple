import Foundation

// MARK: - Device Identity & Confirmed Policy DTOs (RFC-0002 §2.3 / §2.4)

public struct APNsDeviceIdentity: Codable, Equatable, Hashable, Sendable {
    public let deviceId: String
    public let deviceSecret: String
    public let bindingId: String
    public let bindingTag: String
    public let accountHash: String
    public let bindingEpoch: Int
    public let serverGeneration: Int

    public init(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        bindingTag: String,
        accountHash: String,
        bindingEpoch: Int,
        serverGeneration: Int = 1
    ) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingId = bindingId
        self.bindingTag = bindingTag
        self.accountHash = accountHash
        self.bindingEpoch = bindingEpoch
        self.serverGeneration = serverGeneration
    }
}

public enum APNsPrivacyMode: String, Codable, Equatable, Hashable, Sendable {
    case full
    case redacted

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = raw == "full" ? .full : .redacted
    }
}

/// Canonical 9-field server-confirmed device policy DTO shared by `POST /device-bind`,
/// `PUT /device-policy`, and local Keychain `confirmedPolicySummary` (RFC-0002 §2.4).
public struct ConfirmedDevicePolicy: Codable, Equatable, Hashable, Sendable {
    public let policyRevision: Int
    public let privacyEpoch: Int
    public let privacyMode: APNsPrivacyMode
    public let fullPreviewLeaseUntilMs: Int64?
    public let globalHidePreview: Bool
    public let badgeEnabled: Bool
    public let timeSensitiveEnabled: Bool
    public let liveActivityEnabled: Bool
    public let supportsVersionedWorkItemActions: Bool

    public init(
        policyRevision: Int,
        privacyEpoch: Int,
        privacyMode: APNsPrivacyMode,
        fullPreviewLeaseUntilMs: Int64?,
        globalHidePreview: Bool,
        badgeEnabled: Bool,
        timeSensitiveEnabled: Bool,
        liveActivityEnabled: Bool,
        supportsVersionedWorkItemActions: Bool
    ) {
        self.policyRevision = policyRevision
        self.privacyEpoch = privacyEpoch
        self.privacyMode = privacyMode
        self.fullPreviewLeaseUntilMs = fullPreviewLeaseUntilMs
        self.globalHidePreview = globalHidePreview
        self.badgeEnabled = badgeEnabled
        self.timeSensitiveEnabled = timeSensitiveEnabled
        self.liveActivityEnabled = liveActivityEnabled
        self.supportsVersionedWorkItemActions = supportsVersionedWorkItemActions
    }

    enum CodingKeys: String, CodingKey {
        case policyRevision = "policy_revision"
        case privacyEpoch = "privacy_epoch"
        case privacyMode = "privacy_mode"
        case fullPreviewLeaseUntilMs = "full_preview_lease_until_ms"
        case globalHidePreview = "global_hide_preview"
        case badgeEnabled = "badge_enabled"
        case timeSensitiveEnabled = "time_sensitive_enabled"
        case liveActivityEnabled = "live_activity_enabled"
        case supportsVersionedWorkItemActions = "supports_versioned_work_item_actions"
    }

    private enum CamelKeys: String, CodingKey {
        case policyRevision, privacyEpoch, privacyMode, fullPreviewLeaseUntilMs
        case globalHidePreview, badgeEnabled, timeSensitiveEnabled, liveActivityEnabled
        case supportsVersionedWorkItemActions
    }

    public init(from decoder: Decoder) throws {
        let snake = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: CamelKeys.self)
        policyRevision = (try? snake.decode(Int.self, forKey: .policyRevision))
            ?? (try? camel.decode(Int.self, forKey: .policyRevision)) ?? 0
        privacyEpoch = (try? snake.decode(Int.self, forKey: .privacyEpoch))
            ?? (try? camel.decode(Int.self, forKey: .privacyEpoch)) ?? 1
        privacyMode = (try? snake.decode(APNsPrivacyMode.self, forKey: .privacyMode))
            ?? (try? camel.decode(APNsPrivacyMode.self, forKey: .privacyMode)) ?? .redacted
        fullPreviewLeaseUntilMs = (try? snake.decodeIfPresent(Int64.self, forKey: .fullPreviewLeaseUntilMs))
            ?? (try? camel.decodeIfPresent(Int64.self, forKey: .fullPreviewLeaseUntilMs))
        globalHidePreview = (try? snake.decode(Bool.self, forKey: .globalHidePreview))
            ?? (try? camel.decode(Bool.self, forKey: .globalHidePreview)) ?? true
        badgeEnabled = (try? snake.decode(Bool.self, forKey: .badgeEnabled))
            ?? (try? camel.decode(Bool.self, forKey: .badgeEnabled)) ?? true
        timeSensitiveEnabled = (try? snake.decode(Bool.self, forKey: .timeSensitiveEnabled))
            ?? (try? camel.decode(Bool.self, forKey: .timeSensitiveEnabled)) ?? false
        liveActivityEnabled = (try? snake.decode(Bool.self, forKey: .liveActivityEnabled))
            ?? (try? camel.decode(Bool.self, forKey: .liveActivityEnabled)) ?? true
        supportsVersionedWorkItemActions = (try? snake.decode(Bool.self, forKey: .supportsVersionedWorkItemActions))
            ?? (try? camel.decode(Bool.self, forKey: .supportsVersionedWorkItemActions)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(policyRevision, forKey: .policyRevision)
        try c.encode(privacyEpoch, forKey: .privacyEpoch)
        try c.encode(privacyMode, forKey: .privacyMode)
        try c.encode(fullPreviewLeaseUntilMs, forKey: .fullPreviewLeaseUntilMs)
        try c.encode(globalHidePreview, forKey: .globalHidePreview)
        try c.encode(badgeEnabled, forKey: .badgeEnabled)
        try c.encode(timeSensitiveEnabled, forKey: .timeSensitiveEnabled)
        try c.encode(liveActivityEnabled, forKey: .liveActivityEnabled)
        try c.encode(supportsVersionedWorkItemActions, forKey: .supportsVersionedWorkItemActions)
    }
}

// MARK: - Pure Wire Fleet DTOs (Zero Core Dependency, RFC-0002 §2.5 / §3.2)

public struct HCFleetWireProgress: Codable, Equatable, Hashable, Sendable {
    public let done: Int
    public let total: Int

    public init(done: Int, total: Int) {
        self.done = done
        self.total = total
    }
}

public struct HCFleetWireAvatarLook: Codable, Equatable, Hashable, Sendable {
    public let style: String
    public let accent: String
    public let scheme: String?

    public init(style: String, accent: String, scheme: String? = nil) {
        self.style = style
        self.accent = accent
        self.scheme = scheme
    }
}

public struct HCFleetWireItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let title: String
    public let place: String?
    public let detail: String?
    public let workflowPhase: String?
    public let since: Int64?
    public let deepLink: String?
    public let isBackground: Bool?
    public let progress: HCFleetWireProgress?

    public init(
        id: String,
        kind: String,
        title: String,
        place: String? = nil,
        detail: String? = nil,
        workflowPhase: String? = nil,
        since: Int64? = nil,
        deepLink: String? = nil,
        isBackground: Bool? = nil,
        progress: HCFleetWireProgress? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.place = place
        self.detail = detail
        self.workflowPhase = workflowPhase
        self.since = since
        self.deepLink = deepLink
        self.isBackground = isBackground
        self.progress = progress
    }

    enum CodingKeys: String, CodingKey {
        case deepLink, detail, id, isBackground, kind, place, progress, since, title, workflowPhase
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(deepLink, forKey: .deepLink)
        try c.encodeIfPresent(detail, forKey: .detail)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(isBackground, forKey: .isBackground)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(place, forKey: .place)
        try c.encodeIfPresent(progress, forKey: .progress)
        try c.encodeIfPresent(since, forKey: .since)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(workflowPhase, forKey: .workflowPhase)
    }
}

/// Wire-level `contentState` / `content-state` payload aligned field-for-field with server JSON.
/// Missing, null, or non-boolean `redacted` always fails closed to `true`.
public struct HCFleetWireState: Codable, Equatable, Hashable, Sendable {
    public let v: Int
    public let rev: Int64
    public let eventTs: Int64
    public let needsYou: Int
    public let working: Int
    public let failed: Int
    public let done: Int
    public let redacted: Bool
    public let items: [HCFleetWireItem]
    public let avatarLook: HCFleetWireAvatarLook?

    public init(
        v: Int = 2,
        rev: Int64 = 0,
        eventTs: Int64 = 0,
        needsYou: Int = 0,
        working: Int = 0,
        failed: Int = 0,
        done: Int = 0,
        redacted: Bool = true,
        items: [HCFleetWireItem] = [],
        avatarLook: HCFleetWireAvatarLook? = nil
    ) {
        self.v = v
        self.rev = rev
        self.eventTs = eventTs
        self.needsYou = needsYou
        self.working = working
        self.failed = failed
        self.done = done
        self.redacted = redacted
        self.items = items
        self.avatarLook = avatarLook
    }

    enum CodingKeys: String, CodingKey {
        case avatarLook, done, eventTs, failed, items, needsYou, redacted, rev, v, working
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = (try? c.decode(Int.self, forKey: .v)) ?? 2
        rev = (try? c.decode(Int64.self, forKey: .rev)) ?? 0
        eventTs = (try? c.decode(Int64.self, forKey: .eventTs)) ?? 0
        needsYou = max(0, (try? c.decode(Int.self, forKey: .needsYou)) ?? 0)
        working = max(0, (try? c.decode(Int.self, forKey: .working)) ?? 0)
        failed = max(0, (try? c.decode(Int.self, forKey: .failed)) ?? 0)
        done = max(0, (try? c.decode(Int.self, forKey: .done)) ?? 0)
        if let explicitRedacted = try? c.decode(Bool.self, forKey: .redacted) {
            redacted = explicitRedacted
        } else {
            redacted = true
        }
        items = (try? c.decode(ResilientArray<HCFleetWireItem>.self, forKey: .items))?.elements ?? []
        avatarLook = try? c.decodeIfPresent(HCFleetWireAvatarLook.self, forKey: .avatarLook)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(avatarLook, forKey: .avatarLook)
        try c.encode(done, forKey: .done)
        try c.encode(eventTs, forKey: .eventTs)
        try c.encode(failed, forKey: .failed)
        try c.encode(items, forKey: .items)
        try c.encode(needsYou, forKey: .needsYou)
        try c.encode(redacted, forKey: .redacted)
        try c.encode(rev, forKey: .rev)
        try c.encode(v, forKey: .v)
        try c.encode(working, forKey: .working)
    }
}

// MARK: - Device Bind / Policy / Presence Envelopes

public struct APNsDeviceBindRequest: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceSecret: String
    public let accountHash: String
    public let bindingEpoch: Int
    public let expectedServerGeneration: Int?
    public let supportsVersionedWorkItemActions: Bool?

    public init(
        deviceId: String,
        deviceSecret: String,
        accountHash: String,
        bindingEpoch: Int,
        expectedServerGeneration: Int? = nil,
        supportsVersionedWorkItemActions: Bool? = true
    ) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.accountHash = accountHash
        self.bindingEpoch = bindingEpoch
        self.expectedServerGeneration = expectedServerGeneration
        self.supportsVersionedWorkItemActions = supportsVersionedWorkItemActions
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case deviceSecret = "device_secret"
        case accountHash = "account_hash"
        case bindingEpoch = "binding_epoch"
        case expectedServerGeneration = "expected_server_generation"
        case supportsVersionedWorkItemActions = "supports_versioned_work_item_actions"
    }
}

public struct APNsDeviceBindResponse: Codable, Equatable, Sendable {
    public let success: Bool
    public let reused: Bool
    public let bindingId: String
    public let bindingTag: String
    public let bindingEpoch: Int
    public let serverGeneration: Int
    public let bindingTokenRevision: Int
    public let policy: ConfirmedDevicePolicy

    public init(
        success: Bool,
        reused: Bool,
        bindingId: String,
        bindingTag: String,
        bindingEpoch: Int,
        serverGeneration: Int,
        bindingTokenRevision: Int,
        policy: ConfirmedDevicePolicy
    ) {
        self.success = success
        self.reused = reused
        self.bindingId = bindingId
        self.bindingTag = bindingTag
        self.bindingEpoch = bindingEpoch
        self.serverGeneration = serverGeneration
        self.bindingTokenRevision = bindingTokenRevision
        self.policy = policy
    }

    enum CodingKeys: String, CodingKey {
        case success, reused, policy
        case bindingId = "binding_id"
        case bindingTag = "binding_tag"
        case bindingEpoch = "binding_epoch"
        case serverGeneration = "server_generation"
        case bindingTokenRevision = "binding_token_revision"
    }
}

public struct APNsDevicePolicyRequest: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceSecret: String
    public let bindingId: String
    public let policyRevision: Int
    public let minimumPrivacyEpoch: Int?
    public let privacyMode: APNsPrivacyMode
    public let badgeEnabled: Bool
    public let timeSensitiveEnabled: Bool
    public let liveActivityEnabled: Bool
    public let supportsVersionedWorkItemActions: Bool?

    public init(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        policyRevision: Int,
        minimumPrivacyEpoch: Int? = nil,
        privacyMode: APNsPrivacyMode,
        badgeEnabled: Bool,
        timeSensitiveEnabled: Bool,
        liveActivityEnabled: Bool,
        supportsVersionedWorkItemActions: Bool? = true
    ) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingId = bindingId
        self.policyRevision = policyRevision
        self.minimumPrivacyEpoch = minimumPrivacyEpoch
        self.privacyMode = privacyMode
        self.badgeEnabled = badgeEnabled
        self.timeSensitiveEnabled = timeSensitiveEnabled
        self.liveActivityEnabled = liveActivityEnabled
        self.supportsVersionedWorkItemActions = supportsVersionedWorkItemActions
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case deviceSecret = "device_secret"
        case bindingId = "binding_id"
        case policyRevision = "policy_revision"
        case minimumPrivacyEpoch = "minimum_privacy_epoch"
        case privacyMode = "privacy_mode"
        case badgeEnabled = "badge_enabled"
        case timeSensitiveEnabled = "time_sensitive_enabled"
        case liveActivityEnabled = "live_activity_enabled"
        case supportsVersionedWorkItemActions = "supports_versioned_work_item_actions"
    }
}

public struct APNsDevicePolicyResponse: Codable, Equatable, Sendable {
    public let success: Bool
    public let applied: Bool
    public let bindingId: String
    public let policy: ConfirmedDevicePolicy

    public init(success: Bool, applied: Bool, bindingId: String, policy: ConfirmedDevicePolicy) {
        self.success = success
        self.applied = applied
        self.bindingId = bindingId
        self.policy = policy
    }

    enum CodingKeys: String, CodingKey {
        case success, applied, policy
        case bindingId = "binding_id"
    }
}

public struct APNsDevicePresenceRequest: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceSecret: String
    public let bindingId: String
    public let foreground: Bool
    public let visibleChatJid: String?
    public let visibleAgentId: String?
    public let renewFullPreview: Bool?
    public let expectedPolicyRevision: Int?

    public init(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        foreground: Bool,
        visibleChatJid: String? = nil,
        visibleAgentId: String? = nil,
        renewFullPreview: Bool? = nil,
        expectedPolicyRevision: Int? = nil
    ) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingId = bindingId
        self.foreground = foreground
        self.visibleChatJid = visibleChatJid
        self.visibleAgentId = visibleAgentId
        self.renewFullPreview = renewFullPreview
        self.expectedPolicyRevision = expectedPolicyRevision
    }

    enum CodingKeys: String, CodingKey {
        case foreground
        case deviceId = "device_id"
        case deviceSecret = "device_secret"
        case bindingId = "binding_id"
        case visibleChatJid = "visible_chat_jid"
        case visibleAgentId = "visible_agent_id"
        case renewFullPreview = "renew_full_preview"
        case expectedPolicyRevision = "expected_policy_revision"
    }
}

public struct APNsDevicePresenceResponse: Codable, Equatable, Sendable {
    public let success: Bool
    public let ttlSeconds: Int
    public let fullPreviewLeaseUntilMs: Int64?
    public let globalHidePreview: Bool

    enum CodingKeys: String, CodingKey {
        case success
        case ttlSeconds = "ttl_seconds"
        case fullPreviewLeaseUntilMs = "full_preview_lease_until_ms"
        case globalHidePreview = "global_hide_preview"
    }

    public init(
        success: Bool,
        ttlSeconds: Int,
        fullPreviewLeaseUntilMs: Int64?,
        globalHidePreview: Bool
    ) {
        self.success = success
        self.ttlSeconds = ttlSeconds
        self.fullPreviewLeaseUntilMs = fullPreviewLeaseUntilMs
        self.globalHidePreview = globalHidePreview
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = (try? c.decode(Bool.self, forKey: .success)) ?? false
        ttlSeconds = (try? c.decode(Int.self, forKey: .ttlSeconds)) ?? 90
        fullPreviewLeaseUntilMs = try? c.decodeIfPresent(Int64.self, forKey: .fullPreviewLeaseUntilMs)
        globalHidePreview = (try? c.decode(Bool.self, forKey: .globalHidePreview)) ?? true
    }
}
