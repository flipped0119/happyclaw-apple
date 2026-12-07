import Foundation


public struct MemoryVersionPage: Decodable, Sendable {
    public let versions: [WorkspaceMemoryItem]
    public let nextCursor: String?
    public init(versions: [WorkspaceMemoryItem], nextCursor: String? = nil) { self.versions = versions; self.nextCursor = nextCursor }
}
public struct UsageLimitWait: Codable, Sendable, Equatable {
    public let chatJid: String
    public let agentId: String?
    public let resumeAt: String?
    public let waitCount: Int?
    public var sessionKey: String { agentId.map { SessionAddress.runtimeJid(workspaceJid: chatJid, sessionId: $0) } ?? chatJid }
    public init(chatJid: String, agentId: String? = nil, resumeAt: String?, waitCount: Int? = nil) {
        self.chatJid = chatJid; self.agentId = agentId; self.resumeAt = resumeAt; self.waitCount = waitCount
    }
}
public struct TodoItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let content: String
    public let status: String
    public init(id: String, content: String, status: String) { self.id = id; self.content = content; self.status = status }
    enum CodingKeys: String, CodingKey { case id, content, status }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        content = try c.decode(String.self, forKey: .content)
        status = try c.decode(String.self, forKey: .status)
        let rawId = try c.decodeIfPresent(String.self, forKey: .id)
        // TodoWrite inputs may omit IDs; array positions match the Web's checklist order.
        id = rawId?.isEmpty == false ? rawId! : "todo-\(decoder.codingPath.last?.intValue ?? 0)"
    }
    public static func fromToolInput(_ input: String?) -> [TodoItem]? {
        guard let input, let data = input.data(using: .utf8) else { return nil }
        struct Body: Decodable { let todos: [TodoItem] }
        return try? JSONDecoder().decode(Body.self, from: data).todos
    }
}

public struct HostMount: Encodable, Sendable, Equatable {
    public let host_path: String
    public let container_path: String
    public let readonly: Bool
    public init(hostPath: String, containerPath: String, readonly: Bool = true) {
        host_path = hostPath; container_path = containerPath; self.readonly = readonly
    }
}
