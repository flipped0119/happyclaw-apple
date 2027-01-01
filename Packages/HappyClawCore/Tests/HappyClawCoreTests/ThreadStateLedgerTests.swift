import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("ThreadStateLedger (Alma PM-011 / PM-364 Parity)")
struct ThreadStateLedgerTests {
    private let sessionA = "ws#agent:session-a"
    private let sessionB = "ws#agent:session-b"

    private func msg(
        _ id: String,
        content: String? = nil,
        ts: String,
        isFromMe: Bool = false,
        clientMessageId: String? = nil,
        deliveryRunId: String? = nil,
        deliveryStatus: String? = nil
    ) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: sessionA,
            sender: isFromMe ? "assistant" : "u1",
            senderName: isFromMe ? "HappyClaw" : "Me",
            content: content ?? "msg-\(id)",
            timestamp: ts,
            isFromMe: isFromMe,
            deliveryStatus: deliveryStatus,
            deliveryRunId: deliveryRunId,
            clientMessageId: clientMessageId
        )
    }

    @Test("Out-of-order FetchTicket is rejected and never rolls back newer snapshot")
    func outOfOrderFetchTicketIsRejected() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(1)

        let olderTicket = ledger.beginFetch(for: sessionA, at: t0)
        let newerTicket = ledger.beginFetch(for: sessionA, at: t1)

        let m1 = msg("m1", ts: "2026-12-26T00:00:01Z")
        let m2 = msg("m2", ts: "2026-12-26T00:00:02Z", isFromMe: true)

        // Newer fetch lands first with [m1, m2].
        let appliedNew = ledger.reconcileSnapshot(
            prev: nil,
            snapshot: [m1, m2],
            requestedAt: newerTicket.requestedAt,
            for: sessionA,
            ticket: newerTicket
        )
        #expect(!appliedNew.isStale)
        #expect(appliedNew.messages.map(\.id) == ["m1", "m2"])

        // Older slow fetch lands later with only [m1] — must be ignored as stale.
        let appliedOld = ledger.reconcileSnapshot(
            prev: appliedNew.messages,
            snapshot: [m1],
            requestedAt: olderTicket.requestedAt,
            for: sessionA,
            ticket: olderTicket
        )
        #expect(appliedOld.isStale)
        #expect(appliedOld.messages.map(\.id) == ["m1", "m2"])
    }

    @Test("Timestamp fence protects live-written messages from stale snapshot (both non-empty and empty)")
    func timestampFenceProtectsLiveWrites() {
        var ledger = ThreadStateLedger()
        let tFetchStart = Date(timeIntervalSince1970: 1_700_000_100)
        let tLiveWrite = tFetchStart.addingTimeInterval(0.5)

        let ticket = ledger.beginFetch(for: sessionA, at: tFetchStart)
        let m1 = msg("m1", content: "old", ts: "2026-12-26T00:00:01Z")
        let m2Live = msg("m2", content: "streamed live reply", ts: "2026-12-26T00:00:02Z", isFromMe: true)
        let m1UpdatedLive = msg("m1", content: "live-updated content", ts: "2026-12-26T00:00:01Z")

        ledger.markLiveWrite(m1UpdatedLive, for: sessionA, at: tLiveWrite)
        ledger.markLiveWrite(m2Live, for: sessionA, at: tLiveWrite)

        // Stale snapshot requested at tFetchStart only has older m1 and lacks m2Live.
        let merged = ledger.reconcileSnapshot(
            prev: [m1UpdatedLive, m2Live],
            snapshot: [m1],
            requestedAt: ticket.requestedAt,
            for: sessionA,
            ticket: ticket
        )
        #expect(!merged.isStale)
        #expect(merged.messages.map(\.id) == ["m1", "m2"])
        #expect(merged.messages.first?.content == "live-updated content")

        // Even an empty snapshot requested BEFORE tLiveWrite cannot wipe m2Live.
        let emptyTicket = ledger.beginFetch(for: sessionA, at: tFetchStart.addingTimeInterval(0.1))
        let mergedEmpty = ledger.reconcileSnapshot(
            prev: merged.messages,
            snapshot: [],
            requestedAt: emptyTicket.requestedAt,
            for: sessionA,
            ticket: emptyTicket
        )
        #expect(mergedEmpty.messages.map(\.id) == ["m1", "m2"])
    }

    @Test("Optimistic user bubble and synthetic assistant reply reconcile cleanly without duplication")
    func optimisticAndSyntheticReplacement() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_200)

        let optUser = msg("local-u1", content: "hi", ts: "2026-12-26T00:00:01Z", clientMessageId: "cid-1")
        let synReply = msg("reply-run1", content: "streaming...", ts: "2026-12-26T00:00:02Z", isFromMe: true, deliveryRunId: "run1")
        ledger.markLiveWrite(optUser, for: sessionA, at: t0)
        ledger.markLiveWrite(synReply, for: sessionA, at: t0)

        // Server snapshot returns persisted rows claiming both via clientMessageId and deliveryRunId.
        let realUser = msg("srv-u1", content: "hi", ts: "2026-12-26T00:00:01Z", clientMessageId: "cid-1")
        let realReply = msg("srv-a1", content: "streaming... done", ts: "2026-12-26T00:00:02Z", isFromMe: true, deliveryRunId: "run1")

        let ticket = ledger.beginFetch(for: sessionA, at: t0.addingTimeInterval(1))
        let result = ledger.reconcileSnapshot(
            prev: [optUser, synReply],
            snapshot: [realUser, realReply],
            requestedAt: ticket.requestedAt,
            for: sessionA,
            ticket: ticket
        )

        #expect(result.messages.map(\.id) == ["srv-u1", "srv-a1"])
        #expect(result.messages[0].sendKey == optUser.sendKey)
        #expect(result.messages[1].sendKey == synReply.sendKey)
    }

    @Test("Unclaimed sending/failed outbox bubble with bare UUID id is never dropped by newer-timestamp snapshot")
    func unclaimedSendingOrFailedOutboxMessageSurvivesReconcile() {
        var ledger = ThreadStateLedger()
        let tFetch = Date(timeIntervalSince1970: 1_700_000_250)
        let pendingUuid = "7e41c24e-0000-4000-8000-111111111111"
        let sendingMsg = msg(
            pendingUuid,
            content: "unsent draft",
            ts: "2026-12-26T00:00:01Z",
            clientMessageId: pendingUuid,
            deliveryStatus: "sending"
        )
        let failedMsg = msg(
            "7e41c24e-0000-4000-8000-222222222222",
            content: "failed draft",
            ts: "2026-12-26T00:00:01Z",
            clientMessageId: "7e41c24e-0000-4000-8000-222222222222",
            deliveryStatus: "failed"
        )
        let serverTail = msg("srv-later", ts: "2026-12-26T00:00:05Z", isFromMe: true)

        let result = ledger.reconcileSnapshot(
            prev: [sendingMsg, failedMsg],
            snapshot: [serverTail],
            requestedAt: tFetch,
            for: sessionA
        )
        #expect(result.messages.map(\.id).contains(sendingMsg.id))
        #expect(result.messages.map(\.id).contains(failedMsg.id))
        #expect(result.messages.map(\.id).contains(serverTail.id))
    }

    @Test("Held live user message keeps its position before the streaming reply when missing from snapshot")
    func heldMessageKeepsRelativePositionBeforeSuccessor() {
        var ledger = ThreadStateLedger()
        let tFetch = Date(timeIntervalSince1970: 1_700_000_300)
        let tLive = tFetch.addingTimeInterval(1)

        let m1 = msg("m1", ts: "2026-12-26T00:00:01Z")
        // Device clock lags behind reply timestamp, so position preservation matters for equal timestamps.
        let u2 = msg("u2", ts: "2026-12-26T00:00:02Z")
        let a2 = msg("a2", ts: "2026-12-26T00:00:02Z", isFromMe: true)
        ledger.markLiveWrite(u2, for: sessionA, at: tLive)
        ledger.markLiveWrite(a2, for: sessionA, at: tLive)

        let result = ledger.reconcileSnapshot(
            prev: [m1, u2, a2],
            snapshot: [m1, a2],
            requestedAt: tFetch,
            for: sessionA
        )

        #expect(result.messages.map(\.id) == ["m1", "u2", "a2"])
    }

    @Test("Tombstoned message is never resurrected by delayed snapshots or SWR cache")
    func tombstonePreventsResurrection() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_400)
        let m1 = msg("m1", ts: "2026-12-26T00:00:01Z")
        let m2 = msg("m2", ts: "2026-12-26T00:00:02Z", isFromMe: true)

        ledger.addTombstone("m2", for: sessionA, at: t0)
        #expect(ledger.isTombstoned("m2", for: sessionA))

        let cacheSeeded = ledger.applyCacheSnapshot([m1, m2], for: sessionA, existing: nil)
        #expect(cacheSeeded?.map(\.id) == ["m1"])

        let snapResult = ledger.reconcileSnapshot(
            prev: [m1],
            snapshot: [m1, m2],
            requestedAt: t0.addingTimeInterval(1),
            for: sessionA
        )
        #expect(snapResult.messages.map(\.id) == ["m1"])
    }

    @Test("SWR cache snapshot never overwrites live writes or already-fetched session state")
    func swrCacheCannotClobberLiveState() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_500)
        let cachedOld = msg("cached-1", ts: "2026-12-26T00:00:01Z")
        let liveNew = msg("live-1", ts: "2026-12-26T00:00:05Z", isFromMe: true)

        // Fresh empty session allows cache seed.
        #expect(ledger.applyCacheSnapshot([cachedOld], for: sessionA, existing: nil)?.map(\.id) == ["cached-1"])

        // Once a live write lands, cache is blocked even if caller passes existing == nil.
        ledger.markLiveWrite(liveNew, for: sessionA, at: t0)
        #expect(ledger.applyCacheSnapshot([cachedOld], for: sessionA, existing: nil) == nil)
        #expect(ledger.applyCacheSnapshot([cachedOld], for: sessionA, existing: [liveNew]) == nil)

        // Session B remains isolated and can still seed from cache independently.
        #expect(ledger.applyCacheSnapshot([cachedOld], for: sessionB, existing: nil)?.map(\.id) == ["cached-1"])

        // Even with matching `(sinceAppliedSeq, sinceLiveWriteSeq)`, a cleared or authoritatively
        // reconciled session MUST reject stale disk cache hydration (Opus review Blocker #1).
        let sessionC = "ws#agent:session-c"
        ledger.clearSession(sessionC, at: t0)
        #expect(ledger.applyCacheSnapshot(
            [cachedOld],
            for: sessionC,
            existing: nil,
            sinceAppliedSeq: ledger.appliedFetchSeq(for: sessionC),
            sinceLiveWriteSeq: ledger.liveWriteSeq(for: sessionC)
        ) == nil)

        let sessionD = "ws#agent:session-d"
        _ = ledger.reconcileSnapshot(prev: nil, snapshot: [liveNew], requestedAt: t0, for: sessionD, ticket: nil)
        #expect(ledger.applyCacheSnapshot(
            [cachedOld],
            for: sessionD,
            existing: nil,
            sinceAppliedSeq: ledger.appliedFetchSeq(for: sessionD),
            sinceLiveWriteSeq: ledger.liveWriteSeq(for: sessionD)
        ) == nil)
    }

    @Test("Sparse snapshot with all-empty timestamps preserves paginated older history when hasMore != false")
    func sparseEmptyTimestampSnapshotPreservesOlderHistory() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_550)
        let older1 = msg("older-1", ts: "2026-12-26T00:00:01Z")
        let older2 = msg("older-2", ts: "2026-12-26T00:00:02Z", isFromMe: true)
        let sparse = msg("sparse-1", ts: "", isFromMe: true)

        let result = ledger.reconcileSnapshot(
            prev: [older1, older2],
            snapshot: [sparse],
            requestedAt: t0,
            for: sessionA,
            hasMore: true
        )
        #expect(Set(result.messages.map(\.id)) == Set(["older-1", "older-2", "sparse-1"]))
    }

    @Test("Session clear invalidates in-flight fetches and re-entry isolates sessions without flash-empty")
    func clearAndSessionReEntryIsolation() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_600)

        ledger.markSessionEntered(sessionA, at: t0)
        let inFlightBeforeClear = ledger.beginFetch(for: sessionA, at: t0)
        let m1 = msg("m1", ts: "2026-12-26T00:00:01Z")

        // User clears session A while `inFlightBeforeClear` is still in flight.
        ledger.clearSession(sessionA, at: t0.addingTimeInterval(1))

        let lateOldFetch = ledger.reconcileSnapshot(
            prev: [],
            snapshot: [m1],
            requestedAt: inFlightBeforeClear.requestedAt,
            for: sessionA,
            ticket: inFlightBeforeClear
        )
        #expect(lateOldFetch.isStale)
        #expect(lateOldFetch.messages.isEmpty)

        // Re-entering session A and starting a fresh fetch works normally.
        ledger.markSessionEntered(sessionA, at: t0.addingTimeInterval(2))
        let freshTicket = ledger.beginFetch(for: sessionA, at: t0.addingTimeInterval(2))
        let m2 = msg("m2", ts: "2026-12-26T00:00:10Z")
        let freshResult = ledger.reconcileSnapshot(
            prev: [],
            snapshot: [m2],
            requestedAt: freshTicket.requestedAt,
            for: sessionA,
            ticket: freshTicket
        )
        #expect(!freshResult.isStale)
        #expect(freshResult.messages.map(\.id) == ["m2"])
    }

    @Test("VanishGuard flags illegitimately vanished live messages while ignoring tombstones and sendKey swaps")
    func vanishGuardDetection() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_000_700)

        let mLive = msg("m-live", ts: "2026-12-26T00:00:01Z", isFromMe: true)
        let mDeleted = msg("m-del", ts: "2026-12-26T00:00:02Z", isFromMe: true)
        let mSwappedOld = msg("reply-r1", ts: "2026-12-26T00:00:03Z", isFromMe: true, deliveryRunId: "r1")
        let mSwappedNew = msg("srv-r1", ts: "2026-12-26T00:00:03Z", isFromMe: true, deliveryRunId: "r1")

        ledger.markLiveWrite(mLive, for: sessionA, at: t0)
        ledger.markLiveWrite(mDeleted, for: sessionA, at: t0)
        ledger.addTombstone("m-del", for: sessionA, at: t0.addingTimeInterval(1))
        ledger.markLiveWrite(mSwappedOld, for: sessionA, at: t0)

        let lost = ledger.findIllegitimatelyLostMessages(
            prev: [mLive, mDeleted, mSwappedOld],
            next: [mSwappedNew],
            for: sessionA,
            now: t0.addingTimeInterval(5)
        )
        #expect(lost.map(\.id) == ["m-live"])
    }

    @Test("decideSnapshotApplication matches Alma three-way precedence table")
    func snapshotApplicationPrecedenceTable() {
        #expect(ThreadStateLedger.decideSnapshotApplication(isGenuineFetch: true, hasLiveState: false, allowsCacheSeed: false) == .reconcile)
        #expect(ThreadStateLedger.decideSnapshotApplication(isGenuineFetch: true, hasLiveState: true, allowsCacheSeed: false) == .reconcile)
        #expect(ThreadStateLedger.decideSnapshotApplication(isGenuineFetch: false, hasLiveState: false, allowsCacheSeed: false) == .block)
        #expect(ThreadStateLedger.decideSnapshotApplication(isGenuineFetch: false, hasLiveState: false, allowsCacheSeed: true) == .cacheMetadataOnly)
        #expect(ThreadStateLedger.decideSnapshotApplication(isGenuineFetch: false, hasLiveState: true, allowsCacheSeed: false) == .cacheMetadataOnly)
    }
}

extension ThreadStateLedgerTests {
    @Test func paginatedHistoryMergesTwoThousandHeldRowsInOrder() {
        var ledger = ThreadStateLedger()
        let history = (0..<2000).map { msg("history-\($0)", ts: "01") }
        let page = (0..<50).map { msg("page-\($0)", ts: "02") }
        let previous = history + Array(page.prefix(1))
        let result = ledger.reconcileSnapshot(
            prev: previous, snapshot: page, requestedAt: Date(), for: sessionA, hasMore: true
        )
        #expect(result.messages.count == 2050)
        #expect(result.messages.map(\.id) == (history + page).map(\.id))
        #expect(result.dropped.isEmpty)

        // Reconciling the same page again stays idempotent with zero duplicates or dropped history.
        let second = ledger.reconcileSnapshot(
            prev: result.messages, snapshot: page, requestedAt: Date(), for: sessionA, hasMore: true
        )
        #expect(second.messages.count == 2050)
        #expect(second.messages.map(\.id) == (history + page).map(\.id))
        #expect(second.dropped.isEmpty)
    }

    @Test func heldRowsUseEchoSendKeyAndIdAnchorsBeforeStableSort() {
        var ledger = ThreadStateLedger()
        ledger.addTombstone("deleted", for: sessionA)
        let previous = [
            msg("a", ts: "02"), msg("pending-1", ts: "02", deliveryStatus: "sending"),
            msg("b", ts: "02"), msg("deleted", ts: "02"),
            msg("reply-old", ts: "02", isFromMe: true, deliveryRunId: "run"),
            msg("c", ts: "02"), msg("c", ts: "02"), msg("anchor", ts: "02"),
            msg("pending-tail", ts: "02", deliveryStatus: "failed")
        ]
        let page = [
            msg("anchor", ts: "02"), msg("echo", ts: "02", clientMessageId: "pending-1"),
            msg("deleted", ts: "02"), msg("server", ts: "02", isFromMe: true, deliveryRunId: "run"),
            msg("earlier", ts: "01"), msg("anchor", content: "latest", ts: "02")
        ]
        let result = ledger.reconcileSnapshot(
            prev: previous, snapshot: page, requestedAt: Date(), for: sessionA, hasMore: false,
            extraInFlightLiveIds: ["a", "b", "c"]
        )
        #expect(result.messages.map(\.id) == ["earlier", "c", "anchor", "a", "echo", "b", "server", "pending-tail"])
        #expect(result.messages.first { $0.id == "anchor" }?.content == "latest")
    }

    @Test func reconcileSnapshotDropsStalePartialOrphanSyntheticOncePersistedReplyExists() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 1_005)
        let user = msg("u1", content: "继续推进", ts: "2026-12-31T01:16:55.000Z", isFromMe: false)
        let persisted = msg(
            "msg-1",
            content: "已把剩余无人跟进的 3 个工单全部分派，各路回流后统一做模拟器截图验收及 `codex_review`。",
            ts: "2026-12-31T01:19:19.000Z",
            isFromMe: true
        )
        let orphanPartial = msg(
            "reply-run-1",
            content: "模拟器截图验收及 `codex_review`。",
            ts: "2026-12-31T01:19:19.001Z",
            isFromMe: true,
            deliveryRunId: "run-1"
        )
        ledger.markLiveWrite(orphanPartial, for: sessionA, at: t0)

        // Authoritative REST snapshot requested AFTER the orphan synthetic was created drops it cleanly.
        let result = ledger.reconcileSnapshot(
            prev: [user, persisted, orphanPartial],
            snapshot: [user, persisted],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: orphanPartial.id
        )
        #expect(result.messages.map(\.id) == ["u1", "msg-1"])

        // Short generic synthetic replies ("Done.") from a brand-new turn must NOT be falsely suppressed.
        let shortPersisted = msg("msg-short", content: "Done.", ts: "2026-12-31T01:20:00.000Z", isFromMe: true)
        let shortSynthetic = msg("reply-run-2", content: "Done.", ts: "2026-12-31T01:20:01.000Z", isFromMe: true, deliveryRunId: "run-2")
        ledger.markLiveWrite(shortSynthetic, for: sessionA, at: t0)
        let shortResult = ledger.reconcileSnapshot(
            prev: [user, shortPersisted, shortSynthetic],
            snapshot: [user, shortPersisted],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: shortSynthetic.id
        )
        #expect(shortResult.messages.map(\.id) == ["u1", "msg-short", "reply-run-2"])

        // A lagging snapshot that does not yet include the newer local user turn must NOT drop the new turn's synthetic.
        let userB = msg("u2", content: "第二轮提问", ts: "2026-12-31T01:21:00.000Z", isFromMe: false)
        let synthB = msg(
            "reply-run-b",
            content: "模拟器截图验收及 `codex_review`。",
            ts: "2026-12-31T01:21:05.000Z",
            isFromMe: true,
            deliveryRunId: "run-b"
        )
        ledger.markLiveWrite(userB, for: sessionA, at: t0)
        ledger.markLiveWrite(synthB, for: sessionA, at: t0)
        let laggingResult = ledger.reconcileSnapshot(
            prev: [user, persisted, userB, synthB],
            snapshot: [user, persisted],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: synthB.id
        )
        #expect(laggingResult.messages.map(\.id) == ["u1", "msg-1", "reply-run-b"])
        // A second consecutive lagging snapshot after `u2` dropped must STILL preserve `reply-run-b`
        // via its recorded origin-user anchor instead of re-attributing it to `u1`/`msg-1`.
        let secondLaggingResult = ledger.reconcileSnapshot(
            prev: laggingResult.messages,
            snapshot: [user, persisted],
            requestedAt: t1.addingTimeInterval(5),
            for: sessionA,
            hasMore: false,
            activeSyntheticId: synthB.id
        )
        #expect(secondLaggingResult.messages.map(\.id) == ["u1", "msg-1", "reply-run-b"])

        // A historical assistant row appearing BEFORE a user boundary in the snapshot must NOT
        // consume the current turn's synthetic via uniquePrefixSyntheticMatch even on first sight.
        var freshLedger = ThreadStateLedger()
        freshLedger.markLiveWrite(synthB, for: sessionA, at: t0)
        let crossTurnResult = freshLedger.reconcileSnapshot(
            prev: [userB, synthB],
            snapshot: [user, persisted, userB],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: synthB.id
        )
        #expect(crossTurnResult.messages.map(\.id) == ["u1", "msg-1", "u2", "reply-run-b"])

        // An advanced snapshot from another device ([u1, u2, persisted2]) must NOT match turn 1's
        // synthetic [u1, synth1] against turn 2's persisted2 even when u1 is still in the snapshot.
        let persistedTurn2 = msg(
            "msg-turn-2",
            content: "第二轮独立回复，但结尾同样包含模拟器截图验收及 `codex_review`。",
            ts: "2026-12-31T01:22:00.000Z",
            isFromMe: true
        )
        var advancedLedger = ThreadStateLedger()
        advancedLedger.markLiveWrite(orphanPartial, for: sessionA, at: t0)
        let advancedResult = advancedLedger.reconcileSnapshot(
            prev: [user, orphanPartial],
            snapshot: [user, userB, persistedTurn2],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: orphanPartial.id
        )
        #expect(advancedResult.messages.map(\.id) == ["u1", "reply-run-1", "u2", "msg-turn-2"])
    }

    @Test func reconcileSnapshotMergesNonTrailingTurnPrefixSyntheticByOriginUserAndPreservesOrphanSteps() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 2_000)
        let t1 = Date(timeIntervalSince1970: 2_005)
        let u1 = msg("u1", content: "第一轮", ts: "2026-12-31T02:00:00.000Z", isFromMe: false)
        let u2 = msg("u2", content: "第二轮", ts: "2026-12-31T02:01:00.000Z", isFromMe: false)
        let stepA = StreamingStep(id: "s-a", kind: .tool, status: .done, toolUseId: "tu-a", toolName: "Read")
        let replyA = ChatMessage(
            id: "reply-A", chatJid: sessionA, sender: "assistant", senderName: "HappyClaw",
            content: "Hello", timestamp: "2026-12-31T02:00:05.000Z", isFromMe: true, steps: [stepA]
        )
        let persistedA = msg("persisted-A", content: "Hello world", ts: "2026-12-31T02:00:06.000Z", isFromMe: true)

        // 1. Local [u1, reply-A("Hello")] + REST [u1, persisted-A("Hello world"), u2] (no deliveryRunId):
        //    must merge reply-A into persisted-A using u1's origin anchor even though u2 follows.
        ledger.markLiveWrite(replyA, for: sessionA, at: t0)
        var nonTrailingReplacements: [ChatMessageReconciler.IDReplacement] = []
        let nonTrailing = ledger.reconcileSnapshot(
            prev: [u1, replyA],
            snapshot: [u1, persistedA, u2],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: replyA.id,
            mergeMessage: { incoming, existing in
                if existing.id != incoming.id {
                    nonTrailingReplacements.append(.init(from: existing.id, to: incoming.id))
                }
                return ThreadStateLedger.defaultMergeMessage(incoming: incoming, existing: existing)
            }
        )
        #expect(nonTrailing.messages.map(\.id) == ["u1", "persisted-A", "u2"])
        #expect(nonTrailing.messages.first(where: { $0.id == "persisted-A" })?.steps?.first?.toolUseId == "tu-a")
        #expect(nonTrailingReplacements == [.init(from: "reply-A", to: "persisted-A")])

        // 2. Even when u2 is already present locally ([u1, reply-A("Hello"), u2]), reply-A still merges into persisted-A.
        var ledgerWithU2 = ThreadStateLedger()
        ledgerWithU2.markLiveWrite(replyA, for: sessionA, at: t0)
        let mergedWithLocalU2 = ledgerWithU2.reconcileSnapshot(
            prev: [u1, replyA, u2],
            snapshot: [u1, persistedA, u2],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: replyA.id
        )
        #expect(mergedWithLocalU2.messages.map(\.id) == ["u1", "persisted-A", "u2"])

        // 3. Stale partial orphan cleanup preserves local tool steps and records IDReplacement.
        var orphanLedger = ThreadStateLedger()
        let fullPersisted = msg(
            "msg-full",
            content: "已把剩余无人跟进的 3 个工单全部分派，各路回流后统一做模拟器截图验收及 `codex_review`。",
            ts: "2026-12-31T02:02:00.000Z",
            isFromMe: true
        )
        let orphanWithSteps = ChatMessage(
            id: "reply-orphan-1", chatJid: sessionA, sender: "assistant", senderName: "HappyClaw",
            content: "模拟器截图验收及 `codex_review`。", timestamp: "2026-12-31T02:02:01.000Z",
            isFromMe: true, deliveryRunId: "run-orphan-1", steps: [stepA]
        )
        orphanLedger.markLiveWrite(orphanWithSteps, for: sessionA, at: t0)
        var orphanReplacements: [ChatMessageReconciler.IDReplacement] = []
        let orphanResult = orphanLedger.reconcileSnapshot(
            prev: [u1, fullPersisted, orphanWithSteps],
            snapshot: [u1, fullPersisted],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: orphanWithSteps.id,
            mergeMessage: { incoming, existing in
                if existing.id != incoming.id {
                    orphanReplacements.append(.init(from: existing.id, to: incoming.id))
                }
                return ThreadStateLedger.defaultMergeMessage(incoming: incoming, existing: existing)
            }
        )
        #expect(orphanResult.messages.map(\.id) == ["u1", "msg-full"])
        #expect(orphanResult.messages.first(where: { $0.id == "msg-full" })?.steps?.first?.toolUseId == "tu-a")
        #expect(orphanReplacements == [.init(from: "reply-orphan-1", to: "msg-full")])
    }

    @Test func reconcileSnapshotExcludesPreRunPersistedIdsAndReservesDeterministicIdentityBeforeTextMatching() {
        let t0 = Date(timeIntervalSince1970: 3_000)
        let t1 = Date(timeIntervalSince1970: 3_010)
        let u1 = msg("u1", content: "重试请求", ts: "2026-12-31T03:00:00.000Z", isFromMe: false)
        let stepB = StreamingStep(id: "s-b", kind: .tool, status: .done, toolUseId: "tu-b", toolName: "Read")

        // 1. Pre-run persisted reply must NOT swallow a retry synthetic on a later non-in-flight REST refresh,
        //    even when the synthetic matches as a >=16-char prefix or suffix of the historical reply.
        var retryLedger = ThreadStateLedger()
        let historical = msg(
            "msg-historical",
            content: "这是一段超过十六个字符的历史回复正文，用于验证重试和排队执行时不会被吞掉。",
            ts: "2026-12-31T03:00:05.000Z",
            isFromMe: true
        )
        let retrySynthetic = ChatMessage(
            id: "reply-run-retry", chatJid: sessionA, sender: "assistant", senderName: "HappyClaw",
            content: "这是一段超过十六个字符的历史回复正文", timestamp: "2026-12-31T03:00:10.000Z",
            isFromMe: true, deliveryRunId: "run-retry", steps: [stepB]
        )
        retryLedger.markLiveWrite(retrySynthetic, for: sessionA, at: t0)
        retryLedger.recordSyntheticPreRunPersistedIds(["msg-historical"], for: retrySynthetic.id, in: sessionA)
        let refreshHistoricalOnly = retryLedger.reconcileSnapshot(
            prev: [u1, historical, retrySynthetic],
            snapshot: [u1, historical],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: retrySynthetic.id
        )
        #expect(refreshHistoricalOnly.messages.map(\.id) == ["u1", "msg-historical", "reply-run-retry"])
        #expect(refreshHistoricalOnly.messages.first(where: { $0.id == "msg-historical" })?.steps == nil)
        #expect(refreshHistoricalOnly.messages.first(where: { $0.id == "msg-historical" })?.deliveryRunId == nil)
        #expect(refreshHistoricalOnly.messages.first(where: { $0.id == "reply-run-retry" })?.steps?.first?.toolUseId == "tu-b")

        // Once the new turn's real persisted reply arrives, the synthetic merges into it cleanly.
        let persistedRetry = msg(
            "msg-retry-persisted",
            content: "这是一段超过十六个字符的历史回复正文，这是新轮次完整回复。",
            ts: "2026-12-31T03:00:12.000Z",
            isFromMe: true
        )
        let refreshWithNewReply = retryLedger.reconcileSnapshot(
            prev: refreshHistoricalOnly.messages,
            snapshot: [u1, historical, persistedRetry],
            requestedAt: t1.addingTimeInterval(5),
            for: sessionA,
            hasMore: false,
            activeSyntheticId: retrySynthetic.id
        )
        #expect(refreshWithNewReply.messages.map(\.id) == ["u1", "msg-historical", "msg-retry-persisted"])
        #expect(refreshWithNewReply.messages.first(where: { $0.id == "msg-historical" })?.steps == nil)
        #expect(refreshWithNewReply.messages.first(where: { $0.id == "msg-retry-persisted" })?.steps?.first?.toolUseId == "tu-b")

        // 2. Deterministic deliveryRunId in snapshot reserves its synthetic before an earlier
        //    untagged row with the same >=16-char suffix can steal it.
        var reserveLedger = ThreadStateLedger()
        let sharedSuffix = "统一的末尾验证总结文本超过十六个字。"
        let synthB = ChatMessage(
            id: "reply-B", chatJid: sessionA, sender: "assistant", senderName: "HappyClaw",
            content: sharedSuffix, timestamp: "2026-12-31T03:01:02.000Z",
            isFromMe: true, deliveryRunId: "B", steps: [stepB]
        )
        let msgA = msg(
            "msg-A",
            content: "回复 A（无运行标识）：" + sharedSuffix,
            ts: "2026-12-31T03:01:01.000Z",
            isFromMe: true
        )
        let msgB = msg(
            "msg-B",
            content: "回复 B（明确属于 B）：" + sharedSuffix,
            ts: "2026-12-31T03:01:03.000Z",
            isFromMe: true,
            deliveryRunId: "B"
        )
        reserveLedger.markLiveWrite(synthB, for: sessionA, at: t0)
        var reserveReplacements: [ChatMessageReconciler.IDReplacement] = []
        let reserveResult = reserveLedger.reconcileSnapshot(
            prev: [u1, synthB],
            snapshot: [u1, msgA, msgB],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: synthB.id,
            mergeMessage: { incoming, existing in
                if existing.id != incoming.id {
                    reserveReplacements.append(.init(from: existing.id, to: incoming.id))
                }
                return ThreadStateLedger.defaultMergeMessage(incoming: incoming, existing: existing)
            }
        )
        #expect(reserveResult.messages.map(\.id) == ["u1", "msg-A", "msg-B"])
        #expect(reserveResult.messages.first(where: { $0.id == "msg-A" })?.steps == nil)
        #expect(reserveResult.messages.first(where: { $0.id == "msg-A" })?.deliveryRunId == nil)
        #expect(reserveResult.messages.first(where: { $0.id == "msg-B" })?.steps?.first?.toolUseId == "tu-b")
        #expect(reserveResult.messages.first(where: { $0.id == "msg-B" })?.deliveryRunId == "B")
        #expect(reserveReplacements == [.init(from: "reply-B", to: "msg-B")])

        // 3. Even when msgB already exists in prevById alongside reply-B, an earlier untagged msgA
        //    in the snapshot must NOT steal reply-B's steps or deliveryRunId.
        var prevOwnedLedger = ThreadStateLedger()
        prevOwnedLedger.markLiveWrite(synthB, for: sessionA, at: t0)
        let prevOwnedResult = prevOwnedLedger.reconcileSnapshot(
            prev: [u1, msgB, synthB],
            snapshot: [u1, msgA, msgB],
            requestedAt: t1,
            for: sessionA,
            hasMore: false,
            activeSyntheticId: synthB.id
        )
        #expect(prevOwnedResult.messages.map(\.id) == ["u1", "msg-A", "msg-B"])
        #expect(prevOwnedResult.messages.first(where: { $0.id == "msg-A" })?.steps == nil)
        #expect(prevOwnedResult.messages.first(where: { $0.id == "msg-A" })?.deliveryRunId == nil)
    }
}
