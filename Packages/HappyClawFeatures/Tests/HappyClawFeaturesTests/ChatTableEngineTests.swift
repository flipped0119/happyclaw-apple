import CoreGraphics
import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

private func message(_ id: String, _ content: String = "row", fromMe: Bool = false) -> ChatMessage {
    ChatMessage(
        id: id,
        chatJid: "ws:test",
        sender: fromMe ? "assistant" : "user",
        senderName: "HappyClaw",
        content: content,
        timestamp: "2026-12-07T00:00:00Z",
        isFromMe: fromMe
    )
}

private func rows(_ ids: [String], liveTurn: Bool = false, error: String? = nil, loadOlder: Bool = false) -> [ChatTableRow] {
    ChatTableRow.timeline(
        messages: ids.map { message($0) },
        state: { _ in ChatMessageRowState() },
        showsLoadOlder: loadOlder,
        isLoadingOlder: false,
        showsConnectionWarning: false,
        showsLiveTurn: liveTurn,
        error: error
    )
}

@Suite("Chat list engine policy")
struct ChatListEnginePolicyTests {
    @Test("The table engine is the default where AppKit is available; everything else keeps SwiftUI")
    func defaults() {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        #expect(HCChatListEnginePolicy.platformDefault == .table)
        #expect(HCChatListEnginePolicy.isSupported(.table))
        #expect(HCChatListEnginePolicy.resolve(override: nil, platformDefault: .table) == .table)
        #else
        #expect(!HCChatListEnginePolicy.isSupported(.table))
        #endif
        #expect(HCChatListEnginePolicy.resolve(override: nil, platformDefault: .swiftUI) == .swiftUI)
    }

    @Test("A defaults override can roll one machine back; unknown values and unsupported platforms are ignored")
    func overrides() {
        let platform = HCChatListEnginePolicy.platformDefault
        #expect(HCChatListEnginePolicy.resolve(override: "swiftui", platformDefault: platform) == .swiftUI)
        #expect(HCChatListEnginePolicy.resolve(override: "SwiftUI", platformDefault: platform) == .swiftUI)
        #expect(HCChatListEnginePolicy.resolve(override: "bogus", platformDefault: platform) == platform)
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        #expect(HCChatListEnginePolicy.resolve(override: "table", platformDefault: .swiftUI) == .table)
        // The UIKit engine cannot run in the native Mac app.
        #expect(HCChatListEnginePolicy.resolve(override: "collection", platformDefault: .table) == .table)
        #else
        #expect(HCChatListEnginePolicy.resolve(override: "table", platformDefault: .swiftUI) == .swiftUI)
        #endif
    }

    @Test("An explicit launch argument wins over the defaults override, even when it names the platform default")
    func launchArgumentBeatsDefaults() {
        // Regression: an argument equal to the platform default used to fall through to defaults.
        let platform = HCChatListEnginePolicy.platformDefault
        let explicit = ["app", "--chat-list-engine=\(platform.rawValue)"]
        #expect(HCChatListEnginePolicy.resolve(arguments: explicit, defaultsOverride: "swiftui", platformDefault: platform) == platform)
        #expect(HCChatListEnginePolicy.resolve(
            arguments: ["--chat-list-engine=swiftui"], defaultsOverride: platform.rawValue, platformDefault: platform
        ) == .swiftUI)
        // Without an argument the defaults override applies.
        #expect(HCChatListEnginePolicy.resolve(arguments: ["app"], defaultsOverride: "swiftui", platformDefault: platform) == .swiftUI)
        #expect(HCChatListEnginePolicy.resolve(arguments: ["app"], defaultsOverride: nil, platformDefault: platform) == platform)
        // A present but unknown argument still decides: it does not hand over to defaults.
        #expect(HCChatListEnginePolicy.resolve(
            arguments: ["--chat-list-engine=bogus"], defaultsOverride: "swiftui", platformDefault: platform
        ) == platform)
    }

    @Test("The surface identity changes with the engine, and stays as before for the SwiftUI list")
    func surfaceIdentity() {
        let swiftUI = ChatOpeningPhase.surfaceIdentity(sessionKey: "s", surfaceToken: 2, phase: .content)
        #expect(swiftUI == "s#2#content")
        #expect(ChatOpeningPhase.surfaceIdentity(sessionKey: "s", surfaceToken: 2, phase: .content, engine: .swiftUI) == swiftUI)
        #expect(ChatOpeningPhase.surfaceIdentity(sessionKey: "s", surfaceToken: 2, phase: .content, engine: .table) == "s#2#content#table")
    }
}

@Suite("Chat table rows and diffing")
struct ChatTableRowDiffTests {
    @MainActor
    @Test("Timeline rows follow the LazyVStack order with spacers, live turn and error")
    func timelineOrder() {
        let list = ChatTableRow.timeline(
            messages: [message("a"), message("b")],
            state: { _ in ChatMessageRowState() },
            showsLoadOlder: true,
            isLoadingOlder: true,
            showsConnectionWarning: true,
            showsLiveTurn: true,
            error: "boom"
        )
        #expect(list.map(\.id) == [
            ChatTableRow.topSpacerId, ChatTableRow.loadOlderId, "a", "b",
            ChatTableRow.connectionWarningId, ChatTableRow.liveTurnId, ChatTableRow.errorId, ChatTableRow.bottomSpacerId,
        ])
        #expect(list[1].kind == .loadOlder(isLoading: true, oldestId: "a", renderedStartIndex: 0))
        #expect(list.compactMap(\.messageId) == ["a", "b"])
        #expect(ChatTableRow.bottomSpacerId == SwiftUIChatViewportAdapter.bottomAnchorId)
    }

    @Test("Spacing and fixed heights reproduce the LazyVStack's 10 pt top, 16 pt gaps and 44 pt bottom clearance")
    func spacing() {
        let list = rows(["a"])
        #expect(list.first?.fixedHeight == 10)
        #expect(list.last?.fixedHeight == 28)
        #expect(list[1].spacingBelow == 16)
        #expect(list[1].spacingBelow + (list.last?.fixedHeight ?? 0) == 44)
        #expect(list.first?.spacingBelow == 0)
        #expect(!list[0].isAnchorCandidate && list[1].isAnchorCandidate)
        #expect(ChatTableRow(id: ChatTableRow.loadOlderId, kind: .loadOlder(isLoading: false, oldestId: nil, renderedStartIndex: 0)).isMeasurableOffscreen == false)
    }

    @Test("No connection warning without a live turn, and duplicate message ids keep the first row")
    func warningAndDuplicates() {
        let list = ChatTableRow.timeline(
            messages: [message("a"), message("a", "dup"), message(ChatTableRow.liveTurnId)],
            state: { _ in ChatMessageRowState() },
            showsLoadOlder: false,
            isLoadingOlder: false,
            showsConnectionWarning: true,
            showsLiveTurn: false,
            error: nil
        )
        #expect(list.map(\.id) == [ChatTableRow.topSpacerId, "a", ChatTableRow.bottomSpacerId])
        #expect(Set(list.map(\.id)).count == list.count)
    }

    @Test("Identical rows produce no update")
    func noChange() {
        #expect(ChatTableUpdate.between(rows(["a", "b"]), rows(["a", "b"])).isEmpty)
    }

    @Test("Appending a message inserts only that row")
    func append() {
        let update = ChatTableUpdate.between(rows(["a", "b"]), rows(["a", "b", "c"]))
        #expect(update.removed.isEmpty)
        #expect(update.inserted == IndexSet(integer: 3))
        #expect(update.reloaded.isEmpty)
        #expect(!update.requiresFullReload)
    }

    @Test("Older messages revealed at the top insert below the top spacer")
    func prepend() {
        let update = ChatTableUpdate.between(rows(["c", "d"], loadOlder: true), rows(["a", "b", "c", "d"], loadOlder: true))
        #expect(update.inserted == IndexSet(integersIn: 2...3))
        #expect(update.removed.isEmpty)
    }

    @Test("A live turn ending into its final message removes the live row and inserts the message")
    func liveTurnEnds() {
        let update = ChatTableUpdate.between(rows(["a"], liveTurn: true), rows(["a", "b"]))
        #expect(update.removed == IndexSet(integer: 2))
        #expect(update.inserted == IndexSet(integer: 2))
    }

    @Test("A changed payload reloads only that row")
    func reloadChangedPayload() {
        let old = rows(["a", "b", "c"])
        var new = old
        new[2] = ChatTableRow(id: "b", kind: .message(message("b", "edited"), ChatMessageRowState()))
        let update = ChatTableUpdate.between(old, new)
        #expect(update.reloaded == IndexSet(integer: 2))
        #expect(update.inserted.isEmpty && update.removed.isEmpty)

        var pending = old
        pending[1] = ChatTableRow(id: "a", kind: .message(message("a"), ChatMessageRowState(pending: .sending)))
        #expect(ChatTableUpdate.between(old, pending).reloaded == IndexSet(integer: 1))
    }

    @Test("A reordered row is deleted and inserted, never reloaded in the wrong place")
    func reorder() {
        let update = ChatTableUpdate.between(rows(["a", "b", "c"]), rows(["a", "c", "b"]))
        #expect(!update.removed.isEmpty && !update.inserted.isEmpty)
        #expect(update.reloaded.isEmpty)
    }

    @Test("A first fill, an emptied list or a wholesale replacement reloads the table")
    func fullReload() {
        #expect(ChatTableUpdate.between([], rows(["a"])).requiresFullReload)
        #expect(ChatTableUpdate.between(rows(["a"]), []).requiresFullReload)
        let old = rows((0..<100).map { "old\($0)" })
        let new = rows((0..<100).map { "new\($0)" })
        #expect(ChatTableUpdate.between(old, new).requiresFullReload)
    }
}

@Suite("Chat row height cache")
struct ChatRowHeightCacheTests {
    @Test("A stored height is exact at its width and provisional after the width changes")
    func widthInvalidation() {
        var cache = ChatRowHeightCache()
        cache.setWidth(600)
        let changed1 = cache.store(120.2, for: "a")
        #expect(changed1)
        #expect(cache.height(for: "a") == 120.5)
        #expect(cache.isExact("a"))
        let changed2 = cache.setWidth(600)
        #expect(!changed2)
        let changed3 = cache.setWidth(800)
        #expect(changed3)
        #expect(!cache.isExact("a"))
        #expect(cache.height(for: "a") == 120.5)
        let changed4 = cache.store(100, for: "a")
        #expect(changed4)
        #expect(cache.isExact("a"))
    }

    @Test("Measurement noise does not count as a change; a payload change keeps the height provisional")
    func toleranceAndInvalidate() {
        var cache = ChatRowHeightCache()
        cache.setWidth(500)
        cache.store(80.1, for: "a")
        let changed5 = cache.store(80.4, for: "a")
        #expect(!changed5)
        let changed6 = cache.store(90, for: "a")
        #expect(changed6)
        cache.invalidate("a")
        #expect(!cache.isExact("a"))
        #expect(cache.height(for: "a") == 90)
        cache.invalidateAll()
        #expect(!cache.isExact("a"))
    }

    @Test("Invalid heights are rejected and departed rows are pruned")
    func rejectAndPrune() {
        var cache = ChatRowHeightCache()
        cache.setWidth(500)
        let changed7 = cache.store(.nan, for: "a")
        #expect(!changed7)
        let changed8 = cache.store(-1, for: "a")
        #expect(!changed8)
        #expect(cache.height(for: "a") == nil)
        cache.store(40, for: "a")
        cache.store(50, for: "b")
        cache.prune(keeping: ["b"])
        #expect(cache.height(for: "a") == nil)
        #expect(cache.count == 1)
        cache.removeAll()
        #expect(cache.count == 0)
    }

    @Test("Resolved heights use fixed spacers, then measurements, then a text-length estimate")
    func resolvedHeights() {
        var cache = ChatRowHeightCache()
        cache.setWidth(700)
        let list = rows(["short"])
        #expect(cache.resolvedHeight(for: list[0]) == 10)
        #expect(cache.resolvedHeight(for: list[2]) == 28)
        let short = ChatTableRow(id: "s", kind: .message(message("s", "hi"), ChatMessageRowState()))
        let long = ChatTableRow(id: "l", kind: .message(message("l", String(repeating: "x", count: 4_000)), ChatMessageRowState()))
        #expect(cache.resolvedHeight(for: long) > cache.resolvedHeight(for: short))
        #expect(cache.resolvedHeight(for: short) > 0)
        cache.store(333, for: "s")
        #expect(cache.resolvedHeight(for: short) == 333)
    }
}

@Suite("Chat table geometry")
struct ChatTableGeometryTests {
    private let geometry = ChatTableGeometry(
        originY: 1_000, boundsHeight: 600, topInset: 52, bottomInset: 0, contentHeight: 3_000
    )

    @Test("Visible band, distance from bottom and offset limits account for the toolbar inset")
    func band() {
        #expect(geometry.visibleTop == 1_052)
        #expect(geometry.visibleBottom == 1_600)
        #expect(geometry.viewportHeight == 548)
        #expect(geometry.distanceFromBottom == 1_400)
        #expect(geometry.minOriginY == -52)
        #expect(geometry.bottomOriginY == 2_400)
        #expect(geometry.clamped(-500) == -52)
        #expect(geometry.clamped(9_999) == 2_400)
        #expect(geometry.clamped(.nan) == -52)
        #expect(geometry.isContentUnderTopBar)
    }

    @Test("Row anchors put the row at the top, center or bottom of the band, clamped")
    func rowAnchors() {
        #expect(geometry.originY(forRowMinY: 1_500, maxY: 1_600, anchor: .top) == 1_448)
        #expect(geometry.originY(forRowMinY: 1_500, maxY: 1_600, anchor: .bottom) == 1_000)
        #expect(geometry.originY(forRowMinY: 1_500, maxY: 1_600, anchor: .center) == CGFloat(1_550 - 52 - 274))
        #expect(geometry.originY(forRowMinY: 2_950, maxY: 3_000, anchor: .top) == 2_400)
        #expect(geometry.originY(forRowMinY: 0, maxY: 40, anchor: .bottom) == -52)
    }

    @Test("A short conversation rests at the top, under the inset, and counts as at the bottom")
    func shortContent() {
        let short = ChatTableGeometry(originY: -52, boundsHeight: 600, topInset: 52, contentHeight: 300)
        #expect(short.bottomOriginY == -52)
        #expect(short.distanceFromBottom == 0)
        #expect(short.bottomBucket?.isWithinReArm == true)
        #expect(!short.isContentUnderTopBar)
    }

    @Test("The bottom bucket matches the SwiftUI list's, and the sample carries it")
    func bucketAndSample() {
        let atBottom = ChatTableGeometry(originY: 2_400, boundsHeight: 600, topInset: 52, contentHeight: 3_000)
        #expect(atBottom.bottomBucket == HCChatScrollPolicy.bottomBucket(contentOffsetY: 2_400, contentHeight: 3_000, containerHeight: 548, topInset: 52))
        #expect(atBottom.bottomBucket?.isWithinReArm == true)
        #expect(geometry.bottomBucket?.isFarFromBottom == true)
        let stranded = ChatTableGeometry(originY: 5_000, boundsHeight: 600, contentHeight: 3_000)
        #expect(stranded.bottomBucket?.isStranded == true)
        #expect(ChatTableGeometry(originY: 0, boundsHeight: 0, contentHeight: 10).bottomBucket == nil)

        let sample = ScrollSample(atBottom)
        #expect(sample.bucket == atBottom.bottomBucket)
        #expect(sample.band.top == HCChatScrollPolicy.quantizedBandValue(2_452))
        #expect(sample.isContentUnderTopBar)
    }

    @MainActor
    @Test("The tracker built from a snapshot answers with the SwiftUI list's rules")
    func tracker() {
        var snapshot = ChatTableGeometry(originY: 1_000, boundsHeight: 600, contentHeight: 3_000)
        snapshot.visibleMessageRows = [
            .init(id: "cut", minY: 900, maxY: 1_100),
            .init(id: "top", minY: 1_120, maxY: 1_400),
            .init(id: "low", minY: 1_420, maxY: 1_700),
        ]
        let tracker = snapshot.makeTracker()
        #expect(tracker.isOnScreen("top"))
        #expect(!tracker.isOnScreen("absent"))
        #expect(tracker.isAnchorAligned("top"))
        #expect(!tracker.isAnchorAligned("low"))
        #expect(tracker.hasVisibleRows)
        #expect(tracker.viewportOverlapsContent == true)
        #expect(tracker.topVisibleId(in: [message("cut"), message("top"), message("low")]) == "top")
        #expect(tracker.distanceFromBottom == 1_400)
    }
}

@Suite("Chat table viewport anchoring")
struct ChatTableViewportAnchorTests {
    private let geometry = ChatTableGeometry(originY: 1_000, boundsHeight: 600, topInset: 52, contentHeight: 3_000)

    @Test("A following reader anchors to the bottom, flush within re-arm")
    func bottomAnchor() {
        let near = ChatTableGeometry(originY: 2_390, boundsHeight: 600, topInset: 52, contentHeight: 3_000)
        #expect(ChatTableViewportAnchor.capture(near, followsBottom: true, firstRow: nil) == .bottom(distance: 0))
        #expect(ChatTableViewportAnchor.capture(geometry, followsBottom: true, firstRow: nil) == .bottom(distance: 1_400))
        // The live reply grew 200 pt: the following reader stays flush at the new bottom.
        let grown = ChatTableGeometry(originY: 2_390, boundsHeight: 600, topInset: 52, contentHeight: 3_200)
        #expect(ChatTableViewportAnchor.bottom(distance: 0).restoredOriginY(in: grown, rowMinY: { _ in nil }) == 2_600)
    }

    @Test("A reader in history keeps their row where it was when older rows are inserted above")
    func rowAnchorAcrossPrepend() {
        let row = ChatTableGeometry.Row(id: "m5", minY: 1_100, maxY: 1_300)
        let anchor = ChatTableViewportAnchor.capture(geometry, followsBottom: false, firstRow: row)
        #expect(anchor == .row(id: "m5", offsetFromTop: 48))
        var after = geometry
        after.contentHeight = 3_900
        let origin = anchor.restoredOriginY(in: after, rowMinY: { $0 == "m5" ? 2_000 : nil })
        #expect(origin == 1_900)
        #expect(anchor.restoredOriginY(in: after, rowMinY: { _ in nil }) == nil)
        #expect(ChatTableViewportAnchor.none.restoredOriginY(in: after, rowMinY: { _ in 0 }) == nil)
        #expect(ChatTableViewportAnchor.capture(geometry, followsBottom: false, firstRow: nil) == .none)
    }

    @Test("The anchor row skips removed rows and rows that grow from above the band's top")
    func anchorRowSelection() {
        let candidates: [ChatTableGeometry.Row] = [
            .init(id: "straddling", minY: 1_000, maxY: 1_150),
            .init(id: "next", minY: 1_150, maxY: 1_400),
        ]
        #expect(ChatTableViewportAnchor.anchorRow(among: candidates, visibleTop: 1_052)?.id == "straddling")
        #expect(ChatTableViewportAnchor.anchorRow(among: candidates, visibleTop: 1_052, resizedIds: ["straddling"])?.id == "next")
        #expect(ChatTableViewportAnchor.anchorRow(among: candidates, visibleTop: 1_052, removedIds: ["straddling"])?.id == "next")
        // A resized row fully on screen keeps its top fixed and grows downward.
        #expect(ChatTableViewportAnchor.anchorRow(among: candidates, visibleTop: 990, resizedIds: ["straddling"])?.id == "straddling")
        #expect(ChatTableViewportAnchor.anchorRow(among: candidates, visibleTop: 1_500) == nil)
    }
}

@Suite("Chat table scroll phases")
struct ChatTableScrollPhaseTrackerTests {
    @Test("A trackpad flick goes interacting → decelerating → idle, bracketed by live scrolling")
    func trackpadFlick() {
        var tracker = ChatTableScrollPhaseTracker()
        var transitions: [HCChatScrollPolicy.ScrollPhaseKind] = []
        func feed(_ input: ChatTableScrollPhaseTracker.Input) {
            if let change = tracker.handle(input) { transitions.append(change.new) }
        }
        feed(.wheel(phase: .mayBegin, momentum: .none))
        feed(.liveScrollStarted)
        feed(.wheel(phase: .began, momentum: .none))
        feed(.wheel(phase: .changed, momentum: .none))
        feed(.wheel(phase: .ended, momentum: .none))
        feed(.wheel(phase: .none, momentum: .began))
        feed(.wheel(phase: .none, momentum: .changed))
        feed(.wheel(phase: .none, momentum: .ended))
        #expect(tracker.phase == .decelerating)
        feed(.liveScrollEnded)
        #expect(transitions == [.interacting, .decelerating, .idle])
        #expect(!tracker.needsWheelIdleTimer)
    }

    @Test("A classic mouse wheel interacts until its idle timer fires")
    func legacyWheel() {
        var tracker = ChatTableScrollPhaseTracker()
        #expect(tracker.handle(.wheelIdle) == nil)
        #expect(tracker.handle(.wheel(phase: .none, momentum: .none))?.new == .interacting)
        #expect(tracker.needsWheelIdleTimer)
        #expect(tracker.handle(.wheel(phase: .none, momentum: .none)) == nil)
        #expect(tracker.handle(.wheelIdle)?.new == .idle)
        #expect(!tracker.needsWheelIdleTimer)
    }

    @Test("Fingers lifted outside live scrolling are closed by the idle timer; a scroller drag ends with live scrolling")
    func liftOutsideLiveScroll() {
        var tracker = ChatTableScrollPhaseTracker()
        _ = tracker.handle(.wheel(phase: .began, momentum: .none))
        #expect(tracker.handle(.wheel(phase: .ended, momentum: .none)) == nil)
        #expect(tracker.needsWheelIdleTimer)
        #expect(tracker.handle(.wheelIdle)?.new == .idle)

        #expect(tracker.handle(.liveScrollStarted)?.new == .interacting)
        #expect(tracker.handle(.wheelIdle) == nil)
        #expect(tracker.handle(.liveScrollEnded)?.new == .idle)
    }

    @Test("The phases drive the controller's user-scroll transitions like SwiftUI's on macOS")
    func controllerTransitions() {
        let began = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: false, oldPhase: .idle, newPhase: .interacting, allowIdleDeceleration: true)
        #expect(began.transition == .began)
        let coasting = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: true, oldPhase: .interacting, newPhase: .decelerating, allowIdleDeceleration: true)
        #expect(coasting.transition == .none && coasting.isUserScrolling)
        let ended = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: true, oldPhase: .decelerating, newPhase: .idle, allowIdleDeceleration: true)
        #expect(ended.transition == .ended)
    }
}
