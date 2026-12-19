import Foundation
import HappyClawCore
import HappyClawKit

/// Inputs of one full rebuild's background-task fold lines.
struct WorkItemFoldRenderInput {
    let fold: WorkItemSessionFolding.Result
    let index: WorkItemSessionFolding.Index
    let expansion: WorkItemFoldExpansion
    let busyItemIds: Set<String>
}

@MainActor
extension SessionFeedModel {
    /// Expands or folds the background tasks under a parent row; persisted per account.
    public func toggleWorkItemFold(_ parentRowId: String) {
        reloadWorkItemFoldIfNeeded()
        workItemFold.toggle(parentRowId)
        persistWorkItemFold()
        if hasRendered { sync() }
    }

    /// Shows or hides the finished tasks ("已结束 N") of an expanded parent group.
    public func toggleWorkItemEndedFold(_ parentRowId: String) {
        reloadWorkItemFoldIfNeeded()
        workItemFold.toggle(WorkItemFoldExpansion.endedKey(parentRowId))
        persistWorkItemFold()
        if hasRendered { sync() }
    }

    /// The work-item index, rebuilt only when the store's items changed.
    func workItemIndex(revision: UInt64, store workItemsStore: WorkItemsStore) -> WorkItemSessionFolding.Index {
        // Compared by reference (weak, so a freed store never matches a new one at its address).
        let sameStore = cachedWorkItemsStore === workItemsStore
        if sameStore, cachedWorkItemIndexRevision == revision { return cachedWorkItemIndex }
        if !sameStore || (cachedWorkItemIndexRevision ?? 0) < workItemsStore.lastResetRevision {
            // A replacement or reset invalidates both answered and in-flight requests.
            workItemRequests = [:]
        }
        let index = WorkItemSessionFolding.Index(workItemsStore.allItems)
        cachedWorkItemIndex = index
        cachedWorkItemIndexRevision = revision
        cachedWorkItemsStore = workItemsStore
        return index
    }

    var workItemFoldDefaultsKey: String {
        "hc.sessions.workItemFold.\(store.sharedData.identityNamespace)"
    }

    /// Reads the persisted expansion once per account (and again after an account switch).
    func reloadWorkItemFoldIfNeeded() {
        let namespace = store.sharedData.identityNamespace
        guard loadedWorkItemFoldNamespace != namespace else { return }
        loadedWorkItemFoldNamespace = namespace
        workItemRequests = [:]
        workItemFold = WorkItemFoldExpansion(storedValue: userDefaults.object(forKey: workItemFoldDefaultsKey))
    }

    private func persistWorkItemFold() {
        if workItemFold.keys.isEmpty {
            userDefaults.removeObject(forKey: workItemFoldDefaultsKey)
        } else {
            userDefaults.set(workItemFold.storedValue, forKey: workItemFoldDefaultsKey)
        }
    }

    /// The entries for one top-level row: the row, then its fold lines when it has children.
    func renderedEntries(
        for row: SessionFeed.Row,
        foldInput: WorkItemFoldRenderInput,
        liveInput: SessionRowLiveInput,
        showWorkspaceTag: Bool,
        boundaries: SessionTimeDisplay.Boundaries,
        calendar: Calendar
    ) -> [SessionFeedRenderedEntry] {
        let children = foldInput.fold.children[row.id] ?? []
        var worker: SessionRowWorkerInfo?
        if SessionFeedVisibility.isWorkItem(row.session) {
            let item = foldInput.index.item(workspaceJid: row.workspaceJid, sessionId: row.session.id)
            let needsYou = item.map { WorkItemSessionFolding.Phase($0) == .needsYou } ?? false
            worker = SessionRowWorkerInfo(
                tag: WorkItemSessionFolding.standaloneTag(for: item),
                itemId: item?.id,
                canStop: item.map { !WorkItemPolicy.isEnded($0) } ?? false,
                isBusy: item.map { foldInput.busyItemIds.contains($0.id) } ?? false,
                needsYou: needsYou,
                stageLabel: needsYou ? item.map { WorkItemPolicy.presentation(for: $0).stageLabel } : nil
            )
        }
        let rowState = liveInput.makeRowViewState(
            for: row,
            showWorkspaceTag: showWorkspaceTag,
            boundaries: boundaries,
            calendar: calendar,
            worker: worker,
            hasWorkItemFold: !children.isEmpty
        )
        guard !children.isEmpty else { return [.row(rowState)] }
        let lines = liveInput.makeWorkItemFoldEntries(
            parentRowId: row.id,
            parentTitle: row.session.name,
            children: children,
            expansion: foldInput.expansion,
            busyItemIds: foldInput.busyItemIds,
            keepsSelectedVisible: keepsSelectedWorkerVisible,
            boundaries: boundaries,
            calendar: calendar
        )
        return [.row(rowState)] + lines.map(SessionFeedRenderedEntry.workItem)
    }

    /// Asks a workspace for its work items when a listed worker has none known, so the worker can
    /// fold under its parent (a fresh launch, a workspace the queue never loaded, a missed frame).
    ///
    /// One request at a time per list, workspaces one after another. A load that did not go
    /// through (offline, no account yet, a server error) is asked again after
    /// `WorkItemRequest.retryAfterFailure`; an answered one (a 403 / 404 included) after
    /// `WorkItemRequest.refreshAfterAnswer`, since a worker can stay unknown when its item is older
    /// than the newest page.
    func requestMissingWorkItems(in rows: [SessionFeed.Row], index: WorkItemSessionFolding.Index, now: Date) {
        var missing: [String] = []
        for row in rows where SessionFeedVisibility.isWorkItem(row.session) {
            let jid = row.workspaceJid
            guard !missing.contains(jid), workItemRequests[jid]?.allowsRetry(at: now) ?? true,
                  index.item(workspaceJid: jid, sessionId: row.session.id) == nil else { continue }
            missing.append(jid)
        }
        guard !missing.isEmpty else { return }
        let load: @MainActor (String) async -> Bool
        if let workItemsLoader {
            load = workItemsLoader
        } else if let account = sceneSession?.accountSession {
            load = { [weak account] jid in
                await account?.loadWorkItemsForListedWorkers(workspaceJid: jid) ?? false
            }
        } else {
            return
        }
        let token = UUID()
        for jid in missing { workItemRequests[jid] = WorkItemRequest(at: now, answered: nil, token: token) }
        Task { @MainActor [weak self] in
            for jid in missing {
                let answered = await load(jid)
                guard let self else { return }
                // A reset (another account or store) replaced the entry: leave the new one alone.
                guard let request = self.workItemRequests[jid], request.token == token else { continue }
                self.workItemRequests[jid] = WorkItemRequest(at: request.at, answered: answered, token: token)
            }
        }
    }
}

/// One work-item request of `SessionFeedModel.requestMissingWorkItems`.
struct WorkItemRequest: Equatable {
    static let retryAfterFailure: TimeInterval = 60
    static let refreshAfterAnswer: TimeInterval = 600

    let at: Date
    /// `nil` while in flight.
    let answered: Bool?
    /// The batch that made the request, so a stale batch cannot settle a newer one.
    var token = UUID()

    func allowsRetry(at now: Date) -> Bool {
        guard let answered else { return false }
        let wait = answered ? Self.refreshAfterAnswer : Self.retryAfterFailure
        return now.timeIntervalSince(at) >= wait
    }
}
