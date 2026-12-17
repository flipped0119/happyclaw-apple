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

    /// The work item of a folded child or tagged worker row (stop, open queue).
    func workItem(forRowId rowId: String) -> WorkItem? {
        guard let row = cachedRowById[rowId] else { return nil }
        return WorkItemSessionFolding.Index(store.sharedData.workItemsStore.allItems)
            .item(workspaceJid: row.workspaceJid, sessionId: row.session.id)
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
        let tag = SessionFeedVisibility.isWorkItem(row.session)
            ? WorkItemSessionFolding.standaloneTag(
                for: foldInput.index.item(workspaceJid: row.workspaceJid, sessionId: row.session.id)
            )
            : nil
        let rowState = liveInput.makeRowViewState(
            for: row,
            showWorkspaceTag: showWorkspaceTag,
            boundaries: boundaries,
            calendar: calendar,
            workItemTag: tag,
            hasWorkItemFold: !children.isEmpty
        )
        guard !children.isEmpty else { return [.row(rowState)] }
        let lines = liveInput.makeWorkItemFoldEntries(
            parentRowId: row.id,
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
    func requestMissingWorkItems(in rows: [SessionFeed.Row], index: WorkItemSessionFolding.Index) {
        var missing: [String] = []
        for row in rows where SessionFeedVisibility.isWorkItem(row.session) {
            let jid = row.workspaceJid
            guard !requestedWorkItemWorkspaces.contains(jid),
                  index.item(workspaceJid: jid, sessionId: row.session.id) == nil else { continue }
            requestedWorkItemWorkspaces.insert(jid)
            missing.append(jid)
        }
        guard !missing.isEmpty else { return }
        if let workItemsLoader {
            for jid in missing { workItemsLoader(jid) }
            return
        }
        guard let account = sceneSession?.accountSession else { return }
        for jid in missing {
            Task { [weak account] in
                await account?.loadWorkspaceWorkItems(workspaceJid: jid, ignoreNotFoundOrForbidden: true)
            }
        }
    }
}
