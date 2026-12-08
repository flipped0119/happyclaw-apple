import Foundation
import Testing
@testable import HappyClawKit

/// Isolated URLProtocol stub for W7 contract tests (`ServerContractW7Tests`).
private final class W7ContractURLProtocol: URLProtocol, @unchecked Sendable {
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

@Suite("Server contract · W7 capabilities, errors, drift & resilience", .serialized)
struct ServerContractW7Tests {
    private let baseURL = URL(string: "https://claw.example.com")!

    private func makeClient() -> HappyClawAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [W7ContractURLProtocol.self]
        return HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: URLSession(configuration: config))
    }

    private func jsonResponse(
        for request: URLRequest,
        status: Int = 200,
        headers: [String: String] = [:],
        body: Data
    ) -> (HTTPURLResponse, Data) {
        var merged = headers
        if merged["Content-Type"] == nil {
            merged["Content-Type"] = "application/json"
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: merged
        )!
        return (response, body)
    }

    // MARK: - Fixture Manifest & Provenance (#86 Scope)

    @Test("fixture manifest records valid pinned server commits, matches every fixture file on disk, and contains no private IPs")
    func fixtureManifestAndProvenance() throws {
        struct Manifest: Decodable {
            struct PinnedCommits: Decodable {
                let main: String
                let integration: String
                let streamSteps: [String]
            }
            struct Entry: Decodable {
                let path: String
                let tier: String
                let route: String
            }
            let serverRepository: String
            let branch: String
            let capturedAt: String
            let pinnedCommits: PinnedCommits
            let fixtures: [Entry]
        }

        let manifestData = try ServerFixture.data("manifest.json")
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        #expect(manifest.serverRepository == "flipped0119/happyclaw")
        #expect(!manifest.branch.isEmpty)
        #expect(manifest.capturedAt.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil)

        let hexPattern = #"^[0-9a-f]{7,40}$"#
        #expect(manifest.pinnedCommits.main.range(of: hexPattern, options: .regularExpression) != nil)
        #expect(manifest.pinnedCommits.integration.range(of: hexPattern, options: .regularExpression) != nil)
        #expect(!manifest.pinnedCommits.streamSteps.isEmpty)
        for sha in manifest.pinnedCommits.streamSteps {
            #expect(sha.range(of: hexPattern, options: .regularExpression) != nil)
        }

        let onDisk = try ServerFixture.allFixtureRelativePaths()
        let listed = manifest.fixtures.map(\.path).sorted()
        #expect(listed == onDisk)

        let privateIPPattern = #"\b(?:192\.168\.\d+\.\d+|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d+\.\d+)\b"#
        for entry in manifest.fixtures {
            #expect(["main", "integration", "n4a"].contains(entry.tier))
            #expect(!entry.route.isEmpty)
            let raw = try ServerFixture.text(entry.path)
            #expect(raw.range(of: privateIPPattern, options: .regularExpression) == nil, "Private IP in \(entry.path)")
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            let source = try #require(obj["_source"] as? String)
            #expect(!source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Missing _source in \(entry.path)")
        }
    }

    // MARK: - R0-4.9 Exhaustive Field-Level Drift Coverage

    @Test("every JSON field in contract fixtures is either decoded by the client or explicitly allowlisted as ignored (R0-4.9)")
    func fixtureFieldCoverage() throws {
        func objectKeys(_ fixture: String) throws -> Set<String> {
            let obj = try #require(try JSONSerialization.jsonObject(with: try ServerFixture.data(fixture)) as? [String: Any])
            return Set(obj.keys).subtracting(["_source"])
        }
        func arrayItemKeys(_ fixture: String, arrayKey: String) throws -> Set<String> {
            let obj = try #require(try JSONSerialization.jsonObject(with: try ServerFixture.data(fixture)) as? [String: Any])
            let items = try #require(obj[arrayKey] as? [[String: Any]])
            return items.reduce(into: Set<String>()) { $0.formUnion($1.keys) }
        }
        func dictValueKeys(_ fixture: String, dictKey: String) throws -> Set<String> {
            let obj = try #require(try JSONSerialization.jsonObject(with: try ServerFixture.data(fixture)) as? [String: Any])
            let dict = try #require(obj[dictKey] as? [String: [String: Any]])
            return dict.values.reduce(into: Set<String>()) { $0.formUnion($1.keys) }
        }

        // 1. GET /api/groups envelope + item
        let groupsEnvDecoded: Set<String> = ["groups", "sessions_by_group", "sessions_page_by_group"]
        let groupsEnvIgnored: Set<String> = ["admin_host_only_mode", "workspace_root"]
        #expect(try objectKeys("groups.full.json") == groupsEnvDecoded.union(groupsEnvIgnored))

        let groupItemDecoded: Set<String> = [
            "name", "folder", "added_at", "interaction_mode", "work_mode", "kind",
            "is_home", "is_my_home", "execution_mode", "agent_profile_id", "agent_profile_name",
            "agent_profile_avatar_emoji", "pinned_at", "lastMessageTime", "custom_cwd", "can_modify",
        ]
        let groupItemIgnored: Set<String> = [
            "activation_mode", "agent_profile_avatar_color", "agent_profile_avatar_url",
            "agent_profile_version", "conversation_nav_mode", "conversation_source",
            "deletable", "editable", "lastMessage", "process_visibility",
        ]
        #expect(try dictValueKeys("groups.full.json", dictKey: "groups") == groupItemDecoded.union(groupItemIgnored))

        // 2. GET /api/groups/:jid/agents envelope + item
        let agentsEnvDecoded: Set<String> = ["agents", "total", "hasMore"]
        let agentsEnvIgnored: Set<String> = ["offset", "limit"]
        #expect(try objectKeys("agents.page.full.json") == agentsEnvDecoded.union(agentsEnvIgnored))

        let agentItemDecoded: Set<String> = [
            "id", "name", "status", "kind", "created_at", "last_active_at", "pinned_at",
            "source_kind", "automation_id", "automation_name", "latest_message",
            "linked_im_groups", "worktree", "prompt", "completed_at", "result_summary",
        ]
        let agentItemIgnored: Set<String> = ["thread_id", "root_message_id", "title_source"]
        #expect(try arrayItemKeys("agents.page.full.json", arrayKey: "agents") == agentItemDecoded.union(agentItemIgnored))

        // 3. GET /api/groups/:jid/messages envelope + item
        #expect(try objectKeys("messages.page.full.json") == ["messages", "hasMore"])
        let messageDecoded: Set<String> = [
            "id", "chat_jid", "sender", "sender_name", "content", "timestamp", "attachments",
            "turn_id", "source_kind", "finalization_reason", "delivery_mode", "delivery_status",
            "delivery_run_id", "delivery_updated_at", "ingest_sequence", "is_from_me",
            "has_trace", "automation", "automation_run_id",
        ]
        let messageIgnored: Set<String> = [
            "source_jid", "token_usage", "session_id", "sdk_message_uuid",
            "delivery_priority", "channel_context",
        ]
        #expect(try arrayItemKeys("messages.page.full.json", arrayKey: "messages") == messageDecoded.union(messageIgnored))

        // 4. GET /api/follow-ups item
        let followUpDecoded: Set<String> = [
            "id", "chat_jid", "sender", "sender_name", "content", "timestamp",
            "attachments", "delivery_mode", "delivery_status", "delivery_run_id",
        ]
        let followUpIgnored: Set<String> = [
            "ingest_sequence", "source_jid", "channel_context",
            "automation_run_id", "delivery_priority", "source_kind",
        ]
        #expect(try arrayItemKeys("follow-ups.full.json", arrayKey: "items") == followUpDecoded.union(followUpIgnored))

        // 5. GET /api/groups/:jid/context-usage (every server field decoded, zero ignored!)
        #expect(try objectKeys("context-usage.full.json") == ["usedTokens", "contextWindow", "percentage", "model", "updatedAt"])

        // 6. GET /api/automations item
        let automationDecoded: Set<String> = [
            "id", "workspaceJid", "workspaceName", "name", "prompt", "schedule", "endAt",
            "sessionMode", "targetSessionJid", "model", "deliveryRouteJid", "silentWhenIdle",
            "execution", "scriptCommand", "status", "statusReason", "nextFireAt", "lastFiredAt",
            "lastFinishedAt", "revision", "createdAt", "updatedAt", "unreadRuns", "lastRunStatus",
            "stopWhen", "preRunCheck",
        ]
        let automationIgnored: Set<String> = ["workspaceFolder", "createdBy"]
        #expect(try arrayItemKeys("automations.full.json", arrayKey: "automations") == automationDecoded.union(automationIgnored))

        // 7. GET /api/groups/:jid/turn-traces/:turnId envelope + step (every server field decoded!)
        #expect(try objectKeys("turn-trace.full.json") == [
            "turn_id", "thinking", "thinking_duration_ms", "trace", "steps", "steps_dropped", "created_at",
        ])
        #expect(try arrayItemKeys("turn-trace.full.json", arrayKey: "steps") == [
            "id", "kind", "at", "endedAt", "status", "outcome", "text", "title", "durationMs",
            "toolUseId", "toolName", "summary", "resultPreview", "resultFacts", "taskId",
            "from", "commentary", "progress", "questions",
        ])

        // 8. GET /api/work-items item (every server field decoded!)
        #expect(try arrayItemKeys("work-items.full.json", arrayKey: "items") == [
            "id", "title", "status", "workspaceName", "workspace_jid", "agent_id",
            "stage", "attention", "origin", "origin_agent_id", "last_summary",
            "updated_at", "ended_at", "seq",
        ])

        // 9. GET /api/capabilities
        #expect(try objectKeys("capabilities.integration.json") == ["protocolVersion", "features"])
        let capObj = try #require(try JSONSerialization.jsonObject(with: try ServerFixture.data("capabilities.integration.json")) as? [String: Any])
        let featureKeys = Set((try #require(capObj["features"] as? [String: Bool])).keys)
        #expect(featureKeys == Set(ServerCapability.allCases.map(\.rawValue)))
    }

    // MARK: - R0-4.8 Exhaustive StreamEventType Classification

    @Test("StreamTurnReducer classifies every server StreamEventType in shared/stream-event.ts (R0-4.8)")
    func streamEventVocabularyExhaustive() throws {
        struct EventVocabulary: Decodable { let eventTypes: [String] }
        let vocab = try JSONDecoder().decode(EventVocabulary.self, from: try ServerFixture.data("stream-event-types.json"))
        #expect(!vocab.eventTypes.isEmpty)

        for eventType in vocab.eventTypes {
            let classification = StreamTurnReducer.classify(eventType: eventType)
            #expect(classification != .unclassified, "Server StreamEventType '\(eventType)' is not classified by StreamTurnReducer")
        }
        // Negative check: an unknown future server event type must surface as .unclassified.
        #expect(StreamTurnReducer.classify(eventType: "brand_new_unclassified_event") == .unclassified)
        #expect(StreamTurnReducer.classify(eventType: "permission_denied") == .handled)
        if case .intentionallyIgnored = StreamTurnReducer.classify(eventType: "compact_boundary") {
            // expected
        } else {
            Issue.record("Expected compact_boundary to be intentionallyIgnored")
        }
    }

    // MARK: - R0-4.4 Server Capability Negotiation (Integration vs Server-Main)

    @Test("capability negotiation: integration vs server-main degradation without error-body inspection (R0-4.4)")
    func serverCapabilitiesIntegrationAndMainDegradation() async throws {
        defer { W7ContractURLProtocol.handler = nil }

        // 1. Integration server: all optional features declared true; /hydrate works.
        let integrationData = try ServerFixture.data("capabilities.integration.json")
        let hydrateData = try ServerFixture.data("hydrate.full.json")
        W7ContractURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/capabilities":
                return self.jsonResponse(for: req, body: integrationData)
            case "/api/groups/web:ws-a/sessions/s1/hydrate":
                return self.jsonResponse(for: req, body: hydrateData)
            default:
                return self.jsonResponse(for: req, status: 404, body: Data("{}".utf8))
            }
        }
        let integrationClient = makeClient()
        let integrationCaps = await integrationClient.fetchCapabilities()
        #expect(integrationCaps.isDeclared == true)
        #expect(integrationCaps.protocolVersion == 1)
        #expect(integrationCaps.wsResume == true)
        #expect(integrationCaps.hydrate == true)
        #expect(integrationCaps.includeSessions == true)
        #expect(integrationCaps.agentsPaging == true)
        #expect(integrationCaps.bearerAuth == true)
        #expect(integrationCaps.apns == true)
        #expect(integrationCaps.pairCodes == true)
        #expect(integrationCaps.audio == true)
        #expect(await integrationClient.isSessionHydrationUnsupported() == false)
        let hydrated = try await integrationClient.fetchSessionHydration(workspaceJid: "web:ws-a", sessionId: "s1")
        #expect(hydrated.messages.map(\.id) == ["h_1", "h_2"])
        #expect(hydrated.contextUsage?.model == "claude-sonnet-5-5")
        #expect(hydrated.contextUsage?.updatedAt == "2026-12-01T10:00:06.000Z")

        // 2. Stock server main: capabilities declare hydrate=false -> zero network calls to /hydrate!
        let mainCapsData = try ServerFixture.data("capabilities.main.json")
        let lock = NSLock()
        nonisolated(unsafe) var hydrateRequests = 0
        W7ContractURLProtocol.handler = { req in
            if req.url?.path == "/api/capabilities" {
                return self.jsonResponse(for: req, body: mainCapsData)
            }
            if req.url?.path.hasSuffix("/hydrate") == true {
                lock.withLock { hydrateRequests += 1 }
            }
            return self.jsonResponse(for: req, status: 404, body: Data("{}".utf8))
        }
        let mainClient = makeClient()
        let mainCaps = await mainClient.fetchCapabilities()
        #expect(mainCaps.isDeclared == true)
        #expect(mainCaps.hydrate == false)
        #expect(mainCaps.wsResume == false)
        #expect(await mainClient.isSessionHydrationUnsupported() == true)
        do {
            _ = try await mainClient.fetchSessionHydration(workspaceJid: "web:ws-a", sessionId: "s1")
            Issue.record("Expected HYDRATE_UNSUPPORTED short-circuit")
        } catch let error as HappyClawAPIError {
            #expect(error.knownCode == .hydrateUnsupported)
        }
        #expect(lock.withLock { hydrateRequests } == 0)

        // 3. Embedded features on GET /api/auth/me automatically populate capabilities.
        let meCapsData = try ServerFixture.data("me.with-capabilities.json")
        W7ContractURLProtocol.handler = { req in
            self.jsonResponse(for: req, body: meCapsData)
        }
        let meClient = makeClient()
        let me = try await meClient.me()
        #expect(me.capabilities?.wsResume == true)
        #expect(me.capabilities?.hydrate == false)
        #expect(await meClient.currentCapabilities()?.agentsPaging == true)
        #expect(await meClient.isSessionHydrationUnsupported() == true)

        // 4. Legacy server returning 404 on /api/capabilities degrades cleanly to .undeclaredFallback.
        W7ContractURLProtocol.handler = { req in
            self.jsonResponse(for: req, status: 404, body: Data("404 Not Found".utf8))
        }
        let legacyClient = makeClient()
        let fallbackCaps = await legacyClient.fetchCapabilities()
        #expect(fallbackCaps == .undeclaredFallback)
        #expect(fallbackCaps.isDeclared == false)
        #expect(fallbackCaps.supports(.hydrate) == false)
    }

    // MARK: - R0-4.2 Hydrate Same-Timestamp Reversal & Work Items Fixture

    @Test("hydrate page with identical timestamps and no ingest_sequence reverses to oldest-first (R0-4.2)")
    func hydrateSameTimestampOrdering() async throws {
        defer { W7ContractURLProtocol.handler = nil }
        let body = try ServerFixture.data("hydrate.same-timestamp.json")
        W7ContractURLProtocol.handler = { req in
            self.jsonResponse(for: req, body: body)
        }
        let hydrated = try await makeClient().fetchSessionHydration(workspaceJid: "web:ws-a", sessionId: "s1")
        #expect(hydrated.messages.map(\.id) == ["tg_first", "tg_second"])
    }

    @Test("work-items (full): approval, delegated origin, and ended state decoded")
    func workItemsFull() async throws {
        defer { W7ContractURLProtocol.handler = nil }
        let body = try ServerFixture.data("work-items.full.json")
        W7ContractURLProtocol.handler = { req in
            #expect(req.url?.path == "/api/work-items")
            return self.jsonResponse(for: req, body: body)
        }
        let items = try await makeClient().fetchWorkItems()
        #expect(items.map(\.id) == ["wi_approval_1", "wi_done_2"])
        #expect(items[0].needsApproval == true)
        #expect(items[0].isDelegated == true)
        #expect(items[0].originAgentId == "s_parent")
        #expect(items[0].seq == 14)
        #expect(items[1].isEnded == true)
    }

    // MARK: - R0-4.10 Error Envelope: code, Retry-After, extraFields, 403 vs 404

    @Test("error envelopes expose structured code, Retry-After (header and body), and extra fields (R0-4.10)")
    func errorEnvelopeCodesAndRetryAfter() async throws {
        defer { W7ContractURLProtocol.handler = nil }
        let client = makeClient()

        // 1. 409 DEDUP_CONFLICT with extra existingMessageId -> non-retryable.
        let dedupBody = try ServerFixture.data("errors/dedup-conflict.json")
        W7ContractURLProtocol.handler = { req in self.jsonResponse(for: req, status: 409, body: dedupBody) }
        do {
            _ = try await client.sendMessage(workspaceJid: "web:ws-a", sessionId: "s1", content: "hi", retryTransientErrors: false)
            Issue.record("Expected DEDUP_CONFLICT")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 409)
            #expect(error.knownCode == .dedupConflict)
            #expect(error.extraFields["existingMessageId"] == .string("m_prev_99"))
            #expect(HappyClawAPIClient.isRetryableSendError(error) == false)
        }

        // 2. 429 TOO_MANY_ATTEMPTS with JSON retryAfter=30 and extra fields -> retryable & honours 30s.
        let rateBody = try ServerFixture.data("errors/too-many-attempts.json")
        W7ContractURLProtocol.handler = { req in self.jsonResponse(for: req, status: 429, body: rateBody) }
        do {
            _ = try await client.sendMessage(workspaceJid: "web:ws-a", sessionId: "s1", content: "hi", retryTransientErrors: false)
            Issue.record("Expected TOO_MANY_ATTEMPTS")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 429)
            #expect(error.knownCode == .tooManyAttempts)
            #expect(error.retryAfter == 30)
            #expect(error.extraFields["limit"] == .number(10))
            #expect(HappyClawAPIClient.isRetryableSendError(error) == true)
            #expect(HappyClawAPIClient.retryDelay(for: error, fallback: .seconds(2)) == .seconds(30))
            #expect(HappyClawAPIClient.retryDelay(for: error, fallback: .seconds(60)) == .seconds(60))
            #expect(HappyClawAPIClient.retryDelay(for: error, fallback: .seconds(2), maxDelay: .seconds(15)) == .seconds(15))
        }

        // 3. HTTP Retry-After header takes precedence over JSON body; supports both delta-seconds and HTTP-date.
        W7ContractURLProtocol.handler = { req in
            self.jsonResponse(for: req, status: 429, headers: ["Retry-After": "45"], body: rateBody)
        }
        do {
            _ = try await client.sendMessage(workspaceJid: "web:ws-a", sessionId: "s1", content: "hi", retryTransientErrors: false)
            Issue.record("Expected 429")
        } catch let error as HappyClawAPIError {
            #expect(error.retryAfter == 45)
        }
        let fixedNow = Date(timeIntervalSince1970: 1_796_100_000) // Tue, 01 Dec 2026 04:40:00 GMT
        let futureHeader = "Tue, 01 Dec 2026 04:41:00 GMT"
        #expect(HappyClawAPIError.parseRetryAfterHeader(futureHeader, now: fixedNow) == 60)
        #expect(HappyClawAPIError.parseRetryAfterHeader("-5", now: fixedNow) == nil)

        // 4. 403 FORBIDDEN vs 404 SESSION_NOT_FOUND distinguished cleanly by structured code.
        let forbiddenBody = try ServerFixture.data("errors/forbidden.json")
        W7ContractURLProtocol.handler = { req in self.jsonResponse(for: req, status: 403, body: forbiddenBody) }
        do {
            _ = try await client.fetchMessagesPage(workspaceJid: "web:ws-other", sessionId: "s1")
            Issue.record("Expected 403")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 403 && error.knownCode == .forbidden)
            #expect(error.extraFields["workspaceJid"] == .string("web:ws-other"))
        }

        let notFoundBody = try ServerFixture.data("errors/session-not-found.json")
        W7ContractURLProtocol.handler = { req in self.jsonResponse(for: req, status: 404, body: notFoundBody) }
        do {
            _ = try await client.fetchMessagesPage(workspaceJid: "web:ws-a", sessionId: "s_deleted")
            Issue.record("Expected 404")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 404 && error.knownCode == .sessionNotFound)
            #expect(error.knownCode?.isMissingRouteCode == false)
        }
    }

    // MARK: - R0-4.11 Per-Element Resilient REST Array Decoding

    @Test("REST arrays decode per element, preserve valid peers, and log dropped count to Diagnostics (R0-4.11)")
    func resilientPerElementDecodingREST() async throws {
        defer { W7ContractURLProtocol.handler = nil }

        final class EventCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [HCDiagnosticEvent] = []
            func append(_ event: HCDiagnosticEvent) { lock.withLock { items.append(event) } }
            var snapshot: [HCDiagnosticEvent] { lock.withLock { items } }
        }
        let collector = EventCollector()
        let client = makeClient()

        try await HCDiagnosticSink.withScopedHandler({ collector.append($0) }) {
            // 1. Messages page with 1 malformed element + 2 valid elements.
            let msgData = try ServerFixture.data("resilient/messages.one-malformed.json")
            W7ContractURLProtocol.handler = { req in self.jsonResponse(for: req, body: msgData) }
            let page = try await client.fetchMessagesPage(workspaceJid: "web:ws-a", sessionId: "s1")
            #expect(page.messages.map(\.id) == ["m_valid_1", "m_valid_2"])

            // 2. Follow-ups with 1 valid + 1 malformed element.
            let fuData = try ServerFixture.data("resilient/follow-ups.one-malformed.json")
            W7ContractURLProtocol.handler = { req in self.jsonResponse(for: req, body: fuData) }
            let followUps = try await client.fetchFollowUps(chatJid: "web:ws-a#agent:s1")
            #expect(followUps.map(\.id) == ["f_ok"])

            // 3. Groups dictionary with 1 valid workspace + 1 malformed workspace + malformed session in sessions_by_group.
            let groupsMalformed = Data(#"""
            {
              "groups": {
                "web:ok": { "name": "OK", "folder": "ok" },
                "web:bad": { "missing_name_and_folder": 123 }
              },
              "sessions_by_group": {
                "web:ok": [
                  { "id": "s_ok", "name": "Valid", "created_at": "2026-12-01T00:00:00Z" },
                  { "broken_session": true }
                ]
              }
            }
            """#.utf8)
            W7ContractURLProtocol.handler = { req in self.jsonResponse(for: req, body: groupsMalformed) }
            let bundled = try await client.fetchWorkspacesWithSessions(includeSessions: true)
            #expect(bundled.workspaces.map(\.jid) == ["web:ok"])
            #expect(bundled.sessionsByWorkspace?["web:ok"]?.map(\.id) == ["s_ok"])
        }

        let warnings = collector.snapshot.filter { $0.category == .http && $0.level == .warning && $0.title.contains("skipped 1 malformed") }
        #expect(warnings.count >= 4)
    }
}
