import HappyClawCore
import HappyClawKit
import Testing

@Suite("Background task sidebar and agent status merge")
struct HCWorkItemSidebarGroupPolicyTests {
    private typealias Policy = HCWorkItemSidebarGroupPolicy
    private typealias Merge = HCAgentStatusSessionMergePolicy

    private func session(_ id: String, _ source: String? = nil, automation: String? = nil) -> SessionInfo {
        SessionInfo(id: id, name: id, createdAt: "created", sourceKind: source, automationId: automation)
    }

    @Test func orderingAndExclusions() {
        let chat = session("chat")
        let pinned = session("pin", "work_item").withPinnedAt("today")
        let router = session("router", "team_router")
        let job = session("job", "work_item", automation: "auto")
        let auto = session("auto", "automation")
        let spawn = SessionInfo(id: "spawn", name: "spawn", kind: "spawn", createdAt: "created")
        let first = session("first", "work_item")
        let last = session("last", "work_item", automation: "")
        let items = Policy.listItems(
            from: [pinned, session("child", "work_item"), first, chat, router, job, last, auto, spawn],
            excludingFoldedIds: ["child"]
        )
        let group = HCWorkItemSidebarGroup(sessions: [first, job, last, auto, spawn])
        // FLP-505: Ordinary/pinned user conversations always precede the trailing background-task group.
        #expect(items == [.session(pinned), .session(chat), .session(router), .workItems(group)])
        #expect(items.map(\.id) == ["session::pin", "session::chat", "session::router", "work_items"])
        #expect(group.count == 5)
        #expect(group.contains(sessionId: "last"))
        #expect(group.contains(sessionId: "auto"))
        #expect(group.contains(sessionId: "spawn"))
        #expect(!group.contains(sessionId: "child"))
        #expect(Policy.listItems(from: [first], excludingFoldedIds: ["first"]).isEmpty)
    }

    @Test func quota() {
        let chats = (1...8).map { session(String($0)) }
        let workers = [session("w1", "work_item"), session("w2", "work_item")]
        func visible(_ sessions: [SessionInfo], _ limit: Int) -> [String] {
            Policy.visibleItems(Policy.listItems(from: sessions), conversationLimit: limit).map(\.id)
        }
        #expect(visible(workers, 0).isEmpty)
        #expect(visible(workers, 5) == ["work_items"])
        // FLP-505: conversationLimit goes strictly to ordinary conversations; background tasks trail after.
        #expect(visible(workers + chats, 5) == visible(chats, 5) + ["work_items"])
        #expect(visible(chats + workers, 8) == visible(chats, 8) + ["work_items"])
        #expect(visible(chats + workers, 9) == visible(chats, 8) + ["work_items"])
        let middle = Array(chats.prefix(5)) + workers + Array(chats.suffix(3))
        #expect(visible(middle, 5) == visible(chats, 5) + ["work_items"])
        #expect(visible(middle, 8).count == 9)
    }

    private var group: HCWorkItemSidebarGroup {
        .init(sessions: (1...40).map { session(String($0), "work_item") })
    }

    private func state(
        active: String? = nil, searching: Bool = false, runningOnly: Bool = false,
        expanded: Bool? = nil, limit: Int = 10
    ) -> HCWorkItemSidebarGroupDisplayState {
        Policy.displayState(
            for: group, activeSessionId: active, isSearching: searching,
            runningOnly: runningOnly, userExpanded: expanded, visibleLimit: limit
        )
    }

    @Test func expansion() {
        #expect(!state().isExpanded)
        #expect(state().visibleSessions.isEmpty)
        let search = state(searching: true, expanded: false)
        #expect(search.isForceExpanded && search.isExpanded)
        #expect(search.visibleSessions.count == 40)
        let running = state(runningOnly: true, expanded: false)
        #expect(running.isForceExpanded && running.isExpanded)
        #expect(running.visibleSessions.count == 10)
        let collapsed = state(active: "15", expanded: false)
        #expect(collapsed.containsActive && !collapsed.isExpanded)
        let within = Policy.expansionAfterSelectionChange(
            userExpanded: false, previouslyActive: true, containsActive: true
        )
        #expect(within == false)
        let outside = Policy.expansionAfterSelectionChange(
            userExpanded: within, previouslyActive: true, containsActive: false
        )
        #expect(outside == false)
        let reopened = Policy.expansionAfterSelectionChange(
            userExpanded: outside, previouslyActive: false, containsActive: true
        )
        #expect(reopened == nil)
        let reentered = state(active: "15", expanded: reopened)
        #expect(reentered.isExpanded && !reentered.isForceExpanded)
        #expect(reentered.visibleSessions.last?.id == "15")
        #expect(reentered.hiddenCount == 25)
        #expect(reentered.nextVisibleLimit == 35)
    }

    @Test func pagingAndRunningLabels() {
        let first = Policy.displayState(
            for: group, activeSessionId: nil, isSearching: false, runningOnly: false, userExpanded: true
        )
        #expect(first.visibleSessions.count == 10)
        #expect(first.hiddenCount == 30)
        #expect(first.runningLabel == nil)
        let second = state(expanded: true, limit: first.nextVisibleLimit)
        #expect(second.visibleSessions.count == 30)
        #expect(state(expanded: true, limit: second.nextVisibleLimit).hiddenCount == 0)
        #expect(state(expanded: true, limit: 0).visibleSessions.count == 1)
        let one = Policy.displayState(
            for: .init(sessions: [session("a", "work_item").withStatus("running")]),
            activeSessionId: nil, isSearching: false, runningOnly: false, userExpanded: nil
        )
        #expect(one.runningCount == 1)
        #expect(one.runningLabel == "后台任务运行中")
        let two = Policy.displayState(
            for: group, activeSessionId: nil, isSearching: false, runningOnly: false, userExpanded: nil,
            isRunning: { ["39", "40"].contains($0.id) }
        )
        #expect(two.runningCount == 2)
        #expect(two.runningLabel == "2 个后台任务运行中")
    }

    @Test func agentStatus() {
        let original = SessionInfo(
            id: "a", name: "A", kind: "spawn", createdAt: "created", lastActiveAt: "active",
            pinnedAt: "pin", lastMessagePreview: "preview", automationId: "job",
            linkedImGroups: [.init(jid: "im", name: "Group")]
        )
        let other = session("b")
        func apply(_ patch: OptionalPatchValue<String>, _ rows: [SessionInfo], removed: Bool = false) -> [SessionInfo] {
            Merge.applyAgentStatus(
                .init(workspaceJid: "ws", agentId: "a", status: "running",
                      resultSummary: removed ? "__removed__" : nil, sourceKindPatch: patch),
                to: rows, fallbackTimestamp: "fallback"
            )
        }
        #expect(apply(.set("work_item"), []).first?.createdAt == "fallback")
        let live = apply(.set("work_item"), [other, original])
        let updated = original.withStatus("running").withSourceKind("work_item")
        #expect(live == [other, updated])
        #expect(apply(.unchanged, live) == live)
        #expect(apply(.clear, live) == [other, original.withStatus("running")])
        #expect(apply(.unchanged, live, removed: true) == [other])
        let incoming = session("a")
        #expect(incoming.preservingSourceKind(from: updated).sourceKind == "work_item")
        let refreshed = Merge.mergeLoadedSessions([incoming], preservingFrom: [original] + live)
        #expect(refreshed == [incoming.withSourceKind("work_item")])
        let changed = incoming.withSourceKind("team_router")
        #expect(Merge.mergeLoadedSessions([changed], preservingFrom: refreshed) == [changed])
    }
}
