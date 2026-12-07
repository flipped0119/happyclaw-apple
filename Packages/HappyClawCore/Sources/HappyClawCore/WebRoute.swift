import Foundation

/// A page on the HappyClaw Web app that the native app hands off to.
///
/// Editors, settings and admin pages live only on the Web (RFC-0001 §9). The app keeps
/// an entry point and opens the matching Web route on the server the user is signed in to.
public struct HCWebRoute: Sendable, Equatable {
    /// Percent-encoded route path on the Web app, starting with `/`.
    public let path: String
    public let queryItems: [URLQueryItem]
    /// True when the Web app has no deep link for the exact page and this route only
    /// lands on the nearest page (the user finishes the navigation there).
    public let isApproximate: Bool

    public init(path: String, queryItems: [URLQueryItem] = [], isApproximate: Bool = false) {
        self.path = path.hasPrefix("/") ? path : "/" + path
        self.queryItems = queryItems
        self.isApproximate = isApproximate
    }

    /// Full URL on the given server, keeping any base path the server is mounted under.
    /// Returns nil when the server URL is empty or not http(s).
    public func url(serverURLString: String) -> URL? {
        let trimmed = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else { return nil }
        var basePath = components.percentEncodedPath
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.percentEncodedPath = basePath + path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        components.fragment = nil
        return components.url
    }
}

public extension HCWebRoute {
    static let home = HCWebRoute(path: "/chat")
    static let skills = HCWebRoute(path: "/capabilities/skills")
    static let mcpServers = HCWebRoute(path: "/capabilities/mcp")
    static let plugins = HCWebRoute(path: "/capabilities/plugins")
    static let channelAccounts = HCWebRoute(path: "/settings", queryItems: [URLQueryItem(name: "tab", value: "my-channels")])
    /// IM bindings and team mode share one settings view on the Web.
    static let imBindings = HCWebRoute(path: "/settings", queryItems: [
        URLQueryItem(name: "tab", value: "my-channels"),
        URLQueryItem(name: "view", value: "bindings"),
    ])
    static let usage = HCWebRoute(path: "/usage")
    static let billing = HCWebRoute(path: "/billing")
    static let monitor = HCWebRoute(path: "/monitor")
    static let accountSecurity = HCWebRoute(path: "/settings", queryItems: [URLQueryItem(name: "tab", value: "security")])
    static let profile = HCWebRoute(path: "/settings", queryItems: [URLQueryItem(name: "tab", value: "profile")])
    static let newAgent = HCWebRoute(path: "/agent-profiles", queryItems: [URLQueryItem(name: "create", value: "1")])
    static let automations = HCWebRoute(path: "/automations")
    /// The Web app creates workspaces from a dialog on the chat page, which has no deep link.
    static let newWorkspace = HCWebRoute(path: "/chat", isApproximate: true)

    static func agent(id: String) -> HCWebRoute {
        HCWebRoute(path: "/agent-profiles", queryItems: [URLQueryItem(name: "agent", value: id)])
    }

    static func automation(id: String) -> HCWebRoute {
        HCWebRoute(path: "/automations/" + pathSegment(id))
    }

    static func memory(workspaceJid: String, itemId: String? = nil) -> HCWebRoute {
        var items = [URLQueryItem(name: "workspace", value: workspaceJid)]
        if let itemId { items.append(URLQueryItem(name: "item", value: itemId)) }
        return HCWebRoute(path: "/memory", queryItems: items)
    }

    /// Workspace settings (directory, environment, agent binding, topic groups) open from a
    /// dialog on the workspace's chat page, which has no deep link.
    static func workspaceSettings(folder: String) -> HCWebRoute {
        HCWebRoute(path: "/chat/" + pathSegment(folder), isApproximate: true)
    }

    private static func pathSegment(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? raw
    }
}
