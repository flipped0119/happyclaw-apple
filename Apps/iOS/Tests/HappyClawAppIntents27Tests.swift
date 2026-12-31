import AppIntents
import Foundation
import HappyClawCore
import HappyClawFeatures
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClaw

private final class IntentsTestCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) {
        self.stored = initial
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func clear() {
        lock.withLock { stored = nil }
    }
}

@Suite("HappyClaw App Intents 26/27 Modernization")
@MainActor
struct HappyClawAppIntents27Tests {
    private func makeIsolatedFixture() throws -> (
        suiteName: String,
        defaults: UserDefaults,
        environment: AppEnvironment,
        appLock: AppLockCoordinator
    ) {
        let suiteName = "io.happyclaw.intents27.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defaults.set(true, forKey: "happyclaw.apple.retired_voice_engines_cleaned.v1")
        let appLock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let environment = AppEnvironment(
            keychain: IntentsTestCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        return (suiteName, defaults, environment, appLock)
    }

    // MARK: - Supported Modes Declarations

    @Test("核心 App Intents 声明正确的 supportedModes 且兼容双端")
    func supportedModesDeclarations() {
        #expect(OpenHappyClawSession.supportedModes == .foreground(.immediate))
        #expect(ViewHappyClawPending.supportedModes == .foreground(.immediate))
        #expect(StartHappyClawTask.supportedModes == [.background, .foreground(.dynamic)])
        #expect(HCShowPendingInboxCardIntent.supportedModes == .background)
        #expect(HCRefreshPendingInboxIntent.supportedModes == .background)
        #expect(HCRefreshPendingInboxIntent.isDiscoverable == false)
        #expect(HappyClawShortcuts.appShortcuts.count >= 4)

        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            #expect(HCDispatchBackgroundTaskIntent.supportedModes == .background)
            #expect(HCDispatchBackgroundTaskIntent.allowedExecutionTargets == .main)
            #expect(HappyClawShortcuts.appShortcuts.count >= 5)
        }
        #endif
    }

    // MARK: - Session Composite ID Stability & Validation

    @Test("HCSessionAppEntity 复合 ID 编码与解析确定且可逆，非法输入返回 nil")
    func sessionCompositeIdentifierRoundTrip() {
        let encoded = HCSessionAppEntity.makeIdentifier(workspaceJid: "web:main", sessionId: "session-42")
        #expect(encoded == "web:main::session-42")

        let parsed = HCSessionAppEntity.parseIdentifier(encoded)
        #expect(parsed?.workspaceJid == "web:main")
        #expect(parsed?.sessionId == "session-42")

        let entity = HCSessionAppEntity(
            workspaceJid: "web:main",
            sessionId: "session-42",
            title: "发布排查",
            workspaceName: "主工作区",
            preview: "日志定位完成"
        )
        #expect(entity.id == encoded)
        #expect(entity.spotlightDisplayName == "主工作区 · 发布排查")
        #expect(entity.spotlightDescription == "日志定位完成")

        // Reject malformed composite identifiers
        #expect(HCSessionAppEntity.parseIdentifier("") == nil)
        #expect(HCSessionAppEntity.parseIdentifier("web:main") == nil)
        #expect(HCSessionAppEntity.parseIdentifier("::session-42") == nil)
        #expect(HCSessionAppEntity.parseIdentifier("web:main::") == nil)
        #expect(HCSessionAppEntity.parseIdentifier("   ::session-42") == nil)
        #expect(HCSessionAppEntity.parseIdentifier("web:main::   ") == nil)
    }

    // MARK: - Fail-Closed Query Behavior

    @Test("工作区与会话 Query 在无环境、未登录或已锁定时均安全返回空数组")
    func entityQueriesFailClosedWhenUnavailableOrLocked() async throws {
        let fixture = try makeIsolatedFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        // 1. Nil environment
        #expect(HCWorkspaceEntityQuery.snapshotEntities(in: nil, appLock: fixture.appLock).isEmpty)
        #expect(HCSessionEntityQuery.snapshotEntities(in: nil, appLock: fixture.appLock).isEmpty)

        // 2. Signed-out environment
        #expect(HCWorkspaceEntityQuery.snapshotEntities(in: fixture.environment, appLock: fixture.appLock).isEmpty)
        #expect(HCSessionEntityQuery.snapshotEntities(in: fixture.environment, appLock: fixture.appLock).isEmpty)

        // 3. Connected demo session returns populated workspaces & sessions
        let account = fixture.environment.enterDemoSession()
        let workspaces = HCWorkspaceEntityQuery.snapshotEntities(in: fixture.environment, appLock: fixture.appLock)
        let sessions = HCSessionEntityQuery.snapshotEntities(in: fixture.environment, appLock: fixture.appLock)
        #expect(!workspaces.isEmpty)
        #expect(!sessions.isEmpty)

        // Resolve preserves order and deduplicates repeated IDs
        let firstWorkspace = try #require(workspaces.first)
        let resolvedWorkspaces = HCWorkspaceEntityQuery.resolveEntities(
            for: [firstWorkspace.id, firstWorkspace.id, "nonexistent:ws"],
            in: fixture.environment,
            appLock: fixture.appLock
        )
        #expect(resolvedWorkspaces.map(\.id) == [firstWorkspace.id])

        // String matching filters accurately
        let matchedWorkspaces = HCWorkspaceEntityQuery.searchEntities(
            matching: firstWorkspace.name,
            in: fixture.environment,
            appLock: fixture.appLock
        )
        #expect(matchedWorkspaces.contains(where: { $0.id == firstWorkspace.id }))

        let firstSession = try #require(sessions.first)
        let resolvedSessions = HCSessionEntityQuery.resolveEntities(
            for: [firstSession.id, firstSession.id, "missing::id"],
            in: fixture.environment,
            appLock: fixture.appLock
        )
        #expect(resolvedSessions.map(\.id) == [firstSession.id])

        // 4. Locking App Lock immediately redacts both queries to empty
        let enabled = await fixture.appLock.setEnabled(true)
        try #require(enabled)
        fixture.appLock.lockIfEnabled()
        #expect(fixture.appLock.effectiveIsLocked)
        #expect(HCWorkspaceEntityQuery.snapshotEntities(in: fixture.environment, appLock: fixture.appLock).isEmpty)
        #expect(HCSessionEntityQuery.snapshotEntities(in: fixture.environment, appLock: fixture.appLock).isEmpty)
        #expect(HCWorkspaceEntityQuery.resolveEntities(for: [firstWorkspace.id], in: fixture.environment, appLock: fixture.appLock).isEmpty)
        #expect(HCSessionEntityQuery.resolveEntities(for: [firstSession.id], in: fixture.environment, appLock: fixture.appLock).isEmpty)

        // Close demo session cleanly
        _ = account
        _ = fixture.environment.closeCurrentSession(reason: .signOut())
    }

    // MARK: - SyncableEntityIdentifier & EntityOwnership (iOS / macOS 27)

    @Test("SyncableEntityIdentifier 稳定性与 EntityOwnership 归属判定")
    func syncableIdentifierAndOwnershipSemantics() {
        let personalWorkspace = HCWorkspaceAppEntity(
            workspace: WorkspaceGroup(jid: "web:home", name: "我的主工作区", folder: "home", isHome: true)
        )
        let sharedWorkspace = HCWorkspaceAppEntity(
            workspace: WorkspaceGroup(
                jid: "feishu:oc_team",
                name: "团队群",
                folder: "team",
                kind: "im",
                isHome: false,
                conversationSource: "feishu"
            )
        )
        let session = HCSessionAppEntity(
            workspaceJid: sharedWorkspace.id,
            sessionId: "s-100",
            title: "需求对齐",
            workspaceName: sharedWorkspace.name,
            isSharedWorkspace: sharedWorkspace.isSharedWorkspace
        )

        #expect(personalWorkspace.isSharedWorkspace == false)
        #expect(sharedWorkspace.isSharedWorkspace == true)

        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            // Stable round-trip through SyncableEntityIdentifier<String, String>
            let wsSyncID = personalWorkspace.syncableIdentifier
            #expect(wsSyncID == SyncableEntityIdentifier(id: "web:home"))
            #expect(wsSyncID.local == "web:home")
            #expect(wsSyncID.stable == "web:home")
            let decodedWsSyncID = SyncableEntityIdentifier<String, String>.entityIdentifier(
                for: wsSyncID.entityIdentifierString
            )
            #expect(decodedWsSyncID == wsSyncID)

            let sessionSyncID = session.syncableIdentifier
            #expect(sessionSyncID == SyncableEntityIdentifier(id: "feishu:oc_team::s-100"))
            let decodedSessionSyncID = SyncableEntityIdentifier<String, String>.entityIdentifier(
                for: sessionSyncID.entityIdentifierString
            )
            #expect(decodedSessionSyncID == sessionSyncID)

            // Ownership semantics: personal -> [] (.unknown), collaborative IM -> .shared
            #expect(personalWorkspace.ownership == [])
            #expect(personalWorkspace.ownership == .unknown)
            #expect(sharedWorkspace.ownership == .shared)
            #expect(session.ownership == .shared)

            // Background cancellation diagnostics distinguish timeout vs userCancelled
            let timeoutDetail = HCDispatchBackgroundTaskIntent.cancellationDetail(for: .timeout, workspace: "web:home")
            let userDetail = HCDispatchBackgroundTaskIntent.cancellationDetail(for: .userCancelled, workspace: "web:home")
            #expect(timeoutDetail.contains("reason=timeout"))
            #expect(userDetail.contains("reason=userCancelled"))
            let box = HCBackgroundTaskCancellationBox()
            #expect(box.reason == nil)
            box.record(.timeout)
            box.record(.userCancelled)
            #expect(box.reason == .timeout)
        }
        #endif
    }

    // MARK: - Interactive Snippet Idempotent Snapshot Construction

    @Test("SnippetIntent 待处理快照构造幂等、限流前 3 项且在锁定时脱敏")
    func pendingInboxSnippetSnapshotIsIdempotentAndFailClosed() async throws {
        let fixture = try makeIsolatedFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        // Signed-out snapshot
        let signedOut = HCPendingInboxCardSnapshot.capture(in: fixture.environment, appLock: fixture.appLock)
        #expect(signedOut.state == .signedOut)
        #expect(signedOut.actionableCount == 0)
        #expect(signedOut.topItems.isEmpty)

        // Pure projection truncates to 3 items and preserves counts deterministically
        let sampleItems: [PendingInboxItem] = [
            PendingInboxItem(id: "q1", kind: .question, title: "确认部署窗口", subtitle: "主工作区", target: .session("web:a#agent:1")),
            PendingInboxItem(id: "a1", kind: .approval, title: "批准生产迁移", subtitle: "发布工单", target: .workItem("wi-1")),
            PendingInboxItem(id: "f1", kind: .failure, title: "夜间回归失败", subtitle: "CI 定时任务", target: .automation("auto-1")),
            PendingInboxItem(id: "r1", kind: .running, title: "正在运行", subtitle: "性能采样", target: .session("web:a#agent:2"))
        ]
        let snap1 = HCPendingInboxCardSnapshot.fromInboxItems(sampleItems)
        let snap2 = HCPendingInboxCardSnapshot.fromInboxItems(sampleItems)
        #expect(snap1 == snap2)
        #expect(snap1.state == .ready)
        #expect(snap1.actionableCount == 3)
        #expect(snap1.runningCount == 1)
        #expect(snap1.totalCount == 4)
        #expect(snap1.topItems.count == 3)
        #expect(snap1.overflowCount == 1)
        #expect(snap1.topItems.map(\.id) == ["q1", "a1", "f1"])

        // Connected demo session capture is strictly idempotent
        _ = fixture.environment.enterDemoSession()
        let liveFirst = HCPendingInboxCardSnapshot.capture(in: fixture.environment, appLock: fixture.appLock)
        let liveSecond = HCPendingInboxCardSnapshot.capture(in: fixture.environment, appLock: fixture.appLock)
        #expect(liveFirst == liveSecond)
        #expect(liveFirst.state == .ready)
        #expect(liveFirst.topItems.count <= HCPendingInboxCardSnapshot.defaultMaxItems)

        // Locked state redacts all pending items
        let enabled = await fixture.appLock.setEnabled(true)
        try #require(enabled)
        fixture.appLock.lockIfEnabled()
        let locked = HCPendingInboxCardSnapshot.capture(in: fixture.environment, appLock: fixture.appLock)
        #expect(locked.state == .locked)
        #expect(locked.actionableCount == 0)
        #expect(locked.totalCount == 0)
        #expect(locked.topItems.isEmpty)

        _ = fixture.environment.closeCurrentSession(reason: .signOut())
    }

    // MARK: - Spotlight Invalidation & In-Flight Reindex Fence

    private final class SpotlightRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        private var writeStarted = false
        private var releaseRequested = false
        private var writeStartedContinuation: CheckedContinuation<Void, Never>?
        private var releaseWriteContinuation: CheckedContinuation<Void, Never>?
        private var shouldSuspendNextWrite = false

        var events: [String] {
            lock.withLock { _events }
        }

        func armSuspendNextWrite() {
            lock.withLock {
                shouldSuspendNextWrite = true
                writeStarted = false
                releaseRequested = false
            }
        }

        func record(_ event: String) {
            lock.withLock { _events.append(event) }
        }

        func waitUntilWriteStarts() async {
            await withCheckedContinuation { continuation in
                let alreadyStarted: Bool = lock.withLock {
                    if writeStarted {
                        return true
                    }
                    writeStartedContinuation = continuation
                    return false
                }
                if alreadyStarted {
                    continuation.resume()
                }
            }
        }

        func releaseSuspendedWrite() {
            let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                releaseRequested = true
                let c = releaseWriteContinuation
                releaseWriteContinuation = nil
                return c
            }
            cont?.resume()
        }

        func performWorkspaceWrite(count: Int) async {
            let shouldSuspend: Bool = lock.withLock {
                _events.append("indexWorkspaces:\(count)")
                let flag = shouldSuspendNextWrite
                shouldSuspendNextWrite = false
                return flag
            }
            guard shouldSuspend else { return }
            let started: CheckedContinuation<Void, Never>? = lock.withLock {
                writeStarted = true
                let c = writeStartedContinuation
                writeStartedContinuation = nil
                return c
            }
            started?.resume()
            await withCheckedContinuation { continuation in
                let alreadyReleased: Bool = lock.withLock {
                    if releaseRequested {
                        return true
                    }
                    releaseWriteContinuation = continuation
                    return false
                }
                if alreadyReleased {
                    continuation.resume()
                }
            }
        }
    }

    @Test("Spotlight 索引在锁屏/登出/切换账号时清空，且在途写入不会覆盖已失效状态")
    func spotlightIndexInvalidatesOnSecurityTransitionsAndPreventsStaleInFlightWrite() async throws {
        let fixture = try makeIsolatedFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let recorder = SpotlightRecorder()
        let coordinator = HCSpotlightEntityIndexCoordinator(
            driver: .init(
                indexWorkspaces: { entities in
                    await recorder.performWorkspaceWrite(count: entities.count)
                },
                indexSessions: { entities in
                    recorder.record("indexSessions:\(entities.count)")
                },
                deleteAll: {
                    recorder.record("deleteAll")
                }
            )
        )

        // 1. Signed-out reindex must fail closed and purge stale Spotlight entries.
        try await coordinator.reindexWorkspaces(in: fixture.environment, appLock: fixture.appLock)
        #expect(recorder.events == ["deleteAll"])

        // 2. Connected unlocked session (App Lock disabled) indexes normally.
        _ = fixture.environment.enterDemoSession()
        try await coordinator.reindexWorkspaces(in: fixture.environment, appLock: fixture.appLock)
        #expect(recorder.events.count == 2)
        #expect(recorder.events[1].hasPrefix("indexWorkspaces:"))

        // 3. In-flight reindex suspended while account signs out/invalidates must end with deleteAll,
        //    and a queued stale reindex behind it must be skipped without writing.
        recorder.armSuspendNextWrite()
        let inFlight = Task { @MainActor in
            try await coordinator.reindexWorkspaces(in: fixture.environment, appLock: fixture.appLock)
        }
        await recorder.waitUntilWriteStarts()

        let queuedReindex = Task { @MainActor in
            try await coordinator.reindexSessions(in: fixture.environment, appLock: fixture.appLock)
        }
        let genBeforeClose = HCSpotlightIndexBridge.invalidationGeneration
        _ = fixture.environment.closeCurrentSession(reason: .signOut())
        #expect(HCSpotlightIndexBridge.invalidationGeneration > genBeforeClose)
        coordinator.invalidate()

        recorder.releaseSuspendedWrite()
        try await inFlight.value
        try await queuedReindex.value
        await coordinator.drainPendingOperations()

        #expect(recorder.events.last == "deleteAll")
        #expect(!recorder.events.contains(where: { $0.hasPrefix("indexSessions:") }))

        // 4. Enabling App Lock blocks persistent Spotlight indexing and purges existing entries.
        _ = fixture.environment.enterDemoSession()
        let enabled = await fixture.appLock.setEnabled(true)
        try #require(enabled)
        let eventsBeforeLockedReindex = recorder.events.count
        try await coordinator.reindexSessions(in: fixture.environment, appLock: fixture.appLock)
        #expect(recorder.events.count == eventsBeforeLockedReindex + 1)
        #expect(recorder.events.last == "deleteAll")

        // 5. Account switch via replaceSession advances Spotlight invalidation bridge generation.
        let genBeforeSwitch = HCSpotlightIndexBridge.invalidationGeneration
        _ = fixture.environment.replaceSession(reason: .switchAccount)
        #expect(HCSpotlightIndexBridge.invalidationGeneration > genBeforeSwitch)

        _ = fixture.environment.closeCurrentSession(reason: .signOut())
    }

    // MARK: - Foreground Continuation Account Binding & Single-Shot Send Safety

    @Test("StartHappyClawTask 前台续跑锁定原账号身份且绝不自动重放已启动的发送")
    func startHappyClawTaskPinsAccountIdentityAndNeverReplaysMidFlightFailure() async throws {
        let fixture = try makeIsolatedFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        // 1. Signed-out environment fails closed immediately without foreground auto-replay.
        #expect(
            StartHappyClawTask.evaluatePreflight(
                isForeground: false,
                environment: fixture.environment,
                appLock: fixture.appLock
            ) == .failImmediately(.unavailable)
        )

        // 2. Locked background session pins Account A across continueInForeground;
        //    switching to Account B during continuation must reject instead of dispatching to B.
        let accountA = fixture.environment.enterDemoSession()
        let expectedID = accountA.id
        let expectedGen = accountA.identityGeneration
        let enabled = await fixture.appLock.setEnabled(true)
        try #require(enabled)
        fixture.appLock.lockIfEnabled()

        var continuationCount = 0
        var runAttempts = 0
        var observedAccountID: AccountSessionID?
        var observedIdentityGen: UUID?

        let route = HCSystemRoute.newTask(workspace: "HappyClaw Home", prompt: "测试任务", newSession: true)
        do {
            try await StartHappyClawTask.executeWithContinuation(
                route: route,
                isForeground: false,
                canContinueInForeground: true,
                environment: fixture.environment,
                appLock: fixture.appLock,
                requestForegroundContinuation: { _ in
                    continuationCount += 1
                    await fixture.appLock.unlock()
                    // User switches from Account A to Account B before continuation resumes.
                    _ = fixture.environment.enterDemoSession()
                },
                throwNeedsForeground: { _ in
                    throw HappyClawIntentRouter.IntentFailure.appLocked
                },
                runRoute: { route, accountID, identityGen, requireRestored in
                    runAttempts += 1
                    observedAccountID = accountID
                    observedIdentityGen = identityGen
                    #expect(requireRestored == false)
                    try await HappyClawIntentRouter.run(
                        route,
                        send: true,
                        appLock: fixture.appLock,
                        environment: fixture.environment,
                        expectedAccountID: accountID,
                        expectedIdentityGeneration: identityGen,
                        requireRestoredSession: requireRestored
                    )
                }
            )
            Issue.record("Expected cross-account foreground continuation to be rejected")
        } catch let failure as HappyClawIntentRouter.IntentFailure {
            #expect(failure == .unavailable)
        }
        #expect(continuationCount == 1)
        #expect(runAttempts == 1)
        #expect(observedAccountID == expectedID)
        #expect(observedIdentityGen == expectedGen)

        // 3. Connected background session that fails mid-flight MUST NOT trigger continueInForeground
        //    or replay a second send attempt.
        for simulatedFailure in [HappyClawIntentRouter.IntentFailure.unavailable, .appLocked] {
            var midFlightContinuations = 0
            var midFlightRuns = 0
            do {
                try await StartHappyClawTask.executeWithContinuation(
                    route: route,
                    isForeground: false,
                    canContinueInForeground: true,
                    environment: fixture.environment,
                    appLock: fixture.appLock,
                    requestForegroundContinuation: { _ in
                        midFlightContinuations += 1
                    },
                    throwNeedsForeground: { _ in
                        throw HappyClawIntentRouter.IntentFailure.appLocked
                    },
                    runRoute: { _, _, _, _ in
                        midFlightRuns += 1
                        throw simulatedFailure
                    }
                )
                Issue.record("Expected mid-flight failure \(simulatedFailure) to propagate")
            } catch let failure as HappyClawIntentRouter.IntentFailure {
                #expect(failure == simulatedFailure)
            }
            #expect(midFlightContinuations == 0)
            #expect(midFlightRuns == 1)
        }

        // 4. Deferred-restore continuation (no mounted session before continuation, locked cold launch)
        //    MUST set requireRestoredSession == true and reject an arbitrary interactive login/session.
        _ = fixture.environment.closeCurrentSession(reason: .signOut())
        fixture.appLock.lockIfEnabled()
        var deferredRequireRestored = false
        do {
            try await StartHappyClawTask.executeWithContinuation(
                route: route,
                isForeground: false,
                canContinueInForeground: true,
                environment: fixture.environment,
                appLock: fixture.appLock,
                requestForegroundContinuation: { _ in
                    await fixture.appLock.unlock()
                    // Simulate interactive login / non-restored session (restoredAccountSessionID == nil).
                    _ = fixture.environment.enterDemoSession()
                },
                throwNeedsForeground: { _ in
                    throw HappyClawIntentRouter.IntentFailure.appLocked
                },
                runRoute: { route, accountID, identityGen, requireRestored in
                    deferredRequireRestored = requireRestored
                    try await HappyClawIntentRouter.run(
                        route,
                        send: true,
                        appLock: fixture.appLock,
                        environment: fixture.environment,
                        expectedAccountID: accountID,
                        expectedIdentityGeneration: identityGen,
                        requireRestoredSession: requireRestored
                    )
                }
            )
            Issue.record("Expected deferred-restore continuation to reject interactive non-restored session")
        } catch let failure as HappyClawIntentRouter.IntentFailure {
            #expect(failure == .unavailable)
        }
        #expect(deferredRequireRestored == true)

        _ = fixture.environment.closeCurrentSession(reason: .signOut())
    }

    @Test("持久化会话未完成归属校验前禁止向 App Entities、Spotlight 与 Snippet 暴露缓存数据")
    func unverifiedPersistentSessionDoesNotExposeCachedEntitiesOrSnippet() async throws {
        let fixture = try makeIsolatedFixture()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        // Create a persistent (non-ephemeral) session whose disk cache hydrated `.connected`
        // while `ownershipState` is still `.unverifiedRestoring`.
        let (_, persistent) = fixture.environment.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://example.happyclaw.test",
            username: "alice"
        )
        #expect(!persistent.isEphemeral)
        #expect(!persistent.hasVerifiedOwnership)
        persistent.store.connectionState = .connected(demo: false)
        persistent.store.workspaces = [
            WorkspaceGroup(jid: "web:secret", name: "机密工作区", folder: "secret", isHome: true)
        ]
        persistent.store.sessionsByWorkspace["web:secret"] = [
            SessionInfo(
                id: "s-secret",
                name: "未校验缓存会话",
                createdAt: "2026-12-31T00:00:00Z",
                lastMessagePreview: "敏感预览"
            )
        ]

        #expect(HCWorkspaceEntityQuery.snapshotEntities(in: fixture.environment, appLock: fixture.appLock).isEmpty)
        #expect(HCSessionEntityQuery.snapshotEntities(in: fixture.environment, appLock: fixture.appLock).isEmpty)
        #expect(HCSpotlightEntityIndexCoordinator.captureAuthorizedBinding(in: fixture.environment, appLock: fixture.appLock) == nil)
        let snippet = HCPendingInboxCardSnapshot.capture(in: fixture.environment, appLock: fixture.appLock)
        #expect(snippet.state == .signedOut)
        #expect(snippet.topItems.isEmpty)

        _ = fixture.environment.closeCurrentSession(reason: .signOut())
    }
}
