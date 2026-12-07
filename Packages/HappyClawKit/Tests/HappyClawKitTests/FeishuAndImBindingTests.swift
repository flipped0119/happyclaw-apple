import Foundation
import Testing
@testable import HappyClawKit

private final class FeishuBindingURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest, HCJSON) -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
        }
        let body = (try? JSONDecoder().decode(HCJSON.self, from: data)) ?? .null
        let (status, text) = Self.handler?(request, body) ?? (500, "{}")
        let headers = ["Content-Type": "application/json"]
        if let url = request.url,
           let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Feishu Agent Registration, IM Bindings & Team Mode", .serialized)
struct FeishuAndImBindingTests {
    private func makeClient() -> HappyClawAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeishuBindingURLProtocol.self]
        return HappyClawAPIClient(
            baseURL: URL(string: "https://feishu.test.example")!,
            sessionToken: "cookie:happyclaw_session=test-token",
            session: URLSession(configuration: config)
        )
    }

    @Test("Feishu one-click QR registration lifecycle preserves qr_data_url across polls and handles 429")
    func feishuRegistrationLifecycle() async throws {
        defer { FeishuBindingURLProtocol.handler = nil }
        let api = makeClient()

        FeishuBindingURLProtocol.handler = { req, body in
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/api/channel-accounts/feishu/registrations"):
                #expect(body["brand"].string == "lark")
                #expect(body["name"].string == "国际版飞书助手")
                return (201, """
                {
                  "registration": {
                    "id": "reg-001",
                    "status": "pending",
                    "brand": "lark",
                    "user_code": "LARK-9821",
                    "verification_url": "https://open.larksuite.com/verify?code=LARK-9821",
                    "qr_data_url": "data:image/png;base64,iVBORw0KGgo=",
                    "expires_at": "2026-12-07T12:10:00Z",
                    "interval": 2
                  }
                }
                """)
            case ("GET", "/api/channel-accounts/feishu/registrations/reg-001"):
                // Backend intentionally omits qr_data_url on GET polls
                return (200, """
                {
                  "registration": {
                    "id": "reg-001",
                    "status": "success",
                    "brand": "lark",
                    "user_code": "LARK-9821",
                    "verification_url": "https://open.larksuite.com/verify?code=LARK-9821",
                    "account_id": "acc-lark-001",
                    "event_console_url": "https://open.larksuite.com/app/cli_abc/event"
                  },
                  "account": {
                    "id": "acc-lark-001",
                    "provider": "feishu",
                    "name": "国际版飞书助手",
                    "enabled": true,
                    "is_default": false,
                    "transport_status": "connected",
                    "auth_status": "configured",
                    "options": { "domain": "lark" }
                  }
                }
                """)
            case ("DELETE", "/api/channel-accounts/feishu/registrations/reg-001"):
                return (200, #"{"ok":true}"#)
            default:
                Issue.record("Unexpected request: \(req.httpMethod ?? "") \(req.url?.path ?? "")")
                return (404, "{}")
            }
        }

        let created = try await api.startFeishuAppRegistration(brand: .lark, name: "国际版飞书助手")
        #expect(created.id == "reg-001")
        #expect(created.status == .pending)
        #expect(created.brand == .lark)
        #expect(created.qrDataUrl == "data:image/png;base64,iVBORw0KGgo=")
        #expect(created.userCode == "LARK-9821")

        let poll = try await api.pollFeishuAppRegistration(id: "reg-001")
        let merged = created.mergingPolled(poll.registration)
        #expect(merged.status == .success)
        #expect(merged.qrDataUrl == "data:image/png;base64,iVBORw0KGgo=")
        #expect(merged.accountId == "acc-lark-001")
        #expect(merged.eventConsoleUrl == "https://open.larksuite.com/app/cli_abc/event")
        #expect(poll.account?.id == "acc-lark-001")
        #expect(poll.account?.feishuBrand == .lark)
        #expect(poll.account?.effectiveStatus == "connected")

        try await api.cancelFeishuAppRegistration(id: "reg-001")

        // Verify 429 too_many_registrations preserves status & code
        FeishuBindingURLProtocol.handler = { _, _ in
            (429, #"{"error":"Too many pending registrations","code":"too_many_registrations"}"#)
        }
        do {
            _ = try await api.startFeishuAppRegistration(brand: .feishu)
            Issue.record("Expected 429 error")
        } catch let error as HappyClawAPIError {
            guard case let .serverError(status, _, code) = error else {
                Issue.record("Expected serverError, got \(error)")
                return
            }
            #expect(status == 429)
            #expect(code == "too_many_registrations")
        }
    }

    @Test("ChannelAccount PATCH, detail fetch, disconnect/logout, and WS channel_account_status work cleanly")
    func channelAccountPatchAndWebSocketStatus() async throws {
        defer { FeishuBindingURLProtocol.handler = nil }
        let api = makeClient()

        FeishuBindingURLProtocol.handler = { req, body in
            switch (req.httpMethod, req.url?.path) {
            case ("PATCH", "/api/channel-accounts/acc-feishu"):
                #expect(body["name"].string == "产品飞书机器人")
                #expect(body["is_default"].bool == true)
                #expect(body.object["default_workspace_jid"] == .null)
                #expect(body["credentials"]["domain"].string == "lark")
                #expect(body["credentials"]["appSecret"].string == "sec-new")
                return (200, """
                {
                  "account": {
                    "id": "acc-feishu",
                    "provider": "feishu",
                    "name": "产品飞书机器人",
                    "enabled": true,
                    "is_default": true,
                    "default_workspace_jid": null,
                    "transport_status": "connected",
                    "options": { "domain": "lark" }
                  }
                }
                """)
            case ("POST", "/api/channel-accounts/acc-feishu/disconnect"):
                return (200, #"{"ok":true}"#)
            case ("POST", "/api/channel-accounts/acc-wechat/logout"):
                return (200, #"{"ok":true}"#)
            default:
                Issue.record("Unexpected request: \(req.httpMethod ?? "") \(req.url?.path ?? "")")
                return (404, "{}")
            }
        }

        let patch = ChannelAccountPatch(
            name: "产品飞书机器人",
            isDefault: true,
            defaultWorkspaceJid: .clear,
            credentials: ["domain": "lark", "appSecret": "sec-new"]
        )
        let updated = try await api.updateChannelAccount(id: "acc-feishu", patch: patch)
        #expect(updated.name == "产品飞书机器人")
        #expect(updated.isDefault == true)
        #expect(updated.defaultWorkspaceJid == nil)
        #expect(updated.feishuBrand == .lark)

        _ = try await api.channelAction(id: "acc-feishu", action: .disconnect)
        _ = try await api.channelAction(id: "acc-wechat", action: .logout)

        // Verify WebSocket channel_account_status frame parsing
        let wsText = """
        {
          "type": "channel_account_status",
          "accountId": "acc-feishu",
          "transportStatus": "error",
          "lastError": "feishu websocket handshake failed",
          "connectedAt": "2026-12-07T08:00:00Z"
        }
        """
        let event = HappyClawWebSocketClient.parseFrame(wsText)
        guard case let .channelAccountStatus(accountId, transportStatus, lastError, connectedAt) = event else {
            Issue.record("Expected .channelAccountStatus, got \(String(describing: event))")
            return
        }
        #expect(accountId == "acc-feishu")
        #expect(transportStatus == "error")
        #expect(lastError == "feishu websocket handshake failed")
        #expect(connectedAt == "2026-12-07T08:00:00Z")
    }

    @Test("IM groups decoding, policy mismatch detection, session bindability, and binding endpoints")
    func imGroupsPolicyAndBindings() async throws {
        defer { FeishuBindingURLProtocol.handler = nil }
        let api = makeClient()

        // SessionInfo linked_im_groups & bindability checks
        let sessionJSON = """
        {
          "id": "sess-normal",
          "name": "主会话",
          "source_kind": "manual",
          "linked_im_groups": [
            { "jid": "feishu:oc_001", "name": "研发群" }
          ]
        }
        """
        let normalSession = try JSONDecoder().decode(SessionInfo.self, from: Data(sessionJSON.utf8))
        #expect(normalSession.isImBindable == true)
        #expect(normalSession.linkedImGroups?.count == 1)
        #expect(normalSession.linkedImGroups?.first?.jid == "feishu:oc_001")

        for unbindableKind in ["team_router", "work_item", "automation", "native_thread", "feishu_thread"] {
            let s = SessionInfo(
                id: "s-\(unbindableKind)",
                name: "special",
                createdAt: "2026-12-07T00:00:00Z",
                sourceKind: unbindableKind
            )
            #expect(s.isImBindable == false, "Expected \(unbindableKind) to be unbindable")
        }

        // IM Groups decoding with backend wire keys channel_account_id / channel_account_name / bound_workspace_jid
        FeishuBindingURLProtocol.handler = { req, body in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/api/groups/web:main/im-groups"):
                return (200, """
                {
                  "imGroups": [
                    {
                      "jid": "feishu:oc_ordinary",
                      "name": "飞书研发普通群",
                      "channel_type": "feishu",
                      "channel_account_id": "acc-feishu",
                      "channel_account_name": "研发飞书助手",
                      "conversation_kind": "group",
                      "bound_session_id": "sess-normal",
                      "bound_workspace_jid": "web:main",
                      "bound_target_name": "主会话",
                      "activation_mode": "when_mentioned",
                      "audience_mode": "everyone",
                      "sender_allowlist_locked": true
                    },
                    {
                      "jid": "feishu:oc_topic_bad",
                      "name": "旧版错误绑定的话题群",
                      "channel_type": "feishu",
                      "conversation_kind": "topic",
                      "bound_session_id": "sess-legacy",
                      "bound_main_jid": "web:main",
                      "activation_mode": "auto"
                    }
                  ]
                }
                """)
            case ("POST", "/api/groups/web:main/im-groups/sync"):
                return (200, #"{"success":true,"discovered":3,"updated":1}"#)
            case ("PUT", "/api/groups/web:main/sessions/sess-normal/im-binding"):
                #expect(body["im_jid"].string == "feishu:oc_ordinary")
                #expect(body["reply_policy"].string == "source_only")
                if body["force"].bool != true {
                    return (409, #"{"error":"already bound","code":"binding_conflict"}"#)
                }
                return (200, #"{"ok":true}"#)
            case ("DELETE", "/api/groups/web:main/sessions/sess-normal/im-binding/feishu:oc_ordinary"):
                return (200, #"{"ok":true}"#)
            case ("PUT", "/api/groups/web:main/im-binding"):
                #expect(body["im_jid"].string == "feishu:oc_topic_bad")
                #expect(body["activation_mode"].string == "always")
                return (200, #"{"ok":true}"#)
            case ("PUT", "/api/config/user-im/bindings/feishu:oc_ordinary"):
                #expect(body["activation_mode"].string == "always")
                #expect(body["audience_mode"].string == "owner_only")
                return (200, #"{"ok":true}"#)
            case ("POST", "/api/config/user-im/bindings/feishu:oc_ordinary/reset-allowlist"):
                return (200, #"{"ok":true}"#)
            case ("DELETE", "/api/groups/feishu:oc_stale"):
                return (200, #"{"ok":true}"#)
            default:
                Issue.record("Unexpected request: \(req.httpMethod ?? "") \(req.url?.path ?? "")")
                return (404, "{}")
            }
        }

        let groups = try await api.fetchImGroups(workspaceJid: "web:main")
        #expect(groups.count == 2)
        let ordinary = groups[0]
        #expect(ordinary.accountId == "acc-feishu")
        #expect(ordinary.accountName == "研发飞书助手")
        #expect(ordinary.hasPolicyMismatch == false)
        #expect(ordinary.senderAllowlistLocked == true)
        #expect(ImBindingPolicy.supportsAudienceMode(ordinary) == true)
        #expect(ImBindingPolicy.canCarryTeamMode(ordinary) == true)
        #expect(ImBindingPolicy.availableActivationModes(for: ordinary) == [.auto, .always, .whenMentioned, .disabled])

        let badTopic = groups[1]
        #expect(badTopic.conversationKind == .topic)
        #expect(badTopic.bindingScope == .workspace)
        #expect(badTopic.hasPolicyMismatch == true)
        #expect(ImBindingPolicy.canCarryTeamMode(badTopic) == false)

        let sync = try await api.syncImGroups(workspaceJid: "web:main")
        #expect(sync.success == true)
        #expect(sync.discovered == 3)
        #expect(sync.updated == 1)

        // First bind without force -> 409 conflict
        do {
            try await api.bindSessionImGroup(workspaceJid: "web:main", sessionId: "sess-normal", imJid: "feishu:oc_ordinary", force: false)
            Issue.record("Expected 409 conflict")
        } catch let error as HappyClawAPIError {
            guard case let .serverError(status, _, _) = error else {
                Issue.record("Expected serverError")
                return
            }
            #expect(status == 409)
        }

        // Retry with force: true -> succeeds
        try await api.bindSessionImGroup(workspaceJid: "web:main", sessionId: "sess-normal", imJid: "feishu:oc_ordinary", force: true)
        try await api.unbindSessionImGroup(workspaceJid: "web:main", sessionId: "sess-normal", imJid: "feishu:oc_ordinary")
        try await api.bindWorkspaceImGroup(workspaceJid: "web:main", imJid: "feishu:oc_topic_bad", activationMode: .always)
        try await api.updateGlobalImBinding(imJid: "feishu:oc_ordinary", activationMode: .always, audienceMode: .ownerOnly)
        try await api.resetImSenderAllowlist(imJid: "feishu:oc_ordinary")
        try await api.deleteImGroupRecord(imJid: "feishu:oc_stale")
    }

    @Test("Team Mode GET/PUT omits version field and validates rule limits")
    func teamModeWireContractAndValidation() async throws {
        defer { FeishuBindingURLProtocol.handler = nil }
        let api = makeClient()

        // Validation checks
        var invalid = TeamSettings(enabled: true, rules: [TeamRule(id: "r1", name: "", instruction: "ok")])
        #expect(invalid.validationProblem != nil)
        invalid.rules = [TeamRule(id: "r1", name: String(repeating: "a", count: 61), instruction: "ok")]
        #expect(invalid.validationProblem != nil)
        invalid.rules = [TeamRule(id: "dup", name: "A", instruction: "1"), TeamRule(id: "dup", name: "B", instruction: "2")]
        #expect(invalid.validationProblem != nil)
        invalid.rules = (0..<21).map { TeamRule(id: "r-\($0)", name: "Rule \($0)", instruction: "Do work") }
        #expect(invalid.validationProblem != nil)

        let valid = TeamSettings(
            version: 1,
            enabled: true,
            admission: TeamAdmissionTable(
                listedUnaddressed: .inferred,
                unlistedAddressed: .explicit,
                unlistedUnaddressed: .ignore
            ),
            acceptMode: .auto,
            rules: [TeamRule(id: "rule-bug", name: "线上告警", instruction: "看到 P0 告警自动排查")]
        )
        #expect(valid.validationProblem == nil)

        FeishuBindingURLProtocol.handler = { req, body in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/api/workspaces/web:main/team-mounts"):
                return (200, """
                {
                  "mounts": [
                    {
                      "channelJid": "feishu:oc_ordinary",
                      "channelName": "飞书研发普通群",
                      "eligible": true,
                      "settings": {
                        "version": 1,
                        "enabled": false,
                        "admission": {
                          "listedUnaddressed": "ignore",
                          "unlistedAddressed": "ignore",
                          "unlistedUnaddressed": "ignore"
                        },
                        "acceptMode": "off",
                        "rules": []
                      }
                    }
                  ]
                }
                """)
            case ("PUT", "/api/workspaces/web:main/team-mounts/feishu:oc_ordinary"):
                // CRITICAL backend contract: version MUST NOT be sent in PUT settings body
                #expect(body["settings"].object["version"] == nil)
                #expect(body["settings"]["enabled"].bool == true)
                #expect(body["settings"]["acceptMode"].string == "auto")
                #expect(body["settings"]["admission"]["listedUnaddressed"].string == "inferred")
                #expect(body["settings"]["rules"].array.count == 1)
                return (200, """
                {
                  "mount": {
                    "channelJid": "feishu:oc_ordinary",
                    "channelName": "飞书研发普通群",
                    "eligible": true,
                    "routerAgentId": "router-1",
                    "settings": {
                      "version": 1,
                      "enabled": true,
                      "admission": {
                        "listedUnaddressed": "inferred",
                        "unlistedAddressed": "explicit",
                        "unlistedUnaddressed": "ignore"
                      },
                      "acceptMode": "auto",
                      "rules": [
                        { "id": "rule-bug", "name": "线上告警", "instruction": "看到 P0 告警自动排查", "enabled": true }
                      ]
                    }
                  }
                }
                """)
            default:
                Issue.record("Unexpected request: \(req.httpMethod ?? "") \(req.url?.path ?? "")")
                return (404, "{}")
            }
        }

        let mounts = try await api.fetchTeamMounts(workspaceJid: "web:main")
        #expect(mounts.count == 1)
        #expect(mounts[0].eligible == true)
        #expect(mounts[0].settings.enabled == false)

        let saved = try await api.saveTeamMountSettings(
            workspaceJid: "web:main",
            channelJid: "feishu:oc_ordinary",
            settings: valid
        )
        #expect(saved.settings.enabled == true)
        #expect(saved.settings.acceptMode == .auto)
        #expect(saved.routerAgentId == "router-1")
        #expect(saved.settings.rules.count == 1)
    }
}
