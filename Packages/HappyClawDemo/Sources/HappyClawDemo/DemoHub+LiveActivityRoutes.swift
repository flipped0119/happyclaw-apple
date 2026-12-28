import Foundation
import HappyClawCore
import HappyClawKit

/// Live Activity sub-routes (`/api/push/apns/live-activity/*`) split from `DemoHub+PushRoutes.swift`
/// to keep every source file comfortably below the 800-line architecture cap.
extension DemoHub {
    func handleDemoLAStartToken(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let deviceId = body["device_id"] as? String,
              let deviceSecret = body["device_secret"] as? String,
              let bindingId = body["binding_id"] as? String,
              let seq = body["start_token_op_seq"] as? Int, seq >= 1,
              let token = body["push_to_start_token"] as? String, !token.isEmpty else {
            return jsonError(url, status: 400, message: "start-token 参数不合法")
        }
        let payloadHash = APNsIdentityHashing.sha256PrefixHex("start|\(token)", byteCount: 16)

        return lock.withLock {
            guard var record = validatedBinding(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bindingId,
                in: state.pushState
            ) else {
                return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
            }
            if seq == record.startTokenOpSeq && payloadHash == record.startTokenPayloadHash,
               let regId = record.startTokenRegistrationId {
                return encodableOK(url, APNsLiveActivityStartTokenResponse(
                    success: true,
                    configured: true,
                    mode: "direct",
                    liveActivitySupported: true,
                    registrationId: regId,
                    tokenInvalidated: record.startToken == nil ? true : nil,
                    startTokenOpSeq: seq,
                    bindingTokenRevision: record.bindingTokenRevision
                ))
            }
            guard seq > record.startTokenOpSeq else {
                return jsonError(url, status: 409, message: "过期序号", code: "stale_token_op_seq")
            }
            let regId = UUID().uuidString.lowercased()
            record.startTokenOpSeq = seq
            record.startTokenPayloadHash = payloadHash
            record.startTokenRegistrationId = regId
            record.startToken = token
            record.bindingTokenRevision += 1
            state.pushState.bindingsByDeviceId[deviceId] = record
            return encodableOK(url, APNsLiveActivityStartTokenResponse(
                success: true,
                configured: true,
                mode: "direct",
                liveActivitySupported: true,
                registrationId: regId,
                tokenInvalidated: nil,
                startTokenOpSeq: seq,
                bindingTokenRevision: record.bindingTokenRevision
            ))
        }
    }

    func handleDemoLAClaim(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let deviceId = body["device_id"] as? String,
              let deviceSecret = body["device_secret"] as? String,
              let bindingId = body["binding_id"] as? String else {
            return jsonError(url, status: 400, message: "claim 参数不合法")
        }

        return lock.withLock {
            guard var record = validatedBinding(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bindingId,
                in: state.pushState
            ) else {
                return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
            }
            let instanceId = APNsIdentityHashing.sha256PrefixHex("demo-inst-\(UUID().uuidString)", byteCount: 8)
            let nowSec = Int64(Date().timeIntervalSince1970)
            record.laState = "start_pending"
            record.fleetInstanceId = instanceId
            record.createdPrivacyEpoch = record.privacyEpoch
            record.primaryActivityId = nil
            record.startAttemptId = "000000000000"
            record.rev = 1
            record.eventTs = max(nowSec, record.eventTs + 1)
            record.rowVersion += 1
            state.pushState.bindingsByDeviceId[deviceId] = record

            let contentState = demoFleetWireState(for: record, globalHidePreview: state.pushState.globalHidePreview)
            return encodableOK(url, APNsLiveActivityClaimResponse(
                fleetInstanceId: instanceId,
                bindingTag: record.bindingTag,
                privacyEpoch: record.privacyEpoch,
                startAttemptId: "000000000000",
                rev: record.rev,
                eventTs: record.eventTs,
                rowVersion: record.rowVersion,
                state: record.laState,
                contentState: contentState
            ))
        }
    }

    func handleDemoLAUpdateToken(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let deviceId = body["device_id"] as? String,
              let deviceSecret = body["device_secret"] as? String,
              let bindingId = body["binding_id"] as? String,
              let activityId = body["activity_id"] as? String, !activityId.isEmpty,
              let fleetInstanceId = body["fleet_instance_id"] as? String, !fleetInstanceId.isEmpty,
              let pushToken = body["push_token"] as? String, !pushToken.isEmpty,
              let seq = body["token_op_seq"] as? Int, seq >= 1 else {
            return jsonError(url, status: 400, message: "update-token 参数不合法")
        }
        let payloadHash = APNsIdentityHashing.sha256PrefixHex("upd|\(activityId)|\(fleetInstanceId)|\(pushToken)", byteCount: 16)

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
            let existingWM = record.tokenOpSeqByActivity[activityId]
            let isReplay = existingWM != nil && existingWM?.seq == seq && existingWM?.payloadHash == payloadHash
            if !isReplay {
                if let wm = existingWM, seq <= wm.seq {
                    return jsonError(url, status: 409, message: "过期序号", code: "stale_token_op_seq")
                }
                if existingWM?.deleted == true {
                    return jsonError(url, status: 409, message: "活动已终止", code: "activity_deleted")
                }
            }

            let isAuthoritativeInstance = record.fleetInstanceId == fleetInstanceId
            let isSecondaryDuplicate = isAuthoritativeInstance
                && record.primaryActivityId != nil
                && record.primaryActivityId != activityId
            let epochOrPolicyInvalid = (record.createdPrivacyEpoch ?? record.privacyEpoch) != record.privacyEpoch
                || !record.liveActivityEnabled
                || record.laState == "ending"
                || record.laState == "ended"
            let shouldEnd = !isAuthoritativeInstance || isSecondaryDuplicate || epochOrPolicyInvalid

            let regId: String
            if isReplay, let existingWM {
                regId = existingWM.registrationId
            } else {
                regId = UUID().uuidString.lowercased()
                record.tokenOpSeqByActivity[activityId] = (seq: seq, payloadHash: payloadHash, registrationId: regId, deleted: false)
                record.bindingTokenRevision += 1
                if isAuthoritativeInstance && !isSecondaryDuplicate {
                    record.activeTokenByActivity[activityId] = (token: pushToken, fleetInstanceId: fleetInstanceId, registrationId: regId)
                    if !shouldEnd {
                        record.primaryActivityId = activityId
                        if record.laState == "start_pending" {
                            record.laState = "active"
                            record.rev += 1
                            record.eventTs = max(Int64(Date().timeIntervalSince1970), record.eventTs + 1)
                            record.rowVersion += 1
                        }
                    } else if record.laState != "ending" && record.laState != "ended" {
                        record.laState = "ending"
                        record.rowVersion += 1
                    }
                }
                state.pushState.bindingsByDeviceId[deviceId] = record
            }

            return encodableOK(url, APNsLiveActivityUpdateTokenResponse(
                success: true,
                configured: true,
                mode: "direct",
                liveActivitySupported: true,
                registrationId: regId,
                tokenInvalidated: record.activeTokenByActivity[activityId] == nil ? true : nil,
                fleetInstanceId: record.fleetInstanceId ?? fleetInstanceId,
                createdPrivacyEpoch: record.createdPrivacyEpoch ?? record.privacyEpoch,
                rev: record.rev,
                eventTs: record.eventTs,
                rowVersion: record.rowVersion,
                bindingTokenRevision: record.bindingTokenRevision,
                state: record.laState,
                contentState: demoFleetWireState(for: record, globalHidePreview: globalHide),
                shouldEnd: shouldEnd
            ))
        }
    }

    func handleDemoLASnapshot(
        url: URL,
        query: [String: String],
        request: URLRequest
    ) -> (Data, HTTPURLResponse) {
        let deviceId = query["device_id"]
        let bindingId = query["binding_id"]
        let secret = request.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.deviceSecretHeader)
        return lock.withLock {
            guard let record = validatedBinding(
                deviceId: deviceId,
                deviceSecret: secret,
                bindingId: bindingId,
                in: state.pushState
            ) else {
                return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
            }
            return encodableOK(url, APNsLiveActivitySnapshotResponse(
                fleetInstanceId: record.fleetInstanceId,
                createdPrivacyEpoch: record.createdPrivacyEpoch,
                bindingTag: record.bindingTag,
                policyPrivacyEpoch: record.privacyEpoch,
                rev: record.rev,
                eventTs: record.eventTs,
                rowVersion: record.rowVersion,
                bindingTokenRevision: record.bindingTokenRevision,
                state: record.laState,
                contentState: demoFleetWireState(for: record, globalHidePreview: state.pushState.globalHidePreview)
            ))
        }
    }

    func handleDemoLAReconcile(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let deviceId = body["device_id"] as? String,
              let deviceSecret = body["device_secret"] as? String,
              let bindingId = body["binding_id"] as? String,
              let gen = body["reconciliation_gen"] as? Int, gen >= 1,
              let observedRowVersion = body["observed_row_version"] as? Int,
              let observedBindingTokenRev = body["observed_binding_token_revision"] as? Int,
              let rawActive = body["active_activities"] as? [[String: Any]] else {
            return jsonError(url, status: 400, message: "reconcile 参数不合法")
        }
        let active: [(activityId: String, fleetInstanceId: String)] = rawActive.compactMap { entry in
            guard let aid = entry["activity_id"] as? String,
                  let fid = entry["fleet_instance_id"] as? String else { return nil }
            return (aid, fid)
        }
        let payloadSignature = active.map { "\($0.activityId):\($0.fleetInstanceId)" }.sorted().joined(separator: ",")
        let payloadHash = APNsIdentityHashing.sha256PrefixHex(
            "\(observedRowVersion)|\(observedBindingTokenRev)|\(payloadSignature)",
            byteCount: 16
        )

        return lock.withLock {
            guard var record = validatedBinding(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bindingId,
                in: state.pushState
            ) else {
                return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
            }
            if gen == record.reconciliationGen,
               payloadHash == record.lastReconcilePayloadHash,
               let cached = record.lastReconcileResponse {
                return encodableOK(url, cached)
            }
            guard gen > record.reconciliationGen else {
                return jsonError(url, status: 409, message: "对账代际已过期", code: "stale_reconciliation_gen")
            }
            guard observedRowVersion == record.rowVersion,
                  observedBindingTokenRev == record.bindingTokenRevision else {
                return jsonError(url, status: 409, message: "边界已变更需重新对账", code: "reconcile_retry_required")
            }

            let activeIds = Set(active.map(\.activityId))
            var removed = 0
            for existingId in Array(record.activeTokenByActivity.keys) where !activeIds.contains(existingId) {
                record.activeTokenByActivity.removeValue(forKey: existingId)
                removed += 1
            }
            let shouldEndIds = active.compactMap { pair -> String? in
                let matchesInstance = pair.fleetInstanceId == record.fleetInstanceId
                let matchesPrimary = record.primaryActivityId == nil || record.primaryActivityId == pair.activityId
                return (matchesInstance && matchesPrimary && record.laState != "ending" && record.laState != "ended") ? nil : pair.activityId
            }
            if record.laState == "ending",
               let primary = record.primaryActivityId,
               !activeIds.contains(primary) {
                record.laState = "idle"
                record.fleetInstanceId = nil
                record.primaryActivityId = nil
                record.rowVersion += 1
            }
            if removed > 0 {
                record.bindingTokenRevision += 1
            }
            let response = APNsLiveActivityReconcileResponse(
                success: true,
                removed: removed,
                deferredPendingStart: record.laState == "start_pending",
                rowVersion: record.rowVersion,
                bindingTokenRevision: record.bindingTokenRevision,
                shouldEndActivityIds: shouldEndIds
            )
            record.reconciliationGen = gen
            record.lastReconcilePayloadHash = payloadHash
            record.lastReconcileResponse = response
            state.pushState.bindingsByDeviceId[deviceId] = record
            return encodableOK(url, response)
        }
    }

    func handleDemoLADeleteToken(url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let deviceId = body["device_id"] as? String,
              let deviceSecret = body["device_secret"] as? String,
              let bindingId = body["binding_id"] as? String,
              let scope = body["scope"] as? String else {
            return jsonError(url, status: 400, message: "delete token 参数不合法")
        }

        return lock.withLock {
            guard var record = validatedBinding(
                deviceId: deviceId,
                deviceSecret: deviceSecret,
                bindingId: bindingId,
                in: state.pushState
            ) else {
                return jsonError(url, status: 409, message: "设备绑定不匹配", code: "binding_mismatch")
            }

            switch scope {
            case "activity":
                let reason = body["reason"] as? String
                if reason == "claim_aborted" {
                    guard let expectedRow = body["expected_row_version"] as? Int,
                          expectedRow == record.rowVersion else {
                        return jsonError(url, status: 409, message: "行版本冲突", code: "row_version_conflict")
                    }
                    record.laState = "idle"
                    record.fleetInstanceId = nil
                    record.primaryActivityId = nil
                    record.rowVersion += 1
                    state.pushState.bindingsByDeviceId[deviceId] = record
                    return encodableOK(url, APNsLiveActivityDeleteTokenResponse(
                        success: true,
                        removed: 0,
                        bindingTokenRevision: record.bindingTokenRevision
                    ))
                }
                guard let activityId = body["activity_id"] as? String,
                      let seq = body["token_op_seq"] as? Int else {
                    return jsonError(url, status: 400, message: "缺少 activity_id / token_op_seq")
                }
                let removed = record.activeTokenByActivity.removeValue(forKey: activityId) == nil ? 0 : 1
                let prevReg = record.tokenOpSeqByActivity[activityId]?.registrationId ?? ""
                record.tokenOpSeqByActivity[activityId] = (seq: seq, payloadHash: "del", registrationId: prevReg, deleted: true)
                if record.primaryActivityId == activityId {
                    record.laState = "idle"
                    record.fleetInstanceId = nil
                    record.primaryActivityId = nil
                    record.rowVersion += 1
                }
                record.bindingTokenRevision += 1
                state.pushState.bindingsByDeviceId[deviceId] = record
                return encodableOK(url, APNsLiveActivityDeleteTokenResponse(
                    success: true,
                    removed: removed,
                    bindingTokenRevision: record.bindingTokenRevision
                ))

            case "token":
                guard let tokenKind = body["token_kind"] as? String,
                      let registrationId = body["registration_id"] as? String else {
                    return jsonError(url, status: 400, message: "缺少 token_kind / registration_id")
                }
                var removed = 0
                if tokenKind == "push_to_start", record.startTokenRegistrationId == registrationId, record.startToken != nil {
                    record.startToken = nil
                    removed = 1
                } else if tokenKind == "push_to_update",
                          let match = record.activeTokenByActivity.first(where: { $0.value.registrationId == registrationId }) {
                    record.activeTokenByActivity.removeValue(forKey: match.key)
                    removed = 1
                }
                record.bindingTokenRevision += 1
                state.pushState.bindingsByDeviceId[deviceId] = record
                return encodableOK(url, APNsLiveActivityDeleteTokenResponse(
                    success: true,
                    removed: removed,
                    bindingTokenRevision: record.bindingTokenRevision
                ))

            case "device":
                guard let deleteOpId = body["delete_op_id"] as? String, !deleteOpId.isEmpty,
                      let expectedRev = body["expected_binding_token_revision"] as? Int else {
                    return jsonError(url, status: 400, message: "缺少 delete_op_id / expected_binding_token_revision")
                }
                if record.lastDeviceDeleteOpId == deleteOpId, let cached = record.lastDeviceDeleteResponse {
                    return encodableOK(url, cached)
                }
                guard expectedRev == record.bindingTokenRevision else {
                    return jsonError(url, status: 409, message: "令牌版本冲突", code: "binding_token_revision_conflict")
                }
                let removed = record.activeTokenByActivity.count + (record.startToken == nil ? 0 : 1)
                record.startToken = nil
                record.activeTokenByActivity.removeAll()
                record.laState = "idle"
                record.fleetInstanceId = nil
                record.primaryActivityId = nil
                record.bindingTokenRevision += 1
                let response = APNsLiveActivityDeleteTokenResponse(
                    success: true,
                    removed: removed,
                    bindingTokenRevision: record.bindingTokenRevision
                )
                record.lastDeviceDeleteOpId = deleteOpId
                record.lastDeviceDeleteResponse = response
                state.pushState.bindingsByDeviceId[deviceId] = record
                return encodableOK(url, response)

            default:
                return jsonError(url, status: 400, message: "未知 delete scope")
            }
        }
    }
}
