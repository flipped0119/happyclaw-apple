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

        func open(mountDisk: Bool = true) throws -> AccountSession {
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
            let disk: LocalStore?
            if mountDisk {
                disk = try LocalStore.open(account: account, rootDirectory: root.appendingPathComponent("accounts"))
            } else {
                disk = nil
            }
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

        func openUnmountedEnvironment(_ http: StubHTTPTransport) throws -> (AppEnvironment, AccountSession) {
            let env = AppEnvironment(
                keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud,
                httpTransport: http, stateCacheDirectory: root.appendingPathComponent("cache"),
                localStoreRootDirectory: root.appendingPathComponent("accounts"),
                outboxDirectory: root.appendingPathComponent("outbox"), isNetworkSatisfied: { true },
                autoRestore: false, enableWebSocket: false, registerAsActive: false, wireSystemServices: false
            )
            let (_, session) = env.replaceSession(
                reason: .switchAccount, state: .live, serverURL: server, username: "alice"
            )
            sessions.append(session)
            let store = session.store
            store.serverURLString = server
            store.activateIdentity(serverURL: server, username: "alice")
            store.apiClient = store.makeAPIClient(baseURL: try #require(URL(string: server)), sessionToken: "test")
            store.connectionState = .connected(demo: false)
            return (env, session)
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

    @Test func legacyCacheIsRebuiltWithoutLosingDrafts() async throws {
        try await run { f in
            let session = try f.open()
            let store = session.store
            let old = try #require(session.localStore)
            f.defaults.set("u1", forKey: store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey))
            let key = store.draftKey(f.key)
            store.draftsBySessionKey[key] = SyncedDraft(text: "keep")
            store.saveLocalDrafts()
            try await session.activeEventRouter.commitWorkspacesAndSessions(sessions: [
                LocalSessionRow(workspaceJid: "web:ws", session: SessionInfo(
                    id: "s1", name: "Old", status: "idle", createdAt: "2026-12-09T00:00:00Z"
                ))
            ])
            try await session.activeEventRouter.commitMessagesPage(sessionKey: f.key, messages: [
                ChatMessage(
                    id: "old", chatJid: f.key, sender: "bot", senderName: "Bot", content: "old",
                    timestamp: "2026-12-09T00:00:01Z", isFromMe: false, ingestSequence: 1
                )
            ])
            #expect(try await old.reader.fetchAccountUserId() == nil)
            #expect(try await old.reader.pendingOutboxCount() == 0)
            #expect(try await old.reader.hasAccountContents())
            await f.authenticate(session)
            let fresh = try #require(session.localStore)
            #expect(old.isClosed)
            #expect(fresh.databaseURL == old.databaseURL)
            #expect(try await fresh.reader.fetchSessions().isEmpty)
            #expect(try await fresh.reader.fetchMessages(sessionKey: f.key).isEmpty)
            #expect(try await fresh.reader.fetchAccountUserId() == "u1")
            #expect(session.ownershipState == .verified(userId: "u1"))
            #expect(store.draftsBySessionKey[key]?.text == "keep")
        }
    }

    @Test func unownedSQLiteQueueSurvivesQuarantine() async throws {
        for signOutDirectly in [false, true] {
            try await run { f in
                let session = try f.open()
                let old = try #require(session.localStore)
                let directory = try #require(old.directoryURL)
                try await session.activeEventRouter.commitOutboxUpsert(f.pending().asLocalOutboxEntry())
                #expect(try await old.reader.fetchAccountUserId() == nil)
                #expect(try await old.reader.pendingOutboxCount() == 1)
                if signOutDirectly {
                    await session.store.signOut()
                } else {
                    await f.authenticate(session)
                    await session.store.drainPendingOutbox()
                    #expect(session.ownershipState == .mismatchQuarantined)
                    #expect(session.store.pendingOutgoing.isEmpty)
                    #expect(try await session.localStoreReader?.pendingOutboxCount() == 0)
                }
                #expect(f.sent.value.isEmpty)
                #expect(old.isClosed)
                let files = FileManager.default
                let siblings = try files.contentsOfDirectory(
                    at: directory.deletingLastPathComponent(), includingPropertiesForKeys: nil
                )
                let quarantine = try #require(siblings.first {
                    $0.lastPathComponent.hasPrefix(directory.lastPathComponent + ".quarantine-")
                })
                let recovery = f.root.appendingPathComponent("recovery")
                try files.createDirectory(at: recovery, withIntermediateDirectories: true)
                try files.copyItem(at: quarantine, to: recovery.appendingPathComponent(old.account.directoryName))
                let copy = try LocalStore.open(account: old.account, rootDirectory: recovery)
                defer { try? copy.close() }
                #expect(try await copy.reader.fetchAccountUserId() == nil)
                #expect(try await copy.reader.fetchOutbox().map(\.clientMessageId) == ["original"])
            }
        }
    }

    @Test func localDraftOwnershipSurvivesExplicitSignOut() async throws {
        for id in ["u1", "u2"] {
            try await run { f in
                let first = try f.open()
                await f.authenticate(first)
                let store = first.store
                let last = store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey)
                let key = store.draftKey(f.key)
                let deleted = store.draftKey("web:ws#agent:s2")
                store.draftsBySessionKey[key] = SyncedDraft(text: "private")
                store.draftDeletions[deleted] = Date().timeIntervalSince1970
                store.saveLocalDrafts()
                await store.signOut()
                #expect(f.defaults.string(forKey: last) == nil)
                let owners = f.defaults.dictionary(forKey: "happyclaw.draft_owners.v1")
                #expect(owners?[key] as? String == "u1")
                #expect(owners?[deleted] as? String == "u1")
                let next = try f.open()
                await f.authenticate(next, id: id)
                #expect(next.ownershipState == .verified(userId: id))
                next.store.syncWithCloudNow(showFeedback: false)
                let remote = try #require(CloudSyncEngine(store: f.cloud).loadRemoteSnapshot())
                if id == "u1" {
                    #expect(next.store.draftsBySessionKey[key]?.text == "private")
                    #expect(next.store.draftDeletions[deleted] != nil)
                    #expect(remote.draftOwnerUserIds?[key] == "u1")
                } else {
                    #expect(next.store.draftsBySessionKey[key] == nil)
                    #expect(next.store.draftDeletions[deleted] == nil)
                    #expect(remote.draftOwnerUserIds?[key] != "u2")
                    #expect(remote.draftOwnerUserIds?[deleted] != "u2")
                }
            }
        }
    }

    @Test func freshDeviceCannotClaimUnknownCloudDrafts() async throws {
        try await run { f in
            let session = try f.open()
            let store = session.store
            let scoped = store.draftKey(f.key)
            let legacy = "web:ws#agent:legacy"
            let collision = "web:ws#agent:collision"
            let target = store.draftKey(collision)
            let deleted = store.draftKey("web:ws#agent:deleted")
            let cloud = CloudSyncEngine(store: f.cloud)
            cloud.saveSnapshot(CloudSyncSnapshot(
                drafts: [
                    scoped: SyncedDraft(text: "unknown"), legacy: SyncedDraft(text: "legacy"),
                    collision: SyncedDraft(text: "owned source"), target: SyncedDraft(text: "foreign target")
                ],
                draftDeletions: [deleted: Date().timeIntervalSince1970],
                draftOwnerUserIds: [collision: "u2", target: "u1", deleted: ""]
            ))
            let original = try #require(cloud.loadRemoteSnapshot())
            await f.authenticate(session, id: "u2")
            #expect(session.ownershipState == .verified(userId: "u2"))
            store.syncWithCloudNow(showFeedback: false)
            #expect(store.draftsBySessionKey.isEmpty)
            #expect(store.draftDeletions.isEmpty)
            let saved = try #require(cloud.loadRemoteSnapshot())
            #expect(saved.drafts == original.drafts)
            #expect(saved.draftDeletions == original.draftDeletions)
            #expect(saved.draftOwnerUserIds == original.draftOwnerUserIds)
        }
    }

    @Test func failedDiskOpenBlocksMatchingManifest() async throws {
        try await run { f in
            let session = try f.open(mountDisk: false)
            let store = session.store
            f.defaults.set("u1", forKey: store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey))
            try #require(HCMessageOutboxStore.saveSync([f.pending()], in: store.outboxDirectory, ownerUserId: "u1"))
            let blocked = f.root.appendingPathComponent("blocked")
            try Data([1]).write(to: blocked)
            await session.mountLocalStoreIfNeeded(rootDirectory: blocked, cacheDirectory: nil, allowDiskOpen: true)
            try #require(session.localStoreMountFailed)
            #expect(session.localStoreReader == nil)
            await f.authenticate(session)
            await store.drainPendingOutbox()
            #expect(session.ownershipState == .mismatchQuarantined)
            #expect(store.chatError != nil)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(f.sent.value.isEmpty)
        }
    }

    @Test func existingUnmountedDiskBlocksFastVerification() async throws {
        try await run { f in
            let previous = try await f.expireWithSQLiteOnly()
            await previous.closeAndWait(reason: .switchAccount)
            let http = StubHTTPTransport()
            http.statusBodyHandler = { [sent = f.sent] request in
                if request.url?.path == "/api/messages", request.httpMethod == "POST" {
                    sent.withLock { $0.append("unexpected") }
                }
                return (200, "{}")
            }
            let (env, session) = try f.openUnmountedEnvironment(http)
            let store = session.store
            try #require(!session.localStoreMountFailed)
            try #require(HCMessageOutboxStore.saveSync([f.pending()], in: store.outboxDirectory, ownerUserId: "u1"))
            await f.authenticate(session)
            await store.drainPendingOutbox()
            #expect(env.currentSession === session)
            #expect(session.ownershipState == .mismatchQuarantined)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(f.sent.value.isEmpty)
        }
    }

    @Test func sceneSubmissionCannotCrossSuspendedSessionCreation() async throws {
        try await run { f in
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let http = StubHTTPTransport()
            http.statusBodyHandler = { [sent = f.sent] request in
                if request.httpMethod == "POST", request.url?.path.hasSuffix("/sessions") == true {
                    started.continuation.yield(())
                    for await _ in release.stream { break }
                    return (200, #"{"session":{"id":"new","name":"New","status":"idle","created_at":"2026-12-09T00:00:00Z"}}"#)
                }
                if request.httpMethod == "POST", request.url?.path.hasSuffix("/messages") == true {
                    sent.withLock { $0.append("unexpected") }
                }
                return (200, "{}")
            }
            let (env, session) = try f.openUnmountedEnvironment(http)
            let store = session.store
            await f.authenticate(session)
            store.workspaces = [WorkspaceGroup(jid: "web:empty", name: "Empty", folder: "empty")]
            let scene = env.makeSceneSession()
            scene.selectedWorkspaceJid = "web:empty"
            scene.selectedSessionId = nil
            scene.composerText = "private"
            let send = Task {
                defer { started.continuation.finish() }
                return await scene.sendCurrentDraft()
            }
            var arrivals = started.stream.makeAsyncIterator()
            let arrived: Void? = await arrivals.next()
            try #require(arrived != nil)
            await f.authenticate(session, id: "u2")
            #expect(session.ownershipState == .verified(userId: "u2"))
            #expect(store.taskScope.isActive)
            release.continuation.finish()
            #expect(await send.value == false)
            #expect(f.sent.value.isEmpty)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(store.draftsBySessionKey.isEmpty)
            #expect(scene.composerText.isEmpty)
            #expect(store.sessionsByWorkspace["web:empty"] == nil)
        }
    }

    @Test func conflictingSQLiteOutboxIsQuarantinedNotDeleted() async throws {
        try await run { f in
            let next = try await f.expireWithSQLiteOnly()
            let old = try #require(next.localStore)
            let directory = try #require(old.directoryURL)
            try await next.activeEventRouter.commitAccountUserId("other")
            try #require(HCMessageOutboxStore.saveSync([f.pending("json")], in: next.store.outboxDirectory, ownerUserId: "u1"))
            await f.authenticate(next)
            await next.userChangeLocalStoreResetTask?.value
            #expect(next.ownershipState == .mismatchQuarantined)
            #expect(f.sent.value.isEmpty)
            let files = FileManager.default
            let siblings = try files.contentsOfDirectory(
                at: directory.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )
            let quarantine = try #require(siblings.first {
                $0.lastPathComponent.hasPrefix(directory.lastPathComponent + ".quarantine-")
            })
            let recovery = f.root.appendingPathComponent("conflict-recovery")
            try files.createDirectory(at: recovery, withIntermediateDirectories: true)
            try files.copyItem(at: quarantine, to: recovery.appendingPathComponent(old.account.directoryName))
            let copy = try LocalStore.open(account: old.account, rootDirectory: recovery)
            defer { try? copy.close() }
            #expect(try await copy.reader.fetchAccountUserId() == "other")
            #expect(try await copy.reader.fetchOutbox().map(\.clientMessageId) == ["original"])
        }
    }

    @Test func unverifiedSignOutProtectsPreUpgradeLocalDraftFromRecreatedAccount() async throws {
        for storedLastUserId: String? in ["u1", nil] {
            try await run { f in
                let restoring = try f.open()
                let store = restoring.store
                let key = store.draftKey(f.key)
                if let storedLastUserId {
                    f.defaults.set(storedLastUserId, forKey: store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey))
                }
                let encoded = try JSONEncoder().encode([key: SyncedDraft(text: "pre-upgrade secret")])
                f.defaults.set(encoded, forKey: AppStore.localDraftsDefaultsKey)
                store.draftsBySessionKey = AppStore.loadLocalDrafts(from: f.defaults)
                #expect(restoring.ownershipState == .unverifiedRestoring)
                #expect((f.defaults.dictionary(forKey: "happyclaw.draft_owners.v1") ?? [:]).isEmpty)

                await store.signOut()

                let recreated = try f.open()
                await f.authenticate(recreated, id: "u2")
                #expect(recreated.ownershipState == .verified(userId: "u2"))
                #expect(recreated.store.draftsBySessionKey[key] == nil)
                let remote = CloudSyncEngine(store: f.cloud).loadRemoteSnapshot()
                #expect(remote?.drafts[key] == nil)
                #expect(remote?.draftOwnerUserIds?[key] == nil)
            }
        }
    }

    @Test func unverifiedSignOutPreservesSQLiteOnlyOutboxAttachments() async throws {
        try await run { f in
            let session = try f.open()
            let old = try #require(session.localStore)
            let sqliteDir = try #require(old.directoryURL)
            let outboxDir = try #require(session.store.outboxDirectory)
            let photo = OutgoingImageAttachment(id: "image", data: "QUFB")
            let refs = try await HCMessageOutboxStore.stageAttachments(for: "original", attachments: [photo], in: outboxDir)
            var message = f.pending(photo: true)
            message.persistedAttachmentRefs = refs
            try await session.activeEventRouter.commitOutboxUpsert(message.asLocalOutboxEntry())
            #expect(try OwnedOutbox.header(in: outboxDir) == nil)
            #expect(session.ownershipState == .unverifiedRestoring)

            await session.store.signOut()

            let files = FileManager.default
            let sqliteSiblings = try files.contentsOfDirectory(
                at: sqliteDir.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )
            #expect(sqliteSiblings.contains { $0.lastPathComponent.hasPrefix(sqliteDir.lastPathComponent + ".quarantine-") })
            let outboxSiblings = try files.contentsOfDirectory(
                at: outboxDir.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )
            let quarantinedOutbox = try #require(outboxSiblings.first {
                $0.lastPathComponent.hasPrefix(outboxDir.lastPathComponent + ".quarantine-")
            })
            let loaded = try HCMessageOutboxStore.loadAttachmentsSync(refs, in: quarantinedOutbox)
            #expect(loaded.first?.data == "QUFB")
        }
    }

    #if DEBUG
    @Test func persistedPreMountQuarantineSurvivesCrashBeforeConflictWipe() async throws {
        try await run { f in
            let first = try await f.expireWithSQLiteOnly()
            let old = try #require(first.localStore)
            let sqliteDir = try #require(old.directoryURL)
            try await first.activeEventRouter.commitAccountUserId("other")
            try #require(HCMessageOutboxStore.saveSync([f.pending("json")], in: first.store.outboxDirectory, ownerUserId: "u1"))

            // Simulate a failure/crash before the conflicting SQLite directory can be retired.
            first.localStoreWipeOverride = { _ in throw CocoaError(.fileWriteNoPermission) }
            await f.authenticate(first)
            await first.userChangeLocalStoreResetTask?.value
            #expect(first.ownershipState == .mismatchQuarantined)
            #expect(first.store.hasPersistedPendingLocalStoreDiskWipe())
            #expect(first.store.hasPersistedPendingLocalStoreQuarantine())
            await first.closeAndWait(reason: .expired)

            // Cold relaunch starts with fresh in-memory flags (pendingPreMountQuarantineOutbox == false).
            let relaunched = try f.open(mountDisk: false)
            #expect(!relaunched.pendingPreMountQuarantineOutbox)
            #expect(relaunched.hasPendingLocalStoreDiskWipe)
            #expect(relaunched.shouldQuarantinePendingLocalStoreOutbox)

            await relaunched.mountLocalStoreIfNeeded(
                rootDirectory: f.root.appendingPathComponent("accounts"),
                cacheDirectory: nil,
                allowDiskOpen: true
            )
            #expect(relaunched.quarantinedLegacyOutbox)
            #expect(!relaunched.store.hasPersistedPendingLocalStoreDiskWipe())
            #expect(!relaunched.store.hasPersistedPendingLocalStoreQuarantine())

            let files = FileManager.default
            let siblings = try files.contentsOfDirectory(
                at: sqliteDir.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )
            let quarantine = try #require(siblings.first {
                $0.lastPathComponent.hasPrefix(sqliteDir.lastPathComponent + ".quarantine-")
            })
            let recovery = f.root.appendingPathComponent("premount-quarantine-recovery")
            try files.createDirectory(at: recovery, withIntermediateDirectories: true)
            try files.copyItem(at: quarantine, to: recovery.appendingPathComponent(old.account.directoryName))
            let copy = try LocalStore.open(account: old.account, rootDirectory: recovery)
            defer { try? copy.close() }
            #expect(try await copy.reader.fetchAccountUserId() == "other")
            #expect(try await copy.reader.fetchOutbox().map(\.clientMessageId) == ["original"])

            await f.authenticate(relaunched)
            #expect(relaunched.ownershipState == .mismatchQuarantined)
            #expect(f.sent.value.isEmpty)
        }
    }
    #endif

    @Test func legacyExplicitSignOutUnownedDraftIsIsolatedNotClaimed() async throws {
        for loginId in ["u2", "u1"] {
            try await run { f in
                let namespace = AppStore.namespace(serverURL: f.server, username: "alice")
                let key = "\(namespace)::\(f.key)"
                let deleted = "\(namespace)::web:ws#agent:s2"
                let encoded = try JSONEncoder().encode([key: SyncedDraft(text: "pre-upgrade signed-out secret")])
                f.defaults.set(encoded, forKey: AppStore.localDraftsDefaultsKey)
                f.defaults.set([deleted: Date().timeIntervalSince1970], forKey: PersistenceDefaultsKeys.draftDeletions)

                // No lastUserIdDefaultsKey, no draft_owners, no sqlite owner, no outbox owner.
                let session = try f.open()
                #expect(session.ownershipState == .unverifiedRestoring)
                #expect(session.store.draftsBySessionKey[key]?.text == "pre-upgrade signed-out secret")
                #expect((f.defaults.dictionary(forKey: "happyclaw.draft_owners.v1") ?? [:]).isEmpty)

                await f.authenticate(session, id: loginId)
                #expect(session.ownershipState == .verified(userId: loginId))
                #expect(session.store.draftsBySessionKey[key] == nil)
                #expect(session.store.draftDeletions[deleted] == nil)
                #expect(AppStore.loadLocalDrafts(from: f.defaults)[key] == nil)
                #expect((f.defaults.dictionary(forKey: "happyclaw.draft_owners.v1")?[key]) == nil)

                session.store.syncWithCloudNow(showFeedback: false)
                let remote = CloudSyncEngine(store: f.cloud).loadRemoteSnapshot()
                #expect(remote?.drafts[key] == nil)
                #expect(remote?.draftDeletions?[deleted] == nil)
                #expect(remote?.draftOwnerUserIds?[key] == nil)
                #expect(remote?.draftOwnerUserIds?[deleted] == nil)
            }
        }
    }

    @Test func mixedJSONAndSQLiteOutboxPreservesSQLiteOnlyAttachments() async throws {
        for expiredJSON in [false, true] {
            try await run { f in
                let first = try f.open()
                await f.authenticate(first)
                try #require(first.ownershipState == .verified(userId: "u1"))
                let outboxDir = try #require(first.store.outboxDirectory)
                let photo = OutgoingImageAttachment(id: "sqlite-img", data: "QUFB")
                let refs = try await HCMessageOutboxStore.stageAttachments(for: "sqlite-only", attachments: [photo], in: outboxDir)
                var sqliteMsg = f.pending("sqlite-only", photo: true)
                sqliteMsg.persistedAttachmentRefs = refs
                try await first.activeEventRouter.commitOutboxUpsert(sqliteMsg.asLocalOutboxEntry())
                HCMessageOutboxStore.releaseStagedAttachments(refs, in: outboxDir)

                let jsonCreatedAt = expiredJSON
                    ? Date().addingTimeInterval(-(HCMessageOutboxStore.retentionTTL + 60))
                    : Date()
                let jsonMsg = PendingOutgoingMessage(
                    id: "json-only", sessionKey: f.key, content: "json text",
                    attachments: [], mode: .queue,
                    timestamp: HCISO8601.plain.string(from: jsonCreatedAt),
                    createdAt: jsonCreatedAt, isSending: false
                )
                try #require(HCMessageOutboxStore.saveSync([jsonMsg], in: outboxDir, ownerUserId: "u1"))
                // Re-stage sqlite attachment if saveSync pruned it before restart simulation.
                let restoredRefs = try await HCMessageOutboxStore.stageAttachments(for: "sqlite-only", attachments: [photo], in: outboxDir)
                HCMessageOutboxStore.releaseStagedAttachments(restoredRefs, in: outboxDir)
                #expect(restoredRefs == refs)

                await first.closeAndWait(reason: .expired)

                let next = try f.open()
                await f.authenticate(next)
                #expect(next.ownershipState == .verified(userId: "u1"))
                #expect(next.store.pendingOutgoing["sqlite-only"] != nil)
                let loaded = try HCMessageOutboxStore.loadAttachmentsSync(refs, in: outboxDir)
                #expect(loaded.first?.data == "QUFB")
                await next.store.drainPendingOutbox()
                #expect(f.sent.value.contains("sqlite-only"))
            }
        }
    }

    @Test func unsupportedOrCorruptManifestQuarantinesWholeDirectoryProtectingAttachments() async throws {
        for payload in [#"{"version":99,"items":[]}"#, "{corrupt-json"] {
            // 1. Present before auth -> reconcileSources quarantines whole directory intact.
            try await run { f in
                let session = try f.open()
                let outboxDir = try #require(session.store.outboxDirectory)
                let attachmentsDir = outboxDir.appendingPathComponent("attachments", isDirectory: true)
                try FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
                try Data("ZnV0dXJl".utf8).write(to: attachmentsDir.appendingPathComponent("future_att.b64"))
                try Data(payload.utf8).write(to: outboxDir.appendingPathComponent("outbox.json"))

                await f.authenticate(session)
                #expect(session.ownershipState == .mismatchQuarantined)
                #expect(f.sent.value.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: outboxDir.path))
                let siblings = try FileManager.default.contentsOfDirectory(
                    at: outboxDir.deletingLastPathComponent(), includingPropertiesForKeys: nil
                )
                let quarantine = try #require(siblings.first {
                    $0.lastPathComponent.hasPrefix(outboxDir.lastPathComponent + ".quarantine-")
                })
                #expect(try String(contentsOf: quarantine.appendingPathComponent("outbox.json"), encoding: .utf8) == payload)
                #expect(try String(contentsOf: quarantine.appendingPathComponent("attachments/future_att.b64"), encoding: .utf8) == "ZnV0dXJl")
            }

            // 2. Present when loadPersistedOutbox runs post-verify -> whole directory quarantined so subsequent writeManifestSync never wipes attachments/.
            try await run { f in
                let session = try f.open()
                await f.authenticate(session)
                try #require(session.ownershipState == .verified(userId: "u1"))
                let outboxDir = try #require(session.store.outboxDirectory)
                let attachmentsDir = outboxDir.appendingPathComponent("attachments", isDirectory: true)
                try FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
                try Data("ZnV0dXJl".utf8).write(to: attachmentsDir.appendingPathComponent("future_att.b64"))
                try Data(payload.utf8).write(to: outboxDir.appendingPathComponent("outbox.json"))

                session.store.loadPersistedOutbox()
                #expect(!session.store.hasUnrecoverableOutboxError)
                #expect(session.store.pendingOutgoing.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: outboxDir.path))

                // Subsequent send calls writeManifestSync (both non-empty and empty on ACK).
                #expect(await session.store.sendCurrentDraft(overrideText: "fresh message"))
                let siblings = try FileManager.default.contentsOfDirectory(
                    at: outboxDir.deletingLastPathComponent(), includingPropertiesForKeys: nil
                )
                let quarantine = try #require(siblings.first {
                    $0.lastPathComponent.hasPrefix(outboxDir.lastPathComponent + ".quarantine-")
                })
                #expect(try String(contentsOf: quarantine.appendingPathComponent("outbox.json"), encoding: .utf8) == payload)
                #expect(try String(contentsOf: quarantine.appendingPathComponent("attachments/future_att.b64"), encoding: .utf8) == "ZnV0dXJl")
            }
        }
    }
}
