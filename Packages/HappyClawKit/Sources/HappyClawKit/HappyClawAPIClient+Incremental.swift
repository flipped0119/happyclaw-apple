import Foundation

/// An AskUserQuestion the server still has open (`GET /api/inbox/pending-questions`).
public struct PendingQuestionInfo: Decodable, Sendable, Equatable {
    public let chatJid: String
    public let workspaceJid: String
    public let sessionId: String
    public let turnId: String?
    public let toolUseId: String?
    public let questions: [StepQuestion]
    /// As the server sent it (epoch milliseconds or an ISO date); only used for ordering.
    public let askedAt: String?

    public init(chatJid: String, workspaceJid: String, sessionId: String, turnId: String? = nil,
                toolUseId: String? = nil, questions: [StepQuestion], askedAt: String? = nil) {
        self.chatJid = chatJid
        self.workspaceJid = workspaceJid
        self.sessionId = sessionId
        self.turnId = turnId
        self.toolUseId = toolUseId
        self.questions = questions
        self.askedAt = askedAt
    }

    enum CodingKeys: String, CodingKey { case chatJid, workspaceJid, sessionId, turnId, toolUseId, questions, askedAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chatJid = try c.decode(String.self, forKey: .chatJid)
        workspaceJid = try c.decode(String.self, forKey: .workspaceJid)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        turnId = try c.decodeIfPresent(String.self, forKey: .turnId)
        toolUseId = try c.decodeIfPresent(String.self, forKey: .toolUseId)
        questions = (try? c.decodeIfPresent([StepQuestion].self, forKey: .questions)) ?? []
        if let text = try? c.decodeIfPresent(String.self, forKey: .askedAt) {
            askedAt = text
        } else if let number = try? c.decodeIfPresent(Double.self, forKey: .askedAt) {
            askedAt = String(Int64(number))
        } else {
            askedAt = nil
        }
    }
}

/// Messages after a known `ingest_sequence`. `honored` is false when the server ignored the cursor
/// (an older server answers with its latest page, which carries `hasMore`); the caller then pages normally.
public struct MessageDeltaPage: Sendable, Equatable {
    public let messages: [ChatMessage]
    public let honored: Bool
    public let hasMoreAfter: Bool?

    public init(messages: [ChatMessage], honored: Bool, hasMoreAfter: Bool? = nil) {
        self.messages = messages
        self.honored = honored
        self.hasMoreAfter = hasMoreAfter
    }
}

public extension HappyClawAPIClient {
    /// The open AskUserQuestions of every session the user can see; nil when the server has no such route.
    func fetchPendingQuestions() async throws -> [PendingQuestionInfo]? {
        struct Envelope: Decodable { let questions: ResilientArray<PendingQuestionInfo>? }
        do {
            let envelope: Envelope = try await request("GET", path: "/api/inbox/pending-questions", queryItems: [])
            // A 200 without `questions` is not this route (catch-all or proxy page): treat it as missing.
            return envelope.questions?.elements
        } catch let error as HappyClawAPIError where Self.isRouteMissing(error) {
            return nil
        }
    }

    /// A missing route on an older server (404/405/501); any other failure is a real error.
    static func isRouteMissing(_ error: HappyClawAPIError) -> Bool {
        guard let status = error.statusCode else { return false }
        return status == 404 || status == 405 || status == 501
    }

    /// Messages with `ingest_sequence` greater than `afterSequence`, oldest first, at most `limit`.
    func fetchMessagesAfter(
        workspaceJid: String,
        sessionId: String,
        afterSequence: Int,
        limit: Int = 50
    ) async throws -> MessageDeltaPage {
        struct Envelope: Decodable {
            let messages: ResilientArray<ChatMessage>
            let hasMore: Bool?
            let hasMoreAfter: Bool?
        }
        let envelope: Envelope = try await request(
            "GET",
            path: "/api/groups/\(encodePathSegment(workspaceJid))/messages",
            queryItems: [
                URLQueryItem(name: "agentId", value: sessionId),
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "afterSequence", value: String(afterSequence)),
            ]
        )
        envelope.messages.logDroppedIfNeeded(context: "GET /api/groups/\(workspaceJid)/messages?afterSequence")
        let messages = MessagePageOrdering.chronological(envelope.messages.elements)
        return MessageDeltaPage(
            messages: messages,
            honored: Self.isDeltaHonored(messages: messages, hasMoreKeyPresent: envelope.hasMore != nil, afterSequence: afterSequence),
            hasMoreAfter: envelope.hasMoreAfter
        )
    }

    /// Only the latest-page route sets `hasMore`; delta pages may carry `hasMoreAfter`, and every row must be past `afterSequence`.
    static func isDeltaHonored(messages: [ChatMessage], hasMoreKeyPresent: Bool, afterSequence: Int) -> Bool {
        guard !hasMoreKeyPresent else { return false }
        return messages.allSatisfy { ($0.ingestSequence ?? Int.min) > afterSequence }
    }
}
