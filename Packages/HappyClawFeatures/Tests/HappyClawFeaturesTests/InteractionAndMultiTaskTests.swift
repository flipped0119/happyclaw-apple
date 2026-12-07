import Foundation
import Testing
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
@testable import HappyClawFeatures

@Suite("InteractionPolicies, MultiTask & AssistantIcons", .serialized)
struct InteractionAndMultiTaskTests {

    // MARK: - #7 macOS .hiddenTitleBar Traffic-Light Clearance

    @Test("macOS hiddenTitleBar clearance reserves safe top inset and collapsed-sidebar leading inset")
    func macTitleBarClearancePolicy() {
        #expect(HCMacTitleBarInsetPolicy.sidebarTopClearance >= 28)
        #expect(HCMacTitleBarInsetPolicy.detailLeadingInset(isSidebarCollapsed: false) == 0)
        #expect(HCMacTitleBarInsetPolicy.detailLeadingInset(isSidebarCollapsed: true) >= 70)
    }

    // MARK: - #8 Claude Collapsible Tool Trace Summary

    @Test("Settled turn with >=3 tool calls collapses to compact pill with optional duration; streaming stays expanded")
    func toolTraceSummaryPolicy() {
        let threeTools: [StreamingStep] = [
            StreamingStep(id: "t1", kind: .tool, status: .done, title: "Read", durationMs: 400, toolName: "Read"),
            StreamingStep(id: "t2", kind: .tool, status: .done, title: "Grep", durationMs: 800, toolName: "Grep"),
            StreamingStep(id: "t3", kind: .tool, status: .done, title: "Edit", durationMs: 1200, toolName: "Edit"),
        ]
        let settled = HCToolTraceSummaryPolicy.summarize(steps: threeTools, thinkingDurationMs: nil, isStreaming: false)
        #expect(settled.isCompactPill == true)
        #expect(settled.toolStepCount == 3)
        #expect(settled.totalDurationMs == 2400)
        #expect(settled.label == "已执行 3 步 · 2.4s")

        // No duration data omits duration suffix cleanly
        let noDurationTools: [StreamingStep] = [
            StreamingStep(id: "a", kind: .tool, status: .done, title: "Read", toolName: "Read"),
            StreamingStep(id: "b", kind: .tool, status: .done, title: "Grep", toolName: "Grep"),
            StreamingStep(id: "c", kind: .tool, status: .done, title: "Bash", toolName: "Bash"),
        ]
        let noDur = HCToolTraceSummaryPolicy.summarize(steps: noDurationTools, thinkingDurationMs: nil, isStreaming: false)
        #expect(noDur.isCompactPill == true)
        #expect(noDur.label == "已执行 3 步")

        // Live streaming MUST NOT collapse into settled pill
        let streaming = HCToolTraceSummaryPolicy.summarize(steps: threeTools, thinkingDurationMs: nil, isStreaming: true)
        #expect(streaming.isCompactPill == false)

        // Fewer than 3 tools keeps standard header
        let twoTools = Array(threeTools.prefix(2))
        let small = HCToolTraceSummaryPolicy.summarize(steps: twoTools, thinkingDurationMs: 1500, isStreaming: false)
        #expect(small.isCompactPill == false)
    }

    // MARK: - #9 Telegram Swipe-Left-to-Quote Policy

    @Test("Swipe-left-to-quote ignores vertical scroll and rightward edge-back, engages only on dominant leftward drag")
    func swipeToQuotePolicy() {
        // Vertical scroll must never engage
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -15, height: 40)) == false)
        // Rightward swipe (iOS back gesture) must never engage
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: 50, height: 2)) == false)
        // Small jitter must not engage
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -6, height: 0)) == false)
        // Clear horizontal leftward drag engages
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -24, height: 4)) == true)

        // Rubber-band damping caps at maxDragOffset and crosses trigger threshold properly
        let light = HCSwipeToQuotePolicy.dampedOffset(for: -30)
        #expect(light == -30)
        #expect(HCSwipeToQuotePolicy.didReachTrigger(offset: light) == false)

        let hard = HCSwipeToQuotePolicy.dampedOffset(for: -200)
        #expect(hard == HCSwipeToQuotePolicy.maxDragOffset)
        #expect(HCSwipeToQuotePolicy.didReachTrigger(offset: hard) == true)
    }

    // MARK: - #10 Multi-Task Delegated Work Items & Feed Noise Filtering

    @Test("sessionDelegations shows open items always and ended items only until next human message, ignoring synthetic inputs")
    func multiTaskSessionDelegationsAndFeedNoiseFilter() throws {
        let openItem = WorkItem(
            id: "wi-open",
            title: "重构测试套件",
            status: "open",
            summary: "正在运行单测",
            updatedAt: "2026-12-06T10:00:00Z",
            workspaceJid: "web:ws1",
            agentId: "worker-1",
            stage: "working",
            origin: "delegated",
            originAgentId: "sess-main",
            seq: 1
        )
        let endedBeforeHuman = WorkItem(
            id: "wi-old-ended",
            title: "旧任务",
            status: "ended",
            summary: "已完成",
            updatedAt: "2026-12-06T09:00:00Z",
            workspaceJid: "web:ws1",
            agentId: "worker-2",
            stage: "ready",
            origin: "delegated",
            originAgentId: "sess-main",
            endedAt: "2026-12-06T09:00:00Z",
            seq: 2
        )
        let endedAfterHuman = WorkItem(
            id: "wi-new-ended",
            title: "刚完成的任务",
            status: "ended",
            summary: "全部绿灯",
            updatedAt: "2026-12-06T10:05:00Z",
            workspaceJid: "web:ws1",
            agentId: "worker-3",
            stage: "ready",
            origin: "delegated",
            originAgentId: "sess-main",
            endedAt: "2026-12-06T10:05:00Z",
            seq: 3
        )
        let otherSessionItem = WorkItem(
            id: "wi-other",
            title: "其他会话的任务",
            status: "open",
            origin: "delegated",
            originAgentId: "sess-other",
            seq: 4
        )
        let teamItem = WorkItem(
            id: "wi-team",
            title: "团队模式任务",
            status: "open",
            origin: "team",
            originAgentId: "sess-main",
            seq: 5
        )

        let messages = [
            ChatMessage(id: "m1", chatJid: "web:ws1#agent:sess-main", sender: "user1", senderName: "我", content: "派个任务", timestamp: "2026-12-06T10:00:00Z", isFromMe: false),
            ChatMessage(id: "m2", chatJid: "web:ws1#agent:sess-main", sender: "user1", senderName: "我", content: "合成回报", timestamp: "2026-12-06T10:10:00Z", isFromMe: false, sourceKind: "work_item_input"),
            ChatMessage(id: "m3", chatJid: "web:ws1#agent:sess-main", sender: "__system__", senderName: "System", content: "系统消息", timestamp: "2026-12-06T10:12:00Z", isFromMe: false),
        ]

        // lastPersonMessageAt skips work_item_input & __system__, landing on 10:00:00Z
        let personAt = HCMultiTaskDelegationPolicy.lastPersonMessageAt(in: messages)
        #expect(personAt == HCMultiTaskDelegationPolicy.parseISO8601("2026-12-06T10:00:00Z"))

        let filtered = HCMultiTaskDelegationPolicy.sessionDelegations(
            items: [teamItem, otherSessionItem, endedAfterHuman, endedBeforeHuman, openItem],
            sessionId: "sess-main",
            personWroteAt: personAt
        )
        #expect(filtered.map(\.id) == ["wi-open", "wi-new-ended"])

        // Feed noise reduction hides work_item sessions unless searching
        let normalSession = SessionInfo(id: "s1", name: "主对话", createdAt: "2026-12-06T09:00:00Z", sourceKind: "user")
        let workerSession = SessionInfo(id: "w1", name: "后台 Worker", createdAt: "2026-12-06T09:00:00Z", sourceKind: "work_item")
        #expect(HCMultiTaskDelegationPolicy.shouldShowSessionInFeed(normalSession, isSearching: false) == true)
        #expect(HCMultiTaskDelegationPolicy.shouldShowSessionInFeed(workerSession, isSearching: false) == false)
        #expect(HCMultiTaskDelegationPolicy.shouldShowSessionInFeed(workerSession, isSearching: true) == true)

        // WorkItem decodes snake_case & camelCase payload cleanly
        let json = """
        {
          "id": "wi-42",
          "title": "CI 验证",
          "status": "open",
          "origin": "delegated",
          "origin_agent_id": "sess-main",
          "workspace_jid": "web:ws1",
          "agent_id": "worker-42",
          "last_summary": "构建中",
          "stage": "working",
          "seq": 7
        }
        """
        let decoded = try JSONDecoder().decode(WorkItem.self, from: Data(json.utf8))
        #expect(decoded.isDelegated == true)
        #expect(decoded.originAgentId == "sess-main")
        #expect(decoded.workspaceJid == "web:ws1")
        #expect(decoded.agentId == "worker-42")
        #expect(decoded.summary == "构建中")
        #expect(decoded.seq == 7)
    }

    @Test("Delegated work items propagate into systemActivityStates for Dynamic Island Live Activities")
    @MainActor
    func delegatedWorkItemsSyncToLiveActivityStates() throws {
        final class LocalCredStore: CredentialStoring, @unchecked Sendable {
            func load() -> ServerCredentials? { nil }
            func save(_ credentials: ServerCredentials) throws {}
            func clear() {}
        }
        let suite = "happyclaw.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: LocalCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.enterDemoMode()
        let demo = store.currentOwner
        demo.workspaces = [WorkspaceGroup(jid: "web:multi", name: "多任务空间", folder: "multi", workMode: "multi")]
        demo.workspaceWorkItemsByJid["web:multi"] = [
            WorkItem(
                id: "wi-live",
                title: "跑端到端回归",
                status: "open",
                summary: "执行中",
                updatedAt: "2026-12-06T11:00:00Z",
                workspaceJid: "web:multi",
                agentId: "worker-live",
                stage: "working",
                origin: "delegated",
                originAgentId: "sess-1",
                seq: 1
            ),
            WorkItem(
                id: "wi-blocked",
                title: "等待确认方案",
                status: "open",
                updatedAt: "2026-12-06T11:01:00Z",
                workspaceJid: "web:multi",
                agentId: "worker-blocked",
                stage: "blocked",
                origin: "delegated",
                originAgentId: "sess-1",
                seq: 2
            ),
        ]

        let states = demo.systemActivityStates
        let runningActivity = states.first(where: { $0.key == "workitem:wi-live" })
        #expect(runningActivity?.running == true)
        #expect(runningActivity?.session == "跑端到端回归")
        #expect(runningActivity?.needsAnswer == false)

        let blockedActivity = states.first(where: { $0.key == "workitem:wi-blocked" })
        #expect(blockedActivity?.running == true)
        #expect(blockedActivity?.needsAnswer == true)

        // Ended-ready historical items must NOT pollute Live Activities, and active list is capped at 6
        var manyItems: [WorkItem] = [
            WorkItem(id: "wi-done-old", title: "历史完成", status: "ended", updatedAt: "2026-12-06T08:00:00Z", workspaceJid: "web:multi", agentId: "w-done", stage: "ready", origin: "delegated", originAgentId: "sess-1", endedAt: "2026-12-06T08:00:00Z", seq: 0),
        ]
        for idx in 1...8 {
            manyItems.append(
                WorkItem(id: "wi-open-\(idx)", title: "任务 \(idx)", status: "open", updatedAt: "2026-12-06T11:0\(idx):00Z", workspaceJid: "web:multi", agentId: "w-\(idx)", stage: "working", origin: "delegated", originAgentId: "sess-1", seq: idx)
            )
        }
        demo.workspaceWorkItemsByJid["web:multi"] = manyItems
        let cappedActivities = demo.systemActivityStates.filter { $0.key.hasPrefix("workitem:") }
        #expect(cappedActivities.contains(where: { $0.key == "workitem:wi-done-old" }) == false)
        #expect(cappedActivities.count == 6)
    }

    @Test("loadWorkspaceWorkItems surfaces non-cancel errors, signs out on 401, and rejects stale out-of-order responses")
    @MainActor
    func loadWorkspaceWorkItemsErrorHandlingAndOutOfOrderGuard() async throws {
        final class LocalCredStore: CredentialStoring, @unchecked Sendable {
            func load() -> ServerCredentials? { nil }
            func save(_ credentials: ServerCredentials) throws {}
            func clear() {}
        }
        final class WorkItemMockProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async throws -> (Int, String))?
            private var loadingTask: Task<Void, Never>?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let handler = Self.handler
                let req = request
                loadingTask = Task { @Sendable [self] in
                    do {
                        let (status, body) = try await handler?(req) ?? (500, "{}")
                        guard !Task.isCancelled else { return }
                        let resp = HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocol(self, didLoad: Data(body.utf8))
                        client?.urlProtocolDidFinishLoading(self)
                    } catch {
                        client?.urlProtocol(self, didFailWithError: error)
                    }
                }
            }
            override func stopLoading() { loadingTask?.cancel() }
        }
        actor RequestCounter {
            private var count = 0
            func next() -> Int { count += 1; return count }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [WorkItemMockProtocol.self]
        let suite = "happyclaw.wi.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            WorkItemMockProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let store = AppStore(
            keychain: LocalCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: cfg),
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example", username: "alice")
        store.currentUser = UserPublic(id: "alice", username: "alice", role: "admin")
        store.connectionState = .connected(demo: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example")!, sessionToken: "tok", session: store.urlSession, enableResponseCache: false)
        store.workspaces = [WorkspaceGroup(jid: "web:multi", name: "多任务", folder: "multi", workMode: "multi")]

        // 1. 500 error records observable error in workItemsErrorByJid
        WorkItemMockProtocol.handler = { req in
            let query = req.url?.query ?? ""
            #expect(query.contains("limit=50"))
            return (500, #"{"error":"数据库繁忙"}"#)
        }
        await store.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true)
        #expect(store.workItemsErrorByJid["web:multi"]?.contains("数据库繁忙") == true)

        // 2. Out-of-order response guard: older slow request must NOT overwrite newer fast request
        let counter = RequestCounter()
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        WorkItemMockProtocol.handler = { _ in
            let n = await counter.next()
            if n == 1 {
                firstStarted.continuation.yield(())
                for await _ in releaseFirst.stream { break }
                return (200, #"{"items":[{"id":"wi-stale","title":"旧结果","status":"open","origin":"delegated","origin_agent_id":"s1","workspace_jid":"web:multi"}]}"#)
            }
            return (200, #"{"items":[{"id":"wi-fresh","title":"新结果","status":"open","origin":"delegated","origin_agent_id":"s1","workspace_jid":"web:multi"}]}"#)
        }
        let firstLoad = Task { await store.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true) }
        for await _ in firstStarted.stream { break }
        await store.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true)
        releaseFirst.continuation.yield(())
        await firstLoad.value
        #expect(store.workspaceWorkItemsByJid["web:multi"]?.map(\.id) == ["wi-fresh"])
        #expect(store.workItemsErrorByJid["web:multi"] == nil)

        // 2b. Trailing-edge throttle: a call arriving inside the throttle window runs once the window closes
        store.workItemsThrottleInterval = 0.05
        let trailingCounter = RequestCounter()
        WorkItemMockProtocol.handler = { _ in
            let n = await trailingCounter.next()
            return (200, #"{"items":[{"id":"wi-t-\#(n)","title":"Trailing \#(n)","status":"open","origin":"delegated","origin_agent_id":"s1","workspace_jid":"web:multi"}]}"#)
        }
        await store.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true)
        #expect(store.workspaceWorkItemsByJid["web:multi"]?.map(\.id) == ["wi-t-1"])
        // Second call inside 50ms window schedules trailing refresh instead of dropping forever
        await store.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: false)
        if let trailingTask = store.workItemsTrailingTaskByJid["web:multi"] {
            await trailingTask.value
        }
        #expect(store.workspaceWorkItemsByJid["web:multi"]?.map(\.id) == ["wi-t-2"])

        // 3. 401 unauthorized triggers unified sign-out
        WorkItemMockProtocol.handler = { _ in (401, #"{"error":"Unauthorized"}"#) }
        await store.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true)
        // The expired session is replaced; its replacement starts signed out and explains why.
        let expired = store.currentOwner
        #expect(expired !== store && store.session.hasEnded)
        if case .signedOut = expired.connectionState {
            #expect(expired.authError != nil)
        } else {
            Issue.record("Expected 401 to end the session as expired")
        }
    }

    // MARK: - #11 Assistant Icon Style Presets & Persistence

    @Test("HCAssistantIconStyle presets include classic, baby (奶娃), hermes, persona and decode safely from legacy JSON")
    func assistantIconStylePresetsAndPersistence() throws {
        #expect(HCAssistantIconStyle.allCases.count == 6)
        #expect(HCAssistantIconStyle.baby.displayName == "奶娃")
        #expect(AppearancePreferences().assistantIconStyle == .classic)

        // Round-trip encoding/decoding preserves chosen icon style
        var prefs = AppearancePreferences()
        prefs.assistantIconStyle = .baby
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppearancePreferences.self, from: encoded)
        #expect(decoded.assistantIconStyle == .baby)

        // Legacy payload missing assistantIconStyle gracefully falls back to .classic
        let legacyJSON = #"{"colorScheme":"orange","appearanceMode":"dark"}"#
        let legacy = try JSONDecoder().decode(AppearancePreferences.self, from: Data(legacyJSON.utf8))
        #expect(legacy.assistantIconStyle == .classic)

        // HappyClawPalette forwards assistantIconStyle cleanly
        let palette = HappyClawPalette(scheme: .neutral, isDark: true, useAnthropicSerif: false, assistantIconStyle: .baby)
        #expect(palette.assistantIconStyle == .baby)
    }

    @Test("UnifiedFeedOrdering ranks home workspace ahead of secondary workspaces when timestamps tie")
    func unifiedFeedPrefersHomeWorkspaceOnTimestampTie() {
        let home = WorkspaceGroup(jid: "web:home", name: "HappyClaw 主工作区", folder: "home", isHome: true)
        let feishu = WorkspaceGroup(jid: "feishu:oc_ops_daily", name: "飞书运维群", folder: "feishu-ops", isHome: false)
        let secondary = WorkspaceGroup(jid: "web:ios-redesign", name: "iOS 26 重构", folder: "ios-redesign", isHome: nil)

        let tiedMain = SessionInfo(
            id: "main",
            name: "主对话",
            createdAt: "2026-12-07T08:00:00Z",
            lastActiveAt: "2026-12-07T09:00:00Z"
        )
        let newerSecondary = SessionInfo(
            id: "hot",
            name: "刚刚活跃",
            createdAt: "2026-12-07T08:00:00Z",
            lastActiveAt: "2026-12-07T10:00:00Z"
        )
        let pinnedSecondary = SessionInfo(
            id: "pinned",
            name: "置顶话题",
            createdAt: "2026-12-07T07:00:00Z",
            lastActiveAt: "2026-12-07T07:00:00Z",
            pinnedAt: "2026-12-07T08:30:00Z"
        )

        let entries: [(ws: WorkspaceGroup, session: SessionInfo, id: String)] = [
            (feishu, tiedMain, "\(feishu.jid)#agent:\(tiedMain.id)"),
            (secondary, tiedMain, "\(secondary.jid)#agent:\(tiedMain.id)"),
            (home, tiedMain, "\(home.jid)#agent:\(tiedMain.id)"),
            (feishu, newerSecondary, "\(feishu.jid)#agent:\(newerSecondary.id)"),
            (secondary, pinnedSecondary, "\(secondary.jid)#agent:\(pinnedSecondary.id)"),
        ]

        let sorted = entries.sorted { lhs, rhs in
            UnifiedFeedOrdering.precedes(
                lhsWorkspace: lhs.ws,
                lhsSession: lhs.session,
                lhsId: lhs.id,
                rhsWorkspace: rhs.ws,
                rhsSession: rhs.session,
                rhsId: rhs.id
            )
        }

        // Pinned first, then most recent timestamp, then home workspace ahead of lexicographically earlier non-home JIDs.
        #expect(sorted.map(\.id) == [
            "web:ios-redesign#agent:pinned",
            "feishu:oc_ops_daily#agent:hot",
            "web:home#agent:main",
            "feishu:oc_ops_daily#agent:main",
            "web:ios-redesign#agent:main",
        ])
    }
}
