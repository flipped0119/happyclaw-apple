#if DEBUG
import Foundation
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
    private static let workspaceJid = "web:perf-main"
    private static let fixedNow = Date(timeIntervalSince1970: 1_796_774_400) // 2026-12-09 00:00:00Z
    private static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeStore(sessionCount: Int = 240) throws -> (AppStore, UserDefaults, String) {
        let suite = "io.happyclaw.session-budget.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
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
        #expect(byId["s-000"]?.timeLabel == nil)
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

    @Test("Saved workspace scope persists per account and falls back to all if deleted")
    func savedScopePersistsAndFallsBack() throws {
        let (store, defaults, suite) = try makeStore(sessionCount: 5)
        defer { defaults.removePersistentDomain(forName: suite) }

        let model1 = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model1.setScope(.workspace(Self.workspaceJid))

        let model2 = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model2.restoreSavedScopeIfNeeded()
        #expect(model2.scope == .workspace(Self.workspaceJid))

        // Workspace removed -> reconciles cleanly back to .all.
        store.workspaces = []
        model2.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        #expect(model2.scope == .all)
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
