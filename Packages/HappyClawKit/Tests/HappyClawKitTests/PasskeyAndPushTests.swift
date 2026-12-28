import Foundation
import Testing
@testable import HappyClawKit

@Suite("Passkey, Workflow & APNs")
struct PasskeyAndPushTests {
    @Test("Base64URL codec round-trips arbitrary binary payloads")
    func base64URLRoundTrip() throws {
        let sample = Data([0xFB, 0xFF, 0x00, 0x1A, 0x7E, 0x8F, 0xFE])
        let encoded = Base64URLCodec.encode(sample)
        #expect(!encoded.contains("+"))
        #expect(!encoded.contains("/"))
        #expect(!encoded.contains("="))
        let decoded = try #require(Base64URLCodec.decode(encoded))
        #expect(decoded == sample)
    }

    @Test("Passkey login options and verification exchange signed Bearer token")
    func passkeyLoginEndpoints() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let transport = StubHTTPTransport { req in
            switch req.url?.path {
            case "/api/auth/passkey/login/options":
                #expect(req.value(forHTTPHeaderField: "Origin") == "https://claw.example.com")
                return StubHTTPTransport.response(
                    for: req,
                    body: #"{"challenge":"AQIDBAUG","rpId":"claw.example.com","timeout":60000}"#
                )
            case "/api/auth/passkey/login":
                #expect(req.value(forHTTPHeaderField: "X-HappyClaw-Client") == "ios")
                return StubHTTPTransport.response(
                    for: req,
                    body: """
                    {
                      "success": true,
                      "session_token": "pk_tok.sig",
                      "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" }
                    }
                    """
                )
            default:
                return StubHTTPTransport.response(for: req, status: 404, body: "{}")
            }
        }
        let client = HappyClawAPIClient(baseURL: baseURL, transport: transport)

        let options = try await client.passkeyLoginOptions()
        #expect(options.challenge == "AQIDBAUG")
        #expect(options.rpId == "claw.example.com")

        let assertion = PasskeyAssertionPayload(
            id: "cred1",
            rawId: "cred1",
            response: .init(clientDataJSON: "e30", authenticatorData: "AA", signature: "BB", userHandle: "dTE")
        )
        let (user, token) = try await client.verifyPasskeyLogin(assertion: assertion)
        #expect(user.username == "alice")
        #expect(token == "pk_tok.sig")
    }

    @Test("APNs registration degrades gracefully when server returns 404")
    func apnsRegistrationHandlesLegacyServer() async {
        let baseURL = URL(string: "https://claw.example.com")!
        let transport = StubHTTPTransport { req in
            StubHTTPTransport.response(for: req, status: 404, body: #"{"error":"Not Found"}"#)
        }
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", transport: transport)
        await client.setAPNsRegistrationMode(.legacyConfirmed)

        let result404 = await client.registerAPNsDeviceToken("deadbeef12345678")
        #expect(result404.serverAccepted == false)

        transport.handler = { req in
            StubHTTPTransport.response(for: req, status: 200, body: #"{"success":true}"#)
        }
        let resultOK = await client.registerAPNsDeviceToken("deadbeef12345678")
        #expect(resultOK.serverAccepted == true)
        #expect(resultOK.serverConfigured == nil)

        transport.handler = { req in
            StubHTTPTransport.response(for: req, status: 200, body: #"{"success":true,"configured":false,"mode":"unconfigured"}"#)
        }
        let resultUnconfigured = await client.registerAPNsDeviceToken("deadbeef12345678")
        #expect(resultUnconfigured.serverAccepted == true)
        #expect(resultUnconfigured.serverConfigured == false)
        #expect(resultUnconfigured.mode == "unconfigured")
        #expect(resultUnconfigured.message.contains("尚未配置"))

        transport.handler = { req in
            StubHTTPTransport.response(for: req, status: 503, body: #"{"error":"APNs is not configured on this server"}"#)
        }
        let test503 = await client.sendTestAPNsPush()
        #expect(test503.delivered == false)
        #expect(test503.message.contains("尚未配置"))

        transport.handler = { req in
            StubHTTPTransport.response(for: req, status: 200, body: #"{"success":true,"attempted":1,"delivered":1,"removed":0}"#)
        }
        let testOK = await client.sendTestAPNsPush()
        #expect(testOK.delivered == true)
        #expect(testOK.deliveredCount == 1)
    }

    @Test("APNs status bypasses caches and decodes privacy and delivery history")
    func apnsStatus() async throws {
        let url = try #require(URL(string: "https://claw.example.com"))
        let transport = StubHTTPTransport { req in
            #expect(req.httpMethod == "GET")
            #expect(req.url?.path == "/api/push/apns/status")
            #expect(req.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
            return StubHTTPTransport.response(for: req, body: """
                {"available":true,"mode":"relay","hide_preview":true,"device_count":2,"devices":[
                  {"device_token_preview":"ab…cd","bundle_id":"example","environment":"sandbox",
                   "platform":"ipados","created_at":"2026-12-01T00:00:00Z","last_success_at":"2026-12-03T00:00:00Z"}
                ]}
                """)
        }
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: transport)
        let response = try await client.getAPNsStatus()
        let status = try #require(response)
        #expect(status.available && status.hidePreview)
        #expect(status.mode == "relay")
        #expect(status.deviceCount == 2)
        let device = try #require(status.devices.first)
        #expect(device.id == "ab…cd|example|ipados|sandbox")
        #expect(device.environment == "sandbox")
        #expect(device.createdAt == "2026-12-01T00:00:00Z")
        #expect(device.lastSuccessAt == "2026-12-03T00:00:00Z")
        let encoded = try JSONEncoder().encode(status)
        #expect(try JSONDecoder().decode(APNsServerStatus.self, from: encoded) == status)
    }

    @Test("APNs status defaults and partial device lists")
    func apnsStatusDefaults() throws {
        let decoder = JSONDecoder()
        let empty = try decoder.decode(APNsServerStatus.self, from: Data("{}".utf8))
        #expect(empty == APNsServerStatus(available: false))
        #expect(!empty.hidePreview && empty.devices.isEmpty)
        let data = Data(#"{"available":true,"hidePreview":false,"devices":[null,{},{"deviceTokenPreview":"ok"}]}"#.utf8)
        let partial = try decoder.decode(APNsServerStatus.self, from: data)
        #expect(partial.deviceCount == 1)
        #expect(partial.devices.map(\.deviceTokenPreview) == ["ok"])
        #expect(throws: DecodingError.self) {
            try decoder.decode(APNsRegisteredDevice.self, from: Data("{}".utf8))
        }
        #expect(partial.reportsPreviewPolicy)
    }

    @Test("APNs environments distinguish otherwise identical token previews")
    func deviceIdentity() {
        let sandbox = APNsRegisteredDevice(deviceTokenPreview: "abc", bundleId: "app", environment: "sandbox")
        let production = APNsRegisteredDevice(deviceTokenPreview: "abc", bundleId: "app", environment: "production")
        #expect(sandbox.id != production.id)
    }

    @Test("APNs registration honors explicit rejection and camelCase metadata", arguments: [true, false])
    func registrationOutcome(accepted: Bool) async throws {
        let url = try #require(URL(string: "https://claw.example.com"))
        let transport = StubHTTPTransport { request in
            StubHTTPTransport.response(for: request, body: """
                {"success":\(accepted),"configured":true,"mode":"relay","hidePreview":false,"replacedPreviousAccount":true}
                """)
        }
        let client = HappyClawAPIClient(baseURL: url, transport: transport)
        await client.setAPNsRegistrationMode(.legacyConfirmed)
        let result = await client.registerAPNsDeviceToken("abc")
        #expect(result.serverAccepted == accepted)
        #expect(result.serverConfigured == true)
        #expect(result.mode == "relay")
        #expect(result.hidePreview == false)
        #expect(result.replacedPreviousAccount == true)
        #expect(result.message.contains("已从旧账号改绑") == accepted)
        if !accepted { #expect(result.message.contains("拒绝")) }
    }

    @Test("Only missing status routes degrade silently", arguments: [404, 405, 401, 500])
    func apnsMissingStatus(code: Int) async throws {
        let url = try #require(URL(string: "https://claw.example.com"))
        let transport = StubHTTPTransport { StubHTTPTransport.response(for: $0, status: code, body: "{}") }
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: transport)
        if code == 404 || code == 405 {
            let status = try await client.getAPNsStatus()
            #expect(status == nil)
        } else {
            await #expect(throws: HappyClawAPIError.self) { try await client.getAPNsStatus() }
        }
    }

    @Test("APNs v2 registers the actual platform and reports account transfers", arguments: ["ipados", "macos"])
    func apnsRegistrationV2(platform: String) async throws {
        let url = try #require(URL(string: "https://claw.example.com"))
        let transport = StubHTTPTransport { req in
            #expect(req.httpMethod == "POST")
            #expect(req.url?.path == "/api/push/apns/register")
            let data = try #require(req.httpBody)
            let body = try JSONDecoder().decode([String: String].self, from: data)
            #expect(body["platform"] == platform)
            #expect(body["device_token"] == "deadbeef")
            return StubHTTPTransport.response(
                for: req, body: #"{"configured":true,"mode":"relay","hide_preview":true,"replaced_previous_account":true}"#
            )
        }
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: transport)
        await client.setAPNsRegistrationMode(.legacyConfirmed)
        let result = await client.registerAPNsDeviceToken("deadbeef", platform: platform)
        #expect(result.serverAccepted && result.serverConfigured == true)
        #expect(result.hidePreview == true)
        #expect(result.replacedPreviousAccount == true)
        #expect(result.message.contains("已从旧账号改绑至当前账号"))
    }

    @Test("ChatMessage decodes workflow_runs snapshots for subagent UI")
    func decodesWorkflowRunsOnChatMessage() throws {
        let json = """
        {
          "id": "m-wf",
          "chat_jid": "web:main#agent:s1",
          "sender": "assistant",
          "sender_name": "HappyClaw",
          "content": "完成审查",
          "timestamp": "2026-12-06T00:00:00Z",
          "is_from_me": true,
          "workflow_runs": [
            {
              "taskId": "wf-1",
              "workflowName": "review-changes",
              "summary": "2/2 子代理完成",
              "status": "completed",
              "agentCount": 2,
              "phases": [{ "index": 0, "title": "Review" }],
              "agents": [{ "index": 0, "label": "review:security", "state": "done", "toolCalls": 5, "tokens": 1800 }]
            }
          ]
        }
        """
        let msg = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        #expect(msg.workflowRuns?.count == 1)
        #expect(msg.workflowRuns?.first?.workflowName == "review-changes")
        #expect(msg.workflowRuns?.first?.agents.first?.toolCalls == 5)
    }

    @Test("APNs registration in .unresolved mode makes zero network requests and flushes on mode resolution")
    func apnsUnresolvedModeZeroNetworkRequestsAndFlush() async throws {
        let url = try #require(URL(string: "https://claw.example.com"))
        let captured = LockedBox<[URLRequest]>([])
        let transport = StubHTTPTransport { req in
            captured.withLock { $0.append(req) }
            return StubHTTPTransport.response(
                for: req,
                body: #"{"success":true,"configured":true,"mode":"direct","registration_id":"reg-uuid-1"}"#
            )
        }
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: transport)

        // Default mode is .unresolved: non-blocking immediate deferred return, zero network requests.
        #expect(await client.currentAPNsRegistrationMode() == .unresolved)
        let deferred = await client.registerAPNsDeviceToken("deadbeef00112233", platform: "ios")
        #expect(deferred.serverAccepted == false)
        #expect(deferred.deferredPendingModeResolution == true)
        #expect(captured.value.isEmpty)
        #expect(await client.pendingOrdinaryAPNsRegistration()?.deviceTokenHex == "deadbeef00112233")

        // Transitioning to .legacyConfirmed flushes the queued token once.
        let flushed = await client.setAPNsRegistrationModeAndFlushPending(.legacyConfirmed)
        #expect(flushed?.serverAccepted == true)
        #expect(flushed?.registrationId == "reg-uuid-1")
        #expect(captured.value.count == 1)
        #expect(await client.pendingOrdinaryAPNsRegistration() == nil)
    }
}
