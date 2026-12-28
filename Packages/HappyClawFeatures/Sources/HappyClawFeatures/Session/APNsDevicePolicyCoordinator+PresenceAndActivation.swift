import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession

@MainActor
extension APNsDevicePolicyCoordinator {
    static let foregroundPresenceHeartbeatInterval: Duration = .seconds(60)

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
            observeGlobalHidePreview(response.globalHidePreview, reportsPreviewPolicy: true, startedEpoch: startedEpoch)
            applyPresenceResponse(fullPreviewLeaseUntilMs: response.fullPreviewLeaseUntilMs)
        } catch let error as HappyClawAPIError where Self.isBindingConflict(error) {
            setLastDiagnosticMessage("设备绑定已变更，暂停在场心跳")
        } catch {
            HCDiagnosticSink.record(category: .app, level: .warning, title: "APNs device presence heartbeat failed", detail: error.localizedDescription)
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
}
