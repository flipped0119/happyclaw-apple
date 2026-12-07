import CryptoKit
import Foundation
import Network
import Testing
@testable import HappyClawCore
@testable import HappyClawFeatures
@testable import HappyClawKit

/// Full-stack loopback E2E tests for all 5 Feishu & IM binding pillars, driving the real
/// `AppStore` + `HappyClawAPIClient` + `HappyClawWebSocketClient` over real loopback TCP HTTP/1.1
/// and RFC 6455 WebSocket connections.
@Suite("Feishu & IM Binding Full-Stack Loopback E2E")
struct FeishuAndImBindingE2ETests {
    @Test("Pillar 1 & 2: Feishu/Lark 1-click QR registration lifecycle, WS live status, cancel, rate limit, and account PATCH")
    @MainActor
    func feishuRegistrationAndAccountPatchLoopbackE2E() async throws {
        let server = try await LoopbackFeishuImServer()
        defer { server.stop() }

        let (store, session, cleanup) = try makeStore(server: server)
        defer {
            session.invalidateAndCancel()
            cleanup()
        }

        do {
            await store.signIn(
                serverURL: "http://127.0.0.1:\(server.port)",
                username: "feishu-e2e",
                password: "feishu-password"
            )
            let live = store.currentOwner
            #expect(live.connectionState == .connected(demo: false))
            let wsConnected = await waitUntil(timeoutMs: 3000) {
                live.wsConnected && server.wsConnectionCount >= 1
            }
            #expect(wsConnected)

            // 1. Start Lark 1-click QR registration
            let started = try await live.startFeishuAppRegistration(brand: .lark, name: "海外研发 Bot")
            #expect(started.id == "reg-e2e-1")
            #expect(started.brand == .lark)
            #expect(started.status == .pending)
            #expect(started.userCode == "LARK-9988")
            #expect(started.qrDataUrl?.hasPrefix("data:image/png;base64,") == true)
            #expect(server.lastStartRegistrationBody?["brand"] as? String == "lark")
            #expect(server.lastStartRegistrationBody?["name"] as? String == "海外研发 Bot")

            // 2. First poll transitions to `.creating` and omits qr_data_url — mergingPolled must preserve QR + userCode
            let poll1 = try await live.pollFeishuAppRegistration(id: started.id, current: started)
            #expect(poll1.registration.status == .creating)
            #expect(poll1.registration.qrDataUrl == started.qrDataUrl)
            #expect(poll1.registration.userCode == started.userCode)
            #expect(poll1.account == nil)

            // 3. Second poll succeeds, creates the account on server, and upserts it into store.channelAccounts
            let poll2 = try await live.pollFeishuAppRegistration(id: started.id, current: poll1.registration)
            #expect(poll2.registration.status == .success)
            #expect(poll2.registration.accountId == "acc-lark-qr-1")
            #expect(poll2.registration.eventConsoleUrl?.contains("open.larksuite.com") == true)
            let createdAccount = try #require(poll2.account)
            #expect(createdAccount.id == "acc-lark-qr-1")
            #expect(createdAccount.feishuBrand == .lark)
            #expect(live.channelAccounts.contains(where: { $0.id == "acc-lark-qr-1" }))

            // 4. Real RFC 6455 WebSocket `channel_account_status` push updates status live without polling
            server.broadcastWS([
                "type": "channel_account_status",
                "accountId": "acc-lark-qr-1",
                "transportStatus": "connected",
                "connectedAt": "2026-12-07T09:15:00Z",
            ])
            let connectedLive = await waitUntil(timeoutMs: 2500) {
                live.channelAccounts.first(where: { $0.id == "acc-lark-qr-1" })?.effectiveStatus == "connected"
            }
            #expect(connectedLive)
            #expect(live.channelAccounts.first(where: { $0.id == "acc-lark-qr-1" })?.connectedAt == "2026-12-07T09:15:00Z")

            server.broadcastWS([
                "type": "channel_account_status",
                "accountId": "acc-lark-qr-1",
                "transportStatus": "error",
                "lastError": "feishu ws token expired",
            ])
            let errorLive = await waitUntil(timeoutMs: 2500) {
                live.channelAccounts.first(where: { $0.id == "acc-lark-qr-1" })?.lastError == "feishu ws token expired"
            }
            #expect(errorLive)

            // Frame omitting `lastError` MUST preserve existing error text
            server.broadcastWS([
                "type": "channel_account_status",
                "accountId": "acc-lark-qr-1",
                "transportStatus": "reconnecting",
            ])
            let reconnectingLive = await waitUntil(timeoutMs: 2500) {
                live.channelAccounts.first(where: { $0.id == "acc-lark-qr-1" })?.effectiveStatus == "reconnecting"
            }
            #expect(reconnectingLive)
            #expect(live.channelAccounts.first(where: { $0.id == "acc-lark-qr-1" })?.lastError == "feishu ws token expired")

            // Frame explicitly setting `lastError: null` MUST clear error text
            server.broadcastWS([
                "type": "channel_account_status",
                "accountId": "acc-lark-qr-1",
                "transportStatus": "connected",
                "lastError": NSNull(),
            ])
            let recoveredLive = await waitUntil(timeoutMs: 2500) {
                let acc = live.channelAccounts.first(where: { $0.id == "acc-lark-qr-1" })
                return acc?.effectiveStatus == "connected" && acc?.lastError == nil
            }
            #expect(recoveredLive)

            // 5. Refresh single account detail (GET /api/channel-accounts/:id) and PATCH settings + credentials + clear workspace
            let detail = try await live.refreshChannelAccountDetail(id: "acc-lark-qr-1")
            #expect(detail.hasCredentials == true)
            #expect(detail.feishuBrand == .lark)

            let patched = try await live.updateChannelAccount(
                id: "acc-lark-qr-1",
                patch: ChannelAccountPatch(
                    name: "飞书主力机器人（已切换国区）",
                    isDefault: true,
                    defaultWorkspaceJid: .set(LoopbackFeishuImServer.workspaceJid),
                    credentials: ["domain": "feishu", "appSecret": "sec_new_rotated_999"]
                )
            )
            #expect(patched.name == "飞书主力机器人（已切换国区）")
            #expect(patched.isDefault == true)
            #expect(patched.defaultWorkspaceJid == LoopbackFeishuImServer.workspaceJid)
            #expect(patched.feishuBrand == .feishu)
            let lastPatch = try #require(server.lastAccountPatchBody)
            #expect(lastPatch["name"] as? String == "飞书主力机器人（已切换国区）")
            #expect(lastPatch["is_default"] as? Bool == true)
            #expect(lastPatch["default_workspace_jid"] as? String == LoopbackFeishuImServer.workspaceJid)
            let creds = try #require(lastPatch["credentials"] as? [String: Any])
            #expect(creds["domain"] as? String == "feishu")
            #expect(creds["appSecret"] as? String == "sec_new_rotated_999")

            // Explicit null clear for default_workspace_jid must encode JSON null (not be omitted)
            let cleared = try await live.updateChannelAccount(
                id: "acc-lark-qr-1",
                patch: ChannelAccountPatch(defaultWorkspaceJid: .clear)
            )
            #expect(cleared.defaultWorkspaceJid == nil)
            #expect(server.lastAccountPatchRawBody?.contains("\"default_workspace_jid\":null") == true)

            // 6. Rate-limit (429 too_many_registrations), DELETE cancel, and 404 expired poll
            server.setFailNextRegistrationWith429(true)
            var caught429 = false
            do {
                _ = try await live.startFeishuAppRegistration(brand: .feishu)
            } catch let apiError as HappyClawAPIError {
                if case let .serverError(status, _, code) = apiError {
                    caught429 = (status == 429 && code == "too_many_registrations")
                }
            }
            #expect(caught429)

            let reg2 = try await live.startFeishuAppRegistration(brand: .feishu, name: "待取消机器人")
            await live.cancelFeishuAppRegistration(id: reg2.id)
            #expect(server.cancelledRegistrationIds.contains(reg2.id))

            var caught404 = false
            do {
                _ = try await live.pollFeishuAppRegistration(id: reg2.id, current: reg2)
            } catch let apiError as HappyClawAPIError {
                if case let .serverError(status, _, _) = apiError {
                    caught404 = (status == 404)
                }
            }
            #expect(caught404)

            await live.signOut()
            await Task.yield()
        } catch {
            await store.currentOwner.signOut()
            await Task.yield()
            throw error
        }
    }

    @Test("Pillar 3, 4 & 5: IM sync, 409 force-rebind, session/workspace bind & unbind, global policy, allowlist reset, stale delete, and Team Mode")
    @MainActor
    func imBindingsAndTeamModeLoopbackE2E() async throws {
        let server = try await LoopbackFeishuImServer()
        defer { server.stop() }

        let (store, session, cleanup) = try makeStore(server: server)
        defer {
            session.invalidateAndCancel()
            cleanup()
        }

        do {
            await store.signIn(
                serverURL: "http://127.0.0.1:\(server.port)",
                username: "feishu-e2e",
                password: "feishu-password"
            )
            let live = store.currentOwner
            #expect(live.connectionState == .connected(demo: false))

            // 1. Initial refresh + manual sync discovers 2 new chats (including fail-closed unknown kind)
            await live.refreshImGroups(workspaceJid: LoopbackFeishuImServer.workspaceJid)
            #expect(live.imGroups.count == 2)

            let syncResult = try await live.syncImGroups(workspaceJid: LoopbackFeishuImServer.workspaceJid)
            #expect(syncResult.success)
            #expect(syncResult.discovered == 2)
            #expect(live.imGroups.count == 4)

            // Unknown conversation_kind MUST remain unbindable even if is_thread_capable == true
            let unknownChat = try #require(live.imGroups.first(where: { $0.jid == "feishu:oc_unknown_kind" }))
            #expect(unknownChat.conversationKind == .unknown)
            #expect(unknownChat.bindingScope == nil)
            #expect(!unknownChat.isBindable)

            // 2. Session binding: 409 conflict when bound elsewhere -> retry with force: true
            var hitConflict409 = false
            do {
                try await live.bindSessionImGroup(
                    workspaceJid: LoopbackFeishuImServer.workspaceJid,
                    sessionId: LoopbackFeishuImServer.targetSessionId,
                    imJid: "feishu:oc_eng_group",
                    force: false
                )
            } catch let apiError as HappyClawAPIError {
                if case let .serverError(status, _, code) = apiError {
                    hitConflict409 = (status == 409 && code == "binding_conflict")
                }
            }
            #expect(hitConflict409)

            try await live.bindSessionImGroup(
                workspaceJid: LoopbackFeishuImServer.workspaceJid,
                sessionId: LoopbackFeishuImServer.targetSessionId,
                imJid: "feishu:oc_eng_group",
                force: true,
                activationMode: .whenMentioned,
                audienceMode: .everyone
            )
            let rebound = try #require(live.imGroups.first(where: { $0.jid == "feishu:oc_eng_group" }))
            #expect(rebound.effectiveBoundSessionId == LoopbackFeishuImServer.targetSessionId)
            #expect(rebound.resolvedActivationMode == .whenMentioned)
            #expect(rebound.resolvedAudienceMode == .everyone)
            let targetSession = try #require(
                live.sessionsByWorkspace[LoopbackFeishuImServer.workspaceJid]?
                    .first(where: { $0.id == LoopbackFeishuImServer.targetSessionId })
            )
            #expect(targetSession.linkedImGroups?.contains(where: { $0.jid == "feishu:oc_eng_group" }) == true)

            // 3. Session unbind clears both store.imGroups and session.linkedImGroups
            try await live.unbindSessionImGroup(
                workspaceJid: LoopbackFeishuImServer.workspaceJid,
                sessionId: LoopbackFeishuImServer.targetSessionId,
                imJid: "feishu:oc_eng_group"
            )
            let unboundGroup = try #require(live.imGroups.first(where: { $0.jid == "feishu:oc_eng_group" }))
            #expect(!unboundGroup.isBound)
            let refreshedSession = try #require(
                live.sessionsByWorkspace[LoopbackFeishuImServer.workspaceJid]?
                    .first(where: { $0.id == LoopbackFeishuImServer.targetSessionId })
            )
            #expect(refreshedSession.linkedImGroups?.isEmpty ?? true)

            // 4. Workspace topic group bind (`thread_map`) + unbind
            try await live.bindWorkspaceImGroup(
                workspaceJid: LoopbackFeishuImServer.workspaceJid,
                imJid: "feishu:oc_topic_group",
                activationMode: .always,
                audienceMode: .ownerOnly
            )
            let boundTopic = try #require(live.imGroups.first(where: { $0.jid == "feishu:oc_topic_group" }))
            #expect(boundTopic.effectiveBoundWorkspaceJid == LoopbackFeishuImServer.workspaceJid)
            #expect(boundTopic.routingMode == "thread_map")
            #expect(!boundTopic.hasPolicyMismatch)
            #expect(boundTopic.resolvedAudienceMode == .ownerOnly)

            try await live.unbindWorkspaceImGroup(
                workspaceJid: LoopbackFeishuImServer.workspaceJid,
                imJid: "feishu:oc_topic_group"
            )
            #expect(live.imGroups.first(where: { $0.jid == "feishu:oc_topic_group" })?.isBound == false)

            // 5. Global binding update (PUT /api/config/user-im/bindings/:imJid) + allowlist unlock + stale delete
            try await live.updateGlobalImBinding(
                imJid: "feishu:oc_eng_group",
                targetSessionId: LoopbackFeishuImServer.targetSessionId,
                activationMode: .always,
                audienceMode: .ownerOnly
            )
            let globalBound = try #require(live.imGroups.first(where: { $0.jid == "feishu:oc_eng_group" }))
            #expect(globalBound.effectiveBoundSessionId == LoopbackFeishuImServer.targetSessionId)
            #expect(globalBound.resolvedActivationMode == .always)
            #expect(globalBound.resolvedAudienceMode == .ownerOnly)
            #expect(globalBound.senderAllowlistLocked == true)

            try await live.resetImSenderAllowlist(imJid: "feishu:oc_eng_group")
            #expect(live.imGroups.first(where: { $0.jid == "feishu:oc_eng_group" })?.senderAllowlistLocked == false)

            // Reject deleting a web: workspace JID locally without issuing any HTTP request
            var blockedWebDelete = false
            do {
                try await live.deleteImGroupRecord(imJid: LoopbackFeishuImServer.workspaceJid)
            } catch let apiError as HappyClawAPIError {
                if case .validationFailed = apiError { blockedWebDelete = true }
            }
            #expect(blockedWebDelete)
            #expect(server.deleteGroupRequestCount == 0)

            // Delete unbound DM record (DELETE /api/groups/:imJid)
            try await live.deleteImGroupRecord(imJid: "feishu:oc_dm_personal")
            #expect(server.deleteGroupRequestCount == 1)
            #expect(!live.imGroups.contains(where: { $0.jid == "feishu:oc_dm_personal" }))

            // 6. Pillar 5: Team Mode fetch, client validation guard, PUT omitting `version`, and persisted round-trip
            let mounts = try await live.fetchTeamMounts(workspaceJid: LoopbackFeishuImServer.workspaceJid)
            let engMount = try #require(mounts.first(where: { $0.channelJid == "feishu:oc_eng_group" }))
            #expect(engMount.eligible)
            #expect(engMount.settings.version == 3)
            #expect(engMount.settings.enabled == false)

            // Invalid rule (empty instruction) must fail locally with .validationFailed without hitting the server
            let invalidSettings = TeamSettings(
                version: 3,
                enabled: true,
                rules: [TeamRule(name: "空说明规则", instruction: "   ")]
            )
            var rejectedLocally = false
            do {
                _ = try await live.saveTeamMountSettings(
                    workspaceJid: LoopbackFeishuImServer.workspaceJid,
                    channelJid: "feishu:oc_eng_group",
                    settings: invalidSettings
                )
            } catch let apiError as HappyClawAPIError {
                if case .validationFailed = apiError { rejectedLocally = true }
            }
            #expect(rejectedLocally)
            #expect(server.teamMountPutCount == 0)

            let nextSettings = TeamSettings(
                version: 3,
                enabled: true,
                admission: TeamAdmissionTable(
                    listedUnaddressed: .inferred,
                    unlistedAddressed: .explicit,
                    unlistedUnaddressed: .ignore
                ),
                acceptMode: .auto,
                rules: [
                    TeamRule(name: "线上告警排查", instruction: "出现 P0/P1 告警时自动拉取日志并输出根因"),
                    TeamRule(name: "发布单汇总", instruction: "汇总每日发布单与回滚风险", enabled: false),
                ]
            )
            let savedMount = try await live.saveTeamMountSettings(
                workspaceJid: LoopbackFeishuImServer.workspaceJid,
                channelJid: "feishu:oc_eng_group",
                settings: nextSettings
            )
            #expect(server.teamMountPutCount == 1)
            // Contract check: `version` is server-owned and MUST NOT be sent in PUT body
            let putSettingsObj = try #require(server.lastTeamMountPutBody?["settings"] as? [String: Any])
            #expect(putSettingsObj["version"] == nil)
            #expect(putSettingsObj["enabled"] as? Bool == true)
            #expect(putSettingsObj["acceptMode"] as? String == "auto")
            #expect((putSettingsObj["rules"] as? [[String: Any]])?.count == 2)

            #expect(savedMount.settings.version == 4)
            #expect(savedMount.settings.enabled == true)
            #expect(savedMount.settings.acceptMode == .auto)
            #expect(savedMount.settings.rules.count == 2)

            // Fresh GET confirms server persistence
            let reloadedMounts = try await live.fetchTeamMounts(workspaceJid: LoopbackFeishuImServer.workspaceJid)
            let reloaded = try #require(reloadedMounts.first(where: { $0.channelJid == "feishu:oc_eng_group" }))
            #expect(reloaded.settings.version == 4)
            #expect(reloaded.settings.enabled == true)
            #expect(reloaded.settings.acceptMode == .auto)
            #expect(reloaded.settings.rules.map(\.name) == ["线上告警排查", "发布单汇总"])

            // Sign out cleans up all Feishu / IM / Team Mode caches
            await live.signOut()
            let signedOut = live.currentOwner
            #expect(signedOut.imGroups.isEmpty)
            #expect(signedOut.teamMountsByWorkspace.isEmpty)
            #expect(signedOut.channelAccounts.isEmpty)
            await Task.yield()
        } catch {
            await store.currentOwner.signOut()
            await Task.yield()
            throw error
        }
    }

    // MARK: - Helpers

    @MainActor
    private func makeStore(server: LoopbackFeishuImServer) throws -> (AppStore, URLSession, () -> Void) {
        let suiteName = "happyclaw.feishu.e2e.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-feishu-e2e-\(UUID().uuidString)", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: config)
        let store = AppStore(
            keychain: FeishuE2EEphemeralKeychain(),
            userDefaults: defaults,
            urlSession: session,
            stateCacheDirectory: cacheDir,
            enableWebSocket: true
        )
        let cleanup: () -> Void = {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: cacheDir)
        }
        return (store, session, cleanup)
    }

    @MainActor
    private func waitUntil(timeoutMs: Int, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}

// MARK: - Stateful Loopback Server (Real TCP HTTP/1.1 + RFC 6455 WebSocket)

private final class LoopbackFeishuImServer: @unchecked Sendable {
    static let workspaceJid = "web:ws-feishu-e2e"
    static let defaultSessionId = "sess-main"
    static let targetSessionId = "sess-target"

    private let listener: NWListener
    private let queue = DispatchQueue(label: "happyclaw.feishu.e2e.server")
    private let lock = NSLock()

    private(set) var port: UInt16
    private var wsClients: [NWConnection] = []
    private var _wsConnectionCount = 0

    // Server domain state
    private var accounts: [[String: Any]] = [
        [
            "id": "acc-existing-feishu",
            "provider": "feishu",
            "name": "已有飞书主账号",
            "enabled": true,
            "status": "connected",
            "transport_status": "connected",
            "is_default": true,
            "has_credentials": true,
            "options": ["domain": "feishu"],
        ],
    ]
    private var registrations: [String: [String: Any]] = [:]
    private var pollCountByRegistration: [String: Int] = [:]
    private var nextRegistrationNumber = 1
    private var failNextRegistrationWith429 = false
    private(set) var cancelledRegistrationIds: [String] = []
    private(set) var lastStartRegistrationBody: [String: Any]?
    private(set) var lastAccountPatchBody: [String: Any]?
    private(set) var lastAccountPatchRawBody: String?

    private var imGroups: [[String: Any]] = [
        [
            "jid": "feishu:oc_eng_group",
            "name": "研发核心群",
            "channel_type": "feishu",
            "conversation_kind": "group",
            "account_id": "acc-existing-feishu",
            "account_name": "已有飞书主账号",
            "bound_workspace_jid": LoopbackFeishuImServer.workspaceJid,
            "bound_session_id": LoopbackFeishuImServer.defaultSessionId,
            "bound_target_name": "主对话",
            "bound_workspace_name": "飞书测试工作区",
            "routing_mode": "single_session",
            "activation_mode": "auto",
            "audience_mode": "everyone",
            "sender_allowlist_locked": true,
        ],
        [
            "jid": "feishu:oc_topic_group",
            "name": "产品需求话题群",
            "channel_type": "feishu",
            "conversation_kind": "topic",
            "is_thread_capable": true,
            "account_id": "acc-existing-feishu",
            "account_name": "已有飞书主账号",
        ],
    ]
    private var didSync = false

    private var teamMount: [String: Any] = [
        "channelJid": "feishu:oc_eng_group",
        "channelName": "研发核心群",
        "eligible": true,
        "settings": [
            "version": 3,
            "enabled": false,
            "admission": [
                "listedUnaddressed": "ignore",
                "unlistedAddressed": "ignore",
                "unlistedUnaddressed": "ignore",
            ],
            "acceptMode": "observe",
            "rules": [],
        ],
    ]
    private(set) var teamMountPutCount = 0
    private(set) var lastTeamMountPutBody: [String: Any]?
    private var _deleteGroupRequestCount = 0

    var deleteGroupRequestCount: Int {
        lock.withLock { _deleteGroupRequestCount }
    }

    var wsConnectionCount: Int {
        lock.withLock { _wsConnectionCount }
    }

    init() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        self.listener = listener
        self.port = 0

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        let serverQueue = self.queue
        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = FeishuE2ELockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim(), let p = listener.port?.rawValue {
                        cont.resume(returning: p)
                    }
                case let .failed(err):
                    if resumed.claim() {
                        cont.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.start(queue: serverQueue)
        }
        self.port = boundPort
    }

    func setFailNextRegistrationWith429(_ flag: Bool) {
        lock.withLock { failNextRegistrationWith429 = flag }
    }

    func stop() {
        listener.cancel()
        let clients = lock.withLock { () -> [NWConnection] in
            let list = wsClients
            wsClients.removeAll()
            return list
        }
        for c in clients { c.cancel() }
    }

    func broadcastWS(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        let frame = Self.makeWSTextFrame(text)
        let clients = lock.withLock { wsClients }
        for conn in clients {
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHTTPRequest(on: conn, buffer: Data())
    }

    private func readHTTPRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            var nextBuffer = buffer
            if let content { nextBuffer.append(content) }

            let headerEndMarker = Data("\r\n\r\n".utf8)
            guard let headerRange = nextBuffer.range(of: headerEndMarker) else {
                if isComplete { conn.cancel() } else { self.readHTTPRequest(on: conn, buffer: nextBuffer) }
                return
            }

            let headerData = nextBuffer[..<headerRange.lowerBound]
            let bodyStart = headerRange.upperBound
            let headerStr = String(decoding: headerData, as: UTF8.self)
            let lines = headerStr.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                conn.cancel()
                return
            }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else {
                conn.cancel()
                return
            }
            let method = String(parts[0])
            let rawTarget = String(parts[1])

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                }
            }

            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            let availableBody = nextBuffer.count - bodyStart
            if availableBody < contentLength {
                if isComplete { conn.cancel() } else { self.readHTTPRequest(on: conn, buffer: nextBuffer) }
                return
            }

            let bodyData = Data(nextBuffer[bodyStart ..< (bodyStart + contentLength)])
            if headers["upgrade"]?.lowercased() == "websocket",
               let wsKey = headers["sec-websocket-key"] {
                self.upgradeToWebSocket(conn: conn, key: wsKey)
                return
            }

            self.routeHTTP(conn: conn, method: method, rawTarget: rawTarget, bodyData: bodyData)
        }
    }

    private func upgradeToWebSocket(conn: NWConnection, key: String) {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        let accept = Data(digest).base64EncodedString()
        let response =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(accept)\r\n\r\n"

        conn.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.lock.withLock {
                self.wsClients.append(conn)
                self._wsConnectionCount += 1
            }
            self.drainWSClientFrames(conn: conn)
        })
    }

    private func drainWSClientFrames(conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.lock.withLock { self.wsClients.removeAll { $0 === conn } }
                conn.cancel()
                return
            }
            if let data = content, let first = data.first, (first & 0x0F) == 0x09 {
                conn.send(content: Data([0x8A, 0x00]), completion: .contentProcessed { _ in })
            }
            self.drainWSClientFrames(conn: conn)
        }
    }

    private func routeHTTP(conn: NWConnection, method: String, rawTarget: String, bodyData: Data) {
        let components = URLComponents(string: "http://localhost" + rawTarget)
        let path = components?.path ?? rawTarget
        let rawBody = String(decoding: bodyData, as: UTF8.self)
        let bodyJSON = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]

        switch (method, path) {
        case ("POST", "/api/auth/login"):
            sendJSON(
                conn: conn,
                status: "200 OK",
                extraHeaders: ["Set-Cookie": "happyclaw_session=feishu-e2e-token; Path=/; HttpOnly"],
                object: [
                    "user": [
                        "id": "user-e2e",
                        "username": "feishu-e2e",
                        "display_name": "Feishu E2E",
                        "role": "admin",
                        "status": "active",
                    ],
                    "session_token": "feishu-e2e-token",
                ]
            )

        case ("POST", "/api/auth/logout"):
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        case ("GET", "/api/groups"):
            sendJSON(conn: conn, status: "200 OK", object: [
                "groups": [
                    Self.workspaceJid: [
                        "jid": Self.workspaceJid,
                        "name": "飞书测试工作区",
                        "folder": "feishu-e2e",
                        "is_home": true,
                        "is_my_home": true,
                        "interaction_mode": "assistant",
                        "added_at": "2026-12-07T00:00:00Z",
                    ],
                ],
            ])

        case ("GET", let p) where p.hasPrefix("/api/groups/") && p.hasSuffix("/agents"):
            let sessions = lock.withLock { () -> [[String: Any]] in
                let linkedFor: (String) -> [[String: Any]] = { sid in
                    self.imGroups.compactMap { g in
                        guard (g["bound_session_id"] as? String) == sid,
                              let jid = g["jid"] as? String,
                              let name = g["name"] as? String else { return nil }
                        return ["jid": jid, "name": name]
                    }
                }
                return [
                    [
                        "id": Self.defaultSessionId,
                        "name": "主对话",
                        "status": "idle",
                        "kind": "conversation",
                        "created_at": "2026-12-07T00:00:00Z",
                        "last_active_at": "2026-12-07T08:00:00Z",
                        "linked_im_groups": linkedFor(Self.defaultSessionId),
                    ],
                    [
                        "id": Self.targetSessionId,
                        "name": "研发值班会话",
                        "status": "idle",
                        "kind": "conversation",
                        "created_at": "2026-12-07T00:05:00Z",
                        "last_active_at": "2026-12-07T07:50:00Z",
                        "linked_im_groups": linkedFor(Self.targetSessionId),
                    ],
                ]
            }
            sendJSON(conn: conn, status: "200 OK", object: [
                "agents": sessions,
                "total": sessions.count,
                "hasMore": false,
            ])

        case ("GET", let p) where p.hasSuffix("/messages"):
            sendJSON(conn: conn, status: "200 OK", object: ["messages": [], "hasMore": false])

        case ("GET", let p) where p.hasSuffix("/follow-ups"):
            sendJSON(conn: conn, status: "200 OK", object: ["items": []])

        // MARK: - Feishu One-Click Registration Routes

        case ("POST", "/api/channel-accounts/feishu/registrations"):
            let should429 = lock.withLock { () -> Bool in
                self.lastStartRegistrationBody = bodyJSON
                if self.failNextRegistrationWith429 {
                    self.failNextRegistrationWith429 = false
                    return true
                }
                return false
            }
            if should429 {
                sendJSON(conn: conn, status: "429 Too Many Requests", object: [
                    "error": "同时进行的扫码创建任务过多，请稍后再试",
                    "code": "too_many_registrations",
                ])
                return
            }
            let reg: [String: Any] = lock.withLock {
                let id = "reg-e2e-\(nextRegistrationNumber)"
                nextRegistrationNumber += 1
                let brand = (bodyJSON["brand"] as? String) ?? "feishu"
                let name = (bodyJSON["name"] as? String) ?? ""
                let record: [String: Any] = [
                    "id": id,
                    "brand": brand,
                    "status": "pending",
                    "user_code": brand == "lark" ? "LARK-9988" : "FS-7766",
                    "verification_url": brand == "lark"
                        ? "https://accounts.larksuite.com/device?code=LARK-9988"
                        : "https://accounts.feishu.cn/device?code=FS-7766",
                    "qr_data_url": "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
                    "expires_at": "2026-12-07T12:00:00Z",
                    "interval": 2,
                    "_requested_name": name,
                ]
                registrations[id] = record
                pollCountByRegistration[id] = 0
                return record
            }
            sendJSON(conn: conn, status: "201 Created", object: ["registration": reg])

        case ("GET", let p) where p.hasPrefix("/api/channel-accounts/feishu/registrations/"):
            let id = String(p.dropFirst("/api/channel-accounts/feishu/registrations/".count))
                .removingPercentEncoding ?? ""
            let result: (status: String, payload: [String: Any]) = lock.withLock {
                guard let reg = registrations[id] else {
                    return ("404 Not Found", ["error": "registration not found or expired", "code": "not_found"])
                }
                let nextPoll = (pollCountByRegistration[id] ?? 0) + 1
                pollCountByRegistration[id] = nextPoll
                let brand = (reg["brand"] as? String) ?? "feishu"
                if nextPoll == 1 {
                    // Intentionally omit `qr_data_url` and `user_code` to mirror live server poll responses
                    return ("200 OK", [
                        "registration": [
                            "id": id,
                            "brand": brand,
                            "status": "creating",
                            "expires_at": "2026-12-07T12:00:00Z",
                            "interval": 2,
                        ],
                    ])
                } else {
                    let accountId = brand == "lark" ? "acc-lark-qr-1" : "acc-feishu-qr-\(id)"
                    let requestedName = (reg["_requested_name"] as? String) ?? ""
                    let displayName = requestedName.isEmpty ? "\(brand == "lark" ? "Lark" : "飞书")机器人" : requestedName
                    let account: [String: Any] = [
                        "id": accountId,
                        "provider": "feishu",
                        "name": displayName,
                        "enabled": true,
                        "status": "connecting",
                        "transport_status": "connecting",
                        "is_default": false,
                        "has_credentials": true,
                        "options": ["domain": brand],
                    ]
                    if !accounts.contains(where: { ($0["id"] as? String) == accountId }) {
                        accounts.append(account)
                    }
                    let consoleUrl = brand == "lark"
                        ? "https://open.larksuite.com/app/cli_e2e/event"
                        : "https://open.feishu.cn/app/cli_e2e/event"
                    return ("200 OK", [
                        "registration": [
                            "id": id,
                            "brand": brand,
                            "status": "success",
                            "account_id": accountId,
                            "event_console_url": consoleUrl,
                        ],
                        "account": account,
                    ])
                }
            }
            sendJSON(conn: conn, status: result.status, object: result.payload)

        case ("DELETE", let p) where p.hasPrefix("/api/channel-accounts/feishu/registrations/"):
            let id = String(p.dropFirst("/api/channel-accounts/feishu/registrations/".count))
                .removingPercentEncoding ?? ""
            lock.withLock {
                registrations.removeValue(forKey: id)
                cancelledRegistrationIds.append(id)
            }
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        // MARK: - Channel Account List / Detail / PATCH

        case ("GET", "/api/channel-accounts"):
            let list = lock.withLock { accounts }
            sendJSON(conn: conn, status: "200 OK", object: ["accounts": list])

        case ("GET", let p) where p.hasPrefix("/api/channel-accounts/"):
            let id = String(p.dropFirst("/api/channel-accounts/".count)).removingPercentEncoding ?? ""
            let matched = lock.withLock { accounts.first(where: { ($0["id"] as? String) == id }) }
            if let matched {
                sendJSON(conn: conn, status: "200 OK", object: ["account": matched])
            } else {
                sendJSON(conn: conn, status: "404 Not Found", object: ["error": "account not found"])
            }

        case ("PATCH", let p) where p.hasPrefix("/api/channel-accounts/"):
            let id = String(p.dropFirst("/api/channel-accounts/".count)).removingPercentEncoding ?? ""
            let updated: [String: Any]? = lock.withLock {
                self.lastAccountPatchBody = bodyJSON
                self.lastAccountPatchRawBody = rawBody
                guard let idx = accounts.firstIndex(where: { ($0["id"] as? String) == id }) else { return nil }
                var acc = accounts[idx]
                if let name = bodyJSON["name"] as? String { acc["name"] = name }
                if let enabled = bodyJSON["enabled"] as? Bool { acc["enabled"] = enabled }
                if let isDef = bodyJSON["is_default"] as? Bool { acc["is_default"] = isDef }
                if bodyJSON.keys.contains("default_workspace_jid") {
                    if let ws = bodyJSON["default_workspace_jid"] as? String {
                        acc["default_workspace_jid"] = ws
                    } else {
                        acc.removeValue(forKey: "default_workspace_jid")
                    }
                }
                if let creds = bodyJSON["credentials"] as? [String: Any],
                   let domain = creds["domain"] as? String {
                    acc["options"] = ["domain": domain]
                }
                accounts[idx] = acc
                return acc
            }
            if let updated {
                sendJSON(conn: conn, status: "200 OK", object: ["account": updated])
            } else {
                sendJSON(conn: conn, status: "404 Not Found", object: ["error": "account not found"])
            }

        // MARK: - IM Groups Discovery, Sync, Session & Workspace Binding

        case ("GET", let p) where p.hasPrefix("/api/groups/") && p.hasSuffix("/im-groups"):
            let groups = lock.withLock { imGroups }
            sendJSON(conn: conn, status: "200 OK", object: ["imGroups": groups])

        case ("POST", let p) where p.hasPrefix("/api/groups/") && p.hasSuffix("/im-groups/sync"):
            let discovered: Int = lock.withLock {
                if didSync { return 0 }
                didSync = true
                imGroups.append(contentsOf: [
                    [
                        "jid": "feishu:oc_dm_personal",
                        "name": "飞书私聊 · 个人助手",
                        "channel_type": "feishu",
                        "conversation_kind": "direct",
                        "account_id": "acc-existing-feishu",
                        "account_name": "已有飞书主账号",
                    ],
                    [
                        "jid": "feishu:oc_unknown_kind",
                        "name": "未识别类型的历史群",
                        "channel_type": "feishu",
                        "conversation_kind": "unknown",
                        "is_thread_capable": true,
                        "account_id": "acc-existing-feishu",
                        "account_name": "已有飞书主账号",
                    ],
                ])
                return 2
            }
            sendJSON(conn: conn, status: "200 OK", object: [
                "success": true,
                "discovered": discovered,
                "updated": 1,
            ])

        case ("PUT", let p) where p.contains("/sessions/") && p.hasSuffix("/im-binding"):
            // /api/groups/:ws/sessions/:sid/im-binding
            let stripped = p.replacingOccurrences(of: "/api/groups/", with: "")
                .replacingOccurrences(of: "/im-binding", with: "")
            let comps = stripped.components(separatedBy: "/sessions/")
            let wsJid = (comps.first ?? "").removingPercentEncoding ?? Self.workspaceJid
            let sid = (comps.last ?? "").removingPercentEncoding ?? Self.targetSessionId
            let imJid = (bodyJSON["im_jid"] as? String) ?? ""
            let force = (bodyJSON["force"] as? Bool) ?? false

            let conflict: Bool = lock.withLock {
                guard let idx = imGroups.firstIndex(where: { ($0["jid"] as? String) == imJid }) else { return false }
                let existingSid = imGroups[idx]["bound_session_id"] as? String
                if let existingSid, !existingSid.isEmpty, existingSid != sid, !force {
                    return true
                }
                imGroups[idx]["bound_workspace_jid"] = wsJid
                imGroups[idx]["bound_session_id"] = sid
                imGroups[idx]["bound_target_name"] = sid == Self.targetSessionId ? "研发值班会话" : "主对话"
                imGroups[idx]["bound_workspace_name"] = "飞书测试工作区"
                imGroups[idx]["routing_mode"] = "single_session"
                if let act = bodyJSON["activation_mode"] as? String { imGroups[idx]["activation_mode"] = act }
                if let aud = bodyJSON["audience_mode"] as? String { imGroups[idx]["audience_mode"] = aud }
                return false
            }
            if conflict {
                sendJSON(conn: conn, status: "409 Conflict", object: [
                    "error": "该群已绑定到其他会话，请确认强制切换",
                    "code": "binding_conflict",
                ])
            } else {
                sendJSON(conn: conn, status: "200 OK", object: ["ok": true])
            }

        case ("DELETE", let p) where p.contains("/sessions/") && p.contains("/im-binding/"):
            let parts = p.components(separatedBy: "/im-binding/")
            let imJid = (parts.last ?? "").removingPercentEncoding ?? ""
            lock.withLock {
                if let idx = imGroups.firstIndex(where: { ($0["jid"] as? String) == imJid }) {
                    imGroups[idx].removeValue(forKey: "bound_workspace_jid")
                    imGroups[idx].removeValue(forKey: "bound_session_id")
                    imGroups[idx].removeValue(forKey: "bound_target_name")
                    imGroups[idx].removeValue(forKey: "bound_workspace_name")
                    imGroups[idx].removeValue(forKey: "routing_mode")
                }
            }
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        case ("PUT", let p) where p.hasPrefix("/api/groups/") && p.hasSuffix("/im-binding") && !p.contains("/sessions/"):
            let wsRaw = p.replacingOccurrences(of: "/api/groups/", with: "")
                .replacingOccurrences(of: "/im-binding", with: "")
            let wsJid = wsRaw.removingPercentEncoding ?? Self.workspaceJid
            let imJid = (bodyJSON["im_jid"] as? String) ?? ""
            lock.withLock {
                if let idx = imGroups.firstIndex(where: { ($0["jid"] as? String) == imJid }) {
                    imGroups[idx]["bound_workspace_jid"] = wsJid
                    imGroups[idx].removeValue(forKey: "bound_session_id")
                    imGroups[idx]["bound_workspace_name"] = "飞书测试工作区"
                    imGroups[idx]["routing_mode"] = "thread_map"
                    if let act = bodyJSON["activation_mode"] as? String { imGroups[idx]["activation_mode"] = act }
                    if let aud = bodyJSON["audience_mode"] as? String { imGroups[idx]["audience_mode"] = aud }
                }
            }
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        case ("DELETE", let p) where p.hasPrefix("/api/groups/") && p.contains("/im-binding/") && !p.contains("/sessions/"):
            let parts = p.components(separatedBy: "/im-binding/")
            let imJid = (parts.last ?? "").removingPercentEncoding ?? ""
            lock.withLock {
                if let idx = imGroups.firstIndex(where: { ($0["jid"] as? String) == imJid }) {
                    imGroups[idx].removeValue(forKey: "bound_workspace_jid")
                    imGroups[idx].removeValue(forKey: "bound_session_id")
                    imGroups[idx].removeValue(forKey: "bound_workspace_name")
                    imGroups[idx].removeValue(forKey: "routing_mode")
                }
            }
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        // MARK: - Global IM Bindings, Allowlist Reset, Stale Record Deletion

        case ("PUT", let p) where p.hasPrefix("/api/config/user-im/bindings/"):
            let imJid = String(p.dropFirst("/api/config/user-im/bindings/".count))
                .removingPercentEncoding ?? ""
            lock.withLock {
                if let idx = imGroups.firstIndex(where: { ($0["jid"] as? String) == imJid }) {
                    if (bodyJSON["unbind"] as? Bool) == true {
                        imGroups[idx].removeValue(forKey: "bound_workspace_jid")
                        imGroups[idx].removeValue(forKey: "bound_session_id")
                        imGroups[idx].removeValue(forKey: "bound_target_name")
                        imGroups[idx].removeValue(forKey: "bound_workspace_name")
                        imGroups[idx].removeValue(forKey: "routing_mode")
                    } else {
                        if let sid = bodyJSON["target_session_id"] as? String {
                            imGroups[idx]["bound_workspace_jid"] = Self.workspaceJid
                            imGroups[idx]["bound_session_id"] = sid
                            imGroups[idx]["bound_target_name"] = sid == Self.targetSessionId ? "研发值班会话" : "主对话"
                            imGroups[idx]["bound_workspace_name"] = "飞书测试工作区"
                            imGroups[idx]["routing_mode"] = "single_session"
                        } else if let ws = bodyJSON["target_main_jid"] as? String {
                            imGroups[idx]["bound_workspace_jid"] = ws
                            imGroups[idx].removeValue(forKey: "bound_session_id")
                            imGroups[idx]["bound_workspace_name"] = "飞书测试工作区"
                            imGroups[idx]["routing_mode"] = "thread_map"
                        }
                        if let act = bodyJSON["activation_mode"] as? String { imGroups[idx]["activation_mode"] = act }
                        if let aud = bodyJSON["audience_mode"] as? String { imGroups[idx]["audience_mode"] = aud }
                    }
                }
            }
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        case ("POST", let p) where p.hasPrefix("/api/config/user-im/bindings/") && p.hasSuffix("/reset-allowlist"):
            let trimmed = p.replacingOccurrences(of: "/api/config/user-im/bindings/", with: "")
                .replacingOccurrences(of: "/reset-allowlist", with: "")
            let imJid = trimmed.removingPercentEncoding ?? ""
            lock.withLock {
                if let idx = imGroups.firstIndex(where: { ($0["jid"] as? String) == imJid }) {
                    imGroups[idx]["sender_allowlist_locked"] = false
                }
            }
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        case ("DELETE", let p) where p.hasPrefix("/api/groups/"):
            let imJid = String(p.dropFirst("/api/groups/".count)).removingPercentEncoding ?? ""
            lock.withLock {
                _deleteGroupRequestCount += 1
                imGroups.removeAll { ($0["jid"] as? String) == imJid }
            }
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        // MARK: - Team Mode Mounts

        case ("GET", let p) where p.hasPrefix("/api/workspaces/") && p.hasSuffix("/team-mounts"):
            let mount = lock.withLock { teamMount }
            sendJSON(conn: conn, status: "200 OK", object: ["mounts": [mount]])

        case ("PUT", let p) where p.hasPrefix("/api/workspaces/") && p.contains("/team-mounts/"):
            let updated: [String: Any] = lock.withLock {
                self.teamMountPutCount += 1
                self.lastTeamMountPutBody = bodyJSON
                if var incomingSettings = bodyJSON["settings"] as? [String: Any] {
                    let currentSettings = (teamMount["settings"] as? [String: Any]) ?? [:]
                    let currentVersion = (currentSettings["version"] as? Int) ?? 1
                    incomingSettings["version"] = currentVersion + 1
                    teamMount["settings"] = incomingSettings
                }
                return teamMount
            }
            sendJSON(conn: conn, status: "200 OK", object: ["mount": updated])

        default:
            sendJSON(conn: conn, status: "200 OK", object: [:])
        }
    }

    private func sendJSON(
        conn: NWConnection,
        status: String,
        extraHeaders: [String: String] = [:],
        object: Any
    ) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Connection: close",
        ]
        for (k, v) in extraHeaders {
            headerLines.append("\(k): \(v)")
        }
        var response = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func makeWSTextFrame(_ text: String) -> Data {
        let payload = Data(text.utf8)
        var frame = Data()
        frame.append(0x81)
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count <= Int(UInt16.max) {
            frame.append(126)
            var len = UInt16(payload.count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        } else {
            frame.append(127)
            var len = UInt64(payload.count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        }
        frame.append(payload)
        return frame
    }
}

private final class FeishuE2ELockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

private final class FeishuE2EEphemeralKeychain: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials }
    }

    func clear() {
        lock.withLock { stored = nil }
    }
}
