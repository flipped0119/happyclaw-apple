import Foundation
import HappyClawChatUI
import Testing
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
@testable import HappyClawFeatures

@Suite("InteractionPolicies, MultiTask & AssistantIcons")
struct InteractionAndMultiTaskTests {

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
        #expect(settled.label == "读取 1 个文件、搜索 1 次、修改 1 个文件 · 2.4s")

        // No duration data omits duration suffix cleanly
        let noDurationTools: [StreamingStep] = [
            StreamingStep(id: "a", kind: .tool, status: .done, title: "Read", toolName: "Read"),
            StreamingStep(id: "b", kind: .tool, status: .done, title: "Grep", toolName: "Grep"),
            StreamingStep(id: "c", kind: .tool, status: .done, title: "Bash", toolName: "Bash"),
        ]
        let noDur = HCToolTraceSummaryPolicy.summarize(steps: noDurationTools, thinkingDurationMs: nil, isStreaming: false)
        #expect(noDur.isCompactPill == true)
        #expect(noDur.label == "读取 1 个文件、搜索 1 次、运行 1 条命令")
        let reads = (0..<4).map { StreamingStep(id: "r\($0)", kind: .tool, status: .done, title: "Read", toolName: "Read") }
            + [StreamingStep(id: "x", kind: .tool, status: .done, title: "mcp__home__get", toolName: "mcp__home__get")]
        #expect(HCToolActivityDescriber.describe(reads) == "读取 4 个文件、调用 1 个扩展工具")

        // Live streaming MUST NOT collapse into settled pill
        let streaming = HCToolTraceSummaryPolicy.summarize(steps: threeTools, thinkingDurationMs: nil, isStreaming: true)
        #expect(streaming.isCompactPill == false)

        // Fewer than 3 tools keeps standard header
        let twoTools = Array(threeTools.prefix(2))
        let small = HCToolTraceSummaryPolicy.summarize(steps: twoTools, thinkingDurationMs: 1500, isStreaming: false)
        #expect(small.isCompactPill == false)
    }

    // MARK: - #9 Telegram Swipe-Left-to-Quote Policy

    @Test("Swipe-left-to-quote ignores vertical scroll, diagonal one-handed thumb flings, and rightward edge-back; engages only on dominant leftward drag")
    func swipeToQuotePolicy() {
        #expect(HCSwipeToQuotePolicy.activationDistance == 8)
        #expect(HCSwipeToQuotePolicy.horizontalDominanceRatio == 2.0)

        // Vertical scroll must never engage
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -15, height: 40)) == false)
        // One-handed thumb vertical flings arcing slightly left must never engage
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -10, height: 12)) == false)
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -8, height: 6)) == false)
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -14, height: 8)) == false)
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -10, height: 5)) == false)
        // Rightward swipe (iOS back gesture) must never engage
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: 50, height: 2)) == false)
        // Small horizontal jitter at or below activationDistance must not engage
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -3, height: 0)) == false)
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -8, height: 0)) == false)
        // Deliberate slow leftward swipe near UIKit's ~10 pt pan hysteresis (15° angle) engages
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -9.6, height: 2.6)) == true)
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

    @Test func swipeToQuoteLeavesDragsThatStartInSidewaysScrollersAlone() {
        let table = CGRect(x: 16, y: 120, width: 320, height: 200)
        let leftDrag = CGSize(width: -60, height: 2)
        // Scrolling a table (or code, a formula) left is that scroll view's drag, not a quote.
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: leftDrag, startLocation: CGPoint(x: 200, y: 200), excluded: [table]) == false)
        // The same drag on the prose around it still quotes.
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: leftDrag, startLocation: CGPoint(x: 200, y: 60), excluded: [table]) == true)
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: leftDrag, startLocation: CGPoint(x: 200, y: 200), excluded: []) == true)
        // Outside an excluded area the usual rules still apply.
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -15, height: 40), startLocation: .zero, excluded: [table]) == false)
        // Edges: the top-left corner is inside, the far edges are outside (CGRect.contains).
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: leftDrag, startLocation: CGPoint(x: 16, y: 120), excluded: [table]) == false)
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: leftDrag, startLocation: CGPoint(x: 336, y: 320), excluded: [table]) == true)
    }

    /// The pan asks once, after about 10 pt: a slow drag must be accepted from its first points,
    /// and anything steeper than the dominance ratio belongs to the list.
    @Test func swipeToQuoteDecidesFromTheFirstPointsOfADrag() {
        #expect(HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -10, height: 1)))
        #expect(!HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -2, height: 10)))
        #expect(!HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: -10, height: 8)))
        #expect(!HCSwipeToQuotePolicy.shouldEngage(translation: CGSize(width: 0, height: -40)))
        #expect(HCSwipeToQuotePolicy.predictedEnd(translationX: -30, velocityX: -400) == -130)
        #expect(HCSwipeToQuotePolicy.predictedEnd(translationX: -30, velocityX: 0) == -30)
    }

    @Test func onlyScrollersWithMoreContentThanTheirViewportAreExcluded() {
        #expect(HCSwipeToQuoteSpace.scrolls(contentWidth: 600, viewportWidth: 320))
        #expect(!HCSwipeToQuoteSpace.scrolls(contentWidth: 320, viewportWidth: 320))
        #expect(!HCSwipeToQuoteSpace.scrolls(contentWidth: 320.4, viewportWidth: 320))
        #expect(!HCSwipeToQuoteSpace.scrolls(contentWidth: 200, viewportWidth: 320))
    }

    @Test("swipe-to-quote release: flick past half threshold quotes, slow short drag does not, spring inherits velocity")
    func swipeToQuoteRelease() {
        // Past trigger always quotes.
        #expect(HCSwipeToQuotePolicy.shouldQuoteOnRelease(offset: -50, predictedEndTranslationX: -50))
        // Short of half the threshold: never quotes, however fast.
        #expect(!HCSwipeToQuotePolicy.shouldQuoteOnRelease(offset: -20, predictedEndTranslationX: -300))
        // Past half, flicked: projected end decides.
        #expect(HCSwipeToQuotePolicy.shouldQuoteOnRelease(offset: -30, predictedEndTranslationX: -120))
        #expect(!HCSwipeToQuotePolicy.shouldQuoteOnRelease(offset: -30, predictedEndTranslationX: -32))

        // Finger still moving left (-600 pt/s) at offset -30: spring starts moving away from 0 (negative).
        let away = HCSwipeToQuotePolicy.releaseVelocity(offset: -30, translationX: -30, velocityX: -600)
        #expect(away < 0)
        // Finger already returning right: spring starts toward 0 (positive).
        let back = HCSwipeToQuotePolicy.releaseVelocity(offset: -30, translationX: -30, velocityX: 300)
        #expect(back == 10)
        // Clamped and zero at rest.
        #expect(HCSwipeToQuotePolicy.releaseVelocity(offset: -2, translationX: -2, velocityX: -5000) == -20)
        #expect(HCSwipeToQuotePolicy.releaseVelocity(offset: 0, translationX: 0, velocityX: 500) == 0)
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

    @Test("Delegated tasks strip collapses by default when empty, ended-only, or over autoExpandItemLimit, and orders open items first")
    func delegatedStripDefaultCollapseSummaryAndOrder() {
        let open1 = WorkItem(id: "o1", title: "运行 1", status: "open", origin: "delegated", originAgentId: "s1", seq: 2)
        let open2 = WorkItem(id: "o2", title: "运行 2", status: "open", origin: "delegated", originAgentId: "s1", seq: 4)
        let open3 = WorkItem(id: "o3", title: "运行 3", status: "open", origin: "delegated", originAgentId: "s1", seq: 5)
        let ended1 = WorkItem(id: "e1", title: "结束 1", status: "completed", origin: "delegated", originAgentId: "s1", seq: 1)
        let ended2 = WorkItem(id: "e2", title: "结束 2", status: "stopped", origin: "delegated", originAgentId: "s1", seq: 3)

        // Default expansion policy
        #expect(!HCMultiTaskDelegationPolicy.shouldDefaultExpand(items: []))
        #expect(HCMultiTaskDelegationPolicy.shouldDefaultExpand(items: [open1]))
        #expect(HCMultiTaskDelegationPolicy.shouldDefaultExpand(items: [ended1, open1]))
        #expect(!HCMultiTaskDelegationPolicy.shouldDefaultExpand(items: [ended1]))
        #expect(!HCMultiTaskDelegationPolicy.shouldDefaultExpand(items: [ended1, ended2]))
        #expect(!HCMultiTaskDelegationPolicy.shouldDefaultExpand(items: [open1, open2, open3]))
        #expect(!HCMultiTaskDelegationPolicy.shouldDefaultExpand(items: [ended1, open1, ended2]))

        // Header summary text
        #expect(HCMultiTaskDelegationPolicy.stripSummaryText(items: []) == nil)
        #expect(HCMultiTaskDelegationPolicy.stripSummaryText(items: [open1, open2]) == "2 个进行中")
        #expect(HCMultiTaskDelegationPolicy.stripSummaryText(items: [ended1, ended2]) == "2 个已结束")
        #expect(HCMultiTaskDelegationPolicy.stripSummaryText(items: [ended1, open1, ended2]) == "1 个进行中 · 2 个已结束")

        // Display ordering puts open items first while keeping seq order within each group
        let ordered = HCMultiTaskDelegationPolicy.orderedForStripDisplay([ended1, open1, ended2, open2])
        #expect(ordered.map(\.id) == ["o1", "o2", "e1", "e2"])
    }

    @Test("loadWorkspaceWorkItems surfaces non-cancel errors, signs out on 401, and rejects stale out-of-order responses", .timeLimit(.minutes(1)))
    @MainActor
    func loadWorkspaceWorkItemsErrorHandlingAndOutOfOrderGuard() async throws {
        final class LocalCredStore: CredentialStoring, @unchecked Sendable {
            func load() -> ServerCredentials? { nil }
            func save(_ credentials: ServerCredentials) throws {}
            func clear() {}
        }
        actor RequestCounter {
            private var count = 0
            func next() -> Int { count += 1; return count }
        }

        let transport = StubHTTPTransport()
        let suite = "happyclaw.wi.test.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let environment = AppEnvironment(
            keychain: LocalCredStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport, autoRestore: false, enableWebSocket: false,
            registerAsActive: false, wireSystemServices: false
        )
        let (_, account) = environment.replaceSession(serverURL: "https://claw.example", username: "alice")
        let store = account.store
        store.activateIdentity(serverURL: "https://claw.example", username: "alice")
        store.currentUser = UserPublic(id: "alice", username: "alice", role: "admin")
        store.connectionState = .connected(demo: false)
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://claw.example")!, sessionToken: "tok", enableResponseCache: false)
        store.workspaces = [WorkspaceGroup(jid: "web:multi", name: "多任务", folder: "multi", workMode: "multi")]

        // 1. 服务端 500 会发布当前工作区的错误。
        transport.statusBodyHandler = { req in
            let query = req.url?.query ?? ""
            #expect(query.contains("limit=50"))
            return (500, #"{"error":"数据库繁忙"}"#)
        }
        await account.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true)
        #expect(account.workItemsStore.workspaceErrors["web:multi"]?.contains("数据库繁忙") == true)

        // 2. Out-of-order response guard: older slow request must NOT overwrite newer fast request
        let counter = RequestCounter()
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let freshStarted = AsyncStream.makeStream(of: Void.self)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        defer {
            firstStarted.continuation.finish()
            freshStarted.continuation.finish()
            releaseFirst.continuation.finish()
        }
        transport.statusBodyHandler = { _ in
            let n = await counter.next()
            if n == 1 {
                firstStarted.continuation.yield(())
                for await _ in releaseFirst.stream { break }
                return (200, #"{"items":[{"id":"wi-stale","title":"旧结果","status":"open","origin":"delegated","origin_agent_id":"s1","workspace_jid":"web:multi"}]}"#)
            }
            freshStarted.continuation.yield(())
            return (200, #"{"items":[{"id":"wi-fresh","title":"新结果","status":"open","origin":"delegated","origin_agent_id":"s1","workspace_jid":"web:multi"}]}"#)
        }
        let firstLoad = Task { await account.loadWorkspaceWorkItems(workspaceJid: "web:multi") }
        var oldArrival = firstStarted.stream.makeAsyncIterator()
        try #require(await oldArrival.next() != nil)
        let freshLoad = Task { await account.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true) }
        var freshArrival = freshStarted.stream.makeAsyncIterator()
        try #require(await freshArrival.next() != nil)
        await freshLoad.value
        releaseFirst.continuation.finish()
        await firstLoad.value
        #expect(account.workItemsStore.itemsByWorkspace["web:multi"]?.map(\.id) == ["wi-fresh"])
        #expect(account.workItemsStore.workspaceErrors["web:multi"] == nil)

        // 2b. Trailing-edge throttle: a call arriving inside the throttle window runs once the window closes
        store.sharedData.workItemsStore.throttleInterval = 0.05
        let trailingCounter = RequestCounter()
        transport.statusBodyHandler = { _ in
            let n = await trailingCounter.next()
            return (200, #"{"items":[{"id":"wi-t-\#(n)","title":"Trailing \#(n)","status":"open","origin":"delegated","origin_agent_id":"s1","workspace_jid":"web:multi"}]}"#)
        }
        await account.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true)
        #expect(account.workItemsStore.itemsByWorkspace["web:multi"]?.map(\.id) == ["wi-t-1"])
        // Second call inside 50ms window schedules trailing refresh instead of dropping forever
        await account.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: false)
        if let trailingTask = store.sharedData.workItemsStore.trailingTasks["web:multi"] {
            await trailingTask.value
        }
        #expect(account.workItemsStore.itemsByWorkspace["web:multi"]?.map(\.id) == ["wi-t-2"])

        // 3. 401 unauthorized triggers unified sign-out
        transport.statusBodyHandler = { _ in (401, #"{"error":"Unauthorized"}"#) }
        await account.loadWorkspaceWorkItems(workspaceJid: "web:multi", force: true)
        #expect(environment.currentSession == nil)
        #expect(environment.activeStore.connectionState == .signedOut)
        #expect(environment.activeStore.authError?.contains("登录已失效") == true)
        #expect(account.workItemsStore.itemsByWorkspace.isEmpty)
        await account.close(reason: .expired).value
    }

    // MARK: - #11 Assistant Icon Style Presets & Persistence

    @Test("HCAssistantIconStyle presets include 6 high-res styles and decode safely from legacy JSON")
    func assistantIconStylePresetsAndPersistence() throws {
        #expect(HCAssistantIconStyle.allCases.count == 6)
        #expect(HCAssistantIconStyle.baby.displayName == "瓷白极简")
        #expect(HCAssistantIconStyle.terminal.alternateAppIconName == "AppIconObsidian")
        #expect(HCAssistantIconStyle.paw.alternateAppIconName == "AppIconTerracotta")
        #expect(HCAssistantIconStyle.hermes.alternateAppIconName == "AppIconAstral")
        #expect(HCAssistantIconStyle.classic.alternateAppIconName == nil)
        #expect(HCAssistantIconStyle.classic.syncsHomeScreenAppIcon == true)
        #expect(HCAssistantIconStyle.terminal.syncsHomeScreenAppIcon == true)
        #expect(HCAssistantIconStyle.paw.syncsHomeScreenAppIcon == true)
        #expect(HCAssistantIconStyle.hermes.syncsHomeScreenAppIcon == true)
        #expect(HCAssistantIconStyle.baby.syncsHomeScreenAppIcon == false)
        #expect(HCAssistantIconStyle.persona.syncsHomeScreenAppIcon == false)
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

    // MARK: - macOS window title

    @Test("macOS window subtitle shows the workspace, falls back to HappyClaw, and reports reconnecting")
    func macWindowSubtitle() {
        #expect(HCMacWindowTitlePolicy.subtitle(workspaceName: "运维", connected: true) == "运维")
        #expect(HCMacWindowTitlePolicy.subtitle(workspaceName: "  ", connected: true) == "HappyClaw")
        #expect(HCMacWindowTitlePolicy.subtitle(workspaceName: nil, connected: true) == "HappyClaw")
        #expect(HCMacWindowTitlePolicy.subtitle(workspaceName: "运维", connected: false) == "正在重新连接…")
    }
}
