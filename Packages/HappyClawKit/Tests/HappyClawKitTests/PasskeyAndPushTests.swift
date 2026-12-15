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
}
