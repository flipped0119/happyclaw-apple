import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("Workspace sidebar policies")
struct WorkspaceSidebarPolicyTests {
    private typealias Folding = HCWorkspaceTopNFolding
    private typealias Filter = HCWorkspaceSidebarFilterPolicy
    private typealias Candidate = HCWorkspaceAttentionCandidate

    private func ws(_ id: String, agent: String? = nil, name: String? = nil) -> WorkspaceGroup {
        WorkspaceGroup(jid: id, name: "Name \(id)", folder: "Path \(id)", agentProfileId: agent, agentProfileName: name)
    }

    @Test func icons() throws {
        func icon(_ mode: String? = nil, cwd: String? = nil, nav: String? = nil, source: String? = nil) -> HCWorkspaceAutoIconKind {
            .classify(WorkspaceGroup(jid: "a", name: "", folder: "", workMode: mode, customCwd: cwd,
                                     conversationNavMode: nav, conversationSource: source))
        }
        #expect(icon("multi", cwd: "/src", source: "native_thread") == .multi)
        #expect(icon(cwd: " /src ", nav: "vertical_threads") == .code)
        #expect(icon(cwd: " \n", nav: "vertical_threads") == .topic)
        #expect(icon(source: "native_thread") == .topic)
        #expect(icon(source: "feishu_thread") == .topic)
        #expect(icon(cwd: "\t", source: "other") == .folder)
        #expect(icon() == .folder)
        #expect(HCWorkspaceAutoIconKind.allCases.map(\.symbolName) == [
            "square.stack.3d.up", "chevron.left.forwardslash.chevron.right", "bubble.left.and.text.bubble.right", "folder"
        ])
        let json = #"{"jid":"a","name":"a","folder":"a","conversation_nav_mode":"vertical_threads","conversation_source":"native_thread"}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let pinned = try decoder.decode(WorkspaceGroup.self, from: Data(json.utf8)).withPinnedAt("now")
        #expect(pinned.conversationNavMode == "vertical_threads")
        #expect(pinned.conversationSource == "native_thread")
        let legacy = try decoder.decode(WorkspaceGroup.self, from: Data(#"{"jid":"a","name":"","folder":""}"#.utf8))
        #expect(legacy.conversationSource == nil && legacy.conversationNavMode == nil)
    }

    @Test func attentionOrdering() {
        let candidates = [
            Candidate(workspace: ws("z"), isRunning: true, lastActivityMs: 999),
            Candidate(workspace: ws("idle"), waitingCount: -1, unreadCount: -2),
            Candidate(workspace: ws("u"), unreadCount: 1, isRunning: true, lastActivityMs: 900),
            Candidate(workspace: ws("b"), waitingCount: 1, lastActivityMs: 1),
            Candidate(workspace: ws("a"), waitingCount: 1, isArchived: true, lastActivityMs: 1),
            Candidate(workspace: ws("c"), waitingCount: 1, unreadCount: 2, isRunning: true, lastActivityMs: 2),
            Candidate(workspace: ws("v"), unreadCount: 3)
        ]
        let result = HCWorkspaceAttentionProjection.project(candidates)
        #expect(result.totalCount == 6)
        #expect(result.items.map(\.id) == ["c", "a", "b", "u", "v"])
        let all = HCWorkspaceAttentionProjection.project(candidates, maxItems: 9)
        #expect(all.items.compactMap { $0.primarySignal?.label } == ["待处理", "待处理", "待处理", "未读", "未读", "运行中"])
        let empty = HCWorkspaceAttentionProjection.project([Candidate(workspace: ws("idle"))])
        #expect(empty.isEmpty && empty.totalCount == 0)
        #expect(HCWorkspaceAttentionProjection.project([]).isEmpty)
        let zero = HCWorkspaceAttentionProjection.project(candidates, maxItems: -1)
        #expect(zero.isEmpty && zero.totalCount == 6)
    }

    @Test func priorityNeverFoldsAndShowAllCanCollapse() {
        let rows = [ws("0"), ws("1").withPinnedAt("now"), ws("2"), ws("3"), ws("4"), ws("5"), ws("6")]
        func slice(_ limit: Int, all: Bool = false, filtering: Bool = false) -> HCWorkspaceTopNSlice {
            Folding.slice(workspaces: rows, selectedWorkspaceJid: "6", isRunning: { $0 == "4" },
                          hasUnreadOrAttention: { $0 == "2" }, showAll: all, isFiltering: filtering,
                          topN: limit, activityTimestampMs: { Int64($0.jid) ?? 0 })
        }
        #expect(Folding.defaultTopN == 5)
        #expect(slice(5).visible.map(\.jid) == ["1", "2", "4", "5", "6"])
        #expect(slice(5).hiddenCount == 2 && slice(5).collapsibleCount == 2)
        #expect(slice(2).visible.map(\.jid) == ["1", "2", "4", "6"])
        #expect(slice(-1).hiddenCount == 3)
        let expanded = slice(5, all: true)
        #expect(expanded.visible == rows && expanded.hiddenCount == 0 && expanded.collapsibleCount == 2)
        for result in [slice(7), slice(8), slice(1, filtering: true)] {
            #expect(result.visible == rows && result.hiddenCount == 0 && result.collapsibleCount == 0)
        }
    }

    @Test func activityDatesAndStableBackfill() {
        let older = WorkspaceGroup(jid: "b", name: "", folder: "", addedAt: "1970-01-01T00:00:01Z", lastMessageTime: "invalid")
        let recent = WorkspaceGroup(jid: "c", name: "", folder: "", lastMessageTime: "1970-01-01T00:00:02.123Z")
        #expect(Folding.defaultActivityMs(older) == 1000)
        #expect(Folding.defaultActivityMs(recent) == 2123)
        #expect(Folding.defaultActivityMs(ws("nil")) == 0)
        let slice = Folding.slice(workspaces: [ws("z"), ws("a"), older, recent], selectedWorkspaceJid: nil,
                                  isRunning: { _ in false }, hasUnreadOrAttention: { _ in false },
                                  showAll: false, isFiltering: false, topN: 3)
        #expect(slice.visible.map(\.jid) == ["z", "b", "c"])
        let all = Folding.slice(workspaces: [older, recent], selectedWorkspaceJid: nil, isRunning: { _ in true },
                                hasUnreadOrAttention: { _ in false }, showAll: true, isFiltering: false, topN: 0)
        #expect(all.collapsibleCount == 0 && all.visible.count == 2)
    }

    @Test func grouping() {
        let rows = [ws("1", agent: "b"), ws("2", agent: "a"), ws("3"), ws("4", agent: "b", name: "B"), ws("5")]
        let groups = Folding.groupByAgent(rows)
        #expect(groups.map(\.id) == ["__primary__", "b", "a"])
        #expect(groups.map(\.isPrimary) == [true, false, false])
        #expect(groups.map(\.title) == ["主智能体", "B", "a"])
        #expect(groups.flatMap(\.workspaces).map(\.jid) == ["3", "5", "1", "4", "2"])
        #expect(Folding.groupByAgent([]).isEmpty)
    }

    @Test func archiveProtectsHomeAndReadOnly() {
        let protected = [
            WorkspaceGroup(jid: "h", name: "", folder: "", isHome: true),
            WorkspaceGroup(jid: "m", name: "", folder: "", isMyHome: true),
            WorkspaceGroup(jid: "r", name: "", folder: "", readOnly: true)
        ]
        let rows = protected + [ws("a"), ws("b"), ws("c")]
        let archived = Set(["h", "m", "r", "a", "c", "stale"])
        let results = HCWorkspaceArchivePartition.partition(workspaces: rows, archivedJids: archived, isSearching: true) {
            $0.jid != "a"
        }
        #expect(results.active == protected + [ws("b")])
        #expect(results.archived == [ws("a"), ws("c")])
        #expect(results.matchingArchived == [ws("c")])
        let idle = HCWorkspaceArchivePartition.partition(workspaces: rows, archivedJids: archived, isSearching: false)
        #expect(idle.matchingArchived.isEmpty)
        #expect(idle.archived == results.archived)
    }

    @Test func progressiveFilters() {
        func bar(_ count: Int = 5, attention: Bool = false, mode: HCWorkspaceSidebarFilterMode = .all,
                 query: String = " \n", manual: Bool = false) -> Bool {
            Filter.shouldShowFilterBar(totalWorkspaces: count, hasAttention: attention, mode: mode, query: query, manualOpen: manual)
        }
        #expect(!bar())
        #expect(bar(6))
        #expect(bar(attention: true))
        #expect(bar(mode: .active))
        #expect(bar(query: "x"))
        #expect(bar(manual: true))
        #expect(HCWorkspaceSidebarFilterMode.allCases.map(\.label) == ["全部", "进行中·未读"])
        func matches(_ query: String, mode: HCWorkspaceSidebarFilterMode = .all, running: Bool = false,
                     attention: Bool = false, session: Bool = false) -> Bool {
            Filter.matches(workspace: ws("a", name: "Profile"), agentName: "Agent", mode: mode, query: query,
                           isRunning: running, hasUnreadOrAttention: attention, sessionMatchesQuery: session)
        }
        for query in ["  NAME ", "\npath", "AGENT", "proFiLe", "  "] { #expect(matches(query)) }
        #expect(!matches("missing"))
        #expect(matches("missing", session: true))
        #expect(!matches("name", mode: .active, session: true))
        #expect(matches("name", mode: .active, running: true))
        #expect(matches("", mode: .active, attention: true))
        #expect(!matches("missing", mode: .active, running: true))
    }
}
