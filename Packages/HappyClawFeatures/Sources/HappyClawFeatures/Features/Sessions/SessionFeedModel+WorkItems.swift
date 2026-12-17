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
        let storeID = ObjectIdentifier(workItemsStore)
        if cachedWorkItemsStoreID == storeID, cachedWorkItemIndexRevision == revision { return cachedWorkItemIndex }
        if cachedWorkItemsStoreID != storeID {
            // Another account's store: its workspaces are asked afresh.
            requestedWorkItemWorkspaces = []
        }
        let index = WorkItemSessionFolding.Index(workItemsStore.allItems)
        cachedWorkItemIndex = index
        cachedWorkItemIndexRevision = revision
        cachedWorkItemsStoreID = storeID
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
        requestedWorkItemWorkspaces = []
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
            worker = SessionRowWorkerInfo(
                tag: WorkItemSessionFolding.standaloneTag(for: item),
                itemId: item?.id,
                canStop: item.map { !WorkItemPolicy.isEnded($0) } ?? false,
                isBusy: item.map { foldInput.busyItemIds.contains($0.id) } ?? false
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
            boundaries: boundaries,
            calendar: calendar
        )
        return [.row(rowState)] + lines.map(SessionFeedRenderedEntry.workItem)
    }

    /// Asks once per workspace for its work items when a listed worker has none known, so the
    /// worker can fold under its parent (a fresh launch, or a workspace the queue never loaded).
    /// A load that did not go through (offline, no account yet, a server error) is asked again on
    /// a later rebuild; a 403 / 404 counts as answered.
    func requestMissingWorkItems(in rows: [SessionFeed.Row], index: WorkItemSessionFolding.Index) {
        var missing: [String] = []
        for row in rows where SessionFeedVisibility.isWorkItem(row.session) {
            let jid = row.workspaceJid
            guard !requestedWorkItemWorkspaces.contains(jid), !missing.contains(jid),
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
        let namespace = loadedWorkItemFoldNamespace
        for jid in missing {
            requestedWorkItemWorkspaces.insert(jid)
            Task { @MainActor [weak self] in
                let answered = await load(jid)
                guard let self, !answered, self.loadedWorkItemFoldNamespace == namespace else { return }
                self.requestedWorkItemWorkspaces.remove(jid)
            }
        }
    }
}
