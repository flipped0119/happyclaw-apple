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
        let start = ContinuousClock.now
        let result = ledger.reconcileSnapshot(
            prev: previous, snapshot: page, requestedAt: Date(), for: sessionA, hasMore: true
        )
        let elapsed = start.duration(to: .now)
        #expect(elapsed < .seconds(2))
        #expect(result.messages.count == 2050)
        #expect(result.messages.map(\.id) == (history + page).map(\.id))
        #expect(result.dropped.isEmpty)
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
}
