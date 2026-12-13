import CoreGraphics
import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

// MARK: - Engine policy

struct HCChatListEnginePolicyTests {
    @Test func defaultsWithoutArgument() {
        #expect(HCChatListEnginePolicy.resolve(arguments: ["app"], platformDefault: .swiftUI) == .swiftUI)
        #expect(HCChatListEnginePolicy.resolve(arguments: [], platformDefault: HCChatListEnginePolicy.platformDefault)
            == HCChatListEnginePolicy.platformDefault)
    }

    @Test func swiftUIOverrideAlwaysHonoured() {
        let args = ["app", "--chat-list-engine=SwiftUI"]
        #expect(HCChatListEnginePolicy.resolve(arguments: args, platformDefault: HCChatListEnginePolicy.platformDefault) == .swiftUI)
    }

    @Test func unknownValueFallsBackToDefault() {
        #expect(HCChatListEnginePolicy.resolve(arguments: ["--chat-list-engine=bogus"], platformDefault: .swiftUI) == .swiftUI)
        #expect(HCChatListEnginePolicy.resolve(arguments: ["--chat-list-engine="], platformDefault: .swiftUI) == .swiftUI)
    }

    @Test func lastArgumentWins() {
        let args = ["--chat-list-engine=collection", "--chat-list-engine=swiftui"]
        #expect(HCChatListEnginePolicy.resolve(arguments: args, platformDefault: .swiftUI) == .swiftUI)
    }

    @Test func collectionEngineOnlyWhereUIKitHostsIt() {
        let resolved = HCChatListEnginePolicy.resolve(arguments: ["--chat-list-engine=collection"], platformDefault: .swiftUI)
        #if canImport(UIKit)
        #expect(resolved == .collectionView)
        #expect(HCChatListEnginePolicy.platformDefault == .collectionView)
        #else
        #expect(resolved == .swiftUI)
        // The native Mac draws its list with the AppKit table.
        #expect(HCChatListEnginePolicy.platformDefault == .table)
        #expect(HCChatListEnginePolicy.resolve(arguments: ["--chat-list-engine=table"], platformDefault: .swiftUI) == .table)
        #endif
    }
}

// MARK: - Items and diffing

struct ChatCollectionItemsTests {
    private func input(
        loading: Bool = false,
        ids: [String] = ["a", "b"],
        live: Bool = false,
        older: Bool = false,
        notice: Bool = false,
        error: String? = nil
    ) -> ChatCollectionLayoutInput {
        ChatCollectionLayoutInput(
            isLoadingPlaceholder: loading, messageIds: ids, showsLiveTurn: live,
            hasOlderMessages: older, showsLiveNotice: notice, chatError: error
        )
    }

    @Test func loadingPlaceholderAloneUnlessLiveTurn() {
        #expect(input(loading: true, ids: []).itemIDs() == [.loading])
        #expect(input(loading: true, ids: [], live: true).itemIDs() == [.liveTurn])
    }

    @Test func emptyConversationShowsEmptyStateWithoutErrorBanner() {
        #expect(input(ids: [], error: "boom").itemIDs() == [.emptyState])
    }

    @Test func fullTimelineOrder() {
        let ids = input(ids: ["a", "b"], live: true, older: true, notice: true, error: "x").itemIDs()
        #expect(ids == [.loadOlder, .message("a"), .message("b"), .liveNotice, .liveTurn, .errorBanner])
    }

    @Test func duplicateMessageIdsKeepFirstPosition() {
        // A diffable snapshot throws on duplicate identifiers; the list must never hand it one.
        let ids = input(ids: ["a", "b", "a", "c", "b"]).itemIDs()
        #expect(ids == [.message("a"), .message("b"), .message("c")])
        #expect(Set(ids).count == ids.count)
    }

    /// Regression (build 229 freezes): a 20k-character reply was one self-sizing row, laid out
    /// whole on the main thread (300 ms per measurement). Its parts are rows of their own now.
    @Test func longReplyPartsFollowTheirMessage() {
        var layout = input(ids: ["a", "b", "c"], live: true)
        layout.partIndices = ["b": [0, 1, 2], "c": [0]]
        #expect(layout.itemIDs() == [.message("a"), .message("b"), .messagePart("b", 1), .messagePart("b", 2), .message("c"), .liveTurn])
        // A collapsed code block leaves its later chunks out; the rows after keep their indices.
        layout.partIndices = ["b": [0, 1, 4, 5]]
        #expect(layout.itemIDs() == [.message("a"), .message("b"), .messagePart("b", 1), .messagePart("b", 4), .messagePart("b", 5), .message("c"), .liveTurn])
    }

    @Test func onlyLongAssistantRepliesAreSplit() {
        let paragraph = String(repeating: "长回复段落内容，用来超过拆分阈值。", count: 20)
        let long = (0..<40).map { "## 小节 \($0)\n\n\(paragraph)" }.joined(separator: "\n\n")
        func message(_ id: String, _ content: String, assistant: Bool) -> ChatMessage {
            ChatMessage(id: id, chatJid: "c", sender: "s", senderName: "S", content: content, timestamp: "t", isFromMe: assistant)
        }
        let parts = ChatCollectionLayoutInput.answerParts(in: [
            message("reply", long, assistant: true),
            message("prompt", long, assistant: false),
            message("short", "短回复", assistant: true),
        ])
        #expect(Set(parts.keys) == ["reply"])
        #expect((parts["reply"]?.count ?? 0) > 2)
        #expect(parts["reply"]?.map(\.markdown).joined(separator: "\n\n") == long)
        let part = ChatMessageTextPart(index: 2, parts: parts["reply"] ?? [])
        #expect(!part.isFirst)
        let xy = [HCAnswerPart(text: "x"), HCAnswerPart(text: "y"), HCAnswerPart(text: "z")]
        #expect(ChatMessageTextPart(index: 0, parts: xy).isFirst)
        #expect(ChatMessageTextPart(index: 2, parts: xy).isLast)
        #expect(ChatMessageTextPart(index: 2, parts: xy).text == "z")
        // With the reply's tail folded away, the last part shown carries the footer.
        #expect(ChatMessageTextPart(index: 1, parts: xy, lastVisible: 1).isLast)
        #expect(!ChatMessageTextPart(index: 2, parts: xy, lastVisible: 1).isLast)
        #expect(ChatMessageTextPart(index: 9, parts: xy).text == "")
    }

    @Test func unchangedListNeedsNothing() {
        let ids: [ChatCollectionItemID] = [.message("a"), .liveTurn]
        let plan = ChatCollectionDiff.plan(old: ids, new: ids, configured: [.liveTurn: .liveTurn], current: { _ in .liveTurn })
        #expect(plan == .init(applySnapshot: false, reconfigure: []))
    }

    @Test func changedVisibleRowIsReconfiguredInPlace() {
        let old = ChatMessage(id: "a", chatJid: "c", sender: "s", senderName: "S", content: "v1", timestamp: "t", isFromMe: true)
        var new = old
        new.content = "v2"
        let ids: [ChatCollectionItemID] = [.message("a"), .message("b")]
        let plan = ChatCollectionDiff.plan(
            old: ids, new: ids,
            configured: [.message("a"): .message(old, ChatMessageRowState())],
            current: { id in id == .message("a") ? .message(new, ChatMessageRowState()) : nil }
        )
        #expect(plan == .init(applySnapshot: false, reconfigure: [.message("a")]))
    }

    @Test func rowStateChangeAloneReconfigures() {
        let message = ChatMessage(id: "a", chatJid: "c", sender: "s", senderName: "S", content: "v", timestamp: "t", isFromMe: false)
        let plan = ChatCollectionDiff.plan(
            old: [.message("a")], new: [.message("a")],
            configured: [.message("a"): .message(message, ChatMessageRowState(pending: .sending))],
            current: { _ in .message(message, ChatMessageRowState(pending: .failed)) }
        )
        #expect(plan.reconfigure == [.message("a")])
    }

    @Test func offscreenRowsAreNotReconfigured() {
        let ids: [ChatCollectionItemID] = [.loadOlder, .message("a")]
        let plan = ChatCollectionDiff.plan(
            old: ids, new: ids, configured: [:],
            current: { _ in .loadOlder(isLoading: true) }
        )
        #expect(plan.reconfigure.isEmpty)
    }

    @Test func insertedRowsApplySnapshotAndSkipRemovedConfiguredRows() {
        let plan = ChatCollectionDiff.plan(
            old: [.loadOlder, .message("a")],
            new: [.message("z"), .message("a"), .liveTurn],
            configured: [.loadOlder: .loadOlder(isLoading: false), .message("a"): .liveTurn],
            current: { id in id == .loadOlder ? .loadOlder(isLoading: true) : .loading }
        )
        #expect(plan.applySnapshot)
        // `.loadOlder` left the list: reconfiguring it would throw.
        #expect(plan.reconfigure == [.message("a")])
    }
}

// MARK: - Geometry

struct ChatCollectionGeometryTests {
    /// 800 pt tall view under a 100 pt bar and over a 20 pt bottom inset; 2000 pt of content.
    private func geometry(offset: CGFloat = -100, content: CGFloat = 2_000) -> ChatCollectionGeometry {
        ChatCollectionGeometry(contentOffsetY: offset, contentHeight: content, boundsHeight: 800, insetTop: 100, insetBottom: 20)
    }

    @Test func offsetsAndBands() {
        let g = geometry()
        #expect(g.containerHeight == 680)
        #expect(g.minOffsetY == -100)
        #expect(g.maxOffsetY == 1_220)
        #expect(g.clamped(-500) == -100)
        #expect(g.clamped(5_000) == 1_220)
        #expect(g.visibleBand.top == 0)
        #expect(g.visibleBand.bottom == 680)
        #expect(g.distanceFromBottom == 1_320)
        #expect(!g.isContentUnderTopBar)
        #expect(geometry(offset: 0).isContentUnderTopBar)
    }

    @Test func bottomLandsFlush() {
        let g = geometry(offset: 1_220)
        #expect(g.distanceFromBottom == 0)
        #expect(g.bottomBucket?.isWithinReArm == true)
        #expect(g.bottomBucket?.isStranded == false)
    }

    @Test func shortContentStaysTopAligned() {
        let g = geometry(content: 300)
        #expect(g.maxOffsetY == g.minOffsetY)
    }

    @Test func noBucketBeforeLayout() {
        let g = ChatCollectionGeometry(contentOffsetY: 0, contentHeight: 500, boundsHeight: 0, insetTop: 0, insetBottom: 0)
        #expect(!g.isMeasured)
        #expect(g.bottomBucket == nil)
    }

    @Test func strandedViewportIsReported() {
        let g = geometry(offset: 3_000)
        #expect(g.bottomBucket?.isStranded == true)
    }

    @Test func offsetToShowRowAtEachAnchor() {
        let g = geometry()
        let row = CGRect(x: 0, y: 1_000, width: 300, height: 100)
        #expect(g.offset(toShow: row, at: .top) == 900)
        #expect(g.offset(toShow: row, at: .center) == 610)  // midY 1050 - top inset 100 - half of 680
        #expect(g.offset(toShow: row, at: .bottom) == 320)  // maxY 1100 - (800 - 20)
        // Rows near either end clamp to the scrollable range.
        #expect(g.offset(toShow: CGRect(x: 0, y: 10, width: 1, height: 10), at: .bottom) == -100)
        #expect(g.offset(toShow: CGRect(x: 0, y: 1_990, width: 1, height: 10), at: .top) == 1_220)
    }

    @Test func compensationAddsTheRowsShift() {
        let g = geometry(offset: 400)
        // 600 pt of older rows inserted above the reader's row.
        #expect(g.compensatedOffset(anchorOldMinY: 500, anchorNewMinY: 1_100) == 1_000)
        // Rows above shrank once measured.
        #expect(g.compensatedOffset(anchorOldMinY: 500, anchorNewMinY: 450) == 350)
    }

    @Test func compensationSkipsWhatUIKitAlreadyShifted() {
        let g = geometry(offset: 1_000)
        #expect(g.compensatedOffset(anchorOldMinY: 500, anchorNewMinY: 1_100, alreadyShifted: 600) == nil)
        #expect(g.compensatedOffset(anchorOldMinY: 500, anchorNewMinY: 1_100, alreadyShifted: 200) == 1_400)
    }

    @Test func subPixelDriftIsNotCorrected() {
        #expect(geometry().compensatedOffset(anchorOldMinY: 500, anchorNewMinY: 500.3) == nil)
    }
}

struct ChatCollectionBottomPinTests {
    private func geometry(offset: CGFloat, content: CGFloat, bounds: CGFloat = 800) -> ChatCollectionGeometry {
        ChatCollectionGeometry(contentOffsetY: offset, contentHeight: content, boundsHeight: bounds, insetTop: 0, insetBottom: 0)
    }

    @Test func followingReaderStaysOnGrowingContent() {
        let before = geometry(offset: 1_200, content: 2_000)
        let after = geometry(offset: 1_200, content: 2_060)
        #expect(ChatCollectionBottomPin.shouldPin(isFollowing: true, isUserDriving: false, previous: before, current: after))
    }

    @Test func keyboardShrinkingTheViewportRepins() {
        let before = geometry(offset: 1_200, content: 2_000)
        let after = geometry(offset: 1_200, content: 2_000, bounds: 500)
        #expect(ChatCollectionBottomPin.shouldPin(isFollowing: true, isUserDriving: false, previous: before, current: after))
    }

    @Test func readerInHistoryOrFingerOnListIsLeftAlone() {
        let before = geometry(offset: 300, content: 2_000)
        let after = geometry(offset: 300, content: 2_060)
        #expect(!ChatCollectionBottomPin.shouldPin(isFollowing: false, isUserDriving: false, previous: before, current: after))
        #expect(!ChatCollectionBottomPin.shouldPin(isFollowing: true, isUserDriving: true, previous: before, current: after))
    }

    @Test func noLayoutChangeOrAlreadyAtBottomDoesNothing() {
        let g = geometry(offset: 300, content: 2_000)
        #expect(!ChatCollectionBottomPin.shouldPin(isFollowing: true, isUserDriving: false, previous: g, current: g))
        let atBottom = geometry(offset: 1_260, content: 2_060)
        #expect(!ChatCollectionBottomPin.shouldPin(isFollowing: true, isUserDriving: false, previous: g, current: atBottom))
    }

    @Test func firstLayoutOpensAtBottom() {
        #expect(ChatCollectionBottomPin.shouldPin(isFollowing: true, isUserDriving: false, previous: nil, current: geometry(offset: 0, content: 2_000)))
        #expect(!ChatCollectionBottomPin.shouldPin(isFollowing: true, isUserDriving: false, previous: nil, current: geometry(offset: 0, content: 2_000, bounds: 0)))
    }
}

struct ChatCollectionAnchorTests {
    @Test func picksTopmostRowInsideTheUnobscuredBand() {
        let g = ChatCollectionGeometry(contentOffsetY: 400, contentHeight: 3_000, boundsHeight: 800, insetTop: 100, insetBottom: 0)
        // Band is 500...1200; the row ending at 500 sits under the bar.
        let rows: [(id: ChatCollectionItemID, frame: CGRect)] = [
            (.message("c"), CGRect(x: 0, y: 900, width: 10, height: 100)),
            (.message("a"), CGRect(x: 0, y: 300, width: 10, height: 200)),
            (.message("b"), CGRect(x: 0, y: 520, width: 10, height: 300)),
            (.liveTurn, CGRect(x: 0, y: 1_300, width: 10, height: 100)),
        ]
        #expect(ChatCollectionAnchor.pick(rows: rows, geometry: g) == ChatCollectionAnchor(id: .message("b"), minY: 520))
        #expect(ChatCollectionAnchor.pick(rows: [], geometry: g) == nil)
    }

    @Test func metricsMatchTheSwiftUIStack() {
        #expect(ChatCollectionMetrics.rowSpacing == 16)
        #expect(ChatCollectionMetrics.topPadding == 10)
        #expect(ChatCollectionMetrics.bottomClearance == 44)
    }
}

struct ChatCollectionPaginationTests {
    @Test func loadsOncePerOldestRowAfterLeavingTheBottom() {
        #expect(ChatCollectionPagination.shouldAutoLoad(isLoading: false, hasOlderMessages: true, isUserScrolling: true,
                                                        isFarFromBottom: false, oldestId: "m0", lastAutoLoadedOldestId: nil))
        #expect(ChatCollectionPagination.shouldAutoLoad(isLoading: false, hasOlderMessages: true, isUserScrolling: false,
                                                        isFarFromBottom: true, oldestId: "m0", lastAutoLoadedOldestId: "m9"))
        // Same oldest row: a short conversation must not loop.
        #expect(!ChatCollectionPagination.shouldAutoLoad(isLoading: false, hasOlderMessages: true, isUserScrolling: true,
                                                         isFarFromBottom: true, oldestId: "m0", lastAutoLoadedOldestId: "m0"))
    }

    @Test func idleAtBottomLoadingOrExhaustedDoesNotLoad() {
        #expect(!ChatCollectionPagination.shouldAutoLoad(isLoading: false, hasOlderMessages: true, isUserScrolling: false,
                                                         isFarFromBottom: false, oldestId: "m0", lastAutoLoadedOldestId: nil))
        #expect(!ChatCollectionPagination.shouldAutoLoad(isLoading: true, hasOlderMessages: true, isUserScrolling: true,
                                                         isFarFromBottom: true, oldestId: "m0", lastAutoLoadedOldestId: nil))
        #expect(!ChatCollectionPagination.shouldAutoLoad(isLoading: false, hasOlderMessages: false, isUserScrolling: true,
                                                         isFarFromBottom: true, oldestId: "m0", lastAutoLoadedOldestId: nil))
        #expect(!ChatCollectionPagination.shouldAutoLoad(isLoading: false, hasOlderMessages: true, isUserScrolling: true,
                                                         isFarFromBottom: true, oldestId: nil, lastAutoLoadedOldestId: nil))
    }
}

struct ChatCollectionHostGenerationTests {
    @Test func firstReadKeepsTheGeneration() {
        let result = ChatCollectionHostGeneration.advance(0, accessibilityWas: nil, accessibilityIs: false)
        #expect(result.generation == 0)
        #expect(!result.rebuild)
    }

    @Test func accessibilityTurningOnRebuildsHostedRows() {
        let result = ChatCollectionHostGeneration.advance(3, accessibilityWas: false, accessibilityIs: true)
        #expect(result.generation == 4)
        #expect(result.rebuild)
    }

    @Test func unchangedStateKeepsRows() {
        #expect(!ChatCollectionHostGeneration.advance(3, accessibilityWas: true, accessibilityIs: true).rebuild)
        #expect(ChatCollectionHostGeneration.advance(Int.max, accessibilityWas: true, accessibilityIs: false).generation == Int.min)
    }
}
