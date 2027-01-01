import Foundation
@testable import HappyClawCore
import HappyClawKit
import Testing

@Suite("Sync stability core regressions (FLP-489)")
struct SyncStabilityCoreTests {
    private let key = "web:ws#agent:s1"

    private func makeMessage(
        id: String,
        content: String,
        isFromMe: Bool = false,
        timestamp: String = "2026-12-09T10:00:00Z",
        clientMessageId: String? = nil
    ) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: key,
            sender: isFromMe ? "assistant" : "user",
            senderName: isFromMe ? "HappyClaw" : "User",
            content: content,
            timestamp: timestamp,
            isFromMe: isFromMe,
            clientMessageId: clientMessageId
        )
    }

    @Test("D4-05: appendMessageIfNeeded refuses to resurrect a tombstoned message")
    func appendMessageIfNeededRejectsTombstonedMessage() {
        var ledger = ThreadStateLedger()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        ledger.addTombstone("msg-deleted", for: key, at: now)

        let deletedMsg = makeMessage(id: "msg-deleted", content: "deleted elsewhere")
        let result = ChatMessageReconciler.appendMessageIfNeeded(
            deletedMsg,
            to: [],
            isTombstoned: { ledger.isTombstoned($0, for: key) }
        )

        #expect(!result.appended)
        #expect(result.messages.isEmpty)
        #expect(!result.shouldClearAssistantTracking)
    }

    @Test("D4-06: clearSession with watermark drops pre-clear rows while preserving post-clear messages, follow-ups, and active runs")
    func clearSessionWithWatermarkPreservesPostClearLiveWritesFollowUpsAndRuns() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let oldMsg = makeMessage(id: "m-old", content: "before clear", timestamp: "2026-12-09T10:00:00Z")
        ledger.markLiveWrite(oldMsg, for: key, at: t0)

        // Capture watermark when `/clear` is initiated.
        let watermark = ledger.captureClearWatermark(for: key, at: t0)

        // After `/clear` runs on the server, another device sends a new message, queues a follow-up,
        // and starts a streaming run before our delayed HTTP receipt returns.
        let newMsg = makeMessage(id: "m-new", content: "after clear", timestamp: "2026-12-09T10:00:05Z")
        ledger.markLiveWrite(newMsg, for: key, at: t0.addingTimeInterval(5))
        ledger.bumpFollowUpRevision(for: key)
        ledger.markRunActivity(for: key)

        let outcome = ledger.clearSession(
            key,
            watermark: watermark,
            existingMessages: [oldMsg, newMsg],
            at: t0.addingTimeInterval(6)
        )

        #expect(outcome.preservedMessages.map(\.id) == ["m-new"])
        #expect(!outcome.shouldClearFollowUps)
        #expect(!outcome.shouldClearActiveRun)

        // When nothing arrived after `/clear`, everything clears cleanly.
        let cleanWatermark = ledger.captureClearWatermark(for: key, at: t0.addingTimeInterval(10))
        let cleanOutcome = ledger.clearSession(
            key,
            watermark: cleanWatermark,
            existingMessages: [newMsg],
            at: t0.addingTimeInterval(11)
        )
        #expect(cleanOutcome.preservedMessages.isEmpty)
        #expect(cleanOutcome.shouldClearFollowUps)
        #expect(cleanOutcome.shouldClearActiveRun)
    }

    @Test("D4-08: context usage revision fence rejects slow REST after newer WS update")
    func contextUsageRevisionFenceRejectsStaleRESTAfterNewerWS() {
        var ledger = ThreadStateLedger()
        let restTicket1 = ledger.beginContextUsageFetch(for: key)
        let restTicket2 = ledger.beginContextUsageFetch(for: key)

        // Newer WS context usage arrives while both REST requests are in flight.
        ledger.bumpContextUsageRevision(for: key)

        let committed1 = ledger.commitContextUsageFetch(restTicket1, for: key)
        let committed2 = ledger.commitContextUsageFetch(restTicket2, for: key)
        #expect(!committed1)
        #expect(!committed2)

        // A subsequent fresh REST request started after the WS event can still commit.
        let restTicket3 = ledger.beginContextUsageFetch(for: key)
        let committed3 = ledger.commitContextUsageFetch(restTicket3, for: key)
        #expect(committed3)
    }

    @Test("D4-06: clearSession watermark ignores pre-clear follow-up REST fetch and replayed pre-clear messages")
    func clearWatermarkIgnoresPreClearFollowUpFetchAndReplayedPreClearMessages() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let oldMsg = makeMessage(id: "m-old", content: "pre-clear", timestamp: "2026-12-09T10:00:00Z")
        ledger.markLiveWrite(oldMsg, for: key, at: t0)

        // Pre-clear REST follow-up fetch starts before `/clear`.
        let preClearFollowUpTicket = ledger.beginFollowUpFetch(for: key)
        let preClearPendingTicket = ledger.beginFollowUpFetch(for: key)
        let watermark = ledger.captureClearWatermark(for: key, existingMessages: [oldMsg], at: t0)

        // While `/clear` is in flight:
        // 1) The pre-clear REST follow-up fetch commits (not a genuine post-clear mutation).
        // 2) A historical WS replay of `m-old` arrives and bumps liveWriteSeq.
        let committedPreClearFetch = ledger.commitFollowUpFetch(preClearFollowUpTicket, for: key)
        #expect(committedPreClearFetch)
        ledger.markLiveWrite(oldMsg, for: key, at: t0.addingTimeInterval(1))

        let outcome = ledger.clearSession(
            key,
            watermark: watermark,
            existingMessages: [oldMsg],
            at: t0.addingTimeInterval(2)
        )
        #expect(outcome.preservedMessages.isEmpty)
        #expect(outcome.shouldClearFollowUps)
        // Still-in-flight pre-clear REST follow-up fetch is also invalidated.
        let lateCommitted = ledger.commitFollowUpFetch(preClearPendingTicket, for: key)
        #expect(!lateCommitted)
    }

    @Test("D4-06: recordQueuedFollowUpReceipt advances clear watermark without invalidating unrelated optimistic follow-up actions")
    func queuedFollowUpReceiptPreservesUnrelatedOptimisticAction() {
        var ledger = ThreadStateLedger()
        let actionToken = ledger.beginFollowUpAction(for: key, messageId: "fu-other")
        let watermark = ledger.captureClearWatermark(for: key, existingFollowUpIds: ["fu-other"])

        ledger.recordQueuedFollowUpReceipt(for: key)

        let wasInvalidated = ledger.endFollowUpAction(actionToken, for: key)
        #expect(!wasInvalidated)

        // When clearSession runs with preClearFollowUpIds containing fu-other while a post-clear
        // follow-up preserves the queue, pre-clear rollback tokens for fu-other MUST be invalidated,
        // while a post-clear action token on fu-new remains valid.
        let preClearToken = ledger.beginFollowUpAction(for: key, messageId: "fu-other")
        let postClearToken = ledger.beginFollowUpAction(for: key, messageId: "fu-new")
        let outcome = ledger.clearSession(key, watermark: watermark, existingMessages: [])
        #expect(!outcome.shouldClearFollowUps)
        let preClearInvalidated = ledger.endFollowUpAction(preClearToken, for: key)
        let postClearInvalidated = ledger.endFollowUpAction(postClearToken, for: key)
        #expect(preClearInvalidated)
        #expect(!postClearInvalidated)
    }

    @Test("D4-06: retried /clear request reuses original watermark so post-attempt-1 messages survive")
    func retriedClearRequestReusesOriginalClearWatermark() {
        var ledger = ThreadStateLedger()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let preMsg = makeMessage(id: "m-pre", content: "old", timestamp: "2026-12-09T09:59:00Z")
        ledger.markLiveWrite(preMsg, for: key, at: t0)

        // Attempt 1 captures and pins the watermark for clientMessageId "cid-clear".
        let wm1 = ledger.captureOrReuseClearWatermark(
            for: key,
            clientMessageId: "cid-clear",
            existingMessages: [preMsg],
            at: t0
        )

        // Between attempt 1 and retry attempt 2, a new message arrives after server clear.
        let postMsg = makeMessage(id: "m-post", content: "after clear", timestamp: "2026-12-09T10:00:05Z")
        ledger.markLiveWrite(postMsg, for: key, at: t0.addingTimeInterval(5))

        // Attempt 2 reuses the ORIGINAL pinned watermark (does NOT fold m-post into preClearMessageIds!).
        let wm2 = ledger.captureOrReuseClearWatermark(
            for: key,
            clientMessageId: "cid-clear",
            existingMessages: [preMsg, postMsg],
            at: t0.addingTimeInterval(6)
        )
        #expect(wm2 == wm1)
        let outcome = ledger.clearSession(key, watermark: wm2, existingMessages: [preMsg, postMsg], at: t0.addingTimeInterval(7))
        #expect(outcome.preservedMessages.map(\.id) == ["m-post"])
        ledger.discardClearWatermark(for: "cid-clear")
    }
}
