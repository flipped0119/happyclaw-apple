import Foundation
import Testing
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
@testable import HappyClawFeatures

@Suite("InteractionPolicies, MultiTask & AssistantIcons")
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
        store.workspaces = [WorkspaceGroup(jid: "web:multi", name: "多任务空间", folder: "multi", workMode: "multi")]
        store.workspaceWorkItemsByJid["web:multi"] = [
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

        let states = store.systemActivityStates
        let runningActivity = states.first(where: { $0.key == "workitem:wi-live" })
        #expect(runningActivity?.running == true)
        #expect(runningActivity?.session == "跑端到端回归")
        #expect(runningActivity?.needsAnswer == false)

        let blockedActivity = states.first(where: { $0.key == "workitem:wi-blocked" })
        #expect(blockedActivity?.running == true)
        #expect(blockedActivity?.needsAnswer == true)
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
}
