import CoreGraphics
import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawChatUI
import HappyClawKit
import SwiftUI
import Testing
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif

private func message(_ id: String) -> ChatMessage {
    ChatMessage(
        id: id, chatJid: "ws:test", sender: "user", senderName: "HappyClaw",
        content: "row", timestamp: "2026-12-07T00:00:00Z", isFromMe: false
    )
}

// MARK: - Deferred scroll events (Mac table)

@MainActor
@Suite("Chat scroll event relay")
struct ChatScrollEventRelayTests {
    @MainActor
    private final class Turns {
        var waiting: [@MainActor () -> Void] = []
        func run() {
            let work = waiting
            waiting.removeAll()
            for item in work { item() }
        }
    }

    private static func sample(bucket: Int, underTopBar: Bool = false) -> ScrollSample {
        ScrollSample(
            isContentUnderTopBar: underTopBar,
            band: ChatVisibleBand(top: bucket * 10, bottom: bucket * 10 + 100, contentHeight: 1_000),
            bucket: nil
        )
    }

    @Test("Nothing is delivered until the next turn; phases and samples keep their order, samples coalesce")
    func orderAndCoalescing() {
        let turns = Turns()
        let relay = ChatScrollEventRelay(schedule: { turns.waiting.append($0) })
        var log: [String] = []
        relay.onScrollPhase = { _, new in log.append("phase \(new)") }
        relay.onScrollSample = { old, new in log.append("sample \(old.band.top)->\(new.band.top)") }

        relay.sampleChanged(Self.sample(bucket: 1))
        relay.sampleChanged(Self.sample(bucket: 2))
        relay.phaseChanged(old: .idle, new: .interacting)
        relay.sampleChanged(Self.sample(bucket: 3))
        relay.sampleChanged(Self.sample(bucket: 4))
        #expect(log.isEmpty)
        #expect(turns.waiting.count == 1)

        turns.run()
        #expect(log == ["sample 0->20", "phase interacting", "sample 20->40"])
        #expect(relay.pending.isEmpty)
    }

    @Test("A sample equal to the last delivered one is dropped; a cancelled relay delivers nothing")
    func dedupeAndCancel() {
        let turns = Turns()
        let relay = ChatScrollEventRelay(schedule: { turns.waiting.append($0) })
        var samples = 0
        relay.onScrollSample = { _, _ in samples += 1 }
        relay.sampleChanged(Self.sample(bucket: 1))
        turns.run()
        relay.sampleChanged(Self.sample(bucket: 2))
        relay.sampleChanged(Self.sample(bucket: 1))
        turns.run()
        #expect(samples == 1)

        relay.sampleChanged(Self.sample(bucket: 5))
        relay.cancel()
        turns.run()
        relay.phaseChanged(old: .idle, new: .interacting)
        #expect(turns.waiting.isEmpty)
        #expect(samples == 1)
    }
}

// MARK: - Load-older row (Mac table)

@Suite("Chat load-older row")
struct ChatLoadOlderRowTests {
    private static func rows(_ ids: [String], startIndex: Int) -> [ChatTableRow] {
        ChatTableRow.timeline(
            messages: ids.map(message),
            renderedStartIndex: startIndex,
            state: { _ in ChatMessageRowState() },
            showsLoadOlder: true,
            isLoadingOlder: false,
            showsConnectionWarning: false,
            showsLiveTurn: false,
            error: nil
        )
    }

    private static func autoLoads(oldestId: String?, startIndex: Int, last: String?) -> Bool {
        ChatLoadOlderAutoPagination.shouldAutoLoad(
            isLoading: false, isUserScrolling: true, isFarFromBottom: true, renderedStartIndex: startIndex,
            hasSettledInitialScroll: true, isRestoringAnchor: false, oldestId: oldestId, lastAutoLoadedOldestId: last
        )
    }

    /// Should-fix review: the row carried only `isLoading`, so after the first page its cell was
    /// not rebuilt and its `onAppear` kept the first page's oldest id: pagination stopped.
    @Test("After the first page the load-older row changes, and its new oldest id loads the second page")
    func secondPageStillTriggers() throws {
        let firstPage = Self.rows((20..<40).map { "m\($0)" }, startIndex: 20)
        let first = try #require(firstPage.first { $0.id == ChatTableRow.loadOlderId })
        #expect(first.kind == .loadOlder(isLoading: false, oldestId: "m20", renderedStartIndex: 20))
        #expect(Self.autoLoads(oldestId: "m20", startIndex: 20, last: nil))

        // First page landed: the row's payload changed, so the table reloads it.
        let secondPage = Self.rows((0..<40).map { "m\($0)" }, startIndex: 0)
        let update = ChatTableUpdate.between(firstPage, secondPage)
        let index = try #require(secondPage.firstIndex { $0.id == ChatTableRow.loadOlderId })
        #expect(update.reloaded.contains(index))
        #expect(secondPage[index].kind == .loadOlder(isLoading: false, oldestId: "m0", renderedStartIndex: 0))
        // The rebuilt row asks for the next page; the stale one would have been deduplicated.
        #expect(Self.autoLoads(oldestId: "m0", startIndex: 0, last: "m20"))
        #expect(!Self.autoLoads(oldestId: "m20", startIndex: 20, last: "m20"))
    }

    @Test("Auto-pagination waits for the reader to leave the bottom and for an initial landing to settle")
    func autoPaginationGuards() {
        func load(scrolling: Bool, far: Bool, start: Int, settled: Bool, restoring: Bool, loading: Bool = false) -> Bool {
            ChatLoadOlderAutoPagination.shouldAutoLoad(
                isLoading: loading, isUserScrolling: scrolling, isFarFromBottom: far, renderedStartIndex: start,
                hasSettledInitialScroll: settled, isRestoringAnchor: restoring, oldestId: "m0", lastAutoLoadedOldestId: nil
            )
        }
        #expect(load(scrolling: true, far: false, start: 5, settled: false, restoring: true))
        #expect(load(scrolling: false, far: true, start: 0, settled: false, restoring: true))
        #expect(load(scrolling: false, far: true, start: 5, settled: true, restoring: false))
        #expect(!load(scrolling: false, far: true, start: 5, settled: false, restoring: false))
        #expect(!load(scrolling: false, far: true, start: 5, settled: true, restoring: true))
        #expect(!load(scrolling: false, far: false, start: 0, settled: true, restoring: false))
        #expect(!load(scrolling: true, far: true, start: 0, settled: true, restoring: false, loading: true))
    }

    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    @MainActor
    @Test("A table cell rebuilds the load-older row when its pagination inputs change, not when they repeat")
    func tableCellRebuildsChangedRow() {
        let cell = ChatTableCellView(frame: .zero)
        var builtFor: [String?] = []
        let make: (ChatTableRow) -> AnyView = { row in
            if case let .loadOlder(_, oldestId, _) = row.kind { builtFor.append(oldestId) }
            return AnyView(EmptyView())
        }
        let firstRow = ChatTableRow(id: ChatTableRow.loadOlderId, kind: .loadOlder(isLoading: false, oldestId: "m20", renderedStartIndex: 20))
        cell.show(firstRow, generation: 0, makeRoot: make)
        cell.show(firstRow, generation: 0, makeRoot: make)
        cell.show(
            ChatTableRow(id: ChatTableRow.loadOlderId, kind: .loadOlder(isLoading: false, oldestId: "m0", renderedStartIndex: 0)),
            generation: 0, makeRoot: make
        )
        #expect(builtFor == ["m20", "m0"])
    }
    #endif
}

// MARK: - Shared row content

@Suite("Chat list shared row content")
struct ChatListRowContentTests {
    @Test("Table rows map to the shared content; spacers and the load-older row draw their own")
    func tableRows() {
        let rows = ChatTableRow.timeline(
            messages: [message("a")],
            state: { _ in ChatMessageRowState() },
            showsLoadOlder: true,
            isLoadingOlder: false,
            showsConnectionWarning: true,
            showsLiveTurn: true,
            error: "boom"
        )
        #expect(rows.map(\.listContent) == [
            nil, nil, .message(message("a"), ChatMessageRowState()), .liveNotice, .liveTurn, .error("boom"), nil,
        ])
    }

    @Test("Collection rows map to the same shared content")
    func collectionRows() {
        let contents: [ChatCollectionRowContent] = [
            .loading, .emptyState(.hero, workspaceKey: "w"), .loadOlder(isLoading: true),
            .message(message("a"), ChatMessageRowState()), .liveNotice, .liveTurn, .errorBanner("boom"),
        ]
        #expect(contents.map(\.listContent) == [
            .loading, .emptyState(.hero), nil, .message(message("a"), ChatMessageRowState()), .liveNotice, .liveTurn, .error("boom"),
        ])
    }
}

// MARK: - Appearance fingerprint (both engines)

@Suite("Chat row environment fingerprint")
struct ChatRowEnvironmentFingerprintTests {
    private static let column = ChatCollectionColumn(horizontalPadding: 14, contentMaxWidth: 720)

    /// Should-fix review: the iOS appearance missed contrast, bold text and layout direction, so
    /// rows on screen kept rendering for the old values.
    @Test("Contrast, bold text and layout direction reconfigure the collection's hosted rows, like the table's")
    func collectionAppearanceCoversTheTableFingerprint() {
        let base = EnvironmentValues()
        let baseline = ChatCollectionAppearance(column: Self.column, environment: base)
        #expect(baseline == ChatCollectionAppearance(column: Self.column, environment: base))
        #expect(baseline.environment == ChatRowEnvironmentFingerprint(base))

        var contrast = base
        // `colorSchemeContrast` is read-only; its underscored storage is what the system sets.
        contrast._colorSchemeContrast = base.colorSchemeContrast == .increased ? .standard : .increased
        var bold = base
        bold.legibilityWeight = base.legibilityWeight == .bold ? .regular : .bold
        var direction = base
        direction.layoutDirection = base.layoutDirection == .rightToLeft ? .leftToRight : .rightToLeft
        for changed in [contrast, bold, direction] {
            #expect(ChatRowEnvironmentFingerprint(changed) != ChatRowEnvironmentFingerprint(base))
            #expect(ChatCollectionAppearance(column: Self.column, environment: changed) != baseline)
        }
        let wider = ChatCollectionColumn(horizontalPadding: 24, contentMaxWidth: 720)
        #expect(ChatCollectionAppearance(column: wider, environment: base) != baseline)
    }
}

// MARK: - Snapshot landing (iOS collection)

@Suite("Chat collection snapshot landing")
struct ChatCollectionSnapshotLandingTests {
    private static func geometry(offset: CGFloat, content: CGFloat) -> ChatCollectionGeometry {
        ChatCollectionGeometry(contentOffsetY: offset, contentHeight: content, boundsHeight: 800, insetTop: 100, insetBottom: 0)
    }

    @Test("An older page prepended above the reader keeps their row in place")
    func olderPageKeepsReadingPosition() throws {
        // The reader's row sat at y = 500 with the offset at 400; a 1 200 pt page lands above it.
        let anchor = ChatCollectionAnchor(id: .message("m20"), minY: 500)
        let after = Self.geometry(offset: 400, content: 4_200)
        let target = ChatCollectionSnapshotLanding.offset(
            isFollowing: false, anchor: anchor, anchorNewMinY: 1_700, offsetBefore: 400, geometry: after
        )
        let landed = try #require(target)
        #expect(landed == 1_600)
        // The row is back where the reader saw it, 100 pt below the offset.
        let rowBelowOffsetBefore: CGFloat = 500 - 400
        #expect(1_700 - landed == rowBelowOffsetBefore)
    }

    @Test("What UIKit already shifted is not shifted twice; small drift and missing anchors leave the offset")
    func partialShiftAndNoOps() {
        let anchor = ChatCollectionAnchor(id: .message("m20"), minY: 500)
        // UIKit already moved the offset by the full 1 200 pt.
        #expect(ChatCollectionSnapshotLanding.offset(
            isFollowing: false, anchor: anchor, anchorNewMinY: 1_700, offsetBefore: 400,
            geometry: Self.geometry(offset: 1_600, content: 4_200)
        ) == nil)
        #expect(ChatCollectionSnapshotLanding.offset(
            isFollowing: false, anchor: anchor, anchorNewMinY: 500.2, offsetBefore: 400,
            geometry: Self.geometry(offset: 400, content: 3_000)
        ) == nil)
        #expect(ChatCollectionSnapshotLanding.offset(
            isFollowing: false, anchor: nil, anchorNewMinY: nil, offsetBefore: 400,
            geometry: Self.geometry(offset: 400, content: 3_000)
        ) == nil)
        #expect(ChatCollectionSnapshotLanding.offset(
            isFollowing: false, anchor: anchor, anchorNewMinY: nil, offsetBefore: 400,
            geometry: Self.geometry(offset: 400, content: 3_000)
        ) == nil)
    }

    @Test("A following reader lands on the bottom; a compensation past the end is clamped")
    func followingAndClamp() {
        let after = Self.geometry(offset: 400, content: 3_000)
        #expect(ChatCollectionSnapshotLanding.offset(
            isFollowing: true, anchor: nil, anchorNewMinY: nil, offsetBefore: 400, geometry: after
        ) == after.maxOffsetY)
        let atBottom = Self.geometry(offset: after.maxOffsetY, content: 3_000)
        #expect(ChatCollectionSnapshotLanding.offset(
            isFollowing: true, anchor: nil, anchorNewMinY: nil, offsetBefore: 400, geometry: atBottom
        ) == nil)
        let anchor = ChatCollectionAnchor(id: .message("m20"), minY: 500)
        #expect(ChatCollectionSnapshotLanding.offset(
            isFollowing: false, anchor: anchor, anchorNewMinY: 9_000, offsetBefore: 400, geometry: after
        ) == after.maxOffsetY)
    }
}

// MARK: - Hosted row identity (iOS collection)

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
/// Records the `@State` token each evaluation of the probe sees.
@MainActor
private final class StateTokenLog {
    var tokens: [UUID] = []
}

private struct StateTokenProbe: View {
    let log: StateTokenLog
    @State private var token = UUID()

    var body: some View {
        let token = token
        let log = log
        return Color.clear
            .frame(width: 10, height: 10)
            .onAppear { log.tokens.append(token) }
            .onChange(of: token) { _, new in log.tokens.append(new) }
    }
}

@MainActor
@Suite("Chat collection hosted row identity", .serialized)
struct ChatCollectionHostedRowIdentityTests {
    private func root(_ id: ChatCollectionItemID, log: StateTokenLog) -> ChatCollectionHostedRow<StateTokenProbe> {
        ChatCollectionHostedRow(rowID: id, environment: EnvironmentValues()) { StateTokenProbe(log: log) }
    }

    /// Lays the view out until `condition` holds, yielding the main actor in between so the
    /// hosted view's appearance callbacks run. Gives up after `limit`.
    private func settle(_ view: NSView, limit: Duration = .seconds(5), until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while true {
            view.layoutSubtreeIfNeeded()
            if condition() { return true }
            if ContinuousClock.now >= deadline { return false }
            await Task.yield()
        }
    }

    /// BLOCKER review: every cell's `UIHostingConfiguration` has this root type, so a reused cell
    /// updated the previous row's view in place and kept its `@State` (original image, swipe
    /// offset, copied flag, image phase). The row id is now the hosted content's identity.
    @Test("A reused hosting view keeps state for the same row and starts fresh for another row")
    func stateIsRowScoped() async throws {
        let log = StateTokenLog()
        let hosting = NSHostingView(rootView: root(.message("a"), log: log))
        hosting.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        let appeared = await settle(hosting) { log.tokens.count == 1 }
        #expect(appeared)
        let first = try #require(log.tokens.first)

        // Reconfiguring the same row (new content, same id) keeps its state.
        hosting.rootView = root(.message("a"), log: log)
        let changed = await settle(hosting, limit: .milliseconds(200)) { log.tokens.count > 1 }
        #expect(!changed)
        #expect(log.tokens == [first])

        // The cell is reused for another message: its state must not leak into it.
        hosting.rootView = root(.message("b"), log: log)
        let reset = await settle(hosting) { log.tokens.count == 2 }
        #expect(reset)
        #expect(log.tokens.last != first)
    }
}
#endif
