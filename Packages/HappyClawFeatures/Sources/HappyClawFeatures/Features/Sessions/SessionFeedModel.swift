import Foundation
import Observation
import HappyClawCore
import HappyClawKit

/// State of one conversation list (the iOS list, the Mac sidebar): its scope, how many rows it
/// wants, and the loading state shown under the rows. Rows come from the store's loaded sessions
/// through `SessionFeed`; this model only decides when to load more pages.
///
/// The list calls `start()` when it appears and `needMore()` when its last row appears. Page
/// failures land in `loadState` (shown under the rows with a retry), never in `chatError`.
@MainActor
@Observable
public final class SessionFeedModel {
    /// Lines per screen; the first screen and every `needMore()` ask for this many more. Folded
    /// automation runs do not count (`SessionFeedVisibility.takesOwnLine`).
    public static let screenful = 25

    public private(set) var scope: SessionFeed.Scope = .all
    /// Search text; searching shows every loaded match and loads no pages by itself.
    public var query = ""
    /// `false` (default): `.all` is ordered by activity, pinned rows stay in their time section.
    /// `true` puts pinned conversations first in `.all`. A workspace list always leads with them.
    public var promotePinned: Bool
    /// Lines the list wants to show.
    public private(set) var limit = SessionFeedModel.screenful
    public private(set) var loadState: SessionFeedLoadState = .idle
    /// Automation groups the user expanded. Group ids are per time section, not per scope, so
    /// switching scope (or restarting) folds them again instead of expanding another scope's runs.
    public private(set) var expandedGroupIds: Set<String> = []

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private var fillTask: Task<Void, Never>?
    @ObservationIgnored private var fillGeneration = 0

    public init(store: AppStore, promotePinned: Bool = false) {
        self.store = store
        self.promotePinned = promotePinned
    }

    /// The list as loaded now. Read it once per render: it sorts every loaded row.
    public var snapshot: SessionFeed.Snapshot {
        SessionFeed.snapshot(
            workspaces: store.workspaces,
            sessions: store.sessionsByWorkspace,
            states: store.sessionPageStateByWorkspace,
            scope: scope,
            query: query,
            promotePinned: promotePinned
        )
    }

    /// Rows to render from `snapshot`, at most `limit` lines (all of them while searching).
    public func rows(of snapshot: SessionFeed.Snapshot) -> [SessionFeed.Row] {
        isSearching ? snapshot.rows : SessionFeed.prefix(snapshot.rows, lines: limit)
    }

    /// "共 N 个对话": loaded conversations in scope (a lower bound while `counts.hasUnloaded`).
    public func conversationCount(of snapshot: SessionFeed.Snapshot) -> Int {
        snapshot.counts.conversations
    }

    /// Time sections with folded automation runs; a workspace list leads with its pinned rows.
    public func sections(
        of snapshot: SessionFeed.Snapshot,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [SessionFeedGrouping.Section] {
        let pinnedSection: Bool
        if case .workspace = scope { pinnedSection = true } else { pinnedSection = false }
        return SessionFeedGrouping.sections(
            rows(of: snapshot),
            now: now,
            calendar: calendar,
            pinnedSection: pinnedSection,
            expandedGroupIds: expandedGroupIds
        )
    }

    /// Expands a folded automation group, or folds it again.
    public func toggleGroup(_ id: String) {
        if expandedGroupIds.remove(id) == nil { expandedGroupIds.insert(id) }
    }

    /// Switches the list to another scope and loads its first screen.
    public func setScope(_ newScope: SessionFeed.Scope) {
        guard newScope != scope else { return }
        scope = newScope
        restart()
    }

    /// Loads the first screen (call when the list appears or after the account's lists reload).
    public func start() {
        fill()
    }

    /// The last row appeared: show the next screenful, loading pages when needed.
    /// Does nothing while loading, after a failure (use `retry()`), or once everything is shown.
    public func needMore() {
        guard !isSearching else { return }
        switch loadState {
        case .loading, .failed, .exhausted: return
        case .idle: break
        }
        let current = snapshot
        if current.lineCount >= limit {
            limit += Self.screenful
        }
        fill(current)
    }

    /// Retries the failed page request, continuing where it stopped (merged rows are kept by id).
    public func retry() {
        guard case .failed = loadState else { return }
        loadState = .idle
        fill()
    }

    /// Back to the first screen of the current scope (after logout, account switch or a full reload).
    public func restart() {
        fillTask?.cancel()
        fillTask = nil
        fillGeneration += 1
        limit = Self.screenful
        loadState = .idle
        expandedGroupIds = []
        fill()
    }

    /// Waits for the running fill, if any (tests: no polling).
    func awaitFill() async {
        await fillTask?.value
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Pass the snapshot the caller already built; otherwise it is built here (once).
    private func fill(_ prebuilt: SessionFeed.Snapshot? = nil) {
        guard fillTask == nil else { return }
        let wanted = limit
        let current = prebuilt ?? snapshot
        guard case .fetch = SessionFeed.nextStep(current, wanted: wanted) else {
            loadState = SessionFeed.settledState(current, wanted: wanted)
            return
        }
        loadState = .loading
        let generation = fillGeneration
        fillTask = Task { [weak self] in
            guard let self else { return }
            let state = await SessionFeed.fill(
                wanted: wanted,
                snapshot: { self.snapshot },
                // Failures are shown under the list with a retry, so they stay out of `chatError`.
                loadPage: { jid in await self.store.loadMoreSessions(workspaceJid: jid, reportsFailure: false) }
            )
            guard generation == self.fillGeneration else { return }
            self.fillTask = nil
            self.loadState = state
        }
    }
}
