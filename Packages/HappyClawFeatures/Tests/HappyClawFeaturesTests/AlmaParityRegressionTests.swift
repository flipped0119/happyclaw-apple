import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

@Suite("Alma Parity Regressions: SendKey Identity, Ledger Fencing & 120Hz Hot-Path Guards")
@MainActor
struct AlmaParityRegressionTests {
    private func makeStore(clock: (@Sendable () -> Date)? = nil) -> AppStore {
        let suite = TestDefaults.suite(named: "alma-parity-\(UUID().uuidString)") ?? .standard
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: suite,
            cloudStore: InMemoryKeyValueCloudStore(),
            now: clock,
            autoRestore: false,
            enableWebSocket: false,
            persistsSessionState: false
        )
        return store
    }

    // MARK: - Task 1: SendKey Unity & Double-Animation Prevention (Alma PM-364)

    @Test("Pending optimistic bubble swapped for server row keeps rowKey, skips second entrance animation, and preserves fold state")
    func optimisticToServerSwapKeepsRowIdentityAndSkipsSecondAnimation() {
        let sessionKey = "ws#agent:s1"
        let clientId = "cid-abc-123"
        let now = Date(timeIntervalSince1970: 1_700_001_000)
        let ts = HCISO8601.plain.string(from: now)

        let pending = PendingOutgoingMessage(
            id: clientId,
            sessionKey: sessionKey,
            content: String(repeating: "长用户消息内容 ", count: 40),
            attachments: [],
            mode: .queue,
            timestamp: ts,
            createdAt: now,
            isSending: true
        )
        let optimisticMessage = pending.message(sender: "u1", senderName: "Me")
        let priorMessage = ChatMessage(
            id: "m0",
            chatJid: sessionKey,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "hello",
            timestamp: HCISO8601.plain.string(from: now.addingTimeInterval(-60)),
            isFromMe: true
        )

        var freshRows = ChatFreshRows()
        freshRows.observe(ChatRowKeys.keyed([priorMessage]).map(\.id), sessionKey: sessionKey)

        // Frame 1: optimistic bubble enters at the tail → animates once.
        let optimisticTimeline = [priorMessage, optimisticMessage]
        let firstFresh = freshRows.freshIds(
            in: optimisticTimeline,
            sessionKey: sessionKey,
            isPending: { $0 == clientId },
            now: now
        )
        let expectedRowKey = optimisticMessage.sendKey
        #expect(expectedRowKey == "client:\(clientId)")
        #expect(firstFresh == [expectedRowKey])

        // Mark observed and expand the long user bubble under its stable rowKey.
        freshRows.observe(ChatRowKeys.keyed(optimisticTimeline).map(\.id), sessionKey: sessionKey)
        let rowUI = ChatRowUIStateStore()
        let bubbleKey = ChatRowUIStateStore.key(scope: expectedRowKey, part: "userBubble")
        rowUI.set(bubbleKey, true)

        // Frame 2: server confirms and replaces id with `srv-msg-88` keeping `clientMessageId == clientId`.
        let serverMessage = ChatMessage(
            id: "srv-msg-88",
            chatJid: sessionKey,
            sender: "u1",
            senderName: "Me",
            content: pending.content,
            timestamp: HCISO8601.plain.string(from: now.addingTimeInterval(0.3)),
            isFromMe: false,
            clientMessageId: clientId
        )
        let settledTimeline = [priorMessage, serverMessage]

        // Entrance animation MUST NOT play a second time.
        let secondFresh = freshRows.freshIds(
            in: settledTimeline,
            sessionKey: sessionKey,
            isPending: { _ in false },
            now: now.addingTimeInterval(0.5)
        )
        #expect(secondFresh.isEmpty)

        // Fold state under `serverMessage.sendKey` remains expanded.
        #expect(rowUI.isOn(ChatRowUIStateStore.key(scope: serverMessage.sendKey, part: "userBubble")))

        // Mac table diff treats the swap as an in-place reload, NOT remove + insert.
        let oldTableRows = ChatTableRow.timeline(
            messages: optimisticTimeline,
            state: { _ in ChatMessageRowState() },
            showsLoadOlder: false, isLoadingOlder: false,
            showsConnectionWarning: false, showsLiveTurn: false, error: nil
        )
        let newTableRows = ChatTableRow.timeline(
            messages: settledTimeline,
            state: { _ in ChatMessageRowState() },
            showsLoadOlder: false, isLoadingOlder: false,
            showsConnectionWarning: false, showsLiveTurn: false, error: nil
        )
        let tableDiff = ChatTableUpdate.between(oldTableRows, newTableRows)
        #expect(tableDiff.removed.isEmpty)
        #expect(tableDiff.inserted.isEmpty)
        #expect(!tableDiff.reloaded.isEmpty)

        // iOS collection diff keeps identical itemIDs (no structural snapshot delete+insert).
        let oldCollectionIDs = ChatCollectionLayoutInput(
            isLoadingPlaceholder: false,
            messageIds: ChatRowKeys.keyed(optimisticTimeline).map(\.id),
            showsLiveTurn: false, hasOlderMessages: false, showsLiveNotice: false, chatError: nil
        ).itemIDs()
        let newCollectionIDs = ChatCollectionLayoutInput(
            isLoadingPlaceholder: false,
            messageIds: ChatRowKeys.keyed(settledTimeline).map(\.id),
            showsLiveTurn: false, hasOlderMessages: false, showsLiveNotice: false, chatError: nil
        ).itemIDs()
        #expect(oldCollectionIDs == newCollectionIDs)
    }

    // MARK: - Task 1: AppStore End-to-End Ledger Fencing (Alma PM-011)

    @Test("AppStore rejects out-of-order fetch tickets, protects live writes, blocks stale SWR cache, and honors tombstones")
    func appStoreEndToEndLedgerFencing() async {
        final class ClockBox: @unchecked Sendable {
            var current = Date(timeIntervalSince1970: 1_700_002_000)
        }
        let clock = ClockBox()
        let store = makeStore(clock: { clock.current })
        let key = "ws#agent:s-fence"

        let m1 = ChatMessage(id: "m1", chatJid: key, sender: "u1", senderName: "Me", content: "q1", timestamp: "2026-12-26T00:00:01Z", isFromMe: false)
        let m2 = ChatMessage(id: "m2", chatJid: key, sender: "assistant", senderName: "HC", content: "a1", timestamp: "2026-12-26T00:00:02Z", isFromMe: true)
        let m3 = ChatMessage(id: "m3", chatJid: key, sender: "assistant", senderName: "HC", content: "live-a2", timestamp: "2026-12-26T00:00:03Z", isFromMe: true)

        // 1. Out-of-order FetchTicket: ticket1 starts earlier, ticket2 applies first with [m1, m2],
        //    then slow ticket1 lands with [m1] and must NOT roll back m2.
        let ticket1 = store.sharedData.threadLedger.beginFetch(for: key, at: clock.current)
        clock.current = clock.current.addingTimeInterval(1)
        let ticket2 = store.sharedData.threadLedger.beginFetch(for: key, at: clock.current)

        let after2 = store.reconcileLatestMessagesPage(fresh: [m1, m2], hasMore: false, for: key, ticket: ticket2)
        #expect(after2.map(\.id) == ["m1", "m2"])

        let afterStale1 = store.reconcileLatestMessagesPage(fresh: [m1], hasMore: false, for: key, ticket: ticket1)
        #expect(afterStale1.map(\.id) == ["m1", "m2"])
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m1", "m2"])

        // 2. Live write arrives AFTER ticket3 started → ticket3's older snapshot must preserve m3.
        clock.current = clock.current.addingTimeInterval(1)
        let ticket3 = store.sharedData.threadLedger.beginFetch(for: key, at: clock.current)
        clock.current = clock.current.addingTimeInterval(1)
        store.applyCommittedSocketEvent(.newMessage(chatJid: key, message: m3))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m1", "m2", "m3"])

        let after3 = store.reconcileLatestMessagesPage(fresh: [m1, m2], hasMore: false, for: key, ticket: ticket3)
        #expect(after3.map(\.id) == ["m1", "m2", "m3"])

        // 3. Tombstone: deleting m2 via WS prevents a later stale snapshot from resurrecting m2.
        clock.current = clock.current.addingTimeInterval(1)
        store.applyCommittedSocketEvent(.messageDeleted(chatJid: key, messageId: "m2"))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m1", "m3"])

        clock.current = clock.current.addingTimeInterval(1)
        let ticket4 = store.sharedData.threadLedger.beginFetch(for: key, at: clock.current)
        let after4 = store.reconcileLatestMessagesPage(fresh: [m1, m2, m3], hasMore: false, for: key, ticket: ticket4)
        #expect(after4.map(\.id) == ["m1", "m3"])

        // 4. Delayed SWR cache hydration cannot overwrite live messages or resurrect tombstoned rows.
        let keyFresh = "ws#agent:s-cache-race"
        let liveMsg = ChatMessage(id: "live-only", chatJid: keyFresh, sender: "u1", senderName: "Me", content: "live", timestamp: "2026-12-26T00:00:05Z", isFromMe: false)
        let staleCacheMsg = ChatMessage(id: "stale-disk", chatJid: keyFresh, sender: "u1", senderName: "Me", content: "old", timestamp: "2026-12-26T00:00:01Z", isFromMe: false)

        await store.hydrateCachedMessagesAsync(for: keyFresh) { _, _ in
            // Simulate a live WS message arriving while disk cache load was in flight.
            await MainActor.run {
                store.applyCommittedSocketEvent(.newMessage(chatJid: keyFresh, message: liveMsg))
            }
            return [staleCacheMsg]
        }
        #expect(store.messagesBySessionKey[keyFresh]?.map(\.id) == ["live-only"])
    }

    // MARK: - Task 2: 120Hz Performance Hot-Path Regression Tests

    @Test("ChatMessageMenuMetadataCache avoids redundant regex and Markdown scans across repeated row builds")
    func menuMetadataCacheMemoizesExpensiveScans() {
        ChatMessageMenuMetadataCache.shared.removeAll()
        let content = """
        请参考 https://example.com/docs/guide 以及 `Sources/App/Main.swift` 的实现。
        """
        var fileRefScanCount = 0
        let first = ChatMessageMenuMetadataCache.shared.metadata(for: content) { text in
            fileRefScanCount += 1
            return ChatMessageRow.menuFileReferences(in: text)
        }
        for _ in 0..<10 {
            let repeated = ChatMessageMenuMetadataCache.shared.metadata(for: content) { text in
                fileRefScanCount += 1
                return ChatMessageRow.menuFileReferences(in: text)
            }
            #expect(repeated == first)
        }
        #expect(fileRefScanCount == 1)
        #expect(first.webLinks.map(\.absoluteString) == ["https://example.com/docs/guide"])

        ChatPlainLinkDetector.clearCache()
        _ = ChatMessageMenuMetadataCache.shared.metadata(for: content) { text in
            fileRefScanCount += 1
            return ChatMessageRow.menuFileReferences(in: text)
        }
        #expect(fileRefScanCount == 2)

        // >64 KB long split reply must ALSO stay cached across all part rows.
        let oversized = "参考链接 https://example.com/big\n" + String(repeating: "这是一段不含网页链接的长篇技术分析正文，用于验证超长回复菜单元数据缓存命中。\n", count: 800)
        #expect(oversized.utf8.count > 64_000)
        var oversizedScans = 0
        for _ in 0..<5 {
            _ = ChatMessageMenuMetadataCache.shared.metadata(for: oversized) { _ in
                oversizedScans += 1
                return []
            }
        }
        #expect(oversizedScans == 1)
    }

    @Test("ChatPlainLinkDetector single-pass UTF-8 pre-filter accurately detects explicit links and fast-rejects CJK prose")
    func plainLinkPrefilterAccuracy() {
        let plainCJK = String(repeating: "这是一段很长的中文回复，没有任何网页链接，只有代码文件名 README.md 和普通标点。", count: 50)
        #expect(ChatPlainLinkDetector.matches(in: plainCJK).isEmpty)

        let upperHTTPS = "访问 HTTPS://Example.COM/Path，继续说明"
        let matches = ChatPlainLinkDetector.matches(in: upperHTTPS)
        #expect(matches.count == 1)
        #expect(matches.first?.url.host?.lowercased() == "example.com")

        let mailto = "联系 mailto:support@example.com 获取帮助"
        #expect(ChatPlainLinkDetector.matches(in: mailto).count == 1)
    }

    @Test("Source guards: Chat list uses ChatRowKeys, StreamingTurnRow avoids duplicate hidden animations, Mac shell avoids @AppStorage")
    func performanceAndIdentitySourceGuards() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HappyClawFeaturesTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // HappyClawFeatures
            .appendingPathComponent("Sources/HappyClawFeatures")

        let messageList = try String(contentsOf: root.appendingPathComponent("Features/Chat/ChatFeatureView+MessageList.swift"), encoding: .utf8)
        #expect(messageList.contains("ChatRowKeys.keyedSlice(of: timeline"))
        #expect(!messageList.contains("ForEach(rendered)"))
        let vstackStart = try #require(messageList.range(of: "var chatContentVStack: some View"))
        let vstackEnd = try #require(messageList.range(of: "func swiftUIListContent"))
        let vstackSlice = String(messageList[vstackStart.lowerBound..<vstackEnd.lowerBound])
        #expect(vstackSlice.contains("ChatUsageLimitWaitBanner()"))
        #expect(vstackSlice.contains("ChatActiveRunnerBanner("))
        #expect(!vstackSlice.contains("store.runnerStates[key]"))
        #expect(!vstackSlice.contains("store.usageLimitWaits[key]"))

        let macShell = try String(contentsOf: root.appendingPathComponent("Shell/MacTelegramShellView.swift"), encoding: .utf8)
        #expect(!macShell.contains("@AppStorage("))

        let streamingRow = try String(contentsOf: root.appendingPathComponent("Features/Chat/Trace/StreamingTurnRow.swift"), encoding: .utf8)
        #expect(streamingRow.contains("EquatableStepsTraceLeaf"))
        let hiddenRange = try #require(streamingRow.range(of: ".background(alignment: .topLeading)"))
        let hiddenSlice = String(streamingRow[hiddenRange.lowerBound...].prefix(900))
        #expect(!hiddenSlice.contains("streamingIdentityHeader"))
        #expect(!hiddenSlice.contains("streamingElapsedTimer"))
    }

    // MARK: - GH #316: iOS Thinking & Stream-End Jitter Prevention

    @Test("GH #316: Terminal new_message clears runnerStates immediately and ChatActiveRunnerBanner never flashes across run start/end")
    func terminalNewMessageAndRunStartPreventRunnerBannerFlash() {
        let store = makeStore()
        let key = "ws#agent:s-jitter"

        // 1. run_started sets runnerStates = "running" AND synchronously marks liveTurnCell visible.
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        #expect(store.runnerStates[key] == "running")
        let liveVisibleOnStart = store.sharedData.liveTurnCell(for: key).turnState.isVisible
        #expect(liveVisibleOnStart == true)
        // Even before ChatLiveTurnObserver propagates `showsLiveTurn = true`, the banner stays hidden.
        #expect(ChatActiveRunnerBanner.shouldShow(
            runnerState: store.runnerStates[key],
            showsLiveTurn: false,
            liveTurnVisible: liveVisibleOnStart
        ) == false)

        // 2. Terminal new_message arrives before run_finished: clears reducer AND runnerStates together.
        let reply = ChatMessage(
            id: "srv-reply-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Final answer",
            timestamp: "2026-12-26T00:00:05Z",
            isFromMe: true,
            deliveryRunId: "run-1"
        )
        store.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply))
        #expect(store.runnerStates[key] == "idle")
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(ChatActiveRunnerBanner.shouldShow(
            runnerState: store.runnerStates[key],
            showsLiveTurn: false,
            liveTurnVisible: store.sharedData.liveTurnCell(for: key).turnState.isVisible
        ) == false)

        // 3. When a newer queued run (run-2) is already active, a late reply from run-1 must NOT
        //    clear run-2's reducer, liveTurn visibility, activeRunId, or runnerStates.
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-2"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "run-2 live text", runId: "run-2")
        ))
        let lateReplyFromRun1 = ChatMessage(
            id: "srv-reply-old",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Earlier run reply",
            timestamp: "2026-12-26T00:00:06Z",
            isFromMe: true,
            deliveryRunId: "run-1"
        )
        store.applyCommittedSocketEvent(.newMessage(chatJid: key, message: lateReplyFromRun1))
        #expect(store.runnerStates[key] == "running")
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.sharedData.liveTurnCell(for: key).turnState.isVisible == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "run-2 live text")

        // 4. Out-of-band `scheduled_task_result` (even with nil deliveryRunId) must NOT tear down run-2.
        let scheduledMsg = ChatMessage(
            id: "sched-out-of-band",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Cron report",
            timestamp: "2026-12-26T00:00:07Z",
            isFromMe: true,
            sourceKind: "scheduled_task_result"
        )
        store.applyCommittedSocketEvent(.newMessage(chatJid: key, message: scheduledMsg))
        #expect(store.runnerStates[key] == "running")
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.sharedData.liveTurnCell(for: key).turnState.isVisible == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "run-2 live text")
    }

    @Test("GH #316: Stream completion and same-sendKey replacement land flush without a competing 300ms animation")
    func streamEndAndSendKeySwapNeverAnimateBounce() {
        @MainActor
        final class RecordingAdapter: ChatListViewportAdapter {
            var bottomCalls: [Bool] = []
            var distanceFromBottom: CGFloat? = 0
            var measuredContentHeight: Int? = 800
            var viewportOverlapsContent: Bool? = true
            var hasVisibleRows: Bool = true
            func scrollToBottom(animated: Bool) { bottomCalls.append(animated) }
            func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {}
            func rebuildSurface() -> Bool { false }
            func isOnScreen(_ messageId: String) -> Bool { true }
            func isAnchorAligned(_ messageId: String) -> Bool { true }
            func topVisibleId(in messages: [ChatMessage]) -> String? { messages.first?.id }
            func resetMeasurements() {}
        }

        let key = "ws#agent:s-scroll-jitter"
        let adapter = RecordingAdapter()
        let controller = ChatScrollController()
        var currentMessages: [ChatMessage] = [
            ChatMessage(id: "u1", chatJid: key, sender: "u", senderName: "Me", content: "hi",
                        timestamp: "2026-12-26T00:00:01Z", isFromMe: false, clientMessageId: "cid-1")
        ]
        var streamingNow = false
        controller.attach(adapter)
        controller.environment = ChatScrollEnvironment(
            messages: { currentMessages },
            activeSessionKey: { key },
            hasTrailingNonMessageContent: { streamingNow },
            isStreaming: { streamingNow },
            initialPlacement: { _ in .bottom },
            rememberAnchor: { _, _ in },
            messagesForSession: { _ in currentMessages },
            reduceMotion: { false }
        )
        controller.handle(.mount(sessionKey: key))
        adapter.bottomCalls.removeAll()

        // Case A: optimistic user bubble swapped for server row (same sendKey) → animated: false.
        currentMessages = [
            ChatMessage(id: "srv-u1", chatJid: key, sender: "u", senderName: "Me", content: "hi",
                        timestamp: "2026-12-26T00:00:01Z", isFromMe: false, clientMessageId: "cid-1")
        ]
        controller.handle(.messagesArrived(oldTailId: "u1", newTailId: "srv-u1"))
        #expect(adapter.bottomCalls == [false])
        adapter.bottomCalls.removeAll()

        // Case B: stream starts → ends via `messagesArrived` BEFORE `streamingChanged(false)`.
        // Starting a stream must still scroll to bottom even if pre-stream distanceFromBottom == 0.
        streamingNow = true
        controller.handle(.streamingChanged(isStreaming: true))
        #expect(adapter.bottomCalls == [false])
        adapter.bottomCalls.removeAll()

        // Terminal reply lands and reducer already reset (`streamingNow == false`), before onChange(liveTurn).
        streamingNow = false
        currentMessages.append(
            ChatMessage(id: "a1", chatJid: key, sender: "assistant", senderName: "HC", content: "done",
                        timestamp: "2026-12-26T00:00:03Z", isFromMe: true)
        )
        controller.handle(.messagesArrived(oldTailId: "srv-u1", newTailId: "a1"))
        controller.handle(.streamingChanged(isStreaming: false))
        #expect(adapter.bottomCalls == [false])
        adapter.bottomCalls.removeAll()

        // After Case B settles, a later idle assistant message MUST NOT have its animation suppressed.
        currentMessages.append(
            ChatMessage(id: "a1-later", chatJid: key, sender: "assistant", senderName: "HC", content: "later idle",
                        timestamp: "2026-12-26T00:00:04Z", isFromMe: true)
        )
        controller.handle(.messagesArrived(oldTailId: "a1", newTailId: "a1-later"))
        #expect(adapter.bottomCalls == [true])
        adapter.bottomCalls.removeAll()

        // Case C: reverse SwiftUI onChange order (`streamingChanged(false)` BEFORE `messagesArrived`).
        streamingNow = true
        controller.handle(.streamingChanged(isStreaming: true))
        adapter.bottomCalls.removeAll()

        streamingNow = false
        controller.handle(.streamingChanged(isStreaming: false))
        currentMessages.append(
            ChatMessage(id: "a2", chatJid: key, sender: "assistant", senderName: "HC", content: "done 2",
                        timestamp: "2026-12-26T00:00:05Z", isFromMe: true)
        )
        controller.handle(.messagesArrived(oldTailId: "a1-later", newTailId: "a2"))
        #expect(adapter.bottomCalls == [false])
        adapter.bottomCalls.removeAll()

        // Case D: ordinary idle new message arrival still animates smoothly.
        currentMessages.append(
            ChatMessage(id: "u2", chatJid: key, sender: "u", senderName: "Me", content: "next",
                        timestamp: "2026-12-26T00:00:10Z", isFromMe: false)
        )
        controller.handle(.messagesArrived(oldTailId: "a2", newTailId: "u2"))
        #expect(adapter.bottomCalls == [true])
        adapter.bottomCalls.removeAll()

        // Case E: queued user message arriving right after `streamingChanged(false)` must NOT consume
        // suppression before the finished turn's assistant reply lands.
        streamingNow = true
        controller.handle(.streamingChanged(isStreaming: true))
        streamingNow = false
        controller.handle(.streamingChanged(isStreaming: false))
        adapter.bottomCalls.removeAll()

        currentMessages.append(
            ChatMessage(id: "u3-queued", chatJid: key, sender: "u", senderName: "Me", content: "follow-up",
                        timestamp: "2026-12-26T00:00:11Z", isFromMe: false)
        )
        controller.handle(.messagesArrived(oldTailId: "u2", newTailId: "u3-queued"))
        currentMessages.append(
            ChatMessage(id: "a3-settled", chatJid: key, sender: "assistant", senderName: "HC", content: "turn answer",
                        timestamp: "2026-12-26T00:00:12Z", isFromMe: true)
        )
        controller.handle(.messagesArrived(oldTailId: "u3-queued", newTailId: "a3-settled"))
        #expect(adapter.bottomCalls == [true, false])
    }

    @Test("Opus review regression: empty stream-end suppression expires after timeout window")
    func emptyStreamEndSuppressionExpiresOnManualClock() async {
        @MainActor
        final class RecordingAdapter: ChatListViewportAdapter {
            var bottomCalls: [Bool] = []
            var distanceFromBottom: CGFloat? = 0
            var measuredContentHeight: Int? = 800
            var viewportOverlapsContent: Bool? = true
            var hasVisibleRows: Bool = true
            func scrollToBottom(animated: Bool) { bottomCalls.append(animated) }
            func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {}
            func rebuildSurface() -> Bool { false }
            func isOnScreen(_ messageId: String) -> Bool { true }
            func isAnchorAligned(_ messageId: String) -> Bool { true }
            func topVisibleId(in messages: [ChatMessage]) -> String? { messages.first?.id }
            func resetMeasurements() {}
        }

        let key = "ws#agent:s-empty-stream"
        let clock = ManualTestClock()
        let adapter = RecordingAdapter()
        let controller = ChatScrollController(clock: clock)
        var currentMessages: [ChatMessage] = [
            ChatMessage(id: "u1", chatJid: key, sender: "u", senderName: "Me", content: "hi",
                        timestamp: "2026-12-26T00:00:01Z", isFromMe: false)
        ]
        var streamingNow = false
        controller.attach(adapter)
        controller.environment = ChatScrollEnvironment(
            messages: { currentMessages },
            activeSessionKey: { key },
            hasTrailingNonMessageContent: { streamingNow },
            isStreaming: { streamingNow },
            initialPlacement: { _ in .bottom },
            rememberAnchor: { _, _ in },
            messagesForSession: { _ in currentMessages },
            reduceMotion: { false }
        )
        controller.handle(.mount(sessionKey: key))
        streamingNow = true
        controller.handle(.streamingChanged(isStreaming: true))
        streamingNow = false
        controller.handle(.streamingChanged(isStreaming: false))
        #expect(controller.suppressNextTailAnimation == true)

        // Let the spawned timeout task register its sleep on the manual clock, then advance past 600ms.
        await clock.settle()
        await clock.advance(by: .milliseconds(ChatScrollController.streamEndAnimationSuppressionMs + 50))
        #expect(controller.suppressNextTailAnimation == false)

        adapter.bottomCalls.removeAll()
        currentMessages.append(
            ChatMessage(id: "sched-later", chatJid: key, sender: "assistant", senderName: "HC", content: "cron",
                        timestamp: "2026-12-26T00:05:00Z", isFromMe: true)
        )
        controller.handle(.messagesArrived(oldTailId: "u1", newTailId: "sched-later"))
        #expect(adapter.bottomCalls == [true])
    }

    @Test("Opus review regressions: chunked code fold uses rowKey scope and stale fetch never acknowledges pending outbox")
    func chunkedCodeFoldRowKeyScopeAndStaleFetchOutboxSafety() {
        // 1. Long assistant reply with `deliveryRunId`: toggleFold(scope: rowKey) must match
        //    collection list fold lookup & ChatCollectionCodeFold.request(for:parts:).
        let longCode = "```swift\n" + (1...240).map { "let lineNumber\($0) = computeStableRowValue(index: \($0), label: \"chunked-row-\($0)\")" }.joined(separator: "\n") + "\n```"
        let firstReply = ChatMessage(
            id: "srv-code-1",
            chatJid: "ws#agent:s-fold",
            sender: "assistant",
            senderName: "HC",
            content: "Intro paragraph before long code block.\n\n" + longCode + "\n\nOutro paragraph.",
            timestamp: "2026-12-26T00:00:01Z",
            isFromMe: true,
            deliveryRunId: "run-code"
        )
        let secondSameRun = ChatMessage(
            id: "srv-code-2",
            chatJid: "ws#agent:s-fold",
            sender: "assistant",
            senderName: "HC",
            content: "Second paragraph before long code block.\n\n" + longCode + "\n\nOutro paragraph.",
            timestamp: "2026-12-26T00:00:02Z",
            isFromMe: true,
            deliveryRunId: "run-code"
        )
        let keyed = ChatRowKeys.keyed([firstReply, secondSameRun])
        #expect(keyed.map(\.id) == ["run:run-code", "srv-code-2"])

        let parts1 = HCAnswerParts.cached(id: firstReply.id, content: firstReply.content)
        let parts2 = HCAnswerParts.cached(id: secondSameRun.id, content: secondSameRun.content)
        let partsByRowKey = [keyed[0].id: parts1, keyed[1].id: parts2]
        let rowUI = ChatRowUIStateStore()
        let firstBlock = parts1.compactMap { $0.code?.block }.first ?? 0

        ChatCodeChunkView.toggleFold(rowUI: rowUI, rowPin: nil, scope: keyed[0].id, block: firstBlock, expanding: true)
        let visible1 = ChatCollectionCodeFold.visibleParts(parts1) {
            rowUI.isCodeExpanded(ChatRowUIStateStore.key(scope: keyed[0].id, part: $0), fingerprint: $1)
        }
        let visible2 = ChatCollectionCodeFold.visibleParts(parts2) {
            rowUI.isCodeExpanded(ChatRowUIStateStore.key(scope: keyed[1].id, part: $0), fingerprint: $1)
        }
        #expect(visible1.count > visible2.count)
        let foldReq = ChatCollectionCodeFold.request(for: rowUI.lastFold, parts: partsByRowKey)
        #expect(foldReq != nil)
        #expect(foldReq?.header.owningMessageId == "run:run-code")

        // 2. Stale FetchTicket must NOT trigger `reconcilePendingEcho` and clear `pendingOutgoing`.
        let store = makeStore()
        let key = "ws#agent:s-stale-outbox"
        let pendingId = "cid-pending-keep"
        store.pendingOutgoing[pendingId] = PendingOutgoingMessage(
            id: pendingId,
            sessionKey: key,
            content: "still sending",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-26T00:00:02Z",
            isSending: true
        )
        let oldTicket = store.sharedData.threadLedger.beginFetch(for: key, at: Date(timeIntervalSince1970: 1_700_005_000))
        let newTicket = store.sharedData.threadLedger.beginFetch(for: key, at: Date(timeIntervalSince1970: 1_700_005_005))
        _ = store.reconcileLatestMessagesPage(fresh: [], hasMore: false, for: key, ticket: newTicket)

        let staleEcho = ChatMessage(
            id: "srv-stale-echo",
            chatJid: key,
            sender: "u1",
            senderName: "Me",
            content: "still sending",
            timestamp: "2026-12-26T00:00:02Z",
            isFromMe: false,
            clientMessageId: pendingId
        )
        _ = store.reconcileLatestMessagesPage(fresh: [staleEcho], hasMore: false, for: key, ticket: oldTicket)
        #expect(store.pendingOutgoing[pendingId] != nil)
    }
}
