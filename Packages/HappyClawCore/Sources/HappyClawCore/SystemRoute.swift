import Foundation

public enum HCSystemTab: String, Equatable, Sendable, CaseIterable {
    case chat
    case agents
    case automations
    case platform
    case inbox
    case settings
}

/// URLs carry navigation/draft content only. Opening an untrusted URL never sends a message.
///
/// Supported `happyclaw://` routes (iOS Shortcuts, Raycast, browser bookmarks, Feishu/IM deep links):
/// - `happyclaw://pending` — open pending approval/action inbox
/// - `happyclaw://new?workspace=<jid|name>&prompt=<text>&newSession=true|false` — prepare task draft in a workspace
/// - `happyclaw://ask?prompt=<text>&workspace=<optional>&newSession=false|true` — prepare draft (defaults to Home/active workspace)
/// - `happyclaw://voice-ask?workspace=<optional>` (alias `happyclaw://voiceask`) — navigate to chat (auto-voice gated by `HCSystemRouteTrigger`)
/// - `happyclaw://session?workspace=<jid|name>&id=<sessionId>` (alias `happyclaw://chat?workspace=...&session=...`)
/// - `happyclaw://files?workspace=<optional>&path=<optional>` — open workspace files & working directory workbench
/// - `happyclaw://tab/<chat|agents|automations|platform|inbox|settings>` (or `?name=...`) — switch top-level destination
public enum HCSystemRoute: Equatable, Sendable {
    case newTask(workspace: String, prompt: String, newSession: Bool)
    case ask(prompt: String, workspace: String?, newSession: Bool)
    case voiceAsk(workspace: String?)
    case session(workspace: String, id: String)
    case files(workspace: String?, path: String)
    case tab(HCSystemTab)
    case pending
    case workItem(id: String)

    public static func normalizedFilesSubpath(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
    }

    public static func parse(_ url: URL) -> Self? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "happyclaw", c.user == nil, c.password == nil else { return nil }
        let items = c.queryItems ?? []
        guard Set(items.map(\.name)).count == items.count else { return nil }
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        func optionalValue(_ name: String) -> String? {
            let v = value(name).trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? nil : v
        }
        switch c.host?.lowercased() {
        case "pending":
            return .pending
        case "work-item", "workitem":
            let id = value("id").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.count <= 256 else { return nil }
            return .workItem(id: id)
        case "new":
            guard !value("workspace").isEmpty, value("prompt").count <= 32_000 else { return nil }
            return .newTask(workspace: value("workspace"), prompt: value("prompt"), newSession: value("newSession") != "false")
        case "ask":
            let prompt = value("prompt")
            guard prompt.count <= 32_000 else { return nil }
            return .ask(prompt: prompt, workspace: optionalValue("workspace"), newSession: value("newSession") == "true")
        case "voice-ask", "voiceask":
            let workspace = optionalValue("workspace")
            if let workspace, workspace.count > 256 { return nil }
            return .voiceAsk(workspace: workspace)
        case "session", "chat":
            let ws = value("workspace")
            let sid = value("id").isEmpty ? value("session") : value("id")
            if ws.isEmpty && sid.isEmpty && c.host?.lowercased() == "chat" {
                return .tab(.chat)
            }
            guard !ws.isEmpty, !sid.isEmpty else { return nil }
            return .session(workspace: ws, id: sid)
        case "files":
            let path = value("path").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.contains(".."), path.count <= 512 else { return nil }
            return .files(workspace: optionalValue("workspace"), path: normalizedFilesSubpath(path))
        case "tab":
            let pathTab = c.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            let rawTab = pathTab.isEmpty ? value("name").lowercased() : pathTab
            guard let target = HCSystemTab(rawValue: rawTab) else { return nil }
            return .tab(target)
        default:
            return nil
        }
    }

    public var url: URL {
        var c = URLComponents(); c.scheme = "happyclaw"
        switch self {
        case let .newTask(workspace, prompt, newSession):
            c.host = "new"
            c.queryItems = [.init(name: "workspace", value: workspace), .init(name: "prompt", value: prompt), .init(name: "newSession", value: String(newSession))]
        case let .ask(prompt, workspace, newSession):
            c.host = "ask"
            var q = [URLQueryItem(name: "prompt", value: prompt), URLQueryItem(name: "newSession", value: String(newSession))]
            if let workspace, !workspace.isEmpty { q.insert(URLQueryItem(name: "workspace", value: workspace), at: 0) }
            c.queryItems = q
        case let .voiceAsk(workspace):
            c.host = "voice-ask"
            if let workspace, !workspace.isEmpty {
                c.queryItems = [.init(name: "workspace", value: workspace)]
            }
        case let .session(workspace, id):
            c.host = "session"; c.queryItems = [.init(name: "workspace", value: workspace), .init(name: "id", value: id)]
        case let .files(workspace, path):
            c.host = "files"
            var q: [URLQueryItem] = []
            if let workspace, !workspace.isEmpty { q.append(.init(name: "workspace", value: workspace)) }
            if !path.isEmpty { q.append(.init(name: "path", value: path)) }
            c.queryItems = q.isEmpty ? nil : q
        case let .tab(target):
            c.host = "tab"; c.path = "/\(target.rawValue)"
        case .pending:
            c.host = "pending"
        case let .workItem(id):
            c.host = "work-item"
            c.queryItems = [.init(name: "id", value: id)]
        }
        return c.url!
    }
}

public enum HCKeyboardSelection {
    public static func move(_ index: Int, by offset: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return (min(max(index, 0), count - 1) + offset % count + count) % count
    }
}
