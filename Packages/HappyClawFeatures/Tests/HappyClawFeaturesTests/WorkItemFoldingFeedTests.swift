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
        model.workItemsLoader = { _ in }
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
        #expect(labels(model) == ["row:p", "fold▸", "child:w-ask", "row:w-orphan", "row:other"])
        #expect(rowState(model, "p")?.hasWorkItemFold == true)
        #expect(rowState(model, "p")?.workItemTag == nil)
        #expect(rowState(model, "w-orphan")?.workItemTag == "#8 后台任务")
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
        #expect(labels(model) == ["row:p", "fold▾", "child:w-ask", "child:w-run", "ended▸", "row:w-orphan", "row:other"])
        model.toggleWorkItemEndedFold(parentRowId)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model) == ["row:p", "fold▾", "child:w-ask", "child:w-run", "ended▾", "child:w-done",
                                  "child:w-stop", "row:w-orphan", "row:other"])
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
    }

    @Test("A work_item_updated frame moves the child and updates the rollup")
    func socketUpdateRefreshesFold() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        store.handleSocketEvent(.workItemUpdated(
            Self.item("ask", worker: "w-ask", origin: "p", stage: "working", seq: 4, minutesAgo: 0)
        ))
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model).prefix(3) == ["row:p", "fold▸", "row:w-orphan"])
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
        // Moving the selection back to a conversation folds the ended child away again.
        store.selectedSessionId = "other"
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(!labels(model).contains("child:w-done"))
    }

    @Test("A worker without a known work item asks for its workspace once and shows on its own")
    func missingWorkItemLoadsOnce() throws {
        let (store, defaults) = try makeStore()
        store.sessionsByWorkspace[Self.jid, default: []].append(Self.session("w-new", minutesAgo: 8, worker: true))
        let model = SessionFeedModel(store: store, userDefaults: defaults)
        var requested: [String] = []
        model.workItemsLoader = { requested.append($0) }
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        model.query = "x"
        model.query = ""
        model.sync(now: Self.fixedNow.addingTimeInterval(120), calendar: Self.utc)
        #expect(requested == [Self.jid])
        #expect(rowState(model, "w-new")?.workItemTag == "后台任务")
        // Once the item arrives it folds.
        store.handleSocketEvent(.workItemUpdated(
            Self.item("new", worker: "w-new", origin: "p", stage: "working", seq: 9, minutesAgo: 8)
        ))
        model.sync(now: Self.fixedNow.addingTimeInterval(120), calendar: Self.utc)
        #expect(rowState(model, "w-new") == nil)
        #expect(disclosure(model)?.total == 5)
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

    @Test("A live change of the parent patches in place; one of a child rebuilds the fold")
    func liveChangesKeepFoldConsistent() throws {
        let (store, defaults) = try makeStore()
        let model = makeModel(store, defaults: defaults)
        let parentKey = SessionAddress.runtimeJid(workspaceJid: Self.jid, sessionId: "p")
        store.sharedData.streamingSessionKeys.insert(parentKey)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(rowState(model, "p")?.trailingStatus == .running)
        #expect(labels(model).prefix(3) == ["row:p", "fold▸", "child:w-ask"])
        // Stopping a child marks it busy and rebuilds its line.
        let childKey = SessionAddress.runtimeJid(workspaceJid: Self.jid, sessionId: "w-ask")
        store.sharedData.stoppingSessionKeys.insert(childKey)
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        #expect(labels(model).prefix(3) == ["row:p", "fold▸", "child:w-ask"])
    }
}
#endif
