import Foundation
import Testing
@testable import HappyClawKit

/// Client ↔ server contract tests for REST endpoints.
///
/// Every response body comes from `Fixtures/server/*.json`, which mirror what the server
/// (flipped0119/happyclaw, branch apple-ready) actually sends; the `_source` key in each file names
/// the route and function it was taken from. The tests go through the real `HappyClawAPIClient`
/// decode path. Known mismatches are wrapped in `withKnownIssue` so they stay visible without
/// failing CI; remove the marker in the PR that fixes the mismatch.
private final class ContractURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Server contract · REST", .serialized)
struct ServerContractTests {
    private let baseURL = URL(string: "https://claw.example.com")!

    private func makeClient() -> HappyClawAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ContractURLProtocol.self]
        return HappyClawAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    /// Serves `fixture` for requests whose path is `path`, and records the request.
    private func serve(
        _ fixture: String,
        at path: String,
        status: Int = 200,
        onRequest: (@Sendable (URLRequest) -> Void)? = nil
    ) throws {
        let body = try ServerFixture.data(fixture)
        ContractURLProtocol.handler = { request in
            #expect(request.url?.path == path)
            onRequest?(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, body)
        }
    }

    private static func queryValue(_ request: URLRequest, _ name: String) -> String? {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first { $0.name == name }?.value
    }

    // MARK: - GET /api/groups

    @Test("groups (full): Home, pinned, then recent; sessions and paging decoded")
    func groupsFull() async throws {
        try serve("groups.full.json", at: "/api/groups") { request in
            #expect(Self.queryValue(request, "include_sessions") == "1")
            #expect(Self.queryValue(request, "sessions_limit") == "1")
        }
        let result = try await makeClient().fetchWorkspacesWithSessions(includeSessions: true, sessionsLimit: 1)

        #expect(result.workspaces.map(\.jid) == ["web:home-u1", "web:ws-pinned", "web:ws-recent"])
        let home = try #require(result.workspaces.first)
        #expect(home.isMyHome == true)
        #expect(home.isHome == true)
        #expect(home.kind == "home")
        #expect(home.workMode == "multi")
        #expect(home.executionMode == "host")
        #expect(home.customCwd == "/srv/happyclaw/home")
        #expect(home.canModify == true)
        #expect(home.lastMessageTime == "2026-12-01T09:30:00.123Z")
        #expect(result.workspaces[1].pinnedAt == "2026-11-21T00:00:00.000Z")
        // The server never sends is_owner / owner_id; the client keeps them nil.
        #expect(result.workspaces.allSatisfy { $0.isOwner == nil && $0.ownerId == nil })

        let sessions = try #require(result.sessionsByWorkspace)
        #expect(sessions["web:home-u1"]?.map(\.id) == ["s_pinned"])
        #expect(sessions["web:home-u1"]?.first?.lastMessagePreview == "日报已生成")
        #expect(sessions["web:home-u1"]?.first?.sourceKind == "legacy_main")
        #expect(sessions["web:ws-pinned"]?.isEmpty == true)
        let fresh = try #require(sessions["web:ws-recent"]?.first)
        #expect(fresh.id == "s_new")
        #expect(fresh.lastActiveAt == nil)
        #expect(fresh.pinnedAt == nil)
        #expect(fresh.lastMessagePreview == nil)

        let pages = try #require(result.sessionPagesByWorkspace)
        #expect(pages["web:home-u1"]?.total == 3)
        #expect(pages["web:home-u1"]?.limit == 1)
        #expect(pages["web:home-u1"]?.hasMore == true)
        #expect(pages["web:ws-pinned"]?.total == 0)
        #expect(pages["web:ws-pinned"]?.hasMore == false)
    }

    @Test("groups (minimal): optional keys omitted, no sessions block")
    func groupsMinimal() async throws {
        try serve("groups.minimal.json", at: "/api/groups")
        let result = try await makeClient().fetchWorkspacesWithSessions(includeSessions: false)

        #expect(Set(result.workspaces.map(\.jid)) == ["web:ws-a", "feishu:oc_chat1"])
        #expect(result.sessionsByWorkspace == nil)
        #expect(result.sessionPagesByWorkspace == nil)
        let feishu = try #require(result.workspaces.first { $0.jid == "feishu:oc_chat1" })
        #expect(feishu.kind == "feishu")
        #expect(feishu.workMode == nil)
        #expect(feishu.interactionMode == nil)
        #expect(feishu.isHome == nil)
        #expect(feishu.isMyHome == nil)
        #expect(feishu.pinnedAt == nil)
        #expect(feishu.customCwd == nil)
        #expect(feishu.canModify == false)
        let web = try #require(result.workspaces.first { $0.jid == "web:ws-a" })
        #expect(web.workMode == "single")
        #expect(web.interactionMode == "assistant")
    }

    // MARK: - GET /api/groups/:jid/agents

    @Test("sessions page (full): total/hasMore, preview, linked IM groups")
    func sessionsPageFull() async throws {
        try serve("agents.page.full.json", at: "/api/groups/web:ws-a/agents") { request in
            #expect(Self.queryValue(request, "limit") == "2")
            #expect(Self.queryValue(request, "offset") == "0")
        }
        let page = try await makeClient().fetchSessionsPage(workspaceJid: "web:ws-a", limit: 2, offset: 0)

        #expect(page.total == 5)
        #expect(page.hasMore == true)
        #expect(page.sessions.map(\.id) == ["s_pinned", "s_auto"])
        let pinned = page.sessions[0]
        #expect(pinned.pinnedAt == "2026-11-30T09:00:00.000Z")
        #expect(pinned.lastMessagePreview == "好的")
        #expect(pinned.linkedImGroups?.map(\.jid) == ["feishu:oc_chat1"])
        #expect(pinned.sourceKind == "manual")
        let auto = page.sessions[1]
        #expect(auto.sourceKind == "automation")
        #expect(auto.linkedImGroups?.isEmpty == true)
        #expect(auto.lastActiveAt == "2026-12-01T09:30:00.123Z")
    }

    @Test("sessions page (minimal): nulls, limit null, spawn rows")
    func sessionsPageMinimal() async throws {
        try serve("agents.page.minimal.json", at: "/api/groups/web:ws-a/agents")
        let page = try await makeClient().fetchSessionsPage(workspaceJid: "web:ws-a")

        #expect(page.total == 2)
        #expect(page.hasMore == false)
        let fresh = try #require(page.sessions.first { $0.id == "s_fresh" })
        #expect(fresh.lastActiveAt == nil)
        #expect(fresh.pinnedAt == nil)
        #expect(fresh.lastMessagePreview == nil)
        #expect(fresh.sourceKind == nil)
        let spawn = try #require(page.sessions.first { $0.id == "s_spawn" })
        #expect(spawn.kind == "spawn")
        #expect(spawn.status == "completed")
    }

    // MARK: - GET /api/groups/:jid/messages

    @Test("messages page (full): newest-first page is returned oldest-first")
    func messagesPageFull() async throws {
        try serve("messages.page.full.json", at: "/api/groups/web:ws-a/messages") { request in
            #expect(Self.queryValue(request, "agentId") == "s1")
            #expect(Self.queryValue(request, "limit") == "3")
            #expect(Self.queryValue(request, "before") == nil)
        }
        let page = try await makeClient().fetchMessagesPage(workspaceJid: "web:ws-a", sessionId: "s1", limit: 3)

        #expect(page.hasMore == true)
        #expect(page.messages.map(\.id) == ["m1", "m2", "m3"])
        let reply = page.messages[2]
        #expect(reply.chatJid == "web:ws-a#agent:s1")
        #expect(reply.isFromMe == true)
        #expect(reply.hasTrace == true)
        #expect(reply.turnId == "turn_2")
        #expect(reply.sourceKind == "sdk_final")
        #expect(reply.finalizationReason == "completed")
        #expect(reply.timestamp == "2026-12-01T09:30:00.123Z")
        let prompt = page.messages[1]
        #expect(prompt.sourceKind == "automation_prompt")
        #expect(prompt.deliveryStatus == "released")
        // The server stores attachments as a JSON string; the client must expand it.
        let attachment = try #require(prompt.attachments?.first)
        #expect(attachment.type == "image")
        #expect(attachment.mimeType == "image/png")
        #expect(page.messages[0].hasTrace == nil)
    }

    @Test("messages page (nullable): every nullable column null, no channel_context")
    func messagesPageNullable() async throws {
        try serve("messages.page.nullable.json", at: "/api/groups/web:ws-a/messages")
        let page = try await makeClient().fetchMessagesPage(workspaceJid: "web:ws-a", sessionId: "s1")

        #expect(page.hasMore == false)
        let message = try #require(page.messages.first)
        #expect(message.id == "m_only")
        #expect(message.content.isEmpty)
        #expect(message.isFromMe == false)
        #expect(message.turnId == nil)
        #expect(message.hasTrace == nil)
        #expect(message.attachments == nil)
        #expect(message.deliveryStatus == nil)
        #expect(message.sourceKind == nil)
    }

    @Test("messages page: rows sharing a timestamp keep the server's sequence order")
    func messagesPageSameTimestamp() async throws {
        try serve("messages.page.same-timestamp.json", at: "/api/groups/web:ws-a/messages")
        let page = try await makeClient().fetchMessagesPage(workspaceJid: "web:ws-a", sessionId: "s1")

        // The server orders by ingest_sequence DESC. Telegram timestamps only have
        // second precision, so two messages in the same second share a timestamp and
        // the client's "first.timestamp > last.timestamp" check never reverses the page.
        withKnownIssue("页内顺序靠时间戳字符串判断，同一秒内的消息会保持新到旧：应按服务端顺序整体反转") {
            #expect(page.messages.map(\.id) == ["tg_1", "tg_2"])
        }
    }

    @Test("messages: missing session is a 400 with code session_required")
    func messagesSessionRequired() async throws {
        try serve("messages.session-required.json", at: "/api/groups/web:ws-a/messages", status: 400)
        do {
            _ = try await makeClient().fetchMessagesPage(workspaceJid: "web:ws-a", sessionId: "")
            Issue.record("expected an error")
        } catch let HappyClawAPIError.serverError(status, _, code) {
            #expect(status == 400)
            #expect(code == "session_required")
        }
    }

    // MARK: - GET /api/follow-ups

    @Test("follow-ups (full): steer/queue, attachments string expanded")
    func followUpsFull() async throws {
        try serve("follow-ups.full.json", at: "/api/follow-ups") { request in
            #expect(Self.queryValue(request, "chatJid") == "web:ws-a#agent:s1")
        }
        let items = try await makeClient().fetchFollowUps(chatJid: "web:ws-a#agent:s1")

        #expect(items.map(\.id) == ["f1", "f2"])
        #expect(items[0].deliveryMode == "steer")
        #expect(items[0].deliveryStatus == "promoting")
        #expect(items[0].senderName == "Alice")
        #expect(items[0].attachments == nil)
        // The server does not send delivery_updated_at for queued follow-ups.
        #expect(items[0].deliveryUpdatedAt == nil)
        #expect(items[1].deliveryMode == "queue")
        #expect(items[1].timestamp == "2026-12-01T10:02:00.500Z")
        #expect(items[1].attachments?.first?.mimeType == "image/png")
    }

    @Test("follow-ups (minimal and empty)")
    func followUpsMinimalAndEmpty() async throws {
        try serve("follow-ups.minimal.json", at: "/api/follow-ups")
        let minimal = try await makeClient().fetchFollowUps(chatJid: "web:ws-a#agent:s1")
        let item = try #require(minimal.first)
        #expect(item.id == "f_min")
        #expect(item.chatJid == "web:ws-a#agent:s1")
        #expect(item.deliveryStatus == "queued")
        #expect(item.sender.isEmpty)
        #expect(item.attachments == nil)

        try serve("follow-ups.empty.json", at: "/api/follow-ups")
        let empty = try await makeClient().fetchFollowUps(chatJid: "web:ws-a#agent:s1")
        #expect(empty.isEmpty)
    }

    // MARK: - GET /api/groups/:jid/context-usage

    @Test("context usage (full and empty)")
    func contextUsage() async throws {
        try serve("context-usage.full.json", at: "/api/groups/web:ws-a/context-usage") { request in
            #expect(Self.queryValue(request, "agentId") == "s1")
        }
        let full = try await makeClient().fetchContextUsage(workspaceJid: "web:ws-a", sessionId: "s1")
        #expect(full.usedTokens == 84213)
        #expect(full.contextWindow == 200000)
        #expect(full.percentage == 42.1)

        try serve("context-usage.empty.json", at: "/api/groups/web:ws-a/context-usage")
        let empty = try await makeClient().fetchContextUsage(workspaceJid: "web:ws-a", sessionId: "s1")
        #expect(empty.usedTokens == nil)
        #expect(empty.contextWindow == nil)
        #expect(empty.percentage == nil)
    }

    // MARK: - GET /api/automations

    @Test("automations (full): runAt keeps milliseconds, fire times mapped")
    func automationsFull() async throws {
        try serve("automations.full.json", at: "/api/automations")
        let items = try await makeClient().fetchAutomations()

        #expect(items.map(\.id) == ["auto_once", "auto_daily"])
        let once = items[0]
        #expect(once.schedule?.kind == "once")
        #expect(once.schedule?.runAt == "2026-12-05T01:30:00.000Z")
        #expect(once.nextRunAt == "2026-12-05T01:30:00.000Z")
        #expect(once.sessionMode == "bound")
        #expect(once.targetSessionJid == "web:ws-a#agent:s1")
        #expect(once.revision == 2)
        let daily = items[1]
        #expect(daily.schedule?.cronExpr == "30 9 * * 1-5")
        #expect(daily.schedule?.timezone == "Asia/Shanghai")
        #expect(daily.endAt == "2027-01-31T16:00:00.000Z")
        #expect(daily.lastRunAt == "2026-12-01T01:30:00.012Z")
        #expect(daily.lastRunStatus == "success")
        #expect(daily.silentWhenIdle == true)

        // Editing an automation round-trips through AutomationDraft; its validator
        // must accept the server's millisecond timestamps.
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z"))
        #expect(AutomationDraft(item: once).validationError(now: now) == nil)
        #expect(AutomationDraft(item: daily).validationError(now: now) == nil)
    }

    @Test("automations (nullable): script prompt falls back to scriptCommand, nulls tolerated")
    func automationsNullable() async throws {
        try serve("automations.nullable.json", at: "/api/automations")
        let items = try await makeClient().fetchAutomations()

        let script = try #require(items.first { $0.id == "auto_script" })
        #expect(script.execution == "script")
        #expect(script.prompt == "./backup.sh")
        #expect(script.status == "paused")
        #expect(script.schedule?.intervalMs == 3_600_000)
        #expect(script.nextRunAt == nil)
        #expect(script.lastRunAt == nil)
        #expect(script.lastRunStatus == "failed")
        let manual = try #require(items.first { $0.id == "auto_manual" })
        #expect(manual.schedule?.kind == "manual")
        #expect(manual.status == "completed")
        #expect(manual.lastRunStatus == nil)
        #expect(manual.endAt == nil)
    }
}
