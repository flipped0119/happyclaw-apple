import CoreGraphics
import Foundation
import HappyClawCore
@testable import HappyClawChatUI
import HappyClawKit
import SwiftUI
import Testing

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif

// MARK: - Cross-Platform HCResizeAnchor (1.5s Stabilization Window)

@Suite("FLP-496 ResizeAnchor & iPad Hardware Return")
struct FLP496CrossPlatformScrollAndReturnTests {
    @Test("HCResizeAnchor ignores initial width and sub-tolerance jitter without opening a window")
    func resizeAnchorInitialWidthDoesNotOpenWindowAndJitterIsIgnored() {
        var anchor = HCResizeAnchor()
        #expect(anchor.windowDuration == 1.5)
        #expect(!anchor.isStabilizing(at: 10.0))

        // Initial width only seeds `lastWidth`.
        let openedInitial = anchor.noteWidth(420, at: 10.0) { .bottom(distance: 0) }
        #expect(!openedInitial)
        #expect(anchor.lastWidth == 420)
        #expect(!anchor.isStabilizing(at: 10.0))

        // Jitter below 0.5pt does not open a resize window.
        let openedJitter = anchor.noteWidth(420.3, at: 10.2) { .bottom(distance: 0) }
        #expect(!openedJitter)
        #expect(!anchor.isStabilizing(at: 10.2))

        // Non-finite or non-positive widths are rejected safely.
        let nanOpened = anchor.noteWidth(.nan, at: 10.3) { .bottom(distance: 0) }
        let zeroOpened = anchor.noteWidth(0, at: 10.4) { .bottom(distance: 0) }
        #expect(!nanOpened)
        #expect(!zeroOpened)
        #expect(anchor.lastWidth == 420)
    }

    @Test("HCResizeAnchor locks original pre-resize target across live drags and suppresses buckets for 1.5s")
    func resizeAnchorLocksOriginalTargetAcrossLiveDragAndSuppressesBucketsForOnePointFiveSeconds() {
        var anchor = HCResizeAnchor()
        anchor.noteWidth(500, at: 1.0) { .row(id: "m10", offsetFromTop: 12) }

        // First resize locks the original anchor for [2.0, 3.5).
        let started = anchor.noteWidth(460, at: 2.0) { .row(id: "m10", offsetFromTop: 12) }
        #expect(started)
        #expect(anchor.isStabilizing(at: 2.0))
        #expect(anchor.shouldSuppressBucketReport(at: 3.49))
        #expect(anchor.activeTarget(at: 2.5) == .row(id: "m10", offsetFromTop: 12))

        // Consecutive live-resize frame extends the deadline WITHOUT overwriting the locked target.
        let extended = anchor.noteWidth(410, at: 2.4) { .row(id: "m99-drifted", offsetFromTop: 88) }
        #expect(extended)
        #expect(anchor.lockedTarget == .row(id: "m10", offsetFromTop: 12))
        #expect(anchor.windowDeadline == 3.9)
        #expect(anchor.shouldSuppressBucketReport(at: 3.89))
        #expect(!anchor.shouldSuppressBucketReport(at: 3.90))
    }

    @Test("HCResizeAnchor expires at deadline, handles removed row fallback, and cancels on user scroll")
    func resizeAnchorExpiresAtDeadlineAndCancelsImmediatelyOnUserScrollOrRemovedRow() {
        var anchor = HCResizeAnchor()
        anchor.noteWidth(500, at: 0.0) { .row(id: "m5", offsetFromTop: 20) }
        anchor.noteWidth(360, at: 1.0) { .row(id: "m5", offsetFromTop: 20) }

        // Removed row falls back cleanly while still stabilizing.
        #expect(anchor.activeTarget(at: 1.5, removedIds: ["m5"]) == nil)
        #expect(anchor.activeTarget(at: 1.5, removedIds: ["m6"]) == .row(id: "m5", offsetFromTop: 20))

        // Extend window on live-resize end.
        let extended = anchor.extendWindow(at: 2.0)
        #expect(extended)
        #expect(anchor.windowDeadline == 3.5)

        // Expiry at deadline clears locked state.
        let expiredEarly = anchor.expireIfNeeded(at: 3.49)
        let expiredAtDeadline = anchor.expireIfNeeded(at: 3.50)
        #expect(!expiredEarly)
        #expect(expiredAtDeadline)
        #expect(anchor.lockedTarget == nil)
        #expect(!anchor.isStabilizing(at: 3.50))

        // Re-open and cancel immediately on user scroll while keeping lastWidth.
        let reopened = anchor.noteWidth(420, at: 4.0) { .bottom(distance: 0) }
        #expect(reopened)
        #expect(anchor.isStabilizing(at: 4.1))
        anchor.cancel()
        #expect(!anchor.isStabilizing(at: 4.1))
        #expect(anchor.lastWidth == 420)
    }

    @Test("HCComposerHardwareReturnPolicy distinguishes physical keyboard Return from floating soft keyboard Return")
    func hardwareReturnPolicyDistinguishesPhysicalReturnFromFloatingSoftKeyboard() {
        // iPad with BOTH external physical keyboard and floating soft keyboard visible + returnKeySends == true:
        // 1. Physical Return sends.
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: true,
                isSoftwareKeyboardVisible: true,
                completionNavigationActive: false,
                source: .hardwareKey,
                hasMarkedText: false,
                insertsLiteralNewline: false
            ) == .sendOrComplete
        )
        // 2. Floating soft-keyboard Return inserts a literal newline (never accidentally sends).
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: true,
                isSoftwareKeyboardVisible: true,
                completionNavigationActive: false,
                source: .textInsertion,
                hasMarkedText: false,
                insertsLiteralNewline: false
            ) == .insertNewline
        )
        // 3. No soft keyboard visible + returnKeySends == true: text insertion still sends.
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: true,
                isSoftwareKeyboardVisible: false,
                completionNavigationActive: false,
                source: .textInsertion,
                hasMarkedText: false,
                insertsLiteralNewline: false
            ) == .sendOrComplete
        )
        // 4. Autocomplete active: both hardware and soft Return apply completion.
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: false,
                isSoftwareKeyboardVisible: true,
                completionNavigationActive: true,
                source: .hardwareKey,
                hasMarkedText: false,
                insertsLiteralNewline: false
            ) == .sendOrComplete
        )
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: false,
                isSoftwareKeyboardVisible: true,
                completionNavigationActive: true,
                source: .textInsertion,
                hasMarkedText: false,
                insertsLiteralNewline: false
            ) == .sendOrComplete
        )
    }

    @Test("HCComposerHardwareReturnPolicy defers to active IME and preserves Shift/Option newlines")
    func hardwareReturnPolicyDefersToIMEAndPreservesShiftOptionNewlines() {
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: true,
                isSoftwareKeyboardVisible: true,
                completionNavigationActive: true,
                source: .hardwareKey,
                hasMarkedText: true,
                insertsLiteralNewline: false
            ) == .deferToIME
        )
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: true,
                isSoftwareKeyboardVisible: false,
                completionNavigationActive: false,
                source: .hardwareKey,
                hasMarkedText: false,
                insertsLiteralNewline: false,
                shiftPressed: true
            ) == .insertNewline
        )
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: true,
                isSoftwareKeyboardVisible: false,
                completionNavigationActive: false,
                source: .hardwareKey,
                hasMarkedText: false,
                insertsLiteralNewline: false,
                optionPressed: true
            ) == .insertNewline
        )
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: true,
                isSoftwareKeyboardVisible: false,
                completionNavigationActive: false,
                source: .hardwareKey,
                hasMarkedText: false,
                insertsLiteralNewline: false,
                commandPressed: true
            ) == .deferToIME
        )
        #expect(
            HCComposerHardwareReturnPolicy.resolve(
                returnKeySends: true,
                isSoftwareKeyboardVisible: false,
                completionNavigationActive: false,
                source: .hardwareKey,
                hasMarkedText: false,
                insertsLiteralNewline: true
            ) == .insertNewline
        )
    }
}

// MARK: - macOS MacChatTableCoordinator D3-08 Parity Tests

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
@MainActor
@Suite("FLP-496 MacChatTableCoordinator D3-08", .serialized)
struct FLP496MacChatTableCoordinatorTests {
    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 100.0
        var now: TimeInterval {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    @MainActor
    private final class ScrollTurns {
        var waiting: [@MainActor () -> Void] = []
    }

    @MainActor
    private final class Fixture {
        let clock = ManualTestClock()
        let timeBox = ClockBox()
        private let turns = ScrollTurns()
        let coordinator: MacChatTableCoordinator
        let adapter = TableChatViewportAdapter()
        let scrollView: ChatTableScrollView
        var followsBottom = true
        var environment = EnvironmentValues()
        var buckets: [HCChatScrollPolicy.BottomBucket] = []
        var glanceDetaches = 0
        var customHeights: [String: CGFloat] = [:]

        init(width: CGFloat = 460, height: CGFloat = 400) {
            let turns = turns
            let box = timeBox
            coordinator = MacChatTableCoordinator(
                clock: clock,
                now: { box.now },
                scheduleScrollEvents: { turns.waiting.append($0) }
            )
            scrollView = coordinator.makeScrollView()
            scrollView.scrollerStyle = .overlay
            resize(width: width, height: height)
        }

        func resize(width: CGFloat, height: CGFloat) {
            scrollView.scrollerStyle = .overlay
            scrollView.frame = NSRect(x: 0, y: 0, width: width, height: height)
            scrollView.tile()
        }

        func view(_ rows: [ChatTableRow]) -> MacChatTableView {
            MacChatTableView(
                rows: rows,
                adapter: adapter,
                followsBottom: followsBottom,
                freshIds: [],
                reduceMotion: true,
                rowContent: { [unowned self] row in
                    let h = self.customHeights[row.id] ?? 60
                    return AnyView(Color.clear.frame(height: h))
                },
                onScrollPhase: { _, _ in },
                onScrollSample: { [unowned self] _, new in
                    if let bucket = new.bucket { self.buckets.append(bucket) }
                },
                onStreamingGlanceThresholdCrossed: { [unowned self] in
                    self.glanceDetaches += 1
                }
            )
        }

        func update(_ rows: [ChatTableRow]) {
            coordinator.update(from: view(rows), environment: environment)
        }

        func nextTurn() {
            let work = turns.waiting
            turns.waiting.removeAll()
            for item in work { item() }
        }

        func minY(_ id: String) -> CGFloat? {
            guard let index = coordinator.indexById[id] else { return nil }
            return coordinator.tableView?.rect(ofRow: index).minY
        }
    }

    private static func makeMessage(_ id: String, content: String = "row", isFromMe: Bool = true) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: "ws:test",
            sender: isFromMe ? "assistant" : "user",
            senderName: isFromMe ? "Assistant" : "User",
            content: content,
            timestamp: "2027-01-01T00:00:00Z",
            isFromMe: isFromMe
        )
    }

    private static func makeRows(
        _ messages: [ChatMessage],
        liveTurn: Bool = false,
        splitLongAnswers: Bool = false,
        isCodeExpanded: ((String, String, () -> Int?) -> Bool)? = nil
    ) -> [ChatTableRow] {
        ChatTableRow.timeline(
            messages: messages,
            state: { _ in ChatMessageRowState() },
            showsLoadOlder: false,
            isLoadingOlder: false,
            showsConnectionWarning: false,
            showsLiveTurn: liveTurn,
            error: nil,
            splitLongAnswers: splitLongAnswers,
            isCodeExpanded: isCodeExpanded
        )
    }

    @Test("ChatStreamTailRoom absorbs live-turn-end shrink, consumes subsequent growth, and releases when scrolled away")
    func macTableTailRoomAbsorbsLiveTurnEndShrinkConsumesGrowthAndReleasesWhenScrolledAway() throws {
        let f = Fixture()
        let baseMessages = (0..<20).map { Self.makeMessage("m\($0)") }
        f.customHeights[ChatTableRow.liveTurnId] = 100
        f.customHeights["m20"] = 64 // 36pt shorter than the live turn chrome

        f.update(Self.makeRows(baseMessages, liveTurn: true))
        // Pre-measure all existing rows so the only height change on live-turn end is liveTurn (100) -> m20 (64).
        let allBase = IndexSet(integersIn: 0..<f.coordinator.rows.count)
        let preMeasured = f.coordinator.measure(allBase)
        if !preMeasured.isEmpty {
            f.coordinator.tableView?.noteHeightOfRows(withIndexesChanged: preMeasured)
            f.coordinator.tableView?.tile()
            _ = f.coordinator.scroll(to: .bottom, animated: false)
        }
        let originWhileStreaming = try #require(f.coordinator.tableGeometry).originY

        // Live turn ends into a 36pt shorter settled message row: tailRoom reserves 36pt so originY stays flat.
        f.update(Self.makeRows(baseMessages + [Self.makeMessage("m20")], liveTurn: false))
        #expect(abs(f.coordinator.tailRoom.reservedBottomInset - 36) < 0.5)
        let originAfterSettle = try #require(f.coordinator.tableGeometry).originY
        #expect(abs(originAfterSettle - originWhileStreaming) < 0.5)

        // Subsequent content growth consumes reserved tail room cleanly.
        f.coordinator.cellReportedHeight("m20", 64 + ChatTableRow.rowSpacing + 20)
        f.coordinator.flushReportedHeights()
        #expect(abs(f.coordinator.tailRoom.reservedBottomInset - 16) < 0.5)

        // Reader stops following and scrolls far above bottom while idle -> tailRoom releases to 0.
        f.followsBottom = false
        f.update(Self.makeRows(baseMessages + [Self.makeMessage("m20")], liveTurn: false))
        f.adapter.scrollTo("m2", anchor: .top, animated: false)
        #expect(f.coordinator.tailRoom.reservedBottomInset == 0)
        #expect(f.coordinator.appliedTailRoomInset == 0)
    }

    @Test("Mac table splits long answers and fenced code blocks via HCAnswerParts with per-part estimates and union frames")
    func macTableSplitsLongAnswersAndCodeBlocksIntoPartsWithAccurateEstimatesAndUnionFrames() throws {
        let proseIntro = String(repeating: "Paragraph intro line with meaningful prose content.\n\n", count: 40)
        let codeLines = (1...140).map { "let line\($0) = computeValue(\($0))" }.joined(separator: "\n")
        let proseOutro = String(repeating: "Trailing explanation paragraph.\n\n", count: 30)
        let longBody = "\(proseIntro)```swift\n\(codeLines)\n```\n\n\(proseOutro)"
        let longMessage = Self.makeMessage("long-reply", content: longBody, isFromMe: true)

        let expectedParts = ChatCollectionLayoutInput.parts(for: longMessage)
        #expect(expectedParts.count > 2)

        // Collapsed code block emits fewer rows than expanded code block.
        let collapsedRows = Self.makeRows([longMessage], splitLongAnswers: true) { _, _, _ in false }
        let expandedRows = Self.makeRows([longMessage], splitLongAnswers: true) { _, _, _ in true }
        let collapsedPartRows = collapsedRows.filter { $0.messageId == "long-reply" }
        let expandedPartRows = expandedRows.filter { $0.messageId == "long-reply" }
        #expect(collapsedPartRows.count > 1)
        #expect(expandedPartRows.count > collapsedPartRows.count)

        // Adjacent chunks of the same expanded code block have 0pt gap between them; last visible part has 16pt.
        let zeroGapChunks = expandedPartRows.filter { $0.spacingBelow == 0 }
        #expect(!zeroGapChunks.isEmpty)
        #expect(expandedPartRows.last?.spacingBelow == ChatTableRow.rowSpacing)

        // Per-part estimate is strictly smaller than whole-message estimate.
        let wholeRow = ChatTableRow(id: "long-reply", kind: .message(longMessage, ChatMessageRowState()))
        let wholeEstimate = ChatRowHeightCache.estimate(for: wholeRow, width: 460)
        let partEstimate = ChatRowHeightCache.estimate(for: try #require(expandedPartRows.first), width: 460)
        #expect(partEstimate < wholeEstimate)

        // Visible message frames union all visible parts under one message id.
        let f = Fixture()
        f.update(expandedRows)
        let geometry = try #require(f.coordinator.tableGeometry)
        let matchingVisible = geometry.visibleMessageRows.filter { $0.id == "long-reply" }
        #expect(matchingVisible.count == 1)
    }

    @Test("Mac table emits immediate streamingGlanceThresholdCrossed when distanceFromBottom crosses 100pt")
    func macTableEmitsImmediateStreamingGlanceThresholdCrossedPast100pt() throws {
        let f = Fixture()
        let messages = (0..<30).map { Self.makeMessage("m\($0)") }
        f.update(Self.makeRows(messages, liveTurn: true))
        f.nextTurn()
        #expect(f.glanceDetaches == 0)

        // Scroll up 40pt (< 100pt): still within glance tolerance -> no detach callback.
        let bottomY = try #require(f.coordinator.tableGeometry).bottomOriginY
        f.coordinator.setOrigin(bottomY - 40, animated: false)
        f.coordinator.viewportDidChange()
        f.nextTurn()
        #expect(f.glanceDetaches == 0)

        // Scroll up 140pt (>= 100pt): triggers immediate detach callback exactly once.
        f.coordinator.setOrigin(bottomY - 140, animated: false)
        f.coordinator.viewportDidChange()
        f.nextTurn()
        #expect(f.glanceDetaches == 1)

        // Further scroll while still beyond 100pt does not re-fire redundantly.
        f.coordinator.setOrigin(bottomY - 220, animated: false)
        f.coordinator.viewportDidChange()
        f.nextTurn()
        #expect(f.glanceDetaches == 1)
    }

    @Test("Mac table HCResizeAnchor holds reader row and suppresses transient bucket reports across 1.5s window")
    func macTableResizeAnchorHoldsReaderRowAndSuppressesTransientBucketsDuring1500msWindow() async throws {
        let f = Fixture(width: 480, height: 400)
        f.followsBottom = false
        let messages = (0..<40).map { Self.makeMessage("m\($0)") }
        f.update(Self.makeRows(messages))
        f.adapter.scrollTo("m20", anchor: .top, animated: false)
        f.nextTurn()
        let bucketsBeforeResize = f.buckets.count
        let offsetBefore = try #require(f.minY("m20")) - (try #require(f.coordinator.tableGeometry)).visibleTop

        // Resize column width -> enters 1.5s stabilization window locking "m20".
        f.timeBox.now = 101.0
        f.resize(width: 340, height: 400)
        #expect(f.coordinator.resizeAnchor.isStabilizing(at: 101.0))

        // Multi-frame self-sizing height reports during the 1.5s window stay pinned on "m20"
        // and do not emit spurious bucketChanged events.
        f.timeBox.now = 101.4
        f.coordinator.cellReportedHeight("m5", 260)
        f.coordinator.cellReportedHeight("m12", 180)
        f.coordinator.flushReportedHeights()
        f.nextTurn()
        let offsetDuringWindow = try #require(f.minY("m20")) - (try #require(f.coordinator.tableGeometry)).visibleTop
        #expect(abs(offsetDuringWindow - offsetBefore) < 0.5)
        #expect(f.buckets.count == bucketsBeforeResize)

        // Advance clock past 1.5s -> stabilization window expires and settled geometry can report.
        f.timeBox.now = 102.6
        await f.clock.advance(by: .milliseconds(1600))
        #expect(!f.coordinator.resizeAnchor.isStabilizing(at: 102.6))
    }

    @Test("Mac table absorbs late settling shrink after live-turn end and resets bottom spacer on small fresh session switch")
    func macTableTailRoomHandlesLateSettlingShrinkAndFreshSessionSpacerReset() throws {
        let f = Fixture()
        let baseMessages = (0..<12).map { Self.makeMessage("m\($0)") }
        f.customHeights[ChatTableRow.liveTurnId] = 100
        // Initially settled message measures slightly taller (110pt), then hosted cell settles to 70pt (-30pt vs liveTurn).
        f.customHeights["m12"] = 110

        f.update(Self.makeRows(baseMessages, liveTurn: true))
        let allBase = IndexSet(integersIn: 0..<f.coordinator.rows.count)
        let preMeasured = f.coordinator.measure(allBase)
        if !preMeasured.isEmpty {
            f.coordinator.tableView?.noteHeightOfRows(withIndexesChanged: preMeasured)
            f.coordinator.tableView?.tile()
            _ = f.coordinator.scroll(to: .bottom, animated: false)
        }
        let originWhileStreaming = try #require(f.coordinator.tableGeometry).originY

        // Live turn ends: initial measure (110) >= liveTurn (100), so reserved starts at 0, baseline retained.
        f.update(Self.makeRows(baseMessages + [Self.makeMessage("m12")], liveTurn: false))
        #expect(f.coordinator.tailRoom.reservedBottomInset == 0)
        #expect(f.coordinator.pendingLiveTurnEndBaseline != nil)

        // Hosted cell reports its true settled height within the 1.0s settle window (70 + 16 = 86 vs 116 -> 30pt shrink).
        f.timeBox.now += 0.2
        f.coordinator.cellReportedHeight("m12", 70 + ChatTableRow.rowSpacing)
        f.coordinator.flushReportedHeights()
        #expect(abs(f.coordinator.tailRoom.reservedBottomInset - 30) < 0.5)
        #expect(abs((try #require(f.coordinator.tableGeometry).originY) - originWhileStreaming) < 0.5)

        // Once the 1.0s settle window expires, an unrelated later shrink does NOT inflate tailRoom further.
        f.timeBox.now += MacChatTableCoordinator.liveTurnEndSettleWindow + 0.5
        f.coordinator.cellReportedHeight("m12", 50 + ChatTableRow.rowSpacing)
        f.coordinator.flushReportedHeights()
        #expect(f.coordinator.pendingLiveTurnEndBaseline == nil)
        #expect(abs(f.coordinator.tailRoom.reservedBottomInset - 30) < 0.5)

        // Switching to a small fresh session (< fullReloadThreshold) must invalidate AppKit's bottom spacer row height.
        let freshMessages = (0..<3).map { Self.makeMessage("fresh-\($0)") }
        f.update(Self.makeRows(freshMessages, liveTurn: false))
        #expect(f.coordinator.tailRoom.reservedBottomInset == 0)
        #expect(f.coordinator.appliedTailRoomInset == 0)
        let spacerIdx = try #require(f.coordinator.bottomSpacerIndex)
        let spacerRect = try #require(f.coordinator.tableView?.rect(ofRow: spacerIdx))
        #expect(abs(spacerRect.height - ChatTableRow.bottomAnchorHeight) < 0.5)
    }

    @Test("TableChatViewportAdapter focusPart retries newly expanded code chunk rows and preserves part-0 search targets")
    func macTableSearchJumpTargetsFocusedSplitPartRow() throws {
        let proseIntro = "HeadNeedle intro.\n\n" + String(repeating: "Intro paragraph line for long split reply.\n\n", count: 40)
        let codeLines = (1...140).map { "let line\($0) = token_\($0)" }.joined(separator: "\n")
        let proseOutro = String(repeating: "Final needle paragraph at the bottom.\n\n", count: 35)
        let longBody = "\(proseIntro)```swift\n\(codeLines)\n```\n\n\(proseOutro)"
        let longMessage = Self.makeMessage("long-search", content: longBody, isFromMe: true)
        let parts = ChatCollectionLayoutInput.parts(for: longMessage)
        let collapsedChunkPart = ChatCollectionLayoutInput.searchHitPart(in: longMessage, query: "token_120")
        let headPart = ChatCollectionLayoutInput.searchHitPart(in: longMessage, query: "HeadNeedle")
        #expect(parts.count > 3)
        #expect(collapsedChunkPart > 0)
        #expect(headPart == 0)

        let f = Fixture(width: 460, height: 320)
        f.followsBottom = false

        // 1. Start with code block COLLAPSED so the chunk holding `token_120` is not mounted yet.
        let collapsedRows = Self.makeRows([longMessage], splitLongAnswers: true) { _, _, _ in false }
        let expandedRows = Self.makeRows([longMessage], splitLongAnswers: true) { _, _, _ in true }
        for row in expandedRows where row.messageId == "long-search" {
            f.customHeights[row.id] = 300
        }
        f.update(collapsedRows)

        let chunkRowId = ChatTableRow.partRowId(rowKey: "long-search", partIndex: collapsedChunkPart)
        #expect(f.coordinator.indexById[chunkRowId] == nil)

        // Search jump while collapsed must queue as pending rather than silently succeeding on part 0.
        f.adapter.focusPart(collapsedChunkPart, ofMessage: "long-search")
        f.adapter.scrollTo("long-search", anchor: .center, animated: false)
        #expect(f.adapter.pending == .init(target: .part("long-search", collapsedChunkPart, .center), animated: false))

        // Applying the expanded rows flushes the pending jump directly onto the mounted code chunk row
        // and clears focusedPart once the search jump succeeds.
        f.update(expandedRows)
        #expect(f.adapter.pending == nil)
        #expect(f.adapter.focusedPart == nil)
        let chunkIndex = try #require(f.coordinator.indexById[chunkRowId])
        let chunkRect = try #require(f.coordinator.tableView?.rect(ofRow: chunkIndex))
        let afterExpandGeometry = try #require(f.coordinator.tableGeometry)
        #expect(chunkRect.maxY > afterExpandGeometry.visibleTop)
        #expect(chunkRect.minY < afterExpandGeometry.visibleBottom)

        // 2. Part-0 search hit on a multi-viewport split reply must center part 0 (not the whole reply midpoint).
        f.adapter.focusPart(0, ofMessage: "long-search")
        f.adapter.scrollTo("long-search", anchor: .center, animated: false)
        #expect(f.adapter.focusedPart == nil)
        let headIndex = try #require(f.coordinator.indexById["long-search"])
        let headRect = try #require(f.coordinator.tableView?.rect(ofRow: headIndex))
        let afterHeadGeometry = try #require(f.coordinator.tableGeometry)
        #expect(headRect.maxY > afterHeadGeometry.visibleTop)
        #expect(headRect.minY < afterHeadGeometry.visibleBottom)

        // 3. Disambiguates colliding split part row IDs instead of silently dropping content.
        let collider = Self.makeMessage("long-search#part-1", content: "existing message", isFromMe: false)
        let combinedRows = Self.makeRows([collider, longMessage], splitLongAnswers: true) { _, _, _ in true }
        let longMessageRows = combinedRows.filter { $0.messageId == "long-search" }
        #expect(longMessageRows.count == expandedRows.filter { $0.messageId == "long-search" }.count)
        #expect(Set(combinedRows.map(\.id)).count == combinedRows.count)
    }
}
#endif
