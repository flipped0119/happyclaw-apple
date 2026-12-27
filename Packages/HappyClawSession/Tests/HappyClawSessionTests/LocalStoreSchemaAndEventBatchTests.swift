import Foundation
import GRDB
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawSession

private final class ProtectedPathsRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPaths: [String] = []

    func record(_ url: URL) {
        lock.withLock { recordedPaths.append(url.path) }
    }

    var paths: [String] {
        lock.withLock { recordedPaths }
    }
}

private func currentThreadIsMain() -> Bool {
    Thread.isMainThread
}

@Suite("LocalStore Schema, Queries, Coverage, and EventBatch")
struct LocalStoreSchemaAndEventBatchTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-localstore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMessage(
        id: String,
        sessionKey: String,
        seq: Int? = nil,
        content: String = "hello",
        timestamp: String = "2026-12-08T10:00:00Z"
    ) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: sessionKey,
            sender: "user-1",
            senderName: "Alice",
            content: content,
            timestamp: timestamp,
            isFromMe: true,
            ingestSequence: seq
        )
    }

    @Test("AccountIdentityKey normalizes server URL via ServerURLPolicy and hashes to 16 hex chars")
    func accountIdentityKeyNormalizationAndHashing() throws {
        let canonical = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "u_42")
        let noisy = try AccountIdentityKey(serverURL: "  HTTPS://Claw.Example.COM///  ", userId: " u_42 ")
        let withUserinfo = try AccountIdentityKey(serverURL: "https://alice:secret@claw.example.com/", userId: "u_42")

        #expect(canonical == noisy)
        #expect(canonical == withUserinfo)
        #expect(canonical.normalizedServerURL == "https://claw.example.com")
        #expect(canonical.userId == "u_42")
        #expect(canonical.directoryName.count == 16)
        #expect(canonical.directoryName.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })
        #expect(!canonical.directoryName.contains("example"))
        #expect(!canonical.directoryName.contains("u_42"))

        // Delimiter prevents concatenation collision between serverURL and userId.
        let left = try AccountIdentityKey(serverURL: "https://a.example", userId: "bc")
        let right = try AccountIdentityKey(serverURL: "https://a.example/b", userId: "c")
        #expect(left.directoryName != right.directoryName)

        #expect(throws: LocalStoreError.self) {
            _ = try AccountIdentityKey(serverURL: "   ", userId: "u_42")
        }
        #expect(throws: LocalStoreError.self) {
            _ = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "  ")
        }
    }

    @Test("On-disk open creates Application Support path, applies file protection, and migrates all 6 tables")
    func onDiskOpenMigratesSchemaAndAppliesProtection() async throws {
        let defaultRoot = try AccountDirectoryManager.defaultAccountsRootURL()
        #expect(defaultRoot.path.contains("Application Support"))
        #expect(!defaultRoot.path.contains("Group Containers"))

        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "user-a")
        let recorder = ProtectedPathsRecorder()
        let store = try LocalStore.open(
            account: account,
            rootDirectory: tempRoot,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            fileProtectionApplier: { url in recorder.record(url) }
        )
        defer { try? store.close() }

        #expect(store.directoryURL?.lastPathComponent == account.directoryName)
        #expect(store.databaseURL?.lastPathComponent == "state.sqlite")
        #expect(recorder.paths.contains { $0 == store.directoryURL?.path })
        #expect(recorder.paths.contains { $0 == store.databaseURL?.path })

        let tables: [String] = try await store.reader.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations' ORDER BY name"
            )
        }
        #expect(tables == ["coverage", "messages", "meta", "outbox", "read_anchors", "sessions"])

        let sync = try await store.reader.fetchSyncState()
        #expect(sync.schemaVersion == LocalStoreMigrator.currentSchemaVersion)
        #expect(sync.cursor == nil)
        #expect(sync.streamId == nil)
        #expect(sync.lastSelectedSessionKey == nil)
    }

    @Test("Sessions ordering matches HappyClawKit.SessionOrdering across conversations, pins, and spawns")
    func sessionsOrderMatchesSessionOrdering() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "u1")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        // Adversarial case from Opus review: a PINNED OLD spawn must NOT jump ahead of an
        // UNPINNED NEW spawn, because SessionOrdering ignores pinnedAt for `kind == "spawn"`.
        let sessions = [
            SessionInfo(id: "spawn-pinned-old", name: "Pinned Old Spawn", kind: "spawn", createdAt: "2026-12-01T08:00:00Z", pinnedAt: "2026-12-08T11:05:00Z"),
            SessionInfo(id: "spawn-unpinned-new", name: "New Unpinned Spawn", kind: "spawn", createdAt: "2026-12-08T11:00:00Z"),
            SessionInfo(id: "spawn-old", name: "Spawn Old", kind: "spawn", createdAt: "2026-12-08T08:00:00Z"),
            SessionInfo(id: "conv-unpinned-new", name: "New", kind: "conversation", createdAt: "2026-12-08T09:00:00Z", lastActiveAt: "2026-12-08T12:00:00Z"),
            SessionInfo(id: "conv-pinned", name: "Pinned", kind: "conversation", createdAt: "2026-12-08T07:00:00Z", lastActiveAt: "2026-12-08T07:30:00Z", pinnedAt: "2026-12-08T07:35:00Z"),
            SessionInfo(id: "spawn-new-pinned", name: "Spawn New Pinned", kind: "spawn", createdAt: "2026-12-08T11:00:00Z", pinnedAt: "2026-12-08T11:05:00Z"),
            SessionInfo(id: "conv-unpinned-old", name: "Old", kind: "conversation", createdAt: "2026-12-08T06:00:00Z"),
        ]
        let rows = sessions.map { LocalSessionRow(workspaceJid: "web:home", session: $0) }
        try await store.writer.upsertSessions(rows, replaceWorkspaceJid: "web:home")

        let fetched = try await store.reader.fetchSessions(workspaceJid: "web:home")
        let expectedIds = SessionOrdering.sort(sessions).map(\.id)
        #expect(fetched.map(\.session.id) == expectedIds)
        // Explicit order: pinned conversation first; then conversations by activity; then spawns
        // by createdAt DESC with pins ignored (newest spawn first, regardless of its pinnedAt);
        // the two 11:00 spawns tie on time and break by session id ascending.
        #expect(fetched.map(\.session.id) == [
            "conv-pinned",
            "conv-unpinned-new",
            "conv-unpinned-old",
            "spawn-new-pinned",
            "spawn-unpinned-new",
            "spawn-old",
            "spawn-pinned-old",
        ])
        // The stored is_pinned flag must be 0 for every spawn row (the divergence source).
        let spawnPinnedFlags: [Int] = try await store.reader.read { db in
            try Int.fetchAll(db, sql: "SELECT is_pinned FROM sessions WHERE is_spawn = 1 ORDER BY session_id")
        }
        #expect(spawnPinnedFlags == [0, 0, 0, 0])
    }

    @Test("Session SQL order agrees with SessionOrdering for a deterministic shuffled property set")
    func sessionOrderPropertyMatchesSessionOrdering() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "property")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        // Deterministic LCG so the property test is reproducible without randomness frameworks.
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextRandom() -> UInt64 {
            seed = (seed &* 6_364_136_223_846_793_005) &+ 1_442_695_040_888_963_407
            return seed &>> 33
        }

        var sessions: [SessionInfo] = []
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<36 {
            let isSpawn = index % 3 == 0
            let ageSeconds = Double(nextRandom() % (60 * 60 * 24 * 60))
            let created = base.addingTimeInterval(-ageSeconds)
            let createdString = ISO8601DateFormatter().string(from: created)
            let pinned = nextRandom() % 2 == 0
            let pinnedAt = pinned
                ? ISO8601DateFormatter().string(from: created.addingTimeInterval(60))
                : nil
            if isSpawn {
                sessions.append(
                    SessionInfo(
                        id: "spawn-\(String(format: "%02d", index))",
                        name: "Spawn \(index)",
                        kind: "spawn",
                        createdAt: createdString,
                        pinnedAt: pinnedAt
                    )
                )
            } else {
                let lastActive = created.addingTimeInterval(Double(nextRandom() % 3600))
                sessions.append(
                    SessionInfo(
                        id: "conv-\(String(format: "%02d", index))",
                        name: "Conv \(index)",
                        kind: "conversation",
                        createdAt: createdString,
                        lastActiveAt: ISO8601DateFormatter().string(from: lastActive),
                        pinnedAt: pinnedAt
                    )
                )
            }
        }

        // Insert in a shuffled order to prove UPSERT/order is independent of insertion order.
        var shuffled = sessions
        for i in stride(from: shuffled.count - 1, through: 1, by: -1) {
            let j = Int(nextRandom() % UInt64(i + 1))
            shuffled.swapAt(i, j)
        }
        let rows = shuffled.map { LocalSessionRow(workspaceJid: "web:property", session: $0) }
        try await store.writer.upsertSessions(rows, replaceWorkspaceJid: "web:property")

        let fetched = try await store.reader.fetchSessions(workspaceJid: "web:property")
        let expected = SessionOrdering.sort(sessions).map(\.id)
        #expect(fetched.map(\.session.id) == expected)
    }

    @Test("Messages deduplicate by server_message_id, preserve ingest_sequence, and fill coverage holes")
    func messagesDeduplicateAndCoverageCoalescesHoles() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "u1")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

        // Latest page [20, 22] arrives first.
        let latestPage = [
            makeMessage(id: "m20", sessionKey: key, seq: 20, content: "twenty", timestamp: "2026-12-08T10:20:00Z"),
            makeMessage(id: "m21", sessionKey: key, seq: 21, content: "twenty-one", timestamp: "2026-12-08T10:21:00Z"),
            makeMessage(id: "m22", sessionKey: key, seq: 22, content: "twenty-two", timestamp: "2026-12-08T10:22:00Z"),
        ]
        try await store.writer.upsertMessagePage(
            sessionKey: key,
            messages: latestPage,
            coveredRange: try LocalCoverageInterval(fromSeq: 20, toSeq: 22)
        )

        // Older page [10, 12] arrives, leaving hole [13, 19].
        let olderPage = [
            makeMessage(id: "m10", sessionKey: key, seq: 10, content: "ten", timestamp: "2026-12-08T10:10:00Z"),
            makeMessage(id: "m11", sessionKey: key, seq: 11, content: "eleven", timestamp: "2026-12-08T10:11:00Z"),
            makeMessage(id: "m12", sessionKey: key, seq: 12, content: "twelve", timestamp: "2026-12-08T10:12:00Z"),
        ]
        try await store.writer.upsertMessagePage(
            sessionKey: key,
            messages: olderPage,
            coveredRange: try LocalCoverageInterval(fromSeq: 10, toSeq: 12)
        )

        let gapsBefore = try await store.reader.fetchGaps(sessionKey: key)
        #expect(gapsBefore == [LocalCoverageGap(fromSeq: 13, toSeq: 19)])

        // Filling the hole [13, 19] seals coverage into a single contiguous span [10, 22].
        let bridge = [
            makeMessage(id: "m15", sessionKey: key, seq: 15, content: "fifteen", timestamp: "2026-12-08T10:15:00Z"),
        ]
        try await store.writer.upsertMessagePage(
            sessionKey: key,
            messages: bridge,
            coveredRange: try LocalCoverageInterval(fromSeq: 13, toSeq: 19)
        )

        #expect(try await store.reader.fetchCoverage(sessionKey: key) == [
            try LocalCoverageInterval(fromSeq: 10, toSeq: 22),
        ])
        #expect(try await store.reader.fetchGaps(sessionKey: key).isEmpty)

        // Unsequenced WS frame arrives: fetchMessages(limit:) treats unsequenced live rows as tail.
        let unsequenced = makeMessage(id: "m23", sessionKey: key, seq: nil, content: "draft", timestamp: "2026-12-08T10:23:00Z")
        try await store.writer.upsertMessagePage(sessionKey: key, messages: [unsequenced], coveredRange: nil)
        let tailWithLive = try await store.reader.fetchMessages(sessionKey: key, limit: 2)
        #expect(tailWithLive.map(\.id) == ["m22", "m23"])

        // REST reconcile backfills ingest_sequence without duplicating.
        let reconciled = makeMessage(id: "m23", sessionKey: key, seq: 23, content: "final", timestamp: "2026-12-08T10:23:00Z")
        try await store.writer.upsertMessagePage(
            sessionKey: key,
            messages: [reconciled],
            coveredRange: try LocalCoverageInterval(fromSeq: 23, toSeq: 23)
        )

        let all = try await store.reader.fetchMessages(sessionKey: key)
        #expect(all.map(\.id) == ["m10", "m11", "m12", "m15", "m20", "m21", "m22", "m23"])
        #expect(all.last?.content == "final")
        #expect(all.last?.ingestSequence == 23)

        // Tail window and beforeSequence pagination return ascending chronological order.
        let tail = try await store.reader.fetchMessages(sessionKey: key, limit: 3)
        #expect(tail.map(\.id) == ["m21", "m22", "m23"])
        let pageBefore21 = try await store.reader.fetchMessages(sessionKey: key, limit: 2, beforeSequence: 21)
        #expect(pageBefore21.map(\.id) == ["m15", "m20"])
    }

    @Test("Event batch commits data and cursor atomically and rolls back cursor on constraint failure")
    func eventBatchCommitsAndRollsBackAtomically() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "u1")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")
        let outboxEntry = LocalOutboxEntry(
            clientMessageId: "client-1",
            sessionKey: key,
            content: "queued send",
            mode: .steer,
            timestamp: "2026-12-08T10:00:00Z"
        )
        try await store.writer.enqueueOutbox(outboxEntry)

        let successBatch = LocalEventWriteBatch(
            upsertedSessions: [
                LocalSessionRow(
                    workspaceJid: "web:home",
                    session: SessionInfo(id: "s1", name: "Main", createdAt: "2026-12-08T09:00:00Z")
                ),
            ],
            messageBatches: [
                LocalMessageUpsert(
                    sessionKey: key,
                    messages: [makeMessage(id: "m1", sessionKey: key, seq: 1, content: "confirmed")],
                    coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 1)
                ),
            ],
            removedOutboxClientMessageIds: ["client-1"],
            readAnchorUpdates: [key: LocalReadAnchor(sessionKey: key, messageId: "m1", updatedAt: Date(timeIntervalSince1970: 1_700_000_100))],
            cursorUpdate: LocalCursorUpdate(cursor: 42, streamId: "stream-epoch-1"),
            lastSelectedSessionKeyUpdate: LocalSelectionUpdate(sessionKey: key)
        )
        try await store.writer.commitEventBatch(successBatch)

        let syncAfterCommit = try await store.reader.fetchSyncState()
        #expect(syncAfterCommit.cursor == 42)
        #expect(syncAfterCommit.streamId == "stream-epoch-1")
        #expect(syncAfterCommit.lastSelectedSessionKey == key)
        #expect(try await store.reader.pendingOutboxCount() == 0)
        #expect(try await store.reader.fetchReadAnchor(sessionKey: key)?.messageId == "m1")

        // Violate UNIQUE(session_key, ingest_sequence) with a different server_message_id:
        // throws typed ingestSequenceConflict and rolls back the entire transaction (including cursor).
        let failingBatch = LocalEventWriteBatch(
            messageBatches: [
                LocalMessageUpsert(
                    sessionKey: key,
                    messages: [
                        makeMessage(id: "m2", sessionKey: key, seq: 2, content: "ok"),
                        makeMessage(id: "m-dup-seq", sessionKey: key, seq: 1, content: "conflict"),
                    ]
                ),
            ],
            cursorUpdate: LocalCursorUpdate(cursor: 99, streamId: "stream-epoch-2")
        )
        await #expect(
            throws: LocalStoreError.ingestSequenceConflict(
                sessionKey: key,
                ingestSequence: 1,
                existingMessageId: "m1",
                incomingMessageId: "m-dup-seq"
            )
        ) {
            try await store.writer.commitEventBatch(failingBatch)
        }

        let syncAfterRollback = try await store.reader.fetchSyncState()
        #expect(syncAfterRollback.cursor == 42)
        #expect(syncAfterRollback.streamId == "stream-epoch-1")
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["m1"])

        // EventRouter recovers from ingestSequenceConflict via full authoritative replaceAll resync.
        try await store.writer.commitEventBatch(
            LocalEventWriteBatch(
                messageBatches: [
                    LocalMessageUpsert(
                        sessionKey: key,
                        messages: [makeMessage(id: "m-new-1", sessionKey: key, seq: 1, content: "authoritative")],
                        coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 1),
                        replaceAll: true
                    ),
                ],
                cursorUpdate: LocalCursorUpdate(cursor: 100, streamId: "stream-epoch-2")
            )
        )
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["m-new-1"])
        #expect(try await store.reader.fetchSyncState().cursor == 100)
    }

    @Test("Writer commits on a background serial queue even when invoked from MainActor and rejects writes after close")
    @MainActor
    func writerRunsOffMainThreadAndRejectsAfterClose() async throws {
        #expect(currentThreadIsMain())
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "u1")
        let store = try LocalStore.openInMemory(account: account)

        let ranOnMain: Bool = try await store.writer.writeTransaction { _ in
            currentThreadIsMain()
        }
        #expect(!ranOnMain)

        try store.close()
        try store.close() // idempotent
        #expect(store.isClosed)

        await #expect(throws: LocalStoreError.storeClosed) {
            try await store.writer.setSyncCursor(cursor: 1, streamId: "s")
        }
    }

    @Test("Multiple ValueObservation readers receive live updates for the same session")
    func multiWindowObserversReceiveUpdatesFromSingleWriter() async throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "multi-window")
        let store = try LocalStore.open(
            account: account,
            rootDirectory: tempRoot,
            fileProtectionApplier: { _ in }
        )
        defer { try? store.close() }

        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "shared")
        var windowOne = store.reader.observeMessages(sessionKey: key).makeAsyncIterator()
        var windowTwo = store.reader.observeMessages(sessionKey: key).makeAsyncIterator()

        #expect(try await windowOne.next() == [])
        #expect(try await windowTwo.next() == [])

        let msg = makeMessage(id: "m100", sessionKey: key, seq: 100, content: "synced")
        try await store.writer.upsertMessagePage(
            sessionKey: key,
            messages: [msg],
            coveredRange: try LocalCoverageInterval(fromSeq: 100, toSeq: 100)
        )

        let updateOne = try await windowOne.next()
        let updateTwo = try await windowTwo.next()
        #expect(updateOne?.map(\.id) == ["m100"])
        #expect(updateTwo?.map(\.id) == ["m100"])
    }

    @Test("Coverage intervals validate bounds, detect single-element gaps, and handle delete/replace/clear helpers")
    func coverageEdgeCasesAndWriterHelpers() async throws {
        #expect(throws: LocalStoreError.invalidCoverageRange(fromSeq: 10, toSeq: 5)) {
            _ = try LocalCoverageInterval(fromSeq: 10, toSeq: 5)
        }
        let singleGap = LocalCoverageInterval.gaps(in: [
            try LocalCoverageInterval(fromSeq: 12, toSeq: 20),
            try LocalCoverageInterval(fromSeq: 1, toSeq: 10),
        ])
        #expect(singleGap == [LocalCoverageGap(fromSeq: 11, toSeq: 11)])
        // Same fromSeq with different toSeq coalesces deterministically regardless of input order.
        let sameStartMerged = LocalCoverageInterval.merge([
            try LocalCoverageInterval(fromSeq: 1, toSeq: 10),
            try LocalCoverageInterval(fromSeq: 1, toSeq: 4),
        ])
        #expect(sameStartMerged == [try LocalCoverageInterval(fromSeq: 1, toSeq: 10)])
        let sameStartDisjoint = LocalCoverageInterval.merge([
            try LocalCoverageInterval(fromSeq: 1, toSeq: 4),
            try LocalCoverageInterval(fromSeq: 1, toSeq: 10),
            try LocalCoverageInterval(fromSeq: 20, toSeq: 25),
        ])
        #expect(sameStartDisjoint == [
            try LocalCoverageInterval(fromSeq: 1, toSeq: 10),
            try LocalCoverageInterval(fromSeq: 20, toSeq: 25),
        ])

        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "helpers")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-del")
        try await store.writer.upsertSessions([
            LocalSessionRow(
                workspaceJid: "web:home",
                session: SessionInfo(id: "s-del", name: "Delete Me", createdAt: "2026-12-08T08:00:00Z")
            ),
        ])
        try await store.writer.upsertMessagePage(
            sessionKey: key,
            messages: [
                makeMessage(id: "m1", sessionKey: key, seq: 1),
                makeMessage(id: "m2", sessionKey: key, seq: 2),
                makeMessage(id: "m3", sessionKey: key, seq: 3),
            ],
            coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 3)
        )
        #expect(try await store.reader.fetchMessages(sessionKey: key, limit: 0).isEmpty)
        #expect(try await store.reader.fetchMessages(sessionKey: key, beforeSequence: 3).map(\.id) == ["m1", "m2"])

        // replaceAll clears prior messages and coverage cleanly.
        try await store.writer.upsertMessagePage(
            sessionKey: key,
            messages: [makeMessage(id: "m10", sessionKey: key, seq: 10)],
            coveredRange: try LocalCoverageInterval(fromSeq: 10, toSeq: 10),
            replaceAll: true
        )
        #expect(try await store.reader.fetchMessages(sessionKey: key).map(\.id) == ["m10"])
        #expect(try await store.reader.fetchCoverage(sessionKey: key) == [
            try LocalCoverageInterval(fromSeq: 10, toSeq: 10),
        ])

        // Outbox status update + hasDispatched preservation + legacy decode + missing-ID no-op + removal.
        let legacyJSON = #"{"attachmentRefs":[],"autoRetryCount":0,"canAutoRetry":true,"clientMessageId":"c-legacy","content":"hi","createdAt":0,"mode":"queue","sessionKey":"web:home#agent:s","timestamp":"2026-12-08T09:00:00Z"}"#
        let decodedLegacy = try JSONDecoder().decode(LocalOutboxEntry.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.hasDispatched == nil)

        let outbox = LocalOutboxEntry(
            clientMessageId: "c-retry",
            sessionKey: key,
            content: "retry me",
            timestamp: "2026-12-08T10:00:00Z",
            hasDispatched: true
        )
        try await store.writer.enqueueOutbox(outbox)
        let initialRetryCol: Int? = try await store.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT can_auto_retry FROM outbox WHERE client_message_id = ?", arguments: ["c-retry"])
        }
        #expect(initialRetryCol == 1)
        try await store.writer.updateOutboxStatus(
            clientMessageId: "c-retry",
            error: "network timeout",
            autoRetryCount: 2,
            canAutoRetry: false
        )
        let updatedRetryCol: Int? = try await store.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT can_auto_retry FROM outbox WHERE client_message_id = ?", arguments: ["c-retry"])
        }
        #expect(updatedRetryCol == 0)
        try await store.writer.updateOutboxStatus(
            clientMessageId: "does-not-exist",
            error: "ignored",
            autoRetryCount: 1,
            canAutoRetry: false
        )
        let fetchedOutbox = try await store.reader.fetchOutbox()
        #expect(fetchedOutbox.count == 1)
        #expect(fetchedOutbox.first?.error == "network timeout")
        #expect(fetchedOutbox.first?.autoRetryCount == 2)
        #expect(fetchedOutbox.first?.canAutoRetry == false)
        #expect(fetchedOutbox.first?.hasDispatched == true)
        try await store.writer.removeOutbox(clientMessageId: "c-retry")
        #expect(try await store.reader.pendingOutboxCount() == 0)

        // Read anchor set, fetchAllReadAnchors, and clear.
        try await store.writer.setReadAnchor("m10", for: key)
        #expect(try await store.reader.fetchAllReadAnchors()[key]?.messageId == "m10")
        try await store.writer.setReadAnchor(nil, for: key)
        #expect(try await store.reader.fetchReadAnchor(sessionKey: key) == nil)

        // Sync metadata set and clear.
        try await store.writer.setLastSelectedSessionKey(key)
        try await store.writer.setSyncCursor(cursor: 77, streamId: "ep-7")
        #expect(try await store.reader.fetchSyncState().lastSelectedSessionKey == key)
        try await store.writer.setLastSelectedSessionKey(nil)
        try await store.writer.setSyncCursor(cursor: nil, streamId: nil)
        let clearedSync = try await store.reader.fetchSyncState()
        #expect(clearedSync.cursor == nil)
        #expect(clearedSync.streamId == nil)
        #expect(clearedSync.lastSelectedSessionKey == nil)

        // Session deletion cascades to messages, coverage, and read anchors.
        try await store.writer.setReadAnchor("m10", for: key)
        try await store.writer.commitEventBatch(LocalEventWriteBatch(deletedSessionKeys: [key]))
        #expect(try await store.reader.fetchSessions().isEmpty)
        #expect(try await store.reader.fetchMessages(sessionKey: key).isEmpty)
        #expect(try await store.reader.fetchCoverage(sessionKey: key).isEmpty)
        #expect(try await store.reader.fetchReadAnchor(sessionKey: key) == nil)
    }

    @Test("Replacing a workspace cascades deletion of removed sessions' messages, coverage, and read anchors while preserving survivors")
    func replaceWorkspaceCascadesRemovedSessionsAndPreservesSurvivors() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "ws-replace")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let keepKey = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "keep")
        let dropKey = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "drop")

        try await store.writer.commitEventBatch(
            LocalEventWriteBatch(
                upsertedSessions: [
                    LocalSessionRow(workspaceJid: "web:home", session: SessionInfo(id: "keep", name: "Keep", createdAt: "2026-12-08T08:00:00Z")),
                    LocalSessionRow(workspaceJid: "web:home", session: SessionInfo(id: "drop", name: "Drop", createdAt: "2026-12-08T07:00:00Z")),
                ],
                messageBatches: [
                    LocalMessageUpsert(sessionKey: keepKey, messages: [makeMessage(id: "mk1", sessionKey: keepKey, seq: 1)], coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 1)),
                    LocalMessageUpsert(sessionKey: dropKey, messages: [makeMessage(id: "md1", sessionKey: dropKey, seq: 1)], coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 1)),
                ],
                readAnchorUpdates: [
                    keepKey: LocalReadAnchor(sessionKey: keepKey, messageId: "mk1"),
                    dropKey: LocalReadAnchor(sessionKey: dropKey, messageId: "md1"),
                ]
            )
        )

        try await store.writer.upsertSessions(
            [LocalSessionRow(workspaceJid: "web:home", session: SessionInfo(id: "keep", name: "Keep Renamed", createdAt: "2026-12-08T08:00:00Z"))],
            replaceWorkspaceJid: "web:home"
        )

        #expect(try await store.reader.fetchSessions(workspaceJid: "web:home").map(\.session.name) == ["Keep Renamed"])
        #expect(try await store.reader.fetchMessages(sessionKey: keepKey).map(\.id) == ["mk1"])
        #expect(try await store.reader.fetchCoverage(sessionKey: keepKey) == [try LocalCoverageInterval(fromSeq: 1, toSeq: 1)])
        #expect(try await store.reader.fetchReadAnchor(sessionKey: keepKey)?.messageId == "mk1")

        // Removed session must not leave orphan messages, coverage, or read anchors.
        #expect(try await store.reader.fetchMessages(sessionKey: dropKey).isEmpty)
        #expect(try await store.reader.fetchCoverage(sessionKey: dropKey).isEmpty)
        #expect(try await store.reader.fetchReadAnchor(sessionKey: dropKey) == nil)
    }

    @Test("Opening a database whose meta.account_identity mismatches throws accountDirectoryCollision and closes cleanly")
    func accountIdentityCollisionSelfCheck() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "real-user")
        let store = try LocalStore.open(account: account, rootDirectory: root, fileProtectionApplier: { _ in })
        try await store.writer.writeTransaction { db in
            try LocalStoreWriter.setMetaValue("https://other.example.com\nother-user", for: .accountIdentity, in: db)
        }
        try store.close()

        #expect(
            throws: LocalStoreError.accountDirectoryCollision(
                directoryName: account.directoryName,
                expected: account.canonicalIdentity,
                actual: "https://other.example.com\nother-user"
            )
        ) {
            _ = try LocalStore.open(account: account, rootDirectory: root, fileProtectionApplier: { _ in })
        }
    }

    @Test("LocalStoreReader is a read-only facade and does not itself vend a DatabaseWriter")
    func readerDoesNotVendDatabaseWriter() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "reader-boundary")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        // The public read path works through the facade.
        let sessionCount = try await store.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sessions") ?? 0
        }
        #expect(sessionCount == 0)

        // LocalStoreReader is not a GRDB DatabaseWriter; the concrete pool is internal to it and
        // only LocalStore.writer (the single EventRouter writer) is the write entry point.
        #expect(!(store.reader as Any is any DatabaseWriter))
        #expect(store.writer is LocalStoreWriter)
    }

    @Test("Tail message query uses the idx_messages_session_rank index (no full-session sort)")
    func tailMessageQueryUsesRankIndex() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "eqp-index")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }

        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-eqp")
        let messages = (1...40).map { idx in
            makeMessage(
                id: "m\(idx)",
                sessionKey: key,
                seq: idx,
                content: "msg-\(idx)",
                timestamp: String(format: "2026-12-08T10:%02d:00Z", idx % 60)
            )
        }
        try await store.writer.upsertMessagePage(
            sessionKey: key,
            messages: messages,
            coveredRange: try LocalCoverageInterval(fromSeq: 1, toSeq: 40)
        )

        let plan = try await store.reader.read { db -> [String] in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    EXPLAIN QUERY PLAN
                    SELECT server_message_id, payload_json
                    FROM messages
                    WHERE session_key = ?
                    ORDER BY display_rank DESC, timestamp DESC, server_message_id DESC
                    LIMIT ?
                    """,
                arguments: [key, 3]
            )
            return rows.map { ($0["detail"] as String?) ?? "" }
        }
        let joined = plan.joined(separator: "\n")
        #expect(joined.contains("idx_messages_session_rank"), "Expected rank index in query plan, got: \(joined)")

        // The indexed tail still returns the newest three in ascending order after reversal.
        let tail = try await store.reader.fetchMessages(sessionKey: key, limit: 3)
        #expect(tail.map(\.id) == ["m38", "m39", "m40"])
    }

    @Test("CloseStateBox rolls back the closed flag after a failed close so retry is possible")
    func closeStateBoxRollbackAllowsRetry() {
        let box = CloseStateBox()
        #expect(box.isClosed == false)
        #expect(box.beginClose() == true)
        #expect(box.isClosed == true)
        // A second concurrent/idempotent close attempt while closing is rejected.
        #expect(box.beginClose() == false)
        // Simulate a failed DatabaseWriter.close(): roll back so close() can retry.
        box.rollbackClose()
        #expect(box.isClosed == false)
        #expect(box.beginClose() == true)
        #expect(box.isClosed == true)
    }
}
