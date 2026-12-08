import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawSession

@Suite("LocalStore Lifecycle, Retention, and Legacy HCStateCache Import")
struct LocalStoreLifecycleAndImportTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-localstore-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("401 expired preserves directory and outbox; re-login resumes sending cleanly")
    func expiredPreservesOutboxAcrossRelogin() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "alice")
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")

        let firstStore = try LocalStore.open(
            account: account,
            rootDirectory: root,
            now: t0,
            fileProtectionApplier: { _ in }
        )
        let pending = LocalOutboxEntry(
            clientMessageId: "outbox-401",
            sessionKey: key,
            content: "send after re-auth",
            mode: .queue,
            timestamp: "2026-12-08T10:00:00Z",
            createdAt: t0,
            attachmentRefs: [
                LocalOutboxAttachmentRef(
                    id: "att-1",
                    type: "image",
                    mimeType: "image/jpeg",
                    fileName: "photo.jpg",
                    fileKey: "att-file-1"
                ),
            ]
        )
        try await firstStore.writer.enqueueOutbox(pending)
        try await firstStore.writer.setReadAnchor("m-read-9", for: key, updatedAt: t0)

        let endOutcome = try await firstStore.end(.expired, now: t0.addingTimeInterval(60))
        #expect(endOutcome == .preservedDirectory)
        #expect(firstStore.isClosed)

        // Re-login to the same account and verify outbox + read anchor are intact.
        let reopened = try LocalStore.open(
            account: account,
            rootDirectory: root,
            now: t0.addingTimeInterval(120),
            fileProtectionApplier: { _ in }
        )
        defer { try? reopened.close() }

        let pendingAfterRelogin = try await reopened.reader.fetchOutbox(sessionKey: key)
        #expect(pendingAfterRelogin == [pending])
        #expect(try await reopened.reader.fetchReadAnchor(sessionKey: key)?.messageId == "m-read-9")

        // Simulate successful replay and acknowledgement.
        let confirmed = ChatMessage(
            id: "srv-msg-1",
            chatJid: key,
            sender: "alice",
            senderName: "Alice",
            content: pending.content,
            timestamp: pending.timestamp,
            isFromMe: true,
            clientMessageId: pending.clientMessageId,
            ingestSequence: 10
        )
        try await reopened.writer.commitEventBatch(
            LocalEventWriteBatch(
                messageBatches: [
                    LocalMessageUpsert(
                        sessionKey: key,
                        messages: [confirmed],
                        coveredRange: try LocalCoverageInterval(fromSeq: 10, toSeq: 10)
                    ),
                ],
                removedOutboxClientMessageIds: [pending.clientMessageId]
            )
        )
        #expect(try await reopened.reader.pendingOutboxCount() == 0)
        #expect(try await reopened.reader.fetchMessages(sessionKey: key).map(\.id) == ["srv-msg-1"])
    }

    @Test("Account switch A -> B -> A keeps A's sessions and messages offline visible and isolated")
    func accountSwitchRoundTripKeepsOfflineDataVisible() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let accountA = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "user-A")
        let accountB = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "user-B")
        let keyA = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "a-chat")
        let keyB = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "b-chat")

        // 1. Account A writes sessions and messages, then switches away.
        let storeA = try LocalStore.open(account: accountA, rootDirectory: root, now: t0, fileProtectionApplier: { _ in })
        try await storeA.writer.upsertSessions([
            LocalSessionRow(
                workspaceJid: "web:home",
                session: SessionInfo(id: "a-chat", name: "Alice Thread", createdAt: "2026-12-08T09:00:00Z"),
                updatedAt: t0
            ),
        ])
        try await storeA.writer.upsertMessagePage(
            sessionKey: keyA,
            messages: [
                ChatMessage(id: "a-m1", chatJid: keyA, sender: "user-A", senderName: "Alice", content: "Offline A", timestamp: "2026-12-08T09:01:00Z", isFromMe: true, ingestSequence: 1),
            ],
            coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 1)
        )
        #expect(try await storeA.end(.switchAccount, now: t0.addingTimeInterval(30)) == .preservedDirectory)

        // 2. Account B opens in an isolated database and writes its own session.
        let storeB = try LocalStore.open(account: accountB, rootDirectory: root, now: t0.addingTimeInterval(60), fileProtectionApplier: { _ in })
        #expect(try await storeB.reader.fetchSessions().isEmpty)
        try await storeB.writer.upsertSessions([
            LocalSessionRow(
                workspaceJid: "web:home",
                session: SessionInfo(id: "b-chat", name: "Bob Thread", createdAt: "2026-12-08T09:05:00Z"),
                updatedAt: t0.addingTimeInterval(60)
            ),
        ])
        #expect(try await storeB.end(.switchAccount, now: t0.addingTimeInterval(90)) == .preservedDirectory)

        // 3. Switching back to A renders A's sessions and recent messages immediately offline.
        let reopenedA = try LocalStore.open(account: accountA, rootDirectory: root, now: t0.addingTimeInterval(120), fileProtectionApplier: { _ in })
        defer { try? reopenedA.close() }

        let sessionsA = try await reopenedA.reader.fetchSessions()
        #expect(sessionsA.map(\.session.id) == ["a-chat"])
        let messagesA = try await reopenedA.reader.fetchMessages(sessionKey: keyA)
        #expect(messagesA.map(\.content) == ["Offline A"])
        #expect(try await reopenedA.reader.fetchMessages(sessionKey: keyB).isEmpty)
    }

    @Test("Sign-out blocks when outbox is non-empty unless forced, then deletes directory cleanly")
    func signOutProtectsPendingOutboxThenDeletesDirectory() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "signout-user")
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")
        let store = try LocalStore.open(account: account, rootDirectory: root, fileProtectionApplier: { _ in })

        try await store.writer.enqueueOutbox(
            LocalOutboxEntry(
                clientMessageId: "unsent-1",
                sessionKey: key,
                content: "still pending",
                timestamp: "2026-12-08T10:00:00Z"
            )
        )

        let blocked = try await store.end(.signOut(forceDiscardOutbox: false))
        #expect(blocked == .signOutBlockedByPendingOutbox(pendingCount: 1))
        #expect(!store.isClosed)
        if let dirURL = store.directoryURL {
            #expect(FileManager.default.fileExists(atPath: dirURL.path))
        } else {
            Issue.record("Expected on-disk directoryURL")
        }

        let deleted = try await store.end(.signOut(forceDiscardOutbox: true))
        #expect(deleted == .deletedDirectory)
        #expect(store.isClosed)
        if let dirURL = store.directoryURL {
            #expect(!FileManager.default.fileExists(atPath: dirURL.path))
        }
    }

    @Test("Retention policy keeps at most 3 recent accounts and prunes accounts older than 30 days")
    func retentionPrunesExcessAndExpiredAccountDirectories() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let day: TimeInterval = 24 * 60 * 60
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let accounts = try (1...4).map { idx in
            try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "user-\(idx)")
        }

        // Open and switch away from accounts 1, 2, 3, then open 4 -> account 1 is pruned (cap 3).
        for (idx, account) in accounts.prefix(3).enumerated() {
            let store = try LocalStore.open(
                account: account,
                rootDirectory: root,
                now: t0.addingTimeInterval(Double(idx) * day),
                fileProtectionApplier: { _ in }
            )
            _ = try await store.end(.switchAccount, now: t0.addingTimeInterval(Double(idx) * day))
        }

        let store4 = try LocalStore.open(
            account: accounts[3],
            rootDirectory: root,
            now: t0.addingTimeInterval(3 * day),
            fileProtectionApplier: { _ in }
        )
        let manager = try AccountDirectoryManager(rootDirectory: root, fileProtectionApplier: { _ in })
        let remainingAfterCap = Set(try manager.listAccountDirectoryNames())
        #expect(remainingAfterCap == Set([accounts[1].directoryName, accounts[2].directoryName, accounts[3].directoryName]))
        _ = try await store4.end(.switchAccount, now: t0.addingTimeInterval(3 * day))

        // Fast-forward 35 days and open account 4 again -> accounts 2 and 3 (34 and 33 days old) are pruned.
        let store4Later = try LocalStore.open(
            account: accounts[3],
            rootDirectory: root,
            now: t0.addingTimeInterval(35 * day),
            fileProtectionApplier: { _ in }
        )
        defer { try? store4Later.close() }

        let remainingAfterAge = try manager.listAccountDirectoryNames()
        #expect(remainingAfterAge == [accounts[3].directoryName])
    }

    @Test("Legacy HCStateCache importer imports once, filters ephemeral rows, preserves blobs, and falls back on corruption")
    func legacyImporterOneTimeAndCorruptFallback() async throws {
        let cacheDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "legacy-user")
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-legacy")
        let msgCacheKey = "session_messages_legacy_test"

        let legacySessions: [String: [SessionInfo]] = [
            "web:home": [
                SessionInfo(id: "s-legacy", name: "Imported Session", createdAt: "2026-12-01T10:00:00Z"),
            ],
        ]
        let legacyMessages: [ChatMessage] = [
            ChatMessage(id: "srv-1", chatJid: key, sender: "u", senderName: "U", content: "real", timestamp: "2026-12-01T10:01:00Z", isFromMe: true, ingestSequence: 1),
            ChatMessage(id: "pending-99", chatJid: key, sender: "u", senderName: "U", content: "ephemeral", timestamp: "2026-12-01T10:02:00Z", isFromMe: true),
            ChatMessage(id: "reply-12", chatJid: key, sender: "bot", senderName: "Bot", content: "streaming", timestamp: "2026-12-01T10:03:00Z", isFromMe: false),
        ]
        HCStateCache.saveSync("sessions_by_workspace", value: legacySessions, in: cacheDir)
        HCStateCache.saveSync(msgCacheKey, value: legacyMessages, in: cacheDir)

        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let first = await LocalStoreLegacyImporter.importOnceIfNeeded(
            into: store,
            cacheDirectory: cacheDir,
            messageCacheKeyForSession: { _ in msgCacheKey }
        )
        #expect(first == .imported(sessions: 1, messages: 1))
        #expect(try await store.reader.fetchSessions().map(\.session.id) == ["s-legacy"])
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["srv-1"])
        // Legacy blob remains on disk as rollback point.
        #expect(HCStateCache.load("sessions_by_workspace", as: [String: [SessionInfo]].self, in: cacheDir) != nil)

        // Second call is a no-op (.alreadyImported).
        let second = await LocalStoreLegacyImporter.importOnceIfNeeded(
            into: store,
            cacheDirectory: cacheDir,
            messageCacheKeyForSession: { _ in msgCacheKey }
        )
        #expect(second == .alreadyImported)

        // Corrupt blob fails cleanly and leaves import flag unset so caller can fall back.
        let corruptDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        try Data("{not valid json".utf8).write(
            to: corruptDir.appendingPathComponent("sessions_by_workspace.json")
        )
        let freshStore = try LocalStore.openInMemory(account: account)
        defer { try? freshStore.close() }

        let corruptOutcome = await LocalStoreLegacyImporter.importOnceIfNeeded(
            into: freshStore,
            cacheDirectory: corruptDir,
            messageCacheKeyForSession: { _ in msgCacheKey }
        )
        if case .failedFallbackToLegacyBlob = corruptOutcome {
            // expected
        } else {
            Issue.record("Expected failedFallbackToLegacyBlob, got \(corruptOutcome)")
        }
        #expect(try await !freshStore.reader.hasCompletedLegacyCacheImport())

        // Empty directory with no legacy cache returns .nothingToImport.
        let emptyDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let nothingOutcome = await LocalStoreLegacyImporter.importOnceIfNeeded(
            into: freshStore,
            cacheDirectory: emptyDir,
            messageCacheKeyForSession: { _ in msgCacheKey }
        )
        #expect(nothingOutcome == .nothingToImport)

        // Corrupt per-session message blob triggers fallback without marking imported.
        let corruptMsgDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: corruptMsgDir) }
        HCStateCache.saveSync("sessions_by_workspace", value: legacySessions, in: corruptMsgDir)
        try Data("not-an-array".utf8).write(
            to: corruptMsgDir.appendingPathComponent("\(msgCacheKey).json")
        )
        let corruptMsgOutcome = await LocalStoreLegacyImporter.importOnceIfNeeded(
            into: freshStore,
            cacheDirectory: corruptMsgDir,
            messageCacheKeyForSession: { _ in msgCacheKey }
        )
        if case .failedFallbackToLegacyBlob = corruptMsgOutcome {
            // expected
        } else {
            Issue.record("Expected failedFallbackToLegacyBlob for corrupt messages, got \(corruptMsgOutcome)")
        }
        #expect(try await !freshStore.reader.hasCompletedLegacyCacheImport())
    }

    @Test("Default file protection applier handles real files and propagates missing-path errors")
    func defaultFileProtectionApplierBehavior() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let existing = dir.appendingPathComponent("probe.sqlite")
        try Data("test".utf8).write(to: existing)
        try AccountDirectoryManager.defaultApplyFileProtection(to: existing)

        let missing = dir.appendingPathComponent("missing.sqlite")
        #expect(throws: Error.self) {
            try AccountDirectoryManager.defaultApplyFileProtection(to: missing)
        }
    }

    @Test("Empty-outbox sign-out deletes account directory immediately")
    func emptyOutboxSignOutDeletesImmediately() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "clean-signout")
        let store = try LocalStore.open(account: account, rootDirectory: root, fileProtectionApplier: { _ in })
        let dirURL = try #require(store.directoryURL)
        #expect(FileManager.default.fileExists(atPath: dirURL.path))

        let outcome = try await store.end(.signOut())
        #expect(outcome == .deletedDirectory)
        #expect(store.isClosed)
        #expect(!FileManager.default.fileExists(atPath: dirURL.path))
    }
}
