import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct MonitorFixtureCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@Suite("只读监控状态", .timeLimit(.minutes(1)))
@MainActor
struct MonitorStatusScreenModelTests {
    private func makeAccount(transport: StubHTTPTransport, defaults: UserDefaults) throws -> AccountSession {
        let url = try #require(URL(string: "https://monitor.example.com"))
        let store = AppStore(keychain: MonitorFixtureCredentials(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "monitor-test", transport: transport)
        return AccountSession(transports: store.transports, store: store)
    }

    @Test("打开页面才请求，刷新失败保留快照，重试可恢复")
    func monitorLoadsLazilyAndKeepsSnapshotOnFailure() async throws {
        let suite = "hc-monitor-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = StubHTTPTransport()
        let requests = LockedBox(0)
        transport.statusBodyHandler = { request in
            requests.withLock { $0 += 1 }
            #expect(request.url?.path == "/api/status")
            return (200, #"{"activeContainers":1234}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = MonitorStatusScreenModel()
        #expect(requests.value == 0)
        await model.load(for: account)
        #expect(model.status?.activeContainers == 1234)
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
        await model.load(for: account)
        #expect(requests.value == 1)

        transport.statusBodyHandler = { _ in (503, #"{"error":"暂不可用"}"#) }
        await model.load(for: account, force: true)
        #expect(model.status?.activeContainers == 1234)
        #expect(model.errorMessage?.contains("暂不可用") == true)
        #expect(!model.isLoading)
        transport.statusBodyHandler = { _ in (200, #"{"activeContainers":5678}"#) }
        await model.load(for: account, force: true)
        #expect(model.status?.activeContainers == 5678)
        #expect(model.errorMessage == nil)
    }

    @Test("缺少快照端点时不显示加载错误或反复探测", arguments: [403, 404, 405, 400])
    func missingMonitorEndpointFallsBackSilently(code: Int) async throws {
        let suite = "hc-monitor-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let requests = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            requests.withLock { $0 += 1 }
            if code == 400 { return (code, #"{"error":"Missing","code":"ROUTE_NOT_FOUND"}"#) }
            return (code, #"{"error":"Not found"}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = MonitorStatusScreenModel()
        await model.load(for: account)
        await model.load(for: account)
        #expect(requests.value == 1)
        #expect(model.isUnavailable)
        #expect(model.status == nil)
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }

    @Test("取消中的监控请求不显示错误或保留加载状态", arguments: [false, true])
    func cancelledMonitorRequestIsSilent(cancelTask: Bool) async throws {
        let suite = "hc-monitor-cancelled-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            if !cancelTask { throw URLError(.cancelled) }
            return (503, #"{"error":"迟到的错误"}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = MonitorStatusScreenModel()
        let request = Task { await model.load(for: account) }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        #expect(model.isLoading)
        if cancelTask { request.cancel() }
        release.continuation.finish()
        await request.value

        #expect(model.status == nil)
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }

    @Test("切换账号后不显示旧账号迟到的监控状态")
    func lateMonitorResponseCannotOverwriteNewAccount() async throws {
        let suite = "hc-monitor-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }
        let oldTransport = StubHTTPTransport()
        oldTransport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"activeContainers":100}"#)
        }
        let newTransport = StubHTTPTransport()
        newTransport.statusBodyHandler = { _ in (200, #"{"activeContainers":200}"#) }
        let previous = try makeAccount(transport: oldTransport, defaults: defaults)
        let replacement = try makeAccount(transport: newTransport, defaults: defaults)
        let model = MonitorStatusScreenModel()
        let pending = Task { await model.load(for: previous) }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        await model.load(for: replacement)
        release.continuation.finish()
        await pending.value
        #expect(model.accountID == replacement.id)
        #expect(model.status?.activeContainers == 200)
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }

    @Test("成功加载后遇到 404/405 清除过期快照并标记不可用", arguments: [404, 405])
    func successFollowedByUnavailableClearsSnapshot(code: Int) async throws {
        let suite = "hc-monitor-unavail-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in (200, #"{"activeContainers":7}"#) }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = MonitorStatusScreenModel()
        await model.load(for: account)
        #expect(model.status?.activeContainers == 7)
        #expect(!model.isUnavailable)

        transport.statusBodyHandler = { _ in (code, #"{"error":"Not found"}"#) }
        await model.load(for: account, force: true)
        #expect(model.isUnavailable)
        #expect(model.status == nil)
    }
}

@Suite("监控展示与会话路由")
struct MonitorStatusPresentationTests {
    private func make(
        _ groups: [MonitorGroupStatus], hosts: Int? = nil, containers: Int = 0,
        defaults: [String: String] = [:], hostOnly: Bool = false, queue: Int = 0
    ) -> MonitorStatusPresentation {
        let status = MonitorSystemStatus(
            healthy: true, version: "test", activeSessions: groups.filter(\.active).count,
            activeContainers: containers, uptimeDisplay: "1分钟", activeHostProcesses: hosts,
            maxConcurrentContainers: 4, queueLength: queue, adminHostOnlyMode: hostOnly, groups: groups
        )
        return .make(from: status, defaultSessionIdByWorkspace: defaults)
    }

    @Test func activeThenPendingThenIdle() {
        let result = make([
            .init(jid: "idle", sessionName: "A"),
            .init(jid: "queued", pendingTasks: 2),
            .init(jid: "d", workspaceName: "Y", sessionName: "B", active: true),
            .init(jid: "c", workspaceName: "X", sessionName: "B", active: true),
            .init(jid: "b", workspaceName: "X", sessionName: "B", active: true),
            .init(jid: "a", workspaceName: "Z", sessionName: "A", active: true, pendingMessages: true),
        ], queue: 1)
        #expect(result.rows.map(\.id) == ["a", "b", "c", "d", "queued", "idle"])
        #expect(result.runningCount == 4)
        #expect(result.rows.map(\.statusLabel) == ["运行中", "运行中", "运行中", "运行中", "排队中", "空闲"])
        #expect(result.queue.pendingSessionCount == 2)
        #expect(result.queue.summaryLabel == "1 个排队中 · 2 个会话有待处理内容")
        #expect(result.queue.previewItems.first?.detail == "Z · 有待处理消息")
        #expect(result.queue.previewItems.last?.detail == "2 个待处理任务")
    }

    @Test func previewLimitAndRoute() {
        let groups = (1...5).map { MonitorGroupStatus(jid: "w\($0)", sessionId: "main", pendingTasks: 1) }
        let queue = make(groups).queue
        #expect(queue.previewItems.count == 3)
        #expect(queue.overflowCount == 2)
        #expect(queue.previewItems.first?.routeTarget == MonitorSessionRouteTarget(workspaceJid: "w1", sessionId: "main"))
        #expect(make([]).queue.summaryLabel == "暂无排队")
    }

    @Test func loadAndModeInference() {
        let groups: [MonitorGroupStatus] = [
            .init(jid: "a", executionMode: "host", active: true),
            .init(jid: "b", executionMode: "container", active: true, displayName: "host-old"),
            .init(jid: "c", active: true, containerName: "host-1"),
            .init(jid: "d", active: true, displayName: "host-2"),
            .init(jid: "e", executionMode: "sandbox", containerName: "host-3"),
            .init(jid: "f", executionMode: "host"),
        ]
        let admin = make(groups, hosts: 5, containers: 2).activeLoad
        #expect(admin.activeTotal == 7)
        #expect(admin.activeHostProcesses == 5)
        #expect(admin.activeContainers == 2)
        #expect(admin.showsContainerQuota)
        #expect(admin.containerUtilization == 0.5)
        #expect(make([], hosts: 1, hostOnly: true).activeLoad.containerUtilization == nil)
        let visible = make(groups, containers: 4)
        #expect(visible.activeLoad.activeTotal == 4)
        #expect(visible.activeLoad.activeHostProcesses == 3)
        #expect(visible.activeLoad.activeContainers == 1)
        #expect(visible.rows.map(\.id) == ["a", "c", "d", "b", "f", "e"])
        let modeLabelsById = Dictionary(
            visible.rows.map { ($0.id, $0.executionModeLabel) },
            uniquingKeysWith: { _, latest in latest }
        )
        #expect(modeLabelsById == [
            "a": "宿主机",
            "b": "容器",
            "c": "宿主机",
            "d": "宿主机",
            "e": "未知模式",
            "f": "宿主机",
        ])
    }

    @Test func titles() {
        let named = make([.init(jid: "w", workspaceName: " Workspace ", sessionName: "Review")])
        #expect(named.rows.first?.primaryTitle == "Review")
        #expect(named.rows.first?.secondaryTitle == "Workspace")
        let cases: [(MonitorGroupStatus, String)] = [
            (.init(jid: "w", workspaceName: "Workspace", sessionName: " "), "Workspace"),
            (.init(jid: "w", sessionName: "Session"), "Session"),
            (.init(jid: "w", workspaceFolder: "Folder", groupFolder: "Group"), "Folder"),
            (.init(jid: "w", displayName: "Display", groupFolder: "Group"), "Group"),
            (.init(jid: "w", containerName: "Runner", displayName: "Display"), "Display"),
            (.init(jid: "w", containerName: "Runner"), "Runner"),
            (.init(jid: "w"), "w"),
        ]
        for (group, expected) in cases {
            #expect(make([group]).rows.first?.primaryTitle == expected)
        }
    }

    @Test func routes() {
        func target(_ jid: String, _ session: String? = nil) -> MonitorSessionRouteTarget? {
            make([.init(jid: jid, sessionId: session)], defaults: ["w": "main"]).rows.first?.routeTarget
        }
        #expect(target("w#agent:embedded", "explicit") == MonitorSessionRouteTarget(workspaceJid: "w", sessionId: "explicit"))
        #expect(target("w#agent:embedded", " ") == MonitorSessionRouteTarget(workspaceJid: "w", sessionId: "embedded"))
        #expect(target("w") == MonitorSessionRouteTarget(workspaceJid: "w", sessionId: "main"))
        #expect(target("other") == nil)
        #expect(target("#agent:embedded") == nil)
        #expect(target("other#agent:", " ") == nil)
    }

    @Test func defaultSessionResolutionAvoidsPinnedSecondaryAndUnconfirmedLiveWorkerFallback() {
        let pinnedSecondary = SessionInfo(
            id: "secondary", name: "Pinned", kind: "conversation", status: "idle",
            createdAt: "2026-12-28T00:00:00Z", pinnedAt: "2026-12-28T01:00:00Z"
        )
        let other = SessionInfo(id: "other", name: "Other", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:00:00Z")
        let main = SessionInfo(id: "main", name: "Main", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:00:00Z")
        let liveWorker = SessionInfo(
            id: "worker-live", name: "Worker", kind: "conversation", status: "running",
            createdAt: "2026-12-28T00:05:00Z", sourceKind: "work_item"
        )

        let resolved = MonitorStatusPresentation.defaultSessionIdByWorkspace(
            sessionsByWorkspace: [
                "w-with-main": [pinnedSecondary, main],
                "w-ambiguous": [pinnedSecondary, other],
                "w-sole": [pinnedSecondary],
                "w-sole-paged": [pinnedSecondary],
                "w-live-only": [liveWorker],
            ],
            liveOnlySessionIdsByWorkspace: ["w-live-only": ["worker-live"]],
            isServerListConfirmedComplete: { $0 == "w-sole" || $0 == "w-with-main" || $0 == "w-ambiguous" }
        )
        #expect(resolved["w-with-main"] == "main")
        #expect(resolved["w-ambiguous"] == nil)
        #expect(resolved["w-sole"] == "secondary")
        #expect(resolved["w-sole-paged"] == nil)
        #expect(resolved["w-live-only"] == nil)
    }

    @Test func repeatedJidWithDistinctSessionsAndComplementaryDuplicateLaneMerge() {
        let result = make([
            .init(jid: "web:w", sessionId: "s-a", sessionName: "Alpha", active: true),
            .init(jid: "web:w", sessionId: "s-b", sessionName: "Beta", pendingTasks: 1),
            .init(jid: "web:w", sessionId: "s-a", sessionName: "Alpha Pending", active: false, pendingMessages: true, pendingTasks: 2),
        ])
        #expect(result.rows.count == 2)
        #expect(Set(result.rows.map(\.id)) == ["web:w#agent:s-a", "web:w#agent:s-b"])
        let alpha = result.rows.first { $0.id == "web:w#agent:s-a" }
        #expect(alpha?.isActive == true)
        #expect(alpha?.hasPendingWork == true)
        #expect(alpha?.primaryTitle == "Alpha")
        #expect(alpha?.queueDetail == "有待处理消息 · 2 个待处理任务")
        #expect(result.queue.pendingSessionCount == 2)
    }
}
