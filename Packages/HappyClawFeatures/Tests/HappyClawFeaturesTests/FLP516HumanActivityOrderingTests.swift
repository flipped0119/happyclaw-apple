#if DEBUG
import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

@Suite("FLP-516 · Human-activity ordering across store, feed, sidebar, and quick switcher")
@MainActor
struct FLP516HumanActivityOrderingTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_798_800_000) // 2027-01-01T10:40:00Z
    private static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func iso(_ offsetSeconds: TimeInterval) -> String {
        HCISO8601.plain.string(from: Self.fixedNow.addingTimeInterval(offsetSeconds))
    }

    private func ms(_ offsetSeconds: TimeInterval) -> Int64 {
        Int64((Self.fixedNow.addingTimeInterval(offsetSeconds).timeIntervalSince1970 * 1_000).rounded())
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "io.happyclaw.tests.flp516.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        return (defaults, suite)
    }

    private func withEnvironment(
        now: Date = FLP516HumanActivityOrderingTests.fixedNow,
        _ body: @MainActor (AppEnvironment, AccountSession, SceneSession) async throws -> Void
    ) async throws {
        let (defaults, suite) = try makeDefaults()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: StubHTTPTransport(),
            stateCacheDirectory: root.appendingPathComponent("cache"),
            localStoreRootDirectory: root.appendingPathComponent("store"),
            outboxDirectory: root.appendingPathComponent("outbox"),
            now: { now },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let server = "https://flp516.example"
        let account = env.replaceSession(serverURL: server, username: "alice").next
        account.store.activateIdentity(serverURL: server, username: "alice")
        account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
        let scene = env.makeSceneSession(isMainWindow: true)
        do {
            try await body(env, account, scene)
        } catch {
            scene.disconnect()
            await account.close(reason: .cancelled).value
            throw error
        }
        scene.disconnect()
        await account.close(reason: .cancelled).value
    }

    @Test("HCSessionSwitchHistoryStore persists human interaction timestamps per account, enforces bounded cap, and cleans up on sign-out/switch")
    func humanInteractionPersistenceBoundedCapAndAccountCleanup() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store1 = HCSessionSwitchHistoryStore(maxHumanInteractionEntries: 3, userDefaults: defaults)
        store1.recordHumanInteraction(accountId: "acct-A", workspaceJid: "web:1", sessionId: "s1", at: Self.fixedNow.addingTimeInterval(-300))
        store1.recordHumanInteraction(accountId: "acct-A", workspaceJid: "web:2", sessionId: "s2", at: Self.fixedNow.addingTimeInterval(-200))
        store1.recordHumanInteraction(accountId: "acct-A", workspaceJid: "web:3", sessionId: "s3", at: Self.fixedNow.addingTimeInterval(-100))
        store1.recordHumanInteraction(accountId: "acct-A", workspaceJid: "web:4", sessionId: "s4", at: Self.fixedNow.addingTimeInterval(-10))
        store1.recordHumanInteraction(accountId: "acct-B", workspaceJid: "web:b", sessionId: "sb", at: Self.fixedNow.addingTimeInterval(-5))

        // Bounded eviction keeps only the 3 most recent entries for acct-A.
        let wsA = store1.lastHumanInteractionMsByWorkspace(accountId: "acct-A")
        let sessA = store1.lastHumanInteractionMsBySession(accountId: "acct-A")
        #expect(wsA.count == 3)
        #expect(wsA["web:1"] == nil)
        #expect(wsA["web:4"] == ms(-10))
        #expect(sessA["web:4#agent:s4"] == ms(-10))
        #expect(store1.lastHumanInteractionMsByWorkspace(accountId: "acct-B") == ["web:b": ms(-5)])

        // Relaunched store instance reads back persisted timestamps cleanly.
        let relaunched = HCSessionSwitchHistoryStore(maxHumanInteractionEntries: 3, userDefaults: defaults)
        #expect(relaunched.lastHumanInteractionMsByWorkspace(accountId: "acct-A") == wsA)
        #expect(relaunched.lastHumanInteractionMsBySession(accountId: "acct-A") == sessA)

        // Clearing acct-A removes both in-memory and UserDefaults entries without affecting acct-B.
        relaunched.clearAccount("acct-A")
        #expect(relaunched.lastHumanInteractionMsByWorkspace(accountId: "acct-A").isEmpty)
        #expect(defaults.object(forKey: HCSessionSwitchHistoryStore.humanInteractionStorageKey(for: "acct-A")) == nil)
        #expect(relaunched.lastHumanInteractionMsByWorkspace(accountId: "acct-B") == ["web:b": ms(-5)])

        // Non-persistent / ephemeral store keeps memory only and never writes to UserDefaults.
        let ephemeral = HCSessionSwitchHistoryStore(userDefaults: defaults, isPersistent: false)
        ephemeral.recordHumanInteraction(accountId: "acct-ephemeral", workspaceJid: "web:e", sessionId: "se", at: Self.fixedNow)
        #expect(ephemeral.lastHumanInteractionMsByWorkspace(accountId: "acct-ephemeral")["web:e"] == ms(0))
        #expect(defaults.object(forKey: HCSessionSwitchHistoryStore.humanInteractionStorageKey(for: "acct-ephemeral")) == nil)
    }

    @Test("Opening a session or sending a message immediately records human interaction timestamps and environment sign-out clears them")
    func userOpenAndOutboxSendRecordHumanInteractionAndSignOutClears() async throws {
        try await withEnvironment { env, account, scene in
            let store = account.store
            let wsA = WorkspaceGroup(jid: "web:a", name: "Alpha", folder: "a")
            let wsB = WorkspaceGroup(jid: "web:b", name: "Beta", folder: "b")
            store.workspaces = [wsA, wsB]
            store.sessionsByWorkspace = [
                wsA.jid: [SessionInfo(id: "s-a", name: "A Chat", createdAt: iso(-3_600))],
                wsB.jid: [SessionInfo(id: "s-b", name: "B Chat", createdAt: iso(-7_200))],
            ]

            let history = HCSessionSwitchHistoryStore.shared
            history.attach(to: env)
            let accountKey = try #require(HCSessionSwitchHistoryStore.persistentAccountKey(for: store, account: account))
            defer { history.clearHumanInteractions(forAccount: accountKey, removePersisted: true, userDefaults: store.userDefaults) }

            // User opens wsB/s-b via user action -> records timestamp immediately.
            let openTask = scene.openSessionFromUserAction(workspaceJid: wsB.jid, sessionId: "s-b")
            await openTask.value
            let afterOpen = history.humanInteractionMaps(for: store, account: account)
            #expect(afterOpen.workspaces[wsB.jid] == ms(0))
            #expect(afterOpen.sessions["web:b#agent:s-b"] == ms(0))

            // User sends a message in wsA/s-a via ChatOutboxCoordinator -> records timestamp on outbox persist.
            store.selectedWorkspaceJid = wsA.jid
            store.selectedSessionId = "s-a"
            store.connectionState = .connected(demo: false)
            store.composerText = "hello human ordering"
            _ = await ChatOutboxCoordinator.forStore(store).sendCurrentDraft()
            let afterSend = history.humanInteractionMaps(for: store, account: account)
            #expect(afterSend.workspaces[wsA.jid] == ms(0))
            #expect(afterSend.sessions["web:a#agent:s-a"] == ms(0))

            // Sign-out evicts in-memory & persisted human interactions for this account.
            await account.close(reason: .signOut(forceDiscardOutbox: true)).value
            history.sync(with: env)
            #expect(store.userDefaults.object(forKey: HCSessionSwitchHistoryStore.humanInteractionStorageKey(for: accountKey)) == nil)
        }
    }

    @Test("WorkspaceSidebarProjection sorts human-active workspaces ahead of automation-only workspaces, honors custom order, and keeps TopN free of pure automation")
    func sidebarProjectionAndDirectoryHumanFirstOrdering() async throws {
        try await withEnvironment { _, account, _ in
            let store = account.store
            let home = WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", isHome: true, isMyHome: true, lastMessageTime: iso(-10_000))
            let humanWs = WorkspaceGroup(jid: "web:human", name: "研发", folder: "dev", lastMessageTime: iso(-3_600))
            let humanOlder = WorkspaceGroup(jid: "web:older", name: "设计", folder: "design", lastMessageTime: iso(-7_200))
            let autoWs = WorkspaceGroup(jid: "web:auto", name: "自动巡检", folder: "auto", lastMessageTime: iso(-5))
            let autoRunningWs = WorkspaceGroup(jid: "web:auto-run", name: "自动构建", folder: "ci", lastMessageTime: iso(-2))
            let waitingAutoWs = WorkspaceGroup(jid: "web:auto-wait", name: "审批流水线", folder: "approve", lastMessageTime: iso(-3))
            let extraHuman1 = WorkspaceGroup(jid: "web:h1", name: "文档", folder: "docs", lastMessageTime: iso(-4_000))
            let extraHuman2 = WorkspaceGroup(jid: "web:h2", name: "测试", folder: "qa", lastMessageTime: iso(-5_000))

            store.workspaces = [autoRunningWs, autoWs, waitingAutoWs, humanOlder, extraHuman2, extraHuman1, humanWs, home]
            store.sessionsByWorkspace = [
                home.jid: [SessionInfo(id: "h-main", name: "主对话", createdAt: iso(-10_000))],
                humanWs.jid: [
                    SessionInfo(id: "dev-auto", name: "夜间自动回归", createdAt: iso(-1), sourceKind: "automation"),
                    SessionInfo(id: "dev-chat", name: "功能开发", createdAt: iso(-3_600)),
                    SessionInfo(id: "dev-chat-old", name: "旧讨论", createdAt: iso(-9_000)),
                ],
                humanOlder.jid: [SessionInfo(id: "des-chat", name: "视觉评审", createdAt: iso(-7_200))],
                extraHuman1.jid: [SessionInfo(id: "doc-chat", name: "PRD", createdAt: iso(-4_000))],
                extraHuman2.jid: [SessionInfo(id: "qa-chat", name: "回归计划", createdAt: iso(-5_000))],
                autoWs.jid: [SessionInfo(id: "cron-1", name: "巡检", createdAt: iso(-5), sourceKind: "automation")],
                autoRunningWs.jid: [SessionInfo(id: "ci-1", name: "CI Worker", status: "running", createdAt: iso(-2), sourceKind: "work_item")],
                waitingAutoWs.jid: [SessionInfo(id: "app-1", name: "发布审批", createdAt: iso(-3), sourceKind: "automation")],
            ]
            store.sharedData.runnerStates["web:auto-run#agent:ci-1"] = "running"
            store.sharedData.waitingQuestionSessionKeys.insert("web:auto-wait#agent:app-1")

            let projection = WorkspaceSidebarProjection(store: store, account: account, mode: .all, query: "", manualOpen: false)
            let orderedJids = projection.groups.flatMap(\.workspaces).map(\.jid)
            // Home -> human-active workspaces (by human timestamp desc) -> automation-only workspaces!
            #expect(orderedJids == [
                home.jid, humanWs.jid, extraHuman1.jid, extraHuman2.jid, humanOlder.jid,
                autoRunningWs.jid, waitingAutoWs.jid, autoWs.jid,
            ])

            // TopN slice (limit=5): waitingAutoWs IS kept (needs approval!), autoRunningWs and failed autoWs are NOT kept,
            // and human-active workspaces fill the remaining slots instead of automated pipelines!
            store.sharedData.systemRunFailures["web:auto#agent:cron-1"] = true
            let projectionWithAutoFail = WorkspaceSidebarProjection(store: store, account: account, mode: .all, query: "", manualOpen: false)
            let primaryGroup = try #require(projectionWithAutoFail.groups.first)
            let topSlice = projectionWithAutoFail.slice(primaryGroup, selected: home.jid, showAll: false)
            #expect(topSlice.visible.contains(where: { $0.jid == waitingAutoWs.jid }))
            #expect(!topSlice.visible.contains(where: { $0.jid == autoRunningWs.jid }))
            #expect(!topSlice.visible.contains(where: { $0.jid == autoWs.jid }))
            #expect(topSlice.visible.contains(where: { $0.jid == humanWs.jid }))

            // Directory session ordering inside humanWs places human chats before automation and honors local interaction.
            let history = HCSessionSwitchHistoryStore.shared
            history.recordHumanInteraction(for: store, account: account, workspaceJid: humanWs.jid, sessionId: "dev-chat-old", at: Self.fixedNow)
            let afterTouchProjection = WorkspaceSidebarProjection(store: store, account: account, mode: .all, query: "", manualOpen: false)
            let dirSessions = HCWorkspaceDirectoryLayout.matchedDirectorySessions(
                in: humanWs,
                sessionsByWorkspace: store.sessionsByWorkspace,
                trimmedQuery: "",
                localHumanInteractionMs: afterTouchProjection.localSessionInteractionMs
            )
            #expect(dirSessions.map(\.id) == ["dev-chat-old", "dev-chat", "dev-auto"])

            // Saved custom drag order is strictly respected over default human-activity ordering.
            let orderStore = HCWorkspaceCustomOrderStore(
                userDefaults: store.userDefaults,
                accountKey: HCSessionSwitchHistoryStore.customOrderAccountKey(for: store),
                isPersistent: true
            )
            orderStore.saveOrder([autoWs.jid, humanOlder.jid])
            let customProjection = WorkspaceSidebarProjection(store: store, account: account, mode: .all, query: "", manualOpen: false)
            let customJids = customProjection.groups.flatMap(\.workspaces).map(\.jid)
            #expect(customJids.prefix(3) == [autoWs.jid, humanOlder.jid, home.jid])
        }
    }

    @Test("SessionFeedModel demotes automated pipelines behind human chats while keeping waiting/approval pipelines lifted in 等你回复")
    func sessionFeedHumanFirstAndWaitingPipelineException() async throws {
        try await withEnvironment { _, account, scene in
            let store = account.store
            let ws = WorkspaceGroup(jid: "web:main", name: "主工作区", folder: "main", isHome: true)
            store.workspaces = [ws]

            // 26 human conversations from yesterday + 2 automation runs from today (one waiting for human approval!)
            var sessions: [SessionInfo] = [
                SessionInfo(id: "auto-quiet", name: "定时汇总", createdAt: iso(-60), lastActiveAt: iso(-60), sourceKind: "automation"),
                SessionInfo(id: "auto-waiting", name: "发布前审批", createdAt: iso(-30), lastActiveAt: iso(-30), sourceKind: "automation"),
                SessionInfo(id: "worker-quiet", name: "后台编译", createdAt: iso(-45), lastActiveAt: iso(-45), sourceKind: "work_item"),
            ]
            for i in 1...26 {
                let ts = iso(-86_400 - Double(i * 60))
                sessions.append(SessionInfo(id: "human-\(i)", name: "人工对话 \(i)", createdAt: ts, lastActiveAt: ts))
            }
            store.sessionsByWorkspace = [ws.jid: sessions]
            store.sharedData.waitingQuestionSessionKeys.insert("web:main#agent:auto-waiting")

            let model = SessionFeedModel(store: store, sceneSession: scene, promotePinned: false, userDefaults: store.userDefaults)
            model.sync(now: Self.fixedNow, calendar: Self.utc)

            // Lifting waiting MUST surface `auto-waiting` at the very top in `.needsYou` ("等你回复"),
            // even though it is an automation run and there are 26 human conversations (> screenful 25)!
            let lifted = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
            #expect(lifted.first?.bucket == .needsYou)
            let liftedIds = lifted.first?.entries.compactMap { entry -> String? in
                if case let .row(state) = entry { return state.sessionId }
                return nil
            } ?? []
            #expect(liftedIds == ["auto-waiting"])

            // Non-waiting sections lead with human conversations, NOT `auto-quiet` or `worker-quiet`.
            let nonWaitingRowIds = lifted.dropFirst().flatMap(\.entries).compactMap { entry -> String? in
                if case let .row(state) = entry { return state.sessionId }
                return nil
            }
            #expect(nonWaitingRowIds.first == "human-1")
            #expect(!nonWaitingRowIds.contains("auto-quiet"))

            // Paging past screenful (needMore: 25 -> 50) with an out-of-cut waiting automation
            // MUST include human-26 and never duplicate `auto-waiting`!
            model.needMore()
            model.sync(now: Self.fixedNow, calendar: Self.utc)
            let pagedLifted = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
            let allPagedRowIds = pagedLifted.flatMap(\.entries).compactMap { entry -> String? in
                if case let .row(state) = entry { return state.sessionId }
                return nil
            }
            #expect(allPagedRowIds.contains("human-26"), "Human conversation #26 must never be skipped when paging past an out-of-cut waiting exception")
            #expect(allPagedRowIds.count(where: { $0 == "auto-waiting" }) == 1, "Waiting automation must appear exactly once after paging")
            #expect(Set(allPagedRowIds).count == allPagedRowIds.count)

            // Recording local human interaction on `human-10` immediately lifts it to the front of `.today`!
            HCSessionSwitchHistoryStore.shared.recordHumanInteraction(
                for: store, account: account, workspaceJid: ws.jid, sessionId: "human-10", at: Self.fixedNow
            )
            model.sync(now: Self.fixedNow, calendar: Self.utc)
            let afterBoost = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
            #expect(afterBoost.first?.bucket == .needsYou)
            #expect(afterBoost.dropFirst().first?.bucket == .today)
            let todayFirstId: String? = {
                if case let .row(state)? = afterBoost.dropFirst().first?.entries.first { return state.sessionId }
                return nil
            }()
            #expect(todayFirstId == "human-10")
        }
    }

    @Test("Keyboard previous-session shortcut records human interaction timestamps")
    func keyboardPreviousSessionRecordsHumanInteraction() async throws {
        try await withEnvironment { env, account, scene in
            let store = account.store
            let wsA = WorkspaceGroup(jid: "web:a", name: "Alpha", folder: "a")
            let wsB = WorkspaceGroup(jid: "web:b", name: "Beta", folder: "b")
            store.workspaces = [wsA, wsB]
            store.sessionsByWorkspace = [
                wsA.jid: [SessionInfo(id: "s-a", name: "A Chat", createdAt: iso(-3_600))],
                wsB.jid: [SessionInfo(id: "s-b", name: "B Chat", createdAt: iso(-7_200))],
            ]
            let history = HCSessionSwitchHistoryStore(userDefaults: store.userDefaults)
            let accountKey = try #require(HCSessionSwitchHistoryStore.persistentAccountKey(for: store, account: account))
            defer { history.clearHumanInteractions(forAccount: accountKey, removePersisted: true, userDefaults: store.userDefaults) }

            scene.selectedWorkspaceJid = wsA.jid
            scene.selectedSessionId = "s-a"
            history.recordTransition(in: scene, toWorkspaceJid: wsB.jid, sessionId: "s-b")
            scene.selectedWorkspaceJid = wsB.jid
            scene.selectedSessionId = "s-b"

            let target = await HappyClawWindowCommands.performSwitchToPreviousSession(
                scene: scene,
                store: store,
                historyStore: history
            )
            #expect(target == HCSessionReference(workspaceJid: wsA.jid, sessionId: "s-a"))
            let maps = history.humanInteractionMaps(for: store, account: account)
            #expect(maps.workspaces[wsA.jid] == ms(0))
            #expect(maps.sessions["web:a#agent:s-a"] == ms(0))

            // Cycle order stays linear A -> B -> C (humans before automations) regardless of local interaction bumps.
            let cycleSessions = [
                SessionInfo(id: "auto", name: "Auto", createdAt: iso(-1), sourceKind: "automation"),
                SessionInfo(id: "a", name: "A", createdAt: iso(-10)),
                SessionInfo(id: "b", name: "B", createdAt: iso(-20)),
                SessionInfo(id: "c", name: "C", createdAt: iso(-30)),
            ]
            let ids = HappyClawWindowCommands.cycleSessionOrder(for: cycleSessions)
            #expect(ids == ["a", "b", "c", "auto"])
            let step1 = HCSessionCycle.adjacent(in: ids, current: "a", offset: 1)
            let step2 = HCSessionCycle.adjacent(in: ids, current: step1, offset: 1)
            #expect(step1 == "b")
            #expect(step2 == "c")
        }
    }

    @Test("Incremental append keeps in-cut waiting automation runs out of rebuilt automation groups")
    func incrementalAppendExcludesWaitingAutomationFromGroup() async throws {
        try await withEnvironment { _, account, scene in
            let store = account.store
            let ws = WorkspaceGroup(jid: "web:main", name: "主工作区", folder: "main", isHome: true)
            store.workspaces = [ws]

            // 10 human chats + 20 spawns (count toward screenful) + 1 in-cut waiting automation + 1 quiet automation
            // + 1 trailing automation beyond the 25-line cut.
            var sessions: [SessionInfo] = []
            for i in 1...10 {
                let ts = iso(-Double(i * 60))
                sessions.append(SessionInfo(id: "h-\(i)", name: "Human \(i)", createdAt: ts, lastActiveAt: ts))
            }
            for i in 1...20 {
                let ts = iso(-Double(1_000 + i * 60))
                sessions.append(SessionInfo(id: "sp-\(i)", name: "Spawn \(i)", kind: "spawn", createdAt: ts))
            }
            sessions.append(SessionInfo(id: "auto-wait", name: "等待审批", createdAt: iso(-5), lastActiveAt: iso(-5), sourceKind: "automation"))
            sessions.append(SessionInfo(id: "auto-1", name: "巡检 1", createdAt: iso(-10), lastActiveAt: iso(-10), sourceKind: "automation"))
            sessions.append(SessionInfo(id: "auto-2", name: "巡检 2", createdAt: iso(-5_000), lastActiveAt: iso(-5_000), sourceKind: "automation"))
            store.sessionsByWorkspace = [ws.jid: sessions]
            store.sharedData.waitingQuestionSessionKeys.insert("web:main#agent:auto-wait")

            let incremental = SessionFeedModel(store: store, sceneSession: scene, promotePinned: false, userDefaults: store.userDefaults)
            incremental.sync(now: Self.fixedNow, calendar: Self.utc)
            incremental.needMore()
            incremental.sync(now: Self.fixedNow, calendar: Self.utc)

            let reference = SessionFeedModel(store: store, sceneSession: scene, promotePinned: false, userDefaults: store.userDefaults)
            reference.needMore()
            reference.sync(now: Self.fixedNow, calendar: Self.utc)

            #expect(incremental.renderedSections == reference.renderedSections)
            let group = incremental.renderedSections.flatMap(\.entries).compactMap { entry -> AutomationGroupViewState? in
                if case let .automationGroup(g) = entry { return g }
                return nil
            }.first
            #expect(group?.count == 2, "Waiting automation must stay unfolded and excluded from the collapsed automation group count")
        }
    }

    @Test("QuickWorkspaceSwitcherLayoutPolicy orders workspaces and sessions human-first while preserving pending quick section")
    func quickWorkspaceSwitcherHumanFirstOrdering() {
        let wsHuman = WorkspaceGroup(jid: "web:h", name: "产品", folder: "prod", lastMessageTime: iso(-600))
        let wsAuto = WorkspaceGroup(jid: "web:a", name: "自动化", folder: "auto", lastMessageTime: iso(-5))
        let sessionsByWs: [String: [SessionInfo]] = [
            wsHuman.jid: [
                SessionInfo(id: "h-auto", name: "定时推送", createdAt: iso(-10), sourceKind: "automation"),
                SessionInfo(id: "h-old", name: "需求对齐", createdAt: iso(-3_600)),
                SessionInfo(id: "h-new", name: "方案讨论", createdAt: iso(-600)),
            ],
            wsAuto.jid: [
                SessionInfo(id: "a-1", name: "每日巡检", createdAt: iso(-5), sourceKind: "automation"),
            ],
        ]

        let orderedWs = QuickWorkspaceSwitcherLayoutPolicy.orderedWorkspaces(
            [wsAuto, wsHuman],
            sessionsByWorkspace: sessionsByWs
        )
        #expect(orderedWs.map(\.jid) == [wsHuman.jid, wsAuto.jid])

        let orderedHumanSessions = QuickWorkspaceSwitcherLayoutPolicy.orderedSessions(
            in: wsHuman.jid,
            sessions: sessionsByWs[wsHuman.jid] ?? [],
            localSessionInteractionMs: ["web:h#agent:h-old": ms(-1)]
        )
        #expect(orderedHumanSessions.map(\.id) == ["h-old", "h-new", "h-auto"])

        // Pending automation in wsAuto still surfaces in the top "运行中与待处理" quick section.
        let quick = QuickWorkspaceSwitcherQuickSectionsPolicy.buildSections(
            workspaces: orderedWs,
            sessionsByWorkspace: [wsHuman.jid: orderedHumanSessions, wsAuto.jid: sessionsByWs[wsAuto.jid] ?? []],
            current: nil,
            mru: HCSessionMRUHistory(),
            runningKeys: [],
            pendingKeys: ["web:a#agent:a-1"]
        )
        #expect(quick.activeEntries.map(\.session.id) == ["a-1"])
        #expect(quick.activeEntries.first?.status == .pending)
    }
}
#endif
