#if DEBUG
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import Observation
import os
import Testing
@testable import HappyClawFeatures

private final class MinimalUITestCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("FLP-498 Floating Glass Bottom Chrome, Slim Queue & Minimalist Sidebar", .serialized)
@MainActor
struct FloatingGlassMinimalUITests {
    private nonisolated static let workspaceJid = "web:flp498"
    private static let fixedNow = Date(timeIntervalSince1970: 1_798_761_600) // 2027-01-01 00:00:00Z
    private static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private static func iso(minutesAgo: Int) -> String {
        ISO8601DateFormatter().string(from: fixedNow.addingTimeInterval(TimeInterval(-60 * minutesAgo)))
    }

    // MARK: - Pillar B1: No duplicate floating RunStatusBar + single ↓ with subtle live dot

    @Test("Never shows duplicate floating RunStatusBar; shows single ↓ with live dot only when scrolled away")
    func floatingScrollAccessoryPolicy() {
        #expect(!ChatFloatingScrollAccessoryPolicy.showsFloatingRunStatusBar(showsLiveTurn: true, isNearBottom: true))
        #expect(!ChatFloatingScrollAccessoryPolicy.showsFloatingRunStatusBar(showsLiveTurn: true, isNearBottom: false))
        #expect(!ChatFloatingScrollAccessoryPolicy.showsFloatingRunStatusBar(showsLiveTurn: false, isNearBottom: false))

        // At bottom while streaming: neither RunStatusBar nor ↓ appears (zero overlap over StreamingTurnRow).
        #expect(!ChatFloatingScrollAccessoryPolicy.showsJumpToBottomButton(
            showsJumpToBottom: false,
            showsLiveTurn: true,
            isNearBottom: true,
            hideJumpButton: false
        ))
        // Scrolled away while streaming: single ↓ button appears with subtle live-run indicator dot.
        #expect(ChatFloatingScrollAccessoryPolicy.showsJumpToBottomButton(
            showsJumpToBottom: false,
            showsLiveTurn: true,
            isNearBottom: false,
            hideJumpButton: false
        ))
        #expect(ChatFloatingScrollAccessoryPolicy.showsLiveRunIndicatorDot(
            showsLiveTurn: true,
            isNearBottom: false,
            unseenCount: 0,
            hasUnseenBottomContent: false
        ))
        // Numeric unseen count takes precedence over the dot.
        #expect(!ChatFloatingScrollAccessoryPolicy.showsLiveRunIndicatorDot(
            showsLiveTurn: true,
            isNearBottom: false,
            unseenCount: 3,
            hasUnseenBottomContent: true
        ))
        // Compact collapsed cluster owns its own ↓ button.
        #expect(!ChatFloatingScrollAccessoryPolicy.showsJumpToBottomButton(
            showsJumpToBottom: true,
            showsLiveTurn: true,
            isNearBottom: false,
            hideJumpButton: true
        ))
    }

    // MARK: - Pillar B2: Slim BackgroundWorkDock & Single-Line Default-Collapsed QueuedFollowUpsPanel

    @Test("Queued follow-ups default to ~32pt single-line compact strip with concise summary and no verbose copy")
    func queuedFollowUpsCompactSingleLinePolicy() {
        #expect(HCQueuedFollowUpsPresentationPolicy.defaultExpanded == false)
        #expect(HCQueuedFollowUpsPresentationPolicy.collapsedBarHeight == 32)
        #expect(HCQueuedFollowUpsPresentationPolicy.isExpanded(userToggledFromDefault: false) == false)
        #expect(HCQueuedFollowUpsPresentationPolicy.isExpanded(userToggledFromDefault: true) == true)

        let label = HCQueuedFollowUpsPresentationPolicy.countLabel(count: 2)
        #expect(label == "2 条排队")
        #expect(!label.contains("合并"))

        let multiLine = QueuedFollowUp(
            id: "q1",
            chatJid: Self.workspaceJid,
            sender: "user",
            senderName: "Tester",
            content: "  第一行检查\n\n第二行补充  ",
            timestamp: Self.iso(minutesAgo: 0)
        )
        #expect(HCQueuedFollowUpsPresentationPolicy.compactSummary(for: [multiLine]) == "第一行检查 第二行补充")

        let imageOnly = QueuedFollowUp(
            id: "q2",
            chatJid: Self.workspaceJid,
            sender: "user",
            senderName: "Tester",
            content: "   ",
            timestamp: Self.iso(minutesAgo: 0),
            attachments: [MessageAttachment(type: "image", data: "iVBORw0KGgo=", mimeType: "image/png", name: "a.png")]
        )
        #expect(HCQueuedFollowUpsPresentationPolicy.compactSummary(for: [imageOnly]) == "[图片]")
        #expect(HCQueuedFollowUpsPresentationPolicy.compactSummary(for: []) == nil)

        #expect(BackgroundWorkDockView.slimCapsuleMinHeight <= 30)
        #expect(BackgroundWorkDockView.slimCapsuleMaxHeight <= 30)
    }

    // MARK: - Pillar C1/C2: On-demand sidebar search toggle

    @Test("Expanded sidebar search stays hidden at rest and toggles cleanly with query cleanup")
    func sidebarOnDemandSearchPolicy() {
        #expect(!SidebarOnDemandSearchPolicy.isSearchVisible(isPresented: false, query: ""))
        #expect(!SidebarOnDemandSearchPolicy.isSearchVisible(isPresented: false, query: "   "))
        #expect(SidebarOnDemandSearchPolicy.isSearchVisible(isPresented: true, query: ""))
        #expect(SidebarOnDemandSearchPolicy.isSearchVisible(isPresented: false, query: "swift"))

        let openResult = SidebarOnDemandSearchPolicy.toggle(currentlyPresented: false, query: "")
        #expect(openResult.presented == true)
        #expect(openResult.clearsQuery == false)

        let closeResult = SidebarOnDemandSearchPolicy.toggle(currentlyPresented: true, query: "flp")
        #expect(closeResult.presented == false)
        #expect(closeResult.clearsQuery == true)
    }

    // MARK: - Pillar C3: Sidebar default-collapsed subtask badge & concurrent update throttling / isolation

    private func makeStoreWithFourWorkers() throws -> (AppStore, UserDefaults) {
        let suite = "io.happyclaw.flp498.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let store = AppStore(
            keychain: MinimalUITestCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let jid = Self.workspaceJid
        store.workspaces = [WorkspaceGroup(jid: jid, name: "工作室", folder: "studio")]
        store.sessionsByWorkspace = [jid: [
            SessionInfo(id: "main", name: "主开发会话", status: "idle", createdAt: Self.iso(minutesAgo: 2), lastActiveAt: Self.iso(minutesAgo: 2), lastMessagePreview: "继续推进 FLP-498"),
            SessionInfo(id: "w1", name: "Worker 1", status: "running", createdAt: Self.iso(minutesAgo: 1), lastActiveAt: Self.iso(minutesAgo: 1), sourceKind: "work_item"),
            SessionInfo(id: "w2", name: "Worker 2", status: "running", createdAt: Self.iso(minutesAgo: 2), lastActiveAt: Self.iso(minutesAgo: 2), sourceKind: "work_item"),
            SessionInfo(id: "w3", name: "Worker 3", status: "idle", createdAt: Self.iso(minutesAgo: 3), lastActiveAt: Self.iso(minutesAgo: 3), sourceKind: "work_item"),
            SessionInfo(id: "w4", name: "Worker 4", status: "idle", createdAt: Self.iso(minutesAgo: 4), lastActiveAt: Self.iso(minutesAgo: 4), sourceKind: "work_item"),
            SessionInfo(id: "other", name: "普通会话", status: "idle", createdAt: Self.iso(minutesAgo: 10), lastActiveAt: Self.iso(minutesAgo: 10)),
        ]]
        for item in [
            WorkItem(id: "i1", title: "任务 1", status: "open", updatedAt: Self.iso(minutesAgo: 1), workspaceJid: jid, agentId: "w1", stage: "answer", attention: "确认方案？", origin: "delegated", originAgentId: "main", seq: 4),
            WorkItem(id: "i2", title: "任务 2", status: "open", updatedAt: Self.iso(minutesAgo: 2), workspaceJid: jid, agentId: "w2", stage: "working", origin: "delegated", originAgentId: "main", seq: 3),
            WorkItem(id: "i3", title: "任务 3", status: "ended", updatedAt: Self.iso(minutesAgo: 3), workspaceJid: jid, agentId: "w3", stage: "ended", origin: "delegated", originAgentId: "main", seq: 2),
            WorkItem(id: "i4", title: "任务 4", status: "ended", updatedAt: Self.iso(minutesAgo: 4), workspaceJid: jid, agentId: "w4", stage: "stopped", origin: "delegated", originAgentId: "main", seq: 1),
        ] {
            store.handleSocketEvent(.workItemUpdated(item))
        }
        return (store, defaults)
    }

    @Test("Expanded sidebar folds 4 background subtasks into trailing `• 4` badge by default and expands on tap")
    func sidebarDefaultsToCollapsedSubtaskBadge() throws {
        let (store, defaults) = try makeStoreWithFourWorkers()
        let model = SessionFeedModel(store: store, userDefaults: defaults)
        model.workItemsLoader = { _ in true }
        model.foldsWorkItemsIntoRowBadge = true
        model.sync(now: Self.fixedNow, calendar: Self.utc)

        let collapsedEntries = model.renderedSections.flatMap(\.entries)
        // Only the two parent conversations appear — zero child rows and zero separate disclosure row!
        #expect(collapsedEntries.count == 2)
        guard case let .row(mainRow) = collapsedEntries.first else {
            Issue.record("Expected main conversation row first")
            return
        }
        let badge = try #require(mainRow.workItemFoldBadge)
        #expect(badge.total == 4)
        #expect(badge.needsYouCount == 1)
        #expect(badge.activeCount == 1)
        #expect(badge.isExpanded == false)
        #expect(badge.tone == .needsYou)

        // Lifting waiting sections still elevates the parent row via its badge.
        let lifted = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
        #expect(lifted.first?.bucket == .needsYou)
        #expect(lifted.first?.entries.count == 1)

        // Tapping the `• 4` badge expands subtask detail rows without adding a duplicate disclosure line.
        let parentRowId = "\(Self.workspaceJid)::main"
        model.toggleWorkItemFold(parentRowId)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        let expandedEntries = model.renderedSections.flatMap(\.entries)
        #expect(expandedEntries.count > 2)
        #expect(!expandedEntries.contains {
            if case .workItem(.disclosure) = $0 { return true }
            return false
        })
        if case let .row(expandedMain) = expandedEntries.first {
            #expect(expandedMain.workItemFoldBadge?.isExpanded == true)
        }

        // Tapping again folds them back to the single parent row.
        model.toggleWorkItemFold(parentRowId)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(model.renderedSections.flatMap(\.entries).count == 2)

        // Incremental live-status patch (Fast Path 3: parent selection/streaming change) must
        // preserve `workItemFoldBadge` instead of clearing it to nil.
        let patchesBefore = model.livePatchCount
        store.selectedWorkspaceJid = Self.workspaceJid
        store.selectedSessionId = "main"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(model.livePatchCount == patchesBefore + 1)
        if case let .row(patchedMain)? = model.renderedSections.flatMap(\.entries).first {
            #expect(patchedMain.isSelected == true)
            #expect(patchedMain.workItemFoldBadge == badge)
        } else {
            Issue.record("Expected patched parent row to remain present")
        }
    }

    @Test("Collapsed worker progress churn emits zero renderedSections invalidations and respects throttle policy")
    func sidebarConcurrentWorkItemThrottleAndEquivalenceIsolation() throws {
        // Throttle policy: immediate after idle or selection/identity change; deferred within burst window.
        #expect(SidebarObservationThrottlePolicy.flushDelay(elapsedSinceLastSync: nil, selectionOrIdentityChanged: false) == 0)
        #expect(SidebarObservationThrottlePolicy.flushDelay(elapsedSinceLastSync: 0.30, selectionOrIdentityChanged: false) == 0)
        #expect(SidebarObservationThrottlePolicy.flushDelay(elapsedSinceLastSync: 0.05, selectionOrIdentityChanged: true) == 0)
        let burstDelay = SidebarObservationThrottlePolicy.flushDelay(elapsedSinceLastSync: 0.05, selectionOrIdentityChanged: false)
        #expect(burstDelay > 0.15 && burstDelay <= 0.25)

        // Equivalence isolation: updating a collapsed worker's title/progress text keeps renderedSections
        // identical and must not fire `@Observable` invalidations on `renderedSections`.
        let (store, defaults) = try makeStoreWithFourWorkers()
        let model = SessionFeedModel(store: store, userDefaults: defaults)
        model.workItemsLoader = { _ in true }
        model.foldsWorkItemsIntoRowBadge = true
        model.sync(now: Self.fixedNow, calendar: Self.utc)

        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = model.renderedSections
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }

        // Simulate rapid worker summary/progress churn while subtasks are folded into `• 4`.
        store.handleSocketEvent(.workItemUpdated(
            WorkItem(
                id: "i2",
                title: "任务 2（正在执行第 12 步）",
                status: "open",
                updatedAt: Self.iso(minutesAgo: 0),
                workspaceJid: Self.workspaceJid,
                agentId: "w2",
                stage: "working",
                origin: "delegated",
                originAgentId: "main",
                seq: 3
            )
        ))
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(invalidations.withLock { $0 } == 0)
    }

    // MARK: - Follow-up: QuickWorkspaceSwitcherSheet compact flat section, typography & aligned `+`

    @Test("QuickWorkspaceSwitcherSheet flattens collapsed workspaces without empty-section gaps, fixes font hierarchy, and aligns `+`")
    func quickWorkspaceSwitcherCompactLayoutAndAlignment() {
        #expect(QuickWorkspaceSwitcherLayoutPolicy.workspaceTitlePointSize > QuickWorkspaceSwitcherLayoutPolicy.sessionTitlePointSize)
        #expect(QuickWorkspaceSwitcherLayoutPolicy.sessionTitlePointSize > QuickWorkspaceSwitcherLayoutPolicy.sessionPreviewPointSize)
        #expect(
            QuickWorkspaceSwitcherLayoutPolicy.trailingMenuSlotWidth(isProtectedHome: true)
                == QuickWorkspaceSwitcherLayoutPolicy.trailingMenuSlotWidth(isProtectedHome: false)
        )

        let home = WorkspaceGroup(jid: "ws:home", name: "flipped Home", folder: "home", isHome: true)
        let repo = WorkspaceGroup(jid: "ws:repo", name: "happyclaw-apple", folder: "happyclaw-apple")
        let s1 = SessionInfo(id: "s1", name: "主会话", status: "idle", createdAt: Self.iso(minutesAgo: 1))
        let s2 = SessionInfo(id: "s2", name: "排查日志", status: "idle", createdAt: Self.iso(minutesAgo: 2))

        // Both collapsed -> exactly 2 flat rows in a single section (zero empty sections).
        let collapsed = QuickWorkspaceSwitcherLayoutPolicy.flattenedRows(
            workspaces: [home, repo],
            isSearching: false,
            isWorkspaceExpanded: { _ in false },
            matchedSessions: { $0.jid == home.jid ? [s1] : [s2] },
            visibleLimit: { _ in 5 },
            unloadedCount: { _ in 0 },
            initialSessionsPerWorkspace: 5
        )
        #expect(collapsed.count == 2)
        #expect(collapsed.map(\.id) == ["ws::ws:home", "ws::ws:repo"])

        // Expand repo -> inserts its child session directly beneath repo header.
        let expanded = QuickWorkspaceSwitcherLayoutPolicy.flattenedRows(
            workspaces: [home, repo],
            isSearching: false,
            isWorkspaceExpanded: { $0 == repo.jid },
            matchedSessions: { $0.jid == home.jid ? [s1] : [s2] },
            visibleLimit: { _ in 5 },
            unloadedCount: { _ in 0 },
            initialSessionsPerWorkspace: 5
        )
        #expect(expanded.map(\.id) == ["ws::ws:home", "ws::ws:repo", "sess::ws:repo::s2"])
    }
}
#endif
