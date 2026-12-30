import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import HappyClawSession
import Testing

private actor SessionWire: EventTransportConnection {
    let controls = AsyncStream<String>.makeStream()
    let inbox = AsyncStream<EventTransportFrame>.makeStream()
    private(set) var requests: [URLRequest] = []
    let uploadStatus: Int

    init(uploadStatus: Int) { self.uploadStatus = uploadStatus }
    func open() {}
    nonisolated func close() {
        controls.continuation.finish()
        inbox.continuation.finish()
    }
    func receive() async throws -> EventTransportFrame {
        for await frame in inbox.stream { return frame }
        throw CancellationError()
    }
    func sendText(_ text: String) { controls.continuation.yield(text) }

    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        let status: Int
        let body: String
        var headers = ["Content-Type": "application/json"]
        if url.path.contains("/files/download/") {
            let count = requests.filter { $0.url == url }.count
            status = count == 2 ? 304 : 200
            body = count == 1 ? "old" : count == 2 ? "" : "new"
            headers["ETag"] = count < 3 ? "W/\"old\"" : "\"new\""
        } else if url.path == "/api/attachments/guest.jpg" {
            status = 404
            body = #"{"error":"Unknown ref"}"#
        } else if url.path == "/api/attachments/empty.jpg" {
            status = 200
            body = ""
        } else if url.path == "/api/groups/w/messages/m/attachments/2/original" {
            status = 200
            headers["Content-Type"] = "image/jpeg"
            body = "original"
        } else if url.path == "/api/attachments/upload" {
            status = uploadStatus
            body = #"{"ref":"0123456789abcdef.png","mimeType":"image/png","name":"a.png","size":3}"#
        } else {
            status = 200
            body = #"{"messageId":"m","timestamp":"2026-12-06T09:01:00Z","delivery":"started"}"#
        }
        return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)))
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct TransportSyncTests {
    private func withAccount(status: Int = 200,
                             _ test: (AccountSession, SceneSession, SessionWire) async throws -> Void) async throws {
        let suite = "transport-" + UUID().uuidString
        let defaults = try #require(TestDefaults.suite(named: suite))
        let root = URL.temporaryDirectory.appending(component: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let wire = SessionWire(uploadStatus: status)
        let http = ClosureHTTPTransport { req in try await wire.respond(req) }
        let env = AppEnvironment(keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: http,
            eventTransport: ClosureEventTransport { _ in wire }, stateCacheDirectory: root,
            localStoreRootDirectory: root, outboxDirectory: root, outboxRetryDelays: [],
            isNetworkSatisfied: { true }, autoRestore: false, enableWebSocket: false,
            registerAsActive: false, wireSystemServices: false)
        let url = try #require(URL(string: "https://test.example"))
        let (_, account) = env.replaceSession(reason: .switchAccount, state: .live, serverURL: url.absoluteString, username: "alice")
        account.fileCacheBaseDirectory = root
        let store = account.store
        store.serverURLString = url.absoluteString
        store.activateIdentity(serverURL: url.absoluteString, username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: "token")
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "w", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["w"] = ["a", "b"].map {
            SessionInfo(id: $0, name: $0, status: "idle", createdAt: "2026-12-06T01:00:00Z")
        }
        let scene = env.makeSceneSession()
        await scene.selectSession(workspaceJid: "w", sessionId: "a", loadContent: false)
        do {
            try await test(account, scene, wire)
        } catch {
            await account.closeAndWait(reason: .switchAccount)
            throw error
        }
        await account.closeAndWait(reason: .switchAccount)
    }

    @Test func selectionAndResume() async throws {
        try await withAccount { account, scene, wire in
            let socket = HappyClawWebSocketClient(baseURL: try #require(URL(string: "https://test.example")),
                sessionToken: "token", eventTransport: ClosureEventTransport { _ in wire })
            account.store.wsClient = socket
            await account.syncChatSelection()?.value
            var stream = await socket.frames().makeAsyncIterator()
            _ = await stream.next()
            var controls = wire.controls.stream.makeAsyncIterator()
            let key = "w#agent:b"
            account.store.activeRunIdBySessionKey[key] = "run"
            await scene.selectSession(workspaceJid: "w", sessionId: "b", loadContent: false)
            for type in ["set_active_chat", "request_stream_snapshot"] {
                let raw = try #require(await controls.next())
                let frame = try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
                #expect(frame == ["type": type, "chatJid": key])
            }
            var reducer = StreamTurnReducer()
            reducer.start()
            account.store.reducerBySessionKey[key] = reducer
            await account.activeEventRouter.consume(socketFrame: .init(event: .resumed(replayed: 1, gap: false),
                resumeAck: .init(afterSeq: 2, latestSeq: 3, replayed: 1, gap: false, streamId: "stream")))
            #expect(account.store.reducerBySessionKey[key]?.isStreaming == true)
            #expect(account.store.activeRunIdBySessionKey[key] == "run")
            await socket.disconnect()
        }
    }

    @Test func offlineSelectionRequestsSnapshotOnLosslessResume() async throws {
        try await withAccount { account, scene, wire in
            let socket = HappyClawWebSocketClient(baseURL: try #require(URL(string: "https://test.example")),
                sessionToken: "token", eventTransport: ClosureEventTransport { _ in wire })
            account.store.wsClient = socket
            let key = "w#agent:b"
            account.store.activeRunIdBySessionKey[key] = "run"
            await scene.selectSession(workspaceJid: "w", sessionId: "b", loadContent: false)
            // Drain selection while the transport is still closed.
            await account.syncChatSelection()?.value
            var stream = await socket.frames().makeAsyncIterator()
            _ = await stream.next()
            await account.activeEventRouter.consume(socketFrame: .init(event: .resumed(replayed: 0, gap: false),
                resumeAck: .init(afterSeq: 2, latestSeq: 2, replayed: 0, gap: false, streamId: "stream")))
            var controls = wire.controls.stream.makeAsyncIterator()
            let raw = try #require(await controls.next())
            let frame = try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
            #expect(frame == ["type": "request_stream_snapshot", "chatJid": key])
            await socket.disconnect()
        }
    }

    @Test func guestOriginalFallsBackToMessage() async throws {
        try await withAccount { account, _, wire in
            let item = MessageAttachment(data: "dGh1bWI=", hasOriginal: true, ref: "guest.jpg")
            let bytes = await loadOriginalAttachmentBytes(store: account.store, chatJid: "w", messageId: "m",
                                                          index: 2, attachment: item)
            #expect(bytes == Data("original".utf8))
            let paths = await wire.requests.compactMap { $0.url?.path }.filter { $0.contains("/attachments/") }
            #expect(paths == ["/api/attachments/guest.jpg", "/api/groups/w/messages/m/attachments/2/original"])
        }
    }

    @Test func revalidationAndSignOut() async throws {
        try await withAccount { account, _, wire in
            let cache = try #require(account.fileETagCache)
            for expected in ["old", "old", "new", "new"] {
                let data = try await account.downloadWorkspaceFileCached(workspaceJid: "w", sessionId: "a", path: "doc")
                #expect(data == Data(expected.utf8))
            }
            let requests = await wire.requests.filter { $0.url?.path.contains("/files/download/") == true }
            let tags = requests.map { $0.value(forHTTPHeaderField: "If-None-Match") }
            #expect(tags == [nil, "W/\"old\"", "W/\"old\"", "\"new\""])
            #expect(FileManager.default.fileExists(atPath: cache.directory.path))
            await account.closeAndWait(reason: .signOut())
            #expect(!FileManager.default.fileExists(atPath: cache.directory.path))
        }
    }

    @Test(arguments: [200, 404, 405]) func composer(status: Int) async throws {
        try await withAccount(status: status) { account, scene, wire in
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
            scene.composerText = "hello"
            scene.composerAttachments = [.init(data: "QUFB", mimeType: "image/png", fileName: "a.png")]
            let sent = await scene.sendCurrentDraft()
            #expect(sent)
            let requests = await wire.requests
            #expect(requests.contains { $0.url?.path == "/api/attachments/upload" })
            let body = try #require(requests.first { $0.url?.path == "/api/messages" }?.httpBody)
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            let item = try #require((json?["attachments"] as? [[String: Any]])?.first)
            #expect(item["ref"] as? String == (status == 200 ? "0123456789abcdef.png" : nil))
            #expect(item["data"] as? String == (status == 200 ? nil : "QUFB"))
        }
    }

    @Test func backgroundActiveRunSnapshotRequestsSnapshotOnSelectAndClearsOnDeselect() async throws {
        try await withAccount { account, scene, wire in
            let socket = HappyClawWebSocketClient(baseURL: try #require(URL(string: "https://test.example")),
                sessionToken: "token", eventTransport: ClosureEventTransport { _ in wire })
            account.store.wsClient = socket
            await account.syncChatSelection()?.value
            var stream = await socket.frames().makeAsyncIterator()
            _ = await stream.next()
            var controls = wire.controls.stream.makeAsyncIterator()

            let bgKey = "w#agent:b"
            // Simulate real active_runs frame for a background chat whose snapshot was omitted.
            let run = ActiveRunEntry(chatJid: bgKey, runId: "run-bg", startedAt: "2026-12-06T09:00:00Z")
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .activeRunSnapshot(runs: [run], queuedChatJids: [], usageLimitWaits: [])
            ))
            #expect(account.store.sharedData.streamingSessionKeys.contains(bgKey))
            #expect(account.store.sharedData.pendingStreamSnapshotSessionKeys.contains(bgKey))

            // Selecting the background chat MUST request its stream snapshot despite streamingSessionKeys containing it.
            await scene.selectSession(workspaceJid: "w", sessionId: "b", loadContent: false)
            for type in ["set_active_chat", "request_stream_snapshot"] {
                let raw = try #require(await controls.next())
                let frame = try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
                #expect(frame == ["type": type, "chatJid": bgKey])
            }

            // Reselecting the same chat before snapshot arrives retries request_stream_snapshot.
            await scene.selectSession(workspaceJid: "w", sessionId: "b", loadContent: false)
            let retryRaw = try #require(await controls.next())
            let retryFrame = try JSONDecoder().decode([String: String].self, from: Data(retryRaw.utf8))
            #expect(retryFrame == ["type": "request_stream_snapshot", "chatJid": bgKey])

            // Receiving the snapshot clears the pending flag.
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .streamSnapshot(chatJid: bgKey, runId: "run-bg", snapshot: .init(partialText: "hi"))
            ))
            #expect(!account.store.sharedData.pendingStreamSnapshotSessionKeys.contains(bgKey))

            // Clearing the selection clears transportChatJid and advertises null.
            scene.selectedSessionId = nil
            let clearRaw = try #require(await controls.next())
            let clearObj = try JSONSerialization.jsonObject(with: Data(clearRaw.utf8)) as? [String: Any]
            #expect(clearObj?["type"] as? String == "set_active_chat")
            #expect(clearObj?["chatJid"] is NSNull)
            #expect(account.transportChatJid == nil)
            await socket.disconnect()
        }
    }

    @Test func refOnlyThumbnailFallsBackToMessageOriginal() async throws {
        try await withAccount { account, _, wire in
            let item = MessageAttachment(data: "", hasOriginal: true, ref: "guest.jpg")
            let bytes = await AttachmentBitmapView.loadRefOnlyThumbnailBytes(
                attachment: item, account: account, store: account.store,
                chatJid: "w", messageId: "m", attachmentIndex: 2
            )
            #expect(bytes == Data("original".utf8))
            // Empty 200 ref response also falls back to message-original when hasOriginal == true.
            let emptyItem = MessageAttachment(data: "", hasOriginal: true, ref: "empty.jpg")
            let emptyFallbackBytes = await AttachmentBitmapView.loadRefOnlyThumbnailBytes(
                attachment: emptyItem, account: account, store: account.store,
                chatJid: "w", messageId: "m", attachmentIndex: 2
            )
            #expect(emptyFallbackBytes == Data("original".utf8))
            let paths = await wire.requests.compactMap { $0.url?.path }.filter { $0.contains("/attachments/") }
            #expect(paths == [
                "/api/attachments/guest.jpg", "/api/groups/w/messages/m/attachments/2/original",
                "/api/attachments/empty.jpg", "/api/groups/w/messages/m/attachments/2/original"
            ])
        }
    }

    @Test func replayGapAndLateActiveRunsAndImplicitSelectionSync() async throws {
        try await withAccount { account, scene, wire in
            let socket = HappyClawWebSocketClient(baseURL: try #require(URL(string: "https://test.example")),
                sessionToken: "token", eventTransport: ClosureEventTransport { _ in wire })
            account.store.wsClient = socket
            await account.syncChatSelection()?.value
            var stream = await socket.frames().makeAsyncIterator()
            _ = await stream.next()
            var controls = wire.controls.stream.makeAsyncIterator()

            let bgKey = "w#agent:b"
            // Implicitly select B (e.g. composer directly sets selectedSessionId) BEFORE active_runs arrives.
            scene.selectedSessionId = "b"
            let setRaw = try #require(await controls.next())
            let setFrame = try JSONDecoder().decode([String: String].self, from: Data(setRaw.utf8))
            #expect(setFrame == ["type": "set_active_chat", "chatJid": bgKey])
            await account.syncChatSelection()?.value

            // active_runs arrives AFTER B was selected -> must immediately request B's snapshot.
            let run = ActiveRunEntry(chatJid: bgKey, runId: "run-1", startedAt: "2026-12-06T09:00:00Z")
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .activeRunSnapshot(runs: [run], queuedChatJids: [], usageLimitWaits: [])
            ))
            let snapRaw = try #require(await controls.next())
            let snapFrame = try JSONDecoder().decode([String: String].self, from: Data(snapRaw.utf8))
            #expect(snapFrame == ["type": "request_stream_snapshot", "chatJid": bgKey])

            // Deliver snapshot, switch to A, then suffer a replay gap with the SAME runId still active on B.
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .streamSnapshot(chatJid: bgKey, runId: "run-1", snapshot: .init(partialText: "part1"))
            ))
            await scene.selectSession(workspaceJid: "w", sessionId: "a", loadContent: false)
            _ = try #require(await controls.next()) // set_active_chat w#agent:a

            await account.activeEventRouter.consume(socketFrame: .init(
                event: .resumed(replayed: 0, gap: true),
                resumeAck: .init(afterSeq: 1, latestSeq: 9, replayed: 0, gap: true, streamId: "stream")
            ))
            #expect(account.store.sharedData.pendingStreamSnapshotSessionKeys.contains(bgKey))
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .activeRunSnapshot(runs: [run], queuedChatJids: [], usageLimitWaits: [])
            ))
            // Selecting B after the replay gap must request a fresh snapshot even though runId is unchanged.
            await scene.selectSession(workspaceJid: "w", sessionId: "b", loadContent: false)
            for type in ["set_active_chat", "request_stream_snapshot"] {
                let raw = try #require(await controls.next())
                let frame = try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
                #expect(frame == ["type": type, "chatJid": bgKey])
            }
            await socket.disconnect()
        }
    }

    @Test func fileETagCacheIsolatesAcrossUserIdRecreation() async throws {
        try await withAccount { account, _, _ in
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "user-1", username: "alice"))
            let cache1 = try #require(account.fileETagCache)
            let data1 = try await account.downloadWorkspaceFileCached(workspaceJid: "w", sessionId: "a", path: "doc")
            #expect(data1 == Data("old".utf8))
            #expect(FileManager.default.fileExists(atPath: cache1.directory.path))

            // Server recreates same username with a new user ID -> cache binding must partition & reset,
            // and active-chat transport state + pending snapshot keys must clear.
            account.store.sharedData.pendingStreamSnapshotSessionKeys.insert("w#agent:a")
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "user-2", username: "alice"))
            let cache2 = try #require(account.fileETagCache)
            #expect(cache1.directory != cache2.directory)
            #expect(account.transportChatJid == nil)
            #expect(account.store.sharedData.pendingStreamSnapshotSessionKeys.isEmpty)
        }
    }

    @Test func liveSequenceJumpRequestsSnapshotImmediatelyAndWindowDisconnectReassignsChat() async throws {
        try await withAccount { account, sceneA, wire in
            let socket = HappyClawWebSocketClient(baseURL: try #require(URL(string: "https://test.example")),
                sessionToken: "token", eventTransport: ClosureEventTransport { _ in wire })
            account.store.wsClient = socket
            await account.syncChatSelection()?.value
            var stream = await socket.frames().makeAsyncIterator()
            _ = await stream.next()
            var controls = wire.controls.stream.makeAsyncIterator()

            let keyA = "w#agent:a"
            let keyB = "w#agent:b"
            // Mark A actively streaming and settled with an earlier snapshot.
            let runA = ActiveRunEntry(chatJid: keyA, runId: "run-a", startedAt: "2026-12-06T09:00:00Z")
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .activeRunSnapshot(runs: [runA], queuedChatJids: [], usageLimitWaits: [])
            ))
            _ = try #require(await controls.next()) // initial request_stream_snapshot for A
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .streamSnapshot(chatJid: keyA, runId: "run-a", snapshot: .init(partialText: "ok"))
            ))
            #expect(!account.store.sharedData.pendingStreamSnapshotSessionKeys.contains(keyA))

            // Simulate a live sequence jump on an already-connected socket (no subsequent active_runs frame!).
            account.store.eventRouterDidDetectGap(.sequenceJump)
            let gapSnapRaw = try #require(await controls.next())
            let gapSnapFrame = try JSONDecoder().decode([String: String].self, from: Data(gapSnapRaw.utf8))
            #expect(gapSnapFrame == ["type": "request_stream_snapshot", "chatJid": keyA])
            #expect(account.store.sharedData.streamSnapshotFencesBySessionKey[keyA]?.isEmpty == false)
            // Settle A's gap snapshot before testing multi-window recovery.
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .streamSnapshot(chatJid: keyA, runId: "run-a", snapshot: .init(partialText: "ok2"))
            ))

            // Open second window showing B, then disconnect window B -> transportChatJid must fall back to A.
            let env = try #require(account.store.appEnvironment)
            let sceneB = env.makeSceneSession()
            await sceneB.selectSession(workspaceJid: "w", sessionId: "b", loadContent: false)
            _ = try #require(await controls.next()) // set_active_chat w#agent:b
            await account.syncChatSelection()?.value
            #expect(account.transportChatJid == keyB)

            // Multi-window sequence gap with both A and B visible and running requests snapshots for BOTH windows.
            let runB = ActiveRunEntry(chatJid: keyB, runId: "run-b", startedAt: "2026-12-06T09:00:00Z")
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .activeRunSnapshot(runs: [runA, runB], queuedChatJids: [], usageLimitWaits: [])
            ))
            // Drain initial B snapshot request; then clear pending on both to test multi-window gap recovery.
            _ = try #require(await controls.next())
            account.store.sharedData.pendingStreamSnapshotSessionKeys.removeAll()
            account.store.sharedData.streamSnapshotFencesBySessionKey.removeAll()
            account.store.eventRouterDidDetectGap(.sequenceJump)
            var recoveredTargets = Set<String>()
            for _ in 0..<2 {
                let raw = try #require(await controls.next())
                let frame = try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
                if frame["type"] == "request_stream_snapshot", let jid = frame["chatJid"] {
                    recoveredTargets.insert(jid)
                }
            }
            #expect(recoveredTargets == [keyA, keyB])

            // FIFO snapshot fences: overlapping requests preserve FIFO order so an earlier response
            // pops its earlier timestamp without consuming the newer request's fence.
            let earliestFence = try #require(account.store.sharedData.streamSnapshotFencesBySessionKey[keyB]?.first?.requestedAt)
            await account.requestActiveChatSnapshotIfNeeded()?.value
            _ = try #require(await controls.next()) // overlapping request_stream_snapshot for B
            #expect(account.store.sharedData.streamSnapshotFencesBySessionKey[keyB]?.count == 2)
            let consumed = account.consumeStreamSnapshotFence(for: keyB, runId: "run-b")
            #expect(consumed.requestedAt == earliestFence)
            #expect(consumed.satisfiesLatestInvalidation == true)
            #expect(account.store.sharedData.streamSnapshotFencesBySessionKey[keyB]?.count == 1)

            // A pre-gap response arriving after a sequence gap must NOT clear pending recovery,
            // and for a visible chat it triggers a replacement post-gap snapshot request.
            account.store.sharedData.streamSnapshotInvalidationGen &+= 1
            account.store.sharedData.pendingStreamSnapshotSessionKeys.insert(keyB)
            await account.activeEventRouter.consume(socketFrame: .init(
                event: .streamSnapshot(chatJid: keyB, runId: "run-b", snapshot: .init(partialText: "pre-gap"))
            ))
            #expect(account.store.sharedData.pendingStreamSnapshotSessionKeys.contains(keyB))
            var replacementTargets = Set<String>()
            for _ in 0..<2 {
                let raw = try #require(await controls.next())
                let frame = try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
                if frame["type"] == "request_stream_snapshot", let jid = frame["chatJid"] {
                    replacementTargets.insert(jid)
                }
            }
            #expect(replacementTargets == [keyA, keyB])

            // Disconnecting rotates the connection token and clears stale snapshot fences.
            account.handleWebSocketDisconnected()
            #expect(account.store.sharedData.streamSnapshotFencesBySessionKey.isEmpty)

            sceneB.disconnect()
            let fallbackRaw = try #require(await controls.next())
            let fallbackFrame = try JSONDecoder().decode([String: String].self, from: Data(fallbackRaw.utf8))
            #expect(fallbackFrame == ["type": "set_active_chat", "chatJid": keyA])
            #expect(account.transportChatJid == keyA)

            // A disconnected scene applying a stale selection must not recreate registry state or reclaim transportChatJid.
            _ = sceneB.applySessionSelection(workspaceJid: "w", sessionId: "b", switchToChat: false)
            #expect(account.transportChatJid == keyA)
            #expect(!env.sceneRegistry.visibleSessionKeys.contains(keyB))
            await socket.disconnect()
        }
    }

    @Test func interruptedRetryAbortsWhenAccountUserIdChangesMidFetch() async throws {
        try await withAccount { account, scene, _ in
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let slowHTTP = ClosureHTTPTransport { req in
                if req.url?.path.contains("/api/attachments/") == true {
                    started.continuation.finish()
                    for await _ in release.stream {}
                    return (Data("ref-bytes".utf8), try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
                }
                return (Data("{}".utf8), try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            let url = try #require(URL(string: "https://test.example"))
            account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: slowHTTP)
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "user-old", username: "alice"))
            account.store.workspaces = [WorkspaceGroup(jid: "w", name: "Home", folder: "main", isHome: true, isMyHome: true)]
            account.store.sessionsByWorkspace["w"] = [SessionInfo(id: "a", name: "a", status: "idle", createdAt: "2026-12-06T01:00:00Z")]
            await scene.selectSession(workspaceJid: "w", sessionId: "a", loadContent: false)
            let key = "w#agent:a"
            let userMsg = ChatMessage(
                id: "u1", chatJid: key, sender: "me", senderName: "Me", content: "secret-from-old-user",
                timestamp: "2026-12-06T09:00:00Z", isFromMe: false,
                attachments: [MessageAttachment(data: "QUFB", mimeType: "image/png", ref: "secret.png")]
            )
            let sysMsg = ChatMessage(
                id: "s1", chatJid: key, sender: "bot", senderName: "Bot", content: "query_interrupted",
                timestamp: "2026-12-06T09:00:01Z", isFromMe: true
            )
            account.store.messagesBySessionKey[key] = [userMsg, sysMsg]
            let retryTask = Task {
                await account.store.retryInterruptedReply(sysMsg)
            }
            for await _ in started.stream {}
            // Same username recreated with a new user ID while ref fetch is suspended.
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "user-new", username: "alice"))
            release.continuation.finish()
            await retryTask.value
            // Must neither enqueue old user's message nor recover old user's text into new user's draft.
            #expect(account.store.pendingOutgoing.isEmpty)
            #expect(account.store.sharedData.draftsBySessionKey.isEmpty)
        }
    }

    @Test func attachmentFallbackAbortsAcrossUserIdChangeAndDedupDeadlineRechecksAfterUpload() async throws {
        try await withAccount { account, _, _ in
            // 1. Suspended ref lookup during user-ID change must NOT fall back to message-original under new identity.
            let refStarted = AsyncStream<Void>.makeStream()
            let refRelease = AsyncStream<Void>.makeStream()
            let originalRequested = LockedBox(false)
            let guardedHTTP = ClosureHTTPTransport { req in
                let path = req.url?.path ?? ""
                if path.contains("/api/attachments/old-ref.jpg") {
                    refStarted.continuation.finish()
                    for await _ in refRelease.stream {}
                    return (Data("{}".utf8), try #require(HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)))
                }
                if path.contains("/original") {
                    originalRequested.withLock { $0 = true }
                }
                return (Data("secret".utf8), try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            let url = try #require(URL(string: "https://test.example"))
            account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: guardedHTTP)
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
            let att = MessageAttachment(data: "", hasOriginal: true, ref: "old-ref.jpg")
            let loadTask = Task {
                await loadOriginalAttachmentBytes(store: account.store, chatJid: "w", messageId: "m", index: 0, attachment: att)
            }
            for await _ in refStarted.stream {}
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u2", username: "alice"))
            refRelease.continuation.finish()
            let loaded = await loadTask.value
            #expect(loaded == nil)
            #expect(originalRequested.value == false)

            // 2. Automatic outbox replay whose clock crosses 24h dedup deadline during attachment upload aborts before /api/messages.
            let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
            let clockBox = LockedBox(baseDate.addingTimeInterval(HCMessageOutboxStore.serverDedupWindow - 10))
            let messagePosted = LockedBox(false)
            let uploadHTTP = ClosureHTTPTransport { req in
                let path = req.url?.path ?? ""
                if path == "/api/attachments/upload" {
                    // Simulate slow upload pushing clock past the 24h server dedup window.
                    clockBox.withLock { $0 = baseDate.addingTimeInterval(HCMessageOutboxStore.serverDedupWindow + 5) }
                    return (Data(#"{"ref":"0123456789abcdef.png","mimeType":"image/png","name":"a.png","size":3}"#.utf8),
                            try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
                }
                if path == "/api/messages" {
                    messagePosted.withLock { $0 = true }
                }
                return (Data(#"{"messageId":"m","timestamp":"t","delivery":"started"}"#.utf8),
                        try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
            }
            account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: uploadHTTP)
            let pendingId = "dedup-deadline-msg"
            account.store.pendingOutgoing[pendingId] = PendingOutgoingMessage(
                id: pendingId,
                sessionKey: "w#agent:a",
                content: "hi",
                attachments: [.init(data: "QUFB", mimeType: "image/png", fileName: "a.png")],
                mode: .queue,
                timestamp: "2026-12-06T09:00:00Z",
                createdAt: baseDate,
                isSending: false
            )
            let delivered = await ChatOutboxCoordinator.forStore(account.store).deliverPendingMessage(
                pendingId,
                resetRetryBudget: false,
                automatic: true,
                now: { clockBox.value }
            )
            #expect(delivered == false)
            #expect(messagePosted.value == false)
            #expect(account.store.pendingOutgoing[pendingId]?.canAutoRetry == false)

            // 3. Manual send whose user ID changes during attachment upload must abort before POST /api/messages.
            account.store.pendingOutgoing.removeAll()
            let manualStarted = AsyncStream<Void>.makeStream()
            let manualRelease = AsyncStream<Void>.makeStream()
            let manualPosted = LockedBox(false)
            let manualHTTP = ClosureHTTPTransport { req in
                let path = req.url?.path ?? ""
                if path == "/api/attachments/upload" {
                    manualStarted.continuation.finish()
                    for await _ in manualRelease.stream {}
                    return (Data(#"{"ref":"0123456789abcdef.png","mimeType":"image/png","name":"a.png","size":3}"#.utf8),
                            try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
                }
                if path == "/api/messages" { manualPosted.withLock { $0 = true } }
                return (Data(#"{"messageId":"m","timestamp":"t","delivery":"started"}"#.utf8),
                        try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
            }
            account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: manualHTTP)
            let manualId = "manual-identity-fence-msg"
            account.store.pendingOutgoing[manualId] = PendingOutgoingMessage(
                id: manualId, sessionKey: "w#agent:a", content: "hi",
                attachments: [.init(data: "QUFB", mimeType: "image/png", fileName: "a.png")],
                mode: .queue, timestamp: "2026-12-06T09:00:00Z", createdAt: Date(), isSending: false
            )
            let manualTask = Task {
                await ChatOutboxCoordinator.forStore(account.store).deliverPendingMessage(manualId, automatic: false)
            }
            for await _ in manualStarted.stream {}
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u3", username: "alice"))
            manualRelease.continuation.finish()
            let manualDelivered = await manualTask.value
            #expect(manualDelivered == false)
            #expect(manualPosted.value == false)

            // 4. Deferred HCShareableImageTransfer rejects export if user ID changed after construction,
            // even when non-empty inline base64 preview data is present.
            let transfer = HCShareableImageTransfer(
                store: account.store, chatJid: "w", messageId: "m", index: 0,
                attachment: MessageAttachment(data: "QUFB", hasOriginal: true, ref: "old.jpg"),
                suggestedName: "photo"
            )
            account.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u4", username: "alice"))
            await #expect(throws: HCShareableImageTransfer.ExportError.self) {
                _ = try await transfer.exportDataOrThrow()
            }

            // 5. Already-loaded raw-data transfer and Photos save helper also respect identity invalidation.
            let rawValid = LockedBox(true)
            let rawTransfer = HCShareableImageTransfer(data: Data("raw".utf8), format: .png, suggestedName: "photo",
                                                       isIdentityValid: { rawValid.value })
            rawValid.withLock { $0 = false }
            await #expect(throws: HCShareableImageTransfer.ExportError.self) {
                _ = try await rawTransfer.exportDataOrThrow()
            }
            let (savedBytes, previewOnly) = await HCPhotoLibrarySaver.attachmentSaveBytes(
                loadedOriginal: nil, hasOriginal: true, previewBase64: "QUFB",
                isIdentityValid: { false }, loadOriginal: { nil }
            )
            #expect(savedBytes == nil && previewOnly == false)

            // 6. Persisted chunkFinishInFlight survives app restart as non-auto-retryable (never auto-replays),
            // including when merging manifest over a stale retryable SQLite-hydrated entry.
            let outboxDir = URL.temporaryDirectory.appending(component: "chunk-finish-restart-\(UUID())")
            defer { try? FileManager.default.removeItem(at: outboxDir) }
            let inFlightChunk = PendingOutgoingMessage(
                id: "chunk-restart-1", sessionKey: "w#agent:a", content: "big",
                attachments: [], mode: .queue, timestamp: "2026-12-06T09:00:00Z",
                createdAt: Date(), isSending: true, canAutoRetry: false, chunkFinishInFlight: true
            )
            #expect(HCMessageOutboxStore.saveSync([inFlightChunk], in: outboxDir))
            let restored = try HCMessageOutboxStore.load(in: outboxDir)
            #expect(restored.first?.id == "chunk-restart-1")
            #expect(restored.first?.canAutoRetry == false)
            #expect(restored.first?.chunkFinishInFlight == true)

            var sqliteStale = PendingOutgoingMessage(
                id: "chunk-restart-1", sessionKey: "w#agent:a", content: "big",
                attachments: [], mode: .queue, timestamp: "2026-12-06T09:00:00Z",
                createdAt: Date(), isSending: false, canAutoRetry: true, chunkFinishInFlight: false
            )
            let merged = sqliteStale.promotePersistedFlags(
                draftCleared: false, dispatched: true,
                chunkFinishInFlight: true, incomingError: "interrupted",
                preparedAttachments: [0: .ref(.init(ref: "abc.png", mimeType: "image/png", name: "a.png", size: 3))]
            )
            #expect(merged)
            #expect(sqliteStale.chunkFinishInFlight == true)
            #expect(sqliteStale.canAutoRetry == false)
            #expect(sqliteStale.preparedAttachments?.count == 1)

            // Pre-upgrade dispatched entry (hasDispatched == true, preparedAttachments == nil) preserves inline payload.
            account.store.pendingOutgoing.removeAll()
            let preUpgradeUploads = LockedBox(0)
            let preUpgradeBodies = LockedBox<[String]>([])
            let preUpgradeHTTP = ClosureHTTPTransport { req in
                let path = req.url?.path ?? ""
                if path == "/api/attachments/upload" {
                    preUpgradeUploads.withLock { $0 += 1 }
                    return (Data(#"{"ref":"should-not-use.png","mimeType":"image/png","name":"a.png","size":3}"#.utf8),
                            try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
                }
                if path == "/api/messages" {
                    preUpgradeBodies.withLock { $0.append(String(decoding: req.httpBody ?? Data(), as: UTF8.self)) }
                    return (Data(#"{"messageId":"m","timestamp":"t","delivery":"started"}"#.utf8),
                            try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
                }
                return (Data("{}".utf8), try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: preUpgradeHTTP)
            let legacyId = "pre-upgrade-inline-msg"
            account.store.pendingOutgoing[legacyId] = PendingOutgoingMessage(
                id: legacyId, sessionKey: "w#agent:a", content: "hi",
                attachments: [.init(data: "QUFB", mimeType: "image/png", fileName: "a.png")],
                mode: .queue, timestamp: "2026-12-06T09:00:00Z", createdAt: Date(),
                isSending: false, hasDispatched: true
            )
            let legacyDelivered = await ChatOutboxCoordinator.forStore(account.store).deliverPendingMessage(legacyId, automatic: true)
            #expect(legacyDelivered == true)
            #expect(preUpgradeUploads.value == 0)
            #expect(preUpgradeBodies.value.first?.contains("\"QUFB\"") == true)

            // 7. Outbox retry after lost /api/messages response reuses frozen preparedAttachments without re-uploading.
            account.store.pendingOutgoing.removeAll()
            let uploadCalls = LockedBox(0)
            let messageCalls = LockedBox(0)
            let retryBodies = LockedBox<[String]>([])
            let retryHTTP = ClosureHTTPTransport { req in
                let path = req.url?.path ?? ""
                if path == "/api/attachments/upload" {
                    let count = uploadCalls.withLock { n -> Int in n += 1; return n }
                    if count == 1 {
                        return (Data(#"{"ref":"0123456789abcdef.png","mimeType":"image/png","name":"a.png","size":3}"#.utf8),
                                try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
                    }
                    return (Data("{}".utf8), try #require(HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)))
                }
                if path == "/api/messages" {
                    retryBodies.withLock { $0.append(String(decoding: req.httpBody ?? Data(), as: UTF8.self)) }
                    let n = messageCalls.withLock { c -> Int in c += 1; return c }
                    if n == 1 { throw URLError(.networkConnectionLost) }
                    return (Data(#"{"messageId":"m","timestamp":"t","delivery":"started"}"#.utf8),
                            try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
                }
                return (Data("{}".utf8), try #require(HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "token", transport: retryHTTP)
            let stableId = "stable-payload-retry"
            account.store.pendingOutgoing[stableId] = PendingOutgoingMessage(
                id: stableId, sessionKey: "w#agent:a", content: "hi",
                attachments: [.init(data: "QUFB", mimeType: "image/png", fileName: "a.png")],
                mode: .queue, timestamp: "2026-12-06T09:00:00Z", createdAt: Date(), isSending: false
            )
            let firstAttempt = await ChatOutboxCoordinator.forStore(account.store).deliverPendingMessage(stableId, automatic: true)
            #expect(firstAttempt == false)
            #expect(account.store.pendingOutgoing[stableId]?.preparedAttachments != nil)
            let secondAttempt = await ChatOutboxCoordinator.forStore(account.store).deliverPendingMessage(stableId, automatic: true)
            #expect(secondAttempt == true)
            #expect(uploadCalls.value == 1)
            #expect(retryBodies.value.count == 2)
            let json0 = try JSONSerialization.jsonObject(with: Data(retryBodies.value[0].utf8)) as? NSDictionary
            let json1 = try JSONSerialization.jsonObject(with: Data(retryBodies.value[1].utf8)) as? NSDictionary
            #expect(json0 == json1)
        }
    }
}
