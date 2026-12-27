import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workspace list and creation contracts")
struct WorkspaceGroupDecodingTests {
    @Test("GET and POST accept both key styles and preserve protection flags", arguments: ["camel", "snake", "malformed"])
    func groupMetadata(fixture: String) async throws {
        let group: String
        switch fixture {
        case "camel":
            group = """
                {"name":"Team","folder":"repo","addedAt":"added","interactionMode":"assistant",
                 "conversationNavMode":"vertical_threads","conversationSource":"native_thread","workMode":"multi",
                 "kind":"web","isHome":true,"isMyHome":true,"executionMode":"host","agentProfileId":"a",
                 "agentProfileName":"Agent","agentProfileAvatarEmoji":"🎯","pinnedAt":"pin","lastMessageTime":"last",
                 "readOnly":true,"customCwd":"/repo","canModify":false}
                """
        case "snake":
            group = """
                {"name":"Team","folder":"repo","added_at":"added","interaction_mode":"assistant",
                 "conversation_nav_mode":"vertical_threads","conversation_source":"native_thread","work_mode":"multi",
                 "kind":"web","is_home":true,"is_my_home":true,"execution_mode":"host","agent_profile_id":"a",
                 "agent_profile_name":"Agent","agent_profile_avatar_emoji":"🎯","pinned_at":"pin","last_message_time":"last",
                 "read_only":true,"custom_cwd":"/repo","can_modify":false}
                """
        default:
            group = """
                {"name":"Team","folder":"repo","added_at":42,"kind":[],"pinnedAt":false,"work_mode":{},
                 "read_only":"bad","readOnly":true,"is_home":true,"isMyHome":false,"custom_cwd":17,
                 "agentProfileName":{},"conversation_source":3,"canModify":"maybe"}
                """
        }

        let transport = StubHTTPTransport { request in
            #expect(request.url?.path == "/api/groups")
            let body: String
            switch request.httpMethod {
            case "GET":
                body = #"{"groups":{"web:team":\#(group),"invalid":{"folder":"missing-name"},"bad":{"name":"no-folder"}}}"#
            case "POST":
                body = #"{"success":true,"jid":"web:team","group":\#(group)}"#
            default:
                throw URLError(.unsupportedURL)
            }
            return StubHTTPTransport.response(for: request, body: body)
        }

        let url = try #require(URL(string: "https://\(fixture).example"))
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: transport)
        let listed = try await client.fetchWorkspaces()
        #expect(listed.count == 1)
        let workspace = try #require(listed.first)
        let created = try await client.createWorkspace(name: "Team")
        #expect(workspace == created)
        #expect(workspace.jid == "web:team")
        #expect(workspace.name == "Team")
        #expect(workspace.folder == "repo")
        #expect(workspace.readOnly == true)
        #expect(workspace.isHome == true)
        if fixture == "malformed" {
            #expect(workspace.isMyHome == false)
            #expect(workspace.addedAt == nil)
            #expect(workspace.kind == nil)
            #expect(workspace.workMode == nil)
            #expect(workspace.pinnedAt == nil)
            #expect(workspace.agentProfileName == nil)
            #expect(workspace.canModify == nil)
            #expect(workspace.customCwd == nil)
            #expect(workspace.conversationSource == nil)
        } else {
            #expect(workspace == WorkspaceGroup(
                jid: "web:team", name: "Team", folder: "repo", addedAt: "added", interactionMode: "assistant",
                workMode: "multi", kind: "web", isHome: true, isMyHome: true, executionMode: "host",
                agentProfileId: "a", agentProfileName: "Agent", agentProfileAvatarEmoji: "🎯",
                pinnedAt: "pin", lastMessageTime: "last", readOnly: true, customCwd: "/repo", canModify: false,
                conversationNavMode: "vertical_threads", conversationSource: "native_thread"
            ))
        }
    }
}
