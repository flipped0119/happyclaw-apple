import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("Chat message reconciliation")
struct ChatMessageReconcilerTests {
    private typealias R = ChatMessageReconciler
    private let key = "ws#agent:s1"
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func row(
        _ id: String, _ text: String = "answer", assistant: Bool = true, run: String? = nil,
        kind: String? = nil, client: String? = nil, ts: String = "02"
    ) -> ChatMessage {
        ChatMessage(
            id: id, chatJid: key, sender: assistant ? "assistant" : "u", senderName: "name",
            content: text, timestamp: ts, isFromMe: assistant, deliveryRunId: run,
            clientMessageId: client, sourceKind: kind
        )
    }

    @Test func streamSnapshotRequiresLiveRun() {
        #expect(R.shouldRestoreStreamSnapshot(runId: "r", activeRunId: "r", runnerState: nil))
        #expect(!R.shouldRestoreStreamSnapshot(runId: "old", activeRunId: "r", runnerState: "running"))
        for id: String? in [nil, ""] {
            #expect(R.shouldRestoreStreamSnapshot(runId: id, activeRunId: nil, runnerState: "running"))
            #expect(!R.shouldRestoreStreamSnapshot(runId: id, activeRunId: "r", runnerState: "idle"))
        }
    }

    @Test func terminalSettlementRequiresKnownRunOwnershipWhenPriorRunUnsettled() {
        for missing: String? in [nil, "", "  \n"] {
            let terminal = row("late", run: missing)
            let blocked = R.activeRunSettlement(for: terminal, activeRunId: "run-2", allowUntaggedMatch: false)
            #expect(blocked.finishesReply && !blocked.matchesCurrentRun && !blocked.settlesActiveRun)
            let singleRun = R.activeRunSettlement(for: terminal, activeRunId: "run-2", allowUntaggedMatch: true)
            #expect(singleRun.finishesReply && singleRun.matchesCurrentRun && singleRun.settlesActiveRun)
            let untaggedLiveBlocked = R.activeRunSettlement(for: terminal, activeRunId: nil, hasActiveTurn: true, allowUntaggedMatch: false)
            #expect(untaggedLiveBlocked.finishesReply && !untaggedLiveBlocked.matchesCurrentRun && !untaggedLiveBlocked.settlesActiveRun)
            #expect(R.activeRunSettlement(for: terminal, activeRunId: nil, hasActiveTurn: true, allowUntaggedMatch: true).settlesActiveRun)
            #expect(R.activeRunSettlement(for: terminal, activeRunId: nil, hasActiveTurn: false, allowUntaggedMatch: false).settlesActiveRun)
            #expect(R.activeRunSettlement(for: terminal, activeRunId: "", hasActiveTurn: false, allowUntaggedMatch: false).settlesActiveRun)
        }
        #expect(R.activeRunSettlement(for: row("current", run: "run-2"), activeRunId: "run-2", allowUntaggedMatch: false).settlesActiveRun)
    }

    @Test func terminalSourcesAndRunSettlement() {
        for kind: String? in [nil, "", "sdk_final", "proactive_sdk_fallback", "interrupt_partial",
                              "overflow_partial", "compact_partial", "scheduled_task_result", "legacy"] {
            #expect(R.isTerminalAssistantSourceKind(kind))
        }
        for kind in ["commentary", "tool_result"] {
            #expect(!R.isTerminalAssistantSourceKind(kind))
        }
        let scheduled = row("s", kind: "scheduled_task_result")
        let result = R.activeRunSettlement(for: scheduled, activeRunId: "r")
        #expect(result.isScheduledResult && result.finishesReply && result.matchesCurrentRun)
        #expect(!result.settlesActiveRun)
        #expect(!R.activeRunSettlement(for: row("x", run: "other"), activeRunId: "r").settlesActiveRun)
        #expect(R.activeRunSettlement(for: row("x", run: ""), activeRunId: "r").settlesActiveRun)
        #expect(!R.activeRunSettlement(for: row("x", run: ""), activeRunId: "r", allowUntaggedMatch: false).settlesActiveRun)
        let rows = [row("a"), row("reply-x"), row("u", assistant: false), row("c", kind: "commentary")]
        #expect(R.latestPersistedTerminalAssistantMessageId(in: rows) == "a")
    }

    @Test func replacementRequiresCompatibleTerminalAssistant() {
        let synthetic = row("reply-r", run: "r")
        for invalid in [row("u", assistant: false), row("c", kind: "commentary"),
                        row("s", kind: "scheduled_task_result"), row("a", run: "other")] {
            #expect(!R.canReplaceSyntheticReply(synthetic: synthetic, incoming: invalid))
        }
        for valid in [row("a", run: "r"), row("a"), row("a", run: "")] {
            #expect(R.canReplaceSyntheticReply(synthetic: synthetic, incoming: valid))
        }
    }

    @Test func identityPrioritizesRunThenTurnThenTrimmedContent() {
        let a = row("a", run: "r").with { $0.turnId = "turn" }
        #expect(R.messagesRepresentSameAssistantReply(a, row("b", "other", run: "r")))
        let mismatch = row("b", run: "s").with { $0.turnId = "turn" }
        #expect(!R.messagesRepresentSameAssistantReply(a, mismatch))
        let turn = row("b", "other").with { $0.turnId = "turn" }
        #expect(R.messagesRepresentSameAssistantReply(a, turn))
        #expect(!R.messagesRepresentSameAssistantReply(a, turn.with { $0.turnId = "different" }))
        #expect(R.messagesRepresentSameAssistantReply(a, row("b", " answer\n")))
        #expect(!R.messagesRepresentSameAssistantReply(row("a", ""), row("b", " ")))
    }

    @Test func syntheticMatchingIsLimitedToUnambiguousTail() {
        let a = row("reply-a", "alpha")
        let b = row("reply-b", "beta")
        #expect(R.matchingSyntheticReplyIndex(for: row("x", " beta "), in: [a, b]) == 1)
        #expect(R.matchingSyntheticReplyIndex(for: row("x", "alphabet"), in: [a, b]) == 0)
        #expect(R.matchingSyntheticReplyIndex(for: row("x", "al"), in: [a, row("reply-c", "also")]) == nil)
        #expect(R.matchingSyntheticReplyIndex(for: row("x"), in: [b]) == 0)
        #expect(R.matchingSyntheticReplyIndex(for: row("x"), in: [a, b]) == nil)
        #expect(R.matchingSyntheticReplyIndex(for: row("x", "alpha"), in: [a, row("u", assistant: false)]) == nil)
    }

    @Test func mergePreservesMetadataButAlwaysTakesIncomingTimestamp() {
        var old = row("old", run: "r", kind: "legacy", client: "cid")
        old.turnId = "turn"
        old.hasTrace = true
        old.deliveryMode = "queue"
        old.deliveryStatus = "released"
        old.deliveryUpdatedAt = "03"
        old.finalizationReason = "done"
        old.steps = [StreamingStep(id: "old", kind: .tool, at: 1)]
        old.attachments = [MessageAttachment(data: "old")]
        old.workflowRuns = []
        old.ingestSequence = 9
        var incoming = row("new", "", ts: "")
        incoming.steps = []
        incoming.attachments = []
        var expected = old
        expected.id = "new"
        expected.timestamp = ""
        #expect(R.mergeMessage(incoming: incoming, existing: old) == expected)
        incoming.content = "final"
        incoming.steps = [StreamingStep(id: "new", kind: .thinking, at: 2)]
        incoming.attachments = [MessageAttachment(data: "new")]
        let merged = R.mergeMessage(incoming: incoming, existing: old)
        #expect(merged.content == "final")
        #expect(merged.attachments == incoming.attachments)
        #expect(merged.steps == incoming.steps)
    }

    @Test func monotonicClock() throws {
        let server = now.addingTimeInterval(10)
        let timestamp = R.monotonicTimestamp(after: HCISO8601.plain.string(from: server), now: now)
        let parsed = try #require(HCISO8601.date(from: timestamp))
        let delta = parsed.timeIntervalSinceReferenceDate - server.timeIntervalSinceReferenceDate
        #expect(abs(delta - 0.001) < 0.00001)
        for previous: String? in [nil, "invalid", HCISO8601.fractional.string(from: now.addingTimeInterval(-1))] {
            #expect(R.monotonicTimestamp(after: previous, now: now) == HCISO8601.fractional.string(from: now))
        }
    }

    private func receive(
        _ message: ChatMessage, into rows: [ChatMessage] = [], active: String? = nil,
        pending: [String: PendingOutgoingMessage] = [:]
    ) -> R.IncomingReconciliationResult {
        R.reconcileIncomingMessage(
            message, into: rows, currentSyntheticReplyId: active,
            pendingOutgoing: pending, sessionKey: key, currentUserId: "u"
        )
    }

    @Test func incomingRowsAndSyntheticTracking() {
        let duplicate = receive(row("x", ""), into: [row("x")])
        #expect(duplicate.messages == [row("x")])
        #expect(duplicate.unmatchedAssistantMessageIdUpdate == .unchanged)
        let a = row("reply-a", run: "a")
        let b = row("reply-b", run: "b")
        let final = row("x", run: "b")
        let result = receive(final, into: [a, b], active: b.id)
        #expect(result.messages == [a, final])
        #expect(result.replacedErrorId == R.IDReplacement(from: b.id, to: final.id))
        #expect(result.syntheticReplyIdUpdate == .set(a.id))
        #expect(receive(final, into: [b], active: b.id).syntheticReplyIdUpdate == .clear)
        #expect(receive(final).unmatchedAssistantMessageIdUpdate == .set("x"))
        #expect(receive(row("s", kind: "scheduled_task_result")).unmatchedAssistantMessageIdUpdate == .unchanged)
    }

    @Test func optimisticMergeAndOutboxActions() {
        let local = row("local-x", assistant: false, client: "cid")
        let echo = row("server", assistant: false, client: "cid")
        let result = receive(echo.with { $0.content = "" }, into: [local])
        #expect(result.messages == [echo])
        #expect(result.syntheticReplyIdUpdate == .clear)
        #expect(result.unmatchedAssistantMessageIdUpdate == .clear)
        var pending = PendingOutgoingMessage(
            id: "cid", sessionKey: key, content: echo.content, attachments: [], mode: .queue,
            timestamp: "01", createdAt: now, isSending: true, hasDispatched: true
        )
        #expect(receive(echo, pending: ["cid": pending]).outboxAction == .acknowledge(clientMessageId: "cid"))
        let foreignClient = row("server-foreign", assistant: false, client: "other-cid")
        #expect(receive(foreignClient, pending: ["cid": pending]).outboxAction == .none)
        let legacy = row("server", assistant: false)
        #expect(receive(legacy, pending: ["cid": pending]).outboxAction == .hideUntaggedEcho(pendingId: "cid"))
        pending.hasDispatched = false
        #expect(receive(legacy, pending: ["cid": pending]).outboxAction == .none)
    }

    @Test func agentReplyOutcomes() {
        let final = row("server", run: "r")
        let merged = R.reconcileAgentReply(
            chatJid: key, text: "draft", runId: "r", steps: nil, into: [final],
            unmatchedAssistantMessageId: final.id, now: now
        )
        #expect(merged.outcome == .mergedIntoUnmatched(existingId: final.id))
        #expect(merged.messages.first?.content == final.content)
        #expect(merged.shouldPersistCache && !merged.shouldRecordLiveArrival)
        #expect(merged.unmatchedAssistantMessageIdUpdate == .clear)
        #expect(merged.replacedErrorId == R.IDReplacement(from: "reply-r", to: "server"))
        let first = R.reconcileAgentReply(
            chatJid: key, text: "draft", runId: nil, steps: nil, into: [],
            unmatchedAssistantMessageId: nil, fallbackSyntheticId: "reply-r", now: now
        )
        #expect(first.outcome == .appendedSynthetic(id: "reply-r"))
        #expect(first.shouldRecordLiveArrival && !first.shouldPersistCache)
        let updated = R.reconcileAgentReply(
            chatJid: key, text: "final", runId: "r", steps: nil, into: first.messages,
            unmatchedAssistantMessageId: nil, now: now
        )
        #expect(updated.outcome == .updatedExistingSynthetic(id: "reply-r"))
        #expect(updated.messages == [updated.syntheticMessage])
        #expect(updated.syntheticReplyIdUpdate == .set("reply-r"))
    }

    @Test func ticketsLiveWritesAndTombstones() {
        var ledger = ThreadStateLedger()
        let stale = ledger.beginFetch(for: key, at: now)
        let latest = ledger.beginFetch(for: key, at: now)
        let live = row("live")
        let deleted = row("deleted")
        let later = now.addingTimeInterval(1)
        ledger.markLiveWrite(live, for: key, at: later)
        ledger.addTombstone(deleted.id, for: key, at: later)
        let result = R.reconcileLatestMessagesPage(
            fresh: [deleted, row("tail")], hasMore: false, existing: [live, deleted, row("recent")],
            sessionKey: key, ledger: &ledger, requestedAt: now, now: later, ticket: latest,
            recentWebSocketMessageIds: ["tail", "recent"]
        )
        #expect(Set(result.messages.map(\.id)) == ["live", "tail", "recent"])
        #expect(result.nextRecentWebSocketMessageIds == ["recent"])
        #expect(result.lostMessages.isEmpty)
        let ignored = R.reconcileLatestMessagesPage(
            fresh: [], hasMore: false, existing: result.messages, sessionKey: key,
            ledger: &ledger, requestedAt: now, now: later, ticket: stale
        )
        #expect(ignored.isStale && !ignored.shouldEnqueuePageCommit)
        #expect(ignored.messages == result.messages)
    }

    @Test func emptyPageClearsOnlyStaleHistory() {
        var ledger = ThreadStateLedger()
        let clear = R.reconcileLatestMessagesPage(
            fresh: [], hasMore: true, existing: [row("old")], sessionKey: key, ledger: &ledger,
            requestedAt: now, now: now, unmatchedAssistantMessageId: "old", recentWebSocketMessageIds: ["old"]
        )
        #expect(clear.messages.isEmpty && clear.dropped == ["old"])
        #expect(clear.cacheDirective == .evictAndReplaceAll && clear.shouldEnqueuePageCommit)
        #expect(clear.shouldClearUnmatchedAssistantMessageId && !clear.nextHasMore)
        #expect(clear.nextRecentWebSocketMessageIds == nil)
        let kept = R.reconcileLatestMessagesPage(
            fresh: [], hasMore: false, existing: [row("live")], sessionKey: key,
            ledger: &ledger, requestedAt: now, now: now, inFlightLiveIds: ["live"]
        )
        #expect(kept.messages == [row("live")])
        #expect(kept.cacheDirective == .persist && !kept.shouldEnqueuePageCommit)
    }

    @Test func historyOverlapAndSyntheticReplacement() {
        var ledger = ThreadStateLedger()
        let old = row("old", ts: "01")
        let overlap = row("overlap")
        let synthetic = row("reply-r", run: "r", ts: "03")
        let final = row("server", run: "r", ts: "03")
        let result = R.reconcileLatestMessagesPage(
            fresh: [overlap, final], hasMore: true, existing: [old, overlap, synthetic], sessionKey: key,
            ledger: &ledger, requestedAt: now, now: now, activeSyntheticId: synthetic.id, previousHasMore: false
        )
        #expect(result.messages == [old, overlap, final])
        #expect(result.replacedErrorIds == [R.IDReplacement(from: synthetic.id, to: final.id)])
        #expect(result.shouldClearSyntheticReplyId && !result.nextHasMore)
        #expect(result.cacheDirective == .persist && result.shouldEnqueuePageCommit)
    }

    @Test func scratchMergeSortsTiesAndClearsOnlyTargetTracking() {
        let ledger = ThreadStateLedger()
        let rows = [row("z"), row("a")]
        let unchanged = R.mergeMessageLists(fresh: [], existing: rows, ledger: ledger, now: now)
        #expect(unchanged.messages == rows)
        let merged = R.mergeMessageLists(
            fresh: rows, existing: [], sessionKey: key, ledger: ledger, now: now,
            syntheticReplyIdBySessionKey: [key: "reply-a", "other": "reply-b"]
        )
        #expect(merged.messages.map(\.id) == ["a", "z"])
        #expect(merged.clearedSyntheticSessionKeys == [key])
        #expect(ledger.canHydrateCache(for: key, existing: nil))
    }

    @Test func followUpsAndAppend() throws {
        let user = row("u", assistant: false, run: "r")
        let transition = FollowUpTransition(id: "u", deliveryStatus: "released", deliveryUpdatedAt: "03")
        #expect(R.applyFollowUpTransition(transition, to: []) == nil)
        let rows = try #require(R.applyFollowUpTransition(transition, to: [user]))
        #expect(rows.first?.displayTimestamp == "03")
        #expect(rows.first?.deliveryRunId == "r")
        let item = QueuedFollowUp(id: "u", chatJid: key, sender: "u", senderName: "name", content: "edit", timestamp: "02")
        let edited = try #require(R.syncFollowUpContent([item], into: rows))
        #expect(edited.first?.content == "edit")
        #expect(R.syncFollowUpContent([item], into: edited) == nil)
        let duplicate = R.appendMessageIfNeeded(user, to: edited)
        #expect(!duplicate.appended && duplicate.shouldClearAssistantTracking)
        #expect(duplicate.messages == edited)
        let appended = R.appendMessageIfNeeded(row("a"), to: edited)
        #expect(appended.appended && !appended.shouldClearAssistantTracking)
    }

    @Test func idlePriorityAndRecentWindow() {
        let keys = ["d", "b", "c", "a", "z"]
        #expect(R.selectIdleTransitionSyncKeys(idleTransitionKeys: keys, activeSessionKey: "z") == ["z", "a", "b", "c"])
        #expect(R.selectIdleTransitionSyncKeys(idleTransitionKeys: keys, activeSessionKey: nil) == ["a", "b", "c"])
        var recent: [String] = []
        for i in 0..<18 { recent = R.recordRecentWebSocketMessage(id: String(i), in: recent) }
        #expect(recent == (2..<18).map { String($0) })
        recent = R.recordRecentWebSocketMessage(id: "2", in: recent)
        #expect(recent.count == 16 && recent.last == "2")
    }
}

extension ChatMessageReconcilerTests {
    @Test func syntheticRunNeverClaimsPersistedTurnId() {
        for delivery: String? in [nil, "", "  ", "run-1"] {
            let late = row("late", "older answer", run: delivery).with { $0.turnId = "run-2" }
            for hint: String? in [nil, late.id] {
                let result = R.reconcileAgentReply(
                    chatJid: key, text: "new draft", runId: "run-2", steps: nil,
                    into: [late], unmatchedAssistantMessageId: hint, now: now
                )
                #expect(result.outcome == .appendedSynthetic(id: "reply-run-2"))
                #expect(result.messages.first == late)
                #expect(result.messages.last?.content == "new draft")
                #expect(result.syntheticMessage.turnId == nil)
                #expect(result.syntheticMessage.deliveryRunId == "run-2")
            }
        }
    }

    @Test func untaggedAgentReplyStillMergesTrackedLegacyContent() {
        let row = row("legacy", "final")
        let result = R.reconcileAgentReply(
            chatJid: key, text: "final", runId: nil, steps: nil, into: [row],
            unmatchedAssistantMessageId: row.id, now: now
        )
        #expect(result.outcome == .mergedIntoUnmatched(existingId: row.id))
        #expect(result.messages.map(\.id) == [row.id])
    }

    @Test func partialStreamMatchHandlesLostPrefixAndMiddleHoleWithoutMatchingShortClosers() {
        let full = """
        | **#374** | `perf-screenshot-deprio-ocr` | 实拍优先 + OCR 80 图对抗集零回退提速 A/B |

        *(叠加正在跑的 `#370`、`#371`、`#372`，目前共 5 路后台并行推进，各路回流后统一做验证与 `codex_review`。)*
        """
        #expect(R.isPartialStreamMatch("推进，各路回流后统一做验证与 `codex_review`。)*", of: full))
        let withMiddleHole = """
        -deprio-ocr` | 实拍优先 + OCR 80 图对抗集零回退提速 A/B |

        *(叠加正在推进，各路回流后统一做验证与 `codex_review`。)*
        """
        #expect(R.isPartialStreamMatch(withMiddleHole, of: full))
        // Short generic closers (< 16 chars) must NOT match as suffixes of unrelated long replies.
        #expect(!R.isPartialStreamMatch("Done.", of: "Finished deploying the build. Done."))
        #expect(!R.isPartialStreamMatch("codex_review。", of: "前缀不同但结尾恰好是 codex_review。"))
        #expect(R.isPartialStreamMatch("Done.", of: "Done."))

        // Multi-line replies with matching header and footer but different middle conclusions must NOT match.
        let fullThreeLine = """
        ## 验收总结报告（第一批次）
        全部 12 项核心用例已在真实设备上回归通过，未发现内存泄漏或崩溃。
        各路回流后统一做模拟器截图验收及 `codex_review`。
        """
        let differentMiddle = """
        ## 验收总结报告（第一批次）
        发现 3 个严重阻断缺陷需要立即回滚并重新排查构建产物。
        各路回流后统一做模拟器截图验收及 `codex_review`。
        """
        #expect(!R.isPartialStreamMatch(differentMiddle, of: fullThreeLine))

        // Short conflicting middle lines (< 16 chars) must also prevent false multi-line matches.
        let shortPass = """
        ## 验收总结报告（第一批次）
        全部通过
        各路回流后统一做模拟器截图验收及 `codex_review`。
        """
        let shortFail = """
        ## 验收总结报告（第一批次）
        测试全部失败
        各路回流后统一做模拟器截图验收及 `codex_review`。
        """
        #expect(!R.isPartialStreamMatch(shortPass, of: shortFail))

        // Conflicting prefixes before a matching 16+ char tail on the last line must NOT match.
        let failReport = """
        Deployment status report
        FAIL: please review the attached logs
        """
        let passReport = """
        Deployment status report
        PASS: please review the attached logs
        """
        #expect(!R.isPartialStreamMatch(failReport, of: passReport))
    }

    @Test func matchingSyntheticReplyIndexMatchesLostPrefixSuffixUniquely() {
        let full = "已把剩余无人跟进的高价值独立工单全部分派出去，各路回流后统一做模拟器截图验收及 `codex_review`。"
        let tailSynthetic = row("reply-run-1", "模拟器截图验收及 `codex_review`。", run: "run-1")
        let persisted = row("msg-1", full)
        #expect(R.matchingSyntheticReplyIndex(for: persisted, in: [tailSynthetic], allowSingletonFallback: false) == 0)

        // One-way coverage in reconcileAgentReply: a shorter unmatched message ("OK") must NOT
        // swallow a longer new agent_reply ("OK, here is the complete implementation plan.").
        let shortPersisted = row("msg-ok", "OK")
        let longerReply = R.reconcileAgentReply(
            chatJid: key,
            text: "OK, here is the complete implementation plan.",
            runId: "run-long",
            steps: nil,
            into: [shortPersisted],
            unmatchedAssistantMessageId: shortPersisted.id
        )
        #expect(longerReply.messages.map(\.id) == ["msg-ok", "reply-run-long"])
        #expect(longerReply.messages.last?.content == "OK, here is the complete implementation plan.")

        // Strict non-prefix tail matcher rejects prefixes, exact copies, and short closers.
        let prefix = "已把剩余无人跟进的高价值独立工单全部分派出去"
        #expect(!R.isStrictTailPartialStreamMatch(prefix, of: full))
        #expect(!R.isStrictTailPartialStreamMatch(full, of: full))
        #expect(!R.isStrictTailPartialStreamMatch("codex_review。", of: full))
        #expect(R.isStrictTailPartialStreamMatch("模拟器截图验收及 `codex_review`。", of: full))
    }
}
