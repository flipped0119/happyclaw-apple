import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawDemoTesting
import HappyClawKit
import Testing

@Suite("HappyClawDemo · DemoHub & FakeHub")
struct DemoHubTests {
    @Test("Demo fixtures cover every HappyClaw platform domain")
    func demoFixturesCoverAllCoreDomains() {
        #expect(!HappyClawFixtures.workspaces.isEmpty)
        #expect(!HappyClawFixtures.agentProfiles.isEmpty)
        #expect(!HappyClawFixtures.automations.isEmpty)
        #expect(!HappyClawFixtures.workItems.isEmpty)
        #expect(!HappyClawFixtures.memories.isEmpty)
        #expect(!HappyClawFixtures.skills.isEmpty)
        #expect(!HappyClawFixtures.mcpServers.isEmpty)
        #expect(!HappyClawFixtures.plugins.isEmpty)
        #expect(!HappyClawFixtures.channels.isEmpty)
    }

    @Test("标准演示不记录请求；显式采样时仅保留最近 256 条")
    func demoRequestHistoryIsOptInAndBounded() async throws {
        let standard = DemoHub()
        _ = try await standard.makeAPIClient().authStatus()
        #expect(standard.recordedRequests.isEmpty)

        let recording = DemoHub(configuration: .init(recordsRequests: true))
        for index in 0..<300 {
            let url = try #require(URL(string: "\(DemoHub.baseURL.absoluteString)/api/auth/status?sample=\(index)"))
            _ = try await recording.send(URLRequest(url: url))
        }
        let history = recording.recordedRequests
        #expect(history.count == 256)
        #expect(history.first?.url?.query == "sample=44")
        #expect(history.last?.url?.query == "sample=299")
    }

    @Test("标准 DemoHub 首帧解码成功，打开记忆时再读取工作区数据")
    func standardDemoHubBootstrapSucceeds() async throws {
        let hub = DemoHub()
        let bootstrap = try hub.decodeInitialBootstrap()

        #expect(bootstrap.user.username == "demo")
        #expect(bootstrap.capabilities?.hydrate == true)
        #expect(bootstrap.capabilities?.wsResume == true)
        #expect(bootstrap.workspaces.count >= 2)
        let homeJid = try #require(bootstrap.selectedWorkspaceJid)
        #expect(bootstrap.selectedSessionId != nil)
        #expect(!(bootstrap.sessionsByWorkspace[homeJid] ?? []).isEmpty)
        #expect(bootstrap.initialMessages.count == 2)
        #expect(bootstrap.contextUsage.usedTokens == 48_200)
        #expect(!bootstrap.modelSelection.connections.isEmpty)
        #expect(!bootstrap.files.isEmpty)
        #expect(!bootstrap.agentProfiles.isEmpty)
        #expect(!bootstrap.automations.isEmpty)
        #expect(!bootstrap.automationRunsById.isEmpty)
        #expect(!bootstrap.workItems.isEmpty)
        #expect(!bootstrap.skills.isEmpty)
        #expect(bootstrap.audioTranscribeStatus.configured == true)
        let memories = try await hub.makeAPIClient().fetchMemoryItems(workspaceJid: homeJid)
        #expect(!memories.isEmpty)
    }

    @Test("DemoHub serves full REST contract through HappyClawAPIClient without URLSession")
    func demoHubRESTRoundTrips() async throws {
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
        let client = hub.makeAPIClient()

        // 1. Auth & Capabilities
        let status = try await client.authStatus()
        #expect(status.initialized == true)
        let me = try await client.me()
        #expect(me.user.username == "demo")
        #expect(me.capabilities?.hydrate == true)
        #expect(me.capabilities?.wsResume == true)
        #expect(await client.currentCapabilities()?.audio == true)

        // 2. Groups + bundled sessions + agents paging
        let bundled = try await client.fetchWorkspacesWithSessions(includeSessions: true, sessionsLimit: 1)
        #expect(bundled.workspaces.count >= 2)
        let homeJid = try #require(bundled.workspaces.first?.jid)
        #expect(bundled.sessionsByWorkspace?[homeJid]?.count == 1)
        #expect(bundled.sessionPagesByWorkspace?[homeJid]?.hasMore == true)

        let agentsPage = try await client.fetchSessionsPage(workspaceJid: homeJid, limit: 1, offset: 1)
        #expect(agentsPage.sessions.count == 1)
        #expect(agentsPage.total >= 2)

        // 3. Hydrate + messages + turn trace + model selection update/reset
        let sid = try #require(bundled.sessionsByWorkspace?[homeJid]?.first?.id)
        let hydrated = try await client.fetchSessionHydration(workspaceJid: homeJid, sessionId: sid)
        #expect(hydrated.messages.count == 2)
        #expect(hydrated.messages[0].ingestSequence != nil)
        #expect((hydrated.messages[0].ingestSequence ?? 0) < (hydrated.messages[1].ingestSequence ?? 0))
        #expect(hydrated.contextUsage?.usedTokens == 48_200)
        let connections = try #require(hydrated.modelSelection?.connections)
        #expect(connections.count == 3)
        let codexConnection = try #require(connections.first(where: { $0.id == "conn-codex" }))
        #expect(codexConnection.models.first?.model == "gpt-5.4")
        #expect(codexConnection.models.first?.displayName == "GPT-5.4")

        let turnId = try #require(hydrated.messages.last?.turnId)
        let trace = try await client.fetchTurnTrace(chatJid: SessionAddress.runtimeJid(workspaceJid: homeJid, sessionId: sid), turnId: turnId)
        #expect(!trace.resolvedSteps.isEmpty)

        let updatedModel = try await client.updateModelSelection(
            workspaceJid: homeJid,
            sessionId: sid,
            modelConfigId: "conn-anthropic",
            model: "claude-sonnet-4-6",
            effort: "medium"
        )
        #expect(updatedModel.selectedModel == "claude-sonnet-4-6")
        #expect(updatedModel.selectedEffort == "medium")

        let resetModel = try await client.updateModelSelection(
            workspaceJid: homeJid,
            sessionId: sid,
            modelConfigId: nil,
            model: nil,
            effort: nil
        )
        #expect(resetModel.selectedModel == nil)

        // 4. Send message + idempotency 409 dedup conflict
        let send1 = try await client.sendMessage(
            workspaceJid: homeJid,
            sessionId: sid,
            content: "检查 DemoHub 传输",
            clientMessageId: "cid-demo-1",
            retryTransientErrors: false
        )
        #expect(send1.success == true)
        do {
            _ = try await client.sendMessage(
                workspaceJid: homeJid,
                sessionId: sid,
                content: "不同内容复用同一 clientMessageId",
                clientMessageId: "cid-demo-1",
                retryTransientErrors: false
            )
            Issue.record("Expected 409 dedup conflict")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 409)
        }

        // 5. Files, Review (read + download + git + 403 read-only write)
        let files = try await client.fetchFiles(workspaceJid: homeJid)
        #expect(files.contains(where: { $0.path == "ARCHITECTURE.md" }))
        let doc = try await client.fetchFileContent(workspaceJid: homeJid, sessionId: sid, path: "ARCHITECTURE.md")
        #expect(doc.content.contains("工作区阅读演示"))
        let downloaded = try await client.downloadWorkspaceFile(workspaceJid: homeJid, sessionId: sid, path: "ARCHITECTURE.md")
        #expect(String(decoding: downloaded, as: UTF8.self).contains("工作区阅读演示"))
        do {
            try await client.saveFileContent(workspaceJid: homeJid, sessionId: sid, path: "ARCHITECTURE.md", content: "edit")
            Issue.record("Expected 403 read-only error")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 403)
            #expect(error.localizedDescription.contains("只读"))
        }
        let gitStatus = try await client.fetchGitStatus(workspaceJid: homeJid, sessionId: sid, scope: "working")
        #expect(gitStatus.files?.count == 1)
        let gitDiff = try await client.fetchGitDiff(workspaceJid: homeJid, sessionId: sid, file: GitReviewFile(path: "Sources/App.swift"), scope: "working")
        #expect(gitDiff.diff?.contains("HappyClaw") == true)

        // 6. Platform domains & Audio transcription
        #expect(!(try await client.fetchAgentProfiles()).isEmpty)
        let autos = try await client.fetchAutomations()
        #expect(!autos.isEmpty)
        try await client.pauseAutomation(id: autos[0].id)
        try await client.runAutomationNow(id: autos[0].id)
        #expect(!(try await client.fetchAutomationRuns(id: autos[0].id)).isEmpty)

        let workItems = try await client.fetchWorkItems()
        #expect(!workItems.isEmpty)
        let approved = try await client.actOnWorkItem(id: workItems[0].id, approve: true)
        #expect(approved.status == "open")
        #expect(approved.stage == "working")

        let memories = try await client.fetchMemoryItems(workspaceJid: homeJid)
        #expect(!memories.isEmpty)
        let versions = try await client.fetchMemoryVersions(workspaceJid: homeJid, itemId: memories[0].id)
        #expect(versions.versions.count >= 2)

        #expect(!(try await client.fetchSkills()).isEmpty)
        #expect(!(try await client.fetchMcpServers()).isEmpty)
        #expect(!(try await client.fetchPlugins()).isEmpty)
        #expect(!(try await client.fetchChannelAccounts()).isEmpty)
        #expect((try await client.fetchUsageSummary()).totalTokens > 0)
        let monitor = try await client.fetchMonitorStatus()
        #expect(monitor.healthy)
        #expect(monitor == HappyClawFixtures.monitorStatus)
        #expect(monitor.groups.contains { $0.parsedExecutionMode == .host })
        #expect(monitor.groups.contains { $0.parsedExecutionMode == .container })

        let asrStatus = await client.fetchAudioTranscribeStatus()
        #expect(asrStatus.configured == true)
        let wav = PCM16WAVEncoder.encodeWAV(samples: [0.1, -0.1, 0.2, -0.2])
        let transcript = try await client.transcribeAudioOnServer(wavData: wav)
        #expect(!transcript.text.isEmpty)
    }

    @Test("DemoHub streams a full scripted turn over EventTransport and HappyClawWebSocketClient", .timeLimit(.minutes(1)))
    func demoHubStreamsTurnOverEventTransport() async throws {
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
        let api = hub.makeAPIClient()
        let ws = hub.makeWebSocketClient(sleepHandler: { _ in })

        let stream = await ws.events()
        var sawConnected = false
        var sawResumed = false
        var sawRunStarted = false
        var sawToolFacts = false
        var sawTextDelta = false
        var sawRunFinished = false
        var sawAssistantMessage = false
        var sawMessageTrace = false

        var sent = false
        for await event in stream {
            switch event {
            case .connected:
                sawConnected = true
            case let .resumed(_, gap):
                sawResumed = !gap
                if !sent {
                    sent = true
                    _ = try await api.sendMessage(
                        workspaceJid: "web:home",
                        sessionId: "main",
                        content: "验证流式传输",
                        retryTransientErrors: false
                    )
                }
            case .runStarted:
                sawRunStarted = true
            case let .streamEvent(_, payload):
                if payload.eventType == "tool_result", payload.resultFacts?.lines == 4 {
                    sawToolFacts = true
                }
                if payload.eventType == "text_delta", !(payload.text ?? "").isEmpty {
                    sawTextDelta = true
                }
            case .runFinished:
                sawRunFinished = true
            case let .newMessage(_, msg) where msg.isFromMe:
                sawAssistantMessage = true
            case .messageTrace:
                sawMessageTrace = true
                await ws.disconnect()
            default:
                break
            }
        }

        #expect(sawConnected)
        #expect(sawResumed)
        #expect(sawRunStarted)
        #expect(sawToolFacts)
        #expect(sawTextDelta)
        #expect(sawRunFinished)
        #expect(sawAssistantMessage)
        #expect(sawMessageTrace)
    }

    @Test("零延迟演示轮次结束后，同一会话可立刻继续发送且不占用追问队列", .timeLimit(.minutes(1)))
    func zeroDelayDemoTurnsDoNotLeaveSessionBusy() async throws {
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 0))
        let api = hub.makeAPIClient()
        let connection = hub.connect(request: URLRequest(url: DemoHub.baseURL.appendingPathComponent("ws")))
        defer { connection.close() }
        try await connection.open()

        let prompts = (1 ... 16).map { "连续轮次「\($0)」" }
        for prompt in prompts {
            let result = try await api.sendMessage(workspaceJid: "web:home", sessionId: "main", content: prompt, retryTransientErrors: false)
            try #require(result.disposition == "started")
            let runId = try #require(result.runId)
            // 不等待后续消息帧，也不轮询：一收到终态就发下一条。
            try await waitForDemoRunToFinish(runId, on: connection)
        }

        let page = try await api.fetchMessagesPage(workspaceJid: "web:home", sessionId: "main", limit: 50)
        for prompt in prompts {
            let replies = page.messages.filter { $0.sourceKind == "sdk_final" && $0.content.contains(prompt) }
            #expect(replies.count == 1)
        }
        let queue = try await api.fetchFollowUps(chatJid: SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main"))
        #expect(queue.isEmpty)
    }

    @Test("中断演示轮次后，会话释放且下一轮可以开始", .timeLimit(.minutes(1)))
    func interruptedDemoTurnReleasesSession() async throws {
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 60_000))
        let api = hub.makeAPIClient()
        let connection = hub.connect(request: URLRequest(url: DemoHub.baseURL.appendingPathComponent("ws")))
        defer { connection.close() }
        try await connection.open()

        for prompt in ["停止首轮", "停止下一轮"] {
            let result = try await api.sendMessage(workspaceJid: "web:home", sessionId: "main", content: prompt, retryTransientErrors: false)
            try #require(result.disposition == "started")
            let runId = try #require(result.runId)
            try #require(try await api.interruptSession(workspaceJid: "web:home", sessionId: "main"))
            try await waitForDemoRunToFinish(runId, on: connection)
        }
        #expect(try await api.interruptSession(workspaceJid: "web:home", sessionId: "main") == false)
    }

    @Test("关闭演示事件连接后不再交付缓冲帧", .timeLimit(.minutes(1)))
    func closedDemoConnectionDiscardsFrames() async throws {
        let hub = DemoHub()
        let connection = hub.connect(request: URLRequest(url: DemoHub.baseURL.appendingPathComponent("ws")))
        defer { connection.close() }
        try await connection.open() // 入队 ws_resume_ack，但不读取。
        connection.close()
        do {
            _ = try await connection.receive()
            Issue.record("已关闭的连接不应再交付缓冲帧")
        } catch is CancellationError {
            #expect(hub.activeWebSocketConnectionCount == 0)
        }
    }

    private func waitForDemoRunToFinish(_ runId: String, on connection: any EventTransportConnection) async throws {
        for try await frame in connection.frames {
            if case let .text(raw) = frame,
               case let .runFinished(_, finishedRunId) = HappyClawWebSocketClient.parseFrame(raw),
               finishedRunId == runId {
                return
            }
        }
        Issue.record("未收到演示轮次 \(runId) 的终态")
    }

    @Test("DemoHub live-resume reconnect appends away reply and signals gap:true", .timeLimit(.minutes(1)))
    func demoHubLiveResumeReconnect() async throws {
        let hub = DemoHub(configuration: DemoHub.Configuration(
            replyStepDelayMs: 0,
            longHistoryCount: 80,
            simulateLiveResume: true
        ))
        let api = hub.makeAPIClient()
        let ws = hub.makeWebSocketClient(sleepHandler: { _ in })

        let stream = await ws.events()
        var resumedFlags: [Bool] = []
        for await event in stream {
            if case let .resumed(_, gap) = event {
                resumedFlags.append(gap)
                if resumedFlags.count == 1 {
                    await ws.resume()
                } else {
                    await ws.disconnect()
                }
            }
        }

        #expect(resumedFlags == [false, true])
        let page = try await api.fetchMessagesPage(workspaceJid: "web:home", sessionId: "main", limit: 50)
        #expect(page.hasMore == true)
        #expect(page.messages.last?.content == "离开期间的回复 1")
    }

    @Test("Deterministic scrollRestoreScenario seeds >=120 messages and >=3 sessions for #84 R0-7.4")
    func scrollRestoreScenarioFixture() async throws {
        let hub = DemoHub(configuration: .scrollRestoreScenario(messageCount: 120, sessionsPerWorkspace: 3))
        let bootstrap = try hub.decodeInitialBootstrap()
        let homeJid = try #require(bootstrap.selectedWorkspaceJid)
        #expect((bootstrap.sessionsByWorkspace[homeJid]?.count ?? 0) >= 3)
        #expect(bootstrap.initialMessages.count >= 120)

        let api = hub.makeAPIClient()
        let latest = try await api.fetchMessagesPage(workspaceJid: homeJid, sessionId: "main", limit: 50)
        #expect(latest.messages.count == 50)
        #expect(latest.hasMore == true)
        let firstSeq = try #require(latest.messages.first?.ingestSequence)
        let older = try await api.fetchMessagesPage(workspaceJid: homeJid, sessionId: "main", limit: 50, beforeSequence: firstSeq)
        #expect(older.messages.count == 50)
        #expect((older.messages.last?.ingestSequence ?? Int.max) < firstSeq)
    }

    #if DEBUG
    @Test("DEBUG stress fixtures and launch-argument parsing produce large deterministic dataset")
    func debugStressFixturesAndArguments() throws {
        let cfg = DemoHub.Configuration.fromProcessArguments([
            "--demo", "--demo-stress", "--demo-long-history=200", "--demo-live-resume"
        ])
        #expect(cfg.enableStressDataset == true)
        #expect(cfg.longHistoryCount == 200)
        #expect(cfg.simulateLiveResume == true)

        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0, enableStressDataset: true))
        let boot = try hub.decodeInitialBootstrap()
        let wsJid = boot.workspaces[0].jid
        #expect((boot.sessionsByWorkspace[wsJid]?.count ?? 0) == HappyClawStressFixtures.defaultSessionsPerWorkspace)
        #expect(boot.initialMessages.count == HappyClawStressFixtures.defaultMessageCount)
    }
    #endif

    @Test("DemoHub wire JSON keys stay aligned with W7 server contract fixtures")
    func demoHubWireShapeMatchesW7ContractFixtures() async throws {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // HappyClawDemoTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // HappyClawDemo
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let contractDir = repoRoot
            .appendingPathComponent("Packages/HappyClawKit/Tests/HappyClawKitTests/Fixtures/server")

        func fixtureKeys(_ relPath: String) throws -> Set<String> {
            let data = try Data(contentsOf: contractDir.appendingPathComponent(relPath))
            let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return Set(obj.keys).subtracting(["_source"])
        }

        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
        func demoKeys(_ path: String) async throws -> Set<String> {
            let req = URLRequest(url: URL(string: DemoHub.baseURL.absoluteString + path)!)
            let (data, http) = try await hub.send(req)
            #expect(http.statusCode == 200)
            let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return Set(obj.keys)
        }

        #expect(try await demoKeys("/api/groups?include_sessions=1") == (try fixtureKeys("groups.full.json")))
        #expect(try await demoKeys("/api/groups/web:home/agents?limit=1&offset=0") == (try fixtureKeys("agents.page.full.json")))
        #expect(try await demoKeys("/api/groups/web:home/messages?agentId=main&limit=50") == (try fixtureKeys("messages.page.full.json")))
        #expect(try await demoKeys("/api/groups/web:home/sessions/main/hydrate") == (try fixtureKeys("hydrate.full.json")))
        #expect(try await demoKeys("/api/groups/web:home/context-usage?agentId=main") == (try fixtureKeys("context-usage.full.json")))
        #expect(try await demoKeys("/api/follow-ups?chatJid=web:home%23agent:main") == (try fixtureKeys("follow-ups.full.json")))
        #expect(try await demoKeys("/api/automations") == (try fixtureKeys("automations.full.json")))
        #expect(try await demoKeys("/api/work-items?needs=me") == (try fixtureKeys("work-items.full.json")))
    }

    @Test("FakeHub routes by METHOD + path, records requests, and streams scripted WS frames", .timeLimit(.minutes(1)))
    func fakeHubRoutesAndStreams() async throws {
        let hub = FakeHub()
            .register("GET", "/api/auth/status", json: #"{"initialized":true,"hasAdmin":true}"#)
            .register("GET", "/api/groups", json: #"{"groups":{"web:a":{"name":"Alpha","folder":"alpha"}}}"#)

        let client = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok", transport: hub)
        #expect((try await client.authStatus()).initialized == true)
        let groups = try await client.fetchWorkspaces()
        #expect(groups.map(\.jid) == ["web:a"])
        #expect(hub.requestCount(method: "GET", path: "/api/groups") == 1)

        hub.enqueueWebSocketFrame(#"{"type":"ws_resume_ack","afterSeq":0,"latestSeq":5,"replayed":0,"gap":false}"#)
        let ws = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            eventTransport: hub,
            sleepHandler: { _ in }
        )
        var sawAck = false
        for await event in await ws.events() {
            if case let .resumed(replayed, gap) = event {
                sawAck = (replayed == 0 && !gap)
                await ws.disconnect()
            }
        }
        #expect(sawAck)
        #expect(hub.recordedWebSocketRequests.count == 1)
    }

    @Test("DemoHub work-items 路由语义与真实服务端对齐（needs=me 过滤、工作区全量查询、状态筛选与审批/停止流转）", .timeLimit(.minutes(1)))
    func demoHubWorkItemsRoutesMatchServerContract() async throws {
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
        let client = hub.makeAPIClient()

        // GET /api/work-items without needs=me rejects with 400 like real server
        let badReq = URLRequest(url: URL(string: DemoHub.baseURL.absoluteString + "/api/work-items")!)
        let (_, badHTTP) = try await hub.send(badReq)
        #expect(badHTTP.statusCode == 400)

        // GET /api/work-items?needs=me returns only needs-person items (approval + answer)
        let needsMe = try await client.fetchWorkItems()
        #expect(Set(needsMe.map(\.id)) == ["wi-1", "wi-4"])
        #expect(needsMe.allSatisfy { WorkItemPolicy.needsPerson($0) })

        // GET /api/workspaces/:jid/work-items returns running + ended items in updatedAt desc order
        let homeItems = try await client.fetchWorkspaceWorkItems(workspaceJid: "web:home", limit: 50)
        #expect(homeItems.map(\.id) == ["wi-2", "wi-3"])

        let homeOpen = try await client.fetchWorkspaceWorkItems(workspaceJid: "web:home", status: "open", limit: 50)
        #expect(homeOpen.map(\.id) == ["wi-2"])
        let homeEnded = try await client.fetchWorkspaceWorkItems(workspaceJid: "web:home", status: "ended", limit: 50)
        #expect(homeEnded.map(\.id) == ["wi-3"])
        let homeLimited = try await client.fetchWorkspaceWorkItems(workspaceJid: "web:home", limit: 1)
        #expect(homeLimited.map(\.id) == ["wi-2"])

        // Invalid status query returns 400; non-web workspace returns 404
        let invalidStatusReq = URLRequest(url: URL(string: DemoHub.baseURL.absoluteString + "/api/workspaces/web:home/work-items?status=bogus")!)
        let (_, invalidStatusHTTP) = try await hub.send(invalidStatusReq)
        #expect(invalidStatusHTTP.statusCode == 400)

        let nonWebReq = URLRequest(url: URL(string: DemoHub.baseURL.absoluteString + "/api/workspaces/feishu:oc_ops_daily/work-items")!)
        let (_, nonWebHTTP) = try await hub.send(nonWebReq)
        #expect(nonWebHTTP.statusCode == 404)

        // Approving wi-1 transitions to open/working: leaves needs=me, stays in workspace list
        let approved = try await client.actOnWorkItem(id: "wi-1", approve: true)
        #expect(approved.status == "open" && approved.stage == "working")
        #expect(try await client.fetchWorkItems().map(\.id) == ["wi-4"])
        let iosItems = try await client.fetchWorkspaceWorkItems(workspaceJid: "web:ios-redesign", limit: 50)
        #expect(iosItems.first(where: { $0.id == "wi-1" })?.stage == "working")

        // Stopping wi-2 transitions to ended/stopped with consistent timestamps
        let stopped = try await client.actOnWorkItem(id: "wi-2", approve: false)
        #expect(stopped.status == "ended" && stopped.stage == "stopped")
        #expect(stopped.updatedAt == stopped.endedAt)
        let homeEndedAfterStop = try await client.fetchWorkspaceWorkItems(workspaceJid: "web:home", status: "ended", limit: 50)
        #expect(Set(homeEndedAfterStop.map(\.id)) == ["wi-2", "wi-3"])
    }
}

@Suite("HappyClawDemo · background-task folding fixtures")
struct WorkItemFoldingFixturesTests {
    @Test("--demo-work-items seeds workers that fold under their parents, plus one orphan")
    func foldingFixtures() throws {
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0, workItemFolding: true))
        let bootstrap = try hub.decodeInitialBootstrap()
        let jid = WorkItemFoldingFixtures.workspaceJid
        let workspace = try #require(bootstrap.workspaces.first { $0.jid == jid })
        let sessions = bootstrap.sessionsByWorkspace[jid] ?? []
        #expect(sessions.count(where: { $0.sourceKind == "work_item" }) == WorkItemFoldingFixtures.sessions.count)
        // Only the waiting item is in the needs=me bootstrap; the list folds with every item.
        #expect(bootstrap.workItems.contains { $0.id == "wif-5" })
        let rows = SessionFeed.snapshot(workspaces: [workspace], sessions: [jid: sessions], states: [:], scope: .all).rows
        let folded = WorkItemSessionFolding.fold(rows, index: WorkItemSessionFolding.Index(WorkItemFoldingFixtures.workItems))
        #expect(folded.children["\(jid)::main"]?.count == 5)
        #expect(folded.children["\(jid)::sess-design"]?.count == 1)
        #expect(folded.standalone.keys.sorted() == ["\(jid)::wk-orphan"])
    }

    @Test("The default demo has no workers")
    func defaultDemoUnchanged() throws {
        let bootstrap = try DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0)).decodeInitialBootstrap()
        #expect(bootstrap.sessionsByWorkspace.values.joined().allSatisfy { $0.sourceKind != "work_item" })
    }
}

extension DemoHubTests {
    @Test func workspaceIconRoundTrip() async throws {
        let hub = DemoHub()
        let client = hub.makeAPIClient()
        let workspaces = try await client.fetchWorkspaces()
        let ws = try #require(workspaces.first { $0.readOnly != true })
        for value in ["👩🏽‍💻", nil] {
            let echo = try await client.updateWorkspaceIcon(jid: ws.jid, iconEmoji: value)
            #expect(echo == value)
            let rows = try await client.fetchWorkspaces()
            let row = try #require(rows.first { $0.jid == ws.jid })
            #expect(row.iconEmoji == value)
            let bootstrap = try hub.decodeInitialBootstrap()
            #expect(bootstrap.workspaces.first { $0.jid == ws.jid }?.iconEmoji == value)
            let url = DemoHub.baseURL.appendingPathComponent("api/groups")
            let (data, _) = try await hub.send(URLRequest(url: url))
            let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let groups = try #require(payload["groups"] as? [String: [String: Any]])
            #expect(groups[ws.jid]?["icon_emoji"] != nil)
        }
        await #expect(throws: HappyClawAPIError.self) {
            try await client.updateWorkspaceIcon(jid: ws.jid, iconEmoji: String(repeating: "🚀", count: 9))
        }
    }
}
