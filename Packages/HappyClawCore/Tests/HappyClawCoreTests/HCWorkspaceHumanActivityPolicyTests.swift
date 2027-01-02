import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("FLP-516 · Workspace & session human-activity ordering policy")
struct HCWorkspaceHumanActivityPolicyTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_798_800_000) // 2027-01-01T10:40:00Z
    private static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func iso(_ offsetSeconds: TimeInterval) -> String {
        HCISO8601.plain.string(from: Self.fixedNow.addingTimeInterval(offsetSeconds))
    }

    private func ms(_ offsetSeconds: TimeInterval) -> Int64 {
        Int64((Self.fixedNow.addingTimeInterval(offsetSeconds).timeIntervalSince1970 * 1_000).rounded())
    }

    private func ws(
        _ id: String,
        name: String? = nil,
        isHome: Bool? = nil,
        isMyHome: Bool? = nil,
        pinnedAt: String? = nil,
        lastMessageTime: String? = nil,
        addedAt: String? = nil
    ) -> WorkspaceGroup {
        WorkspaceGroup(
            jid: "web:\(id)",
            name: name ?? id,
            folder: id,
            addedAt: addedAt,
            isHome: isHome,
            isMyHome: isMyHome,
            pinnedAt: pinnedAt,
            lastMessageTime: lastMessageTime
        )
    }

    private func session(
        _ id: String,
        kind: String? = "conversation",
        createdAt: String,
        lastActiveAt: String? = nil,
        pinnedAt: String? = nil,
        sourceKind: String? = nil,
        automationId: String? = nil
    ) -> SessionInfo {
        SessionInfo(
            id: id,
            name: id,
            kind: kind,
            status: "idle",
            createdAt: createdAt,
            lastActiveAt: lastActiveAt,
            pinnedAt: pinnedAt,
            sourceKind: sourceKind,
            automationId: automationId
        )
    }

    @Test("Automated and pipeline sessions are uniformly classified across sourceKind, kind, and automationId")
    func automatedClassificationCoversAllPipelineMarkers() {
        let base = iso(-60)
        #expect(!HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(session("human", createdAt: base)))
        #expect(!HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(session("whitespace-auto", createdAt: base, automationId: "   ")))
        #expect(HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(session("auto", createdAt: base, sourceKind: "automation")))
        #expect(HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(session("worker", createdAt: base, sourceKind: "work_item")))
        #expect(HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(session("spawn", kind: "spawn", createdAt: base)))
        #expect(HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(session("cron", createdAt: base, automationId: "cron-daily")))
        // Classification is independent of pin state; sorting handles pins separately.
        #expect(HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(
            session("pinned-auto", createdAt: base, pinnedAt: base, sourceKind: "automation")
        ))
        // HCWorkItemSidebarGroupPolicy keeps pinned items unfolded while reusing the exact classification.
        #expect(!HCWorkItemSidebarGroupPolicy.isFoldableWorkItem(
            session("pinned-auto", createdAt: base, pinnedAt: base, sourceKind: "automation")
        ))
        #expect(HCWorkItemSidebarGroupPolicy.isFoldableWorkItem(
            session("unpinned-cron", createdAt: base, automationId: "cron-daily")
        ))
    }

    @Test("Workspace human activity ignores automation timestamps, honors local interaction, and falls back on cold start")
    func workspaceHumanActivityComputationRules() {
        // 1. Mixed human + much newer automation: ignores automation & workspace.lastMessageTime.
        let mixed = ws("mixed", lastMessageTime: iso(-5))
        let mixedSessions = [
            session("auto-new", createdAt: iso(-10), lastActiveAt: iso(-5), sourceKind: "automation"),
            session("human-old", createdAt: iso(-3_600), lastActiveAt: iso(-1_800)),
        ]
        let mixedActivity = HCWorkspaceHumanActivityPolicy.workspaceActivity(
            workspace: mixed, sessions: mixedSessions, localHumanInteractionMs: nil
        )
        #expect(mixedActivity.hasHumanActivity == true)
        #expect(mixedActivity.humanTimestampMs == ms(-1_800))
        #expect(HCWorkspaceHumanActivityPolicy.humanActivityTimestampMs(workspace: mixed, sessions: mixedSessions) == ms(-1_800))

        // Local human interaction newer than server human session wins monotonically.
        #expect(
            HCWorkspaceHumanActivityPolicy.humanActivityTimestampMs(
                workspace: mixed, sessions: mixedSessions, localHumanInteractionMs: ms(-30)
            ) == ms(-30)
        )

        // 2. Pure automation-only workspace with recent lastMessageTime and no local interaction -> hasHumanActivity == false.
        let autoOnly = ws("auto-only", lastMessageTime: iso(-2))
        let autoSessions = [
            session("a1", createdAt: iso(-20), lastActiveAt: iso(-2), sourceKind: "automation"),
            session("w1", createdAt: iso(-15), lastActiveAt: iso(-3), sourceKind: "work_item"),
            session("s1", kind: "spawn", createdAt: iso(-10)),
        ]
        let autoActivity = HCWorkspaceHumanActivityPolicy.workspaceActivity(
            workspace: autoOnly, sessions: autoSessions, localHumanInteractionMs: nil
        )
        #expect(autoActivity.hasHumanActivity == false)
        #expect(autoActivity.humanTimestampMs == 0)
        #expect(autoActivity.fallbackTimestampMs == ms(-2))

        // Explicit local human interaction promotes even an automation-only workspace.
        let touchedAuto = HCWorkspaceHumanActivityPolicy.workspaceActivity(
            workspace: autoOnly, sessions: autoSessions, localHumanInteractionMs: ms(-60)
        )
        #expect(touchedAuto.hasHumanActivity == true)
        #expect(touchedAuto.humanTimestampMs == ms(-60))

        // 3. Unloaded workspace (`sessions.isEmpty`) uses local interaction if available, else defaultActivityMs.
        let unloaded = ws("unloaded", lastMessageTime: iso(-600))
        #expect(
            HCWorkspaceHumanActivityPolicy.humanActivityTimestampMs(
                workspace: unloaded, sessions: [], localHumanInteractionMs: nil
            ) == ms(-600)
        )
        #expect(
            HCWorkspaceHumanActivityPolicy.humanActivityTimestampMs(
                workspace: unloaded, sessions: [], localHumanInteractionMs: ms(-10)
            ) == ms(-10)
        )
    }

    @Test("Workspaces sort Home & pinned first, human-active workspaces next, and automation-only workspaces last while honoring custom order")
    func sortWorkspacesByHumanActivityTiersAndCustomOrder() {
        let home = ws("home", name: "Home", isHome: true, isMyHome: true, lastMessageTime: iso(-9_000))
        let otherHome = ws("other-home", name: "Other Home", isHome: true, isMyHome: false, lastMessageTime: iso(-5))
        let pinnedNew = ws("pin-new", name: "Pinned New", pinnedAt: iso(-100), lastMessageTime: iso(-8_000))
        let pinnedOld = ws("pin-old", name: "Pinned Old", pinnedAt: iso(-500), lastMessageTime: iso(-10))
        let humanRecent = ws("human-recent", name: "Human Recent", lastMessageTime: iso(-1_200))
        let humanOlder = ws("human-older", name: "Human Older", lastMessageTime: iso(-10)) // automation bumped lastMessageTime
        let autoFresh = ws("auto-fresh", name: "Auto Fresh", lastMessageTime: iso(-1))
        let autoStale = ws("auto-stale", name: "Auto Stale", lastMessageTime: iso(-50))

        let sessionsByWs: [String: [SessionInfo]] = [
            home.jid: [session("h", createdAt: iso(-9_000))],
            otherHome.jid: [session("oh-auto", createdAt: iso(-5), sourceKind: "automation")],
            pinnedNew.jid: [session("pn", createdAt: iso(-8_000))],
            pinnedOld.jid: [session("po", createdAt: iso(-7_000))],
            humanRecent.jid: [session("hr", createdAt: iso(-1_200))],
            humanOlder.jid: [
                session("ho-human", createdAt: iso(-3_600)),
                session("ho-auto", createdAt: iso(-10), sourceKind: "automation"),
            ],
            autoFresh.jid: [session("af", createdAt: iso(-1), sourceKind: "automation")],
            autoStale.jid: [session("as", createdAt: iso(-50), sourceKind: "work_item")],
        ]

        let sorted = HCWorkspaceHumanActivityPolicy.sortWorkspacesByHumanActivity(
            workspaces: [autoStale, humanOlder, pinnedOld, autoFresh, otherHome, humanRecent, pinnedNew, home],
            sessionsByWorkspace: sessionsByWs
        )
        #expect(sorted.map(\.jid) == [
            home.jid,          // Tier 0: user's own home
            pinnedNew.jid,     // Tier 0: pinned (newer pinnedAt)
            pinnedOld.jid,     // Tier 0: pinned (older pinnedAt)
            humanRecent.jid,   // Tier 1: human active (-1200s)
            humanOlder.jid,    // Tier 1: human active (-3600s; ignores -10s automation)
            autoFresh.jid,     // Tier 2: automation-only (-1s secondary)
            otherHome.jid,     // Tier 2: other user's home with automation-only (-5s secondary)
            autoStale.jid,     // Tier 2: automation-only (-50s secondary)
        ])

        // Local human interaction promotes humanOlder above humanRecent immediately.
        let boosted = HCWorkspaceHumanActivityPolicy.sortWorkspacesByHumanActivity(
            workspaces: sorted,
            sessionsByWorkspace: sessionsByWs,
            localHumanInteractionMs: [humanOlder.jid: ms(-5)]
        )
        #expect(boosted.map(\.jid).prefix(5) == [
            home.jid, pinnedNew.jid, pinnedOld.jid, humanOlder.jid, humanRecent.jid
        ])

        // Saved custom drag order is strictly respected; newly added unrecorded workspaces append in human-activity order.
        let customSorted = HCWorkspaceHumanActivityPolicy.sortWorkspacesByHumanActivity(
            workspaces: [autoStale, humanOlder, autoFresh, humanRecent],
            sessionsByWorkspace: sessionsByWs,
            customOrder: [autoStale.jid, humanOlder.jid]
        )
        #expect(customSorted.map(\.jid) == [
            autoStale.jid,     // recorded in custom order #1
            humanOlder.jid,    // recorded in custom order #2
            humanRecent.jid,   // new workspace: Tier 1 before Tier 2
            autoFresh.jid,     // new workspace: Tier 2
        ])
    }

    @Test("TopN folding never lets pure automation-running workspaces steal keep-alive slots from human-operated workspaces")
    func topNFoldingProtectsHumanWorkspacesOverAutomationPipelines() {
        let selected = ws("selected")
        let pinned = ws("pinned", pinnedAt: iso(-100))
        let humanRun = ws("human-run")
        let waitingApproval = ws("waiting-approval")
        let humanIdle = ws("human-idle")
        let autoRunning = ws("auto-running", lastMessageTime: iso(-1))

        let all = [autoRunning, humanIdle, waitingApproval, humanRun, pinned, selected]
        let slice = HCWorkspaceTopNFolding.slice(
            workspaces: all,
            selectedWorkspaceJid: selected.jid,
            isHumanRunning: { $0 == humanRun.jid },       // autoRunning is NOT human-running
            hasHumanAttention: { $0 == waitingApproval.jid },
            showAll: false,
            isFiltering: false,
            topN: 5,
            humanActivityTimestampMs: { workspace in
                switch workspace.jid {
                case humanIdle.jid: return self.ms(-3_600)
                case autoRunning.jid: return 0
                default: return self.ms(-7_200)
                }
            },
            hasHumanActivity: { $0.jid != autoRunning.jid }
        )
        #expect(slice.visible.map(\.jid) == [humanIdle.jid, waitingApproval.jid, humanRun.jid, pinned.jid, selected.jid])
        #expect(!slice.visible.contains(where: { $0.jid == autoRunning.jid }))
        #expect(slice.hiddenCount == 1)
    }

    @Test("Session human-first ordering places pinned and ordinary human chats before all automated/pipeline sessions and respects local interaction")
    func sortSessionsHumanFirstPlacesAutomationBehindHumans() {
        let pinnedHuman = session("pin-h", createdAt: iso(-5_000), pinnedAt: iso(-4_000))
        let humanOlder = session("h-old", createdAt: iso(-3_600))
        let humanNewer = session("h-new", createdAt: iso(-1_200))
        let autoRun = session("auto", createdAt: iso(-5), sourceKind: "automation")
        let workItem = session("worker", createdAt: iso(-3), sourceKind: "work_item")
        let spawn = session("spawn", kind: "spawn", createdAt: iso(-2))
        let cronId = session("cron", createdAt: iso(-1), automationId: "nightly")

        let sorted = HCWorkspaceHumanActivityPolicy.sortSessionsHumanFirst(
            [cronId, spawn, workItem, autoRun, humanOlder, humanNewer, pinnedHuman]
        )
        #expect(sorted.map(\.id) == ["pin-h", "h-new", "h-old", "cron", "spawn", "worker", "auto"])

        // Local human interaction promotes humanOlder above humanNewer, while automated sessions remain trailing.
        let boosted = HCWorkspaceHumanActivityPolicy.sortSessionsHumanFirst(
            [cronId, humanOlder, humanNewer, pinnedHuman],
            localHumanInteractionMs: [
                "web:a#agent:h-old": ms(-2),
                "web:a#agent:cron": ms(-1),
            ],
            workspaceJid: "web:a"
        )
        #expect(boosted.map(\.id) == ["pin-h", "h-old", "h-new", "cron"])
    }

    @Test("Cross-workspace feed sorting and automation-only section demotion keep human conversations at the top")
    func crossWorkspaceFeedHumanFirstAndDemoteAutomationSections() {
        let wsA = ws("a", name: "Alpha")
        let wsB = ws("b", name: "Beta")
        let humanYesterday = SessionFeed.Row(
            workspace: wsA,
            session: session("h-yday", createdAt: iso(-90_000))
        )
        let humanOldBoosted = SessionFeed.Row(
            workspace: wsB,
            session: session("h-boosted", createdAt: iso(-180_000))
        )
        let autoToday = SessionFeed.Row(
            workspace: wsA,
            session: session("auto-today", createdAt: iso(-60), sourceKind: "automation")
        )
        let workerToday = SessionFeed.Row(
            workspace: wsB,
            session: session("worker-today", createdAt: iso(-30), sourceKind: "work_item")
        )

        // Without local interaction, auto/worker today rows sort after human yesterday rows,
        // and the automation-only `.today` section demotes after human `.yesterday`.
        let ordered = HCWorkspaceHumanActivityPolicy.sortFeedRowsHumanFirst(
            [workerToday, autoToday, humanYesterday, humanOldBoosted],
            promotePinned: false
        )
        #expect(ordered.map(\.session.id) == ["h-yday", "h-boosted", "worker-today", "auto-today"])

        let sections = SessionFeedGrouping.sections(
            ordered,
            now: Self.fixedNow,
            calendar: Self.utc,
            pinnedSection: false,
            demoteAutomationOnlySections: true
        )
        #expect(sections.map(\.bucket) == [.yesterday, .lastSevenDays, .automated])

        // With local human interaction on humanOldBoosted at -10s, it rises into `.today` above yesterday & `.automated`!
        let boostedKey = SessionAddress.runtimeJid(workspaceJid: wsB.jid, sessionId: "h-boosted")
        let boostedOrdered = HCWorkspaceHumanActivityPolicy.sortFeedRowsHumanFirst(
            [workerToday, autoToday, humanYesterday, humanOldBoosted],
            promotePinned: false,
            localHumanInteractionMs: [boostedKey: ms(-10)]
        )
        #expect(boostedOrdered.map(\.session.id) == ["h-boosted", "h-yday", "worker-today", "auto-today"])
        let boostedSections = SessionFeedGrouping.sections(
            boostedOrdered,
            now: Self.fixedNow,
            calendar: Self.utc,
            pinnedSection: false,
            demoteAutomationOnlySections: true
        )
        #expect(boostedSections.map(\.bucket) == [.today, .yesterday, .automated])
        #expect(boostedSections[0].entries.first?.id == humanOldBoosted.id)

        // Mixed today bucket (human + standalone worker/spawn + pinned automation) + yesterday human:
        // EVERY human conversation (today & yesterday) precedes EVERY automated/pipeline item, and
        // a pinned automation never hijacks the leading `.pinned` section.
        let pinnedAuto = SessionFeed.Row(
            workspace: wsA,
            session: session("pinned-auto", createdAt: iso(-20), pinnedAt: iso(-20), sourceKind: "automation")
        )
        let spawnToday = SessionFeed.Row(
            workspace: wsA,
            session: session("spawn-today", kind: "spawn", createdAt: iso(-15))
        )
        let humanToday = SessionFeed.Row(
            workspace: wsA,
            session: session("h-today", createdAt: iso(-300))
        )
        let mixedOrdered = HCWorkspaceHumanActivityPolicy.sortFeedRowsHumanFirst(
            [pinnedAuto, spawnToday, workerToday, humanToday, humanYesterday],
            promotePinned: true
        )
        let mixedSections = SessionFeedGrouping.sections(
            mixedOrdered,
            now: Self.fixedNow,
            calendar: Self.utc,
            pinnedSection: true,
            demoteAutomationOnlySections: true
        )
        #expect(mixedSections.map(\.bucket) == [.today, .yesterday, .automated])
        #expect(mixedSections[0].entries.map(\.id) == [humanToday.id])
        #expect(mixedSections[1].entries.map(\.id) == [humanYesterday.id])
        #expect(mixedSections[2].entries.map(\.id) == [pinnedAuto.id, spawnToday.id, workerToday.id])
    }

    @Test("HCHumanInteractionTimestamps enforces monotonic updates, bounded cap eviction, and corrupt JSON recovery")
    func humanInteractionTimestampsBoundedAndRecoverable() throws {
        var map = HCHumanInteractionTimestamps()
        let r1 = map.record(workspaceJid: "web:1", sessionRuntimeKey: "web:1#agent:s1", timestampMs: 1_000, maxEntries: 3)
        #expect(r1)
        // Stale or equal timestamp is a no-op.
        let rStale = map.record(workspaceJid: "web:1", sessionRuntimeKey: "web:1#agent:s1", timestampMs: 900, maxEntries: 3)
        let rEqual = map.record(workspaceJid: "web:1", sessionRuntimeKey: "web:1#agent:s1", timestampMs: 1_000, maxEntries: 3)
        #expect(!rStale)
        #expect(!rEqual)
        let r2 = map.record(workspaceJid: "web:2", sessionRuntimeKey: "web:2#agent:s2", timestampMs: 2_000, maxEntries: 3)
        let r3 = map.record(workspaceJid: "web:3", sessionRuntimeKey: "web:3#agent:s3", timestampMs: 3_000, maxEntries: 3)
        let r4 = map.record(workspaceJid: "web:4", sessionRuntimeKey: "web:4#agent:s4", timestampMs: 4_000, maxEntries: 3)
        #expect(r2 && r3 && r4)

        #expect(map.workspaces.count == 3)
        #expect(map.workspaces["web:1"] == nil)
        #expect(map.workspaces["web:4"] == 4_000)
        #expect(map.sessions.count == 3)
        #expect(map.sessions["web:1#agent:s1"] == nil)

        let data = try #require(map.encoded())
        let decoded = try #require(HCHumanInteractionTimestamps.decode(from: data, maxEntries: 3))
        #expect(decoded == map)
        #expect(HCHumanInteractionTimestamps.decode(from: Data("not-json".utf8)) == nil)
    }
}
