import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import HappyClawSession
import Testing

@Suite("ChatOutboxCoordinator", .timeLimit(.minutes(1)))
@MainActor
struct ChatOutboxCoordinatorTests {
    private let key = "web:ws#agent:s1"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func pending(_ id: String, age: TimeInterval = 0) -> PendingOutgoingMessage {
        PendingOutgoingMessage(
            id: id, sessionKey: key, content: id, attachments: [], mode: .queue,
            timestamp: HCISO8601.plain.string(from: now.addingTimeInterval(-age)),
            createdAt: now.addingTimeInterval(-age), isSending: false
        )
    }

    private func echo(_ id: String, session: String? = nil, assistant: Bool = false) -> ChatMessage {
        ChatMessage(
            id: "echo-\(id)", chatJid: session ?? key, sender: "user", senderName: "User",
            content: id, timestamp: HCISO8601.plain.string(from: now), isFromMe: assistant,
            clientMessageId: id
        )
    }

    @MainActor
    private final class Fixture {
        let store: AppStore
        let online = LockedBox(true)
        let sent = LockedBox<[String]>([])
        let statuses = LockedBox<[Int]>([])
        let deduplicated = LockedBox(false)
        var session: AccountSession?

        init(root: URL, defaults: UserDefaults, now: Date) throws {
            let transport = StubHTTPTransport()
            transport.statusBodyHandler = { [sent, statuses, deduplicated] request in
                guard request.httpMethod == "POST", request.url?.path == "/api/messages" else {
                    return (200, #"{"messages":[],"hasMore":false,"followUps":[]}"#)
                }
                let body = try #require(request.httpBody)
                let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let id = try #require(json?["clientMessageId"] as? String)
                sent.withLock { $0.append(id) }
                let status = statuses.withLock { $0.isEmpty ? 200 : $0.removeFirst() }
                guard status == 200 else { return (status, #"{"error":"send failed"}"#) }
                if deduplicated.value {
                    return (200, #"{"messageId":"existing","deduplicated":true,"disposition":"started","runId":"old"}"#)
                }
                return (200, #"{"messageId":"server-\#(id)"}"#)
            }
            store = AppStore(
                keychain: InMemoryCredentialStore(), userDefaults: defaults,
                cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                stateCacheDirectory: root, outboxDirectory: root.appendingPathComponent("outbox"),
                outboxRetryDelays: [.zero], isNetworkSatisfied: { [online] in online.value },
                now: { now }, autoRestore: false, enableWebSocket: false, enableMessageDiskCache: false
            )
            let url = try #require(URL(string: "https://example.test"))
            store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: transport)
            store.activateIdentity(serverURL: url.absoluteString, username: "alice")
            store.reconcileAuthenticatedAccountUser(UserPublic(id: "user", username: "alice"))
            store.connectionState = .connected(demo: false)
            store.selectedWorkspaceJid = "web:ws"
            store.selectedSessionId = "s1"
        }

        func bind(localStore: LocalStore? = nil, scope: AccountTaskScope? = nil) -> AccountSession {
            let account = AccountSession(
                serverURL: "https://example.test", username: "alice",
                transports: store.transports, store: store, taskScope: scope, localStore: localStore
            )
            session = account
            return account
        }

        func close() async {
            if let session {
                await session.closeAndWait(reason: .switchAccount)
            } else {
                await store.taskScope.cancelAllAndWait()
            }
        }
    }

    private func withFixture(_ body: @MainActor (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "io.happyclaw.outbox.coordinator.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fixture = try Fixture(root: root, defaults: defaults, now: now)
        do {
            try await body(fixture)
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }

    @Test("Offline enqueue persists the same ID for standalone and session stores", arguments: [false, true])
    func persistence(bound: Bool) async throws {
        try await withFixture { fixture in
            let store = fixture.store
            if bound { _ = fixture.bind() }
            #expect((store.accountSession != nil) == bound)
            fixture.online.value = false
            let item = pending("original")
            let delivered: Bool
            if let session = fixture.session {
                delivered = await session.outboxCoordinator.enqueueOutgoing(item)
            } else {
                delivered = await store.enqueueOutgoing(item)
            }
            #expect(!delivered)
            #expect(fixture.sent.value.isEmpty)
            let directory = try #require(store.outboxDirectory)
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("outbox.json").path))
            let restored = try HCMessageOutboxStore.load(in: directory, now: now)
            #expect(restored.map(\.id) == [item.id])
            #expect(restored.first?.hasDispatched == false)
            #expect(store.outboxHead(forSessionKey: key)?.id == item.id)
            store.pendingOutgoing.removeAll()
            store.loadPersistedOutbox(now: now)
            fixture.online.value = true
            await store.drainPendingOutbox()
            #expect(fixture.sent.value == [item.id])
            #expect(store.pendingOutgoing.isEmpty)
            #expect(store.messagesBySessionKey[key]?.last?.clientMessageId == item.id)
        }
    }

    @Test("A short-lived coordinator clears the submitted draft only after durable enqueue")
    func draftSubmission() async throws {
        try await withFixture { fixture in
            let store = fixture.store
            fixture.online.value = false
            store.composerText = "draft"
            let delivered = await store.sendCurrentDraft()
            #expect(!delivered)
            let head = try #require(store.outboxHead(forSessionKey: key))
            let saved = try HCMessageOutboxStore.load(in: store.outboxDirectory, now: now)
            #expect(saved.first?.id == head.id)
            #expect(head.draftText == "draft")
            #expect(store.composerText.isEmpty)
            #expect(store.draftsBySessionKey[store.draftKey(key)] == nil)
        }
    }

    @Test("A permanent failure blocks the queue until discard, then tied entries drain by ID")
    func fifo() async throws {
        try await withFixture { fixture in
            let store = fixture.store
            fixture.statuses.value = [400]
            _ = await store.enqueueOutgoing(pending("failed", age: 1))
            _ = await store.enqueueOutgoing(pending("b"))
            _ = await store.enqueueOutgoing(pending("a"))
            let waiting = try #require(store.pendingOutgoing["b"])
            #expect(store.isPendingBlockedByFailedHead(waiting))
            await store.retryPendingMessage("b")
            #expect(store.platformToast == "请先处理此会话中更早的待发消息。")
            await store.drainPendingOutbox()
            #expect(fixture.sent.value == ["failed"])
            store.discardPendingMessage("failed")
            let drain = try #require(store.sharedData.outboxDrainTasks[key])
            await drain.value
            #expect(fixture.sent.value == ["failed", "a", "b"])
            #expect(store.pendingOutgoing.isEmpty)
            #expect(store.sharedData.outboxDrainTasks.isEmpty)
            #expect(store.sendingSessionKeys.isEmpty)
            #expect(store.stagingSessionKeys.isEmpty)
        }
    }

    @Test("One automatic retry exhausts the budget, manual retry renews it and recovers")
    func retryBudget() async throws {
        try await withFixture { fixture in
            let store = fixture.store
            fixture.statuses.value = [503, 503, 503, 200]
            _ = await store.enqueueOutgoing(pending("retry"))
            let first = try #require(store.sharedData.outboxRetryTasks[key])
            await first.value
            #expect(fixture.sent.value == ["retry", "retry"])
            #expect(store.sharedData.outboxRetryTasks.isEmpty)
            #expect(store.pendingOutgoing["retry"]?.autoRetryCount == 1)
            #expect(store.pendingOutgoing["retry"]?.isWaitingAutoRetry == false)
            await store.retryPendingMessage("retry")
            let renewed = try #require(store.sharedData.outboxRetryTasks[key])
            await renewed.value
            #expect(fixture.sent.value == Array(repeating: "retry", count: 4))
            #expect(store.pendingOutgoing.isEmpty)
            #expect(store.sharedData.outboxRetryTasks.isEmpty)
        }
    }

    @Test("The automatic drain checks the deduplication deadline before sending")
    func expiredWindow() async throws {
        try await withFixture { fixture in
            let store = fixture.store
            fixture.online.value = false
            _ = await store.enqueueOutgoing(pending("old"))
            fixture.online.value = true
            let later = now.addingTimeInterval(25 * 3600)
            await store.drainPendingOutbox(resetRetryBudget: true, now: { later })
            #expect(store.pendingOutgoing["old"]?.canAutoRetry == false)
            #expect(store.pendingOutgoing["old"]?.isWaitingAutoRetry == false)
            #expect(store.sharedData.outboxRetryTasks.isEmpty)
            #expect(fixture.sent.value.isEmpty)
        }
    }

    @Test("Only a matching user echo advances an idle head, and duplicate receipts never start runs")
    func receipts() async throws {
        try await withFixture { fixture in
            let store = fixture.store
            let session = fixture.bind()
            fixture.online.value = false
            _ = await store.enqueueOutgoing(pending("first", age: 1))
            _ = await store.enqueueOutgoing(pending("next"))
            store.reconcilePendingEcho(echo("first", assistant: true))
            store.reconcilePendingEcho(echo("first", session: "web:ws#agent:s2"))
            #expect(store.pendingOutgoing.count == 2)
            #expect(store.sharedData.outboxDrainTasks.isEmpty)
            fixture.online.value = true
            fixture.deduplicated.value = true
            session.outboxCoordinator.reconcilePendingEcho(echo("first"))
            #expect(store.pendingOutgoing["first"] == nil)
            let drain = try #require(store.sharedData.outboxDrainTasks[key])
            await drain.value
            #expect(store.pendingOutgoing.isEmpty)
            #expect(fixture.sent.value == ["next"])
            #expect(store.activeRunIdBySessionKey[key] == nil)
            #expect(!store.activeReducer.isStreaming)
        }
    }

    @Test("Editing restores the original draft, image and quote to the inactive session")
    func edit() async throws {
        try await withFixture { fixture in
            let store = fixture.store
            fixture.online.value = false
            let image = OutgoingImageAttachment(id: "image", data: "aGVsbG8=", mimeType: "image/png", fileName: "a.png")
            var item = pending("formatted")
            item.draftText = "original"
            item.quotedReply = echo("quote", assistant: true)
            item.attachments = [image]
            _ = await store.enqueueOutgoing(item)
            store.selectedSessionId = "s2"
            store.composerText = "unrelated"
            store.editPendingMessage(item.id)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(store.draftsBySessionKey[store.draftKey(key)]?.text == "original")
            #expect(store.attachmentsBySessionKey[key]?.map(\.id) == [image.id])
            #expect(store.replyingToMessageBySessionKey[key]?.id == "echo-quote")
            #expect(store.composerText == "unrelated")
        }
    }

    @Test("Discard protects in-flight messages and removes idle entries from disk and SQLite")
    func discard() async throws {
        try await withFixture { fixture in
            let store = fixture.store
            let identity = try AccountIdentityKey(serverURL: "https://example.test", userId: "user")
            let local = try LocalStore.openInMemory(account: identity)
            let session = fixture.bind(localStore: local)
            try await session.activeEventRouter.commitAccountUserId("user")
            let directory = try #require(store.outboxDirectory)
            let manifest = directory.appendingPathComponent("outbox.json")
            fixture.online.value = false
            _ = await store.enqueueOutgoing(pending("remove"))
            store.pendingOutgoing["remove"]?.isSending = true
            store.discardPendingMessage("remove")
            #expect(store.pendingOutgoing["remove"] != nil)
            #expect(FileManager.default.fileExists(atPath: manifest.path))
            await session.activeEventRouter.drainPendingWrites()
            let before = try await local.reader.pendingOutboxCount()
            #expect(before == 1)
            store.pendingOutgoing["remove"]?.isSending = false
            session.outboxCoordinator.discardPendingMessage("remove")
            await session.activeEventRouter.drainPendingWrites()
            let after = try await local.reader.pendingOutboxCount()
            #expect(after == 0)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: manifest.path))
        }
    }

    @Test("Cancellation and account close fence scheduled retries and drains")
    func cancellation() async throws {
        try await withFixture { fixture in
            let store = fixture.store
            // Isolate outbox work from any one-time startup cleanup in the standalone scope.
            await store.taskScope.cancelAllAndWait()
            let scope = AccountTaskScope()
            let session = fixture.bind(scope: scope)
            let data = store.sharedData
            let item = pending("cancel")
            @MainActor func scheduleRetry() {
                store.pendingOutgoing[item.id] = item
                session.outboxCoordinator.scheduleOutboxBackoffRetry(for: key, pendingId: item.id, scope: scope)
            }
            scheduleRetry()
            let single = try #require(data.outboxRetryTasks[key])
            store.cancelOutboxRetryTask(for: key)
            #expect(single.isCancelled)
            #expect(data.outboxRetryTasks.isEmpty)
            await single.value
            #expect(scope.activeTaskCount == 0)

            scheduleRetry()
            store.schedulePendingOutboxDrain()
            let retry = try #require(data.outboxRetryTasks[key])
            let drain = try #require(data.outboxDrainTasks[key])
            store.cancelAllOutboxTasks()
            #expect(retry.isCancelled && drain.isCancelled)
            await retry.value
            await drain.value
            #expect(scope.activeTaskCount == 0)
            #expect(data.outboxRetryTasks.isEmpty)
            #expect(data.outboxDrainTasks.isEmpty)

            scheduleRetry()
            store.schedulePendingOutboxDrain()
            let lastRetry = try #require(data.outboxRetryTasks[key])
            let lastDrain = try #require(data.outboxDrainTasks[key])
            await session.closeAndWait(reason: .switchAccount)
            #expect(lastRetry.isCancelled && lastDrain.isCancelled)
            #expect(scope.activeTaskCount == 0)
            #expect(data.outboxDrainTasks.isEmpty)
            #expect(data.outboxRetryTasks.isEmpty)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(store.sendingSessionKeys.isEmpty)
            #expect(fixture.sent.value.isEmpty)
        }
    }
}
