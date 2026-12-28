import ActivityKit
import Foundation
import HappyClawCore

/// Shared Live Activity attributes compiled into `HappyClaw` (iOS) and `HappyClawWidgets`
/// (excluded from `HappyClawMac` and `HappyClawShare`, RFC-0002 §3.1).
///
/// Field names and types match the server's canonical 5-field `aps.attributes` JSON:
/// `privacyEpoch == 1` encodes to 152 B; `privacyEpoch == 999_999_999` encodes to 160 B.
public nonisolated struct HCFleetActivityAttributes: ActivityAttributes, Sendable, Hashable {
    public typealias ContentState = HCFleetState

    /// 16-hex `lowercaseHex(SHA256(UTF8(normalizedServerURL + "\n" + userId))[0..<8])`.
    public var accountHash: String
    /// 16-hex `lowercaseHex(SHA256(UTF8(bindingId))[0..<8])` preventing cross-binding A→B→A leaks.
    public var bindingTag: String
    /// 16-hex server- or foreground-claimed Fleet Live Activity instance identifier.
    public var fleetInstanceId: String
    /// Monotonic privacy epoch stamped at creation (`1 ... 999_999_999`), checked against `gate.minAllowedPrivacyEpoch`.
    public var privacyEpoch: Int
    /// 12-hex attempt identifier (`"000000000000"` for foreground local start, random non-zero hex for remote push-to-start).
    public var startAttemptId: String

    public init(
        accountHash: String,
        bindingTag: String,
        fleetInstanceId: String,
        privacyEpoch: Int,
        startAttemptId: String = "000000000000"
    ) {
        self.accountHash = accountHash
        self.bindingTag = bindingTag
        self.fleetInstanceId = fleetInstanceId
        self.privacyEpoch = privacyEpoch
        self.startAttemptId = startAttemptId
    }
}
