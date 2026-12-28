import Foundation
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession

/// Synchronously captured Live Activity & device-policy teardown state produced at the start of
/// `AccountSession.close(reason:)` before `store.prepareForSessionClose(reason:)` clears `store.apiClient`
/// (RFC-0002 §3.3 / §7.3).
///
/// Coordinating teardown here guarantees:
/// 1. `prepareForClose(reason:)` runs synchronously before `store.prepareForSessionClose(reason:)` so
///    `APNsDevicePolicyCoordinator` stashes its `APNsSessionTeardownContext` for `AccountSession+APNsTeardown.swift`,
///    advances `DeviceBoundEventTransport` generation, and tightens local privacy files immediately.
/// 2. After `AccountTaskScope` drains, local Live Activities stop `.immediate`, in-flight pending-token flushes
///    settle, and bound Live Activity device tokens are deleted (`scope: "device", reason: "sign_out"`) while the
///    captured `HappyClawAPIClient` session is still authenticated — strictly BEFORE `AccountSession+APNsTeardown`
///    revokes ordinary APNs tokens and logs out the server session.
@MainActor
struct AccountSessionLiveActivityTeardown {
    private let mountedLiveActivity: (any AccountSessionLiveActivityHook)?
    private let mountedDevicePolicy: (any AccountSessionDevicePolicyHook)?
    private let capturedClient: HappyClawAPIClient?
    private let capturedIdentity: APNsDeviceIdentity?
    private let capturedBindingTokenRevision: Int
    private let reason: AccountCloseReason

    init(
        mountedLiveActivity: (any AccountSessionLiveActivityHook)?,
        mountedDevicePolicy: (any AccountSessionDevicePolicyHook)?,
        capturedClient: HappyClawAPIClient?,
        capturedIdentity: APNsDeviceIdentity?,
        capturedBindingTokenRevision: Int,
        reason: AccountCloseReason
    ) {
        self.mountedLiveActivity = mountedLiveActivity
        self.mountedDevicePolicy = mountedDevicePolicy
        self.capturedClient = capturedClient
        self.capturedIdentity = capturedIdentity
        self.capturedBindingTokenRevision = capturedBindingTokenRevision
        self.reason = reason
    }

    func finishAfterScopeDrain(fallbackClient: HappyClawAPIClient?) async {
        await mountedLiveActivity?.stop(reason: reason)
        await mountedDevicePolicy?.stop(reason: reason)

        guard Self.shouldDeleteLiveActivityDeviceTokens(for: reason),
              let client = capturedClient ?? fallbackClient,
              let identity = capturedIdentity else {
            return
        }

        let latestRevision = (mountedDevicePolicy as? APNsDevicePolicyCoordinator)?.lastBindingTokenRevision ?? capturedBindingTokenRevision
        let deleteRequest = APNsLiveActivityDeleteTokenRequest.device(
            deviceId: identity.deviceId,
            deviceSecret: identity.deviceSecret,
            bindingId: identity.bindingId,
            deleteOpId: UUID().uuidString.lowercased(),
            expectedBindingTokenRevision: latestRevision,
            reason: .signOut
        )
        do {
            _ = try await client.deleteLiveActivityToken(deleteRequest)
        } catch {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Live Activity device token delete failed during session close",
                detail: "reason=\(reason) error=\(error.localizedDescription)"
            )
        }
    }

    static func shouldDeleteLiveActivityDeviceTokens(for reason: AccountCloseReason) -> Bool {
        if reason.revokesServerSession || reason == .switchAccount {
            return true
        }
        if case .signOut = reason {
            return true
        }
        return false
    }
}

@MainActor
extension AccountSession {
    /// Synchronous phase of Live Activity & device-policy teardown invoked from `AccountSession.close(reason:)`
    /// prior to `store.prepareForSessionClose(reason:)`.
    func prepareLiveActivityTeardown(reason: AccountCloseReason) -> AccountSessionLiveActivityTeardown {
        let mountedLiveActivity = liveActivityCoordinator
        let mountedDevicePolicy = devicePolicyCoordinator
        let policyCoordinator = mountedDevicePolicy as? APNsDevicePolicyCoordinator
        let capturedClient = apiClient
        let capturedIdentity = policyCoordinator?.currentBindingIdentity
        let capturedTokenRevision = policyCoordinator?.lastBindingTokenRevision ?? 0

        mountedLiveActivity?.prepareForClose(reason: reason)
        mountedDevicePolicy?.prepareForClose(reason: reason)

        liveActivityCoordinator = nil
        devicePolicyCoordinator = nil
        onAuthenticatedReady = nil

        return AccountSessionLiveActivityTeardown(
            mountedLiveActivity: mountedLiveActivity,
            mountedDevicePolicy: mountedDevicePolicy,
            capturedClient: capturedClient,
            capturedIdentity: capturedIdentity,
            capturedBindingTokenRevision: capturedTokenRevision,
            reason: reason
        )
    }
}
