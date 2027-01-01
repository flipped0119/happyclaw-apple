#if DEBUG
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif

private final class SessionBudgetCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Session list incremental paging and render budget (#121 / #50)", .serialized)
@MainActor
struct SessionListRenderBudgetTests {
    private nonisolated static let workspaceJid = "web:perf-main"
    private static let fixedNow = Date(timeIntervalSince1970: 1_796_774_400) // 2026-12-09 00:00:00Z
    private static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeStore(sessionCount: Int = 240) throws -> (AppStore, UserDefaults, String) {
        let suite = "io.happyclaw.session-budget.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let store = AppStore(
            keychain: SessionBudgetCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let ws = WorkspaceGroup(jid: Self.workspaceJid, name: "主工作区", folder: "main", isHome: true)
        store.workspaces = [ws]
        let formatter = ISO8601DateFormatter()
        let sessions: [SessionInfo] = (0..<sessionCount).map { index in
            let ts = Self.fixedNow.addingTimeInterval(-Double(index) * 900)
            let iso = formatter.string(from: ts)
            return SessionInfo(
                id: String(format: "s-%03d", index),
                name: "会话 \(index)",
                kind: "conversation",
                createdAt: iso,
                lastActiveAt: iso,
                lastMessagePreview: "一段长摘要 \(index)"
            )
        }
        store.sessionsByWorkspace = [Self.workspaceJid: sessions]
        return (store, defaults, suite)
    }

    @Test("Load-more appends tail rows incrementally without rebuilding or invalidating existing rows")
    func loadMoreAppendsIncrementally() throws {
        let (store, defaults, suite) = try makeStore(sessionCount: 240)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)

        let initialRows = model.renderedSections.flatMap { section in
            section.entries.compactMap { entry -> SessionRowViewState? in
                if case .row(let state) = entry { return state }
                return nil
            }
        }
        #expect(initialRows.count == 25)
        #expect(model.fullRebuildCount == 1)
        #expect(model.incrementalAppendCount == 0)
        // Prefetch trigger is 5 rows before the bottom (index 20 for 25 rows).
        #expect(model.prefetchTriggerId == initialRows[20].id)

        // Trigger 3 consecutive screenfuls via the 5th-from-bottom row.
        for expectedCount in [50, 75, 100] {
            let trigger = try #require(model.prefetchTriggerId)
            model.handleRowAppear(trigger, now: Self.fixedNow, calendar: Self.utcCalendar)
            let rows = model.renderedSections.flatMap { section in
                section.entries.compactMap { entry -> SessionRowViewState? in
                    if case .row(let state) = entry { return state }
                    return nil
                }
            }
            #expect(rows.count == expectedCount)
            // Every previously built prefix row must stay identical (Equatable fast path).
            #expect(Array(rows.prefix(25)) == initialRows)
        }

        #expect(model.fullRebuildCount == 1, "Load-more must not re-sort or rebuild the full 240-row list")
        #expect(model.incrementalAppendCount == 3)
    }

    @Test("100 streaming deltas keep streamingSessionKeys steady and cause zero list rebuilds or patches")
    func streamingDeltasDoNotInvalidateFeed() throws {
        let (store, defaults, suite) = try makeStore(sessionCount: 60)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        let key = SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: "s-000")

        // Transition idle -> running once (should take the in-place live patch fast path).
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "A"))
        store.reducerBySessionKey[key] = reducer
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        #expect(model.fullRebuildCount == 1)
        #expect(model.livePatchCount == 1)

        // Push 100 more streaming deltas while still running: zero rebuilds, zero patches.
        for i in 0..<100 {
            reducer.apply(StreamEventPayload(eventType: "text_delta", text: "token-\(i) "))
            store.reducerBySessionKey[key] = reducer
            model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        }
        #expect(model.fullRebuildCount == 1)
        #expect(model.livePatchCount == 1)
    }

    @Test("Trailing status priority: stopping > waitingAnswer > running > failed > usageLimitWait > time")
    func trailingStatusPriorityAndUnreadToggle() throws {
        let (store, defaults, suite) = try makeStore(sessionCount: 10)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        let key0 = SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: "s-000")
        let key1 = SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: "s-001")
        let key2 = SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: "s-002")
        let key3 = SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: "s-003")

        // s-000: running with AskUserQuestion -> waitingAnswer
        var askReducer = StreamTurnReducer()
        askReducer.apply(StreamEventPayload(
            eventType: "tool_use_start",
            toolUseId: "q1",
            toolName: "AskUserQuestion",
            questions: [StepQuestion(question: "继续吗？", options: ["继续", "取消"])]
        ))
        store.reducerBySessionKey[key0] = askReducer
        // s-001: running -> running
        store.runnerStates[key1] = "running"
        // s-002: failed -> failed
        store.sharedData.systemRunFailures[key2] = true
        // s-003: usage limit wait -> usageLimitWait
        store.usageLimitWaits[key3] = UsageLimitWait(chatJid: key3, resumeAt: nil)

        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        let byId = Dictionary(uniqueKeysWithValues: model.renderedSections.flatMap { section in
            section.entries.compactMap { entry -> (String, SessionRowViewState)? in
                if case .row(let state) = entry { return (state.sessionId, state) }
                return nil
            }
        })

        #expect(byId["s-000"]?.trailingStatus == .waitingAnswer)
        #expect(byId["s-000"]?.timeLabel != nil)
        #expect(byId["s-001"]?.trailingStatus == .running)
        #expect(byId["s-002"]?.trailingStatus == .failed)
        #expect(byId["s-003"]?.trailingStatus == .usageLimitWait)
        #expect(byId["s-004"]?.trailingStatus == nil)
        #expect(byId["s-004"]?.timeLabel != nil)

        // Unread toggle uses live-patch fast path (no full rebuild).
        let rebuildsBefore = model.fullRebuildCount
        model.toggleUnread(workspaceJid: Self.workspaceJid, sessionId: "s-004", now: Self.fixedNow)
        let afterUnread = model.renderedSections.flatMap(\.entries).compactMap { entry -> SessionRowViewState? in
            if case .row(let state) = entry, state.sessionId == "s-004" { return state }
            return nil
        }.first
        #expect(afterUnread?.isUnread == true)
        #expect(model.fullRebuildCount == rebuildsBefore)
    }

    @Test("Recent scope defaults to all across restarts and falls back to all if filtered workspace is deleted")
    func savedScopePersistsAndFallsBack() throws {
        let (store, defaults, suite) = try makeStore(sessionCount: 5)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model1 = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model1.setScope(.workspace(Self.workspaceJid))
        #expect(model1.scope == .workspace(Self.workspaceJid))

        // FLP-505: restarting Recent Conversations clears any single-workspace lock back to `.all`.
        let model2 = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model2.restoreSavedScopeIfNeeded()
        #expect(model2.scope == .all)

        // Active in-session single-workspace filter still reconciles back to `.all` if that workspace is deleted.
        model2.setScope(.workspace(Self.workspaceJid))
        #expect(model2.scope == .workspace(Self.workspaceJid))
        store.workspaces = []
        model2.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        #expect(model2.scope == .all)
    }

    @Test("startObserving -> stopObserving -> startObserving never leaks duplicate observation chains")
    func observationGenerationPreventsDuplicateChains() async throws {
        let (store, defaults, suite) = try makeStore(sessionCount: 10)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        defer { model.stopObserving() }

        // Simulate repeated push/pop navigation cycles without mutating store in between.
        for _ in 0..<5 {
            model.startObserving()
            model.stopObserving()
        }
        model.startObserving()

        let syncsBefore = model.syncCallCount
        let rebuildsBefore = model.fullRebuildCount

        // Mutate sessionsByWorkspace once: only the single active observation chain may fire.
        let iso = ISO8601DateFormatter().string(from: Self.fixedNow)
        var list = store.sessionsByWorkspace[Self.workspaceJid] ?? []
        list.insert(SessionInfo(id: "s-new", name: "新对话", kind: "conversation", createdAt: iso, lastActiveAt: iso), at: 0)
        store.sessionsByWorkspace[Self.workspaceJid] = list

        // Yield main actor turns so any leaked onChange tasks would also run.
        for _ in 0..<10 {
            await Task.yield()
        }

        #expect(model.syncCallCount == syncsBefore + 1, "Expected exactly 1 sync from the sole active observation chain, got \(model.syncCallCount - syncsBefore)")
        #expect(model.fullRebuildCount == rebuildsBefore + 1)
    }

    @Test(
        "Incremental append matches full rebuild across pinned rows, collapsed/expanded automation groups, and multi-bucket boundaries",
        arguments: [
            (SessionFeed.Scope.all, false),
            (SessionFeed.Scope.all, true),
            (SessionFeed.Scope.workspace(SessionListRenderBudgetTests.workspaceJid), false),
            (SessionFeed.Scope.workspace(SessionListRenderBudgetTests.workspaceJid), true),
        ]
    )
    func incrementalAppendMatchesFullRebuildWithAutomationAndPins(
        scope: SessionFeed.Scope,
        expandAutomationGroups: Bool
    ) throws {
        let suite = "io.happyclaw.equiv.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: SessionBudgetCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let ws1 = WorkspaceGroup(jid: Self.workspaceJid, name: "主工作区", folder: "main", isHome: true)
        let ws2 = WorkspaceGroup(jid: "web:secondary", name: "副工作区", folder: "sec")
        store.workspaces = [ws1, ws2]

        // Fixed reference: 2026-12-09 18:00:00Z so today, yesterday, lastSevenDays, and earlier are all populated.
        let now = Date(timeIntervalSince1970: 1_796_839_200)
        let fmt = ISO8601DateFormatter()

        // Build 65 mixed sessions across all 4 time buckets, including pinned conversations and
        // automation runs that straddle page boundaries (25 -> 50 -> 75).
        var ws1Sessions: [SessionInfo] = []
        // 3 pinned sessions (older timestamps, promoted to .pinned in workspace scope)
        for p in 0..<3 {
            let iso = fmt.string(from: now.addingTimeInterval(-Double(10 + p) * 86_400))
            ws1Sessions.append(SessionInfo(
                id: "pin-\(p)", name: "置顶 \(p)", kind: "conversation",
                createdAt: iso, lastActiveAt: iso, pinnedAt: iso
            ))
        }
        // Today: 14 conversations + 4 automation runs (some before limit 25, some after)
        for i in 0..<18 {
            let iso = fmt.string(from: now.addingTimeInterval(-Double(i + 1) * 600))
            let isAuto = i % 4 == 2
            ws1Sessions.append(SessionInfo(
                id: "today-\(i)",
                name: isAuto ? "自动任务今天 \(i)" : "今天对话 \(i)",
                kind: "conversation",
                status: isAuto && i == 6 ? "error" : "idle",
                createdAt: iso,
                lastActiveAt: iso,
                sourceKind: isAuto ? "automation" : nil
            ))
        }
        // Yesterday: 14 conversations + 6 automation runs (straddling limit=25 boundary!)
        for i in 0..<20 {
            let iso = fmt.string(from: now.addingTimeInterval(-86_400 - Double(i + 1) * 600))
            let isAuto = i % 3 == 1
            ws1Sessions.append(SessionInfo(
                id: "yday-\(i)",
                name: isAuto ? "自动任务昨天 \(i)" : "昨天对话 \(i)",
                kind: "conversation",
                status: isAuto && i == 10 ? "error" : "idle",
                createdAt: iso,
                lastActiveAt: iso,
                sourceKind: isAuto ? "automation" : nil
            ))
        }
        // Last 7 days: 12 conversations + 4 automation runs
        for i in 0..<16 {
            let iso = fmt.string(from: now.addingTimeInterval(-3 * 86_400 - Double(i + 1) * 600))
            let isAuto = i % 4 == 0
            ws1Sessions.append(SessionInfo(
                id: "week-\(i)",
                name: isAuto ? "自动任务本周 \(i)" : "本周对话 \(i)",
                kind: "conversation",
                createdAt: iso,
                lastActiveAt: iso,
                sourceKind: isAuto ? "automation" : nil
            ))
        }
        // Earlier: 12 conversations + 4 automation runs
        for i in 0..<16 {
            let iso = fmt.string(from: now.addingTimeInterval(-20 * 86_400 - Double(i + 1) * 600))
            let isAuto = i % 4 == 1
            ws1Sessions.append(SessionInfo(
                id: "old-\(i)",
                name: isAuto ? "自动任务更早 \(i)" : "更早对话 \(i)",
                kind: "conversation",
                status: isAuto && i == 9 ? "error" : "idle",
                createdAt: iso,
                lastActiveAt: iso,
                sourceKind: isAuto ? "automation" : nil
            ))
        }
        let ws2Iso = fmt.string(from: now.addingTimeInterval(-86_400 - 1500))
        store.sessionsByWorkspace = [
            ws1.jid: ws1Sessions,
            ws2.jid: [
                SessionInfo(id: "sec-1", name: "副工作区对话", kind: "conversation", createdAt: ws2Iso, lastActiveAt: ws2Iso),
                SessionInfo(id: "sec-auto", name: "副工作区自动", kind: "conversation", status: "error", createdAt: ws2Iso, lastActiveAt: ws2Iso, sourceKind: "automation"),
            ],
        ]

        // Model A: incremental path (page 1 -> page 2 -> page 3 via handleRowAppear / needMore).
        let incremental = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        incremental.setScope(scope)
        incremental.sync(now: now, calendar: Self.utcCalendar)
        if expandAutomationGroups {
            for bucket in [SessionFeedGrouping.Bucket.today, .yesterday, .lastSevenDays, .earlier] {
                incremental.toggleGroup(SessionFeedGrouping.AutomationGroup.id(for: bucket))
            }
            incremental.sync(now: now, calendar: Self.utcCalendar)
        }
        let rebuildsBeforePaging = incremental.fullRebuildCount

        // Trigger two incremental appends (25 -> 50 -> 75).
        for _ in 0..<2 {
            if let trigger = incremental.prefetchTriggerId {
                incremental.handleRowAppear(trigger, now: now, calendar: Self.utcCalendar)
            }
        }
        #expect(incremental.incrementalAppendCount == 2)
        #expect(incremental.fullRebuildCount == rebuildsBeforePaging, "Appending across buckets & automation groups must stay incremental")

        // Model B: brand-new full rebuild at the exact same final limit, scope, and expandedGroupIds.
        let reference = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        reference.setScope(scope)
        while reference.limit < incremental.limit {
            reference.needMore()
        }
        if expandAutomationGroups {
            for bucket in [SessionFeedGrouping.Bucket.today, .yesterday, .lastSevenDays, .earlier] {
                reference.toggleGroup(SessionFeedGrouping.AutomationGroup.id(for: bucket))
            }
        }
        reference.sync(now: now, calendar: Self.utcCalendar)

        #expect(incremental.renderedSections == reference.renderedSections)
    }

    @Test("In-place live status patch updates collapsed automation group failed/running counts without full rebuild")
    func livePatchUpdatesAutomationGroupCounts() throws {
        let suite = "io.happyclaw.auto-live.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: SessionBudgetCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.workspaces = [WorkspaceGroup(jid: Self.workspaceJid, name: "主工作区", folder: "main", isHome: true)]
        let iso = ISO8601DateFormatter().string(from: Self.fixedNow)
        store.sessionsByWorkspace = [
            Self.workspaceJid: [
                SessionInfo(id: "conv-1", name: "对话 1", kind: "conversation", createdAt: iso, lastActiveAt: iso),
                SessionInfo(id: "auto-1", name: "自动 1", kind: "conversation", createdAt: iso, lastActiveAt: iso, sourceKind: "automation"),
                SessionInfo(id: "auto-2", name: "自动 2", kind: "conversation", createdAt: iso, lastActiveAt: iso, sourceKind: "automation"),
            ]
        ]

        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        let rebuildsBefore = model.fullRebuildCount

        let auto1Key = SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: "auto-1")
        let auto2Key = SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: "auto-2")
        store.sharedData.systemRunFailures[auto1Key] = true
        store.runnerStates[auto2Key] = "running"
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)

        let group = model.renderedSections.flatMap(\.entries).compactMap { entry -> AutomationGroupViewState? in
            if case .automationGroup(let g) = entry { return g }
            return nil
        }.first
        #expect(group?.count == 2)
        #expect(group?.failedCount == 1)
        #expect(group?.runningCount == 1)
        #expect(group?.summaryText == "自动化运行 2 次 · 1 次失败")
        #expect(model.fullRebuildCount == rebuildsBefore)
        #expect(model.livePatchCount == 1)
    }

    #if os(macOS)
    private func host<V: View>(_ view: V) -> (NSWindow, NSHostingView<V>) {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 380, height: 1800)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    @Test("Hosted Equatable session rows skip body re-evaluation for unchanged rows on live patch and tail append")
    func hostedRowsSkipUnchangedEvaluations() throws {
        let probe = RenderProbe.Scope()
        defer { RenderProbe.reset(probe) }

        let (store, defaults, suite) = try makeStore(sessionCount: 60)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        let palette = HappyClawPalette(scheme: HappyClawColorScheme.allCases[0], isDark: false, useAnthropicSerif: false)

        let makeHostView: () -> AnyView = {
            let callbacks = SessionListRowCallbacks(
                onOpen: { _ in },
                onTogglePin: { _ in },
                onRename: { _ in },
                onToggleUnread: { _ in },
                onOpenWorkspace: { _ in },
                onInterrupt: { _ in },
                onDelete: { _ in }
            )
            return AnyView(
                VStack(spacing: 0) {
                    ForEach(model.renderedSections) { section in
                        ForEach(section.entries) { entry in
                            if case .row(let state) = entry {
                                SessionListRowView(state: state, palette: palette, callbacks: callbacks)
                                    .equatable()
                            }
                        }
                    }
                }
                .renderProbeScope(probe)
            )
        }

        let (window, hosting) = host(makeHostView())
        defer { window.close() }
        #expect(RenderProbe.count(RenderProbe.sessionListRow, in: probe) == 25)

        // Flip 1 row's running state: only that 1 row evaluates body; the other 24 stay at 0.
        RenderProbe.reset(probe)
        let key0 = SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: "s-000")
        store.runnerStates[key0] = "running"
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        hosting.rootView = makeHostView()
        hosting.layoutSubtreeIfNeeded()
        #expect(RenderProbe.count(RenderProbe.sessionListRow, in: probe) == 1)

        // Append 25 more tail rows: only the 25 newly appended rows evaluate; earlier 25 stay at 0.
        RenderProbe.reset(probe)
        let trigger = try #require(model.prefetchTriggerId)
        model.handleRowAppear(trigger, now: Self.fixedNow, calendar: Self.utcCalendar)
        hosting.rootView = makeHostView()
        hosting.layoutSubtreeIfNeeded()
        #expect(RenderProbe.count(RenderProbe.sessionListRow, in: probe) == 25)
    }
    #endif
}
#endif
