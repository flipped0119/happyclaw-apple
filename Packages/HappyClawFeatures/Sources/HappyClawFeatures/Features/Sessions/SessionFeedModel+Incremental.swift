import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension SessionFeedModel {
    /// Applies display-layer human-first ordering on top of the frontier-safe `SessionFeed.Snapshot`
    /// without altering server paging boundaries (FLP-516).
    func orderedFeedRows(from snapshot: SessionFeed.Snapshot) -> [SessionFeed.Row] {
        let localSessionMs = HCSessionSwitchHistoryStore.shared.humanInteractionMaps(
            for: store,
            account: sceneSession?.accountSession
        ).sessions
        return HCWorkspaceHumanActivityPolicy.sortFeedRowsHumanFirst(
            snapshot.rows,
            promotePinned: showsPinnedSection,
            localHumanInteractionMs: localSessionMs
        )
    }

    /// Ensures automated/work-item sessions that require human action (`waitingAnswer` / `needsYou`)
    /// or are currently selected remain drawn even after automated sessions sort behind human chats.
    func buildDrawnRowIds(
        cut: [SessionFeed.Row],
        orderedRows: [SessionFeed.Row],
        workItemIndex: WorkItemSessionFolding.Index,
        liveInput: SessionRowLiveInput,
        keepsSelected: Bool
    ) -> Set<String> {
        var drawnIds = Set(cut.map(\.id))
        for row in orderedRows where HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(row.session) {
            let key = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
            if liveInput.waitingAnswerKeys.contains(key)
                || (keepsSelected && liveInput.selectedKey == key)
                || workItemIndex.item(workspaceJid: row.workspaceJid, sessionId: row.session.id)
                    .map({ WorkItemSessionFolding.Phase($0) == .needsYou }) == true {
                drawnIds.insert(row.id)
            }
        }
        return drawnIds
    }

    /// Checks whether every newly appended automated row lands in an existing human-containing bucket
    /// so incremental append stays 100% identical to full rebuild with `demoteAutomationOnlySections`.
    func canAppendRowsIncrementally(
        _ newRows: [SessionFeed.Row],
        boundaries: SessionTimeDisplay.Boundaries
    ) -> Bool {
        guard !cachedHasAutomationOnlySection else { return false }
        let existingHumanBuckets = Set(renderedSections.compactMap { section -> SessionFeedGrouping.Bucket? in
            let hasHuman = section.entries.contains { entry in
                if case let .row(state) = entry {
                    return !state.isAutomationRun && !state.isSpawn && state.worker == nil
                }
                return false
            }
            return hasHuman ? section.bucket : nil
        })
        let pinnedSection = showsPinnedSection
        var appendedHumanBuckets = Set<SessionFeedGrouping.Bucket>()
        for row in newRows where !HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(row.session) {
            appendedHumanBuckets.insert(bucketForRow(row, pinnedSection: pinnedSection, boundaries: boundaries))
        }
        for row in newRows where HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(row.session) {
            let bucket = bucketForRow(row, pinnedSection: pinnedSection, boundaries: boundaries)
            if !existingHumanBuckets.contains(bucket) && !appendedHumanBuckets.contains(bucket) {
                return false
            }
        }
        return true
    }

    static func containsAutomationOnlyTimeSection(_ sections: [SessionFeedGrouping.Section]) -> Bool {
        sections.contains { section in
            switch section.bucket {
            case .today, .yesterday, .lastSevenDays, .earlier:
                return !section.entries.contains { entry in
                    if case let .row(row) = entry {
                        return !HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(row.session)
                    }
                    return false
                }
            case .needsYou, .pinned, .customGroup, .archived:
                return false
            }
        }
    }

    /// Appends newly revealed tail rows into the existing `renderedSections` without touching
    /// earlier sections or rebuilding earlier `SessionRowViewState` values.
    func appendRowsIncrementally(
        _ newRows: [SessionFeed.Row],
        liveInput: SessionRowLiveInput,
        boundaries: SessionTimeDisplay.Boundaries,
        calendar: Calendar
    ) {
        let pinnedSection = showsPinnedSection
        let showTag = showsWorkspaceTag
        var sections = renderedSections
        var newAutomationByBucket: [SessionFeedGrouping.Bucket: [SessionFeed.Row]] = [:]

        for row in newRows {
            cachedRowById[row.id] = row
            let bucket = bucketForRow(row, pinnedSection: pinnedSection, boundaries: boundaries)
            if !row.takesOwnLine {
                newAutomationByBucket[bucket, default: []].append(row)
                continue
            }
            let viewState = liveInput.makeRowViewState(
                for: row,
                showWorkspaceTag: showTag,
                boundaries: boundaries,
                calendar: calendar
            )
            if let idx = sections.firstIndex(where: { $0.bucket == bucket }) {
                // Insert before any trailing automation group in that bucket.
                if let groupIndex = sections[idx].entries.firstIndex(where: {
                    if case .automationGroup = $0 { return true }
                    return false
                }) {
                    sections[idx].entries.insert(.row(viewState), at: groupIndex)
                } else {
                    sections[idx].entries.append(.row(viewState))
                }
            } else {
                let inserted = SessionFeedRenderedSection(bucket: bucket, entries: [.row(viewState)])
                if let pos = sections.firstIndex(where: { $0.bucket > bucket }) {
                    sections.insert(inserted, at: pos)
                } else {
                    sections.append(inserted)
                }
            }
        }

        // Merge any appended automation runs into their section's single group line.
        for (bucket, runs) in newAutomationByBucket {
            let groupId = SessionFeedGrouping.AutomationGroup.id(for: bucket)
            let isExpanded = expandedGroupIds.contains(groupId)
            if let idx = sections.firstIndex(where: { $0.bucket == bucket }) {
                if let groupIdx = sections[idx].entries.firstIndex(where: {
                    if case .automationGroup = $0 { return true }
                    return false
                }) {
                    // Rebuild just this bucket's trailing automation group accurately from cachedPrefixRows + newRows.
                    let allBucketRuns = (cachedPrefixRows + newRows).filter {
                        !$0.takesOwnLine && bucketForRow($0, pinnedSection: pinnedSection, boundaries: boundaries) == bucket
                    }
                    let group = SessionFeedGrouping.AutomationGroup(bucket: bucket, rows: allBucketRuns)
                    sections[idx].entries.removeSubrange(groupIdx...)
                    sections[idx].entries.append(.automationGroup(makeAutomationGroupViewState(group: group, isExpanded: isExpanded, liveInput: liveInput)))
                    if isExpanded {
                        sections[idx].entries.append(contentsOf: allBucketRuns.map {
                            .row(liveInput.makeRowViewState(for: $0, showWorkspaceTag: showTag, boundaries: boundaries, calendar: calendar))
                        })
                    }
                } else {
                    let group = SessionFeedGrouping.AutomationGroup(bucket: bucket, rows: runs)
                    sections[idx].entries.append(.automationGroup(makeAutomationGroupViewState(group: group, isExpanded: isExpanded, liveInput: liveInput)))
                    if isExpanded {
                        sections[idx].entries.append(contentsOf: runs.map {
                            .row(liveInput.makeRowViewState(for: $0, showWorkspaceTag: showTag, boundaries: boundaries, calendar: calendar))
                        })
                    }
                }
            } else {
                let group = SessionFeedGrouping.AutomationGroup(bucket: bucket, rows: runs)
                var entries: [SessionFeedRenderedEntry] = [.automationGroup(makeAutomationGroupViewState(group: group, isExpanded: isExpanded, liveInput: liveInput))]
                if isExpanded {
                    entries.append(contentsOf: runs.map {
                        .row(liveInput.makeRowViewState(for: $0, showWorkspaceTag: showTag, boundaries: boundaries, calendar: calendar))
                    })
                }
                let inserted = SessionFeedRenderedSection(bucket: bucket, entries: entries)
                if let pos = sections.firstIndex(where: { $0.bucket > bucket }) {
                    sections.insert(inserted, at: pos)
                } else {
                    sections.append(inserted)
                }
            }
        }

        renderedSections = sections
    }

    func bucketForRow(
        _ row: SessionFeed.Row,
        pinnedSection: Bool,
        boundaries: SessionTimeDisplay.Boundaries
    ) -> SessionFeedGrouping.Bucket {
        if pinnedSection, row.session.isPinned, row.session.kind != "spawn" {
            return .pinned
        }
        let ts = row.activityTimestamp > 0
            ? row.activityTimestamp
            : SessionTimestampCache.shared.time(of: row.session)
        return SessionTimeDisplay.bucket(timestamp: ts, boundaries: boundaries)
    }

    func makeAutomationGroupViewState(
        group: SessionFeedGrouping.AutomationGroup,
        isExpanded: Bool,
        liveInput: SessionRowLiveInput
    ) -> AutomationGroupViewState {
        var failedCount = 0
        var runningCount = 0
        for row in group.rows {
            let key = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
            switch liveInput.trailingStatus(for: row, runtimeKey: key) {
            case .failed:
                failedCount += 1
            case .running, .stopping, .waitingAnswer:
                runningCount += 1
            case .usageLimitWait, nil:
                break
            }
        }
        return AutomationGroupViewState(
            bucket: group.bucket,
            count: group.count,
            failedCount: failedCount,
            runningCount: runningCount,
            isExpanded: isExpanded
        )
    }

    func patchLiveStatusInPlace(
        changedRuntimeKeys: Set<String>,
        liveInput: SessionRowLiveInput,
        boundaries: SessionTimeDisplay.Boundaries,
        calendar: Calendar
    ) {
        let showTag = showsWorkspaceTag
        let pinnedSection = showsPinnedSection
        let groupPrefs = activeCustomGroupPrefs
        let projectsCustomOrArchive = groupPrefs != nil
            && (!(groupPrefs?.customGroups.isEmpty ?? true) || !(groupPrefs?.archivedSessionKeys.isEmpty ?? true))
            && statusFilter == .all
            && !isSearching
            && scope != .pinned
        func isExcludedFromAutomationFold(_ row: SessionFeed.Row) -> Bool {
            let key = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
            if liveInput.waitingAnswerKeys.contains(key) { return true }
            guard projectsCustomOrArchive, let groupPrefs else { return false }
            if groupPrefs.isSessionArchived(key) { return true }
            return !row.session.isPinned && groupPrefs.customGroupId(forSessionKey: key) != nil
        }
        var sections = renderedSections
        var mutated = false
        var dirtyAutomationBuckets: Set<SessionFeedGrouping.Bucket> = []

        for row in cachedPrefixRows where !row.takesOwnLine && !isExcludedFromAutomationFold(row) {
            let key = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
            if changedRuntimeKeys.contains(key) {
                dirtyAutomationBuckets.insert(bucketForRow(row, pinnedSection: pinnedSection, boundaries: boundaries))
            }
        }

        for sIdx in sections.indices {
            for eIdx in sections[sIdx].entries.indices {
                switch sections[sIdx].entries[eIdx] {
                case .row(let existing):
                    if changedRuntimeKeys.contains(existing.runtimeKey),
                       let rawRow = cachedRowById[existing.id] {
                        // Fold fields come from the last full rebuild; live input does not change them.
                        let updated = liveInput.makeRowViewState(
                            for: rawRow,
                            showWorkspaceTag: showTag,
                            boundaries: boundaries,
                            calendar: calendar,
                            worker: existing.worker,
                            hasWorkItemFold: existing.hasWorkItemFold,
                            workItemFoldBadge: existing.workItemFoldBadge,
                            customGroup: groupPrefs?.customGroup(forSessionKey: existing.runtimeKey),
                            isArchived: groupPrefs?.isSessionArchived(existing.runtimeKey) == true
                        )
                        if updated != existing {
                            sections[sIdx].entries[eIdx] = .row(updated)
                            mutated = true
                        }
                    }
                case .automationGroup(let existing):
                    if dirtyAutomationBuckets.contains(existing.bucket) {
                        let bucketRuns = cachedPrefixRows.filter {
                            !$0.takesOwnLine
                                && !isExcludedFromAutomationFold($0)
                                && bucketForRow($0, pinnedSection: pinnedSection, boundaries: boundaries) == existing.bucket
                        }
                        let group = SessionFeedGrouping.AutomationGroup(bucket: existing.bucket, rows: bucketRuns)
                        let updated = makeAutomationGroupViewState(group: group, isExpanded: existing.isExpanded, liveInput: liveInput)
                        if updated != existing {
                            sections[sIdx].entries[eIdx] = .automationGroup(updated)
                            mutated = true
                        }
                    }
                case .workItem:
                    // Fold lines change only through a full rebuild (`cachedFoldRuntimeKeys`).
                    break
                }
            }
        }
        if mutated {
            renderedSections = sections
        }
    }

    func updatePrefetchTrigger() {
        guard !isSearching, loadState == .idle else {
            if prefetchTriggerId != nil { prefetchTriggerId = nil }
            return
        }
        var rowIds: [String] = []
        for section in renderedSections {
            for entry in section.entries {
                if case .row(let state) = entry {
                    rowIds.append(state.id)
                }
            }
        }
        guard !rowIds.isEmpty else {
            if prefetchTriggerId != nil { prefetchTriggerId = nil }
            return
        }
        let triggerIndex = max(0, rowIds.count - Self.prefetchLeadRows)
        let target = rowIds[triggerIndex]
        if prefetchTriggerId != target {
            prefetchTriggerId = target
        }
    }
}
