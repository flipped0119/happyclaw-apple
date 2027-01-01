#if DEBUG
import Foundation
import SwiftUI
import Testing
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

private final class LazyListCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("SwiftUI List true lazy loading: flat row identity, styling, and chunked preview integration")
@MainActor
struct SessionListLazyFlatRowTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_796_774_400)
    private static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private static func iso(secondsAgo: Int) -> String {
        ISO8601DateFormatter().string(from: fixedNow.addingTimeInterval(TimeInterval(-secondsAgo)))
    }

    @Test("Workspace workers share one disclosure and keep session actions isolated")
    func workerDirectoryRows() {
        let ws = WorkspaceGroup(jid: "ws", name: "Directory", folder: "dir")
        let workers = (1...16).map { index in
            SessionInfo(id: "w\(index)", name: "Worker \(index)", createdAt: "now",
                        lastMessagePreview: index == 16 ? "needle" : nil, sourceKind: "work_item")
        }
        let chat = SessionInfo(id: "chat", name: "Chat", createdAt: "now")
        let sessions = [ws.jid: workers + [chat]]
        func rows(query: String = "", running: Bool = false) -> [HCWorkspaceDirectoryRow] {
            HCWorkspaceDirectoryLayout.rows(
                workspaces: [ws], sessionsByWorkspace: sessions, trimmedQuery: query,
                isLoadingSessions: false, isWorkspaceExpanded: { _ in true },
                visibleSessionLimit: { _ in 1 }, initialSessionsPerWorkspace: 1,
                unloadedSessionCount: { _ in 2 }, isRunning: { _, session in session.id == "w16" },
                groupWorkItems: true, isRunningFilterActive: running,
                activeSessionIdForWorkspace: { _ in "w15" }
            )
        }
        let result = rows()
        #expect(Set(result.map(\.id)).count == result.count)
        #expect(result.count == 20)
        for row in result {
            switch row.kind {
            case let .workItemGroupHeader(_, count, running, label, active, expanded, forced):
                #expect(row.swipeScope == .disabled)
                #expect(count == 16 && running == 1)
                #expect(label == "后台任务运行中")
                #expect(active && expanded && !forced)
            case let .workItemGroupShowMore(_, remaining):
                #expect(row.swipeScope == .disabled)
                #expect(remaining == 1)
                #expect(row.nextWorkItemLimit == 35)
            case let .workItemSession(_, worker):
                #expect(row.swipeScope == .session(workspace: ws, session: worker))
            case let .showMore(_, remaining):
                #expect(remaining == 2)
            default: break
            }
        }
        #expect(result.contains { $0.swipeScope == .session(workspace: ws, session: chat) })
        for filtered in [rows(query: "NEEDLE"), rows(query: "Worker 16"), rows(running: true)] {
            #expect(filtered.compactMap { row -> String? in
                if case let .workItemSession(_, session) = row.kind { return session.id }
                return nil
            } == ["w16"])
        }
        #expect(rows(query: "Directory").count == 19)
    }

    @Test("1,200 sessions with pinned, automation runs, and folded work items produce globally unique flat IDs within budget")
    func largeFeedFlatRowIdentityUniquenessAndBuildBudget() throws {
        let defaults = try #require(TestDefaults.suite(named: "io.happyclaw.lazylist.\(UUID().uuidString)"))
        let store = AppStore(
            keychain: LazyListCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )

        let wsCount = 6
        let sessionsPerWs = 200
        var workspaces: [WorkspaceGroup] = []
        var sessionsByWorkspace: [String: [SessionInfo]] = [:]
        var workItems: [WorkItem] = []

        for w in 0..<wsCount {
            let jid = "web:ws-\(w)"
            workspaces.append(WorkspaceGroup(jid: jid, name: "工作区 \(w)", folder: "ws-\(w)"))
            var sessions: [SessionInfo] = []
            sessions.reserveCapacity(sessionsPerWs)
            for s in 0..<sessionsPerWs {
                let id = "s-\(s)"
                let age = (w * sessionsPerWs + s) * 90
                let isWorker = s % 25 == 2 || s % 25 == 3
                let isAutomation = s % 25 == 4 || s % 25 == 5
                let session = SessionInfo(
                    id: id,
                    name: isAutomation ? "定时任务 \(s)" : "对话 \(w)-\(s)",
                    status: s % 40 == 0 ? "running" : "idle",
                    createdAt: Self.iso(secondsAgo: age + 60),
                    lastActiveAt: Self.iso(secondsAgo: age),
                    pinnedAt: s == 0 ? Self.iso(secondsAgo: 10) : nil,
                    lastMessagePreview: "最新消息 \(w)-\(s)",
                    sourceKind: isWorker ? "work_item" : (isAutomation ? "automation" : nil)
                )
                sessions.append(session)
                if isWorker {
                    let parentIndex = s - (s % 25) + 1
                    let parentId = "s-\(parentIndex)"
                    let stage = (s % 25 == 2) ? "answer" : "ended"
                    workItems.append(
                        WorkItem(
                            id: "wi-\(w)-\(s)",
                            title: "后台任务 \(w)-\(s)",
                            status: stage == "ended" ? "ended" : "open",
                            updatedAt: Self.iso(secondsAgo: age),
                            workspaceJid: jid,
                            agentId: id,
                            stage: stage,
                            attention: stage == "answer" ? "需要确认" : nil,
                            origin: "delegated",
                            originAgentId: parentId,
                            seq: s
                        )
                    )
                }
            }
            sessionsByWorkspace[jid] = sessions
        }

        store.workspaces = workspaces
        store.sessionsByWorkspace = sessionsByWorkspace
        for item in workItems {
            store.handleSocketEvent(.workItemUpdated(item))
        }

        let start = ContinuousClock.now
        let model = SessionFeedModel(store: store, promotePinned: true, userDefaults: defaults)
        model.workItemsLoader = { _ in true }
        model.sync(now: Self.fixedNow, calendar: Self.utc)

        // Advance incremental paging across all 1,200 sessions so every section & entry is exercised.
        var pages = 0
        while let triggerId = model.prefetchTriggerId, pages < 60 {
            model.handleRowAppear(triggerId, now: Self.fixedNow, calendar: Self.utc)
            pages += 1
        }

        // Expand one parent fold and one automation group to cover all 5 flat entry variants.
        if let firstDisclosure = model.renderedSections.flatMap(\.entries).compactMap({ entry -> String? in
            if case .workItem(.disclosure(let d)) = entry { return d.parentRowId }
            return nil
        }).first {
            model.toggleWorkItemFold(firstDisclosure)
            model.toggleWorkItemEndedFold(firstDisclosure)
        }
        if let firstGroup = model.renderedSections.flatMap(\.entries).compactMap({ entry -> String? in
            if case .automationGroup(let g) = entry { return g.id }
            return nil
        }).first {
            model.toggleGroup(firstGroup)
        }
        model.sync(now: Self.fixedNow, calendar: Self.utc)

        let lifted = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
        let flatIDs = SessionFeedListRowStyle.flattenedEntryIDs(in: lifted)
        let duplicates = SessionFeedListRowStyle.duplicateEntryIDs(in: lifted)
        let elapsed = start.duration(to: .now)

        #expect(duplicates.isEmpty)
        #expect(flatIDs.count == Set(flatIDs).count)
        #expect(flatIDs.count >= 900)
        // Must stay well under a generous Debug-build wall-clock ceiling.
        #expect(elapsed < .seconds(5))
    }

    @Test("SessionFeedListRowStyle keeps separators, insets, and selection consistent across all entry kinds")
    func rowStyleParityAcrossEntryKinds() {
        let baseRow = SessionRowViewState(
            id: "ws::s1",
            runtimeKey: "ws#agent:s1",
            workspaceJid: "ws",
            sessionId: "s1",
            title: "对话",
            workspaceTag: nil,
            trailingStatus: nil,
            timeLabel: "刚刚",
            preview: "hi",
            isUnread: false,
            isPinned: false,
            isSelected: true,
            isAutomationRun: false,
            isSpawn: false,
            isImBindable: false,
            isWorkspaceReadOnly: false,
            accessibilityId: "row-s1",
            hasWorkItemFold: false
        )
        var foldedParent = baseRow
        foldedParent.hasWorkItemFold = true

        let disclosure = WorkItemFoldEntryViewState.disclosure(
            WorkItemDisclosureViewState(
                parentRowId: "ws::s1",
                rollup: WorkItemSessionFolding.Rollup([]),
                isExpanded: true,
                isLastInGroup: false
            )
        )
        let endedLast = WorkItemFoldEntryViewState.endedToggle(
            WorkItemEndedToggleViewState(parentRowId: "ws::s1", count: 1, isExpanded: false, isLastInGroup: true)
        )
        let group = AutomationGroupViewState(bucket: .today, count: 3, failedCount: 0, runningCount: 0, isExpanded: false)

        // Separators (compact card feed)
        #expect(SessionFeedListRowStyle.topSeparator(for: .row(baseRow)) == .automatic)
        #expect(SessionFeedListRowStyle.bottomSeparator(for: .row(baseRow)) == .automatic)
        #expect(SessionFeedListRowStyle.bottomSeparator(for: .row(foldedParent)) == .hidden)
        #expect(SessionFeedListRowStyle.topSeparator(for: .workItem(disclosure)) == .hidden)
        #expect(SessionFeedListRowStyle.bottomSeparator(for: .workItem(disclosure)) == .hidden)
        #expect(SessionFeedListRowStyle.topSeparator(for: .workItem(endedLast)) == .hidden)
        #expect(SessionFeedListRowStyle.bottomSeparator(for: .workItem(endedLast)) == .automatic)
        #expect(SessionFeedListRowStyle.topSeparator(for: .automationGroup(group)) == .automatic)
        #expect(SessionFeedListRowStyle.bottomSeparator(for: .automationGroup(group)) == .automatic)

        // Separators (sidebar column hides every horizontal separator across all entry kinds)
        for entry: SessionFeedRenderedEntry in [.row(baseRow), .row(foldedParent), .workItem(disclosure), .workItem(endedLast), .automationGroup(group)] {
            #expect(SessionFeedListRowStyle.topSeparator(for: entry, isSidebarColumn: true) == .hidden)
            #expect(SessionFeedListRowStyle.bottomSeparator(for: entry, isSidebarColumn: true) == .hidden)
        }
        #expect(SessionFeedListRowStyle.sidebarSelectionCornerRadius == 10)
        #expect(SessionFeedListRowStyle.sidebarSelectionHorizontalInset == 8)

        // Selection tint only on selected conversation rows beside a detail column.
        #expect(SessionFeedListRowStyle.showsSelectedBackground(for: .row(baseRow), hasDetailColumn: true) == true)
        #expect(SessionFeedListRowStyle.showsSelectedBackground(for: .row(baseRow), hasDetailColumn: false) == false)
        #expect(SessionFeedListRowStyle.showsSelectedBackground(for: .workItem(disclosure), hasDetailColumn: true) == false)
        #expect(SessionFeedListRowStyle.showsSelectedBackground(for: .automationGroup(group), hasDetailColumn: true) == false)

        // Insets match card feed vs sidebar column vs compact desktop expectations across all entry kinds.
        #expect(SessionFeedListRowStyle.insets(for: .row(baseRow), isCompactDesktop: false, cardVerticalInset: 9) == EdgeInsets(top: 9, leading: 12, bottom: 9, trailing: 16))
        #expect(SessionFeedListRowStyle.insets(for: .row(baseRow), isCompactDesktop: false, cardVerticalInset: 9, isSidebarColumn: true) == EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
        #expect(SessionFeedListRowStyle.insets(for: .row(baseRow), isCompactDesktop: true, cardVerticalInset: 9) == EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        #expect(SessionFeedListRowStyle.insets(for: .workItem(disclosure), isCompactDesktop: false, cardVerticalInset: 9) == WorkItemFoldMetrics.cardInsets)
        #expect(SessionFeedListRowStyle.insets(for: .workItem(disclosure), isCompactDesktop: false, cardVerticalInset: 9, isSidebarColumn: true) == EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        #expect(SessionFeedListRowStyle.insets(for: .automationGroup(group), isCompactDesktop: false, cardVerticalInset: 9) == EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
        #expect(SessionFeedListRowStyle.insets(for: .automationGroup(group), isCompactDesktop: true, cardVerticalInset: 9) == EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
    }

    @Test("Workspace directory and WorkItemsStandalone flat layouts guarantee unique IDs and deduplication")
    func directoryAndWorkItemsFlatRowsGuaranteeUniqueIDs() {
        let workspaces = (0..<120).map {
            WorkspaceGroup(jid: "web:dir-\($0)", name: "Dir \($0)", folder: "dir-\($0)")
        }
        var sessionsByWs: [String: [SessionInfo]] = [:]
        for ws in workspaces {
            sessionsByWs[ws.jid] = (0..<8).map { idx in
                SessionInfo(id: "s-\(idx)", name: "S \(idx)", status: idx == 0 ? "running" : "idle", createdAt: Self.iso(secondsAgo: idx * 60))
            }
        }
        let dirRows = HCWorkspaceDirectoryLayout.rows(
            workspaces: workspaces,
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "",
            isLoadingSessions: false,
            isWorkspaceExpanded: { $0.hasSuffix("0") },
            visibleSessionLimit: { _ in 5 },
            initialSessionsPerWorkspace: 5,
            foldsIdleWhenCollapsed: true
        )
        let dirIDs = dirRows.map(\.id)
        #expect(dirIDs.count == Set(dirIDs).count)
        for row in dirRows {
            switch row.kind {
            case .workspaceHeader:
                if case .workspace = row.swipeScope {} else { Issue.record("Header should have workspace swipe scope") }
            case .session, .workItemSession:
                if case .session = row.swipeScope {} else { Issue.record("Session should have session swipe scope") }
            case .loading, .emptyPrompt, .showMore, .collapse, .idleFold, .workItemGroupHeader, .workItemGroupShowMore:
                #expect(row.swipeScope == .disabled)
                #expect(row.swipeScope.resolvedActions(capabilities: HCDirectoryActionCapabilities()).isEmpty)
            }
        }

        // WorkItemsStandalone deduplicates duplicate work item IDs while preserving first-seen order.
        let duplicateItems = [
            WorkItem(id: "wi-1", title: "Task 1", status: "open", workspaceJid: "web:dir-0"),
            WorkItem(id: "wi-2", title: "Task 2", status: "open", workspaceJid: "web:dir-1"),
            WorkItem(id: "wi-1", title: "Task 1 duplicate", status: "ended", workspaceJid: "web:dir-0"),
        ]
        let wsNames = ["web:dir-0": "Dir 0", "web:dir-1": "Dir 1"]
        let flatWorkItems = WorkItemListLayout.rows(from: duplicateItems, workspaceNamesByJid: wsNames)
        #expect(flatWorkItems.map(\.id) == ["wi-1", "wi-2"])
        #expect(flatWorkItems.map(\.resolvedWorkspaceName) == ["Dir 0", "Dir 1"])
    }

    @Test("OffMainWork chunks 300KB source off main thread and per-chunk syntax highlighting matches displayText cache key")
    func offMainChunkingAndChunkHighlightCacheWorkForLargeFiles() async throws {
        let unit = "func compute(_ value: Int) -> Int { return value + 42 } // comment\n\n"
        let source = String(repeating: unit, count: 4_000) // ~270 KB with blank lines
        #expect(source.utf8.count > 250_000)

        let doc = await OffMainWork.run(priority: .userInitiated) {
            WorkspaceTextChunking.chunk(source)
        }
        #expect(doc.totalLines == 8_001)
        #expect(doc.chunks.count == 1_001)

        // Chunk near the end of a large file with blank lines gets highlighted via `displayText`
        // and hits the cache with the exact same `displayText` key queried by `WorkspaceCodeChunkRow`.
        let deepChunk = doc.chunks[500]
        #expect(deepChunk.lines.contains(""))
        let cache = WorkspaceChunkHighlightCache(capacity: 64)
        let palette = HappyClawPalette(scheme: HappyClawColorScheme.allCases[0], isDark: false, useAnthropicSerif: false)
        let attributed = cache.highlighted(text: deepChunk.displayText, language: "swift", palette: palette)
        #expect(cache.contains(text: deepChunk.displayText, language: "swift", palette: palette) == true)
        let distinctColors = Set(attributed.runs.compactMap(\.foregroundColor))
        #expect(distinctColors.count >= 3)
        #expect(cache.highlighted(text: deepChunk.displayText, language: "swift", palette: palette) == attributed)

        // LRU capacity eviction retains recently accessed chunks and evicts the least recently used.
        let boundedCache = WorkspaceChunkHighlightCache(capacity: 32)
        for index in 0..<32 {
            _ = boundedCache.highlighted(text: "let item\(index) = \(index)", language: "swift", palette: palette)
        }
        // Touch item0 so it moves to MRU; inserting item32 should evict item1 instead of item0.
        _ = boundedCache.highlighted(text: "let item0 = 0", language: "swift", palette: palette)
        _ = boundedCache.highlighted(text: "let item32 = 32", language: "swift", palette: palette)
        #expect(boundedCache.contains(text: "let item0 = 0", language: "swift", palette: palette) == true)
        #expect(boundedCache.contains(text: "let item1 = 1", language: "swift", palette: palette) == false)
        #expect(boundedCache.contains(text: "let item32 = 32", language: "swift", palette: palette) == true)

        // `warm(chunk:)` warms per-line keys for non-ASCII chunks so CJK/emoji rows hit the cache.
        let cjkDoc = WorkspaceTextChunking.chunk("let a = 1 // 中文\n\nlet b = 2")
        let cjkChunk = try #require(cjkDoc.chunks.first)
        #expect(cjkChunk.hasNonASCII == true)
        let cjkCache = WorkspaceChunkHighlightCache(capacity: 64)
        cjkCache.warm(chunk: cjkChunk, language: "swift", palette: palette)
        #expect(cjkCache.contains(text: "let a = 1 // 中文", language: "swift", palette: palette) == true)
        #expect(cjkCache.contains(text: " ", language: "swift", palette: palette) == true)
        #expect(cjkCache.contains(text: "let b = 2", language: "swift", palette: palette) == true)

        // `removeAll()` clears every entry cleanly and oversized single-line strings bypass caching.
        cjkCache.removeAll()
        #expect(cjkCache.contains(text: "let a = 1 // 中文", language: "swift", palette: palette) == false)
        let hugeLine = String(repeating: "a", count: 20_000)
        let hugeRendered = cjkCache.highlighted(text: hugeLine, language: "javascript", palette: palette)
        #expect(String(hugeRendered.characters).count == 20_000)
        #expect(cjkCache.contains(text: hugeLine, language: "javascript", palette: palette) == false)

        // Doubly-linked LRU cache releases cleanly on deinit without retain cycles.
        weak var weakCache: WorkspaceChunkHighlightCache?
        do {
            let ephemeral = WorkspaceChunkHighlightCache(capacity: 32)
            weakCache = ephemeral
            for idx in 0..<8 {
                _ = ephemeral.highlighted(text: "let k\(idx) = \(idx)", language: "swift", palette: palette)
            }
        }
        #expect(weakCache == nil)
    }

    @Test("WorkspaceMarkdownChunkRow defers selection only on stateless link-free leaf prose blocks")
    func markdownScrollSelectionDeferralProtectsStatefulBlocks() {
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.paragraph(id: 0, text: "hello"))) == true)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.heading(id: 1, level: 1, text: "Title"))) == true)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.bullet(id: 2, text: "item"))) == true)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.numbered(id: 3, index: "1.", text: "item"))) == true)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.task(id: 4, checked: false, text: "todo"))) == true)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.divider(id: 5))) == true)
        // Link-bearing prose blocks (case-insensitive, tel/sms, email autolinks) stay structurally stable.
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.paragraph(id: 12, text: "See [docs](https://example.com)"))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.paragraph(id: 13, text: "Visit HTTPS://example.com now"))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.bullet(id: 14, text: "WWW.example.com"))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.paragraph(id: 15, text: "Call tel:123456 or sms:10086"))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.paragraph(id: 16, text: "Email <user@example.com>"))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.codeBlock(id: 6, language: "swift", code: "let a = 1"))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.image(id: 7, alt: "img", source: .workspace("a.png")))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.math(id: 8, source: "x^2"))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.table(id: 9, headers: ["A"], rows: [["1"]]))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .block(.blockquote(id: 10, text: "> quote"))) == false)
        #expect(WorkspaceMarkdownChunkRow.supportsScrollSelectionDeferral(for: .imageGallery([.image(id: 11, alt: "a", source: .workspace("a.png"))])) == false)
    }

    @Test("WorkspacePreviewScrollSelectionController restores after idle delay and cancels pending restore on resume or reconfigure")
    func scrollSelectionControllerFullLifecycle() async {
        final class StepGate: @unchecked Sendable {
            private final class Slot: @unchecked Sendable {
                var continuation: CheckedContinuation<Bool, Never>?
                var resolved: Bool?
            }

            private let lock = NSLock()
            private var slots: [Slot] = []
            private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

            func wait() async -> Bool {
                let slot = Slot()
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        lock.lock()
                        if let resolved = slot.resolved {
                            lock.unlock()
                            cont.resume(returning: resolved)
                        } else {
                            slot.continuation = cont
                            slots.append(slot)
                            let arrived = arrivalWaiters
                            arrivalWaiters.removeAll()
                            lock.unlock()
                            for w in arrived { w.resume() }
                        }
                    }
                } onCancel: {
                    self.resolve(slot, with: false)
                }
            }

            private func resolve(_ slot: Slot, with value: Bool) {
                lock.lock()
                guard slot.resolved == nil else {
                    lock.unlock()
                    return
                }
                slot.resolved = value
                let cont = slot.continuation
                slot.continuation = nil
                slots.removeAll { $0 === slot }
                lock.unlock()
                cont?.resume(returning: value)
            }

            func waitUntilSleeperEnters() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if !slots.isEmpty {
                        lock.unlock()
                        cont.resume()
                    } else {
                        arrivalWaiters.append(cont)
                        lock.unlock()
                    }
                }
            }

            func finishAll(with value: Bool) {
                lock.lock()
                let pending = slots
                slots.removeAll()
                var toResume: [CheckedContinuation<Bool, Never>] = []
                for slot in pending where slot.resolved == nil {
                    slot.resolved = value
                    if let cont = slot.continuation {
                        slot.continuation = nil
                        toResume.append(cont)
                    }
                }
                lock.unlock()
                for c in toResume { c.resume(returning: value) }
            }
        }

        let gate = StepGate()
        let controller = WorkspacePreviewScrollSelectionController(
            state: .init(defersSelectionDuringScroll: true),
            sleepForIdleRestore: { _ in await gate.wait() }
        )
        #expect(controller.selectionEnabled == true)

        // `.tracking` preserves selection for long-press.
        controller.handleScrollPhase(.tracking)
        #expect(controller.selectionEnabled == true)

        // `.interacting` disables selection immediately.
        controller.handleScrollPhase(.interacting)
        #expect(controller.selectionEnabled == false)

        // `.idle` schedules restore; resuming `.interacting` cancels that restore.
        controller.handleScrollPhase(.idle)
        await gate.waitUntilSleeperEnters()
        #expect(controller.selectionEnabled == false)
        controller.handleScrollPhase(.interacting)
        await controller.awaitPendingRestore()
        #expect(controller.selectionEnabled == false)

        // Second `.idle` -> releasing the sleep gate and awaiting the task restores selection deterministically!
        controller.handleScrollPhase(.idle)
        await gate.waitUntilSleeperEnters()
        #expect(controller.selectionEnabled == false)
        gate.finishAll(with: true)
        await controller.awaitPendingRestore()
        #expect(controller.selectionEnabled == true)

        // `cancel()` during scroll or pending restore resets selectionEnabled back to true so
        // remounted ScrollViews never get stuck with textSelection disabled.
        controller.handleScrollPhase(.interacting)
        #expect(controller.selectionEnabled == false)
        controller.cancel()
        #expect(controller.selectionEnabled == true)

        // Reconfigure cancels any pending restore and applies new state cleanly.
        controller.handleScrollPhase(.interacting)
        controller.handleScrollPhase(.idle)
        await gate.waitUntilSleeperEnters()
        controller.reconfigure(.init(defersSelectionDuringScroll: false))
        #expect(controller.selectionEnabled == true)
        controller.cancel()
    }
}
#endif
