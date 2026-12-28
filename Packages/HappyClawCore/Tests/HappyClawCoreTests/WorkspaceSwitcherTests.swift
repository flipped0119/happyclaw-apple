import Testing
import HappyClawKit
import HappyClawCore

struct WorkspaceSwitcherTests {
    @Test func priorityAndGroupMembership() {
        let home = WorkspaceGroup(jid: "home", name: "Home", folder: "", isHome: true, agentProfileAvatarEmoji: " 🏠 ")
        let sibling = WorkspaceGroup(jid: "code", name: "Code", folder: "", agentProfileAvatarEmoji: "🏠", customCwd: "/src")
        let solo = WorkspaceGroup(jid: "solo", name: "Solo", folder: "", agentProfileId: "bot", agentProfileAvatarEmoji: "🧠")
        let avatars = HCWorkspaceIconResolver.avatarJids(in: [home, sibling, solo])
        #expect(avatars == ["home", "solo"])
        func resolve(_ ws: WorkspaceGroup, _ local: String? = nil) -> HCWorkspaceResolvedIcon {
            HCWorkspaceIconResolver.resolve(ws, customIcon: local, showsAgentAvatar: avatars.contains(ws.jid))
        }
        #expect(resolve(home.withIconEmoji(" 🚀 "), "💻") == .emoji("🚀"))
        // Legacy server without icon_emoji field falls back to local custom icon.
        #expect(resolve(home, " 💻 ") == .emoji("💻"))
        // Explicit server clear (iconEmojiKnown == true, iconEmoji == nil) does not resurrect legacy local icon.
        #expect(resolve(home.withIconEmoji(" "), " 💻 ") == .emoji("🏠"))
        #expect(resolve(home, " ") == .emoji("🏠"))
        #expect(resolve(solo) == .emoji("🧠"))
        #expect(resolve(sibling) == .automatic(.code))
        #expect(resolve(WorkspaceGroup(jid: "m", name: "", folder: "", workMode: "multi")) == .automatic(.multi))
        #expect(resolve(WorkspaceGroup(jid: "t", name: "", folder: "", conversationSource: "native_thread")) == .automatic(.topic))
        #expect(resolve(WorkspaceGroup(jid: "f", name: "", folder: "")) == .automatic(.folder))
    }

    @Test func crossWorkspaceSignals() {
        let ws = WorkspaceGroup(jid: "w", name: "W", folder: "")
        for candidate in [
            HCWorkspaceAttentionCandidate(workspace: ws, waitingCount: 1),
            HCWorkspaceAttentionCandidate(workspace: ws, unreadCount: 1),
            HCWorkspaceAttentionCandidate(workspace: ws, isRunning: true)
        ] {
            for scope in [SessionFeed.Scope.all, .workspace("w"), .workspace("other")] {
                let dot = HCWorkspaceAttentionProjection.hasOtherWorkspaceAttention(scope: scope, candidates: [candidate])
                #expect(dot == (scope == .workspace("other")))
            }
        }
        #expect(!HCWorkspaceAttentionProjection.hasOtherWorkspaceAttention(
            scope: .workspace("other"), candidates: [HCWorkspaceAttentionCandidate(workspace: ws)]
        ))
    }

    @Test func searchIncludesArchivedAndBypassesAttention() {
        let candidates = (0..<9).map { i in
            HCWorkspaceAttentionCandidate(
                workspace: WorkspaceGroup(jid: "w\(i)", name: "Project \(i)", folder: "folder\(i)",
                                          agentProfileId: i < 7 ? "one" : "two"),
                agentName: i < 7 ? "Atlas" : "Beta", waitingCount: i == 8 ? 1 : 0,
                isRunning: i < 6, isArchived: i == 8
            )
        }
        let normal = HCWorkspaceScopeSwitcherProjection(candidates: candidates + candidates, query: " ")
        #expect(normal.groups.map(\.id) == ["one", "two"])
        #expect(normal.groups.map { $0.workspaces.count } == [7, 1])
        #expect(normal.attention.items.count == 5)
        #expect(normal.attention.items.first?.id == "w8")
        #expect(normal.archived.map(\.jid) == ["w8"])
        for term in [" beta ", "FOLDER8", "Project 8"] {
            let search = HCWorkspaceScopeSwitcherProjection(candidates: candidates, query: term)
            #expect(search.isSearching && search.attention.isEmpty)
            #expect(search.archived.map(\.jid) == ["w8"])
            #expect(search.groups.flatMap(\.workspaces).map(\.jid) == (term == " beta " ? ["w7"] : []))
        }
    }
}
