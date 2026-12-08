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
        // Close-first ordering: the writer is closed before the read-only outbox re-check, so no
        // concurrent enqueue can land between the count and directory deletion.
        #expect(store.isClosed)
        if let dirURL = store.directoryURL {
            #expect(FileManager.default.fileExists(atPath: dirURL.path))
        } else {
            Issue.record("Expected on-disk directoryURL")
        }

        // Further writes after the blocked transition must fail with storeClosed (no silent drop path).
        await #expect(throws: LocalStoreError.storeClosed) {
            try await store.writer.enqueueOutbox(
                LocalOutboxEntry(
                    clientMessageId: "race-after-close",
                    sessionKey: key,
                    content: "must not be persisted",
                    timestamp: "2026-12-08T10:01:00Z"
                )
            )
        }

        // The original pending row is still durably present in the preserved directory.
        let manager = try AccountDirectoryManager(rootDirectory: root, fileProtectionApplier: { _ in })
        #expect(try manager.pendingOutboxCount(for: account) == 1)

        let deleted = try await store.end(.signOut(forceDiscardOutbox: true))
        #expect(deleted == .deletedDirectory)
        #expect(store.isClosed)
        if let dirURL = store.directoryURL {
            #expect(!FileManager.default.fileExists(atPath: dirURL.path))
        }
    }

    @Test("openAsync runs migration and pruning off the MainActor thread")
    @MainActor
    func openAsyncRunsOffMainThread() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        final class ThreadRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var mainThreadCalls = 0
            func record() {
                lock.withLock { if Thread.isMainThread { mainThreadCalls += 1 } }
            }
            var ranOnMainThread: Bool {
                lock.withLock { mainThreadCalls > 0 }
            }
        }

        let recorder = ThreadRecorder()
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "async-open-user")

        // Seed an old empty account directory (40 days old) that pruning should remove on the
        // detached open path; the directory remover also records the calling thread.
        let oldAccount = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "old-async-user")
        let oldStore = try LocalStore.open(account: oldAccount, rootDirectory: root, fileProtectionApplier: { _ in })
        _ = try await oldStore.end(.switchAccount, now: Date(timeIntervalSince1970: 1_700_000_000))
        let oldMetaURL = root.appendingPathComponent(oldAccount.directoryName)
            .appendingPathComponent("directory-meta.json")
        try? FileManager.default.removeItem(at: oldMetaURL)
        let oldDir = root.appendingPathComponent(oldAccount.directoryName, isDirectory: true)
        let oldAttrs: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 1_696_000_000)]
        try? FileManager.default.setAttributes(oldAttrs, ofItemAtPath: oldDir.path)

        let store = try await LocalStore.openAsync(
            account: account,
            rootDirectory: root,
            now: Date(timeIntervalSince1970: 1_703_000_000),
            fileProtectionApplier: { _ in recorder.record() },
            directoryRemover: { url in recorder.record(); try FileManager.default.removeItem(at: url) }
        )
        defer { try? store.close() }

        #expect(!recorder.ranOnMainThread)
        #expect(try await store.reader.fetchSyncState().schemaVersion == LocalStoreMigrator.currentSchemaVersion)
        #expect(!FileManager.default.fileExists(atPath: oldDir.path))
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
        #expect(store4.lastPruneReport.prunedDirectoryNames == [accounts[0].directoryName])
        #expect(store4.lastPruneReport.skippedWithPendingOutbox.isEmpty)
        #expect(store4.lastPruneReport.failedRemovals.isEmpty)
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

        #expect(Set(store4Later.lastPruneReport.prunedDirectoryNames) == Set([accounts[1].directoryName, accounts[2].directoryName]))
        let remainingAfterAge = try manager.listAccountDirectoryNames()
        #expect(remainingAfterAge == [accounts[3].directoryName])
    }

    @Test("Retention pruning skips inactive accounts with pending outbox (both cap and 30-day age)")
    func retentionPreservesInactiveAccountsWithPendingOutbox() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let day: TimeInterval = 24 * 60 * 60
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let accounts = try (1...4).map { idx in
            try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "outbox-user-\(idx)")
        }

        // Account 1 has a pending outbox item; accounts 2 and 3 have empty outboxes.
        let store1 = try LocalStore.open(account: accounts[0], rootDirectory: root, now: t0, fileProtectionApplier: { _ in })
        let key1 = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")
        try await store1.writer.enqueueOutbox(
            LocalOutboxEntry(
                clientMessageId: "keep-me-1",
                sessionKey: key1,
                content: "never silently drop",
                timestamp: "2026-12-08T10:00:00Z",
                createdAt: t0
            )
        )
        _ = try await store1.end(.switchAccount, now: t0)

        for idx in 1...2 {
            let s = try LocalStore.open(
                account: accounts[idx],
                rootDirectory: root,
                now: t0.addingTimeInterval(Double(idx) * day),
                fileProtectionApplier: { _ in }
            )
            _ = try await s.end(.switchAccount, now: t0.addingTimeInterval(Double(idx) * day))
        }

        // Opening account 4 exceeds the 3-account cap: account 1 is oldest, but must be skipped (not deleted).
        let store4 = try LocalStore.open(
            account: accounts[3],
            rootDirectory: root,
            now: t0.addingTimeInterval(3 * day),
            fileProtectionApplier: { _ in }
        )
        #expect(store4.lastPruneReport.prunedDirectoryNames.isEmpty)
        #expect(store4.lastPruneReport.skippedWithPendingOutbox == [accounts[0].directoryName: 1])
        _ = try await store4.end(.switchAccount, now: t0.addingTimeInterval(3 * day))

        // Even after 40 days (> 30d age cap), account 1 is still preserved while empty accounts 2 and 3 are pruned.
        let store4ExpiredPass = try LocalStore.open(
            account: accounts[3],
            rootDirectory: root,
            now: t0.addingTimeInterval(40 * day),
            fileProtectionApplier: { _ in }
        )
        defer { try? store4ExpiredPass.close() }
        #expect(store4ExpiredPass.lastPruneReport.skippedWithPendingOutbox == [accounts[0].directoryName: 1])
        #expect(Set(store4ExpiredPass.lastPruneReport.prunedDirectoryNames) == Set([accounts[1].directoryName, accounts[2].directoryName]))

        // Reopening account 1 confirms its pending outbox is still intact.
        let reopened1 = try LocalStore.open(account: accounts[0], rootDirectory: root, now: t0.addingTimeInterval(40 * day), fileProtectionApplier: { _ in })
        defer { try? reopened1.close() }
        #expect(try await reopened1.reader.fetchOutbox().map(\.clientMessageId) == ["keep-me-1"])
    }

    @Test("Sign-out after end(.expired) still checks outbox read-only before deleting directory")
    func signOutAfterExpiredStillBlocksWhenOutboxIsNonEmpty() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "expired-then-signout")
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")
        let store = try LocalStore.open(account: account, rootDirectory: root, fileProtectionApplier: { _ in })
        try await store.writer.enqueueOutbox(
            LocalOutboxEntry(
                clientMessageId: "pending-after-401",
                sessionKey: key,
                content: "still unsent",
                timestamp: "2026-12-08T10:00:00Z"
            )
        )

        #expect(try await store.end(.expired) == .preservedDirectory)
        #expect(store.isClosed)

        // Calling signOut(forceDiscardOutbox: false) on the already-closed store must STILL block.
        let blocked = try await store.end(.signOut(forceDiscardOutbox: false))
        #expect(blocked == .signOutBlockedByPendingOutbox(pendingCount: 1))
        let dirURL = try #require(store.directoryURL)
        #expect(FileManager.default.fileExists(atPath: dirURL.path))

        // Explicit forceDiscardOutbox: true deletes the directory.
        let deleted = try await store.end(.signOut(forceDiscardOutbox: true))
        #expect(deleted == .deletedDirectory)
        #expect(!FileManager.default.fileExists(atPath: dirURL.path))
    }

    @Test("Prune removal failure on another account never fails LocalStore.open and reports diagnostic")
    func pruneFailureIsBestEffortAndDoesNotBreakOpen() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let day: TimeInterval = 24 * 60 * 60
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let oldAccount = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "locked-old")
        let activeAccount = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "active-new")

        let oldStore = try LocalStore.open(account: oldAccount, rootDirectory: root, now: t0, fileProtectionApplier: { _ in })
        _ = try await oldStore.end(.switchAccount, now: t0)

        struct SimulatedPermissionError: Error {}
        let activeStore = try LocalStore.open(
            account: activeAccount,
            rootDirectory: root,
            now: t0.addingTimeInterval(40 * day),
            fileProtectionApplier: { _ in },
            directoryRemover: { _ in throw SimulatedPermissionError() }
        )
        defer { try? activeStore.close() }

        #expect(activeStore.lastPruneReport.prunedDirectoryNames.isEmpty)
        #expect(activeStore.lastPruneReport.failedRemovals[oldAccount.directoryName] != nil)
        #expect(try await activeStore.reader.fetchSyncState().schemaVersion == LocalStoreMigrator.currentSchemaVersion)

        // Verify tie-breaking when two inactive accounts have identical lastAccessedAt timestamps.
        let tieRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tieRoot) }
        let tieAccounts = try (1...4).map { idx in
            try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "tie-\(idx)")
        }
        let sortedInactiveNames = tieAccounts.prefix(3).map(\.directoryName).sorted()
        for acct in tieAccounts.prefix(3) {
            let s = try LocalStore.open(account: acct, rootDirectory: tieRoot, now: t0, fileProtectionApplier: { _ in })
            _ = try await s.end(.switchAccount, now: t0)
        }
        let tieActive = try LocalStore.open(account: tieAccounts[3], rootDirectory: tieRoot, now: t0, fileProtectionApplier: { _ in })
        defer { try? tieActive.close() }
        // With equal timestamps, lexicographically largest inactive directory name is evicted first.
        #expect(tieActive.lastPruneReport.prunedDirectoryNames == [sortedInactiveNames[2]])

        // If protectDatabaseFiles throws during open, pool is closed and the error propagates cleanly.
        let failProtectRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: failProtectRoot) }
        let failAcct = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "fail-protect")
        #expect(throws: SimulatedPermissionError.self) {
            _ = try LocalStore.open(
                account: failAcct,
                rootDirectory: failProtectRoot,
                fileProtectionApplier: { url in
                    if url.lastPathComponent == AccountDirectoryManager.databaseFileName {
                        throw SimulatedPermissionError()
                    }
                }
            )
        }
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

    @Test("File protection error classification swallows only explicit unsupported errors and cacheFileURL sanitizes keys")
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

        // Explicit unsupported errors are treated as no-ops.
        #expect(AccountDirectoryManager.isUnsupportedFileProtectionError(
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.featureUnsupported.rawValue)
        ))
        #expect(AccountDirectoryManager.isUnsupportedFileProtectionError(
            NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.Code.ENOTSUP.rawValue))
        ))
        #expect(AccountDirectoryManager.isUnsupportedFileProtectionError(
            NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.Code.EOPNOTSUPP.rawValue))
        ))
        #expect(AccountDirectoryManager.isUnsupportedFileProtectionError(
            NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileWriteUnknown.rawValue,
                userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.Code.ENOTSUP.rawValue))]
            )
        ))

        // Real write/permission errors (including bare fileWriteUnknown without ENOTSUP) must propagate.
        #expect(!AccountDirectoryManager.isUnsupportedFileProtectionError(
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue)
        ))
        #expect(!AccountDirectoryManager.isUnsupportedFileProtectionError(
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteNoPermission.rawValue)
        ))
        #expect(!AccountDirectoryManager.isUnsupportedFileProtectionError(
            NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.Code.EACCES.rawValue))
        ))

        // Verify legacy cache key sanitization preserves letters, digits, '-' and '_', replacing other chars with '_'.
        let sanitized = LocalStoreLegacyImporter.cacheFileURL(forKey: "msg-09_a:b/c d", in: dir)
        #expect(sanitized.lastPathComponent == "msg-09_a_b_c_d.json")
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
