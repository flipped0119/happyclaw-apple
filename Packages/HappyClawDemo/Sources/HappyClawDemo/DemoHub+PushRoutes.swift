import Foundation
import HappyClawKit

struct DemoPushState {
    struct Device {
        var session: String
        var owner: Int
        var hash: String
        var epoch = 1
        var token: String?
        var hidden = true, badge = true, sensitive = true, live = true, actions = false
        var lease: Int64?
        var rev = 0, startSeq = 0, generation = 0, tokenSeq = 0
        var start: String?, activity: String?, push: String?

        mutating func changeToken(_ body: [String: Any]) -> Bool? {
            guard let seq = body["op_seq"] as? Int, seq > 0 else { return nil }
            let keys = Set(body.keys)
            if body["kind"] as? String == "start_token" {
                guard keys == ["device_id", "kind", "op_seq", "push_to_start_token"],
                      let value = body["push_to_start_token"] as? String else { return nil }
                guard seq > startSeq else { return false }
                startSeq = seq
                start = value.isEmpty ? nil : value
                return true
            }
            guard body["kind"] as? String == "activity",
                  keys.isSubset(of: ["device_id","kind","op_seq","activity_gen","activity_id","ended","push_token"]),
                  let gen = body["activity_gen"] as? Int, gen > 0,
                  let id = body["activity_id"] as? String, !id.isEmpty else { return nil }
            if body["ended"] as? Bool == true {
                guard body["push_token"] == nil else { return nil }
                guard generation == gen, activity == id else { return false }
                activity = nil
                push = nil
                tokenSeq = max(tokenSeq, seq)
            } else {
                guard let value = body["push_token"] as? String, !value.isEmpty else { return nil }
                guard gen > generation || (gen == generation && seq > tokenSeq && activity == id) else { return false }
                generation = gen
                tokenSeq = seq
                activity = id
                push = value
            }
            return true
        }
    }
    var devices: [String: Device] = [:]
    var globalHidePreview = false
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
        guard let url = request.url, let method = request.httpMethod else { return nil }
        let parts = url.pathComponents
        let action = parts.count == 5 && parts[2] == "work-items" && parts.last == "notification-action" && method == "POST"
        guard action || url.path.hasPrefix("/api/push/apns/") else { return nil }
        let body = decodeJSONBody(request.httpBody)
        let session = request.value(forHTTPHeaderField: "Authorization") ?? request.value(forHTTPHeaderField: "Cookie") ?? ""
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let id = body["device_id"] as? String ?? query?.first { $0.name == "device_id" }?.value ?? ""
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let expiry = now + 604_800_000
        let token = body["device_token"] as? String
        let owner = body["owner_epoch"] as? Int ?? 0
        let hash = body["account_hash"] as? String ?? ""
        func error(_ code: String, _ status: Int = 409) -> (Data, HTTPURLResponse) {
            jsonError(url, status: status, message: code, code: code)
        }
        return lock.withLock {
            if configuration.recordsRequests {
                state.recordedRequests.append(request)
                if state.recordedRequests.count > 256 { state.recordedRequests.removeFirst() }
            }
            let global = state.pushState.globalHidePreview
            let old = state.pushState.devices[id]
            var d = old ?? DemoPushState.Device(session: session, owner: owner, hash: hash)
            let matches = old != nil && d.session == session && !session.isEmpty
            let tag = APNsIdentityHashing.sha256PrefixHex(id + "\n" + session, byteCount: 8)
            func privacy() -> [String: Any] {
                ["session_tag": tag, "privacy_epoch": d.epoch, "hide_preview": d.hidden,
                 "full_preview_lease_until_ms": d.lease.map { $0 as Any } ?? NSNull()]
            }
            func save() { state.pushState.devices[id] = d }
            let devices = state.pushState.devices.values.filter { $0.session == session && $0.token != nil }
            switch (method, url.lastPathComponent) {
            case ("GET", "status"):
                return jsonOK(url, ["available": true, "mode": "direct", "hide_preview": global,
                    "global_hide_preview": global, "live_activity_supported": true, "protocol_version": 2,
                    "device_count": devices.count, "devices": devices.map { ["device_token_preview": String(($0.token ?? "").prefix(8))] }])
            case ("POST", "test"):
                return jsonOK(url, ["success": !devices.isEmpty, "attempted": devices.count, "delivered": devices.count, "removed": 0])
            case ("POST", "register"):
                guard !id.isEmpty, token?.isEmpty == false, owner > 0, hash.count == 16 else { return error("invalid_registration", 400) }
                if owner < d.owner { return error("stale_owner_epoch") }
                if owner == d.owner && old != nil && !matches { return error("device_session_mismatch") }
                if owner > d.owner { d = .init(session: session, owner: owner, hash: hash, epoch: d.epoch + 1) }
                d.token = token
                if !d.hidden && (d.lease ?? 0) > now { d.lease = expiry }
                save()
                var result = privacy()
                result["success"] = true
                result["configured"] = true
                result["mode"] = "direct"
                return jsonOK(url, result)
            case ("POST", "unregister"):
                guard !id.isEmpty || token != nil else { return error("missing_device", 400) }
                if matches {
                    d = .init(session: "", owner: d.owner, hash: "", epoch: d.epoch + 1)
                    save()
                } else if id.isEmpty, let key = state.pushState.devices.first(where: { $0.value.session == session && $0.value.token == token })?.key {
                    state.pushState.devices[key]?.token = nil
                }
                return jsonOK(url, ["success": true])
            case ("PUT", "prefs"):
                guard let rev = body["prefs_rev"] as? Int, rev > 0, !id.isEmpty else { return error("invalid_revision", 400) }
                guard matches || (old == nil && owner > 0 && hash.count == 16) else { return error("device_session_mismatch") }
                if body["owner_epoch"] != nil && owner < d.owner { return error("stale_owner_epoch") }
                let ignored = rev <= d.rev
                if !ignored {
                    d.rev = rev
                    if let hidden = body["hide_preview"] as? Bool {
                        if hidden && !d.hidden { d.epoch += 1 }
                        d.hidden = hidden
                        d.lease = hidden ? nil : expiry
                    }
                    d.badge = body["badge_enabled"] as? Bool ?? d.badge
                    d.sensitive = body["time_sensitive_enabled"] as? Bool ?? d.sensitive
                    d.actions = body["approval_actions_v3"] as? Bool ?? d.actions
                    d.live = body["live_activity_enabled"] as? Bool ?? d.live
                    if !d.live { d.activity = nil; d.push = nil }
                    save()
                }
                return jsonOK(url, privacy().merging(["ok": true, "ignored": ignored, "prefs_rev": d.rev,
                    "global_hide_preview": global, "badge_enabled": d.badge, "time_sensitive_enabled": d.sensitive,
                    "live_activity_enabled": d.live, "approval_actions_v3": d.actions]) { _, new in new })
            case ("POST", "live-activity"):
                guard matches else { return error("device_session_mismatch") }
                guard let applied = d.changeToken(body) else { return error("invalid_token", 400) }
                save()
                return jsonOK(url, ["ok": true, "ignored": !applied, "session_tag": tag, "privacy_epoch": d.epoch])
            case ("GET", "fleet"):
                let hidden = !matches || global || d.hidden || (d.lease ?? 0) <= now
                if !hidden { d.lease = expiry; save() }
                var result: [String: Any] = matches ? privacy() : ["full_preview_lease_until_ms": NSNull()]
                result["hide_preview"] = hidden
                result["fleet"] = ["v": 2, "redacted": hidden, "working": 1, "needsYou": 1, "rev": now,
                    "eventTs": now / 1000, "items": hidden ? [] : [["id":"demo", "kind":"working", "title":"Demo"]]]
                return jsonOK(url, result)
            default:
                guard action, let kind = body["action"] as? String, ["approve","stop"].contains(kind),
                      let version = body["expected_version"] as? Int, version > 0 else { return error("invalid_action", 400) }
                guard matches, d.hash == hash, d.actions, !global, !d.hidden, (d.lease ?? 0) > now else {
                    return error("approval_privacy_revoked")
                }
                return act(url, workItemId: parts[3], action: kind, expectedVersion: version)
            }
        }
    }

    private func act(_ url: URL, workItemId: String, action: String, expectedVersion: Int) -> (Data, HTTPURLResponse) {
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
        return encodableOK(url, WorkItemNotificationActionResponse(item: updated))
    }
}
