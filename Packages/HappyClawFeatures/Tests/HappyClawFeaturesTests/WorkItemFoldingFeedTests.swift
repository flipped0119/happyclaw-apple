#if DEBUG
import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

private final class FoldingCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Conversation list folds background-task workers under their parent", .serialized)
@MainActor
struct WorkItemFoldingFeedTests {
    private nonisolated static let jid = "web:fold"
    private static let fixedNow = Date(timeIntervalSince1970: 1_796_774_400) // 2026-12-09 00:00:00Z
    private static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private static func iso(minutesAgo: Int) -> String {
        ISO8601DateFormatter().string(from: fixedNow.addingTimeInterval(TimeInterval(-60 * minutesAgo)))
    }

    private static func session(_ id: String, minutesAgo: Int, worker: Bool = false, status: String = "idle") -> SessionInfo {
        let time = iso(minutesAgo: minutesAgo)
        return SessionInfo(id: id, name: "会话 \(id)", status: status, createdAt: time, lastActiveAt: time,
                           lastMessagePreview: "预览 \(id)", sourceKind: worker ? "work_item" : nil)
    }

    static func item(_ id: String, worker: String, origin: String?, stage: String, status: String = "open",
                     seq: Int, minutesAgo: Int, attention: String? = nil) -> WorkItem {
        WorkItem(id: id, title: "任务 \(id)", status: status, updatedAt: iso(minutesAgo: minutesAgo),
                 workspaceJid: jid, agentId: worker, stage: stage, attention: attention,
                 origin: "delegated", originAgentId: origin, seq: seq)
    }

    /// Parent `p` delegated four tasks (waiting, working, two ended); `w-orphan`'s parent is gone.
    private func makeStore(defaults suppliedDefaults: UserDefaults? = nil) throws -> (AppStore, UserDefaults) {
        let defaults: UserDefaults
        if let suppliedDefaults {
            defaults = suppliedDefaults
        } else {
            defaults = try #require(TestDefaults.suite(named: "io.happyclaw.fold.\(UUID().uuidString)"))
        }
        let store = AppStore(keychain: FoldingCredentialStore(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
        store.workspaces = [WorkspaceGroup(jid: Self.jid, name: "折叠", folder: "fold")]
        store.sessionsByWorkspace = [Self.jid: [
            Self.session("w-ask", minutesAgo: 1, worker: true),
            Self.session("p", minutesAgo: 2),
            Self.session("w-run", minutesAgo: 3, worker: true, status: "running"),
            Self.session("w-orphan", minutesAgo: 4, worker: true, status: "running"),
            Self.session("other", minutesAgo: 5),
            Self.session("w-done", minutesAgo: 6, worker: true),
            Self.session("w-stop", minutesAgo: 7, worker: true),
        ]]
        for item in [
            Self.item("ask", worker: "w-ask", origin: "p", stage: "answer", seq: 4, minutesAgo: 1, attention: "要保留旧字段吗？"),
            Self.item("run", worker: "w-run", origin: "p", stage: "working", seq: 3, minutesAgo: 3),
            Self.item("orphan", worker: "w-orphan", origin: "deleted", stage: "working", seq: 8, minutesAgo: 4),
            Self.item("done", worker: "w-done", origin: "p", stage: "ended", status: "ended", seq: 2, minutesAgo: 6),
            Self.item("stop", worker: "w-stop", origin: "p", stage: "stopped", status: "ended", seq: 1, minutesAgo: 7),
        ] {
            store.handleSocketEvent(.workItemUpdated(item))
        }
        return (store, defaults)
    }

    private func makeModel(_ store: AppStore, defaults: UserDefaults) -> SessionFeedModel {
        let model = SessionFeedModel(store: store, userDefaults: defaults)
        model.workItemsLoader = { _ in true }
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        return model
    }

    private var parentRowId: String { "\(Self.jid)::p" }

    /// Entries as short labels: `row:id`, `fold▸`/`fold▾`, `child:id`, `ended▸`/`ended▾`.
    private func labels(_ model: SessionFeedModel) -> [String] {
        model.renderedSections.flatMap(\.entries).map { entry in
            switch entry {
            case .row(let state): return "row:\(state.sessionId)"
            case .automationGroup(let group): return "auto:\(group.id)"
            case .workItem(.disclosure(let line)): return line.isExpanded ? "fold▾" : "fold▸"
            case .workItem(.child(let child)): return "child:\(child.sessionId)"
            case .workItem(.endedToggle(let line)): return line.isExpanded ? "ended▾" : "ended▸"
            }
        }
    }

    private func rowState(_ model: SessionFeedModel, _ sessionId: String) -> SessionRowViewState? {
        model.renderedSections.flatMap(\.entries).compactMap { entry -> SessionRowViewState? in
            if case .row(let state) = entry, state.sessionId == sessionId { return state }
            return nil
        }.first
    }

    private func disclosure(_ model: SessionFeedModel) -> WorkItemDisclosureViewState? {
        model.renderedSections.flatMap(\.entries).compactMap { entry -> WorkItemDisclosureViewState? in
            if case .workItem(.disclosure(let line)) = entry { return line }
            return nil
        }.first
    }

    @Test("Collapsed: the parent carries a fold line and the waiting child; the orphan stays a tagged row")
    func collapsedByDefault() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        // FLP-516: ordinary human conversations (`p`, `other`) precede standalone background work-item workers (`w-orphan`).
        #expect(labels(model) == ["row:p", "fold▸", "child:w-ask", "row:other", "row:w-orphan"])
        #expect(rowState(model, "p")?.hasWorkItemFold == true)
        #expect(rowState(model, "p")?.workItemTag == nil)
        #expect(rowState(model, "w-orphan")?.workItemTag == "#8 后台任务")
        #expect(rowState(model, "w-orphan")?.worker == SessionRowWorkerInfo(tag: "#8 后台任务", itemId: "orphan", canStop: true, isBusy: false))
        let line = try #require(disclosure(model))
        #expect(line.title == "后台任务 4")
        #expect(line.emphasis == .needsYou)
        #expect(line.rollupText == "1 个待你处理")
        #expect(line.accessibilityLabel == "后台任务 4 个，1 个待你处理，1 个进行中，2 个已结束")
        // Workers are neither conversations nor lines of a screenful.
        #expect(model.displayedConversationCount == 2)
        guard case .workItem(.child(let child))? = model.renderedSections.flatMap(\.entries).first(where: { $0.id == "\(Self.jid)::w-ask" }) else {
            Issue.record("missing waiting child")
            return
        }
        #expect(child.seqLabel == "#4")
        #expect(child.stageLabel == "等你回答")
        #expect(child.detail == "要保留旧字段吗？")
        #expect(child.canStop)
        #expect(child.parentRowId == parentRowId)
    }

    @Test("Expanding persists per account; ended tasks sit behind 已结束 N")
    func expansionPersists() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        model.toggleWorkItemFold(parentRowId)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model) == ["row:p", "fold▾", "child:w-ask", "child:w-run", "ended▸", "row:other", "row:w-orphan"])
        model.toggleWorkItemEndedFold(parentRowId)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model) == ["row:p", "fold▾", "child:w-ask", "child:w-run", "ended▾", "child:w-done",
                                  "child:w-stop", "row:other", "row:w-orphan"])
        let stored = defaults.stringArray(forKey: model.workItemFoldDefaultsKey)
        #expect(stored == [parentRowId, WorkItemFoldExpansion.endedKey(parentRowId)])

        // A new list (relaunch) restores both.
        let restored = makeModel(store, defaults: defaults)
        #expect(labels(restored).contains("ended▾"))
        // Folding again shows only the waiting child and removes the key.
        restored.toggleWorkItemFold(parentRowId)
        restored.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(restored).prefix(3) == ["row:p", "fold▸", "child:w-ask"])
        #expect(defaults.stringArray(forKey: model.workItemFoldDefaultsKey) == [WorkItemFoldExpansion.endedKey(parentRowId)])
    }

    @Test("A corrupt stored expansion reads as folded instead of failing")
    func corruptStoredExpansion() throws {
        let (store, defaults) = try makeStore()
        let probe = SessionFeedModel(store: store, userDefaults: defaults)
        defaults.set(["unexpected": 1], forKey: probe.workItemFoldDefaultsKey)
        let model = makeModel(store, defaults: defaults)
        #expect(labels(model).prefix(3) == ["row:p", "fold▸", "child:w-ask"])
    }

    @Test("Search and status filters stay flat and tag every worker row")
    func searchAndFiltersFlat() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        model.query = "会话 w-"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        let searched = labels(model)
        #expect(searched.allSatisfy { $0.hasPrefix("row:w-") })
        #expect(searched.count == 5)
        #expect(rowState(model, "w-done")?.workItemTag == "#2 后台任务")
        model.query = ""
        model.statusFilter = .running
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model).contains("row:w-run"))
        #expect(!labels(model).contains { $0.hasPrefix("fold") || $0.hasPrefix("child") })
        #expect(rowState(model, "w-run")?.workItemTag == "#3 后台任务")
        // A chip counts what tapping it lists: the filtered list is flat and includes workers.
        #expect(model.statusCounts[.running] == labels(model).count)
    }

    @Test("A worker with no loaded parent leaves the plain list once its task ends; search still finds it")
    func endedOrphanLeavesList() throws {
        let (store, defaults) = try makeStore()
        store.handleSocketEvent(.workItemUpdated(
            Self.item("orphan", worker: "w-orphan", origin: "deleted", stage: "stopped", status: "ended", seq: 8, minutesAgo: 0)
        ))
        let model = makeModel(store, defaults: defaults)
        #expect(rowState(model, "w-orphan") == nil)
        model.query = "w-orphan"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-orphan")?.workItemTag == "#8 后台任务")
        model.query = ""
        // A pinned one stays, so it can still be unpinned.
        store.sessionsByWorkspace[Self.jid] = store.sessionsByWorkspace[Self.jid]?.map { session in
            guard session.id == "w-orphan" else { return session }
            return SessionInfo(id: session.id, name: session.name, status: session.status,
                               createdAt: session.createdAt, lastActiveAt: session.lastActiveAt,
                               pinnedAt: Self.iso(minutesAgo: 1), lastMessagePreview: session.lastMessagePreview,
                               sourceKind: session.sourceKind)
        }
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-orphan")?.isPinned == true)
    }

    @Test("A work_item_updated frame moves the child and updates the rollup")
    func socketUpdateRefreshesFold() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        store.handleSocketEvent(.workItemUpdated(
            Self.item("ask", worker: "w-ask", origin: "p", stage: "working", seq: 4, minutesAgo: 0)
        ))
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model) == ["row:p", "fold▸", "row:other", "row:w-orphan"])
        #expect(disclosure(model)?.emphasis == .running)
        #expect(disclosure(model)?.rollupText == "2 个进行中")
        // Everything ends: the group goes quiet.
        for (id, worker) in [("ask", "w-ask"), ("run", "w-run")] {
            store.handleSocketEvent(.workItemUpdated(
                Self.item(id, worker: worker, origin: "p", stage: "ended", status: "ended", seq: 1, minutesAgo: 0)
            ))
        }
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(disclosure(model)?.emphasis == .quiet)
        #expect(disclosure(model)?.rollupText == nil)
    }

    @Test("The selected child stays visible in a folded group")
    func selectedChildVisible() throws {
        let (store, defaults) = try makeStore()
        store.selectedWorkspaceJid = Self.jid
        store.selectedSessionId = "w-done"
        let model = makeModel(store, defaults: defaults)
        #expect(labels(model).prefix(4) == ["row:p", "fold▸", "child:w-ask", "child:w-done"])
        // The iPhone list (no detail column) does not keep it.
        model.keepsSelectedWorkerVisible = false
        #expect(!labels(model).contains("child:w-done"))
        model.keepsSelectedWorkerVisible = true
        #expect(labels(model).contains("child:w-done"))
        // Moving the selection back to a conversation folds the ended child away again.
        store.selectedSessionId = "other"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(!labels(model).contains("child:w-done"))
    }

    @Test("A worker waits for its loaded parent behind another workspace's frontier")
    func parentPastWorkspaceFrontier() throws {
        let (store, defaults) = try makeStore()
        store.sessionsByWorkspace[Self.jid]?.removeAll { $0.id == "p" }
        store.sessionsByWorkspace[Self.jid, default: []].append(Self.session("p", minutesAgo: 9))
        let other = "web:paging"
        store.workspaces.append(WorkspaceGroup(jid: other, name: "分页", folder: "paging"))
        // The orphan's origin exists only in the other workspace, also behind the frontier.
        store.sessionsByWorkspace[other] = [Self.session("boundary", minutesAgo: 5)]
        store.workspaces.append(WorkspaceGroup(jid: "web:third", name: "第三", folder: "third"))
        store.sessionsByWorkspace["web:third"] = [Self.session("deleted", minutesAgo: 8)]
        store.sessionPageStateByWorkspace = [other: SessionPageState(total: 2, hasMore: true)]
        let model = makeModel(store, defaults: defaults)
        #expect(rowState(model, "p") == nil)
        #expect(rowState(model, "w-run") == nil)
        #expect(rowState(model, "w-ask")?.workItemTag == "#4 后台任务")
        #expect(rowState(model, "w-orphan")?.workItemTag == "#8 后台任务")

        store.selectedWorkspaceJid = Self.jid
        store.selectedSessionId = "w-run"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-run")?.workItemTag == "#3 后台任务")

        store.sessionPageStateByWorkspace = [:]
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "p")?.hasWorkItemFold == true)
        #expect(disclosure(model)?.total == 4)
        #expect(rowState(model, "w-run") == nil)
        #expect(labels(model).contains("child:w-run"))
    }

    @Test("A pinned worker stays visible before and after its details arrive while its parent is held back",
          arguments: [false, true])
    func pinnedWorkerStaysVisibleAcrossDetailLoadWhenParentHeldBack(promotePinned: Bool) throws {
        let (store, defaults) = try makeStore()
        store.sessionsByWorkspace[Self.jid]?.removeAll { $0.id == "p" }
        store.sessionsByWorkspace[Self.jid, default: []].append(Self.session("p", minutesAgo: 9))
        let pinnedTime = Self.iso(minutesAgo: 2)
        let pinnedWorker = SessionInfo(
            id: "w-pin", name: "置顶运行中", status: "running",
            createdAt: pinnedTime, lastActiveAt: pinnedTime, pinnedAt: pinnedTime,
            sourceKind: "work_item"
        )
        store.sessionsByWorkspace[Self.jid, default: []].append(pinnedWorker)
        let other = "web:paging"
        store.workspaces.append(WorkspaceGroup(jid: other, name: "分页", folder: "paging"))
        store.sessionsByWorkspace[other] = [Self.session("boundary", minutesAgo: 5)]
        store.sessionPageStateByWorkspace = [other: SessionPageState(total: 2, hasMore: true)]

        let model = SessionFeedModel(store: store, promotePinned: promotePinned, userDefaults: defaults)
        model.workItemsLoader = { _ in true }
        model.sync(now: Self.fixedNow, calendar: Self.utc)

        // Parent is behind the frontier; pinned worker is visible even before its work item arrives.
        #expect(rowState(model, "p") == nil)
        #expect(rowState(model, "w-pin")?.isPinned == true)
        #expect(rowState(model, "w-pin")?.worker?.canStop == false)

        // Once work item details arrive, the pinned worker must NOT disappear while its parent is still held back.
        store.handleSocketEvent(.workItemUpdated(
            Self.item("pin-item", worker: "w-pin", origin: "p", stage: "working", seq: 9, minutesAgo: 2)
        ))
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "p") == nil)
        #expect(rowState(model, "w-pin")?.isPinned == true)
        #expect(rowState(model, "w-pin")?.workItemTag == "#9 后台任务")
        #expect(rowState(model, "w-pin")?.worker?.canStop == true)
    }

    @Test("A pinned worker can be unpinned while its work item is missing")
    func pinnedUnknownWorkerStaysDrawn() throws {
        let (store, defaults) = try makeStore()
        let time = Self.iso(minutesAgo: 1)
        let worker = SessionInfo(id: "w-new", name: "置顶", status: "idle", createdAt: time,
                                 lastActiveAt: time, pinnedAt: time, sourceKind: "work_item")
        store.sessionsByWorkspace[Self.jid, default: []].append(worker)
        let model = makeModel(store, defaults: defaults)
        #expect(rowState(model, "w-new")?.isPinned == true)
        #expect(rowState(model, "w-new")?.worker?.canStop == false)
        model.setScope(.pinned)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-new")?.workItemTag == "后台任务")
        model.setScope(.all)
        store.sessionsByWorkspace[Self.jid] = [Self.session("w-new", minutesAgo: 1, worker: true)]
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-new") == nil)
    }

    @Test("Resetting the same store forgets the ten-minute work item request cooldown")
    func resetAllowsImmediateWorkerReload() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        let old = WorkItemRequest(at: Self.fixedNow, answered: true)
        model.workItemRequests[Self.jid] = old
        store.sharedData.workItemsStore.reset()
        let now = Self.fixedNow.addingTimeInterval(1)
        model.sync(now: now, calendar: Self.utc)
        let retry = try #require(model.workItemRequests[Self.jid])
        #expect(retry.token != old.token)
        #expect(retry.at == now)
        #expect(retry.answered == nil)
    }

    @Test("The selected worker stays drawn while its work item is unknown, without a stop")
    func selectedUnknownWorkerStaysDrawn() throws {
        let (store, defaults) = try makeStore()
        store.sessionsByWorkspace[Self.jid, default: []].append(Self.session("w-new", minutesAgo: 8, worker: true))
        store.selectedWorkspaceJid = Self.jid
        store.selectedSessionId = "w-new"
        let model = makeModel(store, defaults: defaults)
        #expect(rowState(model, "w-new")?.workItemTag == "后台任务")
        #expect(rowState(model, "w-new")?.worker?.canStop == false)
        // The iPhone list (no detail column) keeps it hidden like before.
        model.keepsSelectedWorkerVisible = false
        #expect(rowState(model, "w-new") == nil)
        // Selecting something else hides it again.
        model.keepsSelectedWorkerVisible = true
        store.selectedSessionId = "other"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-new") == nil)
    }

    @Test("A worker without a known work item stays out of the list, asks once, and folds when its item arrives")
    func missingWorkItemLoadsOnce() async throws {
        let (store, defaults) = try makeStore()
        store.sessionsByWorkspace[Self.jid, default: []].append(Self.session("w-new", minutesAgo: 8, worker: true))
        let model = SessionFeedModel(store: store, userDefaults: defaults)
        let calls = AsyncStream.makeStream(of: String.self)
        model.workItemsLoader = { jid in
            calls.continuation.yield(jid)
            return true
        }
        var iterator = calls.stream.makeAsyncIterator()
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(await iterator.next() == Self.jid)
        // A later rebuild (a new minute) within the refresh window asks nothing more.
        model.sync(now: Self.fixedNow.addingTimeInterval(120), calendar: Self.utc)
        // A second request would have been enqueued by now; none was.
        for _ in 0..<20 { await Task.yield() }
        calls.continuation.finish()
        #expect(await iterator.next() == nil)
        // Hidden like before folding (nothing to show or stop), but search finds it.
        #expect(rowState(model, "w-new") == nil)
        model.query = "w-new"
        model.sync(now: Self.fixedNow.addingTimeInterval(120), calendar: Self.utc)
        #expect(rowState(model, "w-new")?.workItemTag == "后台任务")
        #expect(rowState(model, "w-new")?.worker?.canStop == false)
        model.query = ""
        // Once the item arrives it folds.
        store.handleSocketEvent(.workItemUpdated(
            Self.item("new", worker: "w-new", origin: "p", stage: "working", seq: 9, minutesAgo: 8)
        ))
        model.sync(now: Self.fixedNow.addingTimeInterval(120), calendar: Self.utc)
        #expect(rowState(model, "w-new") == nil)
        #expect(disclosure(model)?.total == 5)
    }

    @Test("A failed load is retried after a minute, an answered one after ten")
    func failedLoadRetries() async throws {
        let (store, defaults) = try makeStore()
        store.sessionsByWorkspace[Self.jid, default: []].append(Self.session("w-new", minutesAgo: 8, worker: true))
        let model = SessionFeedModel(store: store, userDefaults: defaults)
        let calls = AsyncStream.makeStream(of: String.self)
        var answers = [false, true]
        model.workItemsLoader = { jid in
            calls.continuation.yield(jid)
            return answers.isEmpty ? true : answers.removeFirst()
        }
        var iterator = calls.stream.makeAsyncIterator()
        func settle() async {
            for _ in 0..<100 where model.workItemRequests[Self.jid]?.answered == nil { await Task.yield() }
        }
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(await iterator.next() == Self.jid)
        await settle()
        #expect(model.workItemRequests[Self.jid]?.answered == false)
        // Within the backoff a rebuild (a new minute) asks nothing.
        model.sync(now: Self.fixedNow.addingTimeInterval(30), calendar: Self.utc)
        #expect(model.workItemRequests[Self.jid]?.answered == false)
        // After it, the workspace is asked again and answers.
        model.sync(now: Self.fixedNow.addingTimeInterval(61), calendar: Self.utc)
        #expect(await iterator.next() == Self.jid)
        await settle()
        #expect(model.workItemRequests[Self.jid]?.answered == true)
        // The worker is still unknown (its item is older than the newest page): ask again only
        // after ten minutes.
        model.sync(now: Self.fixedNow.addingTimeInterval(61 + 300), calendar: Self.utc)
        #expect(model.workItemRequests[Self.jid]?.answered == true)
        model.sync(now: Self.fixedNow.addingTimeInterval(61 + 601), calendar: Self.utc)
        #expect(await iterator.next() == Self.jid)
        #expect(WorkItemRequest(at: Self.fixedNow, answered: nil).allowsRetry(at: .distantFuture) == false)
    }

    @Test("A batch started before a reset cannot settle the request that replaced it")
    func staleBatchLeavesNewRequestAlone() async throws {
        let (store, defaults) = try makeStore()
        store.sessionsByWorkspace[Self.jid, default: []].append(Self.session("w-new", minutesAgo: 8, worker: true))
        let model = SessionFeedModel(store: store, userDefaults: defaults)
        let release = AsyncStream.makeStream(of: Void.self)
        let calls = AsyncStream.makeStream(of: Int.self)
        var callCount = 0
        model.workItemsLoader = { _ in
            callCount += 1
            let call = callCount
            calls.continuation.yield(call)
            if call == 1 { for await _ in release.stream { break } }
            return true
        }
        var iterator = calls.stream.makeAsyncIterator()
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(await iterator.next() == 1)
        // Another store (account) replaces the requests while the first load hangs.
        let workspaces = store.workspaces, sessions = store.sessionsByWorkspace
        store.sharedData = HCSharedAppData(preferences: store.sharedData.preferences)
        store.workspaces = workspaces
        store.sessionsByWorkspace = sessions
        model.sync(now: Self.fixedNow.addingTimeInterval(1), calendar: Self.utc)
        #expect(await iterator.next() == 2)
        for _ in 0..<100 where model.workItemRequests[Self.jid]?.answered == nil { await Task.yield() }
        let settled = model.workItemRequests[Self.jid]
        #expect(settled?.answered == true)
        // The stale first batch finishes late and leaves the newer entry as it is.
        release.continuation.yield(())
        for _ in 0..<50 { await Task.yield() }
        #expect(model.workItemRequests[Self.jid] == settled)
    }

    @Test("Past the paged cut: a waiting worker shows on its own, a busy one waits for its parent")
    func parentPastCut() throws {
        let (store, defaults) = try makeStore()
        // 30 newer conversations push p past the first screenful (25 lines).
        let newer = (0..<30).map { Self.session("c\($0)", minutesAgo: -100 + $0) }
        let worker = Self.session("w-late", minutesAgo: -200, worker: true)
        let quiet = Self.session("w-quiet", minutesAgo: -199, worker: true)
        store.sessionsByWorkspace[Self.jid] = [worker, quiet] + newer + (store.sessionsByWorkspace[Self.jid] ?? [])
        store.handleSocketEvent(.workItemUpdated(
            Self.item("late", worker: "w-late", origin: "p", stage: "answer", seq: 11, minutesAgo: -200)
        ))
        store.handleSocketEvent(.workItemUpdated(
            Self.item("quiet", worker: "w-quiet", origin: "p", stage: "working", seq: 12, minutesAgo: -199)
        ))
        let model = makeModel(store, defaults: defaults)
        #expect(!labels(model).contains("row:p"))
        #expect(rowState(model, "w-late")?.workItemTag == "#11 后台任务")
        // A worker that does not wait on you waits for its parent instead of jumping into the
        // fold later.
        #expect(rowState(model, "w-quiet") == nil)
        #expect(!labels(model).contains("child:w-quiet"))
        // The worker session itself asking a question draws it on its own and lifts it.
        let quietKey = SessionAddress.runtimeJid(workspaceJid: Self.jid, sessionId: "w-quiet")
        store.sharedData.waitingQuestionSessionKeys.insert(quietKey)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-quiet")?.trailingStatus == .waitingAnswer)
        #expect(SessionFeedRenderedSection.liftingWaiting(model.renderedSections).first?.entries
            .contains { $0.id == "\(Self.jid)::w-quiet" } == true)
        // So does selecting it (opened from a notification).
        store.sharedData.waitingQuestionSessionKeys.remove(quietKey)
        store.selectedWorkspaceJid = Self.jid
        store.selectedSessionId = "w-quiet"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-quiet")?.isSelected == true)
        // Its question still rises into 等你回复 on its own.
        let lifted = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
        #expect(lifted.first?.bucket == .needsYou)
        #expect(lifted.first?.entries.map(\.id).contains("\(Self.jid)::w-late") == true)
    }

    @Test("A waiting child lifts its whole group into 等你回复, kept together")
    func waitingChildLiftsGroup() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        let lifted = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
        let first = try #require(lifted.first)
        #expect(first.bucket == .needsYou)
        #expect(first.entries.map(\.id) == [parentRowId, "\(parentRowId)::work-items", "\(Self.jid)::w-ask"])
        // Nothing appears twice.
        let ids = lifted.flatMap(\.entries).map(\.id)
        #expect(Set(ids).count == ids.count)
        // No waiting child: the group stays in its time section.
        store.handleSocketEvent(.workItemUpdated(
            Self.item("ask", worker: "w-ask", origin: "p", stage: "working", seq: 4, minutesAgo: 0)
        ))
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(SessionFeedRenderedSection.liftingWaiting(model.renderedSections).first?.bucket != .needsYou)
    }

    @Test("An orphan worker in approval, blocked or failed lifts into 等你回复 and says why",
          arguments: [("approval", "待批准"), ("blocked", "受阻"), ("failed", "失败")])
    func waitingOrphanLifts(stage: String, label: String) throws {
        let (store, defaults) = try makeStore()
        store.handleSocketEvent(.workItemUpdated(
            Self.item("orphan", worker: "w-orphan", origin: "deleted", stage: stage, seq: 8, minutesAgo: 0)
        ))
        let model = makeModel(store, defaults: defaults)
        #expect(rowState(model, "w-orphan")?.worker?.needsYou == true)
        #expect(rowState(model, "w-orphan")?.workItemLead == "#8 后台任务 · \(label)")
        let lifted = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
        let first = try #require(lifted.first)
        #expect(first.bucket == .needsYou)
        #expect(first.entries.map(\.id).contains("\(Self.jid)::w-orphan"))
        let ids = lifted.flatMap(\.entries).map(\.id)
        #expect(Set(ids).count == ids.count)
    }

    @Test("A working orphan worker stays in its time section; an ended one leaves without rising")
    func quietOrphanStaysPut() throws {
        let (store, defaults) = try makeStore()
        // No waiting child either, so nothing should rise.
        store.handleSocketEvent(.workItemUpdated(
            Self.item("ask", worker: "w-ask", origin: "p", stage: "working", seq: 4, minutesAgo: 0)
        ))
        let model = makeModel(store, defaults: defaults)
        #expect(rowState(model, "w-orphan")?.worker?.needsYou == false)
        #expect(rowState(model, "w-orphan")?.workItemLead == "#8 后台任务")
        #expect(SessionFeedRenderedSection.liftingWaiting(model.renderedSections).first?.bucket != .needsYou)
        store.handleSocketEvent(.workItemUpdated(
            Self.item("orphan", worker: "w-orphan", origin: "deleted", stage: "ended", status: "ended", seq: 8, minutesAgo: 0)
        ))
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "w-orphan") == nil)
        #expect(SessionFeedRenderedSection.liftingWaiting(model.renderedSections).first?.bucket != .needsYou)
    }

    @Test("A waiting parent with a waiting child lifts once, with its fold lines")
    func waitingParentAndChildLiftOnce() throws {
        let (store, defaults) = try makeStore()
        store.sharedData.waitingQuestionSessionKeys.insert(SessionAddress.runtimeJid(workspaceJid: Self.jid, sessionId: "p"))
        let model = makeModel(store, defaults: defaults)
        let lifted = SessionFeedRenderedSection.liftingWaiting(model.renderedSections)
        #expect(lifted.first?.entries.map(\.id) == [parentRowId, "\(parentRowId)::work-items", "\(Self.jid)::w-ask"])
        let ids = lifted.flatMap(\.entries).map(\.id)
        #expect(Set(ids).count == ids.count)
    }

    @Test("A worker session asking a question counts as waiting on you before its work item says so")
    func workerQuestionCountsAsWaiting() throws {
        let (store, defaults) = try makeStore()
        store.sharedData.waitingQuestionSessionKeys.insert(SessionAddress.runtimeJid(workspaceJid: Self.jid, sessionId: "w-run"))
        let model = makeModel(store, defaults: defaults)
        #expect(labels(model).prefix(4) == ["row:p", "fold▸", "child:w-ask", "child:w-run"])
        #expect(disclosure(model)?.rollupText == "2 个待你处理")
        guard case .workItem(.child(let child))? = model.renderedSections.flatMap(\.entries).first(where: { $0.id == "\(Self.jid)::w-run" }) else {
            Issue.record("missing waiting worker")
            return
        }
        #expect(child.stageLabel == "等你回答")
        #expect(child.phase == .needsYou)
    }

    @Test("A new account's store rebuilds the index even when its revision matches the old one")
    func replacedStoreRebuildsIndex() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        #expect(disclosure(model)?.total == 4)
        let revision = store.sharedData.workItemsStore.allItemsRevision
        let workspaces = store.workspaces, sessions = store.sessionsByWorkspace
        store.sharedData = HCSharedAppData(preferences: store.sharedData.preferences)
        store.workspaces = workspaces
        store.sessionsByWorkspace = sessions
        // Bring the fresh store to the same revision number with different items.
        var bumps: UInt64 = 0
        while store.sharedData.workItemsStore.allItemsRevision < revision, bumps < 1_000 {
            bumps += 1
            store.sharedData.workItemsStore.merge(
                Self.item("x\(bumps)", worker: "w-orphan", origin: "deleted", stage: "working", seq: 30, minutesAgo: Int(bumps))
            )
        }
        #expect(store.sharedData.workItemsStore.allItemsRevision == revision)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        // The new account's items, not the old index: no fold, the orphan carries the new number,
        // and workers this store does not know stay out.
        #expect(disclosure(model) == nil)
        #expect(rowState(model, "w-orphan")?.workItemTag?.hasSuffix("后台任务") == true)
        #expect(rowState(model, "w-orphan")?.workItemTag != "#8 后台任务")
        #expect(rowState(model, "w-ask") == nil)
    }

    @Test("Another account reads its own expansion")
    func expansionPerAccount() throws {
        let (store, defaults) = try makeStore()
        store.sharedData.identityNamespace = "account-a"
        let model = makeModel(store, defaults: defaults)
        model.toggleWorkItemFold(parentRowId)
        #expect(labels(model).contains("fold▾"))
        store.sharedData.identityNamespace = "account-b"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model).contains("fold▸"))
        store.sharedData.identityNamespace = "account-a"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model).contains("fold▾"))
    }

    @Test("A live patch keeps the fold fields of the parent and the worker tag")
    func liveChangesKeepFoldConsistent() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        let rebuilds = model.fullRebuildCount
        let parentKey = SessionAddress.runtimeJid(workspaceJid: Self.jid, sessionId: "p")
        let orphanKey = SessionAddress.runtimeJid(workspaceJid: Self.jid, sessionId: "w-orphan")
        store.sharedData.streamingSessionKeys.insert(parentKey)
        store.selectedWorkspaceJid = Self.jid
        store.selectedSessionId = "p"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        // Patched in place (no rebuild), fold fields carried over.
        #expect(model.fullRebuildCount == rebuilds)
        #expect(rowState(model, "p")?.trailingStatus == .running)
        #expect(rowState(model, "p")?.isSelected == true)
        #expect(rowState(model, "p")?.hasWorkItemFold == true)
        #expect(rowState(model, "w-orphan")?.workItemTag == "#8 后台任务")
        #expect(labels(model).prefix(3) == ["row:p", "fold▸", "child:w-ask"])
        // A change touching any listed worker (folded or on its own) rebuilds, and keeps its tag.
        store.sharedData.streamingSessionKeys.insert(orphanKey)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(model.fullRebuildCount == rebuilds + 1)
        #expect(rowState(model, "w-orphan")?.workItemTag == "#8 后台任务")
        let childKey = SessionAddress.runtimeJid(workspaceJid: Self.jid, sessionId: "w-ask")
        store.sharedData.stoppingSessionKeys.insert(childKey)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(model.fullRebuildCount == rebuilds + 2)
        #expect(labels(model).prefix(3) == ["row:p", "fold▸", "child:w-ask"])
    }

    @Test("Load more takes the full rebuild while workers are listed, so new workers fold or get tagged")
    func loadMoreWithWorkers() throws {
        let (store, defaults) = try makeStore()
        let older = (0..<40).map { Self.session("old\($0)", minutesAgo: 100 + $0) }
        let lateWorker = Self.session("w-older", minutesAgo: 200, worker: true)
        store.sessionsByWorkspace[Self.jid, default: []].append(contentsOf: older + [lateWorker])
        store.handleSocketEvent(.workItemUpdated(
            Self.item("older", worker: "w-older", origin: "gone", stage: "working", seq: 12, minutesAgo: 200)
        ))
        let model = makeModel(store, defaults: defaults)
        #expect(rowState(model, "w-older") == nil)
        let appends = model.incrementalAppendCount
        model.needMore()
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(model.incrementalAppendCount == appends)
        #expect(rowState(model, "w-older")?.workItemTag == "#12 后台任务")
    }
}
#endif
