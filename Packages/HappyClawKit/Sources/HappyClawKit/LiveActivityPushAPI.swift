import CryptoKit
import Foundation
import Security

// MARK: - Canonical Hashing & Device Secret Helpers (RFC-0002 §2.3 / §2.5)

/// Pure Kit hashing utilities for `accountHash`, `bindingTag`, and device secrets.
/// Callers in Core/Session normalize `serverURL` via `ServerURLPolicy.normalize` before passing it in.
public enum APNsIdentityHashing {
    /// `lowercaseHex(SHA256(UTF8(normalizedServerURL + "\n" + userId.trimmed))[0..<8])`.
    /// Golden vector: `accountHash(normalizedServerURL: "https://example.com", userId: "u42") == "096ef27f70ecc78e"`.
    public static func accountHash(normalizedServerURL: String, userId: String) -> String {
        let canonical = "\(normalizedServerURL)\n\(userId.trimmingCharacters(in: .whitespacesAndNewlines))"
        return sha256PrefixHex(canonical, byteCount: 8)
    }

    /// `lowercaseHex(SHA256(UTF8(bindingId))[0..<8])`.
    /// Golden vector: `bindingTag(for: "11111111-2222-4333-8444-555555555555") == "cf4c4732fd3b8f8a"`.
    public static func bindingTag(for bindingId: String) -> String {
        sha256PrefixHex(bindingId, byteCount: 8)
    }

    /// Computes lowercase hex of the first `byteCount` raw bytes of `SHA256(UTF8(input))`.
    public static func sha256PrefixHex(_ input: String, byteCount: Int) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(max(0, byteCount)).map { String(format: "%02x", $0) }.joined()
    }

    /// Generates a 32-byte cryptographically random secret encoded as 64 lowercase hex characters.
    public static func generateDeviceSecretHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Validates strict 64-character lowercase hex `/^[0-9a-f]{64}$/`.
    public static func isValidDeviceSecretHex(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
        }
    }
}

// MARK: - Live Activity Token, Claim, Snapshot, Reconcile & Delete Envelopes (RFC-0002 §2.4)

public struct APNsLiveActivityStartTokenRequest: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceSecret: String
    public let bindingId: String
    public let startTokenOpSeq: Int
    public let pushToStartToken: String
    public let bundleId: String?
    public let environment: String?

    public init(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        startTokenOpSeq: Int,
        pushToStartToken: String,
        bundleId: String? = nil,
        environment: String? = nil
    ) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingId = bindingId
        self.startTokenOpSeq = startTokenOpSeq
        self.pushToStartToken = pushToStartToken
        self.bundleId = bundleId
        self.environment = environment
    }

    enum CodingKeys: String, CodingKey {
        case environment
        case deviceId = "device_id"
        case deviceSecret = "device_secret"
        case bindingId = "binding_id"
        case startTokenOpSeq = "start_token_op_seq"
        case pushToStartToken = "push_to_start_token"
        case bundleId = "bundle_id"
    }
}

public struct APNsLiveActivityStartTokenResponse: Codable, Equatable, Sendable {
    public let success: Bool
    public let configured: Bool?
    public let mode: String?
    public let liveActivitySupported: Bool?
    public let registrationId: String
    public let tokenInvalidated: Bool?
    public let startTokenOpSeq: Int
    public let bindingTokenRevision: Int

    public init(
        success: Bool,
        configured: Bool?,
        mode: String?,
        liveActivitySupported: Bool?,
        registrationId: String,
        tokenInvalidated: Bool?,
        startTokenOpSeq: Int,
        bindingTokenRevision: Int
    ) {
        self.success = success
        self.configured = configured
        self.mode = mode
        self.liveActivitySupported = liveActivitySupported
        self.registrationId = registrationId
        self.tokenInvalidated = tokenInvalidated
        self.startTokenOpSeq = startTokenOpSeq
        self.bindingTokenRevision = bindingTokenRevision
    }

    enum CodingKeys: String, CodingKey {
        case success, configured, mode
        case liveActivitySupported = "live_activity_supported"
        case registrationId = "registration_id"
        case tokenInvalidated = "token_invalidated"
        case startTokenOpSeq = "start_token_op_seq"
        case bindingTokenRevision = "binding_token_revision"
    }
}

public struct APNsLiveActivityClaimRequest: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceSecret: String
    public let bindingId: String

    public init(deviceId: String, deviceSecret: String, bindingId: String) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingId = bindingId
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case deviceSecret = "device_secret"
        case bindingId = "binding_id"
    }
}

public struct APNsLiveActivityClaimResponse: Codable, Equatable, Sendable {
    public let fleetInstanceId: String
    public let bindingTag: String
    public let privacyEpoch: Int
    public let startAttemptId: String
    public let rev: Int64
    public let eventTs: Int64
    public let rowVersion: Int
    public let state: String
    public let contentState: HCFleetWireState

    public init(
        fleetInstanceId: String,
        bindingTag: String,
        privacyEpoch: Int,
        startAttemptId: String,
        rev: Int64,
        eventTs: Int64,
        rowVersion: Int,
        state: String,
        contentState: HCFleetWireState
    ) {
        self.fleetInstanceId = fleetInstanceId
        self.bindingTag = bindingTag
        self.privacyEpoch = privacyEpoch
        self.startAttemptId = startAttemptId
        self.rev = rev
        self.eventTs = eventTs
        self.rowVersion = rowVersion
        self.state = state
        self.contentState = contentState
    }

    enum CodingKeys: String, CodingKey {
        case rev, state
        case fleetInstanceId = "fleet_instance_id"
        case bindingTag = "binding_tag"
        case privacyEpoch = "privacy_epoch"
        case startAttemptId = "start_attempt_id"
        case eventTs = "event_ts"
        case rowVersion = "row_version"
        case contentState = "content_state"
    }
}

public struct APNsLiveActivityUpdateTokenRequest: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceSecret: String
    public let bindingId: String
    public let activityId: String
    public let fleetInstanceId: String
    public let startAttemptId: String
    public let pushToken: String
    public let tokenOpSeq: Int
    public let bundleId: String?
    public let environment: String?

    public init(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        activityId: String,
        fleetInstanceId: String,
        startAttemptId: String,
        pushToken: String,
        tokenOpSeq: Int,
        bundleId: String? = nil,
        environment: String? = nil
    ) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingId = bindingId
        self.activityId = activityId
        self.fleetInstanceId = fleetInstanceId
        self.startAttemptId = startAttemptId
        self.pushToken = pushToken
        self.tokenOpSeq = tokenOpSeq
        self.bundleId = bundleId
        self.environment = environment
    }

    enum CodingKeys: String, CodingKey {
        case environment
        case deviceId = "device_id"
        case deviceSecret = "device_secret"
        case bindingId = "binding_id"
        case activityId = "activity_id"
        case fleetInstanceId = "fleet_instance_id"
        case startAttemptId = "start_attempt_id"
        case pushToken = "push_token"
        case tokenOpSeq = "token_op_seq"
        case bundleId = "bundle_id"
    }
}

public struct APNsLiveActivityUpdateTokenResponse: Codable, Equatable, Sendable {
    public let success: Bool
    public let configured: Bool?
    public let mode: String?
    public let liveActivitySupported: Bool?
    public let registrationId: String
    public let tokenInvalidated: Bool?
    public let fleetInstanceId: String
    public let createdPrivacyEpoch: Int
    public let rev: Int64
    public let eventTs: Int64
    public let rowVersion: Int
    public let bindingTokenRevision: Int
    public let state: String
    public let contentState: HCFleetWireState
    public let shouldEnd: Bool

    public init(
        success: Bool,
        configured: Bool?,
        mode: String?,
        liveActivitySupported: Bool?,
        registrationId: String,
        tokenInvalidated: Bool?,
        fleetInstanceId: String,
        createdPrivacyEpoch: Int,
        rev: Int64,
        eventTs: Int64,
        rowVersion: Int,
        bindingTokenRevision: Int,
        state: String,
        contentState: HCFleetWireState,
        shouldEnd: Bool
    ) {
        self.success = success
        self.configured = configured
        self.mode = mode
        self.liveActivitySupported = liveActivitySupported
        self.registrationId = registrationId
        self.tokenInvalidated = tokenInvalidated
        self.fleetInstanceId = fleetInstanceId
        self.createdPrivacyEpoch = createdPrivacyEpoch
        self.rev = rev
        self.eventTs = eventTs
        self.rowVersion = rowVersion
        self.bindingTokenRevision = bindingTokenRevision
        self.state = state
        self.contentState = contentState
        self.shouldEnd = shouldEnd
    }

    enum CodingKeys: String, CodingKey {
        case success, configured, mode, rev, state
        case liveActivitySupported = "live_activity_supported"
        case registrationId = "registration_id"
        case tokenInvalidated = "token_invalidated"
        case fleetInstanceId = "fleet_instance_id"
        case createdPrivacyEpoch = "created_privacy_epoch"
        case eventTs = "event_ts"
        case rowVersion = "row_version"
        case bindingTokenRevision = "binding_token_revision"
        case contentState = "content_state"
        case shouldEnd = "should_end"
    }
}

public struct APNsLiveActivitySnapshotResponse: Codable, Equatable, Sendable {
    public let fleetInstanceId: String?
    public let createdPrivacyEpoch: Int?
    public let bindingTag: String
    public let policyPrivacyEpoch: Int
    public let rev: Int64
    public let eventTs: Int64
    public let rowVersion: Int
    public let bindingTokenRevision: Int
    public let state: String
    public let contentState: HCFleetWireState

    public init(
        fleetInstanceId: String?,
        createdPrivacyEpoch: Int?,
        bindingTag: String,
        policyPrivacyEpoch: Int,
        rev: Int64,
        eventTs: Int64,
        rowVersion: Int,
        bindingTokenRevision: Int,
        state: String,
        contentState: HCFleetWireState
    ) {
        self.fleetInstanceId = fleetInstanceId
        self.createdPrivacyEpoch = createdPrivacyEpoch
        self.bindingTag = bindingTag
        self.policyPrivacyEpoch = policyPrivacyEpoch
        self.rev = rev
        self.eventTs = eventTs
        self.rowVersion = rowVersion
        self.bindingTokenRevision = bindingTokenRevision
        self.state = state
        self.contentState = contentState
    }

    enum CodingKeys: String, CodingKey {
        case rev, state
        case fleetInstanceId = "fleet_instance_id"
        case createdPrivacyEpoch = "created_privacy_epoch"
        case bindingTag = "binding_tag"
        case policyPrivacyEpoch = "policy_privacy_epoch"
        case eventTs = "event_ts"
        case rowVersion = "row_version"
        case bindingTokenRevision = "binding_token_revision"
        case contentState = "content_state"
    }
}

public struct APNsLiveActivityActiveRecord: Codable, Equatable, Hashable, Sendable {
    public let activityId: String
    public let fleetInstanceId: String

    public init(activityId: String, fleetInstanceId: String) {
        self.activityId = activityId
        self.fleetInstanceId = fleetInstanceId
    }

    enum CodingKeys: String, CodingKey {
        case activityId = "activity_id"
        case fleetInstanceId = "fleet_instance_id"
    }
}

public struct APNsLiveActivityReconcileRequest: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceSecret: String
    public let bindingId: String
    public let reconciliationGen: Int
    public let observedRowVersion: Int
    public let observedBindingTokenRevision: Int
    public let activeActivities: [APNsLiveActivityActiveRecord]

    public init(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        reconciliationGen: Int,
        observedRowVersion: Int,
        observedBindingTokenRevision: Int,
        activeActivities: [APNsLiveActivityActiveRecord]
    ) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingId = bindingId
        self.reconciliationGen = reconciliationGen
        self.observedRowVersion = observedRowVersion
        self.observedBindingTokenRevision = observedBindingTokenRevision
        self.activeActivities = activeActivities
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case deviceSecret = "device_secret"
        case bindingId = "binding_id"
        case reconciliationGen = "reconciliation_gen"
        case observedRowVersion = "observed_row_version"
        case observedBindingTokenRevision = "observed_binding_token_revision"
        case activeActivities = "active_activities"
    }
}

public struct APNsLiveActivityReconcileResponse: Codable, Equatable, Sendable {
    public let success: Bool
    public let removed: Int
    public let deferredPendingStart: Bool
    public let rowVersion: Int
    public let bindingTokenRevision: Int
    public let shouldEndActivityIds: [String]

    public init(
        success: Bool,
        removed: Int,
        deferredPendingStart: Bool,
        rowVersion: Int,
        bindingTokenRevision: Int,
        shouldEndActivityIds: [String]
    ) {
        self.success = success
        self.removed = removed
        self.deferredPendingStart = deferredPendingStart
        self.rowVersion = rowVersion
        self.bindingTokenRevision = bindingTokenRevision
        self.shouldEndActivityIds = shouldEndActivityIds
    }

    enum CodingKeys: String, CodingKey {
        case success, removed
        case deferredPendingStart = "deferred_pending_start"
        case rowVersion = "row_version"
        case bindingTokenRevision = "binding_token_revision"
        case shouldEndActivityIds = "should_end_activity_ids"
    }
}

/// Discriminated union matching `DELETE /api/push/apns/live-activity/token` (RFC-0002 §2.4).
public enum APNsLiveActivityDeleteTokenRequest: Encodable, Equatable, Sendable {
    public enum ActivityEndReason: String, Codable, Equatable, Sendable {
        case ended
        case userDismissed = "user_dismissed"
    }

    public enum TokenKind: String, Codable, Equatable, Sendable {
        case pushToStart = "push_to_start"
        case pushToUpdate = "push_to_update"
    }

    public enum DeviceDeleteReason: String, Codable, Equatable, Sendable {
        case signOut = "sign_out"
        case disabled
    }

    case activityClaimAborted(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        fleetInstanceId: String,
        startAttemptId: String,
        expectedRowVersion: Int
    )
    case activityFinished(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        fleetInstanceId: String,
        activityId: String,
        tokenOpSeq: Int,
        reason: ActivityEndReason
    )
    case token(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        tokenKind: TokenKind,
        registrationId: String,
        tokenOpSeq: Int?,
        startTokenOpSeq: Int?
    )
    case device(
        deviceId: String,
        deviceSecret: String,
        bindingId: String,
        deleteOpId: String,
        expectedBindingTokenRevision: Int,
        reason: DeviceDeleteReason
    )

    enum CodingKeys: String, CodingKey {
        case scope, reason
        case deviceId = "device_id"
        case deviceSecret = "device_secret"
        case bindingId = "binding_id"
        case fleetInstanceId = "fleet_instance_id"
        case startAttemptId = "start_attempt_id"
        case expectedRowVersion = "expected_row_version"
        case activityId = "activity_id"
        case tokenOpSeq = "token_op_seq"
        case startTokenOpSeq = "start_token_op_seq"
        case tokenKind = "token_kind"
        case registrationId = "registration_id"
        case deleteOpId = "delete_op_id"
        case expectedBindingTokenRevision = "expected_binding_token_revision"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .activityClaimAborted(deviceId, deviceSecret, bindingId, fleetInstanceId, startAttemptId, expectedRowVersion):
            try c.encode("activity", forKey: .scope)
            try c.encode("claim_aborted", forKey: .reason)
            try c.encode(deviceId, forKey: .deviceId)
            try c.encode(deviceSecret, forKey: .deviceSecret)
            try c.encode(bindingId, forKey: .bindingId)
            try c.encode(fleetInstanceId, forKey: .fleetInstanceId)
            try c.encode(startAttemptId, forKey: .startAttemptId)
            try c.encode(expectedRowVersion, forKey: .expectedRowVersion)
        case let .activityFinished(deviceId, deviceSecret, bindingId, fleetInstanceId, activityId, tokenOpSeq, reason):
            try c.encode("activity", forKey: .scope)
            try c.encode(reason.rawValue, forKey: .reason)
            try c.encode(deviceId, forKey: .deviceId)
            try c.encode(deviceSecret, forKey: .deviceSecret)
            try c.encode(bindingId, forKey: .bindingId)
            try c.encode(fleetInstanceId, forKey: .fleetInstanceId)
            try c.encode(activityId, forKey: .activityId)
            try c.encode(tokenOpSeq, forKey: .tokenOpSeq)
        case let .token(deviceId, deviceSecret, bindingId, tokenKind, registrationId, tokenOpSeq, startTokenOpSeq):
            try c.encode("token", forKey: .scope)
            try c.encode(deviceId, forKey: .deviceId)
            try c.encode(deviceSecret, forKey: .deviceSecret)
            try c.encode(bindingId, forKey: .bindingId)
            try c.encode(tokenKind.rawValue, forKey: .tokenKind)
            try c.encode(registrationId, forKey: .registrationId)
            try c.encodeIfPresent(tokenOpSeq, forKey: .tokenOpSeq)
            try c.encodeIfPresent(startTokenOpSeq, forKey: .startTokenOpSeq)
        case let .device(deviceId, deviceSecret, bindingId, deleteOpId, expectedBindingTokenRevision, reason):
            try c.encode("device", forKey: .scope)
            try c.encode(deviceId, forKey: .deviceId)
            try c.encode(deviceSecret, forKey: .deviceSecret)
            try c.encode(bindingId, forKey: .bindingId)
            try c.encode(deleteOpId, forKey: .deleteOpId)
            try c.encode(expectedBindingTokenRevision, forKey: .expectedBindingTokenRevision)
            try c.encode(reason.rawValue, forKey: .reason)
        }
    }
}

public struct APNsLiveActivityDeleteTokenResponse: Codable, Equatable, Sendable {
    public let success: Bool
    public let removed: Int
    public let bindingTokenRevision: Int

    public init(success: Bool, removed: Int, bindingTokenRevision: Int) {
        self.success = success
        self.removed = removed
        self.bindingTokenRevision = bindingTokenRevision
    }

    enum CodingKeys: String, CodingKey {
        case success, removed
        case bindingTokenRevision = "binding_token_revision"
    }
}

// MARK: - HappyClawAPIClient Live Activity & Device-Bound Push Endpoints

public extension HappyClawAPIClient {
    func bindAPNsDevice(_ body: APNsDeviceBindRequest) async throws -> APNsDeviceBindResponse {
        try await request("POST", path: "/api/push/apns/device-bind", body: body)
    }

    func updateAPNsDevicePolicy(_ body: APNsDevicePolicyRequest) async throws -> APNsDevicePolicyResponse {
        try await request("PUT", path: "/api/push/apns/device-policy", body: body)
    }

    func sendAPNsDevicePresence(_ body: APNsDevicePresenceRequest) async throws -> APNsDevicePresenceResponse {
        try await request("POST", path: "/api/push/apns/device-presence", body: body)
    }

    func registerLiveActivityStartToken(
        _ body: APNsLiveActivityStartTokenRequest
    ) async throws -> APNsLiveActivityStartTokenResponse {
        try await request("POST", path: "/api/push/apns/live-activity/start-token", body: body)
    }

    func claimLiveActivity(
        _ body: APNsLiveActivityClaimRequest
    ) async throws -> APNsLiveActivityClaimResponse {
        try await request("POST", path: "/api/push/apns/live-activity/claim", body: body)
    }

    func registerLiveActivityUpdateToken(
        _ body: APNsLiveActivityUpdateTokenRequest
    ) async throws -> APNsLiveActivityUpdateTokenResponse {
        try await request("POST", path: "/api/push/apns/live-activity/update-token", body: body)
    }

    func fetchLiveActivitySnapshot(
        deviceId: String,
        bindingId: String,
        deviceSecret: String
    ) async throws -> APNsLiveActivitySnapshotResponse {
        try await request(
            "GET",
            path: "/api/push/apns/live-activity/snapshot",
            queryItems: [
                URLQueryItem(name: "device_id", value: deviceId),
                URLQueryItem(name: "binding_id", value: bindingId),
            ],
            extraHeaders: [
                "Cache-Control": "no-cache",
                HCDeviceSecretRedirectPolicy.deviceSecretHeader: deviceSecret,
            ]
        )
    }

    func reconcileLiveActivities(
        _ body: APNsLiveActivityReconcileRequest
    ) async throws -> APNsLiveActivityReconcileResponse {
        try await request("POST", path: "/api/push/apns/live-activity/reconcile", body: body)
    }

    func deleteLiveActivityToken(
        _ body: APNsLiveActivityDeleteTokenRequest
    ) async throws -> APNsLiveActivityDeleteTokenResponse {
        try await request("DELETE", path: "/api/push/apns/live-activity/token", body: body)
    }

    func unregisterBoundAPNsDeviceToken(
        _ deviceTokenHex: String,
        deviceSecret: String,
        bindingId: String,
        registrationId: String
    ) async throws {
        struct BoundUnregisterBody: Encodable {
            let device_token: String
            let device_secret: String
            let binding_id: String
            let registration_id: String
        }
        struct UnregisterResponse: Decodable { let success: Bool? }
        let _: UnregisterResponse = try await request(
            "POST",
            path: "/api/push/apns/unregister",
            body: BoundUnregisterBody(
                device_token: deviceTokenHex,
                device_secret: deviceSecret,
                binding_id: bindingId,
                registration_id: registrationId
            )
        )
    }

    internal func registerAPNsDeviceTokenAccordingToMode(
        _ deviceTokenHex: String,
        bundleId: String,
        environment: String,
        platform: String
    ) async -> APNsRegistrationResult {
        switch currentAPNsRegistrationMode() {
        case .unresolved:
            recordPendingOrdinaryAPNsRegistration(
                PendingOrdinaryAPNsRegistration(
                    deviceTokenHex: deviceTokenHex,
                    bundleId: bundleId,
                    environment: environment,
                    platform: platform
                )
            )
            return APNsRegistrationResult(
                serverAccepted: false,
                deferredPendingModeResolution: true,
                message: "等待设备绑定状态确认后自动同步 APNs 令牌"
            )
        case .revoked:
            clearPendingOrdinaryAPNsRegistration()
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "当前会话已撤销 APNs 令牌注册"
            )
        case .legacyConfirmed:
            return await sendAPNsRegisterRequest(
                deviceTokenHex: deviceTokenHex,
                bundleId: bundleId,
                environment: environment,
                platform: platform,
                identity: nil
            )
        case let .bound(identity):
            return await sendAPNsRegisterRequest(
                deviceTokenHex: deviceTokenHex,
                bundleId: bundleId,
                environment: environment,
                platform: platform,
                identity: identity
            )
        }
    }

    private func sendAPNsRegisterRequest(
        deviceTokenHex: String,
        bundleId: String,
        environment: String,
        platform: String,
        identity: APNsDeviceIdentity?
    ) async -> APNsRegistrationResult {
        struct RegisterBody: Encodable {
            let device_token: String
            let bundle_id: String
            let platform: String
            let environment: String
            let device_id: String?
            let device_secret: String?
            let binding_id: String?
        }
        struct RegisterResponse: Decodable {
            let success: Bool?
            let configured: Bool?
            let mode: String?
            let hide_preview: Bool?
            let replaced_previous_account: Bool?
            let hidePreview: Bool?
            let replacedPreviousAccount: Bool?
            let registration_id: String?
            let registrationId: String?
        }
        do {
            let response: RegisterResponse = try await request(
                "POST",
                path: "/api/push/apns/register",
                body: RegisterBody(
                    device_token: deviceTokenHex,
                    bundle_id: bundleId,
                    platform: platform,
                    environment: environment,
                    device_id: identity?.deviceId,
                    device_secret: identity?.deviceSecret,
                    binding_id: identity?.bindingId
                )
            )
            let hidePreview = response.hide_preview ?? response.hidePreview
            let replaced = response.replaced_previous_account ?? response.replacedPreviousAccount
            let registrationId = response.registration_id ?? response.registrationId
            if response.success == false {
                return APNsRegistrationResult(
                    serverAccepted: false,
                    serverConfigured: response.configured,
                    mode: response.mode,
                    hidePreview: hidePreview,
                    replacedPreviousAccount: replaced,
                    registrationId: registrationId,
                    message: "服务端拒绝了 APNs 设备令牌注册，请重新同步。"
                )
            }
            let modeSuffix = response.mode.map { "（\($0)）" } ?? ""
            let message = response.configured == false
                ? "设备令牌已保存，但服务端尚未配置 APNs 密钥（需设置 APNS_KEY_PATH / APNS_KEY_ID / APNS_TEAM_ID 或 APNS_RELAY_URL）"
                : "APNs 设备令牌已注册到服务端\(modeSuffix)"
            return APNsRegistrationResult(
                serverAccepted: true,
                serverConfigured: response.configured,
                mode: response.mode,
                hidePreview: hidePreview,
                replacedPreviousAccount: replaced,
                registrationId: registrationId,
                message: message + (replaced == true ? "（已从旧账号改绑至当前账号）" : "")
            )
        } catch let HappyClawAPIError.serverError(status, _, _, _, _) where status == 404 || status == 405 {
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "设备已获取 APNs 令牌；当前服务端尚未启用 /api/push/apns/register 路由"
            )
        } catch {
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "APNs 服务端同步暂未成功：\(error.localizedDescription)"
            )
        }
    }
}
