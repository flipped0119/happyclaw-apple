import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawDemo

@Suite("DemoHub RFC-0002 Push, Live Activity & Notification-Action Routes")
struct DemoHubLiveActivityTests {
    private let deviceId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    private let deviceSecret = String(repeating: "0f", count: 32)
    private let accountHash = "096ef27f70ecc78e"

    @Test("Full device-bind -> device-policy -> presence -> Live Activity claim/update/reconcile/delete contract")
    func fullLiveActivityContractFlow() async throws {
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 0, recordsRequests: true))
        let client = hub.makeAPIClient()

        // 1. Status advertises device_bind_supported & live_activity_supported.
        let status = try #require(try await client.getAPNsStatus())
        #expect(status.available)
        #expect(status.deviceBindSupported)
        #expect(status.liveActivitySupported == true)

        // 2. First device-bind creates binding with redacted default policy.
        let bind1 = try await client.bindAPNsDevice(
            APNsDeviceBindRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                accountHash: accountHash,
                bindingEpoch: 2
            )
        )
        #expect(bind1.success && !bind1.reused)
        #expect(bind1.policy.privacyMode == .redacted)
        #expect(bind1.policy.policyRevision == 0)
        #expect(bind1.bindingTag == APNsIdentityHashing.bindingTag(for: bind1.bindingId))

        // Same epoch reuses existing binding idempotently.
        let bindReuse = try await client.bindAPNsDevice(
            APNsDeviceBindRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                accountHash: accountHash,
                bindingEpoch: 2,
                expectedServerGeneration: bind1.serverGeneration
            )
        )
        #expect(bindReuse.reused && bindReuse.bindingId == bind1.bindingId)

        // Lower epoch is rejected with 409 stale_binding_epoch.
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await client.bindAPNsDevice(
                APNsDeviceBindRequest(
                    deviceId: deviceId,
                    deviceSecret: deviceSecret,
                    accountHash: accountHash,
                    bindingEpoch: 1
                )
            )
        }

        // 3. PUT /device-policy transitions to full and advances privacy_epoch with minimum_privacy_epoch.
        let policyRes = try await client.updateAPNsDevicePolicy(
            APNsDevicePolicyRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bind1.bindingId,
                policyRevision: 1,
                minimumPrivacyEpoch: 4,
                privacyMode: .full,
                badgeEnabled: true,
                timeSensitiveEnabled: true,
                liveActivityEnabled: true
            )
        )
        #expect(policyRes.applied)
        #expect(policyRes.policy.privacyMode == .full)
        #expect(policyRes.policy.privacyEpoch == 4)
        #expect(policyRes.policy.fullPreviewLeaseUntilMs != nil)

        // 4. POST /device-presence honors explicit renew_full_preview and reflects global_hide_preview.
        let presence = try await client.sendAPNsDevicePresence(
            APNsDevicePresenceRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bind1.bindingId,
                foreground: true,
                renewFullPreview: true,
                expectedPolicyRevision: 1
            )
        )
        #expect(presence.success && presence.ttlSeconds == 90 && !presence.globalHidePreview)

        // 5. Bound ordinary APNs register works when mode is .bound.
        let identity = APNsDeviceIdentity(
            deviceId: deviceId,
            deviceSecret: deviceSecret,
            bindingId: bind1.bindingId,
            bindingTag: bind1.bindingTag,
            accountHash: accountHash,
            bindingEpoch: bind1.bindingEpoch,
            serverGeneration: bind1.serverGeneration
        )
        await client.setAPNsRegistrationMode(.bound(identity))
        let reg = await client.registerAPNsDeviceToken("0123456789abcdef0123456789abcdef")
        #expect(reg.serverAccepted && reg.registrationId != nil)

        // 6. Start token registration is idempotent on replay and rejects stale seq.
        let startRes = try await client.registerLiveActivityStartToken(
            APNsLiveActivityStartTokenRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bind1.bindingId,
                startTokenOpSeq: 1,
                pushToStartToken: String(repeating: "aa", count: 32)
            )
        )
        #expect(startRes.success && startRes.bindingTokenRevision == 1)
        let startReplay = try await client.registerLiveActivityStartToken(
            APNsLiveActivityStartTokenRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bind1.bindingId,
                startTokenOpSeq: 1,
                pushToStartToken: String(repeating: "aa", count: 32)
            )
        )
        #expect(startReplay.registrationId == startRes.registrationId)
        #expect(startReplay.bindingTokenRevision == 1)

        // 7. Claim -> update-token (primary activates, secondary duplicate gets shouldEnd=true).
        let claim = try await client.claimLiveActivity(
            APNsLiveActivityClaimRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bind1.bindingId
            )
        )
        #expect(claim.state == "start_pending")
        #expect(claim.startAttemptId == "000000000000")
        #expect(claim.privacyEpoch == 4)

        let updPrimary = try await client.registerLiveActivityUpdateToken(
            APNsLiveActivityUpdateTokenRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bind1.bindingId,
                activityId: "act-1",
                fleetInstanceId: claim.fleetInstanceId,
                startAttemptId: claim.startAttemptId,
                pushToken: String(repeating: "bb", count: 32),
                tokenOpSeq: 1
            )
        )
        #expect(!updPrimary.shouldEnd && updPrimary.state == "active")

        let updDup = try await client.registerLiveActivityUpdateToken(
            APNsLiveActivityUpdateTokenRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bind1.bindingId,
                activityId: "act-dup",
                fleetInstanceId: claim.fleetInstanceId,
                startAttemptId: claim.startAttemptId,
                pushToken: String(repeating: "cc", count: 32),
                tokenOpSeq: 1
            )
        )
        #expect(updDup.shouldEnd)

        // 8. Snapshot -> Reconcile flags stale non-authoritative activity IDs and caches idempotent response.
        let snap = try await client.fetchLiveActivitySnapshot(
            deviceId: deviceId,
            bindingId: bind1.bindingId,
            deviceSecret: deviceSecret
        )
        #expect(snap.fleetInstanceId == claim.fleetInstanceId)

        let reconcileReq = APNsLiveActivityReconcileRequest(
            deviceId: deviceId,
            deviceSecret: deviceSecret,
            bindingId: bind1.bindingId,
            reconciliationGen: 1,
            observedRowVersion: snap.rowVersion,
            observedBindingTokenRevision: snap.bindingTokenRevision,
            activeActivities: [
                .init(activityId: "act-1", fleetInstanceId: claim.fleetInstanceId),
                .init(activityId: "act-zombie", fleetInstanceId: "deadbeef00000000"),
            ]
        )
        let rec1 = try await client.reconcileLiveActivities(reconcileReq)
        #expect(rec1.shouldEndActivityIds == ["act-zombie"])
        let recReplay = try await client.reconcileLiveActivities(reconcileReq)
        #expect(recReplay == rec1)

        // 9. Device-scoped DELETE is idempotent on delete_op_id replay.
        let deleteOpId = UUID().uuidString.lowercased()
        let delReq = APNsLiveActivityDeleteTokenRequest.device(
            deviceId: deviceId,
            deviceSecret: deviceSecret,
            bindingId: bind1.bindingId,
            deleteOpId: deleteOpId,
            expectedBindingTokenRevision: rec1.bindingTokenRevision,
            reason: .signOut
        )
        let del1 = try await client.deleteLiveActivityToken(delReq)
        let delReplay = try await client.deleteLiveActivityToken(delReq)
        #expect(del1.success && del1 == delReplay)
    }

    @Test("POST /api/work-items/:id/notification-action enforces optimistic version and privacy authorization")
    func versionedNotificationActionContract() async throws {
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 0))
        let client = hub.makeAPIClient()

        let bind = try await client.bindAPNsDevice(
            APNsDeviceBindRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                accountHash: accountHash,
                bindingEpoch: 1
            )
        )
        _ = try await client.updateAPNsDevicePolicy(
            APNsDevicePolicyRequest(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bind.bindingId,
                policyRevision: 1,
                privacyMode: .full,
                badgeEnabled: true,
                timeSensitiveEnabled: true,
                liveActivityEnabled: true,
                supportsVersionedWorkItemActions: true
            )
        )

        let items = try await client.fetchWorkItems()
        let targetId = try #require(items.first?.id)
        hub.setDemoWorkItemVersion(id: targetId, version: 3)

        // Stale expected_version fails with 409 work_item_version_conflict.
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await client.actOnWorkItemFromNotification(
                id: targetId,
                request: WorkItemNotificationActionRequest(
                    action: .approve,
                    expectedVersion: 2,
                    deviceId: deviceId,
                    bindingId: bind.bindingId,
                    accountHash: accountHash,
                    approvalToken: "eyJ2IjoyfQ.sig"
                )
            )
        }

        // Global hide preview fails closed with 409 approval_privacy_revoked.
        hub.setDemoGlobalHidePreview(true)
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await client.actOnWorkItemFromNotification(
                id: targetId,
                request: WorkItemNotificationActionRequest(
                    action: .approve,
                    expectedVersion: 3,
                    deviceId: deviceId,
                    bindingId: bind.bindingId,
                    accountHash: accountHash,
                    approvalToken: "eyJ2IjoyfQ.sig"
                )
            )
        }

        // Valid version with full preview enabled succeeds and bumps version.
        hub.setDemoGlobalHidePreview(false)
        let ok = try await client.actOnWorkItemFromNotification(
            id: targetId,
            request: WorkItemNotificationActionRequest(
                action: .approve,
                expectedVersion: 3,
                deviceId: deviceId,
                bindingId: bind.bindingId,
                accountHash: accountHash,
                approvalToken: "eyJ2IjoyfQ.sig"
            )
        )
        #expect(ok.success)
        #expect(ok.item?.id == targetId)
    }
}
