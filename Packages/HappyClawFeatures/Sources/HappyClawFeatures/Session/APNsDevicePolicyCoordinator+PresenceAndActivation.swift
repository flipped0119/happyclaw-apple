import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

@MainActor
extension APNsDevicePolicyCoordinator {
    static let foregroundPresenceHeartbeatInterval: Duration = .seconds(60)
    static let widgetGateLeaseRenewalThresholdMs: Int64 = 300_000

    // MARK: - Device Presence Heartbeat (RFC-0002 §2.4 & §4.3)

    public func sendForegroundPresenceIfEligible() async { await sendPresence(foreground: true) }
    public func sendBackgroundPresenceIfEligible() async { await sendPresence(foreground: false) }

    private func sendPresence(foreground: Bool) async {
        guard !isPreparedForClose, let session = associatedSession, !session.isClosed,
              let client = session.apiClient, let identity = currentBindingIdentity,
              activationState == .policyApplied || activationState == .registered else { return }
        let shouldRenew = !appLock.isEnabled && !appLock.effectiveIsLocked && !pendingPolicySync
            && confirmedPolicy?.privacyMode == .full && !latestGlobalHidePreview
        let startedEpoch = beginGlobalPrivacyRequest()
        let body = APNsDevicePresenceRequest(
            deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId,
            foreground: foreground, visibleChatJid: session.store.activeSessionKey,
            visibleAgentId: session.store.selectedSessionId,
            renewFullPreview: shouldRenew ? true : nil,
            expectedPolicyRevision: shouldRenew ? confirmedPolicy?.policyRevision : nil
        )
        do {
            let response = try await client.sendAPNsDevicePresence(body)
            guard !isPreparedForClose, !session.isClosed, session.apiClient === client else { return }
            let wasPersistedPlaintext = lastPersistedGatePlaintext
            observeGlobalHidePreview(response.globalHidePreview, reportsPreviewPolicy: true, startedEpoch: startedEpoch)
            applyConfirmedPolicyFromPresence(fullPreviewLeaseUntilMs: response.fullPreviewLeaseUntilMs)
            reconcileWidgetGateAfterPresence(previousPersistedPlaintext: wasPersistedPlaintext)
        } catch let error as HappyClawAPIError where Self.isBindingConflict(error) {
            setLastDiagnosticMessage("设备绑定已变更，暂停在场心跳")
        } catch {
            HCDiagnosticSink.record(category: .app, level: .warning, title: "APNs device presence heartbeat failed", detail: error.localizedDescription)
        }
    }

    /// Avoids exhausting WidgetKit's daily reload budget on 60s foreground presence heartbeats:
    /// only rewrites `system-snapshot.json` / `privacy-gate.json` and reloads timelines when
    /// tightening, transitioning redacted -> plaintext, clamping a server-shortened lease,
    /// or within 5 minutes of persisted gate lease expiry.
    private func reconcileWidgetGateAfterPresence(previousPersistedPlaintext: Bool?) {
        let nowMs = currentTimeMs()
        let nowCanPublish = canPublishPlaintext(atMs: nowMs)
        if !nowCanPublish {
            if previousPersistedPlaintext != false || lastPersistedGatePlaintext != false {
                persistPrivacyGateAndSnapshot(tightening: true)
            }
            return
        }
        let effectiveLeaseMs = currentPlaintextLeaseExpiresAtMs(atMs: nowMs) ?? 0
        let leaseShortened = effectiveLeaseMs < lastPersistedGateLeaseExpiresAtMs
        let remainingGateLeaseMs = lastPersistedGateLeaseExpiresAtMs - nowMs
        if lastPersistedGatePlaintext != true || leaseShortened || remainingGateLeaseMs < Self.widgetGateLeaseRenewalThresholdMs {
            persistPrivacyGateAndSnapshot(tightening: false)
        }
    }

    /// Awaits any in-flight five-state activation (or kicks off `.restoredLive` activation if
    /// still `.created`/`.authenticated`) so cold-launch `HC_WORK_ITEM_APPROVAL_V2` notification
    /// actions do not fail closed while `GET /status` + `POST /device-bind` is still completing
    /// (RFC-0002 §2.2 / §3.3).
    public func ensureBoundIdentityForNotificationAction() async {
        guard currentBindingIdentity == nil else { return }
        if let existing = activeActivationTask {
            await existing.value
            if currentBindingIdentity != nil { return }
        }
        guard activationState == .created || activationState == .authenticated else { return }
        await activateIfAuthenticated(reason: .restoredLive)
    }

    /// Starts (or refreshes) the 60-second foreground device-presence heartbeat loop while the app
    /// has an active foreground scene (RFC-0002 §2.4 / §4.3). Keeps the server's 90s presence TTL
    /// alive and refreshes `globalPreviewConfirmedAtMs` within the 15-minute plaintext window.
    public func startForegroundPresenceLoopIfNeeded() {
        guard let session = associatedSession,
              !session.isClosed,
              activationState == .policyApplied || activationState == .registered else {
            return
        }
        foregroundPresenceTask?.cancel()
        foregroundPresenceTask = session.taskScope.spawnKeyed("apns.presence.heartbeat") { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sendForegroundPresenceIfEligible()
                guard !Task.isCancelled else { return }
                do {
                    try await Task.sleep(for: Self.foregroundPresenceHeartbeatInterval)
                } catch {
                    return
                }
                guard let currentSession = self.associatedSession,
                      !currentSession.isClosed,
                      currentSession.store.appEnvironment?.sceneRegistry.hasForegroundScene == true else {
                    return
                }
            }
        }
    }

    /// Stops the periodic foreground presence heartbeat when all scenes enter background or the session closes.
    public func stopForegroundPresenceLoop() {
        foregroundPresenceTask?.cancel()
        foregroundPresenceTask = nil
    }

    func installTransportSnapshot(for identity: APNsDeviceIdentity, baseURL: URL, session: AccountSession) {
        guard let transportProvider else { return }
        let snapshot = DeviceBindingTransportSnapshot(
            sessionGeneration: expectedSessionGeneration, authorizedBaseURL: baseURL,
            deviceId: identity.deviceId, deviceSecret: identity.deviceSecret, bindingId: identity.bindingId
        )
        guard transportProvider.install(snapshot), lastReconnectedBindingId != identity.bindingId else { return }
        if transportProvider.lastHandshakeBindingId == identity.bindingId {
            lastReconnectedBindingId = identity.bindingId
            pendingWebSocketRebindId = nil
            return
        }
        // Keep `pendingWebSocketRebindId` armed until `.connected` observes `lastHandshakeBindingId == identity.bindingId`
        // (eliminates the micro-race where WS dropped and began an unbound handshake before `.disconnected` reached MainActor).
        pendingWebSocketRebindId = identity.bindingId
        if session.store.wsConnected, let wsClient = session.wsClient {
            session.taskScope.spawnKeyed("apns.ws.rebind") { await wsClient.resume() }
        }
    }

    /// Resolves the mid-handshake WebSocket rebind race: if `installTransportSnapshot` ran while
    /// the socket handshake was in flight (without bound headers), cycle it once with `wsClient.resume()`
    /// as soon as `.connected` arrives. Never calls `disconnect()`, which would permanently stop the client.
    public func handleWebSocketConnectedForPendingRebind() {
        guard !isPreparedForClose,
              let pendingId = pendingWebSocketRebindId,
              pendingId == currentBindingIdentity?.bindingId,
              let session = associatedSession, !session.isClosed else { return }
        if transportProvider?.lastHandshakeBindingId == pendingId {
            pendingWebSocketRebindId = nil
            lastReconnectedBindingId = pendingId
            return
        }
        guard lastReconnectedBindingId != pendingId else {
            pendingWebSocketRebindId = nil
            return
        }
        lastReconnectedBindingId = pendingId
        if let wsClient = session.wsClient {
            session.taskScope.spawnKeyed("apns.ws.rebind") { await wsClient.resume() }
        }
    }

    /// Re-registers the session's last ordinary APNs token under the new `bindingId` after a
    /// controlled rebind wipes old server-side token rows (RFC-0002 §2.3).
    func reRegisterOrdinaryAPNsAfterControlledRebind(client: HappyClawAPIClient) async {
        guard !isPreparedForClose else { return }
        if let result = await client.reRegisterLastOrdinaryAPNsTokenIfAvailable(),
           result.serverAccepted,
           !isPreparedForClose {
            APNsPushCenter.shared.applyRegistrationResult(result)
        }
    }

    // MARK: - Binding Conflict Helpers

    static func isRebindRequired(_ error: HappyClawAPIError) -> Bool {
        if case let .serverError(status, _, code, _, _) = error, status == 409 { return code?.lowercased() == "rebind_required" }
        return false
    }

    static func isStaleBindingEpoch(_ error: HappyClawAPIError) -> Bool {
        if case let .serverError(status, _, code, _, _) = error, status == 409 { return code?.lowercased() == "stale_binding_epoch" }
        return false
    }

    static func isBindingMismatch(_ error: HappyClawAPIError) -> Bool {
        if case let .serverError(status, _, code, _, _) = error, status == 409 { return code?.lowercased() == "binding_mismatch" }
        return false
    }

    static func isBindingConflict(_ error: HappyClawAPIError) -> Bool {
        isRebindRequired(error) || isStaleBindingEpoch(error) || isBindingMismatch(error)
    }

    static func extractMinNextEpoch(from error: HappyClawAPIError) -> Int? {
        guard case let .serverError(_, _, _, _, extra) = error, case let .number(value) = extra["min_next_epoch"] else { return nil }
        return Int(value)
    }
}
