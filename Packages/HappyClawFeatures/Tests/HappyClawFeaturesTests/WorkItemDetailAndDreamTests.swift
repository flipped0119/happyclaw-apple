import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct LeadDreamTestCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@Suite("WorkItemsStore 详情与 Auto Dream 概览状态")
@MainActor
struct WorkItemDetailAndDreamTests {
    private func makeAccount(transport: StubHTTPTransport, defaults: UserDefaults) throws -> AccountSession {
        let url = try #require(URL(string: "https://claw.example.com"))
        let store = AppStore(
            keychain: LeadDreamTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "fixture", transport: transport)
        return AccountSession(transports: store.transports, store: store)
    }

    // MARK: - WorkItemsStore Detail & recentMessages

    @Test("loadWorkItem 拉取详情并缓存 Lead 字段与 recentMessages，失败时保留原记录并记录错误")
    func workItemsStoreLoadDetailAndErrorFallback() async throws {
        let suite = "hc-work-detail-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            #expect(request.url?.path == "/api/work-items/wi-42")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(items.first(where: { $0.name == "includeMessages" })?.value == "1")
            #expect(items.first(where: { $0.name == "messageLimit" })?.value == "10")
            let body = """
            {
              "item": {
                "id": "wi-42",
                "title": "验证详情接口",
                "status": "ended",
                "outcome": "completed",
                "origin": "delegated",
                "lastReport": "ready",
                "lastSummary": "已完成验证",
                "lastEvidence": "swift test -> 100% pass",
                "evidenceStatus": "present",
                "artifacts": ["Packages/HappyClawKit/Sources/HappyClawKit/WorkItemModels.swift"],
                "originSessionName": "主对话",
                "model": "claude-opus-4-6",
                "effort": "high",
                "delegationDepth": 1,
                "updatedAt": "2026-12-26T01:00:00Z"
              },
              "recentMessages": [
                { "id": "m1", "role": "user", "senderName": "HappyClaw", "text": "开始检查", "timestamp": "2026-12-26T00:50:00Z" },
                { "id": "m2", "role": "assistant", "senderName": "Worker", "text": "检查完成", "timestamp": "2026-12-26T00:59:00Z" }
              ]
            }
            """
            return (200, body)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        await account.loadWorkItem(id: "wi-42")

        let detail = try #require(account.workItemsStore.detailsByID["wi-42"])
        #expect(detail.lastEvidence == "swift test -> 100% pass")
        #expect(detail.artifacts == ["Packages/HappyClawKit/Sources/HappyClawKit/WorkItemModels.swift"])
        #expect(detail.model == "claude-opus-4-6")
        #expect(detail.effort == "high")
        #expect(detail.delegationDepth == 1)
        #expect(account.workItemsStore.recentMessagesByID["wi-42"]?.count == 2)
        #expect(account.workItemsStore.detailErrors["wi-42"] == nil)

        // Failure on subsequent reload records detailErrors without erasing cached detail/messages
        transport.statusBodyHandler = { _ in (503, #"{"error":"服务维护中"}"#) }
        await account.loadWorkItem(id: "wi-42")
        #expect(account.workItemsStore.detailsByID["wi-42"]?.id == "wi-42")
        #expect(account.workItemsStore.recentMessagesByID["wi-42"]?.count == 2)
        #expect(account.workItemsStore.detailErrors["wi-42"]?.contains("服务维护中") == true)

        account.workItemsStore.reset()
        #expect(account.workItemsStore.recentMessagesByID.isEmpty)
        await account.close(reason: .cancelled).value
    }

    @Test("loadWorkItem 支持在途取消立即释放 busyItemIDs；滞后详情与同时间戳列表更新不覆盖已有 Lead 字段与消息")
    func workItemDetailCancellationStaleAndLeadPreservation() async throws {
        let suite = "hc-work-detail-cancel-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            if request.httpMethod == "GET" {
                started.continuation.yield(())
                for await _ in release.stream { break }
                try Task.checkCancellation()
                return (200, #"{"item":{"id":"wi-cancel","title":"慢详情","status":"open"}}"#)
            }
            return (200, #"{"item":{"id":"wi-cancel","title":"已停止","status":"ended","stage":"stopped","outcome":"stopped","updatedAt":"2026-12-26T02:00:00Z"}}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let seed = WorkItem(
            id: "wi-cancel", title: "进行中", status: "open", updatedAt: "2026-12-26T01:00:00Z",
            origin: "delegated", lastEvidence: "cached evidence", evidenceStatus: "present",
            model: "claude-opus-4-6", effort: "high", lastReport: "ready"
        )
        account.workItemsStore.merge(seed)

        // Cancel in-flight loadWorkItem and verify busyItemIDs clears immediately so stop succeeds
        let loadTask = Task { await account.loadWorkItem(id: "wi-cancel") }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        #expect(account.workItemsStore.busyItemIDs.contains("wi-cancel"))
        loadTask.cancel()
        await loadTask.value
        #expect(!account.workItemsStore.busyItemIDs.contains("wi-cancel"))

        // Equal-timestamp list update omitting Lead fields must preserve them
        let sparseSameTimestamp = WorkItem(
            id: "wi-cancel", title: "进行中", status: "open", updatedAt: "2026-12-26T01:00:00Z",
            origin: "delegated"
        )
        account.workItemsStore.merge(sparseSameTimestamp)
        #expect(account.workItemsStore.detailsByID["wi-cancel"]?.lastEvidence == "cached evidence")
        #expect(account.workItemsStore.detailsByID["wi-cancel"]?.model == "claude-opus-4-6")

        // Equal-timestamp overview snapshot must NOT falsely mark enriched item as supersededByLive
        let customStageAttention = WorkItem(
            id: "wi-overview", title: "需关注", status: "open", updatedAt: "2026-12-26T01:00:00Z",
            stage: "working", attention: "请确认", origin: "delegated", model: "claude-opus-4-6"
        )
        account.workItemsStore.merge(customStageAttention)
        let sparseOverview = WorkItem(
            id: "wi-overview", title: "需关注", status: "open", updatedAt: "2026-12-26T01:00:00Z",
            stage: "working", attention: "请确认", origin: "delegated"
        )
        account.workItemsStore.applyOverview([sparseOverview])
        #expect(account.workItemsStore.needsMeItems.contains(where: { $0.id == "wi-overview" }))
        #expect(account.workItemsStore.detailsByID["wi-overview"]?.model == "claude-opus-4-6")

        // Strictly newer sparse WS update preserves immutable model/effort while NOT resurrecting old lastEvidence
        let newerSparse = WorkItem(
            id: "wi-cancel", title: "进行中", status: "open", updatedAt: "2026-12-26T01:30:00Z",
            stage: "working", origin: "delegated"
        )
        account.workItemsStore.merge(newerSparse)
        #expect(account.workItemsStore.detailsByID["wi-cancel"]?.model == "claude-opus-4-6")
        #expect(account.workItemsStore.detailsByID["wi-cancel"]?.effort == "high")
        #expect(account.workItemsStore.detailsByID["wi-cancel"]?.lastEvidence == nil)

        // Initial detail load racing a newer WS update still seeds empty recentMessagesByID (deduplicated)
        _ = await account.workItemsStore.requestDetail(id: "wi-cancel", scope: account.taskScope) {
            WorkItemDetailPayload(
                item: WorkItem(id: "wi-cancel", title: "稍早详情", status: "open", updatedAt: "2026-12-26T01:20:00Z"),
                recentMessages: [
                    WorkItemMessageExcerpt(id: "seed-1", role: "assistant", senderName: "Worker", text: "首条消息", timestamp: "2026-12-26T01:15:00Z"),
                    WorkItemMessageExcerpt(id: "seed-1", role: "assistant", senderName: "Worker", text: "重复消息", timestamp: "2026-12-26T01:15:00Z"),
                ]
            )
        }
        #expect(account.workItemsStore.recentMessagesByID["wi-cancel"]?.map(\.id) == ["seed-1"])

        // Seed newer messages, then deliver a strictly stale detail response — must NOT overwrite recentMessagesByID
        let freshMessages = [WorkItemMessageExcerpt(id: "fresh-1", role: "assistant", senderName: "Worker", text: "最新消息", timestamp: "2026-12-26T01:59:00Z")]
        _ = await account.workItemsStore.requestDetail(id: "wi-cancel", scope: account.taskScope) {
            WorkItemDetailPayload(
                item: WorkItem(id: "wi-cancel", title: "较新", status: "open", updatedAt: "2026-12-26T01:59:00Z"),
                recentMessages: freshMessages
            )
        }
        #expect(account.workItemsStore.recentMessagesByID["wi-cancel"]?.map(\.id) == ["fresh-1"])

        _ = await account.workItemsStore.requestDetail(id: "wi-cancel", scope: account.taskScope) {
            WorkItemDetailPayload(
                item: WorkItem(id: "wi-cancel", title: "陈旧", status: "open", updatedAt: "2026-12-26T00:10:00Z"),
                recentMessages: [WorkItemMessageExcerpt(id: "stale-1", role: "assistant", senderName: "Worker", text: "旧消息", timestamp: "2026-12-26T00:10:00Z")]
            )
        }
        #expect(account.workItemsStore.recentMessagesByID["wi-cancel"]?.map(\.id) == ["fresh-1"])

        // actOnWorkItem updates the item while preserving already-loaded recentMessagesByID
        let outcome = await account.actOnWorkItem(seed, approve: false)
        #expect(outcome == .succeeded)
        #expect(account.workItemsStore.detailsByID["wi-cancel"]?.outcome == "stopped")
        #expect(account.workItemsStore.recentMessagesByID["wi-cancel"]?.map(\.id) == ["fresh-1"])

        await account.close(reason: .cancelled).value
    }

    // MARK: - WorkspaceMemoryScreenModel Auto Dream

    @Test("loadDreamStatus 成功加载且不影响记忆列表；403/404/503 静默隐藏且不报列表错误", arguments: [403, 404, 503])
    func dreamStatusLoadAndGracefulDegradation(statusCode: Int) async throws {
        let suite = "hc-dream-model-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let dreamRequests = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path.removingPercentEncoding ?? ""
            if path.hasSuffix("/dream") {
                dreamRequests.withLock { $0 += 1 }
                return (statusCode, #"{"error":"unavailable"}"#)
            }
            return (200, #"{"items":[{"id":"mem-1","kind":"fact","title":"保留记忆","content":"正常展示"}]}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = WorkspaceMemoryScreenModel()

        await model.load(for: account, workspaceJid: "web:alpha")
        await model.loadDreamStatus(for: account, workspaceJid: "web:alpha")
        #expect(model.items.map(\.id) == ["mem-1"])
        #expect(model.errorMessage == nil)
        #expect(model.dreamStatus == nil)
        #expect(dreamRequests.value == 1)

        // Second non-forced load does not re-probe unavailable dream endpoint
        await model.loadDreamStatus(for: account, workspaceJid: "web:alpha")
        #expect(dreamRequests.value == 1)

        // Forced refresh recovers when endpoint comes online
        transport.statusBodyHandler = { request in
            let path = request.url?.path.removingPercentEncoding ?? ""
            if path.hasSuffix("/dream") {
                dreamRequests.withLock { $0 += 1 }
                return (200, #"{"workspaceJid":"web:alpha","config":{"enabled":true,"mode":"auto","minHours":24,"minSessions":3},"state":{"lastConsolidatedAt":"2026-12-25T10:00:00Z","lastStatus":"changed","running":false},"runs":[]}"#)
            }
            return (200, #"{"items":[{"id":"mem-1","kind":"fact","title":"保留记忆","content":"正常展示"}]}"#)
        }
        await model.loadDreamStatus(for: account, workspaceJid: "web:alpha", force: true)
        #expect(dreamRequests.value == 2)
        #expect(model.dreamStatus?.config.enabled == true)
        #expect(model.dreamStatus?.effectiveStatus == .changed)
        #expect(model.errorMessage == nil)
        await account.close(reason: .cancelled).value
    }

    @Test("loadDreamStatus 遇到 500 时静默降级不阻塞主记忆列表，切换工作区清空旧状态")
    func dreamStatusServerErrorAndWorkspaceSwitchIsolation() async throws {
        let suite = "hc-dream-switch-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path.removingPercentEncoding ?? ""
            if path == "/api/memory/workspaces/web:alpha/dream" {
                return (200, #"{"workspaceJid":"web:alpha","config":{"enabled":true,"mode":"propose"},"state":{"lastStatus":"no_change","running":false},"runs":[]}"#)
            }
            if path == "/api/memory/workspaces/web:beta/dream" {
                return (500, #"{"error":"boom"}"#)
            }
            return (200, #"{"items":[{"id":"mem-beta","kind":"decision","title":"Beta 记忆","content":"ok"}]}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = WorkspaceMemoryScreenModel()

        await model.loadDreamStatus(for: account, workspaceJid: "web:alpha")
        #expect(model.dreamStatus?.workspaceJid == "web:alpha")

        await model.load(for: account, workspaceJid: "web:beta")
        await model.loadDreamStatus(for: account, workspaceJid: "web:beta")
        #expect(model.items.map(\.id) == ["mem-beta"])
        #expect(model.dreamStatus == nil)
        #expect(model.errorMessage == nil)
        await account.close(reason: .cancelled).value
    }

    @Test("loadDreamStatus 在途切换工作区或关闭账号时丢弃迟到旧响应")
    func dreamStatusInFlightWorkspaceSwitchDiscardsStaleResponse() async throws {
        let suite = "hc-dream-inflight-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path.removingPercentEncoding ?? ""
            if path == "/api/memory/workspaces/web:slow/dream" {
                started.continuation.yield(())
                for await _ in release.stream { break }
                return (200, #"{"workspaceJid":"web:slow","config":{"enabled":true,"mode":"auto"},"state":{"lastStatus":"changed","running":false},"runs":[]}"#)
            }
            return (200, #"{"workspaceJid":"web:fast","config":{"enabled":true,"mode":"propose"},"state":{"lastStatus":"no_change","running":false},"runs":[]}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = WorkspaceMemoryScreenModel()

        let pendingSlow = Task { await model.loadDreamStatus(for: account, workspaceJid: "web:slow") }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)

        await model.loadDreamStatus(for: account, workspaceJid: "web:fast")
        release.continuation.finish()
        await pendingSlow.value

        #expect(model.target?.workspaceJid == "web:fast")
        #expect(model.dreamStatus?.workspaceJid == "web:fast")
        #expect(model.dreamStatus?.config.mode == .propose)
        #expect(!model.isLoadingDreamStatus)
        await account.close(reason: .cancelled).value
    }

    @Test("loadDreamStatus 支持在途取消与关闭账号丢弃迟到响应")
    func dreamStatusCancellationAndAccountCloseDiscardStaleResponse() async throws {
        let suite = "hc-dream-cancel-close-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let cancelStarted = AsyncStream.makeStream(of: Void.self)
        let cancelHold = AsyncStream.makeStream(of: Void.self)
        let closeStarted = AsyncStream.makeStream(of: Void.self)
        let closeRelease = AsyncStream.makeStream(of: Void.self)
        defer {
            cancelStarted.continuation.finish()
            cancelHold.continuation.finish()
            closeStarted.continuation.finish()
            closeRelease.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path.removingPercentEncoding ?? ""
            if path == "/api/memory/workspaces/web:cancel/dream" {
                cancelStarted.continuation.yield(())
                for await _ in cancelHold.stream { break }
                try Task.checkCancellation()
                return (200, #"{"workspaceJid":"web:cancel","config":{"enabled":true,"mode":"auto"},"state":{"lastStatus":"changed","running":false},"runs":[]}"#)
            }
            closeStarted.continuation.yield(())
            for await _ in closeRelease.stream { break }
            return (200, #"{"workspaceJid":"web:close","config":{"enabled":true,"mode":"auto"},"state":{"lastStatus":"changed","running":false},"runs":[]}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = WorkspaceMemoryScreenModel()

        // 1. Mid-flight task cancellation exits immediately and clears loading state
        let cancelledTask = Task { await model.loadDreamStatus(for: account, workspaceJid: "web:cancel") }
        var cancelArrivals = cancelStarted.stream.makeAsyncIterator()
        try #require(await cancelArrivals.next() != nil)
        cancelledTask.cancel()
        await cancelledTask.value
        #expect(model.dreamStatus == nil)
        #expect(!model.isLoadingDreamStatus)

        // 2. Account closing mid-flight discards late response
        let closeTask = Task { await model.loadDreamStatus(for: account, workspaceJid: "web:close") }
        var closeArrivals = closeStarted.stream.makeAsyncIterator()
        try #require(await closeArrivals.next() != nil)
        let closing = account.close(reason: .cancelled)
        closeRelease.continuation.finish()
        await closeTask.value
        await closing.value
        #expect(model.dreamStatus == nil)
        #expect(!model.isLoadingDreamStatus)
    }

    // MARK: - MemoryAutoDreamBannerPresentation Mapping

    @Test("Auto Dream shows a config-only override and labels its usage")
    func dreamModelConfigAndUsageSource() {
        let banner = MemoryAutoDreamBannerPresentation.make(from: .init(
            workspaceJid: "web:1", config: .init(enabled: true, modelConfigId: " custom ", model: " ")
        ))
        #expect(banner.modelDisplayLabel == "自定义配置（custom）")
        let stat = UsageSourceStat(source: "memory_dream", inputTokens: 8, outputTokens: 3)
        #expect(stat.id == "memory_dream")
        #expect(stat.totalTokens == 11)
        #expect(MemoryAutoDreamBannerPresentation.usageSourceDisplayName(stat.source) == "自动记忆整理")
    }

    @Test("Opt-in state, model override, progress and last summary remain independently readable")
    func dreamOptInAndProgress() {
        let disabled = MemoryAutoDreamBannerPresentation.make(from: .init(workspaceJid: "web:1"))
        #expect(disabled.optInSummary == "未开启（默认关闭 · 提议确认）")
        #expect(disabled.modelDisplayLabel == "默认轻量模型")
        #expect(disabled.pendingProgressText == nil)
        #expect(disabled.latestSummaryText == nil)
        let configured = MemoryAutoDreamBannerPresentation.make(from: .init(
            workspaceJid: "web:1",
            config: .init(enabled: true, minSessions: 4, modelConfigId: "custom", model: " small-v2 "),
            metrics: .init(pendingSessions: 2, gate: .init(allowed: false, reason: "insufficient_sessions")),
            runs: [.init(id: "r1", status: .changed, summary: "  已合并两条记忆  ")]
        ))
        #expect(configured.optInSummary == "已开启 · 提议确认")
        #expect(configured.modelDisplayLabel == "small-v2")
        #expect(configured.pendingProgressText == "待整理会话 2/4 · 新增活跃会话数未达触发阈值")
        #expect(configured.latestSummaryText == "已合并两条记忆")
        let automatic = MemoryAutoDreamBannerPresentation.make(from: .init(
            workspaceJid: "web:1",
            config: .init(enabled: true, mode: .auto, minSessions: 0, model: " "),
            metrics: .init(pendingSessions: 1, gate: .init(allowed: true))
        ))
        #expect(automatic.optInSummary == "已开启 · 自动应用")
        #expect(automatic.modelDisplayLabel == "默认轻量模型")
        #expect(automatic.pendingProgressText == "待整理会话 1/1")
        #expect(MemoryAutoDreamBannerPresentation.usageSourceDisplayName("memory_dream") == "自动记忆整理")
        #expect(MemoryAutoDreamBannerPresentation.usageSourceDisplayName("chat") == "对话")
        #expect(MemoryAutoDreamBannerPresentation.usageSourceDisplayName("automation") == "自动化")
        #expect(MemoryAutoDreamBannerPresentation.usageSourceDisplayName("work_item") == "后台任务")
        #expect(MemoryAutoDreamBannerPresentation.usageSourceDisplayName("future") == "future")
    }

    @Test("Auto Dream 视图状态映射覆盖全部运行结果、开关模式与熔断原因")
    func autoDreamBannerPresentationMapsAllStates() {
        let running = WorkspaceMemoryDreamStatus(
            workspaceJid: "web:1",
            config: MemoryDreamConfig(enabled: true, mode: .auto),
            state: MemoryDreamStateSnapshot(lastStatus: .changed, running: true),
            metrics: MemoryDreamMetrics(gate: MemoryDreamGateDecision(allowed: false, reason: "conversation_busy")),
            runs: [MemoryDreamRunRecord(id: "old-run", status: .changed, summary: "上次已合并 2 条记忆")]
        )
        let pRunning = MemoryAutoDreamBannerPresentation.make(from: running)
        #expect(pRunning.switchLabel == "已开启")
        #expect(pRunning.modeLabel == "自动应用")
        #expect(pRunning.statusLabel == "进行中")
        #expect(pRunning.statusTone == .accent)
        #expect(pRunning.showsActivityDot == true)
        #expect(pRunning.detailCaption == "正在整理工作区记忆…")

        let changed = WorkspaceMemoryDreamStatus(
            workspaceJid: "web:1",
            config: MemoryDreamConfig(enabled: true, mode: .propose),
            state: MemoryDreamStateSnapshot(lastConsolidatedAt: "2026-12-25T16:30:00Z", lastStatus: .changed),
            runs: [MemoryDreamRunRecord(id: "r1", status: .changed, summary: "合并 2 条重复记忆")]
        )
        let pChanged = MemoryAutoDreamBannerPresentation.make(from: changed)
        #expect(pChanged.modeLabel == "提议确认")
        #expect(pChanged.statusLabel == "已整理")
        #expect(pChanged.statusTone == .success)
        #expect(pChanged.detailCaption == "合并 2 条重复记忆")

        let noChange = WorkspaceMemoryDreamStatus(
            workspaceJid: "web:1",
            config: MemoryDreamConfig(enabled: false, mode: .auto),
            state: MemoryDreamStateSnapshot(lastStatus: .noChange),
            metrics: MemoryDreamMetrics(gate: MemoryDreamGateDecision(allowed: false, reason: "disabled"))
        )
        let pNoChange = MemoryAutoDreamBannerPresentation.make(from: noChange)
        #expect(pNoChange.switchLabel == "已关闭")
        #expect(pNoChange.statusLabel == "无变更")
        #expect(pNoChange.statusTone == .neutral)
        #expect(pNoChange.detailCaption == "自动整理已关闭")

        let blocked = WorkspaceMemoryDreamStatus(
            workspaceJid: "web:1",
            config: MemoryDreamConfig(enabled: true, mode: .auto),
            state: MemoryDreamStateSnapshot(lastStatus: .blocked, lastReason: "超过 40% 移除阈值")
        )
        let pBlocked = MemoryAutoDreamBannerPresentation.make(from: blocked)
        #expect(pBlocked.statusLabel == "熔断阻塞")
        #expect(pBlocked.statusTone == .warning)
        #expect(pBlocked.detailCaption == "超过 40% 移除阈值")

        let failed = WorkspaceMemoryDreamStatus(
            workspaceJid: "web:1",
            config: MemoryDreamConfig(enabled: true, mode: .auto),
            state: MemoryDreamStateSnapshot(lastStatus: .failed),
            runs: [MemoryDreamRunRecord(id: "older-ok", status: .changed, summary: "上次已成功合并")]
        )
        let pFailed = MemoryAutoDreamBannerPresentation.make(from: failed)
        #expect(pFailed.statusLabel == "失败")
        #expect(pFailed.statusTone == .danger)
        #expect(pFailed.detailCaption?.contains("失败") == true)
        #expect(pFailed.detailCaption != "上次已成功合并")

        let blockedWhitespaceReason = WorkspaceMemoryDreamStatus(
            workspaceJid: "web:1",
            config: MemoryDreamConfig(enabled: true, mode: .auto),
            state: MemoryDreamStateSnapshot(lastStatus: .blocked, lastReason: "   "),
            runs: [MemoryDreamRunRecord(id: "r-blk", status: .blocked, reason: "超过高变动保护阈值")]
        )
        let pBlockedFallback = MemoryAutoDreamBannerPresentation.make(from: blockedWhitespaceReason)
        #expect(pBlockedFallback.detailCaption == "超过高变动保护阈值")

        let unknownFuture = WorkspaceMemoryDreamStatus(
            workspaceJid: "web:1",
            config: MemoryDreamConfig(enabled: true, mode: .unknown),
            state: MemoryDreamStateSnapshot(lastConsolidatedAt: "2026-12-25T16:30:00Z", lastStatus: .unknown)
        )
        let pUnknown = MemoryAutoDreamBannerPresentation.make(from: unknownFuture)
        #expect(pUnknown.statusLabel == "状态未知")
        #expect(pUnknown.modeLabel == "自定义模式")

        let neverRan = WorkspaceMemoryDreamStatus(workspaceJid: "web:1")
        let pNever = MemoryAutoDreamBannerPresentation.make(from: neverRan)
        #expect(pNever.statusLabel == "尚未整理")
        #expect(pNever.lastConsolidatedText == "尚未整理")
    }
}

extension WorkItemDetailAndDreamTests {
    private func owner(_ transport: StubHTTPTransport) throws -> AccountSession {
        let defaults = try #require(TestDefaults.suite(named: "dream-write-\(UUID())"))
        let account = try makeAccount(transport: transport, defaults: defaults)
        account.store.currentUser = UserPublic(id: "owner", username: "owner")
        return account
    }

    @Test func dreamConfigPreviewApplyUndoRefresh() async throws {
        let transport = StubHTTPTransport()
        let phase = LockedBox("initial")
        let reads = LockedBox(0)
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/config") { return (200, #"{"config":{"enabled":true,"mode":"auto"}}"#) }
            if path.hasSuffix("/run") {
                let body = try? JSONDecoder().decode([String: Bool].self, from: request.httpBody ?? Data())
                if body?["dryRun"] == true {
                    return (200, #"{"skipped":false,"run":{"id":"p","status":"dry_run","operations":[{"op":"create","title":"新"}]}}"#)
                }
                phase.withLock { $0 = "available" }
                return (200, #"{"skipped":false,"run":{"id":"r","status":"changed"}}"#)
            }
            if path.hasSuffix("/undo") {
                phase.withLock { $0 = "undone" }
                return (200, #"{"run":{"id":"r","undoState":"undone"},"restoredCount":1}"#)
            }
            if path.hasSuffix("/items") {
                reads.withLock { $0 += 1 }
                return (200, #"{"items":[{"id":"\#(phase.value)","kind":"fact","title":"标题","content":"正文"}]}"#)
            }
            return (200, #"{"workspaceJid":"w","runs":[{"id":"r","status":"changed","undoState":"\#(phase.value)"}]}"#)
        }
        let account = try owner(transport)
        let model = WorkspaceMemoryScreenModel()
        await model.load(for: account, workspaceJid: "w")
        await model.loadDreamStatus(for: account, workspaceJid: "w")
        #expect(model.canWriteDream)
        await model.updateDreamConfig(for: account, workspaceJid: "w", enabled: true, mode: .auto)
        #expect(model.dreamStatus?.config.enabled == true)
        #expect(model.dreamStatus?.config.mode == .auto)
        await model.previewDream(for: account, workspaceJid: "w")
        #expect(model.dryRunPreview?.run?.operations.first?.title == "新")
        #expect(model.items.first?.id == "initial")
        #expect(reads.value == 1)
        await model.runDreamNow(for: account, workspaceJid: "w")
        #expect(model.latestUndoableRun?.id == "r")
        #expect(model.items.first?.id == "available")
        await model.undoDreamRun(runId: "r", for: account, workspaceJid: "w")
        #expect(model.latestUndoableRun == nil)
        #expect(model.dreamStatus?.latestRun?.undoState == .undone)
        #expect(model.items.first?.id == "undone")
        #expect(reads.value == 3)
        #expect(model.dreamActionNotice != nil)
        await account.close(reason: .cancelled).value
    }

    @Test(arguments: [MemoryDreamRunStatus.blocked, .failed])
    func dreamRunErrorRefreshesStatus(status: MemoryDreamRunStatus) async throws {
        let transport = StubHTTPTransport()
        let didRun = LockedBox(false)
        let run = #"{"id":"b","status":"\#(status.rawValue)","reason":"服务端提示"}"#
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/run") == true {
                didRun.withLock { $0 = true }
                return (200, #"{"skipped":false,"run":\#(run)}"#)
            }
            return (200, didRun.value ? #"{"runs":[\#(run)]}"# : #"{"runs":[]}"#)
        }
        let account = try owner(transport)
        let model = WorkspaceMemoryScreenModel()
        await model.loadDreamStatus(for: account, workspaceJid: "w")
        #expect(model.dreamStatus?.effectiveStatus == nil)
        await model.runDreamNow(for: account, workspaceJid: "w")
        #expect(model.dreamStatus?.effectiveStatus == status)
        #expect(model.dreamActionError?.contains("服务端提示") == true)
        if status == .blocked { #expect(model.blockedRun?.id == "b") }
        await account.close(reason: .cancelled).value
    }

    @Test(arguments: ["undo_expired", "undo_unavailable"])
    func dreamRejectedUndoRefreshesAvailability(code: String) async throws {
        let transport = StubHTTPTransport()
        let state = LockedBox("available")
        let updatedState: MemoryDreamUndoState = code == "undo_expired" ? .expired : .none
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/undo") == true {
                state.withLock { $0 = updatedState.rawValue }
                return (409, #"{"error":"\#(code)","message":"无法撤回"}"#)
            }
            return (200, #"{"runs":[{"id":"r","status":"changed","undoState":"\#(state.value)"}]}"#)
        }
        let account = try owner(transport)
        let model = WorkspaceMemoryScreenModel()
        await model.loadDreamStatus(for: account, workspaceJid: "w")
        #expect(model.latestUndoableRun?.id == "r")
        await model.undoDreamRun(runId: "r", for: account, workspaceJid: "w")
        #expect(model.dreamStatus?.latestRun?.undoState == updatedState)
        #expect(model.latestUndoableRun == nil)
        #expect(model.dreamActionError != nil)
        await account.close(reason: .cancelled).value
    }

    @Test func dreamProtectionAndConflict() async throws {
        let transport = StubHTTPTransport()
        let conflict = LockedBox(false)
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/run") == true {
                return (200, #"{"skipped":false,"run":{"id":"b","status":"blocked","reason":"超出阈值"}}"#)
            }
            if request.url?.path.hasSuffix("/undo") == true {
                conflict.withLock { $0 = true }
                return (409, #"{"error":"undo_conflict","message":"已编辑"}"#)
            }
            let state = conflict.value ? "conflict" : "available"
            return (200, #"{"runs":[{"id":"r","status":"changed","undoState":"\#(state)"}]}"#)
        }
        let account = try owner(transport)
        let model = WorkspaceMemoryScreenModel()
        await model.loadDreamStatus(for: account, workspaceJid: "w")
        await model.runDreamNow(for: account, workspaceJid: "w")
        #expect(model.blockedRun?.id == "b")
        #expect(model.dreamActionError?.contains("超出阈值") == true)
        #expect(model.latestUndoableRun?.id == "r")
        await model.undoDreamRun(runId: "r", for: account, workspaceJid: "w")
        #expect(model.dreamActionError?.contains("避免覆盖") == true)
        #expect(model.dreamStatus?.latestRun?.undoState == .conflict)
        #expect(model.latestUndoableRun == nil)
        #expect(model.errorMessage == nil)
        await account.close(reason: .cancelled).value
    }

    @Test(arguments: [403, 404, 405, 501, 503])
    func dreamWritePermissions(status: Int) async throws {
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            request.httpMethod == "GET" ? (200, "{}") : (status, #"{"error":"unavailable"}"#)
        }
        let account = try owner(transport)
        let model = WorkspaceMemoryScreenModel()
        await model.loadDreamStatus(for: account, workspaceJid: "w")
        account.store.currentUser = UserPublic(id: "g", username: "g", role: "guest")
        #expect(!model.canWriteDream)
        account.store.currentUser = UserPublic(id: "u", username: "u")
        account.store.workspaces = [.init(jid: "w", name: "W", folder: "w", canModify: false)]
        #expect(!model.canWriteDream)
        account.store.workspaces = [.init(jid: "w", name: "W", folder: "w", readOnly: true)]
        #expect(!model.canWriteDream)
        account.store.workspaces = []
        #expect(model.canWriteDream)
        await model.previewDream(for: account, workspaceJid: "w")
        await model.loadDreamStatus(for: account, workspaceJid: "w", force: true)
        #expect(model.canWriteDream == (status == 503))
        #expect(model.dreamStatus != nil)
        await account.close(reason: .cancelled).value
        #expect(!model.canWriteDream)
    }

    @Test(arguments: [true, false])
    func staleDreamMutation(cancel: Bool) async throws {
        let transport = StubHTTPTransport()
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        transport.statusBodyHandler = { request in
            if request.httpMethod == "GET" { return (200, "{}") }
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"skipped":false,"run":{"id":"old","status":"dry_run"}}"#)
        }
        let account = try owner(transport)
        let model = WorkspaceMemoryScreenModel()
        await model.loadDreamStatus(for: account, workspaceJid: "a")
        let task = Task { await model.previewDream(for: account, workspaceJid: "a") }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        #expect(model.activeDreamAction == .previewing)
        if cancel { task.cancel() } else { await model.loadDreamStatus(for: account, workspaceJid: "b") }
        release.continuation.finish()
        await task.value
        #expect(model.dryRunPreview == nil)
        #expect(!model.isMutatingDream)
        #expect(model.dreamActionError == nil)
        await account.close(reason: .cancelled).value
    }

    @Test func dreamPreviewValidatesOutcomeAndRefreshesIfChanged() async throws {
        let transport = StubHTTPTransport()
        let itemReads = LockedBox(0)
        let runPayload = LockedBox(#"{"skipped":false}"#)
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/run") { return (200, runPayload.value) }
            if path.hasSuffix("/items") {
                itemReads.withLock { $0 += 1 }
                return (200, #"{"items":[{"id":"v\#(itemReads.value)","kind":"fact","title":"T","content":"C"}]}"#)
            }
            return (200, #"{"workspaceJid":"w","runs":[{"id":"r2","status":"changed","undoState":"expired"},{"id":"r1","status":"changed","undoState":"available"}]}"#)
        }
        let account = try owner(transport)
        let model = WorkspaceMemoryScreenModel()
        await model.load(for: account, workspaceJid: "w")
        await model.loadDreamStatus(for: account, workspaceJid: "w")
        // Newer changed run is expired: must NOT silently offer older batch r1 as "latest".
        #expect(model.latestUndoableRun == nil)

        // Missing run in dry-run preview surfaces an error instead of presenting empty preview sheet.
        await model.previewDream(for: account, workspaceJid: "w")
        #expect(model.dryRunPreview == nil)
        #expect(model.dreamActionError != nil)
        #expect(itemReads.value == 1)

        // Server ignoring dryRun and returning `.changed` surfaces an error and refreshes authoritative memory.
        runPayload.withLock { $0 = #"{"skipped":false,"run":{"id":"r3","status":"changed"}}"# }
        await model.previewDream(for: account, workspaceJid: "w")
        #expect(model.dryRunPreview == nil)
        #expect(model.dreamActionError?.contains("预览模式") == true)
        #expect(itemReads.value == 2)
        await account.close(reason: .cancelled).value
    }

    @Test func dreamUndoRevalidatesBatchAndSparsePatchPreservesExistingConfig() async throws {
        let transport = StubHTTPTransport()
        let failStatus = LockedBox(false)
        let undoCalls = LockedBox(0)
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/config") {
                return (200, #"{"mode":"auto"}"#)
            }
            if path.hasSuffix("/run") {
                failStatus.withLock { $0 = true }
                return (200, #"{"skipped":false,"run":{"id":"r2","status":"changed"}}"#)
            }
            if path.hasSuffix("/undo") {
                undoCalls.withLock { $0 += 1 }
                return (200, #"{"run":{"id":"r1","undoState":"undone"},"restoredCount":1}"#)
            }
            if path.hasSuffix("/items") { return (200, #"{"items":[]}"#) }
            if failStatus.value { return (500, #"{"error":"boom"}"#) }
            return (200, #"{"workspaceJid":"w","config":{"enabled":true,"mode":"propose","model":"small-v2","minSessions":5},"runs":[{"id":"r1","status":"changed","undoState":"available"}]}"#)
        }
        let account = try owner(transport)
        let model = WorkspaceMemoryScreenModel()
        await model.loadDreamStatus(for: account, workspaceJid: "w")
        // Sparse PATCH returning only {"mode":"auto"} must preserve enabled=true, model="small-v2", minSessions=5.
        await model.updateDreamConfig(for: account, workspaceJid: "w", mode: .auto)
        #expect(model.dreamStatus?.config.enabled == true)
        #expect(model.dreamStatus?.config.mode == .auto)
        #expect(model.dreamStatus?.config.model == "small-v2")
        #expect(model.dreamStatus?.config.minSessions == 5)

        // Submitting an unrelated/stale batch ID must be rejected without calling /undo.
        await model.undoDreamRun(runId: "r-old", for: account, workspaceJid: "w")
        #expect(undoCalls.value == 0)
        #expect(model.dreamActionError != nil)

        // After a consolidation whose status refresh fails, stale r1 must NOT remain eligible for undo.
        await model.runDreamNow(for: account, workspaceJid: "w")
        #expect(model.latestUndoableRun == nil)
        await model.undoDreamRun(runId: "r1", for: account, workspaceJid: "w")
        #expect(undoCalls.value == 0)

        // Rejected undo followed by failed status GET must invalidate r1 immediately.
        failStatus.withLock { $0 = false }
        await model.loadDreamStatus(for: account, workspaceJid: "w", force: true)
        #expect(model.latestUndoableRun?.id == "r1")
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/undo") == true {
                undoCalls.withLock { $0 += 1 }
                return (409, #"{"error":"undo_expired","message":"已过期"}"#)
            }
            return (500, #"{"error":"boom"}"#)
        }
        await model.undoDreamRun(runId: "r1", for: account, workspaceJid: "w")
        #expect(undoCalls.value == 1)
        #expect(model.latestUndoableRun == nil)
        // Repeating undo must be blocked client-side until fresh status loads.
        await model.undoDreamRun(runId: "r1", for: account, workspaceJid: "w")
        #expect(undoCalls.value == 1)

        // Effective running status (even when state.running is omitted/false) must gate undo and mutations.
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/run") == true {
                return (200, #"{"skipped":false,"run":{"id":"r-pending","status":"running"}}"#)
            }
            return (200, #"{"workspaceJid":"w","state":{"running":false},"runs":[{"id":"r-run","status":"running"},{"id":"r1","status":"changed","undoState":"available"}]}"#)
        }
        await model.loadDreamStatus(for: account, workspaceJid: "w", force: true)
        #expect(model.isDreamRunning)
        #expect(model.latestUndoableRun == nil)

        // Running result followed by failed status GET must retain running lock until authoritative refresh succeeds.
        let failAfterRun = LockedBox(false)
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/run") == true {
                failAfterRun.withLock { $0 = true }
                return (200, #"{"skipped":false,"run":{"id":"r-pending","status":"running"}}"#)
            }
            if failAfterRun.value { return (500, #"{"error":"boom"}"#) }
            return (200, #"{"workspaceJid":"w","runs":[{"id":"r1","status":"changed","undoState":"available"}]}"#)
        }
        await model.loadDreamStatus(for: account, workspaceJid: "w", force: true)
        #expect(!model.isDreamRunning)
        await model.runDreamNow(for: account, workspaceJid: "w")
        #expect(model.dreamActionNotice?.contains("后台运行") == true)
        #expect(model.isDreamRunning)
        #expect(model.latestUndoableRun == nil)

        // Skipped response with state.lastStatus == "running" (omitted running flag) must also retain running lock.
        failAfterRun.withLock { $0 = false }
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/run") == true {
                failAfterRun.withLock { $0 = true }
                return (200, #"{"skipped":true,"skipReason":"conversation_busy","state":{"lastStatus":"running"}}"#)
            }
            if failAfterRun.value { return (500, #"{"error":"boom"}"#) }
            return (200, #"{"workspaceJid":"w","runs":[{"id":"r1","status":"changed","undoState":"available"}]}"#)
        }
        await model.loadDreamStatus(for: account, workspaceJid: "w", force: true)
        #expect(!model.isDreamRunning)
        await model.runDreamNow(for: account, workspaceJid: "w")
        #expect(model.isDreamRunning)
        #expect(model.latestUndoableRun == nil)

        // Server user-ID recreation mid-preview discards stale preview and disables stale mutations.
        account.store.activateIdentity(serverURL: "https://claw.example.com", username: "owner")
        account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "owner", username: "owner"))
        let previewStarted = AsyncStream<Void>.makeStream()
        let previewRelease = AsyncStream<Void>.makeStream()
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/run") == true {
                previewStarted.continuation.finish()
                for await _ in previewRelease.stream {}
                return (200, #"{"skipped":false,"run":{"id":"old-user-preview","status":"dry_run","operations":[{"op":"create","title":"secret"}]}}"#)
            }
            return (200, #"{"workspaceJid":"w","runs":[]}"#)
        }
        await model.loadDreamStatus(for: account, workspaceJid: "w", force: true)
        #expect(model.canWriteDream)
        let previewTask = Task { await model.previewDream(for: account, workspaceJid: "w") }
        for await _ in previewStarted.stream {}
        account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "new-owner", username: "owner"))
        previewRelease.continuation.finish()
        await previewTask.value
        #expect(model.dryRunPreview == nil)
        #expect(!model.canWriteDream)
        await account.close(reason: .cancelled).value
    }
}
