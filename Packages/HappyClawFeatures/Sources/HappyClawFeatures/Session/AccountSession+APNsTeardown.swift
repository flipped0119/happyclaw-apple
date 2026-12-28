import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

/// Synchronously captured session-exclusive APNs teardown context (RFC-0002 §3.3).
/// Never reads global `APNsPushCenter.shared.deviceTokenHex` so switching accounts or
/// signing out can never unregister a different session's active token.
@MainActor
struct APNsSessionTeardownContext {
    let accountHash: String?
    let bindingId: String?
    let deviceId: String?
    let deviceSecret: String?
    let ordinaryRegistrationIdsByToken: [String: String]
    let inFlightPendingFlushTask: Task<APNsRegistrationResult?, Never>?
    let inFlightPendingFlushToken: String?
    let wasBoundMode: Bool

    static let empty = APNsSessionTeardownContext(
        accountHash: nil,
        bindingId: nil,
        deviceId: nil,
        deviceSecret: nil,
        ordinaryRegistrationIdsByToken: [:],
        inFlightPendingFlushTask: nil,
        inFlightPendingFlushToken: nil,
        wasBoundMode: false
    )
}

/// Extracted versioned APNs unregistration logic called by `SessionCloseTeardown.finishNetworkRevocation()`.
@MainActor
enum AccountSessionAPNsTeardown {
    /// Short-lived handoff table bridging `AccountSession.close(reason:)`'s synchronous
    /// `devicePolicyCoordinator.prepareForClose(reason:)` (before `devicePolicyCoordinator = nil`)
    /// to `store.prepareForSessionClose(reason:)` a few lines later on the same `@MainActor` turn.
    private static var stashedContextByStoreID: [ObjectIdentifier: APNsSessionTeardownContext] = [:]

    static func stashContext(_ context: APNsSessionTeardownContext, for store: AppStore) {
        stashedContextByStoreID[ObjectIdentifier(store)] = context
    }

    /// Collects strictly session-owned APNs tokens without falling back to `APNsPushCenter.shared.deviceTokenHex`.
    static func collectSessionOwnedAPNsTokens(
        wasPersistent: Bool,
        store: AppStore
    ) -> (tokens: Set<String>, inFlightToken: String?) {
        guard wasPersistent else { return ([], nil) }
        var tokens = store.sharedData.apnsTokensForCleanup
        let inFlightToken = store.sharedData.apnsRegistrationToken
        if let token = inFlightToken ?? store.registeredAPNsToken {
            tokens.insert(token)
        }
        return (tokens, inFlightToken)
    }

    static func captureContext(from store: AppStore) -> APNsSessionTeardownContext {
        if let stashed = stashedContextByStoreID.removeValue(forKey: ObjectIdentifier(store)) {
            return stashed
        }
        guard let policyCoordinator = store.accountSession?.devicePolicyCoordinator as? APNsDevicePolicyCoordinator else {
            return .empty
        }
        return policyCoordinator.captureAPNsTeardownContext()
    }

    /// Switches `oldClient` to `.revoked`, waits for any in-flight registration and pending-token flush
    /// to resolve their final `(token, registrationId)`, and issues versioned bound unregistration
    /// (or legacy unregistration when the session was never device-bound).
    static func performNetworkRevocation(
        oldClient: HappyClawAPIClient,
        oldRegistration: Task<APNsRegistrationResult, Never>?,
        oldRegistrationToken: String?,
        deviceTokens: Set<String>,
        context: APNsSessionTeardownContext,
        revokeSession: Bool,
        reason: AccountCloseReason
    ) async {
        // Capture pre-revocation mode in case `APNsDevicePolicyCoordinator` was not mounted in tests.
        let priorMode = await oldClient.currentAPNsRegistrationMode()
        let priorPendingToken = await oldClient.pendingOrdinaryAPNsRegistration()?.deviceTokenHex
        await oldClient.setAPNsRegistrationMode(.revoked)

        let directResult = await oldRegistration?.value
        let coordinatorFlushResult = await context.inFlightPendingFlushTask?.value
        let clientFlushResult = await oldClient.awaitInFlightOrdinaryAPNsFlush()

        guard revokeSession else { return }

        var tokensToUnregister = deviceTokens
        var registrationIdsByToken = context.ordinaryRegistrationIdsByToken

        if let token = oldRegistrationToken, !token.isEmpty {
            tokensToUnregister.insert(token)
            if let regId = directResult?.registrationId, !regId.isEmpty {
                registrationIdsByToken[token] = regId
            }
        }
        if let flushToken = context.inFlightPendingFlushToken ?? priorPendingToken, !flushToken.isEmpty {
            if let regId = coordinatorFlushResult?.registrationId ?? clientFlushResult?.registrationId,
               !regId.isEmpty {
                tokensToUnregister.insert(flushToken)
                registrationIdsByToken[flushToken] = regId
            }
        }

        let resolvedIdentity: (bindingId: String, deviceSecret: String)? = {
            if let bindingId = context.bindingId, !bindingId.isEmpty,
               let deviceSecret = context.deviceSecret, !deviceSecret.isEmpty {
                return (bindingId, deviceSecret)
            }
            if case let .bound(identity) = priorMode {
                return (identity.bindingId, identity.deviceSecret)
            }
            return nil
        }()

        // Merge any post-activation or mid-flush bound registrations recorded directly inside `oldClient`.
        if let bound = resolvedIdentity {
            let clientRecorded = await oldClient.boundOrdinaryAPNsRegistrationIds(forBindingId: bound.bindingId)
            for (token, regId) in clientRecorded where !token.isEmpty && !regId.isEmpty {
                tokensToUnregister.insert(token)
                registrationIdsByToken[token] = regId
            }
        }

        for token in tokensToUnregister.sorted() where !token.isEmpty {
            do {
                if let bound = resolvedIdentity {
                    // In bound mode, only send versioned unregister when we have the exact `registrationId`.
                    guard let registrationId = registrationIdsByToken[token], !registrationId.isEmpty else {
                        continue
                    }
                    try await oldClient.unregisterBoundAPNsDeviceToken(
                        token,
                        deviceSecret: bound.deviceSecret,
                        bindingId: bound.bindingId,
                        registrationId: registrationId
                    )
                } else {
                    try await oldClient.unregisterAPNsDeviceToken(token)
                }
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "APNs device token unregister failed during session close",
                    detail: "reason=\(reason) bound=\(resolvedIdentity != nil) error=\(error.localizedDescription)"
                )
            }
        }

        do {
            try await oldClient.logout()
        } catch {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Server session logout failed during session close",
                detail: "reason=\(reason) error=\(error.localizedDescription)"
            )
        }
    }
}
