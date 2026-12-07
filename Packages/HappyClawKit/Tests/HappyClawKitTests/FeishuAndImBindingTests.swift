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
        #expect(lastError == .set("feishu websocket handshake failed"))
        #expect(connectedAt == "2026-12-07T08:00:00Z")

        // Omitted lastError must decode as .unchanged and preserve existing lastError on ChannelAccountItem
        let wsOmittedError = """
        {
          "type": "channel_account_status",
          "accountId": "acc-feishu",
          "transportStatus": "reconnecting"
        }
        """
        guard case let .channelAccountStatus(_, reconnectingStatus, omittedError, _) = HappyClawWebSocketClient.parseFrame(wsOmittedError) else {
            Issue.record("Expected .channelAccountStatus for omitted lastError")
            return
        }
        #expect(reconnectingStatus == "reconnecting")
        #expect(omittedError == .unchanged)

        // Explicit null or empty string lastError must decode as .clear
        let wsNullError = """
        {
          "type": "channel_account_status",
          "accountId": "acc-feishu",
          "transportStatus": "connected",
          "lastError": null
        }
        """
        guard case let .channelAccountStatus(_, _, clearedNullError, _) = HappyClawWebSocketClient.parseFrame(wsNullError) else {
            Issue.record("Expected .channelAccountStatus for null lastError")
            return
        }
        #expect(clearedNullError == .clear)

        let wsEmptyError = """
        {
          "type": "channel_account_status",
          "accountId": "acc-feishu",
          "transportStatus": "connected",
          "last_error": "   "
        }
        """
        guard case let .channelAccountStatus(_, _, clearedEmptyError, _) = HappyClawWebSocketClient.parseFrame(wsEmptyError) else {
            Issue.record("Expected .channelAccountStatus for blank last_error")
            return
        }
        #expect(clearedEmptyError == .clear)

        let withErr = updated.withTransportStatus("error", lastError: .set("ws dropped"), connectedAt: nil)
        #expect(withErr.lastError == "ws dropped")
        let preservedErr = withErr.withTransportStatus("reconnecting", lastError: .unchanged, connectedAt: nil)
        #expect(preservedErr.lastError == "ws dropped")
        let clearedErr = preservedErr.withTransportStatus("connected", lastError: .clear, connectedAt: "2026-12-07T08:05:00Z")
        #expect(clearedErr.lastError == nil)
        #expect(clearedErr.connectedAt == "2026-12-07T08:05:00Z")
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

    @Test("Fail-closed conversation_kind unknown preserves unknown even when is_thread_capable is true")
    func failClosedUnknownConversationKindAndLegacyFallback() throws {
        // Explicit backend "unknown" with legacy is_thread_capable=true MUST stay .unknown (fail-closed)
        let unknownUnboundJSON = """
        {
          "jid": "feishu:oc_opaque_1",
          "name": "待同步飞书会话",
          "channel_type": "feishu",
          "conversation_kind": "unknown",
          "is_thread_capable": true
        }
        """
        let unknownUnbound = try JSONDecoder().decode(AvailableImGroup.self, from: Data(unknownUnboundJSON.utf8))
        #expect(unknownUnbound.conversationKind == .unknown)
        #expect(unknownUnbound.bindingScope == nil)
        #expect(unknownUnbound.isBindable == false)
        #expect(unknownUnbound.hasPolicyMismatch == false)
        #expect(ImBindingPolicy.supportsAudienceMode(unknownUnbound) == false)
        #expect(ImBindingPolicy.canCarryTeamMode(unknownUnbound) == false)
        #expect(ImBindingPolicy.isFeishuP2p(unknownUnbound) == false)

        // Legacy-bound chat whose conversation_kind is unknown must flag hasPolicyMismatch == true
        let unknownBoundJSON = """
        {
          "jid": "feishu:oc_opaque_bound",
          "name": "历史绑定待确认",
          "channel_type": "feishu",
          "conversation_kind": "unknown",
          "is_thread_capable": true,
          "bound_session_id": "sess-1",
          "bound_workspace_jid": "web:main"
        }
        """
        let unknownBound = try JSONDecoder().decode(AvailableImGroup.self, from: Data(unknownBoundJSON.utf8))
        #expect(unknownBound.conversationKind == .unknown)
        #expect(unknownBound.bindingScope == nil)
        #expect(unknownBound.isBindable == false)
        #expect(unknownBound.hasPolicyMismatch == true)

        // Legacy server omitting conversation_kind: Feishu MUST NOT use is_thread_capable to infer .topic
        let legacyFeishuOpaqueJSON = """
        {
          "jid": "feishu:oc_legacy_p2p",
          "name": "旧服务端飞书私聊",
          "channel_type": "feishu",
          "is_thread_capable": true
        }
        """
        let legacyFeishuOpaque = try JSONDecoder().decode(AvailableImGroup.self, from: Data(legacyFeishuOpaqueJSON.utf8))
        #expect(legacyFeishuOpaque.conversationKind == .unknown)
        #expect(legacyFeishuOpaque.bindingScope == nil)

        // Legacy fallback matrix aligned with backend src/channel-conversation-kind.ts
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_1", chatMode: "p2p", isThreadCapable: true) == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_2", chatMode: "group", isThreadCapable: true) == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_3", chatMode: "topic") == .topic)
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_4", groupMessageType: "thread") == .topic)
        #expect(ImBindingPolicy.inferConversationKind(jid: "feishu:oc_5", isThreadCapable: true) == .unknown)
        #expect(ImBindingPolicy.inferConversationKind(jid: "telegram:12345") == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "telegram:-100123", isThreadCapable: false) == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "telegram:-100123", isThreadCapable: true) == .topic)
        #expect(ImBindingPolicy.inferConversationKind(jid: "qq:c2c:u1") == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "qq:group:g1") == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "whatsapp:123@s.whatsapp.net") == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "whatsapp:123@g.us") == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "discord:dm:1") == .direct)
        #expect(ImBindingPolicy.inferConversationKind(jid: "discord:guild_ch") == .group)
        #expect(ImBindingPolicy.inferConversationKind(jid: "wechat:wxid_1") == .direct)

        // Ordinary group erroneously carrying routing_mode=thread_map must be flagged mismatched
        let ordinaryThreadMap = AvailableImGroup(
            jid: "feishu:oc_group_tm",
            name: "错误路由普通群",
            channelType: "feishu",
            conversationKind: .group,
            boundSessionId: "sess-1",
            boundWorkspaceJid: "web:main",
            routingMode: "thread_map"
        )
        #expect(ordinaryThreadMap.hasPolicyMismatch == true)
    }

    @Test("UTF-16 length validation matches backend JS/zod limits with surrogate-pair emoji")
    func utf16EmojiValidationLimits() {
        // Channel account name: max 80 UTF-16 code units (40 surrogate-pair emoji = 80, 41 = 82)
        #expect(ChannelAccountValidation.nameProblem("   ", required: false) == nil)
        #expect(ChannelAccountValidation.nameProblem("   ", required: true) != nil)
        #expect(ChannelAccountValidation.nameProblem(String(repeating: "😀", count: 40), required: true) == nil)
        #expect(ChannelAccountValidation.nameProblem(String(repeating: "😀", count: 41), required: true) != nil)
        #expect(ChannelAccountValidation.nameProblem(String(repeating: "😀", count: 41), required: false) != nil)

        // Team rule name: max 60 UTF-16 code units (30 emoji = 60, 31 emoji = 62)
        let okEmojiRule = TeamSettings(
            enabled: true,
            rules: [TeamRule(id: "rule-1", name: String(repeating: "😀", count: 30), instruction: String(repeating: "😀", count: 1000))]
        )
        #expect(okEmojiRule.validationProblem == nil)

        let overNameRule = TeamSettings(
            enabled: true,
            rules: [TeamRule(id: "rule-1", name: String(repeating: "😀", count: 31), instruction: "ok")]
        )
        #expect(overNameRule.validationProblem != nil)

        let overInstructionRule = TeamSettings(
            enabled: true,
            rules: [TeamRule(id: "rule-1", name: "ok", instruction: String(repeating: "😀", count: 1001))]
        )
        #expect(overInstructionRule.validationProblem != nil)

        let overIdRule = TeamSettings(
            enabled: true,
            rules: [TeamRule(id: String(repeating: "x", count: 65), name: "ok", instruction: "ok")]
        )
        #expect(overIdRule.validationProblem != nil)

        // Raw (untrimmed) rule.id over 64 UTF-16 code units must fail validation, and raw id must be preserved on wire
        let paddedIdRule = TeamSettings(
            enabled: true,
            rules: [TeamRule(id: " " + String(repeating: "x", count: 64), name: "ok", instruction: "ok")]
        )
        #expect(paddedIdRule.validationProblem != nil)
        let distinctRawIds = TeamSettings(
            enabled: true,
            rules: [
                TeamRule(id: "r-1", name: "Rule A", instruction: "A"),
                TeamRule(id: " r-1 ", name: "Rule B", instruction: "B"),
            ]
        )
        #expect(distinctRawIds.validationProblem == nil)
        let encodedRules = distinctRawIds.toPutBody()["settings"]["rules"].array
        #expect(encodedRules.count == 2)
        #expect(encodedRules.count > 1 && encodedRules[1]["id"].string == " r-1 ")
    }

    @Test("deleteImGroupRecord rejects web: and malformed JIDs before issuing HTTP requests")
    func deleteImGroupRecordRejectsWorkspaceAndMalformedJids() async throws {
        defer { FeishuBindingURLProtocol.handler = nil }
        let api = makeClient()
        FeishuBindingURLProtocol.handler = { req, _ in
            Issue.record("Unexpected HTTP call for invalid JID: \(req.httpMethod ?? "") \(req.url?.path ?? "")")
            return (500, "{}")
        }

        for invalidJid in ["", "   ", "web:main", "WEB:home", "feishu:", ":oc_1", "no-colon"] {
            #expect(ImBindingPolicy.validateDeletableImJid(invalidJid) != nil)
            do {
                try await api.deleteImGroupRecord(imJid: invalidJid)
                Issue.record("Expected validationFailed for '\(invalidJid)'")
            } catch let error as HappyClawAPIError {
                guard case .validationFailed = error else {
                    Issue.record("Expected .validationFailed for '\(invalidJid)', got \(error)")
                    return
                }
            }
        }
        #expect(ImBindingPolicy.validateDeletableImJid("feishu:oc_valid") == nil)
    }

    @Test("TeamModeFormPolicy blocks editing on load failure and allows disabling ineligible enabled mounts")
    func teamModeFormPolicyMatrix() {
        let validDisabled = TeamSettings(enabled: false)
        let validEnabled = TeamSettings(enabled: true)
        let invalidEnabled = TeamSettings(enabled: true, rules: [TeamRule(id: "r1", name: "", instruction: "bad")])

        // Load failure or missing mount -> locked
        #expect(TeamModeFormPolicy.canToggleEnabled(mount: nil, loadFailed: true, draftEnabled: false) == false)
        #expect(TeamModeFormPolicy.canSave(mount: nil, loadFailed: true, isLoading: false, isSaving: false, draft: validDisabled) == false)

        // Ineligible + originally disabled -> cannot toggle ON or save
        let ineligibleOff = TeamMountView(channelJid: "feishu:oc_1", channelName: "群", eligible: false, ineligibleReason: "not bound", settings: validDisabled)
        #expect(TeamModeFormPolicy.canToggleEnabled(mount: ineligibleOff, loadFailed: false, draftEnabled: false) == false)
        #expect(TeamModeFormPolicy.canSave(mount: ineligibleOff, loadFailed: false, isLoading: false, isSaving: false, draft: validDisabled) == false)

        // Ineligible + originally enabled -> toggle stays interactive so user can disable (or undo before save),
        // while canSave strictly blocks saving ON and allows saving once switched OFF.
        let ineligibleOn = TeamMountView(channelJid: "feishu:oc_2", channelName: "群", eligible: false, ineligibleReason: "owner changed", settings: validEnabled)
        #expect(TeamModeFormPolicy.canToggleEnabled(mount: ineligibleOn, loadFailed: false, draftEnabled: true) == true)
        #expect(TeamModeFormPolicy.canToggleEnabled(mount: ineligibleOn, loadFailed: false, draftEnabled: false) == true)
        #expect(TeamModeFormPolicy.canSave(mount: ineligibleOn, loadFailed: false, isLoading: false, isSaving: false, draft: validEnabled) == false)
        #expect(TeamModeFormPolicy.canSave(mount: ineligibleOn, loadFailed: false, isLoading: false, isSaving: false, draft: validDisabled) == true)

        // Eligible mount -> can toggle and save iff draft validates and not loading/saving
        let eligible = TeamMountView(channelJid: "feishu:oc_3", channelName: "群", eligible: true, settings: validDisabled)
        #expect(TeamModeFormPolicy.canToggleEnabled(mount: eligible, loadFailed: false, draftEnabled: false) == true)
        #expect(TeamModeFormPolicy.canSave(mount: eligible, loadFailed: false, isLoading: false, isSaving: false, draft: validEnabled) == true)
        #expect(TeamModeFormPolicy.canSave(mount: eligible, loadFailed: false, isLoading: false, isSaving: false, draft: invalidEnabled) == false)
        #expect(TeamModeFormPolicy.canSave(mount: eligible, loadFailed: true, isLoading: false, isSaving: false, draft: validEnabled) == false)
        #expect(TeamModeFormPolicy.canSave(mount: eligible, loadFailed: false, isLoading: true, isSaving: false, draft: validEnabled) == false)
        #expect(TeamModeFormPolicy.canSave(mount: eligible, loadFailed: false, isLoading: false, isSaving: true, draft: validEnabled) == false)
    }
}
