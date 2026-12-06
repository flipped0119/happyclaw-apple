import Foundation

/// URLs carry navigation/draft content only. Opening an untrusted URL never sends a message.
public enum HCSystemRoute: Equatable, Sendable {
    case newTask(workspace: String, prompt: String, newSession: Bool)
    case session(workspace: String, id: String)
    case pending

    public static func parse(_ url: URL) -> Self? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "happyclaw", c.user == nil, c.password == nil else { return nil }
        let items = c.queryItems ?? []
        guard Set(items.map(\.name)).count == items.count else { return nil }
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        switch c.host?.lowercased() {
        case "pending": return .pending
        case "new":
            guard !value("workspace").isEmpty, value("prompt").count <= 32_000 else { return nil }
            return .newTask(workspace: value("workspace"), prompt: value("prompt"), newSession: value("newSession") != "false")
        case "session":
            guard !value("workspace").isEmpty, !value("id").isEmpty else { return nil }
            return .session(workspace: value("workspace"), id: value("id"))
        default: return nil
        }
    }

    public var url: URL {
        var c = URLComponents(); c.scheme = "happyclaw"
        switch self {
        case let .newTask(workspace, prompt, newSession):
            c.host = "new"
            c.queryItems = [.init(name: "workspace", value: workspace), .init(name: "prompt", value: prompt), .init(name: "newSession", value: String(newSession))]
        case let .session(workspace, id):
            c.host = "session"; c.queryItems = [.init(name: "workspace", value: workspace), .init(name: "id", value: id)]
        case .pending: c.host = "pending"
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
