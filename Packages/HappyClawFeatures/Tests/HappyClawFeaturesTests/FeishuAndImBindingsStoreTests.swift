import Foundation
import Testing
import HappyClawKit
import HappyClawCore
@testable import HappyClawFeatures

private struct FeishuTestCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

private final class FeishuStoreURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest, HCJSON) -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
        }
        let body = (try? JSONDecoder().decode(HCJSON.self, from: data)) ?? .null
        let (status, text) = Self.handler?(request, body) ?? (500, "{}")
        let headers = ["Content-Type": "application/json"]
        if let url = request.url,
           let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Feishu & IM Bindings AppStore E2E", .serialized)
@MainActor
struct FeishuAndImBindingsStoreTests {
    private func makeStore() -> AppStore {
        let defaults = UserDefaults(suiteName: "feishu-bindings-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return AppStore(
            keychain: FeishuTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
    }

    private func makeLiveClient() -> HappyClawAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeishuStoreURLProtocol.self]
        return HappyClawAPIClient(
            baseURL: URL(string: "https://live.feishu.test")!,
            sessionToken: "cookie:happyclaw_session=live-token",
            session: URLSession(configuration: config)
        )
    }

    @Test("Demo mode supports Feishu QR creation, session/workspace bindings, allowlist unlock, and Team Mode")
    func demoModeEndToEndFlow() async throws {
        let store = makeStore().enteringDemoMode()

        // Demo seeds Feishu accounts, IM groups, team mounts, and linkedImGroups badge
        #expect(store.channelAccounts.contains { $0.provider == "feishu" })
        #expect(!store.imGroups.isEmpty)
        let wsJid = try #require(store.workspaces.first?.jid)
        let mainSession = try #require(store.sessionsByWorkspace[wsJid]?.first)
        #expect((mainSession.linkedImGroups ?? []).isEmpty == false)

        // 1. Feishu QR registration flow in demo
        let started = try await store.startFeishuAppRegistration(brand: .lark, name: "测试 Lark 机器人")
        #expect(started.status == .pending)
        let finished = try await store.pollFeishuAppRegistration(id: started.id, current: started)
        #expect(finished.registration.status == .success)
        #expect(finished.account?.feishuBrand == .lark)
        #expect(store.channelAccounts.contains { $0.id == finished.account?.id })

        // 2. Bind unbound direct chat to session -> updates both imGroups & session.linkedImGroups
        let unboundDirect = try #require(store.imGroups.first { !$0.isBound && $0.conversationKind == .direct })
        try await store.bindSessionImGroup(workspaceJid: wsJid, sessionId: mainSession.id, imJid: unboundDirect.jid)
        let updatedMain = try #require(store.sessionsByWorkspace[wsJid]?.first { $0.id == mainSession.id })
        #expect((updatedMain.linkedImGroups ?? []).contains { $0.jid == unboundDirect.jid })

        // Unbind removes badge entry
        try await store.unbindSessionImGroup(workspaceJid: wsJid, sessionId: mainSession.id, imJid: unboundDirect.jid)
        let afterUnbind = try #require(store.sessionsByWorkspace[wsJid]?.first { $0.id == mainSession.id })
        #expect(!(afterUnbind.linkedImGroups ?? []).contains { $0.jid == unboundDirect.jid })

        // 3. Unlock allowlist + update policy + delete stale group
        let lockedGroup = try #require(store.imGroups.first { $0.senderAllowlistLocked })
        try await store.resetImSenderAllowlist(imJid: lockedGroup.jid)
        #expect(store.imGroups.first { $0.jid == lockedGroup.jid }?.senderAllowlistLocked == false)

        try await store.updateGlobalImBinding(imJid: lockedGroup.jid, activationMode: .always, audienceMode: .ownerOnly)
        let patchedGroup = try #require(store.imGroups.first { $0.jid == lockedGroup.jid })
        #expect(patchedGroup.resolvedActivationMode == .always)
        #expect(patchedGroup.resolvedAudienceMode == .ownerOnly)

        // Reject deleting web: workspace JID locally even in demo mode
        do {
            try await store.deleteImGroupRecord(imJid: wsJid)
            Issue.record("Expected validationFailed when deleting web: workspace JID")
        } catch let apiError as HappyClawAPIError {
            guard case .validationFailed = apiError else {
                Issue.record("Expected .validationFailed, got \(apiError)")
                return
            }
        }

        try await store.deleteImGroupRecord(imJid: unboundDirect.jid)
        #expect(!store.imGroups.contains { $0.jid == unboundDirect.jid })

        // 4. Team Mode save
        let mounts = try await store.fetchTeamMounts(workspaceJid: wsJid)
        let targetMount = try #require(mounts.first)
        var nextSettings = targetMount.settings
        nextSettings.enabled = true
        nextSettings.acceptMode = .auto
        nextSettings.rules = [TeamRule(id: "r-demo", name: "线上排查", instruction: "自动跟进线上报错")]
        let savedMount = try await store.saveTeamMountSettings(
            workspaceJid: wsJid,
            channelJid: targetMount.channelJid,
            settings: nextSettings
        )
        #expect(savedMount.settings.enabled == true)
        #expect(savedMount.settings.acceptMode == .auto)
        #expect(store.teamMountsByWorkspace[wsJid]?.first(where: { $0.channelJid == targetMount.channelJid })?.settings.enabled == true)
    }

    @Test("Live store handles WS channel_account_status, 409 force-rebind, PATCH update, and sign-out cleanup")
    func liveStoreWebSocketConflictAndCleanup() async throws {
        defer { FeishuStoreURLProtocol.handler = nil }
        let store = makeStore()
        store.apiClient = makeLiveClient()
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "web:main", name: "主工作区", folder: "main", isHome: true)]
        store.selectedWorkspaceJid = "web:main"
        store.sessionsByWorkspace["web:main"] = [
            SessionInfo(id: "sess-1", name: "默认会话", createdAt: "2026-12-07T00:00:00Z", sourceKind: "manual")
        ]
        store.channelAccounts = [
            ChannelAccountItem(
                id: "acc-feishu",
                provider: "feishu",
                name: "飞书助手",
                status: "disconnected",
                enabled: true,
                transportStatus: "disconnected"
            )
        ]

        // 1. Live WebSocket channel_account_status updates channelAccounts in-place, preserving lastError when omitted and clearing on .clear
        store.handleSocketEvent(
            .channelAccountStatus(
                accountId: "acc-feishu",
                transportStatus: "error",
                lastError: .set("handshake failed"),
                connectedAt: nil
            )
        )
        #expect(store.channelAccounts.first(where: { $0.id == "acc-feishu" })?.lastError == "handshake failed")

        store.handleSocketEvent(
            .channelAccountStatus(
                accountId: "acc-feishu",
                transportStatus: "reconnecting",
                lastError: .unchanged,
                connectedAt: nil
            )
        )
        #expect(store.channelAccounts.first(where: { $0.id == "acc-feishu" })?.lastError == "handshake failed")

        store.handleSocketEvent(
            .channelAccountStatus(
                accountId: "acc-feishu",
                transportStatus: "connected",
                lastError: .clear,
                connectedAt: "2026-12-07T09:00:00Z"
            )
        )
        let liveAcc = try #require(store.channelAccounts.first { $0.id == "acc-feishu" })
        #expect(liveAcc.effectiveStatus == "connected")
        #expect(liveAcc.lastError == nil)
        #expect(liveAcc.connectedAt == "2026-12-07T09:00:00Z")

        // 2. PATCH channel account updates store state
        FeishuStoreURLProtocol.handler = { req, body in
            switch (req.httpMethod, req.url?.path) {
            case ("PATCH", "/api/channel-accounts/acc-feishu"):
                #expect(body["name"].string == "飞书主 Bot")
                return (200, """
                {
                  "account": {
                    "id": "acc-feishu",
                    "provider": "feishu",
                    "name": "飞书主 Bot",
                    "enabled": true,
                    "is_default": true,
                    "transport_status": "connected",
                    "options": { "domain": "feishu" }
                  }
                }
                """)
            case ("GET", "/api/channel-accounts"):
                return (200, """
                {
                  "accounts": [
                    {
                      "id": "acc-feishu",
                      "provider": "feishu",
                      "name": "飞书主 Bot",
                      "enabled": true,
                      "is_default": true,
                      "transport_status": "connected",
                      "options": { "domain": "feishu" }
                    }
                  ]
                }
                """)
            case ("PUT", "/api/groups/web:main/sessions/sess-1/im-binding"):
                if body["force"].bool != true {
                    return (409, #"{"error":"Chat already bound","code":"binding_conflict"}"#)
                }
                return (200, #"{"ok":true}"#)
            case ("GET", "/api/groups/web:main/im-groups"):
                return (200, """
                {
                  "imGroups": [
                    {
                      "jid": "feishu:oc_group_1",
                      "name": "项目协作群",
                      "channel_type": "feishu",
                      "conversation_kind": "group",
                      "bound_session_id": "sess-1",
                      "bound_workspace_jid": "web:main",
                      "bound_target_name": "默认会话"
                    }
                  ]
                }
                """)
            case ("GET", "/api/groups/web:main/agents"):
                return (200, """
                {
                  "agents": [
                    {
                      "id": "sess-1",
                      "name": "默认会话",
                      "source_kind": "manual",
                      "linked_im_groups": [
                        { "jid": "feishu:oc_group_1", "name": "项目协作群" }
                      ]
                    }
                  ]
                }
                """)
            default:
                return (200, "{}")
            }
        }

        let updated = try await store.updateChannelAccount(
            id: "acc-feishu",
            patch: ChannelAccountPatch(name: "飞书主 Bot", isDefault: true)
        )
        #expect(updated.name == "飞书主 Bot")
        #expect(store.channelAccounts.first(where: { $0.id == "acc-feishu" })?.isDefault == true)

        // 3. 409 conflict without force, then force=true refreshes imGroups + session linkedImGroups
        do {
            try await store.bindSessionImGroup(workspaceJid: "web:main", sessionId: "sess-1", imJid: "feishu:oc_group_1", force: false)
            Issue.record("Expected 409 error")
        } catch let apiError as HappyClawAPIError {
            guard case let .serverError(status, _, _) = apiError else {
                Issue.record("Expected serverError")
                return
            }
            #expect(status == 409)
        }

        try await store.bindSessionImGroup(workspaceJid: "web:main", sessionId: "sess-1", imJid: "feishu:oc_group_1", force: true)
        #expect(store.imGroups.first(where: { $0.jid == "feishu:oc_group_1" })?.effectiveBoundSessionId == "sess-1")
        #expect(store.sessionsByWorkspace["web:main"]?.first(where: { $0.id == "sess-1" })?.linkedImGroups?.count == 1)

        // 4. Sign-out clears all transient & cached IM binding state
        store.imBindingTarget = .session(workspaceJid: "web:main", sessionId: "sess-1", sessionName: "默认会话")
        await store.signOut()
        let signedOut = store.currentOwner
        #expect(signedOut.imBindingTarget == nil)
        #expect(signedOut.imGroups.isEmpty)
        #expect(signedOut.teamMountsByWorkspace.isEmpty)
        #expect(signedOut.isLoadingImGroups == false)
        #expect(signedOut.isSyncingImGroups == false)
    }
}
