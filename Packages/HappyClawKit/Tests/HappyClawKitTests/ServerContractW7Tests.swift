import Foundation
import Testing
@testable import HappyClawKit

@Suite("Server contract · W7 capabilities, errors, drift & resilience")
struct ServerContractW7Tests {
    private let baseURL = URL(string: "https://claw.example.com")!
    private let transport = StubHTTPTransport()

    private func makeClient() -> HappyClawAPIClient {
        HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", transport: transport)
    }

    private func jsonResponse(
        for request: URLRequest,
        status: Int = 200,
        headers: [String: String] = [:],
        body: Data
    ) -> (Data, HTTPURLResponse) {
        StubHTTPTransport.response(for: request, status: status, data: body, headers: headers)
    }

    // MARK: - Fixture Manifest & Provenance (#86 Scope)

    @Test("fixture manifest records verified commits, separates proposed contracts, matches disk 1-to-1, and contains no private IPs")
    func fixtureManifestAndProvenance() throws {
        struct Manifest: Decodable {
            struct PinnedCommits: Decodable {
                let main: String
                let appleReady: String
                let integrationLegacy: String
                let prodWorkItemsAndDream: String
                let streamSteps: [String]
                let wsResumeStream: [String]
            }
            struct Entry: Decodable {
                let path: String
                let tier: String
                let route: String
            }
            let serverRepository: String
            let capturedAt: String
            let pinnedCommits: PinnedCommits
            let extractors: [String: String]
            let fixtures: [Entry]
        }

        let manifestData = try ServerFixture.data("manifest.json")
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        #expect(manifest.serverRepository == "flipped0119/happyclaw")
        #expect(manifest.capturedAt.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil)

        let hexPattern = #"^[0-9a-f]{7,40}$"#
        #expect(manifest.pinnedCommits.main.range(of: hexPattern, options: .regularExpression) != nil)
        #expect(manifest.pinnedCommits.appleReady.range(of: hexPattern, options: .regularExpression) != nil)
        #expect(manifest.pinnedCommits.integrationLegacy.range(of: hexPattern, options: .regularExpression) != nil)
        #expect(manifest.pinnedCommits.prodWorkItemsAndDream.range(of: hexPattern, options: .regularExpression) != nil)
        #expect(!manifest.pinnedCommits.streamSteps.isEmpty)
        for sha in manifest.pinnedCommits.streamSteps {
            #expect(sha.range(of: hexPattern, options: .regularExpression) != nil)
        }
        #expect(manifest.pinnedCommits.wsResumeStream == ["29b1c67d", "6f3b6bbd"])
        #expect(manifest.extractors["stream-event-types.json"]?.contains("ci/extract_stream_event_types.py") == true)

        let onDisk = try ServerFixture.allFixtureRelativePaths()
        let listed = manifest.fixtures.map(\.path).sorted()
        #expect(listed == onDisk)

        let validTiers: Set<String> = ["main", "integration", "fault_injection", "proposed"]
        let privateIPPattern = #"\b(?:192\.168\.\d+\.\d+|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d+\.\d+)\b"#
        for entry in manifest.fixtures {
            #expect(validTiers.contains(entry.tier), "Unknown tier \(entry.tier) for \(entry.path)")
            // Forward-looking contracts must stay physically isolated under `proposed/` so they can
            // never be mistaken for deployed `main` / `integration` server fixtures.
            #expect((entry.tier == "proposed") == entry.path.hasPrefix("proposed/"),
                    "Tier/path mismatch for \(entry.path) (tier=\(entry.tier))")
            #expect((entry.tier == "fault_injection") == entry.path.hasPrefix("resilient/"),
                    "Fault-injection tier/path mismatch for \(entry.path) (tier=\(entry.tier))")
            #expect(!entry.route.isEmpty)
            let raw = try ServerFixture.text(entry.path)
            #expect(raw.range(of: privateIPPattern, options: .regularExpression) == nil, "Private IP in \(entry.path)")
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            let source = try #require(obj["_source"] as? String)
            #expect(!source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Missing _source in \(entry.path)")
        }
    }

    // MARK: - R0-4.9 Exhaustive Field-Level Drift Coverage

    @Test("every JSON field in verified contract fixtures is either decoded by the client or explicitly allowlisted as ignored (R0-4.9)")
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

        #expect(try objectKeys("status.full.json") == [
            "activeContainers", "activeHostProcesses", "activeTotal", "maxConcurrentContainers",
            "queueLength", "uptime", "adminHostOnlyMode", "deploymentMode", "claudeCodeVersions", "groups",
        ])
        #expect(try arrayItemKeys("status.full.json", arrayKey: "groups") == [
            "jid", "workspaceName", "workspaceFolder", "sessionId", "sessionName", "executionMode",
            "active", "pendingMessages", "pendingTasks", "containerName", "displayName", "groupFolder",
            "ownerUsername", "selectedProviderId", "selectedProviderName",
        ])
        let statusData = try ServerFixture.payloadData("status.full.json")
        let status = try #require(try JSONSerialization.jsonObject(with: statusData) as? [String: Any])
        let versions = try #require(status["claudeCodeVersions"] as? [String: Any])
        #expect(Set(versions.keys) == ["host", "container", "latest"])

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

        // 8. GET /api/work-items?needs=me item (real server camelCase WorkItemView from src/work-items.ts)
        let workItemDecoded: Set<String> = [
            "id", "seq", "workspaceJid", "agentId", "title", "origin", "originAgentId",
            "mandate", "status", "outcome", "lastReport", "lastSummary", "attention",
            "updatedAt", "endedAt", "stage", "workspaceName", "originSessionName",
        ]
        let workItemIgnored: Set<String> = [
            "workspaceFolder", "channelJid", "sourceMessageId", "sourceRouteJid", "originInputId",
            "attentionMessageId", "approvedAt", "createdAt", "channelName",
        ]
        #expect(try arrayItemKeys("work-items.full.json", arrayKey: "items") == workItemDecoded.union(workItemIgnored))

        // 8b. GET /api/work-items/:id?includeMessages=1&messageLimit=10 detail envelope + item + recentMessages
        #expect(try objectKeys("work-item.detail.full.json") == ["item", "events", "subscriptions", "recentMessages"])
        let workDetailObj = try #require(try JSONSerialization.jsonObject(with: try ServerFixture.data("work-item.detail.full.json")) as? [String: Any])
        let workDetailItem = try #require(workDetailObj["item"] as? [String: Any])
        let workDetailDecoded = workItemDecoded.union(["lastEvidence", "evidenceStatus", "artifacts", "model", "effort"])
        #expect(Set(workDetailItem.keys) == workDetailDecoded.union(workItemIgnored))
        #expect(try arrayItemKeys("work-item.detail.full.json", arrayKey: "recentMessages") == ["id", "role", "senderName", "text", "timestamp"])

        // 8c. GET /api/memory/workspaces/:workspaceJid/dream envelope + config + state + metrics + runs
        #expect(try objectKeys("memory.dream.full.json") == ["workspaceJid", "config", "state", "metrics", "runs"])
        let dreamObj = try #require(try JSONSerialization.jsonObject(with: try ServerFixture.data("memory.dream.full.json")) as? [String: Any])
        let dreamConfig = try #require(dreamObj["config"] as? [String: Any])
        let dreamState = try #require(dreamObj["state"] as? [String: Any])
        let dreamMetrics = try #require(dreamObj["metrics"] as? [String: Any])
        #expect(Set(dreamConfig.keys) == ["enabled", "mode", "minHours", "minSessions", "modelConfigId", "model"])
        #expect(Set(dreamState.keys) == ["lastConsolidatedAt", "lastMessageTimestamp", "lastStoreRevision", "lastStatus", "lastReason", "lastRunId", "running"])
        #expect(Set(dreamMetrics.keys) == [
            "activeMemoryCount", "directoryChars", "directoryMaxEntries", "directoryMaxChars",
            "currentStoreRevision", "pendingSessions", "pendingOwnerMessages", "workspaceBusy", "gate",
        ])
        let dreamRunDecoded: Set<String> = ["id", "workspaceJid", "trigger", "status", "reason", "model", "startedAt", "finishedAt", "summary", "stats", "undoState", "undoneAt"]
        let dreamRunIgnored: Set<String> = ["operations"]
        #expect(try arrayItemKeys("memory.dream.full.json", arrayKey: "runs") == dreamRunDecoded.union(dreamRunIgnored))

        // 9. GET /api/groups/:jid/sessions/:id/hydrate envelope + buildSessionModelSelectionView
        #expect(try objectKeys("hydrate.full.json") == ["messages", "hasMore", "modelSelection", "followUps", "contextUsage"])
        let hydrateObj = try #require(try JSONSerialization.jsonObject(with: try ServerFixture.data("hydrate.full.json")) as? [String: Any])
        let modelSelObj = try #require(hydrateObj["modelSelection"] as? [String: Any])
        #expect(Set(modelSelObj.keys) == ["selectedModelConfigId", "selectedModel", "selectedEffort", "default", "options"])

        // 10. Forward-looking (proposed) GET /api/capabilities feature key parity with ServerCapability.allCases
        #expect(try objectKeys("proposed/capabilities.integration.json") == ["protocolVersion", "features"])
        let capObj = try #require(try JSONSerialization.jsonObject(with: try ServerFixture.data("proposed/capabilities.integration.json")) as? [String: Any])
        let featureKeys = Set((try #require(capObj["features"] as? [String: Bool])).keys)
        #expect(featureKeys == Set(ServerCapability.allCases.map(\.rawValue)))

        // 11. 已上线的 N4a 握手；六个字段均由客户端解码或消费。
        for fixture in ["stream-initial", "same-stream-ok", "restart-ahead", "user-evicted"] {
            #expect(try objectKeys("ws/ack.\(fixture).json") == ["type", "streamId", "afterSeq", "latestSeq", "replayed", "gap"])
        }
    }

    // MARK: - R0-4.8 Exhaustive StreamEventType Classification

    @Test("StreamTurnReducer classifies every verbatim server StreamEventType in shared/stream-event.ts with exact 1-to-1 parity (R0-4.8)")
    func streamEventVocabularyExhaustive() throws {
        struct EventVocabulary: Decodable {
            let commit: String
            let extractedBy: String
            let eventTypes: [String]
        }
        let vocab = try JSONDecoder().decode(EventVocabulary.self, from: try ServerFixture.data("stream-event-types.json"))
        #expect(vocab.commit == "7edbd6a1")
        #expect(vocab.extractedBy.contains("ci/extract_stream_event_types.py"))
        #expect(vocab.eventTypes.count == 28)

        let serverSet = Set(vocab.eventTypes)
        let handled = StreamTurnReducer.handledEventTypes
        let ignored = Set(StreamTurnReducer.intentionallyIgnoredEventTypes.keys)

        // Exact disjoint partition: zero missing server types, zero fabricated non-server types.
        #expect(handled.isDisjoint(with: ignored))
        #expect(handled.union(ignored) == serverSet)

        for eventType in vocab.eventTypes {
            let classification = StreamTurnReducer.classify(eventType: eventType)
            #expect(classification != .unclassified, "Server StreamEventType '\(eventType)' is not classified by StreamTurnReducer")
        }

        // Spot-check all 6 server types that require explicit ignored classification + handled permission_denied.
        for ignoredType in ["memory_recall", "notification", "prompt_suggestion", "raw_sdk_event", "context_audit", "usage_progress"] {
            if case let .intentionallyIgnored(reason) = StreamTurnReducer.classify(eventType: ignoredType) {
                #expect(!reason.isEmpty)
            } else {
                Issue.record("Expected \(ignoredType) to be .intentionallyIgnored")
            }
        }
        #expect(StreamTurnReducer.classify(eventType: "permission_denied") == .handled)

        // Non-server / unknown types must surface as .unclassified (never silently absorbed into contract).
        #expect(StreamTurnReducer.classify(eventType: "text") == .unclassified)
        #expect(StreamTurnReducer.classify(eventType: "brand_new_unclassified_event") == .unclassified)
    }

    // MARK: - R0-4.4 Forward-Looking Server Capability Negotiation (Proposed Contract)

    @Test("proposed contract (forward-looking R0-4.4): capability negotiation, empty-object isDeclared, and undeclared fallback TTL")
    func proposedServerCapabilitiesForwardLookingContract() async throws {
        // 0. Empty JSON `{}` without features/capabilities must decode as isDeclared == false.
        let emptyDecoded = try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8))
        #expect(emptyDecoded.isDeclared == false)
        #expect(emptyDecoded.features.isEmpty)

        // 1. Proposed integration capabilities: all optional features declared true; real /hydrate fixture decodes cleanly.
        let integrationData = try ServerFixture.data("proposed/capabilities.integration.json")
        let hydrateData = try ServerFixture.data("hydrate.full.json")
        transport.handler = { req in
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
        #expect(hydrated.modelSelection?.selectedModelConfigId == "conn_1")
        #expect(hydrated.modelSelection?.selectedModel == "claude-sonnet-5-5")
        #expect(hydrated.modelSelection?.selectedEffort == "high")
        #expect(hydrated.modelSelection?.defaultModelConfigId == "conn_1")
        #expect(hydrated.modelSelection?.options.count == 1)
        #expect(hydrated.contextUsage?.model == "claude-sonnet-5-5")
        #expect(hydrated.contextUsage?.updatedAt == "2026-12-01T10:00:06.000Z")

        // 2. Proposed stock server main capabilities: hydrate=false -> zero network calls to /hydrate.
        let mainCapsData = try ServerFixture.data("proposed/capabilities.main.json")
        let hydrateRequests = LockedBox(0)
        transport.handler = { req in
            if req.url?.path == "/api/capabilities" {
                return self.jsonResponse(for: req, body: mainCapsData)
            }
            if req.url?.path.hasSuffix("/hydrate") == true {
                hydrateRequests.withLock { $0 += 1 }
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
        #expect(hydrateRequests.value == 0)

        // 3. Proposed embedded features on GET /api/auth/me passively populate capabilities.
        let meCapsData = try ServerFixture.data("proposed/me.with-capabilities.json")
        transport.handler = { req in
            self.jsonResponse(for: req, body: meCapsData)
        }
        let meClient = makeClient()
        let me = try await meClient.me()
        #expect(me.capabilities?.wsResume == true)
        #expect(me.capabilities?.hydrate == false)
        #expect(await meClient.currentCapabilities()?.agentsPaging == true)
        #expect(await meClient.isSessionHydrationUnsupported() == true)

        // 4. Current server (404 on /api/capabilities) degrades to .undeclaredFallback, cached only
        //    for undeclaredCapabilitiesTTL so a server upgrade is discovered without re-login.
        let capFetchCount = LockedBox(0)
        let serverUpgraded = LockedBox(false)
        transport.handler = { req in
            capFetchCount.withLock { $0 += 1 }
            if serverUpgraded.value {
                return self.jsonResponse(for: req, body: integrationData)
            }
            return self.jsonResponse(for: req, status: 404, body: Data("404 Not Found".utf8))
        }
        let legacyClient = makeClient()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let fallback1 = await legacyClient.fetchCapabilities(now: { t0 })
        #expect(fallback1 == .undeclaredFallback)
        #expect(fallback1.isDeclared == false)
        #expect(capFetchCount.value == 1)

        // Within TTL (60s < 300s): cached fallback reused with zero network requests.
        let fallback2 = await legacyClient.fetchCapabilities(now: { t0.addingTimeInterval(60) })
        #expect(fallback2 == .undeclaredFallback)
        #expect(capFetchCount.value == 1)

        // Past TTL (301s >= 300s) after server upgrade: re-queries and adopts declared capabilities.
        serverUpgraded.value = true
        let upgraded = await legacyClient.fetchCapabilities(now: { t0.addingTimeInterval(301) })
        #expect(upgraded.isDeclared == true)
        #expect(upgraded.hydrate == true)
        #expect(capFetchCount.value == 2)
    }

    // MARK: - R0-4.2 Hydrate Same-Timestamp Reversal & Work Items Fixture

    @Test("hydrate page with identical timestamps and no ingest_sequence reverses to oldest-first (R0-4.2)")
    func hydrateSameTimestampOrdering() async throws {
        let body = try ServerFixture.data("hydrate.same-timestamp.json")
        transport.handler = { req in
            self.jsonResponse(for: req, body: body)
        }
        let hydrated = try await makeClient().fetchSessionHydration(workspaceJid: "web:ws-a", sessionId: "s1")
        #expect(hydrated.messages.map(\.id) == ["tg_first", "tg_second"])
    }

    @Test("work-items (full): real camelCase WorkItemView decodes approval, delegated origin, team origin, and attention")
    func workItemsFull() async throws {
        let body = try ServerFixture.data("work-items.full.json")
        transport.handler = { req in
            #expect(req.url?.path == "/api/work-items")
            return self.jsonResponse(for: req, body: body)
        }
        let items = try await makeClient().fetchWorkItems()
        #expect(items.map(\.id) == ["wi_approval_1", "wi_answer_2"])
        #expect(items[0].needsApproval == true)
        #expect(items[0].isDelegated == true)
        #expect(items[0].originAgentId == "s_parent")
        #expect(items[0].workspaceJid == "web:ws-a")
        #expect(items[0].agentId == "s1")
        #expect(items[0].seq == 14)
        #expect(items[1].isOpen == true)
        #expect(items[1].isDelegated == false)
        #expect(items[1].stage == "answer")
        #expect(items[1].attention == "请确认本次是否合入 release/2.0 分支？")
    }

    // MARK: - R0-4.10 Error Envelope: Real Server Shapes, Retry-After (Header & retry_after_seconds), 403 vs 404

    @Test("real server error envelopes parse status-only 409/403/404, TOO_MANY_ATTEMPTS retry_after_seconds, Retry-After header, and structured codes (R0-4.10)")
    func errorEnvelopeCodesAndRetryAfter() async throws {
        let client = makeClient()

        // 1. Real server main POST /api/messages 409 (src/web.ts DEDUP_CONFLICT: status-only { error }, no code).
        let dedupBody = try ServerFixture.payloadData("errors/dedup-conflict.json")
        transport.handler = { req in self.jsonResponse(for: req, status: 409, body: dedupBody) }
        do {
            _ = try await client.sendMessage(workspaceJid: "web:ws-a", sessionId: "s1", content: "hi", retryTransientErrors: false)
            Issue.record("Expected 409 dedup conflict")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 409)
            #expect(error.code == nil)
            #expect(error.extraFields.isEmpty)
            #expect(HappyClawAPIClient.isRetryableSendError(error) == false)
        }

        // 2. Real server main auth 429 (src/routes/auth.ts tooManyAttemptsResponse: code TOO_MANY_ATTEMPTS + retry_after_seconds, WITHOUT HTTP header).
        let rateBody = try ServerFixture.payloadData("errors/too-many-attempts.json")
        transport.handler = { req in self.jsonResponse(for: req, status: 429, body: rateBody) }
        do {
            _ = try await client.login(username: "alice", password: "wrong")
            Issue.record("Expected TOO_MANY_ATTEMPTS")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 429)
            #expect(error.knownCode == .tooManyAttempts)
            #expect(error.retryAfter == 30)
            #expect(error.extraFields == ["retry_after_seconds": .number(30)])
            #expect(HappyClawAPIClient.isRetryableSendError(error) == true)
            #expect(HappyClawAPIClient.retryDelay(for: error, fallback: .seconds(2)) == .seconds(30))
            #expect(HappyClawAPIClient.retryDelay(for: error, fallback: .seconds(60)) == .seconds(60))
            #expect(HappyClawAPIClient.retryDelay(for: error, fallback: .seconds(2), maxDelay: .seconds(15)) == .seconds(15))
        }

        // 3. HTTP Retry-After header takes precedence over body; also verify RFC 9110 HTTP-date parsing.
        transport.handler = { req in
            self.jsonResponse(for: req, status: 429, headers: ["Retry-After": "45"], body: rateBody)
        }
        do {
            _ = try await client.login(username: "alice", password: "wrong")
            Issue.record("Expected 429 with header")
        } catch let error as HappyClawAPIError {
            #expect(error.retryAfter == 45)
        }
        let fixedNow = Date(timeIntervalSince1970: 1_796_100_000) // Tue, 01 Dec 2026 04:40:00 GMT
        let futureHeader = "Tue, 01 Dec 2026 04:41:00 GMT"
        #expect(HappyClawAPIError.parseRetryAfterHeader(futureHeader, now: fixedNow) == 60)
        #expect(HappyClawAPIError.parseRetryAfterHeader("-5", now: fixedNow) == nil)

        // 4. Real server main 403 (status-only) & 403 with structured code HOST_MOUNT_ADMIN_REQUIRED.
        let forbiddenBody = try ServerFixture.payloadData("errors/forbidden.json")
        transport.handler = { req in self.jsonResponse(for: req, status: 403, body: forbiddenBody) }
        do {
            _ = try await client.fetchMessagesPage(workspaceJid: "web:ws-other", sessionId: "s1")
            Issue.record("Expected 403")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 403)
            #expect(error.code == nil)
            #expect(HappyClawAPIClient.isRetryableSendError(error) == false)
        }

        let hostMountBody = try ServerFixture.payloadData("errors/host-mount-admin-required.json")
        transport.handler = { req in self.jsonResponse(for: req, status: 403, body: hostMountBody) }
        do {
            _ = try await client.fetchMessagesPage(workspaceJid: "web:ws-host", sessionId: "s1")
            Issue.record("Expected 403 HOST_MOUNT_ADMIN_REQUIRED")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 403)
            #expect(error.knownCode == .hostMountAdminRequired)
            #expect(HappyClawAPIClient.isRetryableSendError(error) == false)
        }

        // 5. Real apple-ready /hydrate 404 ({ error: "Agent not found" }) must NOT mark /hydrate unsupported.
        let notFoundBody = try ServerFixture.payloadData("errors/session-not-found.json")
        transport.handler = { req in self.jsonResponse(for: req, status: 404, body: notFoundBody) }
        do {
            _ = try await client.fetchSessionHydration(workspaceJid: "web:ws-a", sessionId: "s_deleted")
            Issue.record("Expected 404 Agent not found")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 404)
            #expect(await client.isSessionHydrationUnsupported() == false)
        }
    }

    // MARK: - R0-4.11 Per-Element Resilient REST Array Decoding

    @Test("REST arrays decode per element, preserve valid peers, and log dropped count to Diagnostics (R0-4.11)")
    func resilientPerElementDecodingREST() async throws {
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
            transport.handler = { req in self.jsonResponse(for: req, body: msgData) }
            let page = try await client.fetchMessagesPage(workspaceJid: "web:ws-a", sessionId: "s1")
            #expect(page.messages.map(\.id) == ["m_valid_1", "m_valid_2"])

            // 2. Follow-ups with 1 valid + 1 malformed element.
            let fuData = try ServerFixture.data("resilient/follow-ups.one-malformed.json")
            transport.handler = { req in self.jsonResponse(for: req, body: fuData) }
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
            transport.handler = { req in self.jsonResponse(for: req, body: groupsMalformed) }
            let bundled = try await client.fetchWorkspacesWithSessions(includeSessions: true)
            #expect(bundled.workspaces.map(\.jid) == ["web:ok"])
            #expect(bundled.sessionsByWorkspace?["web:ok"]?.map(\.id) == ["s_ok"])
        }

        let warnings = collector.snapshot.filter { $0.category == .http && $0.level == .warning && $0.title.contains("skipped 1 malformed") }
        #expect(warnings.count >= 4)
    }
}
