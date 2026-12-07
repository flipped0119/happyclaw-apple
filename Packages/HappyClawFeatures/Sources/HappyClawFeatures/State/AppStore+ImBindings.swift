import Foundation
import HappyClawKit

public enum HCImBindingTarget: Identifiable, Equatable, Sendable {
    case session(workspaceJid: String, sessionId: String, sessionName: String)
    case workspace(workspaceJid: String, workspaceName: String)

    public var id: String {
        switch self {
        case let .session(workspaceJid, sessionId, _):
            return "session:\(workspaceJid)#\(sessionId)"
        case let .workspace(workspaceJid, _):
            return "workspace:\(workspaceJid)"
        }
    }

    public var workspaceJid: String {
        switch self {
        case let .session(workspaceJid, _, _), let .workspace(workspaceJid, _):
            return workspaceJid
        }
    }
}
