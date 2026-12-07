import Foundation
import HappyClawCore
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
        let owner = makeStore()
        owner.enterDemoMode()
        let window = owner.makeWindowStore()
        await window.seedWindowSelectionIfNeeded()

        let home = try #require(window.selectedWorkspaceJid)
        let project = try #require(window.workspaces.first { $0.jid != home })
        #expect(window.expandedWorkspaces == [home])
        #expect(owner.isWorkspaceExpanded(project.jid))

        window.toggleWorkspaceExpanded(project.jid)
        #expect(window.expandedWorkspaces == [home, project.jid])
        #expect(window.selectedWorkspaceJid == home)
    }

    @Test func windowsShareModelsButKeepSelectionDraftAndInspectorIndependent() async {
        let owner = makeStore(); owner.enterDemoMode()
        let a = owner.makeWindowStore(); let b = owner.makeWindowStore()
        let ws = owner.workspaces[0]
        let session = owner.sessionsByWorkspace[ws.jid]![0]
        await a.selectSession(workspaceJid: ws.jid, sessionId: session.id)
        a.composerText = "窗口 A 草稿"; a.inspectorPresented = true
        #expect(b.selectedSessionId == nil)
        #expect(b.composerText.isEmpty)
        #expect(!b.inspectorPresented)
        await b.selectSession(workspaceJid: ws.jid, sessionId: session.id)
        b.composerText = "窗口 B 草稿"
        #expect(a.composerText == "窗口 A 草稿")
        a.sessionsByWorkspace[ws.jid] = []
        #expect(b.sessionsByWorkspace[ws.jid]?.isEmpty == true)
        #expect(owner.sessionsByWorkspace[ws.jid]?.isEmpty == true)
        let previous = a.systemIdentityGeneration
        await owner.signOut()
        #expect(!a.isCurrentGeneration(previous))
        #expect(b.connectionState == .signedOut)
        a.resetWindowForIdentityChange(); b.resetWindowForIdentityChange()
        #expect(a.composerText.isEmpty && b.composerText.isEmpty)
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
    @Test func liveActivityRetainsRunIdentityAndFailureAfterTerminalEvent() {
        let store = makeStore(); store.enterDemoMode()
        let workspace = store.workspaces[0]
        let session = store.sessionsByWorkspace[workspace.jid]![0]
        let key = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: session.id)
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-b4"))
        let active = store.systemActivityStates.first { $0.key == key }!
        #expect(active.running)
        #expect(active.runID.hasSuffix(":run-b4"))
        #expect(active.startedAt != nil)
        store.handleSocketEvent(.agentError(chatJid: key, message: "执行失败"))
        let finished = store.systemActivityStates.first { $0.key == key }!
        #expect(!finished.running)
        #expect(finished.failed)
        #expect(finished.runID == active.runID)
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-next"))
        #expect(store.systemActivityStates.first { $0.key == key }?.failed == false)
    }
    @Test func concurrentWindowSendPreservesItsOwnDraft() async {
        let store = makeStore(); store.enterDemoMode()
        let window = store.makeWindowStore()
        await window.seedWindowSelectionIfNeeded()
        window.composerText = "另一个窗口的草稿"
        window.sendingSessionKeys.insert(window.activeSessionKey!)
        #expect(!(await window.sendCurrentDraft()))
        #expect(window.composerText == "另一个窗口的草稿")
    }
    @Test func shortcutWithoutNewSessionKeepsTheSelectedConversation() async {
        let store = makeStore(); store.enterDemoMode()
        let workspace = store.workspaces[0]
        let second = SessionInfo(id: "chosen", name: "当前会话", status: "idle", createdAt: "")
        store.sessionsByWorkspace[workspace.jid, default: []].append(second)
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

    @Test func liveActivitiesDefaultOnMigratesLegacyV1AndPreservesExplicitOptOut() throws {
        let suiteName = "b4-live-activities-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)

        // Fresh install defaults to enabled without eagerly writing defaults during init.
        let freshStore = AppStore(
            keychain: SystemTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(freshStore.liveActivitiesEnabled == true)
        #expect(defaults.object(forKey: AppStore.liveActivitiesEnabledKey) == nil)

        // Legacy v1 false (auto-persisted by prior builds) migrates to default-on until user opts out.
        defaults.set(false, forKey: "happyclaw.live_activities.v1")
        let upgradedStore = AppStore(
            keychain: SystemTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(upgradedStore.liveActivitiesEnabled == true)
        #expect(defaults.object(forKey: AppStore.liveActivitiesEnabledKey) == nil)

        // Child window store inherits shared state without overwriting UserDefaults or clobbering owner.
        let childWindow = upgradedStore.makeWindowStore()
        #expect(childWindow.liveActivitiesEnabled == true)
        #expect(defaults.object(forKey: AppStore.liveActivitiesEnabledKey) == nil)

        // Explicit user opt-out persists across relaunch and propagates across windows.
        upgradedStore.liveActivitiesEnabled = false
        #expect(childWindow.liveActivitiesEnabled == false)
        #expect(defaults.object(forKey: AppStore.liveActivitiesEnabledKey) as? Bool == false)

        let relaunchedStore = AppStore(
            keychain: SystemTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(relaunchedStore.liveActivitiesEnabled == false)
        let relaunchedChild = relaunchedStore.makeWindowStore()
        #expect(relaunchedChild.liveActivitiesEnabled == false)
    }

}

private actor RouteGate {
    var waiting: CheckedContinuation<Void, Never>?
    var started = false
    func suspend() async { started = true; await withCheckedContinuation { waiting = $0 } }
    func release() { waiting?.resume(); waiting = nil }
}
private final class RouteProtocol: URLProtocol, @unchecked Sendable {
    static let gate = RouteGate()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task { @Sendable [self, request = request] in
            if request.url?.path.hasSuffix("/sessions") == true || request.url?.path.hasSuffix("/agents") == true { await RouteProtocol.gate.suspend() }
            let body = Data(#"{"session":{"id":"created","name":"新会话","status":"idle","created_at":""}}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
@MainActor
struct SystemRouteGenerationTests {
    @Test func newTaskReturningAfterLogoutCannotWriteIntoNextIdentity() async {
        let defaults = UserDefaults(suiteName: "b4-route-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [RouteProtocol.self]
        let store = AppStore(keychain: SystemTestCredentials(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), urlSession: URLSession(configuration: config),
                             autoRestore: false, enableWebSocket: false)
        store.connectionState = .connected(demo: false)
        store.workspaces = HappyClawFixtures.workspaces
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://route.example")!, session: store.urlSession)
        let workspace = store.workspaces[0].jid
        // New-session deep links now stop at confirmation. Exercise a late existing-session lookup instead.
        let task = Task { await store.performSystemRoute(.newTask(workspace: workspace, prompt: "过期任务", newSession: false)) }
        for _ in 0..<500 {
            if await RouteProtocol.gate.started { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(await RouteProtocol.gate.started)
        _ = store.retireIdentity(clearCredentials: false)
        store.connectionState = .connected(demo: true)
        store.composerText = "新身份草稿"
        await RouteProtocol.gate.release()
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
