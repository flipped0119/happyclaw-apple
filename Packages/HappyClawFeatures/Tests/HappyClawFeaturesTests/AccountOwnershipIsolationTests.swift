import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import HappyClawSession
import Testing

@Suite("Account ownership isolation", .timeLimit(.minutes(1)))
@MainActor
struct AccountOwnershipIsolationTests {
    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name: String
        let defaults: UserDefaults
        let cloud = InMemoryKeyValueCloudStore()
        let sent = LockedBox<[String]>([])
        let server = "https://ownership.example"
        let key = "web:ws#agent:s1"
        var sessions: [AccountSession] = []

        init() throws {
            let suite = "io.happyclaw.ownership.\(UUID().uuidString)"
            name = suite
            defaults = try #require(TestDefaults.suite(named: suite))
            defaults.set(true, forKey: AppStore.iCloudSyncEnabledKey)
        }

        func open() throws -> AccountSession {
            let http = StubHTTPTransport()
            http.statusBodyHandler = { [sent] request in
                guard request.httpMethod == "POST", request.url?.path == "/api/messages" else {
                    return (200, #"{"messages":[],"hasMore":false,"followUps":[]}"#)
                }
                let body = try #require(request.httpBody)
                let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let id = try #require(json?["clientMessageId"] as? String)
                sent.withLock { $0.append(id) }
                return (200, #"{"messageId":"server-id"}"#)
            }
            let store = AppStore(
                keychain: InMemoryCredentialStore(), userDefaults: defaults,
                cloudStore: cloud, httpTransport: http, stateCacheDirectory: root.appendingPathComponent("cache"),
                outboxDirectory: root.appendingPathComponent("outbox"), isNetworkSatisfied: { true },
                autoRestore: false, enableWebSocket: false, enableMessageDiskCache: false
            )
            let url = try #require(URL(string: server))
            store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: http)
            store.activateIdentity(serverURL: server, username: "alice")
            let account = try AccountIdentityKey(serverURL: server, userId: "alice")
            let disk = try LocalStore.open(account: account, rootDirectory: root.appendingPathComponent("accounts"))
            let session = AccountSession(
                state: .restoring, serverURL: server, username: "alice",
                transports: store.transports, store: store, localStore: disk
            )
            sessions.append(session)
            store.connectionState = .connected(demo: false)
            store.selectedWorkspaceJid = "web:ws"
            store.selectedSessionId = "s1"
            return session
        }

        func pending(_ id: String = "original", photo: Bool = false) -> PendingOutgoingMessage {
            PendingOutgoingMessage(
                id: id, sessionKey: key, content: "private",
                attachments: photo ? [OutgoingImageAttachment(id: "image", data: "QUFB")] : [],
                mode: .queue, timestamp: HCISO8601.plain.string(from: Date()), isSending: false
            )
        }

        func authenticate(_ session: AccountSession, id: String = "u1") async {
            session.store.reconcileAuthenticatedAccountUser(UserPublic(id: id, username: "alice"))
            await session.store.ownership.verification?.value
            session.markLive()
        }

        func expireWithSQLiteOnly() async throws -> AccountSession {
            let session = try open()
            await authenticate(session)
            try #require(session.ownershipState == .verified(userId: "u1"))
            try await session.activeEventRouter.commitOutboxUpsert(pending().asLocalOutboxEntry())
            let defaultsKey = session.store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey)
            let token = session.identityGeneration
            await session.closeAndWait(reason: .expired)
            #expect(token != session.identityGeneration)
            #expect(defaults.string(forKey: defaultsKey) == "u1")
            let next = try open()
            #expect(try await next.localStoreReader?.fetchAccountUserId() == "u1")
            #expect(try await next.localStoreReader?.pendingOutboxCount() == 1)
            #expect(try OwnedOutbox.header(in: next.store.outboxDirectory) == nil)
            return next
        }

        func cleanup() async {
            for session in sessions where !session.isClosed {
                await session.userChangeLocalStoreResetTask?.value
                await session.closeAndWait(reason: .switchAccount)
            }
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func run(_ body: @MainActor (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture()
        do { try await body(fixture) }
        catch {
            await fixture.cleanup()
            throw error
        }
        await fixture.cleanup()
    }

    @Test func sameOwnerRecoversSQLiteOnlyOnce() async throws {
        try await run { f in
            let next = try await f.expireWithSQLiteOnly()
            await f.authenticate(next)
            #expect(next.store.pendingOutgoing["original"]?.content == "private")
            await next.store.drainPendingOutbox()
            await next.store.drainPendingOutbox()
            #expect(f.sent.value == ["original"])
            await next.activeEventRouter.drainPendingWrites()
            #expect(try await next.localStoreReader?.pendingOutboxCount() == 0)
        }
    }

    @Test func recreatedUsernameCannotReplay() async throws {
        try await run { f in
            let next = try await f.expireWithSQLiteOnly()
            await f.authenticate(next, id: "u2")
            await next.userChangeLocalStoreResetTask?.value
            await next.store.drainPendingOutbox()
            #expect(next.store.pendingOutgoing.isEmpty)
            #expect(try await next.localStoreReader?.pendingOutboxCount() == 0)
            #expect(f.sent.value.isEmpty)
        }
    }

    @Test func offlineConnectedDoesNotAuthorizeDelivery() async throws {
        try await run { f in
            let next = try await f.expireWithSQLiteOnly()
            let store = next.store
            #expect(await next.hydrateStoreFromLocalStore())
            #expect(next.ownershipState == .unverifiedRestoring)
            #expect(store.pendingOutgoing.isEmpty)
            store.pendingOutgoing["original"] = f.pending()
            store.schedulePendingOutboxDrain()
            #expect(store.sharedData.outboxDrainTasks.isEmpty)
            await store.drainPendingOutbox()
            await store.retryPendingMessage("original")
            #expect(await store.sendCurrentDraft(overrideText: "new") == false)
            #expect(await store.enqueueOutgoing(f.pending("new")) == false)
            let coordinator = next.outboxCoordinator
            await coordinator.drainPendingOutbox()
            await coordinator.retryPendingMessage("original")
            #expect(await coordinator.retryOutboxHead(f.pending()) == false)
            #expect(await coordinator.sendCurrentDraft(overrideText: "direct") == false)
            #expect(await coordinator.enqueueOutgoing(f.pending("direct")) == false)
            #expect(await coordinator.deliverPendingMessage("original") == false)
            #expect(store.pendingOutgoing["original"]?.hasDispatched == false)
            #expect(f.sent.value.isEmpty)
        }
    }

    @Test func independentOwnersCannotEndorseEachOther() async throws {
        for source in ["sqlite", "manifest", "defaults"] {
            try await run { f in
                let next = try await f.expireWithSQLiteOnly()
                let store = next.store
                if source == "sqlite" { try await next.activeEventRouter.commitAccountUserId("other") }
                if source == "defaults" {
                    f.defaults.set("other", forKey: store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey))
                }
                let owner = source == "manifest" ? "other" : "u1"
                try #require(HCMessageOutboxStore.saveSync([f.pending("json")], in: store.outboxDirectory, ownerUserId: owner))
                await f.authenticate(next)
                await store.drainPendingOutbox()
                #expect(store.pendingOutgoing.isEmpty)
                #expect(f.sent.value.isEmpty)
                #expect(next.ownershipState == .mismatchQuarantined)
            }
        }
    }

    @Test func ownerlessManifestMovesWithItsAttachment() async throws {
        try await run { f in
            let session = try f.open()
            let directory = try #require(session.store.outboxDirectory)
            try #require(HCMessageOutboxStore.saveSync([f.pending(photo: true)], in: directory))
            let original = try Data(contentsOf: directory.appendingPathComponent("outbox.json"))
            await f.authenticate(session)
            await session.store.drainPendingOutbox()
            #expect(session.ownershipState == .mismatchQuarantined)
            #expect(f.sent.value.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            let siblings = try FileManager.default.contentsOfDirectory(
                at: directory.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )
            let moved = try #require(siblings.first { $0.lastPathComponent.contains(".quarantine-") })
            #expect(try Data(contentsOf: moved.appendingPathComponent("outbox.json")) == original)
            let entry = try #require(try HCMessageOutboxStore.load(in: moved).first)
            let photos = try HCMessageOutboxStore.loadAttachmentsSync(entry.persistedAttachmentRefs, in: moved)
            #expect(photos.first?.data == "QUFB")
        }
    }

    @Test func staleCloudDraftCannotReturnAfterRecreation() async throws {
        try await run { f in
            let first = try f.open()
            await f.authenticate(first)
            let key = first.store.draftKey(f.key)
            let deleted = first.store.draftKey("web:ws#agent:s2")
            first.store.draftDeletions[deleted] = Date().timeIntervalSince1970
            first.store.draftsBySessionKey[key] = SyncedDraft(text: "u1 only")
            first.store.syncWithCloudNow(showFeedback: false)
            let cloud = CloudSyncEngine(store: f.cloud)
            let old = try #require(cloud.loadRemoteSnapshot())
            #expect(old.drafts[key]?.text == "u1 only")
            #expect(old.draftOwnerUserIds?[key] == "u1")
            #expect(old.draftOwnerUserIds?[deleted] == "u1")
            await first.closeAndWait(reason: .expired)
            let next = try f.open()
            next.store.draftsBySessionKey[key] = nil
            next.store.draftDeletions[deleted] = nil
            next.store.syncWithCloudNow(showFeedback: false)
            #expect(next.store.draftsBySessionKey[key] == nil)
            #expect(next.store.draftDeletions[deleted] == nil)
            #expect(cloud.loadRemoteSnapshot()?.draftDeletions == old.draftDeletions)
            #expect(cloud.loadRemoteSnapshot()?.drafts == old.drafts)
            #expect(cloud.loadRemoteSnapshot()?.draftOwnerUserIds == old.draftOwnerUserIds)
            await f.authenticate(next)
            #expect(next.store.draftsBySessionKey[key]?.text == "u1 only")
            let late = try #require(next.store.ownedCloudDrafts(next.identityGeneration))
            await f.authenticate(next, id: "u2")
            #expect(late.save(old, store: next.store, now: Date().timeIntervalSince1970) == nil)
            cloud.saveSnapshot(old)
            next.store.syncWithCloudNow(showFeedback: false)
            #expect(next.ownershipState == .verified(userId: "u2"))
            #expect(next.store.draftsBySessionKey[key] == nil)
            #expect(next.store.draftDeletions[deleted] == nil)
            #expect(cloud.loadRemoteSnapshot()?.draftDeletions == old.draftDeletions)
            #expect(cloud.loadRemoteSnapshot()?.drafts == old.drafts)
            #expect(cloud.loadRemoteSnapshot()?.draftOwnerUserIds == old.draftOwnerUserIds)
            var legacy = old
            legacy.draftOwnerUserIds = nil
            cloud.saveSnapshot(legacy)
            next.store.syncWithCloudNow(showFeedback: false)
            #expect(next.store.draftsBySessionKey[key] == nil)
            #expect(next.store.draftDeletions[deleted] == nil)
            #expect(cloud.loadRemoteSnapshot()?.draftDeletions == old.draftDeletions)
            #expect(cloud.loadRemoteSnapshot()?.drafts == old.drafts)
        }
    }

    @Test func stagedAttachmentCannotCrossIdentity() async throws {
        try await run { f in
            let session = try f.open()
            await f.authenticate(session)
            try #require(session.store.maySubmitOutbox)
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            session.store.sharedData.stageOutboxAttachments = { id, photos, directory in
                let refs = try await HCMessageOutboxStore.stageAttachments(for: id, attachments: photos, in: directory)
                started.continuation.yield(())
                for await _ in release.stream { break }
                return refs
            }
            let send = Task {
                defer { started.continuation.finish() }
                return await session.store.enqueueOutgoing(f.pending(photo: true))
            }
            var arrivals = started.stream.makeAsyncIterator()
            let arrived: Void? = await arrivals.next()
            try #require(arrived != nil)
            let token = session.identityGeneration
            await f.authenticate(session, id: "u2")
            #expect(session.ownershipState == .verified(userId: "u2"))
            #expect(token != session.identityGeneration)
            release.continuation.finish()
            #expect(await send.value == false)
            #expect(session.store.pendingOutgoing.isEmpty)
            #expect(f.sent.value.isEmpty)
            #expect(try await session.localStoreReader?.pendingOutboxCount() == 0)
        }
    }
}
