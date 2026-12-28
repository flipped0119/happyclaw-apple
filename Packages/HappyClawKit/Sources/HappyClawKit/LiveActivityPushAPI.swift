import CryptoKit
import Foundation
/// Callers in Core/Session normalize `serverURL` via `ServerURLPolicy.normalize` before passing it in.
public enum APNsIdentityHashing {
    /// `lowercaseHex(SHA256(UTF8(normalizedServerURL + "\n" + userId.trimmed))[0..<8])`.
    /// Golden vector: `accountHash(normalizedServerURL: "https://example.com", userId: "u42") == "096ef27f70ecc78e"`.
    public static func accountHash(normalizedServerURL: String, userId: String) -> String {
        let canonical = "\(normalizedServerURL)\n\(userId.trimmingCharacters(in: .whitespacesAndNewlines))"
        return sha256PrefixHex(canonical, byteCount: 8)
    }

    /// Computes lowercase hex of the first `byteCount` raw bytes of `SHA256(UTF8(input))`.
    public static func sha256PrefixHex(_ input: String, byteCount: Int) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(max(0, byteCount)).map { String(format: "%02x", $0) }.joined()
    }

}

public struct APNsResponse: Decodable, Sendable {
    public let success, configured, ok, ignored: Bool?
    public let mode, session_tag: String?
    public let privacy_epoch, prefs_rev: Int?
    public let hide_preview, global_hide_preview, badge_enabled, time_sensitive_enabled: Bool?
    public let live_activity_enabled, approval_actions_v3: Bool?
    public let full_preview_lease_until_ms: Int64?
    public let fleet: HCFleetWireState?
}

public enum ActivityTokenChange: Sendable {
    case start(String)
    case token(id: String, generation: Int, token: String)
    case ended(id: String, generation: Int)
}

public extension HappyClawAPIClient {
    func registerAPNsDeviceToken(
        _ token: String, bundleId: String, environment: String, platform: String,
        identity: APNsDeviceIdentity, accountHash: String
    ) async throws -> APNsResponse {
        struct Body: Encodable {
            let device_token, bundle_id, environment, platform, device_id, account_hash: String
            let owner_epoch: Int
        }
        return try await request("POST", path: "/api/push/apns/register", body: Body(
            device_token: token, bundle_id: bundleId, environment: environment, platform: platform,
            device_id: identity.deviceId, account_hash: accountHash, owner_epoch: identity.ownerEpoch
        ))
    }

    func unregisterAPNsDeviceToken(_ token: String?, deviceId: String?) async throws {
        struct Body: Encodable { let device_token, device_id: String? }
        let _: APNsResponse = try await request("POST", path: "/api/push/apns/unregister",
                                                body: Body(device_token: token, device_id: deviceId))
    }

    func updateAPNsPreferences(
        _ identity: APNsDeviceIdentity, accountHash: String, hidePreview: Bool,
        badge: Bool, timeSensitive: Bool, liveActivity: Bool,
        bundleId: String? = nil, environment: String? = nil, platform: String? = nil
    ) async throws -> APNsResponse {
        struct Body: Encodable {
            let device_id, account_hash: String
            let prefs_rev, owner_epoch: Int
            let hide_preview, badge_enabled, time_sensitive_enabled, live_activity_enabled: Bool
            let bundle_id, environment, platform: String?
            let approval_actions_v3 = true
        }
        return try await request("PUT", path: "/api/push/apns/prefs", body: Body(
            device_id: identity.deviceId, account_hash: accountHash,
            prefs_rev: identity.prefsRev, owner_epoch: identity.ownerEpoch,
            hide_preview: hidePreview, badge_enabled: badge, time_sensitive_enabled: timeSensitive,
            live_activity_enabled: liveActivity, bundle_id: bundleId, environment: environment, platform: platform
        ))
    }

    func updateLiveActivity(_ identity: APNsDeviceIdentity, change: ActivityTokenChange) async throws -> APNsResponse {
        struct Body: Encodable {
            let device_id, kind: String
            let op_seq: Int
            var push_to_start_token, activity_id, push_token: String?
            var activity_gen: Int?
            var ended: Bool?
        }
        let body: Body
        switch change {
        case .start(let token):
            body = Body(device_id: identity.deviceId, kind: "start_token", op_seq: identity.startTokenSeq,
                        push_to_start_token: token)
        case let .token(id, generation, token):
            guard !id.isEmpty, !token.isEmpty, generation > 0 else { throw URLError(.badURL) }
            body = Body(device_id: identity.deviceId, kind: "activity", op_seq: identity.activityTokenSeq,
                        activity_id: id, push_token: token, activity_gen: generation)
        case let .ended(id, generation):
            guard !id.isEmpty, generation > 0 else { throw URLError(.badURL) }
            body = Body(device_id: identity.deviceId, kind: "activity", op_seq: identity.activityTokenSeq,
                        activity_id: id, activity_gen: generation, ended: true)
        }
        return try await request("POST", path: "/api/push/apns/live-activity", body: body)
    }

    func fetchAPNsFleet(deviceId: String) async throws -> APNsResponse {
        try await request("GET", path: "/api/push/apns/fleet",
                          queryItems: [URLQueryItem(name: "device_id", value: deviceId)])
    }
}
