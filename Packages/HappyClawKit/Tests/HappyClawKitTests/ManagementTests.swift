import Foundation
import Testing
@testable import HappyClawKit

private final class ManagementProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest, HCJSON) -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(buffer, count: count) }
        }
        let body = (try? JSONDecoder().decode(HCJSON.self, from: data)) ?? .null
        let (status, text) = Self.handler?(request, body) ?? (500, "{}")
        let headers = ["Content-Type": "application/json", "Set-Cookie": "happyclaw_session=new-session; Path=/; HttpOnly"]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@Suite("Batch 5 API contracts", .serialized)
struct ManagementAPITests {
    private func client() -> HappyClawAPIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [ManagementProtocol.self]
        return HappyClawAPIClient(baseURL: URL(string: "https://test.example/prefix")!, sessionToken: "old-session", session: URLSession(configuration: configuration))
    }
    @Test func fourPartPromptsAndExplicitModelResetPreservePolicy() async throws {
        let profile = try JSONDecoder().decode(AgentProfile.self, from: Data(#"{"id":"p","name":"Agent","model_config_id":"connection","model":"model-a","prompt_mode":"replace","is_default":false}"#.utf8))
        var draft = AgentProfileDraft(profile: profile)
        #expect(draft.model_config_id == "connection" && draft.prompt_mode == "replace")
        draft.model_config_id = nil; draft.model = nil; draft.identity_prompt = "身份"; draft.soul_prompt = "风格"
        draft.agents_prompt = "工作流"; draft.tools_prompt = "工具"
        ManagementProtocol.handler = { request, body in
            #expect(request.httpMethod == "PATCH")
            #expect(request.url?.path == "/prefix/api/agent-profiles/p")
            #expect(body["prompt_schema_version"].int == 2)
            #expect(body["soul_prompt"].string == "风格" && body["agents_prompt"].string == "工作流")
            #expect(body.object["model_config_id"] == .null && body.object["model"] == .null)
            #expect(body.object["runtime_policy"] == nil)
            return (200, #"{"profile":{"id":"p","name":"Agent"}}"#)
        }
        defer { ManagementProtocol.handler = nil }
        _ = try await client().saveAgentProfile(draft, id: "p")
    }
    @Test func sourceQualifiedMCPAndEnvironmentDoNotSubmitMaskedSecrets() async throws {
        ManagementProtocol.handler = { request, body in
            #expect(request.httpMethod == "PATCH" || request.httpMethod == "PUT")
            if request.url!.path.contains("mcp-servers") {
                #expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems == [.init(name: "source", value: "system")])
                #expect(body.object["env"] == nil && body.object["headers"] == nil)
                #expect(body["enabled"].bool == false)
            } else {
                #expect(body.object.keys.sorted() == ["customEnv"])
                #expect(body["customEnv"]["KEY"].string == "secret")
            }
            return (200, "{}")
        }
        defer { ManagementProtocol.handler = nil }
        let api = client()
        try await api.saveMCP(.object(["enabled": .bool(false)]), id: "same-id", source: "system")
        try await api.saveWorkspaceEnvironment(jid: "web:a/b", values: ["KEY": "secret"])
    }
    @Test func securityWireMethodsAndPasswordRotatesToken() async throws {
        ManagementProtocol.handler = { request, body in
            switch request.url!.path {
            case "/prefix/api/auth/password":
                #expect(request.httpMethod == "PUT" && body["current_password"].string == "old")
                return (200, "{}")
            case "/prefix/api/auth/passkeys/key/delete":
                #expect(request.httpMethod == "POST" && body["password"].string == "reauth")
            case "/prefix/api/auth/passkeys/options":
                #expect(request.value(forHTTPHeaderField: "Origin") == "https://test.example")
                #expect(body["code"].string == "123456")
            default: Issue.record("Unexpected path")
            }
            #expect(request.value(forHTTPHeaderField: "Cookie")?.contains("new-session") == true)
            return (200, "{}")
        }
        defer { ManagementProtocol.handler = nil }
        let api = client()
        #expect(try await api.changePassword(current: "old", new: "new-password") == "cookie:happyclaw_session=new-session")
        #expect(await api.currentSessionToken() == "cookie:happyclaw_session=new-session")
        try await api.deletePasskey(id: "key", password: "reauth")
        _ = try await api.passkeyRegistrationOptions(password: "reauth", code: "123456")
    }
    @Test func usageAndChannelContracts() async throws {
        ManagementProtocol.handler = { request, body in
            if request.url!.path.hasSuffix("/records") {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
                #expect(query.contains(.init(name: "model", value: "a&b")))
                #expect(query.contains(.init(name: "page", value: "2")))
                return (200, #"{"records":[],"total":51,"totalPages":2,"page":2}"#)
            }
            if request.url!.path.hasSuffix("/onboarding/verify") { #expect(body["verifyCode"].string == "1234" && request.httpMethod == "POST") }
            if request.url!.path.hasSuffix("/onboarding/status") { #expect(request.httpMethod == "GET") }
            if request.url!.path.hasSuffix("/enabled/plugin@market") { #expect(request.httpMethod == "PATCH" && body["enabled"].bool) }
            return (200, "{}")
        }
        defer { ManagementProtocol.handler = nil }
        let api = client(); var query = UsageQuery(); query.model = "a&b"
        #expect(try await api.usageRecords(query: query, page: 2).total == 51)
        _ = try await api.channelAction(id: "account", action: .verify, code: "1234")
        _ = try await api.channelAction(id: "account", action: .status)
        try await api.setPluginEnabled(id: "plugin@market", enabled: true)
    }
}
