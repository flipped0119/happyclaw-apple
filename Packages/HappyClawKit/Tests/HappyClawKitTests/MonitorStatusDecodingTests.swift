import Foundation
import HappyClawKit
import Testing

@Suite("GET /api/status")
struct MonitorStatusDecodingTests {
    private func fetch(_ data: Data) async throws -> MonitorSystemStatus {
        let transport = StubHTTPTransport { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/api/status")
            return StubHTTPTransport.response(for: request, data: data)
        }
        let url = try #require(URL(string: "https://monitor.example.com"))
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "monitor-test", transport: transport)
        return try await client.fetchMonitorStatus()
    }

    @Test func serverFixture() async throws {
        let status = try await fetch(ServerFixture.payloadData("status.full.json"))
        #expect(status.healthy)
        #expect(status.activeSessions == 2)
        #expect(status.activeTotal == 2)
        #expect(status.activeContainers == 1)
        #expect(status.activeHostProcesses == 1)
        #expect(status.maxConcurrentContainers == 4)
        #expect(status.queueLength == 1)
        #expect(status.uptimeSeconds == 90061)
        #expect(status.uptimeDisplay == "1天 1小时 1分")
        #expect(status.version == "2.1.40")
        #expect(status.adminHostOnlyMode == false)
        #expect(status.deploymentMode == "multi-user")
        #expect(status.claudeCodeVersions == MonitorClaudeCodeVersions(
            host: "2.1.40", container: "2.1.39", latest: "2.1.41"
        ))
        #expect(status.groups.count == 3)
        let group = try #require(status.groups.first)
        #expect(group.workspaceName == "Design")
        #expect(group.workspaceFolder == "design")
        #expect(group.sessionId == "review")
        #expect(group.sessionName == "Review")
        #expect(group.executionMode == "host")
        #expect(group.parsedExecutionMode == .host)
        #expect(group.ownerUsername == "demo")
        #expect(group.selectedProviderId == "provider-1")
        #expect(group.selectedProviderName == "Claude")
        #expect(status.groups.last?.hasPendingWork == true)
    }

    @Test func inlineEnrichmentAndUnknownModes() async throws {
        let data = Data("""
        {
          "activeContainers": 1, "activeHostProcesses": 0, "activeTotal": 1,
          "maxConcurrentContainers": 3, "queueLength": 1, "uptime": 60,
          "claudeCodeVersions": {"host": null, "latest": "2.1"},
          "groups": [
            {"jid":"web:x","workspaceName":"X","workspaceFolder":"x","sessionId":"a",
             "sessionName":"A","executionMode":" Container ","active":true},
            {"jid":"web:y","executionMode":"sandbox","pendingMessages":true}
          ]
        }
        """.utf8)
        let status = try await fetch(data)
        #expect(status.version == "2.1")
        #expect(status.groups.first == MonitorGroupStatus(
            jid: "web:x", workspaceName: "X", workspaceFolder: "x", sessionId: "a", sessionName: "A",
            executionMode: " Container ", active: true
        ))
        #expect(status.groups.first?.parsedExecutionMode == .container)
        #expect(status.groups.last?.executionMode == "sandbox")
        #expect(status.groups.last?.parsedExecutionMode == .unknown)
        let modes = try JSONDecoder().decode([MonitorExecutionMode].self, from: Data(#"[" HOST ","edge_worker"]"#.utf8))
        #expect(modes == [.host, .unknown])
    }

    @Test func legacyAndMalformedGroups() async throws {
        let data = Data("""
        {"activeContainers":1,"queueLength":2,"groups":[
          {"active":true},{"jid":"a","active":true},null,{"jid":"b"}
        ]}
        """.utf8)
        let status = try await fetch(data)
        #expect(status.groups == [.init(jid: "a", active: true), .init(jid: "b")])
        #expect(status.groups.first?.parsedExecutionMode == .unknown)
        #expect(status.activeSessions == 1)
        #expect(status.activeHostProcesses == nil)
        #expect(status.activeTotal == nil)
        #expect(status.uptimeDisplay == "队列等待 2")
    }

    @Test func loopbackAndSnapshots() async throws {
        let minimal = try await fetch(Data(#"{"ok":true}"#.utf8))
        #expect(minimal == MonitorSystemStatus(
            healthy: true, version: "HappyClaw", activeSessions: 0, activeContainers: 0, uptimeDisplay: "运行正常"
        ))
        let snapshot = MonitorSystemStatus(
            healthy: false, version: "demo", activeSessions: 7, activeContainers: 1,
            uptimeDisplay: "demo uptime", activeHostProcesses: 2, activeTotal: 3,
            maxConcurrentContainers: 4, queueLength: 2, uptimeSeconds: 100,
            groups: [.init(jid: "web:a", executionMode: "edge_worker")]
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try await fetch(data)
        #expect(decoded == snapshot)
    }
}
