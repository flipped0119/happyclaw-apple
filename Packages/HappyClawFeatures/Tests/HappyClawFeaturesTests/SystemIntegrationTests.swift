import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct SystemTestCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
@MainActor
struct SystemIntegrationStoreTests {
    private func makeStore() -> AppStore {
        let defaults = UserDefaults(suiteName: "b4-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return AppStore(keychain: SystemTestCredentials(), userDefaults: defaults,
                        cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
    }
    @Test func demoWindowExpandsOnlyTheSelectedWorkspaceUntilToggled() async throws {
        let defaults = UserDefaults(suiteName: "b4-demo-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let env = AppEnvironment(
            keychain: SystemTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let session = env.enterDemoSession()
        let window = env.makeSceneSession()
        await window.seedSelectionIfNeeded()

        let home = try #require(window.selectedWorkspaceJid)
        let project = try #require(session.store.workspaces.first { $0.jid != home })
        #expect(window.expandedWorkspaces == [home])
        #expect(session.store.isWorkspaceExpanded(project.jid))

        window.expandedWorkspaces.insert(project.jid)
        #expect(window.expandedWorkspaces == [home, project.jid])
        #expect(window.selectedWorkspaceJid == home)
    }

    @Test func windowsShareAccountSessionButKeepSceneSelectionAndInspectorIndependent() async {
        let defaults = UserDefaults(suiteName: "b4-multi-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let env = AppEnvironment(
            keychain: SystemTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let session = env.enterDemoSession()
        let a = env.makeSceneSession()
        let b = env.makeSceneSession()
        #expect(a.accountSession === session)
        #expect(b.accountSession === session)
        #expect(a !== b)

        let ws = session.store.workspaces[0]
        let first = session.store.sessionsByWorkspace[ws.jid]![0]
        let second = session.store.sessionsByWorkspace[ws.jid]![1]
        await a.selectSession(workspaceJid: ws.jid, sessionId: first.id, loadContent: false)
        a.inspectorPresented = true
        #expect(b.selectedSessionId == nil)
        #expect(!b.inspectorPresented)

        await b.selectSession(workspaceJid: ws.jid, sessionId: second.id, loadContent: false)
        #expect(a.selectedSessionId == first.id)
        #expect(b.selectedSessionId == second.id)
        #expect(a.store === b.store)

        session.store.sessionsByWorkspace[ws.jid] = []
        #expect(a.store.sessionsByWorkspace[ws.jid]?.isEmpty == true)
        #expect(b.store.sessionsByWorkspace[ws.jid]?.isEmpty == true)

        let previous = session.store.systemIdentityGeneration
        await session.store.signOut()
        #expect(env.currentSession == nil)
        #expect(a.accountSession == nil && b.accountSession == nil)
        #expect(a.selectedSessionId == nil && b.selectedSessionId == nil)
        #expect(!a.inspectorPresented && !b.inspectorPresented)
        #expect(!session.store.isCurrentGeneration(previous))
        #expect(env.activeStore.connectionState == .signedOut)
    }
    @Test func routeStagesDraftWithoutSendingAndRefusesToOverwrite() async {
        let store = makeStore(); store.enterDemoMode()
        store.composerText = ""
        let workspace = store.workspaces[0]
        let before = store.messagesBySessionKey
        #expect(await store.performSystemRoute(.newTask(workspace: workspace.jid, prompt: "来自链接", newSession: true)))
        #expect(store.composerText == "来自链接")
        #expect(store.messagesBySessionKey.values.reduce(0) { $0 + $1.count } == before.values.reduce(0) { $0 + $1.count })
        #expect(!(await store.performSystemRoute(.newTask(workspace: workspace.jid, prompt: "覆盖", newSession: true))))
        #expect(store.composerText == "来自链接")
        #expect(await store.performSystemRoute(.pending))
        expectInboxOpened(store)
    }
    @Test func signedOutRouteIsRetainedForLoginAndInvalidSessionIsVisible() async {
        let store = makeStore()
        #expect(!(await store.performSystemRoute(.pending)))
        #expect(store.pendingSystemRoute == .pending)
        store.enterDemoMode()
        await store.consumePendingSystemRoute()
        expectInboxOpened(store)
        let workspace = store.workspaces[0]
        #expect(!(await store.performSystemRoute(.session(workspace: workspace.jid, id: "deleted"))))
        #expect(store.platformToast == "会话不存在或已删除")
        #expect(store.systemSnapshot.updatedAt == .distantPast)
        #expect(store.systemSnapshot.recent.count <= 5)
    }
    @Test("Status widget counts running sessions")
    func systemSnapshotCountsRunningSessions() throws {
        let store = makeStore(); store.enterDemoMode()
        let baseline = store.systemSnapshot.running
        let workspace = store.workspaces[0]
        let idle = try #require((store.sessionsByWorkspace[workspace.jid] ?? []).first {
            !store.isSessionRunning(workspaceJid: workspace.jid, sessionId: $0.id)
        })
        store.runnerStates[SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: idle.id)] = "running"
        #expect(store.systemSnapshot.running == baseline + 1)
    }
    @Test func concurrentWindowSendPreservesItsOwnDraft() async {
        let store = makeStore(); store.enterDemoMode()
        store.composerText = "另一个窗口的草稿"
        store.sendingSessionKeys.insert(store.activeSessionKey!)
        #expect(!(await store.sendCurrentDraft()))
        #expect(store.composerText == "另一个窗口的草稿")
    }
    @Test func shortcutWithoutNewSessionKeepsTheSelectedConversation() async throws {
        let store = makeStore(); store.enterDemoMode()
        let workspace = try #require(store.workspaces.first)
        // 选择 DemoHub 真实存在的非首项，确保刷新后的首项回退仍会被测出。
        let second = try #require(store.sessionsByWorkspace[workspace.jid]?.dropFirst().first)
        await store.selectSession(workspaceJid: workspace.jid, sessionId: second.id)
        store.composerText = ""
        #expect(await store.performSystemRoute(.newTask(workspace: workspace.jid, prompt: "复用当前会话", newSession: false)))
        #expect(store.selectedSessionId == second.id)
        #expect(store.composerText == "复用当前会话")
    }
    @Test func completedClearCommandIsSubmittedInsteadOfReapplied() {
        let store = makeStore(); store.enterDemoMode()
        store.composerText = "/cl"
        let choices = ComposerAutocompleteOverlay.choices(trigger: ComposerAutocompleteTrigger.detect(in: store.composerText), store: store)
        #expect(choices.first?.replacement == "/clear")
        store.composerText = "/clear"
        #expect(ComposerAutocompleteOverlay.choices(trigger: ComposerAutocompleteTrigger.detect(in: store.composerText), store: store).isEmpty)
    }
}

private actor RouteGate {
    var waiting: CheckedContinuation<Void, Never>?
    var started = false
    func suspend() async { started = true; await withCheckedContinuation { waiting = $0 } }
    func release() { waiting?.resume(); waiting = nil }
}

@MainActor
struct SystemRouteGenerationTests {
    @Test func newTaskReturningAfterLogoutCannotWriteIntoNextIdentity() async {
        let defaults = UserDefaults(suiteName: "b4-route-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let gate = RouteGate()
        let transport = StubHTTPTransport { request in
            if request.url?.path.hasSuffix("/sessions") == true || request.url?.path.hasSuffix("/agents") == true {
                await gate.suspend()
            }
            return StubHTTPTransport.response(
                for: request,
                body: #"{"session":{"id":"created","name":"新会话","status":"idle","created_at":""}}"#
            )
        }
        let store = AppStore(keychain: SystemTestCredentials(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             autoRestore: false, enableWebSocket: false)
        store.connectionState = .connected(demo: false)
        store.workspaces = HappyClawFixtures.workspaces
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://route.example")!)
        let workspace = store.workspaces[0].jid
        // New-session deep links now stop at confirmation. Exercise a late existing-session lookup instead.
        let task = Task { await store.performSystemRoute(.newTask(workspace: workspace, prompt: "过期任务", newSession: false)) }
        for _ in 0..<500 {
            if await gate.started { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(await gate.started)
        _ = store.closeAccountSession(reason: .switchAccount)
        store.connectionState = .connected(demo: true)
        store.composerText = "新身份草稿"
        await gate.release()
        #expect(!(await task.value))
        #expect(store.composerText == "新身份草稿")
        #expect(store.selectedSessionId == nil)
        #expect(store.sessionsByWorkspace.isEmpty)
    }

    @Test func apnsPushCenterRecognizesCocoaCode3000AndEntitlementErrorsAcrossLocales() async throws {
        let suiteName = "hc-apns-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Locale-independent NSCocoaErrorDomain code 3000 (missing aps-environment entitlement)
        let cocoa3000 = NSError(
            domain: NSCocoaErrorDomain,
            code: 3000,
            userInfo: [NSLocalizedDescriptionKey: "未找到有效的权利字符串"]
        )
        #expect(APNsPushCenter.isMissingEntitlementError(cocoa3000))

        // Fallback matching via debug description or localized description
        let debugFallback = NSError(
            domain: "CustomPushDomain",
            code: -1,
            userInfo: [
                NSLocalizedDescriptionKey: "Registration failed",
                NSDebugDescriptionErrorKey: "no valid “aps-environment” entitlement string found for application"
            ]
        )
        #expect(APNsPushCenter.isMissingEntitlementError(debugFallback))

        // Unrelated transient network error must not be misclassified as missing entitlement
        let transientError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSLocalizedDescriptionKey: "似乎已断开与互联网的连接。"]
        )
        #expect(!APNsPushCenter.isMissingEntitlementError(transientError))

        let capableCenter = APNsPushCenter(
            userDefaults: defaults,
            infoDictionaryProvider: { ["HappyClawAPNsEnabled": "YES"] }
        )
        #expect(capableCenter.isBuildPushCapable)
        capableCenter.handleRegistrationError(cocoa3000)
        #expect(capableCenter.lastRegistrationMessage == APNsPushCenter.missingEntitlementMessage)

        capableCenter.handleRegistrationError(transientError)
        #expect(capableCenter.lastRegistrationMessage == "APNs 注册未完成：似乎已断开与互联网的连接。")

        capableCenter.handleRegisteredDeviceToken(Data([0xde, 0xad, 0xbe, 0xef, 0x01, 0x23, 0x45, 0x67]))
        #expect(capableCenter.deviceTokenHex == "deadbeef01234567")

        let disabledCenter = APNsPushCenter(
            userDefaults: defaults,
            infoDictionaryProvider: { ["HappyClawAPNsEnabled": "NO"] }
        )
        #expect(!disabledCenter.isBuildPushCapable)
        #expect(disabledCenter.deviceTokenHex == "deadbeef01234567")
        #expect(!(await disabledCenter.requestAuthorizationAndRegister()))
        #expect(disabledCenter.lastRegistrationMessage == APNsPushCenter.missingEntitlementMessage)
    }
}

/// 收件箱的落点随平台不同：iOS / iPadOS 在对话页内打开（不切标签页），macOS 是平台侧栏里的一项。
@MainActor
private func expectInboxOpened(_ store: AppStore, sourceLocation: SourceLocation = #_sourceLocation) {
    if AppStore.chatHostsInbox {
        #expect(store.selectedTab == .chat, sourceLocation: sourceLocation)
        #expect(store.chatInboxPresented, sourceLocation: sourceLocation)
    } else {
        #expect(store.selectedTab == .platform, sourceLocation: sourceLocation)
        #expect(store.selectedPlatformDestination == .inbox, sourceLocation: sourceLocation)
        #expect(store.platformPath.isEmpty, sourceLocation: sourceLocation)
    }
}
