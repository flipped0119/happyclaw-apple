import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

/// Regression: the queue panel acted through `AppStore.activeSessionKey`, which a window's session
/// switch never updates. Cancel/steer/edit then hit another conversation, the server answered
/// 「这条排队消息已被处理或取消」 and the row stayed on screen while the message still ran.
@MainActor
@Suite("Queued follow-up actions target the window's session", .timeLimit(.minutes(1)))
struct QueuedFollowUpSceneRoutingTests {
    private final class ActionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(chatJid: String, action: String, content: String?)] = []
        func record(_ chatJid: String, _ action: String, _ content: String?) {
            lock.withLock { entries.append((chatJid, action, content)) }
        }
        var value: [(chatJid: String, action: String, content: String?)] { lock.withLock { entries } }
    }

    private static let staleKey = "web:stale#agent:s-old"
    private static let windowWs = "web:window"
    private static let windowSid = "s-window"

    nonisolated private static func body(of request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return bytes
    }

    nonisolated private static func json(_ request: URLRequest, _ body: String) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    private static func item(_ id: String, key: String) -> QueuedFollowUp {
        QueuedFollowUp(id: id, chatJid: key, sender: "u1", senderName: "Bob", content: "测试",
                       timestamp: "2026-12-12T15:43:00Z", deliveryStatus: "queued")
    }

    /// A live account whose store-level selection points at `staleKey` while one window shows
    /// `web:window#agent:s-window`. `actionReply` is the body returned for the action POST.
    private func makeFixture(
        actionReply: String,
        remainingQueue: String,
        windowCanModify: Bool? = nil,
        staleCanModify: Bool? = nil
    ) async throws -> (env: AppEnvironment, scene: SceneSession, store: AppStore, windowKey: String,
                       log: ActionLog, cleanup: () -> Void) {
        let log = ActionLog()
        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            if path.hasPrefix("/api/follow-ups/"), path.hasSuffix("/action") {
                let obj = (try? JSONSerialization.jsonObject(with: Self.body(of: request))) as? [String: Any]
                log.record(obj?["chatJid"] as? String ?? "", obj?["action"] as? String ?? "", obj?["content"] as? String)
                return Self.json(request, actionReply)
            }
            if path == "/api/follow-ups" { return Self.json(request, remainingQueue) }
            return Self.json(request, "{}")
        }
        let suite = "io.happyclaw.tests.followup-scene.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            localStoreRootDirectory: tempRoot.appendingPathComponent("accounts", isDirectory: true),
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false, enableWebSocket: false,
            registerAsActive: false, wireSystemServices: false
        )
        let (_, account) = env.replaceSession(reason: .switchAccount, state: .live,
                                              serverURL: "https://claw.example.com", username: "bob")
        let store = account.store
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig")
        store.connectionState = .connected(demo: false)
        store.currentUser = UserPublic(id: "u1", username: "bob", role: "member", status: "active")
        store.workspaces = [
            WorkspaceGroup(jid: "web:stale", name: "Stale", folder: "stale", canModify: staleCanModify),
            WorkspaceGroup(jid: Self.windowWs, name: "Window", folder: "window", canModify: windowCanModify),
        ]
        // Store-level selection left on another conversation (bootstrap / an earlier route).
        store.selectedWorkspaceJid = "web:stale"
        store.selectedSessionId = "s-old"
        #expect(store.activeSessionKey == Self.staleKey)

        let scene = env.makeSceneSession(isMainWindow: true)
        await scene.selectSession(workspaceJid: Self.windowWs, sessionId: Self.windowSid, loadContent: false)
        let windowKey = try #require(scene.activeSessionKey)
        #expect(windowKey != store.activeSessionKey)

        store.followUpsBySessionKey[windowKey] = [Self.item("fu-window", key: windowKey)]
        store.followUpsBySessionKey[Self.staleKey] = [Self.item("fu-stale", key: Self.staleKey)]
        return (env, scene, store, windowKey, log, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        })
    }

    @Test("Cancel from a window deletes that window's queued row, not the store-selected session's")
    func cancelUsesWindowSessionKey() async throws {
        let f = try await makeFixture(
            actionReply: #"{"ok":true,"state":"cancelled","message":"已取消排队消息。"}"#,
            remainingQueue: #"{"items":[]}"#
        )
        defer { f.cleanup() }

        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .cancel) == true)

        #expect(f.log.value.map { $0.chatJid } == [f.windowKey])
        #expect(f.log.value.map { $0.action } == ["cancel"])
        #expect(f.store.followUpsBySessionKey[f.windowKey]?.isEmpty == true)
        #expect(f.scene.activeFollowUps.isEmpty)
        // The other conversation's queue is untouched.
        #expect(f.store.followUpsBySessionKey[Self.staleKey]?.map(\.id) == ["fu-stale"])
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Server refusal rolls the window's row back and surfaces the reason")
    func refusedCancelRollsBackInWindowSession() async throws {
        let queued = #"{"items":[{"id":"fu-window","chat_jid":"web:window#agent:s-window","sender":"u1","sender_name":"Bob","content":"测试","timestamp":"2026-12-12T15:43:00Z","delivery_status":"queued"}]}"#
        let f = try await makeFixture(
            actionReply: #"{"ok":false,"message":"这条排队消息已被处理或取消。"}"#,
            remainingQueue: queued
        )
        defer { f.cleanup() }

        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .cancel) == false)

        #expect(f.log.value.map { $0.chatJid } == [f.windowKey])
        #expect(f.store.followUpsBySessionKey[f.windowKey]?.map(\.id) == ["fu-window"])
        #expect(f.store.platformToast == "这条排队消息已被处理或取消。")
        #expect(f.store.followUpsBySessionKey[Self.staleKey]?.map(\.id) == ["fu-stale"])
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Interrupt permission comes from the window's workspace, not the store-selected one")
    func interruptPermissionUsesWindowWorkspace() async throws {
        let f = try await makeFixture(
            actionReply: #"{"ok":true,"state":"started"}"#,
            remainingQueue: #"{"items":[]}"#,
            windowCanModify: true,
            staleCanModify: false
        )
        defer { f.cleanup() }

        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .interruptAndRun) == true)

        #expect(f.log.value.map { $0.action } == ["interrupt_and_run"])
        #expect(f.log.value.map { $0.chatJid } == [f.windowKey])
        #expect(f.store.platformToast?.contains("已改为引导运行") != true)
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("A window with no selected session refuses the action without any request")
    func noWindowSessionIsANoOp() async throws {
        let f = try await makeFixture(actionReply: #"{"ok":true}"#, remainingQueue: #"{"items":[]}"#)
        defer { f.cleanup() }
        f.scene.selectedWorkspaceJid = nil
        f.scene.selectedSessionId = nil

        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .cancel) == false)
        #expect(f.log.value.isEmpty)
        #expect(f.store.followUpsBySessionKey[f.windowKey]?.map(\.id) == ["fu-window"])
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("A read-only window workspace downgrades interrupt to steer even when the store-selected one may interrupt")
    func readOnlyWindowWorkspaceDowngradesInterrupt() async throws {
        let f = try await makeFixture(
            actionReply: #"{"ok":true,"state":"steered"}"#,
            remainingQueue: #"{"items":[]}"#,
            windowCanModify: false,
            staleCanModify: true
        )
        defer { f.cleanup() }

        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .interruptAndRun) == true)

        #expect(f.log.value.map { $0.action } == ["steer"])
        #expect(f.log.value.map { $0.chatJid } == [f.windowKey])
        #expect(f.store.platformToast?.contains("已改为引导运行") == true)
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Steer, edit and reorder from a window all target the window's session")
    func steerEditAndReorderUseWindowSessionKey() async throws {
        let f = try await makeFixture(actionReply: #"{"ok":true,"state":"queued"}"#, remainingQueue: #"{"items":[]}"#)
        defer { f.cleanup() }
        f.store.followUpsBySessionKey[f.windowKey] = [
            Self.item("fu-window", key: f.windowKey), Self.item("fu-window-2", key: f.windowKey),
        ]

        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .edit, content: "改过的追问") == true)
        f.store.followUpsBySessionKey[f.windowKey] = [
            Self.item("fu-window", key: f.windowKey), Self.item("fu-window-2", key: f.windowKey),
        ]
        #expect(await f.scene.actOnFollowUp(messageId: "fu-window-2", action: .moveUp) == true)
        f.store.followUpsBySessionKey[f.windowKey] = [Self.item("fu-window", key: f.windowKey)]
        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .steer) == true)

        let log = f.log.value
        #expect(log.map { $0.action } == ["edit", "move_up", "steer"])
        #expect(log.allSatisfy { $0.chatJid == f.windowKey })
        #expect(log.first?.content == "改过的追问")
        #expect(f.store.followUpsBySessionKey[Self.staleKey]?.map(\.id) == ["fu-stale"])
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("A key captured when the row rendered wins over the window's later selection")
    func capturedRowKeyWinsOverLaterSelection() async throws {
        let f = try await makeFixture(
            actionReply: #"{"ok":true,"state":"cancelled"}"#,
            remainingQueue: #"{"items":[]}"#
        )
        defer { f.cleanup() }
        let rowKey = f.windowKey
        await f.scene.selectSession(workspaceJid: "web:stale", sessionId: "s-old", loadContent: false)
        #expect(f.scene.activeSessionKey == Self.staleKey)

        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .cancel, sessionKey: rowKey) == true)

        #expect(f.log.value.map { $0.chatJid } == [rowKey])
        #expect(f.store.followUpsBySessionKey[rowKey]?.isEmpty == true)
        #expect(f.store.followUpsBySessionKey[Self.staleKey]?.map(\.id) == ["fu-stale"])
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("A read-only target workspace, or one missing from the list, downgrades interrupt to steer")
    func readOnlyOrUnknownTargetWorkspaceDowngradesInterrupt() async throws {
        let f = try await makeFixture(actionReply: #"{"ok":true,"state":"steered"}"#, remainingQueue: #"{"items":[]}"#)
        defer { f.cleanup() }
        f.store.workspaces = [
            WorkspaceGroup(jid: "web:stale", name: "Stale", folder: "stale", canModify: true),
            WorkspaceGroup(jid: Self.windowWs, name: "Window", folder: "window", readOnly: true),
        ]
        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .interruptAndRun) == true)

        f.store.workspaces = [WorkspaceGroup(jid: "web:stale", name: "Stale", folder: "stale", canModify: true)]
        f.store.followUpsBySessionKey[f.windowKey] = [Self.item("fu-window", key: f.windowKey)]
        #expect(await f.scene.actOnFollowUp(messageId: "fu-window", action: .interruptAndRun) == true)

        #expect(f.log.value.map { $0.action } == ["steer", "steer"])
        #expect(f.log.value.allSatisfy { $0.chatJid == f.windowKey })
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Two windows on different sessions each act on their own queue")
    func twoWindowsActOnTheirOwnQueues() async throws {
        let f = try await makeFixture(actionReply: #"{"ok":true,"state":"cancelled"}"#, remainingQueue: #"{"items":[]}"#)
        defer { f.cleanup() }
        let other = f.env.makeSceneSession(isMainWindow: true)
        await other.selectSession(workspaceJid: "web:stale", sessionId: "s-old", loadContent: false)
        // Store-level selection now matches neither window's session.
        f.store.selectedWorkspaceJid = nil
        f.store.selectedSessionId = nil

        #expect(await other.actOnFollowUp(messageId: "fu-stale", action: .cancel) == true)

        #expect(f.log.value.map { $0.chatJid } == [Self.staleKey])
        #expect(f.store.followUpsBySessionKey[Self.staleKey]?.isEmpty == true)
        #expect(f.scene.activeFollowUps.map(\.id) == ["fu-window"])
        await f.env.closeCurrentSession(reason: .cancelled)?.value
    }
}
