import Foundation
import HappyClawCore
import HappyClawKit

/// In-memory simulation state for RFC-0002 APNs device-binding, privacy policy, presence,
/// Live Activity lifecycle, and versioned notification-action endpoints inside `DemoHub`.
struct DemoPushState {
    struct BindingRecord {
        let deviceId: String
        let deviceSecret: String
        var bindingEpoch: Int
        var bindingId: String
        var bindingTag: String
        var accountHash: String
        var serverGeneration: Int = 1
        var policyRevision: Int = 0
        var privacyEpoch: Int = 1
        var bindingTokenRevision: Int = 0
        var privacyMode: APNsPrivacyMode = .redacted
        var fullPreviewLeaseUntilMs: Int64?
        var badgeEnabled: Bool = true
        var timeSensitiveEnabled: Bool = false
        var liveActivityEnabled: Bool = true
        var supportsVersionedWorkItemActions: Bool = true
        var startTokenOpSeq: Int = 0
        var startTokenPayloadHash: String?
        var startTokenRegistrationId: String?
        var startToken: String?
        var tokenOpSeqByActivity: [String: (seq: Int, payloadHash: String, registrationId: String, deleted: Bool)] = [:]
        var activeTokenByActivity: [String: (token: String, fleetInstanceId: String, registrationId: String)] = [:]
        var reconciliationGen: Int = 0
        var lastReconcilePayloadHash: String?
        var lastReconcileResponse: APNsLiveActivityReconcileResponse?
        var lastDeviceDeleteOpId: String?
        var lastDeviceDeleteResponse: APNsLiveActivityDeleteTokenResponse?
        var ordinaryRegistrationByToken: [String: String] = [:]

        // Live Activity device state machine
        var laState: String = "idle"
        var fleetInstanceId: String?
        var createdPrivacyEpoch: Int?
        var primaryActivityId: String?
        var startAttemptId: String?
        var rev: Int64 = 0
        var eventTs: Int64 = 0
        var rowVersion: Int = 0
    }

    var globalHidePreview: Bool = false
    var bindingsByDeviceId: [String: BindingRecord] = [:]
    var workItemVersionsById: [String: Int] = [:]
}

public extension DemoHub {
    /// Configures the simulated server-wide `APNS_HIDE_PREVIEW` policy for tests.
    func setDemoGlobalHidePreview(_ hidden: Bool) {
        lock.withLock { state.pushState.globalHidePreview = hidden }
    }

    /// Configures or inspects the simulated optimistic version of a demo work item.
    func setDemoWorkItemVersion(id: String, version: Int) {
        lock.withLock { state.pushState.workItemVersionsById[id] = max(1, version) }
    }
}

extension DemoHub {
    func handlePushAndNotificationRouteIfMatched(_ request: URLRequest) -> (Data, HTTPURLResponse)? {
        let method = (request.httpMethod ?? "GET").uppercased()
        let url = request.url ?? Self.baseURL
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let segments = (components?.percentEncodedPath ?? "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).removingPercentEncoding ?? String($0) }

        let isPushRoute = segments.count >= 3 && segments[0] == "api" && segments[1] == "push" && segments[2] == "apns"
        let isNotificationAction = segments.count == 4
            && segments[0] == "api"
            && segments[1] == "work-items"
            && segments[3] == "notification-action"
            && method == "POST"

        guard isPushRoute || isNotificationAction else {
            return nil
        }

        if configuration.recordsRequests {
            lock.withLock {
                state.recordedRequests.append(request)
                if state.recordedRequests.count > 256 { state.recordedRequests.removeFirst() }
            }
        }

        let query = Dictionary(
            (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { _, latest in latest }
        )
        let body = decodeJSONBody(request.httpBody)

        if isNotificationAction {
            return handleDemoNotificationAction(url: url, workItemId: segments[2], body: body)
        }

        let tail = Array(segments.dropFirst(3))
        switch (method, tail) {
        case ("GET", ["status"]):
            return handleDemoAPNsStatus(url: url)
        case ("POST", ["register"]):
            return handleDemoAPNsRegister(url: url, body: body)
        case ("POST", ["unregister"]):
            return handleDemoAPNsUnregister(url: url, body: body)
        case ("POST", ["device-bind"]):
            return handleDemoDeviceBind(url: url, body: body)
        case ("PUT", ["device-policy"]):
            return handleDemoDevicePolicy(url: url, body: body)
        case ("POST", ["device-presence"]):
            return handleDemoDevicePresence(url: url, body: body)
        case ("POST", ["live-activity", "start-token"]):
            return handleDemoLAStartToken(url: url, body: body)
        case ("POST", ["live-activity", "claim"]):
            return handleDemoLAClaim(url: url, body: body)
        case ("POST", ["live-activity", "update-token"]):
            return handleDemoLAUpdateToken(url: url, body: body)
        case ("GET", ["live-activity", "snapshot"]):
            return handleDemoLASnapshot(url: url, query: query, request: request)
        case ("POST", ["live-activity", "reconcile"]):
            return handleDemoLAReconcile(url: url, body: body)
        case ("DELETE", ["live-activity", "token"]):
            return handleDemoLADeleteToken(url: url, body: body)
        default:
            return nil
        }
    }

    // MARK: - Shared Helpers

    func demoNowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }

    func demoConfirmedPolicy(
        for binding: DemoPushState.BindingRecord,
        globalHidePreview: Bool
    ) -> ConfirmedDevicePolicy {
        ConfirmedDevicePolicy(
            policyRevision: binding.policyRevision,
            privacyEpoch: binding.privacyEpoch,
            privacyMode: binding.privacyMode,
            fullPreviewLeaseUntilMs: binding.fullPreviewLeaseUntilMs,
            globalHidePreview: globalHidePreview,
            badgeEnabled: binding.badgeEnabled,
            timeSensitiveEnabled: binding.timeSensitiveEnabled,
            liveActivityEnabled: binding.liveActivityEnabled,
            supportsVersionedWorkItemActions: binding.supportsVersionedWorkItemActions
        )
    }

    func demoFleetWireState(
        for binding: DemoPushState.BindingRecord,
        globalHidePreview: Bool
    ) -> HCFleetWireState {
        let nowMs = demoNowMs()
        let leaseValid = (binding.fullPreviewLeaseUntilMs ?? 0) > nowMs
        let redacted = globalHidePreview || binding.privacyMode != .full || !leaseValid
        return HCFleetWireState(
            v: 2,
            rev: max(1, binding.rev),
            eventTs: binding.eventTs > 0 ? binding.eventTs : Int64(Date().timeIntervalSince1970),
            needsYou: 1,
            working: 1,
            failed: 0,
            done: 0,
            redacted: redacted,
            items: redacted ? [] : [
                HCFleetWireItem(
                    id: "demo:wf:1",
                    kind: "working",
                    title: "Demo Live Activity task",
                    place: "Demo Workspace",
                    detail: "Running verification",
                    workflowPhase: "Verify",
                    since: Int64(Date().timeIntervalSince1970) - 30,
                    deepLink: "happyclaw://pending",
                    isBackground: true,
                    progress: HCFleetWireProgress(done: 2, total: 4)
                ),
            ]
        )
    }

    func validatedBinding(
        deviceId: String?,
        deviceSecret: String?,
        bindingId: String?,
        in push: DemoPushState
    ) -> DemoPushState.BindingRecord? {
        guard let deviceId, !deviceId.isEmpty,
              let deviceSecret, APNsIdentityHashing.isValidDeviceSecretHex(deviceSecret),
              let bindingId, !bindingId.isEmpty,
              let record = push.bindingsByDeviceId[deviceId],
              record.deviceSecret == deviceSecret,
              record.bindingId == bindingId else {
            return nil
        }
        return record
    }

    // MARK: - APNs Status / Register / Unregister

    private func handleDemoAPNsStatus(url: URL) -> (Data, HTTPURLResponse) {
        let (hidePreview, count): (Bool, Int) = lock.withLock {
            let count = state.pushState.bindingsByDeviceId.values.reduce(0) { $0 + $1.ordinaryRegistrationByToken.count }
            return (state.pushState.globalHidePreview, count)
        }
        return jsonOK(url, [
            "available": true,
            "mode": "direct",
            "hide_preview": hidePreview,
            "device_bind_supported": true,
            "live_activity_supported": true,
            "device_count": count,
            "devices": [] as [[String: Any]],
        ])
    }

    private func handleDemoAPNsRegister(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let token = body["device_token"] as? String, !token.isEmpty else {
            return jsonError(url, status: 400, message: "缺少 device_token")
        }
        let deviceId = body["device_id"] as? String
        let deviceSecret = body["device_secret"] as? String
        let bindingId = body["binding_id"] as? String

        return lock.withLock {
            let hidePreview = state.pushState.globalHidePreview
            if let bindingId, !bindingId.isEmpty {
                guard var record = validatedBinding(
                    deviceId: deviceId,
                    deviceSecret: deviceSecret,
                    bindingId: bindingId,
                    in: state.pushState
                ) else {
                    return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
                }
                let regId = record.ordinaryRegistrationByToken[token] ?? UUID().uuidString.lowercased()
                record.ordinaryRegistrationByToken[token] = regId
                state.pushState.bindingsByDeviceId[record.deviceId] = record
                return jsonOK(url, [
                    "success": true,
                    "configured": true,
                    "mode": "direct",
                    "hide_preview": hidePreview,
                    "registration_id": regId,
                    "device_bind_supported": true,
                ])
            }
            return jsonOK(url, [
                "success": true,
                "configured": true,
                "mode": "direct",
                "hide_preview": hidePreview,
                "registration_id": UUID().uuidString.lowercased(),
                "device_bind_supported": true,
            ])
        }
    }

    private func handleDemoAPNsUnregister(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let token = body["device_token"] as? String, !token.isEmpty else {
            return jsonError(url, status: 400, message: "缺少 device_token")
        }
        let bindingId = body["binding_id"] as? String
        let deviceSecret = body["device_secret"] as? String
        let registrationId = body["registration_id"] as? String

        return lock.withLock {
            if let bindingId, !bindingId.isEmpty {
                guard let secret = deviceSecret,
                      let regId = registrationId,
                      let pair = state.pushState.bindingsByDeviceId.first(where: {
                          $0.value.bindingId == bindingId && $0.value.deviceSecret == secret
                      }) else {
                    return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
                }
                var record = pair.value
                if record.ordinaryRegistrationByToken[token] == regId {
                    record.ordinaryRegistrationByToken.removeValue(forKey: token)
                    state.pushState.bindingsByDeviceId[pair.key] = record
                }
            }
            return jsonOK(url, ["success": true])
        }
    }

    // MARK: - Device Bind / Policy / Presence

    private func handleDemoDeviceBind(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let deviceId = body["device_id"] as? String, !deviceId.isEmpty,
              let deviceSecret = body["device_secret"] as? String,
              APNsIdentityHashing.isValidDeviceSecretHex(deviceSecret),
              let accountHash = body["account_hash"] as? String, !accountHash.isEmpty,
              let bindingEpoch = body["binding_epoch"] as? Int, bindingEpoch >= 1 else {
            return jsonError(url, status: 400, message: "device-bind 参数不合法")
        }
        let expectedGen = body["expected_server_generation"] as? Int
        let supportsV2 = (body["supports_versioned_work_item_actions"] as? Bool) ?? true

        return lock.withLock {
            let globalHide = state.pushState.globalHidePreview
            if let existing = state.pushState.bindingsByDeviceId[deviceId] {
                guard existing.deviceSecret == deviceSecret else {
                    return jsonError(url, status: 403, message: "设备密钥不匹配", code: "device_secret_mismatch")
                }
                if bindingEpoch < existing.bindingEpoch {
                    return jsonError(url, status: 409, message: "绑定代际已过期", code: "stale_binding_epoch")
                }
                if bindingEpoch == existing.bindingEpoch {
                    if let expectedGen, expectedGen != existing.serverGeneration {
                        return jsonError(url, status: 409, message: "需要递增 epoch 重绑", code: "rebind_required")
                    }
                    return encodableOK(url, APNsDeviceBindResponse(
                        success: true,
                        reused: true,
                        bindingId: existing.bindingId,
                        bindingTag: existing.bindingTag,
                        bindingEpoch: existing.bindingEpoch,
                        serverGeneration: existing.serverGeneration,
                        bindingTokenRevision: existing.bindingTokenRevision,
                        policy: demoConfirmedPolicy(for: existing, globalHidePreview: globalHide)
                    ))
                }
            }

            let newBindingId = UUID().uuidString.lowercased()
            let newTag = APNsIdentityHashing.bindingTag(for: newBindingId)
            var record = DemoPushState.BindingRecord(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingEpoch: bindingEpoch,
                bindingId: newBindingId,
                bindingTag: newTag,
                accountHash: accountHash
            )
            record.supportsVersionedWorkItemActions = supportsV2
            state.pushState.bindingsByDeviceId[deviceId] = record
            return encodableOK(url, APNsDeviceBindResponse(
                success: true,
                reused: false,
                bindingId: record.bindingId,
                bindingTag: record.bindingTag,
                bindingEpoch: record.bindingEpoch,
                serverGeneration: record.serverGeneration,
                bindingTokenRevision: record.bindingTokenRevision,
                policy: demoConfirmedPolicy(for: record, globalHidePreview: globalHide)
            ))
        }
    }

    private func handleDemoDevicePolicy(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let deviceId = body["device_id"] as? String,
              let deviceSecret = body["device_secret"] as? String,
              let bindingId = body["binding_id"] as? String,
              let policyRevision = body["policy_revision"] as? Int, policyRevision >= 1,
              let rawMode = body["privacy_mode"] as? String,
              let mode = APNsPrivacyMode(rawValue: rawMode),
              let badgeEnabled = body["badge_enabled"] as? Bool,
              let timeSensitiveEnabled = body["time_sensitive_enabled"] as? Bool,
              let liveActivityEnabled = body["live_activity_enabled"] as? Bool else {
            return jsonError(url, status: 400, message: "device-policy 参数不合法")
        }
        let minPrivacyEpoch = body["minimum_privacy_epoch"] as? Int
        if let minPrivacyEpoch, (minPrivacyEpoch < 1 || minPrivacyEpoch > HCFleetLocalPrivacyGate.maxPrivacyEpoch) {
            return jsonError(url, status: 400, message: "minimum_privacy_epoch 超出范围")
        }
        let supportsV2 = body["supports_versioned_work_item_actions"] as? Bool

        return lock.withLock {
            guard var record = validatedBinding(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bindingId,
                in: state.pushState
            ) else {
                return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
            }
            let globalHide = state.pushState.globalHidePreview
            let applied: Bool
            if policyRevision > record.policyRevision {
                let modeChanged = record.privacyMode != mode
                let bumped = record.privacyEpoch + (modeChanged ? 1 : 0)
                let nextEpoch = max(bumped, minPrivacyEpoch ?? record.privacyEpoch)
                if nextEpoch > HCFleetLocalPrivacyGate.maxPrivacyEpoch {
                    return jsonError(url, status: 409, message: "privacy_epoch 达上限需重绑", code: "rebind_required")
                }
                record.policyRevision = policyRevision
                record.privacyEpoch = nextEpoch
                record.privacyMode = mode
                record.badgeEnabled = badgeEnabled
                record.timeSensitiveEnabled = timeSensitiveEnabled
                record.liveActivityEnabled = liveActivityEnabled
                if let supportsV2 { record.supportsVersionedWorkItemActions = supportsV2 }
                record.fullPreviewLeaseUntilMs = (mode == .full && !globalHide)
                    ? demoNowMs() + 7 * 24 * 60 * 60 * 1_000
                    : nil
                if !liveActivityEnabled && record.laState == "active" {
                    record.laState = "ending"
                    record.rowVersion += 1
                }
                state.pushState.bindingsByDeviceId[deviceId] = record
                applied = true
            } else {
                applied = false
            }
            return encodableOK(url, APNsDevicePolicyResponse(
                success: true,
                applied: applied,
                bindingId: record.bindingId,
                policy: demoConfirmedPolicy(for: record, globalHidePreview: globalHide)
            ))
        }
    }

    private func handleDemoDevicePresence(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let deviceId = body["device_id"] as? String,
              let deviceSecret = body["device_secret"] as? String,
              let bindingId = body["binding_id"] as? String,
              body["foreground"] is Bool else {
            return jsonError(url, status: 400, message: "device-presence 参数不合法")
        }
        let renewFullPreview = (body["renew_full_preview"] as? Bool) ?? false
        let expectedPolicyRev = body["expected_policy_revision"] as? Int

        return lock.withLock {
            guard var record = validatedBinding(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bindingId,
                in: state.pushState
            ) else {
                return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
            }
            let globalHide = state.pushState.globalHidePreview
            if renewFullPreview,
               !globalHide,
               record.privacyMode == .full,
               let expectedPolicyRev,
               expectedPolicyRev == record.policyRevision {
                record.fullPreviewLeaseUntilMs = demoNowMs() + 7 * 24 * 60 * 60 * 1_000
                state.pushState.bindingsByDeviceId[deviceId] = record
            }
            return encodableOK(url, APNsDevicePresenceResponse(
                success: true,
                ttlSeconds: 90,
                fullPreviewLeaseUntilMs: record.fullPreviewLeaseUntilMs,
                globalHidePreview: globalHide
            ))
        }
    }

    // MARK: - Versioned Notification Action (`POST /api/work-items/:id/notification-action`)

    private func handleDemoNotificationAction(
        url: URL,
        workItemId: String,
        body: [String: Any]
    ) -> (Data, HTTPURLResponse) {
        guard let action = body["action"] as? String, (action == "approve" || action == "stop"),
              let expectedVersion = body["expected_version"] as? Int, expectedVersion >= 1,
              let deviceId = body["device_id"] as? String, !deviceId.isEmpty,
              let bindingId = body["binding_id"] as? String, !bindingId.isEmpty,
              let accountHash = body["account_hash"] as? String, !accountHash.isEmpty,
              let approvalToken = body["approval_token"] as? String, approvalToken.contains(".") else {
            return jsonError(url, status: 400, message: "notification-action 参数不合法")
        }

        return lock.withLock {
            if state.pushState.globalHidePreview {
                return jsonError(url, status: 409, message: "全局预览已关闭", code: "approval_privacy_revoked")
            }
            guard let record = state.pushState.bindingsByDeviceId[deviceId],
                  record.bindingId == bindingId,
                  record.accountHash == accountHash,
                  record.privacyMode == .full,
                  record.supportsVersionedWorkItemActions,
                  (record.fullPreviewLeaseUntilMs ?? 0) > demoNowMs() else {
                return jsonError(url, status: 409, message: "设备隐私授权已撤销", code: "approval_privacy_revoked")
            }
            guard let index = state.workItems.firstIndex(where: { $0.id == workItemId }) else {
                return jsonError(url, status: 404, message: "工作项不存在")
            }
            let currentVersion = state.pushState.workItemVersionsById[workItemId] ?? 1
            guard currentVersion == expectedVersion else {
                return jsonError(url, status: 409, message: "工作项版本冲突", code: "work_item_version_conflict")
            }
            state.pushState.workItemVersionsById[workItemId] = currentVersion + 1
            let existing = state.workItems[index]
            let nowISO = ISO8601DateFormatter().string(from: Date())
            let updated = WorkItem(
                id: existing.id,
                title: existing.title,
                status: action == "approve" ? "open" : "ended",
                workspaceName: existing.workspaceName,
                summary: action == "approve" ? "已通过通知确认" : "已通过通知停止",
                updatedAt: nowISO,
                workspaceJid: existing.workspaceJid,
                agentId: existing.agentId,
                stage: action == "approve" ? "working" : "ended",
                attention: "none",
                origin: existing.origin,
                originAgentId: existing.originAgentId,
                endedAt: action == "stop" ? nowISO : existing.endedAt,
                seq: existing.seq + 1,
                lastEvidence: existing.lastEvidence,
                evidenceStatus: existing.evidenceStatus,
                artifacts: existing.artifacts,
                originSessionName: existing.originSessionName,
                model: existing.model,
                effort: existing.effort,
                delegationDepth: existing.delegationDepth,
                lastReport: existing.lastReport,
                outcome: action == "stop" ? "stopped" : existing.outcome,
                createdAt: existing.createdAt
            )
            state.workItems[index] = updated
            return encodableOK(url, WorkItemNotificationActionResponse(success: true, item: updated, code: nil))
        }
    }
}
